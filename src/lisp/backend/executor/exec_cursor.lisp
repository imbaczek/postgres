;;;; exec_cursor.lisp -- resumable physical plans for demand-driven producers.
(in-package #:pg)

(defun make-physical-plan-iterator (node relations &optional sorted-item-consumer)
  (case (first node)
    ((:distinct-on :hash-distinct-on)
     (%make-physical-plan-iterator (third node) relations sorted-item-consumer node))
    ((:sort :top-n)
     (%make-physical-plan-iterator node relations sorted-item-consumer))
    (otherwise
     (instrument-physical-plan-iterator
      node (%make-physical-plan-iterator node relations sorted-item-consumer)))))

(defun make-terminal-wire-column-iterator (node relations slot)
  "Project a terminal column, borrowing the row vector only for a synchronous receiver.
Filters consume each borrowed scan row before the next pull. Other operators
use the ordinary iterator because they may retain input rows."
  (when (eq (first node) :limit)
    (return-from make-terminal-wire-column-iterator
      (instrument-physical-plan-iterator
       node (make-limit-sql-iterator (second node)
                                     (make-terminal-wire-column-iterator (third node) relations slot)
                                     :lazy t :offset (fifth node)))))
  (instrument-physical-plan-iterator
   node
   (make-mapping-sql-iterator
    (if *datum-origin-capture*
        (make-physical-plan-iterator (third node) relations)
        (make-borrowing-scan-input (third node) relations slot))
    (lambda (row)
      (if (and row (not *datum-origin-capture*))
          (let ((value (aref row slot))
                (output *terminal-fetch-row*))
            (values (if output
                        (progn (setf (svref output 0) value) output)
                        (vector value))
                    t nil))
          (multiple-value-bind (projected origins)
              (project-physical-row row (second node) nil nil)
            (values (car projected) t origins)))))))

(defun make-resumable-query-plan-iterator (plan relations &key projected-only-p terminal-column-slot borrow-row-values-p
                                                            terminal-wire-p terminal-rescan wire-text-receiver)
  ;; Restore the plan's TOAST demand and instrumentation context for each pull;
  ;; the caller owns the returned iterator and closes it when the plan ends.
  (multiple-value-bind (demand slice-plan)
      (select-plan-toast-access (query-plan-physical plan) relations)
    (let* ((*select-toast-demand* demand)
           (*select-toast-slice-plan* slice-plan)
           (*toast-slice-current* nil)
           (*active-query-plan* plan)
           (*select-terminal-sort-node* (and projected-only-p (query-plan-physical plan)))
           (node (query-plan-physical plan))
           (*terminal-routine-wire-demand* (when terminal-wire-p
                                             (terminal-routine-wire-demand node relations)))
           (terminal-borrow-p (and borrow-row-values-p
                                   (not terminal-column-slot)
                                   (not *query-plan-instrumentation-p*)
                                   (not *query-sort-project*)))
           (identity-input (and terminal-borrow-p
                                (not *datum-origin-capture*)
                                (identity-projection-input node relations)))
           (set-projection (and terminal-borrow-p (project-set-projection-node node)))
           (unwrap-p (and borrow-row-values-p
                          (not (or identity-input terminal-column-slot set-projection))))
           (input (cond ((and wire-text-receiver (eq (first identity-input) :seq-scan))
                         (make-sequential-select-scan-iterator
                          identity-input relations (physical-scan-relation identity-input relations)
                          :reuse-row-p t :wire-text-receiver wire-text-receiver))
                        (identity-input
                         (make-reusable-identity-scan-iterator
                          identity-input relations (cons (make-array (length (second node))) nil)))
                        ((and terminal-rescan (funcall terminal-rescan relations terminal-column-slot)))
                        ((and terminal-wire-p (make-terminal-window-iterator node relations terminal-column-slot)))
                        (terminal-column-slot
                         (make-terminal-wire-column-iterator node relations terminal-column-slot))
                        (set-projection
                         (make-project-set-projection-iterator
                          (make-physical-plan-iterator (third set-projection) relations)
                          set-projection (second node) :projected-only-p t))
                        ((and terminal-wire-p (make-terminal-slot-project-iterator node relations)))
                        (t (make-physical-plan-iterator node relations)))))
      ;; The caller owns this fresh root. Wrap only its pull function so
      ;; close and release stay on the same registered iterator.
      (let ((next (sql-iterator-next-function input)))
        (setf (sql-iterator-next-function input)
              (lambda ()
                (let ((*select-toast-demand* demand)
                      (*select-toast-slice-plan* slice-plan)
                      (*toast-slice-current* nil)
                      (*active-query-plan* plan))
                  (multiple-value-bind (row present origins toast-context presence)
                      (funcall next)
                    (declare (ignore toast-context))
                    (values (if (and unwrap-p present) (car row) row)
                            present origins nil presence))))))
      input)))

(defun map-query-plan-rows (plan relations function &key projected-only-p borrow-row-values-p wire-text-receiver)
  "Consume a plan in the current statement domain, closing it even on early stop.
With BORROW-ROW-VALUES-P, FUNCTION receives a read-only projected vector
that can be reused on the next pull. WIRE-TEXT-RECEIVER lets a direct
identity scan deliver borrowed UTF-8 octets in place of text. A consumer
retaining values must copy both the row and any borrowed fields."
  (let* ((root-p (not *subquery-execution-active-p*))
         (*subquery-registered-relations* (if root-p relations *subquery-registered-relations*))
         (*subquery-outer-frames* (if root-p nil *subquery-outer-frames*))
         (*subquery-execution-active-p* t)
         (*subquery-instrumentation-depth* (1+ *subquery-instrumentation-depth*))
         (new-scan-scope-p (not *iterator-index-scan-domain-p*))
         (*iterator-index-scan-domain-p* t))
    (when (and *query-plan-instrumentation-p* (= *subquery-instrumentation-depth* 1))
      (reset-query-plan-tree-instrumentation plan))
    ;; Nested consumers can open a shared CTE producer that outlives their
    ;; reader. Register those cursors in the enclosing execution's scan scope.
    (progv (when new-scan-scope-p '(*select-index-scans*))
        (when new-scan-scope-p (list *select-index-scans*))
      (call-with-query-cte-execution
       root-p
       (lambda ()
         (call-with-select-index-lease-domain
          (query-plan-index-relfilenodes plan relations)
          (lambda ()
            (let ((iterator (make-resumable-query-plan-iterator
                             plan relations :projected-only-p projected-only-p
                             :borrow-row-values-p borrow-row-values-p :wire-text-receiver wire-text-receiver)))
              (unwind-protect
                   (map-sql-iterator
                    iterator
                    (lambda (row)
                      (let ((*select-toast-demand* nil)
                            (*select-toast-slice-plan* nil)
                            (*toast-slice-current* nil))
                        (funcall function row))))
                (close-sql-iterator iterator))))))))))

(defun make-terminal-slot-project-iterator (node relations)
  "Borrow input and projected rows until the wire encoder's next pull.
Only bare columns can bypass expression evaluation. A wire batch consumes
the values immediately and never needs the source environment for ordering."
  (when (and (eq (first node) :project)
             (or (eq (first (third node)) :hash-join)
                 (member (first (plan-input-below-filters (third node))) '(:index-scan :index-only-scan)))
             (not (fourth node)) (not *query-sort-project*)
             (not *query-plan-instrumentation-p*) (not *datum-origin-capture*)
             (every (lambda (target) (eq (first (getf target :expr)) :col)) (second node)))
    (let* ((values (make-array (length (second node))))
           (output (cons values nil))
           (project (bind-slot-projection (second node) :destination values)))
      (make-mapping-sql-iterator
       (if (eq (first (third node)) :hash-join)
           (make-physical-hash-join-iterator (third node) relations :reuse-row-p t)
           (or (make-included-column-input (third node) relations (second node))
               (make-borrowing-scan-input (third node) relations)))
       (lambda (row)
         (funcall project row nil)
         (values output t nil))))))

(defun make-count-input-iterator (node relations)
  "Request match markers from heap scans, eligible filters, identity views and joins."
  (when (eq (first node) :hash-join)
    (return-from make-count-input-iterator
      (instrument-physical-plan-iterator
       node (make-physical-hash-join-iterator node relations :count-only-p t))))
  (if *query-plan-instrumentation-p*
      (make-physical-plan-iterator node relations)
      (case (first node)
        (:append (if (fourth node)
                     (make-append-sql-iterator (second node) relations nil (fourth node)
                                               #'make-count-input-iterator)
                     (make-physical-plan-iterator node relations)))
        (:seq-scan (make-select-scan-iterator node relations nil nil t))
        (:filter (or (make-scalar-heap-reduction node relations)
                     (make-physical-filter-iterator node relations t)))
        (:subquery-scan (make-subquery-scan-iterator node relations t))
        (:nested-loop-join (make-physical-join-iterator node relations t))
        (otherwise (make-physical-plan-iterator node relations)))))

(defun %make-physical-plan-iterator (node relations &optional sorted-item-consumer distinct-node)
  (case (first node)
    (:result
     (let ((done nil))
       (make-sql-iterator (lambda () (unless done (setf done t) (values #() t nil nil #()))))))
    ((:seq-scan :index-scan :index-only-scan :bitmap-heap-scan) (make-select-scan-iterator node relations))
    (:cte-scan (make-cte-scan-iterator (physical-scan-relation node relations)))
    (:worktable-scan (make-cte-worktable-iterator (physical-scan-relation node relations)))
    (:recursive-union (make-recursive-union-iterator node relations))
    (:with-ctes (make-with-ctes-iterator (second node) (third node) relations))
    (:append (make-append-sql-iterator (second node) relations (third node) (fourth node)))
    (:set-op (make-set-operation-iterator (second node) (make-physical-plan-iterator (third node) relations)))
    (:subquery-scan (make-subquery-scan-iterator node relations))
    (:filter (make-physical-filter-iterator node relations))
    (:project
     (let* ((targets (second node))
            (window-junk (fourth node))
            (deferred (and *query-sort-project*
                           (eq node (car *query-sort-project*))
                           (cdr *query-sort-project*)))
            (set-node (and (null deferred) (project-set-projection-node node)))
            (project (unless (or deferred set-node *datum-origin-capture*)
                       (bind-scalar-projection targets)))
            (*query-project-set* (and set-node (cons set-node targets))))
       (make-mapping-sql-iterator
        (make-physical-plan-iterator (third node) relations)
        (lambda (row)
          (multiple-value-bind (projected origins)
              (if (and project (not *datum-origin-capture*))
                  (values (funcall project row) nil)
                  (project-physical-row row targets deferred set-node))
            (dolist (expression window-junk) (eval-expr expression row))
            (values projected t origins))))))
    (:window-input
     (make-mapping-sql-iterator
      (make-window-projection-input node relations)
      (lambda (row)
        (multiple-value-bind (values origins)
            (window-input-with-origins row (second node) *query-row-origins* (fourth node))
          (values values t origins)))))
    (:window
     (let ((child (third node)) (stage (second node)))
       ;; Project the shared slots inside the first stage's row mapping.
       ;; Keep a separate child when its execution needs instrumentation.
       (if (and (eq (first child) :window-input) (second child)
                (getf stage :private-input-p) (eql (fourth child) (getf stage :width))
                (not (or *query-plan-instrumentation-p* *datum-origin-capture*)))
           (make-window-plan-iterator (make-window-projection-input child relations)
                                      (list* :input-projection (second child) stage))
           (make-window-plan-iterator (make-physical-plan-iterator child relations) stage))))
    (:project-set
     (let ((input (make-physical-plan-iterator (third node) relations)))
       (if (and *query-project-set* (eq node (car *query-project-set*)))
           (make-project-set-projection-iterator
            input node (cdr *query-project-set*))
           (make-project-set-iterator input (second node) :window-junk (fifth node)))))
    (:limit
     (if (eq (sixth node) :with-ties)
         (make-physical-with-ties-iterator node relations)
         (make-limit-sql-iterator (second node)
                                  (make-physical-plan-iterator (third node) relations)
                                  :lazy t :offset (fifth node))))
    (:merge-join (make-physical-merge-iterator node relations))
    (:nested-loop-join (make-physical-join-iterator node relations))
    (:hash-join (make-physical-hash-join-iterator node relations))
    (:sorted-distinct
     (let* ((keys (second node))
            (input (make-physical-plan-iterator (third node) relations))
            (order (mapcar (lambda (key) (list (cons :sort-output (cdr key)))) keys))
            (sorted (make-select-sort-iterator input order)))
       (make-sorted-distinct-iterator sorted keys)))
    (:sorted-aggregate
     (or (and (null (second node)) (third node)
              (make-scalar-heap-reduction (fourth node) relations (third node)))
         (make-regex-substring-count-iterator node relations)
         (and (null (second node)) (third node)
              (or (make-hash-pair-aggregate (fourth node) relations (third node))
                  (make-cross-aggregate (fourth node) relations (third node))))
         (let* ((groups (second node))
                (child (fourth node))
                (descriptors (aggregate-descriptors-for-admitted-input (third node) groups child relations)))
           (make-sorted-aggregate-iterator
            (make-sorted-aggregate-input child relations groups descriptors)
            groups descriptors
            ;; Heap scans poll on each slot and when advancing pages.
            (and (eq (first child) :seq-scan)
                 (not (getf (physical-scan-relation child relations) :row-source)))))))
    (:hash-distinct
     (make-hash-distinct-iterator (make-physical-plan-iterator (third node) relations) (second node)))
    (:hash-aggregate
     (or (make-fixed-hash-count-iterator node relations)
         (let* ((child (fourth node))
                (groups (second node))
                (input (if groups
                           (make-physical-plan-iterator child relations)
                           (make-count-input-iterator child relations))))
           (if groups
               (make-hash-aggregate-iterator input groups (third node))
               (make-ungrouped-count-iterator input (third node))))))
    ((:sort :top-n)
     (make-physical-sort-iterator node relations sorted-item-consumer distinct-node))
    (otherwise (ereport "0A000" "unsupported resumable producer node ~a" (first node)))))
