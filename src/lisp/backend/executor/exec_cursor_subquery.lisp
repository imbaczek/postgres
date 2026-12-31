;;;; Open derived tables, materialized functions and reusable identity projections.

(in-package #:pg)

(defvar *terminal-routine-wire-demand* nil
  "The exact terminal FROM scan node and its wire-only text slots during iterator construction.")

(defun terminal-routine-wire-demand (root relations)
  "Identify a direct wire projection of an unfiltered materialized record scan."
  (unless (or *datum-origin-capture* *query-plan-instrumentation-p*)
    (let ((scan (identity-projection-input root relations)))
      (when (and (eq (first scan) :subquery-scan)
                 (let ((call (materialized-from-call (fourth scan))))
                   (and call (eq (expr-type call) :record))))
        (let ((slots (map 'simple-bit-vector (lambda (target)
                                               (if (member (getf target :type) '(:text :varchar)) 1 0))
                          (second root))))
          (when (find 1 slots)
            (cons scan slots)))))))

(defun identity-projection-input (project relations)
  "Return the input node when PROJECT exposes exactly its scan's slots in order."
  (when (eq (first project) :project)
    (let* ((input (third project))
           (scan (plan-input-below-filters input))
           (relation (when (member (first scan) '(:seq-scan :index-scan :subquery-scan))
                       (physical-scan-relation scan relations)))
           (targets (second project)))
      (when (and relation (not (getf relation :join-order-base))
                 (eql (length targets) (getf relation :width))
                 (loop for target in targets for slot from 1
                       for expr = (getf target :expr)
                       always (and (eq (first expr) :col) (eql (second expr) slot))))
        input))))

(defun view-identity-projection-input (node relations)
  "Return the row-vector producer when a view projects every slot unchanged."
  (when (and (not *datum-origin-capture*) (not *query-plan-instrumentation-p*)
             (getf (getf (physical-scan-relation node relations) :subquery-prepared)
                   :stored-view-expansion-p))
    (identity-projection-input (fourth node) relations)))

(defun materialized-from-call (projection)
  "Recognize the identity projection over a single stored set-returning function in FROM."
  (when (and (not *datum-origin-capture*) (not *query-plan-instrumentation-p*)
             (eq (first projection) :project))
    (let* ((targets (second projection))
           (set-node (third projection))
           (calls (when (eq (first set-node) :project-set) (second set-node)))
           (call (first calls))
           (options (cdddr call)))
      (when (and (eq (first set-node) :project-set)
                 (eql (fourth set-node) 0)
                 (eq (first (third set-node)) :result)
                 (= (length calls) 1)
                 (eq (first call) :set-func)
                 (getf options :routine-signature)
                 (getf options :materialize-routine-set-p))
        (flet ((slot-one-p (expression)
                 (and (eq (first expression) :col) (eql (second expression) 1))))
          (when (if (eq (expr-type call) :record)
                    (let ((fields (or (getf options :expected-record-fields) (getf options :fields))))
                      (and fields
                           (= (length targets) (length fields))
                           (loop for target in targets
                                 for position from 0
                                 for expression = (getf target :expr)
                                 always (and (eq (first expression) :record-field)
                                             (slot-one-p (second expression))
                                             (eql (third expression) position)))))
                    (and (= (length targets) 1) (slot-one-p (getf (first targets) :expr))))
            call))))))

(defun make-materialized-routine-scan (call &optional wire-text-slots)
  "Materialize on first pull and expose its scalar slot or fixed record fields."
  (let* ((input nil)
         (vectors-p nil)
         (options (cdddr call))
         (width (when (eq (expr-type call) :record)
                  (length (or (getf options :expected-record-fields) (getf options :fields))))))
    (make-sql-iterator
     (lambda ()
       (unless input
         (let ((*query-row-origins* nil)
               (*query-row-presence* #()))
           (multiple-value-setq (input vectors-p)
             (make-sql-set-function-iterator call #() (not (null width)) wire-text-slots))))
       (multiple-value-bind (value present) (sql-iterator-next-after-poll input)
         (if present
             (values (cond ((null width) (vector value))
                           ((eq value +null+) (make-array width :initial-element +null+))
                           (t (let ((row (if vectors-p value (sql-record-values value))))
                                (if (= (length row) width) row (subseq row 0 width)))))
                     t)
             (progn (close-sql-iterator input) (values nil nil)))))
     (lambda () (close-sql-iterator input)))))

(defun make-subquery-scan-iterator (node relations &optional count-only-p probe scratch)
  (multiple-value-bind (frame presence)
      (make-physical-subquery-scan-frame node relations *lateral-outer-environment*)
    (let* ((frames (cons frame *subquery-outer-frames*))
           (ordinal (when (getf (physical-scan-relation node relations) :ordinality) 0))
           (raw-input (view-identity-projection-input node relations))
           (routine-call (unless raw-input (materialized-from-call (fourth node))))
           (projected-input-p (or raw-input routine-call))
           (input nil)
           (iterator nil))
      (flet ((close-input (owned)
               (unwind-protect (close-sql-iterator owned)
                 (close-cte-frame-cache (cdr frame)))))
        (unwind-protect
             (let ((*subquery-outer-frames* frames))
               (setf input (cond ((and raw-input count-only-p)
                                  (make-count-input-iterator raw-input relations))
                                 ((and raw-input probe (not ordinal))
                                  (make-count-join-probe-iterator raw-input relations probe))
                                 ((and raw-input scratch)
                                  (make-reusable-identity-scan-iterator raw-input relations scratch))
                                 (routine-call
                                  (make-materialized-routine-scan
                                   routine-call
                                   (when (eq node (car *terminal-routine-wire-demand*))
                                     (cdr *terminal-routine-wire-demand*))))
                                 (t (make-physical-plan-iterator
                                     (or raw-input (fourth node)) relations))))
               (let ((owned input))
                 (setf iterator
                       (make-sql-iterator
                        (lambda ()
                          (let ((*subquery-outer-frames* frames))
                            (multiple-value-bind (row present origins)
                                (sql-iterator-next-after-poll owned)
                              (let ((values (if projected-input-p row (car row))))
                                (when (and present ordinal)
                                  (setf values (concatenate 'vector values (vector (incf ordinal))))
                                  (when origins
                                    (setf origins (concatenate 'vector origins #(nil)))))
                                (values values present origins nil (and present presence))))))
                        (lambda () (close-input owned))))))
          (unless iterator (close-input input)))))))

(defun make-reusable-identity-scan-iterator (node relations scratch)
  "Pass SCRATCH through row-preserving scans whose consumer owns any retained rows."
  (case (first node)
    (:seq-scan (make-select-scan-iterator node relations nil nil nil nil nil scratch))
    (:subquery-scan (make-subquery-scan-iterator node relations nil nil scratch))
    (otherwise (make-physical-plan-iterator node relations))))

(defun make-count-join-probe-iterator (node relations probe)
  "Carry a count-only equality join's key demand through transparent view projections."
  (case (first node)
    (:subquery-scan (make-subquery-scan-iterator node relations nil probe))
    (:filter (make-physical-filter-iterator node relations nil probe))
    (otherwise (make-physical-plan-iterator node relations))))
