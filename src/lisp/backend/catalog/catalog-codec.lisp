;;;; catalog-codec.lisp -- Catalog image encoding and decoding.

(in-package #:pg)

(defmacro define-catalog-codec (name constructor &body fields)
  "Define catalog serialization from explicit field mappings.
When NAME is (NAME SHALLOW-COPY), also generate a mutation snapshot and an
in-place restore using the same accessors. Snapshot copying is independent of
serialization so rollback can preserve live references and catalog identity.

Each FIELD is (SEXP-KEY ACCESSOR CONSTRUCTOR-KEY &key ENCODE DECODE DEFAULT
OMIT-DEFAULT SNAPSHOT-COPY). DEFAULT applies only to an absent key.
OMIT-DEFAULT keeps the legacy encoding when a field has its default value.
SNAPSHOT-COPY supplies a function for a field that needs independent storage."
  (destructuring-bind (name &optional shallow-copy) (if (consp name) name (list name))
    (let ((to-sexp (intern (format nil "~a-TO-SEXP" name) *package*))
          (from-sexp (intern (format nil "~a-FROM-SEXP" name) *package*))
          (object (gensym "OBJECT"))
          (saved (gensym "SAVED")))
      `(progn
         (defun ,to-sexp (,object)
           (list*
            ,@(loop for (key accessor nil . options) in fields
                    for encode = (getf options :encode)
                    unless (getf options :omit-default)
                      append `(,key
                               ,(if encode
                                    `(funcall ,encode (,accessor ,object))
                                    `(,accessor ,object))))
            (nconc
             ,@(loop for (key accessor nil . options) in fields
                     for encode = (getf options :encode)
                     when (getf options :omit-default)
                       collect `(unless (eql (,accessor ,object) ,(getf options :default))
                                  (list ,key
                                        ,(if encode
                                             `(funcall ,encode (,accessor ,object))
                                             `(,accessor ,object))))))))
         (defun ,from-sexp (sexp)
           (,constructor
            ,@(loop for (key nil constructor-key . options) in fields
                    for decode = (getf options :decode)
                    for default = (getf options :default)
                    for value = `(getf sexp ,key ,default)
                    append `(,constructor-key ,(if decode `(funcall ,decode ,value) value)))))
         ,@(when shallow-copy
             `((defun ,(intern (format nil "CATALOG-MUTATION-COPY-~a" name) *package*) (,object)
                 (let ((,saved (,shallow-copy ,object)))
                   ,@(loop for (nil accessor nil . options) in fields
                           for copier = (getf options :snapshot-copy)
                           when copier
                             collect `(setf (,accessor ,saved)
                                            (funcall ,copier (,accessor ,object))))
                   ,saved))
               (defun ,(intern (format nil "CATALOG-MUTATION-RESTORE-~a" name) *package*)
                   (,object ,saved)
                 ,@(loop for (nil accessor) in fields
                         collect `(setf (,accessor ,object) (,accessor ,saved))))))))))

(declaim (notinline sql-array-p sql-array-element-type-id sql-array-elements sql-array-dimensions sql-array-lower-bounds make-sql-array))

(defun catalog-expression-to-sexp (expression)
  ;; Encode decimals explicitly so persisted expression trees round-trip without
  ;; relying on a Lisp structure reader or losing their display scale.
  (cond ((view-relation-reference-p expression)
         (list :pg-catalog-view-relation (view-relation-reference-oid expression)
               (view-relation-reference-name expression)
               (view-relation-reference-attributes expression)))
        ((sql-relation-name-p expression)
         (list :pg-catalog-relation-name (sql-relation-name-schema expression)
               (sql-relation-name-name expression)))
        ((sql-derived-relation-p expression)
         (list :pg-catalog-derived-relation
               (catalog-expression-to-sexp (sql-derived-relation-query expression))))
        ((sql-array-p expression)
         (list :pg-catalog-array (sql-array-element-type-id expression)
               (copy-list (sql-array-dimensions expression)) (copy-list (sql-array-lower-bounds expression))
               (map 'list #'catalog-expression-to-sexp (sql-array-elements expression))))
        ((typep expression '(vector (unsigned-byte 8)))
         (list :pg-catalog-octets (coerce expression 'list)))
        ((sql-uuid-p expression)
         (list :pg-catalog-uuid (sql-uuid-output expression)))
        ((sql-jsonb-p expression)
         (list :pg-catalog-jsonb (sql-jsonb-output expression)))
        ((sql-timetz-p expression)
         (list :pg-catalog-timetz (sql-timetz-microseconds expression) (sql-timetz-zone-west expression)))
        ((sql-interval-p expression)
         (list :pg-catalog-interval (sql-interval-months expression)
               (sql-interval-days expression) (sql-interval-microseconds expression)))
        ((floatp expression)
         (let ((type (if (typep expression 'single-float) :float4 :float8)))
           (list :pg-catalog-float type (sql-float-bits expression type))))
        ((sql-decimal-p expression)
         (list :pg-catalog-numeric (sql-decimal-coefficient expression) (sql-decimal-scale expression)))
        ((and (vectorp expression) (not (stringp expression)))
         (list :pg-catalog-vector (map 'list #'catalog-expression-to-sexp expression)))
        ((consp expression)
         (cons (catalog-expression-to-sexp (car expression))
               (catalog-expression-to-sexp (cdr expression))))
        (t expression)))

(defun catalog-expression-from-sexp (expression)
  (cond ((and (consp expression) (eq (first expression) :pg-catalog-view-relation))
         (make-view-relation-reference :oid (second expression) :name (third expression)
                                       :attributes (fourth expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-relation-name))
         (make-sql-relation-name :schema (second expression) :name (third expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-derived-relation))
         (make-sql-derived-relation :query (catalog-expression-from-sexp (second expression))))
        ((and (consp expression) (eq (first expression) :pg-catalog-array))
         (make-sql-array :element-type-id (second expression)
                         :dimensions (third expression) :lower-bounds (fourth expression)
                         :elements (map 'vector #'catalog-expression-from-sexp (fifth expression))))
        ((and (consp expression) (eq (first expression) :pg-catalog-octets))
         (coerce (second expression) '(vector (unsigned-byte 8))))
        ((and (consp expression) (eq (first expression) :pg-catalog-uuid))
         (sql-uuid-input (second expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-jsonb))
         (sql-jsonb-input (second expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-timetz))
         (make-sql-timetz (second expression) (third expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-interval))
         (make-sql-interval (second expression) (third expression) (fourth expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-float))
         (sql-float-from-bits (third expression) (second expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-numeric))
         (make-sql-decimal (second expression) (third expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-vector))
         (map 'vector #'catalog-expression-from-sexp (second expression)))
        ((consp expression)
         (cons (catalog-expression-from-sexp (car expression))
               (catalog-expression-from-sexp (cdr expression))))
        (t expression)))

(define-catalog-codec column make-pg-column
  (:name pg-column-name :name)
  (:type pg-column-type :type)
  (:typmod pg-column-typmod :typmod)
  (:attnum pg-column-attnum :attnum)
  (:notnull pg-column-notnull :notnull)
  (:default-sequence pg-column-default-sequence-name :default-sequence-name)
  (:default-expression pg-column-default-expression :default-expression
                       :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp)
  (:default-sql pg-column-default-sql :default-sql)
  (:storage pg-column-storage :storage)
  (:missing-value pg-column-missing-value :missing-value :default +null+ :omit-default t
                                                         :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp)
  (:dropped pg-column-dropped-p :dropped-p :omit-default t))

(defun catalog-mutation-copy-columns (columns)
  (map 'vector
       (lambda (column)
         (let ((copy (copy-pg-column column)))
           (setf (pg-column-default-expression copy)
                 (copy-tree (pg-column-default-expression column)))
           copy))
       columns))

(defun catalog-mutation-copy-toast (toast)
  (when toast (copy-pg-toast toast)))

(define-catalog-codec (sequence copy-pg-sequence) make-pg-sequence
  (:oid pg-sequence-oid :oid)
  (:name pg-sequence-name :name)
  (:increment pg-sequence-increment :increment)
  (:start pg-sequence-start-value :start-value)
  (:min pg-sequence-min-value :min-value)
  (:max pg-sequence-max-value :max-value)
  (:last pg-sequence-last-value :last-value)
  (:called pg-sequence-called-p :called-p))

(defun catalog-decode-publication-oid (oid)
  (unless (typep oid '(integer 1 *))
    (error "invalid or missing publication OID in catalog"))
  oid)

(define-catalog-codec (publication copy-pg-publication) make-pg-publication
  (:oid pg-publication-oid :oid :decode #'catalog-decode-publication-oid)
  (:name pg-publication-name :name)
  (:all-tables pg-publication-all-tables-p :all-tables-p)
  (:tables pg-publication-tables :tables :snapshot-copy #'copy-tree)
  (:sequences pg-publication-sequences :sequences :snapshot-copy #'copy-list)
  (:generation pg-publication-generation :generation)
  (:publish-actions pg-publication-publish-actions :publish-actions
                    :default '(:insert :update :delete :truncate)))

(define-catalog-codec column-statistics make-pg-column-statistics
  (:null-fraction pg-column-statistics-null-fraction :null-fraction)
  (:distinct-count pg-column-statistics-distinct-count :distinct-count)
  (:most-common-values pg-column-statistics-most-common-values
   :most-common-values :encode #'catalog-expression-to-sexp
                       :decode #'catalog-expression-from-sexp)
  (:histogram-bounds pg-column-statistics-histogram-bounds :histogram-bounds :omit-default t))

(define-catalog-codec table-statistics make-pg-table-statistics
  (:row-count pg-table-statistics-row-count :row-count)
  (:sample-count pg-table-statistics-sample-count :sample-count)
  (:average-tuple-bytes pg-table-statistics-average-tuple-bytes :average-tuple-bytes :omit-default t)
  (:columns pg-table-statistics-columns :columns
            :encode (lambda (columns)
                      (map 'list #'column-statistics-to-sexp columns))
            :decode (lambda (columns)
                      (map 'vector #'column-statistics-from-sexp columns))))

(define-catalog-codec foreign-key make-pg-foreign-key
  (:oid pg-foreign-key-oid :oid)
  (:name pg-foreign-key-name :name)
  (:columns pg-foreign-key-columns :columns)
  (:referenced-table-oid pg-foreign-key-referenced-table-oid :referenced-table-oid)
  (:referenced-index-oid pg-foreign-key-referenced-index-oid :referenced-index-oid)
  (:referenced-columns pg-foreign-key-referenced-columns :referenced-columns)
  (:update-action pg-foreign-key-update-action :update-action :default :no-action)
  (:delete-action pg-foreign-key-delete-action :delete-action :default :no-action)
  (:match-type pg-foreign-key-match-type :match-type :default :simple)
  (:deferrable pg-foreign-key-deferrable-p :deferrable-p)
  (:initially-deferred pg-foreign-key-initially-deferred-p :initially-deferred-p)
  (:validated pg-foreign-key-validated-p :validated-p))

(define-catalog-codec toast make-pg-toast
  (:oid pg-toast-oid :oid)
  (:relfilenode pg-toast-relfilenode :relfilenode)
  (:index-oid pg-toast-index-oid :index-oid)
  (:index-relfilenode pg-toast-index-relfilenode :index-relfilenode)
  (:relfrozenxid pg-toast-relfrozenxid :relfrozenxid))

(defun view-definition-to-sexp (definition)
  (when definition
    (list :version 1
          :query (catalog-expression-to-sexp (pg-view-definition-query definition))
          :source (pg-view-definition-source definition)
          :owner (pg-view-definition-owner definition)
          :dependencies (pg-view-definition-dependencies definition)
          :attribute-dependencies (pg-view-definition-attribute-dependencies definition)
          :sequence-dependencies (pg-view-definition-sequence-dependencies definition))))

(defun view-definition-from-sexp (encoded)
  (when encoded
    (unless (eql (getf encoded :version) 1)
      (error "Unsupported view definition version ~S" (getf encoded :version)))
    (make-pg-view-definition
     :query (catalog-expression-from-sexp (getf encoded :query))
     :source (getf encoded :source)
     :owner (getf encoded :owner "postgres")
     :dependencies (getf encoded :dependencies)
     :attribute-dependencies (getf encoded :attribute-dependencies)
     :sequence-dependencies (getf encoded :sequence-dependencies))))

(define-catalog-codec (class copy-pg-class) make-pg-class
  (:oid pg-class-oid :oid)
  (:name pg-class-name :name)
  (:relfilenode pg-class-relfilenode :relfilenode)
  (:view-definition pg-class-view-definition :view-definition :omit-default t
                                                              :encode #'view-definition-to-sexp :decode #'view-definition-from-sexp)
  (:relfrozenxid pg-class-relfrozenxid :relfrozenxid
                 :decode (lambda (xid)
                           (or xid (xid-epoch-start *next-xid*))))
  (:columns pg-class-columns :columns :snapshot-copy #'catalog-mutation-copy-columns
                                      :encode (lambda (columns)
                                                (loop for col across columns collect (column-to-sexp col)))
                                      :decode (lambda (columns)
                                                (coerce (mapcar #'column-from-sexp columns) 'vector)))
  (:indexes pg-class-indexes :indexes :snapshot-copy #'copy-list)
  (:toast pg-class-toast :toast :snapshot-copy #'catalog-mutation-copy-toast
                                :encode (lambda (toast) (and toast (toast-to-sexp toast)))
                                :decode (lambda (toast) (and toast (toast-from-sexp toast))))
  (:foreign-keys pg-class-foreign-keys :foreign-keys :omit-default t
                                                     :snapshot-copy #'copy-list
                                                     :encode (lambda (keys) (mapcar #'foreign-key-to-sexp keys))
                                                     :decode (lambda (keys) (mapcar #'foreign-key-from-sexp keys)))
  (:checks pg-class-checks :checks :snapshot-copy #'copy-tree
                                   :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp)
  (:statistics pg-class-statistics :statistics
               :encode (lambda (statistics)
                         (and statistics (table-statistics-to-sexp statistics)))
               :decode (lambda (statistics)
                         (and statistics
                              (table-statistics-from-sexp statistics)))))

(define-catalog-codec (index copy-pg-index) make-pg-index
  (:oid pg-index-oid :oid)
  (:name pg-index-name :name)
  (:relfilenode pg-index-relfilenode :relfilenode)
  (:table-oid pg-index-table-oid :table-oid)
  (:columns pg-index-columns :columns :snapshot-copy #'copy-list)
  (:expression-keys pg-index-expression-keys :expression-keys :omit-default t
                                                              :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp
                                                              :snapshot-copy #'copy-tree)
  (:predicate pg-index-predicate :predicate :omit-default t
                                            :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp
                                            :snapshot-copy #'copy-tree)
  (:referenced-columns pg-index-referenced-columns :referenced-columns :omit-default t
                                                                       :snapshot-copy #'copy-list)
  (:unique pg-index-unique-p :unique-p)
  (:primary pg-index-primary-p :primary-p)
  (:constraint pg-index-constraint-p :constraint-p)
  (:nulls-not-distinct pg-index-nulls-not-distinct-p :nulls-not-distinct-p)
  (:valid pg-index-valid-p :valid-p)
  ;; Catalogs written before these flags existed describe ordinary live indexes.
  (:ready pg-index-ready-p :ready-p :default t :omit-default t)
  (:live pg-index-live-p :live-p :default t :omit-default t)
  (:logical-visible pg-index-logical-visible-p :logical-visible-p :default t :omit-default t))

(define-catalog-codec (routine copy-pg-routine) make-pg-routine
  (:oid pg-routine-oid :oid)
  (:schema pg-routine-schema :schema)
  (:name pg-routine-name :name)
  (:argument-types pg-routine-argument-types :argument-types)
  (:argument-names pg-routine-argument-names :argument-names :omit-default t)
  (:argument-defaults pg-routine-argument-defaults :argument-defaults :omit-default t
                                                                      :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp)
  (:result-type pg-routine-result-type :result-type)
  (:result-fields pg-routine-result-fields :result-fields :omit-default t)
  (:language pg-routine-language :language)
  (:source pg-routine-source :source)
  (:owner pg-routine-owner :owner)
  (:generation pg-routine-generation :generation :default 0)
  (:volatility pg-routine-volatility :volatility :default :volatile)
  (:strict pg-routine-strict-p :strict-p)
  (:returns-set pg-routine-returns-set-p :returns-set-p :omit-default t))

(defun pg-routine-signature (routine)
  "Return the catalog key for a routine overload."
  (list (pg-routine-schema routine) (pg-routine-name routine)
        (pg-routine-argument-types routine)))

(defun database-to-sexp (db)
  `(:name ,(database-name db)
    :oid ,(database-oid db)
    :tables ,(loop for c being the hash-values of (database-tables db)
                   collect (class-to-sexp c))
    :indexes ,(loop for i being the hash-values of (database-indexes db)
                    collect (index-to-sexp i))
    :sequences ,(loop for s being the hash-values of (database-sequences db)
                      collect (sequence-to-sexp s))
    :publications ,(loop for p being the hash-values of (database-publications db)
                         collect (publication-to-sexp p))
    ,@(when (plusp (hash-table-count (database-routines db)))
        (list :routines (loop for routine being the hash-values of (database-routines db)
                              collect (routine-to-sexp routine))))
    :applied-logical-event-ids
    ,(loop for key being the hash-keys of
                                       (database-applied-logical-event-ids db)
             using (hash-value lsn)
           collect (cons key lsn))))

(defun database-from-sexp (s)
  (let ((db (make-database :name (getf s :name) :oid (getf s :oid))))
    (dolist (cs (getf s :tables))
      (let ((c (class-from-sexp cs)))
        (setf (gethash (pg-class-name c) (database-tables db)) c)))
    (dolist (is (getf s :indexes))
      (let ((i (index-from-sexp is)))
        (setf (gethash (pg-index-name i) (database-indexes db)) i)))
    (dolist (ss (getf s :sequences))
      (let ((sequence (sequence-from-sexp ss)))
        ;; Catalogs written before sequence limits were stored only increment
        ;; and start. Match sequence.c:init_params()' direction-sensitive
        ;; int8 defaults when such a catalog is loaded.
        (unless (pg-sequence-min-value sequence)
          (setf (pg-sequence-min-value sequence)
                (if (minusp (pg-sequence-increment sequence))
                    +int8-min+ 1)))
        (unless (pg-sequence-max-value sequence)
          (setf (pg-sequence-max-value sequence)
                (if (minusp (pg-sequence-increment sequence))
                    -1 +int8-max+)))
        (setf (gethash (pg-sequence-name sequence)
                       (database-sequences db)) sequence)))
    (dolist (ps (getf s :publications))
      (let ((publication (publication-from-sexp ps)))
        (setf (gethash (pg-publication-name publication)
                       (database-publications db)) publication)))
    (dolist (encoded (getf s :routines))
      (let ((routine (routine-from-sexp encoded)))
        (setf (gethash (pg-routine-signature routine) (database-routines db)) routine)))
    (dolist (entry (getf s :applied-logical-event-ids))
      (if (consp entry)
          (setf (gethash (car entry) (database-applied-logical-event-ids db))
                (cdr entry))
          ;; Accept the short-lived exact-ID list format written during the
          ;; initial logical-event implementation.
          (setf (gethash entry (database-applied-logical-event-ids db)) 0)))
    db))

(defun catalog-role-change (name existing options create-p &key oid bootstrap-verifier)
  "Build a role change without modifying the committed role or catalog."
  (when (and create-p existing)
    (ereport "42710" "role ~s already exists" name))
  (unless (or create-p existing)
    (ereport "42704" "role ~s does not exist" name))
  (when (or (not (<= 1 (length (string->bytes name)) 63))
            (find-if (lambda (character)
                       (member (char-code character) '(0 10 13))) name))
    (ereport "42602" "invalid role name"))
  (when (and create-p (or (uiop:string-prefix-p "pg_" name)
                          (member name '("public" "none") :test #'string=)))
    (ereport "42939" "role name ~s is reserved" name))
  (when (and (string= name "postgres") (equal (assoc :superuser options) '(:superuser)))
    (ereport "0A000" "the bootstrap postgres role must remain a superuser"))
  (when (and (string= name "postgres") (equal (assoc :login options) '(:login)))
    (ereport "0A000" "the bootstrap postgres role must retain LOGIN"))
  (let ((candidate (if existing (copy-pg-role existing) (make-pg-role :name name :oid oid))))
    (when bootstrap-verifier
      (setf (pg-role-verifier candidate) bootstrap-verifier))
    (loop for (attribute . value) in options
          do (ecase attribute
               (:login (setf (pg-role-login-p candidate) value))
               (:superuser (setf (pg-role-superuser-p candidate) value))
               (:replication (setf (pg-role-replication-p candidate) value))
               (:native-rewind (setf (pg-role-native-rewind-p candidate) value))
               (:grant-function (pushnew value (pg-role-function-grants candidate)))
               (:password (setf (pg-role-verifier candidate)
                                (and value (scram-build-role-verifier value))))))
    candidate))

(defun catalog-prepare-role-changes (catalog changes)
  "Return a replacement role table after checking the committed inputs to CHANGES.
Each change holds the name, original committed role object (or NIL), and its
replacement. The caller holds the catalog writer lock through publication."
  (let ((previous (catalog-roles catalog))
        (next (make-hash-table :test #'equal)))
    (maphash (lambda (name role) (setf (gethash name next) role)) previous)
    (dolist (change changes next)
      (destructuring-bind (name expected replacement) change
        (unless (eq expected (gethash name previous))
          (ereport "40001" "role ~s changed concurrently" name))
        (setf (gethash name next) replacement)))))

(defun catalog-bootstrap-role ()
  (make-pg-role :oid 10 :name "postgres" :login-p t :superuser-p t :replication-p t))

(defun stage-catalog-role-change (backend ast)
  "Prepare a role change visible only inside BACKEND's transaction."
  (let* ((name (getf ast :name))
         (options (getf ast :options))
         (create-p (eq (getf ast :type) :create-role)))
    (with-write-catalog-locks
      (let ((actor (gethash (backend-startup-user backend) (catalog-roles *catalog*))))
        (when (and actor (not (pg-role-superuser-p actor)))
          (ereport "42501" "permission denied to change roles")))
      (let* ((pending (assoc name (backend-role-changes backend) :test #'string=))
             (committed (gethash name (catalog-roles *catalog*)))
             (bootstrap-p (and (null pending) (null committed) (string= name "postgres")))
             (existing (cond (pending (third pending))
                             (bootstrap-p (catalog-bootstrap-role))
                             (t committed)))
             (verifier (when (and bootstrap-p (not create-p) (not (assoc :password options))
                                  (authentication-entry-exists-p
                                   (pgdata-path "global/pg_bootstrap_scram")))
                         (read-bootstrap-scram-verifier)))
             (candidate (catalog-role-change name existing options create-p
                                             :oid (unless existing (allocate-oid))
                                             :bootstrap-verifier verifier)))
        (if pending
            (setf (third pending) candidate)
            (push (list name committed candidate) (backend-role-changes backend))))))
  (values))

(defun commit-catalog-role-changes (backend)
  "Publish a role-only transaction with the catalog's durable WAL terminal."
  (when (or (backend-xid backend) (backend-final-ddl-committed-p backend))
    (ereport "0A000" "role changes cannot share a transaction with data or other catalog changes"))
  (with-write-catalog-locks
    (let ((actor (gethash (backend-startup-user backend) (catalog-roles *catalog*))))
      (when (and actor (not (pg-role-superuser-p actor)))
        (ereport "42501" "permission denied to change roles")))
    (let* ((live *catalog*)
           (next (catalog-prepare-role-changes live (backend-role-changes backend)))
           (*catalog* (copy-catalog live)))
      (setf (catalog-roles *catalog*) next)
      (sb-sys:without-interrupts
        (unwind-protect
             (save-catalog :final-ddl-p t)
          (when (backend-final-ddl-committed-p backend)
            (setf (catalog-roles live) next)))))))

(defun catalog-role-to-sexp (role)
  (list (pg-role-oid role) (pg-role-name role) (pg-role-login-p role)
        (pg-role-superuser-p role) (pg-role-replication-p role) (pg-role-verifier role)
        (pg-role-function-grants role) (pg-role-native-rewind-p role)))

(defun catalog-role-verifier-from-sexp (encoded)
  (when encoded
    (unless (and (typep encoded '(cons vector (cons integer (cons vector (cons vector null)))))
                 (<= 1 (second encoded) #x7fffffff)
                 (loop for bytes in (list (first encoded) (third encoded) (fourth encoded))
                       for size in '(16 32 32)
                       always (and (= (length bytes) size)
                                   (every (lambda (byte) (typep byte '(unsigned-byte 8))) bytes))))
      (error "invalid role verifier in catalog image"))
    (flet ((octets (bytes)
             (coerce bytes '(simple-array (unsigned-byte 8) (*)))))
      (list (octets (first encoded)) (second encoded)
            (octets (third encoded)) (octets (fourth encoded))))))

(defparameter *rewind-function-grant-signatures*
  '((:ls-dir "pg_ls_dir" "text" "boolean" "boolean")
    (:stat-file "pg_stat_file" "text" "boolean")
    (:read-binary-file "pg_read_binary_file" "text")
    (:read-binary-file-range "pg_read_binary_file" "text" "bigint" "bigint" "boolean")))

(defun catalog-role-from-sexp (encoded)
  (unless (typep encoded '(cons (unsigned-byte 32)
                           (cons string (cons boolean (cons boolean (cons boolean
                                                                     (cons t (or null (cons list (or null (cons boolean null)))))))))))
    (error "invalid role in catalog image"))
  (destructuring-bind (oid name login-p superuser-p replication-p verifier &optional grants native-rewind-p) encoded
    (unless (and (<= 1 (length (string->bytes name)) 63) (not (find (code-char 0) name))
                 (if (string= name "postgres") (= oid 10) (>= oid +first-normal-object-id+)))
      (error "invalid role identity in catalog image"))
    (unless (and (list-length grants)
                 (every (lambda (grant) (assoc grant *rewind-function-grant-signatures*)) grants))
      (error "invalid role function grants in catalog image"))
    (make-pg-role :oid oid :name name :login-p login-p :superuser-p superuser-p
                  :replication-p replication-p :verifier (catalog-role-verifier-from-sexp verifier)
                  :function-grants (copy-list grants) :native-rewind-p native-rewind-p)))

(defun catalog-decode-roles (entries)
  (let ((roles (make-hash-table :test #'equal))
        (oids (make-hash-table :test #'eql)))
    (dolist (entry entries roles)
      (let ((role (catalog-role-from-sexp entry)))
        (when (or (gethash (pg-role-name role) roles) (gethash (pg-role-oid role) oids))
          (error "duplicate role identity in catalog image"))
        (setf (gethash (pg-role-name role) roles) role
              (gethash (pg-role-oid role) oids) t)))))

(defun catalog-to-sexp (cat &optional view)
  `(:cluster-identity ,(catalog-cluster-identity cat)
    :next-oid ,(catalog-next-oid cat)
    :databases ,(loop for db being the hash-values of (catalog-databases cat)
                      collect (database-to-sexp
                               (if (and view (eql (database-oid db) (database-oid view))) view db)))
    ,@(when (plusp (hash-table-count (catalog-roles cat)))
        (list :roles (loop for role being the hash-values of (catalog-roles cat)
                           collect (catalog-role-to-sexp role))))))

(defun catalog-from-sexp (s)
  (let ((identity (getf s :cluster-identity)))
    (unless (and (stringp identity) (plusp (length identity)))
      (error "invalid or missing cluster identity in catalog"))
    (let ((cat (make-catalog :cluster-identity identity
                             :next-oid (getf s :next-oid)
                             :roles (catalog-decode-roles (getf s :roles)))))
      (dolist (ds (getf s :databases))
        (let ((db (database-from-sexp ds)))
          (setf (gethash (database-name db) (catalog-databases cat)) db)))
      cat)))
