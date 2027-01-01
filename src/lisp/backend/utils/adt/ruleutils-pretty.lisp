;;;; Format view queries, including named set outputs and nested sources.

(in-package #:pg)

(defun view-constant-projection-p (expression)
  (case (first expression)
    ((:const :bool) t)
    (:cast (view-constant-projection-p (second expression)))))

(defun pretty-view-constant-order-key (expression prepared)
  "Resolve a sort slot to the projected expression used by the view."
  (if (or (eq (first expression) :sort-output)
          (and (getf prepared :distinct) (not (getf prepared :distinct-on-indices))
               (eq (first expression) :col)))
      (getf (nth (1- (second expression)) (getf prepared :targets)) :expr)
      expression))

(defun pretty-view-projection-p (expression columns)
  (or (view-constant-projection-p expression)
      (and (eq (first expression) :col)
           (<= 1 (second expression) (length columns)))))

(defun pretty-view-filter-p (expression columns)
  "Recognize filters whose grouping the catalog expression renderer preserves."
  (or (pretty-view-projection-p expression columns)
      (case (first expression)
        (:binop
         (and (member (second expression) '("=" "<>" "<" ">" "<=" ">=") :test #'equal)
              (pretty-view-projection-p (third expression) columns)
              (pretty-view-projection-p (fourth expression) columns)))
        ((:is-null :is-json) (pretty-view-projection-p (second expression) columns))
        (:not (pretty-view-filter-p (second expression) columns))
        ((:and :or)
         (and (pretty-view-filter-p (second expression) columns)
              (pretty-view-filter-p (third expression) columns))))))

(defun write-pretty-view-sort-key (stream key prepared render table columns alias output-names
                                   &optional (input-column #'identity) qualified-p)
  "Render an analyzed sort key without letting an output alias change its binding."
  (let ((name (when (eq (first key) :col)
                (pg-column-name (aref columns (1- (second key)))))))
    (when (and (not qualified-p) name
               (loop for output in output-names
                     for target in (getf prepared :targets)
                     for projection = (funcall input-column (getf target :expr))
                       thereis (and (equal name output)
                                    (not (and (eq (first projection) :col)
                                              (= (second key) (second projection)))))))
      (format stream "~a." (catalog-display-identifier (or alias (pg-class-name table)))))
    (write-string (if (getf prepared :distinct-on-indices)
                      (distinct-on-view-key-sql key render)
                      (funcall render key))
                  stream)
    ;; A bare positive integer here would be read as a target ordinal.
    (when (and (not (getf prepared :distinct-on-indices)) (eq (first key) :const)
               (eq (getf (cddr key) :type) :int4)
               (typep (second key) '(integer 0 #x7fffffff)))
      (write-string "::integer" stream))))

(defun write-pretty-view-targets (stream targets output-names render column-name-for prefix wrap-column &optional set-arm-p)
  "Write the target list using the current line width after PREFIX."
  (let ((line-width (+ (pretty-view-display-indent) (sql-text-octet-length prefix)))
        (previous-multiline-p nil))
    (format stream "~v@T~a" (pretty-view-display-indent) prefix)
    (loop for target in targets
          for name in output-names
          for first-p = t then nil
          for expression = (getf target :expr)
          for column-name = (or (funcall column-name-for expression)
                                (when (eq set-arm-p :right) "?column?"))
          for rendered = (cond ((and set-arm-p (in-unknown-constant-p expression)
                                     (not (member :collate-clause-p expression)))
                                (if (eq (second expression) +null+) "NULL"
                                    (catalog-sql-literal (second expression))))
                               (set-arm-p
                                (pretty-view-bare-expression-sql expression (funcall render expression) :pretty-view))
                               (t (funcall render expression)))
          for field = (if (or (null name) (equal column-name name)) rendered
                          (format nil "~a AS ~a" rendered (catalog-display-identifier name)))
          for field-width = (sql-text-octet-length field)
          for newline = (position #\Newline field :from-end t)
          do (unless first-p
               (cond ((and (not (minusp wrap-column))
                           (or previous-multiline-p
                               (> (+ line-width 2 field-width) wrap-column)))
                      (format stream ",~a" (pretty-view-line-prefix 4))
                      (setf line-width (+ (pretty-view-display-indent) 4)))
                     (t (write-string ", " stream)
                        (incf line-width 2))))
             (write-string field stream)
             (setf previous-multiline-p (not (null newline))
                   line-width (if newline
                                  (sql-text-octet-length (subseq field (1+ newline)))
                                  (+ line-width field-width))))))

(defun pretty-view-target-p (expression columns grouped-p &optional set-arm-p)
  "Recognize targets supported by the single-relation view formatter."
  (let ((input (window-input-expression expression)))
    (if grouped-p
        (eq (first input) :col)
        (or (pretty-view-projection-p input columns)
            (and set-arm-p (eq (first input) :binop)
                 (member (expr-type input) '(:int2 :int4 :int8))
                 (simple-scalar-expression-p input t t))
            (and (eq (first expression) :col)
                 (or (getf (cddr expression) :window-output)
                     (getf (cddr expression) :set-function-expression)))))))

(defun pretty-view-order-supported-p (order prepared columns grouped-p)
  "Check that every sort expression is representable in the view's input scope."
  (every (lambda (item)
           (let ((key (window-input-expression
                       (pretty-view-constant-order-key (car item) prepared))))
             (if grouped-p (eq (first key) :col)
                 (pretty-view-projection-p key columns))))
         order))

(defun pretty-view-bare-expression-sql (expression sql display-mode)
  "Remove the outer parentheses where the SQL grammar delimits the expression."
  (if (and (eq display-mode :pretty-view)
           (member (first expression) '(:binop :is-null :is-json :and :or :not))
           (not (member :collate-clause-p expression)))
      (subseq sql 1 (1- (length sql)))
      sql))

(defun pretty-view-window-key-sql (render key)
  "Label naturally typed constants in a window's partition or order list."
  (let* ((key (window-input-expression key))
         (sql (funcall render key)))
    (cond ((or (eq (first key) :bool)
               (and (eq (first key) :const) (equal (expr-type key) :bool)
                    (not (eq (second key) +null+))))
           (concatenate 'string sql "::boolean"))
          ((and (eq (first key) :const) (member (expr-type key) '(:int4 :numeric))
                (plusp (length sql)) (digit-char-p (char sql 0))
                (not (search "::" sql)))
           (format nil "~a::~a" sql (sql-format-type-name (expr-type key) -1)))
          (t sql))))

(defun pretty-view-named-source-p (source)
  "Recognize named relations and CTEs whose column references can be rendered directly."
  (let ((alias (getf source :alias)))
    (and (or (getf source :cte) (plusp (pg-class-oid (getf source :table))))
         (or (null alias) (stringp alias)))))

(defvar *pretty-view-source-names* nil
  "Assigned source names in the current query and its enclosing queries.")

(defun preferred-pretty-view-source-name (source)
  (or (getf source :alias)
      (if (getf source :cte) (getf source :name) (pg-class-name (getf source :table)))))

(defun assign-pretty-view-source-names (sources)
  "Allocate unique visible names in FROM order, reserving names from enclosing queries."
  (let ((used (make-hash-table :test #'equal)))
    (dolist (entry *pretty-view-source-names*)
      (setf (gethash (cdr entry) used) 0))
    (append
     (loop for source in sources
           for preferred = (preferred-pretty-view-source-name source)
           for name = (if (gethash preferred used)
                          (loop for suffix = (format nil "_~d" (incf (gethash preferred used)))
                                for candidate = (concatenate 'string
                                                             (sql-name-input preferred (- 63 (length suffix)))
                                                             suffix)
                                unless (gethash candidate used) return candidate)
                          preferred)
           do (setf (gethash name used) 0)
           collect (cons source name))
     *pretty-view-source-names*)))

(defun pretty-view-source-name (source)
  (or (cdr (assoc source *pretty-view-source-names* :test #'eq))
      (preferred-pretty-view-source-name source)))

(defun pretty-view-qualified-column-sql (slot relations)
  "Resolve a joined input slot to the visible relation and column names."
  (loop for source in relations
        for index = (- slot (getf source :offset) 1)
        for columns = (getf source :columns)
        when (<= 0 index (1- (length columns)))
          return (format nil "~a.~a" (catalog-display-identifier (pretty-view-source-name source))
                         (catalog-display-identifier (pg-column-name (aref columns index))))
        finally (ereport "0A000" "cannot serialize view column slot ~d" slot)))

(defun write-pretty-view-source (stream source)
  (let* ((table (getf source :table))
         (cte (getf source :cte))
         (name (if cte (getf source :name) (pg-class-name table)))
         (reference-name (pretty-view-source-name source)))
    (unless cte
      (when (getf source :only) (write-string "ONLY " stream))
      (let ((visible (lookup-sql-relation name)))
        (unless (and visible (= (pg-class-oid visible) (pg-class-oid table))
                     (not (member name *pretty-view-cte-names* :test #'equal)))
          (write-string (sql-relation-schema table) stream)
          (write-char #\. stream))))
    (write-string (catalog-display-identifier name) stream)
    (when (or (getf source :alias) (not (equal name reference-name)))
      (format stream " ~a" (catalog-display-identifier reference-name)))))

(defun write-pretty-view-from-clause (stream relations joins render display-mode)
  "Print named relations in the original left-to-right FROM item order."
  (when relations
    (format stream "~aFROM " (pretty-view-line-prefix 3))
    (write-pretty-view-source stream (first relations))
    (loop for source in (rest relations)
          for join in joins
          for kind = (getf join :type)
          for qual = (getf join :qual)
          for using = (getf join :using-names)
          for comma-p = (getf join :from-item-start)
          do (cond (comma-p (format stream ",~a" (pretty-view-line-prefix 4)))
                   ((eq kind :inner) (format stream "~aJOIN " (pretty-view-line-prefix 5)))
                   (t (format stream "~a~a JOIN " (pretty-view-line-prefix 5) (symbol-name kind))))
             (write-pretty-view-source stream source)
             (cond (using
                    (format stream " USING (~{~a~^, ~})" (mapcar #'catalog-display-identifier using)))
                   ((not (or comma-p (eq kind :cross)))
                    (format stream " ON ~a"
                            (pretty-view-bare-expression-sql qual (funcall render qual) display-mode)))))))

(defun pretty-view-using-bindings-current-p (relations joins)
  "Check whether USING still resolves names to the saved physical attributes."
  (or (notany (lambda (join) (getf join :using-names)) joins)
      (every (lambda (source)
               (let ((scope-table (getf source :scope-table))
                     (columns (getf source :columns)))
                 (or (null scope-table)
                     (every (lambda (column)
                              (let ((index (1- (pg-column-attnum column))))
                                (and (<= 0 index (1- (length columns)))
                                     (equal (pg-column-name column)
                                            (pg-column-name (aref columns index))))))
                            (pg-class-columns scope-table)))))
             relations)))

(defun pretty-view-row-sql (index attribute relations)
  "Qualify system attributes and let the general deparser handle whole rows."
  (unless attribute
    (ereport "0A000" "cannot serialize a whole row in a pretty view"))
  (format nil "~a.~a" (catalog-display-identifier (pretty-view-source-name (nth index relations)))
          attribute))

(defun pretty-view-select-expressions-supported-p (prepared columns grouped-p set-arm-p where)
  "Check every projected expression, including hidden sort keys, before
writing any SQL. A partial rendering cannot fall back to the stored query."
  (and (pretty-view-order-supported-p (getf prepared :order) prepared columns grouped-p)
       (or (null where) (pretty-view-filter-p where columns))
       (getf prepared :targets)
       (every (lambda (target)
                (pretty-view-target-p (getf target :expr) columns grouped-p set-arm-p))
              (getf prepared :targets))))

(defun render-pretty-view-select (prepared output-names wrap-column display-mode &optional nested-p set-arm-p)
  "Render supported queries over base relations using PostgreSQL's view layout."
  (let* ((relations (getf prepared :relations))
         (joined-p (not (null (rest relations))))
         (qualified-p (or joined-p nested-p))
         (source (first relations))
         (table (getf source :table))
         (columns (if joined-p
                      (apply #'concatenate 'vector (mapcar (lambda (item) (getf item :columns)) relations))
                      (getf source :columns)))
         (alias (getf source :alias))
         (qualifications (getf prepared :qualification-identity))
         (where (if qualifications (car qualifications) (getf prepared :where)))
         (complete-order (getf prepared :order))
         (indices (getf prepared :distinct-on-indices))
         (set-functions (getf prepared :set-functions))
         (windows (getf prepared :windows))
         (window-start (getf prepared :window-input-width))
         (declarations (getf prepared :named-windows))
         (grouped-p (and (not joined-p) indices (getf prepared :aggregate-p) (null alias)
                         (every (lambda (key) (eq (first key) :col))
                                (getf prepared :group-keys))))
         (order (if indices (subseq complete-order 0 (getf prepared :explicit-order-count))
                    complete-order)))
    (when (and (every #'pretty-view-named-source-p relations)
               (pretty-view-using-bindings-current-p relations (getf prepared :joins))
               (or (not joined-p) (eq display-mode :pretty-view))
               (not (cdr qualifications))
               (not (or (consp (getf prepared :limit)) (consp (getf prepared :offset))))
               (notany (lambda (key) (getf prepared key))
                       '(:set-operation :recursive-cte))
               (or (not (or windows declarations set-functions))
                   (and indices (not (getf prepared :aggregate-p))))
               (or grouped-p (not (getf prepared :aggregate-p)))
               (notany (lambda (descriptor) (getf descriptor :direct-args)) (getf prepared :aggregates))
               (pretty-view-select-expressions-supported-p prepared columns grouped-p set-arm-p where))
      (labels ((render-input (expression)
                 (catalog-canonical-expression-sql
                  (window-input-expression expression) table
                  (when (or qualified-p windows set-functions) #'render-input-column) nil nil
                  (when qualified-p #'render-row) display-mode))
               (render-row (index &optional attribute)
                 (pretty-view-row-sql index attribute relations))
               (render-input-column (slot)
                 (let* ((keys (getf prepared :window-keys))
                        (index (- slot (- window-start (length keys)) 1)))
                   (if (<= 0 index (1- (length keys)))
                       (render-input (nth index keys))
                       (if qualified-p (pretty-view-qualified-column-sql slot relations)
                           (catalog-render-expression-column slot table nil display-mode)))))
               (input-column (expression)
                 (setf expression (window-input-expression expression))
                 (when (eq (first expression) :col)
                   (if grouped-p (nth (1- (second expression)) (getf prepared :group-keys))
                       (when (<= 1 (second expression) (length columns)) expression))))
               (render (expression)
                 (cond (grouped-p
                        (view-definition-grouped-slot-sql (second expression) prepared #'render-input))
                       ((and windows (eq (first expression) :col)
                             (getf (cddr expression) :window-output))
                        (render-view-window-call
                         (nth (- (second expression) window-start 1) windows)
                         #'render-input declarations #'catalog-display-identifier
                         (lambda (argument)
                           (pretty-view-bare-expression-sql
                            argument (render-input argument) display-mode)) #'pretty-view-window-key-sql))
                       ((and (eq (first expression) :col)
                             (getf (cddr expression) :set-function-expression))
                        (render-input (getf (cddr expression) :set-function-expression)))
                       (t (render-input expression))))
               (write-key (stream key)
                 (let* ((key (window-input-expression key))
                        (column (when grouped-p (input-column key))))
                   (cond ((not grouped-p)
                          (write-pretty-view-sort-key stream key prepared #'render
                                                      table columns alias output-names #'input-column qualified-p))
                         (column
                          (write-pretty-view-sort-key stream column prepared #'render-input
                                                      table columns alias output-names #'input-column qualified-p))
                         (t (format stream "(~a)" (render key)))))))
        (with-output-to-string (stream)
          (let* ((prefix
                   (cond (indices
                          (with-output-to-string (prefix-stream)
                            (write-string " SELECT DISTINCT ON (" prefix-stream)
                            (loop for index in indices for first-p = t then nil
                                  for key = (pretty-view-constant-order-key (car (nth index complete-order))
                                                                            prepared)
                                  do (unless first-p (write-string ", " prefix-stream))
                                     (write-key prefix-stream key))
                            (write-string ") " prefix-stream)))
                         ((getf prepared :distinct) " SELECT DISTINCT ")
                         (t " SELECT "))))
            (write-pretty-view-targets
             stream (getf prepared :targets) output-names #'render
             (lambda (expression)
               (let ((column (input-column expression)))
                 (when column (pg-column-name (aref columns (1- (second column)))))))
             prefix wrap-column set-arm-p))
          (write-pretty-view-from-clause stream relations (getf prepared :joins) #'render-input display-mode)
          (when where
            (format stream "~aWHERE ~a" (pretty-view-line-prefix 2)
                    (pretty-view-bare-expression-sql where (render-input where) display-mode)))
          (when (and grouped-p (getf prepared :group-keys))
            (format stream "~aGROUP BY ~{~a~^, ~}" (pretty-view-line-prefix 2)
                    (mapcar #'render-input (getf prepared :group-keys))))
          (write-view-window-declarations stream declarations #'render-input t #'pretty-view-window-key-sql)
          (when order
            (format stream "~aORDER BY " (pretty-view-line-prefix 2))
            (loop for (expression . direction) in order
                  for key = (pretty-view-constant-order-key expression prepared)
                  for first-p = t then nil
                  do (unless first-p (write-string ", " stream))
                     (write-key stream key)
                     (write-string (view-definition-order-direction-sql direction) stream)))
          (write-view-definition-row-counts stream prepared #'render t))))))

(defun pretty-view-set-arm-parentheses-p (prepared)
  (some (lambda (key) (getf prepared key)) '(:ctes :order :offset :limit)))

(defun render-pretty-view-set-arm (query names wrap-column display-mode nested-set-p set-arm)
  "Render an arm and preserve any parentheses required by its clauses or precedence."
  (let* ((indent (pretty-view-display-indent))
         (sql (let ((*pretty-view-indent* (if nested-set-p (+ *pretty-view-indent* 8) *pretty-view-indent*)))
                (render-pretty-view-query query names wrap-column display-mode t set-arm))))
    (when sql
      (cond (nested-set-p
             (format nil "~v@T(~%~a~a)" indent sql (pretty-view-line-prefix 0)))
            ((pretty-view-set-arm-parentheses-p query)
             (format nil "~v@T(~a)" indent (subseq sql indent)))
            (t sql)))))

(defvar *pretty-view-set-output-names* nil
  "View column names to print on each arm of a top-level set operation.")

(defun pretty-view-coerced-set-arm (query coercions)
  "Use already analyzed constant coercions without changing the saved query."
  (flet ((coerced-constant-p (target coercion)
           (and (in-unknown-constant-p (getf target :expr))
                (eq (first coercion) :const))))
    (let ((targets (getf query :targets)))
      (if (and (not (getf query :set-operation)) (some #'coerced-constant-p targets coercions))
          (let ((copy (copy-list query)))
            (setf (getf copy :targets)
                  (loop for target in targets for coercion in coercions
                        collect (if (coerced-constant-p target coercion)
                                    (let* ((target (copy-list target))
                                           (original (getf target :expr))
                                           (expression (if (member :collate-clause-p original)
                                                           (nconc (annotate-expression-collation
                                                                   (copy-list coercion)
                                                                   (expr-collation original) t)
                                                                  (list :collate-clause-p t))
                                                           coercion)))
                                      (setf (getf target :expr) expression)
                                      target)
                                    target)))
            copy)
          query))))

(defun render-pretty-view-set (prepared output-names wrap-column display-mode set-arm)
  "Render a set-operation tree, using the leftmost projection for output names.
A right subtree inherits hidden generated names on both of its arms."
  (let* ((operation (getf prepared :set-operation))
         (coercions (getf prepared :coercions))
         (left (pretty-view-coerced-set-arm (getf prepared :left) (first coercions)))
         (right (pretty-view-coerced-set-arm (getf prepared :right) (second coercions)))
         (left-operation (getf left :set-operation))
         (left-nested-p (and left-operation (not (eq left-operation operation))
                             (not (pretty-view-set-arm-parentheses-p left))))
         (right-nested-p (and (getf right :set-operation)
                              (not (pretty-view-set-arm-parentheses-p right)))))
    (when (eq display-mode :pretty-view)
      (let* ((left-sql (render-pretty-view-set-arm left output-names wrap-column display-mode
                                                   left-nested-p (or set-arm :left)))
             (names (or *pretty-view-set-output-names*
                        (mapcar (lambda (target)
                                  (let ((name (getf target :name)))
                                    (unless (equal name "?column?") name)))
                                (getf right :targets))))
             (right-sql (render-pretty-view-set-arm right names wrap-column display-mode
                                                    right-nested-p :right)))
        (when (and left-sql right-sql)
          (with-output-to-string (stream)
            (write-string left-sql stream)
            (format stream "~a~a~:[~; ALL~]"
                    (if left-nested-p " " (pretty-view-line-prefix 0))
                    (sql-set-operation-name operation)
                    (member operation '(:union-all :intersect-all :except-all)))
            (if right-nested-p
                (format stream " ~a" (subseq right-sql (pretty-view-display-indent)))
                (format stream "~%~a" right-sql))
            (let ((*pretty-view-indent* (max 0 (- *pretty-view-indent* 8))))
              (write-view-definition-order stream prepared nil t)
              (write-view-definition-row-counts stream prepared #'render-view-set-count-expression t))))))))

(defun render-pretty-view-core (prepared output-names wrap-column display-mode nested-p set-arm-p)
  (if (getf prepared :set-operation)
      (let ((*pretty-view-set-output-names*
              (if nested-p *pretty-view-set-output-names* output-names)))
        (render-pretty-view-set prepared output-names wrap-column display-mode set-arm-p))
      (render-pretty-view-select prepared output-names wrap-column display-mode nested-p set-arm-p)))

(defun render-pretty-view-query (prepared output-names wrap-column display-mode &optional nested-p set-arm-p)
  "Render WITH definitions in lexical order, qualifying their input columns."
  (let* ((sources (getf prepared :relations))
         (definitions (getf prepared :ctes))
         (*pretty-view-source-names*
           (if (and sources (or nested-p definitions (rest sources))
                    (every #'pretty-view-named-source-p sources))
               (assign-pretty-view-source-names sources)
               *pretty-view-source-names*))
         (recursive-p (getf prepared :with-recursive))
         (*pretty-view-cte-names* (append (mapcar #'sql-cte-name definitions) *pretty-view-cte-names*)))
    (unless definitions
      (return-from render-pretty-view-query
        (render-pretty-view-core prepared output-names wrap-column display-mode nested-p set-arm-p)))
    (when (eq display-mode :pretty-view)
      (with-output-to-string (stream)
        (format stream "~v@T WITH ~:[~;RECURSIVE ~]" (pretty-view-display-indent) recursive-p)
        (loop for definition in definitions
              for first-p = t then nil
              for name = (sql-cte-name definition)
              for aliases = (sql-cte-aliases definition)
              for query = (sql-cte-prepared definition)
              for names = (or (getf query :cte-body-output-names)
                              (mapcar (lambda (target) (getf target :name)) (getf query :targets)))
              for sql = (let ((*pretty-view-indent* (+ *pretty-view-indent* 8))
                              (*pretty-view-set-output-names* nil))
                          (render-pretty-view-query query names wrap-column display-mode t))
              unless sql do (return-from render-pretty-view-query nil)
                do (unless first-p (write-string ", " stream))
                   (write-string (catalog-display-identifier name) stream)
                   (when aliases
                     (format stream "(~{~a~^, ~})" (mapcar #'catalog-display-identifier aliases)))
                   (format stream " AS ~a(~%~a~a)"
                           (ecase (sql-cte-materialized definition)
                             ((nil) "") (:always "MATERIALIZED ") (:never "NOT MATERIALIZED "))
                           sql (pretty-view-line-prefix 0 (+ *pretty-view-indent* 8))))
        (let ((sql (render-pretty-view-core prepared output-names wrap-column display-mode nested-p set-arm-p)))
          (unless sql (return-from render-pretty-view-query nil))
          (terpri stream)
          (write-string sql stream))))))

(defun render-bound-view-definition (view definition &optional pretty-p)
  "Reconstruct supported bound query trees under the catalog view lock."
  (let* ((*view-definition-outer-scopes* nil)
         (*view-source-bindings* nil)
         (*view-routine-bindings* nil)
         (*rendering-bound-view-p* t)
         (*persistent-expression-context* :view)
         (*select-cte-environment* nil)
         (*select-outer-scope* nil)
         (syntax (pg-view-definition-query definition))
         (prepared (prepare-select-internal syntax))
         (output-names (map 'list #'pg-column-name (pg-class-columns view)))
         (sql (or (when pretty-p
                    (handler-case
                        (render-pretty-view-query
                         prepared output-names (if (integerp pretty-p) pretty-p 0)
                         (if (eq pretty-p :ordinary-view) :ordinary-view :pretty-view))
                      ;; The explicit deparser supplies outer and subquery scopes.
                      (pg-error () nil)))
                  (render-view-query-body prepared output-names))))
    (when sql (concatenate 'string sql ";"))))

(defun view-definition-display-sql (view &optional pretty-p)
  "Return SQL for a stored view while the caller holds the catalog view lock."
  (let ((definition (pg-class-view-definition view)))
    (or (render-bound-view-definition view definition pretty-p)
        (pg-view-definition-source definition))))
