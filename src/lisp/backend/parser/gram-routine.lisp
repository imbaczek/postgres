;;;; CREATE, ALTER and DROP signatures and bodies for functions and procedures.

(in-package #:pg)

(defun parse-routine-type (p)
  "Read a routine signature's expression type; PostgreSQL discards its typmod."
  (values (parse-cast-type p)))

(defun parse-routine-output-type (p)
  "Read an OUT type, including the catalog tree type used in native record signatures."
  (let* ((position (sql-parser-pos p))
         (name (when (eq (pkind p) :ident) (pident p))))
    (when (and (equal name "pg_catalog") (match-punct p #\.))
      (setf name (pident p)))
    (if (equal name "pg_node_tree")
        :pg-node-tree
        (progn
          (setf (sql-parser-pos p) position)
          (parse-routine-type p)))))

(defun parse-routine-parameter-mode (p)
  (cond ((match-kw p "in") (if (match-kw p "out") :inout :in))
        ((match-kw p "out") :out)
        ((match-kw p "inout") :inout)
        ((match-kw p "variadic") :variadic)))

(defun parse-routine-parameter (p reference-p type-reader &optional missing-ok aggregate-p)
  "Read a parameter type, with an optional name and mode."
  (let* ((mode (parse-routine-parameter-mode p))
         (start (sql-parser-pos p))
         (type-start start)
         (type (handler-case (funcall (cond (reference-p type-reader)
                                            ((eq mode :variadic) #'read-routine-signature-type)
                                            ((eq mode :out) #'parse-routine-output-type)
                                            (t type-reader))
                                      p)
                 (pg-error (condition)
                   (when (and missing-ok
                              (or (punct-p p #\,) (punct-p p #\)))
                              (not (string= (pg-error-sqlstate condition) "42601")))
                     (error condition))
                   nil)))
         (name nil))
    (unless (and type
                 (or (punct-p p #\,) (punct-p p #\))
                     (kw-p p "default") (op-p p "=")
                     (and aggregate-p (kw-p p "order"))))
      (setf (sql-parser-pos p) start
            name (pident p)
            mode (or mode (parse-routine-parameter-mode p))
            type-start (sql-parser-pos p)
            type (funcall (cond (reference-p type-reader)
                                ((eq mode :variadic) #'read-routine-signature-type)
                                ((eq mode :out) #'parse-routine-output-type)
                                (t type-reader))
                          p)))
    (values (list name type (when (and (not reference-p)
                                       (or (match-kw p "default") (match-op p "=")))
                              (parse-expr p)))
            mode type-start)))

(defun routine-reference-type-name (p start type)
  "Render an admitted TypeName as PostgreSQL does in missing routine notices."
  (let* ((tokens (sql-parser-tokens p))
         (name (token-value (svref tokens start)))
         (qualified-p (equal (token-value (svref tokens (1+ start))) "."))
         (element-type (sql-array-element-type type)))
    (with-output-to-string (stream)
      (cond
        ((and (not qualified-p) (not (token-quoted-p (svref tokens start)))
              (member name '("int" "integer" "smallint" "bigint" "boolean"
                             "real" "float" "double" "numeric" "decimal"
                             "time" "timestamp" "interval" "bit" "varchar" "json"
                             "char" "character" "nchar" "national")
                      :test #'string=))
         (format stream "pg_catalog.~a" (sql-type-catalog-name (or element-type type))))
        (t
         (write-string name stream)
         (loop for i from (1+ start) below (sql-parser-pos p) by 2
               while (equal (token-value (svref tokens i)) ".")
               do (format stream ".~a" (token-value (svref tokens (1+ i)))))))
      (when element-type (write-string "[]" stream)))))

(defun parse-routine-parameters (p &key reference-p drop-p notice-type-names-p)
  "Read declarations or reference inputs, optionally retaining notice spellings."
  (let ((type-reader (cond (drop-p #'parse-drop-signature-argument-type)
                           (reference-p #'parse-regprocedure-argument-type)
                           (t #'parse-routine-type))))
    (with-parens (p)
      (unless (punct-p p #\))
        (loop with parameters
              with notice-type-names
              with modes
              with marked-p
              do (multiple-value-bind (parameter mode type-start)
                     (parse-routine-parameter p reference-p type-reader drop-p)
                   (when (and reference-p mode) (setf marked-p t))
                   (unless (and reference-p (eq mode :out))
                     (push parameter parameters)
                     (unless reference-p (push (or mode :in) modes))
                     (when notice-type-names-p
                       (push (unless (drop-argument-type-issue-p (second parameter))
                               (routine-reference-type-name p type-start (second parameter)))
                             notice-type-names))))
              while (match-punct p #\,)
              finally (return (values (nreverse parameters) (nreverse notice-type-names)
                                      (when (find-if (lambda (mode) (not (eq mode :in))) modes)
                                        (nreverse modes))
                                      marked-p)))))))

(defun parse-routine-option (p)
  (cond ((match-kw p "as") (values :source (parse-string-literal p)))
        ((match-kw p "language")
         (values :language (if (eq (pkind p) :string) (parse-string-literal p) (pident p))))
        ((match-kw p "strict") (values :strict t))
        ((match-kw p "returns")
         (expect-kw p "null")
         (expect-kw p "on")
         (expect-kw p "null")
         (expect-kw p "input")
         (values :strict t))
        ((match-kw p "called")
         (expect-kw p "on")
         (expect-kw p "null")
         (expect-kw p "input")
         (values :strict nil))
        ((match-kw p "immutable") (values :volatility :immutable))
        ((match-kw p "stable") (values :volatility :stable))
        ((match-kw p "volatile") (values :volatility :volatile))
        ((match-kw p "leakproof") (values :leakproof t))
        ((match-kw p "not")
         (expect-kw p "leakproof")
         (values :leakproof nil))
        ((match-kw p "parallel")
         (values :parallel (pident p)))
        ((match-kw p "cost") (values :cost (parse-signed-row-count-literal p)))
        ((match-kw p "rows") (values :rows (parse-signed-row-count-literal p)))
        (t (syntax-error p "expected a function option"))))

(defvar *sql-atomic-body-depth* 0
  "Recursion depth of SQL-standard atomic routine bodies in the current parse.")

(defun parse-sql-routine-body (p)
  "Distinguish a RETURN expression from a possibly empty atomic statement list."
  (if (match-kw p "return")
      (list :return (parse-expr p))
      (let ((*sql-atomic-body-depth* (1+ *sql-atomic-body-depth*)))
        (when (> *sql-atomic-body-depth* 64)
          (ereport "54001" "SQL routine body nesting is too deep"))
        (expect-kw p "begin")
        (expect-kw p "atomic")
        (list :atomic
              (loop until (match-kw p "end")
                    unless (match-punct p #\;)
                      collect (prog1 (if (match-kw p "return")
                                         (list :type :return :expr (parse-expr p))
                                         (parse-statement p))
                                (expect-punct p #\;)))))))

(defun parse-create-function (p replace-p &optional procedure-p)
  (let ((name (parse-routine-ddl-name p)))
    (multiple-value-bind (parameters notice-types modes) (parse-routine-parameters p)
      (declare (ignore notice-types))
      (let* ((position (sql-parser-pos p))
             (returns-p (unless procedure-p
                          (when (match-kw p "returns")
                            (if (and modes (kw-p p "null"))
                                (progn (setf (sql-parser-pos p) position) nil)
                                t))))
             (table-p (and returns-p (match-kw p "table")))
             (returns-set-p (and returns-p (or table-p (match-kw p "setof"))))
             (fields (cond ((some (lambda (mode) (member mode '(:out :inout))) modes)
                            (when table-p
                              (ereport "42601" "OUT and INOUT arguments aren't allowed in TABLE functions"))
                            (loop for (name type) in parameters for mode in modes
                                  when (member mode '(:out :inout)) collect (list name type)))
                           (table-p
                            (with-parens (p)
                              (loop collect (list (pident p) (parse-routine-type p))
                                    while (match-punct p #\,))))))
             (inferred (cond (procedure-p (if fields :record :void))
                             ((rest fields) :record)
                             (fields (second (first fields)))))
             (declared (when (and returns-p (not table-p)) (parse-cast-type p t)))
             (options nil))
        (unless (or inferred declared) (expect-kw p "returns"))
        (when (and declared inferred (not (eq inferred declared)))
          (ereport "42P13" "function result type must be ~a because of OUT parameters"
                   (sql-format-type-name inferred -1)))
        (loop until (or (at-eof-p p) (punct-p p #\;)
                        (kw-p p "return") (kw-p p "begin"))
              do (multiple-value-bind (option value) (parse-routine-option p)
                   (push (cons option value) options)))
        (let ((body (when (or (kw-p p "return") (kw-p p "begin"))
                      (parse-sql-routine-body p))))
          (list :type :create-function :name name :parameters parameters :parameter-modes modes
                :result-type (or declared inferred) :result-fields fields :returns-set-p returns-set-p
                :replace replace-p :procedure-p procedure-p :options (nreverse options) :sql-body body))))))

(defun parse-aggregate-reference-parameters (p)
  "Read catalog input parameters from an ordinary or ordered-set aggregate reference."
  (labels ((read-list ()
             (loop
               collect (multiple-value-list
                        (parse-routine-parameter p t #'parse-regprocedure-argument-type nil t))
               while (match-punct p #\,))))
    (with-parens (p)
      (unless (or (punct-p p #\)) (match-op p "*"))
        (let* ((direct (unless (kw-p p "order") (read-list)))
               (ordered (when (match-kw p "order")
                          (expect-kw p "by")
                          (read-list)))
               (last-direct (car (last direct))))
          ;; The C grammar represents the paired VARIADIC parameters as one pg_proc input.
          (when (and ordered (eq (second last-direct) :variadic))
            (let ((first-ordered (first ordered)))
              (unless (and (null (rest ordered)) (eq (second first-ordered) :variadic)
                           (equal (second (first last-direct)) (second (first first-ordered))))
                (ereport "0A000" "an ordered-set aggregate with a VARIADIC direct argument must have one VARIADIC aggregated argument of the same data type")))
            (setf ordered nil))
          (loop for (parameter mode) in (append direct ordered)
                unless (eq mode :out) collect parameter))))))

(defun parse-routine-reference-signature (p &optional drop-p notice-type-names-p all-arguments-p aggregate-p)
  (multiple-value-bind (name name-parts) (parse-routine-ddl-name p)
    (let ((specified-p (punct-p p #\()))
      (multiple-value-bind (parameters notice-type-names modes marked-p)
          (when specified-p
            (if aggregate-p
                (parse-aggregate-reference-parameters p)
                (parse-routine-parameters p :reference-p t :drop-p drop-p
                                            :notice-type-names-p notice-type-names-p)))
        (declare (ignore modes))
        (let ((signature (list name specified-p (mapcar #'second parameters))))
          (when (and all-arguments-p parameters (not marked-p))
            (setf signature (nconc signature (list t))))
          (values signature
                  (when notice-type-names-p
                    (cons (format nil "~{~a~^.~}" name-parts) notice-type-names))))))))

(defun parse-comment-on-routine (p)
  (expect-kw p "on")
  (let* ((kind (cond ((match-kw p "function") :function)
                     ((match-kw p "routine") :routine)
                     ((match-kw p "procedure") :procedure)
                     (t (syntax-error p "expected FUNCTION, PROCEDURE, or ROUTINE"))))
         (signature (parse-routine-reference-signature p nil nil (member kind '(:routine :procedure)))))
    (expect-kw p "is")
    (list :type :comment-function :signature signature
          :routine-p (eq kind :routine) :procedure-p (eq kind :procedure)
          :description (unless (match-kw p "null") (parse-string-literal p)))))

(defun parse-drop-function (p &optional routine-p procedure-p)
  (let* ((if-exists (match-if-exists p))
         (notice-signatures nil)
         (signatures
           (loop collect (multiple-value-bind (signature notice-signature)
                             (parse-routine-reference-signature p t if-exists (or routine-p procedure-p))
                           (when notice-signature (push notice-signature notice-signatures))
                           signature)
                 while (match-punct p #\,)))
         (cascade (parse-cascade-or-restrict p)))
    (list* :type :drop-function :signatures signatures :if-exists if-exists :cascade cascade
           (append (when routine-p (list :routine-p t))
                   (when procedure-p (list :procedure-p t))
                   (when if-exists (list :notice-signatures (nreverse notice-signatures)))))))

(defun parse-alter-function (p routine-p &optional procedure-p)
  "Parse an identity or execution-attribute change to a stored routine."
  (let ((signature (parse-routine-reference-signature p nil nil (or routine-p procedure-p))))
    (list* :type :alter-function :signature signature :routine-p routine-p :procedure-p procedure-p
           (cond
             ((match-kw p "rename")
              (expect-kw p "to")
              (list :new-name (pident p)))
             ((match-kw p "owner")
              (expect-kw p "to")
              (list :new-owner (parse-sql-role-specifier p)))
             ((and (kw-p p "set") (parser-keyword-at-p p "schema" 1))
              (pnext p)
              (expect-kw p "schema")
              (list :new-schema (pident p)))
             (t
              (let ((options
                      (loop until (or (at-eof-p p) (punct-p p #\;) (kw-p p "restrict"))
                            collect (multiple-value-bind (option value) (parse-routine-option p)
                                      (unless (member option '(:strict :volatility :parallel :leakproof :cost :rows))
                                        (ereport "0A000" "unsupported ALTER FUNCTION option"))
                                      (cons option value)))))
                (unless options (syntax-error p "expected an ALTER FUNCTION option"))
                (match-kw p "restrict")
                (list :options (nreverse options))))))))
