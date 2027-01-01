;;;; Information-schema projection and qualified catalog name resolution.

(in-package #:pg)

(cl-spec:defproperty information-column-metadata
    ((n (range integer 1 512)) (scale (range integer -8 12))
                               (precision (range integer 0 6)) (position (range integer 1 128)))
  (:about information-column-row)
  (:trials (:normal 160))
  (flet ((column (type typmod)
           (information-column-row "db" "public" "t" "x" position type typmod nil nil 0 t)))
    (let ((text (column :varchar (sql-varchar-typmod n)))
          (number (column :numeric (sql-numeric-typmod n scale)))
          (stamp (column :timestamptz precision))
          (array (column :int4-array -1)))
      (and (every (lambda (row)
                    (and (= (length row) 44)
                         (= position (svref row 4))
                         (equal (svref row 32) (write-to-string position))))
                  (list text number stamp array))
           (= n (svref text 8)) (= (* 4 n) (svref text 9))
           (= n (svref number 10)) (= 10 (svref number 11))
           ;; The checkout's _pg_numeric_scale exposes the low bits.
           (= (logand scale #x7ff) (svref number 12))
           (= precision (svref stamp 13))
           (string= "ARRAY" (svref array 7))
           (string= "_int4" (svref array 27))))))

(cl-spec:defproperty information-relation-rights
    ((owner (range integer 16384 4294967294)) (grant (range integer 0 7)))
  (:about information-table-access-p)
  (:trials (:normal 128))
  (let* ((grantee (1+ owner))
         (char (char "arwdDxtm" grant))
         (acl (catalog-acl-from-sexp
               (list (list grantee owner (sql-acl-rights-mask (string char)) 0))))
         (table (make-pg-class :oid 17000 :name "example" :columns #()
                               :relfilenode 17000 :owner owner :acl acl)))
    (flet ((sees (roles rights)
             (not (null (information-table-access-p roles table rights)))))
      (and (sees :all +information-column-rights+)
           (sees (list owner) +information-write-rights+)
           (not (sees nil +information-table-rights+))
           (not (sees (list +pg-maintain-role-oid+) +information-table-rights+))
           (eql (sees (list grantee) +information-table-rights+) (/= grant 7))
           (eql (sees (list grantee) +information-write-rights+) (not (member grant '(1 7))))
           (eql (sees (list grantee) +information-column-rights+)
                (not (null (member grant '(0 1 2 5)))))))))

(rove:deftest information-columns-describe-typmods-and-ordinals
    (unit-check-property 'information-column-metadata :seed 3614))

(rove:deftest information-schema-follows-owner-and-data-rights
    (unit-check-property 'information-relation-rights :seed 3615))

(rove:deftest information-predefined-roles-see-different-catalog-objects
    ;; C queries as members of pg_read_all_data, pg_write_all_data and
    ;; pg_maintain respectively. Native logins still have a separate SQL gate.
    (rove:ok (equal '((t t t) (t nil t) (nil nil nil)) (with-test-catalog (db)
                                                         (let ((role (make-pg-role :oid 17001 :name "grant_member")))
                                                           (setf (gethash "s" (database-sequences db))
                                                                 (make-pg-sequence :oid 17003 :name "s" :start-value 1 :increment 1
                                                                                   :min-value 1 :max-value 100)
                                                                 (backend-startup-user *backend*) "grant_member"
                                                                 (gethash "grant_member" (catalog-roles *catalog*)) role)
                                                           (loop for group in (list +pg-read-all-data-role-oid+ +pg-write-all-data-role-oid+
                                                                                    +pg-maintain-role-oid+)
                                                                 do (setf (pg-role-memberships role) (list (list 17002 group 17001 10 nil t t)))
                                                                 collect (list (not (null (find "pg_toast" (information-schemata-rows)
                                                                                                :key (lambda (row) (svref row 1)) :test #'equal)))
                                                                               (not (null (information-tables-rows "pg_catalog" "pg_authid")))
                                                                               (not (null (information-sequences-rows))))))))))

(cl-spec:defproperty catalog-preserves-scan-position
    ((offset (range integer 0 128)) (slot (range integer 1 32)) (n (range integer 1 100000)))
  (:about catalog-scan-key)
  (:trials (:normal 128))
  (let* ((position (+ offset slot))
         (column (list :col position :type :name :attnum slot))
         (name (write-to-string n))
         (value (list :const name :type :name))
         (qual (list :binop "=" column value :type :bool))
         (other (list :binop "<" column value :type :bool))
         (parameter '(:parameter 1 :type :text))
         (bound (list :binop "=" parameter column :type :bool))
         (key (catalog-scan-key (list other bound) position :name)))
    (and (equal name (catalog-scan-value (catalog-scan-key (list qual) position :name)))
         (not (catalog-scan-key (list qual) (1+ position) :name))
         (not (catalog-scan-key (list qual) position :oid))
         (not (catalog-scan-key (list other) position :name))
         (not (catalog-scan-key (list (list :or qual other :type :bool)) position :name))
         (let ((*query-parameter-values* (vector name))) (equal (catalog-scan-value key) name))
         (let ((*query-parameter-values* (vector "rebound"))) (equal (catalog-scan-value key) "rebound")))))

(rove:deftest catalog-probes-follow-global-slots-and-portal-parameters
    (unit-check-property 'catalog-preserves-scan-position :seed 3616))

(rove:deftest information-schema-does-not-shadow-default-search-path
    (let* ((schema "information_schema")
           (explicit (parse-sql-search-path "public, information_schema, pg_catalog"))
           (definition (sql-system-relation-definition "tables" schema)))
      (rove:ok (equal explicit '("public" "information_schema" "pg_catalog")))
      (rove:ok (sql-namespace-oid schema))
      (rove:ok (not (sql-system-relation-definition "tables")))
      (rove:ok (not (sql-system-relation-definition "pg_class" schema)))
      (rove:ok definition)
      (rove:ok (eq definition (sql-system-relation-definition
                               (sql-system-relation-descriptor-oid definition))))
      (rove:ok (sql-public-relation-visible-p "tables" explicit))
      (rove:ng (sql-public-relation-visible-p "tables" (list schema "public")))))
