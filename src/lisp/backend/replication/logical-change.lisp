;;;; Publication selection and row-change framing, encoding and validation.

(in-package #:pg)

(defun logical-filter-data-error-p (state)
  "Defer class 22 data errors to the subscriber selecting the failed filter.
Never turn cancellation, a limit or an internal failure into a row decision."
  (and (stringp state) (sqlstate-code-p state) (string= state "22" :end1 2)))

(defun logical-filter-result-valid-p (result)
  "NIL denotes an unfiltered publication. A filtered match retains the action
or enters or leaves the predicate on UPDATE. Only an error needs both image
results, each a boolean or the SQLSTATE, never the source data or message."
  (or (member result '(nil :match :enter :leave))
      (and (consp result)
           (or (logical-filter-data-error-p (car result))
               (logical-filter-data-error-p (cdr result)))
           (or (typep (car result) 'boolean) (logical-filter-data-error-p (car result)))
           (or (typep (cdr result) 'boolean) (logical-filter-data-error-p (cdr result))))))

(defun logical-write-filter-result (buffer result)
  (flet ((write-image (value)
           (cond ((null value) (logical-write-u8 buffer 0))
                 ((eq value t) (logical-write-u8 buffer 1))
                 (t (logical-write-u8 buffer 2)
                    (loop for char across value do (logical-write-u8 buffer (char-code char)))))))
    (if (consp result)
        (progn
          (logical-write-u8 buffer (char-code #\E))
          (write-image (car result))
          (write-image (cdr result)))
        (logical-write-u8 buffer (ecase result
                                   ((nil) 0) (:match (char-code #\M))
                                   (:enter (char-code #\I)) (:leave (char-code #\D)))))))

(defun logical-read-filter-result (cursor)
  (flet ((read-image ()
           (case (logical-read-u8 cursor)
             (0 nil) (1 t)
             (2 (map 'string #'code-char (logical-read-octets cursor 5)))
             (otherwise (error "invalid historic filter image")))))
    (case (code-char (logical-read-u8 cursor))
      (#\Nul nil)
      (#\M :match)
      (#\I :enter)
      (#\D :leave)
      (#\E (cons (read-image) (read-image)))
      (otherwise (error "invalid historic publication filter result")))))

(defun logical-publication-entry-valid-p (entry)
  (and (logical-plist-has-exact-keys-p entry '(:name :oid :generation :filter-result))
       (let ((name (getf entry :name)) (oid (getf entry :oid)) (generation (getf entry :generation)))
         (and (stringp name) (<= 1 (length name) 63) (not (find (code-char 0) name))
              (<= (utf8-span-size name 0 (length name)) 63)
              (integerp oid) (< 0 oid #x100000000)
              (integerp generation) (<= 0 generation #xffffffffffffffff)
              (not (null (logical-filter-result-valid-p (getf entry :filter-result))))))))

(defun logical-validate-publication-selection (selection)
  "Check both identities in one pass. Single-table changes normally have
at most one publication and need no temporary sets."
  (unless (and (listp selection) (<= (length selection) #xffff))
    (error "invalid historic publication selection"))
  (let ((relations (and (cdr selection) (make-hash-table))))
    (dolist (relation selection)
      (unless (logical-plist-has-exact-keys-p relation '(:relation-oid :publications))
        (error "invalid historic publication relation"))
      (let ((oid (getf relation :relation-oid)) (publications (getf relation :publications)))
        (unless (and (integerp oid) (< 0 oid #x100000000)
                     (not (and relations (gethash oid relations)))
                     (listp publications) (<= (length publications) #xffff))
          (error "invalid or duplicate historic publication metadata"))
        (when relations (setf (gethash oid relations) t))
        ;; Each name is a string and each OID an integer. One EQUAL set
        ;; can enforce both uniqueness constraints independently.
        (let ((seen (and (cdr publications) (make-hash-table :test #'equal))))
          (dolist (entry publications)
            (unless (logical-publication-entry-valid-p entry)
              (error "invalid or duplicate historic publication metadata"))
            (when seen
              (let ((name (getf entry :name)) (id (getf entry :oid)))
                (when (or (gethash name seen) (gethash id seen))
                  (error "invalid or duplicate historic publication metadata"))
                (setf (gethash name seen) t (gethash id seen) t))))))))
  selection)

(defun logical-write-publication-selection (buffer selection)
  (logical-validate-publication-selection selection)
  (logical-write-u16 buffer (length selection))
  (dolist (relation selection)
    (logical-write-u32 buffer (getf relation :relation-oid))
    (logical-write-u16 buffer (length (getf relation :publications)))
    (dolist (publication (getf relation :publications))
      (logical-write-string-u32 buffer (getf publication :name))
      (logical-write-u32 buffer (getf publication :oid))
      (logical-write-u64 buffer (getf publication :generation))
      (logical-write-filter-result buffer (getf publication :filter-result)))))

(defun logical-validate-row-columns (columns)
  "Require the relation descriptor to use physical slot order exactly."
  (unless (and (listp columns)
               (<= (length columns) #xffff)
               (loop for column in columns for attnum from 1
                     always (eql (getf column :attnum) attnum)))
    (error "logical row change has noncanonical column numbers"))
  columns)

(defun logical-validate-unchanged-toast (change)
  "Reject unchanged markers outside non-key varlena UPDATE new images."
  (let ((kind (logical-change-kind change))
        (keys (logical-change-key-attnums change)))
    (when (member kind '(:insert :update :delete))
      (logical-validate-row-columns (logical-change-columns change)))
    (loop for row in (list (logical-change-old-values change) (logical-change-new-values change))
          for new-p in '(nil t)
          when row
            do (unless (= (length row) (length (logical-change-columns change)))
                 (error "logical row width does not match its relation description"))
               (loop for value across row for column in (logical-change-columns change)
                     when (eq value +logical-unchanged-toast+)
                       do (unless (and (eq kind :update) new-p keys
                                       (not (member (getf column :attnum) keys))
                                       (heap-varlena-type-p (getf column :type)))
                            (error "invalid unchanged TOAST marker")))))
  change)

(defvar *logical-array-element-limit* +max-varlena-array-elements+
  "Maximum total array elements materialized within one logical event.")

(defun logical-array-element-reserver ()
  "Return a per-event aggregate array element budget."
  (let ((remaining *logical-array-element-limit*))
    (lambda (count)
      (when (> count remaining)
        (ereport "54000" "logical event array element count exceeds supported maximum"))
      (decf remaining count))))

(defun logical-encode-change (change &optional (buffer (make-array 0 :element-type '(unsigned-byte 8)
                                                                     :adjustable t :fill-pointer 0))
                                       event-payload-writer)
  (logical-validate-change-publications change)
  (logical-validate-unchanged-toast change)
  (let ((*sql-varlena-array-element-reserver* (logical-array-element-reserver))
        (columns (logical-change-columns change))
        (key-attnums (logical-change-key-attnums change)))
    (when (member (logical-change-kind change)
                  '(:truncate :ddl :sequence-state :transaction-ddl))
      (logical-write-u8 buffer 0)
      (logical-write-u8 buffer (if (and (eq (logical-change-kind change) :truncate)
                                        (not (eq (logical-change-publication-selection change) :unknown))) 4 2))
      (logical-write-u8 buffer (logical-kind-code (logical-change-kind change)))
      (logical-write-u32 buffer (logical-change-database-oid change))
      (when (and (eq (logical-change-kind change) :truncate)
                 (not (eq (logical-change-publication-selection change) :unknown)))
        (logical-write-publication-selection buffer (logical-change-publication-selection change)))
      (if event-payload-writer
          (funcall event-payload-writer buffer)
          (logical-write-string-u32 buffer (logical-change-event-payload change)))
      (return-from logical-encode-change buffer))
    ;; The selection flag also distinguishes a private fallback identity
    ;; from the primary key that standard pgoutput advertises.
    (logical-write-u8 buffer 0)
    (logical-write-u8 buffer 5)
    (logical-write-u8 buffer (logical-kind-code (logical-change-kind change)))
    (logical-write-u32 buffer (logical-change-database-oid change))
    (logical-write-u8 buffer (cond ((eq (logical-change-publication-selection change) :unknown) 0)
                                   ((logical-change-private-key-p change) 2)
                                   (t 1)))
    (unless (eq (logical-change-publication-selection change) :unknown)
      (logical-write-publication-selection buffer (logical-change-publication-selection change)))
    (logical-write-u32 buffer (logical-change-relation-oid change))
    (logical-write-string-u32 buffer (logical-change-relation-name change))
    (logical-write-u16 buffer (length columns))
    (dolist (column columns)
      (logical-write-u16 buffer (getf column :attnum))
      (logical-write-string-u32 buffer (getf column :name))
      (logical-write-u8 buffer (logical-type-code (getf column :type)))
      (logical-write-u32 buffer (logand (getf column :typmod) #xFFFFFFFF))
      (logical-write-u8 buffer (if (getf column :notnull) 1 0)))
    (logical-write-u16 buffer (length key-attnums))
    (dolist (attnum key-attnums)
      (logical-write-u16 buffer attnum))
    (dolist (values (list (logical-change-old-values change)
                          (logical-change-new-values change)))
      (logical-write-u8 buffer (if values 1 0))
      (when values (logical-write-row buffer columns values)))
    (unless (case (logical-change-kind change)
              (:insert (and (null (logical-change-old-values change))
                            (logical-change-new-values change)))
              (:update (and (logical-change-old-values change)
                            (logical-change-new-values change)))
              (:delete (and (logical-change-old-values change)
                            (null (logical-change-new-values change)))))
      (error "logical row change has inconsistent old/new images"))
    buffer))

(defun logical-read-publication-selection (cursor)
  (logical-validate-publication-selection
   (loop repeat (logical-read-u16 cursor)
         collect
         (list :relation-oid (logical-read-u32 cursor)
               :publications
               (loop repeat (logical-read-u16 cursor)
                     collect (list :name (logical-read-string-u32 cursor)
                                   :oid (logical-read-u32 cursor)
                                   :generation (logical-read-u64 cursor)
                                   :filter-result (logical-read-filter-result cursor)))))))

(defun logical-validate-filter-result (change result)
  "Check the image dependencies even when no subscriber selects this publication."
  (let ((kind (logical-change-kind change)))
    (when (eq kind :truncate)
      (error "TRUNCATE cannot contain row filter results"))
    (cond ((consp result)
           (when (or (and (eq kind :insert) (car result))
                     (and (eq kind :delete) (cdr result)))
             (error "historic filter result references an absent image")))
          ((member result '(:enter :leave))
           (unless (and (eq kind :update) (logical-change-key-attnums change))
             (error "publication transition requires a keyed UPDATE"))
           (when (and (eq result :enter)
                      (find +logical-unchanged-toast+ (logical-change-new-values change) :test #'eq))
             (error "publication INSERT requires a complete new row"))))))

(defun logical-validate-change-publications (change)
  (let ((selection (logical-change-publication-selection change)))
    (when (logical-change-private-key-p change)
      (unless (and (logical-change-key-attnums change)
                   (consp selection)
                   (or (eq (logical-change-kind change) :insert)
                       (null (getf (first selection) :publications))))
        (error "invalid private replica identity in publication metadata")))
    (unless (eq selection :unknown)
      (logical-validate-publication-selection selection)
      (dolist (relation selection)
        (dolist (entry (getf relation :publications))
          (let ((result (getf entry :filter-result)))
            (when result (logical-validate-filter-result change result)))))
      (unless (case (logical-change-kind change)
                ((:insert :update :delete)
                 (and (consp selection) (null (cdr selection))
                      (eql (logical-change-relation-oid change) (getf (first selection) :relation-oid))))
                (:truncate
                 (let ((expected (getf (logical-read-data-string (logical-change-event-payload change))
                                       :relation-oids)))
                   (equal (sort (copy-list expected) #'<)
                          (sort (mapcar (lambda (entry) (getf entry :relation-oid)) selection) #'<))))
                (otherwise (error "historic selection on unsupported logical operation")))
        (error "historic publication relation identities do not match the change"))))
  change)

(defun logical-decode-change-from-cursor (cursor)
  (let* ((*sql-varlena-array-element-reserver* (logical-array-element-reserver))
         (marker (logical-read-u8 cursor))
         (event-version (if (zerop marker) (logical-read-u8 cursor) 0))
         (kind (logical-kind-from-code
                (if (zerop marker) (logical-read-u8 cursor) marker)))
         (database-oid (logical-read-u32 cursor))
         (selection-tag (when (= event-version 5) (logical-read-u8 cursor)))
         (selection (case event-version
                      (4 (logical-read-publication-selection cursor))
                      (5 (case selection-tag
                           (0 :unknown)
                           ((1 2) (logical-read-publication-selection cursor))
                           (otherwise (error "invalid logical publication-selection flag"))))
                      (otherwise :unknown))))
    (when (member event-version '(2 4))
      (unless (if (= event-version 4) (eq kind :truncate)
                  (member kind '(:truncate :ddl :sequence-state :transaction-ddl)))
        (error "invalid logical catalog-event kind ~a" kind))
      (let ((payload (logical-read-string-u32 cursor)))
        (unless (= (logical-cursor-offset cursor) (logical-cursor-limit cursor))
          (error "logical event payload has trailing bytes"))
        (let ((schema-contract-p
                (when (eq kind :transaction-ddl)
                  (not (null (nth-value 1 (logical-decode-transaction-ddl payload database-oid)))))))
          (return-from logical-decode-change-from-cursor
            (values (logical-validate-change-publications
                     (make-logical-change :kind kind :database-oid database-oid
                                          :publication-selection selection :event-payload payload))
                    schema-contract-p)))))
    (unless (= event-version 5)
      (error "unsupported logical row-change event version"))
    (let* ((relation-oid (logical-read-u32 cursor))
           (relation-name (logical-read-string-u32 cursor))
           (column-count (logical-read-u16 cursor))
           (columns
             (logical-validate-row-columns
              (loop repeat column-count
                    collect (list :attnum (logical-read-u16 cursor)
                                  :name (logical-read-string-u32 cursor)
                                  :type (logical-type-from-code
                                         (logical-read-u8 cursor))
                                  :typmod (signed-word-value (logical-read-u32 cursor) 32)
                                  :notnull (case (logical-read-u8 cursor)
                                             (0 nil)
                                             (1 t)
                                             (otherwise
                                              (error "invalid logical column flags")))))))
           (key-attnums (loop repeat (logical-read-u16 cursor)
                              collect (logical-read-u16 cursor)))
           (rows
             (loop repeat 2
                   collect (case (logical-read-u8 cursor)
                             (0 nil)
                             (1 (logical-read-row cursor columns))
                             (otherwise (error "invalid logical row-image flag")))))
           (change (make-logical-change :kind kind
                                        :database-oid database-oid
                                        :relation-oid relation-oid
                                        :relation-name relation-name
                                        :columns columns
                                        :key-attnums key-attnums :private-key-p (= selection-tag 2)
                                        :old-values (first rows)
                                        :new-values (second rows)
                                        :publication-selection selection)))
      (unless (= (logical-cursor-offset cursor) (logical-cursor-limit cursor))
        (error "logical row-change payload has trailing bytes"))
      (unless (and (<= (length key-attnums) (length columns))
                   (= (length key-attnums) (length (remove-duplicates key-attnums)))
                   (every (lambda (attnum)
                            (find attnum columns :key (lambda (column)
                                                        (getf column :attnum))
                                                 :test #'=))
                          key-attnums))
        (error "logical row change has invalid replica-identity columns"))
      (unless (case kind
                (:insert (and (null (logical-change-old-values change))
                              (logical-change-new-values change)))
                (:update (and (logical-change-old-values change)
                              (logical-change-new-values change)))
                (:delete (and (logical-change-old-values change)
                              (null (logical-change-new-values change)))))
        (error "logical row change has inconsistent old/new images"))
      (logical-validate-unchanged-toast change)
      (logical-validate-change-publications change))))

(defun logical-decode-change (bytes)
  "Decode a complete vector-backed logical WAL event."
  (logical-decode-change-from-cursor (make-logical-cursor :bytes bytes)))

(defun logical-validate-change-from-cursor (cursor)
  "Validate an event while discarding text and binary values during recovery.
Other types retain their normal semantic checks and may allocate their values."
  (let ((*logical-validation-only* t))
    (multiple-value-bind (change schema-contract-p) (logical-decode-change-from-cursor cursor)
      (classify-logical-transaction-change change schema-contract-p))))

(defun logical-encode-catalog-event (database-oid ast)
  (let* ((text (catalog-readable-data-string
                (list :database-oid database-oid :ast ast)))
         (change (make-logical-change
                  :kind :ddl :database-oid database-oid
                  :event-payload text)))
    (logical-wrap-catalog-event database-oid
                                (logical-encode-change change))))

(defun logical-wrap-catalog-event (database-oid event-bytes)
  "Prefix an event with the database and byte length required by wal.lisp."
  (let ((buffer (make-array 0 :element-type '(unsigned-byte 8)
                              :adjustable t :fill-pointer 0)))
    (logical-write-u32 buffer database-oid)
    (logical-write-u32 buffer (length event-bytes))
    (emit-output-octets buffer event-bytes)))

(defun logical-decode-catalog-event (bytes)
  (let ((cursor (make-logical-cursor :bytes bytes)))
    (let* ((database-oid (logical-read-u32 cursor))
           (event-bytes (logical-read-octets cursor (logical-read-u32 cursor))))
      (unless (= (logical-cursor-offset cursor) (length bytes))
        (error "WAL logical catalog event has trailing bytes"))
      (let ((change (logical-decode-change event-bytes)))
        (unless (= database-oid (logical-change-database-oid change))
          (error "WAL logical catalog event database does not match its payload"))
        (unless (member (logical-change-kind change) '(:ddl :sequence-state))
          (error "WAL catalog event has invalid kind ~a"
                 (logical-change-kind change)))
        change))))

(defun logical-sequence-state-event (name)
  "Encode the durable state update emitted by sequence.c-style operations."
  (let ((sequence (lookup-sequence name)))
    (unless sequence
      (ereport "42P01" "sequence \"~a\" does not exist" name))
    (logical-wrap-catalog-event
     (database-oid (current-database))
     (logical-encode-change
      (make-logical-change
       :kind :sequence-state :database-oid (database-oid (current-database))
       :event-payload
       (catalog-readable-data-string
        (list :database-oid (database-oid (current-database))
              :name name :oid (pg-sequence-oid sequence)
              :definition (catalog-sequence-definition-sql sequence)
              :start (pg-sequence-start-value sequence)
              :increment (pg-sequence-increment sequence)
              :min (pg-sequence-min-value sequence)
              :max (pg-sequence-max-value sequence)
              :last (pg-sequence-last-value sequence)
              :called (pg-sequence-called-p sequence))))))))

(defun logical-write-sized-catalog-field (buffer writer)
  "Backfill the byte count after WRITER appends a length-prefixed field."
  (let ((offset (length buffer)))
    (logical-write-u32 buffer 0)
    (funcall writer buffer)
    (let ((size (- (length buffer) offset 4)))
      (unless (typep size '(unsigned-byte 32))
        (error "logical WAL 32-bit value is out of range: ~a" size))
      (wal-set-u32 buffer offset size))))

(defun logical-encode-catalog-ddl (database-oid envelope)
  "Print catalog DDL into its WAL frame without retaining an intermediate string."
  (let ((buffer (make-array 0 :element-type '(unsigned-byte 8)
                              :adjustable t :fill-pointer 0))
        (change (make-logical-change :kind :ddl :database-oid database-oid)))
    (logical-write-u32 buffer database-oid)
    (logical-write-sized-catalog-field
     buffer
     (lambda (buffer)
       (logical-encode-change
        change buffer
        (lambda (buffer)
          (logical-write-sized-catalog-field
           buffer
           (lambda (buffer)
             (with-utf8-output (out buffer)
               (write-catalog-readable-data envelope out))))))))
    buffer))
