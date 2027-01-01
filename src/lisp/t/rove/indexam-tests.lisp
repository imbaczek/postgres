;;;; Index access method, operator class and logical DDL contracts.

(in-package #:pg)

(defun indexam-test-definition (sql type)
  (let* ((ast (first (parse-statements sql)))
         (column (make-pg-column :attnum 1 :name "v" :type type :typmod -1))
         (table (make-pg-class :oid 40 :name "t" :columns (vector column))))
    (values (make-plain-index-definition table ast '(1)) table)))

(cl-spec:defproperty btree-index-collation-roundtrip
    ((first (range integer 0 2)) (second (range integer 0 2)))
  (:about index-from-sexp)
  (:trials (:normal 36))
  (let* ((names #("\"C\"" "\"POSIX\"" "ucs_basic"))
         (table (make-pg-class :oid 40 :name "t"
                               :columns (vector (make-pg-column :attnum 1 :name "v" :type :text :typmod -1))))
         (sql (format nil "CREATE UNIQUE INDEX ix ON t (v COLLATE ~a, (lower(v) COLLATE ~a))"
                      (aref names first) (aref names second)))
         (ast (first (parse-statements sql)))
         (index (make-analyzed-index-object 41 "ix" table ast))
         (saved (index-to-sexp index))
         (copy (index-from-sexp saved))
         (ddl (catalog-standalone-index-definition-sql copy table))
         (replay (catalog-index-replay-ast ddl)))
    (and (equal (getf saved :key-collations)
                (list (aref #(950 951 962) first) (aref #(950 951 962) second)))
         (restored-index-layout-p copy table)
         (index-matches-sexp-p copy saved)
         (logical-transaction-ddl-ast-p replay)
         (equal saved (index-to-sexp (make-analyzed-index-object 41 "ix" table replay))))))

(rove:deftest indexam-unique-collations-survive-catalog-and-logical-ddl
    (unit-check-property 'btree-index-collation-roundtrip)
  (multiple-value-bind (index table)
      (indexam-test-definition "create index ix on t (v)" :int4)
    (dolist (invalid '((950) (0) (nil) (950 951) (950 . 951) 950 "C"))
      (let ((saved (index-to-sexp index)))
        (setf (getf saved :key-collations) invalid)
        (rove:ok (not (restored-index-layout-p (index-from-sexp saved) table)))))))

(rove:deftest indexam-identity-survives-catalog-and-logical-ddl
    (loop for (suffix type method class pages) in
          '(("gin (v)" :jsonb :gin 10091 nil)
            ("gin (v jsonb_ops)" :jsonb :gin 10091 nil)
            ("brin (v)" :int2 :brin 10102 nil)
            ("brin (v int4_minmax_ops)" :int4 :brin 10105 nil)
            ("brin (v) with (pages_per_range = 1)" :int8 :brin 10099 1)
            ("brin (v) with (pages_per_range = 64)" :timestamp :brin 10140 64)
            ("brin (v)" :timestamptz :brin 10143 nil)
            ("brin (v) with (pages_per_range = 131072)" :date :brin 10137 131072))
          do (multiple-value-bind (index table)
                 (indexam-test-definition (concatenate 'string "create index ix on t using " suffix) type)
               (let* ((saved (index-to-sexp index))
                      (copy (index-from-sexp saved))
                      (sql (catalog-standalone-index-definition-sql copy table))
                      (replay (indexam-test-definition sql type)))
                 (rove:ok (eq method (pg-index-method copy)))
                 (rove:ok (eql class (pg-index-opclass copy)))
                 (rove:ok (eql pages (pg-index-pages-per-range copy)))
                 (rove:ok (index-matches-sexp-p copy saved))
                 ;; Quoted names may reparse into a different string element type.
                 (rove:ok (equal (index-to-sexp replay) saved))
                 (rove:ok (logical-transaction-ddl-ast-p (catalog-index-replay-ast sql)))
                 (setf (pg-index-valid-p copy) t (pg-index-ready-p copy) t (pg-index-live-p copy) t)
                 (let ((value (if (eq type :jsonb) (sql-jsonb-input "1") 1))
                       (btree (copy-pg-index copy)))
                   (setf (pg-index-method btree) :btree (pg-index-opclass btree) nil
                         (pg-index-pages-per-range btree) nil)
                   (let ((paths (index-paths-for-column table 1 nil :value value :indexes (list copy btree))))
                     (rove:ok (and (= 1 (length paths)) (eq btree (select-scan-path-index (first paths))))))
                   (rove:ok (null (index-path-for-range table copy nil t)))
                   (rove:ok (select-scan-path-p (index-path-for-range table btree nil t))))
                 (setf (pg-index-method replay) :btree)
                 (rove:ok (not (index-matches-sexp-p replay saved)))))))

(rove:deftest indexam-catalog-rejects-mismatched-method
    (multiple-value-bind (index table)
        (indexam-test-definition "create index ix on t using gin (v)" :jsonb)
      (let ((db (make-database :name "d" :oid 1)))
        (setf (pg-index-oid index) 41 (pg-index-relfilenode index) 41
              (pg-class-indexes table) '(41)
              (gethash "t" (database-tables db)) table
              (gethash "ix" (database-indexes db)) index)
        (validate-restored-index-methods db)
        (dolist (class '(nil 10105 10089))
          (setf (pg-index-opclass index) class)
          (rove:ok (signals-sqlstate-p "XX001" (validate-restored-index-methods db))))
        (setf (pg-index-opclass index) 10091 (pg-index-pages-per-range index) 32)
        (rove:ok (signals-sqlstate-p "XX001" (validate-restored-index-methods db))))))

(rove:deftest indexam-rejects-unsupported-definitions
    (loop for (ddl type state) in
          '(("unique index ix on t using gin (v)" :jsonb "0A000")
            ("index concurrently ix on t using brin (v)" :int4 "0A000")
            ("index ix on t using gin (v jsonb_path_ops)" :jsonb "42704")
            ("index ix on t using brin (v int4_minmax_ops)" :int8 "42804")
            ("index ix on t using gin (v)" :text "42704")
            ("index ix on t using gin (v, v)" :jsonb "0A000")
            ("index ix on t using gin ((v))" :jsonb "0A000")
            ("index ix on t using gin (v) where v is not null" :jsonb "0A000")
            ("index ix on t using gin (v) with (fastupdate = on)" :jsonb "0A000")
            ("index ix on t using brin (v asc)" :int4 "0A000")
            ("index ix on t using brin (v)" :text "42704")
            ("index ix on t using brin (v) with (pages_per_range = 0)" :int4 "22023")
            ("index ix on t using brin (v) with (pages_per_range = 131073)" :int4 "22023"))
          do (rove:ok (equal state
                             (handler-case
                                 (indexam-test-definition (concatenate 'string "create " ddl) type)
                               (pg-error (e) (pg-error-sqlstate e))))
                      ddl)))
