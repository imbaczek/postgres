;;;; vacuum.lisp -- table-level VACUUM horizons and catalog updates.

(in-package #:pg)

(define-condition maintenance-permission-lost (error) ())

(defun check-manual-maintenance-permission ()
  "Abort this target if a grant changed during admission.
Report the warning only after unwinding the relation gates and catalog lock."
  (unless (role-may-maintain-relations-p)
    (error 'maintenance-permission-lost)))

(defun vacuum-data-oldest-xmin (&optional exclude-snapshot)
  "Return the data removal horizon from local activity and physical feedback.
Exclude EXCLUDE-SNAPSHOT from the local horizon."
  (wal-limit-xmin-by-physical-feedback (oldest-xmin exclude-snapshot) :include-senders t))

(defconstant +autovacuum-freeze-max-age+ 200000000)

(defun installed-autovacuum-freeze-max-age ()
  (let ((settings *startup-server-settings*))
    (or (and settings (startup-setting-value settings "autovacuum_freeze_max_age"))
        +autovacuum-freeze-max-age+)))

(defun vacuum-compute-freeze-cutoff
    (old-relfrozenxid oldest-xmin next-xid &key forced-freeze-cutoff (max-age (installed-autovacuum-freeze-max-age)))
  "Choose the freeze cutoff from the caller's horizon and age policy.
The cutoff is bounded by the oldest active snapshot horizon.
Autovacuum supplies the relation's effective maximum because pg-lisp advances
relfrozenxid from this cutoff. PostgreSQL advances it using the oldest remaining
unfrozen identifier after the scan, with a global minimum-age clamp."
  (declare (ignore old-relfrozenxid))
  (let ((freeze-target
          (or forced-freeze-cutoff
              (max +first-normal-xid+
                   (- next-xid (min +vacuum-freeze-min-age+
                                    (floor max-age 2)))))))
    (min oldest-xmin freeze-target)))

(defun call-with-revalidated-relation-locks
    (state-provider requested-relations acquire-lock release-lock
     valid-state-p function)
  "Retry FUNCTION until its captured relation state is protected by locks.

STATE-PROVIDER returns catalog state before and after locking.
REQUESTED-RELATIONS derives the initial lock set; VALID-STATE-P verifies that
the current state is covered. Acquired locks are always released, including
when revalidation or FUNCTION signals an error. ACQUIRE-LOCK accepts the
requested relations and an ownership callback, published atomically with gates."
  (loop
    for captured = (funcall state-provider)
    for requested = (funcall requested-relations captured)
    do (with-acquired-relation-locks
           (locked-relations token
                             (lambda (publish) (funcall acquire-lock requested publish))
                             release-lock)
         (let ((current (funcall state-provider)))
           (when (funcall valid-state-p captured current locked-relations)
             (return-from call-with-revalidated-relation-locks
               (funcall function current)))))))

(defun call-with-table-maintenance-locks
    (table index-provider verify-function function &key skip-busy-p)
  "Hold the heap and current index maintenance locks around FUNCTION."
  (call-with-revalidated-relation-locks
   (lambda ()
     (with-write-lock
       (when verify-function (funcall verify-function))
       (let ((indexes (funcall index-provider)))
         (list (pg-class-relfilenode table) (mapcar #'pg-index-relfilenode indexes) indexes))))
   (lambda (state) (cons (first state) (second state)))
   (lambda (relations publish)
     (unless (acquire-relation-maintenance-locks relations publish nil (not skip-busy-p))
       (return-from call-with-table-maintenance-locks :busy)))
   #'release-relation-maintenance-locks
   (lambda (captured current locked-relations)
     (and (= (first captured) (first current))
          (every (lambda (relfilenode)
                   (member relfilenode locked-relations :test #'=))
                 (cons (first current) (second current)))))
   (lambda (current)
     (when verify-function
       (with-write-lock (funcall verify-function)))
     (funcall function (third current)))))

(defun vacuum-make-page-estimate (node old-live old-pages pages frozen visible scanned live)
  "Build the same catalog fields from the final scan counts for heap and TOAST."
  (list node (if (plusp pages) (/ (- pages frozen) pages) 1) frozen visible pages
        (vacuum-estimate-reltuples pages scanned live old-live old-pages)))

(defun vacuum-heap-with-counter-feedback
    (node indexes oldest-xmin cutoff after-page-function after-batch-function
     &key relfrozenxid prior-density-p try-publish-visibility)
  "Vacuum NODE and reconcile maintenance counters, preserving survey progress on interruption."
  (multiple-value-bind (entry initial)
      (sb-thread:with-mutex (*maintenance-counters-lock*)
        (let ((entry (ensure-maintenance-counters-under-lock node)))
          (values entry (copy-maintenance-counters entry))))
    (let (;; Every committed death in INITIAL must precede the accounting horizon.
          (accounting-xmin (next-full-xid))
          (survey-next (maintenance-counters-survey-next-block initial))
          (recovered-dead 0)
          (completed-p nil))
      (unwind-protect
           (multiple-value-bind (retained reclaimed pages frozen-pages visible-pages scanned live)
               (heap-vacuum-relation-locked
                node indexes oldest-xmin cutoff
                :survey-range-function
                (when (integerp survey-next)
                  (let ((floor (maintenance-recovery-xid-floor)))
                    (lambda (start end status source-page)
                      (when (and (<= start survey-next) (< survey-next end))
                        ;; The heap scan proves every page of a skipped range visible.
                        (let ((dead (if (logtest +vm-all-visible-bit+ status)
                                        0
                                        (heap-page-dead-tuple-estimate source-page floor))))
                          (sb-sys:without-interrupts
                            (incf recovered-dead dead)
                            (setf survey-next end)))))))
                :after-page-function after-page-function :after-batch-function after-batch-function
                :count-live-p t :relfrozenxid relfrozenxid :prior-density-p prior-density-p
                :try-publish-visibility try-publish-visibility
                :accounting-xmin (when (> accounting-xmin oldest-xmin) accounting-xmin))
             (declare (ignore reclaimed))
             (sb-thread:with-mutex (*maintenance-counters-lock*)
               (sb-sys:without-interrupts
                 (incf (maintenance-counters-vacuum-revision entry))
                 (setf (maintenance-counters-survey-next-block entry) :complete
                       (maintenance-counters-dead entry)
                       (+ retained (max 0 (- (maintenance-counters-dead entry)
                                             (maintenance-counters-dead initial)))))
                 (decf (maintenance-counters-inserted entry)
                       (min (maintenance-counters-inserted initial)
                            (maintenance-counters-inserted entry)))
                 (setf completed-p t)))
             (values pages frozen-pages visible-pages scanned live))
        (when (and (not completed-p) (integerp survey-next))
          (sb-thread:with-mutex (*maintenance-counters-lock*)
            (sb-sys:without-interrupts
              (incf (maintenance-counters-dead entry) recovered-dead)
              (setf (maintenance-counters-survey-next-block entry) survey-next))))))))

(defun vacuum-save-heap-estimate (table verify-function new-xid estimate &key visibility-only)
  "Publish changed estimates under catalog exclusion. A visibility-only
scan can include its last map pages in the same WAL batch as the catalog.
If the batch is ineligible, the caller finishes it before saving the estimate."
  (with-write-catalog-locks
    (when verify-function (funcall verify-function))
    (when (and (or (not (eql (pg-class-relfrozenxid table) new-xid))
                   (not (equal (pg-class-vacuum-page-estimate table) estimate)))
               (or (not visibility-only)
                   (wal-visibility-batch-p (pg-class-relfilenode table))))
      (save-maintenance-fields-under-lock table
        (pg-class-relfrozenxid new-xid)
        (pg-class-vacuum-page-estimate estimate))
      t)))

(defun vacuum-cleanup-indexes (table indexes pages horizon cutoff)
  "Run end-of-scan work even if the heap pass found no dead tuples.
The maintenance grant still covers the table and every index. Publish
any changed summaries before releasing it."
  (let ((started nil) (changed 0))
    (dolist (index indexes)
      (let* ((method (index-access-method (pg-index-method index)))
             (cleanup (index-am-vacuum-cleanup method)))
        (when cleanup
          (unless started
            (report-vacuum-progress :index-cleanup (pg-class-relfilenode table) pages pages horizon cutoff 0)
            (setf started t))
          (incf changed (funcall cleanup index table horizon)))))
    (when (plusp changed)
      (vacuum-commit-maintenance))))

(defun vacuum-catalog-relation
    (table index-provider verify-function
     &key forced-oldest-xmin forced-freeze-cutoff after-page-function after-batch-function
       fsync-function skip-busy-p autovacuum-age ordinary-autovacuum-p (admit-function verify-function))
  "Vacuum one catalog relation and durably advance its relfrozenxid."
  (call-with-table-maintenance-locks
   table index-provider admit-function
   (lambda (indexes)
     (let* (;; Only TID references require an LP_DEAD cleanup pass.
            (tid-indexes (remove-if-not #'index-bulk-delete-function indexes))
            (next-xid (next-full-xid))
            ;; C's PROC_IN_VACUUM flag keeps the vacuum statement's own
            ;; registered snapshot from holding back its removal horizon.
            (oldest-xmin (or forced-oldest-xmin
                             (vacuum-data-oldest-xmin *current-snapshot*)))
            (old-relfrozenxid (or (pg-class-relfrozenxid table)
                                  +first-normal-xid+))
            (freeze-cutoff
              (vacuum-compute-freeze-cutoff
               old-relfrozenxid oldest-xmin next-xid
               :forced-freeze-cutoff forced-freeze-cutoff
               :max-age (if autovacuum-age
                            (catalog-relation-freeze-age table nil autovacuum-age)
                            (installed-autovacuum-freeze-max-age))))
            (node (pg-class-relfilenode table))
            (new-xid (max old-relfrozenxid freeze-cutoff))
            (estimate-published-p nil))
       (multiple-value-bind (old-live old-pages) (pg-class-reltuples table)
         (labels ((save-estimate (pages frozen visible scanned live &optional visibility-only)
                    (vacuum-save-heap-estimate
                     table verify-function new-xid
                     (vacuum-make-page-estimate node old-live old-pages pages frozen visible scanned live)
                     :visibility-only visibility-only))
                  (try-publish-visibility (pages frozen visible scanned live)
                    (setf estimate-published-p (save-estimate pages frozen visible scanned live t)))
                  (scan ()
                    (vacuum-heap-with-counter-feedback
                     node tid-indexes oldest-xmin freeze-cutoff
                     after-page-function after-batch-function :relfrozenxid old-relfrozenxid
                     :prior-density-p (and old-live old-pages (plusp old-pages))
                     :try-publish-visibility (when (and ordinary-autovacuum-p (= old-relfrozenxid new-xid))
                                               #'try-publish-visibility))))
           (multiple-value-bind (pages frozen visible scanned live)
               (if tid-indexes
                   (call-with-wal-deferred-heap-pages node #'scan)
                   (scan))
             (vacuum-cleanup-indexes table indexes pages oldest-xmin freeze-cutoff)
             (unless estimate-published-p
               (save-estimate pages frozen visible scanned live)))))
       (when fsync-function
         (funcall fsync-function node))
       (pg-class-relfrozenxid table)))
   :skip-busy-p skip-busy-p))

(defun vacuum-estimate-reltuples (pages scanned live old-live old-pages)
  "Estimate skipped pages from prior density as in vac_estimate_reltuples.
Native heap pages are initialized before publication, so every scanned
page counts toward the sample. A zero pd_upper is invalid here."
  (let ((small-sample-p (or (<= scanned 1) (< (* scanned 50) pages))))
    (cond ((>= scanned pages) live)
          ((and old-live old-pages (plusp old-pages))
           (if (and (= old-pages pages) small-sample-p)
               old-live
               (floor (+ live (* (/ old-live old-pages) (- pages scanned)) 1/2))))
          ((not small-sample-p)
           (floor (+ (* (/ live scanned) pages) 1/2))))))

(defun vacuum-toast-relation
    (table verify-function
     &key forced-oldest-xmin forced-freeze-cutoff after-page-function after-batch-function fsync-function skip-busy-p autovacuum-age
       (admit-function verify-function))
  "Vacuum TABLE's owned TOAST heap and index, advancing its own freeze horizon.
Capture the ownership and relfilenodes under the write lock, then lock the parent,
TOAST heap, and index and revalidate them before work and catalog publication.
The parent lock protects ownership while TOAST is processed, as in vacuum.c's
parent session lock.  A pre-durable catalog save failure restores the old TOAST horizon; the
optional fsync runs after publication.  Forced horizons and callbacks are passed
to the TOAST pass independently of the main relation."
  (let (toast parent-node heap-node index-node)
    (with-write-lock
      (when admit-function (funcall admit-function))
      (setf toast (pg-class-toast table))
      (when toast
        (setf parent-node (pg-class-relfilenode table)
              heap-node (pg-toast-relfilenode toast)
              index-node (pg-toast-index-relfilenode toast))))
    (when toast
      (labels ((verify-ownership (&optional (verify verify-function))
                 (when verify (funcall verify))
                 (unless (and (eq toast (pg-class-toast table))
                              (= parent-node (pg-class-relfilenode table))
                              (= heap-node (pg-toast-relfilenode toast))
                              (= index-node (pg-toast-index-relfilenode toast)))
                   (ereport "55000" "TOAST relation changed while waiting for lock"))))
        (with-relation-maintenance-locks
            ((list parent-node heap-node index-node) :skip-busy-p skip-busy-p)
          (with-write-lock (verify-ownership admit-function))
          (let* ((oldest-xmin (or forced-oldest-xmin (vacuum-data-oldest-xmin *current-snapshot*)))
                 (old-xid (or (pg-toast-relfrozenxid toast) +first-normal-xid+))
                 (cutoff (vacuum-compute-freeze-cutoff
                          old-xid oldest-xmin (next-full-xid)
                          :forced-freeze-cutoff forced-freeze-cutoff
                          :max-age (if autovacuum-age
                                       (catalog-relation-freeze-age table t autovacuum-age)
                                       (installed-autovacuum-freeze-max-age)))))
            (multiple-value-bind (old-live old-pages) (pg-class-reltuples toast)
              (multiple-value-bind (pages frozen visible scanned live)
                  (call-with-wal-deferred-heap-pages
                   heap-node
                   (lambda ()
                     (vacuum-heap-with-counter-feedback
                      heap-node (list index-node) oldest-xmin cutoff
                      after-page-function after-batch-function)))
                (with-write-catalog-locks
                  (verify-ownership)
                  (let* ((previous-xid (pg-toast-relfrozenxid toast))
                         (previous-estimate (pg-toast-vacuum-page-estimate toast))
                         (new-xid (max old-xid cutoff))
                         (new-estimate
                           (vacuum-make-page-estimate heap-node old-live old-pages
                                                      pages frozen visible scanned live)))
                    (unless (and (eql previous-xid new-xid)
                                 (equal previous-estimate new-estimate))
                      (let ((*maintenance-field-owner* table))
                        (save-maintenance-fields-under-lock toast
                          (pg-toast-relfrozenxid new-xid)
                          (pg-toast-vacuum-page-estimate new-estimate))))))))
            (when fsync-function (funcall fsync-function heap-node))
            (pg-toast-relfrozenxid toast)))))))

(defun vacuum-table (table &key freeze-p)
  "Vacuum a heap and its TOAST relation. ATTACH and DETACH can change
an index list and replace the table descriptor during either wait.
Recollect the affected grant before scanning or publishing statistics."
  (let ((cutoff (when freeze-p (next-full-xid)))
        (heap-result nil))
    (loop repeat 16
          do (block retry
               (labels ((verify ()
                          (let ((current (admitted-partition-table table)))
                            (unless (eq table current)
                              (setf table current)
                              (return-from retry))))
                        (admit ()
                          (verify)
                          (check-manual-maintenance-permission)))
                 (unless heap-result
                   (setf heap-result
                         (vacuum-catalog-relation table (lambda () (table-indexes table))
                                                  #'verify :admit-function #'admit :forced-freeze-cutoff cutoff)))
                 (vacuum-toast-relation table #'verify :admit-function #'admit :forced-freeze-cutoff cutoff)
                 (return heap-result)))
          finally (ereport "40001" "relation changed repeatedly during VACUUM"))))

(defun maintenance-target-current-under-lock-p (database table node generation &optional definition-revision)
  "Check the captured database, relation descriptor and heap generation under the catalog lock."
  (and (eq database (gethash (database-name database) (catalog-databases *catalog*)))
       (eq table (gethash (pg-class-name table) (database-tables database)))
       (eql node (pg-class-relfilenode table))
       (eql generation (pg-class-heap-generation table))
       (or (null definition-revision) (eql definition-revision (pg-class-definition-revision table)))))

(defun vacuum-database-table (database table relfilenode
                              &key forced-horizon after-page-function after-batch-function fsync-function skip-busy-p
                                autovacuum-age definition-revision ordinary-autovacuum-p (target :both)
                                (heap-generation (pg-class-heap-generation table)))
  "Vacuum the heap, its owned TOAST relation, or both for this incarnation.
Return :BUSY if conditional admission fails for a selected relation.
Automatic VACUUM reports :STALE if the selected incarnation has gone away."
  (check-type target (member :heap :toast :both))
  (flet ((verify-incarnation ()
           (unless (maintenance-target-current-under-lock-p database table relfilenode heap-generation
                                                            definition-revision)
             (when autovacuum-age (return-from vacuum-database-table :stale))
             (ereport "42P01" "relation \"~a\" changed before vacuum" (pg-class-name table))))
         (indexes () (table-indexes table database)))
    (let* ((horizon
             (unless (eq target :toast)
               (vacuum-catalog-relation
                table #'indexes #'verify-incarnation
                :forced-oldest-xmin forced-horizon :forced-freeze-cutoff forced-horizon
                :after-page-function after-page-function :after-batch-function after-batch-function
                :fsync-function fsync-function :autovacuum-age autovacuum-age
                :skip-busy-p skip-busy-p :ordinary-autovacuum-p (and ordinary-autovacuum-p (eq target :heap)))))
           ;; TOAST needs the parent heap, but has no dependency on parent indexes.
           (toast-horizon
             (unless (eq target :heap)
               (vacuum-toast-relation
                table #'verify-incarnation
                :forced-oldest-xmin forced-horizon :forced-freeze-cutoff forced-horizon
                :after-page-function after-page-function :after-batch-function after-batch-function
                :fsync-function fsync-function :autovacuum-age autovacuum-age
                :skip-busy-p skip-busy-p))))
      (cond ((or (eq horizon :busy) (eq toast-horizon :busy)) :busy)
            ((eq target :toast) toast-horizon)
            (t horizon)))))

(defun vacuum-all-relations-for-xid-wraparound
    (boundary &key fsync-function after-page-function)
  "Freeze each catalog relation and its owned TOAST relation to BOUNDARY."
  (maphash
   (lambda (database-name database)
     (declare (ignore database-name))
     (maphash
      (lambda (table-name table)
        (declare (ignore table-name))
        (let ((relfilenode (pg-class-relfilenode table)))
          (when relfilenode
            (vacuum-database-table database table relfilenode
                                   :forced-horizon boundary
                                   :after-page-function after-page-function
                                   :fsync-function fsync-function))))
      (database-tables database)))
   (catalog-databases *catalog*))
  (values))
