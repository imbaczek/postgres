;;;; exec_copy.lisp -- COPY input parsing and streamed COPY execution.

(in-package #:pg)

(defun copy-table-attributes (ast)
  "Resolve a table COPY in the same order as DoCopy and CopyGetAttnums.
Reject indexes on open. The last value marks a view or sequence. Use
its descriptor to check the column list before reporting the relation
kind error. COPY FROM also needs that descriptor for CopyInResponse."
  (with-write-lock
    (let ((reference (getf ast :table))
          (from-p (eq :copy-from (getf ast :type))))
      (multiple-value-bind (table other) (lookup-sql-relation reference)
        (unless table
          (cond ((null other) (missing-sql-relation reference))
                ((pg-sequence-p other)
                 (setf table (make-pg-class :oid (pg-sequence-oid other) :name (pg-sequence-name other)
                                            :columns +sequence-relation-columns+)))
                (t (ereport "42809" "cannot copy an index"))))
        (let* ((columns (pg-class-columns table))
               (attnums (if (getf ast :columns)
                            (copy-column-attnums (getf ast :columns) table)
                            (when from-p
                              (loop for column across columns
                                    unless (pg-column-dropped-p column) collect (pg-column-attnum column)))))
               (system (sql-system-relation-definition (pg-class-oid table)))
               (wrong-kind (or other (pg-class-view-definition table)
                               (and system (char= (sql-system-relation-descriptor-kind system) #\v)))))
          (when (and from-p system (not wrong-kind))
            (ereport "0A000" "operation on read-only catalog relation is not supported"))
          (when (and wrong-kind (not from-p))
            (ereport "42809" "cannot copy from relation ~s" (pg-class-name table)))
          (values table columns attnums wrong-kind))))))

(defun copy-from-target (stream ast)
  "Prepare the transfer before admitting a write. BeginCopyFrom sends
the response and reads the binary header before CopyFrom rejects a view
or sequence. No such descriptor may reach the INSERT path."
  (multiple-value-bind (table columns attnums wrong-kind) (copy-table-attributes ast)
    (let* ((options (getf ast :options))
           (format (when options
                     (prepare-copy-format options
                                          (loop for n in attnums collect (pg-column-name (aref columns (1- n))))
                                          :from-p t :table table)))
           (binary-p (and format (eq (copy-format-kind format) :binary))))
      (when wrong-kind
        (send-copy-response stream #\G (length attnums) binary-p)
        (when binary-p
          (read-copy-binary-header (make-copy-binary-reader :next-frame (lambda () (read-copy-in-frame stream)))))
        (ereport "42809" "cannot copy to relation ~s" (pg-class-name table)))
      (values table columns attnums format binary-p))))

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
    (fill-copy-defaults row columns attnums)))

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
  "Return an owned row and the parsed fields when general decoding was needed."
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

(defun map-copy-groups (produce prepare publish)
  "Check constraints per row but defer index errors until CopyMultiInsertInfoIsFull.
Text charges the source line length, binary has no line_buf bytes. Spool
the converted rows so DEFAULT runs only once and a short numeric exponent,
JSONB field or large binary group cannot accumulate without a work_mem limit."
  (let ((bytes 0))
    (with-query-spill-resource (spool make-compact-query-row-spool discard-query-row-spool)
      (labels ((flush ()
                 (when (plusp (query-row-spool-count spool))
                   (query-row-spool-seal spool)
                   (funcall publish spool)))
               (save-row (row &optional (size 0))
                 (query-row-spool-append spool (funcall prepare row (query-row-spool-count spool)))
                 (incf bytes size)
                 (when (or (= (query-row-spool-count spool) 1000) (>= bytes 65535))
                   (flush)
                   (discard-query-row-spool spool)
                   (setf spool (make-compact-query-row-spool) bytes 0))))
        (funcall produce #'save-row t)
        (flush)))))

(defun copy-indexed-rows (table node xid indexes produce)
  "The INSERT publisher may replay a pending prefix on a source error.
Feed it only complete COPY groups, after per-row checks succeed."
  (let ((columns (pg-class-columns table)) (count 0))
    (flet ((prepare (row index)
             (declare (ignore index))
             (check-not-null row columns)
             row)
           (publish (spool)
             (incf count
                   (call-with-inline-insert-batches
                    table node xid indexes nil
                    (lambda (emit)
                      (map-query-row-spool spool (lambda (row index)
                                                   (declare (ignore index))
                                                   (funcall emit row))))))))
      (map-copy-groups produce #'prepare #'publish))
    count))

(defun copy-checked-rows (table child-probes produce)
  "Route and check each physical row before saving it. Keep partition
handles outside the spill file. Volatile defaults, except nextval, need
single-row insertion because they can observe previously inserted rows."
  (let ((targets (when *partition-routing* (make-array 1000)))
        (references nil)
        (count 0))
    (labels ((prepare (row index)
               (multiple-value-bind (destination target physical) (checked-insert-target table row)
                 (declare (ignore destination))
                 (when targets (setf (svref targets index) target))
                 physical))
             (insert-row (physical index)
               (let* ((target (and targets (svref targets index)))
                      (destination (if target (partition-target-table target) table)))
                 (multiple-value-bind (block off) (insert-dml-row destination physical nil)
                   (when target (incf (partition-target-inserted target)))
                   (when child-probes
                     (let ((row (partition-parent-row (and target (partition-target-slots target)) physical))
                           (tid (list block off (backend-command-id *backend*))))
                       (setf references (nconc (lock-foreign-key-child-references table child-probes row tid)
                                               references)))))
                 (incf count))))
      (if (loop for expression being the hash-values of *dml-column-defaults*
                  thereis (analyzed-expression-volatile-p expression :except-nextval t))
          (funcall produce (lambda (row) (insert-row (prepare row 0) 0)))
          (map-copy-groups produce #'prepare
                           (lambda (spool) (map-query-row-spool spool #'insert-row)))))
    (check-foreign-key-child-references table references)
    count))

(defun validate-copy-binary-types (types from-p)
  "Fail before entering COPY if a column has no binary receiver or sender."
  (dolist (type types)
    (when (member type '(:aclitem :aclitem-array))
      (if from-p (report-missing-aclitem-binary-input) (report-missing-aclitem-binary-output)))
    (unless (if from-p (extended-binary-format type) (extended-binary-output-format type))
      (ereport "0A000" "unsupported binary COPY type ~a" type))))

(defun produce-copy-text-rows (stream columns attnums format emit sized-p)
  (let ((read-row (make-copy-input-reader columns attnums format)))
    (map-copy-data-rows
     stream format
     (lambda (bytes start end)
       (check-for-interrupts)
       (let ((row (funcall read-row bytes start end)))
         (if sized-p (funcall emit row (- end start)) (funcall emit row)))))))

(defun exec-copy-from-body (stream ast)
  "Import COPY rows under one command and validate references before reporting success."
  (multiple-value-bind (table columns attnums format binary-p) (copy-from-target stream ast)
    (let* ((default (getf (getf ast :options) :default))
           (prepared (prepare-dml-column-defaults
                      (list :dml-type :insert :copy-from-p t :table table :columns columns :attnums attnums
                            :copy-defaults-p default)
                      (list :type :insert)))
           (count 0))
      (call-with-dml-subqueries
       prepared
       (lambda (table node xid)
         (let ((child-probes (prepare-child-foreign-key-probes table)))
           (flet ((produce (emit &optional sized-p)
                    (if binary-p
                        (map-copy-binary-rows (lambda () (read-copy-in-frame stream)) columns attnums emit)
                        (produce-copy-text-rows stream columns attnums format emit sized-p))))
             (when binary-p
               (validate-copy-binary-types (loop for n in attnums collect (pg-column-type (aref columns (1- n)))) t))
             (send-copy-response stream #\G (length attnums) binary-p)
             ;; A complete row with no defaults or row effects can
             ;; use the INSERT publisher. It rechecks index readiness
             ;; under the writer leases before installing any tuples.
             (multiple-value-bind (eligible indexes)
                 (when (and (not default) (null child-probes) (null *partition-routing*)
                            (every #'inline-batch-column-p columns))
                   (inline-heap-insert-target-p prepared table xid t))
               (cond ((and eligible (null indexes))
                      (setf count (call-with-inline-insert-batches table node xid nil nil #'produce :bulk-p t)))
                     ((and eligible (every #'btree-index-p indexes))
                      (setf count (copy-indexed-rows table node xid indexes #'produce)))
                     (t (setf count (copy-checked-rows table child-probes #'produce))))))
           (if *partition-routing*
               (note-partition-changes *partition-routing*)
               (note-maintenance-changes node count 0 0)))))
      count)))

(defun exec-copy-from (stream ast)
  (with-dml-plan-retry
    (call-with-maintenance-statement (lambda () (exec-copy-from-body stream ast)))))

(defun copy-send-query-rows (stream plan relations targets format)
  "Batch only complete CopyData frames. Preserve per-row framing and
drain the batch before a notice, an error or an oversized row."
  (let* ((kind (when format (copy-format-kind format)))
         (binary (when (eq kind :binary) (make-array (length targets) :initial-element 1)))
         (json-p (eq kind :json))
         (array-p (and json-p (copy-format-force-array-p format)))
         (fields (when json-p (prepare-copy-json-fields targets)))
         (bare-p (and format (copy-bare-integers-p format)))
         ;; Binary COPY can pack large text and bytea directly up to the
         ;; ordinary DataRow preflight cache limit.
         (buffer (if binary
                     (make-array +data-row-cache-limit+ :element-type '(unsigned-byte 8))
                     (select-data-row-buffer)))
         (*select-data-row-buffer-in-use-p* t)
         (output (make-payload)) (scratch nil) (count 0))
    (cond (array-p (copy-write-frame stream #\d #(91 10) :flush nil))
          ((and format (plusp (copy-format-header format)))
           (copy-delimited-row (coerce (copy-format-names format) 'vector) targets output format t)
           (copy-write-frame stream #\d output :flush nil)))
    (with-frontend-frame-batch (stream buffer used drain)
      (labels ((receive-text (page begin end)
                 ;; The page can leave the buffer pool before the row callback.
                 (setf scratch (index-key-buffer (- end begin) scratch))
                 (replace scratch page :start2 begin :end2 end))
               (send-text (row)
                 (cond (json-p (copy-json-row row fields output array-p (zerop count)))
                       (format (copy-delimited-row row targets output format nil bare-p))
                       (t (copy-text-row row targets output)))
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
               (send-binary (row)
                 (let* ((*select-result-formats* binary)
                        (first (zerop count))
                        (end (encode-copy-binary-frame row targets buffer used first)))
                   (when (and (not end) (plusp used))
                     (drain nil)
                     (setf end (encode-copy-binary-frame row targets buffer 0 first)))
                   (if end
                       (setf used end)
                       (send-preflighted-row stream row targets nil (if first +copy-binary-header+ #())))))
               (send-row (row)
                 (check-for-interrupts)
                 (unless (backend-frontend-output-suppressed-p stream)
                   (if binary (send-binary row) (send-text row)))
                 (incf count)))
        (map-query-plan-rows plan relations #'send-row :borrow-row-values-p t
                                                       :wire-text-receiver (unless json-p #'receive-text))))
    (cond (binary (send-copy-binary-trailer stream count))
          (array-p (copy-write-frame stream #\d #(93 10) :flush nil)))
    count))

(defun exec-copy-to (stream ast)
  "Stream a SELECT plan's snapshot in the requested COPY format."
  ;; COPY opens the current hierarchy using the utility statement's
  ;; original snapshot, even after it waited for a new leaf to commit.
  (with-partition-plan-retry (check)
    (let* ((table (when (getf ast :table) (copy-table-attributes ast)))
           (plan (plan-select-query (getf ast :query)))
           (prepared (query-plan-prepared plan))
           (targets (getf prepared :targets))
           (source (when table (getf prepared :table))))
      (flet ((copy-plan (registered)
               ;; Reject a concurrent name replacement before CopyOutResponse.
               ;; A query COPY can project system columns or repeat a label.
               (when table
                 (unless (and source (eql (pg-class-oid table) (pg-class-oid source)))
                   (ereport "55000" "relation referenced by COPY statement has changed"))
                 (when (and (getf ast :columns) (not (eq table source)))
                   (copy-column-attnums (getf ast :columns) source)))
               (let* ((options (getf ast :options))
                      (format (when options
                                (prepare-copy-format options
                                                     (loop for target in targets collect (getf target :name))
                                                     :table source)))
                      (kind (when format (copy-format-kind format))))
                 (when (eq kind :binary)
                   (validate-copy-binary-types (loop for target in targets collect (getf target :type)) nil))
                 (send-copy-response stream #\H (if (eq kind :json) 1 (length targets)) (eq kind :binary))
                 (logical-test-failpoint
                  :after-copy-out-response
                  (let ((source (getf (getf ast :query) :from)))
                    (when (sql-relation-name-p source) (sql-relation-name-name source))))
                 (copy-send-query-rows stream plan registered targets format))))
        (prog1 (call-with-admitted-select-plan plan #'copy-plan :partition-check #'check)
          (copy-write-frame stream #\c #()))))))
