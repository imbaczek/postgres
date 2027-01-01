;;;; Render bound SELECT trees with explicit source scopes and grouping.

(in-package #:pg)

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

(defun render-view-from-routine (call render-input set-functions)
  "Render a FROM function with its argument references to the containing SELECT."
  (let ((*view-definition-outer-scopes* (cons render-input *view-definition-outer-scopes*)))
    (labels ((render (expression)
               (catalog-canonical-expression-sql
                expression nil nil
                (lambda (level outer)
                  (let ((renderer (nth (1- level) *view-definition-outer-scopes*)))
                    (unless renderer
                      (ereport "0A000" "cannot serialize routine argument at outer level ~d" level))
                    (funcall renderer outer)))
                (lambda (descriptor) (render-view-sublink descriptor #'render)))))
      (cond
        ;; Recombine the split calls for FROM ... WITH ORDINALITY. A
        ;; qualified multi-argument pg_catalog.unnest would fail on reload.
        ((and (eq (first call) :set-func) (rest set-functions)
              (equal (second call) "unnest"))
         (format nil "unnest(~{~a~^, ~})"
                 (loop for function in set-functions collect (render (first (third function))))))
        ((member (first call) '(:func :set-func :single-record))
         (catalog-render-expression-call call #'render))
        (t (render call))))))

(defun write-view-definition-relation (stream source alias render-input)
  (let* ((table (getf source :table))
         (subquery (getf source :subquery-prepared))
         (set-functions (getf subquery :set-functions))
         (routine (or (getf subquery :ordinality-call)
                      (find-if (lambda (call)
                                 (or (getf (cdddr call) :materialize-routine-set-p)
                                     (getf (cdddr call) :expected-record-fields)))
                               set-functions)))
         (depth (length *view-definition-outer-scopes*)))
    (cond ((getf source :cte)
           (format stream "~a" (catalog-sql-quote-ident (getf source :name))))
          ((plusp (pg-class-oid table))
           (when (getf source :only) (write-string "ONLY " stream))
           (format stream "~a.~a"
                   (sql-relation-schema table)
                   (catalog-sql-quote-ident (pg-class-name table))))
          (routine
           (let ((sql (render-view-from-routine routine render-input set-functions))
                 (ordinality (getf source :ordinality)))
             (when (getf source :lateral-reference) (write-string "LATERAL " stream))
             (cond ((and ordinality
                         (not (member (first routine) '(:func :set-func :single-record :nullif :coalesce))))
                    ;; Analysis can replace a scalar call with a constant or cast.
                    (format stream "(SELECT ~a, 1::bigint)" sql))
                   (t
                    (write-string sql stream)
                    (when ordinality (write-string " WITH ORDINALITY" stream))))))
          (t
           (let* ((names (or (view-definition-derived-field-names source)
                             (loop for slot from 1 to (getf source :width)
                                   collect (format nil "c~d" slot))))
                  (*view-definition-outer-scopes*
                    (cons render-input *view-definition-outer-scopes*))
                  (sql (and subquery (render-view-query-body subquery names))))
             (unless sql (ereport "0A000" "cannot serialize view subquery source"))
             (format stream "~a(~a)" (if (getf source :lateral-reference) "LATERAL " "") sql))))
    (format stream " AS r~d_~d" depth alias)
    (when (and routine (zerop (pg-class-oid table)))
      (let ((fields (when (member (first routine) '(:func :set-func :single-record))
                      (getf (cdddr routine) :expected-record-fields))))
        (format stream " (~{~a~^, ~})"
                (if fields
                    (loop for (name type typmod) in fields
                          collect (format nil "~a ~a" (catalog-sql-quote-ident name)
                                          (catalog-expression-type-sql type (or typmod -1))))
                    (or (mapcar #'catalog-sql-quote-ident (view-definition-derived-field-names source))
                        (loop for slot from 1 to (getf source :width)
                              collect (format nil "c~d" slot)))))))))

(defvar *pretty-view-indent* 0
  "Indentation of a nested query in the pretty view definition.")

(defvar *pretty-view-cte-names* nil
  "Names of CTEs in the enclosing query scopes that may shadow a base relation.")

(defun pretty-view-display-indent (&optional (level *pretty-view-indent*))
  "Scale and wrap deep indentation like ruleutils.c's appendContextKeyword."
  (if (< level 40)
      level
      (mod (floor (- level 40) 4) 40)))

(defun pretty-view-line-prefix (spaces &optional (level *pretty-view-indent*))
  (format nil "~%~v@T" (+ (pretty-view-display-indent level) spaces)))

(defun view-definition-order-direction-sql (direction)
  (ecase direction
    ((nil) "") ((t) " DESC")
    (:asc-nulls-first " NULLS FIRST")
    (:desc-nulls-last " DESC NULLS LAST")))

(defun distinct-on-view-key-sql (key render)
  "Keep a folded DISTINCT ON key from being read as a SQL92 literal reference."
  (let ((sql (funcall render key)))
    (cond ((or (eq (first key) :bool)
               (and (eq (first key) :const) (eq (expr-type key) :bool)))
           (format nil "~a::boolean" sql))
          ((and (eq (first key) :const) (eq (expr-type key) :int4))
           (format nil "~a::integer" sql))
          (t sql))))

(defun write-view-definition-order (stream prepared render &optional pretty-p)
  (let* ((order (getf prepared :order))
         (count (or (getf prepared :explicit-order-count) (length order))))
    (when (plusp count)
      (when pretty-p (write-string (pretty-view-line-prefix 2) stream))
      (write-string (if pretty-p "ORDER BY " " ORDER BY ") stream))
    (loop for (expression . direction) in order
          repeat count
          for first-p = t then nil
          for position = (position expression (getf prepared :targets)
                                   :key (lambda (target) (getf target :expr)))
          do (unless first-p (write-string ", " stream))
             (cond ((or (eq (first expression) :sort-output)
                        (and (getf prepared :distinct) (not (getf prepared :distinct-on-indices))
                             (eq (first expression) :col)))
                    (format stream "~d" (second expression)))
                   (position (format stream "~d" (1+ position)))
                   (t (write-string (if (getf prepared :distinct-on-indices)
                                        (distinct-on-view-key-sql expression render)
                                        (funcall render expression))
                                    stream)))
             (write-string (view-definition-order-direction-sql direction) stream))))

(defun view-aggregate-window-call-name (descriptor arguments)
  "Qualify the bound native call if the emitted inputs could resolve elsewhere."
  (let* ((kind (getf descriptor :kind))
         (canonical-name (aggregate-window-call-name kind))
         (arity (length arguments))
         (oid (getf descriptor :native-oid))
         (namespace (when oid (sql-native-routine-namespace-oid oid)))
         (name (if oid (sql-native-routine-visible-name oid canonical-name) canonical-name))
         (identifier (catalog-display-identifier name))
         (ordering (getf descriptor :argument-order)))
    (when (and namespace (/= namespace 11))
      (return-from view-aggregate-window-call-name
        (format nil "~a.~a" (catalog-display-identifier (sql-regnamespace-output namespace)) identifier)))
    (if (native-call-namespace-overrides-p)
        (unless (deparsed-native-call-resolves-to-p oid name arguments ordering)
          (return-from view-aggregate-window-call-name (concatenate 'string "pg_catalog." identifier)))
        (let ((stored (stored-routine-candidates name nil arity)))
          (when stored
            (let* ((native (if (hypothetical-aggregate-kind-p kind)
                               (mapcar #'car
                                       (positional-native-overload-signatures
                                        (list (find-native-aggregate-window-descriptor name '(:variadic-any))) arity))
                               (aggregate-call-candidates name arity)))
                   (ranked (rank-deparsed-call-overloads
                            stored (visible-native-call-candidates native nil) arguments ordering))
                   (winner (first ranked)))
              (unless (and (null (rest ranked)) (scalar-builtin-p winner)
                           (eql oid (native-implementation-oid winner)))
                (return-from view-aggregate-window-call-name (concatenate 'string "pg_catalog." identifier)))))))
    identifier))

(defun view-definition-aggregate-call-sql (descriptor render &optional (render-argument render) (render-direct render))
  "Render an aggregate call and its decorations in SQL grammar order."
  (let* ((kind (getf descriptor :kind))
         (arguments (aggregate-window-call-arguments kind (getf descriptor :input)))
         (argument-order (getf descriptor :argument-order))
         (sort (getf descriptor :aggregate-sort))
         (filter (getf descriptor :aggregate-filter))
         (slots (append arguments (getf sort :order-inputs)))
         (name (view-aggregate-window-call-name descriptor
                                                (append (getf descriptor :direct-args)
                                                        (if (hypothetical-aggregate-kind-p kind) slots arguments)))))
    (with-output-to-string (stream)
      (cond ((eq kind :count) (format stream "~a(*)" name))
            ((or (member kind '(:mode :percentile-disc :percentile-cont))
                 (hypothetical-aggregate-kind-p kind))
             (format stream "~a(~{~a~^, ~}) WITHIN GROUP (ORDER BY ~{~a~^, ~})" name
                     (mapcar render-direct (getf descriptor :direct-args))
                     (loop for (position type direction) in (getf sort :keys)
                           collect (concatenate 'string (funcall render (nth position slots))
                                                (view-definition-order-direction-sql direction)))))
            (t
             (format stream "~a(~:[~;DISTINCT ~]~{~a~^, ~}" name (getf sort :distinct-width)
                     (if argument-order
                         (loop for (slot . argument-name) in argument-order
                               for sql = (funcall render-argument (nth slot arguments))
                               collect (if argument-name
                                           (format nil "~a => ~a"
                                                   (catalog-display-identifier argument-name) sql)
                                           sql))
                         (mapcar render-argument arguments)))
             (when sort
               (format stream " ORDER BY ~{~a~^, ~}"
                       (loop for (position type direction) in (getf sort :keys)
                             collect (concatenate 'string (funcall render (nth position slots))
                                                  (view-definition-order-direction-sql direction)))))
             (write-char #\) stream)))
      (when filter
        (format stream " FILTER (WHERE ~a)" (funcall render filter))))))

(defun render-view-window-specification (descriptor render &optional parent (identifier-sql #'catalog-sql-quote-ident)
                                                             (render-key #'funcall))
  (let ((partition (unless parent (getf descriptor :partition)))
        (order (unless (and parent (getf descriptor :window-parent)
                            (not (getf descriptor :window-local-order-p)))
                 (getf descriptor :order)))
        (frame (getf descriptor :frame)))
    (with-output-to-string (stream)
      (write-char #\( stream)
      (when parent (write-string (funcall identifier-sql parent) stream))
      (when partition
        (format stream "PARTITION BY ~{~a~^, ~}" (mapcar (lambda (key) (funcall render-key render key)) partition)))
      (when order
        (when (or parent partition) (write-char #\Space stream))
        (format stream "ORDER BY ~{~a~^, ~}"
                (mapcar (lambda (item)
                          (concatenate 'string (funcall render-key render (car item))
                                       (view-definition-order-direction-sql (cdr item))))
                        order)))
      (unless (equal frame '(:range :current))
        (when (or parent order partition) (write-char #\Space stream))
        (flet ((bound-sql (bound)
                 (if (consp bound)
                     (format nil "~a ~a" (funcall render (second bound)) (symbol-name (first bound)))
                     (ecase bound
                       (:current "CURRENT ROW")
                       (:unbounded-preceding "UNBOUNDED PRECEDING")
                       (:unbounded-following "UNBOUNDED FOLLOWING")))))
          (let ((mode (first frame))
                (start (or (third frame) :unbounded-preceding))
                (end (second frame))
                (style (fourth frame)))
            (write-string (if (eq mode :range-offset) "RANGE" (symbol-name mode)) stream)
            (if (or (eq style :explicit)
                    (and (eq mode :rows) (eq end :current) (null style)))
                (format stream " ~a" (bound-sql start))
                (format stream " BETWEEN ~a AND ~a" (bound-sql start) (bound-sql end))))))
      (write-char #\) stream))))

(defun render-view-window-call (descriptor render &optional declarations
                                                    (identifier-sql #'catalog-sql-quote-ident)
                                                    (render-argument render) (render-key #'funcall))
  (format nil "~a~a OVER ~a"
          (view-definition-aggregate-call-sql descriptor render render-argument)
          (case (getf descriptor :null-treatment)
            (:ignore " IGNORE NULLS")
            (:respect " RESPECT NULLS")
            (otherwise ""))
          (if (and declarations (getf descriptor :named-clause-index))
              (funcall identifier-sql
                       (getf (nth (getf descriptor :named-clause-index) declarations) :name))
              (render-view-window-specification
               descriptor render
               (when (and declarations (getf descriptor :window-parent))
                 (getf (nth (getf descriptor :window-parent) declarations) :name))
               identifier-sql render-key))))

(defun view-definition-grouped-slot-sql (slot prepared render-input &optional (render-direct render-input))
  "Render a slot in the grouped row as its grouping expression or aggregate."
  (let* ((groups (getf prepared :group-keys))
         (count (length groups)))
    (if (<= slot count)
        (funcall render-input (nth (1- slot) groups))
        (let ((aggregate (nth (- slot count 1) (getf prepared :aggregates))))
          (view-definition-aggregate-call-sql aggregate render-input render-input render-direct)))))

(defun render-view-sublink (descriptor render-parent)
  (let* ((query (sql-subplan-prepared descriptor))
         (names (loop for target in (getf query :targets) for slot from 1
                      collect (format nil "c~d" slot)))
         (sql (let ((*view-definition-outer-scopes*
                      (cons render-parent *view-definition-outer-scopes*)))
                (render-view-query-body query names))))
    (unless sql (ereport "0A000" "cannot serialize view expression subquery"))
    (ecase (sql-subplan-kind descriptor)
      ((:scalar :multi-assignment) (format nil "(~a)" sql))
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

(defun write-view-definition-row-counts (stream prepared render &optional pretty-p)
  "Serialize query row counts while preserving the peer-inclusive limit mode."
  (let ((limit (getf prepared :limit))
        (offset (getf prepared :offset))
        (prefix (if pretty-p (pretty-view-line-prefix 1) " ")))
    (labels ((count-sql (count)
               (if (consp count) (format nil "(~a)" (funcall render count)) count))
             (write-offset ()
               (when offset
                 (format stream "~aOFFSET ~a" prefix
                         (count-sql offset)))))
      (cond ((getf prepared :with-ties-p)
             (write-offset)
             (format stream "~aFETCH FIRST (~a) ROWS WITH TIES" prefix
                     (if (consp limit) (funcall render limit) limit)))
            (t
             (when pretty-p (write-offset))
             (when limit (format stream "~aLIMIT ~a" prefix (count-sql limit)))
             (unless pretty-p (write-offset)))))))

(defun write-view-window-declarations (stream declarations render &optional pretty-p (render-key #'funcall))
  "Write named window definitions after the query's other input clauses."
  (let ((identifier-sql (if pretty-p #'catalog-display-identifier #'catalog-sql-quote-ident)))
    (loop for declaration in declarations
          for first-p = t then nil
          do (write-string (if first-p (if pretty-p (format nil "~aWINDOW " (pretty-view-line-prefix 2)) " WINDOW ") ", ")
                           stream)
             (format stream "~a AS ~a"
                     (funcall identifier-sql (getf declaration :name))
                     (render-view-window-specification
                      declaration render (getf declaration :reference) identifier-sql render-key)))))

(defun render-view-select-body (prepared output-names union-arm-p &optional output-expression)
  "Render a bound SELECT body using live catalog identifiers.
With OUTPUT-EXPRESSION, render that expression using the same output slots."
  (let* ((relations (getf prepared :relations))
         (qualifications (getf prepared :qualification-identity))
         (where (if qualifications (car qualifications) (getf prepared :where)))
         (having (cdr qualifications))
         (outer-scopes *view-definition-outer-scopes*)
         (depth (length outer-scopes))
         (windows (getf prepared :windows))
         (window-keys (getf prepared :window-keys))
         (declarations (getf prepared :named-windows))
         (window-start (getf prepared :window-input-width))
         (input-width (- window-start (length window-keys)))
         (set-start (+ window-start (length windows))))
    (labels ((render-row (index &optional attribute)
               (if attribute
                   (format nil "r~d_~d.~a" depth (1+ index) attribute)
                   (view-definition-whole-row-sql index relations depth)))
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
                       (nth (- slot window-start 1) windows) #'render (unless output-expression declarations)))
                     ((> slot input-width)
                      (render (nth (- slot input-width 1) window-keys)))
                     ((getf prepared :aggregate-p)
                      (view-definition-grouped-slot-sql slot prepared #'render-input #'render))
                     (t (view-definition-column-sql slot relations depth))))
             (render (expression)
               (catalog-canonical-expression-sql
                expression nil #'render-output-slot #'render-outer
                (lambda (descriptor) (render-view-sublink descriptor #'render)) #'render-row)))
      (when output-expression
        (return-from render-view-select-body (render output-expression)))
      (handler-case
          (with-output-to-string (stream)
            (let ((indices (getf prepared :distinct-on-indices)))
              (cond (indices
                     (format stream "SELECT DISTINCT ON (~{~a~^, ~}) "
                             (loop for index in indices
                                   for key = (car (nth index (getf prepared :order)))
                                   collect (case (first key)
                                             (:sort-output (format nil "~d" (second key)))
                                             (otherwise (distinct-on-view-key-sql key #'render))))))
                    ((getf prepared :distinct) (write-string "SELECT DISTINCT " stream))
                    (t (write-string "SELECT " stream))))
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
                  do (if (getf join :from-item-start)
                         (write-string ", " stream)
                         (format stream " ~a JOIN " (symbol-name kind)))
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
            (write-view-window-declarations
             stream declarations
             (lambda (expression)
               (if (getf prepared :aggregate-p)
                   (render (rewrite-aggregate-columns
                            expression (getf prepared :group-keys) (getf prepared :scope)))
                   (render-input expression))))
            (write-view-definition-order stream prepared #'render)
            (write-view-definition-row-counts stream prepared #'render-input))
        (pg-error () nil)))))

(defun render-view-set-count-expression (expression)
  "Render a set operation's row count, whose local namespace has no columns."
  (labels ((render (form)
             (catalog-canonical-expression-sql
              form nil nil #'render-outer
              (lambda (descriptor) (render-view-sublink descriptor #'render))))
           (render-outer (level form)
             (let ((renderer (nth (1- level) *view-definition-outer-scopes*)))
               (unless renderer
                 (ereport "0A000" "cannot serialize outer reference at level ~d" level))
               (funcall renderer form))))
    (render expression)))

(defun render-view-query-core (prepared output-names &optional union-arm-p)
  (let ((operation (getf prepared :set-operation)))
    (if operation
        (let ((left (render-view-query-body (getf prepared :left) output-names t))
              (right (render-view-query-body (getf prepared :right) output-names t)))
          (when (and left right)
            (with-output-to-string (stream)
              (format stream "(~a) ~a~a (~a)" left (sql-set-operation-name operation)
                      (if (member operation '(:union-all :intersect-all :except-all)) " ALL" "") right)
              (write-view-definition-order stream prepared nil)
              (write-view-definition-row-counts stream prepared #'render-view-set-count-expression))))
        (render-view-select-body prepared output-names union-arm-p))))

(defun render-view-with-clause (definitions)
  "Render analyzed CTE definitions for a SELECT or a stored mutation."
  (let ((bindings
          (loop for definition in definitions
                for query = (sql-cte-prepared definition)
                for names = (mapcar (lambda (target) (getf target :name)) (getf query :targets))
                for sql = (render-view-query-body query names)
                unless sql do (return-from render-view-with-clause nil)
                  collect (format nil "~a AS ~a(~a)"
                                  (catalog-sql-quote-ident (sql-cte-name definition))
                                  (ecase (sql-cte-materialized definition)
                                    ((nil) "") (:always "MATERIALIZED ") (:never "NOT MATERIALIZED "))
                                  sql))))
    (format nil "WITH ~:[~;RECURSIVE ~]~{~a~^, ~} "
            (some (lambda (definition) (getf (sql-cte-prepared definition) :recursive-cte))
                  definitions)
            bindings)))

(defun render-view-query-body (prepared output-names &optional union-arm-p)
  (let ((body (render-view-query-core prepared output-names union-arm-p))
        (definitions (getf prepared :ctes)))
    (if (and body definitions)
        (let ((prefix (render-view-with-clause definitions)))
          (and prefix (concatenate 'string prefix body)))
        body)))
