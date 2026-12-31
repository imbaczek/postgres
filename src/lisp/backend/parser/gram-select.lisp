;;;; Query expressions, targets, relation sources, set operations and row counts.

(in-package #:pg)

(defun parse-values-item (p)
  "Bypass precedence parsing only when the delimiter proves the item complete.
A cast or subscript can bind more tightly than a leading sign."
  (flet ((ends-item-p (ahead)
           (let ((next (pcur p ahead)))
             (and next (eq (token-kind next) :punct)
                  (member (token-value next) '("," ")") :test #'string=)))))
    (cond
      ((and (member (pkind p) '(:integer :string)) (ends-item-p 1))
       (parse-constant-token p))
      ((and (or (member (pkind p) '(:numeric :bit-string :parameter))
                (kw-p p "null") (kw-p p "true") (kw-p p "false") (kw-p p "default"))
            (ends-item-p 1))
       (parse-primary p))
      ((and (or (op-p p "-") (op-p p "+"))
            (ends-item-p 2)
            (member (token-kind (pcur p 1)) '(:integer :numeric)))
       (signed-raw-expression (token-value (pnext p)) (parse-primary p)))
      (t (parse-expr p)))))

(defun parse-values-row (p)
  (with-parens (p)
    (loop collect (parse-values-item p) while (match-punct p #\,))))

(defun parse-select-core (p &optional plpgsql-into-p)
  (let* ((distinct (match-kw p "distinct"))
         (distinct-on (when (and distinct (match-kw p "on"))
                        (with-parens (p) (parse-expr-list p)))))
    (unless distinct (match-kw p "all"))
    (let* ((targets (unless (or (at-eof-p p) (punct-p p #\)) (punct-p p #\;)
                                (some (lambda (keyword) (kw-p p keyword))
                                      '("from" "where" "group" "having" "window" "union" "intersect"
                                        "except" "order" "limit" "offset" "fetch")))
                      (parse-target-list p)))
           (into (when (and plpgsql-into-p (match-kw p "into"))
                   (cons (match-plpgsql-into-strict p) (parse-plpgsql-target-list p))))
           (from nil) (from-alias nil) (only-p nil) (joins nil) (where nil) (group-by nil) (having nil))
      (when (and distinct (null targets)) (syntax-error p))
      (when (match-kw p "from")
        (multiple-value-setq (from from-alias joins only-p) (parse-from p)))
      (when (match-kw p "where") (setf where (parse-expr p)))
      (when (match-kw p "group")
        (expect-kw p "by")
        (setf group-by (parse-expr-list p)))
      (when (match-kw p "having") (setf having (parse-expr p)))
      (when (and plpgsql-into-p (null into) (match-kw p "into"))
        (setf into (cons (match-plpgsql-into-strict p) (parse-plpgsql-target-list p))))
      (list* :type :select :targets targets :from from :from-alias from-alias
             :joins joins :where where :group-by group-by :having having :distinct distinct
             :windows (when (match-kw p "window") (parse-window-clause p))
             (append (when only-p (list :only t))
                     (when distinct-on (list :distinct-on distinct-on))
                     (when into (list :plpgsql-into into)))))))

(defun values-row-targets (row)
  (loop for expression in row for index from 1
        collect (list :expr expression :alias (format nil "column~d" index))))

(defun parse-values-query (p)
  "Parse VALUES while keeping every row available for column-wise type resolution."
  (expect-kw p "values")
  (let ((first (parse-values-row p)))
    (if (punct-p p #\,)
        (let ((width (length first)))
          (list :type :select :values-rows
                (cons first
                      (loop while (match-punct p #\,)
                            for row = (parse-values-row p)
                            do (unless (= (length row) width)
                                 (ereport "42601" "VALUES lists must all be the same length"))
                            collect row))))
        (list :type :select :values-query-p t :targets (values-row-targets first)))))

(defun parse-table-query (p)
  "Normalize TABLE to the SELECT representation used for a wildcard relation scan."
  (let* ((only-p (match-kw p "only"))
         (source (if only-p
                     (if (punct-p p #\()
                         (with-parens (p) (parse-relation-reference p))
                         (parse-relation-reference p))
                     (prog1 (parse-relation-reference p) (match-op p "*")))))
    (list* :type :select :targets (list (list :star t)) :from source
           (when only-p (list :only t)))))

(defun parse-select-operand (p)
  (cond ((match-punct p #\()
         (with-parens (p :opening-consumed t) (parse-select-expression p)))
        ((kw-p p "values") (parse-values-query p))
        ((match-kw p "table") (parse-table-query p))
        (t (expect-kw p "select") (parse-select-core p))))

(defun parse-select-expression (p)
  (let ((query (if (kw-p p "with") (parse-with-select p)
                   (parse-select-tail p (parse-select-operand p)))))
    (unless (eq (getf query :type) :select)
      (ereport "0A000" "data-modifying statements are not allowed in a SELECT subquery"))
    query))

(defvar *validate-offset-rows-syntax-p* t)

(defun parse-standard-row-count (p)
  "Read the primary expression or signed numeric literal before ROW or ROWS."
  (if (or (op-p p "+") (op-p p "-"))
      (parse-signed-row-count-literal p)
      (parse-primary p)))

(defun parse-offset-row-count (p)
  "Read a general OFFSET expression, or the narrower SQL ROWS form."
  (let* ((start (sql-parser-pos p))
         (count (parse-expr p))
         (end (sql-parser-pos p)))
    (when (or (kw-p p "row") (kw-p p "rows"))
      (when *validate-offset-rows-syntax-p*
        ;; The suffix determines the grammar. Nested counts in this span
        ;; were already checked during the main expression parse.
        (let ((probe (copy-sql-parser p))
              (*validate-offset-rows-syntax-p* nil))
          (setf (sql-parser-pos probe) start)
          (parse-standard-row-count probe)
          (unless (= (sql-parser-pos probe) end) (syntax-error p))))
      (pnext p))
    count))

(defun parse-fetch-row-count (p)
  "Return the FETCH limit count and whether to include trailing peers."
  (unless (or (match-kw p "first") (match-kw p "next"))
    (syntax-error p "expected FIRST or NEXT after FETCH"))
  (let* ((next (pcur p 1))
         (omitted-p (and (or (kw-p p "row") (kw-p p "rows"))
                         next (eq (token-kind next) :ident) (not (token-quoted-p next))
                         (member (token-value next) '("only" "with") :test #'string=)))
         (count (if omitted-p 1 (parse-standard-row-count p))))
    (unless (or (match-kw p "row") (match-kw p "rows"))
      (syntax-error p "expected ROW or ROWS in FETCH clause"))
    (if (match-kw p "with")
        (progn (expect-kw p "ties") (values count t))
        (progn (expect-kw p "only") (values count nil)))))

(defun parse-set-operation-arm (p left distinct-kind all-kind right-parser)
  (let ((kind (if (match-kw p "all")
                  all-kind
                  (progn (match-kw p "distinct") distinct-kind))))
    (list :type :select :set-operation kind :left left :right (funcall right-parser p))))

(defun parse-intersection-tail (p left)
  (loop while (match-kw p "intersect")
        do (setf left (parse-set-operation-arm p left :intersect :intersect-all #'parse-select-operand)))
  left)

(defun parse-intersection-operand (p)
  (parse-intersection-tail p (parse-select-operand p)))

(defun parse-select-tail (p left)
  "Set operations bind more tightly than an unparenthesized ORDER BY or LIMIT."
  (setf left (parse-intersection-tail p left))
  (loop
    (cond ((match-kw p "union")
           (setf left (parse-set-operation-arm p left :union :union-all #'parse-intersection-operand)))
          ((match-kw p "except")
           (setf left (parse-set-operation-arm p left :except :except-all #'parse-intersection-operand)))
          (t (return))))
  (when (match-kw p "order")
    (when (getf left :order-by) (syntax-error p "multiple ORDER BY clauses"))
    (expect-kw p "by")
    (setf (getf left :order-by) (parse-order-list p)))
  (loop while (or (kw-p p "limit") (kw-p p "offset") (kw-p p "fetch"))
        for first-count-clause-p = t then nil
        for offset-p = (match-kw p "offset")
        for fetch-p = (and (not offset-p) (match-kw p "fetch"))
        for clause = (if offset-p "OFFSET" "LIMIT")
        for key = (if offset-p :offset :limit)
        do (unless (or offset-p fetch-p) (expect-kw p "limit"))
           (when (getf left key) (syntax-error p (format nil "multiple ~a clauses" clause)))
           ;; A new outer row-count tail replaces the inherited FETCH mode.
           (when first-count-clause-p (remf left :with-ties-p))
           (if fetch-p
               (multiple-value-bind (count with-ties-p) (parse-fetch-row-count p)
                 (when with-ties-p
                   (unless (getf left :order-by)
                     (syntax-error p "WITH TIES cannot be specified without ORDER BY"))
                   (setf (getf left :with-ties-p) t))
                 (setf (getf left key) count))
               (setf (getf left key)
                     (cond (offset-p (parse-offset-row-count p))
                           ((match-kw p "all") (list :const +null+))
                           (t (parse-expr p))))))
  ;; Sort the projected VALUES row so its expressions are evaluated only once.
  (if (and (getf left :values-query-p) (getf left :order-by))
      (let ((inner (copy-list left)))
        (remf inner :order-by)
        (remf inner :limit)
        (remf inner :with-ties-p)
        (remf inner :offset)
        (remf inner :with)
        (remf inner :with-recursive)
        (list :type :select :targets (list (list :star t))
              :from (make-sql-derived-relation :query inner)
              :order-by (getf left :order-by) :limit (getf left :limit) :offset (getf left :offset)
              :with-ties-p (getf left :with-ties-p)
              :with (getf left :with) :with-recursive (getf left :with-recursive)))
      left))

(defun parse-select (p &optional return-query-p)
  (parse-select-tail p (parse-select-core p return-query-p)))

(defun parse-qualified-target-star (p)
  (when (eq (pkind p) :ident)
    (let* ((probe (copy-sql-parser p))
           (qualifier (pident probe)))
      (when (and (match-punct probe #\.) (match-op probe "*"))
        (pident p)
        (expect-punct p #\.)
        (expect-op p "*")
        (list :qualified-star qualifier)))))

(defun parse-returning-clause (p)
  (when (match-kw p "returning")
    (let ((options nil))
      (when (match-kw p "with")
        (setf options
              (with-parens (p)
                (let ((result nil))
                  (loop
                    (let ((kind (cond ((match-kw p "old") :old)
                                      ((match-kw p "new") :new)
                                      (t (syntax-error p "expected OLD or NEW")))))
                      (when (getf result kind)
                        (ereport "42601" "~a cannot be specified multiple times" kind))
                      (expect-kw p "as")
                      (setf result (append result (list kind (pident p)))))
                    (unless (match-punct p #\,) (return result)))))))
      (values (parse-target-list p) options))))

(defun parse-target-list (p)
  (loop collect (or (when (match-op p "*") (list :star t))
                    (parse-qualified-target-star p)
                    (parse-target p))
        while (match-punct p #\,)))

(defun parse-target (p)
  (let ((expr (parse-expr p))
        (alias nil))
    (cond
      ((match-kw p "as")
       (setf alias (pident p)))
      ((and (eq (pkind p) :ident)
            (or (token-quoted-p (pcur p))
                (and (not (string= (pval p) "filter"))
                     (not (clause-keyword-p (pval p))))))
       (setf alias (pident p))))
    (list :expr expr :alias alias)))

(defun parse-from-item (p)
  (let ((lateral (match-kw p "lateral")))
    (when (match-punct p #\()
      (return-from parse-from-item
        (with-parens (p :opening-consumed t)
          (let ((query (parse-select-expression p)))
            (setf (getf query :lateral) lateral)
            (make-sql-derived-relation :query query)))))
    (when (and (not lateral) (match-kw p "only"))
      (return-from parse-from-item
        (values (if (punct-p p #\()
                    (with-parens (p) (parse-dml-target p))
                    (parse-dml-target p))
                nil t)))
    (let* ((quoted-p (token-quoted-p (pcur p)))
           (name (pident p))
           (schema (when (match-punct p #\.)
                     (prog1 name (setf name (pident p))))))
      (when (and schema (match-punct p #\.))
        (multiple-value-setq (name schema quoted-p) (parse-qualified-function-tail p schema name)))
      (if (match-punct p #\()
          (let* ((call (parse-function-call p name schema nil t quoted-p))
                 (ordinality (when (match-kw p "with")
                               (expect-kw p "ordinality")
                               t)))
            (values (make-sql-derived-relation
                     :query (list :type :select :lateral t :from-function t :ordinality ordinality
                                  :targets (list (list :expr (list :from-function call)))))
                    name))
          (if lateral (syntax-error p "LATERAL requires a subquery or function")
              (if schema (make-sql-relation-name :schema schema :name name) name))))))

(defun parse-from-function-columns (p)
  "Read either column aliases or a typed column definition list after the opening parenthesis."
  (with-parens (p :opening-consumed t)
    (let ((first-name (pident p)))
      (if (or (punct-p p #\,) (punct-p p #\)))
          (values (cons first-name (when (match-punct p #\,) (parse-ident-list p))) nil)
          (values nil
                  (loop for name = first-name then (pident p)
                        collect (multiple-value-bind (type typmod) (parse-type p)
                                  (list name type typmod))
                        while (match-punct p #\,)))))))

(defun parse-from-relation (p)
  "Parse a FROM source with its alias and optional column definitions."
  (multiple-value-bind (source default-alias only-p) (parse-from-item p)
    (let* ((query (when (sql-derived-relation-p source) (sql-derived-relation-query source)))
           (function-target (when (getf query :from-function) (first (getf query :targets))))
           (alias default-alias)
           (as-p (match-kw p "as"))
           (bare-definition-p (and as-p function-target (punct-p p #\())))
      (cond ((and as-p (not bare-definition-p)) (setf alias (pident p)))
            ((and (eq (pkind p) :ident)
                  (or (token-quoted-p (pcur p)) (not (clause-keyword-p (pval p)))))
             (setf alias (pident p))))
      (when function-target
        (setf (getf function-target :function-alias) alias
              (first (getf query :targets)) function-target))
      (when (and alias (match-punct p #\())
        (unless query
          (ereport "0A000" "column aliases for base tables are not supported"))
        (if function-target
            (multiple-value-bind (aliases fields) (parse-from-function-columns p)
              (when (and bare-definition-p (not fields))
                (syntax-error p "expected a column definition list"))
              (when (and fields (getf query :ordinality))
                (ereport "42601" "WITH ORDINALITY cannot be used with a column definition list"
                         :hint "Put the column definition list inside ROWS FROM()."))
              (setf (getf function-target :column-definitions) fields
                    (first (getf query :targets)) function-target
                    (getf query :column-aliases) aliases))
            (setf (getf query :column-aliases)
                  (with-parens (p :opening-consumed t) (parse-ident-list p)))))
      (when query (setf (sql-derived-relation-query source) query))
      (values source alias only-p))))

(defun parse-join-clause (p)
  (let ((join-type :inner)
        (join-consumed nil))
    (cond
      ((match-kw p "join")
       (setf join-consumed t))
      ((match-kw p "inner")
       (setf join-type :inner))
      ((match-kw p "left")
       (setf join-type :left))
      ((match-kw p "right")
       (setf join-type :right))
      ((match-kw p "full")
       (setf join-type :full))
      ((match-kw p "cross")
       (setf join-type :cross))
      (t (syntax-error p "expected JOIN")))
    (unless join-consumed
      (when (member join-type '(:left :right :full))
        (match-kw p "outer"))
      (expect-kw p "join"))
    (multiple-value-bind (table alias only-p) (parse-from-relation p)
      (let ((join (list* :type join-type :table table :alias alias (when only-p (list :only t)))))
        (cond
          ((eq join-type :cross)
           (list* :condition :cross join))
          ((match-kw p "on")
           (list* :condition (parse-expr p) join))
          ((match-kw p "using")
           (list* :condition (with-parens (p) (parse-ident-list p))
                  :using t join))
          (t
           (syntax-error p "expected ON or USING after JOIN")))))))

(defun parse-from (p)
  (multiple-value-bind (table alias only-p) (parse-from-relation p)
    (let ((joins nil))
      (loop
        (cond
          ((or (kw-p p "join") (kw-p p "inner") (kw-p p "left")
               (kw-p p "right") (kw-p p "full") (kw-p p "cross"))
           (push (parse-join-clause p) joins))
          ((match-punct p #\,)
           (multiple-value-bind (source source-alias source-only-p) (parse-from-relation p)
             (push (list* :type :cross :table source :alias source-alias :from-item-start t
                          (when source-only-p (list :only t))) joins)))
          (t (return))))
      (values table alias (nreverse joins) only-p))))

(defun parse-with-select (p)
  (expect-kw p "with")
  (let* ((recursive-p (match-kw p "recursive"))
         (definitions
           (loop collect
                 (let* ((name (pident p))
                        (aliases (when (punct-p p #\()
                                   (with-parens (p) (parse-ident-list p)))))
                   (expect-kw p "as")
                   (let ((policy (cond ((match-kw p "materialized") :always)
                                       ((match-kw p "not") (expect-kw p "materialized") :never))))
                     (list :name name :aliases aliases :materialized policy
                           :query (with-parens (p)
                                    (when (member (pval p) '("insert" "update" "delete" "merge")
                                                  :test #'equal)
                                      (ereport "0A000" "data-modifying CTEs are not supported"))
                                    (parse-select-expression p)))))
                 while (match-punct p #\,))))
    (when (or (kw-p p "search") (kw-p p "cycle"))
      (ereport "0A000" "recursive SEARCH and CYCLE clauses are not supported"))
    (unless (or (kw-p p "select") (kw-p p "values") (kw-p p "table") (punct-p p #\()
                (kw-p p "insert") (kw-p p "update") (kw-p p "delete") (kw-p p "merge"))
      (ereport "0A000" "unsupported statement after WITH"))
    (let ((query (if (or (kw-p p "insert") (kw-p p "update") (kw-p p "delete") (kw-p p "merge"))
                     (parse-statement p) (parse-select-expression p))))
      (when (getf query :with) (syntax-error p "multiple WITH clauses"))
      (setf (getf query :with) definitions
            (getf query :with-recursive) recursive-p)
      query)))
