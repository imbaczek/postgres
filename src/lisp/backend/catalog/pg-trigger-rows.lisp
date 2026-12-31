;;;; Foreign key triggers, definitions and dependencies.

(in-package #:pg)

(defparameter +sql-ri-trigger-procedures+
  '((1644 "RI_FKey_check_ins") (1645 "RI_FKey_check_upd")
    (1646 "RI_FKey_cascade_del") (1647 "RI_FKey_cascade_upd")
    (1648 "RI_FKey_restrict_del") (1649 "RI_FKey_restrict_upd")
    (1650 "RI_FKey_setnull_del") (1651 "RI_FKey_setnull_upd")
    (1652 "RI_FKey_setdefault_del") (1653 "RI_FKey_setdefault_upd")
    (1654 "RI_FKey_noaction_del") (1655 "RI_FKey_noaction_upd"))
  "PostgreSQL procedure identities for the supported referential hooks.")

(defun sql-map-foreign-key-triggers (function)
  "Visit the enforcing hooks of transaction-visible foreign keys under the catalog lock."
  (catalog-map-visible-relations
   (lambda (name child)
     (declare (ignore name))
     (dolist (constraint (pg-class-foreign-keys child))
       (let ((parent-oid (pg-foreign-key-referenced-table-oid constraint))
             (child-oid (pg-class-oid child)))
         (loop for oid in (pg-foreign-key-trigger-oids constraint)
               for event in '(:delete :update :insert :update)
               for action in (list (pg-foreign-key-delete-action constraint)
                                   (pg-foreign-key-update-action constraint) nil nil)
               for procedure = (if action
                                   (+ (ecase action
                                        (:cascade 1646) (:restrict 1648) (:set-null 1650)
                                        (:set-default 1652) (:no-action 1654))
                                      (if (eq event :update) 1 0))
                                   (if (eq event :update) 1645 1644))
               for can-defer = (or (null action) (eq action :no-action))
               do (funcall function oid event procedure (not (null action))
                           (if action parent-oid child-oid) (if action child-oid parent-oid)
                           constraint (and can-defer (pg-foreign-key-deferrable-p constraint))
                           (and can-defer (pg-foreign-key-initially-deferred-p constraint)))))))
   (current-database) :table))

(defun sql-trigger-name (oid action-p)
  (format nil "RI_ConstraintTrigger_~a_~d" (if action-p "a" "c") oid))

(defun sql-trigger-rows ()
  (with-write-lock
    (let ((rows nil)
          (attributes (make-sql-array :element-type-id :int2 :elements #()
                                      :dimensions '(0) :lower-bounds '(0)))
          (arguments (make-array 0 :element-type '(unsigned-byte 8))))
      (sql-map-foreign-key-triggers
       (lambda (oid event procedure action-p table other-table constraint deferrable deferred)
         (push (vector oid table 0 (sql-trigger-name oid action-p) procedure
                       (ecase event (:insert 5) (:delete 9) (:update 17)) (char-code #\O) t
                       other-table (pg-foreign-key-referenced-index-oid constraint)
                       (pg-foreign-key-oid constraint) deferrable deferred 0
                       attributes arguments +null+ +null+ +null+)
               rows)))
      rows)))

(defun sql-get-trigger-definition (oid &optional pretty)
  (with-write-lock
    (let ((path (effective-sql-search-path)))
      (flet ((relation-name (relation qualify-p)
               (let ((name (pg-class-name (find-table-by-oid relation))))
                 (concatenate 'string
                              (if (or qualify-p (not (sql-public-relation-visible-p name path)))
                                  "public." "")
                              (catalog-display-identifier name)))))
        (sql-map-foreign-key-triggers
         (lambda (trigger event procedure action-p table other-table constraint deferrable deferred)
           (declare (ignore constraint))
           (when (= oid trigger)
             (return-from sql-get-trigger-definition
               (format nil "CREATE CONSTRAINT TRIGGER ~a AFTER ~a ON ~a FROM ~a ~:[NOT ~;~]DEFERRABLE INITIALLY ~:[IMMEDIATE~;DEFERRED~] FOR EACH ROW EXECUTE FUNCTION ~a"
                       (catalog-display-identifier (sql-trigger-name trigger action-p))
                       (symbol-name event) (relation-name table (not pretty))
                       (relation-name other-table nil) deferrable deferred
                       (sql-regproc-output procedure t))))))))
    +null+))

(defun sql-dependency-rows ()
  "Expose normal and internal dependencies of visible catalog objects."
  (with-write-lock
    (let* ((rows nil)
           (database (current-database))
           (class-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_class")))
           (type-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_type")))
           (proc-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_proc")))
           (rewrite-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_rewrite")))
           (namespace-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_namespace")))
           (language-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_language")))
           (public-oid (sql-namespace-oid "public"))
           (plpgsql-oid (sql-routine-language-oid :plpgsql)))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (let ((view (pg-class-view-definition table))
               (oid (pg-class-oid table)))
           (when view
             ;; SQL-REWRITE-ROWS uses the view OID for its implicit rule.
             (push (vector rewrite-oid oid 0 class-oid oid 0 (char-code #\i)) rows)
             (dolist (callee (pg-view-definition-routine-dependencies view))
               (push (vector rewrite-oid oid 0 proc-oid callee 0 (char-code #\n)) rows))
             (map-class-dependency-addresses
              (lambda (relation attnum)
                (unless (sql-system-relation-definition relation)
                  (push (vector rewrite-oid oid 0 class-oid relation attnum (char-code #\n)) rows)))
              (append (pg-view-definition-dependencies view)
                      (mapcar #'cdr (pg-view-definition-sequence-dependencies view)))
              (pg-view-definition-attribute-dependencies view))))
         (dolist (constraint (pg-class-foreign-keys table))
           (dolist (trigger (pg-foreign-key-trigger-oids constraint))
             (push (vector 2620 trigger 0 2606 (pg-foreign-key-oid constraint) 0 (char-code #\i)) rows)))
         (let ((toast (pg-class-toast table)))
           (when toast
             (push (vector class-oid (pg-toast-oid toast) 0
                           class-oid (pg-class-oid table) 0 (char-code #\i))
                   rows))))
       database :table)
      (catalog-map-visible-relations
       (lambda (name index)
         (declare (ignore name))
         ;; C records key expressions and the predicate separately.
         (dolist (part '(:keys :predicate))
           (let ((oids nil))
             (map-index-expression-routine-oids (lambda (oid) (pushnew oid oids :test #'eql)) index part)
             (dolist (oid oids)
               (push (vector class-oid (pg-index-oid index) 0 proc-oid oid 0 (char-code #\n))
                     rows)))))
       database :index)
      (catalog-map-visible-relations
       (lambda (signature routine)
         (declare (ignore signature))
         (let ((routine-oid (pg-routine-oid routine)))
           (flet ((record-dependency (refclass oid attnum)
                    (push (vector proc-oid routine-oid 0 refclass oid attnum (char-code #\n)) rows)))
             ;; ProcedureCreate records the namespace and language, but only
             ;; public and PL/pgSQL are unpinned among the admitted objects.
             (when (string= (pg-routine-schema routine) "public")
               (record-dependency namespace-oid public-oid 0))
             (when (eq (pg-routine-language routine) :plpgsql)
               (record-dependency language-oid plpgsql-oid 0))
             (when (pg-routine-result-row-type-oid routine)
               (record-dependency type-oid (pg-routine-result-row-type-oid routine) 0))
             ;; ProcedureCreate records body and parameter defaults together.
             (let ((oids nil))
               (map-routine-dependency-oids (lambda (oid) (pushnew oid oids :test #'eql)) routine)
               (dolist (oid oids) (record-dependency proc-oid oid 0)))
             (map-routine-class-dependencies
              (lambda (oid attnum)
                (unless (sql-system-relation-definition oid)
                  (record-dependency class-oid oid attnum)))
              routine database))))
       database :routine)
      (catalog-map-visible-relations
       (lambda (oid override)
         (let ((namespace (native-routine-override-namespace override)))
           (when (and (eql namespace public-oid) (not (sql-stored-routine-by-oid oid)))
             (push (vector proc-oid oid 0 namespace-oid namespace 0 (char-code #\n)) rows))))
       database :native-routine-namespace)
      rows)))
