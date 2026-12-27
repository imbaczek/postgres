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
       (let ((current (with-write-lock (admitted-partition-table table))))
         (with-registered-table (current registered-node xid :read)
           (analyze-locked-relation current registered-node)))))))

(defun partition-analyze-capture (oid)
  "Capture one catalog generation and all heap/TOAST reader identities."
  (with-catalog-read-lock
    (let ((parent (find-table-by-oid oid)))
      (when (and parent (pg-class-partitioning parent))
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
                            (unless (partition-analyze-capture-current-p
                                     parent children dependencies)
                              (return-from retry))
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

(defun forced-autoanalyze-target-p (database table node)
  "Check an attached request on the current heap incarnation under the counters lock."
  (let* ((entry (gethash node *maintenance-counters*))
         (request (and entry (maintenance-counters-force-analyze-target entry))))
    (and request
         (eql (first request) (database-oid database))
         (eql (second request) (pg-class-oid table))
         (eql (third request) node)
         (eql (fourth request) (pg-class-heap-generation table))
         (pg-class-partition-bound table)
         (getf (pg-class-autovacuum-options table) :autovacuum_enabled t))))

(defun request-forced-autoanalyze (child-oid)
  "Queue an attached, committed new leaf after its creating transaction ends.
  The request is keyed by its current heap incarnation and wakes P14's source."
  (when (autovacuum-enabled-p)
    (with-catalog-read-lock
      (let* ((database (current-database))
             (table (find-table-by-oid child-oid))
             (node (and table (pg-class-relfilenode table))))
        (when (and node (pg-class-partition-bound table)
                   (getf (pg-class-autovacuum-options table) :autovacuum_enabled t))
          (sb-thread:with-mutex (*maintenance-counters-lock*)
            (let ((entry (ensure-maintenance-counters-under-lock node)))
              (setf (maintenance-counters-force-analyze-target entry)
                    (list (database-oid database) child-oid node
                          (pg-class-heap-generation table))))))))
    (sb-thread:with-mutex (*maintenance-scheduler-lock*)
      (when *maintenance-scheduler*
        (sb-thread:signal-semaphore
         (maintenance-scheduler-wake *maintenance-scheduler*)))))
  (values))

(defun complete-forced-autoanalyze (database table node)
  (sb-thread:with-mutex (*maintenance-counters-lock*)
    (when (forced-autoanalyze-target-p database table node)
      (setf (maintenance-counters-force-analyze-target
             (gethash node *maintenance-counters*)) nil)))
  (values))

(defun autoanalyze-target-ready-p (database table node generation prior-rows definition-revision)
  "Recheck the captured heap, definition revision and activity after conditional admission."
  (with-catalog-read-lock
    (and (autovacuum-enabled-p)
         (maintenance-target-current-under-lock-p database table node generation definition-revision)
         (sb-thread:with-mutex (*maintenance-counters-lock*)
           (let ((entry (gethash node *maintenance-counters*)))
             (and entry (or (autoanalyze-score table entry prior-rows)
                            (forced-autoanalyze-target-p database table node))))))))

(defun begin-maintenance-statement-snapshot (registration)
  "Pin a maintenance scan before gate acquisition. Index validation need
not wait for this snapshot because the scan reads the heap directly."
  (let ((*concurrent-index-snapshot-safe-p* t))
    (begin-statement-snapshot *backend* (backend-command-id *backend*) registration)))

(defun run-autoanalyze-job (database table node generation stop-p prior-rows definition-revision)
  "Pin the statement horizon before taking the gate so wraparound can run first."
  (wal-test-pause :before-autoanalyze-lock)
  (when (funcall stop-p) (return-from run-autoanalyze-job :stopped))
  (let ((completed nil))
    (catch 'stop-autoanalyze
      (with-statement-snapshot (snapshot #'begin-maintenance-statement-snapshot)
        (call-with-analyze-lock
         node
         (lambda ()
           (when (autoanalyze-target-ready-p database table node generation prior-rows definition-revision)
             (check-analyze-interrupts)
             (analyze-locked-relation table node t)
             (setf completed t)))
         :automatic-stop-p stop-p)))
    (when completed
      (complete-forced-autoanalyze database table node))
    (if completed :completed :stale)))

(defun next-autoanalyze-job ()
  "Select one eligible user heap. Prefer the least recently attempted group,
then its highest score. Delay retries even when admission or sampling fails."
  (when (autovacuum-enabled-p)
    (let* ((now (get-internal-real-time))
           (earliest now) (best 0) database table candidate)
      (with-catalog-read-lock
        (sb-thread:with-mutex (*maintenance-counters-lock*)
          (loop for db being the hash-values of (catalog-databases *catalog*)
                do (loop for relation being the hash-values of (database-tables db)
                         for node = (pg-class-relfilenode relation)
                         for entry = (and node (gethash node *maintenance-counters*))
                         for retry = (and entry (maintenance-counters-analyze-retry-at entry))
                         for score = (and retry (<= retry earliest)
                                          (or (autoanalyze-score relation entry)
                                              (and (forced-autoanalyze-target-p
                                                    db relation node)
                                                   1.0d0)))
                         do (when (and entry
                                       (maintenance-counters-force-analyze-target entry)
                                       (not (forced-autoanalyze-target-p db relation node)))
                              (setf (maintenance-counters-force-analyze-target entry) nil))
                         when (and score (or (< retry earliest) (> score best)))
                           do (setf database db table relation candidate entry
                                    earliest retry best score)))
          (when candidate
            (setf (maintenance-counters-analyze-retry-at candidate)
                  (+ now +maintenance-retry-delay+))
            (let* ((node (pg-class-relfilenode table))
                   (key (autovacuum-job-key database table node :heap))
                   (job (list database table node key)))
              (values database table node (fourth key)
                      (lambda (stop-p)
                        (perform-automatic-maintenance
                         job *maintenance-vacuum-retry-after* stop-p
                         :autoanalyze))))))))))

(register-maintenance-job-source :autoanalyze #'next-autoanalyze-job)

(defun resolve-maintenance-tables (ast)
  "Validate targets and return named ONLY parents separately for VACUUM warnings."
  (with-write-lock
    (let ((targets nil)
          (only-partitions nil))
      (loop for reference in (cons (getf ast :table) (getf ast :other-tables))
            for only-p in (getf ast :only-flags)
            for table = (resolve-table-or-error reference t)
            do (when (and only-p (pg-class-partitioning table))
                 (push (pg-class-name table) only-partitions))
               (setf targets
                     (nconc targets
                            (if (and (pg-class-partitioning table) (not only-p))
                                (cons table (partition-children table))
                                (list table)))))
      (values targets (nreverse only-partitions)))))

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
  (with-maintenance-field-batch
    (dolist (original (resolve-maintenance-tables ast))
      (let ((table (current-maintenance-table original)))
        (if table
            (if (pg-class-partitioning table)
                (analyze-partitioned-relation table)
                (analyze-relation table))
            (warn-vanished-maintenance-table stream original "analyze")))))
  (send-command-complete stream "ANALYZE"))
