;;;; Reconstruct dead-tuple estimates from recovered heaps in bounded slices.

(in-package #:pg)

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
