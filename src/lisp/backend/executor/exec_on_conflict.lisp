;;;; exec_on_conflict.lisp -- unique-index arbitration and conflict updates.
(in-package #:pg)

(defun on-conflict-expression-scope (table alias)
  ;; DO UPDATE retains these exact target and excluded identities for execution;
  ;; an inference scope must not supply identities for this expression scope.
  (let* ((target (make-base-select-scope (pg-class-name table) alias table))
         (width (length (pg-class-columns table)))
         ;; EXCLUDED has the proposed columns but no system attributes.
         (proposed (make-pg-class :oid (pg-class-oid table) :name "excluded"
                                  :columns (pg-class-columns table)))
         (excluded (make-select-relation :name "excluded" :alias "excluded"
                                         :table proposed :whole-row-table table
                                         :identity (make-select-source-identity)
                                         :offset width :width width)))
    (make-select-scope :system-column-relations (select-scope-relations target)
                       :relations (append (select-scope-relations target) (list excluded))
                       :columns (append (select-scope-columns target) (select-relation-columns excluded))
                       :width (* 2 width))))

(defun analyze-inference-element (element scope)
  (destructuring-bind (raw collation class) element
    (let ((expression (analyze-expr raw scope))
          (oid (resolve-index-option #'resolve-sql-collation collation))
          (name (resolve-index-option #'resolve-btree-operator-class class)))
      ;; infer_collation_opclass_match compares family AND input type.
      ;; These aliases share both with a default class. int4/int8 do not.
      (list expression oid (cond ((equal name "varchar_ops") "text_ops")
                                 ((equal name "cidr_ops") "inet_ops")
                                 (t name))))))

(defun inference-proof-expression (expression)
  "Compare resolved collation OIDs and bound constants, ignoring redundant
COLLATE spelling. Preserve the analyzed tree for deparsing and fingerprinting."
  (labels ((needs-copy-p (node walk)
             (declare (ignore walk))
             (or (bound-scan-parameter-p node) (member :collate-clause-p node)))
           (normalize (node)
             (cond ((atom node) node)
                   ((bound-scan-parameter-p node)
                    (list* :const (query-parameter-slot (second node) *query-parameter-values*) (cddr node)))
                   (t
                    (let* ((copy (map-local-expression-operands #'normalize node))
                           (annotation (member :collation-oid copy)))
                      (when (and annotation (getf annotation :explicit-collation-p))
                        ;; Rebuild the ordinary implicit annotation, including
                        ;; its absence for the type default.
                        (let ((oid (second annotation)))
                          (setf copy (ldiff copy annotation))
                          (remf annotation :collation-oid)
                          (remf annotation :explicit-collation-p)
                          (remf annotation :collate-clause-p)
                          (nconc (annotate-expression-collation copy oid nil) annotation)))
                      copy)))))
    (if (and (consp expression) (not (eq (first expression) :col))
             (some-local-plan-expression #'needs-copy-p expression))
        (normalize expression)
        expression)))

(defun inference-boolean-test (term invert)
  "Reduce Boolean equality as in simplify_boolean_equality. IS TRUE and
IS NOT FALSE are distinct tests. Only invert scalar null tests, since a
row with some NULL fields can fail both row tests."
  (when (eq (first term) :binop)
    (let ((column (third term)) (literal (fourth term)) (op (second term)))
      (when (eq (first literal) :col) (rotatef column literal))
      (when (and (eq (first column) :col) (eq (expr-type column) :bool)
                 (member (first literal) '(:bool :const)) (eq (expr-type literal) :bool)
                 (typep (second literal) 'boolean) (member op '("=" "<>") :test #'string=))
        (unless (eq (second literal) (string= op "=")) (setf invert (not invert)))
        (setf term column))))
  (cond ((not invert) term)
        ((and (eq (first term) :is-null) (eq (first (second term)) :col)
              (not (eq (expr-type (second term)) :record)))
         (list* :is-null (second term) (not (third term)) (cdddr term)))
        (t
         (let ((negator (when (eq (first term) :binop)
                          (sql-catalog-binary-negator
                           (second term) (expr-type (third term)) (expr-type (fourth term))))))
           (if negator (list* :binop negator (cddr term))
               (list :not term :type :bool :typmod -1))))))

(defun fold-inference-operators (term)
  "Fold constant arithmetic even within a comparison with a column.
Only descend into strict operators. CASE and COALESCE decide which of
their arguments are evaluated. Never run a stored function in a proof."
  (if (and (consp term) (member (first term) '(:binop :unary :cast)))
      (let ((changed nil))
        (flet ((fold (operand)
                 (let ((result (fold-inference-operators operand)))
                   (unless (eq result operand) (setf changed t))
                   result)))
          (let ((copy (map-local-expression-operands #'fold term)))
            (fold-window-key-constant (if changed copy term) t))))
      term))

(defun inference-predicate-atom (term invert)
  "Fold immutable Boolean literals only. An explicit NULL may still prove
a scalar IS NOT NULL, but FALSE and NULL are distinct predicates."
  (flet ((session-dependent-p (node walk)
           (declare (ignore walk))
           (not (immutable-index-operator-p node))))
    (if (and (eq (expr-type term) :bool)
             (immutable-literal-expression-p term)
             (not (some-local-plan-expression #'session-dependent-p term)))
        (let ((value (eval-expr term #())))
          (list :bool (if (and invert (not (eq value +null+))) (not value) value)
                :type :bool :typmod -1))
        (inference-boolean-test term invert))))

(defun inference-predicate (expression)
  "Simplify the whole inference WHERE before splitting it into conjuncts.
clauses.c short-circuits constant TRUE and FALSE in input order. NULL
does not stop folding. Only then can prepqual.c drop a NULL disjunct
or reduce a conjunction containing NULL to FALSE."
  (let ((prune-nulls nil))
    (labels ((combine (op left right term pruning-p)
               (let ((and-p (eq op :and)))
                 (cond ((and (eq (first left) :bool) (eq (first right) :bool))
                        (list :bool (if and-p (sql-3val-and (second left) (second right))
                                        (sql-3val-or (second left) (second right)))
                              :type :bool :typmod -1))
                       ((eq (first right) :bool) (combine op right left term pruning-p))
                       ((and (eq (first left) :bool)
                             (or pruning-p (not (eq (second left) +null+))))
                        (if (eq and-p (true-p (second left))) right
                            (list :bool (not and-p) :type :bool :typmod -1)))
                       (t
                        (when (eq (first left) :bool) (setf prune-nulls t))
                        (if (and (eq (first term) op) (eq (second term) left) (eq (third term) right))
                            term
                            (list* op left right (cdddr term)))))))
             (walk (term invert pruning-p)
               (case (first term)
                 ((:and :or)
                  (let* ((op (if invert (if (eq (first term) :and) :or :and) (first term)))
                         (left (walk (second term) invert pruning-p)))
                    (if (and (eq (first left) :bool) (eq (second left) (eq op :or)))
                        left
                        (combine op left (walk (third term) invert pruning-p) term pruning-p))))
                 (:not (if pruning-p term (walk (second term) (not invert) nil)))
                 (otherwise
                  (if pruning-p term (inference-predicate-atom (fold-inference-operators term) invert))))))
      (when expression
        (let ((predicate (walk (inference-proof-expression expression) nil nil)))
          (when prune-nulls (setf predicate (walk predicate nil t)))
          (unless (and (eq (first predicate) :bool) (true-p (second predicate))) predicate))))))

(defun inference-key-expression (key)
  "Fold constant operands on both sides of expression index inference.
Integer keys in a mixed index are attribute numbers."
  (if (integerp key) key
      (fold-inference-operators (inference-proof-expression key))))

(defun inference-proof-elements (inference)
  (if (every (lambda (item) (eq (caar item) :col)) inference)
      inference
      (loop for element in inference
            collect (cons (inference-key-expression (first element)) (rest element)))))

(defun inference-element-matches-key-p (table element key override)
  "All restrictions of one inference element must hold for the same key."
  (destructuring-bind (expression collation class) element
    (and (index-key-matches-expression-p key expression)
         ;; A COLLATE inside the expression is part of the expression itself.
         ;; Analysis records it directly on :COL, which otherwise compares by number.
         (or (not (integerp key)) (= (expr-collation expression) (index-key-collation-oid table key)))
         (or (null collation) (= collation (or override (index-key-collation-oid table key))))
         (or (null class) (equal class (second (sql-btree-operator-class (index-key-type table key))))))))

(defun on-conflict-index-matches-p (table index inference conjuncts)
  "Compare key sets in both directions. Repetition and INCLUDE columns do not
count. The inference WHERE proves the stored predicate, never filters a row."
  (let ((keys (if (pg-index-expression-keys index)
                  (mapcar #'inference-key-expression (index-key-specifications index))
                  (pg-index-columns index))))
    (and (loop for element in inference
               always (loop for key in keys
                            for overrides = (pg-index-key-collations index) then (rest overrides)
                              thereis (inference-element-matches-key-p table element key (first overrides))))
         ;; Repeated keys can have different collations. Every requested
         ;; restriction needs a match, but need not apply to every occurrence.
         (loop for key in keys
               always (loop for (expression) in inference
                              thereis (index-key-matches-expression-p key expression)))
         (index-predicate-implied-p (inference-predicate (pg-index-predicate index)) conjuncts))))

(defun on-conflict-arbiter-oids (table indexes conflict &optional admitted)
  "Choose unique arbiters from the ready indexes. A new inference needs
at least one valid match. Include ready replacements too, since they already
enforce uniqueness. An admitted writer can retain a matching arbiter while
a concurrent rebuild changes which index is valid."
  (let ((constraint (getf conflict :constraint))
        (inference (getf conflict :inference)))
    (cond
      (constraint
       (let ((index (find constraint indexes :key #'pg-index-name :test #'string=)))
         (unless (and index (pg-index-unique-p index) (pg-index-valid-p index)
                      (pg-index-constraint-p index))
           (when (table-constraint-name-used-p table constraint)
             (ereport "42809" "constraint in ON CONFLICT clause has no associated index"))
           (ereport "42704" "constraint \"~a\" does not exist" constraint))
         (list (pg-index-oid index))))
      (inference
       (let* ((valid nil)
              (conjuncts (where-conjuncts (inference-predicate (getf conflict :arbiter-predicate))))
              (elements (inference-proof-elements inference))
              (arbiters (loop for index in indexes
                              when (and (pg-index-unique-p index)
                                        (or (pg-index-valid-p index) (not (pg-index-partitioned-p index)))
                                        (on-conflict-index-matches-p table index elements conjuncts))
                                collect (pg-index-oid index)
                                and do (when (pg-index-valid-p index) (setf valid t)))))
         (unless (or valid (intersection arbiters admitted))
           (ereport "42P10" "there is no unique or exclusion constraint matching the ON CONFLICT specification"))
         arbiters))
      (t (loop for index in indexes when (pg-index-unique-p index) collect (pg-index-oid index))))))

(defun prepare-on-conflict (table raw alias &optional (scope-table table) defer-inference-p)
  (when raw
    (let ((conflict (list :action (getf raw :action) :arbiters nil :admitted-indexes nil
                          :constraint (getf raw :constraint) :inference nil :arbiter-predicate nil))
          (targets nil) (sets nil) (where-target nil) (expression-scope nil))
      (when (getf raw :inference)
        (let ((scope (make-base-select-scope (pg-class-name scope-table) alias scope-table))
              (*select-sublinks-allowed-p* nil)
              (*select-set-functions-allowed-p* nil)
              (*select-aggregate-analysis* nil)
              (*aggregate-disallowed-context* "index expressions"))
          (setf (getf conflict :inference)
                (loop for element in (getf raw :inference)
                      collect (analyze-inference-element element scope)))
          (when (getf raw :predicate)
            (let ((*aggregate-disallowed-context* "index predicates"))
              (setf (getf conflict :arbiter-predicate) (analyze-expr (getf raw :predicate) scope))))))
      ;; Parse and Describe validate names and types. Bind has the parameter
      ;; values needed to choose indexes, as in C's infer_arbiter_indexes.
      (if defer-inference-p
          (let ((name (getf conflict :constraint)))
            (when (and name (not (table-constraint-name-used-p table name)))
              (ereport "42704" "constraint \"~a\" does not exist" name)))
          (setf (getf conflict :arbiters)
                (on-conflict-arbiter-oids table (ready-unique-indexes table) conflict)))
      (when (eq (getf raw :action) :update)
        (let ((scope (on-conflict-expression-scope scope-table alias)))
          (setf expression-scope scope)
          (loop for (column . expression) in
                                          (analyze-dml-update-assignments (getf raw :sets) table scope
                                                                          (or alias (pg-class-name table)) scope-table)
                for target = (list :expr expression)
                do (push target targets)
                   (push (cons column target) sets))
          (when (getf raw :where)
            (setf where-target (list :expr (analyze-boolean-operand
                                            (getf raw :where) scope "ON CONFLICT DO UPDATE WHERE")))
            (push where-target targets))))
      (nconc conflict
             (list :source-presence (if expression-scope
                                        (map 'vector #'select-relation-identity
                                             (select-scope-relations expression-scope))
                                        #())
                   :sets (sort sets #'< :key (lambda (item) (pg-column-attnum (car item))))
                   :where-target where-target :targets (nreverse targets))))))

(defun refresh-on-conflict-arbiters (table conflict)
  "Resolve arbiters after writer admission, preserving a bound portal's choices."
  (when conflict
    (let ((indexes (ready-unique-indexes table)))
      (setf (getf conflict :arbiters)
            (on-conflict-arbiter-oids table indexes conflict
                                      (when (getf conflict :admitted-indexes)
                                        (getf conflict :arbiters)))
            (getf conflict :admitted-indexes) indexes))))

(defun find-on-conflict-tuple (table values indexes arbiters expression-keys)
  (let ((wait nil) (found nil) (xid (backend-xid *backend*)))
    (dolist (index indexes)
      (when (member (pg-index-oid index) arbiters :test #'=)
        (let ((key (index-row-key-values index values expression-keys)))
          (when (and key (index-key-requires-uniqueness-check-p index key))
            (dolist (tid (btree-search-unlocked (pg-index-relfilenode index)
                                                (encode-index-key key (index-types index table))))
              (let ((tuple (heapam-get-tuple (pg-class-relfilenode table) (car tid) (cdr tid)
                                             (pg-class-columns table))))
                (when tuple
                  (let ((status (unique-conflict-status tuple xid)))
                    (cond ((eq status :violation) (unless found (setf found tuple)))
                          ((consp status) (setf wait (cdr status))))))))))))
    (cond (found (values :conflict found))
          (wait (values :wait wait))
          (t (values nil nil)))))

(defun check-on-conflict-visible (tuple)
  (when (and (eq (backend-isolation-level *backend*) :repeatable-read)
             (/= (htup-xmin tuple) (backend-xid *backend*))
             (not (htup-visible-p tuple *current-snapshot*)))
    (ereport "40001" "could not serialize access due to concurrent update")))

(defun on-conflict-update-values (table conflict old environment)
  (subquery-update-values
   table
   (mapcar (lambda (assignment)
             (cons (car assignment) (getf (cdr assignment) :expr)))
           (getf conflict :sets))
   old environment nil t))

(defun claim-on-conflict-candidate (table values conflict indexes arbiters expression-keys cid)
  "Arbiter leases exclude rival insertions. A heap DELETE or rollback can
change the selected row before a DO UPDATE claim. Reread it under the same
content lock used by xmax writers and restart arbitration if it disappeared.
The claim lasts until transaction end, even when WHERE rejects the row."
  (let ((rel (pg-class-relfilenode table))
        (xid (backend-xid *backend*)))
    (loop
      (multiple-value-bind (status candidate)
          (find-on-conflict-tuple table values indexes arbiters expression-keys)
        (unless (eq status :conflict)
          (return (values status candidate)))
        (unless (eq (getf conflict :action) :update)
          (check-on-conflict-visible candidate)
          (return (values status candidate)))
        (let ((block (htup-block candidate))
              (offnum (htup-offnum candidate)))
          (with-heap-page-lock (rel block)
            (let* ((tuple (heapam-get-tuple rel block offnum (pg-class-columns table)))
                   (current (when tuple (unique-conflict-status tuple xid))))
              (cond
                ((consp current) (return (values :wait (cdr current))))
                ((eq current :violation)
                 (check-on-conflict-visible tuple)
                 (when (and (= (htup-xmin tuple) xid)
                            (>= (htup-cid tuple) cid))
                   (ereport "21000" "ON CONFLICT DO UPDATE command cannot affect row a second time"))
                 (let ((owner (claim-on-conflict-row-lock rel block offnum xid)))
                   (return (if owner (values :wait owner) (values :conflict tuple)))))))))))))

(defun insertion-arbiter-oids (table indexes conflict target)
  "Map explicit parent arbiters to physical descendants. Only targetless
DO NOTHING can arbitrate against an unrelated unique index on the leaf."
  (let ((admitted (getf conflict :arbiters))
        (remaining (getf conflict :admitted-indexes)))
    (cond
      ((and target (or (getf conflict :constraint) (getf conflict :inference)))
       (let ((result (loop for index in indexes
                           when (member (pg-index-parent-index-oid index) admitted)
                             collect (pg-index-oid index))))
         (unless (and result (= (length result) (length admitted)))
           (ereport "40001" "partition conflict arbiters changed during INSERT"))
         result))
      ;; Avoid repeating expression and predicate proofs per tuple. A concurrent
      ;; build can publish a ready index after admission, so compare identities.
      ((and (loop for index in indexes
                  always (or (not (pg-index-unique-p index)) (eq index (pop remaining))))
            (null remaining))
       admitted)
      (t (on-conflict-arbiter-oids table indexes conflict admitted)))))

(defun insert-tuple-on-conflict (table values conflict target cid &key compressed-reuse datum-origins parent-references)
  (let ((*datum-origin-capture* t) (*query-row-origins* nil)
                                   (*partition-target-toast* (when target (partition-target-toast target))))
    (loop
      (multiple-value-bind (block off publications action tuple)
          (flet ((resolve (indexes) (insertion-arbiter-oids table indexes conflict target))
                 (claim (indexes expression-keys arbiters)
                   (claim-on-conflict-candidate table values conflict indexes arbiters expression-keys cid)))
            (declare (dynamic-extent #'resolve #'claim))
            (insert-tuple-with-unique
             table values :publication-kind :insert :compressed-reuse compressed-reuse :command-id cid
             :resolve-arbiters #'resolve :before-check #'claim))
        (unless (eq action :conflict)
          (logical-note-row-change :insert table :new-values values :publication-selection publications)
          (return (values :insert values nil nil block off)))
        (when (eq (getf conflict :action) :nothing)
          (return (values :nothing nil nil)))
        ;; The claimed row cannot change while WHERE and SET are evaluated.
        (materialize-select-tuple table tuple *current-snapshot*)
        (let* ((old (htup-values tuple))
               (slots (and target (partition-target-slots target)))
               (conflict (if slots
                             (list* :sets (partition-leaf-assignments slots (getf conflict :sets)) conflict)
                             conflict))
               (logical (partition-parent-row slots old))
               (environment (concatenate 'vector logical (partition-parent-row slots values)))
               (*query-row-presence*
                 (let ((ids (getf conflict :source-presence)))
                   (if target
                       (or (partition-target-conflict-presence target)
                           (setf (partition-target-conflict-presence target)
                                 (vector (svref ids 0) (- (pg-class-oid table)) (svref ids 1))))
                       ids)))
               (*query-row-origins*
                 (concatenate 'vector
                              (or (partition-parent-row slots (htup-origins tuple) nil)
                                  (make-array (length logical) :initial-element nil))
                              (or datum-origins (make-array (length logical) :initial-element nil))))
               (where (getf (getf conflict :where-target) :expr))
               (accepted (with-dml-expression-evaluation
                           (or (null where) (true-p (eval-expr where environment))))))
          (unless accepted (return (values :nothing nil nil)))
          (multiple-value-bind (new computed-compressed descriptors)
              (with-dml-expression-evaluation
                (on-conflict-update-values table conflict old environment))
            (let ((key-changes (when parent-references
                                 (lock-foreign-key-parent-change table parent-references tuple new)))
                  (rel (pg-class-relfilenode table))
                  (xid (backend-xid *backend*))
                  (protected-snapshot *current-snapshot*))
              ;; Refresh the claim snapshot while preserving the statement snapshot for subqueries.
              (let ((*current-snapshot* (if (eq (backend-isolation-level *backend*) :read-committed)
                                            (fresh-delete-snapshot *current-snapshot*) *current-snapshot*)))
                (multiple-value-bind (deleted actual old-block old-offnum write-status)
                    (heapam-delete-tid rel (pg-class-columns table) (htup-block tuple) (htup-offnum tuple)
                                       xid cid)
                  (check-heapam-write-status write-status actual xid cid)
                  (when deleted
                    (multiple-value-bind (next-block next-off)
                        (replace-claimed-dml-tuple table actual old-block old-offnum xid new
                                                   (getf conflict :sets) computed-compressed descriptors protected-snapshot :command-id cid)
                      (return-from insert-tuple-on-conflict
                        (values :update new (htup-values actual) key-changes next-block next-off
                                (eql (htup-xmin actual) xid))))))))))))))
