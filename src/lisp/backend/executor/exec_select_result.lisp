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
