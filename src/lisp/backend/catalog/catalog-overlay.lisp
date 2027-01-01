;;;; Catalog savepoints, definition versions and visibility of private names.

(in-package #:pg)

(defstruct catalog-transaction-entry
  base
  base-version
  object
  sequence-dependencies
  index-routine-bindings
  (metadata-change nil :type (member nil :row-array :locked-metadata)))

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
