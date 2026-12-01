;;;; exec_projection.lisp -- Set-returning projection, row projection, and sort projection.

(in-package #:pg)

(defun materialize-routine-set (source)
  "Finish a FROM routine's body before exposing its first row."
  (let ((spool nil) (store nil) (complete nil))
    (unwind-protect
         (progn
           (setf spool (make-query-row-spool))
           (map-sql-iterator source
                             (lambda (value)
                               (query-row-spool-append spool value)
                               nil))
           (query-row-spool-seal spool)
           (setf store (adopt-sealed-query-row-spool spool))
           (let ((reader (make-query-replay-reader store)))
             (prog1
                 (make-sql-iterator (lambda () (sql-iterator-next reader))
                                    (lambda () (close-query-replay-store store)))
               (setf complete t))))
      (unwind-protect (close-sql-iterator source)
        (unless complete
          (cond (store (close-query-replay-store store))
                (spool
                 (unwind-protect (close-query-row-spool spool)
                   (when (query-row-spool-pathname spool)
                     (delete-query-temp-file (query-row-spool-pathname spool)))))))))))

(defun make-sql-set-function-iterator (call environment)
  (let* ((arguments (mapcar (lambda (argument) (eval-expr argument environment)) (third call)))
         (iterator
           (when (and (eq (first call) :set-func)
                      (not (getf (cdddr call) :routine-signature)))
             (scalar-builtin-iterator
              (scalar-builtin-for-call (second call) arguments (first (third call)))))))
    (cond ((eq (first call) :single-record)
           (let ((value (eval-func (second call) arguments)) (pending t))
             (lambda ()
               (if pending (progn (setf pending nil) (values value t))
                   (values nil nil)))))
          ((getf (cdddr call) :routine-signature)
           (let ((source (make-stored-routine-set-iterator
                          (lookup-stored-routine-for-call call) arguments)))
             (if (getf (cdddr call) :materialize-routine-set-p)
                 (materialize-routine-set source)
                 source)))
          (iterator (apply iterator arguments))
          (t (ereport "0A000" "unsupported set-returning function ~a" (second call))))))

(defun project-set-row-origins (origins input-width output-width)
  "Repeat input origins and clear generated or NULL-padded set-result slots."
  (when *datum-origin-capture*
    (let ((result (make-array (+ input-width output-width) :initial-element nil)))
      (when origins (replace result origins :end1 (min input-width (length origins))))
      result)))

(defun project-set-next-values (environment sets &optional attempt-function)
  "Advance each set at most once, padding exhausted calls and suppressing an all-empty row.
ATTEMPT-FUNCTION lets fused projection advance sets in target-list order."
  (declare (notinline sql-iterator-p))
  (let* ((width (length sets))
         (values (make-array width :initial-element +null+))
         (visited (when attempt-function (make-array width :element-type 'bit :initial-element 0)))
         (any-row-p nil))
    (flet ((step-set (index)
             (check-for-interrupts)
             (let ((state (aref sets index)))
               ;; Each slot holds its call form, its iterator, or T when exhausted.
               (when (and (not (eq state t))
                          (or (null visited) (zerop (aref visited index))))
                 (when visited (setf (aref visited index) 1))
                 (unless (or (functionp state) (sql-iterator-p state))
                   (setf state (make-sql-set-function-iterator state environment)
                         (aref sets index) state))
                 (multiple-value-bind (value present-p)
                     (if (sql-iterator-p state) (sql-iterator-next state) (funcall state))
                   (if present-p
                       (setf any-row-p t (aref values index) value)
                       (progn
                         (when (sql-iterator-p state) (close-sql-iterator state))
                         (setf (aref sets index) t))))))))
      (declare (dynamic-extent #'step-set))
      (when attempt-function (funcall attempt-function environment values #'step-set))
      (dotimes (index width) (step-set index)))
    (when any-row-p values)))

(defun project-append-row (coercions environment input-origins)
  "Apply one UNION ALL arm's coercions and return its owned output row and origins."
  (let* ((width (length coercions))
         (values (make-array width))
         (origins (and *datum-origin-capture* (make-array width :initial-element nil))))
    (loop for expression in coercions for i from 0
          do (multiple-value-bind (value origin)
                 (if *datum-origin-capture*
                     (eval-expr-with-origin expression environment input-origins)
                     (values (eval-expr expression environment) nil))
               (setf (aref values i) value)
               (when origins (setf (aref origins i) origin))))
    (values (cons values values) origins)))

(defun simple-datum-origin-plan-p (node &optional relations iterator-p worktable seen)
  "Recognize plans whose execution retains detached row origins."
  (case (first node)
    ((:result :seq-scan :index-scan) t)
    ((:filter :project :project-set :limit :window-input)
     (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen))
    ((:sort :top-n)
     (simple-datum-origin-plan-p
      (if (eq (first node) :top-n) (fourth node) (third node))
      relations iterator-p worktable seen))
    (:window
     (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen))
    ((:hash-distinct :sorted-distinct) (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen))
    (:append
     (every (lambda (arm)
              (simple-datum-origin-plan-p (second arm) relations iterator-p worktable seen))
            (second node)))
    ((:sorted-aggregate :hash-aggregate)
     (simple-datum-origin-plan-p (fourth node) relations iterator-p worktable seen))
    (:subquery-scan (simple-datum-origin-plan-p (fourth node) relations iterator-p worktable seen))
    ((:nested-loop-join :hash-join)
     (and (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen)
          (simple-datum-origin-plan-p (fourth node) relations iterator-p worktable seen)))
    (:with-ctes
        (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen))
    (:cte-scan
     (and relations
          (let* ((relation (physical-scan-relation node relations))
                 (definition (getf relation :cte))
                 (plan (or (getf relation :cte-reference-plan)
                           (and definition (sql-cte-plan definition)))))
            (and definition plan (not (member definition seen :test #'eq))
                 (simple-datum-origin-plan-p (query-plan-physical plan)
                                             (subquery-registered-relations plan) t worktable
                                             (cons definition seen))))))
    (:recursive-union
     (and iterator-p
          (simple-datum-origin-plan-p (third node) relations t (second node) seen)
          (simple-datum-origin-plan-p (fourth node) relations t (second node) seen)))
    (:worktable-scan
     (and iterator-p worktable relations
          (eq (getf (physical-scan-relation node relations) :cte) worktable)))
    (otherwise nil)))

(defvar *query-sort-project* nil)

(defvar *query-project-set* nil)

(defun project-set-projection-targets-p (targets width count)
  "Return true when set-dependent targets are bare ProjectSet output slots.

Expressions wrapping a set result must remain in a separate projection."
  (every (lambda (target)
           (let ((expression (getf target :expr)))
             (or (not (project-set-expression-dependent-p expression width count targets))
                 (and (eq (first expression) :col)
                      (< width (second expression))
                      (<= (second expression) (+ width count))))))
         targets))

(defun project-set-projection-node (project)
  "Return PROJECT's child when its targets can be evaluated during expansion."
  (let ((child (third project)))
    (when (and (eq (first child) :project-set)
               (integerp (fourth child))
               (not (minusp (fourth child)))
               (project-set-projection-targets-p
                (second project) (fourth child) (length (second child))))
      child)))

(defun sort-projection-volatile-p (expression)
  "Find calls whose declared volatility requires projection after sorting."
  (some-local-plan-expression
   (lambda (form walk)
     (declare (ignore walk))
     (and (eq (first form) :func)
          (or (getf (cdddr form) :routine-oid)
              (eq (scalar-builtin-family-volatility (second form)) :volatile))))
   expression))

(defun project-set-expression-dependent-p (expression width count targets)
  ;; Generated slots follow WIDTH source slots. An invalid projected sort-output
  ;; reference conservatively requires expansion.
  (some-local-plan-expression
   (lambda (form walk)
     (case (first form)
       (:col (let ((slot (second form)))
               (and (integerp slot) (< width slot) (<= slot (+ width count)))))
       (:sort-output
        (let ((slot (second form)))
          (if (and (integerp slot) (<= 1 slot (length targets)))
              (funcall walk (getf (nth (1- slot) targets) :expr))
              t)))))
   expression))

(defun sort-projection-deferred-slots (node child)
  "Choose volatile targets to evaluate after sorting in either executor.

Sort keys must be computed before sorting.  Keep targets that depend on
ProjectSet output there too.  Deferred targets run only for rows delivered by
the sort or top-N, with their source datum origins."
  (when (and (member (first node) '(:sort :top-n))
             (eq (first child) :project))
    (let* ((targets (second child))
           (set-node (and (eq (first (third child)) :project-set) (third child)))
           (width (and set-node (fourth set-node)))
           (count (and set-node (length (second set-node))))
           (slots (map 'vector
                       (lambda (target)
                         (and (sort-projection-volatile-p (getf target :expr))
                              (or (null set-node)
                                  (and (integerp width)
                                       (not (project-set-expression-dependent-p
                                             (getf target :expr) width count targets))))))
                       targets)))
      (dolist (entry (second node))
        (let ((expression (car entry)))
          (when (eq (first expression) :sort-output)
            (let ((slot (second expression)))
              (unless (and (integerp slot) (<= 1 slot (length slots)))
                (return-from sort-projection-deferred-slots nil))
              (setf (aref slots (1- slot)) nil)))))
      (when (find t slots) slots))))

(defun make-sort-project-input-row (environment targets deferred)
  "Compute sort input and retain source origins for deferred targets.

The row remains (projected values . source environment).  Its private origin
sidecar contains target origins followed by source origins; ordinary sort and
spill ownership therefore cover both sets without retaining page pointers."
  (let* ((count (length targets))
         (values (make-array count :initial-element +null+))
         (source-origins *query-row-origins*)
         (origins (and *datum-origin-capture*
                       (make-array (+ count (length environment)) :initial-element nil))))
    (when (and origins source-origins)
      (replace origins source-origins :start1 count
                                      :end2 (min (length environment) (length source-origins))))
    (loop for target in targets for i from 0
          unless (aref deferred i)
            do (multiple-value-bind (value origin)
                   (if *datum-origin-capture*
                       (eval-expr-with-origin (getf target :expr) environment source-origins)
                       (values (eval-expr (getf target :expr) environment) nil))
                 (setf (aref values i) value)
                 (when origins (setf (aref origins i) origin))))
    (values (cons values environment) origins)))

(defun finish-sort-project-row (row targets deferred)
  "Evaluate deferred targets once and return the final projected origins.

The incoming private sidecar contains target origins followed by origins for
ROW's source environment.  Only final target origins leave this projection."
  (let* ((count (length targets))
         (values (copy-seq (car row)))
         (environment (cdr row))
         (packed-origins (and *datum-origin-capture* *query-row-origins*))
         (origins (and packed-origins (subseq packed-origins 0 count)))
         (source-origins (and packed-origins (subseq packed-origins count))))
    (loop for target in targets for i from 0
          when (aref deferred i)
            do (multiple-value-bind (value origin)
                   (if *datum-origin-capture*
                       (eval-expr-with-origin (getf target :expr) environment source-origins)
                       (values (eval-expr (getf target :expr) environment) nil))
                 (setf (aref values i) value)
                 (when origins (setf (aref origins i) origin))))
    (values (cons values environment) origins)))

(defun make-physical-subquery-scan-frame (node relations outer-environment)
  "Capture this scan's outer frame and the source identity of its output rows."
  (let* ((relation (physical-scan-relation node relations))
         (lateral-p (getf relation :lateral-dependent))
         (presence (vector (ensure-select-source-identity relation))))
    (values (make-subquery-parameter-frame
             (if lateral-p outer-environment #()) :capture-p lateral-p)
            presence)))

(defun project-physical-row (environment targets deferred set-node)
  "Return the projected row and its origins for either execution driver."
  (cond
    (set-node (values environment *query-row-origins*))
    (deferred (make-sort-project-input-row environment targets deferred))
    (*datum-origin-capture*
     (let ((values (make-array (length targets)))
           (origins (make-array (length targets) :initial-element nil)))
       (loop for target in targets for i from 0
             do (multiple-value-bind (value origin)
                    (eval-expr-with-origin (getf target :expr) environment *query-row-origins*)
                  (setf (aref values i) value (aref origins i) origin)))
       (values (cons values environment) origins)))
    (t (values (make-select-result-row environment nil targets) nil))))

(defun physical-buffered-node-child (node)
  "Read the child after a sort bound or aggregate specification, when present."
  (if (member (first node) '(:top-n :hash-aggregate :sorted-aggregate))
      (fourth node)
      (third node)))

(defvar *select-terminal-sort-node* nil
  "The root node of a wire SELECT that only consumes projected values.
Only this node can discard source rows and their metadata during sorting.")

(defun physical-join-rescans-inner-p (join right)
  "Recognize LATERAL and parameterized IndexScan inputs from the physical plan."
  (or (getf join :lateral-dependent)
      (and (eq (first right) :index-scan)
           (physical-index-scan-parameter right))))

(defun reset-query-plan-instrumentation (metadata-map)
  (maphash (lambda (node metadata)
             (declare (ignore node))
             (setf (plan-node-metadata-actual-row-count metadata) 0
                   (plan-node-metadata-filtered-row-count metadata) 0
                   (plan-node-metadata-resources metadata) nil
                   (plan-node-metadata-sort-methods metadata) nil
                   (plan-node-metadata-actual-loops metadata) 0
                   (plan-node-metadata-actual-startup-time-ticks metadata) 0
                   (plan-node-metadata-actual-total-time-ticks metadata) 0))
           metadata-map)
  (values))
