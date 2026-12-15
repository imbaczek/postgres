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
  (let* ((plan (if prepared (plan-prepared-select prepared) (plan-select-query ast)))
         (targets (getf (query-plan-prepared plan) :targets)))
    (values plan targets (mapcar #'target->result-column targets))))

(defun exec-perform (ast)
  "Execute a SELECT for effects and return FOUND and the processed row count."
  (multiple-value-bind (store toplevel) (statement-tracking-store)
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
                     (map-query-plan-rows plan registered #'discard-row))))))
        (when observation
          (setf (statement-observation-rows observation) rows)
          (finish-statement-observation observation :success))
        (values (plusp rows) rows)))))

(defun copy-write-frame (stream type payload)
  "A partially transmitted COPY frame must close rather than interleave an error."
  (let ((complete nil))
    (unwind-protect
         (prog1 (write-message stream type payload) (setf complete t))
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

(defun copy-text-row (values targets)
  "Build a COPY row as bytes so raw text does not pass through character encoding."
  (let ((output (make-payload)))
    (loop for value across values for target in targets for index from 0
          do (when (plusp index) (payload-push-byte output 9))
             (copy-text-field (value->text value (getf target :type)) output))
    (payload-push-byte output 10)
    output))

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
