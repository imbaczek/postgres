;;;; exec_brin.lisp -- Physical range maintenance and SQL entry points.

(in-package #:pg)

(defun brin-collect-summaries (index table start pending horizon)
  "Measure the heap after the placeholder is visible to writers. Keep
every version that VACUUM cannot remove, including uncommitted inserts.
Skip spans covered by completed summaries on the same map page."
  (let ((width (brin-pages-per-range index))
        (blocks (buf-nblocks (pg-class-relfilenode table))))
    (loop for first = (position-if #'identity pending)
            then (position-if #'identity pending :start past)
          while first
          for past = (or (position nil pending :start first) (length pending))
          do (map-lossy-index-build-values
              index table *current-snapshot* horizon
              (lambda (block offset value)
                (declare (ignore offset))
                (brin-add-value (svref pending (- (floor block width) start)) value))
              :first-block (* width (+ start first))
              :past-block (min blocks (* width (+ start past)))))))

(defun brin-summarize-ranges (index table block horizon &key complete-only)
  "Summarize the range containing heap BLOCK, or every missing range
when BLOCK is NIL. As in brinsummarize, VACUUM skips the partial tail.
The caller excludes other maintainers and DDL but admits writers."
  (let* ((width (brin-pages-per-range index))
         (blocks (buf-nblocks (pg-class-relfilenode table)))
         (limit (if complete-only (floor blocks width) (ceiling blocks width)))
         (first (if block (floor block width) 0))
         (end (if block (min limit (1+ first)) limit))
         (count 0))
    (loop for start = first then stop
          while (< start end)
          for stop = (min end (* (brin-map-block start) +brin-slots-per-page+))
          do (check-for-interrupts)
             (check-vacuum-stop)
             (let ((pending (brin-begin-summaries index start stop)))
               (when pending
                 (wal-test-pause :brin-after-placeholder)
                 (brin-collect-summaries index table start pending horizon)
                 (wal-test-pause :brin-before-publication)
                 (check-for-interrupts)
                 (check-vacuum-stop)
                 (incf count (brin-finish-summaries index start pending))
                 (wal-test-pause :brin-after-publication))))
    count))

(defun brin-vacuum-cleanup (index table horizon)
  "As in brinvacuumcleanup, only complete missing ranges. Explicit
summarization also covers a partial append tail."
  (brin-summarize-ranges index table nil horizon :complete-only t))

(defun brin-maintenance-target (oid)
  "Resolve the current generation under catalog exclusion. As in
sql-class-row, physical relations belong to the bootstrap role."
  (multiple-value-bind (user superuser-p) (sql-current-role-identity)
    (with-write-lock
      (let ((index (find-index-by-oid oid)))
        (unless index
          (let* ((system (find oid +sql-system-relations+ :key #'sql-system-relation-descriptor-oid))
                 (name (if system (sql-system-relation-descriptor-name system)
                           (sql-public-relation-name-by-oid oid (current-database)))))
            (when name (ereport "42809" "\"~a\" is not an index" name))
            (ereport "XX000" "could not open relation with OID ~d" oid)))
        (unless (and (eq (pg-index-method index) :brin) (pg-index-relfilenode index))
          (ereport "42809" "\"~a\" is not a BRIN index" (pg-index-name index)))
        (unless (or superuser-p (eql user +bootstrap-role-oid+)
                    (and user (sql-role-membership-p user +bootstrap-role-oid+ :usage)))
          (ereport "42501" "must be owner of index ~a" (pg-index-name index)))
        (let ((table (find-table-by-oid (pg-index-table-oid index))))
          (unless (and table (pg-index-valid-p index))
            (ereport "55000" "index \"~a\" is not valid" (pg-index-name index)))
          (list index table (pg-index-relfilenode index) (pg-class-relfilenode table)))))))

(defun call-with-brin-maintenance (oid function)
  "Exclude competing maintainers and DDL, rechecking both relfilenodes
after waiting. Transaction-private forks and gates already held by
our own DDL need no second admission. Detach SELECT leases before
waiting, including when a projection calls us on its own index."
  (with-detached-select-index-scope
    (call-with-revalidated-relation-locks
     (lambda () (brin-maintenance-target oid))
     (lambda (state)
       (remove-if (lambda (node)
                    (or (transaction-held-relation-lock-p node *backend*)
                        (current-relation-replacement node :main)))
                  (cddr state)))
     (lambda (nodes publish)
       (when nodes (acquire-relation-maintenance-locks nodes publish)))
     #'release-relation-maintenance-locks
     (lambda (before after nodes)
       (declare (ignore nodes))
       (equal (cddr before) (cddr after)))
     (lambda (state)
       (let* ((*wal-row-page-write-p* nil)
              (result (funcall function (first state) (second state))))
         (when (and (plusp result) (not (current-relation-replacement (third state) :main)))
           (wal-commit-maintenance))
         result)))))

(defun sql-brin-summarize-range (oid block)
  (prevent-recovery-primary-operation "brin_summarize_range()")
  (unless (<= 0 block #xffffffff)
    (ereport "22003" "block number out of range: ~d" block))
  (call-with-brin-maintenance
   oid (lambda (index table)
         (brin-summarize-ranges index table (unless (= block #xffffffff) block)
                                (vacuum-data-oldest-xmin)))))

(defun sql-brin-summarize-new-values (oid)
  (sql-brin-summarize-range oid #xffffffff))

(defun sql-brin-desummarize-range (oid block)
  (prevent-recovery-primary-operation "brin_desummarize_range()")
  (unless (<= 0 block #xfffffffe)
    (ereport "22003" "block number out of range: ~d" block))
  (call-with-brin-maintenance
   oid (lambda (index table)
         (declare (ignore table))
         (if (brin-desummarize-range index (floor block (brin-pages-per-range index))) 1 0)))
  nil)
