;;;; Saved scalar and aggregate call identities, volatility checks and aggregate input scope.

(in-package #:pg)

(defun reject-scalar-call-aggregate-decorations (expr)
  "Report aggregate-only syntax after resolving a scalar call."
  (let* ((options (cdddr expr))
         (decoration (cond ((getf options :call-distinct) "DISTINCT")
                           ((getf options :call-order) "ORDER BY")
                           ((getf options :call-filter) "FILTER")
                           ((getf options :call-star) "(*)"))))
    (when decoration
      (let* ((schema (getf options :schema))
             (name (second expr))
             (call-name (if schema (format nil "~a.~a" schema name) name)))
        (ereport "42809" "~a specified, but ~a is not an aggregate function"
                 (if (getf options :call-star) (format nil "~a(*)" call-name) decoration)
                 call-name)))
    (when (getf options :null-treatment)
      (let ((schema (getf options :schema))
            (name (second expr)))
        (ereport "42809" "RESPECT/IGNORE NULLS specified, but ~a is not a window function"
                 (if schema (format nil "~a.~a" schema name) name))))))

(defparameter +hypothetical-aggregate-kinds+
  '(("rank" . :hypothetical-rank)
    ("dense_rank" . :hypothetical-dense-rank)
    ("percent_rank" . :hypothetical-percent-rank)
    ("cume_dist" . :hypothetical-cume-dist))
  "Keep hypothetical transitions distinct from the same-named window routines.")

(defun hypothetical-aggregate-kind-p (kind)
  (rassoc kind +hypothetical-aggregate-kinds+))

(defun hypothetical-aggregate-kind-for-name (name)
  (cdr (assoc name +hypothetical-aggregate-kinds+ :test #'equal)))

(defun record-prepared-routine-selection (expr winner)
  "Track selected routines, including fixed calls expanded from a stored view."
  (when (and *prepared-routine-bindings* winner)
    (let* ((state *prepared-routine-bindings*)
           (calls (or (prepared-routine-bindings-calls state)
                      (setf (prepared-routine-bindings-calls state)
                            (make-hash-table :test #'eq)))))
      (setf (gethash expr calls) winner))))

(defun view-call-site-binding (expr)
  (getf (cdddr expr) :view-routine-binding))

(defun pack-raw-view-variadic-tail (operands fixed-count array-type)
  "Keep a saved positional tail as one explicitly typed array operand."
  (append (subseq operands 0 fixed-count)
          (list (list :cast (list :array-literal (nthcdr fixed-count operands)) array-type -1))))

(defun record-view-routine-array-tail (expr properties)
  "Remember positional array packing before storing a bound call's syntax."
  (when (and *view-routine-array-tails*
             (not (getf (cdddr expr) :variadic))
             (not (find :named-arg (third expr) :key #'first)))
    (let* ((signature (getf properties :routine-signature))
           (types (or (third signature) (getf properties :builtin-argument-types)))
           (array-type (car (last types)))
           (arity (length (third expr)))
           (formal-count (length types)))
      (when (and array-type (sql-array-element-type array-type) (>= arity formal-count))
        (cond ((getf properties :variadic)
               (setf (gethash expr *view-routine-array-tails*)
                     (cons (1- formal-count) array-type)))
              ((and signature (= arity formal-count))
               ;; An ordinary stored array slot may become variadic under
               ;; the same OID. Keep the saved array as one operand.
               (setf (gethash expr *view-routine-array-tails*) :explicit)))))))

(defun record-view-call-site-binding (expr identity &optional properties)
  "Keep a scalar winner's argument packing with its identity, including when
a stored scalar wins overload resolution against an aggregate. A replacement
can change VARIADIC without changing the routine's OID or argument types."
  (when (and *view-routine-bindings* (null (view-call-site-binding expr)))
    (when properties (record-view-routine-array-tail expr properties))
    (setf (gethash expr *view-routine-bindings*) identity)))

(defun array-aggregate-element-type (type)
  "Return the element type of an array or a catalog vector accepted by ARRAY_AGG."
  (or (sql-array-element-type type)
      (case type (:int2vector :int2) (:oidvector :oid))))

(defmacro with-select-frame-property ((frame key value) &body body)
  "Temporarily set (GETF FRAME KEY) to VALUE when FRAME is non-nil."
  (let ((saved (gensym "SAVED"))
        (f (gensym "FRAME"))
        (k (gensym "KEY")))
    `(let* ((,f ,frame)
            (,k ,key)
            (,saved (and ,f (getf ,f ,k))))
       (unwind-protect
            (progn
              (when ,f (setf (getf ,f ,k) ,value))
              ,@body)
         (when ,f (setf (getf ,f ,k) ,saved))))))

(defun analyze-aggregate-filter (raw scope)
  "Analyze a Boolean FILTER at the aggregate call's syntactic query level."
  (let ((predicate (getf (cdddr raw) :call-filter))
        (frame *select-analysis-frame*)
        (*select-set-functions-allowed-p* nil))
    (when predicate
      (with-select-frame-property (frame :kind :filter)
        (analyze-boolean-operand predicate scope "FILTER")))))

(defun native-aggregate-window-binding (raw)
  "Read the native identity already assigned to a saved or prepared call."
  (or (view-call-site-binding raw)
      (and *prepared-routine-bindings*
           (let ((calls (prepared-routine-bindings-calls *prepared-routine-bindings*)))
             (when calls (gethash raw calls))))))

(defun native-aggregate-window-name-visible-p (raw &optional prokind)
  "Resolve the namespace before classifying a fresh aggregate or window call."
  (let ((schema (getf (cdddr raw) :schema))
        (binding (native-aggregate-window-binding raw)))
    (cond ((and (consp binding) (eq (first binding) :native-aggregate-window))
           (or (null prokind)
               (eql prokind (sql-native-procedure-kind (second binding)))))
          ((or (native-scalar-call-binding-p binding)
               (pg-routine-p binding)
               (and (consp binding) (integerp (first binding)))) nil)
          ((and (or (eq binding :native) (not (native-call-namespace-overrides-p)))
                (member schema '(nil "pg_catalog") :test #'equal)) t)
          (t (let ((name (second raw))
                   (schemas (if schema (list schema) (effective-sql-search-path))))
               (some (lambda (descriptor)
                       (and (or (null prokind) (eql prokind (native-implementation-prokind descriptor)))
                            (member (native-implementation-schema descriptor) schemas :test #'equal)))
                     (native-aggregate-window-catalog-candidates name)))))))

(defparameter +ordinary-aggregate-kinds+
  '(("array_agg" . :array-agg) ("json_agg" . :json-agg) ("string_agg" . :string-agg)
    ("sum" . :sum) ("min" . :min) ("max" . :max) ("avg" . :avg)
    ("bool_and" . :bool-and) ("bool_or" . :bool-or) ("every" . :every))
  "One-to-one names for call resolution and view deparsing. COUNT has two kinds.")

(defun aggregate-call-kind-for-name (canonical-name arguments within-group-p)
  "Identify the execution family of an aggregate by its canonical catalog name."
  (cond ((equal canonical-name "count") (if arguments :count-expr :count))
        (within-group-p
         (or (cdr (assoc canonical-name '(("mode" . :mode) ("percentile_disc" . :percentile-disc)
                                          ("percentile_cont" . :percentile-cont))
                         :test #'equal))
             (cdr (assoc canonical-name +hypothetical-aggregate-kinds+ :test #'equal))))
        (t (cdr (assoc canonical-name +ordinary-aggregate-kinds+ :test #'equal)))))

(defun raw-aggregate-kind (form)
  (cond ((and (consp form) (eq (first form) :count-star)) :count)
        ((and (consp form) (eq (first form) :func))
         (let ((kind (aggregate-call-kind-for-name (second form) (third form)
                                                   (getf (cdddr form) :call-within-group))))
           (when (and kind (native-aggregate-window-name-visible-p form #\a)) kind)))))

(defun aggregate-window-call-name (kind)
  "Return the catalog name of a grouped or window-plan call."
  (let ((entry (or (rassoc kind +ordinary-aggregate-kinds+) (hypothetical-aggregate-kind-p kind))))
    (when entry (return-from aggregate-window-call-name (car entry))))
  (ecase kind
    ((:count :count-expr) "count")
    (:mode "mode")
    (:percentile-disc "percentile_disc")
    (:percentile-cont "percentile_cont")
    (:row-number "row_number")
    (:rank "rank")
    (:dense-rank "dense_rank")
    (:percent-rank "percent_rank")
    (:cume-dist "cume_dist")
    (:ntile "ntile")
    (:lead "lead")
    (:lag "lag")
    (:first-value "first_value")
    (:last-value "last_value")
    (:nth-value "nth_value")))

(defun aggregate-window-call-arguments (kind input)
  (case kind
    ((:count :row-number :rank :dense-rank :percent-rank :cume-dist) nil)
    (:string-agg (second input))
    ((:lead :lag :first-value :last-value :nth-value) input)
    (otherwise (list input))))

(defun aggregate-window-input-signature (kind input &optional direct-args)
  "Return the catalog signature chosen for the analyzed transition input."
  (case kind
    (:count-expr '(:any))
    ((:json-agg :mode) '(:anyelement))
    (:percentile-disc (list (expr-type (first direct-args)) :anyelement))
    (:percentile-cont (list (expr-type (first direct-args)) (expr-type input)))
    ((:hypothetical-rank :hypothetical-dense-rank :hypothetical-percent-rank :hypothetical-cume-dist)
     '(:variadic-any))
    (:array-agg (if (array-aggregate-element-type (expr-type input))
                    '(:anyarray)
                    '(:anynonarray)))
    ((:min :max) (list (if (member (expr-type input) '(:varchar :name)) :text (expr-type input))))
    ((:count :row-number :rank :dense-rank :percent-rank :cume-dist) nil)
    (:string-agg (mapcar #'expr-type (second input)))
    ((:lead :lag :first-value :last-value :nth-value) (case (length input)
                                                        (1 '(:anyelement))
                                                        (2 '(:anyelement :int4))
                                                        (3 '(:anycompatible :int4 :anycompatible))))
    (otherwise (list (expr-type input)))))

(defun record-aggregate-window-call (raw kind input &optional direct-args selected-oid)
  "Retain the canonical native OID for saved and prepared calls."
  (let* ((name (aggregate-window-call-name kind))
         (oid (or selected-oid
                  (third (native-procedure-entry name
                                                 (aggregate-window-input-signature kind input direct-args)))))
         (saved (native-aggregate-window-binding raw)))
    (unless oid
      (ereport "XX000" "cache lookup failed for native aggregate or window function ~a" name))
    (when (and (consp saved) (eq (first saved) :native-aggregate-window)
               (not (eql oid (second saved))))
      (ereport "XX000" "saved aggregate or window function ~a changed identity" name))
    (when (and (native-call-namespace-overrides-p) (not (native-call-binding-p saved)))
      (let* ((schema (getf (cdddr raw) :schema))
             (raw-name (if (eq (first raw) :func) (second raw) name))
             (namespace (sql-regnamespace-output (sql-native-routine-namespace-oid oid))))
        (unless (and (equal raw-name (sql-native-routine-visible-name oid name))
                     (member namespace (if schema (list schema) (effective-sql-search-path)) :test #'equal))
          (ereport "42883" "function ~@[~a.~]~a(~a) does not exist"
                   schema raw-name (call-signature (aggregate-window-call-arguments kind input))))))
    (when (and (eq (first raw) :func) (or *prepared-routine-bindings* *view-routine-bindings*))
      (let ((identity (list :native-aggregate-window oid)))
        (record-prepared-routine-selection raw identity)
        (record-view-call-site-binding raw identity)))
    oid))

(defun aggregate-call-candidates (name arity)
  "Return the native signatures that compete with stored scalar overloads."
  (loop for descriptor in +native-aggregate-window-descriptors+
        when (and (string= name (scalar-builtin-name descriptor))
                  (= arity (length (scalar-builtin-argument-types descriptor))))
          collect descriptor))

(defun native-aggregate-window-catalog-candidates (name &optional arity)
  "Return canonical aggregate and window descriptors for a visible catalog name."
  (loop for (canonical-name types) in (visible-native-procedure-entries name)
        for descriptor = (when (or (null arity) (= arity (length types)))
                           (find-native-aggregate-window-descriptor canonical-name types))
        when descriptor collect descriptor))

(defun visible-native-aggregate-window-candidates (raw name arity)
  "Select fresh candidates by catalog identity or retain the previously bound OID."
  (let ((binding (native-aggregate-window-binding raw)))
    (cond
      ((and (consp binding) (eq (first binding) :native-aggregate-window))
       (multiple-value-bind (native metadata) (sql-native-procedure-by-oid (second binding))
         (when (and native (= arity (length (second metadata))))
           (list native))))
      ((eq binding :native) (aggregate-call-candidates name arity))
      (t
       (let* ((visible-name (if (eq (first raw) :func) (second raw) name))
              (candidates
                (if (native-call-namespace-overrides-p)
                    (native-aggregate-window-catalog-candidates visible-name arity)
                    (aggregate-call-candidates name arity))))
         (visible-native-call-candidates candidates (getf (cdddr raw) :schema)))))))

(defun scalar-builtin-family-volatility (name)
  "Return the most restrictive known volatility and whether NAME is registered.
An unclassified overload prevents folding and sharing. A volatile overload
still requires deferred sort projection."
  (let ((builtins (gethash name *scalar-builtin-descriptors*))
        (volatility :immutable))
    (unless builtins (return-from scalar-builtin-family-volatility (values nil nil)))
    (dolist (builtin builtins (values volatility t))
      (ecase (scalar-builtin-volatility builtin)
        (:volatile (return (values :volatile t)))
        ((nil) (setf volatility nil))
        (:stable (when volatility (setf volatility :stable)))
        (:immutable)))))

(defun analyzed-native-call-volatility (call)
  "Use exact native metadata when available. Syntax without a signature
needs the most restrictive volatility of its possible implementations."
  (let ((name (second call))
        (signature (getf (cdddr call) :builtin-argument-types :unbound)))
    (unless (getf (cdddr call) :routine-signature)
      (if (eq signature :unbound)
          (scalar-builtin-family-volatility name)
          (let ((builtin (find-scalar-builtin-signature name signature)))
            (and builtin (scalar-builtin-volatility builtin)))))))

(defun analyzed-function-volatile-p (call)
  "Treat stored and unclassified calls as volatile for planner transformations.
Routine replacement preserves the OID but can change volatility."
  (or (getf (cdddr call) :routine-oid)
      (not (member (scalar-builtin-family-volatility (second call)) '(:immutable :stable)))))

(defun analyzed-expression-volatile-p (form &key except-nextval)
  "Only known stable or immutable builtins may share an aggregate transition.
COPY can also batch a builtin nextval default. Still walk its arguments and
treat a user routine of the same name as volatile."
  (some-local-plan-expression
   (lambda (node walk)
     (declare (ignore walk))
     (or (eq (first node) :subplan)
         (and (eq (first node) :func)
              (not (and except-nextval (equal (second node) "nextval")
                        (not (getf (cdddr node) :routine-oid))))
              (analyzed-function-volatile-p node))))
   form))
