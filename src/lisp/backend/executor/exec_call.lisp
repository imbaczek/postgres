;;;; Stored procedure resolution and CALL output bindings.

(in-package #:pg)

;; A procedure body can itself issue CALL. Execution follows PL/pgSQL.
(declaim (ftype (function (t &optional t t t t) *) invoke-call-statement))

(defun procedure-call-candidate (routine)
  "Present all formal slots to CALL lookup while leaving catalog identity input-only."
  (if (pg-routine-parameter-modes routine)
      (let ((candidate (copy-pg-routine routine))
            (declarations (procedure-parameter-declarations routine)))
        (setf (pg-routine-argument-names candidate) (mapcar #'first declarations)
              (pg-routine-argument-types candidate) (mapcar #'second declarations)
              (pg-routine-argument-defaults candidate) (mapcar #'fourth declarations))
        candidate)
      routine))

(defun bind-procedure-call-arguments (call routine)
  "Keep catalog identity and inputs, returning writable static PL/pgSQL outputs separately."
  (if (pg-routine-parameter-modes routine)
      (let ((inputs nil) (output-variables nil))
        (loop for expression in (third call)
              for (name nil mode) in (procedure-parameter-declarations routine)
              for position from 1
              do (unless (eq mode :out) (push expression inputs))
                 (when (and *plpgsql-call-destinations* (member mode '(:out :inout)))
                   (let ((variable (plpgsql-call-destination expression)))
                     (unless variable
                       (if name
                           (ereport "42601" "procedure parameter \"~a\" is an output parameter but corresponding argument is not writable" name)
                           (ereport "42601" "procedure parameter ~d is an output parameter but corresponding argument is not writable" position)))
                     (when (plpgsql-variable-constant-p variable)
                       (ereport "22005" "variable \"~a\" is declared CONSTANT" (plpgsql-variable-name variable)))
                     (push variable output-variables))))
        (setf (third call) (nreverse inputs)
              (getf (cdddr call) :routine-signature) (pg-routine-signature routine))
        (values call (nreverse output-variables)))
      call))

(defun analyze-call-statement (ast &optional bound-routine)
  "Bind arguments in the caller's scope and resolve the selected routine before checking its kind."
  (let* ((*analyzing-call-arguments-p* t)
         (*select-sublinks-allowed-p* nil)
         (*select-set-functions-allowed-p* nil)
         (*select-aggregate-analysis* nil)
         (*select-window-functions* nil)
         (reference (getf ast :name))
         (name (sql-relation-base-name reference))
         (schema (when (sql-relation-name-p reference) (sql-relation-name-schema reference)))
         (arguments (getf ast :arguments))
         (arity (length arguments))
         (stored (if bound-routine (list bound-routine) (stored-routine-candidates name schema arity t)))
         (outputs-p (some #'pg-routine-parameter-modes stored))
         (candidates (if outputs-p (mapcar #'procedure-call-candidate stored) stored))
         (variadic (getf ast :variadic))
         (options (list :schema schema :procedure-call t :variadic variadic))
         (native (visible-native-call-candidates
                  (append (visible-native-scalar-family name *scalar-builtin-descriptors*)
                          (if (native-call-namespace-overrides-p)
                              (native-aggregate-window-catalog-candidates name arity)
                              (aggregate-call-candidates name arity)))
                  schema))
         (native-defaults (visible-native-call-candidates
                           (visible-native-scalar-family name *native-default-call-candidates*) schema)))
    (when (> arity +max-routine-input-arguments+)
      (check-function-call-arity (list :func name arguments) nil))
    (when (and schema (not (sql-namespace-oid schema)))
      (ereport "3F000" "schema ~s does not exist" schema))
    (let ((call
            (cond
              (bound-routine (analyze-stored-routine-call name arguments nil candidates options))
              ((some (lambda (argument) (eq (first argument) :named-arg)) arguments)
               (rank-mixed-named-routines name arguments nil candidates native options))
              ((or native native-defaults)
               (let ((signatures (positional-native-overload-signatures
                                  (append native native-defaults) arity variadic)))
                 (multiple-value-bind (visible-stored visible-native)
                     (visible-positional-routine-overloads candidates (mapcar #'car signatures)
                                                           arity schema variadic)
                   (rank-mixed-positional-routines name arguments nil visible-stored visible-native options))))
              (t (analyze-stored-routine-call name arguments nil candidates options)))))
      (if outputs-p
          (let ((routine (find (getf (cdddr call) :routine-oid) stored :key #'pg-routine-oid)))
            (multiple-value-bind (call output-variables) (bind-procedure-call-arguments call routine)
              (values call output-variables routine)))
          call))))

(defun prepare-call-statement (ast &optional static-plpgsql-p)
  "Keep admitted routine bindings across unrelated overload additions."
  (with-write-lock
    (refresh-prepared-routine-bindings)
    (let* ((calls (when *prepared-routine-bindings*
                    (prepared-routine-bindings-calls *prepared-routine-bindings*)))
           (bound (and calls (gethash ast calls)))
           (*plpgsql-call-destinations* (when static-plpgsql-p (make-hash-table :test #'eq))))
      (multiple-value-bind (call output-variables) (analyze-call-statement ast bound)
        (when (and *prepared-routine-bindings* (not bound))
          (record-prepared-routine-selection ast (lookup-stored-routine-for-call call)))
        (values call output-variables)))))

(defvar *call-result-format-codes* nil)
(defvar *call-result-column-check* nil)

(defvar *call-suspend-result-p* nil)

(defun procedure-result-targets (fields)
  (loop for (name type) in fields for index from 1
        collect (list :name (or name (format nil "column~d" index))
                      :type type :typmod -1 :table-oid 0 :attnum 0)))
