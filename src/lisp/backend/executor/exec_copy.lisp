;;;; exec_copy.lisp -- COPY input parsing and streamed COPY execution.

(in-package #:pg)

(defun copy-field-string (bytes start end)
  "Decode an owned string directly from a COPY frame or an escape buffer."
  (when (position 0 bytes :start start :end end)
    (ereport "22021" "null byte in COPY field"))
  (handler-case (bytes->string bytes :start start :end end :compact-ascii-p t)
    (sb-int:character-decoding-error ()
      (ereport "22021" "invalid UTF-8 in COPY field"))))

(defun decode-copy-text-field (bytes start end escapes-p)
  "Only fields containing a backslash require an unescape buffer."
  (unless escapes-p (return-from decode-copy-text-field (copy-field-string bytes start end)))
  (when (and (= (- end start) 2) (= (aref bytes start) 92) (= (aref bytes (1+ start)) 78))
    (return-from decode-copy-text-field +null+))
  (let ((output (make-array (- end start) :element-type '(unsigned-byte 8) :fill-pointer 0)))
    (labels ((digit (byte radix)
               (digit-char-p (code-char byte) radix))
             (numeric-escape (offset radix limit)
               (loop with number = 0
                     repeat limit
                     for value = (and (< offset end) (digit (aref bytes offset) radix))
                     while value
                     do (setf number (+ (* number radix) value))
                        (incf offset)
                     finally (return (values (logand number 255) offset)))))
      (loop with offset = start
            for byte = (and (< offset end) (aref bytes offset))
            while byte
            do (incf offset)
               (when (and (= byte 92) (< offset end))
                 (setf byte (aref bytes offset))
                 (cond ((digit byte 8)
                        (multiple-value-setq (byte offset) (numeric-escape offset 8 3)))
                       ((and (= byte 120) (< (1+ offset) end)
                             (digit (aref bytes (1+ offset)) 16))
                        (multiple-value-setq (byte offset) (numeric-escape (1+ offset) 16 2)))
                       (t
                        (incf offset)
                        (setf byte (case byte
                                     (98 8) (102 12) (110 10) (114 13) (116 9) (118 11)
                                     (otherwise byte))))))
               (vector-push byte output)))
    (copy-field-string (sb-ext:array-storage-vector output) 0 (length output))))

(defun decode-copy-text-row (bytes start end column-count)
  "Split unescaped tabs before decoding fields so an escaped tab stays in its field."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes) (type fixnum start end))
  (when (and (zerop column-count) (= start end))
    (return-from decode-copy-text-row nil))
  (let ((escaped-p nil) (escapes-p nil) (fields nil))
    (loop for offset from start below end
          for byte = (aref bytes offset)
          do (cond (escaped-p (setf escaped-p nil))
                   ((= byte 92) (setf escaped-p t escapes-p t))
                   ((= byte 9)
                    (push (decode-copy-text-field bytes start offset escapes-p) fields)
                    (setf start (1+ offset) escapes-p nil))))
    (push (decode-copy-text-field bytes start end escapes-p) fields)
    (unless (= (length fields) column-count)
      (ereport "22P04" "COPY expected ~d fields, got ~d" column-count (length fields)))
    (nreverse fields)))

(defun send-copy-command-complete (stream count)
  (send-command-complete stream "COPY" count))

(defun map-copy-in-text-rows (stream column-count function)
  "Decode complete text rows from CopyData spans. Buffer only a partial
row across frames, including a CR until the next byte disambiguates CRLF."
  (let ((line (make-payload))
        (escaped-p nil)
        (pending-cr-p nil)
        (line-ending nil)
        (marker-in-line-p nil)
        (end-marker-p nil))
    (labels ((buffer-span (bytes start end)
               (when (> (+ (length line) (- end start)) +max-query-message-size+)
                 (ereport "54000" "COPY row exceeds the size limit"))
               (loop for i from start below end do (vector-push-extend (aref bytes i) line)))
             (consume-line (bytes start end terminator)
               (when marker-in-line-p
                 ;; CopyReadLineText accepts only an unescaped marker alone
                 ;; on a terminated line. In CR mode a following LF already
                 ;; lies beyond that terminator and is discarded with the rest.
                 (unless (and terminator (= (+ (length line) (- end start)) 2))
                   (ereport "22P04" "end-of-copy marker is not alone on its line"))
                 (when (and line-ending (not (eq terminator line-ending))
                            (not (and (eq line-ending :cr) (eq terminator :crlf))))
                   (ereport "22P04" "end-of-copy marker does not match previous newline style"))
                 (setf end-marker-p t (fill-pointer line) 0)
                 (return-from consume-line))
               (when terminator
                 (when (and line-ending (not (eq terminator line-ending)))
                   (ereport "22P04" "inconsistent line endings in COPY data"))
                 (setf line-ending terminator))
               (when (plusp (length line))
                 (buffer-span bytes start end)
                 (setf bytes (sb-ext:array-storage-vector line) start 0 end (length line)
                       (fill-pointer line) 0))
               (funcall function (decode-copy-text-row bytes start end column-count)))
             (consume-frame (bytes)
               (declare (type (simple-array (unsigned-byte 8) (*)) bytes))
               (let ((start 0))
                 (loop for i below (length bytes)
                       for byte = (aref bytes i)
                       until end-marker-p
                       do (when pending-cr-p
                            (setf pending-cr-p nil)
                            (let ((lf-p (= byte 10)))
                              (consume-line bytes start start (if lf-p :crlf :cr))
                              (when end-marker-p (return))
                              (when lf-p (setf start (1+ i)))))
                          (when (>= i start)
                            (cond (escaped-p
                                   (setf escaped-p nil)
                                   (when (= byte 46) (setf marker-in-line-p t)))
                                  ((= byte 92) (setf escaped-p t))
                                  ((= byte 13)
                                   (buffer-span bytes start i)
                                   (setf pending-cr-p t start (1+ i)))
                                  ((= byte 10)
                                   (consume-line bytes start i :lf)
                                   (setf start (1+ i))))))
                 (unless end-marker-p (buffer-span bytes start (length bytes))))))
      (loop
        (check-for-interrupts)
        (multiple-value-bind (type length payload) (read-message-frame stream)
          (unless type (ereport-fatal "08006" "connection ended during COPY"))
          (validate-frontend-frame type length payload)
          (case (code-char type)
            (#\d (consume-frame payload))
            (#\c
             (unless (zerop (length payload)) (malformed-protocol-message "CopyDone has a payload"))
             (when (or pending-cr-p (plusp (length line)))
               (consume-line payload 0 0 (when pending-cr-p :cr)))
             (return))
            (#\f (ereport "57014" "COPY from stdin failed"))
            (#\X (ereport-fatal "08006" "connection terminated during COPY"))
            ((#\H #\S) nil)
            (otherwise (malformed-protocol-message "unexpected frontend message during COPY"))))))))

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
  "Coerce a text COPY row to the target types, applying omitted defaults in column order."
  (let ((row (make-array (length columns) :initial-element +null+)))
    (loop for column across columns for attnum from 1
          for supplied = (member attnum attnums)
          unless (or supplied (pg-column-dropped-p column))
            do (setf (aref row (1- attnum)) (coerce-dml-column-default column)))
    (loop for attnum in attnums for value in fields
          for column = (aref columns (1- attnum))
          do (setf (aref row (1- attnum))
                   (if (eq value +null+) +null+
                       (coerce-dml-assignment-value value :text (pg-column-type column)
                                                    (pg-column-typmod column) t))))
    row))

(defun exec-copy-from-body (stream ast)
  "Import text rows under one command and validate references before reporting success."
  (multiple-value-bind (table columns attnums) (copy-from-target ast)
    (let* ((prepared (prepare-dml-column-defaults
                      (list :dml-type :insert :copy-from-p t :table table :columns columns :attnums attnums)
                      (list :type :insert)))
           (references nil)
           (count 0))
      (call-with-dml-subqueries
       prepared
       (lambda (table node xid)
         (let ((child-probes (prepare-child-foreign-key-probes table)))
           (flet ((produce (emit)
                    (map-copy-in-text-rows
                     stream (length attnums)
                     (lambda (fields)
                       (check-for-interrupts)
                       (funcall emit (copy-input-row columns attnums fields)))))
                  (insert-row (row)
                    (multiple-value-bind (destination target physical) (checked-insert-target table row)
                      (multiple-value-bind (block off) (insert-dml-row destination physical nil)
                        (when target (incf (partition-target-inserted target)))
                        (when child-probes
                          (setf references (nconc (lock-foreign-key-child-references
                                                   table child-probes row (list block off (backend-command-id *backend*)))
                                                  references)))))
                    (incf count)))
             (send-copy-in-response stream (length attnums))
             ;; COPY has no SELECT projection. Only a complete, unindexed
             ;; heap without defaults to evaluate or row effects can batch.
             (if (and (null child-probes) (null *partition-routing*)
                      (every #'inline-batch-column-p columns)
                      (inline-heap-insert-target-p prepared table xid))
                 (setf count (call-with-inline-insert-batches table node xid nil nil #'produce))
                 (produce #'insert-row)))
           (check-foreign-key-child-references table references)
           (if *partition-routing*
               (note-partition-changes *partition-routing*)
               (note-maintenance-changes node count 0 0)))))
      count)))

(defun exec-copy-from (stream ast)
  (with-dml-plan-retry
    (call-with-maintenance-statement (lambda () (exec-copy-from-body stream ast)))))

(defun copy-send-query-rows (stream plan relations targets)
  "Batch complete CopyData frames while keeping one frame per row.
Encode separately so an error or notice cannot expose a partial field.
Rows larger than the batch use the ordinary COPY writer."
  (let ((buffer (make-array +select-data-row-buffer-size+ :element-type '(unsigned-byte 8)))
        (output (make-payload)) (scratch nil)
        (count 0))
    (with-frontend-frame-batch (stream buffer used drain)
      (flet ((receive-text (page begin end)
               ;; The page can leave the buffer pool before the row callback.
               (setf scratch (index-key-buffer (- end begin) scratch))
               (replace scratch page :start2 begin :end2 end))
             (send-row (row)
               (check-for-interrupts)
               (copy-text-row row targets output)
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

(defun exec-copy-to (stream ast)
  "Stream a SELECT plan's snapshot rows using C's default text COPY format."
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
               (send-copy-out-response stream (length targets))
               (let ((source (getf (getf ast :query) :from)))
                 (logical-test-failpoint
                  :after-copy-out-response
                  (when (sql-relation-name-p source) (sql-relation-name-name source))))
               (copy-send-query-rows stream plan registered targets)))
        (prog1 (call-with-admitted-select-plan plan #'copy-plan :partition-check #'check)
          (copy-write-frame stream #\c #()))))))
