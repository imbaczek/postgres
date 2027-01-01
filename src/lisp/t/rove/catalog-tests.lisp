;;;; catalog-tests.lisp -- migrated unit regressions; run with pg-unit-tests.
(in-package #:pg)

(rove:deftest system-relation-lookup-agrees-by-name-and-oid
    (dolist (entry +sql-system-relations+)
      (let ((name (sql-system-relation-descriptor-name entry))
            (oid (sql-system-relation-descriptor-oid entry)))
        (rove:ok (eq entry (sql-system-relation-definition (copy-seq name)
                                                           (sql-system-relation-descriptor-schema entry))))
        (rove:ok (eq entry (sql-system-relation-definition oid)))))
  (rove:ok (null (sql-system-relation-definition "PG_CLASS")))
  (rove:ok (null (sql-system-relation-definition 0))))

(rove:deftest system-relation-providers-and-wire-attribute-numbers
    (dolist (entry +sql-system-relations+)
      (let* ((table (make-sql-system-relation entry))
             (provider (sql-system-row-source table)))
        (rove:ok (and (symbolp provider) (fboundp provider)))
        (rove:ok (loop for column across (pg-class-columns table) for slot from 1
                       always (= slot (pg-column-attnum column))))))
  ;; The fields omitted from these catalogs leave gaps in the C Anum_* values.
  (dolist (example '(("pg_class" "relkind" 18)
                     ("pg_attribute" "attnum" 5)
                     ("pg_constraint" "conindid" 11)))
    (destructuring-bind (relation name number) example
      (let* ((table (make-sql-system-relation (sql-system-relation-definition relation)))
             (column (find name (pg-class-columns table) :key #'pg-column-name :test #'equal)))
        (rove:ok (= number (sql-result-column-attnum (pg-class-oid table) (pg-column-attnum column))))))))

(rove:deftest native-catalog-integer-argument-default
    (let ((builtin (find-scalar-builtin-signature "pg_promote" '(:bool :int4))))
      (rove:ok (equal '(("wait" :bool t) ("wait_seconds" :int4 60))
                      (native-catalog-named-signature builtin)))))

(rove:deftest ranking-window-procedure-identities
    (let ((rows (sql-native-procedure-rows nil)))
      (dolist (entry '(("row_number" 3100 "row number within partition")
                       ("rank" 3101 "integer rank with gaps")
                       ("dense_rank" 3102 "integer rank without gaps")))
        (destructuring-bind (name oid description) entry
          (rove:ok (equal description (cdr (assoc oid +native-procedure-descriptions+))))
          (rove:ok (eq (sql-native-procedure-by-oid oid)
                       (sql-native-catalog-descriptor name nil)))
          (let ((row (find oid rows :key (lambda (item) (aref item 0)))))
            (rove:ok (and row
                          (string= name (aref row 1))
                          (= (+ 6233 (- oid 3100)) (aref row 8))
                          (= (char-code #\w) (aref row 9))
                          (not (aref row 12))
                          (= 20 (aref row 18)))))
          (rove:ok (eq :int8 (scalar-builtin-result-type
                              (sql-native-procedure-by-oid oid))))
          (rove:ok (null (find-scalar-builtin-signature name nil)))
          (let* ((support-oid (+ 6233 (- oid 3100)))
                 (support-name (format nil "window_~a_support" name))
                 (support (sql-native-procedure-by-oid support-oid)))
            (rove:ok (and support
                          (string= support-name (scalar-builtin-name support))
                          (equal '(:internal) (scalar-builtin-argument-types support))))
            (rove:ok (null (find-scalar-builtin-signature support-name '(:internal)))))))))

(rove:deftest native-sql-routines-have-deparsed-bodies
    (let ((sql-oids (loop for metadata in +native-procedure-metadata+
                          for oid = (third metadata)
                          when (and (eq (seventh metadata) :sql)
                                    (sql-native-procedure-by-oid oid))
                            collect oid))
          (body-oids (mapcar #'car +native-function-deparsed-bodies+)))
      (rove:ok (equal (sort sql-oids #'<) (sort body-oids #'<)))))

(rove:deftest public-storage-ddl-keeps-base-catalog-names
    (flet ((statement (sql) (first (parse-statements sql))))
      (let ((create (statement "CREATE TABLE public.\"Migration Table\" (id integer)")))
        (rove:ok (equal "Migration Table" (getf create :name)))
        (rove:ok (equal "public" (getf create :schema))))
      (let* ((alter (statement "ALTER TABLE public.t1 ADD COLUMN n integer"))
             (target (getf alter :table)))
        (rove:ok (equal "public" (sql-relation-name-schema target)))
        (rove:ok (equal "t1" (getf (logical-storage-ddl-replay-ast alter) :table)))
        (rove:ok (eq target (getf alter :table))))
      (rove:ok (equal '("i1" "i2") (getf (statement "DROP INDEX public.i1, i2") :names)))
      (let ((create (statement "CREATE SEQUENCE public.s1 START WITH 8")))
        (rove:ok (equal "s1" (getf create :name)))
        (rove:ok (equal "public" (getf create :schema)))
        (rove:ok (null (getf (logical-storage-ddl-replay-ast create) :schema))))
      (rove:ok (equal "s1" (getf (statement "ALTER SEQUENCE public.s1 RESTART WITH 9") :name)))
      (rove:ok (equal '("s1") (getf (statement "DROP SEQUENCE public.s1") :names)))
      (let ((vacuum (statement "VACUUM (FREEZE, ANALYZE) public.t1, public.t2"))
            (analyze (statement "ANALYZE public.t1, t2")))
        (rove:ok (equal '("t2") (mapcar #'sql-relation-base-name (getf vacuum :other-tables))))
        (rove:ok (equal '("t2") (getf analyze :other-tables)))
        (rove:ok (and (getf vacuum :freeze-p) (getf vacuum :analyze-p)))
        (rove:ok (equal "public" (sql-relation-name-schema (getf vacuum :table))))
        (rove:ok (equal "public" (sql-relation-name-schema (getf analyze :table)))))
      (let ((rename (statement "ALTER INDEX public.i1 RENAME TO i2")))
        (rove:ok (equal (list (getf rename :name) (getf rename :new-name)) '("i1" "i2"))))
      (let ((create (statement "CREATE TABLE child (id integer REFERENCES public.parent)")))
        (let ((reference (getf (first (getf create :constraints)) :referenced-table)))
          (rove:ok (equal "parent" (sql-relation-base-name reference)))
          (rove:ok (equal "public" (sql-relation-name-schema reference)))))
      (rove:ok (rove:signals (statement "DROP TABLE pg_catalog.t1") 'pg-error))
      (rove:ok (rove:signals (statement "DROP TABLE \"public.t1\"") 'pg-error))))

(rove:deftest plpgsql-loop-expression-bindings
    (rove:ok
     (progn
       (run-plpgsql-block nil
                          (compile-do-source
                           "DECLARE n integer := 0; total bigint := 0; BEGIN
          WHILE n < 3 LOOP
            n := n + 1;
            DECLARE n bigint := 10; BEGIN
              WHILE n > 8 LOOP
                n := n - 1;
                total := total + n;
              END LOOP;
            END;
            total := total + n;
          END LOOP;
          IF n <> 3 OR total <> 57 THEN RAISE 'wrong loop bindings'; END IF;
        END"))
       t))
  (rove:ok
   (equal "22012"
          (handler-case
              (run-plpgsql-block nil
                                 (compile-do-source
                                  "DECLARE n integer := 2; BEGIN
                   WHILE n > 0 LOOP n := n / (n - 1) - 1; END LOOP;
                 END"))
            (pg-error (error) (pg-error-sqlstate error))))))

(rove:deftest plpgsql-variable-pool-unwinds-declaration-scopes
    (let ((*plpgsql-variable-pool* :pending)
          (*plpgsql-variable-pool-position* 0)
          (block (compile-do-source
                  "DECLARE n integer := 4; BEGIN
                   <<inner_block>>
                   DECLARE n bigint := n + 1; BEGIN
                     IF n <> 5 THEN RAISE 'wrong initializer binding'; END IF;
                     EXIT inner_block;
                   END;
                   IF n <> 4 THEN RAISE 'outer binding was overwritten'; END IF;
                 END"))
          (failure (compile-do-source
                    "DECLARE n integer := 0; BEGIN
                     DECLARE inner_value integer := 1 / n; BEGIN NULL; END;
                   END")))
      (run-plpgsql-block nil block)
      (let ((cell (svref *plpgsql-variable-pool* 2)))
        (rove:ok (plpgsql-variable-p cell))
        (rove:ok (signals-sqlstate-p "22012" (run-plpgsql-block nil failure)))
        (rove:ok (zerop *plpgsql-variable-pool-position*))
        (rove:ok (every (lambda (variable)
                          (or (null variable) (null (plpgsql-variable-value variable))))
                        *plpgsql-variable-pool*))
        (run-plpgsql-block nil block)
        (rove:ok (eq cell (svref *plpgsql-variable-pool* 2))))))

(rove:deftest plpgsql-loop-copy-reads-the-live-lexical-binding
    (let* ((outer (make-plpgsql-variable :name "source" :type :text :typmod -1 :value "outer"))
           (inner (make-plpgsql-variable :name "source" :type :int4 :typmod -1))
           (target (make-plpgsql-variable :name "target" :type :text :typmod -1))
           (*plpgsql-variables* (list inner target outer))
           (*plpgsql-execution-p* t)
           (*plpgsql-loop-tag* (cons nil nil))
           (statements '((:type :do-assign :name "target" :expression (:column "source"))))
           (assignments (vector nil)))
      (dolist (pair (list (cons 42 "42") (cons +null+ +null+) (cons -7 "-7")))
        (setf (plpgsql-variable-value inner) (car pair))
        (execute-plpgsql-loop-body nil statements assignments)
        (rove:ok (equal (cdr pair) (plpgsql-variable-value target))))
      (rove:ok (eq inner (cdr (svref assignments 0))))
      (rove:ok (equal "outer" (plpgsql-variable-value outer)))))

(rove:deftest plpgsql-assignment-preserves-integer-width-and-argument-slot
    (dolist (entry '((:int2 16) (:int4 32) (:int8 64)))
      (destructuring-bind (type bits) entry
        (let* ((limit (ash 1 (1- bits)))
               (variable (make-plpgsql-variable :type type :typmod -1 :argument-slot 0))
               (*plpgsql-argument-values* (vector +null+)))
          (dolist (value (list (- limit) (1- limit) +null+))
            (assign-plpgsql-variable variable value type)
            (rove:ok (eql value (plpgsql-variable-value variable)))
            (rove:ok (eql value (svref *plpgsql-argument-values* 0))))
          (loop for source in '(:int2 :int4 :int8)
                for value from 5
                do (assign-plpgsql-variable variable value source)
                   (rove:ok (eql value (plpgsql-variable-value variable)))
                   (rove:ok (eql value (svref *plpgsql-argument-values* 0))))
          (dolist (source (if (eq type :int8) (list type) (list type :int8)))
            (dolist (value (list limit (1- (- limit))))
              (rove:ok (signals-sqlstate-p "22003" (assign-plpgsql-variable variable value source)))))
          (rove:ok (eql 7 (plpgsql-variable-value variable)))
          (rove:ok (eql 7 (svref *plpgsql-argument-values* 0)))))))

(rove:deftest plpgsql-transaction-end-parses-chain
    (let* ((block (compile-do-source
                   "DECLARE commit integer := 0; BEGIN commit := 1; COMMIT AND CHAIN; ROLLBACK AND NO CHAIN; END"))
           (statements (getf block :statements)))
      (rove:ok (equal '(:do-assign :do-commit :do-rollback)
                      (mapcar (lambda (statement) (getf statement :type)) statements)))
      (rove:ok (getf (second statements) :chain-p))
      (rove:ok (not (getf (third statements) :chain-p)))))

(rove:deftest function-ddl-parses-overload-signatures-and-options
    (destructuring-bind (create drop)
        (parse-statements
         "CREATE OR REPLACE FUNCTION public.f(IN x integer, text = 'a') RETURNS bigint AS $$SELECT 1$$ LANGUAGE sql RETURNS NULL ON NULL INPUT STABLE; DROP FUNCTION IF EXISTS public.f(integer, text), f() RESTRICT")
      (let ((name (getf create :name)))
        (rove:ok (string= "public" (sql-relation-name-schema name)))
        (rove:ok (string= "f" (sql-relation-name-name name))))
      (rove:ok (eq :create-function (getf create :type)))
      (rove:ok (getf create :replace))
      (rove:ok (eq :int8 (getf create :result-type)))
      (rove:ok (equal '(("x" :int4) (nil :text))
                      (mapcar (lambda (parameter) (subseq parameter 0 2))
                              (getf create :parameters))))
      (rove:ok (third (second (getf create :parameters))))
      (rove:ok (equal '((:source . "SELECT 1") (:language . "sql") (:strict . t)
                        (:volatility . :stable))
                      (getf create :options)))
      (rove:ok (eq :drop-function (getf drop :type)))
      (rove:ok (getf drop :if-exists))
      (rove:ok (equal '(t (:int4 :text)) (rest (first (getf drop :signatures)))))
      (rove:ok (equal '("f" t nil) (second (getf drop :signatures))))))

(rove:deftest leakproof-declaration-requires-superuser
    (let* ((*backend* (make-backend :startup-user "routine_owner"))
           (database (make-database :name "postgres" :oid 5))
           (transaction (make-catalog-transaction database))
           (routine (make-pg-routine :oid 10001 :schema "public" :name "answer"
                                     :result-type :int4 :language :sql :owner "routine_owner"
                                     :source "SELECT 1" :leakproof-p t))
           (signature (pg-routine-signature routine))
           (create (first (parse-statements
                           "CREATE FUNCTION public.new_answer() RETURNS int LEAKPROOF RETURN 1"))))
      (setf (gethash signature (database-routines database)) routine)
      (flet ((denied (action)
               (equal '("42501" "only superuser can define a leakproof function")
                      (handler-case (funcall action)
                        (pg-error (error)
                          (list (pg-error-sqlstate error) (pg-error-message error)))))))
        (rove:ok (denied (lambda () (prepare-scalar-sql-routine-ddl transaction create))))
        (rove:ok (denied (lambda () (stage-routine-option-changes transaction routine '((:leakproof . t))))))
        (rove:ok (eq routine (catalog-transaction-lookup transaction :routine signature)))
        (stage-routine-option-changes transaction routine '((:leakproof)))
        (let ((replacement (catalog-transaction-lookup transaction :routine signature)))
          (rove:ok (not (pg-routine-leakproof-p replacement)))
          (rove:ok (= 1 (pg-routine-generation replacement))))))
  (let ((*backend* (make-backend :startup-user "postgres")))
    (rove:ok (check-routine-leakproof-option t))))

(rove:deftest aclitem-retains-role-identity-through-rendering
    (let* ((*catalog* (make-catalog))
           (*backend* nil)
           (roles (catalog-roles *catalog*))
           (role (make-pg-role :oid 17000 :name "acl role")))
      (setf (gethash "acl role" roles) role)
      (let ((value (sql-cast-value "\"acl role\"=w*r/postgres" :text :aclitem -1)))
        (rove:ok (string= "\"acl role\"=rw*/postgres" (value->text value :aclitem)))
        (remhash "acl role" roles)
        (rove:ok (string= "17000=rw*/postgres" (value->text value :aclitem)))
        (setf (pg-role-name role) "renamed"
              (gethash "renamed" roles) role)
        (rove:ok (string= "renamed=rw*/postgres" (value->text value :aclitem))))))

(rove:deftest aclitem-equality-includes-all-acl-fields
    (let ((item (sql-makeaclitem 10 20 "SELECT, UPDATE" nil)))
      (rove:ok (sql-aclitem-equal-p item (sql-makeaclitem 10 20 "update, select" nil)))
      (rove:ok (not (sql-aclitem-equal-p item (sql-makeaclitem 11 20 "SELECT, UPDATE" nil))))
      (rove:ok (not (sql-aclitem-equal-p item (sql-makeaclitem 10 21 "SELECT, UPDATE" nil))))
      (rove:ok (not (sql-aclitem-equal-p item (sql-makeaclitem 10 20 "SELECT" nil))))
      (rove:ok (not (sql-aclitem-equal-p item (sql-makeaclitem 10 20 "SELECT, UPDATE" t))))))

(rove:deftest language-grantor-prefers-nearest-inherited-option
    (let* ((owner +bootstrap-role-oid+)
           (member 30101)
           (near 30102)
           (bridge 30103)
           (far 30104)
           (set-only 30105)
           (acl (merge-language-acl (sql-acldefault (char-code #\l) owner)
                                    (list far set-only near) nil t))
           (items (sql-array-elements acl))
           (memberships (list (list 1 set-only member owner nil nil t)
                              (list 2 bridge member owner nil t t)
                              (list 3 near member owner nil t t)
                              (list 4 far bridge owner nil t t))))
      (rove:ok (= near (select-language-grantor items member nil memberships)))
      (let ((same-depth (cons (list 5 far member owner nil t t) memberships)))
        (rove:ok (= near (select-language-grantor items member nil same-depth)))
        (rove:ok (= far (second (first same-depth)))))
      (rove:ok (= member (select-language-grantor items member nil (subseq memberships 0 1))))
      (rove:ok (= owner (select-language-grantor items member t memberships)))
      (let ((direct (merge-language-acl acl (list member) nil t)))
        (rove:ok (= member (select-language-grantor (sql-array-elements direct)
                                                    member nil memberships))))))

(rove:deftest dependent-language-grants-follow-revoke-policy
    (let* ((owner +bootstrap-role-oid+)
           (first-role 30001)
           (second-role 30002)
           (reader 30003)
           (base (sql-acldefault (char-code #\l) owner))
           (first-option (merge-language-acl base (list first-role) nil t))
           (second-option (merge-language-acl first-option (list second-role) nil t
                                              :grantor first-role))
           (chain (merge-language-acl second-option (list reader) nil nil
                                      :grantor second-role)))
      (rove:ok (signals-sqlstate-p "2BP01" (merge-language-acl chain (list first-role) t t)))
      (rove:ok (signals-sqlstate-p "0LP01" (merge-language-acl chain (list first-role) nil t :grantor second-role)))
      (let ((revoked (merge-language-acl chain (list first-role) t t :cascade-p t)))
        (rove:ok (equal (list 0 owner first-role)
                        (map 'list #'sql-aclitem-grantee (sql-array-elements revoked))))
        (rove:ok (zerop (sql-aclitem-grant-options (aref (sql-array-elements revoked) 2)))))
      (let* ((alternate (merge-language-acl chain (list second-role) nil t))
             (revoked (merge-language-acl alternate (list first-role) t nil :cascade-p t)))
        (rove:ok (equal (list 0 owner reader second-role)
                        (map 'list #'sql-aclitem-grantee (sql-array-elements revoked)))))
      (rove:ok (= 5 (length (sql-array-elements chain))))))

(rove:deftest language-acl-codec-and-use-permissions
    (rove:testing "Language revoke retains its dependency policy"
                  (flet ((parse-revoke (suffix)
                           (first (parse-statements
                                   (concatenate 'string "REVOKE GRANT OPTION FOR USAGE ON LANGUAGE sql FROM reader"
                                                suffix)))))
                    (let ((cascade (parse-revoke " CASCADE")))
                      (rove:ok (eq :language-acl (getf cascade :type)))
                      (rove:ok (getf cascade :grant-option-p))
                      (rove:ok (getf cascade :cascade-p)))
                    (rove:ok (null (getf (parse-revoke " RESTRICT") :cascade-p)))
                    (rove:ok (null (getf (parse-revoke "") :cascade-p)))))
  (let* ((*catalog* (make-catalog))
         (*backend* (make-backend :database "postgres" :startup-user "reader"))
         (database (make-database :name "postgres" :oid 5))
         (owner +bootstrap-role-oid+)
         (reader 30001)
         (sql-oid (sql-routine-language-oid :sql))
         (plpgsql-oid (sql-routine-language-oid :plpgsql)))
    (setf (gethash "postgres" (catalog-databases *catalog*)) database
          (gethash "reader" (catalog-roles *catalog*)) (make-pg-role :name "reader" :oid reader))
    (rove:ok (null (sql-language-acl sql-oid)))
    (rove:ok (sql-has-language-privilege "sql" "USAGE"))
    (setf (gethash sql-oid (database-language-acls database))
          (merge-language-acl (sql-language-acl-or-default sql-oid) '(0) t nil)
          (gethash plpgsql-oid (database-language-acls database))
          (merge-language-acl (sql-language-acl-or-default plpgsql-oid) (list 0 owner) t nil))
    (setf (gethash "postgres" (catalog-databases *catalog*))
          (database-from-sexp (database-to-sexp database)))
    (rove:ok (zerop (length (sql-array-elements (sql-language-acl plpgsql-oid)))))
    (rove:ok (not (sql-has-language-privilege "plpgsql" "USAGE")))
    (rove:ok
     (signals-sqlstate-p "42501" (do-statement-block (first (parse-statements "DO $$BEGIN NULL; END$$")))))
    (rove:ok
     (signals-sqlstate-p "42501" (check-language-usage :sql)))
    (let ((restored (current-database)))
      (setf (gethash sql-oid (database-language-acls restored))
            (merge-language-acl (sql-language-acl-or-default sql-oid) (list reader) nil nil)))
    (rove:ok (sql-has-language-privilege "sql" "USAGE, USAGE WITH GRANT OPTION"))
    (rove:ok (not (sql-has-language-privilege "sql" "USAGE WITH GRANT OPTION")))))

(rove:deftest role-membership-checks-follow-the-selected-grant-options
    (let ((+bootstrap-role-memberships+
            '((100 20 10 1 nil t nil)
              (101 30 20 1 t nil t)
              (102 10 30 1 nil t t))))
      (declare (special +bootstrap-role-memberships+))
      (rove:ok (sql-role-membership-p 10 20 :usage))
      (rove:ok (not (sql-role-membership-p 10 20 :set)))
      (rove:ok (sql-role-membership-p 10 30 :member))
      (rove:ok (not (sql-role-membership-p 10 30 :usage)))
      (rove:ok (sql-role-membership-p 10 30 :admin))
      (rove:ok (not (sql-role-membership-p 10 20 :admin)))
      (rove:ok (not (sql-role-membership-p 10 40 :member)))))

(rove:deftest role-inheritance-default-in-catalog-images
    (let* ((legacy '(10 "postgres" t t t nil nil nil))
           (role (catalog-role-from-sexp legacy)))
      (rove:ok (pg-role-inherit-p role))
      (rove:ok (equal (catalog-role-to-sexp role) legacy))
      (setf (pg-role-inherit-p role) nil)
      (rove:ok (not (pg-role-inherit-p (catalog-role-from-sexp (catalog-role-to-sexp role)))))))

(rove:deftest aclexplode-holds-catalog-role-identities-across-pulls
    (let* ((*catalog* (make-catalog))
           (*backend* nil)
           (roles (catalog-roles *catalog*)))
      (setf (gethash "acl role" roles) (make-pg-role :oid 17000 :name "acl role"))
      (let ((next (make-aclexplode-iterator
                   (make-sql-array :element-type-id :aclitem
                                   :elements (vector "=X/postgres" "\"acl role\"=r*/postgres")
                                   :dimensions '(2) :lower-bounds '(-1)))))
        (rove:ok (equalp (sql-record-values (funcall next)) #(10 0 "EXECUTE" nil)))
        (remhash "acl role" roles)
        (rove:ok (equalp (sql-record-values (funcall next)) #(10 17000 "SELECT" t)))
        (rove:ok (not (nth-value 1 (funcall next)))))))

(rove:deftest rewind-binary-file-overloads-keep-grants-separate
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :startup-user "rewind"))
           (role (make-pg-role :name "rewind" :login-p t :native-rewind-p t))
           (calls (list (list :read-binary-file #'sql-rewind-read-binary-file +null+)
                        (list :read-binary-file-range #'sql-rewind-read-binary-file +null+ 0 1 nil)
                        (list :read-binary-file-all-missing #'sql-rewind-read-binary-file-all-missing +null+ t)
                        (list :read-binary-file-off-len #'sql-rewind-read-binary-file-off-len +null+ 0 1))))
      (setf (gethash "rewind" (catalog-roles *catalog*)) role)
      (dolist (entry calls)
        (setf (pg-role-function-grants role) (list (first entry)))
        (loop for (grant evaluator . arguments) in calls
              do (if (eq (first entry) grant)
                     (rove:ok (eq +null+ (apply evaluator arguments)))
                     (rove:ok (signals-sqlstate-p "42501" (apply evaluator arguments))))))
      (setf (pg-role-function-grants role) '(:ls-dir :stat-file :read-binary-file :read-binary-file-range))
      (rove:ok (role-can-rewind-native-p role))))

(rove:deftest routine-catalog-preserves-distinct-overload-signatures
    (let* ((original '(:name "postgres" :oid 5 :tables nil :indexes nil
                       :sequences nil :publications nil :applied-logical-event-ids nil))
           (database (database-from-sexp original)))
      (rove:ok (equal (database-to-sexp database) original))
      (loop for type in '(:int4 :text) for oid from 10001
            for routine = (make-pg-routine :oid oid :schema "public" :name "identity"
                                           :argument-types (list type) :result-type type
                                           :language :sql :source "SELECT $1" :owner "postgres"
                                           :returns-set-p (eq type :text)
                                           :result-fields (when (eq type :text) '(("output" :text)))
                                           :generation 2 :volatility :immutable :strict-p t
                                           :leakproof-p (eq type :int4))
            do (setf (gethash (pg-routine-signature routine) (database-routines database)) routine))
      (let ((restored (database-routines
                       (database-from-sexp (database-to-sexp database)))))
        (rove:ok (= 2 (hash-table-count restored)))
        (loop for type in '(:int4 :text)
              for signature = (list "public" "identity" (list type))
              do (rove:ok (eq (eq type :int4)
                              (pg-routine-leakproof-p (gethash signature restored))))
                 (rove:ok (equal (routine-to-sexp (gethash signature restored))
                                 (routine-to-sexp (gethash signature (database-routines database)))))))))

(rove:deftest parsed-routine-body-respects-descriptor-and-observation-mode
    (let* ((*parsed-routine-bodies* (make-hash-table :test #'eq :weakness :key))
           (*select-plpgsql-body-cache* :empty)
           (*statement-statistics-store* nil)
           (old (make-pg-routine :oid 10000 :language :plpgsql
                                 :source "BEGIN PERFORM 1; RETURN 1; END"))
           (replacement (make-pg-routine :oid 10000 :language :plpgsql
                                         :source "BEGIN PERFORM 2; RETURN 2; END"))
           (original (parsed-stored-routine-body old))
           (detached (parsed-stored-routine-body old)))
      (flet ((perform-text (block)
               (getf (getf (first (getf block :statements)) :query)
                     :normalized-statement-text)))
        (rove:ok (eq (cached-stored-routine-body old) (cached-stored-routine-body old)))
        (rove:ok (null (perform-text original)))
        (rove:ok (equal original detached))
        (setf (getf detached :statements) nil)
        (rove:ok (equal original (parsed-stored-routine-body old)))
        (rove:ok (not (equal original (parsed-stored-routine-body replacement))))
        (let ((*statement-statistics-store* t))
          (rove:ok (stringp (perform-text (parsed-stored-routine-body old)))))
        (rove:ok (null (perform-text (parsed-stored-routine-body old))))
        (let ((body (select-plpgsql-routine-body old)))
          (rove:ok (eq body (select-plpgsql-routine-body old)))
          (rove:ok (eq (cached-stored-routine-body replacement) (select-plpgsql-routine-body replacement)))
          (rove:ok (null (perform-text (select-plpgsql-routine-body old))))
          (let ((*statement-statistics-store* t))
            (rove:ok (stringp (perform-text (select-plpgsql-routine-body old)))))
          (rove:ok (eq body (select-plpgsql-routine-body old)))
          (let ((*parsed-routine-bodies* (make-hash-table :test #'eq :weakness :key)))
            (let ((reloaded (select-plpgsql-routine-body old)))
              (rove:ok (not (eq body reloaded)))
              (rove:ok (eq (cached-stored-routine-body old) reloaded))))))))

(rove:deftest parsed-routine-body-detaches-derived-relation-syntax
    (let* ((*parsed-routine-bodies* (make-hash-table :test #'eq :weakness :key))
           (routine (make-pg-routine :language :sql
                                     :source "SELECT d.n FROM (SELECT x.n FROM public.x) AS d"))
           (body (parsed-stored-routine-body routine))
           (nested (sql-derived-relation-query (getf (first body) :from))))
      (setf (getf nested :targets) nil
            (char (sql-relation-name-name (getf nested :from)) 0) #\y)
      (let* ((fresh (parsed-stored-routine-body routine))
             (query (sql-derived-relation-query (getf (first fresh) :from))))
        (rove:ok (getf query :targets))
        (rove:ok (string= "x" (sql-relation-name-name (getf query :from)))))))

(rove:deftest parsed-routine-body-does-not-cache-invalid-procedural-blocks
    (let* ((*parsed-routine-bodies* (make-hash-table :test #'eq :weakness :key))
           (routine (make-pg-routine :language :plpgsql
                                     :source "BEGIN missing := 1; RETURN 2; END")))
      (rove:ok (rove:signals (parsed-stored-routine-body routine) 'pg-error))
      (rove:ok (not (nth-value 1 (gethash routine *parsed-routine-bodies*))))))

(rove:deftest cached-plpgsql-raise-keeps-diagnostics-owned
    (let* ((*parsed-routine-bodies* (make-hash-table :test #'eq :weakness :key))
           (routine (make-pg-routine :language :plpgsql
                                     :source "BEGIN RAISE SQLSTATE '22012' USING DETAIL = 'original'; END"))
           (body (cached-stored-routine-body routine)))
      (flet ((raised-condition ()
               (handler-case (run-plpgsql-block nil body routine)
                 (pg-error (condition) condition))))
        (let ((condition (raised-condition)))
          (rove:ok (string= "22012" (pg-error-sqlstate condition)))
          (rove:ok (string= "original" (pg-error-detail condition)))
          (setf (char (pg-error-sqlstate condition) 0) #\X
                (char (pg-error-detail condition) 0) #\X))
        (let ((condition (raised-condition)))
          (rove:ok (string= "22012" (pg-error-sqlstate condition)))
          (rove:ok (string= "original" (pg-error-detail condition)))))))

(rove:deftest plpgsql-raise-owns-resolved-sqlstate
    (dolist (example '(("BEGIN RAISE USING ERRCODE = 'division_by_zero'; END" "22012")
                       ("BEGIN RAISE 'failure'; END" "P0001")))
      (destructuring-bind (source expected) example
        (let* ((routine (make-pg-routine :language :plpgsql :source source))
               (body (cached-stored-routine-body routine)))
          (flet ((state ()
                   (handler-case (run-plpgsql-block nil body routine)
                     (pg-error (condition) (pg-error-sqlstate condition)))))
            (let ((first (state)) (second (state)))
              (rove:ok (and (string= expected first) (string= expected second)))
              (rove:ok (not (eq first second)))))))))

(rove:deftest stored-plpgsql-expression-templates-rebind-live-values
    (let* ((*plpgsql-value-expression-templates* (make-hash-table :test #'eq))
           (*plpgsql-condition-expression-templates* (make-hash-table :test #'eq))
           (routine (make-pg-routine :name "increment" :language :plpgsql
                                     :argument-names '("n") :argument-types '(:int4)
                                     :result-type :int4
                                     :source "BEGIN WHILE n < 3 LOOP n := n + 1; END LOOP; RETURN n + 1; END"))
           (body (cached-stored-routine-body routine)))
      (rove:ok (= 4 (run-plpgsql-block nil body routine '(0))))
      (rove:ok (= 8 (run-plpgsql-block nil body routine '(7))))
      (rove:ok (= 4 (run-plpgsql-block nil body routine '(2))))
      (rove:ok (= 2 (hash-table-count *plpgsql-value-expression-templates*)))
      (rove:ok (= 1 (hash-table-count *plpgsql-condition-expression-templates*)))))

(rove:deftest select-plpgsql-template-cache-tracks-shared-table
    (let* ((*plpgsql-value-expression-templates* (make-hash-table :test #'eq))
           (*plpgsql-condition-expression-templates* (make-hash-table :test #'eq))
           (*select-plpgsql-template-cache* :pending)
           (syntax (list :synthetic))
           (value-template (list :value))
           (condition-template (list :condition)))
      (setf (gethash syntax *plpgsql-value-expression-templates*) value-template
            (gethash syntax *plpgsql-condition-expression-templates*) condition-template)
      (rove:ok (eq value-template (plpgsql-integer-expression-template syntax nil)))
      (let ((entry (gethash syntax *select-plpgsql-template-cache*)))
        (rove:ok (eq *plpgsql-value-expression-templates* (car entry)))
        (rove:ok (eq value-template (cdr entry))))
      (rove:ok (eq condition-template (plpgsql-integer-expression-template syntax t)))
      (rove:ok (eq value-template (plpgsql-integer-expression-template syntax nil)))
      (let ((*plpgsql-value-expression-templates* (make-hash-table :test #'eq)))
        (setf (gethash syntax *plpgsql-value-expression-templates*) nil)
        (rove:ok (null (plpgsql-integer-expression-template syntax nil)))
        (let ((entry (gethash syntax *select-plpgsql-template-cache*)))
          (rove:ok (eq *plpgsql-value-expression-templates* (car entry)))
          (rove:ok (null (cdr entry)))))
      (rove:ok (eq value-template (plpgsql-integer-expression-template syntax nil)))))

(rove:deftest stored-plpgsql-expression-templates-preserve-positional-aliases
    (let* ((routine (make-pg-routine :name "increment" :language :plpgsql
                                     :argument-names '("n") :argument-types '(:int4)
                                     :result-type :int4
                                     :source "DECLARE n integer := 42; BEGIN RETURN \"$1\" + n; END"))
           (body (cached-stored-routine-body routine)))
      (rove:ok (= 47 (run-plpgsql-block nil body routine '(5))))
      (rove:ok (= 51 (run-plpgsql-block nil body routine '(9))))))

(rove:deftest stored-plpgsql-transient-expressions-use-current-values-across-buffer-sizes
    (dolist (width '(1 32 33))
      (let* ((routine (make-pg-routine :name "sum_arguments" :language :plpgsql
                                       :argument-names '("n") :argument-types '(:int4)
                                       :result-type :int4
                                       :source (format nil "BEGIN RETURN ~{~a~^ + ~}; END"
                                                       (make-list width :initial-element "n"))))
             (body (cached-stored-routine-body routine)))
        (rove:ok (= (* 5 width) (run-plpgsql-block nil body routine '(5))))
        (rove:ok (= (* -7 width) (run-plpgsql-block nil body routine '(-7))))
        (rove:ok (eq +null+ (run-plpgsql-block nil body routine (list +null+)))))))

(rove:deftest stored-plpgsql-integer-for-rebinds-across-assignment-cache-sizes
    (dolist (width '(1 32 33))
      (let* ((routine (make-pg-routine
                       :name "sum_iterations" :language :plpgsql
                       :argument-names '("n") :argument-types '(:int4)
                       :result-type :int4
                       :source (format nil "DECLARE total integer := 0;
                       BEGIN FOR i IN 1..n LOOP ~{~a~}
                       END LOOP; RETURN total; END"
                                       (make-list width :initial-element "total := total + i;"))))
             (body (cached-stored-routine-body routine)))
        (rove:ok (= (* 6 width) (run-plpgsql-block nil body routine '(3))))
        (rove:ok (= (* 3 width) (run-plpgsql-block nil body routine '(2))))
        (rove:ok (zerop (run-plpgsql-block nil body routine '(0)))))))

(rove:deftest stored-direct-integer-for-updates-positional-argument
    (let* ((routine (make-pg-routine
                     :name "direct_for" :language :plpgsql
                     :argument-names '("n") :argument-types '(:int4)
                     :result-type :int4
                     :source "BEGIN
                     FOR i IN REVERSE n..1 LOOP n := i; END LOOP;
                     IF FOUND THEN RETURN $1; END IF;
                     RETURN $1 + 100;
                   END"))
           (body (cached-stored-routine-body routine)))
      (rove:ok (= 1 (run-plpgsql-block nil body routine '(3))))
      (rove:ok (= 100 (run-plpgsql-block nil body routine '(0))))))

(cl-spec:defproperty binary-row-readers-match-expression-evaluation
    ((a (range integer -30000 30000)) (b (range integer -30000 30000)))
  (:about bind-simple-scalar-expression eval-expr)
  (:trials (:normal 32))
  (flet ((outcome (reader row)
           (handler-case (funcall reader row)
             (pg-error (condition) (pg-error-sqlstate condition)))))
    (loop for type in '(:int2 :int4 :int8)
          always (loop for operator in '("+" "-" "*" "/" "%" "<" "=")
                       for expression = (list :binop operator (list :col 3 :type type)
                                              (list :col 1 :type type) :type
                                              (if (member operator '("<" "=") :test #'equal) :bool type))
                       for reader = (bind-simple-scalar-expression expression :row)
                       always (loop for row in (list (vector a 99 b) (vector 0 99 b)
                                                     (vector +null+ 99 b) (vector a 99 +null+)
                                                     (make-array 3 :adjustable t :initial-contents (list b 99 a)))
                                    always (equal (outcome reader row)
                                                  (outcome (lambda (r) (eval-expr expression r)) row)))))))

(rove:deftest binary-row-readers-check-each-integer-width
    (loop for type in '(:int2 :int4 :int8)
          for maximum in (list 32767 2147483647 +int8-max+)
          for expression = (list :binop "+" (list :col 1 :type type) (list :col 2 :type type) :type type)
          for reader = (bind-simple-scalar-expression expression :row)
          do (rove:ok (= maximum (funcall reader (vector (1- maximum) 1))))
             (rove:ok (signals-sqlstate-p "22003" (funcall reader (vector maximum 1)))))
  (unit-check-property 'binary-row-readers-match-expression-evaluation))

(rove:deftest compiled-integer-routine-comparisons-preserve-null-and-errors
    (let* ((condition '(:binop "<" (:parameter 1 :type :int4)
                        (:parameter 2 :type :int4) :type :bool))
           (evaluate (bind-simple-scalar-expression condition :vector))
           (fallback (bind-simple-scalar-expression condition)))
      (dolist (values (list #(1 2) #(2 2) #(3 2) (vector +null+ 2) (vector 3 +null+)))
        (let ((*query-parameter-values* values))
          (rove:ok (eq (funcall evaluate values) (eval-expr condition #())))
          (rove:ok (eq (funcall evaluate values) (funcall fallback (coerce values 'list)))))))
  (let* ((condition '(:binop "<" (:parameter 1 :type :int4)
                      (:binop "/" (:const 1 :type :int4)
                       (:parameter 2 :type :int4) :type :int4)
                      :type :bool))
         (evaluate (bind-simple-scalar-expression condition :vector)))
    (rove:ok (signals-sqlstate-p "22012" (funcall evaluate (vector +null+ 0)))))
  (let* ((expression '(:binop "+" (:parameter 1 :type :int8) (:const 1 :type :int8) :type :int8))
         (evaluate (bind-simple-scalar-expression expression :vector)))
    (rove:ok (signals-sqlstate-p "22003" (funcall evaluate (vector +int8-max+))))))

(rove:deftest simple-sql-routine-expression-reuses-types-and-current-values
    (let* ((*simple-sql-routine-evaluators* (make-hash-table :test #'eq :weakness :key))
           (*statement-statistics-store* nil)
           (*select-routine-evaluator-cache* :empty)
           (routine (make-pg-routine :name "increment" :oid 1 :language :sql
                                     :argument-names '("n") :argument-types '(:int8)
                                     :result-type :int8 :volatility :immutable
                                     :source "SELECT n + 1"))
           (replacement (copy-pg-routine routine))
           (evaluator (simple-sql-routine-evaluator routine)))
      (rove:ok (functionp evaluator))
      (rove:ok (eq evaluator (simple-sql-routine-evaluator routine)))
      (let ((*simple-sql-routine-evaluators* (make-hash-table :test #'eq :weakness :key)))
        (setf (gethash routine *simple-sql-routine-evaluators*) nil)
        (rove:ok (null (simple-sql-routine-evaluator routine))))
      (rove:ok (= 9 (evaluate-scalar-sql-routine routine '(8) nil)))
      (rove:ok (= 43 (evaluate-scalar-sql-routine routine '(42) nil)))
      (rove:ok (= 43 (evaluate-scalar-sql-routine routine #(42) nil)))
      (rove:ok (signals-sqlstate-p "42P02" (evaluate-scalar-sql-routine routine nil nil)))
      (rove:ok (eq +null+ (evaluate-scalar-sql-routine routine (list +null+) nil)))
      (rove:ok (signals-sqlstate-p "22003" (evaluate-scalar-sql-routine routine (list +int8-max+) nil)))
      (setf (pg-routine-source replacement) "SELECT n - 1")
      (rove:ok (= 7 (evaluate-scalar-sql-routine replacement '(8) nil)))
      (let ((filtered (copy-pg-routine routine)))
        (setf (pg-routine-source filtered) "SELECT n + 1 WHERE false")
        (rove:ok (null (simple-sql-routine-evaluator filtered))))
      (let ((text-routine (make-pg-routine :language :sql :argument-types '(:text)
                                           :result-type :text :volatility :stable
                                           :source "SELECT $1 || 'z'")))
        (rove:ok (functionp (simple-sql-routine-evaluator text-routine)))
        (rove:ok (string= "éz" (evaluate-scalar-sql-routine text-routine '("é") nil)))
        (rove:ok (eq +null+ (evaluate-scalar-sql-routine text-routine (list +null+) nil))))
      (let* ((argument (copy-seq "source"))
             (identity-routine (make-pg-routine :language :sql :argument-types '(:text)
                                                :result-type :text :volatility :stable
                                                :source "SELECT $1"))
             (literal-routine (make-pg-routine :language :sql
                                               :result-type :text :volatility :stable
                                               :source "SELECT 'literal'"))
             (identity-result (evaluate-scalar-sql-routine identity-routine (list argument) nil))
             (literal-result (evaluate-scalar-sql-routine literal-routine nil nil)))
        (rove:ok (functionp (simple-sql-routine-evaluator identity-routine)))
        (rove:ok (functionp (simple-sql-routine-evaluator literal-routine)))
        (setf (char identity-result 0) #\X (char literal-result 0) #\X)
        (rove:ok (string= "source" argument))
        (rove:ok (string= "literal" (evaluate-scalar-sql-routine literal-routine nil nil))))
      (rove:ok (eq evaluator (simple-sql-routine-evaluator routine)))
      (let ((*statement-statistics-store* t))
        (rove:ok (null (simple-sql-routine-evaluator routine))))))

(rove:deftest scalar-sql-evaluator-keeps-row-count-and-volatility-contracts
    (let ((*statement-statistics-store* nil)
          (*simple-sql-routine-evaluators* (make-hash-table :test #'eq :weakness :key)))
      (flet ((routine (tail)
               (make-pg-routine :language :sql :argument-types '(:int4) :result-type :int4
                                :volatility :volatile :strict-p t
                                :source (concatenate 'string "SELECT $1 + 1 " tail))))
        (dolist (tail '("OFFSET 0" "LIMIT 2 OFFSET 0" "FETCH FIRST ROW ONLY" "LIMIT ALL"))
          (let* ((routine (routine tail))
                 (evaluate (simple-sql-routine-evaluator routine)))
            (rove:ok (functionp evaluate) tail)
            (rove:ok (null (portal-inline-sql-routine-p routine '((:col 1 :type :int4)))) tail)
            (rove:ok (= 10 (funcall evaluate '(9))))
            (rove:ok (= 43 (funcall evaluate '(42))))
            (let ((*backend* (make-backend :state :aborted)))
              ;; A strict NULL skips the statement. A real volatile call still
              ;; enters statement-start, which rejects an aborted transaction.
              (rove:ok (eq +null+ (evaluate-scalar-sql-routine routine (list +null+) nil)))
              (rove:ok (signals-sqlstate-p "25P02" (evaluate-scalar-sql-routine routine '(1) nil))))
            (let ((*statement-statistics-store* t))
              (rove:ok (null (simple-sql-routine-evaluator routine))))))
        (dolist (tail '("OFFSET 1" "LIMIT 0" "LIMIT -1" "OFFSET $1" "LIMIT $1"
                        "LIMIT 9223372036854775808" "WHERE false" "FROM other_table"))
          (rove:ok (null (simple-sql-routine-evaluator (routine tail))) tail)))))

(rove:deftest index-inline-omissions-survive-only-compatible-replacements
    (let* ((*query-parameter-types* (vector :text))
           (*query-parameter-values* #("outside"))
           (call '(:func "first_arg" ((:col 1 :type :int8) (:col 2 :type :int8)) :type :int8)))
      (flet ((body (source generation)
               (make-pg-routine :oid 10001 :generation generation :name "first_arg" :language :sql
                                :argument-types '(:int8 :int8) :result-type :int8
                                :volatility :immutable :source source)))
        (let* ((original (body "SELECT $1 + 1" 1))
               (expression (prepare-simple-sql-routine-expression original))
               (mask (nth-value 1 (immutable-index-routine-call-p original (third call) :prove-omissions-p t)))
               (binding (cons (pg-routine-generation original) mask)))
          (rove:ok (eq :int8 (expr-type (third expression))))
          (rove:ok (equalp expression (with-write-lock (prepare-simple-sql-routine-expression original))))
          (rove:ok (eql mask 2))
          (rove:ok (eql mask (current-index-inline-mask original call binding)))
          (rove:ok (eql mask (current-index-inline-mask (body "SELECT $1 - 1" 2) call binding)))
          (rove:ok (eql 3 (current-index-inline-mask (body "SELECT 42::bigint" 3) call binding)))
          (rove:ok (null (current-index-inline-mask (body "SELECT $2" 4) call binding)))
          (rove:ok (null (current-index-inline-mask (body "SELECT $1 LIMIT 1" 5) call binding)))
          (rove:ok (null (current-index-inline-mask nil call binding)))
          (rove:ok (eq :text (aref *query-parameter-types* 0)))))))

(rove:deftest portal-unary-integer-routine-keeps-strictness-and-width
    (let* ((*statement-statistics-store* nil)
           (routine (make-pg-routine :language :sql :argument-types '(:int4)
                                     :result-type :int4 :strict-p t :volatility :immutable
                                     :source "SELECT $1 + 1"))
           (expression (prepare-simple-sql-routine-expression routine))
           (evaluate (make-portal-unary-routine-evaluator routine expression)))
      (rove:ok (= (funcall evaluate 42) 43))
      (rove:ok (signals-sqlstate-p "22003" (funcall evaluate 2147483647)))
      (let ((*sql-routine-call-depth* 64))
        (rove:ok (eq (funcall evaluate +null+) +null+))
        (rove:ok (signals-sqlstate-p "54001" (funcall evaluate 1))))
      (let ((*statement-statistics-store* t))
        (rove:ok (null (make-portal-unary-routine-evaluator routine expression))))))

(rove:deftest portal-unary-text-routine-preserves-collation-and-result-ownership
    (dolist (type '(:text :varchar))
      (dolist (collation (list (sql-type-collation-oid :text) 950))
        (let* ((*statement-statistics-store* nil)
               (routine (make-pg-routine :name "portal_text" :oid 20001 :language :sql
                                         :argument-types (list type)
                                         :result-type type :strict-p t :volatility :immutable
                                         :source "SELECT $1"))
               (expression (prepare-simple-sql-routine-expression routine collation))
               (input (copy-seq "żółć"))
               (signature (pg-routine-signature routine))
               (routine-map (make-hash-table :test #'equal))
               (call (list :func "portal_text"
                           (list (list :const input :type type :collation collation))
                           :type type :routine-signature signature :routine-oid 20001
                           :routine-input-collation collation)))
          (setf (gethash signature routine-map) routine)
          (bind-select-portal-inline-routines (list :targets (list (list :expr call))) routine-map)
          (rove:ok (eql collation (expr-collation expression)))
          (let ((evaluate (getf (cdddr call) :portal-unary-routine-evaluator)))
            (rove:ok evaluate)
            (when evaluate
              (let ((result (eval-expr call nil)))
                (rove:ok (string= input result))
                (rove:ok (not (eq input result))))
              (rove:ok (eq +null+ (funcall evaluate +null+)))))
          (let ((*statement-statistics-store* t))
            (rove:ok (null (make-portal-unary-routine-evaluator routine expression))))))))

(rove:deftest compiled-routine-arithmetic-checks-each-integer-width
    (loop for (width minimum maximum name) in
                                           (list (list :int2 -32768 32767 "smallint")
                                                 (list :int4 +int4-min+ +int4-max+ "integer")
                                                 (list :int8 +int8-min+ +int8-max+ "bigint"))
          do (loop for (operator edge interior) in
                                                (list (list "+" maximum (1- maximum))
                                                      (list "-" minimum (1+ minimum)))
                   for expression = (list :binop operator
                                          (list :parameter 1 :type width)
                                          (list :const 1 :type width) :type width)
                   for evaluate = (bind-simple-scalar-expression expression :scalar)
                   do (rove:ok (= (funcall evaluate interior) edge))
                      (rove:ok (eq (funcall evaluate +null+) +null+))
                      (rove:ok (equal (handler-case (funcall evaluate edge)
                                        (pg-error (condition)
                                          (list (pg-error-sqlstate condition)
                                                (pg-error-message condition))))
                                      (list "22003" (format nil "~a out of range" name)))))))

(cl-spec:defproperty reloptions-preserve-only-compatible-readers
    ((before (member :row-array :reloptions :privileges :column))
     (after (member :row-array :reloptions :privileges :column))
     (reset-p (member nil t))
     (threshold (range integer 0 1000)))
  (:about catalog-transaction-stage catalog-transaction-prepare-live-tables catalog-install-live-table-update)
  (:trials (:normal 100))
  (let* ((database (make-database :name "postgres" :oid 5))
         (table (make-pg-class :oid 10001 :name "policy" :relfilenode 73 :columns #()))
         (version (catalog-class-definition-version table))
         (transaction (make-catalog-transaction database))
         (edits (list before :reloptions after))
         (options (list :autovacuum_analyze_threshold threshold))
         (owner (if (member :privileges edits) 17000 +bootstrap-role-oid+))
         (acl (and (member :privileges edits) (sql-acldefault (char-code #\r) owner)))
         (reuse-p (not (or reset-p (member :column edits)))))
    (setf (gethash "policy" (database-tables database)) table)
    (dolist (edit edits)
      (let ((changed (copy-pg-class (catalog-transaction-lookup transaction :table "policy"))))
        (ecase edit
          (:row-array (setf (pg-class-row-array-name changed) "__policy"))
          (:reloptions (setf (pg-class-autovacuum-options changed) options))
          (:privileges (setf (pg-class-owner changed) owner (pg-class-acl changed) acl))
          (:column (setf (pg-class-columns changed)
                         (vector (make-pg-column :name "id" :type :int4 :attnum 1)))))
        (unless (eq edit :row-array) (incf (pg-class-definition-revision changed)))
        (catalog-transaction-stage transaction :table "policy" changed
                                   :metadata-change (unless (eq edit :column) edit))))
    (let ((view (copy-database database)))
      (setf (database-tables view) (catalog-transaction-merged-name-map transaction :table))
      (when reset-p (catalog-invalidate-reset-table-statistics view '(73)))
      (let* ((updates (catalog-transaction-prepare-live-tables transaction database view))
             (live (gethash "policy" (database-tables view)))
             (prepared (or (cdr (assoc table updates)) live)))
        (and (eq reuse-p (eq table live))
             (eq reuse-p (not (null updates)))
             (null (pg-class-autovacuum-options table))
             (null (pg-class-acl table))
             (= +bootstrap-role-oid+ (pg-class-owner table))
             (zerop (pg-class-definition-revision table))
             (equal options (pg-class-autovacuum-options prepared))
             (= (if reset-p 1 0) (pg-class-heap-generation prepared))
             (progn
               (dolist (update updates)
                 (catalog-install-live-table-update (car update) (cdr update)))
               (and (equal options (pg-class-autovacuum-options live))
                    (= owner (pg-class-owner live)) (equalp acl (pg-class-acl live))
                    (equal (and (member :row-array edits) "__policy") (pg-class-row-array-name live))
                    (= (pg-class-definition-revision live) (- (length edits) (count :row-array edits)))
                    (eq (not reuse-p) (catalog-class-definition-matches-p table version)))))))))

(rove:deftest table-metadata-publication
    (unit-check-property 'reloptions-preserve-only-compatible-readers
                         :seed 1516 :profile :normal :expected-trials 100))

(rove:deftest routine-catalog-overlay-keeps-replacement-private
    (let* ((database (make-database :name "postgres" :oid 5))
           (routine (make-pg-routine :oid 10001 :schema "public" :name "answer"
                                     :result-type :int4 :language :sql :source "SELECT 41"))
           (replacement (copy-pg-routine routine))
           (signature (pg-routine-signature routine))
           (transaction (make-catalog-transaction database)))
      (setf (gethash signature (database-routines database)) routine
            (pg-routine-source replacement) "SELECT 42"
            (pg-routine-generation replacement) 1)
      (index-database-routines database)
      (rove:ok (eq routine (catalog-transaction-find-by-oid transaction :routine 10001)))
      (rove:ok (null (catalog-transaction-find-by-oid transaction :routine 10001 t)))
      (catalog-transaction-stage transaction :routine signature replacement)
      (rove:ok (eq replacement (catalog-transaction-lookup transaction :routine signature)))
      (rove:ok (eq replacement (catalog-transaction-find-by-oid transaction :routine 10001)))
      (rove:ok (eq replacement (catalog-transaction-find-by-oid transaction :routine 10001 t)))
      (let ((prepared (catalog-transaction-prepare-database transaction database)))
        (rove:ok (eq routine (gethash signature (database-routines database))))
        (rove:ok (eq replacement (gethash signature (database-routines prepared))))
        (rove:ok (eq replacement (gethash 10001 (database-routine-oid-index prepared))))
        (let ((restored (database-from-sexp (database-to-sexp prepared))))
          (rove:ok (eq (gethash signature (database-routines restored))
                       (gethash 10001 (database-routine-oid-index restored))))
          (rove:ok (equal "SELECT 42"
                          (pg-routine-source (gethash 10001 (database-routine-oid-index restored))))))
        (rove:ok (null (catalog-transaction-deferred-deletes transaction prepared))))))

(rove:deftest extended-catalog-ddl-requires-rollbackable-execution
    (let* ((*backend* (make-backend :state :in-progress :implicit-query-block t))
           (ast (first (parse-statements "ALTER TABLE migration ALTER COLUMN payload SET STORAGE EXTERNAL")))
           (failure (handler-case
                        (progn (execute-statement nil ast :require-staged-ddl-p t) nil)
                      (pg-error (condition) condition))))
      (rove:ok (and failure (string= "0A000" (pg-error-sqlstate failure))))
      (rove:ok (search "cannot be staged" (princ-to-string failure)))))

(rove:deftest staged-ddl-checks-the-slot-before-object-specific-restrictions
    (let* ((*wal-replication-slots* (make-hash-table :test #'equal))
           (*wal-logical-catalog-event-interests* (make-hash-table :test #'eq))
           (*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (*logical-capture-force* nil)
           (*wal-level* :replica)
           (*wal-logical-info* nil)
           (*backend* (make-backend :xid 42 :state :in-progress))
           (database (make-database :name "ddl" :oid 91))
           (slot (make-wal-replication-slot :name "ddl" :database-oid 91
                                            :plugin "pg_lisp_transactional")))
      (flet ((admit (function &key apply)
               (let ((*applying-transaction-ddl* apply)
                     (transaction (make-catalog-transaction database)))
                 (handler-case
                     (with-write-catalog-locks
                       (funcall function transaction)
                       :admitted)
                   (pg-error (condition)
                     (list (pg-error-sqlstate condition) (pg-error-message condition)))))))
        (rove:ok (eq :admitted (admit #'admit-staged-view-ddl)))
        (rove:ok (equal '("0A000" "view DDL is unsupported during logical capture")
                        (admit #'admit-staged-view-ddl :apply t)))
        ;; Column evolution and foreign keys have publisher-only guards.
        (rove:ok (eq :admitted (admit #'admit-staged-column-evolution :apply t)))
        (rove:ok (eq :admitted (admit #'admit-staged-foreign-key-ddl :apply t)))
        (setf (gethash "ddl" *wal-replication-slots*) slot)
        (rove:ok (equal '("0A000" "routine DDL is unsupported during logical capture")
                        (admit #'admit-staged-routine-ddl)))
        (rove:ok (equal '("0A000" "foreign key DDL is unsupported during logical capture")
                        (admit #'admit-staged-foreign-key-ddl)))
        ;; A slot appearing after this XID skipped capture wins over the view error.
        (setf (gethash 42 *logical-capture-xid-modes*) :skip-written)
        (rove:ok (equal '("0A000" "transactional DDL requires compatible logical replication slots")
                        (admit #'admit-staged-view-ddl))))))

(rove:deftest routine-oid-registry-resolves-native-and-staged-descriptors
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (database (current-database))
           (routine (make-pg-routine :oid 10001 :schema "public" :name "answer"
                                     :result-type :int4 :language :sql :source "SELECT 41"))
           (replacement (copy-pg-routine routine))
           (signature (pg-routine-signature routine))
           (transaction (make-catalog-transaction database)))
      (setf (gethash signature (database-routines database)) routine
            (pg-routine-generation replacement) 1)
      (index-database-routines database)
      (multiple-value-bind (native metadata) (sql-routine-by-oid 605)
        (rove:ok (and (typep native 'scalar-builtin)
                      (equal (subseq metadata 0 3) '("set_masklen" (:inet :int4) 605)))))
      (rove:ok (equal (multiple-value-list (sql-routine-by-oid 10001)) (list routine)))
      (setf (backend-catalog-transaction *backend*) transaction)
      (catalog-transaction-stage transaction :routine signature replacement)
      (rove:ok (eq (sql-routine-by-oid 10001) replacement))
      (rove:ok (equal '(10001) (sql-regproc-candidates "answer" '("public"))))
      (rove:ok (eq replacement (find-routine-ddl-target transaction "answer" nil nil)))
      (multiple-value-bind (found oid) (sql-routine-by-signature "answer" '("public") nil transaction)
        (rove:ok (and (eq found replacement) (= oid 10001))))
      (catalog-transaction-stage transaction :routine signature nil)
      (rove:ok (null (sql-routine-by-oid 10001)))
      (rove:ok (null (sql-regproc-candidates "answer" '("public"))))
      (rove:ok (null (find-routine-ddl-target transaction "answer" nil nil)))
      (rove:ok (null (sql-routine-by-signature "answer" '("public") nil transaction)))
      (setf (backend-catalog-transaction *backend*) nil)
      (rove:ok (eq (sql-routine-by-oid 10001) routine))))

(rove:deftest routine-name-index-respects-accepted-map-and-private-overlay
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (database (current-database))
           (old (make-pg-routine :oid 10001 :schema "public" :name "answer"
                                 :argument-types '(:int4) :result-type :int4))
           (signature (pg-routine-signature old))
           (accepted (database-routines database))
           (current (copy-pg-routine old))
           (staged (copy-pg-routine old)))
      (setf (gethash signature accepted) old
            (pg-routine-generation current) 1
            (pg-routine-generation staged) 2
            (database-routines database) (make-hash-table :test #'equal)
            (gethash signature (database-routines database)) current)
      (index-database-routines database)
      (flet ((find-answer (&optional committed)
               (let ((matches nil))
                 (catalog-map-visible-routines-named
                  (lambda (key routine)
                    (rove:ok (equal signature key))
                    (push routine matches))
                  database "answer" committed)
                 matches)))
        (rove:ok (equal (find-answer) (list current)))
        (rove:ok (equal (find-answer accepted) (list old)))
        (let ((transaction (make-catalog-transaction database)))
          (setf (backend-catalog-transaction *backend*) transaction)
          (catalog-transaction-stage transaction :routine signature staged)
          (rove:ok (equal (find-answer) (list staged)))
          (rove:ok (equal (find-answer accepted) (list staged)))
          (catalog-transaction-stage transaction :routine signature nil)
          (rove:ok (null (find-answer)))
          (rove:ok (null (find-answer accepted)))))))

(cl-spec:defproperty column-version-agrees-with-encoding
    ((dropped (member nil t)) (missing (member nil t))
                              (collated (member nil t)) (constrained (member nil t)))
  (:about column-to-sexp column-matches-sexp-p)
  (:trials (:normal 100))
  (let* ((column (make-pg-column :attnum 1 :name "v" :type :varchar
                                 :not-null-constraint (when constrained "v_nn")
                                 :collation-oid (when collated 100)
                                 :missing-value (if missing "before" +null+)
                                 :dropped-p dropped))
         (saved (column-to-sexp column)))
    (and (column-matches-sexp-p column saved)
         (let ((changed (copy-pg-column column)))
           (setf (pg-column-default-expression changed)
                 (list :const (if missing (list :parameter 1) (cons :type :text))))
           (and (column-matches-sexp-p changed (column-to-sexp changed))
                (not (column-matches-sexp-p changed saved))))
         (not (column-matches-sexp-p column (butlast saved)))
         (not (column-matches-sexp-p column (append saved '(:unknown t))))
         (progn (setf (pg-column-missing-value column) (if missing +null+ "after"))
                (not (column-matches-sexp-p column saved))))))

(rove:deftest prepared-class-version-detects-nested-expression-changes
    (let* ((bytes (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(7 9)))
           (literal (list :const 5 :type :int4))
           (column (make-pg-column :attnum 1 :type :int4 :name "v"
                                   :default-expression (list :binop "+" literal '(:const 2 :type :int4))
                                   :missing-value 7))
           (check (list :const bytes :type :bytea))
           (table (make-pg-class :columns (vector column) :checks (list (cons "check_bytes" check))))
           (saved (catalog-class-definition-version table)))
      (flet ((current-p () (catalog-class-definition-matches-p table saved)))
        (setf (pg-column-name column) (copy-seq "v"))
        (rove:ok (current-p))
        (setf (second literal) 6)
        (rove:ng (current-p))
        (setf (second literal) 5)
        (rove:ok (current-p))
        (setf (aref bytes 1) 8)
        (rove:ng (current-p))
        (setf (second check) (copy-seq bytes)
              (aref (second check) 1) 9)
        (rove:ok (current-p))
        (setf (pg-column-missing-value column) 8)
        (rove:ng (current-p)))))

(rove:deftest prepared-class-version-follows-in-place-ddl
    (unit-check-property 'column-version-agrees-with-encoding :seed 1081)
  (let* ((column (make-pg-column :attnum 1 :name "v" :type :varchar :storage :extended))
         (table (make-pg-class :relfilenode 42 :columns (vector column) :indexes '(2)))
         (saved (catalog-relation-definition-version table)))
    (flet ((current-p () (catalog-class-definition-matches-p table saved)))
      (rove:ok (current-p))
      (setf (pg-class-columns table) #())
      (rove:ng (current-p))
      (setf (pg-class-columns table) (vector column (copy-pg-column column)))
      (rove:ng (current-p))
      (setf (pg-class-columns table) (vector (copy-pg-column column)))
      (rove:ok (current-p))
      (setf (pg-column-storage (aref (pg-class-columns table) 0)) :external)
      (rove:ng (current-p))
      (setf (pg-class-columns table) (vector column)
            (pg-class-indexes table) '(2 3))
      (rove:ng (current-p))
      (setf (pg-class-indexes table) '(2))
      (incf (pg-class-definition-revision table))
      (rove:ng (current-p)))))

(rove:deftest prepared-search-path-follows-session-setting
    (let* ((*backend* (make-backend))
           (*sql-search-path-cache* '(nil))
           (text (copy-seq "public, pg_catalog")))
      (setf (gethash "search_path" (backend-settings *backend*)) text)
      (let ((original (effective-sql-search-path)))
        (rove:ok (equal '("public" "pg_catalog") original))
        (rove:ok (eq original (effective-sql-search-path)))
        (fill text #\Space)
        (rove:ok (equal '("pg_catalog") (effective-sql-search-path)))
        (setf (gethash "search_path" (backend-settings *backend*)) "public, pg_catalog")
        (rove:ok (equal original (effective-sql-search-path))))
      (let ((*sql-search-path-cache* nil))
        (rove:ok (equal '("public" "pg_catalog") (effective-sql-search-path)))
        (rove:ok (null *sql-search-path-cache*)))))

(rove:deftest prepared-routine-binding-distinguishes-private-descriptors
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (database (current-database))
           (transaction (make-catalog-transaction database))
           (routine (make-pg-routine :oid 10001 :schema "public" :name "pick"
                                     :argument-types '(:int8) :generation 1))
           (signature (pg-routine-signature routine))
           (calls (make-hash-table :test #'eq))
           (bindings (make-prepared-routine-bindings :search-path (effective-sql-search-path) :calls calls)))
      (setf (gethash :call calls) routine
            (gethash signature (database-routines database)) routine
            (backend-catalog-transaction *backend*) transaction)
      (rove:ok (prepared-routine-bindings-current-p bindings))
      (catalog-transaction-stage transaction :routine signature (copy-pg-routine routine))
      (rove:ok (not (prepared-routine-bindings-current-p bindings)))
      (setf (backend-catalog-transaction *backend*) nil)
      (rove:ok (prepared-routine-bindings-current-p bindings))))

(rove:deftest stored-routine-cache-follows-published-map
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (*select-stored-routine-cache* :empty)
           (database (current-database))
           (first (make-pg-routine :oid 10001 :schema "public" :name "pick" :result-type :int4))
           (second (make-pg-routine :oid 10002 :schema "public" :name "choose" :result-type :int4))
           (replacement (copy-pg-routine first))
           (signature (pg-routine-signature first))
           (pick (list :func "pick" nil :routine-signature signature :routine-oid 10001))
           (choose (list :func "choose" nil :routine-signature (pg-routine-signature second) :routine-oid 10002)))
      (flet ((publish (pick-routine)
               (let ((map (make-hash-table :test #'equal)))
                 (setf (gethash signature map) pick-routine
                       (gethash (pg-routine-signature second) map) second
                       (database-routines database) map))))
        (publish first)
        (rove:ok (eq first (lookup-stored-routine-for-call pick)))
        (rove:ok (eq second (lookup-stored-routine-for-call choose)))
        (rove:ok (eq first (lookup-stored-routine-for-call pick)))
        (publish replacement)
        (rove:ok (eq replacement (lookup-stored-routine-for-call pick)))
        (let ((transaction (make-catalog-transaction database)))
          (setf (backend-catalog-transaction *backend*) transaction)
          (catalog-transaction-stage transaction :routine signature first)
          (rove:ok (eq first (lookup-stored-routine-for-call pick)))
          (setf (backend-catalog-transaction *backend*) nil))
        (dotimes (index 40)
          (let ((resolved (lookup-stored-routine-for-call (copy-list pick))))
            (rove:ok (eq resolved replacement))
            (rove:ok (<= (hash-table-count (select-stored-routine-cache-others *select-stored-routine-cache*))
                         8))))
        (let ((recreated (copy-pg-routine first)))
          (setf (pg-routine-oid recreated) 10003)
          (publish recreated))
        (rove:ok (signals-sqlstate-p "42883" (lookup-stored-routine-for-call pick))))))

(rove:deftest database-ddl-serializes-catalog-publication
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (original-save (symbol-function 'save-catalog))
           (saved nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'save-catalog)
                   (lambda (&key final-ddl-p applied-logical-event-id deferred-relations)
                     (assert (null deferred-relations))
                     (push (list (sb-thread:holding-mutex-p *write-lock*)
                                 (sb-thread:holding-mutex-p *catalog-lock*)
                                 final-ddl-p applied-logical-event-id)
                           saved)))
             (let* ((created (publish-database-change '(:type :create-database :name "startup_probe")))
                    (*backend* (make-backend :database "startup_probe")))
               (rove:ok (string= (database-name created) "startup_probe"))
               (rove:ok (eq created (startup-database "startup_probe")))
               (rove:ok (signals-sqlstate-p "3D000" (startup-database "absent")))
               (rove:ok (equal saved '((t t t nil))))))
        (setf (symbol-function 'save-catalog) original-save))))

(rove:deftest database-ddl-respects-durability-boundary
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (original-save (symbol-function 'save-catalog))
           (failure :before)
           (next (catalog-next-oid *catalog*))
           (saves 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'save-catalog)
                   (lambda (&key final-ddl-p applied-logical-event-id deferred-relations)
                     (assert (null deferred-relations))
                     (assert (and final-ddl-p (not applied-logical-event-id)))
                     (incf saves)
                     (when failure
                       (setf *catalog-save-error-after-durable-p* (eq failure :after))
                       (error "injected database save error"))))
             (flet ((fails-as-injected-p (type name)
                      (handler-case (progn (publish-database-change (list :type type :name name)) nil)
                        (error (condition)
                          (string= "injected database save error" (princ-to-string condition))))))
               (rove:ok (fails-as-injected-p :create-database "retry_probe"))
               (rove:ok (null (gethash "retry_probe" (catalog-databases *catalog*))))
               (rove:ok (= next (catalog-next-oid *catalog*)))
               (setf failure nil)
               (let ((db (publish-database-change '(:type :create-database :name "retry_probe"))))
                 (rove:ok (= next (database-oid db)))
                 (setf failure :after)
                 (rove:ok (fails-as-injected-p :create-database "durable_probe"))
                 (rove:ok (= (1+ next) (database-oid (get-database "durable_probe"))))
                 (setf failure :before)
                 (rove:ok (fails-as-injected-p :drop-database "retry_probe"))
                 (rove:ok (eq db (get-database "retry_probe")))
                 (setf failure :after)
                 (rove:ok (fails-as-injected-p :drop-database "retry_probe"))
                 (rove:ok (null (gethash "retry_probe" (catalog-databases *catalog*))))
                 (rove:ok (= (+ next 2) (catalog-next-oid *catalog*))))
               (rove:ok (= saves 5))))
        (setf (symbol-function 'save-catalog) original-save))))

(rove:deftest routine-default-dependency-validates-commit-image
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (callee (make-pg-routine :oid 10001 :schema "public" :name "seed"))
           (signature (pg-routine-signature callee))
           (call (list :func "seed" nil :type :int4 :routine-signature signature :routine-oid 10001))
           (caller (make-pg-routine :oid 10002 :schema "public" :name "dependent"
                                    :argument-types '(:int4)
                                    :argument-defaults (list (list :bound-default call))))
           (transaction (make-catalog-transaction database)))
      (setf (gethash signature (database-routines database)) callee)
      (catalog-transaction-stage transaction :routine (pg-routine-signature caller) caller)
      (rove:ok (zerop (hash-table-count (catalog-transaction-validate transaction database))))
      (catalog-transaction-stage transaction :routine signature nil)
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate transaction database)))))

(rove:deftest index-routine-dependency-validates-commit-image
    (dolist (placement '(:key :predicate))
      (let* ((*backend* nil)
             (database (make-database :name "postgres" :oid 5))
             (callee (make-pg-routine :oid 10001 :schema "public" :name "seed"))
             (signature (pg-routine-signature callee))
             (call (list :func "seed" nil :type :bool :routine-signature signature :routine-oid 10001))
             (table (make-pg-class :oid 10002 :name "source" :relfilenode 10002
                                   :columns (vector (make-pg-column :attnum 1 :name "v" :type :int4))))
             (index (make-pg-index :oid 10003 :name "dependent" :relfilenode 10003 :table-oid 10002
                                   :expression-keys (when (eq placement :key) (list 1 call))
                                   :predicate (when (eq placement :predicate) call)))
             (creation (make-catalog-transaction database))
             (drop (make-catalog-transaction database)))
        (setf (gethash signature (database-routines database)) callee
              (gethash "source" (database-tables database)) table)
        (catalog-transaction-stage creation :index "dependent" index)
        (rove:ok (eq table (gethash "source" (catalog-transaction-validate creation database))))
        ;; A concurrently dropped callee invalidates an index staged earlier.
        (remhash signature (database-routines database))
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate creation database)))
        (setf (gethash signature (database-routines database)) callee
              (gethash "dependent" (database-indexes database)) index)
        (catalog-transaction-stage drop :routine signature nil)
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate drop database)))
        (catalog-transaction-stage drop :index "dependent" nil)
        (rove:ok (eq table (gethash "source" (catalog-transaction-validate drop database)))))))

(rove:deftest routine-index-cascade-follows-bound-oids
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (root (make-pg-routine :oid 10001 :schema "public" :name "seed"
                                  :argument-types '(:int4)))
           (overload (make-pg-routine :oid 10002 :schema "public" :name "seed"
                                      :argument-types '(:int8)))
           (call (list :func "seed" (list '(:col 1 :type :int4)) :type :bool
                                                                 :routine-signature (pg-routine-signature root) :routine-oid 10001))
           (index (make-pg-index :oid 10003 :name "dependent" :table-oid 10004 :predicate call))
           (follower (make-pg-routine :oid 10005 :schema "public" :name "follower"
                                      :argument-types '(:regclass)
                                      :argument-defaults
                                      '((:bound-default (:const 10003 :type :regclass
                                                         :stored-relation-literal-oid 10003)))))
           (transaction (make-catalog-transaction database)))
      (dolist (routine (list root overload follower))
        (setf (gethash (pg-routine-signature routine) (database-routines database)) routine))
      (setf (gethash "dependent" (database-indexes database)) index)
      (rove:ok (null (routine-dependent-indexes transaction (list overload))))
      (multiple-value-bind (routines views expressions indexes)
          (plan-stored-regclass-cascade transaction nil :routine-roots (list root))
        (rove:ok (equal indexes (list index)))
        (rove:ok (and (= 2 (length routines)) (member root routines) (member follower routines)))
        (rove:ok (and (null views) (null expressions))))
      (catalog-transaction-stage transaction :index "dependent" nil)
      (rove:ok (null (routine-dependent-indexes transaction (list root))))))

(rove:deftest sql-routine-body-catalog-round-trip-and-callee-validation
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (callee (make-pg-routine :oid 10001 :schema "public" :name "seed"))
           (signature (pg-routine-signature callee))
           (reference (make-view-relation-reference :oid 10003 :name "source" :attributes '(1)))
           (body (make-pg-sql-routine-body
                  :syntax (list :atomic (list (list :type :select :from reference)))
                  :relation-dependencies '(10003) :attribute-dependencies '((10003 1))
                  :routine-dependencies '(10001) :sequence-dependencies '(10004)))
           (caller (make-pg-routine :oid 10002 :schema "public" :name "dependent"
                                    :language :sql :sql-body body :source ""))
           (encoded (routine-to-sexp caller))
           (restored (with-standard-io-syntax
                       (let ((*read-eval* nil))
                         (routine-from-sexp (read-from-string (prin1-to-string encoded))))))
           (restored-body (pg-routine-sql-body restored))
           (transaction (make-catalog-transaction database)))
      (rove:ok (equal encoded (routine-to-sexp restored)))
      (rove:ok (= 10003 (view-relation-reference-oid
                         (getf (first (second (pg-sql-routine-body-syntax restored-body))) :from))))
      (let ((legacy (routine-to-sexp callee)))
        (rove:ok (not (member :sql-body legacy)))
        (rove:ok (null (pg-routine-sql-body (routine-from-sexp legacy)))))
      (setf (gethash signature (database-routines database)) callee
            (gethash "source" (database-tables database))
            (make-pg-class :oid 10003 :name "source"
                           :columns (vector (make-pg-column :attnum 1 :name "n" :type :int4)))
            (gethash "counter" (database-sequences database))
            (make-pg-sequence :oid 10004 :name "counter"))
      (let ((caller-signature (pg-routine-signature restored)))
        (setf (gethash caller-signature (database-routines database)) restored)
        (rove:ok (equal (routine-dependents transaction (list callee)) (list restored)))
        (remhash caller-signature (database-routines database))
        (catalog-transaction-stage transaction :routine caller-signature restored))
      (rove:ok (eq (gethash "source" (database-tables database))
                   (gethash "source" (catalog-transaction-validate transaction database))))
      (catalog-transaction-stage transaction :routine signature nil)
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate transaction database)))))

(rove:deftest sql-routine-body-validates-bound-relation-columns-and-sequences
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (column (make-pg-column :attnum 1 :name "n" :type :int4 :typmod -1))
           (table (make-pg-class :oid 10001 :name "source" :columns (vector column)))
           (sequence (make-pg-sequence :oid 10002 :name "counter"))
           (routine (make-pg-routine :oid 10003 :schema "public" :name "reader"
                                     :sql-body (make-pg-sql-routine-body
                                                :relation-dependencies '(10001)
                                                :attribute-dependencies '((10001 1 :int4 -1))
                                                :sequence-dependencies '(10002))))
           (signature (pg-routine-signature routine))
           (create (make-catalog-transaction database))
           (drop-table (make-catalog-transaction database))
           (drop-column (make-catalog-transaction database))
           (drop-sequence (make-catalog-transaction database))
           (rename (make-catalog-transaction database))
           (change-type (make-catalog-transaction database))
           (changed-table (copy-pg-class table))
           (without-column (copy-pg-class table))
           (renamed (copy-pg-class table)))
      (flet ((rejected (transaction detail)
               (handler-case (progn (catalog-transaction-validate transaction database) nil)
                 (pg-error (condition)
                   (and (equal (pg-error-sqlstate condition) "40001")
                        (search detail (pg-error-message condition)))))))
        (setf (gethash "source" (database-tables database)) table
              (gethash "counter" (database-sequences database)) sequence
              (pg-class-name renamed) "renamed"
              (pg-class-columns without-column) #()
              (pg-class-columns changed-table)
              (vector (make-pg-column :attnum 1 :name "n" :type :int8 :typmod -1)))
        (catalog-transaction-stage create :routine signature routine)
        (catalog-transaction-stage drop-table :table "source" nil)
        (catalog-transaction-stage drop-column :table "source" without-column)
        (catalog-transaction-stage drop-sequence :sequence "counter" nil)
        (catalog-transaction-stage rename :table "source" nil)
        (catalog-transaction-stage rename :table "renamed" renamed)
        (catalog-transaction-stage change-type :table "source" changed-table)
        (rove:ok (eq table (gethash "source" (catalog-transaction-validate create database))))
        (setf (gethash signature (database-routines database)) routine)
        (rove:ok (rejected drop-table "relation with OID 10001 referenced by function reader"))
        (rove:ok (rejected drop-column "column of relation with OID 10001 referenced by function reader"))
        (rove:ok (rejected drop-sequence "sequence with OID 10002 referenced by function reader"))
        (rove:ok (eq renamed (gethash "renamed" (catalog-transaction-validate rename database))))
        (rove:ok (rejected change-type "type of column of relation with OID 10001 referenced by function reader"))
        (remhash signature (database-routines database))
        (setf (gethash "source" (database-tables database)) changed-table)
        (rove:ok (rejected create "type of column of relation with OID 10001 referenced by function reader"))
        (setf (gethash "source" (database-tables database)) without-column)
        (rove:ok (rejected create "column of relation with OID 10001 referenced by function reader"))
        (setf (gethash "source" (database-tables database)) table
              (gethash "counter" (database-sequences database))
              (make-pg-sequence :oid 10004 :name "counter"))
        (rove:ok (rejected create "sequence with OID 10002 referenced by function reader")))))

(rove:deftest routine-default-rejects-recreated-sequence-at-commit
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (sequence (make-pg-sequence :name "seed" :oid 10001))
           (routine (make-pg-routine :oid 10002 :schema "public" :name "dependent"
                                     :argument-types '(:int8)
                                     :argument-defaults
                                     '((:bound-default
                                        (:func "nextval" ((:const "seed" :type :text))
                                         :type :int8)))))
           (transaction (make-catalog-transaction database)))
      (setf (gethash "seed" (database-sequences database)) sequence)
      (let ((dependencies (catalog-routine-sequence-dependencies database routine)))
        (rove:ok (equal '(("seed" . 10001)) dependencies))
        (catalog-transaction-stage transaction :routine (pg-routine-signature routine) routine
                                   :routine-sequence-dependencies dependencies)
        (rove:ok (zerop (hash-table-count (catalog-transaction-validate transaction database))))
        (remhash "seed" (database-sequences database))
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate transaction database)))
        (setf (gethash "seed" (database-sequences database))
              (make-pg-sequence :name "seed" :oid 10003))
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate transaction database))))))

(rove:deftest native-routine-namespaces-survive-catalog-publication
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (oid 1397)
           (writer (make-catalog-transaction database))
           (rival (make-catalog-transaction database))
           (creator (make-catalog-transaction database))
           (conflicting (make-pg-routine :oid 19999 :schema "public" :name "abs"
                                         :argument-types '(:int4) :result-type :int4)))
      (rove:ok (= 11 (sql-native-routine-namespace-oid oid database)))
      (catalog-transaction-stage writer :native-routine-namespace oid 2200)
      (catalog-transaction-stage rival :native-routine-namespace oid 2200)
      (catalog-transaction-stage creator :routine (pg-routine-signature conflicting) conflicting)
      (rove:ok (= 2200 (sql-native-routine-namespace-oid oid database writer)))
      (rove:ok (= 11 (sql-native-routine-namespace-oid oid database)))
      (rove:ok (= oid (nth-value 1 (sql-routine-by-signature "abs" '("public") '(:int4) writer))))
      (rove:ok (null (sql-routine-by-signature "abs" '("pg_catalog") '(:int4) writer)))
      (let ((*catalog* (make-catalog :next-oid 20000))
            (*backend* (make-backend)))
        (setf (gethash "postgres" (catalog-databases *catalog*)) database
              (backend-catalog-transaction *backend*) writer)
        (rove:ok (equal "public" (nth-value 2 (sql-routine-identity-by-oid oid))))
        (rove:ok (equal (list oid) (sql-regproc-candidates "abs" '("public") '(:int4))))
        (rove:ok (search "CREATE OR REPLACE FUNCTION public.abs(integer)" (sql-get-functiondef oid)))
        (rove:ok (find (vector 1255 oid 0 2615 2200 0 (char-code #\n))
                       (sql-dependency-rows) :test #'equalp))
        (let ((row (find oid (sql-native-procedure-rows nil) :key (lambda (item) (aref item 0)))))
          (rove:ok (= 2200 (aref row 2))))
        (let ((checkpoint (capture-catalog-savepoint writer)))
          (catalog-transaction-stage writer :native-routine-namespace oid nil)
          (rove:ok (= 11 (sql-native-routine-namespace-oid oid)))
          (restore-catalog-savepoint *backend* checkpoint)
          (rove:ok (= 2200 (sql-native-routine-namespace-oid oid)))))
      (let* ((created (catalog-transaction-prepare-database creator database))
             (later-move (make-catalog-transaction created)))
        (catalog-transaction-stage later-move :native-routine-namespace oid 2200)
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database later-move created))))
      (let* ((image (catalog-transaction-prepare-database writer database))
             (restored (database-from-sexp (database-to-sexp image)))
             (move-back (make-catalog-transaction restored)))
        (rove:ok (null (catalog-transaction-deferred-deletes writer image)))
        (rove:ok (= 2200 (sql-native-routine-namespace-oid oid restored)))
        (setf (database-native-routine-namespaces database)
              (database-native-routine-namespaces image))
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database rival database)))
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database creator database)))
        (catalog-transaction-stage move-back :native-routine-namespace oid nil)
        (let ((bootstrap (catalog-transaction-prepare-database move-back restored)))
          (rove:ok (= 11 (sql-native-routine-namespace-oid oid bootstrap)))
          (rove:ok (null (getf (database-to-sexp bootstrap) :native-routine-namespaces)))))))

(rove:deftest native-routine-name-overrides-survive-catalog-publication
    (let* ((*catalog* (make-catalog :next-oid 20000))
           (*backend* (make-backend))
           (database (make-database :name "postgres" :oid 5))
           (writer (make-catalog-transaction database))
           (creator (make-catalog-transaction database))
           (oid 1397)
           (name "visible_abs")
           (conflicting (make-pg-routine :oid 19999 :schema "public" :name name
                                         :argument-types '(:int4) :result-type :int4)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database)
      (catalog-transaction-stage writer :native-routine-namespace oid (cons 2200 name))
      (catalog-transaction-stage creator :routine (pg-routine-signature conflicting) conflicting)
      (rove:ok (null (sql-routine-by-signature name '("public") '(:int4))))
      (let ((checkpoint (capture-catalog-savepoint writer)))
        (setf (backend-catalog-transaction *backend*) writer)
        (rove:ok (= oid (nth-value 1 (sql-routine-by-signature name '("public") '(:int4)))))
        (rove:ok (null (sql-routine-by-signature "abs" '("pg_catalog") '(:int4))))
        (rove:ok (equal (list oid) (sql-regproc-candidates name '("public"))))
        (rove:ok (equal name (sql-routine-identity-by-oid oid)))
        (rove:ok (search "FUNCTION public.visible_abs(integer)" (sql-get-functiondef oid)))
        (let ((row (find oid (sql-native-procedure-rows nil) :key (lambda (item) (aref item 0)))))
          (rove:ok (equal name (aref row 1)))
          (rove:ok (= 2200 (aref row 2))))
        (let* ((ast (first (parse-statements "SELECT public.visible_abs(-7::int4)")))
               (raw (getf (first (getf ast :targets)) :expr))
               (analyzed (analyze-function-expression raw nil))
               (binding (analyzed-native-call-binding raw analyzed (cdddr analyzed))))
          (rove:ok (= 7 (eval-expr analyzed nil)))
          (rove:ok (search "public.visible_abs"
                           (catalog-render-expression-call analyzed (constantly "argument") t)))
          (catalog-transaction-stage writer :native-routine-namespace oid nil)
          (rove:ok (= 7 (eval-expr (analyze-function-expression raw nil binding) nil))))
        (rove:ok (equal "abs" (sql-routine-identity-by-oid oid)))
        (restore-catalog-savepoint *backend* checkpoint))
      (let* ((created (catalog-transaction-prepare-database creator database))
             (image (catalog-transaction-prepare-database writer database))
             (restored (database-from-sexp (database-to-sexp image))))
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database writer created)))
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database creator image)))
        (rove:ok (equal name (sql-native-routine-visible-name oid "abs" restored nil)))
        (rove:ok (= 2200 (sql-native-routine-namespace-oid oid restored nil)))
        (let ((rename (make-catalog-transaction restored))
              (reset (make-catalog-transaction restored)))
          (catalog-transaction-stage rename :native-routine-namespace oid (cons 2200 "second_abs"))
          (catalog-transaction-stage reset :native-routine-namespace oid nil)
          (catalog-transaction-stage rename :native-routine-namespace oid (cons 2200 "final_abs"))
          (let ((renamed (catalog-transaction-prepare-database rename restored))
                (bootstrap (catalog-transaction-prepare-database reset restored)))
            (rove:ok (equal "final_abs" (sql-native-routine-visible-name oid "abs" renamed nil)))
            (rove:ok (equal "abs" (sql-native-routine-visible-name oid "abs" bootstrap nil)))
            (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database reset renamed)))
            (let* ((created (make-pg-routine :oid 19998 :schema "pg_catalog" :name "abs"
                                             :argument-types '(:int4) :result-type :int4))
                   (creator (make-catalog-transaction restored)))
              (catalog-transaction-stage creator :routine (pg-routine-signature created) created)
              (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database creator bootstrap)))
              (let ((created-image (catalog-transaction-prepare-database creator restored)))
                (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database reset created-image))))))))))

(rove:deftest native-routine-replacement-catalog-identity
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (database (current-database))
           (oid 1397)
           (signature '("public" "abs" (:int4)))
           (writer (make-catalog-transaction database))
           (replacement (make-pg-routine :oid oid :schema "public" :name "abs"
                                         :argument-types '(:int4) :result-type :int4
                                         :language :sql :owner "postgres" :source "SELECT 19")))
      (catalog-transaction-stage writer :routine signature replacement)
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database writer database)))
      (catalog-transaction-stage writer :native-routine-namespace oid 2200)
      (let ((malformed (make-catalog-transaction database)))
        (catalog-transaction-stage malformed :native-routine-namespace oid 2200)
        (catalog-transaction-stage malformed :routine signature replacement)
        (catalog-transaction-stage malformed :routine '("public" "abs_alias" (:int4)) replacement)
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database malformed database))))
      (rove:ok (scalar-builtin-p (sql-routine-by-oid oid)))
      (let ((checkpoint (capture-catalog-savepoint writer)))
        (setf (backend-catalog-transaction *backend*) writer)
        (rove:ok (eq replacement (sql-routine-by-oid oid)))
        (rove:ok (eq replacement (sql-routine-by-signature "abs" '("public") '(:int4) writer)))
        (let ((fresh (with-write-lock
                       (analyze-expr '(:func "abs" ((:cast (:numeric-literal "7") :int4 -1)) :schema "public") nil)))
              (saved (with-write-lock
                       (analyze-expr '(:func "abs" ((:cast (:numeric-literal "7") :int4 -1)) :schema "pg_catalog"
                                       :view-routine-binding (:native-scalar :int4))
                                     nil))))
          (rove:ok (equal signature (getf (cdddr fresh) :routine-signature)))
          (rove:ok (equal signature (getf (cdddr saved) :routine-signature)))
          (rove:ok (= 19 (eval-expr fresh #())))
          (rove:ok (= 19 (eval-expr saved #())))
          (let ((noninline (copy-pg-routine replacement)))
            (setf (pg-routine-source noninline) "SELECT 1; SELECT 41")
            (catalog-transaction-stage writer :routine signature noninline)
            (let ((fresh (analyze-expr '(:func "abs" ((:cast (:numeric-literal "7") :int4 -1))
                                         :schema "public") nil)))
              (rove:ok (= 7 (eval-expr fresh #()))))
            (catalog-transaction-stage writer :routine signature replacement))
          (let ((immutable (copy-pg-routine replacement)))
            (setf (pg-routine-volatility immutable) :immutable)
            (catalog-transaction-stage writer :routine signature immutable)
            (let ((literal (analyze-expr '(:func "abs" ((:cast (:numeric-literal "7") :int4 -1))
                                           :schema "public") nil)))
              (rove:ok (= 7 (eval-expr literal #()))))
            (catalog-transaction-stage writer :routine signature replacement)))
        (rove:ok (null (sql-routine-by-signature "abs" '("pg_catalog") '(:int4) writer)))
        (let ((descriptors nil))
          (map-routine-signature-candidates
           (lambda (descriptor candidate-oid types schema)
             (declare (ignore types schema))
             (when (= candidate-oid oid) (push descriptor descriptors)))
           "abs" '("public" "pg_catalog") writer t)
          (rove:ok (equal (list replacement) descriptors)))
        (rove:ok (= 1 (count oid (sql-procedure-rows) :key (lambda (row) (aref row 0)))))
        (rove:ok (= 1 (count (vector 1255 oid 0 2615 2200 0 (char-code #\n))
                             (sql-dependency-rows) :test #'equalp)))
        (catalog-transaction-stage writer :routine signature nil)
        (rove:ok (scalar-builtin-p (sql-routine-by-oid oid)))
        (restore-catalog-savepoint *backend* checkpoint)
        (rove:ok (eq replacement (sql-routine-by-oid oid))))
      (let* ((image (catalog-transaction-prepare-database writer database))
             (restored (database-from-sexp (database-to-sexp image)))
             (move (make-catalog-transaction restored)))
        (setf (gethash "postgres" (catalog-databases *catalog*)) restored
              (backend-catalog-transaction *backend*) nil)
        (rove:ok (equal "SELECT 19" (pg-routine-source (sql-routine-by-oid oid))))
        (catalog-transaction-stage move :native-routine-namespace oid nil)
        (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database move restored))))))

(rove:deftest stored-variadic-call-packs-only-expanded-operands
    (let ((routine (make-pg-routine :oid 19999 :schema "public" :name "variadic_probe"
                                    :argument-types '(:int4 :int4-array)
                                    :argument-names '("fixed" "rest")
                                    :argument-defaults '(nil nil)
                                    :parameter-modes '(:in :variadic)
                                    :result-type :int4)))
      (flet ((arguments (sql)
               (let* ((ast (first (parse-statements sql)))
                      (raw (getf (first (getf ast :targets)) :expr))
                      (call (analyze-stored-routine-call (second raw) (third raw) nil
                                                         (list routine) (cdddr raw))))
                 (rove:ok (getf (cdddr call) :variadic))
                 (third call))))
        (let* ((inputs (arguments "SELECT variadic_probe(10, 20, NULL, 40)"))
               (array (eval-expr (second inputs) #())))
          (rove:ok (= (length inputs) 2))
          (rove:ok (equalp (sql-array-elements array) (vector 20 +null+ 40))))
        (let* ((inputs (arguments "SELECT variadic_probe(10, VARIADIC '[0:1]={20,40}'::integer[])"))
               (array (eval-expr (second inputs) #())))
          (rove:ok (equal (sql-array-lower-bounds array) '(0)))
          (rove:ok (equalp (sql-array-elements array) #(20 40))))
        (let ((inputs (arguments "SELECT variadic_probe(10, VARIADIC NULL::integer[])")))
          (rove:ok (eq +null+ (eval-expr (second inputs) #())))))
      (rove:ok (null (stored-routine-argument-layout routine '((:const 10)))))
      (rove:ok (null (stored-routine-argument-layout routine '((:const 10) (:named-arg "rest" (:const 20))))))))

(rove:deftest stored-variadic-ranking-uses-effective-call-types
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (variadic (make-pg-routine :oid 19998 :schema "public" :name "variadic_probe"
                                      :argument-types '(:int4 :int4-array)
                                      :parameter-modes '(:in :variadic)))
           (fixed (make-pg-routine :oid 19999 :schema "public" :name "variadic_probe"
                                   :argument-types '(:int4 :int4)))
           (supplied '((:const 10 :type :int4) (:const 20 :type :int4))))
      (multiple-value-bind (stored native)
          (visible-positional-routine-overloads (list variadic fixed) nil 2 "public")
        (rove:ok (equal (list fixed) stored))
        (rove:ok (equal (list fixed)
                        (rank-positional-callable-candidates supplied supplied stored native t))))
      (let ((three (append supplied '((:const 30 :type :int4)))))
        (rove:ok (equal '(:int4 :int4 :int4) (positional-routine-parameter-types variadic three)))
        (rove:ok (equal (list variadic)
                        (rank-positional-callable-candidates three three (list variadic fixed) nil t))))
      (let ((explicit '((:const 10 :type :int4) (:const nil :type :int4-array))))
        (rove:ok (equal (list variadic)
                        (rank-positional-callable-candidates explicit explicit (list variadic fixed) nil t t))))
      (let ((earlier (copy-pg-routine variadic)))
        (setf (pg-routine-schema earlier) "pg_catalog")
        (rove:ok (equal (list earlier)
                        (visible-positional-routine-overloads (list earlier fixed) nil 2))))))

(rove:deftest stored-view-native-variadic-binding-keeps-its-array
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (*select-set-functions-allowed-p* t)
           (database (current-database))
           (transaction (make-catalog-transaction database))
           (native (sql-native-procedure-by-oid 6119))
           (replacement (make-pg-routine :oid 6119 :schema "pg_catalog" :name "pg_get_publication_tables"
                                         :argument-types '(:text-array) :result-type :record
                                         :result-fields (native-builtin-output-fields native)
                                         :returns-set-p t))
           (raw '(:func "pg_get_publication_tables"
                  ((:cast (:array-literal ((:const "first_pub") (:const "second_pub"))) :text-array -1))
                  :variadic t
                  :schema "pg_catalog" :view-routine-binding (:native-scalar :text-array)))
           (definition (make-pg-view-definition
                        :query (list :type :select :targets (list (list :expr raw)))))
           (restored (view-definition-from-sexp (view-definition-to-sexp definition)))
           (target (getf (first (getf (pg-view-definition-query restored) :targets)) :expr)))
      (catalog-transaction-stage transaction :routine (pg-routine-signature replacement) replacement)
      (setf (gethash "postgres" (catalog-databases *catalog*))
            (catalog-transaction-prepare-database transaction database))
      (let* ((call (analyze-expr target nil))
             (arguments (third call))
             (array (eval-expr (first arguments) #())))
        (rove:ok (= 6119 (getf (cdddr call) :routine-oid)))
        (rove:ok (= 1 (length arguments)))
        (rove:ok (equalp #("first_pub" "second_pub") (sql-array-elements array))))))

(rove:deftest stored-view-call-preserves-explicit-array-bounds
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (database (current-database))
           (oid 19998)
           (signature '("public" "saved_array" (:int4-array)))
           (routine (make-pg-routine :oid oid :schema "public" :name "saved_array"
                                     :argument-types '(:int4-array) :result-type :int4))
           (transaction (make-catalog-transaction database)))
      (setf (backend-catalog-transaction *backend*) transaction)
      (catalog-transaction-stage transaction :routine signature routine)
      (flet ((saved-array (operands)
               (let* ((raw (list :func "saved_array" operands :variadic t :schema "public"
                                                              :view-routine-binding (cons oid signature)))
                      (definition (make-pg-view-definition
                                   :query (list :type :select :targets (list (list :expr raw)))))
                      (restored (view-definition-from-sexp (view-definition-to-sexp definition)))
                      (target (getf (first (getf (pg-view-definition-query restored) :targets)) :expr))
                      (call (analyze-expr target nil)))
                 (eval-expr (first (third call)) #()))))
        (rove:ok (equalp #(10 20) (sql-array-elements (saved-array (pack-raw-view-variadic-tail '((:const 10) (:const 20)) 0 :int4-array)))))
        (rove:ok (equalp #(10) (sql-array-elements (saved-array (pack-raw-view-variadic-tail '((:const 10)) 0 :int4-array)))))
        (let ((variadic (copy-pg-routine routine)))
          (setf (pg-routine-parameter-modes variadic) '(:variadic))
          (catalog-transaction-stage transaction :routine signature variadic)
          (let ((array (saved-array '((:cast (:const "[0:1]={10,20}") :int4-array -1)))))
            (rove:ok (equal '(0) (sql-array-lower-bounds array)))
            (rove:ok (equalp #(10 20) (sql-array-elements array))))))))

(rove:deftest sequence-drop-catalog-image-keeps-other-sequence-state-live
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (doomed (make-pg-sequence :name "doomed" :oid 10001))
           (retained (make-pg-sequence :name "retained" :oid 10002 :last-value 11))
           (transaction (make-catalog-transaction database))
           (sequences (database-sequences database)))
      (setf (gethash "doomed" sequences) doomed
            (gethash "retained" sequences) retained)
      (catalog-transaction-stage transaction :sequence "doomed" nil)
      (rove:ok (null (catalog-transaction-lookup transaction :sequence "doomed")))
      (rove:ok (eq doomed (gethash "doomed" sequences)))
      (let* ((image (catalog-transaction-prepare-database transaction database))
             (remaining (database-sequences image)))
        (rove:ok (null (gethash "doomed" remaining)))
        (rove:ok (eq retained (gethash "retained" remaining)))
        (setf (pg-sequence-last-value retained) 12)
        (rove:ok (= 12 (pg-sequence-last-value (gethash "retained" remaining))))
        (rove:ok (null (catalog-transaction-deferred-deletes transaction image))))))

(rove:deftest sequence-drop-validates-concurrent-publication-membership
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (sequence (make-pg-sequence :name "doomed" :oid 10001))
           (publication (make-pg-publication :name "publisher" :sequences '("doomed") :generation 0))
           (transaction (make-catalog-transaction database)))
      (setf (gethash "doomed" (database-sequences database)) sequence)
      (catalog-transaction-stage transaction :sequence "doomed" nil)
      (setf (gethash "publisher" (database-publications database)) publication)
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-prepare-database transaction database)))
      (catalog-transaction-remove-publication-sequences transaction '("doomed"))
      (let* ((image (catalog-transaction-prepare-database transaction database))
             (replacement (gethash "publisher" (database-publications image))))
        (rove:ok (null (pg-publication-sequences replacement)))
        (rove:ok (equal '("doomed") (pg-publication-sequences publication))))))

(rove:deftest cascade-rejects-stale-table-expression-plan
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (database (current-database))
           (transaction (make-catalog-transaction database))
           (routine (make-pg-routine :oid 10001 :schema "public" :name "seed"))
           (call (list :func "seed" nil :type :int4 :routine-oid 10001))
           (column (make-pg-column :name "x" :type :int4 :attnum 1 :default-expression call))
           (table (make-pg-class :name "dependent" :oid 10002 :relfilenode 10002
                                 :columns (vector column))))
      (setf (backend-catalog-transaction *backend*) transaction
            (gethash "dependent" (database-tables database)) table)
      (let ((dependency (first (table-expression-drop-dependencies transaction (list routine)))))
        (rove:ok dependency)
        (let ((replacement (copy-pg-column column)))
          (setf (pg-column-default-expression replacement) '(:const 42 :type :int4)
                (pg-class-columns table) (vector replacement))
          (rove:ok (signals-sqlstate-p "40001" (stage-dependent-table-expression-drop transaction dependency)))
          (rove:ok (eq replacement (aref (pg-class-columns table) 0)))))))

(rove:deftest bound-routine-default-retains-native-resolution
    (let* ((*catalog* (make-bootstrap-catalog))
           (*backend* (make-backend))
           (database (current-database))
           (transaction (make-catalog-transaction database))
           (shadow (make-pg-routine :oid 10001 :schema "public" :name "length"
                                    :argument-types '(:text) :result-type :int4))
           (select (first (parse-statements "SELECT length('a')")))
           (raw (getf (first (getf select :targets)) :expr))
           (default (list :bound-default (analyze-expr raw nil))))
      (setf (backend-catalog-transaction *backend*) transaction)
      (set-config-value "search_path" "public, pg_catalog" nil)
      (catalog-transaction-stage transaction :routine (pg-routine-signature shadow) shadow)
      (rove:ok (= 10001 (catalog-routine-call-oid (analyze-expr raw nil))))
      (rove:ok (= 1 (eval-expr (analyze-routine-argument-default default) #())))))

(rove:deftest table-routine-dependency-validates-both-commit-orders
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (routine (make-pg-routine :oid 10001 :schema "public" :name "seed"))
           (signature (pg-routine-signature routine))
           (call (list :func "seed" nil :type :int4 :routine-signature signature :routine-oid 10001))
           (table (make-pg-class :oid 10002 :name "dependent"
                                 :columns (vector (make-pg-column :name "x" :type :int4
                                                                  :default-expression call))))
           (create (make-catalog-transaction database))
           (drop (make-catalog-transaction database)))
      (setf (gethash signature (database-routines database)) routine)
      (catalog-transaction-stage create :table "dependent" table)
      (catalog-transaction-stage drop :routine signature nil)
      (rove:ok (eq table (gethash "dependent" (catalog-transaction-validate create database))))
      (rove:ok (zerop (hash-table-count (catalog-transaction-validate drop database))))
      (remhash signature (database-routines database))
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate create database)))
      (setf (gethash signature (database-routines database)) routine
            (gethash "dependent" (database-tables database)) table)
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate drop database)))))

(rove:deftest routine-ddl-staging-retains-oid-and-input-metadata
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (routine (make-pg-routine :oid 10001 :schema "public" :name "answer"
                                     :argument-types '(:int4) :argument-names '("n")
                                     :result-type :int4 :language :sql :owner "postgres"
                                     :source "SELECT $1"))
           (signature (pg-routine-signature routine))
           (transaction (make-catalog-transaction database))
           (create (first (parse-statements
                           "CREATE OR REPLACE FUNCTION public.answer(n integer DEFAULT 42) RETURNS integer AS $$SELECT $1$$ LANGUAGE sql STRICT IMMUTABLE")))
           (drop (first (parse-statements "DROP FUNCTION public.answer(integer)"))))
      (setf (gethash signature (database-routines database)) routine)
      (multiple-value-bind (replacement statements)
          (prepare-scalar-sql-routine-ddl transaction create)
        (validate-scalar-sql-routine-body replacement statements)
        (catalog-transaction-stage transaction :routine signature replacement)
        (rove:ok (= 10001 (pg-routine-oid replacement)))
        (rove:ok (= 1 (pg-routine-generation replacement)))
        (rove:ok (pg-routine-strict-p replacement))
        (rove:ok (eq :immutable (pg-routine-volatility replacement)))
        (rove:ok (equal '(("n") ((:bound-default (:const 42 :type :int4 :typmod -1))))
                        (list (pg-routine-argument-names replacement)
                              (pg-routine-argument-defaults replacement))))
        (rove:ok (= 23 (evaluate-stored-scalar-routine replacement '(23))))
        (rove:ok (eq +null+ (evaluate-stored-scalar-routine replacement (list +null+))))
        (rove:ok (eq replacement (catalog-transaction-lookup transaction :routine signature)))
        (rove:ok (equal (list replacement) (collect-sql-routines-to-drop transaction drop #'identity)))
        (catalog-transaction-stage transaction :routine signature nil))
      (rove:ok (null (catalog-transaction-lookup transaction :routine signature)))
      (rove:ok (eq routine (gethash signature (database-routines database))))))

(rove:deftest routine-ddl-rejects-a-changed-staging-baseline
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (transaction (make-catalog-transaction database))
           (original (make-pg-routine :oid 10001 :schema "public" :name "answer"
                                      :result-type :int4 :language :sql :owner "postgres"
                                      :source "SELECT 1"))
           (signature (pg-routine-signature original))
           (routines (database-routines database))
           (create (first (parse-statements
                           "CREATE OR REPLACE FUNCTION answer() RETURNS integer LANGUAGE sql AS $$SELECT 2$$"))))
      (setf (gethash signature routines) original)
      (multiple-value-bind (candidate statements prior)
          (prepare-scalar-sql-routine-ddl transaction create)
        (validate-scalar-sql-routine-body candidate statements)
        (rove:ok (eq original prior))
        (let ((published (copy-pg-routine original)))
          (setf (pg-routine-generation published) 1
                (pg-routine-source published) "SELECT 3"
                (gethash signature routines) published)
          (dolist (stale-baseline (list nil original))
            (rove:ok (signals-sqlstate-p "40001" (stage-validated-sql-routine transaction candidate stale-baseline nil)))
            (rove:ok (eq published (catalog-transaction-lookup transaction :routine signature))))
          (multiple-value-bind (retry statements prior)
              (prepare-scalar-sql-routine-ddl transaction create)
            (validate-scalar-sql-routine-body retry statements)
            (stage-validated-sql-routine transaction retry prior nil)
            (rove:ok (= (pg-routine-oid retry) (pg-routine-oid published)))
            (rove:ok (= 2 (pg-routine-generation retry)))
            (rove:ok (eq retry (catalog-transaction-lookup transaction :routine signature))))))))

(rove:deftest expression-index-uses-typed-parameter-after-independent-predicate-proof
    (let* ((*query-parameter-types* #(:text :int4))
           (table (make-pg-class :oid 101 :name "events"
                                 :statistics (make-pg-table-statistics :row-count 1200)
                                 :columns (vector
                                           (make-pg-column :name "active" :type :int4 :attnum 1)
                                           (make-pg-column :name "label" :type :text :attnum 2))))
           (definition (first (parse-statements
                               "CREATE UNIQUE INDEX idx ON events (active, lower(label)) WHERE active = 1")))
           (index (make-analyzed-index-object 102 "idx" table definition)))
      (flet ((path (sql)
               (let* ((where (getf (first (parse-statements sql)) :where))
                      (conjuncts (where-conjuncts (analyze-expr where table))))
                 (expression-index-equality-path table index conjuncts))))
        (let* ((path (path "SELECT label FROM events WHERE active = 1 AND lower(label) = $1"))
               (range (and path (select-scan-path-range path))))
          (rove:ok range)
          (when range
            (let ((*query-parameter-values* #("target")))
              (let* ((resolved (resolve-select-index-range table path range #()))
                     (prefix (btree-scan-bound-prefix (select-index-range-lower resolved))))
                (rove:ok (equalp prefix (encode-index-key '(1 "target") '(:int4 :text))))))
            (let ((*query-parameter-values* (vector +null+)))
              (rove:ok (null (resolve-select-index-range table path range #()))))))
        (rove:ok (null (path "SELECT label FROM events WHERE active = $2 AND lower(label) = $1"))))))

(rove:deftest inet-index-key-orders-family-prefix-and-host
    (let ((values (mapcar (lambda (text) (sql-cast-value text :text :inet -1))
                          '("0.0.0.0/0" "10.0.1.1/0" "10.0.1.1/7" "10.0.1.1/8"
                            "10.0.1.2/8" "10.0.1.1/14" "10.0.1.1/15" "10.0.1.1"
                            "11.0.0.0/8" "::/0" "2001:db8::1/63" "2001:db8::1/64"
                            "2001:db8::2/64" "2001:db8::1"))))
      (dolist (left values)
        (dolist (right values)
          (let ((comp (compare-sql-inet left right))
                (encoded (compare-integer-vectors
                          (encode-index-key (list left 2) '(:inet :int4))
                          (encode-index-key (list right 1) '(:inet :int4)))))
            (rove:ok (= (signum encoded) (if (zerop comp) 1 (signum comp)))))))))

(cl-spec:defproperty singleton-text-key-matches-composite-prefix
    ((size (range integer 0 256)) (offset (range integer 0 7))
                                  (code (member 0 65 127 128 2048 119070)))
  (:about encode-index-key encode-index-text-key)
  (:trials (:normal 96))
  (let* ((backing (make-string (+ size offset 1) :initial-element #\a :element-type 'character))
         (text (make-array (1+ size) :element-type 'character :displaced-to backing
                                     :displaced-index-offset offset :fill-pointer size)))
    (when (plusp size) (setf (char text (mod offset size)) (code-char code)))
    (loop for type in '(:text :varchar :name)
          for key = (encode-index-key (list text) (list type))
          for pair = (encode-index-key (list text 1) (list type :int4))
          for scratch = (make-array (length key) :element-type '(unsigned-byte 8) :initial-element 255)
          for encoded = (encode-index-key (list text) (list type) scratch)
          always (and (equalp key (subseq pair 0 (- (length pair) 5)))
                      (equalp key encoded)
                      (or (find (code-char 0) text) (eq scratch encoded))))))

(rove:deftest terminated-index-components-retain-their-byte-layout
    (unit-check-property 'singleton-text-key-matches-composite-prefix :seed 127)
  (let ((text (make-string 4097 :initial-element #\x :element-type 'character)))
    (setf (char text 4095) #\λ (char text 4096) #\𝄞)
    (rove:ok (equalp (encode-index-text-key text)
                     (encode-index-inline-text-key (string->bytes text))))
    (setf (char text 4096) (code-char 0))
    (rove:ok (null (encode-index-text-key text))))
  (let* ((text (make-string 127 :initial-element #\x))
         (octets (make-array 3 :element-type '(unsigned-byte 8)
                               :initial-contents '(7 0 8)))
         (key (encode-index-key (list text octets) '(:varchar :bytea)))
         (expected (concatenate 'vector #(3) (make-array 127 :initial-element 120)
                                #(0 0 15 7 0 255 8 0 0))))
    (rove:ok (equalp key expected))
    (rove:ok (equalp (encode-index-key (list text) '(:varchar)) (subseq expected 0 130)))
    (rove:ok (key< (encode-index-key '("x") '(:varchar))
                   (encode-index-key (list text) '(:varchar)))))
  (let* ((uuid (sql-uuid-input "01234567-89ab-cdef-0123-456789abcdef"))
         (composite (encode-index-key (list uuid 10) '(:uuid :int4))))
    (rove:ok (equalp (encode-index-key (list uuid) '(:uuid)) (subseq composite 0 17)))))

(rove:deftest fixed-index-components-retain-their-byte-order
    (dolist (example '((:int2 -2 #(5 127 254))
                       (:int4 0 #(1 128 0 0 0))
                       (:int8 -1 #(2 127 255 255 255 255 255 255 255))
                       (:date 1 #(8 128 0 0 1))
                       (:bool nil #(19 0))
                       (:float4 1.0f0 #(6 191 128 0 0))))
      (destructuring-bind (type datum expected) example
        (let ((singleton (encode-index-key (list datum) (list type)))
              (composite (encode-index-key (list datum t) (list type :bool))))
          (rove:ok (equalp singleton expected))
          (rove:ok (equalp singleton (subseq composite 0 (length singleton))))))))

(cl-spec:defproperty partial-index-prefix-agrees-with-row-test
    ((value (range integer -32768 32767)))
  (:about index-build-raw-filter index-tuple-qualifies-p)
  (:trials (:normal 40))
  (loop for type in '(:int2 :int4 :int8)
        always
        (let* ((columns (vector (make-pg-column :name "id" :type :int2 :attnum 1)
                                (make-pg-column :name "k" :type type :attnum 2)
                                (make-pg-column :name "label" :type :text :attnum 3)))
               (table (make-pg-class :oid 101 :name "events" :columns columns))
               (ast (first (parse-statements "CREATE INDEX idx ON events (label) WHERE k < 0")))
               (idx (make-analyzed-index-object 102 "idx" table ast))
               (filter (index-build-raw-filter idx columns))
               (row (vector 1 value "abc"))
               (bytes (form-heap-tuple row columns 3 0 0 0 0)))
          (eql (not (null (index-tuple-qualifies-p idx row)))
               (funcall filter bytes 0 (length bytes) (page-u16 bytes +heap-tuple-infomask-off+))))))

(rove:deftest partial-index-prefix-defers-uncertain-layouts
    (unit-check-property 'partial-index-prefix-agrees-with-row-test)
  (let* ((columns (vector (make-pg-column :name "id" :type :int2 :attnum 1)
                          (make-pg-column :name "k" :type :int8 :attnum 2)
                          (make-pg-column :name "label" :type :text :attnum 3)))
         (table (make-pg-class :oid 101 :name "events" :columns columns))
         (ast (first (parse-statements "CREATE INDEX idx ON events (label) WHERE k < 0")))
         (idx (make-analyzed-index-object 102 "idx" table ast))
         (filter (index-build-raw-filter idx columns)))
    (flet ((probe (row)
             (let ((bytes (form-heap-tuple row columns 3 0 0 0 0)))
               (funcall filter bytes 0 (length bytes) (page-u16 bytes +heap-tuple-infomask-off+)))))
      (rove:ok (not (probe #(1 0 "abc"))))
      (rove:ok (probe (vector 1 1 +null+)))
      (let ((old (form-heap-tuple #(1 1) (subseq columns 0 2) 3 0 0 0 0)))
        (rove:ok (funcall filter old 0 (length old) (page-u16 old +heap-tuple-infomask-off+)))))))

(rove:deftest test-expression-index-catalog-roundtrip
    (let* ((table (make-pg-class :oid 101 :name "events"
                                 :columns (vector
                                           (make-pg-column :name "id" :type :int4 :attnum 1)
                                           (make-pg-column :name "label" :type :text :attnum 2)
                                           (make-pg-column :name "active" :type :bool :attnum 3))))
           (ast (first (parse-statements
                        "CREATE UNIQUE INDEX idx ON events ((id::oid), lower(label), id) WHERE active")))
           (index (make-analyzed-index-object 102 "idx" table ast))
           (decoded (index-from-sexp (index-to-sexp index)))
           (snapshot (catalog-mutation-copy-index index))
           (plain (make-pg-index :oid 103 :name "plain" :columns '(1))))
      (rove:ok (equalp (pg-index-expression-keys decoded) (pg-index-expression-keys index)))
      (rove:ok (equal '("id" "lower_label" "id1") (pg-index-key-names decoded)))
      (rove:ok (equal (pg-index-key-names snapshot) (pg-index-key-names decoded)))
      (rove:ok (not (eq (pg-index-key-names snapshot) (pg-index-key-names index))))
      (rove:ok (not (getf (index-to-sexp plain) :key-names)))
      (rove:ok (equalp (pg-index-predicate decoded) (pg-index-predicate index)))
      (rove:ok (equal '(1 2 3) (pg-index-referenced-columns decoded)))
      (rove:ok (pg-index-unique-p decoded))
      (let ((boolean-index
              (make-analyzed-index-object nil "bool_idx" table
                                          (first (parse-statements
                                                  "CREATE INDEX bool_idx ON events ((id > 0))")))))
        (rove:ok (equal '(:bool) (index-types boolean-index table)))
        (rove:ok (equal '(nil) (evaluate-index-key boolean-index #(-1 "name" nil)))))
      (rove:ok (equal '(:oid :text :int4) (index-types decoded table)))
      (rove:ok (not (eq (pg-index-predicate snapshot) (pg-index-predicate index))))
      (rove:ok (not (eq (first (pg-index-expression-keys snapshot))
                        (first (pg-index-expression-keys index)))))
      (rove:ok (catalog-index-owner-compatible-p decoded table))
      (rove:ok (not (getf (index-to-sexp plain) :expression-keys)))
      (rove:ok (equal '(7 "name" 7) (evaluate-index-key decoded #(7 "NAME" t))))
      (rove:ok (index-tuple-qualifies-p decoded #(7 "NAME" t)))
      (let* ((row #(7 "NAME" t))
             (tuple (make-htup :values row))
             (row-keys (prepare-expression-index-row-keys (list decoded) row))
             (expected (encode-index-key '(7 "name" 7) '(:oid :text :int4))))
        (rove:ok (equal '(7 "name" 7) (index-row-key-values decoded row row-keys)))
        (rove:ok (equalp expected (index-build-key decoded table tuple nil))))
      (let ((row (vector 7 "NAME" +null+)))
        (rove:ok (null (prepare-expression-index-row-keys (list decoded) row)))
        (rove:ok (null (index-build-key decoded table (make-htup :values row) nil))))
      (rove:ok (not (index-tuple-qualifies-p decoded #(7 "NAME" nil))))
      (rove:ok (not (index-tuple-qualifies-p decoded (vector 7 "NAME" +null+))))))

(rove:deftest test-analyze-index-definition-immutability
    (let ((table (make-pg-class :oid 100 :name "events"
                                :columns (vector
                                          (make-pg-column :name "tenant" :type :int4 :attnum 1)
                                          (make-pg-column :name "created_at" :type :timestamp :attnum 2)
                                          (make-pg-column :name "instant" :type :timestamptz :attnum 3)
                                          (make-pg-column :name "label" :type :text :attnum 4)
                                          (make-pg-column :name "active" :type :bool :attnum 5)
                                          (make-pg-column :name "measurement" :type :float8 :attnum 6)))))
      (flet ((analyze (sql) (analyze-index-definition (first (parse-statements sql)) table)))
        (multiple-value-bind (keys predicate dependencies)
            (analyze "CREATE INDEX idx ON events (tenant, (created_at::date), lower(label)) WHERE active AND tenant > 1")
          (rove:ok (equal dependencies '(1 2 4 5)))
          (rove:ok (eql 1 (first keys)))
          (rove:ok (eq :date (expr-type (second keys))))
          (rove:ok (eq :text (expr-type (third keys))))
          (rove:ok (eq :bool (expr-type predicate))))
        (let ((keys (analyze "CREATE INDEX idx ON events ((tenant::oid), (tenant::bytea))")))
          (rove:ok (equal '(:oid :bytea) (mapcar #'expr-type keys))))
        (dolist (example '(("CREATE INDEX idx ON events ((instant::date))" . "42P17")
                           ("CREATE INDEX idx ON events (random())" . "42P17")
                           ("CREATE INDEX idx ON events ((measurement::text))" . "42P17")
                           ("CREATE INDEX idx ON events (tenant) WHERE current_database() = 'postgres'" . "42P17")
                           ("CREATE INDEX idx ON events (tenant) WHERE tenant" . "42804")
                           ("CREATE INDEX idx ON events ((other.tenant))" . "42P01")
                           ("CREATE INDEX idx ON events (((SELECT 1)))" . "0A000")))
          (rove:ok (equal (cdr example)
                          (handler-case (progn (analyze (car example)) nil)
                            (pg-error (error) (pg-error-sqlstate error)))))))))

(rove:deftest test-create-index-expression-and-predicate-syntax
    (let* ((ast (first (parse-statements
                        "CREATE INDEX idx ON events (tenant, (created_at::date), pg_catalog.lower(label)) WHERE active")))
           (keys (getf ast :index-keys)))
      (rove:ok (null (getf ast :columns)))
      (rove:ok (equal (first keys) "tenant"))
      (rove:ok (eq (first (second keys)) :cast))
      (rove:ok (consp (third keys)))
      (rove:ok (equal (getf ast :predicate) '(:column "active"))))
  (let ((ast (first (parse-statements "CREATE INDEX idx ON events (tenant, label)"))))
    (rove:ok (equal (getf ast :columns) '("tenant" "label")))
    (rove:ok (not (getf ast :index-keys))))
  (let ((ast (first (parse-statements "CREATE INDEX idx ON events (tenant) WHERE active"))))
    (rove:ok (equal (getf ast :columns) '("tenant")))
    (rove:ok (equal (getf ast :predicate) '(:column "active")))))

(rove:deftest test-staged-index-column-dependencies
    (let* ((database (make-database :oid 5 :name "dependency"))
           (transaction (make-catalog-transaction database))
           (table (make-pg-class :oid 11 :name "rel" :relfilenode 81
                                 :columns (vector (make-pg-column :name "a" :attnum 1)
                                                  (make-pg-column :name "b" :attnum 2))))
           (index (make-pg-index :oid 12 :name "rel_ix" :relfilenode 82
                                 :table-oid 11 :columns '(2))))
      (catalog-transaction-stage transaction :table "rel" table)
      (rove:ok (rove:signals
                (catalog-transaction-stage transaction :index "bad"
                                           (make-pg-index :table-oid 11 :columns '(3)))
                'pg-error))
      (catalog-transaction-stage transaction :index "rel_ix" index)
      (catalog-transaction-validate transaction database)
      (let ((replacement (copy-pg-class table)))
        (setf (pg-class-columns replacement) (subseq (pg-class-columns table) 0 1))
        (catalog-transaction-stage transaction :table "rel" replacement)
        (rove:ok (rove:signals (catalog-transaction-validate transaction database) 'pg-error)))))

(rove:deftest logical-schema-contract-keeps-explicit-database-view
    (let* ((database (make-database :oid 5 :name "overlay"))
           (column (make-pg-column :name "id" :type :int4))
           (table (make-pg-class :oid 11 :name "items" :relfilenode 81
                                 :columns (vector column) :indexes '(14)))
           (index (make-index-object 14 "old_ix" table '(1)))
           (transaction (make-catalog-transaction database))
           (*catalog* (make-catalog))
           (*backend* (make-backend :database "overlay" :catalog-transaction transaction)))
      (setf (gethash "overlay" (catalog-databases *catalog*)) database
            (gethash "items" (database-tables database)) table
            (gethash "old_ix" (database-indexes database)) index
            (pg-index-logical-visible-p index) t)
      (catalog-transaction-stage transaction :index "old_ix" nil)
      (with-write-catalog-locks
        (let* ((view (catalog-transaction-prepare-database transaction database))
               (committed (logical-current-schema-contract-under-write-lock database))
               (staged (logical-current-schema-contract-under-write-lock view)))
          (rove:ok (null (table-indexes table)))
          (rove:ok (equal '("old_ix") (mapcar (lambda (entry) (getf entry :name))
                                              (getf committed :indexes))))
          (rove:ok (null (getf staged :indexes)))
          (rove:ok (equal (getf committed :tables) (getf staged :tables)))))))

(rove:deftest test-catalog-transaction-private-names-and-conflict
    (let* ((database (make-database :oid 5 :name "overlay"))
           (old (make-pg-class :oid 11 :name "rel" :relfilenode 81 :columns #() :indexes '(14)))
           (new (make-pg-class :oid 12 :name "rel" :relfilenode 82 :columns #()))
           (unrelated (make-pg-class :oid 13 :name "other" :relfilenode 83 :columns #()))
           (writer (make-catalog-transaction database))
           (observer (make-catalog-transaction database))
           (live (database-tables database)))
      (setf (gethash "rel" live) old
            (gethash "old_ix" (database-indexes database))
            (make-pg-index :oid 14 :name "old_ix" :relfilenode 84 :table-oid 11))
      (catalog-transaction-stage writer :table "rel" nil)
      (rove:ok (null (catalog-transaction-lookup writer :table "rel")))
      (rove:ok (null (catalog-transaction-lookup writer :index "old_ix")))
      (rove:ok (catalog-transaction-lookup observer :index "old_ix"))
      (rove:ok (eq old (catalog-transaction-lookup observer :table "rel")))
      (catalog-transaction-stage writer :table "rel" new)
      (rove:ok (eq new (catalog-transaction-lookup writer :table "rel")))
      (let ((*catalog* (make-catalog))
            (*backend* (make-backend :database "overlay" :catalog-transaction writer)))
        (setf (gethash "overlay" (catalog-databases *catalog*)) database)
        (rove:ok (eq new (lookup-table "public.rel")))
        (rove:ok (eq new (find-table-by-oid 12)))
        (rove:ok (null (find-table-by-oid 11)))
        (let ((*backend* (make-backend :database "overlay" :catalog-transaction observer)))
          (rove:ok (eq old (lookup-table "rel")))
          (rove:ok (eq old (find-table-by-oid 11)))))
      (rove:ok (eq old (gethash "rel" live)))
      (rove:ok (= 11 (catalog-object-address-object-oid (catalog-relation-address database old))))
      (let* ((address (catalog-relation-address database new 2))
             (decoded (catalog-object-address-from-sexp (catalog-object-address-to-sexp address))))
        (rove:ok (= 12 (catalog-object-address-object-oid address)))
        (rove:ok (equalp address decoded)))
      (setf (gethash "other" live) unrelated)
      (catalog-transaction-validate writer database)
      (let ((view (catalog-transaction-prepare-database writer database)))
        (rove:ok (zerop (hash-table-count (database-indexes view))))
        (rove:ok (equal '(81 84) (catalog-transaction-deferred-deletes writer view))))
      (let ((merged (catalog-transaction-merged-name-map writer :table)))
        (rove:ok (eq unrelated (gethash "other" merged)))
        (rove:ok (eq new (gethash "rel" merged)))
        (rove:ok (eq old (gethash "rel" live))))
      (setf (pg-class-indexes old) (list 91))
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate writer database)))))

(rove:deftest catalog-transaction-validates-row-array-namespace
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (writer (make-catalog-transaction database))
           (table (make-pg-class :oid 11 :name "p" :columns #()
                                 :row-type-oid 12 :row-array-name "_p")))
      (catalog-transaction-stage writer :table "p" table)
      (rove:ok (eq table (gethash "p" (catalog-transaction-validate writer database))))
      (rove:ok (null (gethash "p" (database-tables database))))
      ;; A concurrent commit used the proposed array name for a new table.
      (setf (gethash "_p" (database-tables database))
            (make-pg-class :oid 13 :name "_p" :columns #()))
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate writer database)))
      (rove:ok (null (gethash "p" (database-tables database))))))

(defun check-typed-point-index (column-type parameter-types key &optional (typmod -1))
  (let* ((database (make-database :oid 5 :name "point_probe"))
         (column (make-pg-column :name "k" :type column-type :typmod typmod :attnum 1))
         (table (make-pg-class :oid 11 :name "keys" :relfilenode 81 :columns (vector column)
                               :statistics (make-pg-table-statistics :row-count 2000)))
         (index (make-pg-index :oid 12 :name "probe" :relfilenode 82
                               :table-oid 11 :columns '(1) :unique-p t :valid-p t))
         (partial (make-pg-index :oid 13 :name "partial_probe" :relfilenode 83
                                 :table-oid 11 :columns '(1) :valid-p t :predicate '(:const nil :type :bool)))
         (transaction (make-catalog-transaction database))
         (*catalog* (make-catalog))
         (*backend* (make-backend :database "point_probe" :catalog-transaction transaction)))
    (setf (gethash "point_probe" (catalog-databases *catalog*)) database
          (gethash "keys" (database-tables database)) table)
    (catalog-transaction-stage transaction :index "probe" index)
    (catalog-transaction-stage transaction :index "partial_probe" partial)
    (dolist (type parameter-types)
      (let ((*query-parameter-types* (vector type)))
        (dolist (sql '("SELECT k FROM keys WHERE k = $1" "SELECT k FROM keys WHERE $1 = k"))
          (let* ((where (analyze-expr (getf (first (parse-statements sql)) :where) table))
                 (paths (index-paths-for-equality table where))
                 (path (first paths)))
            (rove:ok (equal (mapcar #'select-scan-path-index paths) (list index)))
            (when path
              (let ((*query-parameter-values* (vector key)))
                (rove:ok (equalp (select-scan-index-key table path #())
                                 (encode-index-key (list key) (list column-type)))))
              (let ((*query-parameter-values* (vector +null+)))
                (rove:ok (null (select-scan-index-key table path #())))))))))))

(rove:deftest varchar-point-index-accepts-typed-bindings
    (check-typed-point-index :varchar '(:varchar :text) (make-string 127 :initial-element #\a) 131))

(rove:deftest scalar-point-index-accepts-typed-bindings
    (check-typed-point-index :uuid '(:uuid) (sql-uuid-input "01234567-89ab-cdef-0123-456789abcdef"))
  (check-typed-point-index :bool '(:bool) nil)
  (check-typed-point-index :bool '(:bool) t)
  (check-typed-point-index :int4 '(:int4) 42)
  (check-typed-point-index :int8 '(:int8) (ash 1 62)))

(rove:deftest test-catalog-transaction-validates-index-owner-and-namespace
    (let* ((database (make-database :oid 5 :name "overlay"))
           (table (make-pg-class :oid 11 :name "heap" :relfilenode 81
                                 :columns (vector (make-pg-column :name "key" :type :int4 :attnum 1))))
           (index (make-pg-index :oid 12 :name "probe" :relfilenode 82 :table-oid 11 :columns '(1) :leaf-format :key-v1))
           (writer (make-catalog-transaction database))
           (observer (make-catalog-transaction database)))
      (setf (gethash "heap" (database-tables database)) table)
      (catalog-transaction-stage writer :index "probe" index)
      (let ((*catalog* (make-catalog))
            (*backend* (make-backend :database "overlay" :catalog-transaction writer)))
        (setf (gethash "overlay" (catalog-databases *catalog*)) database)
        (rove:ok (backend-own-wal-effects-p *backend*))
        (rove:ok (signals-sqlstate-p "0A000" (let ((*wal-ready* nil)) (commit-transaction)))
                 "catalog changes require native WAL")
        (rove:ok (eq index (lookup-index "public.probe")))
        (rove:ok (eq index (find-index-by-oid 12)))
        (rove:ok (equal (list index) (table-indexes table)))
        (rove:ok (null (table-indexes table database)))
        (rove:ok (find 12 (sql-class-rows) :key (lambda (row) (aref row 0))))
        (rove:ok (find 12 (sql-attribute-rows) :key (lambda (row) (aref row 0))))
        (rove:ok (find 12 (sql-index-rows) :key (lambda (row) (aref row 0))))
        (rove:ok (null (find-index-by-oid 12 database)))
        (let ((*backend* (make-backend :database "overlay" :catalog-transaction observer)))
          (rove:ok (null (lookup-index "probe")))
          (rove:ok (null (find-index-by-oid 12)))
          (rove:ok (null (table-indexes table)))
          (rove:ok (not (find 12 (sql-index-rows) :key (lambda (row) (aref row 0)))))))
      (let ((*catalog* (make-catalog :cluster-identity "overlay-test")))
        (setf (gethash "overlay" (catalog-databases *catalog*)) database)
        (let* ((payload (catalog-transaction-prepare-wal writer database))
               (bytes (nth-value 1 (wal-decode-catalog-payload payload)))
               (decoded (catalog-from-sexp (read-from-string (bytes->string bytes))))
               (decoded-db (gethash "overlay" (catalog-databases decoded)))
               (decoded-table (gethash "heap" (database-tables decoded-db))))
          (rove:ok (equal '(12) (pg-class-indexes decoded-table)))
          (rove:ok (= 12 (pg-index-oid (gethash "probe" (database-indexes decoded-db)))))
          (rove:ok (null (pg-class-indexes table))
                   "preparing disk metadata does not edit the live table descriptor")))
      (flet ((conflict-p ()
               (signals-sqlstate-p "40001" (catalog-transaction-validate writer database))))
        (setf (gethash "probe" (database-sequences database)) (make-pg-sequence :name "probe"))
        (rove:ok (conflict-p) "a concurrent sequence can claim the same relation name")
        (remhash "probe" (database-sequences database))
        (setf (pg-class-relfilenode table) 99)
        (rove:ok (conflict-p) "index publication validates the owning storage generation"))))

(rove:deftest test-sql-prng-sequence
    (let ((*sql-prng-state* nil))
      (sql-setseed 0.5d0)
      (rove:ok (= (sql-random-float) 0.9851677175347999d0))
      (rove:ok (= (sql-random-integer -100 100) -67))
      (let ((before (copy-seq *sql-prng-state*)))
        (rove:ok (= (sql-prng-range 4 4) 4))
        (rove:ok (equalp before *sql-prng-state*)))
      (sql-setseed 0.5d0)
      (rove:ok (= (sql-random-float) 0.9851677175347999d0))))

(rove:deftest test-key-order
    (flet ((k (v ty) (encode-index-key (list v) (list ty))))
      (rove:ok (minusp (key-compare (k -1 :int4) (k 0 :int4))) "int4 order")
      (rove:ok (minusp (key-compare (k -2147483648 :int4) (k 2147483647 :int4)))
               "int4 extremes")
      (rove:ok (minusp (key-compare (k -1 :int8) (k 0 :int8))) "int8 order")
      (rove:ok (minusp (key-compare (k +null+ :int4) (k -2147483648 :int4)))
               "null sorts first")
      (rove:ok (minusp (key-compare (k "abc" :varchar) (k "abd" :varchar)))
               "varchar order")
      (rove:ok (plusp (key-compare (k "b" :varchar) (k "aa" :varchar)))
               "varchar keys follow lexical order")))

(rove:deftest heap-header-bitmap-depends-on-actual-nulls
    (let* ((columns (coerce (loop for i from 1 to 9
                                  collect (make-pg-column :type :int4 :typmod -1 :attnum i)) 'vector))
           (values (make-array 9 :initial-element 1))
           (without-null (form-heap-tuple values columns 1 0 0 0 1)))
      (rove:ok (= 24 (aref without-null +heap-tuple-hoff-off+)))
      (rove:ok (equalp values (nth-value 0 (deform-heap-tuple without-null columns))))
      (setf (aref values 0) +null+)
      (let ((with-null (form-heap-tuple values columns 1 0 0 0 1)))
        (rove:ok (= 32 (aref with-null +heap-tuple-hoff-off+)))
        (rove:ok (equalp values (nth-value 0 (deform-heap-tuple with-null columns))))
        (rove:ok (rove:signals
                  (deform-heap-tuple with-null columns :limit (1- (length with-null)))
                  'pg-error)
                 "a fixed-width attribute cannot read past the tuple bound"))))

(rove:deftest test-btree-split-balances-bytes
    (flet ((key (n) (make-array n :element-type '(unsigned-byte 8) :initial-element 1)))
      (dolist (internal-p '(nil t))
        (let* ((small (loop repeat 100 collect
                                       (if internal-p (cons (key 3) 1) (list (key 3) 1 1))))
               (large (loop repeat 3 collect
                                     (if internal-p (cons (key 2600) 1) (list (key 2600) 1 1))))
               (entries (append small large)))
          (multiple-value-bind (left right) (btree-split-entries entries internal-p)
            (rove:ok (and left right) "both split pages have entries")
            (rove:ok (btree-page-build left internal-p) "left page fits")
            (rove:ok (btree-page-build right internal-p) "right page fits")
            (rove:ok (= 103 (+ (length left) (length right))) "all entries retained"))))
      (rove:ok (signals-sqlstate-p "54000" (btree-split-entries (list (list (key 9000) 1 1)
                                                                      (list (key 2) 1 2)) nil))
               "an unsplittable entry reports 54000")))

(rove:deftest btree-rightmost-append-split-leaves-room-on-the-right
    (dolist (fixture '((:int4 409) (:int8 293)))
      (destructuring-bind (type count) fixture
        (let ((entries
                (loop for index from 1 to count
                      collect (list (encode-index-key (list (floor index 17)) (list type))
                                    (floor index 200) (1+ (mod index 200))))))
          (multiple-value-bind (balanced-left balanced-right) (btree-split-entries entries nil)
            (declare (ignore balanced-right))
            (multiple-value-bind (left right) (btree-split-entries entries nil t)
              (rove:ok (> (length left) (length balanced-left)))
              (let ((left-page (btree-page-build left nil))
                    (right-page (btree-page-build right nil))
                    (capacity (- +blcksz+ +size-of-page-header+)))
                (rove:ok (and left-page right-page))
                (when left-page
                  (let* ((occupied (- capacity (page-free-space left-page)))
                         (entry-size (/ occupied (length left)))
                         (target (floor (* capacity 9) 10)))
                    (rove:ok (<= (* 2 (abs (- occupied target))) entry-size)))))
              (rove:ok (equalp entries (append left right)))))))))

(cl-spec:defproperty plain-branch-probes-preserve-child-ranges
    ((size (range integer 1 40)) (probe (range integer -1 16)))
  (:about btree-plain-branch-block)
  (:trials (:normal 64))
  (loop for type in '(:int2 :int4 :int8)
        always
        (flet ((encoded (n) (encode-index-key (list n) (list type))))
          (let* ((entries (loop for i from 1 to size
                                collect (cons (encoded (if (= i 1) 99 (floor i 3))) (+ 20 i))))
                 (page (btree-page-build entries t))
                 (key (encoded probe)))
            (multiple-value-bind (first last) (btree-equal-child-range entries key)
              (and (eql size (btree-plain-branch-count page))
                   (eql (and (= first last) (cdr (nth first entries)))
                        (btree-plain-branch-block page key size))))))))

(rove:deftest repeated-branch-probes-require-plain-live-entries
    (unit-check-property 'plain-branch-probes-preserve-child-ranges)
  (flet ((key (word) (encode-index-key (list word) '(:varchar))))
    (let ((page (btree-page-build (loop for word in '("c" "b" "b" "d")
                                        for block from 10 collect (cons (key word) block)) t)))
      (rove:ok (eql 4 (btree-plain-branch-count page)))
      (rove:ok (= 10 (btree-plain-branch-block page (key "a") 4)))
      (rove:ok (= 12 (btree-plain-branch-block page (key "c") 4)))
      (rove:ok (null (btree-plain-branch-block page (key "b") 4)))
      (let ((cursor (make-btree-equal-cursor :key (key "b"))))
        (btree-equal-cursor-visit cursor 1 page 4)
        (rove:ok (equalp #(10 11 12)
                         (btree-equal-cursor-frame-entries (first (btree-equal-cursor-stack cursor))))))
      (let ((start (page-get-lp page 3)))
        (page-set-u16 page start (logior #x8000 (page-u16 page start)))
        (rove:ok (not (btree-plain-branch-count page)))
        (page-set-u16 page start #x7fff)
        (rove:ok (not (btree-plain-branch-count page))))
      (page-set-lp page 3 0 +lp-unused+ 0)
      (rove:ok (not (btree-plain-branch-count page))))))

(rove:deftest btree-equality-children-preserve-the-duplicate-boundary
    (flet ((key (text) (encode-index-key (list text) '(:varchar))))
      (let* ((entries (loop for word in '("c" "b" "b" "b" "d" "d" "z")
                            for block from 40 collect (cons (key word) block)))
             (page (btree-page-build entries t)))
        ;; The first separator can be stale after an insert below the old minimum.
        (dolist (probe '("" "a" "b" "c" "d" "e" "z" "zz"))
          (multiple-value-bind (first last) (btree-equal-child-range entries (key probe))
            (let* ((expected (map 'vector #'cdr (subseq entries first (1+ last))))
                   (scalar-or-vector (btree-equal-page-children page (key probe))))
              (rove:ok (equalp (if (= (length expected) 1) (aref expected 0) expected)
                               scalar-or-vector)))))
        (dolist (probe '("a" "b" "c" "d" "e" "z" "zz"))
          (let* ((encoded (key probe))
                 (logical (btree-logical-key encoded))
                 (last (nth-value 1 (btree-equal-child-range entries encoded))))
            (multiple-value-bind (bound position) (btree-branch-bound page logical (length entries) t)
              (rove:ok (and (= bound (+ last 2))
                            (= (cdr (nth last entries)) (page-u32 page position)))
                       "insertion selects the last matching child"))))
        (page-set-lp page 3 0 +lp-unused+ 0)
        ;; The unused slot forces a scan through an equal run with a greater suffix.
        (rove:ok (equalp #(40 41 43) (btree-equal-page-children page (key "b"))))
        (rove:ok (equalp #(40) (btree-equal-page-children page (key "a")))
                 "linear fallback does not supply a scalar insertion hint"))))

(cl-spec:defproperty btree-bounds-within-live-slots
    ((size (range integer 4 48)) (probe (range integer -1 18)) (skip (range integer 0 3))
                                 (trim (range integer 0 4)))
  (:about btree-page-key-lower-bound)
  (:trials (:normal 64))
  (loop for type in '(:int2 :int4 :int8)
        always
        (flet ((encoded (n) (encode-index-key (list n) (list type))))
          (let* ((entries (loop for slot from 1 to size
                                collect (list (encoded (floor slot 3)) 25 slot)))
                 (page (btree-page-build entries nil))
                 (key (btree-logical-key (encoded probe)))
                 (low (1+ skip))
                 (high (max low (- (1+ size) trim))))
            (loop for after-p in '(nil t)
                  for expected = (loop for slot from low below high
                                       for value = (floor slot 3)
                                       when (if after-p (> value probe) (>= value probe))
                                         return slot
                                       finally (return high))
                  always (multiple-value-bind (bound matched predecessor tid-count)
                             (btree-page-key-lower-bound page size key low high 6 after-p)
                           (and (= bound expected)
                                (if (and (< expected high) (= (floor expected 3) probe))
                                    (and (= tid-count 1)
                                         (= (page-u32 page matched) 25)
                                         (= (page-u16 page (+ matched 4)) expected))
                                    (not (or matched tid-count)))
                                (if (= expected low)
                                    (null predecessor)
                                    (and (= (page-u32 page predecessor) 25)
                                         (= (page-u16 page (+ predecessor 4)) (1- expected)))))))))))

(rove:deftest btree-generated-slot-boundaries
    (unit-check-property 'btree-bounds-within-live-slots))

(cl-spec:defproperty btree-leaf-hints-preserve-duplicates
    ((width (range integer 1 4)) (gap (range integer 0 32))
                                 (step (range integer -8 8)) (initial (range integer 1 32)))
  (:about btree-hinted-leaf-bound btree-load-equal-leaf)
  (:trials (:normal 64))
  (loop for type in '(:int2 :int4 :int8 :varchar)
        always
        (flet ((encode (n)
                 (encode-index-key (list (if (eq type :varchar) (format nil "~3,'0D" n) n))
                                   (list type))))
          (let* ((entries (loop for slot from 1 to 32
                                collect (list (encode (floor slot width)) 25 slot)))
                 (page (btree-page-build entries nil))
                 (cache (make-btree-rescan :leaf page :last-slot initial :step step)))
            (when (plusp gap) (page-set-lp page gap 0 +lp-unused+ 0))
            (loop for probe in (list (floor (max 1 (min 32 (+ initial step))) width)
                                     1 2 3 4 4 3 2 1 0 33 8 6 4 2)
                  for cursor = (make-btree-equal-cursor :key (encode probe))
                  always (progn
                           (btree-load-equal-leaf cursor page cache)
                           (equal (loop for tid = (btree-cursor-next-tid cursor) while tid collect tid)
                                  (loop for slot from 1 to 32
                                        when (and (/= slot gap) (= (floor slot width) probe))
                                          collect (cons 25 slot)))))))))

(rove:deftest predicted-leaf-probes-require-strict-neighbors
    (flet ((key (i) (encode-index-key (list i) '(:int4))))
      (let* ((a (list (key 1) 2 1))
             (b (list (key 2) 2 2))
             (c (list (key 3) 2 3))
             (posting (make-btree-leaf-posting :key (key 2) :count 2
                                               :entries (list b (list (key 2) 9 4))))
             (page (btree-page-build (list a posting c) nil)))
        (flet ((probe (image &optional (slot 2))
                 (btree-predicted-leaf-tids
                  (make-btree-rescan :leaf image :block 1 :last-slot 1 :step (1- slot)) (key 2))))
          (rove:ok (eql (btree-tid-key 2 2) (probe (btree-page-build (list a b c) nil))))
          (let ((cursor (make-btree-equal-cursor :tids (probe page))))
            (rove:ok (equal '((2 . 2) (9 . 4))
                            (loop for tid = (btree-cursor-next-tid cursor) while tid collect tid))))
          (rove:ok (null (probe (btree-page-build (list posting c) nil) 1)))
          (rove:ok (null (probe (btree-page-build (list a posting) nil))))
          (rove:ok (null (probe (btree-page-build (list a b posting c) nil))))
          (rove:ok (null (probe (btree-page-build (list a b posting c) nil) 3)))
          (loop for index from 1 to 3
                for copy = (copy-seq page)
                do (page-set-lp copy index 0 +lp-unused+ 0)
                   (rove:ok (null (probe copy))))
          ;; An unrelated speculative probe declines a broken posting.
          ;; A directed read of the same item must still report corruption.
          (let ((start (page-get-lp page 2)))
            (page-set-u16 page start (logior +btree-posting-flag+ #x3fff))
            (rove:ok (null (probe page)))
            (rove:ok (signals-sqlstate-p "XX001" (btree-compare-page-key page 2 (key 2) 6))))))))

(rove:deftest btree-repeated-leaf-probes-check-predecessors
    (unit-check-property 'btree-leaf-hints-preserve-duplicates))

(cl-spec:defproperty equality-cursor-refill-preserves-clones
    ((size (range integer 2 120)) (skip (range integer 0 120)))
  (:about btree-load-equal-leaf clone-btree-equal-cursor)
  (:trials (:normal 64))
  (let* ((key (encode-index-key '(42) '(:int4)))
         (entries (loop for n from 1 to size collect (list key n n)))
         (cursor (make-btree-equal-cursor :key key))
         (consumed (min size skip)))
    (flet ((drain (scan)
             (loop for tid = (btree-cursor-next-tid scan) while tid collect tid)))
      (btree-load-equal-leaf cursor (btree-page-build entries nil))
      (dotimes (i consumed) (btree-cursor-next-tid cursor))
      (let ((clone (clone-btree-equal-cursor cursor)))
        (drain cursor)
        (btree-load-equal-leaf cursor (btree-page-build (reverse entries) nil))
        (and (equal (drain clone) (loop for n from (1+ consumed) to size collect (cons n n)))
             (equal (drain cursor) (loop for n downfrom size to 1 collect (cons n n))))))))

(rove:deftest equality-cursor-refill-keeps-unread-tail
    (unit-check-property 'equality-cursor-refill-preserves-clones))

(rove:deftest equality-cursor-clone-owns-first-hit-and-duplicates
    (let* ((key (encode-index-key '(9) '(:int4)))
           (page (btree-page-build (list (list key 0 1) (list key 0 2)
                                         (list key #xffffffff #xffff)) nil))
           (cursor (make-btree-equal-cursor :key key))
           (scratch (cons nil nil)))
      (btree-equal-cursor-visit cursor 0 page)
      (let ((clone (clone-btree-equal-cursor cursor)))
        (rove:ok (eq scratch (btree-cursor-next-tid cursor scratch)))
        (rove:ok (equal '(0 . 1) scratch))
        (setf (car scratch) 42)
        (let ((after-first (clone-btree-equal-cursor cursor)))
          (setf (cdr (btree-cursor-next-tid cursor)) 99)
          (rove:ok (equal '(0 . 2) (btree-cursor-next-tid after-first)))
          (rove:ok (equal '(#xffffffff . #xffff) (btree-cursor-next-tid after-first)))
          (rove:ok (null (btree-cursor-next-tid after-first))))
        (clear-btree-equal-cursor cursor)
        (rove:ok (equal '((0 . 1) (0 . 2) (#xffffffff . #xffff))
                        (loop for tid = (btree-cursor-next-tid clone) while tid collect tid))))
      (setf (btree-equal-cursor-key cursor) key)
      (btree-equal-cursor-visit cursor 0 page)
      (clear-btree-equal-cursor cursor)
      (rove:ok (null (btree-cursor-next-tid cursor scratch)))))

(defun collect-test-leaf-tids (page key)
  "Exercise the same first-hit and duplicate pulls as a live equality scan."
  (let ((cursor (make-btree-equal-cursor :key key)))
    (btree-equal-cursor-visit cursor 0 page)
    (loop for tid = (btree-cursor-next-tid cursor) while tid collect tid)))

(rove:deftest btree-equality-leaf-boundaries
    (flet ((key (text) (encode-index-key (list text) '(:varchar))))
      (let* ((entries (loop for word in '("b" "b" "c" "d" "d" "d" "f" "z")
                            for slot from 1 collect (list (key word) 25 slot)))
             (page (btree-page-build entries nil))
             (sparse-page (copy-seq page)))
        (page-set-lp sparse-page 5 0 +lp-unused+ 0)
        (dolist (input (list page sparse-page))
          (dolist (probe '("" "b" "c" "d" "e" "f" "z" "zz"))
            (let ((key (key probe)))
              (rove:ok (equal (collect-test-leaf-tids input key)
                              (loop for slot from 1 to (page-lp-count input)
                                    for tid = (btree-scan-leaf-tid input slot nil nil key)
                                    when tid collect tid)))))))))

(rove:deftest btree-readers-expand-posting-tids-in-order
    (let* ((key (encode-index-key '(42) '(:int4)))
           (page (btree-page-build (list (list key 1 1)) nil))
           (key-end (+ 2 (length key)))
           (posting (make-array (+ key-end 18) :element-type '(unsigned-byte 8)))
           (expected '((1 . 1) (2 . 1) (2 . 2) (4 . 1) (5 . 1))))
      (page-set-u16 posting 0 (logior #x4000 (length key)))
      (replace posting key :start1 2)
      (loop for (block . offset) in (subseq expected 1 4)
            for position from key-end by 6
            do (page-set-u32 posting position block)
               (page-set-u16 posting (+ position 4) offset))
      (let ((single (btree-page-build nil nil)))
        (rove:ok (page-add-item single posting :allow-reuse nil))
        (rove:ok (equal (subseq expected 1 4) (collect-test-leaf-tids single key)))
        ;; A prediction on the posting itself must retain every TID.
        (let ((cursor (make-btree-equal-cursor :key key))
              (cache (make-btree-rescan :leaf single :last-slot 1 :step 0)))
          (btree-load-equal-leaf cursor single cache)
          (rove:ok (equal (subseq expected 1 4)
                          (loop for tid = (btree-cursor-next-tid cursor) while tid collect tid))))
        (let ((visited nil))
          (rove:ok (btree-equal-page-some-tid
                    single key
                    (lambda (block offset)
                      (push (cons block offset) visited)
                      (= offset 2))))
          (rove:ok (equal (subseq expected 1 3) (nreverse visited)))))
      (rove:ok (page-add-item page posting :allow-reuse nil))
      (rove:ok (page-add-item page (encode-leaf-entry key 5 1) :allow-reuse nil))
      (rove:ok (equal expected (collect-test-leaf-tids page key)))
      (rove:ok (equal expected
                      (mapcar (lambda (entry) (cons (second entry) (third entry)))
                              (btree-page-entries page nil))))
      (let ((visited nil))
        (rove:ok (btree-equal-page-some-tid
                  page key
                  (lambda (block offset)
                    (push (cons block offset) visited)
                    (and (= block 2) (= offset 2)))))
        (rove:ok (equal (subseq expected 0 3) (nreverse visited))))
      (rove:testing "Vacuum preserves surviving TIDs and leaves the source page unchanged"
                    (let ((original (copy-seq page)))
                      (flet ((prune (&rest dead-tids)
                               (btree-vacuum-rebuild-leaf page (make-btree-vacuum-dead-tids dead-tids))))
                        (rove:ok (null (prune '(99 . 1))))
                        (rove:ok (equal '((1 . 1) (2 . 2) (4 . 1) (5 . 1))
                                        (collect-test-leaf-tids (prune '(2 . 1)) key)))
                        (rove:ok (equalp (btree-page-build (list (list key 1 1) (list key 4 1) (list key 5 1)) nil)
                                         (prune '(2 . 1) '(2 . 2))))
                        (rove:ok (equalp (btree-page-build (list (list key 1 1) (list key 5 1)) nil)
                                         (prune '(2 . 1) '(2 . 2) '(4 . 1)))))
                      (rove:ok (equalp original page))))
      (dolist (step '(1 -1))
        (let* ((order (if (plusp step) expected (reverse expected)))
               (frame (make-btree-scan-frame :level 0 :page page
                                             :next (if (plusp step) 1 3)
                                             :end (if (plusp step) 3 1)))
               (cursor (make-btree-scan-cursor :step step :stack (list frame))))
          (rove:ok (equal (subseq order 0 2)
                          (loop repeat 2 collect (btree-scan-next-tid cursor))))
          (let ((clone (clone-select-index-cursor cursor)))
            (dolist (scan (list cursor clone))
              (rove:ok (equal (subseq order 2)
                              (loop for tid = (btree-scan-next-tid scan)
                                    while tid collect tid)))))))))

(rove:deftest btree-split-preserves-full-leaf-posting-partitions
    (flet ((octets (length value)
             (make-array length :element-type '(unsigned-byte 8) :initial-element value)))
      (let* ((key (octets 127 20))
             (payload (octets (+ (length key) 9) 0))
             (capacity (- +blcksz+ +size-of-page-header+)))
        (page-set-u32 payload 1 (length key))
        (page-set-u32 payload 5 (length key))
        (replace payload key :start1 9)
        (let* ((segmented (make-btree-storage-key :logical key :payload payload))
               (first (make-btree-leaf-posting :key segmented :count 3
                                               :entries (loop for i from 1 to 3 collect (list segmented i 1))))
               (second (make-btree-leaf-posting :key key :count 5
                                                :entries (loop for i from 4 to 8 collect (list key i 1))))
               (last (list (octets 4 60) 10 1))
               (fixed (btree-page-build (list first second last) nil))
               (filler-size (- (page-free-space fixed) +size-of-item-id+ 8))
               (filler (list (octets filler-size 40) 9 1))
               (old (btree-page-build (list first second filler last) nil))
               (new (list (octets (- capacity 16) 10) 11 1)))
          (rove:ok (zerop (page-free-space old)))
          (multiple-value-bind (physical postings-p) (btree-page-entries old nil t)
            (rove:ok postings-p)
            (let* ((inserted (btree-insert-packed-leaf-entry physical (list key 2 2)))
                   (members (btree-leaf-posting-entries (first inserted))))
              (rove:ok (eq (rest inserted) (rest physical)))
              (rove:ok (equal '((1 1) (2 1) (2 2) (3 1)) (mapcar #'rest members))))
            (let ((proposed (btree-insert-packed-leaf-entry physical new)))
              (rove:ok (eq (rest proposed) physical))
              (rove:ok (null (btree-pack-leaf-entries proposed)))
              (multiple-value-bind (left right) (btree-split-entries proposed nil)
                (rove:ok (equal left (list new)))
                (rove:ok (equalp old (btree-page-build right nil))))))))))

(rove:deftest page-item-walk-matches-point-reads
    (let* ((page (make-page))
           (backing (make-array (+ (length page) 3) :element-type '(unsigned-byte 8)))
           (displaced (make-array (length page) :element-type '(unsigned-byte 8)
                                                :displaced-to backing :displaced-index-offset 3)))
      (page-init page)
      (dotimes (index 512)
        (page-set-lp page (1+ index) (+ 7000 index) (mod index 4) (mod (* 11 index) 256)))
      (setf (page-lower page) (+ +size-of-page-header+ (* 512 +size-of-item-id+)))
      (replace displaced page)
      (dolist (source (list page displaced))
        (let ((evaluations 0)
              (observed nil)
              (expected (loop for slot from 1 to 512
                              collect (multiple-value-list (page-get-lp source slot)))))
          (do-page-items ((progn (incf evaluations) source) slot offset flags size)
            (push (list offset flags size) observed))
          (rove:ok (= 1 evaluations))
          (rove:ok (equal expected (nreverse observed)))
          (rove:ok (eql :stop
                        (do-live-page-items (source slot offset size t)
                          (when (= slot 6) (return :stop)))))))))

(rove:deftest btree-long-key-order-uses-octets-and-length
    (let* ((key (make-array 65 :element-type '(unsigned-byte 8) :initial-element 128))
           (page (make-array 68 :element-type '(unsigned-byte 8) :initial-element 0)))
      (replace page key :start1 3)
      (rove:ok (zerop (compare-octet-vector-to-span key page 3 65)))
      (rove:ok (= 1 (compare-octet-vector-to-span key page 3 64)))
      (rove:ok (= -1 (compare-octet-vector-to-span (subseq key 0 64) page 3 65)))
      (dolist (offset '(0 7 8 31 32 33 63 64))
        (dolist (other-byte '(127 129))
          (setf (aref page (+ offset 3)) other-byte)
          (rove:ok (= (signum (- 128 other-byte))
                      (compare-octet-vector-to-span key page 3 65)))
          (setf (aref page (+ offset 3)) 128)))))

(rove:deftest ordered-plain-btree-leaf-insert
    (flet ((key (&rest bytes)
             (make-array (length bytes) :element-type '(unsigned-byte 8)
                                        :initial-contents bytes)))
      (let* ((low (key 1))
             (middle (key 1 2))
             (high (key 2))
             (entries (list (list low 1 1) (list middle 3 4) (list high 5 1)))
             (page (btree-page-build entries nil)))
        (dolist (entry (list (list high 6 1) (list low 1 0) (list middle 2 5)
                             (list middle 3 2) (list (key 0) 1 1)))
          (rove:ok (apply #'btree-insert-plain-leaf page entry)))
        (rove:ok (equalp (btree-page-entries page nil)
                         (list (list (key 0) 1 1) (list low 1 0) (list low 1 1)
                               (list middle 2 5) (list middle 3 2) (list middle 3 4)
                               (list high 5 1) (list high 6 1)))
                 "line pointer order uses key bytes and both TID fields")
        (let ((before (copy-seq page))
              (oversize (make-array +blcksz+ :element-type '(unsigned-byte 8)
                                             :initial-element 1)))
          (rove:ok (not (btree-insert-plain-leaf page oversize 1 1)))
          (rove:ok (equalp page before) "the split fallback sees the original page"))
        (let* ((segmented (make-btree-storage-key :logical low :payload low))
               (segmented-page (btree-page-build (list (list segmented 1 1)) nil))
               (unused-page (copy-seq page))
               (bad-header (copy-seq page)))
          (page-set-lp unused-page 1 0 +lp-unused+ 0)
          (setf (page-lower bad-header) (1+ (page-lower bad-header)))
          (dolist (input (list segmented-page unused-page bad-header))
            (let ((before (copy-seq input)))
              (rove:ok (not (btree-insert-plain-leaf input low 1 5)))
              (rove:ok (equalp input before) "fallback leaves the source page intact")))))))

(rove:deftest compressed-reuse-requires-exact-claimed-bytes
    (let* ((column (make-pg-column :name "v" :type :text :typmod -1 :attnum 1))
           (compressed (make-heap-compressed-varlena :payload #(1 2)))
           (tuple (make-htup :values (vector "abc") :physical-compressed (vector compressed)))
           (assignment (cons column (list :assignment (list :col 1 :type :text :typmod -1) :type :text :typmod -1))))
      (rove:ok (eq compressed (aref (unchanged-tuple-compressed-values tuple (list assignment) (vector "abc")) 0)))
      (rove:ok (null (aref (unchanged-tuple-compressed-values tuple (list assignment) (vector "ABC")) 0)))
      (let ((conflict (cons column (list :expr (cdr assignment)))))
        (rove:ok (eq compressed (aref (unchanged-tuple-compressed-values tuple (list conflict) (vector "abc")) 0))))))

(rove:deftest query-origin-follows-selected-branch
    (let* ((origin (make-datum-origin :compressed (make-heap-compressed-varlena :payload #(1 2))))
           (origins (vector origin))
           (environment (vector "abc"))
           (column (list :col 1 :type :text :typmod -1))
           (empty (list :const "" :type :text :typmod -1))
           (null (list :const +null+ :type :text :typmod -1)))
      (multiple-value-bind (value selected)
          (eval-expr-with-origin (list :coalesce (list null column) :type :text :typmod -1)
                                 environment origins)
        (rove:ok (string= value "abc"))
        (rove:ok (eq selected origin)))
      (multiple-value-bind (value selected)
          (eval-expr-with-origin (list :case (list (list (list :bool t) column)) empty :type :text :typmod -1)
                                 environment origins)
        (rove:ok (string= value "abc"))
        (rove:ok (eq selected origin)))
      (multiple-value-bind (value selected)
          (eval-expr-with-origin (list :concat column empty :type :text :typmod -1)
                                 environment origins)
        (rove:ok (string= value "abc"))
        (rove:ok (null selected)))))

(rove:deftest query-origin-assignment-typmods
    (flet ((expression (type typmod) (list :col 1 :type type :typmod typmod))
           (column (type typmod) (make-pg-column :type type :typmod typmod)))
      (rove:ok (datum-origin-assignment-compatible-p (expression :text -1) (column :varchar -1)))
      (rove:ok (not (datum-origin-assignment-compatible-p (expression :text -1) (column :varchar 30004))))
      (rove:ok (datum-origin-assignment-compatible-p (expression :varchar 30004) (column :varchar 40004)))
      (rove:ok (not (datum-origin-assignment-compatible-p (expression :varchar 30004) (column :varchar 20004))))
      (let ((old (+ 4 (ash 20 16) 2))
            (wider (+ 4 (ash 30 16) 2))
            (other-scale (+ 4 (ash 30 16) 3)))
        (rove:ok (datum-origin-assignment-compatible-p (expression :numeric old) (column :numeric wider)))
        (rove:ok (not (datum-origin-assignment-compatible-p (expression :numeric old) (column :numeric other-scale)))))))

(rove:deftest sorted-origin-payload-is-owned
    (let* ((bytes (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(1 2 3)))
           (origin (make-datum-origin :external-p t :compressed (make-heap-compressed-varlena :payload bytes)))
           (packed (datum-origins-for-spill (vector origin nil)))
           (restored (datum-origins-from-spill packed))
           (copy (datum-origin-compressed (aref restored 0))))
      (setf (aref bytes 0) 9)
      (rove:ok (= 1 (aref (heap-compressed-varlena-payload copy) 0)))
      (rove:ok (datum-origin-external-p (aref restored 0)))
      (rove:ok (null (aref restored 1)))))

(rove:deftest external-origin-descriptor-is-owned
    (let* ((descriptor (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(4 5 6)))
           (origin (make-datum-origin :external-p t :descriptor descriptor))
           (restored (datum-origins-from-spill (datum-origins-for-spill (vector origin)))))
      (setf (aref descriptor 0) 9)
      (rove:ok (null (datum-origin-compressed (aref restored 0))))
      (rove:ok (datum-origin-external-p (aref restored 0)))
      (rove:ok (= 4 (aref (datum-origin-descriptor (aref restored 0)) 0)))))

(rove:deftest replay-origin-readers-own-payloads
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (dolist (limit '(1 100000))
          (let* ((*datum-origin-capture* t)
                 (bytes (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(1 2 3)))
                 (origin (make-datum-origin :external-p t
                                            :compressed (make-heap-compressed-varlena :payload bytes)))
                 (raw-origin (make-datum-origin :external-p t :descriptor (copy-seq bytes)))
                 (done nil)
                 (producer (make-sql-iterator
                            (lambda ()
                              (unless done
                                (setf done t)
                                (values (vector "row") t (vector origin raw-origin))))))
                 (store (make-query-replay-store producer limit))
                 (first-reader (make-query-replay-reader store))
                 (second-reader (make-query-replay-reader store)))
            (unwind-protect
                 (let ((*datum-origin-capture* nil))
                   (multiple-value-bind (row present origins) (sql-iterator-next first-reader)
                     (rove:ok present)
                     (rove:ok (equal "row" (aref row 0)))
                     (setf (aref (heap-compressed-varlena-payload
                                  (datum-origin-compressed (aref origins 0))) 0) 9)
                     (setf (aref (datum-origin-descriptor (aref origins 1)) 0) 9))
                   (multiple-value-bind (row present origins) (sql-iterator-next second-reader)
                     (declare (ignore row))
                     (rove:ok present)
                     (rove:ok (datum-origin-external-p (aref origins 0)))
                     (rove:ok (= 1 (aref (heap-compressed-varlena-payload
                                          (datum-origin-compressed (aref origins 0))) 0)))
                     (rove:ok (= 1 (aref bytes 0)))
                     (rove:ok (null (datum-origin-compressed (aref origins 1))))
                     (rove:ok (= 1 (aref (datum-origin-descriptor (aref origins 1)) 0)))))
              (close-query-replay-store store)))))))

(rove:deftest replay-candidate-rejection-advances-without-copy
    (let* ((store (make-query-replay-store nil))
           (rejected (vector "rejected"))
           (accepted (vector (copy-seq "accepted")))
           (inspected nil))
      (unwind-protect
           (progn
             (append-query-replay-row store rejected)
             (append-query-replay-row store accepted)
             (let* ((records (query-replay-store-memory-rows store))
                    (borrowed-rejected (first (aref records 0)))
                    (borrowed-accepted (first (aref records 1)))
                    (screened (make-query-replay-reader
                               store :candidate-p (lambda (row)
                                                    (cond ((eq row borrowed-accepted)
                                                           (push :accepted inspected)
                                                           t)
                                                          ((eq row borrowed-rejected)
                                                           (push :rejected inspected)
                                                           nil)))))
                    (plain (make-query-replay-reader store)))
               (rove:ok (equal (multiple-value-list (sql-iterator-next screened)) '(nil t)))
               (rove:ok (equal inspected '(:rejected)))
               (multiple-value-bind (row present) (sql-iterator-next screened)
                 (rove:ok present)
                 (rove:ok (equal inspected '(:accepted :rejected)))
                 (rove:ok (equalp row accepted))
                 (setf (char (aref row 0) 0) #\X))
               (rove:ok (equalp (sql-iterator-next plain) rejected))
               (rove:ok (equalp (sql-iterator-next plain) accepted))))
        (close-query-replay-store store))))

(rove:deftest nested-loop-replay-keeps-unmatched-row-positions
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (dolist (limit '(1 1000000))
          (let* ((*query-work-memory-bytes* limit)
                 (left-rows (list (vector 1 "left") (vector +null+ "null-left")))
                 (right-rows (list (vector 9 "first") (vector 1 "match")
                                   (vector +null+ "null-right") (vector 7 "last")))
                 (join (list :type :full :left-width 2 :right-width 2
                             :qual '(:binop "=" (:col 1 :type :int4) (:col 3 :type :int4))))
                 (left (make-sql-iterator (lambda ()
                                            (let ((present (not (null left-rows))))
                                              (values (pop left-rows) present)))))
                 (right (make-sql-iterator (lambda ()
                                             (let ((present (not (null right-rows))))
                                               (values (pop right-rows) present)))))
                 (iterator (make-nested-loop-iterator join left right))
                 (rows nil))
            (unwind-protect
                 (progn
                   (map-sql-iterator iterator (lambda (row) (push row rows)))
                   (rove:ok (equalp (nreverse rows)
                                    (list (vector 1 "left" 1 "match")
                                          (vector +null+ "null-left" +null+ +null+)
                                          (vector +null+ +null+ 9 "first")
                                          (vector +null+ +null+ +null+ "null-right")
                                          (vector +null+ +null+ 7 "last")))
                            "skipped candidates keep their positions across replay and spill"))
              (close-sql-iterator iterator)))))))

(rove:deftest relation-definition-revision-round-trips
    (let* ((class (make-pg-class :oid 10001 :name "options_probe" :relfilenode 10001 :columns #()))
           (legacy (class-to-sexp class)))
      (rove:ok (null (member :reloptions-revision legacy)))
      (rove:ok (= 0 (pg-class-definition-revision (class-from-sexp legacy))))
      (setf (pg-class-definition-revision class) 2)
      (let ((recovered (class-from-sexp (class-to-sexp class))))
        (rove:ok (= 2 (pg-class-definition-revision (catalog-mutation-copy-class recovered))))
        (rove:ok (equal (catalog-relation-definition-version class)
                        (catalog-relation-definition-version recovered))))))

(rove:deftest sequence-definition-revision-round-trips
    (let* ((sequence (make-pg-sequence :oid 10001 :name "sequence_probe"))
           (legacy (sequence-to-sexp sequence)))
      (rove:ok (null (member :definition-revision legacy)))
      (rove:ok (= 0 (pg-sequence-definition-revision (sequence-from-sexp legacy))))
      (setf (pg-sequence-definition-revision sequence) 2)
      (let ((recovered (sequence-from-sexp (sequence-to-sexp sequence))))
        (rove:ok (= 2 (pg-sequence-definition-revision (catalog-mutation-copy-sequence recovered))))
        (setf (pg-sequence-last-value recovered) 42
              (pg-sequence-called-p recovered) t)
        (rove:ok (equal (regclass-definition-version sequence)
                        (regclass-definition-version recovered))))))

(rove:deftest view-catalog-roundtrip-preserves-storage-free-class
    (let* ((reference (make-view-relation-reference
                       :oid 70 :name "base" :attributes '(("id" . 3))))
           (source "CREATE VIEW persisted AS SELECT id FROM base")
           (definition (make-pg-view-definition
                        :query (list :from reference) :source source
                        :dependencies '(70) :attribute-dependencies '((70 . 3))
                        :routine-dependencies '(10001)))
           (class (make-pg-class
                   :oid 71 :name "persisted"
                   :columns (vector (make-pg-column :name "id"))
                   :view-definition definition))
           (encoded (class-to-sexp class))
           (decoded (class-from-sexp encoded))
           (recovered (pg-class-view-definition decoded)))
      (rove:ok (eql 1 (getf (view-definition-to-sexp definition) :version)))
      (rove:ok (equal encoded (class-to-sexp decoded)))
      (rove:ok (null (pg-class-relfilenode decoded)))
      (rove:ok (string= "id" (pg-column-name (aref (pg-class-columns decoded) 0))))
      (rove:ok (string= source (pg-view-definition-source recovered)))
      (rove:ok (equal '(70) (pg-view-definition-dependencies recovered)))
      (rove:ok (equal '((70 . 3)) (pg-view-definition-attribute-dependencies recovered)))
      (rove:ok (equal '(10001) (pg-view-definition-routine-dependencies recovered)))
      (let ((legacy (view-definition-to-sexp definition)))
        (remf legacy :routine-dependencies)
        (rove:ok (null (pg-view-definition-routine-dependencies
                        (view-definition-from-sexp legacy)))))
      (rove:ok (equalp reference (getf (pg-view-definition-query recovered) :from)))))

(rove:deftest view-column-collation-catalog-roundtrip
    (let* ((column (make-pg-column :name "v" :type :text :typmod -1 :attnum 1
                                   :collation-oid (sql-type-collation-oid :name)))
           (encoded (column-to-sexp column)))
      (rove:ok (= (sql-type-collation-oid :name)
                  (sql-column-collation-oid (column-from-sexp encoded))))
      (remf encoded :collation-oid)
      (rove:ok (= (sql-type-collation-oid :text)
                  (sql-column-collation-oid (column-from-sexp encoded))))))

(rove:deftest view-replacement-compares-stored-column-collation
    (let* ((column (make-pg-column :name "v" :type :text :typmod -1 :attnum 1
                                   :collation-oid (sql-type-collation-oid :name)))
           (view (make-pg-class
                  :oid 900001 :name "saved_view" :columns (vector column)))
           (replacement (copy-pg-column column)))
      (check-view-replacement-columns view (vector replacement))
      (setf (pg-column-collation-oid replacement) (sql-type-collation-oid :text))
      (rove:ok
       (signals-sqlstate-p "42P16" (check-view-replacement-columns view (vector replacement))))))

(rove:deftest view-routine-dependency-validates-both-commit-orders
    (let* ((*backend* nil)
           (database (make-database :name "postgres" :oid 5))
           (routine (make-pg-routine :oid 10001 :schema "public" :name "seed"))
           (signature (pg-routine-signature routine))
           (view (make-pg-class :oid 10002 :name "dependent"
                                :view-definition (make-pg-view-definition
                                                  :routine-dependencies '(10001))))
           (create (make-catalog-transaction database))
           (drop (make-catalog-transaction database)))
      (setf (gethash signature (database-routines database)) routine)
      (catalog-transaction-stage create :table "dependent" view)
      (catalog-transaction-stage drop :routine signature nil)
      (rove:ok (eq view (gethash "dependent" (catalog-transaction-validate create database))))
      (rove:ok (zerop (hash-table-count (catalog-transaction-validate drop database))))
      (remhash signature (database-routines database))
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate create database)))
      (setf (gethash signature (database-routines database)) routine
            (gethash "dependent" (database-tables database)) view)
      (rove:ok (signals-sqlstate-p "40001" (catalog-transaction-validate drop database)))))

(rove:deftest test-toast-catalog-ownership-roundtrip
    (let* ((toast (make-pg-toast :oid 100 :relfilenode 101 :index-oid 102
                                 :index-relfilenode 103 :relfrozenxid 20))
           (class (make-pg-class :oid 50 :name "parent" :relfilenode 51
                                 :relfrozenxid 25 :columns #() :indexes nil
                                 :toast toast))
           (decoded (class-from-sexp (class-to-sexp class)))
           (snapshot (catalog-mutation-copy-class class)))
      (rove:ok (equalp toast (pg-class-toast decoded)) "TOAST metadata survives catalog encoding")
      (setf (pg-toast-relfilenode toast) 500)
      (catalog-mutation-restore-class class snapshot)
      (rove:ok (= 101 (pg-toast-relfilenode (pg-class-toast class)))
               "rollback restores independent TOAST ownership metadata")))

(rove:deftest concurrent-index-ddl-parses-supported-options
    (let ((create (first (parse-statements
                          "CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS idx ON tbl (id) NULLS NOT DISTINCT")))
          (drop (first (parse-statements
                        "DROP INDEX CONCURRENTLY IF EXISTS idx RESTRICT")))
          (ordinary (first (parse-statements "DROP INDEX idx"))))
      (rove:ok (eq :create-index (getf create :type)))
      (rove:ok (and (getf create :concurrently) (getf create :unique)
                    (getf create :if-not-exists) (getf create :nulls-not-distinct)))
      (rove:ok (and (eq :drop-index (getf drop :type))
                    (getf drop :concurrently) (getf drop :if-exists)
                    (equal '("idx") (getf drop :names))))
      (rove:ok (not (getf ordinary :concurrently))))
  (dolist (sql '("DROP INDEX CONCURRENTLY a, b" "DROP INDEX CONCURRENTLY a CASCADE"))
    (rove:ok (signals-sqlstate-p "0A000" (parse-statements sql)))))

(rove:deftest index-catalog-omits-default-state-flags
    (let* ((index (make-pg-index :oid 51 :name "idx" :valid-p nil))
           (image (index-to-sexp index))
           (decoded (index-from-sexp image)))
      (rove:ok (null (get-properties image '(:ready :live :logical-visible))))
      (rove:ok (not (pg-index-valid-p decoded)))
      (rove:ok (pg-index-ready-p decoded))
      (rove:ok (pg-index-live-p decoded))
      (rove:ok (pg-index-logical-visible-p decoded))))

(rove:deftest logical-bootstrap-excludes-local-index-residue
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)))
           (table (make-pg-class :name "tbl" :oid 41 :columns columns
                                 :indexes (list 51 52)))
           (creating (index-from-sexp
                      '(:oid 51 :name "creating" :table-oid 41 :columns (1)
                        :valid nil :ready t :live t :logical-visible nil)))
           (legacy (index-from-sexp
                    '(:oid 52 :name "legacy" :table-oid 41 :columns (1)
                      :valid nil :ready t :live t :logical-visible t))))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "tbl" (database-tables database)) table
            (gethash "creating" (database-indexes database)) creating
            (gethash "legacy" (database-indexes database)) legacy)
      (rove:ok (equal '("legacy")
                      (mapcar (lambda (entry) (getf entry :name))
                              (getf (catalog-replication-bootstrap-data database) :indexes))))
      (rove:ok (eq nil (getf (index-to-sexp creating) :logical-visible :missing)))
      (rove:ok (pg-index-logical-visible-p (index-from-sexp (index-to-sexp legacy))))))

(cl-spec:defproperty concurrent-index-catalog-state-roundtrip
    ((valid (member nil t)) (ready (member nil t)) (live (member nil t))
                            (logical-visible (member nil t)))
  (:about index-from-sexp index-to-sexp)
  (:trials (:normal 100))
  (let* ((encoded (list :valid valid :ready ready :live live :logical-visible logical-visible))
         (result (index-from-sexp (index-to-sexp (index-from-sexp encoded)))))
    (and (eq valid (pg-index-valid-p result))
         (eq ready (pg-index-ready-p result))
         (eq live (pg-index-live-p result))
         (eq logical-visible (pg-index-logical-visible-p result)))))

(rove:deftest concurrent-index-catalog-generated-roundtrip
    (unit-check-property 'concurrent-index-catalog-state-roundtrip :seed 1050))

(rove:deftest test-catalog-mutation-rollback-preserves-object-identity
    (let* ((*catalog* (make-catalog :next-oid 20000))
           (*wal-pending-deletes* nil)
           (database (make-database))
           (table (make-pg-class :name "t" :columns
                                 (vector (make-pg-column :default-expression (list :const 7)))
                                 :indexes (list 51)))
           (index (make-pg-index :name "i" :columns (list 1)))
           (sequence (make-pg-sequence :name "s" :last-value 9))
           (publication (make-pg-publication :name "p" :tables (list (list "t")))))
      (setf (gethash "t" (database-tables database)) table
            (gethash "i" (database-indexes database)) index
            (gethash "s" (database-sequences database)) sequence
            (gethash "p" (database-publications database)) publication)
      (let ((snapshot (catalog-capture-mutation-snapshot database)))
        (clrhash (database-tables database))
        (setf (first (pg-class-indexes table)) 52
              (second (pg-column-default-expression (aref (pg-class-columns table) 0))) 8
              (first (pg-index-columns index)) 2
              (pg-sequence-last-value sequence) 10
              (caar (pg-publication-tables publication)) "other")
        (catalog-restore-mutation-snapshot snapshot))
      (rove:ok (eq table (gethash "t" (database-tables database))))
      (rove:ok (eq index (gethash "i" (database-indexes database))))
      (rove:ok (eq sequence (gethash "s" (database-sequences database))))
      (rove:ok (eq publication (gethash "p" (database-publications database))))
      (rove:ok (equal '(51) (pg-class-indexes table)))
      (rove:ok (equal '(:const 7) (pg-column-default-expression (aref (pg-class-columns table) 0))))
      (rove:ok (equal '(1) (pg-index-columns index)))
      (rove:ok (= 9 (pg-sequence-last-value sequence)))
      (rove:ok (equal '(("t")) (pg-publication-tables publication)))))

(defun catalog-image-matches-printer-p (&optional view)
  "Check standalone and directly assembled WAL images against the full catalog printer."
  (let ((expected (string->bytes
                   (with-output-to-string (out)
                     (with-standard-io-syntax
                       (prin1 (catalog-to-sexp *catalog* view) out)
                       (terpri out)))))
        (deletes '(37 4294967294)))
    (and (equalp expected (catalog-image-bytes view))
         (multiple-value-bind (nodes bytes)
             (wal-decode-catalog-payload
              (catalog-image-bytes view (lambda (size)
                                          (wal-encode-catalog-prefix size deletes :allocate-payload #'make-catalog-octets))))
           (and (equal deletes nodes) (equalp expected bytes))))))

(cl-spec:defproperty catalog-images-preserve-live-edits
    ((seed (range integer 1 200)) (length (range integer 1 12)))
  (:about catalog-image-bytes)
  (:trials (:normal 128))
  (let* ((*catalog* (make-catalog :cluster-identity "catalog-test"))
         (db (make-database :name "main" :oid 1))
         (column (make-pg-column :attnum 1 :name (make-string length :initial-element #\x)
                                 :type :int8 :default-expression (list :const seed)))
         (table (make-pg-class :oid 10 :name "Ω\\\"" :relfilenode 10 :columns (vector column)
                               :indexes (list 21) :toast (make-pg-toast :relfrozenxid seed)))
         (index (make-pg-index :name "idx" :oid 21 :table-oid 10 :columns (list 1)
                               :predicate (list :const seed) :valid-p t)))
    (setf (gethash "main" (catalog-databases *catalog*)) db
          (gethash (pg-class-name table) (database-tables db)) table
          (gethash (pg-index-name index) (database-indexes db)) index)
    (and (catalog-image-matches-printer-p)
         (loop repeat length for i from 0
               ;; Warm the cache between edits so one field cannot mask a stale hit on another.
               always (and (progn (setf (char (pg-column-name column) i) #\λ)
                                  (catalog-image-matches-printer-p))
                           (progn (setf (second (pg-column-default-expression column)) (+ 10 seed i))
                                  (catalog-image-matches-printer-p))
                           (progn (setf (pg-toast-relfrozenxid (pg-class-toast table)) (+ 20 seed i))
                                  (catalog-image-matches-printer-p))
                           (progn (setf (pg-class-partition-autoanalyze-pending-p table) (evenp i))
                                  (catalog-image-matches-printer-p))
                           (progn (setf (pg-index-ready-p index) (oddp i))
                                  (catalog-image-matches-printer-p))
                           (progn (setf (second (pg-index-predicate index)) (- i seed))
                                  (catalog-image-matches-printer-p)))))))

(rove:deftest catalog-image-printer-contract
    (unit-check-property 'catalog-images-preserve-live-edits
                         :seed 7620 :profile :normal :expected-trials 128))

(cl-spec:defproperty catalog-default-fields-round-trip
    ((mask (range integer 0 32767)))
  (:about class-from-sexp)
  (:trials (:normal 256))
  (flet ((on (bit) (logbitp bit mask)))
    (let* ((column (make-pg-column
                    :name "k" :type :varchar :attnum 1 :typmod (if (on 0) 131 -1)
                    :notnull (on 1) :default-sequence-name (and (on 2) "seq")
                    :default-expression (and (on 3) (list :const mask))
                    :default-sql (and (on 4) "'default'") :storage (and (on 5) :plain)))
           (table (make-pg-class
                   :oid 10 :name "leaf" :relfilenode 10 :relfrozenxid 3 :columns (vector column)
                   :indexes (and (on 6) (list 21))
                   :toast (and (on 7) (make-pg-toast :oid 11 :relfrozenxid 3))
                   :checks (and (on 8) (list (list :const mask)))
                   :statistics (and (on 9) (make-pg-table-statistics :row-count mask :columns #()))))
           (index (make-pg-index
                   :name "idx" :oid 21 :table-oid 10 :columns (list 1)
                   :unique-p (on 10) :primary-p (on 11) :constraint-p (on 12)
                   :nulls-not-distinct-p (on 13) :valid-p (not (on 14))))
           (saved (class-to-sexp table))
           (saved-index (index-to-sexp index)))
      (and (class-matches-sexp-p table saved)
           (index-matches-sexp-p index saved-index)
           (equalp table (class-from-sexp saved))
           (equalp index (index-from-sexp saved-index))
           ;; Dropping an optional key and adding one both invalidate a cached image.
           (progn (setf (pg-column-typmod column) (if (on 0) -1 131)
                        (pg-index-valid-p index) (on 14))
                  (not (class-matches-sexp-p table saved)))
           (not (index-matches-sexp-p index saved-index))))))

(rove:deftest catalog-default-field-encoding
    (unit-check-property 'catalog-default-fields-round-trip
                         :seed 7623 :profile :normal :expected-trials 256)
  (let* ((column (make-pg-column :attnum 1 :name "k" :type :int8 :typmod -1))
         (table (make-pg-class :oid 10 :name "leaf" :relfilenode 10 :columns (vector column)))
         (index (make-pg-index :name "idx" :oid 21 :table-oid 10 :columns (list 1) :valid-p t)))
    (flet ((absent (image keys)
             (every (lambda (key) (eq :absent (getf image key :absent))) keys)))
      (rove:ok (absent (column-to-sexp column)
                       '(:typmod :notnull :default-sequence :default-expression :default-sql :storage)))
      (rove:ok (absent (class-to-sexp table) '(:indexes :toast :checks :statistics)))
      (rove:ok (absent (index-to-sexp index)
                       '(:unique :primary :constraint :nulls-not-distinct :valid))))))

(rove:deftest catalog-codec-rejects-shadowed-operations
    (dolist (options '((:encode nil) (:decode nil) (:match nil) (:optional-codec column)))
      (rove:ok (rove:signals
                (macroexpand-1 `(define-catalog-codec (class nil class-matches-sexp-p) make-pg-class
                                  (:columns pg-class-columns :columns :vector-of column ,@options)))
                'simple-error))))

(rove:deftest catalog-image-requires-exact-buffer
    (let ((bytes (string->bytes "abc")))
      (flet ((join (length)
               (catalog-join-image-chunks
                (list bytes) (length bytes)
                (lambda (n)
                  (declare (ignore n))
                  (values (make-array length :element-type '(unsigned-byte 8)
                                             :initial-element 7)
                          1)))))
        (rove:ok (equalp (join 4) #(7 97 98 99)))
        (rove:ok (rove:signals (join 3) 'simple-error))
        (rove:ok (rove:signals (join 5) 'simple-error)))))

(rove:deftest catalog-publication-buffer-ownership
    (let ((*catalog-publication-buffer* nil))
      (flet ((private-p (v) (typep v '(simple-array (unsigned-byte 8) (*)))))
        (with-catalog-publication-buffer (allocate)
          (rove:ok (private-p (allocate 17))))
        (rove:ok (null *catalog-publication-buffer*))
        (with-write-lock
          (with-catalog-publication-buffer (outer)
            (let ((bytes (outer 37)))
              (rove:ok (eq (array-displacement bytes) *catalog-publication-buffer*))
              (fill bytes 19)
              (with-catalog-publication-buffer (nested)
                (let ((other (nested 73)))
                  (rove:ok (private-p other))
                  (fill other 23)))
              (rove:ok (private-p (outer 5)))
              (rove:ok (every (lambda (byte) (= byte 19)) bytes))))
          (let ((original *catalog-publication-buffer*))
            (with-catalog-publication-buffer (allocate)
              (rove:ok (private-p (allocate (1+ +catalog-publication-buffer-limit+)))))
            (rove:ok (eq original *catalog-publication-buffer*))
            (rove:ok (rove:signals
                      (with-catalog-publication-buffer (allocate)
                        (fill (allocate 777) 31)
                        (error "interrupted catalog write"))
                      'simple-error))
            (rove:ok (> (length *catalog-publication-buffer*) (length original))))
          (let ((backing *catalog-publication-buffer*)
                (part (string->bytes "short"))
                (deletes '(37 42)))
            (with-catalog-publication-buffer (allocate)
              (let ((payload (catalog-join-image-chunks
                              (list part) (length part)
                              (lambda (n) (wal-encode-catalog-prefix n deletes :allocate-payload #'allocate)))))
                (rove:ok (eq backing (array-displacement payload)))
                (rove:ok (equalp payload (wal-encode-catalog-payload part deletes)))
                (rove:ok (= 31 (aref backing (length payload))))
                (multiple-value-bind (nodes bytes) (wal-decode-catalog-payload payload :borrow-image-p t)
                  (rove:ok (equal nodes deletes))
                  (rove:ok (equalp bytes part))))))))))

(rove:deftest catalog-image-snapshots-and-rollback
    (let* ((*catalog* (make-catalog :cluster-identity "test"))
           (db (make-database :name "primary" :oid 1))
           (other (make-database :name "other" :oid 2))
           (table (make-pg-class :oid 10 :name "stock" :columns #() :indexes (list 11)))
           (index (make-pg-index :name "stock_i" :oid 11 :table-oid 10 :columns (list 1)))
           (view (make-database :name "primary" :oid 1))
           (replacement (copy-pg-class table)))
      (setf (gethash "primary" (catalog-databases *catalog*)) db
            (gethash "other" (catalog-databases *catalog*)) other
            (gethash "stock" (database-tables db)) table
            (gethash "stock_i" (database-indexes db)) index
            (gethash "stock" (database-tables view)) replacement
            (pg-class-indexes replacement) nil
            (gethash "counter" (database-sequences other))
            (make-pg-sequence :name "counter" :oid 20 :last-value 17))
      (rove:ok (catalog-image-matches-printer-p))
      (let ((original (catalog-image-bytes))
            (snapshot (catalog-capture-mutation-snapshot db)))
        (rove:ok (catalog-image-matches-printer-p view))
        (rove:ok (not (equalp original (catalog-image-bytes view))))
        (setf (car (pg-class-indexes table)) 12
              (pg-class-statistics table) (make-pg-table-statistics :row-count 21 :columns #())
              (pg-index-valid-p index) t)
        (rove:ok (catalog-image-matches-printer-p))
        (catalog-restore-mutation-snapshot snapshot)
        (rove:ok (equalp original (catalog-image-bytes))))
      (setf (pg-class-name table) (coerce "stock" 'simple-base-string))
      (rove:ok (catalog-image-matches-printer-p))
      (setf (pg-class-name table) (coerce "stock" '(simple-array character (*))))
      (rove:ok (catalog-image-matches-printer-p))))

(rove:deftest catalog-image-rechecks-analyzed-leaves
    (let* ((*catalog* (make-catalog :cluster-identity "stats"))
           (db (make-database :name "primary" :oid 1))
           (item (cons (copy-seq "red") 0.5d0))
           (column (make-pg-column-statistics :distinct-count 2 :most-common-values (list item)
                                              :histogram-bounds (list 1 4)))
           (stats (make-pg-table-statistics :row-count 50 :sample-count 50 :columns (vector column)))
           (table (make-pg-class :oid 10 :name "leaf" :columns #() :statistics stats
                                 :toast (make-pg-toast :oid 11 :relfrozenxid 20))))
      (setf (gethash "primary" (catalog-databases *catalog*)) db
            (gethash "leaf" (database-tables db)) table)
      (rove:ok (catalog-image-matches-printer-p))
      (flet ((edit (change)
               (let ((saved (car (gethash table *catalog-relation-images*))))
                 (rove:ok (class-matches-sexp-p table saved))
                 (funcall change)
                 (rove:ok (not (class-matches-sexp-p table saved)))
                 (rove:ok (catalog-image-matches-printer-p)))))
        (edit (lambda () (setf (char (car item) 0) #\R)))
        (edit (lambda () (setf (cdr item) 0.5f0)))
        (edit (lambda () (setf (cdr item) 0.25f0)))
        (edit (lambda () (setf (second (pg-column-statistics-histogram-bounds column)) 5)))
        (edit (lambda () (setf (pg-column-statistics-correlation column) -0.0d0)))
        (edit (lambda () (setf (pg-table-statistics-columns stats) #())))
        (edit (lambda () (setf (pg-class-statistics table) nil)))
        (edit (lambda () (setf (pg-class-toast table) nil))))))

(cl-spec:defproperty catalog-float-snapshot-compares-bits
    ((hi (range integer 0 #xffffffff)) (lo (range integer 0 #xffffffff)))
  (:about catalog-float-matches-sexp-p)
  (:trials (:normal 256))
  (flet ((check (bits type)
           (let* ((value (sql-float-from-bits bits type))
                  (saved (list :pg-catalog-float type bits)))
             (and (equal saved (catalog-expression-to-sexp value))
                  (catalog-expression-matches-sexp-p value saved)
                  (not (catalog-expression-matches-sexp-p
                        (sql-float-from-bits (logxor 1 bits) type) saved))))))
    (and (check lo :float4) (check (logior (ash hi 32) lo) :float8))))

(rove:deftest catalog-float-snapshot-contract
    (unit-check-property 'catalog-float-snapshot-compares-bits
                         :seed 7621 :profile :normal :expected-trials 256)
  (rove:ok (not (catalog-expression-matches-sexp-p -0.0d0 (catalog-expression-to-sexp 0.0d0))))
  (rove:ok (not (catalog-expression-matches-sexp-p 0.0f0 (catalog-expression-to-sexp 0.0d0)))))

(rove:deftest catalog-positional-snapshots-require-every-field
    (let* ((descriptor (build-range-descriptor 42 1 :int8 7 nil))
           (parent (make-pg-class :oid 42 :columns #() :partitioning descriptor)))
      ;; Both encodings end in NIL. A missing field must not match that NIL.
      (flet ((check (object encode matches)
               (let ((snapshot (funcall encode object)))
                 (rove:ok (funcall matches object snapshot))
                 (rove:ok (not (funcall matches object (butlast snapshot))))
                 (rove:ok (not (funcall matches object (append snapshot '(nil))))))))
        (check descriptor #'partitioning-to-sexp #'partitioning-matches-sexp-p)
        (check parent #'catalog-class-definition-version #'catalog-class-definition-matches-p))))

(rove:deftest catalog-image-partition-descriptors
    (let* ((*catalog* (make-catalog :cluster-identity "test"))
           (*catalog-relation-images* (make-hash-table :test #'eq))
           (db (partition-test-database))
           (parent (gethash "p" (database-tables db)))
           (child (gethash "c" (database-tables db))))
      (setf (gethash (database-name db) (catalog-databases *catalog*)) db)
      (rove:ok (catalog-image-matches-printer-p))
      (rove:ok (gethash parent *catalog-relation-images*))
      ;; Replace descriptors with identical headers. Each changed bound or slot
      ;; map must invalidate the parent image as well as the leaf image.
      (dolist (lower '(5 6))
        (dolist (slots (list nil #(1 0) #(0 1)))
          (let ((bound (make-partition-bound :parent-oid 10 :attnum 1 :name "c" :oid 11
                                             :lower lower :upper :maxvalue :child-slots slots)))
            (setf (pg-class-partitioning parent) (build-range-descriptor 10 1 :int8 3 (list bound))
                  (pg-class-partition-bound child) bound)
            (rove:ok (catalog-image-matches-printer-p)))))
      (setf (pg-class-partitioning parent) (build-range-descriptor 10 1 :int8 4 nil)
            (pg-class-partition-bound child) nil)
      (rove:ok (catalog-image-matches-printer-p))
      (dolist (horizon '(2 3))
        (setf (pg-class-partition-maintenance-policy parent)
              (make-partition-maintenance-policy :parent-oid 10 :key-type :int8 :origin 0
                                                 :stride-kind :fixed :stride 60 :horizon horizon))
        (rove:ok (catalog-image-matches-printer-p)))
      (setf (pg-column-default-expression (aref (pg-class-columns child) 0))
            (list :const (make-string +catalog-relation-image-limit+ :initial-element #\x)))
      (rove:ok (catalog-image-matches-printer-p))
      (rove:ok (not (gethash child *catalog-relation-images*)))))

(rove:deftest type-modifier-widths-preserve-coercion-and-origin-rules
    (rove:ok (null (sql-varchar-typmod-length -1)))
  (rove:ok (null (sql-varchar-typmod-length 3)))
  (rove:ok (= 0 (sql-varchar-typmod-length 4)))
  (rove:ok (= 2 (sql-varchar-typmod-length (sql-varchar-typmod 2))))
  (rove:ok (string= "" (sql-varchar-cast-value "é" 4)))
  (let ((source (sql-numeric-typmod 4 -2))
        (widened (sql-numeric-typmod 6 -2))
        (changed-scale (sql-numeric-typmod 6 2)))
    (rove:ok (datum-origin-coercion-compatible-p :numeric source :numeric widened))
    (rove:ok (not (datum-origin-coercion-compatible-p :numeric widened :numeric source)))
    (rove:ok (not (datum-origin-coercion-compatible-p :numeric source :numeric changed-scale)))
    (rove:ok (datum-origin-coercion-compatible-p :numeric source :numeric -1))
    (rove:ok (not (datum-origin-coercion-compatible-p :numeric -1 :numeric source)))))

(rove:deftest catalog-replay-keeps-numeric-and-timestamp-type-modifiers
    (let* ((typmod (sql-numeric-typmod 9 -3))
           (numeric (make-pg-column :name "n" :type :numeric :typmod typmod))
           (timestamp (make-pg-column :name "t" :type :timestamp :typmod 2)))
      (rove:ok (= typmod #x90801))
      (rove:ok (equal '(9 -3) (multiple-value-list (sql-numeric-typmod-components typmod))))
      (rove:ok (string= "numeric(9,-3)" (catalog-expression-type-sql :numeric typmod)))
      (rove:ok (string= "\"n\" numeric(9,-3)" (catalog-column-definition-sql numeric)))
      (rove:ok (string= "timestamp(2)" (catalog-expression-type-sql :timestamp 2)))
      (rove:ok (string= "\"t\" timestamp(2) without time zone" (catalog-column-definition-sql timestamp)))))

(rove:deftest catalog-replay-keeps-interval-range-and-precision
    (let ((hour-minute #x0c000002)
          (day-second #x1c080002))
      (rove:ok (= 3072 (sql-interval-range-mask :hour :minute)))
      (rove:ok (= 7176 (sql-interval-range-mask :day :second)))
      (rove:ok (null (sql-interval-range-mask :hour :hour)))
      (rove:ok (equal '(3072 2) (multiple-value-list (sql-interval-typmod-components hour-minute))))
      (rove:ok (= day-second (sql-interval-typmod 7176 2)))
      (rove:ok (string= "\"interval\"(3072,2)" (catalog-expression-type-sql :interval hour-minute)))
      (rove:ok (string= "interval day to second(2)" (catalog-expression-type-sql :interval day-second)))))

(rove:deftest test-toast-relation-eligibility
    (flet ((column (type &optional (typmod -1))
             (make-pg-column :name "x" :type type :typmod typmod :attnum 1)))
      (rove:ok (not (toast-table-needed-p (vector (column :int4))))
               "fixed-width-only tables need no TOAST table")
      (rove:ok (not (toast-table-needed-p (vector (column :varchar 24))))
               "bounded small varchar fits without TOAST")
      (rove:ok (toast-table-needed-p (vector (column :varchar -1)))
               "unlimited varchar needs TOAST")
      (rove:ok (toast-table-needed-p (vector (column :numeric -1)))
               "unbounded numeric needs TOAST")
      (rove:ok (not (toast-table-needed-p (vector (column :numeric (+ 4 (ash 10 16))))))
               "bounded small numeric fits without TOAST")
      (rove:ok (toast-table-needed-p (make-array 5 :initial-element (column :varchar 130)))
               "combined maximum tuple width can require TOAST")))

(rove:deftest test-toast-relation-inventory
    (let* ((*catalog* (make-catalog))
           (db (make-database :name "db"))
           (table (make-pg-class :name "parent" :relfilenode 51
                                 :toast (make-pg-toast :oid 100 :relfilenode 101
                                                       :index-oid 102 :index-relfilenode 103))))
      (setf (gethash "db" (catalog-databases *catalog*)) db
            (gethash "parent" (database-tables db)) table)
      (let ((nodes (catalog-physical-relfilenode-set *catalog*)))
        (rove:ok (and (gethash 51 nodes) (gethash 101 nodes) (gethash 103 nodes))
                 "inventory retains parent, TOAST heap, and TOAST index"))))

(rove:deftest test-toast-catalog-type-metadata
    (let ((rows (sql-type-rows)))
      (dolist (case '((25 "text" -1 #\i #\x)
                      (17 "bytea" -1 #\i #\x)
                      (114 "json" -1 #\i #\x)
                      (3802 "jsonb" -1 #\i #\x)
                      (1700 "numeric" -1 #\i #\m)
                      (23 "int4" 4 #\i #\p)
                      (1016 "_int8" -1 #\d #\x)))
        (let ((row (find (first case) rows :key (lambda (row) (aref row 0)))))
          (rove:ok row)
          (when row
            (rove:ok (equal (coerce (subseq row 0 6) 'list)
                            (list (first case) (second case) 11 (third case)
                                  (char-code (fourth case)) (char-code (fifth case)))))))))
  (rove:ok (= (sql-result-column-attnum 1259 7) 14))
  (rove:ok (= (sql-result-column-attnum 1249 9) 11))
  (rove:ok (= (sql-result-column-attnum 1247 6) 24)))

(rove:deftest test-toast-ownership-horizon-and-drop
    (let* ((*catalog* (make-catalog))
           (*wal-ready* t)
           (*wal-pending-deletes* nil)
           (db (make-database :name "db"))
           (toast (make-pg-toast :oid 100 :relfilenode 101 :index-oid 102
                                 :index-relfilenode 103 :relfrozenxid 10))
           (table (make-pg-class :name "parent" :relfilenode 51 :relfrozenxid 20 :toast toast)))
      (setf (gethash "db" (catalog-databases *catalog*)) db
            (gethash "parent" (database-tables db)) table)
      (rove:ok (= 10 (catalog-compute-oldest-relfrozenxid))
               "TOAST heap constrains the cluster freeze horizon")
      (drop-table* db "parent")
      (rove:ok (and (member 51 *wal-pending-deletes*)
                    (member 101 *wal-pending-deletes*)
                    (member 103 *wal-pending-deletes*))
               "parent drop defers deletion of both owned TOAST relations")))

(cl-spec:defproperty catalog-comparison-keeps-complete-reader-forms
    ((salt (range integer 0 255)) (width (range integer 0 4)))
  (:about physical-history-catalog-images-equal-p)
  (:trials (:normal 100))
  (let* ((matrix (make-array (list 2 width) :element-type '(unsigned-byte 8)))
         (image (list :name "Case" :number salt :matrix matrix
                      :vector #(1 "Case") :float 1.25d0 :character #\Q)))
    (dotimes (i (array-total-size matrix))
      (setf (row-major-aref matrix i) (mod (+ salt i) 256)))
    (let* ((text (with-standard-io-syntax (prin1-to-string image)))
           (bytes (string->bytes text))
           (spaced (string->bytes (format nil "; leading~%~a~%#| trailing |#  " text))))
      (and (physical-history-catalog-images-equal-p bytes spaced)
           (physical-history-catalog-images-equal-p spaced bytes)))))

(rove:deftest catalog-comparison-generated-reader-contract
    (unit-check-property 'catalog-comparison-keeps-complete-reader-forms :seed 7619 :profile :normal :expected-trials 100))

(rove:deftest catalog-comparison-rejects-changed-complete-forms
    (dolist (pair (list (list '(:name "Case") '(:name "case"))
                        (list '(:number 1) '(:number 1.0))
                        (list '(:number 1) '(:number 2))
                        (list '(:name "Case") '(:name "Case" :unknown nil))
                        (list '(:name "Case") '(:name "Case" :name "Case"))
                        (list '(:a 1 :b 2) '(:b 2 :a 1))
                        (list #2A((1 2) (3 4)) #2A((1 2 3 4)))
                        (list #2A((1 2) (3 4)) #2A((1 2) (3 5)))
                        (list (make-array 2 :element-type '(unsigned-byte 8)
                                            :initial-contents '(1 2)) #(1 2))
                        (list #\a #\A)))
      (let ((left (string->bytes (with-standard-io-syntax (prin1-to-string (first pair)))))
            (right (string->bytes (with-standard-io-syntax (prin1-to-string (second pair))))))
        (rove:ok (not (physical-history-catalog-images-equal-p left right)))))
  (let ((unsupported (make-hash-table)))
    (rove:ok (not (physical-history-catalog-form-equal-p unsupported unsupported)))))

(rove:deftest catalog-comparison-rejects-trailing-forms-and-reader-labels
    (dolist (text '("(:name \"Case\") (:extra t)"
                    "#1=(:name \"Case\")" "#1#"))
      (rove:ok
       (handler-case
           (progn (physical-history-catalog-images-equal-p
                   (string->bytes text) (string->bytes "(:name \"Case\")"))
                  nil)
         (error () t)))))

(rove:deftest test-toast-catalog-physical-history
    (let* ((toast (make-pg-toast :oid 100 :relfilenode 101 :index-oid 102
                                 :index-relfilenode 103 :relfrozenxid 20))
           (class (make-pg-class :oid 50 :name "parent" :relfilenode 51
                                 :relfrozenxid 25 :columns #() :toast toast))
           (image (list :cluster-identity "toast-test" :next-oid 104
                        :databases (list (list :name "db"
                                               :tables (list (class-to-sexp class))
                                               :indexes nil))))
           (bytes (string->bytes (catalog-readable-data-string image)))
           (live (physical-history-catalog-relfilenodes bytes "toast-test")))
      (rove:ok (and (gethash 51 live) (gethash 101 live) (gethash 103 live))
               "physical history retains both TOAST storage files")))

(rove:deftest test-toast-catalog-history-rejects-ambiguous-ownership
    (labels ((read-live (toast)
               (let* ((table (list :name "parent" :relfilenode 51 :toast toast))
                      (image (list :cluster-identity "toast-test" :next-oid 104
                                   :databases (list (list :name "db" :tables (list table)
                                                          :indexes nil)))))
                 (physical-history-catalog-relfilenodes
                  (string->bytes (catalog-readable-data-string image)) "toast-test"))))
      (dolist (toast (list '(:relfilenode 101 :index-relfilenode 0)
                           '(:relfilenode 101 :index-relfilenode 103 :relfilenode 102)
                           '(:relfilenode 101)))
        (rove:ok (handler-case (progn (read-live toast) nil) (error () t))
                 "malformed or ambiguous TOAST ownership is rejected"))))

(rove:deftest catalog-read-requires-a-stored-cluster-identity
    (let ((image (catalog-to-sexp (make-catalog))))
      (dolist (identity '(nil "" 42))
        (setf (getf image :cluster-identity) identity)
        (rove:ok (handler-case (progn (catalog-from-sexp image) nil)
                   (error (condition)
                     (search "invalid or missing cluster identity" (princ-to-string condition))))))
      (remf image :cluster-identity)
      (rove:ok (handler-case (progn (catalog-from-sexp image) nil)
                 (error (condition)
                   (search "invalid or missing cluster identity" (princ-to-string condition)))))))

(rove:deftest table-not-null-declarations-merge-into-column-definitions
    (let* ((ast (first (parse-statements
                        "CREATE TABLE policy (CONSTRAINT explicit_nn NOT NULL a, a integer, b integer NOT NULL, NOT NULL b)")))
           (definitions (getf ast :columns)))
      (rove:ok (every (lambda (definition) (getf definition :notnull)) definitions))
      (rove:ok (equal (mapcar (lambda (definition) (getf definition :notnull-name)) definitions)
                      '("explicit_nn" nil)))
      (rove:ok (null (getf ast :constraints)))))

(rove:deftest generated-not-null-names-clip-before-collision-suffix
    (let* ((table (make-string 40 :initial-element #\t))
           (column (make-string 20 :initial-element #\é))
           (first (catalog-not-null-constraint-name table column 0))
           (second (catalog-not-null-constraint-name table column 1)))
      (rove:ok (= 63 (length (string->bytes first))))
      (rove:ok (<= (length (string->bytes second)) 63))
      (rove:ok (string= first "_not_null" :start1 (- (length first) 9)))
      (rove:ok (string= second "_not_null1" :start1 (- (length second) 10)))))

(rove:deftest column-catalog-preserves-not-null-identity
    (let* ((identity '(:oid 16400 :name "explicit_not_null"))
           (column (make-pg-column :name "payload" :type :text :typmod -1 :attnum 1
                                   :notnull t :not-null-constraint identity))
           (encoded (column-to-sexp column))
           (decoded (column-from-sexp encoded)))
      (rove:ok (pg-column-notnull decoded))
      (rove:ok (equal identity (pg-column-not-null-constraint decoded)))
      (remf encoded :not-null-constraint)
      (let ((legacy (column-from-sexp encoded)))
        (rove:ok (pg-column-notnull legacy))
        (rove:ok (null (pg-column-not-null-constraint legacy))))))

(rove:deftest test-index-catalog-roundtrip
    (let* ((catalog (make-catalog))
           (identity (catalog-cluster-identity catalog))
           (copy (catalog-from-sexp (catalog-to-sexp catalog))))
      (rove:ok (and (stringp identity)
                    (string= identity (catalog-cluster-identity copy)))
               "catalog incarnation survives durable catalog serialization"))
  (let* ((idx (make-pg-index :oid 42 :name "nnd" :relfilenode 42
                             :table-oid 41 :columns '(1) :unique-p t
                             :constraint-p t
                             :nulls-not-distinct-p t :valid-p t))
         (sexp (index-to-sexp idx))
         (copy (index-from-sexp sexp)))
    (rove:ok (equal sexp
                    '(:oid 42 :name "nnd" :relfilenode 42 :table-oid 41
                      :columns (1) :unique t :constraint t :nulls-not-distinct t))
             "index catalog encoding omits default flags")
    (rove:ok (pg-index-nulls-not-distinct-p copy)
             "NULLS NOT DISTINCT survives catalog serialization")
    (rove:ok (pg-index-constraint-p copy)
             "constraint ownership survives catalog serialization")
    (rove:ok (pg-index-valid-p copy)
             "index validity survives catalog serialization"))
  (let* ((class (make-pg-class
                 :oid 50 :name "codec" :relfilenode 51
                 :columns (vector (make-pg-column :name "value" :type :int4
                                                  :typmod -1 :attnum 1
                                                  :notnull t))
                 :indexes '(52)))
         (sexp (class-to-sexp class))
         (copy (class-from-sexp sexp)))
    (rove:ok (equal sexp
                    `(:oid 50 :name "codec" :relfilenode 51
                      :relfrozenxid ,+first-normal-xid+
                      :columns ((:name "value" :type :int4 :attnum 1 :notnull t))
                      :indexes (52)))
             "class and column codecs omit default fields")
    (rove:ok (vectorp (pg-class-columns copy))
             "class codec restores columns as a vector")
    (rove:ok (string= (pg-column-name (aref (pg-class-columns copy) 0)) "value")
             "class codec round-trips column mappings"))
  (let* ((*catalog* (make-catalog))
         (table (make-pg-class :oid 41 :columns (vector (make-pg-column :name "id"))))
         (index (make-index-object (allocate-oid) "pkey" table '(1) :primary t :unique t))
         (copy (index-from-sexp (index-to-sexp index))))
    (rove:ok (pg-index-constraint-p copy))
    (rove:ok (= (pg-index-constraint-oid index) (pg-index-constraint-oid copy)))
    (rove:ok (/= (pg-index-oid copy) (pg-index-constraint-oid copy)))))

(rove:deftest test-table-statistics-catalog-roundtrip
    (let* ((statistics
             (make-pg-table-statistics
              :row-count 6 :sample-count 3
              :columns
              (vector (make-pg-column-statistics
                       :null-fraction 0.25d0 :distinct-count 3
                       :most-common-values '((1 . 0.5d0))
                       :correlation -0.75d0
                       :histogram-bounds '(-9223372036854775808 5 9223372036854775807)))))
           (table (make-pg-class :oid 55 :name "stats" :relfilenode 56
                                 :columns #() :statistics statistics))
           (copy (class-from-sexp (class-to-sexp table)))
           (restored (pg-class-statistics copy)))
      (rove:ok (= (pg-table-statistics-row-count restored) 6)
               "ANALYZE row count persists through the class catalog codec")
      (rove:ok (= (pg-table-statistics-sample-count restored) 3)
               "ANALYZE sample count persists without storing raw sample rows")
      (rove:ok (= (pg-column-statistics-distinct-count
                   (aref (pg-table-statistics-columns restored) 0))
                  3)
               "column distinct count persists through the class catalog codec")
      (rove:ok (equal (pg-column-statistics-histogram-bounds
                       (aref (pg-table-statistics-columns restored) 0))
                      '(-9223372036854775808 5 9223372036854775807)))
      (rove:ok (= -0.75d0 (pg-column-statistics-correlation
                           (aref (pg-table-statistics-columns restored) 0))))
      (rove:ok (null (pg-column-statistics-correlation
                      (column-statistics-from-sexp '(:null-fraction 0.0d0 :distinct-count 1)))))
      (rove:ok (null (pg-column-statistics-histogram-bounds
                      (column-statistics-from-sexp '(:null-fraction 0.0d0 :distinct-count 1
                                                     :most-common-values ((1 . 1.0d0)))))))))

(rove:deftest boolean-false-uses-its-most-common-value-frequency
    (let* ((column (make-pg-column-statistics :null-fraction 0d0 :distinct-count 2
                                              :most-common-values '((nil . 0.95d0) (t . 0.05d0))))
           (table (make-pg-class :statistics (make-pg-table-statistics :columns (vector column)))))
      (rove:ok (= (planner-equality-selectivity table 1 nil) 0.95d0))
      (rove:ok (= (planner-equality-selectivity table 1 t) 0.05d0))))

(rove:deftest range-index-cost-uses-nonnull-distribution
    (let* ((column (make-pg-column :name "k" :type :int8 :attnum 1))
           (distribution (make-pg-column-statistics :null-fraction 0.1d0
                                                    :most-common-values '((0 . 0.8d0))
                                                    :histogram-bounds '(1000 2000)))
           (stats (make-pg-table-statistics :row-count 1000 :columns (vector distribution)))
           (table (make-pg-class :columns (vector column) :statistics stats))
           (index (make-pg-index :columns '(1) :valid-p t))
           (qual '(:binop ">" (:col 1 :type :int8) (:const 1000 :type :int4)))
           (path (index-path-for-range table index (index-range-comparisons (list qual) 0))))
      (rove:ok (eq (select-scan-path-kind path) :index-scan))
      (rove:ok (= (round (select-scan-path-row-estimate table path)) 100))
      (rove:ok (= 900 (round (* 1000 (planner-scalar-range-selectivity
                                      table 1 "<" :numeric-positive-infinity :numeric)))))
      (rove:ok (zerop (planner-scalar-range-selectivity
                       table 1 ">" :numeric-positive-infinity :numeric)))
      (setf (pg-column-statistics-histogram-bounds distribution) nil)
      (rove:ok (= (round (* 1000 (planner-scalar-range-selectivity table 1 ">" 1000 :int4))) 50))))

(rove:deftest ordered-range-keeps-the-unordered-alternative-independent
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*catalog* (make-catalog))
              (db (make-database :oid 5 :name "ranges"))
              (key '(:col 1 :type :int8))
              (where (list :binop ">" key '(:const 10 :type :int8)))
              (column (make-pg-column :attnum 1 :type :int8 :name "k"))
              (table (make-pg-class :oid 11 :name "keys" :relfilenode 7310 :indexes '(12)
                                    :columns (vector column)
                                    :statistics (make-pg-table-statistics :row-count 2000)))
              (index (make-pg-index :oid 12 :name "probe" :relfilenode 7311
                                    :table-oid 11 :columns '(1) :valid-p t))
              (fallback (index-path-for-range table index (index-range-comparisons (list where) 0)))
              (range (select-scan-path-range fallback)))
         (setf (backend-database *backend*) "ranges"
               (gethash "ranges" (catalog-databases *catalog*)) db
               (gethash "probe" (database-indexes db)) index)
         (dolist (descending '(t nil))
           (let* ((order (list (cons key descending)))
                  (path (choose-index-path-for-order table fallback order :conjuncts (list where) :limit 1))
                  (candidate (select-scan-path-range path))
                  (prepared (list :where where :order order :limit 1))
                  (selected (choose-select-scan-path table prepared))
                  (joined (choose-select-scan-path table prepared :column-offset 0)))
             (rove:ok (equalp selected path))
             ;; Even the first join input has an explicit offset. It cannot
             ;; use a query-wide LIMIT to choose its access path.
             (rove:ok (not (and (select-scan-path-range joined)
                                (select-index-range-ordered-p (select-scan-path-range joined)))))
             (let* ((transaction (make-catalog-transaction db))
                    (*backend* (make-backend :database "ranges" :catalog-transaction transaction)))
               (catalog-transaction-stage transaction :index "probe" nil)
               (rove:ok (eq :seq-scan (select-scan-path-kind (choose-select-scan-path table prepared)))))
             (rove:ok (select-index-range-ordered-p candidate))
             (rove:ok (eql descending (select-index-range-backward-p candidate)))
             (rove:ok (and (select-index-range-lower range)
                           (eq (select-index-range-lower candidate) (select-index-range-lower range))))
             (rove:ok (not (select-index-range-ordered-p range)))
             (rove:ok (not (select-index-range-backward-p range)))))))))

(rove:deftest mixed-datetime-runtime-index-range
    (let* ((column (make-pg-column :name "d" :type :date :attnum 1))
           (table (make-pg-class :columns (vector column)))
           (index (make-pg-index :columns '(1) :valid-p t))
           (qual '(:binop ">=" (:col 1 :type :date) (:parameter 1 :type :timestamp)))
           (path (index-path-for-range table index (index-range-comparisons (list qual) 0)))
           (range (and path (select-scan-path-range path))))
      (rove:ok (and range (select-index-range-runtime-terms range)))
      (when range
        (flet ((resolve-bound (value)
                 (let ((*query-parameter-values* (vector value)))
                   (resolve-select-index-range table path range #()))))
          (let ((midnight (select-index-range-lower (resolve-bound 0)))
                (before-midnight (select-index-range-lower (resolve-bound -1)))
                (after-midnight (select-index-range-lower (resolve-bound 1))))
            (rove:ok (equalp (btree-scan-bound-prefix midnight) (encode-index-key '(0) '(:date))))
            (rove:ok (btree-scan-bound-inclusive-p midnight))
            (rove:ok (equalp (btree-scan-bound-prefix before-midnight) (encode-index-key '(-1) '(:date))))
            (rove:ok (not (btree-scan-bound-inclusive-p before-midnight)))
            (rove:ok (equalp (btree-scan-bound-prefix after-midnight) (encode-index-key '(0) '(:date))))
            (rove:ok (not (btree-scan-bound-inclusive-p after-midnight))))
          (rove:ok (null (resolve-bound +null+)))))))

(rove:deftest mixed-datetime-runtime-index-equality
    (let* ((column (make-pg-column :name "d" :type :date :attnum 1))
           (table (make-pg-class :columns (vector column)))
           (index (make-pg-index :columns '(1) :valid-p t))
           (qual '(:binop "=" (:col 1 :type :date) (:parameter 1 :type :timestamp)))
           (path (index-path-for-range table index (index-range-comparisons (list qual) 0)))
           (range (and path (select-scan-path-range path))))
      (rove:ok (and range (= 1 (select-index-range-equality-count range))))
      (when range
        (let* ((*query-parameter-values* #(0))
               (resolved (resolve-select-index-range table path range #())))
          (rove:ok (equalp (btree-scan-bound-prefix (select-index-range-lower resolved))
                           (encode-index-key '(0) '(:date)))))
        (let ((*query-parameter-values* #(1)))
          (rove:ok (null (resolve-select-index-range table path range #())))))))

(cl-spec:defproperty uuid-scalar-preserves-index-order
    ((position (range integer 0 15)) (fill (range integer 0 255))
                                     (a (range integer 0 255)) (b (range integer 0 255)))
  (:about planner-range-scalar sql-uuid-compare encode-index-key)
  (:trials (:normal 96))
  (flet ((key (byte)
           (let ((bytes (make-array 16 :element-type '(unsigned-byte 8) :initial-element fill)))
             (setf (aref bytes position) byte)
             (sql-uuid-from-octets bytes))))
    (let ((left (key a)) (right (key b)))
      (= (signum (- a b))
         (signum (- (planner-range-scalar left) (planner-range-scalar right)))
         (signum (sql-uuid-compare left right))
         (signum (key-compare (encode-index-key (list left) '(:uuid))
                              (encode-index-key (list right) '(:uuid))))))))

(rove:deftest uuid-histogram-retains-common-prefix-and-point-mass
    (unit-check-property 'uuid-scalar-preserves-index-order :seed 317)
  (let* ((key (sql-uuid-input "ffffffff-ffff-ffff-ffff-fffffffffffe"))
         (n (- (ash 1 128) 2))
         (stats (make-pg-column-statistics :null-fraction 0d0
                                           :most-common-values (list (cons key 0.5d0))
                                           :histogram-bounds (list (1- n) (1+ n))))
         (table (make-pg-class :columns (vector (make-pg-column :type :uuid :attnum 1))
                               :statistics (make-pg-table-statistics :columns (vector stats)))))
    (rove:ok (= n (planner-range-scalar key)))
    (let ((next (sql-uuid-input "ffffffff-ffff-ffff-ffff-ffffffffffff")))
      (rove:ok (equalp (sort-merge-keys (vector next next key) t) (vector key next next)))
      (rove:ok (equalp (sort-merge-keys (vector next key next) t) (vector key next next))))
    (rove:ok (= 0.25d0 (planner-scalar-range-selectivity table 1 "<" key :uuid)))
    (rove:ok (= 0.75d0 (planner-scalar-range-selectivity table 1 "<=" key :uuid)))))

(rove:deftest float-range-histogram-interpolates-across-extreme-values
    (let* ((limit (rational most-positive-double-float))
           (stats (make-pg-column-statistics :null-fraction 0.0d0
                                             :histogram-bounds (list (- limit) limit)))
           (table (make-pg-class :columns (vector (make-pg-column :type :float8 :attnum 1))
                                 :statistics (make-pg-table-statistics :columns (vector stats)))))
      (rove:ok (= 0.5d0 (planner-scalar-range-selectivity table 1 "<" 0.0d0 :float8)))
      (rove:ok (= 0.5d0 (planner-scalar-range-selectivity table 1 ">" 0.0d0 :float8)))))

(rove:deftest analyze-histogram-excludes-only-accepted-mcv-entries
    (let* ((values #(1 2 4 9))
           (entries (list (cons 0 20) (cons 1 2) (cons 2 1) (cons 3 2))))
      (flet ((value-at (index) (aref values index)))
        (rove:ok (equal '(2 2 4 9 9)
                        (analyze-scalar-histogram entries #'value-at (list (first entries)) 25)))
        (rove:ok (null (analyze-scalar-histogram entries #'value-at
                                                 (list (first entries) (second entries) (fourth entries))
                                                 25))))))

(rove:deftest histogram-equality-correction-is-monotone-at-bucket-edges
    (let* ((stats (make-pg-column-statistics :null-fraction 0.0d0
                                             :distinct-count 3 :histogram-bounds '(0 1 2)))
           (table (make-pg-class :columns (vector (make-pg-column :type :float8 :attnum 1))
                                 :statistics (make-pg-table-statistics :columns (vector stats)))))
      (flet ((estimate (operator value) (planner-scalar-range-selectivity table 1 operator value :float8)))
        (rove:ok (= 0.0d0 (estimate "<" 0.0d0)))
        (rove:ok (< (estimate "<=" 0.0d0) (estimate "<=" 0.0001d0)))
        (rove:ok (< (estimate "<" 0.9999d0) (estimate "<" 1.0d0)))
        (rove:ok (< (estimate "<" 1.0d0) (estimate "<=" 1.0d0)))
        (rove:ok (< (estimate ">" 2.0d0) (estimate ">=" 2.0d0))))))

(rove:deftest join-cardinality-fallback-uses-input-size-and-known-null-mass
    (let* ((column (vector (make-pg-column :type :text :attnum 1)))
           (skew (make-pg-column-statistics :null-fraction 0.25d0 :distinct-count 2
                                            :most-common-values '(("common" . 0.5d0))))
           (left (make-pg-class :columns column))
           (right (make-pg-class :columns column
                                 :statistics (make-pg-table-statistics :columns (vector skew))))
           (relations (list (list :table left) (list :table right)))
           (join '(:left-width 1 :right-width 1 :qual (:binop "=" (:col 1 :type :text) (:col 2 :type :text)))))
      (rove:ok (= 0.005d0 (explain-equality-join-selectivity
                           join '(:seq-scan 0 1) '(:filter nil (:seq-scan 1 2)) relations 1000 40)))
      (rove:ok (null (explain-equality-join-selectivity
                      join '(:seq-scan 0 1) '(:seq-scan 1 2) relations 1000 40 t)))
      (rove:ok (= 0.1875d0 (explain-equality-join-selectivity
                            join '(:index-scan 0 1) '(:seq-scan 1 2) relations 4 1000)))))

(rove:deftest analyzed-native-scalars-retain-canonical-signature
    (let* ((name "pg_get_viewdef")
           (candidates (gethash name *scalar-builtin-descriptors*))
           (oid '(:const 100 :type :oid)))
      (dolist (argument '((:const t :type :bool) (:const 40 :type :int4)))
        (let* ((call (analyze-scalar-builtin name candidates (list oid argument) nil))
               (signature (getf (cdddr call) :builtin-argument-types)))
          (rove:ok (equal signature (list :oid (expr-type argument))))
          (rove:ok (eq (find-scalar-builtin-signature name signature)
                       (resolve-scalar-builtin name candidates (list oid argument)))))))
  (let* ((name "pg_terminate_backend")
         (call (analyze-scalar-builtin name (gethash name *native-default-call-candidates*)
                                       '((:const 100 :type :int4)) nil)))
    (rove:ok (= (length (third call)) 2))
    (rove:ok (equal (getf (cdddr call) :builtin-argument-types) '(:int4 :int8)))))

(rove:deftest stored-procedure-parameter-mode-roundtrip
    (let* ((original (make-pg-routine :oid 12021 :schema "public" :name "p12_demo"
                                      :procedure-p t :language :sql :result-type :record
                                      :argument-types '(:int4 :int8)
                                      :argument-names '("seed" "running")
                                      :parameter-modes '(:in :out :inout :out)
                                      :result-fields '(("out_number" :int4) ("running" :int8) ("label" :text))))
           (routine (routine-from-sexp (routine-to-sexp original)))
           (row (sql-stored-procedure-row routine 10)))
      (rove:ok (equal (pg-routine-signature routine) '("public" "p12_demo" (:int4 :int8))))
      (rove:ok (equal (sql-routine-arguments-sql routine nil t)
                      "IN seed integer, OUT out_number integer, INOUT running bigint, OUT label text"))
      (rove:ok (= 2 (aref row 16)))
      (rove:ok (equalp (sql-array-elements (aref row 20)) #(23 23 20 25)))
      (rove:ok (equalp (sql-array-elements (aref row 21)) (map 'vector #'char-code "iobo")))
      (rove:ok (equalp (sql-array-elements (aref row 22)) #("seed" "out_number" "running" "label"))))
  (let* ((legacy '(:oid 12022 :schema "public" :name "p12_legacy" :argument-types (:int4)
                   :argument-names ("n") :procedure t :language :sql :result-type :void))
         (routine (routine-from-sexp legacy))
         (row (sql-stored-procedure-row routine 10)))
    (rove:ok (equal (sql-routine-arguments-sql routine nil t) "IN n integer"))
    (rove:ok (eq +null+ (aref row 21)))
    (rove:ok (not (member :parameter-modes (routine-to-sexp routine))))))

(rove:deftest procedure-call-binds-output-positions-without-evaluating-them
    (let ((routine (make-pg-routine :oid 12023 :schema "public" :name "p12_demo"
                                    :procedure-p t :language :sql :result-type :record
                                    :argument-types '(:int4 :int8) :argument-names '("seed" "running")
                                    :parameter-modes '(:in :out :inout :out)
                                    :result-fields '(("out_number" :int4) ("running" :int8) ("label" :text)))))
      (dolist (sql '("CALL p12_demo(4, 1/0, 11::bigint, (1/0)::text)"
                     "CALL p12_demo(label => NULL, seed => 4, running => 11::bigint, out_number => NULL)"))
        (let* ((call (analyze-call-statement (first (parse-statements sql)) routine))
               (values (mapcar (lambda (value) (eval-expr value nil)) (third call))))
          (rove:ok (equal (getf (cdddr call) :routine-signature) (pg-routine-signature routine)))
          (rove:ok (equal values '(4 11)))))
      (let* ((*query-parameter-types* (vector nil))
             (*unresolved-query-parameter-occurrences* nil)
             (call (analyze-call-statement
                    (first (parse-statements "CALL p12_demo(4, $1, 11::bigint, NULL)")) routine)))
        (rove:ok (eq :int4 (aref *query-parameter-types* 0)))
        (rove:ok (= 2 (length (third call)))))))

(rove:deftest native-procedure-registry-indexes-preserve-metadata
    (rove:ok (= (length +native-procedure-metadata+)
                (hash-table-count *native-procedures-by-oid*)))
  (rove:ok
   (loop for entry in +native-procedure-metadata+
         for (name types oid) = entry
         always (and (multiple-value-bind (builtin metadata) (sql-native-procedure-by-oid oid)
                       (and (eq entry metadata)
                            (eq builtin (sql-native-catalog-descriptor name types))))
                     (eq entry (native-procedure-entry name types)))))
  (rove:ok
   (loop for name being each hash-key of *native-procedure-entries-by-name* using (hash-value entries)
         always (equal entries (remove-if-not (lambda (entry) (equal (first entry) name))
                                              +native-procedure-metadata+)))))

(rove:deftest access-method-handlers-are-catalog-only
    (loop for (oid name result-oid) in '((3 "heap_tableam_handler" 269)
                                         (330 "bthandler" 325))
          for descriptor = (sql-native-procedure-by-oid oid)
          do (rove:ok descriptor)
             (rove:ok (= (sql-native-signature-type-oid (scalar-builtin-result-type descriptor))
                         result-oid))
             (rove:ok (equal (scalar-builtin-name descriptor) name))
             (rove:ok (null (gethash name *scalar-builtin-descriptors*)))))

(rove:deftest regexp-like-normalizes-external-options-without-reinterpreting-the-body
    (rove:ok (sql-regexp-like "a+b" "a+b" "q"))
  (rove:ok (not (sql-regexp-like "ab" "***=ab" "q")))
  (rove:ok (sql-regexp-like "ab" "***=ab" "x"))
  (rove:ok (sql-regexp-like "A" "***:(?i)a" "b"))
  (rove:ok (not (sql-regexp-like "A" "(?c)a" "i")))
  (rove:ok (sql-regexp-like (format nil "a~%b") "^b" "w"))
  (rove:ok (not (sql-regexp-like (format nil "a~%b") "a.b" "p"))))

(rove:deftest catalog-identifier-quoting-preserves-keyword-and-character-rules
    (dolist (name '("n" "ordinary_2" "_x" "abort"))
      (rove:ok (eq name (catalog-display-identifier name))))
  (dolist (name '("select" "between" "Mixed" "2first" "élan" ""))
    (rove:ok (equal (catalog-display-identifier name) (format nil "~s" name))))
  (rove:ok (equal (catalog-display-identifier "a\"b") "\"a\"\"b\"")))

(rove:deftest exact-regprocedure-catalog-type-identity
    (let* ((types (remove-duplicates
                   (append (mapcar #'first +sql-expression-types+)
                           (mapcar #'first +sql-catalog-pseudotypes+) '(:any))))
           (canonical (remove :any types))
           (oids (mapcar #'sql-native-signature-type-oid canonical)))
      (rove:ok (= (length oids) (length (remove-duplicates oids))))
      (rove:ok (= (sql-native-signature-type-oid :any)
                  (sql-native-signature-type-oid :variadic-any)))))

(rove:deftest native-call-metadata-controls-defaults-and-plpgsql-snapshots
    (let ((strict '(:func "array_to_string" ((:col 1 :type :int4-array) (:const "," :type :text))
                    :type :text :builtin-argument-types (:anyarray :text)))
          (non-strict '(:func "array_to_string"
                        ((:col 1 :type :int4-array) (:const "," :type :text) (:const nil :type :text))
                        :type :text :builtin-argument-types (:anyarray :text :text))))
      (rove:ok (default-strict-function-p strict))
      (rove:ok (not (default-strict-function-p non-strict)))
      (let ((unavailable (copy-list strict)))
        (setf (getf (cdddr unavailable) :builtin-argument-types) '(:text :text))
        (rove:ok (not (default-strict-function-p unavailable)))))
  (let* ((*backend* (make-backend))
         (*plpgsql-routine* nil)
         (immutable '(:func "timezone" ((:const "UTC" :type :text) (:col 1 :type :timestamp))
                      :type :timestamptz :builtin-argument-types (:text :timestamp)))
         (stable '(:func "timezone" ((:const "UTC" :type :text) (:col 1 :type :timetz))
                   :type :timetz :builtin-argument-types (:text :timetz)))
         (legacy (list :func "timezone" (third immutable) :type :timestamptz)))
    (rove:ok (not (plpgsql-expression-needs-snapshot-p immutable)))
    (rove:ok (plpgsql-expression-needs-snapshot-p stable))
    (rove:ok (plpgsql-expression-needs-snapshot-p legacy))))

(rove:deftest native-expression-identity-includes-argument-types
    (let* ((call '(:func "lower" ((:col 1 :type :text)) :type :text :typmod -1))
           (bound (append call '(:builtin-argument-types (:text)))))
      (rove:ok (analyzed-expression-identical-p bound (copy-tree bound)))
      (rove:ok (not (analyzed-expression-identical-p call bound)))
      (rove:ok (not (analyzed-expression-identical-p bound call)))))

(rove:deftest aggregate-toast-demand-proofs
    (let* ((table (make-pg-class :oid 9001 :columns (vector (make-pg-column :name "id" :type :int4)
                                                            (make-pg-column :name "v" :type :text))))
           (relations (list (list :table table)))
           (scan '(:seq-scan 0 9001))
           (project (lambda (child) (list :project (list (list :expr (list :col 1))) child))))
      (rove:ok (equal (aggregate-toast-demand
                       (funcall project (list :hash-aggregate nil 1 scan)) relations)
                      (cons table nil)))
      (rove:ok (equal (aggregate-toast-demand
                       (funcall project (list :hash-aggregate nil 1
                                              (list :filter '(:binop := (:col 1) (:const 7)) scan)))
                       relations)
                      (cons table '(1))))
      (rove:ok (equal (aggregate-toast-demand
                       (funcall project (list :sorted-aggregate nil (list '(:kind :count-expr :input (:col 2))) scan)) relations)
                      (cons table '(2))))
      (rove:ok (equal (aggregate-toast-demand
                       (funcall project (list :hash-aggregate (list '(:col 2)) 1 scan)) relations)
                      (cons table '(2))))
      (rove:ok (null (aggregate-toast-demand
                      (funcall project (list :hash-aggregate nil 1
                                             (list :filter '(:subplan x) scan))) relations)))
      (rove:ok (null (aggregate-toast-demand
                      (funcall project (list :sorted-aggregate nil (list '(:kind :sum :input (:subplan x))) scan))
                      relations)))))

(rove:deftest inline-varchar-octet-count-requires-exact-native-binding
    (let* ((column '(:col 1 :type :varchar))
           (argument (list :cast column :type :text))
           (native (list :func "octet_length" (list argument)
                         :type :int4 :builtin-argument-types '(:text)))
           (legacy (list :func "octet_length" (list argument) :type :int4))
           (characters (list :func "length" (list argument)
                             :type :int4 :builtin-argument-types '(:text)))
           (slices (list nil (cons native 1))))
      (rove:ok (equal '(0) (select-toast-inline-count-slots :octets slices)))
      (rove:ok (null (select-toast-inline-count-slots :octets (list nil (cons legacy 1)))))
      (rove:ok (null (select-toast-inline-count-slots :octets (append slices (list (cons characters 1))))))
      (rove:ok (= 253 (eval-expr native (vector (heap-inline-octet-count-for-size 253)))))
      (rove:ok (= 4 (eval-expr native #("éø"))))
      (rove:ok (= 2 (eval-expr characters #("éø"))))))

(rove:deftest inline-character-count-requires-exclusive-native-use
    (let* ((column '(:col 1 :type :varchar))
           (argument (list :cast column :type :text))
           (row (vector (make-heap-inline-character-count 23))))
      (dolist (name '("length" "char_length" "character_length"))
        (let* ((call (list :func name (list argument) :type :int4 :builtin-argument-types '(:text)))
               (slices (list nil (cons call 1))))
          (rove:ok (equal '(0) (select-toast-inline-count-slots :characters slices)))
          (rove:ok (= 23 (eval-expr call row)))
          (dolist (other (list (list :func "octet_length" (list column) :type :int4)
                               (list :func "substr" (list column '(:const 2 :type :int4)) :type :text)
                               (list :func name (list argument) :type :int4)))
            (rove:ok (null (select-toast-inline-count-slots
                            :characters (append slices (list (cons other 1)))))))))))

(rove:deftest aggregate-toast-length-source-demand
    (let* ((table (make-pg-class :oid 9001 :columns
                                 (vector (make-pg-column :name "v" :type :bytea))))
           (relations (list (list :table table)))
           (column '(:col 1 :type :bytea))
           (length-call (list :func "length" (list column) :type :int4))
           (sum (list :kind :sum :input length-call))
           (plan (list :project nil (list :sorted-aggregate nil (list sum)
                                          '(:seq-scan 0 9001)))))
      (multiple-value-bind (demand slices) (select-plan-toast-access plan relations)
        (rove:ok (equal demand (list table)))
        (rove:ok (eq table (car slices)))
        (rove:ok (eq length-call (caar (cdr slices))))
        (rove:ok (eql 1 (cdar (cdr slices))))
        (rove:ok (equal (select-toast-inline-count-slots :octets slices) '(0)))
        (let ((substring (list :func "substr" (list column '(:const 1 :type :int4))
                               :type :bytea)))
          (rove:ok (null (select-toast-inline-count-slots :octets
                                                          (append slices (list (cons substring 1))))))))
      (setf (third (third plan)) (list sum (list :kind :count-expr :input column)))
      (multiple-value-bind (demand slices) (select-plan-toast-access plan relations)
        (rove:ok (equal demand (list table 1)))
        (rove:ok (null slices)))
      (setf (third (third plan))
            (list (list :kind :array-agg :input length-call
                        :aggregate-sort (list :order-inputs (list column)))))
      (multiple-value-bind (demand slices) (select-plan-toast-access plan relations)
        (rove:ok (equal demand (list table 1)))
        (rove:ok (null slices)))
      (setf (third (third plan)) (list sum)
            (getf (cdddr length-call) :routine-signature) :user-defined)
      (multiple-value-bind (demand slices) (select-plan-toast-access plan relations)
        (rove:ok (equal demand (list table 1)))
        (rove:ok (null slices)))))

(rove:deftest analyze-key-correlation-follows-physical-order
    (let ((sample (vector 20 +null+ 10 20 30)))
      (rove:ok (= 1.0d0 (analyze-key-correlation sample #(2 0 1 3 4) :int4)))
      (rove:ok (= -1.0d0 (analyze-key-correlation #(1 2 3) #(2 1 0) :int8)))
      (rove:ok (= 0.0d0 (analyze-key-correlation #(2 4 1 3) #(0 1 2 3) :int2)))
      (rove:ok (null (analyze-key-correlation (vector +null+ 1) #(0 1) :int4))))
  (let ((low (sql-uuid-from-octets (make-array 16 :initial-element 0)))
        (high (sql-uuid-from-octets (make-array 16 :initial-element 255))))
    (rove:ok (= 1d0 (analyze-key-correlation (vector high low +null+ low) #(3 2 1 0) :uuid)))))

(rove:deftest ordered-index-heap-cost-uses-correlation-magnitude
    (let* ((column (make-pg-column-statistics))
           (table (make-pg-class :statistics
                                 (make-pg-table-statistics :columns (vector column))))
           (index (make-pg-index :columns '(1))))
      (flet ((cost (correlation)
               (setf (pg-column-statistics-correlation column) correlation)
               (planner-ordered-index-heap-cost table index 100 2000 0.5d0)))
        (rove:ok (= (cost nil) (cost 0.0d0) 400.0d0))
        (rove:ok (= (cost 1.0d0) (cost -1.0d0) 53.0d0))
        (rove:ok (< (cost 1.0d0) (cost 0.5d0) (cost 0.0d0))))))

(cl-spec:defproperty analyze-reused-row-preserves-values
    ((size (range integer 1 200)) (key (range integer -30000 30000)))
  (:about analyze-physical-column-value)
  (:trials (:normal 40))
  (let* ((columns (vector (make-pg-column :name "prefix" :type :text)
                          (make-pg-column :name "k" :type :int4)
                          (make-pg-column :name "v" :type :text)
                          (make-pg-column :name "added" :type :int8 :missing-value 42)))
         (table (make-pg-class :columns columns))
         (scratch (make-array 4))
         (text (make-string size :initial-element #\x))
         (older (form-heap-tuple (vector text key text) (subseq columns 0 3) 1 0 0 0 1))
         (other (form-heap-tuple (vector +null+ +null+ (make-string size :initial-element #\y) 99)
                                 columns 1 0 0 0 1))
         (saved (analyze-physical-column-value table older 2 nil scratch)))
    (and (= 99 (analyze-physical-column-value table other 3 nil scratch))
         (= 42 (analyze-physical-column-value table older 3 nil scratch))
         (= key (analyze-physical-column-value table older 1 nil scratch))
         (eq +null+ (analyze-physical-column-value table other 1 nil scratch))
         (char= #\y (char (analyze-physical-column-value table other 2 nil scratch) 0))
         (equal saved text))))

(rove:deftest sampled-column-reuse
    (unit-check-property 'analyze-reused-row-preserves-values))

(rove:deftest test-analyze-physical-column-width-and-distinct
    (let* ((column (make-pg-column :name "v" :type :text))
           (columns (vector column))
           (table (make-pg-class :columns columns))
           (narrow (make-string 1020 :initial-element #\a))
           (wide (make-string 1021 :initial-element #\b))
           (sample (map 'vector (lambda (value)
                                  (form-heap-tuple (vector value) columns 1 0 0 0 1))
                        (vector narrow narrow wide +null+)))
           (stats (analyze-physical-column-statistics table sample 0 4 nil (list +analyze-sample-memory-bytes+))))
      (rove:ok (= (pg-column-statistics-null-fraction stats) 0.25d0))
      (rove:ok (= (pg-column-statistics-distinct-count stats) 2))
      (rove:ok (= (cdar (pg-column-statistics-most-common-values stats)) 0.5d0))
      (rove:ok (string= (caar (pg-column-statistics-most-common-values stats)) narrow))))

(rove:deftest test-analyze-partition-sample-column-mapped-statistics
    (let* ((parent-columns (vector (make-pg-column :name "k" :type :int4)
                                   (make-pg-column :name "v" :type :text)))
           (reordered-columns (vector (make-pg-column :name "v" :type :text)
                                      (make-pg-column :name "k" :type :int4)))
           (parent (make-pg-class :columns parent-columns))
           (plain (make-pg-class :columns parent-columns))
           (reordered (make-pg-class
                       :columns reordered-columns
                       :partition-bound (make-partition-bound :child-slots #(1 0))))
           (sample (vector
                    (cons plain (form-heap-tuple (vector 1 "one") parent-columns 1 0 0 0 1))
                    (cons reordered (form-heap-tuple (vector "two" 2) reordered-columns 1 0 0 0 1))
                    (cons plain (form-heap-tuple (vector 3 "three") parent-columns 1 0 0 0 1))
                    (cons reordered (form-heap-tuple (vector "four" 4) reordered-columns 1 0 0 0 1))))
           (stats (analyze-physical-column-statistics
                   parent sample 0 4 nil (list +analyze-sample-memory-bytes+)
                   :physical-order #(0 1 2 3) :scratch-size 2
                   :value-fn (lambda (item scratch)
                               (analyze-partition-sample-column item 0 nil scratch)))))
      (rove:ok (equal (map 'list
                           (lambda (item)
                             (analyze-partition-sample-column item 0 nil (make-array 2)))
                           sample)
                      '(1 2 3 4)))
      (rove:ok (= (pg-column-statistics-distinct-count stats) 4))
      (rove:ok (equal (pg-column-statistics-histogram-bounds stats) '(1 2 3 4)))
      (rove:ok (= (pg-column-statistics-correlation stats) 1.0d0))))

(rove:deftest test-analyze-partition-json-null-bitmap
    (let* ((columns (vector (make-pg-column :name "doc" :type :json)))
           (child (make-pg-class
                   :columns columns
                   :partition-bound (make-partition-bound :child-slots #(0))))
           (pointer (make-heap-external-varlena
                     :raw-size 1100004 :external-info 1100000
                     :value-id 1 :relation-id 1 :id-width 4))
           (value (form-heap-tuple (vector pointer) columns 1 0 0 0 1))
           (null-value (form-heap-tuple (vector +null+) columns 1 0 0 0 1)))
      (rove:ok (not (analyze-partition-sample-column-null-p (cons child value) 0)))
      (rove:ok (analyze-partition-sample-column-null-p (cons child null-value) 0))))

(rove:deftest test-sql-partition-bound-token-roundtrip
    (dolist (type '(:int8 :timestamp :timestamptz))
      (dolist (limits '((:minvalue . 0) (-1000 . 1000) (0 . :maxvalue)))
        (let* ((value (make-sql-partition-bound
                       :type type :lower (car limits) :upper (cdr limits)))
               (encoded (sql-partition-bound-encode value))
               (decoded (sql-partition-bound-decode encoded)))
          (rove:ok (stringp encoded))
          (rove:ok (eq (sql-partition-bound-type decoded) type))
          (rove:ok (eql (sql-partition-bound-lower decoded) (car limits)))
          (rove:ok (eql (sql-partition-bound-upper decoded) (cdr limits)))
          (rove:ok (equal (sql-partition-bound-output decoded)
                          (sql-partition-bound-output value)))
          (rove:ok (null (sql-partition-bound-decode
                          (concatenate 'string encoded "|extra"))))))))

(rove:deftest test-analyze-wide-external-keeps-other-column
    (let* ((columns (vector (make-pg-column :name "id" :type :int4)
                            (make-pg-column :name "v" :type :text)))
           (table (make-pg-class :columns columns))
           (pointer (make-heap-external-varlena :raw-size 1100004 :external-info 1100000
                                                :value-id 1 :relation-id 1 :id-width 4))
           (bytes (form-heap-tuple (vector 7 pointer) columns 1 0 0 0 1))
           (sample (vector bytes bytes bytes))
           (id-stats (analyze-physical-column-statistics table sample 0 3 nil (list +analyze-sample-memory-bytes+)))
           (wide-stats (analyze-physical-column-statistics table sample 1 300000 nil (list +analyze-sample-memory-bytes+))))
      (rove:ok (= (pg-column-statistics-distinct-count id-stats) 1))
      (rove:ok (= (cdar (pg-column-statistics-most-common-values id-stats)) 1.0d0))
      (rove:ok (= (pg-column-statistics-distinct-count wide-stats) 300000))
      (rove:ok (null (pg-column-statistics-most-common-values wide-stats)))))

(rove:deftest test-analyze-physical-large-array-late-majority
    (let* ((columns (vector (make-pg-column :name "v" :type :bytea-array)))
           (table (make-pg-class :columns columns))
           (sample (make-array 300)))
      (dotimes (i 300)
        (let* ((elements (make-array 7800 :initial-element +null+))
               (tag (if (< i 67) i 67)))
          (setf (aref elements 0) (make-array 1 :element-type '(unsigned-byte 8) :initial-element tag))
          (let ((array (make-sql-array :element-type-id :bytea :elements elements
                                       :dimensions '(7800) :lower-bounds '(1))))
            (setf (aref sample i) (form-heap-tuple (vector array) columns 1 0 0 0 1)))))
      (let ((stats (analyze-physical-column-statistics table sample 0 300 nil
                                                       (list +analyze-sample-memory-bytes+)
                                                       :value-hash (constantly 1))))
        (rove:ok (= (pg-column-statistics-distinct-count stats) 68))
        (rove:ok (= (cdar (pg-column-statistics-most-common-values stats)) (/ 233.0d0 300))))))

(rove:deftest test-analyze-byte-vector-statistics-and-planner
    (let* ((first (make-array 3 :element-type '(unsigned-byte 8)
                                :initial-contents '(0 255 1)))
           (first-copy (copy-seq first))
           (other (make-array 4 :element-type '(unsigned-byte 8)
                                :initial-contents '(0 255 1 2)))
           (other-copy (copy-seq other))
           (empty (make-array 0 :element-type '(unsigned-byte 8)))
           (empty-copy (copy-seq empty))
           (sample (vector (vector first) (vector first-copy) (vector (copy-seq first))
                           (vector other) (vector other-copy) (vector empty)
                           (vector empty-copy) (vector +null+)))
           (column (analyze-column-statistics sample 0 8))
           (table (make-pg-class
                   :oid 5703 :name "byte_statistics" :relfilenode 5703
                   :columns #()
                   :statistics
                   (make-pg-table-statistics
                    :row-count 8 :sample-count 8 :columns (vector column))))
           (restored (test-analyze-catalog-class-image-roundtrip table))
           (restored-column
             (aref (pg-table-statistics-columns
                    (pg-class-statistics restored))
                   0))
           (mcv (pg-column-statistics-most-common-values restored-column)))
      (rove:ok (= (pg-column-statistics-distinct-count column) 3)
               "ANALYZE counts separately allocated equal byte vectors once")
      (rove:ok (= (pg-column-statistics-null-fraction column) (/ 1.0d0 8))
               "ANALYZE keeps NULL separate from byte-vector values")
      (rove:ok (= (cdr (assoc first-copy mcv
                              :test #'analyze-statistics-value-equal-p))
                  (/ 3.0d0 8))
               "ANALYZE records the byte-vector MCV frequency over all sample rows")
      (rove:ok (= (cdr (assoc other-copy mcv
                              :test #'analyze-statistics-value-equal-p))
                  (/ 2.0d0 8))
               "ANALYZE distinguishes byte vectors with different lengths")
      (rove:ok (= (cdr (assoc empty-copy mcv
                              :test #'analyze-statistics-value-equal-p))
                  (/ 2.0d0 8))
               "ANALYZE matches separately allocated empty byte vectors")
      (rove:ok (typep (car (first mcv)) '(vector (unsigned-byte 8)))
               "catalog image restores byte-vector element type")
      (rove:ok (= (planner-equality-selectivity
                   restored 1 (copy-seq first))
                  (/ 3.0d0 8))
               "planner matches a fresh byte vector against the persisted MCV")
      (rove:ok (= (planner-equality-selectivity
                   restored 1 (copy-seq other))
                  (/ 2.0d0 8))
               "planner preserves byte-vector MCV frequency after catalog reload")))

(rove:deftest test-analyze-byte-vector-hash-collisions-and-text-equality
    (let* ((first (make-array 2 :element-type '(unsigned-byte 8)
                                :initial-contents '(1 2)))
           (sample (vector (vector first) (vector (copy-seq first))
                           (vector (make-array 2 :element-type '(unsigned-byte 8)
                                                 :initial-contents '(2 1)))
                           (vector (make-array 0 :element-type '(unsigned-byte 8)))
                           (vector +null+)))
           (collided
             (analyze-column-statistics
              sample 0 5 :value-hash (lambda (value) (declare (ignore value)) 0)))
           (mixed
             (analyze-column-statistics (vector (vector first) (vector (copy-seq first))
                                                #("A") #("a"))
                                        0 4 :value-hash (constantly 0)))
           (text-column
             (analyze-column-statistics (vector #("A") #("a") #("A")) 0 3)))
      (rove:ok (= (pg-column-statistics-distinct-count collided) 3)
               "byte-vector collisions are resolved with content equality")
      (rove:ok (= (cdr (assoc first
                              (pg-column-statistics-most-common-values collided)
                              :test #'analyze-statistics-value-equal-p))
                  (/ 2.0d0 5))
               "colliding byte-vector buckets retain the correct repeated count")
      (rove:ok (= (pg-column-statistics-distinct-count mixed) 3)
               "shared hash buckets distinguish byte vectors and case-sensitive text")
      (rove:ok (= (pg-column-statistics-distinct-count text-column) 2)
               "ANALYZE preserves case-sensitive EQUAL semantics for strings")))

(rove:deftest test-analyze-value-estimate-counts-backing-storage
    (let* ((adjustable-bytes
             (make-array 1024 :element-type '(unsigned-byte 8)
                              :initial-element 0 :adjustable t :fill-pointer 4))
           (byte-backing
             (make-array 4096 :element-type '(unsigned-byte 8)
                              :initial-element 0))
           (displaced-bytes
             (make-array 8 :element-type '(unsigned-byte 8)
                           :displaced-to byte-backing :displaced-index-offset 512))
           (adjustable-string
             (make-array 1024 :element-type 'character :initial-element #\x
                              :adjustable t :fill-pointer 4))
           (string-backing (make-string 1000 :initial-element #\x))
           (displaced-string
             (make-array 10 :element-type 'character
                            :displaced-to string-backing :displaced-index-offset 20)))
      (rove:ok (>= (analyze-value-memory-estimate adjustable-bytes) (+ 64 1024))
               "ANALYZE charges adjustable byte-vector capacity beyond its fill pointer")
      (rove:ok (>= (analyze-value-memory-estimate adjustable-string) (+ 64 4096))
               "ANALYZE charges adjustable string capacity beyond its fill pointer")
      (rove:ok (>= (analyze-value-memory-estimate displaced-bytes) (+ 64 64 4096))
               "ANALYZE charges a displaced byte vector's full backing array")
      (rove:ok (>= (analyze-value-memory-estimate displaced-string) (+ 64 64 4000))
               "ANALYZE charges a displaced string's full backing array")))

(rove:deftest test-analyze-reservoir-shrink-clears-evicted-values
    (let* ((*analyze-random-function*
             (lambda (limit) (declare (ignore limit)) 0))
           (sample (make-array 4 :adjustable t :fill-pointer 4
                                 :initial-contents (vector :a :b :c :d))))
      (analyze-shrink-reservoir sample 2)
      (rove:ok (= (fill-pointer sample) 2)
               "ANALYZE shrink updates the reservoir fill pointer")
      (rove:ok (and (null (aref sample 2)) (null (aref sample 3)))
               "ANALYZE shrink clears references beyond the fill pointer")))

(cl-spec:defproperty analyze-skips-bracket-draw
    ((first (range integer 0 65535)) (second (range integer 0 65535))
                                     (percent (range integer 1 100)))
  (:about analyze-next-selection)
  (:trials (:normal 64))
  (let* ((draws (list (ash first 26) (ash second 26)))
         (*analyze-random-function* (lambda (limit) (declare (ignore limit)) (pop draws)))
         (weight (/ percent 100d0))
         (draw (- 1d0 (* (+ 0.5d0 (second draws)) (scale-float 1d0 -42)))))
    (multiple-value-bind (next threshold) (analyze-next-selection 300 weight)
      (let ((skip (- next 301)))
        (and (null draws) (<= 0 skip) (< 0d0 threshold weight)
             (< (expt (- 1d0 threshold) (1+ skip)) draw)
             (<= draw (expt (- 1d0 threshold) skip)))))))

(rove:deftest test-analyze-physical-reservoir-owns-selected-tuples
    (unit-check-property 'analyze-skips-bracket-draw)
  (let ((*analyze-random-function* (constantly 0)))
    (multiple-value-bind (next weight) (analyze-next-selection 300 1d-18)
      (rove:ok (and (> next 300) (< 0d0 weight 1d-18)))))
  (dolist (draw (list (constantly 0) #'1-))
    (let ((*analyze-random-function* draw))
      (multiple-value-bind (next weight) (analyze-next-selection 300 1d0)
        (rove:ok (and (<= 301 next) (< 0d0 weight 1d0))))))
  (let* ((draws 0)
         (*analyze-random-function* (lambda (limit) (incf draws) (1- limit)))
         (sample (make-array 2 :fill-pointer 0))
         (positions (make-array 2))
         (page (make-array 4 :element-type '(unsigned-byte 8)
                             :initial-contents '(99 1 2 99))))
    (analyze-add-reservoir-tuple page 1 2 1 sample positions)
    (analyze-add-reservoir-tuple page 1 2 2 sample positions)
    (rove:ok (zerop draws))
    (setf (aref page 1) 3)
    (let ((slot (aref sample 1)))
      (analyze-add-reservoir-tuple page 1 2 7 sample positions)
      (rove:ok (eq slot (aref sample 1))))
    (fill page 0)
    (rove:ok (= draws 1))
    (rove:ok (equalp positions #(1 7)))
    (rove:ok (equalp #(1 2) (aref sample 0)))
    (rove:ok (equalp #(3 2) (aref sample 1)))
    (analyze-add-reservoir-tuple page 0 3 8 sample positions)
    (rove:ok (equalp #(0 0 0) (aref sample 1)))))
