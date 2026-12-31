;;;; Bind and emit DML RETURNING rows, including deferred delivery.

(in-package #:pg)

(defun prepare-dml-returning (ast table &optional source row-identities (whole-row-table table))
  (when (getf ast :returning)
    (let* ((base (make-base-select-scope (getf ast :table) (getf ast :alias) table whole-row-table))
           (width (length (pg-class-columns table)))
           (scope (extend-dml-source-scope base source (* 3 width)))
           (system-columns (select-scope-system-column-relations scope))
           (merge-p (eq (getf ast :type) :merge))
           (columns (if merge-p
                        (append (nthcdr (length (select-scope-columns base)) (select-scope-columns scope))
                                (select-scope-columns base))
                        (select-scope-columns scope)))
           (*merge-returning-action-slot*
             (and merge-p (cons *select-cte-level* (1+ (select-scope-width scope)))))
           (options (getf ast :returning-options))
           (old-kind (getf *select-analysis-frame* :kind)))
      (when row-identities
        (setf (aref row-identities 0)
              (select-relation-identity (first (select-scope-relations base)))))
      (loop for kind in '(:old :new)
            for index from 1
            for offset in (list width (* 2 width))
            for implicit in '("old" "new")
            for explicit = (getf options kind)
            for name = (or explicit implicit)
            for collision = (find name (select-scope-relations scope)
                                  :key #'select-relation-qualifier :test #'equal)
            do (when (and explicit collision)
                 (ereport "42712" "table name ~s specified more than once" name))
               (unless collision
                 (let ((identity (when row-identities (make-select-source-identity))))
                   (when row-identities (setf (aref row-identities index) identity))
                   (setf scope
                         (extend-select-scope
                          scope (make-select-relation
                                 :name (pg-class-name table) :alias name :table table
                                 :whole-row-table whole-row-table
                                 :identity identity :offset offset :width width))))))
      ;; OLD/NEW remain qualified-only; the current row and sources expand bare *.
      (setf (select-scope-columns scope) columns
            (select-scope-system-column-relations scope) system-columns
            (select-scope-width scope) (+ (* 3 width) (if source (select-scope-width (getf source :scope)) 0)))
      (unwind-protect
           (progn
             (setf (getf *select-analysis-frame* :kind) :returning)
             (let* ((deferred nil)
                    (targets
                      (loop for target in (expand-select-targets (getf ast :returning) scope)
                            for raw = (getf target :expr)
                            collect (if (and *query-parameter-types* (not (getf target :type))
                                             (untyped-query-parameter-p raw))
                                        (progn
                                          (push raw deferred)
                                          (analyze-target target scope
                                                          (list :parameter (second raw) :type :text :typmod -1)))
                                        (analyze-expanded-target target scope)))))
               (dolist (raw (nreverse deferred))
                 (resolve-deferred-query-parameter raw :text scope))
               (unless targets (ereport "42601" "RETURNING must have at least one column"))
               (when (some (lambda (target)
                             (analyzed-expression-contains-set-p (getf target :expr))) targets)
                 (ereport "0A000" "set-returning functions are not allowed in RETURNING"))
               targets))
        (setf (getf *select-analysis-frame* :kind) old-kind)))))

(defvar *dml-returning-spool* nil)

(defvar *dml-returning-receiver* nil)

(defvar *dml-returning-spool-projector* nil
  "The owned spool and its row projection, scoped to a routine result.")

(defvar *dml-returning-live-receiver* nil
  "Owned spool and receiver called with NIL for its descriptor, then each row.")

(defvar *dml-returning-spool-limit* nil
  "The owned spool and maximum retained rows, or NIL for full retention.")

(defun send-dml-returning-description (stream targets)
  ;; Extended Execute sends rows without a RowDescription; clients may Describe
  ;; the bound portal separately.
  (when (and targets (not *dml-returning-spool*) (not *select-suppress-description*))
    (send-row-description stream (mapcar #'target->result-column targets))))

(defun call-with-dml-returning-spool (targets function)
  ;; A deferred receiver borrows the caller's spool, including on error; the
  ;; caller retains its temporary-file scope and remains responsible for
  ;; closing it. Otherwise own a local spool for the ordinary command.
  (let ((borrowed-p (and targets *dml-returning-receiver*)))
    (when (and borrowed-p (null *dml-returning-spool*))
      (error "deferred RETURNING requires a caller-owned spool"))
    (let ((*dml-returning-spool*
            (when targets
              (if borrowed-p *dml-returning-spool* (make-compact-query-row-spool)))))
      (unwind-protect
           (progn
             (when (and targets (eq (car *dml-returning-live-receiver*) *dml-returning-spool*))
               (funcall (cdr *dml-returning-live-receiver*) nil targets))
             (funcall function))
        (unless borrowed-p
          (when *dml-returning-spool*
            (close-query-row-spool *dml-returning-spool*)))))))

(defun returning-row-presence (identities old-values old-table new-values new-table)
  "OLD and NEW may refer to different heaps. Omit an absent row or an
alias hidden by another name, leaving existing joined sources intact."
  (flet ((present (index values table)
           (let ((id (svref identities index)))
             (if (and values id) (table-row-presence id table *partition-routing*) #()))))
    (concatenate 'simple-vector (or *query-row-presence* #())
                 (present 0 t (if new-values new-table old-table))
                 (present 1 old-values old-table)
                 (present 2 new-values new-table))))

(defun emit-dml-returning (stream targets values &key old-values (new-values values) (source-values #())
                                                   action row-identities old-table new-table partition-slots)
  ;; Evaluate against the mutation's row now, while its original snapshot is active.
  ;; Portals buffer until command completion. A procedural receiver keeps rows
  ;; already emitted if the statement later fails and its caller catches the error.
  (when targets
    (let* ((old-values (partition-parent-row partition-slots old-values))
           (new-values (partition-parent-row partition-slots new-values))
           (values (if partition-slots (or new-values old-values) values))
           (width (length values))
           (nulls (make-array width :initial-element +null+))
           (environment (concatenate 'vector values (or old-values nulls) (or new-values nulls) source-values
                                     (when action (list action))))
           (*query-row-presence*
             (if row-identities
                 (returning-row-presence row-identities old-values old-table new-values new-table)
                 *query-row-presence*))
           (row (with-dml-expression-evaluation
                  (make-select-result-row environment nil targets))))
      (if *dml-returning-spool*
          (if (eq (car *dml-returning-live-receiver*) *dml-returning-spool*)
              (funcall (cdr *dml-returning-live-receiver*) (car row) targets)
              (let ((projector (when (eq (car *dml-returning-spool-projector*) *dml-returning-spool*)
                                 (cdr *dml-returning-spool-projector*))))
                (unless (and (eq (car *dml-returning-spool-limit*) *dml-returning-spool*)
                             (>= (query-row-spool-count *dml-returning-spool*)
                                 (cdr *dml-returning-spool-limit*)))
                  (query-row-spool-append
                   *dml-returning-spool*
                   (if projector
                       (funcall projector (car row) targets)
                       (copy-query-datum (car row)))))))
          (send-select-row stream row targets)))))

(defvar *dml-statement-observation* nil
  "Observation owning the current DML command's affected-row count.")

(defun finish-dml-command (stream targets tag &optional row-count)
  ;; Like FillPortalStore for PORTAL_ONE_RETURNING, finish all mutations before
  ;; publishing rows; a later statement error must not expose partial results.
  (check-for-interrupts)
  (when (and row-count *dml-statement-observation*)
    (setf (statement-observation-rows *dml-statement-observation*) row-count))
  (when (and targets *dml-returning-spool*)
    (query-row-spool-seal *dml-returning-spool*)
    ;; The receiver gets the sealed spool and command tag after the mutations.
    ;; Its handoff remains provisional until outer execution finishes. The
    ;; portal later reports its own per-fetch count; without a receiver, publish
    ;; rows and the command tag here. The caller owns cleanup on errors.
    (when *dml-returning-receiver*
      (funcall *dml-returning-receiver* *dml-returning-spool* targets tag row-count)
      (return-from finish-dml-command (values)))
    (unless *select-suppress-description*
      (send-row-description stream (mapcar #'target->result-column targets)))
    (call-with-select-row-batch
     stream targets t
     (lambda (emit emit-run)
       (declare (ignore emit-run))
       (map-query-row-spool *dml-returning-spool*
                            (lambda (values index)
                              (check-for-interrupts)
                              (funcall emit values index))))))
  (values (send-command-complete stream tag) row-count))
