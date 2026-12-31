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
