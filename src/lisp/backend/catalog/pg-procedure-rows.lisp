;;;; Native and stored routine projections for pg_proc.

(in-package #:pg)

(defun sql-stored-procedure-row (routine owner-oid)
  "Project persistent routine metadata using the original pg_proc attribute numbers."
  (let* ((inputs (pg-routine-argument-types routine))
         (fields (pg-routine-result-fields routine))
         (declarations (when (pg-routine-parameter-modes routine)
                         (append (procedure-parameter-declarations routine)
                                 (unless (pg-routine-declared-outputs-p routine)
                                   (loop for (name type) in fields
                                         collect (list name type :table nil))))))
         (names (if declarations
                    (mapcar #'first declarations)
                    (append (pg-routine-argument-names routine) (mapcar #'first fields)))))
    (vector (pg-routine-oid routine) (pg-routine-name routine)
            (sql-namespace-oid (pg-routine-schema routine)) owner-oid
            (sql-routine-language-oid (pg-routine-language routine))
            (pg-routine-effective-cost routine) (pg-routine-effective-rows routine)
            (let ((element (pg-routine-variadic-element-type routine)))
              (if element (type-oid element) 0))
            0 (char-code (if (pg-routine-procedure-p routine) #\p #\f)) nil (pg-routine-leakproof-p routine) (pg-routine-strict-p routine)
            (pg-routine-returns-set-p routine)
            (char-code (ecase (pg-routine-volatility routine)
                         (:immutable #\i) (:stable #\s) (:volatile #\v)))
            (char-code (ecase (pg-routine-parallel routine)
                         (:safe #\s) (:restricted #\r) (:unsafe #\u)))
            (length inputs) (count-if #'identity (pg-routine-argument-defaults routine))
            (or (pg-routine-result-row-type-oid routine) (type-oid (pg-routine-result-type routine)))
            (make-sql-oidvector (map 'vector #'type-oid inputs))
            (cond (declarations
                   (make-catalog-array :oid (mapcar (lambda (entry) (type-oid (second entry))) declarations)))
                  (fields
                   (make-catalog-array :oid (mapcar #'type-oid (append inputs (mapcar #'second fields)))))
                  (t +null+))
            (cond (declarations
                   (make-catalog-array
                    :char (loop for (nil nil mode) in declarations
                                collect (char-code (ecase mode (:in #\i) (:out #\o) (:inout #\b)
                                                          (:variadic #\v) (:table #\t))))))
                  (fields
                   (make-catalog-array
                    :char (append (make-list (length inputs) :initial-element (char-code #\i))
                                  (make-list (length fields) :initial-element (char-code #\t)))))
                  (t +null+))
            (if (some #'identity names)
                (make-catalog-array :text (mapcar (lambda (name) (or name "")) names))
                +null+)
            (sql-routine-default-list-sql inputs (pg-routine-argument-defaults routine))
            +null+                     ; no transforms
            (pg-routine-source routine)
            +null+                     ; no secondary source
            (if (pg-routine-sql-body routine)
                (with-standard-io-syntax
                  (prin1-to-string (list :pg-lisp-sql-body
                                         (sql-routine-body-to-sexp (pg-routine-sql-body routine)))))
                +null+)
            +null+                     ; no routine-local settings
            ;; A NULL ACL denotes the implicit defaults.
            +null+)))

(defun sql-native-procedure-rows (roles &optional replaced-oids)
  "Project native routine metadata under its visible catalog identity."
  (loop with database = (and *backend* *catalog* (current-database))
        with transaction = (and *backend* (backend-catalog-transaction *backend*))
        for entry in +native-procedure-metadata+
        for (name types oid source parallel names language nil rows defaults leakproof-p kind) = entry
        for builtin = (sql-native-procedure-by-oid oid)
        when (and builtin (not (and replaced-oids (gethash oid replaced-oids))))
          collect
          (let* ((argument-oids (map 'vector #'sql-native-signature-type-oid types))
                 (variadic-type (or (scalar-builtin-catalog-variadic-element-type builtin)
                                    (when (member :variadic-any types) :variadic-any)))
                 (variadic-oid (if variadic-type (sql-native-signature-type-oid variadic-type) 0))
                 (fields (native-builtin-output-fields builtin))
                 (all-oids (when (or variadic-type fields)
                             (concatenate 'vector argument-oids
                                          (mapcar (lambda (field)
                                                    (sql-native-signature-type-oid (second field)))
                                                  fields))))
                 (modes (when all-oids
                          (append (loop for tail on types
                                        collect (char-code (if (and variadic-type (null (rest tail)))
                                                               #\v #\i)))
                                  (make-list (length fields) :initial-element (char-code #\o)))))
                 (all-names (append names (mapcar #'first fields))))
            (vector oid (sql-native-routine-visible-name oid name database transaction)
                    (sql-native-routine-namespace-oid oid database transaction) +bootstrap-role-oid+
                    (sql-routine-language-oid (or language :internal)) (native-procedure-cost entry) (or rows 0.0f0)
                    variadic-oid
                    (or (loop for (support-oid nil nil . supported-oids) in +native-planner-support+
                              when (member oid supported-oids) return support-oid)
                        0)
                    (char-code (or kind #\f)) nil leakproof-p
                    ;; The file evaluator checks EXECUTE before returning NULL.
                    (or (scalar-builtin-strict-p builtin)
                        (not (null (scalar-builtin-rewind-file-grant builtin))))
                    (not (null rows))
                    (char-code (ecase (scalar-builtin-volatility builtin)
                                 (:immutable #\i) (:stable #\s) (:volatile #\v)))
                    (char-code (or parallel #\s))
                    (length types) (count-if #'identity defaults)
                    (sql-native-signature-type-oid
                     (if (scalar-builtin-record-fields builtin) :record (scalar-builtin-result-type builtin)))
                    (make-sql-oidvector argument-oids)
                    (if all-oids (make-catalog-array :oid all-oids) +null+)
                    (if modes (make-catalog-array :char modes) +null+)
                    (if all-names (make-catalog-array :text all-names) +null+)
                    (sql-routine-default-list-sql types defaults)
                    +null+ source +null+
                    (or (when (eq language :sql) (sql-native-function-deparsed-body oid nil)) +null+)
                    +null+
                    (sql-rewind-routine-acl (scalar-builtin-rewind-file-grant builtin) roles)))))

(defun sql-procedure-rows ()
  "Expose native routines and the session's transaction-visible stored routines."
  (with-write-lock
    (let* ((roles (sort (sql-visible-roles) #'< :key #'pg-role-oid))
           (rows nil)
           (replaced-oids (make-hash-table))
           (owner-oids (make-hash-table :test #'equal)))
      (dolist (role roles)
        (setf (gethash (pg-role-name role) owner-oids) (pg-role-oid role)))
      (catalog-map-visible-relations
       (lambda (signature routine)
         (declare (ignore signature))
         (let ((owner-oid (gethash (pg-routine-owner routine) owner-oids)))
           (unless owner-oid
             (ereport "XX000" "routine owner ~s is missing from the catalog" (pg-routine-owner routine)))
           (setf (gethash (pg-routine-oid routine) replaced-oids) t)
           (push (sql-stored-procedure-row routine owner-oid) rows)))
       (current-database) :routine)
      (nconc rows (sql-native-procedure-rows roles replaced-oids)))))
