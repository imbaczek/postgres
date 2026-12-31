;;;; Transaction-private catalog names and publication conflict checks.

(in-package #:pg)

(defstruct catalog-transaction-entry
  base
  base-version
  object
  sequence-dependencies
  index-routine-bindings
  (metadata-change nil :type (member nil :row-array :reloptions)))

(defstruct (catalog-transaction (:constructor make-catalog-transaction (database)))
  (database nil :read-only t)
  (names (make-hash-table :test #'equal) :read-only t)
  (dependencies (make-hash-table :test #'equalp) :read-only t)
  (publication-edits (make-hash-table :test #'equal) :read-only t)
  (provisional-nodes (make-hash-table :test #'eql) :read-only t)
  deferred-provisional-drops
  staged-ddl-p
  capture-ddl-p
  logical-ddl-p
  logical-apply-state
  logical-sequence-dependencies)

(defun capture-catalog-savepoint (transaction)
  "Retain the private catalog entries and DDL admission flags at a savepoint."
  (when transaction
    (let ((entries nil))
      (maphash (lambda (key entry)
                 (push (cons key (copy-catalog-transaction-entry entry)) entries))
               (catalog-transaction-names transaction))
      (list transaction entries
            (catalog-transaction-staged-ddl-p transaction)
            (catalog-transaction-capture-ddl-p transaction)
            (catalog-transaction-deferred-provisional-drops transaction)
            (loop for node being the hash-keys of (catalog-transaction-provisional-nodes transaction)
                  collect node)
            (loop for key being the hash-keys of (catalog-transaction-dependencies transaction)
                  collect key)))))

(defun restore-catalog-savepoint (backend checkpoint)
  "Restore savepoint names without consuming the checkpoint on repeated rollback."
  (destructuring-bind (&optional transaction entries staged-ddl-p capture-ddl-p deferred-drops nodes dependencies)
      checkpoint
    ;; Undo row changes while private forks still exist, then discard only
    ;; the storage allocated after this checkpoint. The overlay itself may
    ;; have been created after the savepoint.
    (let ((current (backend-catalog-transaction backend)))
      (when current
        (maphash (lambda (node owned)
                   (declare (ignore owned))
                   (unless (member node nodes)
                     (catalog-transaction-drop-provisional-storage node)))
                 (catalog-transaction-provisional-nodes current))
        (let ((observed (catalog-transaction-dependencies current)))
          (maphash (lambda (key value)
                     (declare (ignore value))
                     (unless (member key dependencies :test #'equalp)
                       (remhash key observed)))
                   observed))))
    (when transaction
      (let ((names (catalog-transaction-names transaction)))
        (clrhash names)
        (dolist (entry entries)
          (setf (gethash (car entry) names) (copy-catalog-transaction-entry (cdr entry))))))
    (when transaction
      (setf (catalog-transaction-staged-ddl-p transaction) staged-ddl-p
            (catalog-transaction-capture-ddl-p transaction) capture-ddl-p
            (catalog-transaction-deferred-provisional-drops transaction) deferred-drops))
    (setf (backend-catalog-transaction backend) transaction)))

(defun catalog-transaction-has-changes-p (transaction)
  (and transaction
       (or (plusp (hash-table-count (catalog-transaction-names transaction)))
           (plusp (hash-table-count (catalog-transaction-provisional-nodes transaction))))))

(defun catalog-transaction-captured-ddl-p (transaction)
  "Whether TRANSACTION has ordered logical DDL, even if its final overlay is empty."
  (and transaction (catalog-transaction-logical-ddl-p transaction)))

(defun catalog-transaction-name-map (database kind)
  (ecase kind
    (:table (database-tables database))
    (:index (database-indexes database))
    (:routine (database-routines database))
    (:sequence (database-sequences database))
    (:language-acl (database-language-acls database))
    (:native-routine-namespace (database-native-routine-namespaces database))))

(deftype native-routine-identity-override ()
  "An immutable catalog namespace or a namespace paired with a renamed routine."
  '(or (unsigned-byte 32) (cons (unsigned-byte 32) string)))

(defun catalog-toast-definition-version (toast)
  (when toast
    (list (pg-toast-oid toast) (pg-toast-relfilenode toast)
          (pg-toast-index-oid toast) (pg-toast-index-relfilenode toast))))

(define-positional-catalog-snapshot (catalog-class-definition-version catalog-class-definition-matches-p)
    (table old)
  ((pg-class-relfilenode table))
  ((pg-class-definition-revision table))
  ((and (pg-class-partitioning table)
        (partition-descriptor-generation (pg-class-partitioning table))))
  ((and (pg-class-partition-bound table)
        (partition-bound-to-sexp (pg-class-partition-bound table))))
  ((pg-class-row-array-name table))
  ((view-definition-to-sexp (pg-class-view-definition table)))
  ((map 'list #'column-to-sexp (pg-class-columns table))
   (catalog-vector-matches-sexp-p (pg-class-columns table) old #'column-matches-sexp-p))
  ((copy-list (pg-class-indexes table))
   (equal old (pg-class-indexes table)))
  ((catalog-expression-to-sexp (pg-class-checks table))
   (catalog-expression-matches-sexp-p (pg-class-checks table) old))
  ((mapcar #'foreign-key-to-sexp (pg-class-foreign-keys table)))
  ((catalog-toast-definition-version (pg-class-toast table))))

(defun catalog-relation-definition-version (object)
  "Snapshot structural fields that legacy DDL can change in place.
Statistics and freeze horizons can advance without changing the definition."
  (etypecase object
    ;; A native routine identity override is replaced atomically.
    ((or null sql-array native-routine-identity-override) nil)
    (pg-routine (pg-routine-generation object))
    (pg-sequence (pg-sequence-oid object))
    (pg-index (copy-tree (index-to-sexp object)))
    (pg-class (catalog-class-definition-version object))))

(defun catalog-transaction-lookup (transaction kind name &optional committed)
  "Resolve NAME against private changes, then COMMITTED or the live catalog."
  (let ((entry (gethash (cons kind name) (catalog-transaction-names transaction))))
    (if entry
        (catalog-transaction-entry-object entry)
        (gethash name (or committed
                          (catalog-transaction-name-map (catalog-transaction-database transaction)
                                                        kind))))))

(defun catalog-transaction-find-by-oid (transaction kind oid &optional staged-only-p)
  "Look up a visible object by OID, optionally restricting lookup to the transaction overlay."
  (let* ((database (catalog-transaction-database transaction))
         (names (catalog-transaction-names transaction))
         (oid-of (ecase kind
                   (:table #'pg-class-oid)
                   (:index #'pg-index-oid)
                   (:routine #'pg-routine-oid)))
         (routine-index (and (eq kind :routine) (database-routine-oid-index database))))
    (or (loop for key being the hash-keys of names using (hash-value entry)
              for object = (catalog-transaction-entry-object entry)
              when (and object (eq kind (car key)) (= oid (funcall oid-of object)))
                return object)
        (unless staged-only-p
          (if routine-index
              (let ((routine (gethash oid routine-index)))
                ;; A staged drop or replacement hides the committed signature.
                (when (and routine (not (gethash (cons :routine (pg-routine-signature routine)) names)))
                  routine))
              (loop for name being the hash-keys of (catalog-transaction-name-map database kind)
                      using (hash-value object)
                    when (and (= oid (funcall oid-of object)) (not (gethash (cons kind name) names)))
                      return object))))))

(defun sql-stored-routine-by-oid (oid)
  "Find a routine in the caller's catalog, including transaction-local changes."
  (with-write-lock-if-needed
    (let* ((database (current-database))
           (transaction (and *backend* (backend-catalog-transaction *backend*)))
           (index (database-routine-oid-index database)))
      (cond ((and transaction (eq database (catalog-transaction-database transaction)))
             (catalog-transaction-find-by-oid transaction :routine oid))
            (index (gethash oid index))
            ;; Detached or newly constructed databases may have no derived index yet.
            (t (loop for routine being the hash-values of (database-routines database)
                     when (= oid (pg-routine-oid routine)) return routine))))))

(defun catalog-transaction-new-table-indexes (transaction table predicate)
  "Enumerate staged indexes whose OIDs are not in the committed table object."
  (loop for entry being the hash-values of (catalog-transaction-names transaction)
        for object = (catalog-transaction-entry-object entry)
        when (and (pg-index-p object)
                  (= (pg-index-table-oid object) (pg-class-oid table))
                  (not (member (pg-index-oid object) (pg-class-indexes table) :test #'eql))
                  (or (null predicate) (funcall predicate object)))
          collect object))

(defun catalog-transaction-table-indexes (transaction table predicate)
  (nconc (loop for oid in (pg-class-indexes table)
               for index = (catalog-transaction-find-by-oid transaction :index oid)
               when (and index (or (null predicate) (funcall predicate index)))
                 collect index)
         (catalog-transaction-new-table-indexes transaction table predicate)))

(defun catalog-map-visible-relations (function database kind &optional committed
                                                               (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Visit the selected committed map and the transaction's staged additions and replacements."
  (let ((live (or committed (catalog-transaction-name-map database kind))))
    (if (and transaction (eq database (catalog-transaction-database transaction)))
        (let ((names (catalog-transaction-names transaction)))
          (maphash (lambda (name object)
                     (unless (gethash (cons kind name) names)
                       (funcall function name object)))
                   live)
          (maphash (lambda (key entry)
                     (let ((object (catalog-transaction-entry-object entry)))
                       (when (and object (eq (car key) kind))
                         (funcall function (cdr key) object))))
                   names))
        (maphash function live))))

(defun catalog-map-visible-routines-named
    (function database name &optional committed
                              (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Visit NAME in the selected routine snapshot and transaction overlay.
An older accepted portal map can outlive the database's current name index."
  (declare (dynamic-extent function))
  (let* ((live (or committed (database-routines database)))
         (index (database-routine-name-index database))
         (overlay (and transaction (eq database (catalog-transaction-database transaction))
                       (catalog-transaction-names transaction))))
    (flet ((visit (signature routine)
             (unless (and overlay (gethash (cons :routine signature) overlay))
               (funcall function signature routine))))
      (if (eq live (car index))
          (dolist (entry (gethash name (cdr index)))
            (visit (car entry) (cdr entry)))
          (maphash (lambda (signature routine)
                     (when (string= name (pg-routine-name routine))
                       (visit signature routine)))
                   live)))
    (when overlay
      (maphash (lambda (key entry)
                 (let ((routine (catalog-transaction-entry-object entry)))
                   (when (and routine (eq (car key) :routine)
                              (string= name (pg-routine-name routine)))
                     (funcall function (cdr key) routine))))
               overlay))))

(defun catalog-transaction-observe-table (transaction table)
  "Retain a committed table definition that a staged index depends on."
  (let* ((database (catalog-transaction-database transaction))
         (name (pg-class-name table))
         (committed (gethash name (database-tables database))))
    (when (eq table committed)
      (let ((address (catalog-relation-address database table))
            (dependencies (catalog-transaction-dependencies transaction)))
        (unless (gethash address dependencies)
          (setf (gethash address dependencies)
                (list name table (catalog-relation-definition-version table))))))))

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
                     (:reloptions :reloptions))))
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

(defun validate-catalog-sequence-dependencies (database name dependencies &optional (kind "table"))
  (dolist (dependency dependencies)
    (let ((current (gethash (car dependency) (database-sequences database))))
      (unless (and current (= (pg-sequence-oid current) (cdr dependency)))
        (ereport "40001" "sequence ~a referenced by ~a ~a changed during transaction"
                 (car dependency) kind name)))))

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

(defun catalog-publication-filter-column-conflict-p (publications base replacement)
  "Detect a filter installed while a same-OID descriptor change was private."
  (loop for publication being the hash-values of publications
        for entry = (publication-table-entry publication (pg-class-name base))
        for filter = (getf entry :filter)
          thereis
          (when filter
            (let ((expression (analyze-expr filter base))
                  (new-columns (pg-class-columns replacement)))
              (loop for old across (pg-class-columns base)
                    for slot from 0
                    for new = (and (< slot (length new-columns)) (aref new-columns slot))
                      thereis
                      (and (not (pg-column-dropped-p old))
                           (or (null new) (pg-column-dropped-p new)
                               (not (string= (pg-column-name old) (pg-column-name new)))
                               (not (eq (pg-column-type old) (pg-column-type new)))
                               (not (eql (pg-column-typmod old) (pg-column-typmod new))))
                           (stored-expression-references-attnum-p expression (pg-column-attnum old))))))))

(defun validate-catalog-table-dependencies (database publications entry name)
  "Recheck dependencies whose DDL can commit independently of relation admission."
  (let ((base (catalog-transaction-entry-base entry))
        (object (catalog-transaction-entry-object entry)))
    (when (and base (or (null object) (/= (pg-class-oid base) (pg-class-oid object)))
               (catalog-explicit-publication-table-p database base))
      (ereport "40001" "publication membership of table ~a changed during transaction" name))
    (when (and base object (= (pg-class-oid base) (pg-class-oid object))
               (catalog-publication-filter-column-conflict-p publications base object))
      (ereport "40001" "publication filter of table ~a changed during transaction" name))
    (validate-catalog-sequence-dependencies
     database name (catalog-transaction-entry-sequence-dependencies entry))))

(defun catalog-transaction-bound-routines (transaction)
  "Avoid copying the routine map when no body or return type can depend on a relation."
  (flet ((bound-p (routine)
           (or (pg-routine-sql-body routine) (pg-routine-result-row-type-oid routine))))
    (when (or (loop for routine being the hash-values of
                                                      (database-routines (catalog-transaction-database transaction))
                      thereis (bound-p routine))
              (loop for key being the hash-keys of (catalog-transaction-names transaction)
                      using (hash-value entry)
                    for object = (catalog-transaction-entry-object entry)
                      thereis (and (eq (car key) :routine) object (bound-p object))))
      (loop for routine being the hash-values of (catalog-transaction-merged-name-map transaction :routine)
            when (bound-p routine) collect routine))))

(defun validate-catalog-bound-query-dependencies (transaction)
  "Ensure the commit image retains the relation and column identities of bound queries."
  (let* ((tables (catalog-transaction-merged-name-map transaction :table))
         (views (loop for table being the hash-values of tables
                      when (pg-class-view-definition table) collect table))
         (routines (catalog-transaction-bound-routines transaction)))
    (when (or views routines)
      (let ((row-types (when (some #'pg-routine-result-row-type-oid routines) (make-hash-table :test #'eql)))
            (table-oids (make-hash-table :test #'eql))
            (index-oids (make-hash-table :test #'eql))
            (sequence-oids nil))
        (loop for table being the hash-values of tables
              do (setf (gethash (pg-class-oid table) table-oids) table)
                 (when row-types (setf (gethash (pg-class-row-type-oid table) row-types) t)))
        (loop for index being the hash-values of (catalog-transaction-merged-name-map transaction :index)
              when (and (pg-index-logical-visible-p index)
                        (gethash (pg-index-table-oid index) table-oids))
                do (setf (gethash (pg-index-oid index) index-oids) t))
        (labels ((check-relations (name kind relations attributes)
                   (dolist (oid relations)
                     (unless (or (gethash oid table-oids) (gethash oid index-oids)
                                 (lookup-sql-system-relation oid))
                       (ereport "40001" "relation with OID ~d referenced by ~a ~a changed during transaction"
                                oid kind name)))
                   (loop for (oid attnum type typmod) in attributes
                         for table = (or (gethash oid table-oids) (lookup-sql-system-relation oid))
                         for column = (and table (find attnum (pg-class-columns table) :key #'pg-column-attnum))
                         unless (and column (not (pg-column-dropped-p column)))
                           do (ereport "40001"
                                       "column of relation with OID ~d referenced by ~a ~a changed during transaction"
                                       oid kind name)
                         when (and type (or (not (eq type (pg-column-type column)))
                                            (not (eql (or typmod -1) (or (pg-column-typmod column) -1)))))
                           do (ereport "40001"
                                       "type of column of relation with OID ~d referenced by ~a ~a changed during transaction"
                                       oid kind name)))
                 (check-sequences (name dependencies)
                   (when dependencies
                     (unless sequence-oids
                       (setf sequence-oids (make-hash-table :test #'eql))
                       (loop for sequence being the hash-values of
                                                                (catalog-transaction-merged-name-map transaction :sequence)
                             do (setf (gethash (pg-sequence-oid sequence) sequence-oids) t)))
                     (dolist (oid dependencies)
                       (unless (gethash oid sequence-oids)
                         (ereport "40001" "sequence with OID ~d referenced by function ~a changed during transaction"
                                  oid name))))))
          (dolist (view views)
            (let ((definition (pg-class-view-definition view)))
              (check-relations (pg-class-name view) "view"
                               (pg-view-definition-dependencies definition)
                               (pg-view-definition-attribute-dependencies definition))))
          (dolist (routine routines)
            (let ((body (pg-routine-sql-body routine))
                  (name (pg-routine-name routine)))
              (let ((oid (pg-routine-result-row-type-oid routine)))
                (when (and oid (not (gethash oid row-types)))
                  (ereport "40001" "return type of function ~a changed during transaction" name)))
              (when body
                (check-relations name "function"
                                 (pg-sql-routine-body-relation-dependencies body)
                                 (pg-sql-routine-body-attribute-dependencies body))
                (check-sequences name (pg-sql-routine-body-sequence-dependencies body))))))))))

(defun validate-catalog-routine-dependencies (transaction)
  "Ensure the commit image retains the callees of stored scalar expressions."
  (let* ((entries (catalog-transaction-names transaction))
         (retired-p
           (loop for key being the hash-keys of entries using (hash-value entry)
                 for base = (catalog-transaction-entry-base entry)
                 for object = (catalog-transaction-entry-object entry)
                   thereis (and (eq (car key) :routine) base
                                (or (null object) (/= (pg-routine-oid base) (pg-routine-oid object))))))
         (routines nil)
         (oids nil))
    (labels ((check-oid (oid owner)
               (unless oids
                 (setf routines (catalog-transaction-merged-name-map transaction :routine)
                       oids (make-hash-table :test #'eql))
                 (maphash (lambda (key routine)
                            (declare (ignore key))
                            (setf (gethash (pg-routine-oid routine) oids) t))
                          routines))
               (unless (gethash oid oids)
                 (ereport "40001" "function with OID ~d referenced by ~a changed during transaction"
                          oid owner)))
             (check-object (object)
               (typecase object
                 (pg-index
                  (map-index-expression-routine-oids
                   (lambda (oid) (check-oid oid (pg-index-name object))) object))
                 (pg-routine
                  (map-routine-dependency-oids
                   (lambda (oid) (check-oid oid (pg-routine-name object))) object))
                 (pg-class
                  (let ((definition (pg-class-view-definition object)))
                    (if definition
                        (dolist (oid (pg-view-definition-routine-dependencies definition))
                          (check-oid oid (pg-class-name object)))
                        (map-table-expression-routine-oids
                         (lambda (oid) (check-oid oid (pg-class-name object))) object)))))))
      (if retired-p
          (flet ((check-entry (key object)
                   (declare (ignore key))
                   (check-object object)))
            (maphash #'check-entry (catalog-transaction-merged-name-map transaction :routine))
            (maphash #'check-entry (catalog-transaction-merged-name-map transaction :table))
            (maphash #'check-entry (catalog-transaction-merged-name-map transaction :index)))
          (maphash (lambda (key entry)
                     (declare (ignore key))
                     (check-object (catalog-transaction-entry-object entry)))
                   entries)))))

(defun catalog-transaction-validate-row-type-names (transaction tables)
  "Reject catalog races that give two table row types the same public name."
  (when (loop for key being the hash-keys of (catalog-transaction-names transaction) using (hash-value entry)
              for table = (catalog-transaction-entry-object entry)
              for base = (catalog-transaction-entry-base entry)
                thereis (and (eq (car key) :table) table (pg-class-row-type-oid table)
                             (or (null base)
                                 (not (equal (pg-class-row-array-name table)
                                             (pg-class-row-array-name base))))))
    (let ((used (make-hash-table :test #'equal :size (* 2 (hash-table-count tables)))))
      (flet ((note-name (name)
               (when name
                 (when (gethash name used)
                   (ereport "40001" "catalog type name ~a conflicts with another type" name))
                 (setf (gethash name used) t))))
        (maphash
         (lambda (name table)
           (note-name name)
           (note-name (pg-class-row-array-name table)))
         tables)))))

(defun catalog-transaction-validate (transaction database)
  "Reject conflicts under the catalog lock and return the validated merged table map."
  (unless (eq database (catalog-transaction-database transaction))
    (ereport "40001" "database catalog changed during transaction"))
  (maphash (lambda (name edit)
             (destructuring-bind (base generation replacement) edit
               (declare (ignore replacement))
               (unless (and (eq (gethash name (database-publications database)) base)
                            (= (pg-publication-generation base) generation))
                 (ereport "40001" "publication ~a changed during transaction" name))))
           (catalog-transaction-publication-edits transaction))
  (maphash (lambda (address observation)
             (declare (ignore address))
             (destructuring-bind (name base version) observation
               (let ((current (gethash name (database-tables database))))
                 (unless (and (eq current base)
                              (equal version (catalog-relation-definition-version current)))
                   (ereport "40001" "catalog definition of index owner ~a changed during transaction" name)))))
           (catalog-transaction-dependencies transaction))
  (maphash (lambda (key entry)
             (let* ((name (cdr key))
                    (current (gethash name (catalog-transaction-name-map database (car key)))))
               (unless (and (eql current (catalog-transaction-entry-base entry))
                            (equal (catalog-relation-definition-version current)
                                   (catalog-transaction-entry-base-version entry)))
                 (ereport "40001" "catalog definition of relation ~a changed during transaction" name))
               (when (and (member (car key) '(:table :index))
                          (catalog-transaction-entry-object entry)
                          (or (gethash name (database-sequences database))
                              (catalog-transaction-lookup
                               transaction (ecase (car key) (:table :index) (:index :table)) name)))
                 (ereport "40001" "catalog name ~a conflicts with another relation" name))
               (when (eq (car key) :table)
                 (validate-catalog-table-dependencies
                  database (catalog-transaction-publications transaction database) entry name))
               (let ((object (catalog-transaction-entry-object entry)))
                 (let ((bindings (catalog-transaction-entry-index-routine-bindings entry)))
                   (when bindings
                     (validate-index-build-routine-bindings
                      bindings (lambda (oid)
                                 (catalog-transaction-find-by-oid transaction :routine oid)))
                     (validate-index-build-logical-capture bindings database)))
                 (when (and (eq (car key) :routine) object)
                   (validate-catalog-sequence-dependencies
                    database (pg-routine-name object)
                    (catalog-transaction-entry-sequence-dependencies entry) "function"))
                 (when (and (eq (car key) :index) object
                            (not (catalog-index-owner-compatible-p
                                  object (catalog-transaction-find-by-oid transaction :table
                                                                          (pg-index-table-oid object)))))
                   (ereport "40001" "catalog index ~a has an incompatible owning table" name)))))
           (catalog-transaction-names transaction))
  (let ((tables (catalog-transaction-merged-name-map transaction :table)))
    (when (plusp (hash-table-count (catalog-transaction-names transaction)))
      (catalog-transaction-validate-row-type-names transaction tables)
      (validate-catalog-bound-query-dependencies transaction)
      (validate-catalog-routine-dependencies transaction))
    (loop for (name . dependencies) in (catalog-transaction-logical-sequence-dependencies transaction)
          do (validate-catalog-sequence-dependencies database name dependencies))
    tables))

(defun catalog-transaction-merged-name-map (transaction kind &optional committed)
  "Overlay private changes on COMMITTED, or on the live map for a commit image."
  (let* ((database (catalog-transaction-database transaction))
         (live (or committed (catalog-transaction-name-map database kind)))
         (extra (loop for key being the hash-keys of (catalog-transaction-names transaction)
                        using (hash-value entry)
                      count (and (eq (car key) kind)
                                 (catalog-transaction-entry-object entry)
                                 (null (catalog-transaction-entry-base entry)))))
         (merged (make-hash-table :test (hash-table-test live) :size (+ (hash-table-count live) extra))))
    (maphash (lambda (name object) (setf (gethash name merged) object)) live)
    (maphash (lambda (key entry)
               (when (eq (car key) kind)
                 (let ((object (catalog-transaction-entry-object entry))
                       (name (cdr key)))
                   (when (and object (eq (catalog-transaction-entry-metadata-change entry) :row-array))
                     (let ((current (gethash name live)))
                       (when current
                         ;; Keep maintenance updates newer than the staged name change.
                         (let ((copy (copy-pg-class current)))
                           (setf (pg-class-row-array-name copy) (pg-class-row-array-name object)
                                 object copy)))))
                   (if object (setf (gethash name merged) object)
                       (remhash name merged)))))
             (catalog-transaction-names transaction))
    merged))

(defun catalog-visible-sequences (database)
  "Expose private sequence membership to SQL without copying live sequence state."
  (let ((transaction (and *backend* (backend-catalog-transaction *backend*))))
    (if (and transaction (eq database (catalog-transaction-database transaction))
             (loop for key being the hash-keys of (catalog-transaction-names transaction)
                     thereis (eq (car key) :sequence)))
        (catalog-transaction-merged-name-map transaction :sequence)
        (database-sequences database))))

(defun catalog-transaction-adjust-index-membership (database transaction)
  "Set the index lists in a detached catalog image without editing admitted tables."
  (let ((removals (make-hash-table :test #'eql))
        (additions (make-hash-table :test #'eql)))
    (maphash
     (lambda (key entry)
       (when (eq (car key) :index)
         (let ((base (catalog-transaction-entry-base entry))
               (index (catalog-transaction-entry-object entry)))
           (when base
             (push (pg-index-oid base) (gethash (pg-index-table-oid base) removals)))
           (when index
             (push (pg-index-oid index) (gethash (pg-index-table-oid index) additions))))))
     (catalog-transaction-names transaction))
    (let ((tables (database-tables database)))
      (maphash
       (lambda (name table)
         (let* ((oid (pg-class-oid table))
                (removed (gethash oid removals))
                (added (gethash oid additions)))
           (when (or removed added)
             (let ((copy (copy-structure table)))
               (setf (pg-class-indexes copy)
                     (union (remove-if (lambda (id) (member id removed :test #'eql))
                                       (pg-class-indexes table))
                            added :test #'eql))
               (setf (gethash name tables) copy)))))
       tables)))
  (values))

(defun catalog-foreign-key-columns-live-p (table attnums)
  (let ((columns (pg-class-columns table)))
    (every (lambda (attnum)
             (and (<= 1 attnum (length columns))
                  (not (pg-column-dropped-p (aref columns (1- attnum))))))
           attnums)))

(defun validate-catalog-foreign-key-dependencies (database)
  "Reject a detached catalog image that would leave a surviving foreign key unresolved."
  (let ((tables (database-tables database))
        (indexes (database-indexes database))
        (tables-by-oid nil)
        (indexes-by-oid nil))
    (loop for child being the hash-values of tables
          do (dolist (constraint (pg-class-foreign-keys child))
               (unless tables-by-oid
                 (setf tables-by-oid (make-hash-table :test #'eql)
                       indexes-by-oid (make-hash-table :test #'eql))
                 (maphash (lambda (name table)
                            (declare (ignore name))
                            (setf (gethash (pg-class-oid table) tables-by-oid) table))
                          tables)
                 (maphash (lambda (name index)
                            (declare (ignore name))
                            (setf (gethash (pg-index-oid index) indexes-by-oid) index))
                          indexes))
               (let* ((parent-oid (pg-foreign-key-referenced-table-oid constraint))
                      (parent (gethash parent-oid tables-by-oid))
                      (index (gethash (pg-foreign-key-referenced-index-oid constraint) indexes-by-oid))
                      (keys (pg-foreign-key-referenced-columns constraint)))
                 (unless (and parent index (eql parent-oid (pg-index-table-oid index))
                              (pg-index-valid-p index) (pg-index-live-p index)
                              (pg-index-ready-p index) (pg-index-unique-p index)
                              (null (pg-index-predicate index))
                              (null (pg-index-expression-keys index))
                              (= (length keys) (length (pg-index-columns index)))
                              (subsetp keys (pg-index-columns index) :test #'eql)
                              (catalog-foreign-key-columns-live-p parent keys)
                              (catalog-foreign-key-columns-live-p child (pg-foreign-key-columns constraint)))
                   (ereport "2BP01" "catalog change would remove a dependency of foreign key ~s on table ~s"
                            (pg-foreign-key-name constraint) (pg-class-name child)))))))
  (values))

(defun validate-catalog-sequence-drops (transaction image)
  "Reject a sequence drop whose dependents survived in the commit image."
  (loop for key being the hash-keys of (catalog-transaction-names transaction)
          using (hash-value entry)
        when (and (eq (car key) :sequence) (null (catalog-transaction-entry-object entry)))
          do (let ((name (cdr key))
                   (oid (pg-sequence-oid (catalog-transaction-entry-base entry))))
               (when (or
                      (loop for routine being the hash-values of (database-routines image)
                              thereis (member name (catalog-routine-default-sequence-names routine)
                                              :test #'string=))
                      (loop for table being the hash-values of (database-tables image)
                            for view = (pg-class-view-definition table)
                              thereis (if view
                                          (rassoc oid (pg-view-definition-sequence-dependencies view)
                                                  :test #'eql)
                                          (member name (catalog-table-sequence-names table :static-only-p t) :test #'string=)))
                      (loop for publication being the hash-values of (database-publications image)
                            for sequences = (pg-publication-sequences publication)
                              thereis (and (listp sequences) (member name sequences :test #'string=))))
                 (ereport "40001" "dependencies of sequence ~a changed during transaction" name)))))

(defun catalog-table-expression-relation-matches-p (table matches)
  "Test MATCHES on bound regclass identities in live column defaults and checks."
  (or (loop for column across (pg-class-columns table)
              thereis (and (not (pg-column-dropped-p column))
                           (catalog-stored-expression-relation-matches-p
                            (pg-column-default-expression column) matches)))
      (some (lambda (check)
              (catalog-stored-expression-relation-matches-p (getf check :expression) matches))
            (pg-class-checks table))))

(defun validate-catalog-regclass-drops (transaction image)
  "Reject publication if a surviving expression depends on a displaced relation."
  (flet ((identity-oid (object)
           (etypecase object
             (null nil)
             (pg-class (pg-class-oid object))
             (pg-index (pg-index-oid object)))))
    (let ((oids
            (loop for key being the hash-keys of (catalog-transaction-names transaction)
                    using (hash-value entry)
                  when (member (car key) '(:table :index))
                    append (let ((old (identity-oid (catalog-transaction-entry-base entry)))
                                 (new (identity-oid (catalog-transaction-entry-object entry))))
                             (when (and old (not (eql old new))) (list old))))))
      ;; A rename removes the old name while keeping the OID visible.
      (when oids
        (loop for entry being the hash-values of (catalog-transaction-names transaction)
              for object = (catalog-transaction-entry-object entry)
              when (or (pg-class-p object) (pg-index-p object))
                do (setf oids (delete (identity-oid object) oids))))
      (flet ((displaced-p (oid) (member oid oids :test #'eql)))
        (when (and oids
                   (or (loop for routine being the hash-values of (database-routines image)
                               thereis (catalog-routine-relation-matches-p routine #'displaced-p))
                       (loop for table being the hash-values of (database-tables image)
                               thereis (catalog-table-expression-relation-matches-p table #'displaced-p))))
          (ereport "40001" "stored regclass dependencies changed during relation drop"))))))

(defun validate-staged-regclass-references (transaction image)
  "Reject staged defaults whose bound table or index disappeared before publication."
  (let ((live-oids nil))
    (labels ((missing-p (oid)
               (unless live-oids
                 (setf live-oids (make-hash-table :test #'eql))
                 (loop for table being the hash-values of (database-tables image)
                       do (setf (gethash (pg-class-oid table) live-oids) t))
                 (loop for index being the hash-values of (database-indexes image)
                       when (pg-index-logical-visible-p index)
                         do (setf (gethash (pg-index-oid index) live-oids) t)))
               (not (gethash oid live-oids))))
      (loop for key being the hash-keys of (catalog-transaction-names transaction)
              using (hash-value entry)
            for object = (catalog-transaction-entry-object entry)
            when (and object
                      (case (car key)
                        (:table (catalog-table-expression-relation-matches-p object #'missing-p))
                        (:routine (catalog-routine-relation-matches-p object #'missing-p))))
              do (ereport "40001" "relation referenced by stored expression changed during transaction")))))

(defun validate-staged-native-routine-identities (transaction image)
  "Check both sides of any changed native/stored signature in the merged catalog."
  (let ((changed-oids nil))
    (maphash
     (lambda (key entry)
       (case (car key)
         (:routine
          (let ((routine (catalog-transaction-entry-object entry)))
            (when routine
              (let* ((oid (pg-routine-oid routine))
                     (name (pg-routine-name routine))
                     (namespace (sql-namespace-oid (pg-routine-schema routine)))
                     (signature (mapcar #'sql-native-signature-type-oid
                                        (pg-routine-argument-types routine))))
                (when (sql-native-procedure-by-oid oid) (pushnew oid changed-oids))
                ;; A concurrent rename can restore a bootstrap signature and
                ;; remove the override before this stored routine is published.
                (loop for (nil types native-oid) in (visible-native-procedure-entries name image nil)
                      when (and (eql namespace (sql-native-routine-namespace-oid native-oid image nil))
                                (equal signature (mapcar #'sql-native-signature-type-oid types))
                                (sql-native-procedure-by-oid native-oid))
                        do (pushnew native-oid changed-oids))))))
         (:native-routine-namespace (pushnew (cdr key) changed-oids))))
     (catalog-transaction-names transaction))
    (dolist (oid changed-oids)
      (validate-native-routine-namespace-signature oid image))))

(defun catalog-transaction-prepare-database (transaction database)
  "Prepare a detached catalog image while holding the catalog and write locks."
  (let ((tables (catalog-transaction-validate transaction database))
        (view (copy-database database)))
    (setf (database-tables view) tables
          (database-indexes view) (catalog-transaction-merged-name-map transaction :index)
          (database-publications view) (catalog-transaction-publications transaction database))
    (when (loop for key being the hash-keys of (catalog-transaction-names transaction)
                  thereis (eq (car key) :routine))
      (setf (database-routines view) (catalog-transaction-merged-name-map transaction :routine))
      (index-database-routines view))
    (when (loop for key being the hash-keys of (catalog-transaction-names transaction)
                  thereis (eq (car key) :sequence))
      (setf (database-sequences view) (catalog-transaction-merged-name-map transaction :sequence)))
    (when (loop for key being the hash-keys of (catalog-transaction-names transaction)
                  thereis (eq (car key) :language-acl))
      (setf (database-language-acls view) (catalog-transaction-merged-name-map transaction :language-acl)))
    (when (loop for key being the hash-keys of (catalog-transaction-names transaction)
                  thereis (eq (car key) :native-routine-namespace))
      (setf (database-native-routine-namespaces view)
            (catalog-transaction-merged-name-map transaction :native-routine-namespace)))
    (validate-staged-native-routine-identities transaction view)
    (catalog-transaction-adjust-index-membership view transaction)
    (when (nth-value 1 (validate-partition-catalog view))
      (reject-active-logical-subscriber view))
    (validate-catalog-foreign-key-dependencies view)
    (validate-catalog-sequence-drops transaction view)
    (validate-catalog-regclass-drops transaction view)
    (validate-staged-regclass-references transaction view)
    view))

(defun catalog-transaction-deferred-deletes (transaction view)
  "Find displaced committed nodes that the prepared catalog no longer owns."
  (let ((nodes (make-hash-table :test #'eql)))
    (maphash (lambda (key entry)
               (declare (ignore key))
               (dolist (node (catalog-relation-storage-nodes (catalog-transaction-entry-base entry)))
                 (setf (gethash node nodes) t)))
             (catalog-transaction-names transaction))
    (when (plusp (hash-table-count nodes))
      (flet ((retain (name object)
               (declare (ignore name))
               (dolist (node (catalog-relation-storage-nodes object))
                 (remhash node nodes))))
        (maphash #'retain (database-tables view))
        (maphash #'retain (database-indexes view))))
    (sort (loop for node being the hash-keys of nodes collect node) #'<)))

(defun reset-table-storage-p (table reset-nodes)
  (member (pg-class-relfilenode table) reset-nodes :test #'eql))

(defun catalog-invalidate-reset-table-statistics (view reset-nodes)
  "Advance heap identities in VIEW and clear their superseded statistics."
  (let ((changed nil))
    (when reset-nodes
      (maphash
       (lambda (name table)
         (when (reset-table-storage-p table reset-nodes)
           (let ((copy (copy-pg-class table)))
             (incf (pg-class-heap-generation copy))
             (when (pg-class-toast copy)
               (let ((toast (copy-pg-toast (pg-class-toast copy))))
                 (setf (pg-toast-vacuum-page-estimate toast) nil
                       (pg-class-toast copy) toast)))
             (setf (pg-class-vacuum-page-estimate copy) nil
                   (pg-class-statistics copy) nil
                   (gethash name (database-tables view)) copy
                   changed t))))
       (database-tables view)))
    changed))

(defun catalog-transaction-prepare-wal
    (transaction database &key reset-nodes (catalog-required-p t) (allocate #'make-catalog-octets))
  "Return a validated catalog WAL payload and its detached database."
  (let ((view (catalog-transaction-prepare-database transaction database)))
    (when (or (catalog-invalidate-reset-table-statistics view reset-nodes)
              catalog-required-p)
      (let ((deletes (catalog-transaction-deferred-deletes transaction view)))
        (values (catalog-image-bytes view (lambda (size)
                                            (wal-encode-catalog-prefix size deletes :allocate-payload allocate)))
                view)))))

(defun catalog-transaction-prepare-live-tables (transaction database view)
  "Reuse admitted table descriptors for derived metadata and index membership changes.
Row array changes rebase on the live descriptor. Reloptions retain the relation
gate and require the prepared heap generation to match before reuse."
  (let ((updates nil)
        (staged (catalog-transaction-names transaction))
        (tables (database-tables view)))
    (maphash
     (lambda (name table)
       (let ((prior (gethash name (database-tables database))))
         (when (and prior (not (eq prior table)))
           (let ((entry (gethash (cons :table name) staged)))
             (when (or (null entry)
                       (case (catalog-transaction-entry-metadata-change entry)
                         (:row-array t)
                         (:reloptions
                          (= (pg-class-heap-generation prior) (pg-class-heap-generation table)))))
               (push (cons prior table) updates)
               (setf (gethash name tables) prior))))))
     tables)
    updates))

(defun catalog-install-live-table-update (prior prepared)
  "Install prepared fields on the retained descriptor at durable publication.
Until then readers continue to see the committed fields."
  (setf (pg-class-indexes prior) (pg-class-indexes prepared)
        (pg-class-row-array-name prior) (pg-class-row-array-name prepared)
        (pg-class-autovacuum-options prior) (pg-class-autovacuum-options prepared)
        (pg-class-definition-revision prior) (pg-class-definition-revision prepared)
        (pg-class-statistics prior) (pg-class-statistics prepared)
        (pg-class-partition-autoanalyze-pending-p prior)
        (pg-class-partition-autoanalyze-pending-p prepared)
        (pg-class-heap-generation prior) (pg-class-heap-generation prepared)
        (pg-class-vacuum-page-estimate prior) (pg-class-vacuum-page-estimate prepared))
  (when (pg-class-toast prior)
    (setf (pg-toast-vacuum-page-estimate (pg-class-toast prior))
          (pg-toast-vacuum-page-estimate (pg-class-toast prepared)))))

(defun prepare-catalog-logical-commit (backend transaction database view changes)
  "Check the subscriber contract and attach the publisher contract before sealing WAL."
  (let ((apply-state (catalog-transaction-logical-apply-state transaction))
        (capture-p (catalog-transaction-captured-ddl-p transaction)))
    (when (and apply-state (not (consp apply-state)))
      (ereport "08P01" "missing transactional logical DDL schema contract"))
    (when (or apply-state capture-p)
      (let* ((before (logical-current-schema-contract-under-write-lock database))
             (after (if (catalog-transaction-has-changes-p transaction)
                        (logical-current-schema-contract-under-write-lock view)
                        before)))
        (when (and apply-state
                   (not (and (equal (getf apply-state :schema-before) before)
                             (equal (getf apply-state :schema-after) after))))
          (ereport "55000" "subscriber schema differs from publisher transaction contract"))
        (when capture-p
          (return-from prepare-catalog-logical-commit
            (logical-append-transaction-schema backend (database-oid database) before after)))))
    changes))

(defun commit-backend-wal (backend xid completion changes source local-durability on-durable on-accepted)
  "Commit the backend's WAL, installing any live catalog at the local visibility boundary."
  (let* ((transaction (backend-catalog-transaction backend))
         (drops (when transaction (catalog-transaction-deferred-provisional-drops transaction))))
    (when drops
      ;; Final commit ends every savepoint before retiring its retained forks.
      (setf (backend-savepoints backend) nil)
      (dolist (node drops)
        (catalog-transaction-drop-provisional-storage node))
      (setf (catalog-transaction-deferred-provisional-drops transaction) nil)))
  (let* ((transaction (backend-catalog-transaction backend))
         (catalog-required-p (or (catalog-transaction-has-changes-p transaction)
                                 (catalog-transaction-captured-ddl-p transaction)
                                 (and transaction (catalog-transaction-logical-apply-state transaction))))
         (reset-nodes (when *wal-ready* (backend-main-fork-replacement-nodes backend)))
         ;; Only actual staged DDL needs admission against logical slots.
         (catalog-database-oid
           (when (or catalog-required-p
                     (and transaction (catalog-transaction-staged-ddl-p transaction)))
             (database-oid (catalog-transaction-database transaction)))))
    (block prepare-catalog
      (when (or catalog-required-p reset-nodes)
        (with-write-catalog-locks
          (let* ((database (current-database))
                 (view-transaction
                   (when (or catalog-required-p
                             (loop for table being the hash-values of (database-tables database)
                                     thereis (reset-table-storage-p table reset-nodes)))
                     (or transaction (make-catalog-transaction database)))))
            (unless view-transaction (return-from prepare-catalog))
            (with-catalog-publication-buffer (allocate)
              (multiple-value-bind (payload view)
                  (catalog-transaction-prepare-wal view-transaction database
                                                   :allocate #'allocate
                                                   :reset-nodes reset-nodes
                                                   :catalog-required-p catalog-required-p)
                (when payload
                  (let ((changes (prepare-catalog-logical-commit backend view-transaction database view changes))
                        (freeze-horizons (multiple-value-list (catalog-compute-oldest-relfrozenxid view)))
                        (updates (catalog-transaction-prepare-live-tables view-transaction database view))
                        (fresh-nodes (loop for node being the hash-keys of
                                                                        (catalog-transaction-provisional-nodes view-transaction)
                                           collect node)))
                    (return-from commit-backend-wal
                      (multiple-value-prog1
                          (wal-commit-transaction
                           xid
                           (lambda (end)
                             ;; Publish the durable image with XIP removal, keeping
                             ;; existing descriptor identities for admitted waiters.
                             (sb-thread:with-mutex (*xid-lock*)
                               (dolist (update updates)
                                 (catalog-install-live-table-update (car update) (cdr update)))
                               (setf (database-tables database) (database-tables view)
                                     (database-indexes database) (database-indexes view)
                                     (database-routines database) (database-routines view)
                                     (database-routine-oid-index database) (database-routine-oid-index view)
                                     (database-routine-name-index database) (database-routine-name-index view)
                                     (database-sequences database) (database-sequences view)
                                     (database-publications database) (database-publications view)
                                     (database-language-acls database) (database-language-acls view)
                                     (database-native-routine-namespaces database)
                                     (database-native-routine-namespaces view)
                                     *catalog-oldest-relfrozenxid* (first freeze-horizons)
                                     *catalog-earliest-table-freeze-deadline* (second freeze-horizons)
                                     *active-xids* (delete xid *active-xids* :test #'eql))
                               (incf *catalog-durable-generation*))
                             (funcall completion end))
                           :logical-changes changes :source-id source :local-durability :flush
                           :terminal-durable-function on-durable :accepted-function on-accepted
                           :catalog-payload payload :catalog-create-nodes fresh-nodes
                           :catalog-database-oid catalog-database-oid
                           :catalog-logical-ddl (catalog-transaction-logical-ddl-p view-transaction))
                        ;; Expose replacement counters with their descriptors. The
                        ;; normal postcommit path finds the journal consumed.
                        (publish-maintenance-changes backend t)))))))))))
    (macrolet ((publish-rows (&rest admission)
                 `(wal-commit-transaction xid completion :logical-changes changes :source-id source
                                                         :local-durability local-durability
                                                         :terminal-durable-function on-durable
                                                         :accepted-function on-accepted
                                                         ,@admission)))
      (if catalog-database-oid
          (publish-rows :catalog-database-oid catalog-database-oid)
          (publish-rows)))))

(defun catalog-transaction-create-storage (relfilenode kind &key rewrite-from)
  "Create a newly reserved node in the owning backend's private fork store."
  (let* ((transaction (backend-catalog-transaction *backend*))
         (nodes (catalog-transaction-provisional-nodes transaction))
         (completed nil))
    (when (or (gethash relfilenode nodes)
              (current-relation-replacement relfilenode :main)
              (probe-file (relation-file-path relfilenode)))
      (error "provisional storage already exists for relation ~d" relfilenode))
    (unwind-protect
         (progn
           (transaction-replace-relation relfilenode)
           (etypecase kind
             ((eql :heap) nil)
             ((eql :btree) (btree-init relfilenode))
             (pg-index (initialize-index-storage kind)))
           (sb-sys:without-interrupts
             (when (eq kind :heap)
               (note-maintenance-storage-reset relfilenode :rewrite-from rewrite-from))
             (setf (gethash relfilenode nodes) t
                   completed t)))
      (unless completed
        (discard-transaction-replacements *backend* relfilenode)
        (setf (backend-dirty-relations *backend*)
              (delete relfilenode (backend-dirty-relations *backend*) :test #'eql)))))
  (values))

(defun catalog-transaction-drop-provisional-storage (relfilenode)
  "Retire an uncommitted node without scheduling a committed-file deletion."
  (let* ((transaction (backend-catalog-transaction *backend*))
         (nodes (catalog-transaction-provisional-nodes transaction)))
    (when (gethash relfilenode nodes)
      (sb-sys:without-interrupts
        (discard-transaction-replacements *backend* relfilenode)
        (setf (backend-dirty-relations *backend*)
              (delete relfilenode (backend-dirty-relations *backend*) :test #'eql))
        (remhash relfilenode nodes)
        (note-maintenance-storage-reset relfilenode :retired-p t)))))
