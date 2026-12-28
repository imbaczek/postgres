;;;; vacuum.lisp -- table-level VACUUM horizons and catalog updates.

(in-package #:pg)

(defun vacuum-data-oldest-xmin (&optional exclude-snapshot)
  "Return the data removal horizon from local activity and physical feedback.
Exclude EXCLUDE-SNAPSHOT from the local horizon."
  (wal-limit-xmin-by-physical-feedback (oldest-xmin exclude-snapshot) :include-senders t))

(defconstant +autovacuum-freeze-max-age+ 200000000)

;; Startup configuration initializes this after the vacuum code loads.
(defvar *startup-server-settings*)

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

(defun count-recovered-dead-tuples (node start end cutoff)
  "Count recovered deaths in a bounded range before vacuum can erase their XIDs."
  (let ((dead 0))
    (map-visibilitymap-range
     node start end
     (lambda (block status)
       (check-for-interrupts)
       (unless (logtest +vm-all-visible-bit+ status)
         (with-buf-read-page (page node block)
           (incf dead (heap-page-dead-tuple-estimate page cutoff))))))
    dead))

(defun vacuum-make-page-estimate (node old-live old-pages pages frozen visible scanned live scanned-new)
  "Build the same catalog fields from the final scan counts for heap and TOAST."
  (list node (if (plusp pages) (/ (- pages frozen) pages) 1) frozen visible pages
        (vacuum-estimate-reltuples pages scanned scanned-new live old-live old-pages)))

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
           (multiple-value-bind (retained reclaimed pages frozen-pages visible-pages scanned live scanned-new)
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
             (values pages frozen-pages visible-pages scanned live scanned-new))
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
       fsync-function skip-busy-p autovacuum-age ordinary-autovacuum-p)
  "Vacuum one catalog relation and durably advance its relfrozenxid."
  (call-with-table-maintenance-locks
   table index-provider verify-function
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
         (labels ((save-estimate (pages frozen visible scanned live scanned-new &optional visibility-only)
                    (vacuum-save-heap-estimate
                     table verify-function new-xid
                     (vacuum-make-page-estimate node old-live old-pages pages frozen visible scanned live scanned-new)
                     :visibility-only visibility-only))
                  (try-publish-visibility (pages frozen visible scanned live scanned-new)
                    (setf estimate-published-p (save-estimate pages frozen visible scanned live scanned-new t)))
                  (scan ()
                    (vacuum-heap-with-counter-feedback
                     node tid-indexes oldest-xmin freeze-cutoff
                     after-page-function after-batch-function :relfrozenxid old-relfrozenxid
                     :prior-density-p (and old-live old-pages (plusp old-pages))
                     :try-publish-visibility (when (and ordinary-autovacuum-p (= old-relfrozenxid new-xid))
                                               #'try-publish-visibility))))
           (multiple-value-bind (pages frozen visible scanned live scanned-new)
               (if tid-indexes
                   (call-with-wal-deferred-heap-pages node #'scan)
                   (scan))
             (vacuum-cleanup-indexes table indexes pages oldest-xmin freeze-cutoff)
             (unless estimate-published-p
               (save-estimate pages frozen visible scanned live scanned-new)))))
       (when fsync-function
         (funcall fsync-function node))
       (pg-class-relfrozenxid table)))
   :skip-busy-p skip-busy-p))

(defun vacuum-estimate-reltuples (pages scanned scanned-new live old-live old-pages)
  "Estimate skipped pages from prior density as in vacuum.c's vac_estimate_reltuples."
  (let* ((sampled (- scanned scanned-new))
         (sampleable (- pages scanned-new))
         (small-sample-p (or (<= sampled 1) (< (* sampled 50) sampleable))))
    (cond ((>= scanned pages) live)
          ((and old-live old-pages (plusp old-pages))
           (if (and (= old-pages pages) small-sample-p)
               old-live
               (floor (+ live (* (/ old-live old-pages) (- sampleable sampled)) 1/2))))
          ((not small-sample-p)
           (floor (+ (* (/ live sampled) sampleable) 1/2))))))

(defun vacuum-toast-relation
    (table verify-function
     &key forced-oldest-xmin forced-freeze-cutoff after-page-function after-batch-function fsync-function skip-busy-p autovacuum-age)
  "Vacuum TABLE's owned TOAST heap and index, advancing its own freeze horizon.
Capture the ownership and relfilenodes under the write lock, then lock the parent,
TOAST heap, and index and revalidate them before work and catalog publication.
The parent lock protects ownership while TOAST is processed, as in vacuum.c's
parent session lock.  A pre-durable catalog save failure restores the old TOAST horizon; the
optional fsync runs after publication.  Forced horizons and callbacks are passed
to the TOAST pass independently of the main relation."
  (let (toast parent-node heap-node index-node)
    (with-write-lock
      (when verify-function (funcall verify-function))
      (setf toast (pg-class-toast table))
      (when toast
        (setf parent-node (pg-class-relfilenode table)
              heap-node (pg-toast-relfilenode toast)
              index-node (pg-toast-index-relfilenode toast))))
    (when toast
      (labels ((verify-ownership ()
                 (when verify-function (funcall verify-function))
                 (unless (and (eq toast (pg-class-toast table))
                              (= parent-node (pg-class-relfilenode table))
                              (= heap-node (pg-toast-relfilenode toast))
                              (= index-node (pg-toast-index-relfilenode toast)))
                   (ereport "55000" "TOAST relation changed while waiting for lock"))))
        (with-relation-maintenance-locks
            ((list parent-node heap-node index-node) :skip-busy-p skip-busy-p)
          (with-write-lock (verify-ownership))
          (let* ((oldest-xmin (or forced-oldest-xmin (vacuum-data-oldest-xmin *current-snapshot*)))
                 (old-xid (or (pg-toast-relfrozenxid toast) +first-normal-xid+))
                 (cutoff (vacuum-compute-freeze-cutoff
                          old-xid oldest-xmin (next-full-xid)
                          :forced-freeze-cutoff forced-freeze-cutoff
                          :max-age (if autovacuum-age
                                       (catalog-relation-freeze-age table t autovacuum-age)
                                       (installed-autovacuum-freeze-max-age)))))
            (multiple-value-bind (old-live old-pages) (pg-class-reltuples toast)
              (multiple-value-bind (pages frozen visible scanned live scanned-new)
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
                                                      pages frozen visible scanned live scanned-new)))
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
               (flet ((verify ()
                        (let ((current (admitted-partition-table table)))
                          (unless (eq table current)
                            (setf table current)
                            (return-from retry)))))
                 (unless heap-result
                   (setf heap-result
                         (vacuum-catalog-relation table (lambda () (table-indexes table))
                                                  #'verify :forced-freeze-cutoff cutoff)))
                 (vacuum-toast-relation table #'verify :forced-freeze-cutoff cutoff)
                 (return heap-result)))
          finally (ereport "40001" "relation changed repeatedly during VACUUM"))))

(defun same-index-object-set-p (left right)
  "Compare index membership and metadata identity without depending on order."
  (and (= (length left) (length right))
       (= (length left) (length (remove-duplicates left :test #'eq)))
       (= (length right) (length (remove-duplicates right :test #'eq)))
       (every (lambda (index)
                (member index right :test #'eq))
              left)))

(defmacro with-current-table-index-set ((table indexes) &body body)
  "Run BODY under catalog locks after validating TABLE and its index objects.

The caller holds the table rewrite gates while the current catalog entry and
its exact index object set are checked and updated. PostgreSQL's C VACUUM FULL
holds an AccessExclusiveLock across the rewrite; this catalog guard keeps this
implementation's replacement metadata transition atomic as well."
  (let ((table-value (gensym "TABLE-"))
        (indexes-value (gensym "INDEXES-")))
    `(let* ((,table-value ,table)
            (,indexes-value ,indexes))
       (with-write-catalog-locks
         (ensure-current-table ,table-value)
         (unless (same-index-object-set-p
                  ,indexes-value (table-indexes ,table-value))
           (ereport "40001" "relation indexes changed during VACUUM FULL"))
         ,@body))))

(defun call-with-table-rewrite-locks (table function)
  "Pass the post-wait descriptor and its exact index set to FUNCTION
under their exclusive build gates. ATTACH can replace both as we wait."
  (call-with-revalidated-relation-locks
   (lambda ()
     (with-write-lock
       (setf table (admitted-partition-table table))
       (let ((indexes (table-indexes table)))
         (list (pg-class-relfilenode table)
               indexes
               (mapcar #'pg-index-relfilenode indexes)))))
   (lambda (state) (cons (first state) (third state)))
   (lambda (requested publish)
     (acquire-relation-build-locks
      requested (and *backend* (backend-xid *backend*)) t publish))
   #'release-relation-build-locks
   (lambda (captured current locked-relations)
     (let ((indexes (second captured))
           (index-relfilenodes (third captured))
           (current-indexes (second current))
           (current-relfilenodes (third current)))
       (and (= (first captured) (first current))
            (= (length indexes) (length current-indexes))
            (same-index-object-set-p indexes current-indexes)
            (= (length index-relfilenodes)
               (length current-relfilenodes))
            (every (lambda (relfilenode)
                     (member relfilenode locked-relations :test #'=))
                   (cons (first current) current-relfilenodes)))))
   (lambda (current)
     (funcall function table (second current)))))

(defun vacuum-full-rewrite-values (source-table target-table tuple xmin xmax)
  "Rewrite TUPLE, retaining eligible compressed physical values without foreign pointers."
  (let* ((toast (pg-class-toast target-table))
         (columns (pg-class-columns target-table))
         (snapshot (statement-protection-snapshot))
         (reuse (if (htup-physical-compressed tuple)
                    (copy-seq (htup-physical-compressed tuple))
                    (make-array (length columns) :initial-element nil))))
    (loop for value across (htup-values tuple) for column across columns for i from 0
          when (pg-column-dropped-p column) do (setf (aref reuse i) nil)
            else when (and (heap-external-varlena-p value)
                           (not (char= (pg-column-effective-storage column) #\p)))
                   do (setf (aref reuse i)
                            (toast-fetch-compressed-value (pg-class-toast source-table) value snapshot
                                                          :index-reader #'select-toast-index-reader)))
    (materialize-select-tuple source-table tuple snapshot)
    (if toast
        (with-btree-relation-locks ((list (pg-toast-index-relfilenode toast)))
          (with-write-lock
            (let ((physical (toast-externalize-tuple-unlocked toast (htup-values tuple)
                                                              columns xmin (htup-cid tuple) nil reuse)))
              (unless (zerop xmax)
                (loop for value across physical
                      when (heap-external-varlena-p value)
                        do (toast-delete-value-unlocked toast value xmax (htup-cid tuple))))
              physical)))
        (let ((values (copy-seq (htup-values tuple))))
          (loop for value across reuse for i from 0
                when value do (setf (aref values i) value))
          (toast-plan-tuple values columns :external-p nil)))))

(defun vacuum-full-copy-tuple (source-table source-relfilenode target-table
                               target-relfilenode block offnum oldest-xmin
                               freeze-cutoff)
  (let ((tuple (heapam-get-tuple
                source-relfilenode block offnum
                (pg-class-columns source-table))))
    (when (and tuple
               (not (tuple-prunable-p (htup-xmin tuple)
                                      (htup-xmax tuple) oldest-xmin)))
      (let* ((xmin (htup-xmin tuple))
             (xmax (htup-xmax tuple))
             (copy-xmin
               (vacuum-normalized-xmin (xid32-of xmin) xmin freeze-cutoff))
             (copy-xmax
               (vacuum-normalized-xmax (xid32-of xmax) xmax)))
        (multiple-value-bind (target-block target-offnum)
            (heapam-insert target-relfilenode
                           (pg-class-columns source-table)
                           (vacuum-full-rewrite-values source-table target-table tuple copy-xmin copy-xmax)
                           copy-xmin (htup-cid tuple))
          (unless (zerop copy-xmax)
            (let ((page (buf-read target-relfilenode target-block)))
              (multiple-value-bind (offset flags len)
                  (page-get-lp page target-offnum)
                (declare (ignore flags len))
                (page-set-u32 page (+ offset +heap-tuple-xmax-off+)
                              (xid32-of copy-xmax)))
              (with-wal-page-batch
                (buf-write target-relfilenode target-block page :main :take-ownership)
                (visibilitymap-clear target-relfilenode target-block))
              (mark-dirty target-relfilenode)))
          t)))))

(defun vacuum-full-copy-heap (table target-table target-relfilenode oldest-xmin
                              freeze-cutoff)
  "Copy every non-prunable tuple version to compact detached storage."
  (let* ((source-relfilenode (pg-class-relfilenode table))
         (nblocks (buf-nblocks source-relfilenode))
         (copied 0))
    (dotimes (block nblocks)
      (check-for-interrupts)
      (with-buf-read-page (page source-relfilenode block)
        (when page
          (loop for offnum from 1 to (page-lp-count page)
                do (multiple-value-bind (off flags len)
                       (page-get-lp page offnum)
                     (declare (ignore off len))
                     (when (and (= flags +lp-normal+)
                                (vacuum-full-copy-tuple
                                 table source-relfilenode target-table target-relfilenode
                                 block offnum oldest-xmin freeze-cutoff))
                       (incf copied)))))))
    ;; FULL starts with an empty visibility map and counts every copied version.
    (setf (pg-class-vacuum-page-estimate target-table)
          (list target-relfilenode 1 0 0 (buf-nblocks target-relfilenode) copied))))

(defun vacuum-full-freeze-cutoff (table oldest-xmin next-xid)
  (vacuum-compute-freeze-cutoff
   (pg-class-relfrozenxid table) oldest-xmin next-xid))

(defun vacuum-full-reserve-storage (table indexes new-table new-indexes)
  "Reserve detached relfilenodes durably while the relation gates are held."
  (with-current-table-index-set (table indexes)
    (setf (pg-class-relfilenode new-table) (allocate-oid))
    (setf (pg-class-indexes new-table)
          (copy-list (pg-class-indexes table)))
    (when (pg-class-toast table)
      (let ((toast (copy-pg-toast (pg-class-toast table))))
        (setf (pg-toast-relfilenode toast) (allocate-oid)
              (pg-toast-index-relfilenode toast) (allocate-oid)
              (pg-toast-vacuum-page-estimate toast) nil
              (pg-class-toast new-table) toast)))
    (loop for old-index in indexes
          for new-index in new-indexes
          do (setf (pg-index-relfilenode new-index) (allocate-oid)))
    (save-catalog)
    (mapcan #'index-build-routine-bindings indexes)))

(defun vacuum-full-publish (db table indexes new-table new-indexes
                            &key on-wal-appended routine-bindings)
  "Publish replacement metadata, retaining files once its WAL record is complete."
  (let ((old-relfilenodes
          (append (list (pg-class-relfilenode table))
                  (mapcar #'pg-index-relfilenode indexes)
                  (when (and (pg-class-toast table)
                             (not (eq (pg-class-toast table) (pg-class-toast new-table))))
                    (list (pg-toast-relfilenode (pg-class-toast table))
                          (pg-toast-index-relfilenode (pg-class-toast table)))))))
    (with-current-table-index-set (table indexes)
      ;; A concurrent type-name displacement preserves the live descriptor identity.
      (setf (pg-class-row-array-name new-table) (pg-class-row-array-name table))
      (validate-index-build-routine-bindings routine-bindings #'sql-stored-routine-by-oid)
      (let ((old-flush-generation (wal-catalog-flush-generation))
            (wal-appended nil))
        (setf (gethash (pg-class-name new-table) (database-tables db))
              new-table)
        (dolist (new-index new-indexes)
          (setf (gethash (pg-index-name new-index) (database-indexes db))
                new-index))
        (handler-case
            (let ((*wal-vacuum-full-publication* t))
              (save-catalog
               :deferred-relations old-relfilenodes
               :on-record-appended
               (lambda ()
                 (setf wal-appended t)
                 (when on-wal-appended
                   (funcall on-wal-appended)))))
          (error (condition)
            (cond
              ((> (wal-catalog-flush-generation) old-flush-generation)
               ;; Recovery will replay the durable catalog. Retire the old
               ;; files best-effort without replacing the original error.
               (ignore-errors (catalog-refresh-oldest-relfrozenxid))
               (dolist (relfilenode old-relfilenodes)
                 (ignore-errors (smgr-forget relfilenode :delete t)))
               (error condition))
              (t
               (unless wal-appended
                 ;; No complete terminal catalog record can own the
                 ;; replacement files, so restoring the old metadata is safe.
                 (setf (gethash (pg-class-name table) (database-tables db))
                       table)
                 (dolist (index indexes)
                   (setf (gethash (pg-index-name index)
                                  (database-indexes db))
                         index)))
               ;; If WAL append completed, recovery may still replay it. Keep
               ;; replacement metadata and both file sets in that case.
               (error condition)))))
        (sb-thread:with-mutex (*maintenance-counters-lock*)
          (reset-maintenance-heap-under-lock (pg-class-relfilenode new-table)
                                             :previous (pg-class-relfilenode table))
          (when (pg-class-toast new-table)
            (reset-maintenance-heap-under-lock (pg-toast-relfilenode (pg-class-toast new-table))
                                               :previous (pg-toast-relfilenode (pg-class-toast table)))))))
    (values)))

(defun vacuum-full-table (table &key freeze-p)
  "Rewrite TABLE and all its indexes under exclusive relation build gates.
Use one data removal horizon for the heap rewrite and index builds."
  (let ((db (with-write-lock (current-database))))
    (call-with-table-rewrite-locks
     table
     (lambda (table indexes)
       (let* ((*current-snapshot* (refresh-statement-snapshot))
              ;; Keep FULL's original registered snapshot in the removal
              ;; horizon. PostgreSQL does not set PROC_IN_VACUUM for FULL,
              ;; since index expressions may consult other relations.
              (oldest-xmin (vacuum-data-oldest-xmin))
              (freeze-cutoff
                (if freeze-p oldest-xmin
                    (vacuum-full-freeze-cutoff table oldest-xmin (next-full-xid))))
              (new-table (copy-pg-class table))
              (new-indexes (mapcar #'copy-pg-index indexes))
              (new-relfilenodes nil)
              (routine-bindings nil)
              (keep-replacement-files nil))
         (setf (pg-class-indexes new-table)
               (copy-list (pg-class-indexes table)))
         (with-error-cleanup
             (condition
              (unless keep-replacement-files
                (when new-relfilenodes
                  (ignore-errors
                   (wal-discard-relation-pages new-relfilenodes))
                  (dolist (relfilenode new-relfilenodes)
                    (ignore-errors
                     (smgr-forget relfilenode :delete t))))))
           (setf routine-bindings (vacuum-full-reserve-storage table indexes new-table new-indexes))
           (setf new-relfilenodes
                 (append (list (pg-class-relfilenode new-table))
                         (mapcar #'pg-index-relfilenode new-indexes)
                         (when (pg-class-toast new-table)
                           (list (pg-toast-relfilenode (pg-class-toast new-table))
                                 (pg-toast-index-relfilenode (pg-class-toast new-table))))))
           (smgr-create (pg-class-relfilenode new-table))
           (when (pg-class-toast new-table)
             (smgr-create (pg-toast-relfilenode (pg-class-toast new-table)))
             (btree-init (pg-toast-index-relfilenode (pg-class-toast new-table))))
           (let ((new-heap-relfilenode (pg-class-relfilenode new-table)))
             (vacuum-full-copy-heap table new-table new-heap-relfilenode oldest-xmin freeze-cutoff)
             (loop for old-index in indexes
                   for new-index in new-indexes
                   for was-valid = (pg-index-valid-p old-index)
                   do (initialize-index-storage new-index)
                      (build-index-entries
                       new-index new-table :removal-horizon oldest-xmin
                       :unique (and was-valid
                                    (pg-index-unique-p old-index))
                       :name (pg-index-name old-index))
                      (setf (pg-index-valid-p new-index) was-valid))
             (wal-commit-maintenance)
             (dolist (new-index new-indexes)
               (fsync-index new-index))
             (smgr-fsync new-heap-relfilenode)
             (when (pg-class-toast new-table)
               (smgr-fsync (pg-toast-relfilenode (pg-class-toast new-table)))
               (smgr-fsync (pg-toast-index-relfilenode (pg-class-toast new-table))))
             (setf (pg-class-relfrozenxid new-table)
                   (max (or (pg-class-relfrozenxid table)
                            +first-normal-xid+)
                        freeze-cutoff))
             (when (pg-class-toast new-table)
               (setf (pg-toast-relfrozenxid (pg-class-toast new-table))
                     (pg-class-relfrozenxid new-table))))
           (wal-test-pause :after-vacuum-full-build)
           (vacuum-full-publish
            db table indexes new-table new-indexes
            :routine-bindings routine-bindings
            :on-wal-appended
            (lambda () (setf keep-replacement-files t)))))))))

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
  "Run one maintenance job with its own database backend and snapshot bindings."
  (let ((*backend* (make-backend :database (database-name database)
                                 :application-name application-name))
        (*current-snapshot* nil))
    (unwind-protect (funcall function)
      (end-backend-session))))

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

(defconstant +maintenance-survey-pages-per-pass+ 256)

(defstruct maintenance-survey-target
  database table node generation toast-oid
  counters revision)

(defstruct maintenance-survey
  incarnation
  pending deferred)

(defun maintenance-survey-inventory (&key include-partition-parents-p)
  "Capture physical targets, optionally adding storage-free parent counters."
  (with-write-lock
    (loop for database being the hash-values of (catalog-databases *catalog*)
          append (loop for table being the hash-values of (database-tables database)
                       for node = (pg-class-relfilenode table)
                       for toast = (pg-class-toast table)
                       when node
                         collect (make-maintenance-survey-target
                                  :database database :table table :node node
                                  :generation (pg-class-heap-generation table))
                       when (and node toast)
                         collect (make-maintenance-survey-target
                                  :database database :table table :node (pg-toast-relfilenode toast)
                                  :toast-oid (pg-toast-oid toast)
                                  :generation (pg-class-heap-generation table))
                       when (and include-partition-parents-p
                                 (pg-class-partitioning table))
                         collect (make-maintenance-survey-target
                                  :database database :table table
                                  :node (table-admission-node table)
                                  :generation (pg-class-heap-generation table))))))

(defun maintenance-survey-counter-entry (target)
  "Return NIL if a completed vacuum or TRUNCATE superseded the partial estimate."
  (let* ((node (maintenance-survey-target-node target))
         (current (gethash node *maintenance-counters*))
         (captured (maintenance-survey-target-counters target)))
    (if captured
        (when (and (eq captured current)
                   (= (maintenance-survey-target-revision target)
                      (maintenance-counters-vacuum-revision current)))
          current)
        (let ((entry (ensure-maintenance-counters-under-lock node)))
          (setf (maintenance-survey-target-counters target) entry
                (maintenance-survey-target-revision target)
                (maintenance-counters-vacuum-revision entry))
          entry))))

(defun maintenance-target-current-p (database table node generation)
  (with-write-lock
    (maintenance-target-current-under-lock-p database table node generation)))

(defun maintenance-survey-target-current-p (target)
  "Check the surveyed heap identity across metadata-only catalog changes."
  (with-write-lock
    (let* ((captured-db (maintenance-survey-target-database target))
           (database (gethash (database-name captured-db) (catalog-databases *catalog*)))
           (captured-table (maintenance-survey-target-table target))
           (oid (pg-class-oid captured-table)))
      (when (and database (eql (database-oid database) (database-oid captured-db)))
        (let* ((tables (database-tables database))
               (named (gethash (pg-class-name captured-table) tables))
               (table (if (and named (eql oid (pg-class-oid named)))
                          named
                          (loop for relation being the hash-values of tables
                                when (eql oid (pg-class-oid relation)) return relation))))
          (and table
               (if (maintenance-survey-target-toast-oid target)
                   (let ((toast (pg-class-toast table)))
                     (and toast
                          (eql (maintenance-survey-target-toast-oid target) (pg-toast-oid toast))
                          (eql (maintenance-survey-target-node target) (pg-toast-relfilenode toast))
                          (eql (pg-class-relfilenode captured-table) (pg-class-relfilenode table))))
                   (eql (maintenance-survey-target-node target) (pg-class-relfilenode table)))
               (eql (maintenance-survey-target-generation target) (pg-class-heap-generation table))))))))

(defun scan-maintenance-survey-target (target)
  "Read one bounded heap slice. Return true when the target needs another attempt."
  (let* ((node (maintenance-survey-target-node target))
         (nodes (if (maintenance-survey-target-toast-oid target)
                    (list (pg-class-relfilenode (maintenance-survey-target-table target)) node)
                    (list node))))
    (with-acquired-relation-locks
        (relations token
                   (lambda (publish) (acquire-relation-maintenance-locks nodes publish nil nil))
                   #'release-relation-maintenance-locks)
      (unless relations (return-from scan-maintenance-survey-target t))
      (unless (maintenance-survey-target-current-p target)
        (return-from scan-maintenance-survey-target nil))
      (let ((entry (sb-thread:with-mutex (*maintenance-counters-lock*)
                     (maintenance-survey-counter-entry target))))
        (when (and entry (integerp (maintenance-counters-survey-next-block entry)))
          (let* ((nblocks (buf-nblocks node))
                 (start (maintenance-counters-survey-next-block entry))
                 (end (min nblocks (+ start +maintenance-survey-pages-per-pass+)))
                 (dead (count-recovered-dead-tuples node start end (maintenance-recovery-xid-floor))))
            (sb-thread:with-mutex (*maintenance-counters-lock*)
              (sb-sys:without-interrupts
                (incf (maintenance-counters-dead entry) dead)
                (setf (maintenance-counters-survey-next-block entry)
                      (if (< end nblocks) end :complete))))
            (< end nblocks)))))))

(defun run-maintenance-survey-slice (survey)
  "Measure at most one slice per pass, rotating past busy or unfinished heaps."
  (unless (eq (maintenance-survey-incarnation survey) *wal-storage-incarnation*)
    (setf (maintenance-survey-pending survey) (maintenance-survey-inventory)
          (maintenance-survey-deferred survey) nil
          (maintenance-survey-incarnation survey) *wal-storage-incarnation*))
  (unless (maintenance-survey-pending survey)
    (setf (maintenance-survey-pending survey) (nreverse (maintenance-survey-deferred survey))
          (maintenance-survey-deferred survey) nil))
  (let ((target (pop (maintenance-survey-pending survey))))
    (when target
      (handler-case
          (when (scan-maintenance-survey-target target)
            (push target (maintenance-survey-deferred survey)))
        (pg-error (condition)
          (when (fatal-error-p condition) (error condition))
          (format *error-output* "~&autovacuum startup survey: ~a~%" condition))))))

(defconstant +maintenance-retry-delay+ (* 5 internal-time-units-per-second))

(defvar *maintenance-vacuum-retry-after* nil
  "The scheduler thread's vacuum retry map during one dispatch pass.
A registered ANALYZE job can also run the VACUUM phase on its heap.")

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

(defun dispatch-autovacuum-job (job retry-after stop-requested-p &optional (selection :autovacuum))
  (when (and job (not (funcall stop-requested-p)))
    (invoke-maintenance-source
     :autovacuum
     (lambda () (perform-automatic-maintenance job retry-after stop-requested-p selection)))
    t))

(defstruct maintenance-scheduler
  thread
  (wake (sb-thread:make-semaphore))
  stop-requested-p)

(defvar *maintenance-scheduler* nil)
(defvar *maintenance-scheduler-closed-p* nil)
(defvar *maintenance-scheduler-lock* (sb-thread:make-mutex :name "maintenance scheduler"))

(defun maintenance-scheduler-stop-p (scheduler)
  (or (shutdown-in-progress-p)
      (sb-thread:with-mutex (*maintenance-scheduler-lock*)
        (maintenance-scheduler-stop-requested-p scheduler))))

(defvar *maintenance-job-sources* nil
  "Ordered names and relation-job selectors sharing the primary maintenance worker.")

(defun register-maintenance-job-source (name selector)
  "Register a bounded selector returning DATABASE, TABLE, NODE, the captured
PG-CLASS-HEAP-GENERATION, and a job function. NODE is NIL only for a
storage-free RANGE parent.
A NIL database means no ready job. The job function receives a stop predicate
and must recheck the captured incarnation under its own operation-specific gates."
  (check-type name (and symbol (not null)))
  (check-type selector function)
  (when (eq name :autovacuum)
    (error "autovacuum is a reserved maintenance job source"))
  (sb-thread:with-mutex (*maintenance-scheduler-lock*)
    (setf *maintenance-job-sources*
          (append (remove name *maintenance-job-sources* :key #'car :test #'eq)
                  (list (cons name selector))))
    (when *maintenance-scheduler*
      (sb-thread:signal-semaphore (maintenance-scheduler-wake *maintenance-scheduler*))))
  name)

(defun unregister-maintenance-job-source (name)
  "Prevent subsequent polls. A pass that already captured the source may finish."
  (sb-thread:with-mutex (*maintenance-scheduler-lock*)
    (setf *maintenance-job-sources*
          (remove name *maintenance-job-sources* :key #'car :test #'eq)))
  (values))

(defun invoke-maintenance-source (name function)
  "Contain a failed turn without masking fatal server errors.
A selector returns a database or NIL, so :FAILED always consumes the turn."
  (handler-case-nonfatal (funcall function)
                         (condition
                          ;; A phase's private backend may have already unwound.
                          (when *wal-poisoned* (error condition))
                          (format *error-output* "~&maintenance job ~a: ~a~%" name condition)
                          :failed)))

(defun dispatch-registered-maintenance-job (source stop-p)
  "Revalidate a selected heap or storage-free RANGE parent before dispatch.
The job must recheck its policy and catalog basis under its own gates."
  (multiple-value-bind (database table node generation job)
      (invoke-maintenance-source
       (car source)
       (lambda ()
         (multiple-value-bind (database table node generation job) (funcall (cdr source))
           (when database
             (check-type database database)
             (check-type table pg-class)
             (check-type node (or null integer))
             (when (null node)
               (unless (and (pg-class-partitioning table)
                            (null (pg-class-relfilenode table)))
                 (error "storage-free maintenance target must be a RANGE parent")))
             (check-type job function)
             (check-type generation (integer 0)))
           (values database table node generation job))))
    (or (eq database :failed)
        (when (and database (not (funcall stop-p))
                   (maintenance-target-current-p database table node generation)
                   (not (funcall stop-p)))
          (call-with-maintenance-backend
           database (string-downcase (symbol-name (car source)))
           (lambda () (invoke-maintenance-source (car source) (lambda () (funcall job stop-p)))))
          t))))

(defun next-mandatory-vacuum-job (next-xid oldest retry-after now attempted
                                  &optional (max-age +autovacuum-freeze-max-age+) local-deadline)
  "Try each ready overdue heap once before reopening the round.
At the round boundary let ordinary sources take one dispatch pass."
  (let ((job (when (or (and oldest (> (- next-xid oldest) max-age))
                       (and local-deadline (> next-xid local-deadline)))
               (mandatory-vacuum-candidate next-xid retry-after now max-age attempted))))
    (if job
        (setf (gethash (fourth job) attempted) t)
        (clrhash attempted))
    job))

(defun maintenance-dispatch-pass (retry-after stop-p survey last-source mandatory-attempted)
  (unless (funcall stop-p)
    (let ((*maintenance-vacuum-retry-after* retry-after)
          (now (get-internal-real-time))
          (next-xid (next-full-xid))
          (oldest *catalog-oldest-relfrozenxid*))
      (maphash (lambda (key deadline)
                 (when (<= deadline now) (remhash key retry-after)))
               retry-after)
      (when (dispatch-autovacuum-job
             (next-mandatory-vacuum-job next-xid oldest retry-after now mandatory-attempted
                                        (installed-autovacuum-freeze-max-age)
                                        *catalog-earliest-table-freeze-deadline*)
             retry-after stop-p :mandatory)
        (return-from maintenance-dispatch-pass last-source))
      (let* ((enabled-p (autovacuum-enabled-p))
             (registered (sb-thread:with-mutex (*maintenance-scheduler-lock*)
                           *maintenance-job-sources*))
             (sources (cons (cons :autovacuum nil) registered))
             (tail (cdr (member last-source sources :key #'car :test #'eq)))
             (ordered (append tail (ldiff sources tail))))
        (when enabled-p (run-maintenance-survey-slice survey))
        (or (loop for source in ordered
                  until (funcall stop-p)
                  when (if (cdr source)
                           (dispatch-registered-maintenance-job source stop-p)
                           (dispatch-autovacuum-job
                            (ordinary-vacuum-candidate retry-after now enabled-p) retry-after stop-p))
                    return (car source))
            last-source)))))

(defvar *maintenance-poll-delay* nil
  "Seconds until the next pass, dynamically bound only in the scheduler.")

(defun request-maintenance-follow-up ()
  "Recheck the rotating queue promptly after a committed action.
Keep a short nap between turns to bound wakeups during a sustained backlog."
  (when *maintenance-poll-delay*
    (setf *maintenance-poll-delay* 0.005)))

(defun maintenance-scheduler-main (scheduler)
  (let ((retry-after (make-hash-table :test #'equal))
        (survey (make-maintenance-survey))
        (mandatory-attempted (make-hash-table :test #'equal))
        (last-source nil))
    (flet ((stop-p () (maintenance-scheduler-stop-p scheduler)))
      (loop for *maintenance-poll-delay* = 1
            until (stop-p)
            do (unless (recovery-in-progress-p)
                 (handler-case-nonfatal
                  (call-with-live-operation
                   (lambda ()
                     (setf last-source
                           (maintenance-dispatch-pass retry-after #'stop-p survey last-source
                                                      mandatory-attempted)))
                   nil)
                  (condition
                   ;; A job's backend can already have unwound here.
                   (when *wal-poisoned* (error condition))
                   (format *error-output* "~&maintenance scheduler pass failed: ~a~%" condition))))
               (sb-thread:wait-on-semaphore (maintenance-scheduler-wake scheduler)
                                            :timeout *maintenance-poll-delay*)))))

(defun start-maintenance-scheduler ()
  "Start the single maintenance worker independently of extension worker capacity."
  (unless (shutdown-in-progress-p)
    (sb-thread:with-mutex (*maintenance-scheduler-lock*)
      (unless *maintenance-scheduler-closed-p*
        (or *maintenance-scheduler*
            (let ((scheduler (make-maintenance-scheduler)))
              (sb-sys:without-interrupts
                (setf (maintenance-scheduler-thread scheduler)
                      (sb-thread:make-thread
                       (lambda ()
                         (handler-case (maintenance-scheduler-main scheduler)
                           (error (condition)
                             (format *error-output* "~&maintenance scheduler stopped: ~a~%" condition))))
                       :name "maintenance scheduler")
                      *maintenance-scheduler* scheduler))))))))

(defun stop-maintenance-scheduler ()
  "Wake and join the scheduler outside live admission before storage shutdown."
  (when (plusp *live-operation-depth*)
    (error "maintenance scheduler shutdown requires no operation admission"))
  (let ((scheduler
          (sb-thread:with-mutex (*maintenance-scheduler-lock*)
            (setf *maintenance-scheduler-closed-p* t)
            (when *maintenance-scheduler*
              (setf (maintenance-scheduler-stop-requested-p *maintenance-scheduler*) t)
              (sb-thread:signal-semaphore (maintenance-scheduler-wake *maintenance-scheduler*))
              *maintenance-scheduler*))))
    (when scheduler
      (let ((timeout (list :timeout)))
        (when (eq timeout (sb-thread:join-thread (maintenance-scheduler-thread scheduler)
                                                 :timeout 5 :default timeout))
          (error "maintenance scheduler did not stop before storage shutdown")))))
  (values))
