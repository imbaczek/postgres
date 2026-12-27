;;;; exec_on_conflict.lisp -- unique-index arbitration and conflict updates.
(in-package #:pg)

(defun parse-on-conflict (p)
  (when (match-kw p "on")
    (expect-kw p "conflict")
    (let ((columns nil) (constraint nil) (predicate nil))
      (cond ((match-kw p "on")
             (expect-kw p "constraint")
             (setf constraint (pident p)))
            ((punct-p p #\()
             (setf columns (with-parens (p) (parse-expr-list p)))
             (when (match-kw p "where") (setf predicate (parse-expr p)))))
      (expect-kw p "do")
      (cond ((match-kw p "nothing")
             (list :action :nothing :columns columns :constraint constraint :predicate predicate))
            ((match-kw p "update")
             (unless (or columns constraint)
               (ereport "42601" "ON CONFLICT DO UPDATE requires inference specification or constraint name"))
             (expect-kw p "set")
             (let ((sets (parse-dml-set-clauses p)))
               (list :action :update :columns columns :constraint constraint :predicate predicate
                     :sets sets :where (when (match-kw p "where") (parse-expr p)))))
            (t (syntax-error p "expected NOTHING or UPDATE"))))))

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

(defun on-conflict-index-matches-columns-p (index columns)
  ;; Both sides represent attribute sets, even when the index repeats a column.
  (let ((attributes (pg-index-columns index)))
    (and (not (index-has-expressions-p index))
         (subsetp columns attributes :test #'=)
         (subsetp attributes columns :test #'=))))

(defun on-conflict-arbiter-oids (indexes constraint inference-p columns &optional admitted)
  "Find the ready unique indexes that arbitrate a conflict.
New inference requires a valid match because a ready index may be incomplete.
ADMITTED contains arbiters already inferred after this writer registered."
  (cond
    (constraint
     (let ((index (find constraint indexes :key #'pg-index-name :test #'string=)))
       (unless (and index (pg-index-unique-p index) (pg-index-valid-p index)
                    (pg-index-constraint-p index))
         (ereport "42704" "constraint \"~a\" does not exist" constraint))
       (list (pg-index-oid index))))
    (inference-p
     (let ((valid nil))
       (let ((arbiters (loop for index in indexes
                             when (and (pg-index-unique-p index)
                                       (on-conflict-index-matches-columns-p index columns))
                               collect (pg-index-oid index)
                               and do (when (pg-index-valid-p index) (setf valid t)))))
         (unless (or valid (some (lambda (oid) (member oid admitted :test #'eql)) arbiters))
           (ereport "42P10" "there is no unique or exclusion constraint matching the ON CONFLICT specification"))
         arbiters)))
    (t (loop for index in indexes
             when (pg-index-unique-p index) collect (pg-index-oid index)))))

(defun prepare-on-conflict (table raw alias &optional (scope-table table))
  (when raw
    (let* ((target-scope (make-base-select-scope (pg-class-name scope-table) alias scope-table))
           (indexes (ready-unique-indexes table))
           (constraint (getf raw :constraint))
           (inference (getf raw :columns))
           (columns nil)
           (arbiters nil)
           (targets nil)
           (sets nil)
           (where-target nil)
           (arbiter-predicate nil)
           (expression-scope nil))
      (when inference
        (let ((simple-p t))
          (dolist (raw-expression inference)
            (let ((expression (analyze-expr raw-expression target-scope)))
              (if (eq (first expression) :col)
                  (pushnew (second expression) columns :test #'=)
                  (setf simple-p nil))))
          (unless simple-p
            (setf columns nil))))
      (setf arbiters (on-conflict-arbiter-oids indexes constraint inference columns))
      (when (getf raw :predicate)
        (let ((*select-sublinks-allowed-p* nil))
          (setf arbiter-predicate
                (coerce-boolean-expression
                 (analyze-expr (getf raw :predicate) target-scope) "ON CONFLICT"))))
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
      (list :action (getf raw :action) :arbiters arbiters :arbiters-admitted-p nil
            :source-presence (if expression-scope
                                 (map 'vector #'select-relation-identity
                                      (select-scope-relations expression-scope))
                                 #())
            :arbiter-predicate arbiter-predicate
            :constraint constraint :inference-p (not (null inference)) :inference-columns columns
            :sets (sort sets #'< :key (lambda (item) (pg-column-attnum (car item)))) :where-target where-target :targets (nreverse targets)))))

(defun refresh-on-conflict-arbiters (table conflict)
  "Resolve arbiters after writer admission, preserving a bound portal's choices."
  (when conflict
    (setf (getf conflict :arbiters)
          (on-conflict-arbiter-oids (ready-unique-indexes table)
                                    (getf conflict :constraint)
                                    (getf conflict :inference-p)
                                    (getf conflict :inference-columns)
                                    (when (getf conflict :arbiters-admitted-p)
                                      (getf conflict :arbiters)))
          (getf conflict :arbiters-admitted-p) t)))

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

(defun insertion-arbiter-oids (indexes conflict target)
  "Map explicit parent arbiters to their physical descendants. A leaf
can have extra unique indexes. Only targetless DO NOTHING treats every
one of them as an arbiter."
  (let ((constraint (getf conflict :constraint))
        (inference (getf conflict :inference-p))
        (admitted (when (getf conflict :arbiters-admitted-p) (getf conflict :arbiters))))
    (if (and target (or constraint inference))
        (let ((result (loop for index in indexes
                            when (member (pg-index-parent-index-oid index) admitted)
                              collect (pg-index-oid index))))
          (unless (and result (= (length result) (length admitted)))
            (ereport "40001" "partition conflict arbiters changed during INSERT"))
          result)
        (on-conflict-arbiter-oids indexes constraint inference (getf conflict :inference-columns) admitted))))

(defun insert-tuple-on-conflict (table values conflict target cid &key compressed-reuse datum-origins parent-references)
  (let ((*datum-origin-capture* t) (*query-row-origins* nil)
                                   (*partition-target-toast* (when target (partition-target-toast target))))
    (loop
      (multiple-value-bind (block off publications action tuple)
          (insert-tuple-with-unique
           table values :publication-kind :insert :compressed-reuse compressed-reuse :command-id cid
           :before-check
           (when conflict
             (let ((resolved :unresolved) (arbiters nil))
               (lambda (indexes expression-keys)
                 (unless (eq resolved indexes)
                   (setf resolved indexes
                         arbiters
                         (insertion-arbiter-oids indexes conflict target)))
                 (claim-on-conflict-candidate table values conflict indexes arbiters expression-keys cid)))))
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
               (accepted (call-with-dml-expression-evaluation
                          (lambda () (or (null where) (true-p (eval-expr where environment)))))))
          (unless accepted (return (values :nothing nil nil)))
          (multiple-value-bind (new computed-compressed descriptors)
              (call-with-dml-expression-evaluation
               (lambda () (on-conflict-update-values table conflict old environment)))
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
