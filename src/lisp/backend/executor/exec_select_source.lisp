;;;; Build FROM entries for catalog, CTE, derived and stored view sources.

(in-package #:pg)

(defvar *view-source-bindings* nil)

(defvar *expanding-view-oids* nil)

(defun prepared-from-set-routine (prepared)
  "Capture the selected descriptor for a scalar SETOF source under the catalog lock."
  (let* ((calls (getf prepared :set-functions))
         (call (first calls))
         (options (cdddr call))
         (signature (and (null (rest calls)) (eq (first call) :set-func)
                         (getf options :materialize-routine-set-p)
                         (getf options :routine-signature)))
         (routine (when signature (visible-stored-routine signature))))
    (when (and routine (eql (pg-routine-oid routine) (getf options :routine-oid)))
      routine)))

(defun make-query-target-table (targets name)
  "Build the synthetic descriptor shared by CTEs and FROM subqueries."
  (declare (type list targets))
  (let ((columns (make-array (length targets))))
    (loop for target in targets for slot of-type fixnum from 0
          do (setf (svref columns slot)
                   (make-pg-column :name (getf target :name)
                                   :type (getf target :type)
                                   :typmod (getf target :typmod)
                                   :attnum (1+ slot))))
    (make-pg-class :oid 0 :name name :columns columns)))

(defun derived-source-scope (query preceding-scope)
  "Make the visible parent namespace for one FROM subquery."
  (unless (getf query :lateral)
    (return-from derived-source-scope (make-select-scope)))
  (let ((scope (copy-select-scope (or preceding-scope (make-select-scope)))))
    ;; At the source's lexical level retain the forbidden target for 42P10.
    ;; Nested scopes can still resolve their own names first.
    (when (and *dml-source-target-scope*
               (= (car *dml-source-target-scope*) *select-cte-level*))
      (setf (select-scope-relations scope)
            (append (mapcar (lambda (relation)
                              (let ((copy (copy-select-relation relation)))
                                (setf (select-relation-lateral-forbidden-p copy) t)
                                copy))
                            (select-scope-relations (cdr *dml-source-target-scope*)))
                    (select-scope-relations scope))))
    scope))

(defun derived-source-targets (targets aliases alias ordinality)
  "Apply positional aliases in one pass as in addRangeTableEntryForSubquery.
The subquery owns its target names. Copy only the renamed entries and
count the ordinality column before checking for too many aliases."
  (when ordinality
    (setf targets (append targets (list (list :name "ordinality" :type :int8 :typmod -1
                                              :table-oid 0 :attnum 0)))))
  (unless aliases (return-from derived-source-targets targets))
  (when (> (length aliases) (length targets))
    (ereport "42P10" "table ~s has ~d columns available but ~d columns specified"
             alias (length targets) (length aliases)))
  (loop for target in targets
        collect (if aliases
                    (let ((copy (copy-list target)))
                      (setf (getf copy :name) (pop aliases))
                      copy)
                    target)))

(defun cte-source-definition (source)
  (when (stringp source)
    (cdr (assoc source *select-cte-environment* :test #'equal))))

(defun make-cte-relation-spec (definition alias offset)
  (unless (member definition *select-recursive-worktables* :test #'eq)
    (incf (sql-cte-references definition)))
  (let* ((targets (getf (sql-cte-prepared definition) :targets))
         (name (or alias (sql-cte-name definition)))
         (table (make-query-target-table targets name)))
    (list :name (sql-cte-name definition) :alias alias :table table :offset offset
          :width (length (pg-class-columns table)) :columns (pg-class-columns table) :virtual-p t :origins targets
          :cte definition :cte-worktable (not (null (member definition *select-recursive-worktables* :test #'eq)))
          :cte-filter nil :cte-reference-plan nil :cte-levelsup (- *select-cte-level* (sql-cte-owner-level definition)))))

(defun prepare-derived-select-source (query alias offset preceding-scope &optional view)
  "Prepare a subquery once. Stored views already own their tuple descriptor."
  (let* ((prepared (prepare-select-internal query (derived-source-scope query preceding-scope)))
         (ordinality (getf query :ordinality))
         (targets (derived-source-targets (getf prepared :targets) (getf query :column-aliases)
                                          alias ordinality))
         (table (or view (make-query-target-table targets (or alias "*SELECT*"))))
         (scalar-function-p (and (not ordinality) (getf query :from-function)
                                 (getf (first (getf prepared :targets)) :scalar-function-p))))
    (list :name alias :alias alias :table table :offset offset
          :width (length targets) :columns (pg-class-columns table)
          :virtual-p t :origins targets :subquery-prepared prepared
          :ordinary-derived-p (not (or (getf query :from-function) (getf query :values-rows)))
          :ordinality ordinality
          :default-scroll-scan (or (getf query :from-function) (getf query :values-rows))
          :scalar-function-p scalar-function-p
          :from-set-routine (when scalar-function-p (prepared-from-set-routine prepared))
          ;; Check unused CTEs for legality. Runtime dependencies need only
          ;; the outer frames reached by executable expressions.
          :lateral-reference (and (getf query :lateral)
                                  (prepared-query-lateral-reference-p prepared))
          :lateral-dependent (and (getf query :lateral)
                                  (member 1 (prepared-query-outer-depths prepared)))
          :subquery-plan nil :subquery-logical nil :subquery-physical nil)))

(defun prepare-view-select-source (table name alias offset)
  "Expand a stored query in its own namespace through the derived-query planner."
  (let ((oid (pg-class-oid table)))
    (when (member oid *expanding-view-oids*)
      (ereport "42P17" "infinite recursion detected in view \"~a\"" (pg-class-name table)))
    (let* ((*expanding-view-oids* (cons oid *expanding-view-oids*))
           (*view-source-bindings* nil)
           (*view-routine-bindings* nil)
           (*persistent-expression-context* :view)
           (*select-cte-environment* nil)
           (*select-outer-scope* nil)
           (definition (pg-class-view-definition table))
           (source (prepare-derived-select-source (pg-view-definition-query definition) alias offset nil table))
           (columns (pg-class-columns table)))
      (unless (= (getf source :width) (length columns))
        (error "Stored query width differs from the descriptor of view ~a" name))
      (setf (getf source :name) name
            (getf source :origins)
            (loop for target in (getf source :origins)
                  for column across columns
                  collect (list :expr (getf target :expr)
                                :collation-oid (getf target :collation-oid)
                                :table-oid oid :attnum (pg-column-attnum column))))
      (setf (getf (getf source :subquery-prepared) :stored-view-expansion-p) t)
      source)))

(defun prepare-catalog-select-source (name alias table offset)
  (if (pg-class-view-definition table)
      (prepare-view-select-source table (sql-relation-base-name name) alias offset)
      (make-select-relation-spec name alias table offset)))

(defun prepare-named-select-source (source alias offset)
  (let ((table (select-table-or-error source)))
    (when *view-source-bindings*
      (setf (gethash source *view-source-bindings*)
            (make-view-relation-reference :oid (pg-class-oid table)
                                          :name (sql-relation-base-name source)
                                          :attributes
                                          (loop for column across (pg-class-columns table)
                                                unless (pg-column-dropped-p column)
                                                  collect (list (pg-column-attnum column)
                                                                (pg-column-name column))))))
    (prepare-catalog-select-source source alias table offset)))

(defun view-relation-scope-table (reference table)
  "Expose definition-time names for surviving attributes at their physical slots."
  (let ((scope-table (copy-pg-class table))
        (columns (pg-class-columns table)))
    (setf (pg-class-columns scope-table)
          (coerce (loop for (attnum name) in (view-relation-reference-attributes reference)
                        for column = (and (<= 1 attnum (length columns))
                                          (aref columns (1- attnum)))
                        when (and column (not (pg-column-dropped-p column)))
                          collect (let ((copy (copy-pg-column column)))
                                    (setf (pg-column-name copy) name)
                                    copy))
                  'vector))
    scope-table))

(defun prepare-select-source (source alias offset &optional preceding-scope)
  "Prepare a FROM entry while the caller holds the catalog view lock."
  (let ((definition (cte-source-definition source)))
    (cond (definition (make-cte-relation-spec definition alias offset))
          ((sql-derived-relation-p source)
           (prepare-derived-select-source (sql-derived-relation-query source) alias offset preceding-scope))
          ((view-relation-reference-p source)
           (let* ((oid (view-relation-reference-oid source))
                  (table (or (find-table-by-oid oid) (lookup-sql-system-relation oid))))
             (unless table
               (ereport "42P01" "view references missing relation with OID ~d"
                        (view-relation-reference-oid source)))
             (open-select-relation (observe-prepared-relation oid table))
             (list* :scope-table (view-relation-scope-table source table)
                    (prepare-catalog-select-source (view-relation-reference-name source) alias table offset))))
          (t (prepare-named-select-source source alias offset)))))

(defun select-source-scope-relation (source)
  (make-select-relation :name (getf source :name) :alias (getf source :alias)
                        :table (or (getf source :scope-table) (getf source :table))
                        :whole-row-table (and (getf source :scope-table) (getf source :table))
                        :origins (getf source :origins)
                        :scalar-function-p (getf source :scalar-function-p)
                        :identity (ensure-select-source-identity source)
                        :offset (getf source :offset) :width (getf source :width)))
