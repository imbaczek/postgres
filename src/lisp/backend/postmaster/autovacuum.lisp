;;;; Choose automatic VACUUM and ANALYZE work and recheck each heap before execution.

(in-package #:pg)

(defun autovacuum-job-key (database table node &optional target)
  (if target
      (list (database-oid database) (pg-class-oid table) node
            (pg-class-heap-generation table) target)
      (list (database-oid database) (pg-class-oid table) node
            (pg-class-heap-generation table))))

(defun mandatory-vacuum-candidate (next-xid retry-after now &optional (max-age +autovacuum-freeze-max-age+) attempted)
  "Pick the earliest overdue heap or owned TOAST deadline from the live catalog."
  (with-write-lock
    (let ((selected nil) (selected-deadline nil))
      (maphash
       (lambda (name database)
         (declare (ignore name))
         (maphash
          (lambda (table-name table)
            (declare (ignore table-name))
            (let ((node (pg-class-relfilenode table)))
              (when node
                (multiple-value-bind (earliest heap toast)
                    (catalog-relation-freeze-deadline table max-age)
                  (declare (ignore earliest))
                  (flet ((consider (deadline target)
                           (when (and deadline (< deadline next-xid)
                                      (or (null selected-deadline) (< deadline selected-deadline)))
                             (let ((key (autovacuum-job-key database table node target)))
                               (when (and (<= (gethash key retry-after 0) now)
                                          (not (and attempted (gethash key attempted))))
                                 (setf selected (list database table node key)
                                       selected-deadline deadline))))))
                    (consider heap :heap)
                    (consider toast :toast))))))
          (database-tables database)))
       (catalog-databases *catalog*))
      selected)))

(defun autovacuum-unfrozen-fraction (table &optional toast-p)
  "Match autovacuum.c's single-precision frozen-page calculation."
  (let* ((relation (if toast-p (pg-class-toast table) table))
         (estimate (and relation (current-vacuum-page-estimate relation))))
    (if estimate
        (let ((frozen (third estimate))
              (pages (fifth estimate)))
          (if (and frozen pages (plusp pages))
              (- 1.0f0 (/ (float (min frozen pages) 1.0f0) (float pages 1.0f0)))
              (float (second estimate) 1.0f0)))
        1.0f0)))

(defun autovacuum-threshold-setting (options toast-p settings key setting fallback)
  "Use the same float4 conversion for table options, installed settings and defaults."
  (float (or (catalog-effective-autovacuum-option options key toast-p nil)
             (and settings (startup-setting-value settings setting))
             fallback)
         1.0f0))

(defun autoanalyze-score (table counters &optional prior-rows)
  "Return the C analysis score only above the strict relation_needs_vacanalyze threshold."
  (let ((options (pg-class-autovacuum-options table))
        (settings *startup-server-settings*)
        (changes (analyze-counters-changes (maintenance-counters-analyze counters))))
    (when (and (plusp changes) (getf options :autovacuum_enabled t))
      (let* ((base (autovacuum-threshold-setting options nil settings
                                                 :autovacuum_analyze_threshold
                                                 "autovacuum_analyze_threshold" 50))
             (scale (autovacuum-threshold-setting options nil settings
                                                  :autovacuum_analyze_scale_factor
                                                  "autovacuum_analyze_scale_factor" 1/10))
             (rows (or prior-rows (pg-class-reltuples table) 0))
             (threshold (+ base (* scale (float rows 1.0f0))))
             (modified (float changes 1.0f0)))
        (when (> modified threshold)
          (/ (float modified 1.0d0) (max threshold 1.0f0)))))))

(defun ordinary-vacuum-score (table counters &optional toast-p)
  "Match C's float4 eligibility thresholds and double-precision score division."
  (let ((options (pg-class-autovacuum-options table))
        (settings *startup-server-settings*))
    (when (catalog-effective-autovacuum-option options :autovacuum_enabled toast-p t)
      (flet ((threshold (key setting fallback)
               (autovacuum-threshold-setting options toast-p settings key setting fallback)))
        (let* ((rows (float (max 0 (if toast-p
                                       (or (pg-class-reltuples (pg-class-toast table))
                                           (maintenance-counters-live-delta counters))
                                       (or (pg-class-reltuples table) 0))) 1.0f0))
               (cap (threshold :autovacuum_vacuum_max_threshold "autovacuum_vacuum_max_threshold" 100000000))
               (dead-base (threshold :autovacuum_vacuum_threshold "autovacuum_vacuum_threshold" 50))
               (dead-scale (threshold :autovacuum_vacuum_scale_factor "autovacuum_vacuum_scale_factor" 1/5))
               (dead-threshold (+ dead-base (* dead-scale rows)))
               (insert-base (threshold :autovacuum_vacuum_insert_threshold "autovacuum_vacuum_insert_threshold" 1000))
               (insert-scale (threshold :autovacuum_vacuum_insert_scale_factor "autovacuum_vacuum_insert_scale_factor" 1/5))
               (insert-threshold (+ insert-base (* (* insert-scale rows) (autovacuum-unfrozen-fraction table toast-p))))
               (dead (float (maintenance-counters-dead counters) 1.0f0))
               (inserted (float (maintenance-counters-inserted counters) 1.0f0)))
          (when (>= cap 0) (setf dead-threshold (min cap dead-threshold)))
          (when (or (> dead dead-threshold) (and (>= insert-base 0) (> inserted insert-threshold)))
            (max (/ (float dead 1.0d0) (max dead-threshold 1.0f0))
                 (if (minusp insert-base) 0 (/ (float inserted 1.0d0) (max insert-threshold 1.0f0))))))))))

(defun ordinary-vacuum-candidate (retry-after now enabled-p)
  "Select by measured activity, pruning counters for retired storage incarnations."
  (with-write-lock
    (sb-thread:with-mutex (*maintenance-counters-lock*)
      (when (plusp (hash-table-count *maintenance-counters*))
        (let ((live (make-hash-table :test #'eql :size (hash-table-count *maintenance-counters*)))
              (selected nil) (best 0))
          (maphash
           (lambda (name database)
             (declare (ignore name))
             (maphash
              (lambda (table-name table)
                (declare (ignore table-name))
                (let* ((node (pg-class-relfilenode table))
                       (counters (when node (gethash node *maintenance-counters*)))
                       (toast (pg-class-toast table))
                       (toast-node (and toast (pg-toast-relfilenode toast)))
                       (toast-counters (and toast-node (gethash toast-node *maintenance-counters*))))
                  (when toast-counters (setf (gethash toast-node live) t))
                  ;; Parent counters use a catalog identity and never become heap jobs.
                  (when (and (pg-class-partitioning table)
                             (gethash (pg-class-oid table) *maintenance-counters*))
                    (setf (gethash (pg-class-oid table) live) t))
                  (when counters (setf (gethash node live) t))
                  (flet ((consider (entry target)
                           (when (and enabled-p entry)
                             (let ((score (ordinary-vacuum-score table entry (eq target :toast))))
                               (when (and score (> score best))
                                 (let ((key (autovacuum-job-key database table node target)))
                                   (when (<= (gethash key retry-after 0) now)
                                     (setf best score selected (list database table node key)))))))))
                    (consider counters :heap)
                    (consider toast-counters :toast))))
              (database-tables database)))
           (catalog-databases *catalog*))
          (maphash (lambda (node counters)
                     (declare (ignore counters))
                     (unless (gethash node live) (remhash node *maintenance-counters*)))
                   *maintenance-counters*)
          selected)))))

(defvar *autovacuum-status-lock* (sb-thread:make-mutex :name "autovacuum status"))
(defvar *autovacuum-current-job* nil)
(defvar *autovacuum-last-job* nil)

(defun autovacuum-status ()
  "Return detached snapshots of the active and last automatic vacuum jobs."
  (sb-thread:with-mutex (*autovacuum-status-lock*)
    (list :current (copy-tree *autovacuum-current-job*)
          :last (copy-tree *autovacuum-last-job*))))

(defun report-autovacuum-progress (phase node scanned total horizon cutoff reclaimed)
  (sb-thread:with-mutex (*autovacuum-status-lock*)
    (setf (getf *autovacuum-current-job* :phase) phase
          (getf *autovacuum-current-job* :heap-relfilenode) node
          (getf *autovacuum-current-job* :heap-blocks-scanned) scanned
          (getf *autovacuum-current-job* :heap-blocks-total) total
          (getf *autovacuum-current-job* :oldest-xmin) horizon
          (getf *autovacuum-current-job* :freeze-cutoff) cutoff)
    (incf (getf *autovacuum-current-job* :tuples-reclaimed) reclaimed)))

(defun call-with-autovacuum-status (job function)
  (destructuring-bind (database table node key) job
    (declare (ignore key))
    (let ((outcome :failed))
      (sb-thread:with-mutex (*autovacuum-status-lock*)
        (setf *autovacuum-current-job*
              (list :database (database-name database) :relation (pg-class-name table)
                    :relfilenode node :phase :admission :tuples-reclaimed 0)))
      (unwind-protect
           (let* ((*vacuum-progress-function* #'report-autovacuum-progress)
                  (result (funcall function)))
             (setf outcome (case result
                             ((:busy :stopped :stale) result)
                             (otherwise :completed)))
             result)
        (sb-thread:with-mutex (*autovacuum-status-lock*)
          (setf (getf *autovacuum-current-job* :outcome) outcome
                *autovacuum-last-job* *autovacuum-current-job*
                *autovacuum-current-job* nil))))))

(defun call-with-maintenance-backend (database application-name function)
  "Protect a database from DROP for the lifetime of an internal worker.
Selection and startup can straddle DROP and name reuse. A stale selection
must never attach to the replacement, even for an automatic partition job."
  (let ((*backend* (make-backend :database (database-name database)
                                 :database-oid (database-oid database)
                                 :application-name application-name))
        (*current-snapshot* nil)
        (registered nil))
    (unwind-protect
         (progn
           (with-catalog-lock
             (unless (eq database (gethash (database-name database) (catalog-databases *catalog*)))
               (return-from call-with-maintenance-backend :stale))
             (sb-sys:without-interrupts
               (incf (database-maintenance-users database))
               (setf registered t)))
           (funcall function))
      (when registered
        (unwind-protect (end-backend-session)
          (with-catalog-lock (decf (database-maintenance-users database))))))))

(defun run-autovacuum-job (job stop-requested-p &key definition-revision ordinary-autovacuum-p)
  "Run the selected incarnation and target in a dedicated backend context."
  (wal-test-pause :before-autovacuum-lock)
  (destructuring-bind (database table node key) job
    (call-with-maintenance-backend
     database "autovacuum"
     (lambda ()
       (let ((*vacuum-stop-requested-p* stop-requested-p))
         (catch 'stop-autovacuum
           (vacuum-database-table
            database table node :skip-busy-p t :heap-generation (fourth key)
            :definition-revision definition-revision :ordinary-autovacuum-p ordinary-autovacuum-p
            :autovacuum-age (installed-autovacuum-freeze-max-age) :target (or (fifth key) :both)
            :after-batch-function
            (lambda () (when (funcall stop-requested-p)
                         (throw 'stop-autovacuum :stopped))))))))))

(defconstant +maintenance-retry-delay+ (* 5 internal-time-units-per-second))

(defvar *maintenance-vacuum-retry-after* nil
  "The scheduler thread's vacuum retry map during one dispatch pass.
A registered ANALYZE job can also run the VACUUM phase on its heap.")

(defvar *maintenance-poll-delay* nil
  "Seconds until the next pass, dynamically bound only in the scheduler.")

(defun request-maintenance-follow-up ()
  "Recheck the rotating queue promptly after a committed action.
Keep a short nap between turns to bound wakeups during a sustained backlog."
  (when *maintenance-poll-delay*
    (setf *maintenance-poll-delay* 0.005)))

(defun forced-autoanalyze-target-p (table)
  "Check a committed leaf's durable post-creation request under the catalog lock."
  (and (pg-class-partition-autoanalyze-pending-p table)
       (pg-class-partition-bound table)
       (getf (pg-class-autovacuum-options table) :autovacuum_enabled t)))

(defun autoanalyze-target-ready-p (database table node generation prior-rows definition-revision)
  "Recheck eligibility after admission. The second value identifies a durable leaf request."
  (with-catalog-read-lock
    (and (autovacuum-enabled-p)
         (maintenance-target-current-under-lock-p database table node generation definition-revision)
         (sb-thread:with-mutex (*maintenance-counters-lock*)
           (let ((entry (gethash node *maintenance-counters*)))
             (when entry
               (let ((forced (forced-autoanalyze-target-p table)))
                 (values (or forced (autoanalyze-score table entry prior-rows)) forced))))))))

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
           (multiple-value-bind (ready forced)
               (autoanalyze-target-ready-p database table node generation prior-rows definition-revision)
             (when ready
               (check-analyze-interrupts)
               (analyze-locked-relation table node t)
               (when forced (request-maintenance-follow-up))
               (setf completed t))))
         :automatic-stop-p stop-p)))
    (if completed :completed :stale)))

(defun automatic-maintenance-phases (job selection retry-after)
  "Recheck the work before either phase can change reltuples, as in table_recheck_autovac.
The second value is the row estimate used for a qualifying ANALYZE. A mandatory
vacuum never depends on optional work being enabled or eligible. Capture the
definition revision for revalidation by both automatic phases."
  (destructuring-bind (database table node key) job
    (with-catalog-read-lock
      (when (maintenance-target-current-under-lock-p database table node (fourth key))
        (sb-thread:with-mutex (*maintenance-counters-lock*)
          (let* ((toast-p (eq (fifth key) :toast))
                 (target (if toast-p (pg-toast-relfilenode (pg-class-toast table)) node))
                 (entry (gethash target *maintenance-counters*))
                 (enabled (and entry (autovacuum-enabled-p)))
                 (now (get-internal-real-time))
                 (vacuum (or (eq selection :mandatory)
                             (and enabled (ordinary-vacuum-score table entry toast-p))))
                 (analyze (and enabled (not toast-p)
                               (or (autoanalyze-score table entry)
                                   (forced-autoanalyze-target-p table)))))
            ;; The ANALYZE turn cannot bypass a paired vacuum's retry delay
            ;; or disqualify that vacuum by updating the density first.
            (when (and vacuum (eq selection :autoanalyze) retry-after (> (gethash key retry-after 0) now))
              (return-from automatic-maintenance-phases nil))
            (when (and analyze (not (eq selection :autoanalyze)))
              (setf (maintenance-counters-analyze-retry-at entry)
                    (+ now +maintenance-retry-delay+)))
            (values vacuum (and analyze (or (pg-class-reltuples table) 0))
                    (pg-class-definition-revision table))))))))

(defun perform-automatic-maintenance (job retry-after stop-p selection)
  "Use a separate backend for VACUUM. Start the ANALYZE snapshot only after
the vacuum gates are released. A skipped VACUUM also skips ANALYZE."
  (destructuring-bind (database table node key) job
    (multiple-value-bind (vacuum-p analyze-rows definition-revision)
        (automatic-maintenance-phases job selection retry-after)
      (when vacuum-p
        (let ((result (unwind-protect
                           (call-with-autovacuum-status
                            job (lambda ()
                                  (run-autovacuum-job job stop-p :definition-revision definition-revision
                                                                 :ordinary-autovacuum-p (not (eq selection :mandatory)))))
                        (when retry-after
                          (setf (gethash key retry-after)
                                (+ (get-internal-real-time) +maintenance-retry-delay+))))))
          (when (member result '(:busy :stopped :stale))
            (return-from perform-automatic-maintenance result))))
      (when (and analyze-rows (not (funcall stop-p)))
        (flet ((analyze ()
                 (run-autoanalyze-job database table node (fourth key) stop-p analyze-rows definition-revision)))
          ;; Registered jobs already have a backend for the analysis phase.
          (if (eq selection :autoanalyze)
              (analyze)
              (call-with-maintenance-backend database "autoanalyze" #'analyze)))))))
