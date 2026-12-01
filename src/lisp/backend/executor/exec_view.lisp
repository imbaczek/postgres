;;;; exec_view.lisp -- Stored view analysis, SQL rendering, and expansion.

(in-package #:pg)

(defvar *view-source-bindings* nil)

(defun map-view-query-syntax (function node)
  "Copy mutable query syntax while applying FUNCTION before descending."
  (let ((mapped (funcall function node)))
    (cond ((not (eq node mapped)) mapped)
          ((sql-derived-relation-p node)
           (make-sql-derived-relation
            :query (map-view-query-syntax function (sql-derived-relation-query node))))
          ((consp node)
           (cons (map-view-query-syntax function (car node))
                 (map-view-query-syntax function (cdr node))))
          (t node))))

(defun view-query-attribute-dependencies (prepared)
  "Collect relation and attribute identities from resolved Vars in the definition."
  (let ((references (make-hash-table :test #'equal)))
    (visit-prepared-query-expressions
     (lambda (node depth)
       (declare (ignore depth))
       (let ((var (if (eq (first node) :outer-ref) (third node) node)))
         (when (eq (first var) :col)
           (let ((oid (getf (cddr var) :table-oid))
                 (attnum (getf (cddr var) :attnum)))
             (when (and oid (plusp oid) attnum (plusp attnum))
               (setf (gethash (list oid attnum) references) t))))))
     prepared 0 nil (lambda (query) (not (getf query :stored-view-expansion-p)))
     ;; A named whole row depends on its relation, not on each current field.
     (lambda (node) (eq (first node) :whole-row)))
    (sort (loop for reference being the hash-keys of references collect reference)
          (lambda (left right)
            (or (< (first left) (first right))
                (and (= (first left) (first right))
                     (< (second left) (second right))))))))

(defun analyze-view-query (query)
  "Return prepared query, bound syntax and relation OIDs under the catalog view lock."
  (let* ((*view-source-bindings* (make-hash-table :test #'eq))
         (*view-literal-bindings* (make-hash-table :test #'eq))
         (*view-constant-sources* (make-hash-table :test #'eq))
         ;; Give each source name its own identity, even when a caller has
         ;; shared a string between lexical scopes with different CTEs.
         (syntax (map-view-query-syntax
                  (lambda (node)
                    (typecase node
                      (string (copy-seq node))
                      (sql-relation-name (copy-sql-relation-name node))
                      (t node)))
                  query))
         (prepared (clear-query-analysis-contexts (prepare-select-internal syntax))))
    (values prepared
            (map-view-query-syntax
             (lambda (node)
               (or (gethash node *view-source-bindings*)
                   (gethash node *view-literal-bindings*)
                   node))
             syntax)
            (sort (remove-duplicates
                   (nconc
                    (loop for reference being the hash-values of *view-source-bindings*
                          collect (view-relation-reference-oid reference))
                    (loop for binding being the hash-values of *view-literal-bindings*
                          when (eq (first binding) :view-bound-nonsequence)
                            collect (third binding)))
                   :test #'eql)
                  #'<)
            (view-query-attribute-dependencies prepared)
            (sort (remove-duplicates
                   (loop for binding being the hash-values of *view-literal-bindings*
                         when (eq (first binding) :view-bound-sequence)
                           collect (cons (second binding) (third binding)))
                   :test #'equal)
                  #'string< :key #'car))))

(defvar *expanding-view-oids* nil)

(defvar *view-definition-outer-scopes* nil
  "Input expression renderers for enclosing LATERAL query scopes.")

(defun view-definition-derived-field-names (source)
  "Return usable field names for a derived source with an unambiguous descriptor."
  (let ((names (map 'list #'pg-column-name (getf source :columns))))
    (when (= (length names) (length (remove-duplicates names :test #'string=)))
      names)))

(defun view-definition-column-sql (slot relations depth)
  (loop for source in relations for alias from 1
        for offset = (getf source :offset)
        when (< offset slot (+ offset (getf source :width) 1))
          return (if (and (not (getf source :cte))
                          (zerop (pg-class-oid (getf source :table))))
                     (let ((name (nth (- slot offset 1) (view-definition-derived-field-names source))))
                       (if name
                           (format nil "r~d_~d.~a" depth alias (catalog-sql-quote-ident name))
                           (format nil "r~d_~d.c~d" depth alias (- slot offset))))
                     (format nil "r~d_~d.~a" depth alias
                             (catalog-sql-quote-ident
                              (pg-column-name (aref (getf source :columns) (- slot offset 1))))))
        finally (ereport "0A000" "cannot serialize view column slot ~d" slot)))

(defun write-view-definition-relation (stream source alias render-input)
  (let ((table (getf source :table))
        (depth (length *view-definition-outer-scopes*)))
    (cond ((getf source :cte)
           (format stream "~a" (catalog-sql-quote-ident (getf source :name))))
          ((plusp (pg-class-oid table))
           (format stream "~a.~a"
                   (if (sql-system-relation-p table) "pg_catalog" "public")
                   (catalog-sql-quote-ident (pg-class-name table))))
          (t
           (let* ((query (getf source :subquery-prepared))
                  (names (or (view-definition-derived-field-names source)
                             (loop for slot from 1 to (getf source :width)
                                   collect (format nil "c~d" slot))))
                  (*view-definition-outer-scopes*
                    (cons render-input *view-definition-outer-scopes*))
                  (sql (and query (render-view-query-body query names))))
             (unless sql (ereport "0A000" "cannot serialize view subquery source"))
             (format stream "~a(~a)" (if (getf source :lateral-reference) "LATERAL " "") sql))))
    (format stream " AS r~d_~d" depth alias)))

(defun view-definition-order-direction-sql (direction)
  (ecase direction
    ((nil) "") ((t) " DESC")
    (:asc-nulls-first " NULLS FIRST")
    (:desc-nulls-last " DESC NULLS LAST")))

(defun write-view-definition-order (stream prepared render)
  (when (getf prepared :order)
    (write-string " ORDER BY " stream)
    (loop for (expression . direction) in (getf prepared :order)
          for first-p = t then nil
          for position = (position expression (getf prepared :targets)
                                   :key (lambda (target) (getf target :expr)))
          do (unless first-p (write-string ", " stream))
             (cond ((or (eq (first expression) :sort-output)
                        (and (getf prepared :distinct) (eq (first expression) :col)))
                    (format stream "~d" (second expression)))
                   (position (format stream "~d" (1+ position)))
                   (t (write-string (funcall render expression) stream)))
             (write-string (view-definition-order-direction-sql direction) stream))))

(defun view-definition-aggregate-call-sql (kind input render)
  (if (eq kind :count)
      "count(*)"
      (format nil "~a(~a)"
              (ecase kind
                (:count-expr "count") (:array-agg "array_agg") (:json-agg "json_agg")
                ((:sum :avg :min :max) (string-downcase (symbol-name kind))))
              (funcall render input))))

(defun render-view-window-call (descriptor render)
  (let ((kind (getf descriptor :kind))
        (partition (getf descriptor :partition))
        (order (getf descriptor :order))
        (frame (getf descriptor :frame)))
    (with-output-to-string (stream)
      (write-string (case kind
                      (:row-number "row_number()")
                      (:rank "rank()")
                      (:dense-rank "dense_rank()")
                      (otherwise
                       (view-definition-aggregate-call-sql kind (getf descriptor :input) render)))
                    stream)
      (write-string " OVER (" stream)
      (when partition
        (format stream "PARTITION BY ~{~a~^, ~} " (mapcar render partition)))
      (when order
        (format stream "ORDER BY ~{~a~^, ~} "
                (mapcar (lambda (item)
                          (concatenate 'string (funcall render (car item))
                                       (view-definition-order-direction-sql (cdr item))))
                        order)))
      (format stream "~a BETWEEN UNBOUNDED PRECEDING AND ~a)"
              (symbol-name (first frame))
              (ecase (second frame)
                (:current "CURRENT ROW")
                (:unbounded-following "UNBOUNDED FOLLOWING"))))))

(defun view-definition-grouped-slot-sql (slot prepared render-input)
  "Render a slot in the grouped row as its grouping expression or aggregate."
  (let* ((groups (getf prepared :group-keys))
         (count (length groups)))
    (if (<= slot count)
        (funcall render-input (nth (1- slot) groups))
        (let ((aggregate (nth (- slot count 1) (getf prepared :aggregates))))
          (view-definition-aggregate-call-sql
           (getf aggregate :kind) (getf aggregate :input) render-input)))))

(defun render-view-sublink (descriptor render-parent)
  (let* ((query (sql-subplan-prepared descriptor))
         (names (loop for target in (getf query :targets) for slot from 1
                      collect (format nil "c~d" slot)))
         (sql (let ((*view-definition-outer-scopes*
                      (cons render-parent *view-definition-outer-scopes*)))
                (render-view-query-body query names))))
    (unless sql (ereport "0A000" "cannot serialize view expression subquery"))
    (ecase (sql-subplan-kind descriptor)
      (:scalar (format nil "(~a)" sql))
      (:exists (format nil "EXISTS (~a)" sql))
      (:array (format nil "ARRAY(~a)" sql))
      ((:any :all)
       (let ((comparison (sql-subplan-test descriptor)))
         (format nil "(~a ~a ~a (~a))"
                 (funcall render-parent (third comparison))
                 (second comparison)
                 (symbol-name (sql-subplan-kind descriptor)) sql))))))

(defun view-definition-whole-row-sql (index relations depth)
  "Render a whole-row value without expanding it into result columns."
  (let ((source (and (typep index '(integer 0 *)) (nth index relations))))
    (unless source (ereport "0A000" "cannot serialize a whole row without its source"))
    (let ((source-alias (format nil "r~d_~d" depth (1+ index))))
      (if (or (getf source :cte)
              (plusp (pg-class-oid (getf source :table)))
              (view-definition-derived-field-names source))
          ;; A qualified star in expression context retains one record value.
          (format nil "(CASE WHEN TRUE THEN ~a.* END)" source-alias)
          (let* ((names (map 'list #'pg-column-name (getf source :columns)))
                 (record-alias (loop for alias = "whole_row" then (concatenate 'string alias "_")
                                     unless (member alias names :test #'string=) return alias))
                 (fields (loop for name in names for slot from 1
                               collect (format nil "~a.c~d AS ~a" source-alias slot
                                               (catalog-sql-quote-ident name)))))
            ;; Synthetic names keep positional references unambiguous. Rebuild
            ;; the record's original labels and retain NULL for an absent row.
            (format nil
                    "(CASE WHEN pg_catalog.row_to_json(~a.*) IS NULL THEN NULL ELSE (SELECT ~a FROM (SELECT ~{~a~^, ~}) AS ~a) END)"
                    source-alias record-alias fields record-alias))))))

(defun render-view-select-body (prepared output-names union-arm-p)
  "Render a bound SELECT body using live catalog identifiers."
  (let* ((relations (getf prepared :relations))
         (qualifications (getf prepared :qualification-identity))
         (where (if qualifications (car qualifications) (getf prepared :where)))
         (having (cdr qualifications))
         (outer-scopes *view-definition-outer-scopes*)
         (depth (length outer-scopes))
         (windows (getf prepared :windows))
         (window-keys (getf prepared :window-keys))
         (window-start (getf prepared :window-input-width))
         (input-width (- window-start (length window-keys)))
         (set-start (+ window-start (length windows))))
    (labels ((render-row (index)
               (view-definition-whole-row-sql index relations depth))
             (render-outer (level expression)
               (let ((renderer (nth (1- level) outer-scopes)))
                 (unless renderer
                   (ereport "0A000" "cannot serialize outer reference at level ~d" level))
                 (funcall renderer expression)))
             (render-input (expression)
               (catalog-canonical-expression-sql
                expression nil (lambda (slot) (view-definition-column-sql slot relations depth))
                #'render-outer
                (lambda (descriptor) (render-view-sublink descriptor #'render-input)) #'render-row))
             (render-output-slot (slot)
               (cond ((> slot set-start)
                      (render (nth (- slot set-start 1) (getf prepared :set-functions))))
                     ((> slot window-start)
                      (render-view-window-call
                       (nth (- slot window-start 1) windows) #'render))
                     ((> slot input-width)
                      (render (nth (- slot input-width 1) window-keys)))
                     ((getf prepared :aggregate-p)
                      (view-definition-grouped-slot-sql slot prepared #'render-input))
                     (t (view-definition-column-sql slot relations depth))))
             (render (expression)
               (catalog-canonical-expression-sql
                expression nil #'render-output-slot #'render-outer
                (lambda (descriptor) (render-view-sublink descriptor #'render)) #'render-row)))
      (handler-case
          (with-output-to-string (stream)
            (write-string (if (getf prepared :distinct) "SELECT DISTINCT " "SELECT ") stream)
            (loop for target in (getf prepared :targets)
                  for name in output-names
                  for expression = (getf target :expr)
                  for first-p = t then nil
                  do (unless first-p (write-string ", " stream))
                     (format stream "~a AS ~a"
                             (if (and union-arm-p (in-unknown-constant-p expression))
                                 (if (eq (second expression) +null+) "NULL"
                                     (catalog-sql-literal (second expression)))
                                 (render expression))
                             (catalog-sql-quote-ident name)))
            (when relations
              (write-string " FROM " stream)
              (write-view-definition-relation stream (first relations) 1 #'render-input))
            (loop for join in (getf prepared :joins)
                  for source in (rest relations) for alias from 2
                  for kind = (getf join :type)
                  do (format stream " ~a JOIN " (symbol-name kind))
                     (write-view-definition-relation stream source alias #'render-input)
                     (unless (eq kind :cross)
                       (format stream " ON ~a" (render-input (getf join :qual)))))
            (when where (format stream " WHERE ~a" (render-input where)))
            (when (getf prepared :group-keys)
              (format stream " GROUP BY ~{~a~^, ~}"
                      (mapcar #'render-input (getf prepared :group-keys))))
            (when having
              (format stream " HAVING ~a"
                      (render (rewrite-aggregate-columns
                               having (getf prepared :group-keys) (getf prepared :scope)))))
            (write-view-definition-order stream prepared #'render)
            (when (getf prepared :limit)
              (format stream " LIMIT ~d" (getf prepared :limit))))
        (pg-error () nil)))))

(defun render-view-query-core (prepared output-names &optional union-arm-p)
  (let ((operation (getf prepared :set-operation)))
    (if operation
        (let ((left (render-view-query-body (getf prepared :left) output-names t))
              (right (render-view-query-body (getf prepared :right) output-names t)))
          (when (and left right)
            (with-output-to-string (stream)
              (format stream "(~a) UNION~a (~a)" left
                      (if (eq operation :union-all) " ALL" "") right)
              (write-view-definition-order stream prepared nil)
              (when (getf prepared :limit)
                (format stream " LIMIT ~d" (getf prepared :limit))))))
        (render-view-select-body prepared output-names union-arm-p))))

(defun render-view-query-body (prepared output-names &optional union-arm-p)
  (let ((body (render-view-query-core prepared output-names union-arm-p))
        (definitions (getf prepared :ctes)))
    (when (and body definitions)
      (let ((bindings
              (loop for definition in definitions
                    for query = (sql-cte-prepared definition)
                    for names = (mapcar (lambda (target) (getf target :name))
                                        (getf query :targets))
                    for sql = (render-view-query-body query names)
                    unless sql do (return-from render-view-query-body nil)
                      collect (format nil "~a AS ~a(~a)"
                                      (catalog-sql-quote-ident (sql-cte-name definition))
                                      (ecase (sql-cte-materialized definition)
                                        ((nil) "") (:always "MATERIALIZED ") (:never "NOT MATERIALIZED "))
                                      sql))))
        (setf body (format nil "WITH ~:[~;RECURSIVE ~]~{~a~^, ~} ~a"
                           (some (lambda (definition)
                                   (getf (sql-cte-prepared definition) :recursive-cte))
                                 definitions)
                           bindings body))))
    body))

(defun render-bound-view-definition (view definition)
  "Reconstruct supported bound query trees under the catalog view lock."
  (let* ((*view-definition-outer-scopes* nil)
         (*view-source-bindings* nil)
         (*select-cte-environment* nil)
         (*select-outer-scope* nil)
         (syntax (pg-view-definition-query definition))
         (prepared (prepare-select-internal syntax))
         (output-names (map 'list #'pg-column-name (pg-class-columns view)))
         (sql (render-view-query-body prepared output-names)))
    (when sql (concatenate 'string sql ";"))))

(defun view-definition-display-sql (view)
  "Return SQL for a stored view while the caller holds the catalog view lock."
  (let ((definition (pg-class-view-definition view)))
    (or (render-bound-view-definition view definition)
        (pg-view-definition-source definition))))

(defun prepare-view-select-source (table name alias offset)
  "Expand a stored query in its own namespace through the derived-query planner."
  (let ((oid (pg-class-oid table)))
    (when (member oid *expanding-view-oids*)
      (ereport "42P17" "infinite recursion detected in view \"~a\"" (pg-class-name table)))
    (let* ((*expanding-view-oids* (cons oid *expanding-view-oids*))
           (*view-source-bindings* nil)
           (*select-cte-environment* nil)
           (*select-outer-scope* nil)
           (definition (pg-class-view-definition table))
           (source (prepare-select-source
                    (make-sql-derived-relation :query (pg-view-definition-query definition))
                    alias offset))
           (columns (pg-class-columns table)))
      (unless (= (getf source :width) (length columns))
        (error "Stored query width differs from the descriptor of view ~a" name))
      (setf (getf source :name) name
            (getf source :table) table
            (getf source :columns) columns
            (getf source :origins) nil)
      (setf (getf (getf source :subquery-prepared) :stored-view-expansion-p) t)
      source)))
