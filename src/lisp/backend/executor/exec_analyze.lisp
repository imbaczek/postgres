;;;; exec_analyze.lisp -- ANALYZE command entry point.

(in-package #:pg)

(defun publish-analyze-statistics (table statistics pages visible frozen)
  "Publish the completed sample only if TABLE still names the current relation.
The catalog save precedes the activity reset, so a failed save leaves the change count intact."
  (with-write-catalog-locks
    (check-analyze-interrupts)
    (ensure-current-table table)
    (save-maintenance-fields-under-lock table
      (pg-class-statistics statistics)
      (pg-class-partition-autoanalyze-pending-p nil)
      (pg-class-vacuum-page-estimate
       (when (plusp pages)
         (list (pg-class-relfilenode table) (/ (- pages frozen) pages)
               frozen visible pages)))
      (pg-class-partition-has-children-hint
       (if (pg-class-partitioning table)
           (plusp (length (partition-descriptor-ranges (pg-class-partitioning table))))
           (pg-class-partition-has-children-hint table)))))
  (values))

(defun analyze-locked-relation (table node &optional automatic-p)
  "Sample under the heap maintenance gate, leaving activity intact on failure."
  (let ((start (postgres-current-timestamp)))
    (multiple-value-bind (statistics pages)
        (analyze-table-statistics table node *current-snapshot*)
      (multiple-value-bind (visible frozen) (visibilitymap-count node pages)
        (when automatic-p (wal-test-pause :before-autoanalyze-publish))
        (check-analyze-interrupts)
        (publish-analyze-statistics table statistics pages visible frozen)
        (report-analyze-after-maintenance-save table node automatic-p start)))))

(defun call-with-analyze-lock (node function &key automatic-stop-p)
  "Serialize samples under the heap maintenance gate. Only the automatic
worker skips busy heaps and yields to a waiter after deadlock_timeout."
  (if (transaction-held-relation-lock-p node *backend*)
      (funcall function)
      (with-relation-maintenance-locks
          ((list node) :kind (if automatic-stop-p :autoanalyze :analyze)
                       :skip-busy-p automatic-stop-p :token token)
        (let ((*autoanalyze-stop-requested-p*
                (when automatic-stop-p
                  (lambda ()
                    (or (funcall automatic-stop-p)
                        (relation-gate-token-cancel-requested-p token))))))
          (funcall function)))))

(defun analyze-relation (table)
  (let ((node (pg-class-relfilenode table)))
    (call-with-analyze-lock
     node
     (lambda ()
       (let ((current (with-catalog-read-lock
                        (check-manual-maintenance-permission (admitted-partition-table table))
                        (admitted-partition-table table))))
         (with-registered-table (current registered-node xid :read)
           (analyze-locked-relation current registered-node)))))))

(defun partition-analyze-capture (oid)
  "Capture one catalog generation and all heap/TOAST reader identities."
  (with-catalog-read-lock
    (let ((parent (find-table-by-oid oid)))
      (when (and parent (pg-class-partitioning parent))
        (check-manual-maintenance-permission parent)
        (let* ((children (partition-children parent))
               (dependencies (mapcar #'capture-maintenance-owner children))
               (readers (loop for child in children
                              for toast = (pg-class-toast child)
                              append (cons (pg-class-relfilenode child)
                                           (toast-storage-nodes toast))))
               (gates (remove-duplicates
                       (remove-if (lambda (node)
                                    (transaction-held-relation-lock-p node *backend*))
                                  (append (partition-ddl-nodes parent) readers))
                       :test #'=)))
          (values parent children gates readers dependencies))))))

(defun partition-analyze-capture-current-p (parent children dependencies)
  "Check every captured descriptor and storage owner after an admission wait."
  (and (eq parent (lookup-table-by-name (pg-class-name parent)))
       (every (lambda (child)
                (eq child (lookup-table-by-name (pg-class-name child))))
              children)
       (every #'maintenance-owner-token-current-p dependencies)))

(defun partition-parent-analyze-needed-p (parent children)
  "Honor a pending clear when the same empty parent appears twice in one batch."
  (or children
      (let* ((target (and *maintenance-field-batch*
                          (gethash parent
                                   (maintenance-field-batch-targets *maintenance-field-batch*))))
             (change (and target
                          (gethash 'pg-class-partition-has-children-hint
                                   (maintenance-field-target-fields target)))))
        (if (and change (maintenance-field-target-current-p target))
            (maintenance-field-change-new change)
            (pg-class-partition-has-children-hint parent)))))

(defun analyze-partitioned-relation (original)
  "Publish inherited statistics while holding the parent's DDL identities.
The parent has no storage; each leaf's physical and TOAST readers stay
registered until its sample has been decoded. Publication revalidates the
descriptor after those readers and maintenance gates are released."
  (loop repeat 16
        do (block retry
             (multiple-value-bind (parent children gates readers dependencies)
                 (partition-analyze-capture (pg-class-oid original))
               (unless parent (return-from analyze-partitioned-relation nil))
               (unless (with-catalog-read-lock
                         (partition-parent-analyze-needed-p parent children))
                 (return-from analyze-partitioned-relation nil))
               (wal-test-pause :after-partition-analyze-capture)
               (let ((checkpoint (capture-savepoint-relation-access *backend*)))
                 (unwind-protect
                      (with-relation-maintenance-locks (gates :kind :analyze)
                        (with-registered-relation-access
                            (registered xid :read) readers
                            (progn
                              (unless (partition-analyze-capture-current-p
                                       parent children dependencies)
                                (return-from retry))
                              (check-manual-maintenance-permission parent))
                          (unless (with-catalog-read-lock
                                    (partition-parent-analyze-needed-p parent children))
                            (return-from analyze-partitioned-relation nil))
                          (let* ((start (postgres-current-timestamp))
                                 (statistics (analyze-partitioned-table-statistics
                                              parent children *current-snapshot*)))
                            (let ((*maintenance-field-dependencies* dependencies))
                              (publish-analyze-statistics parent statistics 0 0 0)
                              (report-analyze-after-maintenance-save
                               parent (table-admission-node parent) nil start))
                            (return-from analyze-partitioned-relation nil))))
                   (restore-savepoint-relation-access *backend* checkpoint)))))
        finally (ereport "40001" "partition membership changed repeatedly during ANALYZE")))

(defun begin-maintenance-statement-snapshot (registration)
  "Pin a maintenance scan before gate acquisition. Index validation need
not wait for this snapshot because the scan reads the heap directly."
  (let ((*concurrent-index-snapshot-safe-p* t))
    (begin-statement-snapshot *backend* (backend-command-id *backend*) registration)))

(defun maintenance-permission-warning (operation name)
  (format nil "permission denied to ~a \"~a\", skipping it" operation name))

(defun resolve-maintenance-tables (ast operation)
  "Check each named and expanded target before requesting its relation gates.
Collect warnings here so that no client I/O occurs under catalog exclusion."
  (with-catalog-read-lock
    (multiple-value-bind (superuser-p inherited) (current-maintenance-role-closure)
      (let ((targets nil) (warnings nil))
        (flet ((consider (table)
                 (if (maintenance-role-authorized-p table superuser-p inherited)
                     (push table targets)
                     (push (maintenance-permission-warning operation (pg-class-name table))
                           warnings))))
          (loop for reference in (cons (getf ast :table) (getf ast :other-tables))
                for only-p in (getf ast :only-flags)
                for table = (resolve-table-or-error reference t)
                do (consider table)
                   (when (pg-class-partitioning table)
                     (cond ((not only-p) (mapc #'consider (partition-children table)))
                           ((eq (getf ast :type) :vacuum)
                            (push (format nil "VACUUM ONLY of partitioned table ~s has no effect"
                                          (pg-class-name table)) warnings))))))
        (values (nreverse targets) (nreverse warnings))))))

(defun map-maintenance-targets (stream ast function)
  "Process each authorized target, skipping a concurrent revocation.
FULL publishes rewritten storage separately for each relation."
  (let ((operation (if (eq (getf ast :type) :vacuum) "vacuum" "analyze")))
    (multiple-value-bind (targets warnings) (resolve-maintenance-tables ast operation)
      (dolist (message warnings) (send-notice stream message "WARNING"))
      (flet ((apply-targets ()
               (dolist (table targets)
                 (handler-case (funcall function table)
                   (maintenance-permission-lost ()
                     (send-notice stream (maintenance-permission-warning operation (pg-class-name table))
                                  "WARNING"))))))
        (if (getf ast :full-p)
            (apply-targets)
            (with-maintenance-field-batch (apply-targets)))))))

(defun current-maintenance-table (original)
  "Refresh the descriptor by identity after an earlier target or concurrent DDL."
  (with-catalog-read-lock
    (let ((current (lookup-table-by-name (pg-class-name original)))
          (oid (pg-class-oid original)))
      (let ((resolved (if (and current (= (pg-class-oid current) oid))
                          current (find-table-by-oid oid))))
        (when resolved (check-manual-maintenance-permission resolved))
        resolved))))

(defun warn-vanished-maintenance-table (stream original operation)
  (send-notice stream
               (format nil "skipping ~a of \"~a\" --- relation no longer exists"
                       operation (pg-class-name original))
               "WARNING" "42P01"))

(defun exec-analyze (stream ast)
  (map-maintenance-targets
   stream ast
   (lambda (original)
     (let ((table (current-maintenance-table original)))
       (cond ((null table) (warn-vanished-maintenance-table stream original "analyze"))
             ((pg-class-partitioning table) (analyze-partitioned-relation table))
             (t (analyze-relation table))))))
  (send-command-complete stream "ANALYZE"))
