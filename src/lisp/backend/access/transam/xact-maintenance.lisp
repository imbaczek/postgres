;;;; Track DML and ANALYZE counters through statement, savepoint and transaction exits.

(in-package #:pg)

(defstruct analyze-counters
  "Cumulative analysis statistics follow the table across heap rewrites."
  (changes 0)
  ;; Runtime watermark: committed changes acknowledged by completed ANALYZE.
  ;; Keeping it with the counters lets a delayed catalog batch leave later DML
  ;; pending, even when another ANALYZE has already advanced the baseline.
  (analyzed-through 0)
  (count 0)
  last
  (total-ms 0)
  (auto-count 0)
  last-auto
  (total-auto-ms 0))

(defstruct maintenance-counters
  (inserted 0)
  (dead 0)
  (live-delta 0)
  (analyze (make-analyze-counters))
  (analyze-retry-at 0)
  (vacuum-revision 0)
  (survey-next-block 0))

(defvar *maintenance-counters* (make-hash-table :test #'eql))
(defvar *maintenance-counters-lock* (sb-thread:make-mutex :name "maintenance counters"))

(defvar *maintenance-statement-writes* nil
  "When bound to a non-NIL marker, tally published heap versions for one DML statement.")

(defun maintenance-statement-write-entry (node replacement)
  (find-if (lambda (entry)
             (and (eql node (first entry)) (eq replacement (second entry))))
           (rest *maintenance-statement-writes*)))

(defun note-maintenance-heap-publish (node count)
  (when (and *maintenance-statement-writes* *backend* (backend-xid *backend*))
    (let* ((replacement (current-relation-replacement node :main))
           (entry (maintenance-statement-write-entry node replacement)))
      (if entry
          (incf (third entry) count)
          (push (list node replacement count) (rest *maintenance-statement-writes*))))))

(defstruct dml-scratch
  "Private to one frontend loop. Only retired, unborrowed pages and cleared
batch maps survive statement cleanup. The write journal is statement-local."
  (pages (make-array 2 :fill-pointer 0 :initial-element nil) :read-only t)
  (batch-maps (cons nil nil) :read-only t))

(defvar *session-dml-scratch* nil)

(defmacro with-wal-write-scratch (&body body)
  "Reuse retired pages and cleared WAL batch maps across a sequence of writes.
Keep nested overrides and give callers outside a frontend their own scratch."
  (let ((scratch (gensym "SCRATCH")))
    `(let* ((,scratch (or *session-dml-scratch* (make-dml-scratch)))
            (*wal-dirty-page-recycle-pool*
              (or *wal-dirty-page-recycle-pool* (dml-scratch-pages ,scratch)))
            (*wal-page-batch-scratch*
              (or *wal-page-batch-scratch* (dml-scratch-batch-maps ,scratch))))
       ,@body)))

(defun call-with-maintenance-statement (function)
  "Journal partial heap writes on unwind before the transaction or savepoint aborts."
  (with-wal-write-scratch
    (let ((*maintenance-statement-writes* (list t))
          (completed-p nil))
      (unwind-protect
           (multiple-value-prog1 (funcall function) (setf completed-p t))
        (when (and (not completed-p) *backend* (backend-xid *backend*))
          (loop for (node replacement count) in (rest *maintenance-statement-writes*)
                when (plusp count)
                  do (push (list node count 0 0 replacement)
                           (backend-maintenance-changes *backend*))))))))

(defun note-maintenance-changes (relfilenode inserted updated deleted)
  "Record completed foreground data changes in the current transaction."
  (when (and *backend* (backend-xid *backend*) (plusp (+ inserted updated deleted)))
    (sb-sys:without-interrupts
      (let* ((replacement (current-relation-replacement relfilenode :main))
             (entry (maintenance-statement-write-entry relfilenode replacement)))
        (push (list relfilenode inserted updated deleted replacement)
              (backend-maintenance-changes *backend*))
        (when entry (decf (third entry) (+ inserted updated)))))))

(defun analyze-rewrite-history (source)
  "Capture the old heap's committed statistics and this transaction's changes
separately. A later TRUNCATE discards only the latter. The rewrite already
owns exclusive admission on SOURCE, and savepoint rollback drops this record."
  (let ((changes 0))
    (loop for (node inserted updated deleted nil history) in (backend-maintenance-changes *backend*)
          when (eql node source)
            do (cond (inserted (incf changes (+ inserted updated deleted)))
                     (history (return-from analyze-rewrite-history
                                (cons (car history) (+ changes (cdr history)))))
                     (t (return))))
    (sb-thread:with-mutex (*maintenance-counters-lock*)
      (let ((entry (gethash source *maintenance-counters*)))
        (cons (if entry
                  (maintenance-counters-analyze entry)
                  (make-analyze-counters))
              changes)))))

(defun staged-analyze-counters (node)
  "Return the committed counters inherited by a provisional heap. The creating
transaction can see its new storage, but its own changes are still pending."
  (when (and *backend* (backend-catalog-transaction *backend*))
    (loop for (target nil nil nil nil history) in (backend-maintenance-changes *backend*)
          when (and (eql target node) history)
            return (car history))))

(defun note-maintenance-storage-reset (relfilenode &key retired-p rewrite-from truncate-p)
  "Journal the new storage identity and any history inherited from a heap rewrite."
  (let ((history
          (cond (rewrite-from (analyze-rewrite-history rewrite-from))
                (truncate-p
                 (let ((prior (staged-analyze-counters relfilenode)))
                   (when prior (cons prior 0)))))))
    (push (list relfilenode nil nil nil
                (if retired-p :retired (current-relation-replacement relfilenode :main))
                history)
          (backend-maintenance-changes *backend*))))

(defun ensure-maintenance-counters-under-lock (node)
  (or (gethash node *maintenance-counters*)
      (setf (gethash node *maintenance-counters*) (make-maintenance-counters))))

(defun reset-maintenance-heap-under-lock (node &key (previous node) history)
  "Reset physical tallies on TRUNCATE or rewrite. A staged rewrite journals
the committed counters and surviving changes. FULL transfers them directly."
  (let* ((old (gethash previous *maintenance-counters*))
         (stats (cond (history (copy-analyze-counters (car history)))
                      (old (maintenance-counters-analyze old))
                      (t (make-analyze-counters)))))
    (when history (incf (analyze-counters-changes stats) (cdr history)))
    (setf (gethash node *maintenance-counters*)
          (make-maintenance-counters :analyze stats :survey-next-block :complete))
    (unless (eql previous node)
      (remhash previous *maintenance-counters*))))

(defun capture-analyze-report-watermark (node)
  "Capture the committed DML watermark and completion time for a deferred report."
  (sb-thread:with-mutex (*maintenance-counters-lock*)
    (let* ((entry (ensure-maintenance-counters-under-lock node))
           (stats (maintenance-counters-analyze entry)))
      (values (+ (analyze-counters-analyzed-through stats)
                 (analyze-counters-changes stats))
              (postgres-current-timestamp)))))

(defun report-analyze (node automatic-p start &key completed-at through)
  "Report successful analysis without erasing DML committed after its sample.
THROUGH is captured when a deferred catalog target finishes. Its runtime
watermark advances monotonically, so overlapping reports acknowledge each
committed change at most once."
  (sb-thread:with-mutex (*maintenance-counters-lock*)
    (let* ((entry (ensure-maintenance-counters-under-lock node))
           (stats (maintenance-counters-analyze entry))
           (now (or completed-at (postgres-current-timestamp)))
           (baseline (analyze-counters-analyzed-through stats))
           (watermark (or through (+ baseline (analyze-counters-changes stats))))
           (advance (max 0 (- watermark baseline)))
           ;; TimestampDifferenceMilliseconds rounds up and caps at INT_MAX.
           (elapsed (min #x7fffffff (max 0 (ceiling (- now start) 1000)))))
      (decf (analyze-counters-changes stats)
            (min advance (analyze-counters-changes stats)))
      (setf (analyze-counters-analyzed-through stats) (max baseline watermark))
      (if automatic-p
          (progn
            (incf (analyze-counters-auto-count stats))
            (incf (analyze-counters-total-auto-ms stats) elapsed)
            (setf (analyze-counters-last-auto stats)
                  (max now (or (analyze-counters-last-auto stats) now))
                  (maintenance-counters-analyze-retry-at entry) (get-internal-real-time)))
          (progn
            (incf (analyze-counters-count stats))
            (incf (analyze-counters-total-ms stats) elapsed)
            (setf (analyze-counters-last stats)
                  (max now (or (analyze-counters-last stats) now)))))))
  (values))

(defun note-maintenance-created-heaps (heap &optional toast-heap)
  "Mark the recovery survey complete for a newly created table and its TOAST heap.
Preserve existing tallies. The caller holds the catalog write lock until both
heaps have been registered."
  (sb-thread:with-mutex (*maintenance-counters-lock*)
    (dolist (node (list heap toast-heap))
      (when node
        (let ((counters (ensure-maintenance-counters-under-lock node)))
          (setf (maintenance-counters-survey-next-block counters) :complete)))))
  (values))

(defun restore-maintenance-savepoint (backend checkpoint)
  "Treat new physical tuple versions discarded by a savepoint as dead."
  (loop for entries on (backend-maintenance-changes backend)
        until (eq entries checkpoint)
        do (push (first entries) (backend-maintenance-aborted-changes backend)))
  (setf (backend-maintenance-changes backend) checkpoint))

(defun publish-maintenance-changes (backend committed-p)
  "Publish activity for surviving heap versions after CLOG records the outcome."
  (let* ((pending (backend-maintenance-changes backend))
         (discarded (backend-maintenance-aborted-changes backend))
         ;; PENDING is newest first. A second TRUNCATE discards the first replacement.
         (resets (when committed-p
                   (loop with latest = nil
                         for change in pending
                         when (and (null (second change)) (not (assoc (first change) latest)))
                           do (push change latest)
                         finally (return latest)))))
    (when (or pending discarded)
      (sb-thread:with-mutex (*maintenance-counters-lock*)
        (dolist (reset resets)
          (let ((node (first reset)))
            (if (eq (fifth reset) :retired)
                (remhash node *maintenance-counters*)
                (reset-maintenance-heap-under-lock node :history (sixth reset)))))
        (flet ((publish (changes commit-p)
                 (loop for (node inserted updated deleted replacement) in changes
                       when (and inserted
                                 (if committed-p
                                     ;; With no surviving reset, the original heap wins.
                                     (eq replacement (fifth (assoc node resets :test #'eql)))
                                     (null replacement)))
                         do (let ((counters (ensure-maintenance-counters-under-lock node)))
                              (if commit-p
                                  (progn
                                    (incf (analyze-counters-changes (maintenance-counters-analyze counters))
                                          (+ inserted updated deleted))
                                    (incf (maintenance-counters-inserted counters) inserted)
                                    (incf (maintenance-counters-dead counters) (+ updated deleted))
                                    (incf (maintenance-counters-live-delta counters) (- inserted deleted)))
                                  (incf (maintenance-counters-dead counters) (+ inserted updated)))))))
          (publish pending committed-p)
          (publish discarded nil))))
    (setf (backend-maintenance-changes backend) nil
          (backend-maintenance-aborted-changes backend) nil)))
