;;;; Stage transaction-private DDL, including displaced storage and publication edits.

(in-package #:pg)

(defun catalog-relation-storage-nodes (object)
  (etypecase object
    ((or null pg-routine pg-sequence sql-array native-routine-identity-override) nil)
    (pg-index (when (pg-index-relfilenode object) (list (pg-index-relfilenode object))))
    (pg-class
     (let ((toast (pg-class-toast object)))
       (if toast
           (list (pg-class-relfilenode object) (pg-toast-relfilenode toast)
                 (pg-toast-index-relfilenode toast))
           (when (pg-class-relfilenode object)
             (list (pg-class-relfilenode object))))))))

(defun catalog-transaction-displace-relation (transaction previous replacement)
  "Remove owned indexes on table replacement and release abandoned private forks."
  (when (and (pg-class-p previous)
             (or (null replacement)
                 (/= (pg-class-oid previous) (pg-class-oid replacement))))
    ;; The SQL drop path checks constraints and other dependencies before
    ;; staging. Indexes and TOAST storage are internal to their owning table.
    (dolist (index (catalog-transaction-table-indexes transaction previous nil))
      (catalog-transaction-stage transaction :index (pg-index-name index) nil)))
  (when (and previous (plusp (hash-table-count (catalog-transaction-provisional-nodes transaction))))
    (let ((kept (catalog-relation-storage-nodes replacement)))
      (dolist (node (catalog-relation-storage-nodes previous))
        (when (and (not (member node kept :test #'eql))
                   (gethash node (catalog-transaction-provisional-nodes transaction)))
          (unless (and *backend* (eq transaction (backend-catalog-transaction *backend*)))
            (error "cannot discard provisional storage owned by another catalog transaction"))
          ;; A savepoint may restore the displaced descriptor and its fork.
          (if (backend-savepoints *backend*)
              (pushnew node (catalog-transaction-deferred-provisional-drops transaction) :test #'eql)
              (catalog-transaction-drop-provisional-storage node)))))))

(defun catalog-table-sequence-dependencies (database table)
  "Return sequence identities bound by a staged table or view definition."
  (let ((view (pg-class-view-definition table)))
    (if view
        (pg-view-definition-sequence-dependencies view)
        (loop for name in (catalog-table-sequence-names table :static-only-p t)
              for sequence = (gethash name (database-sequences database))
              unless sequence do (ereport "42P01" "sequence ~s does not exist" name)
                collect (cons name (pg-sequence-oid sequence))))))

(defun catalog-routine-sequence-dependencies (database routine)
  "Snapshot the sequence identities visible while binding argument defaults."
  (loop for name in (catalog-routine-default-sequence-names routine)
        for sequence = (gethash name (database-sequences database))
        when sequence collect (cons name (pg-sequence-oid sequence))))

(defun index-build-routine-bindings (index)
  "Snapshot the bound routine definitions while reserving an index build."
  (let ((bindings nil))
    (map-index-expression-routine-oids
     (lambda (oid)
       (let ((routine (sql-stored-routine-by-oid oid)))
         (unless routine (ereport "40001" "function with OID ~d changed during index build" oid))
         (pushnew routine bindings)))
     index)
    bindings))

(defun validate-index-build-routine-bindings (bindings lookup)
  "Abort publication if a routine changed since an index was analyzed."
  (dolist (routine bindings)
    (unless (eq routine (funcall lookup (pg-routine-oid routine)))
      (ereport "40001" "function ~s changed during index build" (pg-routine-name routine)))))

(defun validate-index-build-logical-capture (bindings database)
  "Reject publication when logical replay cannot restore a bound routine."
  (when (and bindings *wal-ready*
             (sb-thread:with-mutex (*wal-lock*)
               (wal-transactional-ddl-mode-under-lock (database-oid database))))
    (ereport "0A000" "routine-backed index expressions are unsupported during logical capture")))

(defun refresh-promoted-row-array-edit (entry previous replacement)
  "Carry live maintenance state into a same-storage structural edit of an array-name overlay."
  (let ((base (catalog-transaction-entry-base entry)))
    (when (and base (eql (pg-class-relfilenode base) (pg-class-relfilenode replacement)))
      (macrolet ((retain-live-slot (accessor)
                   `(when (equal (,accessor replacement) (,accessor previous))
                      (setf (,accessor replacement) (,accessor base)))))
        (retain-live-slot pg-class-relfrozenxid)
        (retain-live-slot pg-class-vacuum-page-estimate)
        (retain-live-slot pg-class-partition-autoanalyze-pending-p)
        (retain-live-slot pg-class-heap-generation)
        (when (eq (pg-class-columns replacement) (pg-class-columns previous))
          (retain-live-slot pg-class-statistics))))))

(defun catalog-transaction-stage (transaction kind name object
                                  &key (routine-sequence-dependencies nil supplied-p) index-routine-bindings metadata-change)
  "Stage OBJECT, or NIL for a drop, retaining the first base definition.
Return OBJECT and its sequence dependency snapshot for logical capture."
  (when (and (eq kind :index) object)
    (let ((table (catalog-transaction-find-by-oid transaction :table (pg-index-table-oid object))))
      (unless table (ereport "42P01" "index ~a has no owning table" name))
      (unless (catalog-index-owner-compatible-p object table)
        (ereport "42703" "index ~a references a missing column" name))
      (catalog-transaction-observe-table transaction table)))
  (let* ((names (catalog-transaction-names transaction))
         (key (cons kind name))
         (entry (gethash key names))
         (database (catalog-transaction-database transaction))
         (prior-change (and entry (catalog-transaction-entry-metadata-change entry)))
         ;; A structural edit anywhere in the transaction requires a new descriptor.
         (change (when (or (null entry) prior-change)
                   (case metadata-change
                     (:row-array (or prior-change :row-array))
                     ((:reloptions :privileges :foreign-key) :locked-metadata))))
         (sequence-dependencies
           (when object
             (case kind
               (:table (catalog-table-sequence-dependencies database object))
               (:routine (if supplied-p routine-sequence-dependencies
                             (catalog-routine-sequence-dependencies database object))))))
         (previous (if entry (catalog-transaction-entry-object entry)
                       (gethash name (catalog-transaction-name-map
                                      (catalog-transaction-database transaction) kind)))))
    (unless entry
      (setf entry (make-catalog-transaction-entry
                   :base previous :base-version (catalog-relation-definition-version previous))))
    (when (and (eq kind :table) object previous (not (eq metadata-change :row-array))
               (= (pg-class-oid previous) (pg-class-oid object)))
      (setf (pg-class-row-array-name object) (pg-class-row-array-name previous))
      (when (eq prior-change :row-array)
        (refresh-promoted-row-array-edit entry previous object)))
    (unless (eq metadata-change :rename)
      (catalog-transaction-displace-relation transaction previous object))
    (cond ((or object (catalog-transaction-entry-base entry))
           (setf (catalog-transaction-entry-object entry) object
                 (catalog-transaction-entry-metadata-change entry) change
                 (catalog-transaction-entry-sequence-dependencies entry) sequence-dependencies
                 (catalog-transaction-entry-index-routine-bindings entry)
                 (or index-routine-bindings
                     (when (and (pg-index-p object) (pg-index-p previous)
                                (eql (pg-index-relfilenode object) (pg-index-relfilenode previous)))
                       (catalog-transaction-entry-index-routine-bindings entry)))
                 (gethash key names) entry))
          (t (remhash key names)))
    (when (or previous object)
      (setf (catalog-transaction-staged-ddl-p transaction) t))
    (values object sequence-dependencies)))

(defun stage-catalog-row-array-displacement (transaction relation-name)
  "Stage the new name of an array displaced by creation of RELATION-NAME."
  (let ((displaced (displace-catalog-row-array-name (catalog-transaction-database transaction)
                                                    relation-name transaction)))
    (when displaced
      (catalog-transaction-stage transaction :table (pg-class-name displaced) displaced :metadata-change :row-array))))

(defun staged-relation-name-in-use-p (transaction name)
  (or (catalog-transaction-lookup transaction :table name)
      (catalog-transaction-lookup transaction :index name)
      (gethash name (database-sequences (catalog-transaction-database transaction)))))

(defun catalog-transaction-rename (transaction kind old new object)
  "Move a definition without dropping its dependent indexes or private
forks. Both namespace entries retain their original publication checks."
  (let* ((entry (gethash (cons kind old) (catalog-transaction-names transaction)))
         (bindings (when entry (catalog-transaction-entry-index-routine-bindings entry)))
         (source (catalog-transaction-lookup transaction kind old)))
    (unless (and source object
                 (ecase kind
                   (:table (and (eql (pg-class-oid source) (pg-class-oid object))
                                (equal new (pg-class-name object))))
                   (:index (and (eql (pg-index-oid source) (pg-index-oid object))
                                (equal new (pg-index-name object))))))
      (ereport "40001" "relation ~s changed during rename" old))
    (when (staged-relation-name-in-use-p transaction new)
      (ereport "42P07" "relation ~s already exists" new))
    (catalog-transaction-stage transaction kind old nil :metadata-change :rename)
    (when (eq kind :table)
      (stage-catalog-row-array-displacement transaction new)
      (setf (pg-class-row-array-name object)
            (catalog-row-array-name (catalog-transaction-database transaction) new nil transaction)))
    (catalog-transaction-stage transaction kind new object :index-routine-bindings bindings)))

(defun catalog-explicit-publication-table-p (database table)
  "Whether an explicit publication retains this table identity."
  (loop for publication being the hash-values of (database-publications database)
          thereis (and (not (pg-publication-all-tables-p publication))
                       (loop for entry in (pg-publication-tables publication)
                               thereis (and (string= (getf entry :name) (pg-class-name table))
                                            (let ((oid (getf entry :table-oid)))
                                              (or (null oid) (= oid (pg-class-oid table)))))))))

(defun retain-logical-table-sequence-dependencies (transaction name dependencies)
  "Keep a captured CREATE's dependencies even if that table is later dropped."
  (when dependencies
    (push (cons name dependencies) (catalog-transaction-logical-sequence-dependencies transaction))))

(defun catalog-transaction-remove-publication-member (transaction publication table-name)
  "Stage removal of a publication relation dependent on a dropped column."
  (let* ((edits (catalog-transaction-publication-edits transaction))
         (name (pg-publication-name publication))
         (edit (gethash name edits))
         (replacement (copy-pg-publication publication)))
    (setf (pg-publication-tables replacement)
          (remove table-name (pg-publication-tables replacement)
                  :key (lambda (entry) (getf entry :name)) :test #'string=))
    (incf (pg-publication-generation replacement))
    (if edit
        (setf (third edit) replacement)
        (setf (gethash name edits)
              (list publication (pg-publication-generation publication) replacement)))))

(defun catalog-transaction-remove-publication-sequences (transaction names)
  "Remove explicit sequence members without discarding earlier publication edits."
  (let* ((database (catalog-transaction-database transaction))
         (edits (catalog-transaction-publication-edits transaction)))
    (maphash
     (lambda (name publication)
       (let ((members (pg-publication-sequences publication)))
         (when (and (listp members) (intersection names members :test #'string=))
           (let ((replacement (copy-pg-publication publication))
                 (edit (gethash name edits)))
             (setf (pg-publication-sequences replacement)
                   (remove-if (lambda (member) (member member names :test #'string=)) members))
             (incf (pg-publication-generation replacement))
             (if edit
                 (setf (third edit) replacement)
                 (setf (gethash name edits)
                       (list publication (pg-publication-generation publication) replacement)))))))
     (catalog-transaction-publications transaction database))))

(defun catalog-transaction-publications (transaction database)
  "Return the live publication map or a detached view with staged removals."
  (let ((live (database-publications database))
        (edits (and transaction (catalog-transaction-publication-edits transaction))))
    (if (and edits (plusp (hash-table-count edits)))
        (let ((view (make-hash-table :test (hash-table-test live) :size (hash-table-count live))))
          (maphash (lambda (name publication) (setf (gethash name view) publication)) live)
          (maphash (lambda (name edit) (setf (gethash name view) (third edit))) edits)
          view)
        live)))

(defun visible-publications ()
  "Read publication membership including removals staged by DROP COLUMN."
  (catalog-transaction-publications
   (and *backend* (backend-catalog-transaction *backend*)) (current-database)))
