;;;; exec_copy.lisp -- COPY input parsing and streamed COPY execution.

(in-package #:pg)

(defun copy-from-target (ast)
  "Resolve the target and explicit input order without starting COPY."
  (with-write-lock
    (let* ((table (resolve-table-or-error (getf ast :table) t))
           (columns (pg-class-columns table))
           (attnums (if (getf ast :columns)
                        (resolve-attnums table (getf ast :columns))
                        (loop for column across columns
                              unless (pg-column-dropped-p column)
                                collect (pg-column-attnum column)))))
      (values table columns attnums))))

(defun copy-input-row (columns attnums fields)
  "Convert supplied fields in input order before evaluating omitted defaults.
As in CopyFromTextLikeOneRow, an extra field is a format error before
conversion. A missing field is detected only after its predecessors."
  (let ((row (make-array (length columns) :initial-element +null+)))
    (loop for attnum in attnums
          for column = (aref columns (1- attnum))
          for value = (if fields (pop fields)
                          (ereport "22P04" "missing data for column ~s" (pg-column-name column)))
          unless (eq value +null+)
            do (setf (aref row (1- attnum))
                     (if (eq value :default)
                         (coerce-dml-column-default column)
                         (coerce-dml-assignment-value value :text (pg-column-type column)
                                                      (pg-column-typmod column) t))))
    (loop for column across columns for attnum from 1
          unless (or (member attnum attnums) (pg-column-dropped-p column))
            do (setf (aref row (1- attnum)) (coerce-dml-column-default column)))
    row))

(defun plain-copy-input-row (bytes start end columns)
  "Try a complete row of decimal integers and unescaped text in table order.
Only accept conversions that cannot raise a type error. Leave escapes, NULL,
width changes and general integer syntax to the normal decoder, which checks
for extra fields before converting the supplied values."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end))
  ;; A late escape or nondecimal field sends the whole row through the
  ;; general decoder. Never speculatively copy a large leading value.
  (when (> (- end start) +toast-tuple-target+)
    (return-from plain-copy-input-row nil))
  (let* ((n (length columns))
         (row (make-array n)))
    (dotimes (i n row)
      (let* ((column (aref columns i))
             (type (pg-column-type column))
             (tab (position 9 bytes :start start :end end))
             (limit (or tab end)))
        (unless (if (= (1+ i) n) (null tab) tab)
          (return nil))
        (setf (svref row i)
              (or (if (member type '(:int2 :int4 :int8))
                      (sql-plain-decimal-integer bytes start limit type)
                      (unless (position 92 bytes :start start :end limit)
                        (let ((text (copy-field-string bytes start limit))
                              (maximum (and (eq type :varchar)
                                            (sql-varchar-typmod-length (pg-column-typmod column)))))
                          (when (or (null maximum) (<= (length text) maximum))
                            text))))
                  (return nil))
              start (1+ limit))))))

(defun make-copy-input-reader (columns attnums &optional format)
  "Return an owned row and, for conversions that can expand, the source
fields needed for bounded indexed buffering."
  (let ((width (length attnums))
        (scratch (when (and format (eq (copy-format-kind format) :csv)) (make-payload)))
        (plain-p (and (not format) attnums (complete-insert-target-p attnums columns)
                      (every (lambda (column)
                               (member (pg-column-type column) '(:int2 :int4 :int8 :text :varchar)))
                             columns))))
    (lambda (bytes start end)
      (let ((row (and plain-p (plain-copy-input-row bytes start end columns))))
        (if row
            (values row nil)
            (let ((fields (decode-copy-row bytes start end width format nil scratch)))
              (values (copy-input-row columns attnums fields) fields)))))))

(defun copy-indexed-buffer-entry (row fields)
  "Keep the validated row unless a short text field can expand far beyond
the COPY byte limit. A numeric exponent can create a large bignum, even
inside JSONB. Keep the original field list in those cases. Only complete
targets reach the buffer, so repeating conversion cannot evaluate a
default twice."
  (loop for value across row
        when (or (sql-jsonb-p value)
                 (and (or (integerp value) (sql-decimal-p value))
                      (> (integer-length (sql-numeric-coefficient value)) 256)))
          return fields
        finally (return row)))

(defun copy-indexed-rows (table node xid indexes attnums produce)
  "Defer index errors until CopyMultiInsertInfoIsFull in copyfrom.c.
Input conversion and NOT NULL checks can fail before that boundary.
The INSERT publisher uses smaller batches and replays a pending prefix
on conversion error, so feed it only completed groups of COPY rows."
  (let ((columns (pg-class-columns table))
        (rows nil) (count 0) (used 0) (bytes 0))
    (labels ((flush ()
               (when rows
                 (incf count
                       (call-with-inline-insert-batches
                        table node xid indexes nil
                        (lambda (emit)
                          (dolist (entry (nreverse rows))
                            (funcall emit (if (vectorp entry) entry
                                              (copy-input-row columns attnums entry)))))))
                 (setf rows nil used 0 bytes 0)))
             (save-row (row size fields)
               (check-not-null row columns)
               (push (if fields (copy-indexed-buffer-entry row fields) row) rows)
               (incf bytes size)
               (when (or (>= (incf used) 1000) (>= bytes 65535))
                 (flush))))
      (funcall produce #'save-row t)
      (flush))
    count))

(defun exec-copy-from-body (stream ast)
  "Import COPY rows under one command and validate references before reporting success."
  (multiple-value-bind (table columns attnums) (copy-from-target ast)
    (let* ((options (getf ast :options))
           (format (when options
                     (prepare-copy-format options
                                          (loop for n in attnums collect (pg-column-name (aref columns (1- n))))
                                          :from-p t :table table)))
           (prepared (prepare-dml-column-defaults
                      (list :dml-type :insert :copy-from-p t :table table :columns columns :attnums attnums
                            :copy-defaults-p (getf options :default))
                      (list :type :insert)))
           (references nil)
           (count 0))
      (call-with-dml-subqueries
       prepared
       (lambda (table node xid)
         (let ((child-probes (prepare-child-foreign-key-probes table)))
           (flet ((produce (emit &optional sized-p)
                    (let ((read-row (make-copy-input-reader columns attnums format)))
                      (map-copy-data-rows
                       stream format
                       (lambda (bytes start end)
                         (check-for-interrupts)
                         (multiple-value-bind (row fields) (funcall read-row bytes start end)
                           (if sized-p (funcall emit row (- end start) fields) (funcall emit row)))))))
                  (insert-row (row)
                    (multiple-value-bind (destination target physical) (checked-insert-target table row)
                      (multiple-value-bind (block off) (insert-dml-row destination physical nil)
                        (when target (incf (partition-target-inserted target)))
                        (when child-probes
                          (setf references (nconc (lock-foreign-key-child-references
                                                   table child-probes row (list block off (backend-command-id *backend*)))
                                                  references)))))
                    (incf count)))
             (send-copy-response stream #\G (length attnums))
             ;; A complete row with no defaults or row effects can
             ;; use the INSERT publisher. It rechecks index readiness
             ;; under the writer leases before installing any tuples.
             (multiple-value-bind (eligible indexes)
                 ;; Buffered fields may be converted twice. Never repeat a DEFAULT.
                 (when (and (not (getf options :default)) (null child-probes) (null *partition-routing*)
                            (every #'inline-batch-column-p columns))
                   (inline-heap-insert-target-p prepared table xid t))
               (cond ((and eligible (null indexes))
                      (setf count (call-with-inline-insert-batches table node xid nil nil #'produce :bulk-p t)))
                     ((and eligible (every #'btree-index-p indexes))
                      (setf count (copy-indexed-rows table node xid indexes attnums #'produce)))
                     (t (produce #'insert-row)))))
           (check-foreign-key-child-references table references)
           (if *partition-routing*
               (note-partition-changes *partition-routing*)
               (note-maintenance-changes node count 0 0)))))
      count)))

(defun exec-copy-from (stream ast)
  (with-dml-plan-retry
    (call-with-maintenance-statement (lambda () (exec-copy-from-body stream ast)))))

(defun copy-send-query-rows (stream plan relations targets format)
  "Batch complete CopyData frames while keeping one frame per row.
Encode separately so an error or notice cannot expose a partial field.
Rows larger than the batch use the ordinary COPY writer."
  (let ((buffer (make-array +select-data-row-buffer-size+ :element-type '(unsigned-byte 8)))
        (output (make-payload)) (scratch nil)
        (bare-p (and format (copy-bare-integers-p format)))
        (count 0))
    (when (and format (plusp (copy-format-header format)))
      (copy-delimited-row (coerce (copy-format-names format) 'vector) targets output format t)
      (copy-write-frame stream #\d output :flush nil))
    (with-frontend-frame-batch (stream buffer used drain)
      (flet ((receive-text (page begin end)
               ;; The page can leave the buffer pool before the row callback.
               (setf scratch (index-key-buffer (- end begin) scratch))
               (replace scratch page :start2 begin :end2 end))
             (send-row (row)
               (check-for-interrupts)
               (if format
                   (copy-delimited-row row targets output format nil bare-p)
                   (copy-text-row row targets output))
               (unless (backend-frontend-output-suppressed-p stream)
                 (let ((size (+ 5 (length output))))
                   (when (and (plusp used) (> (+ used size) (length buffer)))
                     (drain nil))
                   (if (> size (length buffer))
                       (copy-write-frame stream #\d output :flush nil)
                       (progn
                         (setf (aref buffer used) (char-code #\d))
                         (store-wire-u32 buffer (1+ used) (1- size))
                         (replace buffer (sb-ext:array-storage-vector output)
                                  :start1 (+ used 5) :end2 (length output))
                         (incf used size)))))
               (incf count)))
        (map-query-plan-rows plan relations #'send-row :borrow-row-values-p t :wire-text-receiver #'receive-text)))
    count))

(defun prepare-copy-output-format (ast targets)
  (let ((options (getf ast :options)))
    (when options
      (prepare-copy-format
       options (loop for target in targets collect (getf target :name))
       :table (when (and (getf options :force_quote) (getf ast :table) (getf ast :columns))
                (with-write-lock
                  (let ((relation (lookup-sql-relation (getf ast :table))))
                    (when (pg-class-p relation) relation))))))))

(defun exec-copy-to (stream ast)
  "Stream a SELECT plan's snapshot in the requested COPY format."
  ;; COPY opens the current hierarchy using the utility statement's
  ;; original snapshot, even after it waited for a new leaf to commit.
  (with-partition-plan-retry (check)
    (let* ((plan (plan-select-query (getf ast :query)))
           (targets (getf (query-plan-prepared plan) :targets)))
      (flet ((copy-plan (registered)
               ;; CopyGetAttnums accepts only declared columns in a table
               ;; COPY. A query COPY can project system or whole-row values.
               (loop for name in (getf ast :columns)
                     for target in targets
                     when (member (first (getf target :expr)) '(:tableoid :whole-row))
                       do (ereport "42703" "column ~s does not exist" name))
               (let ((format (prepare-copy-output-format ast targets)))
                 (send-copy-response stream #\H (length targets))
                 (logical-test-failpoint
                  :after-copy-out-response
                  (let ((source (getf (getf ast :query) :from)))
                    (when (sql-relation-name-p source) (sql-relation-name-name source))))
                 (copy-send-query-rows stream plan registered targets format))))
        (prog1 (call-with-admitted-select-plan plan #'copy-plan :partition-check #'check)
          (copy-write-frame stream #\c #()))))))
