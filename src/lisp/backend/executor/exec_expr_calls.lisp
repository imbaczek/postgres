;;;; Dispatch bound scalar calls, including stored routines and projection-private TOAST operands.

(in-package #:pg)

(defun eval-scalar-builtin (builtin arguments first-argument call)
  (if (and (scalar-builtin-strict-p builtin) (member +null+ arguments))
      +null+
      (let ((evaluator (scalar-builtin-evaluator builtin)))
        (if (consp evaluator)
            (ecase (car evaluator)
              (:typed-first (apply (cdr evaluator) (expr-type first-argument) arguments))
              (:call (funcall (second evaluator) call arguments))
              (:named (apply (second evaluator) arguments)))
            (apply evaluator arguments)))))

(defun scalar-builtin-for-call (name arguments first-argument)
  (let ((candidates (gethash name *scalar-builtin-descriptors*)))
    (if (rest candidates)
        (scalar-builtin-for-evaluation candidates (length arguments) first-argument)
        (first candidates))))

(declaim (ftype function evaluate-stored-scalar-routine))

(defstruct select-stored-routine-cache
  catalog backend database map call signature routine others)

(defvar *select-stored-routine-cache* nil
  "Committed routine lookup cache for one SELECT execution slice.")

(defvar *bound-call-operand-p* nil
  "Report a missing admitted function by OID while evaluating a bound CALL operand.")

(defun require-admitted-stored-routine (call routine &optional snapshot)
  "Keep the bound OID when its stored signature has moved to a new name."
  (let ((oid (getf (cdddr call) :routine-oid)))
    (unless (and routine (= oid (pg-routine-oid routine)))
      (setf routine
            (typecase snapshot
              (catalog-transaction (catalog-transaction-find-by-oid snapshot :routine oid t))
              (hash-table
               (loop for candidate being the hash-values of snapshot
                     when (= oid (pg-routine-oid candidate)) return candidate))
              (t (sql-stored-routine-by-oid oid))))
      (unless routine
        (if (or *use-portal-routine-catalog* *bound-call-operand-p*)
            (ereport "XX000" "cache lookup failed for function ~d" oid)
            (ereport "42883" "function ~a no longer exists with the admitted signature" (second call)))))
    routine))

(defun fill-select-stored-routine-cache (cache call signature)
  "Fill the cache under the writer lock from one immutable published routine map."
  (flet ((resolve ()
           (let* ((database (current-database))
                  (map (or (and *use-portal-routine-catalog* (backend-portal-routine-catalog *backend*))
                           (database-routines database)))
                  (routine (require-admitted-stored-routine call (gethash signature map) map))
                  (same-map-p (and (eq map (select-stored-routine-cache-map cache))
                                   (eq *backend* (select-stored-routine-cache-backend cache))
                                   (eq *catalog* (select-stored-routine-cache-catalog cache)))))
             (unless same-map-p
               (setf (select-stored-routine-cache-others cache) nil))
             (let ((previous (select-stored-routine-cache-call cache)))
               (when (and same-map-p previous (not (eq previous call)))
                 (let ((others (or (select-stored-routine-cache-others cache)
                                   (setf (select-stored-routine-cache-others cache)
                                         (make-hash-table :test #'eq)))))
                   ;; Nested SQL evaluation can analyze a fresh call per input row.
                   (when (>= (hash-table-count others) 8)
                     (clrhash others))
                   (setf (gethash previous others)
                         (cons (select-stored-routine-cache-signature cache)
                               (select-stored-routine-cache-routine cache))))))
             (setf (select-stored-routine-cache-catalog cache) *catalog*
                   (select-stored-routine-cache-backend cache) *backend*
                   (select-stored-routine-cache-database cache) database
                   (select-stored-routine-cache-map cache) map
                   (select-stored-routine-cache-call cache) call
                   (select-stored-routine-cache-signature cache) signature
                   (select-stored-routine-cache-routine cache) routine)
             routine)))
    (with-write-lock-if-needed
      (resolve))))

(defun lookup-stored-routine-for-call (call &optional (signature (getf (cdddr call) :routine-signature)))
  "Resolve the admitted signature without accepting a drop/recreate under the same name."
  (let ((inlined (getf (cdddr call) :portal-inline-routine)))
    (when inlined (return-from lookup-stored-routine-for-call inlined)))
  (when (and *use-portal-routine-catalog*
             (backend-portal-routine-accept-pending-p *backend*))
    (accept-relation-catalog-changes))
  (let ((oid (getf (cdddr call) :bootstrap-routine-oid)))
    (when oid
      (return-from lookup-stored-routine-for-call
        (require-admitted-stored-routine call (sql-stored-routine-by-oid oid)))))
  (let* ((cache *select-stored-routine-cache*)
         (transaction (backend-catalog-transaction *backend*))
         (private-entry (when (and *use-portal-routine-catalog* transaction)
                          (gethash (cons :routine signature)
                                   (catalog-transaction-names transaction)))))
    (cond
      (private-entry
       (require-admitted-stored-routine call (catalog-transaction-entry-object private-entry) transaction))
      ((or (null cache) (and transaction (not *use-portal-routine-catalog*)))
       (require-admitted-stored-routine call (visible-stored-routine signature)))
      (t
       (when (eq cache :empty)
         (setf cache (make-select-stored-routine-cache) *select-stored-routine-cache* cache))
       (when (and (eq *backend* (select-stored-routine-cache-backend cache))
                  (eq *catalog* (select-stored-routine-cache-catalog cache))
                  (eq (select-stored-routine-cache-map cache)
                      (or (and *use-portal-routine-catalog* (backend-portal-routine-catalog *backend*))
                          (database-routines (select-stored-routine-cache-database cache)))))
         (when (and (eq call (select-stored-routine-cache-call cache))
                    (eq signature (select-stored-routine-cache-signature cache)))
           (return-from lookup-stored-routine-for-call (select-stored-routine-cache-routine cache)))
         (let* ((others (select-stored-routine-cache-others cache))
                (entry (and others (gethash call others))))
           (when (and entry (eq signature (car entry)))
             (return-from lookup-stored-routine-for-call (cdr entry)))))
       (fill-select-stored-routine-cache cache call signature)))))

(defvar *routine-default-expansion-depth* 0)

(defun eval-deferred-routine-defaults (call environment)
  "Evaluate omitted operands using the current descriptor of the bound callee."
  (when (>= *routine-default-expansion-depth* 64)
    (ereport "54001" "SQL routine default expansion depth limit exceeded"))
  (let* ((*routine-default-expansion-depth* (1+ *routine-default-expansion-depth*))
         (routine (lookup-stored-routine-for-call call))
         (arguments
           (loop for argument in (third call)
                 for type in (pg-routine-argument-types routine)
                 for default in (pg-routine-argument-defaults routine)
                 collect (eval-expr
                          (or argument
                              (when default
                                (coerce-common-expression
                                 (analyze-routine-argument-default default) type))
                              (ereport "42883" "function ~a no longer has the admitted default"
                                       (pg-routine-name routine)))
                          environment))))
    (evaluate-stored-scalar-routine routine arguments
                                    (getf (cdddr call) :routine-input-collation))))

(defun executable-native-builtin (name arguments first-argument call)
  "Use the analyzed signature. Unary operators and syntax such as GREATEST
can reach the evaluator without a catalog signature and need input lookup."
  (let ((signature (getf (cdddr call) :builtin-argument-types :unbound)))
    (if (eq signature :unbound)
        (scalar-builtin-for-call name arguments first-argument)
        (find-scalar-builtin-signature name signature))))

(defun default-strict-function-p (call)
  "Use the selected native descriptor's strictness when folding a demanded default."
  (let ((name (second call))
        (arguments (third call)))
    (cond
      ;; Stored defaults historically fold NULL for these commands.
      ((member name '("pg_cancel_backend" "pg_terminate_backend") :test #'string=) t)
      (t
       (let ((builtin (executable-native-builtin name arguments (first arguments) call)))
         (and builtin (scalar-builtin-strict-p builtin)))))))

(defun eval-index-inline-routine (call environment binding)
  "Skip unused index arguments while retaining the exact runtime routine identity."
  (let* ((routine (lookup-stored-routine-for-call call))
         (omitted (or (current-index-inline-mask routine call binding)
                      (ereport "42P17" "function ~s no longer supports its index expression"
                               (pg-routine-name routine))))
         (arguments (loop for expression in (third call) for slot from 0
                          collect (if (logbitp slot omitted) +null+
                                      (eval-expr expression environment)))))
    (evaluate-stored-scalar-routine routine arguments (getf (cdddr call) :routine-input-collation) t)))

(defun eval-func (name args &optional first-argument call)
  (let ((signature (and call (getf (cdddr call) :routine-signature))))
    (when signature
      (let ((evaluate (getf (cdddr call) :bootstrap-inline-evaluator)))
        (when evaluate (return-from eval-func (funcall evaluate args))))
      (when (and (getf (cdddr call) :bootstrap-fixed-p)
                 (not (getf (cdddr call) :portal-inline-routine)))
        (return-from eval-func
          (eval-scalar-builtin (sql-native-procedure-by-oid (getf (cdddr call) :bootstrap-routine-oid))
                               args first-argument call)))
      (return-from eval-func
        (evaluate-stored-scalar-routine (lookup-stored-routine-for-call call signature) args
                                        (getf (cdddr call) :routine-input-collation)
                                        (getf (cdddr call) :portal-inline-routine)
                                        (routine-call-record-fields (cdddr call))))))
  (let ((builtin (executable-native-builtin name args first-argument call)))
    (if builtin
        (eval-scalar-builtin builtin args first-argument call)
        (ereport "42883" "function ~a(...) does not exist" name))))

(defvar *toast-slice-current* nil)

(defun eval-toast-substring (arguments context type)
  "Evaluate a selected external bytea or text substring at its projection position."
  (let ((bounds (mapcar (lambda (argument) (eval-expr argument nil)) (rest arguments))))
    (when (member +null+ bounds)
      ;; Full text materialization validated UTF-8 even when a bound was NULL.
      (when (eq type :text)
        (destructuring-bind (toast pointer snapshot environment) context
          (declare (ignore environment))
          (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
          (toast-fetch-text-slice toast pointer snapshot 0 0
                                  :index-reader #'select-toast-index-reader)))
      (return-from eval-toast-substring +null+))
    (when (and (eq type :text) (rest bounds) (minusp (second bounds)))
      ;; Preserve full-materialization error ordering for corrupt text.
      (destructuring-bind (toast pointer snapshot environment) context
        (declare (ignore environment))
        (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
        (toast-fetch-text-slice toast pointer snapshot 0 0
                                :index-reader #'select-toast-index-reader)))
    (multiple-value-bind (offset count)
        (sql-substring-range (first bounds) (second bounds) (not (null (rest bounds))))
      (destructuring-bind (toast pointer snapshot environment) context
        (declare (ignore environment))
        (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
        (if (eq type :bytea)
            (toast-fetch-value-slice toast pointer snapshot offset (or count #x40000000)
                                     :index-reader #'select-toast-index-reader)
            (toast-fetch-text-slice toast pointer snapshot offset count
                                    :index-reader #'select-toast-index-reader))))))

(defun eval-toast-length (mode context)
  "Evaluate a direct external length projection without materializing the value."
  (destructuring-bind (toast pointer snapshot environment) context
    (declare (ignore environment))
    (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
    (ecase mode
      (:octets (toast-raw-value-size toast pointer snapshot))
      (:characters (toast-map-text-characters toast pointer snapshot nil
                                              :index-reader #'select-toast-index-reader)))))

(defun eval-native-concat-length (argument env mode type)
  "Count native text or bytea concatenation without materializing the result when possible."
  (sql-strict-let ((left (eval-expr (second argument) env))
                   (right (eval-expr (third argument) env)))
    (native-concat-length left right mode type)))

(declaim (inline eval-function-expression))

(defun eval-function-expression (expr env)
  "Evaluate a bound scalar call, including scan-private TOAST operands."
  (let ((binding (getf (cdddr expr) :index-inline-omitted)))
    (when binding
      (return-from eval-function-expression (eval-index-inline-routine expr env binding))))
  (when (getf (cdddr expr) :deferred-routine-defaults)
    (return-from eval-function-expression (eval-deferred-routine-defaults expr env)))
  (let ((slice (assoc expr *toast-slice-current* :test #'eq)))
    (when (and slice (eq env (fourth (cdr slice))))
      (let ((mode (toast-length-mode expr)))
        (return-from eval-function-expression
          (if mode
              (eval-toast-length mode (cdr slice))
              (eval-toast-substring (third expr) (cdr slice) (expr-type expr)))))))
  (unless *statement-statistics-store*
    (let ((evaluate (getf (cdddr expr) :portal-unary-routine-evaluator)))
      (when evaluate
        (return-from eval-function-expression (funcall evaluate (eval-expr (first (third expr)) env))))))
  ;; Exact native length bindings need neither an argument list nor a
  ;; catalog lookup. Keep external TOAST slices on the path above.
  (multiple-value-bind (mode argument) (native-length-input expr)
    (when mode
      (return-from eval-function-expression
        (let ((concat-type (when (eq (first argument) :concat) (expr-type argument)))
              (measure (when (and (eq (first argument) :func) (not *statement-statistics-store*))
                         (let ((options (cdddr argument)))
                           (unless (or (getf options :index-inline-omitted)
                                       (getf options :deferred-routine-defaults))
                             (getf options :portal-unary-routine-length-evaluator))))))
          (cond (measure (funcall measure (eval-expr (first (third argument)) env) mode))
                ((member concat-type '(:text :bytea))
                 (eval-native-concat-length argument env mode concat-type))
                (t (native-length-inline-value (eval-expr argument env) mode)))))))
  (let* ((unused (getf (cdddr expr) :portal-inline-unused-arguments))
         (arguments
           (if unused
               (loop for argument in (third expr) for index from 0
                     collect (if (logbitp index unused) +null+ (eval-expr argument env)))
               (mapcar (lambda (argument) (eval-expr argument env)) (third expr)))))
    (eval-func (second expr) arguments (first (third expr)) expr)))
