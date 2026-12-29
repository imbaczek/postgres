;;;; exec_relation_access.lisp -- Relation registration and catalog revalidation.

(in-package #:pg)

(defun relation-access-set (nodes)
  "Borrow distinct lists up to the size of one indexed table with TOAST.
Registration copies before waiting. REMOVE-DUPLICATES handles overlaps
and larger requests without mutating a prepared statement's reader set."
  (if (or (cddddr nodes)
          (loop for (node . rest) on nodes thereis (member node rest :test #'=)))
      (remove-duplicates nodes :test #'=)
      nodes))

(defun try-register-local-query-readers (nodes)
  "An implicit primary query may own its first small set locally. Subsequent
registrations publish the full set before using the usual shared checks."
  (let ((local (and *backend* (backend-stream *backend*)
                    (not (backend-explicit *backend*))
                    (not (backend-xid *backend*))
                    (not (backend-virtual-reader-xid *backend*))
                    (not (recovery-in-progress-p))
                    (try-local-relation-reader *backend* nodes))))
    (when local (accept-relation-catalog-changes) local)))

(defmacro register-query-readers (nodes &optional before-grant)
  "Register a distinct set of files before checking the plan that chose them.
Expand in the caller's lexical environment, like WITH-REGISTERED-RELATION-ACCESS,
so scoped reader identity and registration functions apply to both paths."
  (let ((files (gensym "FILES-"))
        (guard (gensym "GUARD-")))
    `(let ((,files ,nodes) (,guard ,before-grant))
       (or (and (not ,guard) (try-register-local-query-readers ,files))
           (let ((reader (get-current-reader-xid)))
             (if ,guard
                 (register-relation-accesses nil ,files reader ,guard)
                 (register-relation-readers ,files reader))
             reader)))))

(defmacro with-registered-relation-access
    ((relfilenodes xid mode &optional before-read) relation-expression validation-form &body body)
  "Register relation users before validating catalog state under *WRITE-LOCK*.

MODE is the literal :READ or :WRITE.  Readers register the complete set
atomically and use the reader identity helper, which preserves an existing
virtual ID across a role change.  Writers must register exactly one relation.
VALIDATION-FORM may change private plans but must not edit shared descriptors.
Treat RELFILENODES as read-only because it may alias the input list."
  (let ((nodes (gensym "CAPTURED-RELFILENODES-")))
    `(let* ((,nodes (relation-access-set ,relation-expression))
            (,relfilenodes ,nodes)
            (,xid ,(ecase mode
                     (:read `(register-query-readers ,nodes ,before-read))
                     (:write '(get-current-xid)))))
       (declare (ignorable ,relfilenodes ,xid))
       ,@(when (eq mode :write)
           `((unless (= (length ,nodes) 1)
               (error "write registration requires exactly one relation"))
             (register-relation-writer (first ,nodes) ,xid)))
       (with-catalog-read-lock ,validation-form)
       ,@body)))

(defmacro with-registered-table ((table relfilenode xid mode) &body body)
  "Register TABLE for the transaction, then revalidate it under the write lock.

MODE is the literal :READ or :WRITE. Registration remains until the XID ends."
  (let ((table-value (gensym "TABLE-"))
        (relfilenode-value (gensym "RELFILENODE-"))
        (registered-relfilenodes (gensym "REGISTERED-RELFILENODES-")))
    `(let* ((,table-value ,table)
            (,relfilenode-value (pg-class-relfilenode ,table-value)))
       (with-registered-relation-access
           (,registered-relfilenodes ,xid ,mode)
           (list ,relfilenode-value)
           (ensure-current-table ,table-value)
         (let ((,relfilenode ,relfilenode-value))
           ,@body)))))

(defun select-index-current-p (table idx)
  "Check membership and descriptor identity for one planned index.
A catalog transaction can stage an index outside the table's OID list.
Otherwise probe the exact catalog key used by PUBLISH-INDEX*."
  (and (pg-index-valid-p idx)
       (= (pg-index-table-oid idx) (pg-class-oid table))
       (if (backend-catalog-transaction *backend*)
           (member idx (table-indexes table) :test #'eq)
           (and (eq idx (gethash (pg-index-name idx) (database-indexes (current-database))))
                (member (pg-index-oid idx) (pg-class-indexes table) :test #'eql)))))

(defun select-reader-index (spec)
  (let ((path (getf spec :path)))
    (when (member (select-scan-path-kind path) '(:index-scan :index-only-scan))
      (select-scan-path-index path))))

(defun map-selected-index-paths (function path)
  "Visit every input requiring registration, including bitmap probes
that finish before the first heap row. Ignore non-index paths."
  (declare (dynamic-extent function))
  (when path
    (case (select-scan-path-kind path)
      ((:index-scan :index-only-scan) (funcall function path))
      (:bitmap-heap-scan (map-selected-index-paths function (select-scan-path-key path)))
      ((:bitmap-and :bitmap-or)
       (dolist (input (select-scan-path-key path)) (map-selected-index-paths function input))))))

(defun toast-storage-nodes (toast)
  "Capture the heap and index in the order expected by TOAST-STORAGE-CURRENT-P."
  (when toast (list (pg-toast-relfilenode toast) (pg-toast-index-relfilenode toast))))

(defun select-relation-needs-gate-p (spec)
  "A storage-free parent needs reader admission even when all leaves
were pruned. Other virtual sources retain their existing ownership."
  (or (not (getf spec :virtual-p))
      (partition-scan-spec-p spec)))

(defun select-relation-reader-nodes (spec)
  "Return the reader relfilenodes, TOAST descriptor and TOAST relfilenodes.
Capture all three before registration without modifying the shared SPEC."
  (let* ((table (getf spec :table))
         (toast (pg-class-toast table))
         (toast-nodes (toast-storage-nodes toast))
         (nodes nil))
    (map-selected-index-paths
     (lambda (path) (pushnew (pg-index-relfilenode (select-scan-path-index path)) nodes))
     (getf spec :path))
    (values (cons (table-admission-node table) (append toast-nodes nodes))
            toast toast-nodes)))

(defun select-relation-reader-relfilenodes (relations)
  "Capture TOAST identities in RELATIONS and return reader relfilenodes.
Include each non-virtual table, its TOAST heap and index when present, and
its selected scan index.  The captured TOAST identities are revalidated after
reader registration."
  (mapcan (lambda (spec)
            (when (select-relation-needs-gate-p spec)
              (multiple-value-bind (nodes toast toast-nodes) (select-relation-reader-nodes spec)
                ;; Missing fields already mean there was no TOAST storage.
                ;; Refresh a previously captured pair even after a drop.
                (cond ((get-properties spec '(:registered-toast))
                       (setf (getf spec :registered-toast) toast
                             (getf spec :registered-toast-nodes) toast-nodes))
                      (toast
                       (nconc spec (list :registered-toast toast
                                         :registered-toast-nodes toast-nodes))))
                nodes)))
          relations))

(defun toast-storage-current-p (table captured-toast nodes)
  "Compare the captured TOAST identity and both files without building a fresh list."
  (let ((toast (pg-class-toast table)))
    (and (eq toast captured-toast)
         (if toast
             (and (eql (pg-toast-relfilenode toast) (first nodes))
                  (eql (pg-toast-index-relfilenode toast) (second nodes))
                  (null (cddr nodes)))
             (null nodes)))))

(defun revalidate-select-relation (spec captured-toast toast-nodes)
  "Revalidate a physical reader under the catalog write lock.
Signal an error for a changed table, columns or TOAST identity. Return NIL
for a stale index so only a private description is downgraded to a sequential scan."
  (let ((table (getf spec :table)))
    (admitted-partition-table table)
    (unless (toast-storage-current-p table captured-toast toast-nodes)
      (ereport "0A000" "TOAST storage changed during query planning"))
    (unless (eq (getf spec :columns) (pg-class-columns table))
      (ereport "0A000" "table definition changed during query planning"))
    (map-selected-index-paths
     (lambda (path)
       (unless (select-index-current-p table (select-scan-path-index path))
         (return-from revalidate-select-relation nil)))
     (getf spec :path))
    t))

(defun revalidate-select-relations (relations)
  "Revalidate registered RELATIONS under the caller's write lock.
Signal an error if a table, its columns, or its captured TOAST identity changed.
Replace stale index paths in the copied relation specifications with SeqScans."
  (dolist (spec relations)
    (let ((table (getf spec :table)))
      ;; The admitted relation list retains the immutable descriptor for the
      ;; portal lifetime. Check its identity at admission without a heap lock.
      (when (and (pg-class-view-definition table)
                 (not (eq table (lookup-table-by-name (pg-class-name table)))))
        (ereport "42P01" "view \"~a\" changed during query planning" (pg-class-name table))))
    (when (select-relation-needs-gate-p spec)
      (unless (revalidate-select-relation spec (getf spec :registered-toast)
                                          (getf spec :registered-toast-nodes))
        ;; The old index reader remains registered until transaction end.
        (setf (getf spec :path) (make-select-scan-path :kind :seq-scan))))))

(defun partition-scan-spec-p (spec)
  (let ((table (getf spec :table)))
    (and table (pg-class-partitioning table))))

(defun fresh-partition-snapshot-p (relations &optional partition-writer)
  "At READ COMMITTED, a root query can wait for a partition and its
rows to commit. Like PortalStart, take its execution snapshot after
admission. Nested statements and retained portals keep their horizon."
  (and (or partition-writer (some #'partition-scan-spec-p relations))
       *backend* (eq (backend-isolation-level *backend*) :read-committed)
       (not *statement-snapshot-override*)))

(defmacro with-partition-plan-retry ((check &optional (generation (gensym "GENERATION-"))) &body body)
  "Repeat root planning if catalog publication overtook a partition scan.
Pass CHECK only to the initial admission. Its nonlocal exit releases the
waiter's reservation before ownership or output, including for a plan
which used to have no children. Bound retries under unrelated DDL churn."
  (let ((done (gensym "DONE-"))
        (retry (gensym "RETRY-")))
    `(block ,done
       (loop repeat 16
             do (block ,retry
                  (let ((,generation *catalog-durable-generation*))
                    (flet ((,check ()
                             (unless (eql ,generation *catalog-durable-generation*)
                               (return-from ,retry))))
                      (declare (dynamic-extent #',check))
                      (return-from ,done (progn ,@body)))))
                (check-for-interrupts)
             finally (ereport "40001" "catalog changed repeatedly during partition planning")))))

(defmacro with-registered-select-relations ((registered-relations relations &optional check)
                                            &body body)
  "Protect every relation and access path before evaluating BODY.

All heap/index reader registrations happen before the catalog mutex is taken
to revalidate the planned table and index identities.  This keeps the
registration-to-DDL handoff free of a lock-order inversion."
  (let ((relation-list (gensym "RELATIONS-"))
        (xid (gensym "XID-"))
        (registered-relfilenodes (gensym "REGISTERED-RELFILENODES-")))
    `(let ((,relation-list (mapcar #'copy-list ,relations)))
       (with-registered-relation-access
           (,registered-relfilenodes ,xid :read
                                     ,@(when check `((when (some #'partition-scan-spec-p ,relation-list) ,check))))
           (select-relation-reader-relfilenodes ,relation-list)
           (revalidate-select-relations ,relation-list)
         (let ((,registered-relations ,relation-list))
           ,@body)))))
