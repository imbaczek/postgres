;;;; exec_analyze.lisp -- ANALYZE command entry point.

(in-package #:pg)

(defun publish-analyze-statistics (table statistics pages visible frozen)
  (with-write-catalog-locks
    (ensure-current-table table)
    (let* ((previous (pg-class-statistics table))
           (previous-estimate (pg-class-vacuum-page-estimate table))
           (node (pg-class-relfilenode table))
           (estimate (and (eql (first previous-estimate) node) previous-estimate))
           (observed-pages (max pages (or (fifth estimate) 0))))
      (call-with-catalog-durability-rollback-under-lock
       (lambda ()
         (setf (pg-class-statistics table) previous
               (pg-class-vacuum-page-estimate table) previous-estimate))
       (lambda ()
         (setf (pg-class-statistics table) statistics
               (pg-class-vacuum-page-estimate table)
               (when (plusp observed-pages)
                 (list node (/ (- observed-pages frozen) observed-pages)
                       frozen visible observed-pages)))
         (save-catalog)))))
  (values))

(defun analyze-registered-relation (table relfilenode)
  "Sample a relation whose reader registration protects its heap and columns."
  (multiple-value-bind (statistics pages)
      (analyze-table-statistics table relfilenode *current-snapshot*)
    (multiple-value-bind (visible frozen) (visibilitymap-count relfilenode pages)
      (publish-analyze-statistics table statistics pages visible frozen))))

(defun analyze-relation (table)
  (with-registered-table (table relfilenode xid :read)
    (analyze-registered-relation table relfilenode)))

(defun resolve-maintenance-tables (ast)
  "Validate every named target before publishing any maintenance changes."
  (with-write-lock
    (loop for reference in (cons (getf ast :table) (getf ast :other-tables))
          collect (resolve-table-or-error reference))))

(defun current-maintenance-table (original)
  "Refresh the descriptor by identity after an earlier target or concurrent DDL."
  (with-write-lock
    (let ((current (lookup-table-by-name (pg-class-name original)))
          (oid (pg-class-oid original)))
      (if (and current (= (pg-class-oid current) oid))
          current
          (find-table-by-oid oid)))))

(defun warn-vanished-maintenance-table (stream original operation)
  (send-notice stream
               (format nil "skipping ~a of \"~a\" --- relation no longer exists"
                       operation (pg-class-name original))
               "WARNING" "42P01"))

(defun exec-analyze (stream ast)
  (dolist (original (resolve-maintenance-tables ast))
    (let ((table (current-maintenance-table original)))
      (if table
          (analyze-relation table)
          (warn-vanished-maintenance-table stream original "analyze"))))
  (send-command-complete stream "ANALYZE"))
