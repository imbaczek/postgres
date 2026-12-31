;;;; Project INSERT sources and apply defaults, constraints and conflict actions.

(in-package #:pg)

(defun map-insert-values-rows (prepared insert-row)
  "Evaluate multirow indirect inputs before applying bounds or grouping by attribute."
  (let ((rows (getf prepared :rows)))
    (if (getf prepared :indirect-input-rows)
        (loop for row in rows for inputs in (getf prepared :indirect-input-rows)
              do (check-for-interrupts)
                 (funcall insert-row row
                          (with-dml-expression-evaluation
                            (map 'vector (lambda (cell)
                                           (if (eq (cdr cell) :default)
                                               (coerce-dml-column-default (car cell))
                                               (eval-expr (cdr cell) nil)))
                                 inputs))))
        (dolist (row rows) (funcall insert-row row nil)))))

(defun map-insert-select-rows (source prepared relfilenode insert-row &key (capture-origins-p t))
  "Stream the SELECT projection under its snapshot into the target relation.
Generated inputs and fixed-width projections need no compressed datum origins."
  (let* ((relations (subquery-registered-relations source))
         (expressions (mapcar (lambda (target) (getf target :expr))
                              (getf prepared :source-assignments)))
         (physical (query-plan-physical source))
         (borrow-row-values-p (and (not capture-origins-p) (project-set-projection-node physical)))
         (*datum-origin-capture*
           (and capture-origins-p (simple-datum-origin-plan-p physical relations)))
         (*query-row-origins* nil)
         (*btree-equality-probe-pages* (make-btree-equality-probe-workspace))
         (*wal-insert-spill-buffer* (when relfilenode (make-wal-insert-spill-buffer :relfilenode relfilenode))))
    (map-query-plan-rows source relations
                         (if borrow-row-values-p
                             (lambda (row) (funcall insert-row expressions row))
                             (lambda (row) (funcall insert-row expressions (car row))))
                         :borrow-row-values-p borrow-row-values-p)))

(defun project-insert-row (prepared columns expressions environment collect-conflict-origins)
  "Evaluate the input once using the logical target's assignments and defaults."
  (let ((compressed nil) (datum-origins nil))
    (flet ((eval-assignment (expression column)
             (multiple-value-bind (value compression descriptor datum-origin)
                 (eval-dml-assignment-with-origin expression environment column)
               (declare (ignore descriptor))
               (when compression
                 (unless compressed (setf compressed (make-array (length columns) :initial-element nil)))
                 (setf (aref compressed (1- (pg-column-attnum column))) compression))
               (when (and collect-conflict-origins datum-origin)
                 (unless datum-origins
                   (setf datum-origins (make-array (length columns) :initial-element nil)))
                 (setf (aref datum-origins (1- (pg-column-attnum column))) datum-origin))
               value)))
      (let ((values (make-array (length columns) :initial-element +null+))
            ;; Multi-row VALUES evaluates supplied expressions in source order
            ;; before omitted defaults in physical attribute order.
            (source-values
              (when (and (cdr (getf prepared :rows))
                         (null (getf prepared :indirect-input-rows)))
                (coerce
                 (loop for expression in expressions
                       for attnum in (getf prepared :attnums)
                       collect (if (eq expression :default)
                                   (coerce-dml-column-default
                                    (aref columns (1- attnum)))
                                   (eval-assignment expression (aref columns (1- attnum)))))
                 'vector))))
        (loop for column across columns for attnum from 1
              for source-position = (position attnum (getf prepared :attnums))
              for expression = (when source-position
                                 (nth source-position expressions))
              do (setf (aref values (1- attnum))
                       (cond ((and source-values source-position)
                              (aref source-values source-position))
                             ((or (null source-position) (eq expression :default))
                              (coerce-dml-column-default column))
                             (t (eval-assignment expression column)))))
        (values values compressed datum-origins)))))

(defun insert-inline-row-batches (source prepared table relfilenode xid &optional indexes by-target)
  "Project a SELECT or VALUES input, preserving origins for scalar retry."
  (let* ((columns (pg-class-columns table))
         (direct (and source (complete-insert-target-p (getf prepared :attnums) columns)))
         (readers nil)
         (capture (and source (some (lambda (c) (heap-varlena-type-p (pg-column-type c))) columns)
                       (not (inline-insert-select-plan-p (query-plan-physical source))))))
    (call-with-inline-insert-batches
     table relfilenode xid indexes by-target
     (lambda (emit)
       (flet ((project (expressions environment)
                (check-for-interrupts)
                (multiple-value-bind (values compressed)
                    (if (or (not direct) (and capture (some #'identity *query-row-origins*)))
                        (project-insert-row prepared columns expressions environment nil)
                        (progn
                          (unless readers (setf readers (mapcar #'bind-row-assignment expressions)))
                          (map 'vector (lambda (reader) (funcall reader environment)) readers)))
                  (funcall emit values compressed))))
         (if source
             (map-insert-select-rows source prepared relfilenode #'project :capture-origins-p capture)
             (map-insert-values-rows prepared #'project)))))))

(defun exec-insert-subqueries-body (stream ast)
  (let ((*datum-origin-capture* nil)
        (*query-row-origins* nil)
        (prepared (dml-execution-preparation ast)))
    (call-with-dml-subqueries
     prepared
     (lambda (table rel xid)
       (let* ((cid (backend-command-id *backend*))
              (columns (getf prepared :columns))
              (count 0)
              (updated 0)
              (returning (getf prepared :returning))
              (key-references nil)
              (child-probes (prepare-child-foreign-key-probes table))
              (key-changes nil)
              (collect-conflict-origins (eq :update (getf (getf prepared :conflict) :action)))
              (parent-references (when collect-conflict-origins (referencing-foreign-keys table))))
         (send-dml-returning-description stream returning)
         (labels
             ((insert-row (expressions environment)
                (check-for-interrupts)
                (multiple-value-bind (values compressed origins)
                    (with-dml-expression-evaluation
                      (project-insert-row prepared columns expressions environment collect-conflict-origins))
                  (multiple-value-bind (destination target values compressed)
                      (checked-insert-target table values compressed)
                    (multiple-value-bind (action actual old parent-changes block off old-own-p)
                        (if (getf prepared :conflict)
                            (insert-tuple-on-conflict destination values (getf prepared :conflict) target cid
                                                      :compressed-reuse compressed :datum-origins origins
                                                      :parent-references parent-references)
                            (multiple-value-bind (block off) (insert-dml-row destination values compressed cid)
                              (values :insert values nil nil block off)))
                      (unless (eq action :nothing)
                        (cond ((null target) (when (eq action :update) (incf updated)))
                              ((eq action :update) (incf (partition-target-updated target)))
                              (t (incf (partition-target-inserted target))))
                        (setf key-changes (nreconc parent-changes key-changes))
                        (when child-probes
                          (setf key-references
                                (nconc (lock-foreign-key-child-references
                                        table child-probes actual (list block off cid)
                                        old old-own-p)
                                       key-references)))
                        (incf count)
                        (emit-dml-returning stream returning actual :old-values old :new-values actual
                                                                    :row-identities (getf prepared :returning-identities)
                                                                    :partition-slots (and target (partition-target-slots target))
                                                                    :old-table destination :new-table destination)))))))
           ;; Stream the independent SELECT projection under the original snapshot,
           ;; including when source and target are the same relation.
           (let ((source (getf prepared :insert-source-plan)))
             (if source
                 (multiple-value-bind (batchable-p indexes by-target)
                     (and (null child-probes) (inline-insert-select-p source prepared table xid))
                   (if batchable-p
                       (incf count (insert-inline-row-batches source prepared table rel xid indexes by-target))
                       (map-insert-select-rows source prepared rel #'insert-row)))
                 (let ((*datum-origin-capture* t)
                       ;; Multirow VALUES may fall back to individual uniqueness
                       ;; checks. Reuse private buffers across rows, as for SELECT.
                       (*btree-equality-probe-pages*
                         (when (rest (getf prepared :rows)) (make-btree-equality-probe-workspace))))
                   (multiple-value-bind (batchable-p indexes by-target)
                       (literal-heap-insert-p prepared table xid (null child-probes))
                     (cond
                       (by-target (incf count (insert-inline-row-batches nil prepared table rel xid nil by-target)))
                       (batchable-p
                        (let* ((record-reference
                                 (when child-probes
                                   (lambda (values varlena block offnum cid)
                                     (setf key-references
                                           (nconc (lock-foreign-key-child-references
                                                   table child-probes values (list block offnum cid) nil nil varlena)
                                                  key-references)))))
                               (published (insert-literal-heap-batches
                                           table rel xid columns (getf prepared :rows) #'insert-row
                                           record-reference indexes)))
                          (incf count published)))
                       (t (map-insert-values-rows prepared #'insert-row))))))))
         (check-foreign-key-child-references table key-references)
         (check-foreign-key-parent-changes table (nreverse key-changes) t)
         (if *partition-routing*
             (note-partition-changes *partition-routing*)
             (note-maintenance-changes rel (- count updated) updated 0))
         (finish-dml-command stream returning (format nil "INSERT 0 ~a" count) count))))))

(defun exec-insert-subqueries (stream ast)
  (call-with-maintenance-statement (lambda () (exec-insert-subqueries-body stream ast))))

(defun exec-insert (stream ast)
  (call-with-observed-dml ast (lambda () (exec-insert-subqueries stream ast))))
