;;;; exec_view.lisp -- Stored view analysis, SQL rendering, and expansion.

(in-package #:pg)

(defvar *view-source-bindings* nil)

(defun map-view-query-syntax (function node &optional after)
  "Copy query syntax, replacing terminal nodes before copying and annotating calls afterward."
  (let ((mapped (funcall function node)))
    (if (not (eq node mapped))
        mapped
        (let ((copy
                (cond ((sql-derived-relation-p node)
                       (make-sql-derived-relation
                        :query (map-view-query-syntax function (sql-derived-relation-query node) after)))
                      ((consp node)
                       (cons (map-view-query-syntax function (car node) after)
                             (map-view-query-syntax function (cdr node) after)))
                      (t node))))
          (if after (funcall after node copy) copy)))))

(defun view-query-attribute-dependencies (prepared &optional include-types-p)
  "Collect bound attributes, recording original types when requested."
  (let ((references (make-hash-table :test #'equal)))
    (visit-prepared-query-expressions
     (lambda (node depth)
       (declare (ignore depth))
       (let ((var (if (eq (first node) :outer-ref) (third node) node)))
         (when (eq (first var) :col)
           (let ((oid (getf (cddr var) :table-oid))
                 (attnum (getf (cddr var) :attnum)))
             (when (and oid (plusp oid) attnum (plusp attnum))
               (setf (gethash (list oid attnum) references)
                     (when include-types-p (list (expr-type var) (or (expr-typmod var) -1)))))))))
     prepared 0 nil (lambda (query) (not (getf query :stored-view-expansion-p)))
     ;; A named whole row depends on its relation, not on each current field.
     (lambda (node) (eq (first node) :whole-row)) t)
    (sort (loop for reference being the hash-keys of references using (hash-value type)
                collect (append reference type))
          (lambda (left right)
            (or (< (first left) (first right))
                (and (= (first left) (first right))
                     (< (second left) (second right))))))))

(defun analyze-persistent-query (query context prepare collect-attributes)
  "Prepare a query and record the syntax and identities needed to reanalyze it."
  (let* ((*view-source-bindings* (make-hash-table :test #'eq))
         (*view-literal-bindings* (make-hash-table :test #'eq))
         (*view-routine-bindings* (make-hash-table :test #'eq))
         (*view-routine-array-tails* (make-hash-table :test #'eq))
         (*persistent-expression-context* context)
         (routine-oids nil)
         (relation-literals nil)
         (sequence-literals nil)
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
         (prepared (clear-query-analysis-contexts (funcall prepare syntax))))
    (maphash (lambda (syntax binding)
               (declare (ignore syntax))
               (when (named-row-syntax-p binding)
                 (push (pg-class-oid (sql-composite-row-type-by-oid (fourth binding))) relation-literals))
               (when (eq (first binding) :view-bound-constant)
                 (let* ((constant (second binding))
                        (routine-oid (catalog-routine-dependency-oid constant))
                        (value (second constant)))
                   (when routine-oid (pushnew routine-oid routine-oids :test #'eql))
                   (when (integerp value)
                     (case (expr-type constant)
                       (:regtype
                        (let ((oid (getf (cddr constant) :stored-relation-literal-oid)))
                          (when oid (push oid relation-literals))))
                       (:regclass
                        (let ((relation (sql-public-relation-by-oid value (current-database))))
                          (typecase relation
                            ((or pg-class pg-index) (push value relation-literals))
                            (pg-sequence
                             (push (cons (pg-sequence-name relation) value) sequence-literals))))))))))
             *view-literal-bindings*)
    (values prepared
            (map-view-query-syntax
             (lambda (node)
               (or (gethash node *view-source-bindings*)
                   (gethash node *view-literal-bindings*)
                   node))
             syntax
             (lambda (node copy)
               (let ((binding (gethash node *view-routine-bindings*)))
                 (when binding
                   (when (and (consp binding) (integerp (car binding)))
                     (pushnew (car binding) routine-oids :test #'eql))
                   (setf (getf (cdddr copy) :view-routine-binding) binding)
                   (let ((tail (gethash node *view-routine-array-tails*)))
                     (when tail
                       (when (consp tail)
                         (setf (third copy)
                               (pack-raw-view-variadic-tail (third copy) (car tail) (cdr tail))))
                       (setf (getf (cdddr copy) :variadic) t)))))
               copy))
            (sort (remove-duplicates
                   (nconc
                    relation-literals
                    (loop for reference being the hash-values of *view-source-bindings*
                          collect (view-relation-reference-oid reference))
                    (loop for binding being the hash-values of *view-literal-bindings*
                          when (eq (first binding) :view-bound-nonsequence)
                            collect (third binding)))
                   :test #'eql)
                  #'<)
            (funcall collect-attributes prepared)
            (sort (remove-duplicates
                   (nconc sequence-literals
                          (loop for binding being the hash-values of *view-literal-bindings*
                                when (eq (first binding) :view-bound-sequence)
                                  collect (cons (second binding) (third binding))))
                   :test #'equal)
                  #'string< :key #'car)
            (sort routine-oids #'<))))

(defun analyze-view-query (query &key (context :view))
  "Return a bound SELECT and its catalog dependencies while the catalog is locked."
  (analyze-persistent-query query context #'prepare-select-internal
                            (lambda (prepared)
                              (view-query-attribute-dependencies prepared
                                                                 (eq context :sql-routine-body)))))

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

(defun render-view-from-routine (call render-input)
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
      (if (member (first call) '(:func :set-func :single-record))
          (catalog-render-expression-call call #'render)
          (render call)))))

(defun write-view-definition-relation (stream source alias render-input)
  (let ((table (getf source :table))
        (routine (or (getf (getf source :subquery-prepared) :ordinality-call)
                     (find-if (lambda (call)
                                (or (getf (cdddr call) :materialize-routine-set-p)
                                    (getf (cdddr call) :expected-record-fields)))
                              (getf (getf source :subquery-prepared) :set-functions))))
        (depth (length *view-definition-outer-scopes*)))
    (cond ((getf source :cte)
           (format stream "~a" (catalog-sql-quote-ident (getf source :name))))
          ((plusp (pg-class-oid table))
           (when (getf source :only) (write-string "ONLY " stream))
           (format stream "~a.~a"
                   (if (sql-system-relation-p table) "pg_catalog" "public")
                   (catalog-sql-quote-ident (pg-class-name table))))
          (routine
           (let ((sql (render-view-from-routine routine render-input))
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
           (let* ((query (getf source :subquery-prepared))
                  (names (or (view-definition-derived-field-names source)
                             (loop for slot from 1 to (getf source :width)
                                   collect (format nil "c~d" slot))))
                  (*view-definition-outer-scopes*
                    (cons render-input *view-definition-outer-scopes*))
                  (sql (and query (render-view-query-body query names))))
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

(defun rank-view-call-overloads (stored native arguments argument-order)
  "Resolve the inputs the view will print, using the parser's overload ranking."
  (if argument-order
      (let* ((inputs (mapcar (lambda (item) (nth (car item) arguments)) argument-order))
             (raw (loop for input in inputs for (nil . name) in argument-order
                        collect (if name (list :named-arg name input) input)))
             (candidates
               (nconc (loop for routine in stored
                            for layout = (stored-routine-argument-layout routine raw)
                            when layout collect (list routine layout nil))
                      (loop for builtin in native
                            for candidate = (native-named-routine-candidate builtin raw)
                            when candidate collect candidate))))
        (mapcar #'first (rank-named-routine-inputs candidates inputs)))
      (multiple-value-bind (stored native)
          (visible-positional-routine-overloads stored native (length arguments))
        (rank-positional-callable-candidates arguments arguments stored native t))))

(defun view-native-call-resolves-to-p (oid name arguments &optional argument-order)
  "Check whether the emitted operands still find the bound routine without qualification."
  (let* ((arity (length arguments))
         (stored (stored-routine-candidates name nil arity))
         (candidates (visible-native-call-family name (native-aggregate-window-catalog-candidates name)))
         (native (mapcar #'car (positional-native-overload-signatures candidates arity)))
         (ranked (rank-view-call-overloads stored (visible-native-call-candidates native nil)
                                           arguments argument-order))
         (winner (first ranked)))
    (and (null (rest ranked)) (scalar-builtin-p winner)
         (eql oid (native-implementation-oid winner)))))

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
        (unless (view-native-call-resolves-to-p oid name arguments ordering)
          (return-from view-aggregate-window-call-name (concatenate 'string "pg_catalog." identifier)))
        (let ((stored (stored-routine-candidates name nil arity)))
          (when stored
            (let* ((native (if (hypothetical-aggregate-kind-p kind)
                               (mapcar #'car
                                       (positional-native-overload-signatures
                                        (list (find-native-aggregate-window-descriptor name '(:variadic-any))) arity))
                               (aggregate-call-candidates name arity)))
                   (ranked (rank-view-call-overloads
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
                 (simple-routine-expression-p input t t))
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
          (write-string (if (sql-system-relation-p table) "pg_catalog." "public.") stream))))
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

(defun stored-routine-indirect-insert-input (prepared statement column-name render)
  "Restore input slot order after analysis groups partial writes by physical column."
  (let* ((table (getf prepared :table))
         (targets (getf (resolve-bound-routine-dml-targets statement table) :column-targets))
         (groups (group-insert-column-targets table targets))
         (names (make-array (length targets)))
         (inputs (getf prepared :indirect-input-rows))
         (source (getf prepared :insert-source))
         (rows (if source
                   (list (mapcar (lambda (item) (getf item :expr)) (getf prepared :source-assignments)))
                   (getf prepared :rows))))
    (values
     (loop for row in rows
           for first-p = t then nil
           for values = (make-array (length targets))
           do (loop for (attnum . entries) in groups
                    for expression in row
                    for parts = (stored-routine-assignment-parts expression render)
                    do (loop for (slot) in entries
                             for (suffix . value) in parts
                             do (when first-p
                                  (setf (aref names slot)
                                        (concatenate 'string (funcall column-name attnum) suffix)))
                                (setf (aref values slot) value)))
           unless source collect (if inputs
                                     (map 'list #'cdr (pop inputs))
                                     (coerce values 'list)))
     (coerce names 'list))))

(defun write-stored-routine-insert-input (stream prepared statement column-name render)
  "Render an INSERT input from its bound columns and analyzed rows or query."
  (multiple-value-bind (rows names)
      (if (getf statement :column-targets)
          (stored-routine-indirect-insert-input prepared statement column-name render)
          (values (getf prepared :rows) (mapcar column-name (getf prepared :attnums))))
    (when names
      (format stream " (~{~a~^, ~})" names))
    (cond
      ((getf statement :default-values) (write-string " DEFAULT VALUES" stream))
      ((getf prepared :insert-source)
       (let* ((source (getf prepared :insert-source))
              (*catalog-routine-parameter-names* nil)
              (sql (render-view-query-body source
                                           (mapcar (lambda (item) (getf item :name))
                                                   (getf source :targets)))))
         (unless sql (ereport "0A000" "cannot deparse stored INSERT source"))
         (format stream " ~a" sql)))
      (t
       (format stream (if (rest rows) " VALUES ~{(~{~a~^,~})~^, ~}" "~%   VALUES ~{(~{~a~^, ~})~}")
               (mapcar (lambda (row) (mapcar render row)) rows))))))

(defun stored-routine-assignment-parts (expression render)
  "Recover ordered target suffixes and values from nested subscript assignments."
  (if (and (consp expression) (member (first expression) '(:array-assign :array-slice-assign)))
      (loop with assignments = nil
            for node = expression then (second node)
            while (and (consp node) (member (first node) '(:array-assign :array-slice-assign)))
            do (let ((suffix
                       (if (eq (first node) :array-assign)
                           (format nil "~{[~a]~}" (mapcar render (third node)))
                           (format nil "~{[~a:~a]~}"
                                   (loop for (lower upper) in (third node)
                                         append (list (if lower (funcall render lower) "")
                                                      (if upper (funcall render upper) "")))))))
                 (push (cons suffix (fourth node))
                       assignments))
            finally (return assignments))
      (list (cons "" expression))))

(defun stored-routine-assignment-sql (assignments render)
  "Render SET fields, emitting each shared subquery once in its original output order."
  (let ((groups (make-hash-table :test #'eq))
        (parts nil))
    (loop for (column . expression) in assignments
          do (loop for (suffix . value) in (stored-routine-assignment-parts expression render)
                   for name = (concatenate 'string column suffix)
                   for assignment-p = (and (consp value) (eq (first value) :assignment))
                   for position = (and assignment-p (getf (cddr value) :set-position))
                   for input = (if assignment-p (second value) value)
                   for index = (and (consp input) (eq (first input) :subplan)
                                    (getf (cddr input) :output-index))
                   do (if index
                          (let* ((descriptor (second input))
                                 (names (or (gethash descriptor groups)
                                            (let ((names (make-array
                                                          (length (getf (sql-subplan-prepared descriptor) :targets))
                                                          :initial-element nil)))
                                              (setf (gethash descriptor groups) names)
                                              (push (list (and position (- position index)) names input) parts)
                                              names))))
                            (setf (aref names index) name))
                          (push (list position name value) parts))))
    (loop for (nil names value) in
                                (stable-sort (nreverse parts) #'<
                                             :key (lambda (part) (or (first part) most-positive-fixnum)))
          collect (if (stringp names)
                      (format nil "~a = ~a" names (funcall render value))
                      (format nil "(~{~a~^, ~}) = ~a" (coerce names 'list)
                              (funcall render value))))))

(defun write-stored-routine-conflict (stream conflict column-name render)
  "Render conflict arbitration and the update arm from their bound attributes."
  (write-string " ON CONFLICT" stream)
  (cond ((getf conflict :constraint)
         (format stream " ON CONSTRAINT ~a"
                 (catalog-display-identifier (getf conflict :constraint))))
        ((getf conflict :inference-p)
         (unless (getf conflict :inference-columns)
           (ereport "0A000" "cannot deparse a stored INSERT with expression inference keys"))
         (format stream "(~{~a~^, ~})"
                 (mapcar column-name (getf conflict :inference-columns)))
         (when (getf conflict :arbiter-predicate)
           (format stream " WHERE ~a" (funcall render (getf conflict :arbiter-predicate))))))
  (ecase (getf conflict :action)
    (:nothing (write-string " DO NOTHING" stream))
    (:update
     (format stream " DO UPDATE SET ~{~a~^, ~}"
             (stored-routine-assignment-sql
              (loop for (column . target) in (getf conflict :sets)
                    collect (cons (funcall column-name (pg-column-attnum column))
                                  (getf target :expr)))
              render))
     (when (getf conflict :where-target)
       (format stream " WHERE ~a" (funcall render (getf (getf conflict :where-target) :expr)))))))

(defun stored-dml-source-value-name (index attribute)
  (if attribute
      (format nil "~a~d" attribute index)
      (format nil "row~d" index)))

(defun render-stored-routine-dml-source (source used-slots source-values)
  "Project the joined input by physical slot so mutation expressions can address it."
  (let* ((relations (getf source :relations))
         (width (select-scope-width (getf source :scope)))
         (query (copy-list source))
         (*catalog-routine-parameter-names* nil))
    (setf (getf query :targets)
          (loop for slot from 1 to width
                for relation = (find-if (lambda (item)
                                          (< (getf item :offset) slot
                                             (+ (getf item :offset) (getf item :width) 1)))
                                        relations)
                for column = (and relation
                                  (aref (getf relation :columns)
                                        (- slot (getf relation :offset) 1)))
                collect (list :expr (if (and (gethash slot used-slots) column (not (pg-column-dropped-p column)))
                                        (list :col slot)
                                        (list :const +null+ :type :text)))))
    (setf (getf query :targets)
          (nconc (getf query :targets)
                 (loop for (index . attribute) in source-values
                       for expression = (if attribute
                                            (list :tableoid nil :source-index (1- index))
                                            (list :whole-row nil nil :source-index (1- index)))
                       collect (list :expr expression))))
    (or (render-view-query-body query
                                (append (loop for slot from 1 to width collect (format nil "c~d" slot))
                                        (loop for (index . attribute) in source-values
                                              collect (stored-dml-source-value-name index attribute))))
        (ereport "0A000" "cannot deparse stored DML source"))))

(defun write-stored-routine-returning (stream options returning)
  (when returning
    (format stream "~%   RETURNING ")
    (when options
      (format stream "WITH (~{~a~^, ~}) "
              (loop for key in '(:old :new)
                    for keyword in '("OLD" "NEW")
                    for alias = (getf options key)
                    when alias collect (format nil "~a AS ~a" keyword
                                               (catalog-display-identifier alias)))))
    (format stream "~{~a~^, ~}" returning)))

(defun render-stored-merge-arm (arm column-name render)
  (with-output-to-string (stream)
    (format stream "~%   WHEN ~a"
            (ecase (getf arm :match)
              (:matched "MATCHED")
              (:not-matched-by-source "NOT MATCHED BY SOURCE")
              (:not-matched-by-target "NOT MATCHED")))
    (when (getf arm :condition)
      (format stream " AND ~a" (funcall render (getf arm :condition))))
    (write-string " THEN " stream)
    (ecase (getf arm :action)
      (:nothing (write-string "DO NOTHING" stream))
      (:delete (write-string "DELETE" stream))
      (:update
       (format stream "UPDATE SET ~{~a~^, ~}"
               (stored-routine-assignment-sql
                (loop for (column . expression) in (getf arm :sets)
                      collect (cons (funcall column-name (pg-column-attnum column)) expression))
                render)))
      (:insert
       (write-string "INSERT" stream)
       (if (getf arm :default-values)
           (write-string " DEFAULT VALUES" stream)
           (progn
             (when (getf arm :attnums)
               (format stream " (~{~a~^, ~})" (mapcar column-name (getf arm :attnums))))
             (when (getf arm :overriding)
               (format stream " OVERRIDING ~a VALUE" (symbol-name (getf arm :overriding))))
             (format stream " VALUES (~{~a~^, ~})" (mapcar render (getf arm :values)))))))))

(defun write-stored-routine-dml-tail (stream prepared source source-alias used-source-slots source-values
                                      options column-name render returning-item)
  (let* ((kind (getf prepared :dml-type))
         (merge-p (eq kind :merge))
         (where (when (getf prepared :where) (funcall render (getf prepared :where))))
         (merge-on (when merge-p (funcall render (getf prepared :on))))
         (merge-arms (when merge-p
                       (mapcar (lambda (arm) (render-stored-merge-arm arm column-name render))
                               (getf prepared :arms))))
         (returning (mapcar returning-item (getf prepared :returning))))
    (when source
      (format stream "~%   ~a (~a) AS ~a"
              (if (or merge-p (eq kind :delete)) "USING" "FROM")
              (render-stored-routine-dml-source source used-source-slots (reverse (car source-values)))
              source-alias))
    (when where (format stream "~%   WHERE ~a" where))
    (when merge-p
      (format stream "~%   ON ~a" merge-on)
      (dolist (arm merge-arms) (write-string arm stream)))
    (write-stored-routine-returning stream options returning)))

(defun write-stored-routine-dml-target (stream prepared statement table alias qualifier visible)
  "Write the shared statement prefix and preserve the target's name and alias."
  (when (getf prepared :ctes)
    (let* ((*catalog-routine-parameter-names* nil)
           (prefix (render-view-with-clause (getf prepared :ctes))))
      (unless prefix (ereport "0A000" "cannot deparse stored DML CTEs"))
      (write-string prefix stream)))
  (let* ((kind (getf statement :type))
         (merge-p (eq kind :merge))
         (name (pg-class-name table)))
    (write-string (ecase kind
                    (:insert "INSERT INTO ") (:update "UPDATE ") (:delete "DELETE FROM ")
                    (:merge "MERGE INTO "))
                  stream)
    (when (or (getf statement :only) (and merge-p (getf statement :only-p)))
      (write-string "ONLY " stream))
    (unless (and visible (typep visible 'pg-class) (= (pg-class-oid visible) (pg-class-oid table)))
      (write-string "public." stream))
    (write-string (catalog-display-identifier name) stream)
    (when (and merge-p (getf statement :include-descendants-p)) (write-string " *" stream))
    (unless (equal alias name)
      (format stream " AS ~a" qualifier))))

(defun render-stored-sql-routine-dml (routine statement)
  "Render a stored mutation against current names on the bound target relation."
  (let* ((prepared (analyze-dml-subqueries statement :deparse-p t))
         (table (getf prepared :table))
         (columns (pg-class-columns table))
         (width (length columns))
         (source (getf prepared :dml-source))
         (merge-p (eq (getf statement :type) :merge))
         (used-source-slots (when source (make-hash-table :test #'eql)))
         (source-values (when source (list nil)))
         (options (getf statement :returning-options))
         (old (or (getf options :old) "old"))
         (new (or (getf options :new) "new"))
         (source-count (if source (length (select-scope-relations (getf source :scope))) 0))
         (row-identities (getf prepared :returning-identities))
         (row-images (when row-identities
                       (remove nil (list (when (aref row-identities 1) old)
                                         (when (aref row-identities 2) new)))))
         (name (pg-class-name table))
         (alias (or (getf statement :alias) name))
         (qualifier (catalog-display-identifier alias))
         (source-alias (loop for name = "dml_source" then (concatenate 'string name "_")
                             unless (member name (list alias old new (pg-routine-name routine)) :test #'equal)
                               return name))
         (visible (lookup-sql-relation name))
         (*catalog-routine-parameter-qualifier* (pg-routine-name routine))
         (*catalog-routine-parameter-names*
           (unless (member *catalog-routine-parameter-qualifier* (list alias old new "excluded") :test #'equal)
             (pg-routine-argument-names routine))))
    (labels ((column-name (attnum)
               (unless (<= 1 attnum (length columns))
                 (ereport "0A000" "cannot deparse stored DML column reference"))
               (catalog-display-identifier (pg-column-name (aref columns (1- attnum)))))
             (slot-name (slot)
               (column-name (1+ (mod (1- slot) width))))
             (source-offset (scope)
               (ecase scope ((nil) width) (:conflict (* 2 width)) (:returning (* 3 width))))
             (render-column (slot scope)
               (let ((offset (source-offset scope)))
                 (cond
                   ((<= 1 slot offset)
                    (format nil "~a.~a"
                            (cond ((<= slot width) qualifier)
                                  ((eq scope :conflict) "excluded")
                                  ((<= slot (* 2 width)) (catalog-display-identifier old))
                                  (t (catalog-display-identifier new)))
                            (slot-name slot)))
                   ((and source (< offset slot (+ offset (select-scope-width (getf source :scope)) 1)))
                    (let ((source-slot (- slot offset)))
                      (setf (gethash source-slot used-source-slots) t)
                      (format nil "~a.c~d" source-alias source-slot)))
                   ((and merge-p (eq scope :returning)
                         (= slot (1+ (+ offset (select-scope-width (getf source :scope))))))
                    "MERGE_ACTION()")
                   (t (ereport "0A000" "cannot deparse stored DML column reference")))))
             (render (expression &optional scope)
               (if (eq expression :default)
                   "DEFAULT"
                   (catalog-canonical-expression-sql
                    expression table
                    (lambda (slot) (render-column slot scope))
                    nil
                    (lambda (descriptor)
                      (let ((*catalog-routine-parameter-names* nil))
                        (render-view-sublink descriptor
                                             (lambda (outer) (render outer scope)))))
                    (lambda (index &optional attribute)
                      (let ((image (when (and row-images (eq scope :returning)
                                              (integerp index) (> index source-count))
                                     (nth (- index source-count 1) row-images))))
                        (cond (image
                               (let ((name (catalog-display-identifier image)))
                                 (if attribute (format nil "~a.~a" name attribute) name)))
                              ((eql index 0)
                               (if attribute
                                   (format nil "~a.~a" qualifier attribute)
                                   (format nil "(CASE WHEN TRUE THEN ~a.* END)" qualifier)))
                              ((and (eq scope :conflict) (eql index 1))
                               (if attribute
                                   (format nil "excluded.~a" attribute)
                                   "(CASE WHEN TRUE THEN excluded.* END)"))
                              ((and source (integerp index) (<= 1 index (length (getf source :relations))))
                               (pushnew (cons index attribute) (car source-values) :test #'equal)
                               (format nil "~a.~a" source-alias
                                       (stored-dml-source-value-name index attribute)))
                              (t (ereport "0A000" "cannot deparse stored DML row reference")))))
                    :ordinary-view)))
             (returning-item (target)
               (let* ((expression (getf target :expr))
                      (output-name (getf target :name))
                      (sql (render expression :returning)))
                 (if (and output-name (not (equal output-name "?column?"))
                          (not (and (eq (first expression) :col)
                                    (<= (second expression) (* 3 width))
                                    (equal (catalog-display-identifier output-name)
                                           (slot-name (second expression))))))
                     (format nil "~a AS ~a" sql (catalog-display-identifier output-name))
                     sql))))
      (with-output-to-string (stream)
        (write-stored-routine-dml-target stream prepared statement table alias qualifier visible)
        (case (getf statement :type)
          (:insert
           (write-stored-routine-insert-input stream prepared statement #'column-name #'render)
           (when (getf prepared :conflict)
             (write-stored-routine-conflict
              stream (getf prepared :conflict) #'column-name
              (lambda (expression) (render expression :conflict)))))
          (:update
           (format stream " SET ~{~a~^, ~}"
                   (stored-routine-assignment-sql
                    (loop for (column . expression) in (getf prepared :sets)
                          collect (cons (column-name (pg-column-attnum column)) expression))
                    #'render))))
        (write-stored-routine-dml-tail stream prepared source source-alias used-source-slots source-values
                                       options #'column-name #'render #'returning-item)))))

(defun render-stored-sql-routine-body (routine)
  "Render bound SQL statements using currently visible catalog names."
  (let* ((body (pg-routine-sql-body routine))
         (syntax (pg-sql-routine-body-syntax body))
         (*sql-routine-parse-context* routine)
         (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
         (*view-definition-outer-scopes* nil)
         (*view-source-bindings* nil)
         (*view-routine-bindings* nil)
         (*rendering-bound-view-p* t)
         (*persistent-expression-context* :sql-routine-body)
         (*select-cte-environment* nil)
         (*select-outer-scope* nil))
    (labels ((render-scalar (target)
               (let ((*catalog-routine-parameter-names* (pg-routine-argument-names routine)))
                 (catalog-canonical-expression-sql
                  (getf target :expr) nil nil nil nil nil :ordinary-view)))
             (render-statement (statement)
               (when (scalar-routine-dml-executor statement)
                 (return-from render-statement (render-stored-sql-routine-dml routine statement)))
               (let* ((return-p (eq (getf statement :type) :return))
                      (query (if return-p (getf statement :query) statement))
                      (prepared (prepare-select-internal query))
                      (targets (getf prepared :targets)))
                 (cond
                   (return-p
                    (let ((*catalog-routine-parameter-names* (pg-routine-argument-names routine)))
                      (format nil "RETURN ~a"
                              (if (or (getf prepared :aggregate-p) (getf prepared :windows))
                                  (render-view-select-body prepared nil nil (getf (first targets) :expr))
                                  (render-scalar (first targets))))))
                   ((and (null (getf prepared :relations))
                         (not (getf prepared :aggregate-p))
                         (null (getf prepared :windows))
                         (= (length targets) 1)
                         (loop for (key value) on query by #'cddr
                               always (or (null value) (member key '(:type :targets))))
                         (not (getf (first (getf query :targets)) :alias))
                         (not (getf prepared :set-functions)))
                    (let* ((target (first targets))
                           (raw (getf (first (getf query :targets)) :expr))
                           (name (when (eq (first raw) :parameter)
                                   (getf (cddr raw) :routine-argument-name))))
                      (format nil "SELECT ~a~@[ AS ~a~]" (render-scalar target)
                              (when name (catalog-display-identifier name)))))
                   (t (or (render-view-query-body prepared
                                                  (mapcar (lambda (target) (getf target :name)) targets))
                          (ereport "0A000" "cannot deparse stored SQL routine ~a"
                                   (pg-routine-name routine))))))))
      (ecase (first syntax)
        (:return (render-statement (first (second syntax))))
        (:atomic
         (with-output-to-string (stream)
           (write-line "BEGIN ATOMIC" stream)
           (dolist (statement (second syntax))
             (format stream " ~a;~%" (render-statement statement)))
           (write-string "END" stream)))))))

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
           (source (prepare-select-source
                    (make-sql-derived-relation :query (pg-view-definition-query definition))
                    alias offset))
           (columns (pg-class-columns table)))
      (unless (= (getf source :width) (length columns))
        (error "Stored query width differs from the descriptor of view ~a" name))
      (setf (getf source :name) name
            (getf source :table) table
            (getf source :columns) columns
            (getf source :origins)
            (loop for target in (getf source :origins)
                  for column across columns
                  collect (list :expr (getf target :expr)
                                :collation-oid (getf target :collation-oid)
                                :table-oid oid :attnum (pg-column-attnum column))))
      (setf (getf (getf source :subquery-prepared) :stored-view-expansion-p) t)
      source)))
