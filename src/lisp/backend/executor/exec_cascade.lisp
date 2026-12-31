;;;; Resolve dependent views, table expressions and indexes before cascading DDL.

(in-package #:pg)

(defmacro do-visible-catalog-relations ((var database kind) &body body)
  "Iterate over visible catalog relations of KIND in DATABASE, binding each item to VAR."
  (let ((key (gensym "KEY")))
    `(catalog-map-visible-relations
      (lambda (,key ,var)
        (declare (ignore ,key))
        ,@body)
      ,database ,kind)))

(defun dependent-views (relations oid &optional attnum)
  "Find views directly dependent on the relation or on its specified attribute."
  (loop for candidate being the hash-values of relations
        for definition = (pg-class-view-definition candidate)
        when (and definition
                  (if attnum
                      (member (list oid attnum)
                              (pg-view-definition-attribute-dependencies definition)
                              :test #'equal)
                      (member oid (pg-view-definition-dependencies definition))))
          collect candidate))

(defun stage-dependent-view-drops (transaction roots cascade-p &optional attnum)
  "Check or stage views depending on relations or indexes in ROOTS."
  (let ((relations (catalog-transaction-merged-name-map transaction :table))
        (seen (make-hash-table :test #'eql))
        (pending (mapcar (lambda (relation) (cons relation attnum)) roots))
        (drops nil))
    (labels ((object-oid (relation)
               (etypecase relation
                 (pg-class (pg-class-oid relation))
                 (pg-index (pg-index-oid relation))))
             (object-name (relation)
               (etypecase relation
                 (pg-class (pg-class-name relation))
                 (pg-index (pg-index-name relation)))))
      (dolist (root roots) (setf (gethash (object-oid root) seen) t))
      (loop while pending
            for (relation . attribute) = (pop pending)
            do (dolist (dependent (dependent-views relations (object-oid relation) attribute))
                 (unless (gethash (pg-class-oid dependent) seen)
                   (unless cascade-p
                     (ereport "2BP01" "view ~s depends on ~s" (pg-class-name dependent)
                              (object-name relation)))
                   (setf (gethash (pg-class-oid dependent) seen) t)
                   (push dependent drops)
                   (push (cons dependent nil) pending)))))
    (when drops (admit-staged-view-ddl transaction))
    (dolist (view drops)
      (catalog-transaction-stage transaction :table (pg-class-name view) nil))))

(defun drop-index-relation-lock-set (entries table-lookup)
  "Return each index and owning heap relfilenode from captured ENTRIES."
  (loop for entry in entries
        for index = (cdr entry)
        for table = (when index
                      (funcall table-lookup (pg-index-table-oid index)))
        when (partition-index-p index)
          do (ereport "2BP01" "cannot drop index ~s in a partition hierarchy" (pg-index-name index))
        when index
          append (cons (pg-index-relfilenode index)
                       (when table (list (pg-class-relfilenode table))))))

(defun routine-dependents (transaction roots)
  "Find routines outside ROOTS that transitively depend on their callees."
  (when roots
    (let ((edges (make-hash-table :test #'eql))
          (seen (make-hash-table :test #'eql))
          (pending (copy-list roots))
          (result nil))
      (do-visible-catalog-relations (routine (catalog-transaction-database transaction) :routine)
        (map-routine-dependency-oids
         (lambda (oid) (pushnew routine (gethash oid edges))) routine))
      (dolist (root roots) (setf (gethash (pg-routine-oid root) seen) t))
      (loop for routine = (pop pending)
            while routine
            do (dolist (dependent (gethash (pg-routine-oid routine) edges))
                 (let ((oid (pg-routine-oid dependent)))
                   (unless (gethash oid seen)
                     (setf (gethash oid seen) t)
                     (push dependent pending)
                     (push dependent result)))))
      (nreverse result))))

(defun table-expression-dependency (table matches sequence-names)
  "Collect matching defaults and checks from one exact descriptor."
  (let ((defaults (loop for column across (pg-class-columns table)
                        unless (pg-column-dropped-p column)
                          when (or (member (pg-column-default-sequence-name column) sequence-names :test #'equal)
                                   (funcall matches (pg-column-default-expression column)))
                            collect column))
        (checks (remove-if-not (lambda (check) (funcall matches (getf check :expression)))
                               (pg-class-checks table))))
    (when (or defaults checks)
      (list table defaults checks (pg-class-columns table) (pg-class-checks table)))))

(defun collect-table-expression-dependencies (database matches &optional sequence-names)
  "Collect matching defaults and checks with their observed descriptor vectors."
  (let ((dependencies nil))
    (do-visible-catalog-relations (table database :table)
      (let ((dependency (table-expression-dependency table matches sequence-names)))
        (when dependency (push dependency dependencies))))
    dependencies))

(defun dropped-relation-row-types (roots)
  "Collect nominal types once per drop pass, skipping index-only drops."
  (loop for root in roots
        when (and (pg-class-p root) (pg-class-row-type-oid root))
          collect (pg-class-row-type-oid root)))

(defun check-stored-regclass-drop-dependencies (database roots)
  "Reject a relation drop while persistent scalar expressions retain its identity."
  (unless roots (return-from check-stored-regclass-drop-dependencies))
  (let ((row-types (dropped-relation-row-types roots))
        (oids (mapcar (lambda (root)
                        (etypecase root
                          (pg-class (pg-class-oid root))
                          (pg-index (pg-index-oid root))))
                      roots)))
    (flet ((matches-oid (oid) (member oid oids :test #'eql)))
      (do-visible-catalog-relations (routine database :routine)
        (when (or (member (pg-routine-result-row-type-oid routine) row-types)
                  (catalog-sql-routine-body-relation-matches-p routine #'matches-oid))
          (ereport "2BP01" "function ~s depends on the relation" (pg-routine-name routine)))
        (when (catalog-routine-relation-matches-p routine #'matches-oid)
          (ereport "2BP01" "an argument default of function ~s depends on the relation"
                   (pg-routine-name routine))))
      (let ((dependency
              (find-if-not (lambda (entry) (member (first entry) roots))
                           (collect-table-expression-dependencies
                            database (lambda (expression)
                                       (catalog-stored-expression-relation-matches-p
                                        expression #'matches-oid))))))
        (when dependency
          (ereport "2BP01" "stored expressions on table ~s depend on the relation"
                   (pg-class-name (first dependency))))))))

(defun table-expression-drop-dependencies (transaction routines)
  "Return bound defaults and checks using the routines."
  (when routines
    (let ((oids (mapcar #'pg-routine-oid routines)))
      (collect-table-expression-dependencies
       (catalog-transaction-database transaction)
       (lambda (expression) (catalog-expression-uses-routine-p expression oids))))))

(defun remove-dependent-table-expressions (table defaults checks)
  "Copy a descriptor without the specified defaults and checks."
  (let* ((replacement (copy-pg-class table))
         (columns (copy-seq (pg-class-columns table))))
    (dolist (column defaults)
      (let ((copy (copy-pg-column column)))
        (setf (pg-column-default-expression copy) nil
              (pg-column-default-sequence-name copy) nil
              (pg-column-default-sql copy) nil
              (aref columns (1- (pg-column-attnum column))) copy)))
    (setf (pg-class-columns replacement) columns
          (pg-class-checks replacement)
          (remove-if (lambda (check) (member check checks)) (pg-class-checks table)))
    replacement))

(defun stage-dependent-table-expression-drop (transaction dependency)
  "Remove the cooked expressions while preserving the table and missing datums."
  (destructuring-bind (table defaults checks observed-columns observed-checks) dependency
    (ensure-current-table table)
    (unless (and (eq observed-columns (pg-class-columns table))
                 (eq observed-checks (pg-class-checks table)))
      (ereport "40001" "stored expressions on table ~s changed during cascade planning"
               (pg-class-name table)))
    (catalog-transaction-stage transaction :table (pg-class-name table)
                               (remove-dependent-table-expressions table defaults checks))))

(defun routine-dependent-views (transaction routines)
  "Find view roots that directly depend on a routine in the drop set."
  (let ((oids (mapcar #'pg-routine-oid routines))
        (views nil))
    (when oids
      (do-visible-catalog-relations (table (catalog-transaction-database transaction) :table)
        (let ((definition (pg-class-view-definition table)))
          (when (and definition
                     (intersection oids (pg-view-definition-routine-dependencies definition)
                                   :test #'eql))
            (push table views)))))
    views))

(defun stage-cascade-view-roots (transaction views)
  "Stage the direct view roots and every view depending on them."
  (when views
    (stage-dependent-view-drops transaction views t)
    (dolist (view views)
      (catalog-transaction-stage transaction :table (pg-class-name view) nil))))

(defun cascade-expression-matches-p (expression routine-oids relation-oids)
  (or (and routine-oids (catalog-expression-uses-routine-p expression routine-oids))
      (and relation-oids
           (catalog-stored-expression-relation-matches-p
            expression (lambda (oid) (member oid relation-oids :test #'eql))))))

(defun routine-dependent-indexes (transaction routines)
  "Collect visible indexes that retain any exact routine OID in ROUTINES."
  (when routines
    (let ((oids (mapcar #'pg-routine-oid routines))
          (indexes nil))
      (maphash (lambda (name index)
                 (declare (ignore name))
                 (when (block matches
                         (map-index-expression-routine-oids
                          (lambda (oid)
                            (when (member oid oids :test #'eql)
                              (return-from matches t)))
                          index)
                         nil)
                   (push index indexes)))
               (catalog-transaction-merged-name-map transaction :index))
      indexes)))

(defun cascade-index-relation-locks (indexes)
  "Resolve index and owning heap lock targets while the catalog is stable."
  (drop-index-relation-lock-set
   (mapcar (lambda (index) (cons (pg-index-name index) index)) indexes)
   #'find-table-by-oid))

(defun stage-routine-dependent-index-drops (transaction indexes)
  "Retire the exact locked indexes identified by the cascade."
  (dolist (index indexes)
    (let* ((name (pg-index-name index))
           (table (find-table-by-oid (pg-index-table-oid index))))
      (unless (and (eq index (catalog-transaction-lookup transaction :index name))
                   table
                   (transaction-held-relation-lock-p (pg-index-relfilenode index) *backend*)
                   (transaction-held-relation-lock-p (pg-class-relfilenode table) *backend*))
        (ereport "40001" "index ~s changed during routine cascade planning" name))
      (when (pg-index-constraint-p index)
        (ereport "2BP01" "cannot drop index ~s because a table constraint requires it" name))
      (check-table-not-in-use table "DROP INDEX")
      (catalog-transaction-stage transaction :index name nil))))

(defun plan-stored-regclass-cascade (transaction roots &key routine-roots view-roots sequence-names)
  "Collect the transitive effects of dropping relations, views, and routines."
  (let* ((database (catalog-transaction-database transaction))
         (relations (catalog-transaction-merged-name-map transaction :table))
         (oids (append (mapcar (lambda (root)
                                 (etypecase root
                                   (pg-class (pg-class-oid root))
                                   (pg-index (pg-index-oid root))))
                               roots)
                       (mapcar #'pg-class-oid view-roots)))
         (routines (copy-list routine-roots))
         (views (copy-list view-roots))
         (indexes nil))
    (loop
      (let ((row-types (append (dropped-relation-row-types roots) (dropped-relation-row-types views)))
            (previous-count (+ (length oids) (length routines))))
        (dolist (oid oids)
          (dolist (view (dependent-views relations oid))
            (unless (member (pg-class-oid view) oids)
              (push (pg-class-oid view) oids)
              (push view views))))
        (do-visible-catalog-relations (routine database :routine)
          (when (or (member (pg-routine-result-row-type-oid routine) row-types)
                    (catalog-sql-routine-body-relation-matches-p routine (lambda (oid) (member oid oids)))
                    (catalog-routine-relation-matches-p routine (lambda (oid) (member oid oids))))
            (pushnew routine routines)))
        (dolist (routine (routine-dependents transaction routines))
          (pushnew routine routines))
        (dolist (view (routine-dependent-views transaction routines))
          (unless (member (pg-class-oid view) oids)
            (push (pg-class-oid view) oids)
            (push view views)))
        (dolist (index (routine-dependent-indexes transaction routines))
          (unless (or (member (pg-index-oid index) oids)
                      (member (pg-index-table-oid index) oids))
            (push (pg-index-oid index) oids)
            (push index indexes)))
        (when (= previous-count (+ (length oids) (length routines)))
          (return))))
    (let ((routine-oids (mapcar #'pg-routine-oid routines)))
      (values routines views
              (remove-if
               (lambda (dependency) (member (pg-class-oid (first dependency)) oids))
               (collect-table-expression-dependencies
                database
                (lambda (expression)
                  (or (cascade-expression-matches-p expression routine-oids oids)
                      (and sequence-names
                           (intersection sequence-names
                                         (catalog-expression-sequence-names expression :static-only-p t)
                                         :test #'string=))))
                sequence-names))
              (remove-if (lambda (index) (member (pg-index-table-oid index) oids)) indexes)))))

(defun stage-cascade-dependent-drops (transaction routines views expressions indexes)
  "Stage view, index, table expression, and routine drops for a cascade."
  (stage-cascade-view-roots transaction views)
  (stage-routine-dependent-index-drops transaction indexes)
  (dolist (dependency expressions)
    (stage-dependent-table-expression-drop transaction dependency))
  (dolist (routine routines)
    (catalog-transaction-stage transaction :routine (pg-routine-signature routine) nil)))

(defun stage-stored-regclass-cascade (transaction routines views expressions &optional indexes)
  "Publish the planned dependent drops with the relation's catalog transaction."
  (when (or routines expressions indexes)
    (when (logical-ddl-active-p transaction)
      (ereport "0A000" "stored expression cascade is unsupported during logical capture"))
    (ensure-current-cascade-routines routines)
    (dolist (view views) (ensure-current-table view))
    (stage-cascade-dependent-drops transaction routines views expressions indexes)))

(defun routines-dependent-on-column (database oid attnum)
  "Find visible routines with a bound reference to one attribute."
  (let ((routines nil))
    (do-visible-catalog-relations (routine database :routine)
      (let ((body (pg-routine-sql-body routine)))
        (when (and body
                   (some (lambda (attribute)
                           (and (eql oid (first attribute)) (eql attnum (second attribute))))
                         (pg-sql-routine-body-attribute-dependencies body)))
          (push routine routines))))
    routines))

(defun plan-bound-column-cascade (transaction table attnum routine-roots indexes)
  "Plan a column cascade without including the surviving table as a drop root."
  (let ((view-roots (dependent-views (catalog-transaction-merged-name-map transaction :table)
                                     (pg-class-oid table) attnum)))
    (when (or routine-roots view-roots indexes)
      (plan-stored-regclass-cascade transaction indexes :routine-roots routine-roots :view-roots view-roots))))

(defun stage-routine-column-drop-dependencies (transaction table column cascade-p indexes)
  "Stage routine and view cascades while keeping local edits on the detached table."
  (let* ((database (catalog-transaction-database transaction))
         (oid (pg-class-oid table))
         (attnum (pg-column-attnum column))
         (routine-roots (routines-dependent-on-column database oid attnum)))
    (unless cascade-p
      (when routine-roots
        (ereport "2BP01" "cannot drop column ~a of table ~a because other objects depend on it"
                 (pg-column-name column) (pg-class-name table)))
      (check-stored-regclass-drop-dependencies database indexes)
      (return-from stage-routine-column-drop-dependencies table))
    (multiple-value-bind (routines views expressions dependent-indexes)
        (plan-bound-column-cascade transaction table attnum routine-roots indexes)
      (unless (or routines views expressions dependent-indexes)
        (return-from stage-routine-column-drop-dependencies table))
      (let* ((remote (remove oid expressions :key (lambda (entry) (pg-class-oid (first entry)))))
             (routine-oids (mapcar #'pg-routine-oid routines))
             (relation-oids (append (mapcar #'pg-class-oid views) (mapcar #'pg-index-oid indexes)
                                    (mapcar #'pg-index-oid dependent-indexes)))
             (local (table-expression-dependency
                     table (lambda (expression)
                             (cascade-expression-matches-p expression routine-oids relation-oids))
                     nil)))
        (dolist (entry remote)
          (unless (transaction-held-relation-lock-p (pg-class-relfilenode (first entry)) *backend*)
            (ereport "40001" "column cascade dependencies changed while acquiring relation locks")))
        (stage-stored-regclass-cascade transaction routines views remote dependent-indexes)
        (if local (remove-dependent-table-expressions table (second local) (third local)) table)))))

(defun ensure-current-cascade-routines (routines)
  "Revalidate the planned routine descriptors while holding the write and catalog locks."
  (dolist (routine routines)
    (unless (eq routine (visible-stored-routine (pg-routine-signature routine)))
      (ereport "40001" "function ~s changed during cascade planning" (pg-routine-name routine)))))
