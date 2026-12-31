;;;; Resolve SELECT window definitions and lower their sort keys and result references.

(in-package #:pg)

(defvar *window-analysis-targets* nil)

(defun analyze-window-keys (raw scope &key (finalize-p t))
  ;; Resolve expressions against selected and earlier window key targets.
  (let ((*inside-window-specification-p* t)
        (*select-set-functions-allowed-p* nil))
    (labels ((resolve-key (form)
               (let ((expression
                       (analyze-order-expression form scope
                                                 (append *window-analysis-targets* *window-key-targets*))))
                 (unless (find expression *window-key-targets*
                               :key (lambda (target) (getf target :expr)) :test #'eq)
                   (setf *window-key-targets*
                         (append *window-key-targets* (list (list :expr expression)))))
                 (if finalize-p
                     (fold-window-key-constant (require-sort-group-collation expression))
                     expression))))
      (values (loop for item in (getf raw :order)
                    for expression = (resolve-key (getf item :expr))
                    do (require-sql-ordering-operator (expr-type expression))
                    collect (cons expression (analyzed-order-direction item)))
              (loop for form in (getf raw :partition)
                    for expression = (resolve-key form)
                    do (require-sql-equality-operator (expr-type expression))
                    collect expression)))))

(defun analyze-window-specification (raw scope)
  (or (find raw *select-window-specifications* :key (lambda (spec) (getf spec :raw)) :test #'equal)
      (let ((*inside-window-specification-p* t)
            (*select-set-functions-allowed-p* nil))
        (multiple-value-bind (order partition) (analyze-window-keys raw scope)
          (let ((spec (list :raw raw :order order :partition partition
                            :frame (analyze-window-frame (getf raw :frame) order scope))))
            (vector-push-extend spec *select-window-specifications*)
            spec)))))

(defun resolve-window-definition (raw definitions scope &key declaration-p)
  (let* ((direct (stringp raw))
         (name (if direct raw (getf raw :reference)))
         (parent (when name (cdr (assoc name definitions :test #'string=)))))
    (when (and name (null parent))
      (ereport "42704" "window \"~a\" does not exist" name))
    (when direct (return-from resolve-window-definition parent))
    (let ((conflict (when parent
                      (cond ((getf raw :partition)
                             "cannot override PARTITION BY clause of window \"~a\"")
                            ((and (getf parent :order) (getf raw :order))
                             "cannot override ORDER BY clause of window \"~a\"")
                            ((getf parent :frame)
                             "cannot copy window \"~a\" because it has a frame clause")))))
      (when conflict
        ;; C checks the child's keys before inheritance rules and its frame.
        (analyze-window-keys raw scope :finalize-p nil)
        (ereport "42P20" conflict name
                 :hint (when (and (not declaration-p)
                                  (not (or (getf raw :partition)
                                           (getf raw :order)
                                           (getf raw :frame))))
                         "Omit the parentheses in this OVER clause."))))
    (list :partition (or (getf raw :partition) (getf parent :partition))
          :order (or (getf raw :order) (getf parent :order))
          :frame (getf raw :frame))))

(defun analyze-named-windows (definitions scope)
  "Return expanded syntax for calls and typed declarations for view deparsing."
  (let ((resolved nil) (declarations nil))
    (dolist (definition definitions (values resolved (nreverse declarations)))
      (destructuring-bind (name . raw) definition
        (when (assoc name resolved :test #'string=)
          (ereport "42P20" "window \"~a\" is already defined" name))
        (let* ((spec (resolve-window-definition raw resolved scope :declaration-p t))
               (typed (analyze-window-specification spec scope))
               (parent (getf raw :reference)))
          (push (list :name name :reference parent
                      :partition (unless parent (getf typed :partition))
                      :order (when (getf raw :order) (getf typed :order))
                      :frame (getf typed :frame))
                declarations)
          (push (cons name spec) resolved))))))

(defun resolve-query-window-specifications (scope targets &optional order group-keys)
  "Type named and inline window keys after the ordinary SELECT clauses."
  (let (named-windows
        (*window-analysis-targets*
          (append targets (mapcar (lambda (item) (list :expr (car item))) order)
                  (mapcar (lambda (key) (list :expr key)) group-keys))))
    ;; Named definitions are first in C's p_windowdefs, even when unused.
    (multiple-value-bind (definitions declarations) (analyze-named-windows *select-named-windows* scope)
      (setf named-windows declarations)
      (loop for descriptor across *select-window-functions*
            for raw = (getf descriptor :raw-spec :resolved)
            unless (eq raw :resolved)
              do (let ((spec (analyze-window-specification
                              (resolve-window-definition raw definitions scope) scope)))
                   (setf (getf descriptor :partition) (getf spec :partition)
                         (getf descriptor :order) (getf spec :order)
                         (getf descriptor :frame) (getf spec :frame)
                         (getf descriptor :window-parent) (when (and (listp raw) (getf raw :reference))
                                                            (position (getf raw :reference) *select-named-windows* :key #'car :test #'string=))
                         (getf descriptor :window-local-order-p) (and (listp raw) (not (null (getf raw :order))))
                         (getf descriptor :named-clause-index)
                         (when (stringp raw)
                           (position raw *select-named-windows* :key #'car :test #'string=)))
                   (remf descriptor :raw-spec))))
    (dolist (target *window-analysis-targets*)
      (some-local-plan-expression
       (lambda (expression walk)
         (case (first expression)
           (:window-ref
            (setf (getf (cddr expression) :window-key)
                  (make-sql-expression-key
                   :value (subquery-semantic-key
                           (aref *select-window-functions* (second expression)))))
            (values nil t))
           (:outer-ref (values nil t))
           (:subplan
            (funcall walk (sql-subplan-test (second expression)))
            (values nil t))))
       (getf target :expr)))
    named-windows))

(defun lower-window-references (expression width)
  (cond ((atom expression) expression)
        ((eq (first expression) :window-ref)
         (append (list :col (+ width 1 (second expression)))
                 (cddr expression) (list :window-output t)))
        ((eq (first expression) :outer-ref) expression)
        ((subquery-expression-p expression)
         ;; The comparison executes against the caller's row. The prepared
         ;; subquery has already lowered its own window references.
         (let ((descriptor (second expression)))
           (setf (sql-subplan-test descriptor)
                 (lower-window-references (sql-subplan-test descriptor) width)))
         expression)
        (t (map-local-expression-operands
            (lambda (part) (lower-window-references part width)) expression))))

(defun window-input-expression (expression)
  "Recover the analyzed input expression cached in a window replay slot."
  (or (when (eq (first expression) :col)
        (getf (cddr expression) :window-input-expression))
      expression))

(defun window-specification-keys (spec)
  (append (mapcar #'car (getf spec :order)) (copy-list (getf spec :partition))))

(defun window-input-keys-in-analysis-order (descriptors)
  "Return active keys in analysis order and any remaining CTE output keys.
An unused declaration cannot force an expression below an active window."
  (let ((required (loop for descriptor in descriptors append (window-specification-keys descriptor)))
        (keys nil) (junk nil))
    (loop for spec across (or *select-window-specifications* #())
          do (dolist (key (window-specification-keys spec))
               (cond ((find key required :test #'analyzed-expression-identical-p)
                      (pushnew key keys :test #'analyzed-expression-identical-p))
                     (*cte-definition-analysis-p*
                      (pushnew key junk :test #'analyzed-expression-identical-p)))))
    (dolist (key required)
      (pushnew key keys :test #'analyzed-expression-identical-p))
    (if descriptors
        (values (nreverse keys) (nreverse junk))
        (nreverse junk))))

(defun finalize-query-windows (targets order group-keys scope aggregate-p width)
  ;; C skips window paths without active windows. Shared CTE definitions
  ;; also keep analyzed keys from unused named windows for materialization.
  (when (and (zerop (length *select-window-functions*))
             (not (and *cte-definition-analysis-p* *window-key-targets*)))
    (return-from finalize-query-windows (values order width nil nil)))
  ;; Rewrite grouped inputs, assign shared key slots, then lower window references.
  (let ((keys nil) (used nil) (junk nil))
    ;; C's SQL99 target list evaluates selected expressions before independent
    ;; junk keys. Whole selected keys share a slot; arbitrary subexpressions do not.
    (when (and *cte-definition-analysis-p* *window-key-targets*
               (zerop (length *select-window-functions*)))
      (dolist (target targets)
        (let ((expression (getf target :expr)))
          (unless (or (analyzed-expression-contains-set-p expression :include-single-record t)
                      (find expression keys :test #'analyzed-expression-identical-p))
            (setf keys (append keys (list expression)))))))
    (let ((descriptors (coerce *select-window-functions* 'list)))
      (flet ((normalize (expression)
               (if aggregate-p (rewrite-aggregate-columns expression group-keys scope) expression)))
        (multiple-value-bind (inputs inactive) (window-input-keys-in-analysis-order descriptors)
          (dolist (key inputs)
            (let ((expression (normalize key)))
              (unless (find expression keys :test #'analyzed-expression-identical-p)
                (setf keys (append keys (list expression))))))
          (dolist (key inactive)
            (let* ((expression (normalize key))
                   (slot (position expression targets :key (lambda (item) (getf item :expr))
                                                      :test #'analyzed-expression-identical-p)))
              (cond (slot
                     ;; As in make_sort_input_target, a window sortgroupref
                     ;; keeps this selected expression below a later sort.
                     (setf (getf (nth slot targets) :window-sort-key) t))
                    ((not (or (find expression keys :test #'analyzed-expression-identical-p)
                              (find expression order :key #'car :test #'analyzed-expression-identical-p)))
                     (pushnew expression junk :test #'analyzed-expression-identical-p))))))
        (when aggregate-p
          (dolist (descriptor descriptors)
            (map-window-expressions #'normalize descriptor)))))
    ;; A selected expression used as a key precedes independent junk keys.
    (let ((unselected (length targets)))
      (setf keys
            (stable-sort keys #'< :key
                         (lambda (key)
                           (or (position key targets :key (lambda (item) (getf item :expr))
                                                     :test #'analyzed-expression-identical-p)
                               unselected)))))
    (let ((output-width (+ width (length keys) (length junk))))
      (labels ((key-reference (expression)
                 (let ((position (position expression keys :test #'analyzed-expression-identical-p)))
                   (cond (position
                          (pushnew position used)
                          (inherit-expression-collation
                           (list :col (+ width position 1) :type (expr-type expression)
                                 :typmod (expr-typmod expression)
                                 :window-input-expression expression)
                           (list expression)))
                         ((or (atom expression)
                              (member (first expression) '(:subplan :outer-ref :window-ref)))
                          expression)
                         (t (map-local-expression-operands #'key-reference expression))))))
        (dolist (descriptor (coerce *select-window-functions* 'list))
          (map-window-row-expressions #'key-reference descriptor))
        (dolist (target targets)
          (setf (getf target :expr)
                (lower-window-references (key-reference (getf target :expr)) output-width)))
        (values
         (mapcar (lambda (item)
                   (cons (lower-window-references (key-reference (car item)) output-width)
                         (cdr item)))
                 order)
         output-width
         (if junk (append keys (nreverse junk)) keys)
         (loop for position below (- output-width width) unless (member position used) collect position))))))
