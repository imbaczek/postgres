;;;; DELETE target scans, page batches and cascading actions.

(in-package #:pg)

(defun delete-cascade-candidates (prepared table relfilenode xid scalar)
  "Delete leaf cascade rows in bounded page batches, rechecking conflicts with SCALAR."
  (let ((block nil)
        (candidates nil)
        (size 0)
        (deleted 0)
        (cid (backend-command-id *backend*))
        (qualification (let ((where (getf prepared :where)))
                         (or (prepared-row-qualification where)
                             (lambda (values) (eval-expr where values))))))
    (flet ((flush ()
             (when candidates
               (check-for-interrupts)
               (setf candidates (nreverse candidates))
               (if (heapam-delete-page-candidates relfilenode block candidates xid cid)
                   (incf deleted size)
                   (dolist (candidate candidates)
                     (funcall scalar candidate #() nil nil)))
               (setf candidates nil size 0))))
      (heapam-scan
       relfilenode (pg-class-columns table) *current-snapshot*
       (lambda (candidate)
         (let ((candidate-block (htup-block candidate)))
           (when (or (= size 64) (not (eql block candidate-block)))
             (flush))
           (setf block candidate-block)
           (incf size)
           (push candidate candidates))
         nil)
       :raw-filter (prepared-single-column-heap-filter table (getf prepared :where))
       :values-filter
       (lambda (values)
         (check-for-interrupts)
         (true-p (funcall qualification values))))
      (flush))
    deleted))

(defun simple-delete-toast-demand (prepared table where)
  "Keep external columns outside a simple DELETE predicate as physical pointers."
  (unless (or (getf prepared :dml-source) (getf prepared :dml-source-plan)
              (getf prepared :ctes) (getf prepared :sublinks)
              (getf prepared :dml-one-time-quals) (getf prepared :returning)
              (not (pg-class-toast table)))
    (let ((slots nil)
          (width (length (pg-class-columns table))))
      (when (or (null where)
                (walk-toast-demand-expression
                 where (lambda (slot)
                         (when (and (integerp slot) (<= 1 slot width))
                           (pushnew slot slots)
                           t))
                 :update))
        (when (< (length slots) width) (cons table slots))))))

(defun delete-page-batch-plan (prepared where columns)
  "Check a DELETE predicate and an optional projection before grouping rows.
Only direct references to the deleted row can use its scan image. Expressions,
whole rows and procedural receivers need the normal per-row evaluation order.
Return the last column to decode and a projector for the private result spool."
  (multiple-value-bind (eligible last) (batch-integer-qualification-p where)
    (when eligible
      (let ((targets (getf prepared :returning)))
        (cond ((null targets) (values t last))
              ((and *dml-returning-spool* (not *dml-returning-receiver*)
                    (not *datum-origin-capture*)
                    (loop for target in targets
                          for expr = (getf target :expr)
                          always (and (eq (first expr) :col)
                                      (<= 1 (second expr) (length columns))
                                      (setf last (max last (1- (second expr)))))))
               (values t last (bind-slot-projection targets))))))))
(defun delete-dml-page-batches (prepared table relfilenode xid scalar last-slot toast-demand project)
  "Publish qualified DELETE candidates by heap page, with scalar rechecks on rejection.
A successful claim certifies the exact snapshot TIDs. Only then project
the old values in scan order, as ExecDelete does after deleting a row."
  ;; A sparse DELETE can dirty one page per row. Recycle spilled pages
  ;; even if no TOAST chunk requires a second write.
  (with-wal-write-scratch
    (let ((cid (backend-command-id *backend*))
          (toast-columns (when toast-demand (pg-class-columns table))))
      (map-dml-page-batches
       prepared table scalar
       (lambda (block candidates)
         (multiple-value-bind (accepted pointers)
             (heapam-delete-page-candidates relfilenode block candidates xid cid :toast-columns toast-columns)
           (when pointers
             (delete-batched-toast-pointers table pointers xid cid))
           (when (and accepted project)
             (dolist (candidate candidates)
               (query-row-spool-append *dml-returning-spool*
                                       (funcall project (htup-values candidate) nil))))
           accepted))
       toast-demand :delete-tids-p (null project) :inline-only-p project :decode-through
       (when (and (< (1+ last-slot) (length (pg-class-columns table)))
                  (not (and project (pg-class-indexes table))))
         last-slot)))))

(defun exec-delete-subqueries (stream ast &optional cascade-p crosscheck)
  (let* ((prepared (dml-execution-preparation ast))
         (cid (backend-command-id *backend*))
         (where (or (getf prepared :dml-row-where) (getf prepared :where))))
    (call-with-changing-targets
     stream prepared
     (lambda (prepared table rel xid target)
       (let* ((columns (pg-class-columns table))
              (slots (getf prepared :partition-slots))
              (count 0)
              (references (referencing-foreign-keys table))
              (toast-demand (unless (or slots references crosscheck)
                              (simple-delete-toast-demand prepared table where)))
              (prepared-changes nil)
              (key-changes nil))
         (labels ((evaluation-tuple (tuple)
                    ;; Heap deletion still needs the original physical TOAST pointers.
                    (if (pg-class-toast table)
                        (let ((copy (copy-htup tuple)))
                          (setf (htup-values copy) (copy-seq (htup-values tuple))
                                (htup-origins copy) (copy-seq (htup-origins tuple))
                                (htup-physical-compressed copy)
                                (copy-seq (htup-physical-compressed tuple)))
                          copy)
                        tuple))
                  (delete-candidate (candidate source environment modified-p)
                    (declare (ignore environment))
                    (check-for-interrupts)
                    (detach-select-index-scans)
                    (unless modified-p
                      (setf prepared-changes nil)
                      (multiple-value-bind (deleted tuple block off status publications)
                          (heapam-delete-tid
                           rel columns (htup-block candidate) (htup-offnum candidate) xid cid
                           ;; Recheck the latest target with the original matched source, like
                           ;; EPQ's nonlocking source rowmarks.
                           (lambda (tuple)
                             (let ((evaluation (evaluation-tuple tuple)))
                               (materialize-select-tuple
                                table evaluation *current-snapshot* :demand toast-demand
                                :retain-external-p (not (null toast-demand)))
                               (with-dml-expression-evaluation
                                 (or (null where)
                                     (true-p (eval-expr
                                              where (concatenate 'vector (partition-parent-row slots (htup-values evaluation)) source)))))))
                           (when (logical-capture-xid-needed-p xid)
                             (lambda () (logical-capture-publications (list table) :delete)))
                           t candidate
                           (when (or references crosscheck)
                             (lambda (tuple)
                               (check-foreign-key-action-snapshot tuple crosscheck)
                               (when references
                                 (setf prepared-changes
                                       (lock-foreign-key-parent-change table references
                                                                       (evaluation-tuple tuple)))))))
                        (declare (ignore block off))
                        (check-heapam-write-status status tuple xid cid)
                        (when deleted
                          (setf key-changes (nreconc prepared-changes key-changes))
                          (delete-tuple-toast-values table tuple xid cid)
                          (when (or (null toast-demand)
                                    (logical-note-xid-mutation-needs-capture-p xid))
                            (materialize-select-tuple table tuple *current-snapshot*)
                            (logical-note-row-change :delete table :old-values (htup-values tuple)
                                                     :publication-selection publications))
                          (emit-dml-returning stream (getf prepared :returning) (htup-values tuple)
                                              :old-values (htup-values tuple) :new-values nil :source-values source
                                              :row-identities (getf prepared :returning-identities) :old-table table
                                              :partition-slots slots)
                          (incf count))
                        deleted))))
           (if (and cascade-p (null crosscheck) (null references) (null (pg-class-toast table))
                    (not (logical-capture-xid-needed-p xid)))
               (let ((batched (delete-cascade-candidates prepared table rel xid #'delete-candidate)))
                 (incf count batched))
               (multiple-value-bind (batchable-p last-slot project)
                   (and (null slots) (null crosscheck) (null references)
                        (or (null (pg-class-toast table))
                            (and (not cascade-p) (or toast-demand (getf prepared :returning))))
                        (null (getf prepared :dml-source-plan))
                        (delete-page-batch-plan prepared where columns))
                 (if (and batchable-p (not (logical-capture-xid-needed-p xid)))
                     (incf count
                           (delete-dml-page-batches prepared table rel xid #'delete-candidate
                                                    last-slot toast-demand project))
                     (stream-joined-dml-candidates prepared table #'delete-candidate toast-demand)))))
         (check-foreign-key-parent-changes table (nreverse key-changes) nil)
         (if target
             (incf (partition-target-deleted target) count)
             (note-maintenance-changes rel 0 0 count))
         count)))))

(defun exec-delete (stream ast)
  (call-with-observed-dml ast (lambda () (exec-delete-subqueries stream ast))))
