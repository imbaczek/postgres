;;;; indexam.lisp -- Native index methods and their SQL operator classes.

(in-package #:pg)

(defconstant +sql-btree-access-method-oid+ 403)
(defconstant +sql-gin-access-method-oid+ 2742)
(defconstant +sql-brin-access-method-oid+ 3580)

(defstruct index-am
  "The catalog names the method. Only the access method knows what its
cursor returns. A lossy candidate never supplies order or proves a qual."
  oid name candidates init build insert insert-batch open next close bulk-delete vacuum-cleanup)

(defparameter +index-access-methods+
  (list (make-index-am :oid +sql-btree-access-method-oid+ :name :btree :candidates :ordered-tid
                       :bulk-delete 'btree-index-bulk-delete)
        (make-index-am :oid +sql-gin-access-method-oid+ :name :gin :candidates :tid
                       :init 'gin-init :build 'build-gin-index
                       :insert 'gin-insert-unlocked :insert-batch 'gin-insert-batch-unlocked
                       :bulk-delete 'gin-vacuum-delete-from-store
                       :open 'gin-open-scan :next 'gin-next-tid :close 'gin-close-scan)
        (make-index-am :oid +sql-brin-access-method-oid+ :name :brin :candidates :block-range
                       :init 'brin-init :build 'build-brin-index
                       :insert 'brin-insert-unlocked :insert-batch 'brin-insert-batch-unlocked
                       :vacuum-cleanup 'brin-vacuum-cleanup
                       :open 'brin-open-scan :next 'brin-next-range :close 'brin-close-scan)))

(defun index-access-method (method)
  (or (find method +index-access-methods+ :key #'index-am-name)
      (ereport "XX001" "unknown index access method ~s" method)))

(defun block-range-index-p (index)
  (eq (index-am-candidates (index-access-method (pg-index-method index))) :block-range))

(defconstant +gin-jsonb-opclass+ 10091)

(defconstant +gin-trigram-opclass+ 16017)

(defstruct (gin-query (:constructor make-gin-query (mode tokens)))
  "Unique search tokens and the rule for admitting a candidate. Similarity
depends on a session threshold read at execution. A successful probe still
requires a visible heap tuple and the full SQL predicate."
  (mode :and :type (member :and :or :similarity) :read-only t)
  (tokens nil :type list :read-only t))

(defparameter +lossy-index-classes+
  '((10091 "jsonb_ops" 4036 "jsonb_ops" :jsonb :gin :text)
    (16017 "gin_trgm_ops" 16018 "gin_trgm_ops" :text :gin :int4 :explicit)
    (10099 "int8_minmax_ops" 4054 "integer_minmax_ops" :int8 :brin :int8)
    (10102 "int2_minmax_ops" 4054 "integer_minmax_ops" :int2 :brin :int2)
    (10105 "int4_minmax_ops" 4054 "integer_minmax_ops" :int4 :brin :int4)
    (10137 "date_minmax_ops" 4059 "datetime_minmax_ops" :date :brin :date)
    (10140 "timestamp_minmax_ops" 4059 "datetime_minmax_ops" :timestamp :brin :timestamp)
    (10143 "timestamptz_minmax_ops" 4059 "datetime_minmax_ops" :timestamptz :brin :timestamptz))
  "Class and family OIDs and names, input type, method and stored key type.
An optional :explicit marks a nondefault class.")

(declaim (inline btree-index-p))

(defun btree-index-p (index)
  (eq (pg-index-method index) :btree))

(defparameter +gin-jsonb-support+
  '((1 3480 "gin_compare_jsonb" (:text :text) :int4)
    (2 3482 "gin_extract_jsonb" (:jsonb :internal :internal) :internal)
    (3 3483 "gin_extract_jsonb_query" (:jsonb :internal :int2 :internal :internal :internal :internal) :internal)
    (4 3484 "gin_consistent_jsonb" (:internal :int2 :jsonb :int4 :internal :internal :internal :internal) :bool)
    (6 3488 "gin_triconsistent_jsonb" (:internal :int2 :jsonb :int4 :internal :internal :internal) :char))
  "Support numbers and catalog signatures for the GIN jsonb_ops family.
The native token and consistency routines use Lisp calling conventions.")

(defparameter +gin-trigram-support+
  '((1 351)
    (2 16022 "gin_extract_value_trgm" (:text :internal) :internal)
    (3 16023 "gin_extract_query_trgm" (:text :internal :int2 :internal :internal :internal :internal) :internal)
    (4 16024 "gin_trgm_consistent" (:internal :int2 :text :int4 :internal :internal :internal :internal) :bool)
    (6 16025 "gin_trgm_triconsistent" (:internal :int2 :text :int4 :internal :internal :internal) :char))
  "pg_trgm reuses the existing btint4cmp procedure for support number 1.")

(defparameter +brin-minmax-support+
  '((1 3383 "brin_minmax_opcinfo" (:internal) :internal)
    (2 3384 "brin_minmax_add_value" (:internal :internal :internal :internal) :bool)
    (3 3385 "brin_minmax_consistent" (:internal :internal :internal) :bool)
    (4 3386 "brin_minmax_union" (:internal :internal :internal) :bool))
  "All six classes use the four BRIN min/max support procedures.")

(defparameter +brin-minmax-members+
  '((:int8 4054 10365 10547 :int8 :int2 :int4)
    (:int2 4054 10369 10562 :int2 :int8 :int4)
    (:int4 4054 10373 10577 :int4 :int2 :int8)
    (:timestamp 4059 10568 10766 :timestamp :date :timestamptz)
    (:date 4059 10576 10781 :date :timestamp :timestamptz)
    (:timestamptz 4059 10572 10796 :date :timestamp :timestamptz))
  "Left type, family, first pg_amproc and pg_amop OIDs, then the
right types in pg_amop.dat order. Each pair uses B-tree strategies 1–5.")

(defun valid-pages-per-range-p (value)
  (typep value '(integer 1 131072)))

(defun named-lossy-index-class (method name)
  (find-if (lambda (entry) (and (eq (sixth entry) method) (string= name (second entry))))
           +lossy-index-classes+))

(defun trigram-index-p (index)
  (eql (pg-index-opclass index) +gin-trigram-opclass+))

(defun index-opclass-name (index &optional include-default)
  "Keep explicit classes in deparsed and rebuilt indexes. A default
class can be reselected for the new column type during ALTER TYPE."
  (let ((entry (assoc (pg-index-opclass index) +lossy-index-classes+)))
    (when (or include-default (eighth entry)) (second entry))))

(defun lossy-index-column-compatible-p (entry column)
  "Use the same input and locale test at definition and recovery. Varchar
relabels to text without changing bytes. Only C character semantics have
been qualified for trigram extraction."
  (let ((type (pg-column-type column)))
    (if (= (first entry) +gin-trigram-opclass+)
        (and (member type '(:text :varchar)) (trigram-column-collation-p column))
        (eq type (fifth entry)))))

(defun supported-index-options-p (ast)
  "Check the method-specific part of a parsed or replicated CREATE INDEX."
  (let ((method (getf ast :method :btree))
        (class (getf ast :opclass))
        (pages (getf ast :pages-per-range)))
    (case method
      (:btree (not (or class pages)))
      ((:gin :brin)
       (and (not (or (getf ast :unique) (getf ast :concurrently)
                     (getf ast :nulls-not-distinct) (getf ast :index-keys) (getf ast :predicate) (getf ast :include)))
            (let ((cols (getf ast :columns)))
              (and (consp cols) (stringp (first cols)) (null (rest cols))))
            (or (null class)
                (and (stringp class)
                     (named-lossy-index-class method class)))
            (or (null pages) (and (eq method :brin) (valid-pages-per-range-p pages))))))))

(defun lossy-index-class (method column &optional name)
  "Resolve a default or explicitly named class for a single attribute."
  (let* ((type (pg-column-type column))
         (entry (if name
                    (named-lossy-index-class method name)
                    (find-if (lambda (item)
                               (and (eq (sixth item) method) (not (eighth item)) (eq type (fifth item))))
                             +lossy-index-classes+))))
    (unless entry
      (if name
          (ereport "42704" "operator class ~s does not exist for access method ~a"
                   name (string-downcase method))
          (ereport "42704" "data type ~a has no default operator class for access method ~a"
                   (string-downcase type) (string-downcase method))))
    (unless (lossy-index-column-compatible-p entry column)
      (when (and (= (first entry) +gin-trigram-opclass+) (member type '(:text :varchar)))
        (ereport "0A000" "gin_trgm_ops requires a C collation"))
      (ereport "42804" "operator class ~s does not accept data type ~a" name (string-downcase type)))
    (first entry)))

(defun plain-index-opclass (table columns ast)
  "Check the columns even for an IF NOT EXISTS command that skips creation."
  (let ((method (getf ast :method :btree)))
    (if (eq method :btree)
        (progn (check-index-definition table columns) nil)
        (lossy-index-class method
                           (aref (pg-class-columns table) (1- (first columns)))
                           (getf ast :opclass)))))

(defun expression-index-definition-p (ast)
  (or (getf ast :index-keys) (getf ast :predicate)))

(defun make-plain-index-definition (table ast columns)
  (let ((index (make-index-object nil (getf ast :name) table columns
                                  :method (getf ast :method :btree)
                                  :include-columns (resolve-attnums table (getf ast :include))
                                  :unique (getf ast :unique)
                                  :nulls-not-distinct (getf ast :nulls-not-distinct))))
    (setf (pg-index-opclass index) (plain-index-opclass table columns ast)
          (pg-index-pages-per-range index) (getf ast :pages-per-range))
    index))

(defun restored-index-collations-p (index owner)
  "An override must belong to a collatable B-tree key, never an INCLUDE slot."
  (let ((overrides (pg-index-key-collations index)))
    (or (not overrides)
        (and (btree-index-p index)
             (not (or (pg-index-constraint-p index) (partition-index-p index)))
             (sb-int:proper-list-p overrides)
             (= (length overrides) (length (index-key-specifications index)))
             (some #'identity overrides)
             (loop for key in (index-key-specifications index)
                   for oid in overrides
                   always (or (null oid)
                              (and (integerp oid) (eq t (sql-collation-is-visible oid))
                                   (plusp (sql-type-collation-oid (index-key-type owner key)))
                                   (not (eql oid (index-key-collation-oid owner key))))))))))

(defun restored-index-layout-p (index owner)
  "Check the catalog half of each format identity before a scan is
admitted. The page decoder checks the independent on-disk tags."
  (let ((method (pg-index-method index))
        (class (pg-index-opclass index))
        (pages (pg-index-pages-per-range index))
        (format (pg-index-leaf-format index))
        (include (pg-index-include-columns index)))
    (and (catalog-index-owner-compatible-p index owner)
         (restored-index-collations-p index owner)
         (if (eq method :btree)
             (and (not pages) (not class)
                  (<= (+ (length (index-key-specifications index)) (length include)) 32)
                  (eq format (index-leaf-format owner (pg-index-columns index) include)))
             (let ((entry (assoc class +lossy-index-classes+)))
               (and (not include) (not format) entry (eq method (sixth entry))
                    (or (not pages) (and (eq method :brin) (valid-pages-per-range-p pages)))
                    (not (or (pg-index-unique-p index) (pg-index-constraint-p index)
                             (pg-index-primary-p index) (pg-index-nulls-not-distinct-p index)
                             (index-has-expressions-p index)))
                    (consp (pg-index-columns index)) (null (rest (pg-index-columns index)))
                    (lossy-index-column-compatible-p
                     entry (aref (pg-class-columns owner) (1- (first (pg-index-columns index)))))))))))

(defun validate-restored-index-methods (database)
  (when (plusp (hash-table-count (database-indexes database)))
    (let ((tables (make-hash-table)))
      (loop for table being the hash-values of (database-tables database)
            do (setf (gethash (pg-class-oid table) tables) table))
      (loop for index being the hash-values of (database-indexes database)
            unless (restored-index-layout-p index (gethash (pg-index-table-oid index) tables))
              do (ereport "XX001" "invalid access method, operator class or leaf format for index ~s"
                          (pg-index-name index))))))

(defun check-index-storage-method (ast)
  "Check the method's restrictions before reserving an identity."
  (unless (supported-index-options-p ast)
    (ereport "0A000" "unsupported index definition for access method ~a"
             (string-downcase (getf ast :method :btree)))))

(defmacro with-index-page-update ((node) &body body)
  "Publish a method's page changes under its index writer lease. Count
a single mutation in the WAL batch for VACUUM's generation check.
Only mark the relation dirty after installing the batch."
  (let ((rel (gensym "NODE")))
    `(let ((,rel ,node))
       (with-wal-page-batch
         ,@body
         (btree-record-mutation ,rel))
       (mark-dirty ,rel))))

(defmacro with-new-index-pages ((node index) &body body)
  "Initialize an empty ordinary or transaction-private index fork."
  `(let ((,node (pg-index-relfilenode ,index)))
     (with-btree-relation-lock (,node)
       (unless (current-relation-replacement ,node :main) (smgr-create ,node))
       (with-index-page-update (,node)
         (unless (zerop (buf-nblocks ,node)) (error "expected empty index relation"))
         ,@body))))

(defun fsync-index (idx)
  (smgr-fsync (pg-index-relfilenode idx)))

(defun initialize-index-storage (index)
  (if (btree-index-p index)
      (btree-init (pg-index-relfilenode index))
      (funcall (index-am-init (index-access-method (pg-index-method index))) index)))

(defun btree-index-bulk-delete (index dead stop-requested-p write-interval)
  "TOAST and standalone heap vacuum callers supply a B-tree node.
Catalog callers pass the descriptor protected by the maintenance grant."
  (btree-vacuum-delete-from-store (if (integerp index) index (pg-index-relfilenode index))
                                  dead :stop-requested-p stop-requested-p
                                  :maintenance-write-interval write-interval))

(defun index-bulk-delete-function (index)
  (if (integerp index)
      'btree-index-bulk-delete
      (index-am-bulk-delete (index-access-method (pg-index-method index)))))

(defun index-vacuum-delete-from-store (index dead stop-requested-p write-interval)
  (let ((delete (index-bulk-delete-function index)))
    (when delete
      (funcall delete index dead stop-requested-p write-interval))))
