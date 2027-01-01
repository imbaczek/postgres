;;;; Normalize configuration values and parse configuration files and includes.

(in-package #:pg)

(defun physical-follow-configured-slot (slot)
  "Use the persistent slot grammar, with an empty value to disable the slot.
The internal conflict detection slot cannot serve a standby."
  (unless (equal slot "")
    (unless (and (wal-valid-replication-slot-name-p slot)
                 (not (string= slot "pg_conflict_detection")))
      (error "invalid primary_slot_name"))
    (copy-seq slot)))

(defun startup-normalize-setting (name input)
  "Normalize a startup setting from text or literal octets.
For cluster_name, postmaster SQL_ASCII clips 63 raw bytes before ASCII cleaning,
even with a UTF-8 database. Conninfo retains its input octets; other settings
decode their input as UTF-8.
Timeline and synchronous standby names are validated while retaining their
original spelling. Synchronous commit values use the session normalizer."
  (let ((spec (find-startup-setting name))
        (octets (startup-input-octets input)))
    (unless spec (error "unrecognized configuration parameter ~s" name))
    (when (find 0 octets) (error "NUL in configuration parameter ~a" name))
    (when (string= name "cluster_name")
      ;; Postmaster GUC parsing uses SQL_ASCII, even for a UTF-8 cluster.
      (return-from startup-normalize-setting
        (guc-clean-ascii-octets (subseq octets 0 (min 63 (length octets))))))
    (when (eq :conninfo (startup-setting-descriptor-kind spec))
      (return-from startup-normalize-setting octets))
    (let ((text (startup-input-text octets)))
      (when (eq :slot (startup-setting-descriptor-kind spec))
        (physical-follow-configured-slot text)
        (return-from startup-normalize-setting text))
      (ecase (startup-setting-descriptor-kind spec)
        (:integer (startup-parse-integer-setting
                   name text (startup-setting-descriptor-minimum spec)
                   (startup-setting-descriptor-maximum spec)
                   (startup-setting-descriptor-unit spec)))
        (:real (parse-real-setting spec text))
        (:wal-level (startup-parse-wal-level text))
        (:archive-mode
         (let ((value (string-downcase text)))
           (cond ((member value (setting-descriptor-enum-choices spec) :test #'equal) value)
                 ((member value '("true" "yes" "1") :test #'equal) "on")
                 ((member value '("false" "no" "0") :test #'equal) "off")
                 (t (error "invalid value for configuration parameter archive_mode: ~s" text)))))
        (:boolean (startup-parse-boolean-setting text))
        (:timeline (startup-parse-recovery-timeline text) text)
        (:target-action
         (let ((value (string-downcase text)))
           (unless (member value (setting-descriptor-enum-choices spec) :test #'equal)
             (error "invalid recovery_target_action ~s" text))
           value))
        (:standby-names (parse-sync-standby-names text) text)
        (:synchronous-commit (session-normalize-synchronous-commit text))
        (:string
         (when (string= name "application_name")
           (return-from startup-normalize-setting
             (nth-value 0 (session-normalize-application-name text))))
         (unless (or (member name '("archive_command" "restore_command" "hba_file" "ident_file"
                                    "pg_lisp.build_revision") :test #'string=)
                     (member name *startup-recovery-target-settings* :test #'string=)
                     (plusp (length text)))
           (error "invalid empty configuration parameter ~a" name))
         (when (and (string= name "listen_addresses") (find #\, text))
           (error "multiple listen_addresses are not implemented"))
         text)))))

(defun startup-config-name-p (text)
  (and (plusp (length text))
       (or (alpha-char-p (char text 0)) (char= (char text 0) #\_))
       (every (lambda (char) (or (alphanumericp char) (find char "_."))) text)))

(defun startup-config-escape (line position)
  "DeescapeQuotedString's octal and single-character escapes, without READ."
  (let* ((char (char line position))
         (digit (digit-char-p char 8)))
    (if digit
        (let ((value digit) (next (1+ position)))
          (loop repeat 2 while (and (< next (length line)) (digit-char-p (char line next) 8))
                do (setf value (+ (* value 8) (digit-char-p (char line next) 8)))
                   (incf next))
          (values (code-char (logand value #xff)) next))
        (values (case char
                  (#\n #\Newline) (#\r #\Return) (#\t #\Tab)
                  (#\b #\Backspace) (#\f #\Page) (t char))
                (1+ position)))))

(defun startup-config-bare-value-p (text)
  "Recognize exactly one INTEGER, REAL, ID or UNQUOTED_STRING lexer token."
  (labels ((letter-p (char)
             (or (find char "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_")
                 (>= (char-code char) 128)))
           (ascii-letter-p (char)
             (find char "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"))
           (digits (position radix)
             (loop while (and (< position (length text)) (digit-char-p (char text position) radix))
                   do (incf position) finally (return position))))
    (when (zerop (length text)) (return-from startup-config-bare-value-p nil))
    (or (and (letter-p (char text 0))
             (every (lambda (char) (or (letter-p char) (digit-char-p char)
                                       (find char "-._:/"))) text))
        (let* ((start (if (find (char text 0) "+-") 1 0))
               (integer-end (digits start 10))
               (hex-end (when (and (<= (+ start 3) (length text))
                                   (string= "0x" text :start2 start :end2 (+ start 2))
                                   (digit-char-p (char text (+ start 2)) 16))
                          (digits (+ start 2) 16))))
          (or (and (> (or hex-end integer-end) start)
                   (every #'ascii-letter-p (subseq text (or hex-end integer-end))))
              (when (and (< integer-end (length text)) (char= (char text integer-end) #\.))
                (let ((end (digits (1+ integer-end) 10)))
                  (when (and (< end (length text)) (find (char text end) "eE"))
                    (incf end)
                    (when (and (< end (length text)) (find (char text end) "+-")) (incf end))
                    (let ((next (digits end 10)))
                      (when (= end next) (return-from startup-config-bare-value-p nil))
                      (setf end next)))
                  (= end (length text)))))))))

(defun startup-absolute-config-path (path)
  "Canonicalize lexically, like AbsoluteConfigLocation, without following symlinks."
  (let ((absolute (namestring (merge-pathnames path (uiop:getcwd))))
        (parts nil))
    (dolist (part (uiop:split-string absolute :separator '(#\/)))
      (cond ((string= part "..") (pop parts))
            ((member part '("" ".") :test #'string=))
            (t (push part parts))))
    (pathname (format nil "/~{~a~^/~}" (nreverse parts)))))

(defun startup-config-value (line position)
  "Parse a Latin-1 byte view into literal octets, without the Lisp reader.
Octal escapes produce raw bytes; retain only the prefix before the first NUL,
as in a C string. Do not reencode the byte view as UTF-8."
  (let ((length (length line)) (index position))
    (labels ((space-p (char) (find char '(#\Space #\Tab #\Return)))
             (skip () (loop while (and (< index length) (space-p (char line index))) do (incf index))))
      (skip)
      (when (or (= index length) (char= (char line index) #\#))
        (error "missing configuration value"))
      (let ((value
              (if (char= (char line index) #\')
                  (progn
                    (incf index)
                    (with-output-to-string (out)
                      (loop
                        (when (= index length) (error "unterminated configuration string"))
                        (let ((char (char line index)))
                          (incf index)
                          (cond
                            ((char= char #\')
                             (if (and (< index length) (char= (char line index) #\'))
                                 (progn (write-char char out) (incf index))
                                 (return)))
                            ((char= char #\\)
                             (when (= index length) (error "unterminated configuration escape"))
                             (multiple-value-bind (escaped next) (startup-config-escape line index)
                               (setf index next)
                               (write-char escaped out)))
                            (t (write-char char out)))))))
                  (let ((start index))
                    (loop while (and (< index length) (not (space-p (char line index)))
                                     (not (char= (char line index) #\#))) do (incf index))
                    (let ((bare (subseq line start index)))
                      (unless (startup-config-bare-value-p bare)
                        (error "invalid unquoted configuration token ~s" bare))
                      bare)))))
        (skip)
        (unless (or (= index length) (char= (char line index) #\#))
          (error "trailing configuration tokens"))
        ;; Deescaped literals enter C's GUC layer as NUL-terminated strings.
        (map '(vector (unsigned-byte 8)) #'char-code
             (subseq value 0 (position (code-char 0) value)))))))

(defun startup-config-line (line)
  (when (find (code-char 0) line) (error "literal NUL in configuration input"))
  (let* ((text (string-left-trim '(#\Space #\Tab #\Return) line))
         (end (position-if (lambda (char) (or (find char '(#\Space #\Tab #\Return))
                                              (char= char #\=))) text)))
    (unless (or (zerop (length text)) (char= (char text 0) #\#))
      (let* ((name (string-downcase (subseq text 0 end)))
             (position (or end (length text))))
        (unless (startup-config-name-p name) (error "invalid configuration name"))
        (loop while (and (< position (length text))
                         (find (char text position) '(#\Space #\Tab #\Return))) do (incf position))
        (when (and (< position (length text)) (char= (char text position) #\=)) (incf position))
        (values name (startup-config-value text position))))))

(defun startup-include-path (value parent)
  (merge-pathnames (startup-input-text value) (uiop:pathname-directory-pathname parent)))

(defun startup-open-config (path &optional (maximum (* 16 1024 1024)))
  "Open a bounded regular config file as a Latin-1 byte view.
Follow symlinks, but reject special files without blocking the reload gate."
  (let* ((fd (port-open-file (namestring path) (logior sb-posix:o-rdonly sb-posix:o-nonblock)))
         (success nil))
    (unwind-protect
         (let ((stat (sb-posix:fstat fd)))
           (unless (and (sb-posix:s-isreg (sb-posix:stat-mode stat))
                        (<= 0 (sb-posix:stat-size stat) maximum))
             (error "configuration input must be a regular file of at most ~d bytes" maximum))
           (prog1 (sb-sys:make-fd-stream fd :input t :element-type 'character
                                            :external-format :latin-1 :auto-close t)
             (setf success t)))
      (unless success (sb-posix:close fd)))))

(defun startup-collect-config-line (name value path number table depth)
  (cond
    ((member name '("include" "include_if_exists") :test #'string=)
     (startup-collect-config (startup-include-path value path) table (1+ depth)
                             (string= name "include_if_exists")))
    ((string= name "include_dir")
     (let ((directory (uiop:ensure-directory-pathname (startup-include-path value path))))
       (unless (uiop:directory-exists-p directory)
         (error "configuration include directory does not exist"))
       (dolist (file (sort (uiop:directory-files directory) #'string< :key #'file-namestring))
         (when (and (equal (pathname-type file) "conf")
                    (not (char= (char (file-namestring file) 0) #\.)))
           (startup-collect-config file table (1+ depth))))))
    (t
     ;; Reject unknown names now so the table is bounded by the supported GUCs.
     (unless (find-startup-setting name) (error "unrecognized configuration parameter ~s" name))
     (setf (gethash name table)
           (list :value value
                 :source :file :sourcefile (namestring path) :sourceline number)))))

(defun startup-collect-config (path table &optional (depth 0) optional)
  "Parse every line, retaining just the last assignment for each folded name.
Validate values after expanding includes and collecting postgresql.auto.conf."
  (when (> depth 10) (error "configuration include depth exceeds 10"))
  (unless (probe-file path)
    (if optional (return-from startup-collect-config table)
        (error "configuration file does not exist: ~a" path)))
  (setf path (startup-absolute-config-path path))
  (with-open-stream (stream (startup-open-config path))
    (loop for line = (read-line stream nil nil) while line for number from 1
          do (handler-case
                 (multiple-value-bind (name value) (startup-config-line line)
                   (when name
                     (startup-collect-config-line name value path number table depth)))
               (error (condition)
                 (error "~a:~d: ~a" path number condition)))))
  table)

(defun startup-normalize-file-entry (name entry)
  (handler-case
      (setf (getf entry :value) (startup-normalize-setting name (getf entry :value)))
    (error (condition)
      (error "~a:~d: ~a" (getf entry :sourcefile) (getf entry :sourceline) condition)))
  entry)

(defun startup-read-config (path settings &key load-auto reload-directory directory-override)
  "Merge file settings using ProcessConfigFileInternal's last-assignment rule.
Resolve data_directory first to find postgresql.auto.conf. A command-line
override does not excuse an invalid winning file assignment."
  (let ((entries (make-hash-table :test #'equal)))
    (when path (startup-collect-config path entries))
    (let ((entry (gethash "data_directory" entries)))
      (when entry
        (setf (gethash "data_directory" settings)
              (startup-normalize-file-entry "data_directory" entry))
        (remhash "data_directory" entries)))
    (when load-auto
      (let ((directory (or (when directory-override
                             (startup-normalize-setting "data_directory" directory-override))
                           (startup-setting-value settings "data_directory"))))
        (startup-collect-config (merge-pathnames "postgresql.auto.conf"
                                                 (or reload-directory (directory-pathname directory)))
                                entries 0 t)
        (when (gethash "data_directory" entries)
          (error "data_directory is not allowed in postgresql.auto.conf"))))
    (maphash (lambda (name entry)
               (setf (gethash name settings) (startup-normalize-file-entry name entry)))
             entries))
  settings)
