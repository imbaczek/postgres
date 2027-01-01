;;;; Copy a heap and publish its replacement and rebuilt indexes under rewrite locks.

(in-package #:pg)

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
       (check-manual-maintenance-permission table)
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
  "Replace foreign pointers while preserving eligible compressed payloads.
TUPLE belongs to this rewrite. Reuse its detached array for inline and
external compressed values after discarding any dropped columns."
  (let* ((toast (pg-class-toast target-table))
         (columns (pg-class-columns target-table))
         (reuse (or (htup-physical-compressed tuple)
                    (make-array (length columns) :initial-element nil)))
         (values (htup-values tuple))
         (cid (htup-cid tuple)))
    (materialize-select-row source-table values (statement-protection-snapshot) reuse
                            :rewrite-columns columns)
    (flet ((encode ()
             (toast-externalize-tuple-unlocked toast values columns xmin cid nil reuse)))
      (if toast
          (with-btree-relation-locks ((list (pg-toast-index-relfilenode toast)))
            (with-write-lock
              (let ((physical (encode)))
                (unless (zerop xmax)
                  (toast-delete-values-unlocked toast (toast-pointers-for-deletion physical) xmax cid))
                physical)))
          (encode)))))

(defun vacuum-full-copy-heap (table target-table target-relfilenode oldest-xmin freeze-cutoff)
  "Copy retained versions into a detached heap, publishing one page at a time.
As in raw_heap_insert, form the historical header before insertion. The
rewrite writer supplies self CTIDs and copies bytes before the next row."
  (let* ((source-relfilenode (pg-class-relfilenode table))
         (columns (pg-class-columns table))
         (nblocks (buf-nblocks source-relfilenode))
         (layout (make-heap-layout-scratch (length columns)))
         (text-scratch (make-array (length columns) :initial-element nil))
         (bytes nil)
         (copied 0))
    (call-with-heap-rewrite-writer
     target-relfilenode nil
     (lambda (emit)
       (flet ((copy-version (tuple)
                (when (retained-heap-version-p tuple oldest-xmin)
                  (let* ((xmin (htup-xmin tuple))
                         (xmax (htup-xmax tuple))
                         (new-xmin (vacuum-normalized-xmin (xid32-of xmin) xmin freeze-cutoff))
                         (new-xmax (vacuum-normalized-xmax (xid32-of xmax) xmax))
                         (values (vacuum-full-rewrite-values table target-table tuple new-xmin new-xmax)))
                    (setf bytes (form-heap-tuple values columns new-xmin new-xmax (htup-cid tuple)
                                                 0 0 nil layout bytes text-scratch))
                    (funcall emit bytes)
                    (incf copied)))))
         (dotimes (block nblocks)
           (check-for-interrupts)
           (with-buf-read-page (page source-relfilenode block)
             (when page
               (do-live-heap-items (page offnum off len)
                 (copy-version (deform-live-heap-item page block offnum off len columns))))))
         (check-for-interrupts))))
    ;; The writer flushes its last active page after the producer returns.
    (check-for-interrupts)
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
             (check-for-interrupts)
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
           (check-for-interrupts)
           (vacuum-full-publish
            db table indexes new-table new-indexes
            :routine-bindings routine-bindings
            :on-wal-appended
            (lambda () (setf keep-replacement-files t)))))))))
