;;;; Execute UPDATE with inline page changes, partition moves and scalar fallbacks.

(in-package #:pg)

(defun simple-update-toast-demand (prepared table xid)
  "Return required slots for a narrow UPDATE, or NIL for full fetch."
  (when (or (getf prepared :dml-source) (getf prepared :dml-source-plan)
            (getf prepared :ctes) (getf prepared :sublinks)
            (getf prepared :dml-one-time-quals))
    (return-from simple-update-toast-demand nil))
  (let* ((slots nil)
         (width (length (pg-class-columns table)))
         (sets (getf prepared :sets))
         (slot-limit width)
         (identity (when (logical-capture-xid-needed-p xid)
                     (with-write-lock (logical-table-replica-identity table)))))
    (when (and (logical-capture-xid-needed-p xid) (null identity))
      (return-from simple-update-toast-demand nil))
    (dolist (slot identity)
      (unless (and (integerp slot) (<= 1 slot width))
        (return-from simple-update-toast-demand nil))
      (pushnew slot slots))
    (labels ((demand-column (slot)
               (when (and (integerp slot) (<= 1 slot slot-limit) (plusp width))
                 (pushnew (1+ (mod (1- slot) width)) slots)
                 t))
             (walk (expression)
               (walk-toast-demand-expression expression #'demand-column :update)))
      (let ((where (or (getf prepared :dml-row-where) (getf prepared :where))))
        (unless (and (or (null where) (walk where))
                     (every (lambda (assignment)
                              (and (consp (cdr assignment)) (walk (cdr assignment))))
                            sets))
          (return-from simple-update-toast-demand nil)))
      ;; CHECK expressions use the new row. RETURNING sees current, OLD, and NEW
      ;; row vectors consecutively; each reference demands the same table slot.
      (unless (every (lambda (check) (and (listp check) (walk (getf check :expression))))
                     (pg-class-checks table))
        (return-from simple-update-toast-demand nil))
      (setf slot-limit (* 3 width))
      (unless (every (lambda (target) (and (listp target) (walk (getf target :expr))))
                     (getf prepared :returning))
        (return-from simple-update-toast-demand nil))
      ;; Assigned columns, every index key, and all referenced inputs stay logical.
      (dolist (assignment sets)
        (pushnew (pg-column-attnum (car assignment)) slots))
      ;; A concurrent build can become ready after demand capture.
      ;; Its first writer census prevents a later definition from
      ;; reaching that state until this writer has finished.
      (let ((indexes (with-catalog-read-lock (table-indexes table nil #'pg-index-live-p))))
        (dolist (index indexes)
          (dolist (slot (index-build-input-columns index))
            (unless (and (integerp slot) (<= 1 slot width))
              (return-from simple-update-toast-demand nil))
            (pushnew slot slots))))
      (when (< (length slots) width) (cons table slots)))))

(defun make-inline-update-workspace (columns xid)
  "Pair a statement's heap writer with its bounded successor slots."
  (let* ((width (length columns))
         (layout (make-heap-layout-scratch width)))
    (cons (make-inline-insert-writer columns xid (backend-command-id *backend*) layout)
          (make-array +dml-page-batch-size+ :initial-element nil))))

(defun prepare-inline-update-rows (table candidates sets xid &optional workspace)
  "Form inline successor rows before locking. External or compressed values
require the scalar path to preserve their physical representation.
Each slot owns its values through index preparation and its tuple bytes
until heap publication. Entries expire at the next use of WORKSPACE.
Scalar replay always reads the original candidates."
  (let ((destination nil)
        (write-row (car workspace))
        (buffers (cdr workspace))
        (columns (pg-class-columns table))
        (cid (backend-command-id *backend*))
        (*query-row-origins* nil))
    (handler-case
        (loop for tuple in candidates
              for i from 0
              for old = (htup-values tuple)
              for row = (when buffers
                          (or (svref buffers i)
                              (setf (svref buffers i) (list (make-array (length columns)) nil))))
              for values = (multiple-value-bind (values compressed origins moving-p)
                               (subquery-update-values table sets old old (first row))
                             (declare (ignore compressed origins))
                             ;; Speculate only for pure assignments and constraints.
                             ;; Any row error replays in scalar claim order below.
                             (let ((target (when moving-p
                                             (nth-value 1 (checked-insert-target
                                                           (partition-routing-parent *partition-routing*) values)))))
                               (when (and (plusp i) (not (eq destination target)))
                                 (return nil))
                               (setf destination target))
                             values)
              for bytes = (when (inline-insert-values-p values write-row)
                            (if write-row
                                (funcall write-row values (second row))
                                (form-heap-tuple values columns xid 0 cid 0 0 nil)))
              unless (and bytes (<= (length bytes) +toast-tuple-target+))
                do (return nil)
              collect (if row
                          (progn (setf (second row) bytes) row)
                          (list values bytes)) into rows
              finally (return (values rows destination)))
      (pg-error (condition)
        (unless (batch-replayable-row-error-p condition) (error condition))
        nil))))

(defun update-inline-index-entry (table rel xid node key leaf tid attnum value sets)
  "Replace the sole candidate under the index lease. Use the same
heap claim and savepoint journal as a page batch. If the tuple needs
TOAST, a lock wait or a recheck, leave it untouched for scalar execution."
  (when (heapam-tid-visible-p rel (car tid) (cdr tid) *current-snapshot*)
    (let ((tuple (heapam-get-tuple rel (car tid) (cdr tid) (pg-class-columns table))))
      (when (and tuple (zerop (htup-xmax tuple))
                 (not (logtest +heap-hasexternal+ (htup-infomask tuple)))
                 (not (htup-physical-compressed tuple))
                 (eql value (aref (htup-values tuple) (1- attnum))))
        (let* ((candidates (list tuple))
               (rows (prepare-inline-update-rows table candidates sets xid))
               (next (when rows
                       (first (heapam-update-page-candidates
                               rel candidates (list (second (first rows))) xid
                               (backend-command-id *backend*))))))
          ;; Once the heap is changed an index failure must abort, never retry.
          (when next
            (btree-insert-unlocked node key (car next) (cdr next) leaf)
            1))))))

(defun index-version-retired-before-snapshot-p (rel block offset xid snapshot)
  "Skip only a version deleted by a transaction committed before SNAPSHOT.
Uniqueness alone is insufficient here. An old snapshot may still see a
version whose deletion committed while the statement waited for the lock."
  (multiple-value-bind (xmin xmax) (heapam-get-tuple-xids rel block offset)
    (and xmin (plusp xmax) (/= xmax xid)
         (< xmax (snapshot-xmax snapshot))
         (not (member xmax (snapshot-xip snapshot) :test #'=))
         (xid-committed-p xmax))))

(defun try-inline-unique-update (table rel xid index attnum value sets)
  "Use one index descent for lookup, uniqueness and insertion when the
sole unique key stays unchanged. Resolve extra TIDs only when all but one
were already retired at statement start. Return a count or NIL for replay."
  (unless (and (integerp value)
               (usable-plain-unique-index-p index)
               (not (index-stores-tuple-p index))
               (equal (pg-index-columns index) (list attnum))
               (notany (lambda (set) (= attnum (pg-column-attnum (car set)))) sets)
               (notany #'btree-read-lease-active-p *btree-read-leases*))
    (return-from try-inline-unique-update nil))
  (let* ((type (pg-column-type (aref (pg-class-columns table) (1- attnum))))
         (node (pg-index-relfilenode index))
         (*relation-acquisition-deadlock-check-at* :unarmed))
    (unless (and (member type '(:int2 :int4 :int8))
                 (index-key-value-fits-p value type type))
      (return-from try-inline-unique-update nil))
    (detach-select-index-scans)
    (with-btree-relation-locks ((list node))
      (unless (and (eql node (pg-index-relfilenode index))
                   (insert-indexes-current-p table (list index)))
        (return-from try-inline-unique-update nil))
      (let ((key (encode-index-key (list value) (list type)))
            (tid nil)
            (retained-p nil)
            (seen 0))
        ;; Delay heap probes until there is a second entry. Once a TID
        ;; cannot be skipped, test only its successors. Bound the work
        ;; under the B-tree lease like an ordinary DML batch.
        (labels ((retired-p (block off)
                   (index-version-retired-before-snapshot-p rel block off xid *current-snapshot*))
                 (ambiguous-p (block off)
                   (cond ((> (incf seen) +dml-page-batch-size+) t)
                         ((null tid) (setf tid (cons block off)) nil)
                         ((and (not retained-p) (retired-p (car tid) (cdr tid)))
                          (setf (car tid) block (cdr tid) off) nil)
                         (t (setf retained-p t)
                            (not (retired-p block off))))))
          (multiple-value-bind (fallback-p leaf)
              (call-with-btree-equal-tid-probe-unlocked
               node (lambda (probe) (funcall probe key #'ambiguous-p)))
            (cond (fallback-p nil)
                  ((null tid) 0)
                  (t (update-inline-index-entry table rel xid node key leaf tid attnum value sets)))))))))

(defun inline-update-assignment-p (assignment)
  "Speculate only on pure expressions over inline inputs. Direct copies
and typed constants use the column codec admitted by the caller. Leave
typmod errors and out-of-line results to scalar replay in row order."
  (flet ((concat-input-p (operand)
           (or (eq (first (varchar-text-column-argument operand)) :col)
               (and (eq (first operand) :const) (stringp (second operand))
                    (<= (length (second operand)) +toast-tuple-target+)))))
    (or (batch-integer-update-assignment-p assignment)
        (let* ((expr (cdr assignment))
               (input (and (consp expr) (eq :assignment (first expr)) (second expr)))
               (type (pg-column-type (car assignment))))
          (and (consp input)
               (if (member type '(:text :varchar :bpchar))
                   (or (and (member (first input) '(:col :const))
                            (member (expr-type input) '(:text :varchar :bpchar)))
                       (inline-text-concat-p input #'concat-input-p))
                   (and (member (first input) '(:col :const))
                        (eq type (expr-type input)))))))))

(defun publish-inline-partition-moves (rel block xid candidates rows destination scratch)
  "Move a homogeneous page group. Validate the entire source page first.
Release its lock before taking any destination lock. After the claim only
the insert can fall back, since the deletes and their undo are public."
  (let* ((heap (partition-target-table destination))
         (node (pg-class-relfilenode heap))
         (indexes (capture-insert-indexes heap)))
    (when (and (every #'literal-insert-batch-index-p indexes)
               (heapam-delete-page-candidates rel block candidates xid
                                              (backend-command-id *backend*) :moving-p t))
      (unless (publish-indexed-insert-batch heap node xid indexes rows
                                            :inline-toast-p t :branch-scratch scratch :group-leaves-p t)
        (dolist (row rows)
          (check-for-interrupts)
          (insert-tuple-with-unique heap (first row))))
      (incf (partition-target-inserted destination) (length rows))
      t)))

(defun stream-update-candidates (prepared table rel xid scalar toast-demand row-effects-p &optional target)
  "Batch independent inline versions. Scalar execution owns any waits, row
rechecks, logical capture, referential actions and RETURNING evaluation."
  (let* ((sets (getf prepared :sets))
         (mode (getf prepared :partition-update-mode))
         (moved 0)
         (where (or (getf prepared :dml-row-where) (getf prepared :where)))
         (eligible
           (and (not row-effects-p) (not (getf prepared :partition-slots))
                (not (logical-capture-xid-needed-p xid))
                (not (pg-class-checks table))
                (not (eq mode :scalar))
                (notany (lambda (key) (getf prepared key))
                        '(:returning :dml-source :dml-source-plan :ctes :sublinks
                          :dml-one-time-quals :correlated-set-subplans))
                (batch-integer-qualification-p where)
                (every #'inline-update-assignment-p sets)
                (every (lambda (column)
                         (and (not (pg-column-dropped-p column))
                              (inline-batch-column-p column)))
                       (pg-class-columns table))))
         (indexes (when eligible (capture-insert-indexes table))))
    (multiple-value-bind (attnum value) (equality-column-constant where)
      (when (and (null mode) attnum indexes (null (rest indexes)))
        (let ((count (try-inline-unique-update table rel xid (first indexes) attnum value sets)))
          (when count
            (when target (incf (partition-target-updated target) count))
            (return-from stream-update-candidates count))))
      (if (and eligible (not attnum) (every #'literal-insert-batch-index-p indexes))
          (let ((scratch (when (or indexes mode) (make-buf-spill-read-cache :spill-only-p t)))
                (workspace (make-inline-update-workspace (pg-class-columns table) xid)))
            (flet ((publish (block candidates)
                     (when (rest candidates)
                       (multiple-value-bind (rows destination)
                           (prepare-inline-update-rows table candidates sets xid workspace)
                         (when rows
                           (cond ((null destination)
                                  (publish-indexed-insert-batch table rel xid indexes rows
                                                                :inline-toast-p t :branch-scratch scratch
                                                                :update-candidates candidates))
                                 ((and (eq mode :move)
                                       (publish-inline-partition-moves
                                        rel block xid candidates rows destination scratch))
                                  (incf moved (length rows)))))))))
              (let ((count (map-dml-page-batches prepared table scalar #'publish toast-demand
                                                 :inline-only-p t :page-limit (if mode 1 8))))
                (when target
                  (incf (partition-target-updated target) (- count moved))
                  (incf (partition-target-deleted target) moved))
                count)))
          (progn
            (stream-joined-dml-candidates prepared table scalar toast-demand)
            0)))))

(defun exec-update-subqueries-body (stream ast &optional crosscheck)
  (let* ((*datum-origin-capture* t)
         (*query-row-origins* nil)
         (prepared (dml-execution-preparation ast))
         (cid (backend-command-id *backend*))
         (where (or (getf prepared :dml-row-where) (getf prepared :where))))
    (call-with-changing-targets
     stream prepared
     (lambda (prepared table rel xid target)
       (let* ((columns (pg-class-columns table))
              (slots (getf prepared :partition-slots))
              (sets (getf prepared :sets))
              (count 0)
              (references (referencing-foreign-keys table))
              (child-probes (prepare-child-foreign-key-probes table))
              (toast-demand (unless (or references child-probes *partition-routing*)
                              (simple-update-toast-demand prepared table xid)))
              (prepared-changes nil)
              (key-changes nil)
              (key-references nil))
         (flet ((update-candidate (candidate source environment modified-p)
                  (check-for-interrupts)
                  ;; Project every qualifying match before suppressing duplicate mutations,
                  ;; as C evaluates the plan output before TM_SelfModified handling.
                  (multiple-value-bind (new compressed descriptors moving-p)
                      (with-dml-expression-evaluation
                        (let ((*query-row-origins* (dml-target-row-origins candidate environment slots)))
                          (subquery-update-values table sets (htup-values candidate) environment)))
                    (unless modified-p
                      (setf prepared-changes nil)
                      (multiple-value-bind (deleted tuple old-block old-offnum status)
                          (heapam-delete-tid
                           rel columns (htup-block candidate) (htup-offnum candidate) xid cid
                           (lambda (tuple)
                             (materialize-select-tuple table tuple *current-snapshot*
                                                       :demand toast-demand :retain-external-p (not (null toast-demand)))
                             (with-dml-expression-evaluation
                               ;; EPQ replaces only the target version; the matched source values
                               ;; remain those captured by the original candidate.
                               (let* ((row (partition-parent-row slots (htup-values tuple)))
                                      (environment (concatenate 'vector row source))
                                      (*query-row-origins* (dml-target-row-origins tuple environment slots)))
                                 (when (or (null where) (true-p (eval-expr where environment)))
                                   (multiple-value-setq (new compressed descriptors moving-p)
                                     (subquery-update-values table sets (htup-values tuple) environment))
                                   t))))
                           nil t candidate
                           (when (or references crosscheck)
                             (lambda (tuple)
                               (check-foreign-key-action-snapshot tuple crosscheck)
                               (setf prepared-changes
                                     (when references
                                       (lock-foreign-key-parent-change table references tuple new)))))
                           nil nil (when target (lambda () moving-p)))
                        (check-heapam-write-status status tuple xid cid)
                        (when deleted
                          (setf key-changes (nreconc prepared-changes key-changes))
                          (multiple-value-bind (block off moved-to)
                              (if moving-p
                                  (move-claimed-dml-tuple table tuple xid cid new slots)
                                  (replace-claimed-dml-tuple table tuple old-block old-offnum xid new sets
                                                             compressed descriptors *current-snapshot*
                                                             :toast-demand toast-demand :command-id cid))
                            (when child-probes
                              (setf key-references
                                    (nconc (lock-foreign-key-child-references
                                            table child-probes new (list block off cid)
                                            (htup-values tuple) (eql (htup-xmin tuple) xid))
                                           key-references)))
                            (emit-dml-returning stream (getf prepared :returning) new
                                                :old-values (htup-values tuple) :new-values new :source-values source
                                                :row-identities (getf prepared :returning-identities) :old-table table
                                                :new-table (or moved-to table) :partition-slots slots))
                          (when target
                            (if moving-p
                                (incf (partition-target-deleted target))
                                (incf (partition-target-updated target))))
                          (incf count))
                        deleted)))))
           (let ((batched (stream-update-candidates prepared table rel xid #'update-candidate toast-demand
                                                    (or references child-probes crosscheck) target)))
             (incf count batched)))
         (check-foreign-key-child-references table key-references)
         (check-foreign-key-parent-changes table (nreverse key-changes) t)
         (unless target (note-maintenance-changes rel 0 count 0))
         count)))))

(defun exec-update-subqueries (stream ast &optional crosscheck)
  ;; A move can probe many destination leaves. Reuse the INSERT workspace
  ;; across the statement. Equality callbacks isolate any nested probes.
  (let ((*btree-equality-probe-pages* (make-btree-equality-probe-workspace)))
    (call-with-maintenance-statement (lambda () (exec-update-subqueries-body stream ast crosscheck)))))

(defun exec-update (stream ast)
  (call-with-observed-dml ast (lambda () (exec-update-subqueries stream ast))))
