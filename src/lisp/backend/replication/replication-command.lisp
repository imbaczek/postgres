;;;; First-token routing, command options and common replication syntax.

(in-package #:pg)

(defstruct logical-replication-command
  type slot-name plugin snapshot-action requested-lsn protocol-version options)

(defun replication-command-words (query)
  "Tokenize repl_scanner-style quoted words, C whitespace and command punctuation."
  (let ((words nil) (position 0) (length (length query)))
    (loop while (< position length)
          for character = (char query position)
          do (cond
               ((sql-array-space-p character) (incf position))
               ((find character '(#\( #\) #\, #\;))
                (push (string character) words) (incf position))
               ((find character '(#\' #\"))
                (let ((start position))
                  (setf position (nth-value 1 (scan-quoted-text query position character)))
                  (push (subseq query start position) words)))
               (t
                (let ((start position))
                  (loop while (and (< position length)
                                   (not (sql-array-space-p (char query position)))
                                   (not (find (char query position) '(#\( #\) #\, #\; #\' #\"))))
                        do (incf position))
                  (push (subseq query start position) words)))))
    (setf words (nreverse words))
    (when (equal (car (last words)) ";") (setf words (butlast words)))
    (when (member ";" words :test #'equal)
      (ereport "42601" "expected a single replication command"))
    words))

(defun replication-command-identifier (word)
  "Decode an IDENT with C's ASCII folding and UTF8-safe name clipping."
  (unless (and word (plusp (length word)))
    (ereport "42601" "expected a replication identifier"))
  (if (char= (char word 0) #\")
      (let ((value (scan-quoted-text word 0 #\")))
        (when (zerop (length value))
          (ereport "42601" "zero-length delimited identifier"))
        (sql-name-input value))
      (labels ((letter-p (character)
                 (or (find character "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_")
                     (>= (char-code character) 128))))
        (unless (and (letter-p (char word 0))
                     (every (lambda (character)
                              (or (letter-p character) (find character "0123456789$")))
                            word))
          (ereport "42601" "invalid replication identifier"))
        (sql-name-input
         (map 'string (lambda (character)
                        (if (<= 65 (char-code character) 90)
                            (code-char (+ 32 (char-code character))) character))
              word)))))

(defun replication-command-value (word)
  (cond
    ((null word) nil)
    ((char= (char word 0) #\') (scan-quoted-text word 0 #\'))
    ((every (lambda (character) (find character "0123456789")) word) word)
    (t (replication-command-identifier word))))

(defun parse-replication-generic-options (words)
  "Read the nonempty comma-separated generic_option_list in repl_gram.y."
  (unless (and (equal (first words) "(") (equal (car (last words)) ")"))
    (ereport "42601" "expected parenthesized replication options"))
  (let ((remaining (butlast (rest words))) (options nil))
    (unless remaining (ereport "42601" "expected a replication option"))
    (loop
      (let* ((name (replication-command-identifier (pop remaining)))
             (value (unless (or (null remaining) (equal (first remaining) ","))
                      (pop remaining))))
        (when value (replication-command-value value))
        (push (cons name value) options))
      (unless remaining (return))
      (unless (and (equal (pop remaining) ",") remaining)
        (ereport "42601" "expected another comma-separated replication option")))
    (nreverse options)))

(defun replication-option-boolean (name word)
  "Match defGetBoolean, including the distinction between UCONST and strings."
  (cond
    ((null word) t)
    ((every (lambda (character) (find character "0123456789")) word)
     (let ((value (parse-integer word)))
       (case value
         (0 nil) (1 t)
         (otherwise (ereport "42601" "~a requires a Boolean value" name)))))
    (t
     (let ((value (replication-command-value word)))
       (cond ((member value '("true" "on") :test #'string-equal) t)
             ((member value '("false" "off") :test #'string-equal) nil)
             (t (ereport "42601" "~a requires a Boolean value" name)))))))

(defun parse-create-slot-options (words)
  "Normalize legacy spelling and apply parseCreateReplSlotOptions rules."
  (let ((options
          (if (equal (first words) "(")
              (parse-replication-generic-options words)
              (loop for word in words
                    collect (cond
                              ((string-equal word "EXPORT_SNAPSHOT")
                               (cons "snapshot" "'export'"))
                              ((string-equal word "NOEXPORT_SNAPSHOT")
                               (cons "snapshot" "'nothing'"))
                              ((string-equal word "USE_SNAPSHOT")
                               (cons "snapshot" "'use'"))
                              ((string-equal word "TWO_PHASE") (cons "two_phase" nil))
                              ((string-equal word "RESERVE_WAL") (cons "reserve_wal" nil))
                              ((string-equal word "REPLACE_PENDING") (cons "replace_pending" nil))
                              (t (ereport "42601" "invalid replication slot option"))))))
        (seen nil) (snapshot :export) (binary-bytea nil) (replace-pending nil))
    (dolist (option options)
      (let ((name (car option)) (word (cdr option)))
        (when (member name seen :test #'equal)
          (ereport "42601" "conflicting or redundant options"))
        (push name seen)
        (cond
          ((equal name "snapshot")
           (unless word (ereport "42601" "snapshot requires a parameter"))
           (let ((value (replication-command-value word)))
             (setf snapshot
                   (cond ((equal value "export") :export)
                         ((equal value "nothing") :nothing)
                         ((equal value "use") :use)
                         (t (ereport "22023" "unrecognized snapshot action"))))))
          ((member name '("two_phase" "failover") :test #'equal)
           (when (replication-option-boolean name word)
             (ereport "0A000" "~a slots are not supported" name)))
          ((equal name "binary_bytea")
           (setf binary-bytea (replication-option-boolean name word)))
          ((equal name "replace_pending")
           (setf replace-pending (replication-option-boolean name word)))
          ((equal name "reserve_wal")
           (ereport "42601" "reserve_wal is only valid for physical slots"))
          (t (ereport "42601" "unrecognized replication slot option ~a" name)))))
    (values snapshot binary-bytea replace-pending)))

(defun parse-create-replication-slot (words)
  (let* ((slot-name (replication-command-identifier (second words)))
         (remaining (cddr words)))
    (when (string-equal (first remaining) "TEMPORARY")
      (ereport "0A000" "temporary replication slots are not supported"))
    (unless (and (string-equal (first remaining) "LOGICAL") (second remaining))
      (ereport "42601" "expected LOGICAL and an output plugin"))
    (unless (wal-valid-replication-slot-name-p slot-name)
      (ereport "42602" "invalid replication slot name ~s" slot-name))
    (let ((plugin (replication-command-identifier (second remaining))))
      (multiple-value-bind (snapshot binary-bytea replace-pending)
          (parse-create-slot-options (cddr remaining))
        (unless (or (equal plugin "pgoutput") (wal-native-slot-plugin-p plugin))
          (ereport "0A000" "unsupported output plugin ~s" plugin))
        (when (and (wal-native-slot-plugin-p plugin) (not (eq snapshot :export)))
          (ereport "0A000" "pg_lisp slots require an exported snapshot"))
        (when (and replace-pending (not (equal plugin "pg_lisp_transactional")))
          (ereport "0A000" "pending replacement requires the native transactional plugin"))
        (when (and binary-bytea (not (wal-native-slot-plugin-p plugin)))
          (ereport "0A000" "binary_bytea slot profile requires pg_lisp"))
        (make-logical-replication-command
         :type :create :slot-name slot-name :plugin plugin :snapshot-action snapshot
         :options (append (when binary-bytea (list (cons "binary_bytea" t)))
                          (when replace-pending (list (cons "replace_pending" t)))))))))

(defun parse-replication-lsn (text)
  "Parse an LSN value, reporting invalid text as a data error."
  (or (parse-wal-lsn text)
      (ereport "22P02" "invalid replication LSN ~s" text)))

(defun parse-replication-start-lsn (text)
  "Parse a START_REPLICATION location, reporting invalid syntax as a command error."
  (or (parse-wal-lsn text)
      (ereport "42601" "invalid streaming start location")))

(defun parse-timeline-history-command (words)
  (unless (and (= (length words) 2) (plusp (length (second words)))
               (every (lambda (character) (find character "0123456789")) (second words)))
    (ereport "42601" "expected TIMELINE_HISTORY positive_timeline"))
  (let ((timeline (parse-integer (second words))))
    (unless (<= 1 timeline #xffffffff) (ereport "42601" "invalid timeline ~a" timeline))
    (make-logical-replication-command
     :type :timeline-history :options (list (cons "timeline" timeline)))))

;; Keep the lease verbs here before the parser. The command parser, wire
;; handlers and client use this table for the same names and command types.
(defparameter *physical-backup-lease-wire-verbs*
  '(("CAPTURE_BACKUP_NATIVE" . :physical-lease-capture)
    ("BACKUP_LEASE_STATUS" . :physical-lease-status)
    ("BACKUP_LEASE_ABORT" . :physical-lease-abort)
    ("BACKUP_LEASE_HANDOFF" . :physical-lease-handoff)
    ("BACKUP_LEASE_CLEANUP_SELECTED" . :physical-lease-cleanup-selected)
    ("BACKUP_LEASE_PREPARE_FOLLOW" . :physical-lease-prepare-follow)
    ("BACKUP_LEASE_CANCEL_FOLLOW" . :physical-lease-cancel-follow)
    ("BACKUP_LEASE_PROVE_REWIND" . :physical-lease-prove-rewind)
    ("CAPTURE_REWIND_NATIVE" . :physical-lease-capture-rewind)
    ("REPLAY_REWIND_NATIVE" . :physical-lease-replay-rewind)))

(defparameter *replication-query-verbs*
  (append '("IDENTIFY_SYSTEM" "CREATE_REPLICATION_SLOT" "DROP_REPLICATION_SLOT"
            "START_REPLICATION" "READ_REPLICATION_SLOT" "TIMELINE_HISTORY"
            "PREPARE_FOLLOW" "PROVE_RETAINED" "RELEASE_FOLLOW" "RELEASE_BOOTSTRAP"
            "BASE_BACKUP" "BASE_BACKUP_NATIVE" "IDENTIFY_REWIND_ORIGIN"
            "UPLOAD_MANIFEST" "ALTER_REPLICATION_SLOT" "SHOW")
          (mapcar #'car *physical-backup-lease-wire-verbs*))
  "First tokens handled by the replication parser on database walsenders.")

(defun replication-query-payload-p (payload)
  "Follow repl_scanner's first-token dispatch. Skip whitespace and leave a
leading comment or empty statement to the SQL parser on database walsenders."
  (simple-query-payload-starts-with-word-p
   payload *replication-query-verbs*
   (and payload (or (zero-octet-position payload) (length payload))) nil))

(defun replication-protocol-version (word)
  (let* ((value (or (replication-command-value word) ""))
         (text (string-left-trim (mapcar #'code-char '(9 10 11 12 13 32)) value))
         (digits (if (and (plusp (length text)) (char= (char text 0) #\+))
                     (subseq text 1) text)))
    (unless (and (plusp (length digits))
                 (every (lambda (character) (find character "0123456789")) digits))
      (ereport "22023" "invalid proto_version"))
    (let ((version (parse-integer digits)))
      (when (> version #xFFFFFFFF) (ereport "22023" "proto_version is out of range"))
      (unless (<= 1 version 4)
        (ereport "0A000" "unsupported pgoutput protocol version"))
      version)))

(defun parse-start-replication-options (words)
  "Parse C's plugin options; versions 1-4 share the supported nonstreamed layout."
  (let* ((options (when words (parse-replication-generic-options words)))
         (seen nil) (version 2))
    (dolist (option options)
      (let ((name (car option)) (word (cdr option)))
        (when (member name seen :test #'equal)
          (ereport "42601" "conflicting or redundant options"))
        (push name seen)
        (unless (or (null word) (char= (char word 0) #\'))
          (ereport "42601" "plugin option values must be quoted strings"))
        (cond
          ((equal name "proto_version") (setf version (replication-protocol-version word)))
          ((equal name "publication_names")
           (unless word (ereport "22023" "publication_names requires a value")))
          ((member name '("binary" "binary_bytea" "transactional_ddl") :test #'equal)
           (replication-option-boolean name word))
          ((member name '("two_phase" "messages" "streaming") :test #'equal)
           (when (replication-option-boolean name word)
             (ereport "0A000" "~a is not supported by this pgoutput sender" name)))
          ((equal name "origin")
           (unless (string-equal (or (replication-command-value word) "") "any")
             (ereport "0A000" "only origin 'any' is supported")))
          (t (ereport "42601" "unrecognized pgoutput option ~a" name)))))
    (if (assoc "publication_names" options :test #'equal)
        (progn
          (when (assoc "binary_bytea" options :test #'equal)
            (ereport "42601" "binary_bytea is a private replication option"))
          (when (assoc "transactional_ddl" options :test #'equal)
            (ereport "42601" "transactional_ddl is a private replication option"))
          (unless (assoc "proto_version" options :test #'equal)
            (ereport "22023" "proto_version option is required")))
        (unless (and (= version 2)
                     (every (lambda (option) (member (car option) '("proto_version" "binary_bytea" "transactional_ddl") :test #'equal)) options))
          (ereport "0A000" "private replication requires protocol version 2")))
    (values version options)))
