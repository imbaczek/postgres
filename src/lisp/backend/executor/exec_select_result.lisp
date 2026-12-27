;;;; exec_select_result.lisp -- Result shape validation and SELECT execution.

(in-package #:pg)

(defun select-result-column-signature (column)
  (list (result-column-name column) (result-column-table-oid column)
        (result-column-attnum column) (result-column-type-oid column)
        (result-column-typlen column) (result-column-typmod column)))

(defun check-result-column-shape (columns expected)
  "Reject a changed portal descriptor before executing its query.
Compare the advertised column shape, independently of result format codes."
  (unless (equal (mapcar #'select-result-column-signature columns)
                 (mapcar #'select-result-column-signature expected))
    (ereport "0A000" "cached plan must not change result type"))
  columns)

(defun prepare-select-result (ast &optional prepared)
  "Plan AST or its analyzed query and derive the final wire descriptor."
  (let* ((plan (plan-prepared-select (or prepared (prepare-select ast))
                                     :physical-only-p (not (or *query-plan-instrumentation-p*
                                                               *explain-estimates-p*))))
         (targets (getf (query-plan-prepared plan) :targets)))
    (values plan targets (mapcar #'target->result-column targets))))

(defun exec-perform (ast)
  "Execute a SELECT for effects and return FOUND and the processed row count."
  (multiple-value-bind (store toplevel) (statement-tracking-store)
    (with-partition-plan-retry (check)
      (multiple-value-bind (plan observation)
          (if store
              (with-statement-planning ((prepared (prepare-select ast))
                                        (query-id (statement-select-fingerprint prepared))
                                        ((plan) (plan-prepared-select prepared))
                                        ticks (statement-track-planning-p))
                (values plan (begin-planned-statement-observation
                              store toplevel query-id ticks (getf ast :normalized-statement-text))))
              (plan-select-query ast))
        (let ((rows 0))
          (flet ((discard-row (row)
                   (declare (ignore row))
                   (check-for-interrupts)
                   (incf rows)
                   nil))
            (call-with-statement-execution-slice
             observation
             (lambda ()
               (call-with-admitted-select-plan
                plan (lambda (registered)
                       (map-query-plan-rows plan registered #'discard-row))
                :partition-check #'check :execution-snapshot-p *fresh-routine-statement-p*))))
          (when observation
            (setf (statement-observation-rows observation) rows)
            (finish-statement-observation observation :success))
          (values (plusp rows) rows))))))

(defun copy-write-frame (stream type payload &key (flush t))
  "A partially transmitted COPY frame must close rather than interleave an error."
  (let ((complete nil))
    (unwind-protect
         (prog1 (write-message stream type payload :flush flush) (setf complete t))
      (unless complete (ignore-errors (close stream :abort t))))))

(defun copy-text-field (text output)
  "Append a text COPY field to an octet payload.
Escape control bytes and backslashes, preserving all other bytes unchanged."
  (if (null text)
      (payload-push output (string->bytes "\\N"))
      (loop for code across (if (stringp text) (string->bytes text) text)
            for escaped = (case code
                            (8 98) (9 116) (10 110) (11 118) (12 102) (13 114) (92 92))
            do (when (zerop code) (ereport "22021" "COPY text cannot contain a zero byte"))
               (when escaped (payload-push-byte output 92))
               (payload-push-byte output (or escaped code)))))

(defun try-store-copy-field (value type output)
  "Use the DataRow encoders when the current COPY buffer has space.
DataRow text needs no quoting. COPY must check the encoded span before
publishing it, falling back to COPY-TEXT-FIELD for escapes and NUL."
  (let* ((buffer (sb-ext:array-storage-vector output))
         (start (fill-pointer output))
         (limit (length buffer)))
    (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
             (type fixnum start limit)
             (optimize (speed 3)))
    (cond
      ((and (member type '(:int2 :int4 :int8)) (typep value '(signed-byte 64)))
       (let ((end (+ start (wire-integer-size value))))
         (when (<= end limit)
           (store-wire-integer value buffer end)
           (setf (fill-pointer output) end))))
      ((member type '(:text :varchar))
       (let ((end (cond ((stringp value)
                         (try-copy-utf8-string-to-octets value buffer start limit))
                        ((and (typep value '(simple-array (unsigned-byte 8) (*)))
                              (<= (+ start (length value)) limit))
                         (replace buffer value :start1 start)
                         (+ start (length value))))))
         (when (and end
                    ;; The escape cases in COPY-TEXT-FIELD plus the forbidden zero byte.
                    (loop for index fixnum from start below end
                          for code = (aref buffer index)
                          never (or (zerop code) (<= 8 code 13) (= code 92))))
           (setf (fill-pointer output) end)))))))

(defun copy-text-row (values targets output)
  "Reuse the statement's octet buffer for one complete text COPY row."
  (setf (fill-pointer output) 0)
  (loop for value across values for target in targets for index from 0
        do (when (plusp index) (payload-push-byte output 9))
           (let ((type (getf target :type)))
             (unless (try-store-copy-field value type output)
               (copy-text-field (if (and (member type '(:text :varchar))
                                         (typep value '(vector (unsigned-byte 8))))
                                    value (value->text value type)) output))))
  (payload-push-byte output 10)
  output)

(defun send-copy-out-response (stream column-count)
  (let ((payload (make-payload)))
    (payload-push-byte payload 0)
    (payload-push-u16 payload column-count)
    (dotimes (index column-count) (payload-push-u16 payload 0))
    (copy-write-frame stream #\H payload)))

(defun send-copy-in-response (stream column-count)
  (let ((payload (make-payload)))
    (payload-push-byte payload 0)
    (payload-push-u16 payload column-count)
    (dotimes (index column-count) (payload-push-u16 payload 0))
    (copy-write-frame stream #\G payload)))
