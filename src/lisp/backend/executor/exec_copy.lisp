;;;; exec_copy.lisp -- COPY input parsing and streamed COPY execution.

(in-package #:pg)

(defun copy-field-string (bytes start end)
  "Decode an owned string directly from a COPY frame or an escape buffer."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end))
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
    (if (and (>= (- end start) 64) (not (position 92 bytes :start start :end end)))
        (loop for tab = (position 9 bytes :start start :end end)
              while tab
              do (push (copy-field-string bytes start tab) fields)
                 (setf start (1+ tab)))
        (loop for offset from start below end
              for byte = (aref bytes offset)
              do (cond (escaped-p (setf escaped-p nil))
                       ((= byte 92) (setf escaped-p t escapes-p t))
                       ((= byte 9)
                        (push (decode-copy-text-field bytes start offset escapes-p) fields)
                        (setf start (1+ offset) escapes-p nil)))))
    (push (decode-copy-text-field bytes start end escapes-p) fields)
    (when (> (length fields) column-count)
      (ereport "22P04" "COPY expected ~d fields, got ~d" column-count (length fields)))
    (nreverse fields)))

(defun send-copy-command-complete (stream count)
  (send-command-complete stream "COPY" count))

(defun map-copy-in-text-rows (stream function)
  "Pass the byte span of each complete text row to FUNCTION. The span
excludes the terminator and is valid only during the call. Buffer only a
partial row across frames, including a CR until the next byte disambiguates CRLF."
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
                 (when (and line-ending (not (eq terminator line-ending)))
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
               (funcall function bytes start end))
             (consume-frame (bytes)
               (declare (type (simple-array (unsigned-byte 8) (*)) bytes))
               ;; Use vector searches inside a frame. CopyReadLineText's
               ;; scalar path decides errors as soon as the offending byte
               ;; arrives. Do not fetch a later message to fill a SIMD word.
               ;; After an escape, marker or pending CR, inspect the next byte.
               (let ((start 0) (end (length bytes)))
                 (flet ((next (byte pos) (or (position byte bytes :start pos) end)))
                   (loop with lf = (next 10 0)
                         with cr = (next 13 0)
                         with escape = (next 92 0)
                         for from = 0 then (1+ i)
                         for i = (if (or pending-cr-p escaped-p marker-in-line-p) from (min lf cr escape))
                         for byte = (when (< i end) (aref bytes i))
                         until (or end-marker-p (= i end))
                         do (case byte
                              (10 (setf lf (next 10 (1+ i))))
                              (13 (setf cr (next 13 (1+ i))))
                              (92 (setf escape (next 92 (1+ i)))))
                            (when pending-cr-p
                              (setf pending-cr-p nil)
                              (let ((lf-p (= byte 10)))
                                (consume-line bytes start start (if lf-p :crlf :cr))
                                (when end-marker-p (return))
                                (when lf-p (setf start (1+ i)))))
                            (when (>= i start)
                              (cond (escaped-p
                                     (setf escaped-p nil)
                                     (when (= byte 46) (setf marker-in-line-p t)))
                                    ((and marker-in-line-p (/= byte 13) (/= byte 10))
                                     (ereport "22P04" "end-of-copy marker is not alone on its line"))
                                    ((= byte 92) (setf escaped-p t))
                                    ((= byte 13)
                                     ;; In CR mode coerce this row before any
                                     ;; following LF. In LF mode the CR alone
                                     ;; is already a format error.
                                     (if (member line-ending '(:cr :lf))
                                         (consume-line bytes start i :cr)
                                         (progn (buffer-span bytes start i)
                                                (setf pending-cr-p t)))
                                     (setf start (1+ i)))
                                    ((= byte 10)
                                     (consume-line bytes start i :lf)
                                     (setf start (1+ i)))))))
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
                     (coerce-dml-assignment-value value :text (pg-column-type column)
                                                  (pg-column-typmod column) t)))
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

(defun make-copy-input-reader (columns attnums)
  "Return an owned row and, for conversions that can expand, the source
fields needed for bounded indexed buffering."
  (let ((width (length attnums))
        (plain-p (and attnums (complete-insert-target-p attnums columns)
                      (every (lambda (column)
                               (member (pg-column-type column) '(:int2 :int4 :int8 :text :varchar)))
                             columns))))
    (lambda (bytes start end)
      (let ((row (and plain-p (plain-copy-input-row bytes start end columns))))
        (if row
            (values row nil)
            (let ((fields (decode-copy-text-row bytes start end width)))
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
           (flet ((produce (emit &optional sized-p)
                    (let ((read-row (make-copy-input-reader columns attnums)))
                      (map-copy-in-text-rows
                       stream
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
             (send-copy-in-response stream (length attnums))
             ;; A complete row with no defaults or row effects can
             ;; use the INSERT publisher. It rechecks index readiness
             ;; under the writer leases before installing any tuples.
             (multiple-value-bind (eligible indexes)
                 (when (and (null child-probes) (null *partition-routing*)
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
