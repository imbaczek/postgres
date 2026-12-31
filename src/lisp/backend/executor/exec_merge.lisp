;;;; Claim target tuples and execute the chosen MERGE arm.

(in-package #:pg)

(defun merge-insert-row (arm table environment command-id)
  "Evaluate a prepared INSERT arm and return its row values and TID."
  (let* ((columns (pg-class-columns table))
         (values (make-array (length columns) :initial-element +null+))
         (compression nil)
         (attnums (getf arm :attnums))
         (expressions (getf arm :values)))
    (with-dml-expression-evaluation
      (loop for column across columns for slot from 0
            for input = (position (pg-column-attnum column) attnums)
            for expression = (and input (nth input expressions))
            do (setf (aref values slot)
                     (if (or (null input) (eq expression :default))
                         (coerce-dml-column-default column)
                         (multiple-value-bind (value compressed)
                             (eval-dml-assignment-with-origin expression environment column)
                           (when compressed
                             (unless compression
                               (setf compression (make-array (length columns) :initial-element nil)))
                             (setf (aref compression slot) compressed))
                           value)))))
    (check-not-null values columns)
    (check-table-constraints table values)
    (detach-select-index-scans)
    (multiple-value-bind (block off) (insert-dml-row table values compression command-id)
      (values values block off))))

(defun claim-merge-target (prepared table rel xid cid kind candidate source arm environment prepare-change claim-snapshot)
  "Claim a target for UPDATE or DELETE, selecting the arm again on a newer version.
Return the claimed row, its TID, selected arm, publications and any unmatched transition."
  (let ((still-matches-p t))
    (multiple-value-bind (claimed tuple block off status publications)
        (heapam-delete-tid
         rel (getf prepared :columns) (htup-block candidate) (htup-offnum candidate) xid cid
         (lambda (replacement)
           (materialize-select-tuple table replacement *current-snapshot*)
           (setf environment (concatenate 'vector (htup-values replacement) source))
           (let ((*query-row-origins* (and *datum-origin-capture*
                                           (dml-target-row-origins replacement environment))))
             (setf still-matches-p
                   (or (eq kind :not-matched-by-source)
                       (with-dml-expression-evaluation
                         (true-p (eval-expr (getf prepared :on) environment)))))
             (when still-matches-p
               (setf arm (select-merge-when-clause (getf prepared :arms) kind environment))
               (member (getf arm :action) '(:update :delete)))))
         (when (logical-capture-xid-needed-p xid)
           (lambda ()
             (when (eq (getf arm :action) :delete)
               (logical-capture-publications (list table) :delete))))
         t candidate
         (lambda (physical)
           (funcall prepare-change physical arm environment))
         t claim-snapshot)
      (check-heapam-write-status status tuple xid cid)
      (case status
        (:self-modified
         (error 'pg-error :sqlstate "21000" :message "MERGE command cannot affect row a second time"
                          :hint "Ensure that not more than one source row matches any one target row."))
        (:concurrent-delete
         (when (eq kind :matched)
           (values nil nil nil nil nil :not-matched-by-target)))
        (:recheck-failed
         (unless still-matches-p
           (values tuple block off nil nil :no-longer-matched)))
        (otherwise
         (when claimed (values tuple block off arm publications nil)))))))

(defun exec-merge-body (stream ast)
  (let* ((*datum-origin-capture* t)
         (*query-row-origins* nil)
         (prepared (dml-execution-preparation ast))
         (returning (getf prepared :returning))
         (row-identities (getf prepared :returning-identities)))
    (call-with-dml-subqueries
     prepared
     (lambda (table rel xid)
       (let* ((arms (getf prepared :arms))
              (actions (mapcar (lambda (arm) (getf arm :action)) arms))
              (target (first (select-scope-relations (getf prepared :scope))))
              (target-presence (vector (select-relation-identity target)))
              (target-width (length (getf prepared :columns)))
              (source-width (select-scope-width (getf (getf prepared :dml-source) :scope)))
              (references (when (intersection actions '(:update :delete))
                            (referencing-foreign-keys table)))
              (child-probes (when (intersection actions '(:insert :update))
                              (prepare-child-foreign-key-probes table)))
              (key-references nil) (updated-keys nil) (deleted-keys nil)
              (inserts 0) (updates 0) (deletes 0)
              (cid (backend-command-id *backend*)))
         (send-dml-returning-description stream returning)
         (labels ((record-child (values block off &optional old own-p)
                    (when child-probes
                      (setf key-references
                            (nconc (lock-foreign-key-child-references
                                    table child-probes values (list block off cid) old own-p)
                                   key-references))))
                  (insert-action (arm source environment)
                    (multiple-value-bind (new block off) (merge-insert-row arm table environment cid)
                      (record-child new block off)
                      (incf inserts)
                      (emit-dml-returning stream returning new :new-values new :source-values source :action "INSERT" :row-identities row-identities)))
                  (dispatch (kind candidate source environment &optional claim-snapshot)
                    (let ((arm (select-merge-when-clause arms kind environment)))
                      (case (getf arm :action)
                        (:insert (insert-action arm source environment))
                        ((:update :delete)
                         (mutate-target kind candidate source arm environment claim-snapshot)))))
                  (mutate-target (kind candidate source arm environment claim-snapshot)
                    (detach-select-index-scans)
                    (let (new compressed descriptors parent-changes)
                      (multiple-value-bind (tuple block off selected publications transition)
                          (claim-merge-target
                           prepared table rel xid cid kind candidate source arm environment
                           (lambda (physical action values)
                             (let* ((old (subseq values 0 target-width))
                                    (sets (getf action :sets))
                                    (*query-row-origins*
                                      (dml-target-row-origins physical values)))
                               (when (eq (getf action :action) :update)
                                 (multiple-value-setq (new compressed descriptors)
                                   (with-dml-expression-evaluation
                                     (subquery-update-values table sets old values))))
                               (when references
                                 (let ((evaluated (copy-htup physical)))
                                   (setf (htup-values evaluated) old)
                                   (setf parent-changes
                                         (lock-foreign-key-parent-change table references evaluated new))))))
                           claim-snapshot)
                        (case transition
                          (:no-longer-matched
                           (let* ((absent (make-array source-width :initial-element +null+))
                                  (values (concatenate 'vector (htup-values tuple) absent))
                                  (*query-row-presence* target-presence)
                                  (*query-row-origins* (dml-row-origins tuple nil values)))
                             (dispatch :not-matched-by-source tuple absent values (backend-snapshot *backend*)))))
                        (when transition
                          (let* ((absent (make-array target-width :initial-element +null+))
                                 (values (concatenate 'vector absent source))
                                 (*query-row-presence*
                                   (remove (aref target-presence 0) *query-row-presence*))
                                 (*query-row-origins*
                                   (when *query-row-origins*
                                     (let ((origins (copy-seq *query-row-origins*)))
                                       (fill origins nil :end target-width)
                                       origins))))
                            (dispatch :not-matched-by-target nil source values)))
                        (case (getf selected :action)
                          (:update
                           (setf updated-keys (nreconc parent-changes updated-keys))
                           (multiple-value-bind (new-block new-off)
                               (replace-claimed-dml-tuple table tuple block off xid new (getf selected :sets)
                                                          compressed descriptors *current-snapshot* :command-id cid)
                             (materialize-select-tuple table tuple *current-snapshot*)
                             (record-child new new-block new-off (htup-values tuple) (eql (htup-xmin tuple) xid)))
                           (incf updates)
                           (emit-dml-returning stream returning new :old-values (htup-values tuple)
                                                                    :new-values new :source-values source :action "UPDATE" :row-identities row-identities))
                          (:delete
                           (setf deleted-keys (nreconc parent-changes deleted-keys))
                           (delete-tuple-toast-values table tuple xid cid)
                           (materialize-select-tuple table tuple *current-snapshot*)
                           (logical-note-row-change :delete table :old-values (htup-values tuple)
                                                    :publication-selection publications)
                           (incf deletes)
                           (emit-dml-returning stream returning (htup-values tuple)
                                               :old-values (htup-values tuple) :new-values nil :source-values source :action "DELETE" :row-identities row-identities)))))))
           (stream-merge-candidates prepared table source-width #'dispatch))
         (check-foreign-key-child-references table key-references)
         (check-foreign-key-parent-changes table (nreverse updated-keys) t)
         (check-foreign-key-parent-changes table (nreverse deleted-keys) nil)
         (note-maintenance-changes rel inserts updates deletes)
         (let ((count (+ inserts updates deletes)))
           (finish-dml-command stream returning (format nil "MERGE ~a" count) count)))))))

(defun exec-merge (stream ast)
  (with-dml-plan-retry
    (call-with-maintenance-statement (lambda () (exec-merge-body stream ast)))))
