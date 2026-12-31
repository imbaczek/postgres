;;;; catalog-codec.lisp -- Catalog image encoding and decoding.

(in-package #:pg)

(defun write-catalog-readable-data (data stream)
  "Print catalog data using the existing readable S-expression format."
  (with-standard-io-syntax
    (let ((*print-readably* t) (*print-pretty* nil))
      (prin1 data stream))))

(defun catalog-readable-data-string (data)
  (with-output-to-string (stream)
    (write-catalog-readable-data data stream)))

(defun catalog-image-value-matches-p (value saved)
  "Check encoded values, including string element types ignored by EQUAL.
SBCL prints base strings with an explicit array type in readable images."
  (loop while (and (consp value) (consp saved))
        unless (catalog-image-value-matches-p (pop value) (pop saved))
          do (return-from catalog-image-value-matches-p nil))
  (or (eql value saved)
      (and (typep value 'simple-string) (typep saved 'simple-string)
           (eq (typep value 'base-string) (typep saved 'base-string))
           (string= value saved))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun expand-catalog-codec-field (field)
    "Derive all three nested operations together. NIL overrides would shadow a generated function in GETF."
    (let ((options (cdddr field))
          (kinds '(:vector-of :optional-codec)))
      (multiple-value-bind (kind type rest) (get-properties options kinds)
        (unless kind (return-from expand-catalog-codec-field field))
        (unless (and type (symbolp type)
                     (not (get-properties options '(:encode :decode :match)))
                     (not (get-properties (cddr rest) kinds)))
          (error "Invalid nested catalog codec field ~s" field))
        (flet ((operator (suffix) (intern (format nil "~A-~A" type suffix) *package*)))
          (let ((encode (operator "TO-SEXP"))
                (decode (operator "FROM-SEXP"))
                (match (operator "MATCHES-SEXP-P")))
            (append field
                    (if (eq kind :vector-of)
                        `(:encode (lambda (v) (map 'list #',encode v))
                          :decode (lambda (s) (map 'vector #',decode s))
                          :match (lambda (v s) (catalog-vector-matches-sexp-p v s #',match)))
                        `(:encode (lambda (v) (and v (,encode v)))
                          :decode (lambda (s) (and s (,decode s)))
                          :match (lambda (v s) (if v (,match v s) (null s))))))))))))

(defmacro define-catalog-codec (name constructor &body fields)
  "Define catalog serialization from explicit field mappings.
NAME can be (NAME SHALLOW-COPY MATCHER). SHALLOW-COPY adds a mutation snapshot and an
in-place restore using the same accessors. Snapshot copying is independent of
serialization so rollback can preserve live references and catalog identity.
MATCHER compares an object with a saved encoding without building another plist.

Each FIELD is (SEXP-KEY ACCESSOR CONSTRUCTOR-KEY &key ENCODE DECODE MATCH DEFAULT
OMIT-DEFAULT SNAPSHOT-COPY OPTIONAL-CODEC VECTOR-OF). DEFAULT applies only to
an absent key. OPTIONAL-CODEC uses a named encoder, decoder and matcher for
a nullable object. VECTOR-OF uses the three operations for each element of a
vector stored as a list. Both take the place of ENCODE, DECODE and MATCH.
MATCH receives the raw field and saved encoding and must agree with
CATALOG-IMAGE-VALUE-MATCHES-P on the field's encoded value.
OMIT-DEFAULT leaves fields with their default value out of the image.
SNAPSHOT-COPY supplies a function for a field that needs independent storage."
  (destructuring-bind (name &optional shallow-copy matcher) (if (consp name) name (list name))
    (let* ((to-sexp (intern (format nil "~a-TO-SEXP" name) *package*))
           (from-sexp (intern (format nil "~a-FROM-SEXP" name) *package*))
           (object (gensym "OBJECT"))
           (saved (gensym "SAVED"))
           (fields (mapcar #'expand-catalog-codec-field fields))
           ;; Required fields precede the optional tail in the on-disk plist.
           (entries
             (loop for (key accessor nil . options) in fields
                   for raw = `(,accessor ,object)
                   for encode = (getf options :encode)
                   for value = (if encode `(funcall ,encode ,raw) raw)
                   for omit = (when (getf options :omit-default)
                                `(eql ,raw ,(getf options :default)))
                   for match = (getf options :match)
                   for comparison = (when matcher
                                      (if match
                                          `(funcall ,match ,raw (pop ,saved))
                                          `(let ((old (pop ,saved)) (new ,value))
                                             (or (eq old new) (catalog-image-value-matches-p new old)))))
                   collect (list key value omit comparison))))
      `(progn
         (defun ,to-sexp (,object)
           (list*
            ,@(loop for (key value omit) in entries unless omit append (list key value))
            (nconc
             ,@(loop for (key value omit) in entries when omit
                     collect `(unless ,omit (list ,key ,value))))))
         ,@(when matcher
             `((defun ,matcher (,object ,saved)
                 (and
                  ,@(loop for (key nil omit comparison) in entries
                          for check = `(and (consp ,saved) (eq (pop ,saved) ,key)
                                            (consp ,saved) ,comparison)
                          if omit collect `(or ,omit ,check) into optional
                            else collect check into required
                          finally (return (append required optional)))
                  (null ,saved)))))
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

(defmacro define-versioned-catalog-codec (name constructor version version-error &body fields)
  "Define a catalog codec that tags encoded plists with :VERSION and validates it on decode.
Both encoder and decoder return NIL for NIL input."
  (let* ((to-sexp (intern (format nil "~a-TO-SEXP" name) *package*))
         (from-sexp (intern (format nil "~a-FROM-SEXP" name) *package*))
         (object (gensym "OBJECT"))
         (encoded (gensym "ENCODED")))
    `(progn
       (defun ,to-sexp (,object)
         (when ,object
           (list :version ,version
                 ,@(loop for (key accessor nil . options) in fields
                         for raw = `(,accessor ,object)
                         for encode = (getf options :encode)
                         append (list key (if encode `(funcall ,encode ,raw) raw))))))
       (defun ,from-sexp (,encoded)
         (when ,encoded
           (unless (eql (getf ,encoded :version) ,version)
             (error ,version-error (getf ,encoded :version)))
           (,constructor
            ,@(loop for (key nil constructor-key . options) in fields
                    for decode = (getf options :decode)
                    for default = (getf options :default)
                    for value = `(getf ,encoded ,key ,default)
                    append (list constructor-key (if decode `(funcall ,decode ,value) value)))))))))

(defmacro define-positional-catalog-snapshot ((encoder matcher) (object old) &body fields)
  "Keep a positional snapshot and its exact-length matcher in field order.
Each field gives its encoding and optionally a cheaper check against OLD.
These lists lack the keys and optional fields of DEFINE-CATALOG-CODEC."
  (let ((saved (gensym "SAVED")))
    `(progn
       (defun ,encoder (,object)
         (list ,@(mapcar #'first fields)))
       (defun ,matcher (,object ,saved)
         (and ,@(loop for (encoding match) in fields
                      collect `(and (consp ,saved)
                                    (let ((,old (pop ,saved)))
                                      ,(or match `(equal ,old ,encoding)))))
              (null ,saved))))))

(defun catalog-float-type (value)
  (if (typep value 'single-float) :float4 :float8))

(define-positional-catalog-snapshot (catalog-float-to-sexp catalog-float-matches-sexp-p)
    (value old)
  (:pg-catalog-float)
  ((catalog-float-type value))
  ((sql-float-bits value (catalog-float-type value))))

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
         (list* :pg-catalog-array (sql-array-element-type-id expression)
                (copy-list (sql-array-dimensions expression)) (copy-list (sql-array-lower-bounds expression))
                (map 'list #'catalog-expression-to-sexp (sql-array-elements expression))
                (when (sql-oidvector-p expression) (list t))))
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
        ((floatp expression) (catalog-float-to-sexp expression))
        ((sql-decimal-p expression)
         (list :pg-catalog-numeric (sql-decimal-coefficient expression) (sql-decimal-scale expression)))
        ((and (vectorp expression) (not (stringp expression)))
         (list :pg-catalog-vector (map 'list #'catalog-expression-to-sexp expression)))
        ((consp expression)
         (cons (catalog-expression-to-sexp (car expression))
               (catalog-expression-to-sexp (cdr expression))))
        (t expression)))

(defun catalog-expression-matches-sexp-p (expression saved)
  "Compare an expression with its catalog encoding without rebuilding its list spine.
Typed leaves use the same encoding as catalog persistence."
  (cond ((consp expression)
         (and (consp saved)
              (catalog-expression-matches-sexp-p (car expression) (car saved))
              (catalog-expression-matches-sexp-p (cdr expression) (cdr saved))))
        ((or (symbolp expression) (integerp expression)) (eql expression saved))
        ((floatp expression) (catalog-float-matches-sexp-p expression saved))
        (t (catalog-image-value-matches-p (catalog-expression-to-sexp expression) saved))))

(defun catalog-expression-from-sexp (expression)
  (cond ((and (consp expression) (eq (first expression) :pg-catalog-view-relation))
         (make-view-relation-reference :oid (second expression) :name (third expression)
                                       :attributes (fourth expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-relation-name))
         (make-sql-relation-name :schema (second expression) :name (third expression)))
        ((and (consp expression) (eq (first expression) :pg-catalog-derived-relation))
         (make-sql-derived-relation :query (catalog-expression-from-sexp (second expression))))
        ((and (consp expression) (eq (first expression) :pg-catalog-array))
         (let ((elements (map 'vector #'catalog-expression-from-sexp (fifth expression))))
           (if (sixth expression)
               (make-sql-oidvector elements)
               (make-sql-array :element-type-id (second expression)
                               :dimensions (third expression) :lower-bounds (fourth expression)
                               :elements elements))))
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

(define-catalog-codec (column nil column-matches-sexp-p) make-pg-column
  (:name pg-column-name :name)
  (:type pg-column-type :type)
  (:typmod pg-column-typmod :typmod :default -1 :omit-default t)
  (:attnum pg-column-attnum :attnum)
  (:notnull pg-column-notnull :notnull :omit-default t)
  (:not-null-constraint pg-column-not-null-constraint :not-null-constraint :omit-default t)
  (:default-sequence pg-column-default-sequence-name :default-sequence-name :omit-default t)
  (:default-expression pg-column-default-expression :default-expression :omit-default t :optional-codec catalog-expression)
  (:default-sql pg-column-default-sql :default-sql :omit-default t)
  (:storage pg-column-storage :storage :omit-default t)
  (:collation-oid pg-column-collation-oid :collation-oid :omit-default t)
  (:missing-value pg-column-missing-value :missing-value :default +null+ :omit-default t
                                                         :optional-codec catalog-expression)
  (:dropped pg-column-dropped-p :dropped-p :omit-default t))

(defun catalog-vector-matches-sexp-p (objects saved match)
  (dotimes (i (length objects) (null saved))
    (unless (and (consp saved) (funcall match (aref objects i) (pop saved)))
      (return nil))))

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
  (:called pg-sequence-called-p :called-p)
  (:definition-revision pg-sequence-definition-revision :definition-revision :default 0 :omit-default t))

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

(define-catalog-codec (column-statistics nil column-statistics-matches-sexp-p) make-pg-column-statistics
  (:null-fraction pg-column-statistics-null-fraction :null-fraction)
  (:distinct-count pg-column-statistics-distinct-count :distinct-count)
  (:most-common-values pg-column-statistics-most-common-values :most-common-values
                       :optional-codec catalog-expression)
  (:histogram-bounds pg-column-statistics-histogram-bounds :histogram-bounds :omit-default t)
  (:correlation pg-column-statistics-correlation :correlation :omit-default t)
  (:page-extrema pg-column-statistics-page-extrema :page-extrema :omit-default t)
  (:gin-tokens pg-column-statistics-gin-token-frequencies :gin-token-frequencies :omit-default t))

(define-catalog-codec (table-statistics nil table-statistics-matches-sexp-p) make-pg-table-statistics
  (:row-count pg-table-statistics-row-count :row-count)
  (:sample-count pg-table-statistics-sample-count :sample-count)
  (:average-tuple-bytes pg-table-statistics-average-tuple-bytes :average-tuple-bytes :omit-default t)
  (:columns pg-table-statistics-columns :columns :vector-of column-statistics))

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
  (:validated pg-foreign-key-validated-p :validated-p)
  (:trigger-oids pg-foreign-key-trigger-oids :trigger-oids))

(define-catalog-codec (toast nil toast-matches-sexp-p) make-pg-toast
  (:oid pg-toast-oid :oid)
  (:relfilenode pg-toast-relfilenode :relfilenode)
  (:index-oid pg-toast-index-oid :index-oid)
  (:index-relfilenode pg-toast-index-relfilenode :index-relfilenode)
  (:relfrozenxid pg-toast-relfrozenxid :relfrozenxid)
  (:vacuum-page-estimate pg-toast-vacuum-page-estimate :vacuum-page-estimate :omit-default t
                                                                             :snapshot-copy #'copy-list))

(define-versioned-catalog-codec view-definition make-pg-view-definition
    1 "Unsupported view definition version ~S"
  (:query pg-view-definition-query :query
          :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp)
  (:source pg-view-definition-source :source)
  (:owner pg-view-definition-owner :owner :default "postgres")
  (:dependencies pg-view-definition-dependencies :dependencies)
  (:attribute-dependencies pg-view-definition-attribute-dependencies :attribute-dependencies)
  (:routine-dependencies pg-view-definition-routine-dependencies :routine-dependencies)
  (:sequence-dependencies pg-view-definition-sequence-dependencies :sequence-dependencies))

(define-catalog-codec (partition-bound nil partition-bound-matches-sexp-p) make-partition-bound
  (:parent partition-bound-parent-oid :parent-oid)
  (:attnum partition-bound-attnum :attnum)
  (:child partition-bound-oid :oid)
  (:name partition-bound-name :name)
  (:lower partition-bound-lower :lower)
  (:upper partition-bound-upper :upper)
  (:child-slots partition-bound-child-slots :child-slots :omit-default t
                                                         :encode (lambda (value) (coerce value 'list))
                                                         :decode (lambda (value) (when value (coerce value 'simple-vector)))))

(define-positional-catalog-snapshot (partitioning-to-sexp partitioning-matches-sexp-p)
    (descriptor old)
  ((partition-descriptor-parent-oid descriptor))
  ((partition-descriptor-attnum descriptor))
  ((partition-descriptor-type descriptor))
  ((partition-descriptor-generation descriptor))
  ((map 'list #'partition-bound-to-sexp (partition-descriptor-ranges descriptor))
   (catalog-vector-matches-sexp-p (partition-descriptor-ranges descriptor)
                                  old #'partition-bound-matches-sexp-p)))

(defun partitioning-from-sexp (sexp)
  (when sexp
    (destructuring-bind (oid attnum type generation ranges) sexp
      (build-range-descriptor oid attnum type generation
                              (mapcar #'partition-bound-from-sexp ranges)))))

(define-versioned-catalog-codec partition-maintenance-policy make-partition-maintenance-policy
    1 "Unsupported partition maintenance policy version ~s"
  (:parent-oid partition-maintenance-policy-parent-oid :parent-oid)
  (:key-type partition-maintenance-policy-key-type :key-type)
  (:origin partition-maintenance-policy-origin :origin)
  (:stride-kind partition-maintenance-policy-stride-kind :stride-kind)
  (:stride partition-maintenance-policy-stride :stride)
  (:horizon partition-maintenance-policy-horizon :horizon)
  (:retention-count partition-maintenance-policy-retention-count :retention-count)
  (:retention-action partition-maintenance-policy-retention-action :retention-action)
  (:automatic-p partition-maintenance-policy-automatic-p :automatic-p)
  (:enabled-p partition-maintenance-policy-enabled-p :enabled-p)
  (:revision partition-maintenance-policy-revision :revision))

(define-catalog-codec (class copy-pg-class class-matches-sexp-p) make-pg-class
  (:oid pg-class-oid :oid)
  (:row-type-oid pg-class-row-type-oid :row-type-oid :omit-default t)
  (:row-array-type-oid pg-class-row-array-type-oid :row-array-type-oid :omit-default t)
  (:row-array-name pg-class-row-array-name :row-array-name :omit-default t)
  (:name pg-class-name :name)
  (:relfilenode pg-class-relfilenode :relfilenode)
  (:partitioning pg-class-partitioning :partitioning :omit-default t :optional-codec partitioning)
  (:partition-maintenance-policy pg-class-partition-maintenance-policy
   :partition-maintenance-policy :omit-default t
                                 :encode #'partition-maintenance-policy-to-sexp
                                 :decode #'partition-maintenance-policy-from-sexp)
  (:partition-autoanalyze-pending-p pg-class-partition-autoanalyze-pending-p
   :partition-autoanalyze-pending-p :omit-default t)
  (:partition-has-children-hint pg-class-partition-has-children-hint
   :partition-has-children-hint :omit-default t)
  (:partition-bound pg-class-partition-bound :partition-bound :omit-default t :optional-codec partition-bound)
  (:heap-generation pg-class-heap-generation :heap-generation :default 0 :omit-default t)
  ;; Preserve the original serialized key for existing catalog images.
  (:reloptions-revision pg-class-definition-revision :definition-revision :default 0 :omit-default t)
  (:autovacuum-options pg-class-autovacuum-options :autovacuum-options :omit-default t
                                                                       :snapshot-copy #'copy-list)
  (:vacuum-page-estimate pg-class-vacuum-page-estimate :vacuum-page-estimate :omit-default t
                                                                             :snapshot-copy #'copy-list)
  (:view-definition pg-class-view-definition :view-definition :omit-default t
                                                              :encode #'view-definition-to-sexp :decode #'view-definition-from-sexp)
  (:relfrozenxid pg-class-relfrozenxid :relfrozenxid
                 :decode (lambda (xid)
                           (or xid (xid-epoch-start *next-xid*))))
  (:columns pg-class-columns :columns :snapshot-copy #'catalog-mutation-copy-columns :vector-of column)
  (:indexes pg-class-indexes :indexes :omit-default t :snapshot-copy #'copy-list)
  (:toast pg-class-toast :toast :omit-default t :snapshot-copy #'catalog-mutation-copy-toast :optional-codec toast)
  (:foreign-keys pg-class-foreign-keys :foreign-keys :omit-default t
                                                     :snapshot-copy #'copy-list
                                                     :encode (lambda (keys) (mapcar #'foreign-key-to-sexp keys))
                                                     :decode (lambda (keys) (mapcar #'foreign-key-from-sexp keys)))
  (:checks pg-class-checks :checks :omit-default t :snapshot-copy #'copy-tree :optional-codec catalog-expression)
  (:statistics pg-class-statistics :statistics :omit-default t :optional-codec table-statistics))

(define-catalog-codec (index copy-pg-index index-matches-sexp-p) make-pg-index
  (:oid pg-index-oid :oid)
  (:name pg-index-name :name)
  (:relfilenode pg-index-relfilenode :relfilenode)
  (:table-oid pg-index-table-oid :table-oid)
  (:method pg-index-method :method :default :btree :omit-default t)
  (:opclass pg-index-opclass :opclass :omit-default t)
  (:pages-per-range pg-index-pages-per-range :pages-per-range :omit-default t)
  (:partitioned pg-index-partitioned-p :partitioned-p :omit-default t)
  (:partition-has-children-hint pg-index-partition-has-children-hint
   :partition-has-children-hint :omit-default t)
  (:parent-index pg-index-parent-index-oid :parent-index-oid :omit-default t)
  (:columns pg-index-columns :columns :snapshot-copy #'copy-list)
  (:include-columns pg-index-include-columns :include-columns :omit-default t :snapshot-copy #'copy-list)
  (:leaf-format pg-index-leaf-format :leaf-format :omit-default t)
  (:key-names pg-index-key-names :key-names :omit-default t :snapshot-copy #'copy-list)
  (:expression-keys pg-index-expression-keys :expression-keys :omit-default t
                                                              :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp
                                                              :snapshot-copy #'copy-tree)
  (:predicate pg-index-predicate :predicate :omit-default t
                                            :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp
                                            :snapshot-copy #'copy-tree)
  (:referenced-columns pg-index-referenced-columns :referenced-columns :omit-default t
                                                                       :snapshot-copy #'copy-list)
  (:unique pg-index-unique-p :unique-p :omit-default t)
  (:primary pg-index-primary-p :primary-p :omit-default t)
  (:constraint pg-index-constraint-p :constraint-p :omit-default t)
  (:constraint-oid pg-index-constraint-oid :constraint-oid :omit-default t)
  (:nulls-not-distinct pg-index-nulls-not-distinct-p :nulls-not-distinct-p :omit-default t)
  (:valid pg-index-valid-p :valid-p :default t :omit-default t)
  ;; Only nondefault index build states need explicit flags in the image.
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
  (:result-row-type-oid pg-routine-result-row-type-oid :result-row-type-oid :omit-default t)
  (:result-fields pg-routine-result-fields :result-fields :omit-default t)
  (:language pg-routine-language :language)
  (:source pg-routine-source :source)
  (:sql-body pg-routine-sql-body :sql-body :omit-default t
                                           :encode #'sql-routine-body-to-sexp :decode #'sql-routine-body-from-sexp)
  (:owner pg-routine-owner :owner)
  (:description pg-routine-description :description :omit-default t)
  (:cost pg-routine-cost :cost :omit-default t
                               :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp)
  (:rows pg-routine-rows :rows :omit-default t
                               :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp)
  (:generation pg-routine-generation :generation :default 0)
  (:volatility pg-routine-volatility :volatility :default :volatile)
  (:parallel pg-routine-parallel :parallel :default :unsafe :omit-default t)
  (:leakproof pg-routine-leakproof-p :leakproof-p :omit-default t)
  (:strict pg-routine-strict-p :strict-p)
  (:returns-set pg-routine-returns-set-p :returns-set-p :omit-default t)
  (:procedure pg-routine-procedure-p :procedure-p :omit-default t)
  (:parameter-modes pg-routine-parameter-modes :parameter-modes :omit-default t))

(define-versioned-catalog-codec sql-routine-body make-pg-sql-routine-body
    1 "Unsupported SQL routine body version ~S"
  (:syntax pg-sql-routine-body-syntax :syntax
           :encode #'catalog-expression-to-sexp :decode #'catalog-expression-from-sexp)
  (:relation-dependencies pg-sql-routine-body-relation-dependencies :relation-dependencies
                          :encode #'copy-tree :decode #'copy-tree)
  (:attribute-dependencies pg-sql-routine-body-attribute-dependencies :attribute-dependencies
                           :encode #'copy-tree :decode #'copy-tree)
  (:routine-dependencies pg-sql-routine-body-routine-dependencies :routine-dependencies
                         :encode #'copy-tree :decode #'copy-tree)
  (:sequence-dependencies pg-sql-routine-body-sequence-dependencies :sequence-dependencies
                          :encode #'copy-tree :decode #'copy-tree))

(defun pg-routine-signature (routine)
  "Return the catalog key for a routine overload."
  (list (pg-routine-schema routine) (pg-routine-name routine)
        (pg-routine-argument-types routine)))

(defun catalog-acl-to-sexp (acl)
  "Serialize ACL entries in catalog order using role OIDs and privilege masks."
  (map 'list (lambda (item)
               (list (sql-aclitem-grantee item) (sql-aclitem-grantor item)
                     (sql-aclitem-privileges item) (sql-aclitem-grant-options item)))
       (sql-array-elements acl)))

(defun catalog-acl-from-sexp (encoded)
  "Restore an explicit ACL, including an empty ACL."
  (make-catalog-array
   :aclitem
   (loop for (grantee grantor privileges grant-options) in encoded
         collect (make-sql-aclitem :grantee grantee :grantor grantor
                                   :privileges privileges :grant-options grant-options))))

(defun catalog-hash-values-to-sexp (table encoder)
  (loop for value being the hash-values of table collect (funcall encoder value)))

(defun catalog-hash-alist-to-sexp (table &optional value-encoder)
  (loop for key being the hash-keys of table using (hash-value value)
        collect (cons key (if value-encoder (funcall value-encoder value) value))))

(defun catalog-load-hash-table (table entries decoder key-fn)
  (dolist (encoded entries)
    (let ((item (funcall decoder encoded)))
      (setf (gethash (funcall key-fn item) table) item))))

(defun database-to-sexp (db &optional (table-encoder #'class-to-sexp)
                              (index-encoder #'index-to-sexp))
  `(:name ,(database-name db)
    :oid ,(database-oid db)
    :tables ,(catalog-hash-values-to-sexp (database-tables db) table-encoder)
    :indexes ,(catalog-hash-values-to-sexp (database-indexes db) index-encoder)
    :sequences ,(catalog-hash-values-to-sexp (database-sequences db) #'sequence-to-sexp)
    :publications ,(catalog-hash-values-to-sexp (database-publications db) #'publication-to-sexp)
    ,@(when (plusp (hash-table-count (database-routines db)))
        (list :routines (catalog-hash-values-to-sexp (database-routines db) #'routine-to-sexp)))
    ,@(when (plusp (hash-table-count (database-language-acls db)))
        (list :language-acls
              (catalog-hash-alist-to-sexp (database-language-acls db) #'catalog-acl-to-sexp)))
    ,@(when (plusp (hash-table-count (database-native-routine-namespaces db)))
        (list :native-routine-namespaces
              (catalog-hash-alist-to-sexp (database-native-routine-namespaces db))))
    :applied-logical-event-ids
    ,(catalog-hash-alist-to-sexp (database-applied-logical-event-ids db))))

(defun database-from-sexp (s)
  (let ((db (make-database :name (getf s :name) :oid (getf s :oid))))
    (catalog-load-hash-table (database-tables db) (getf s :tables)
                             #'class-from-sexp #'pg-class-name)
    (catalog-load-hash-table (database-indexes db) (getf s :indexes)
                             #'index-from-sexp #'pg-index-name)
    (catalog-load-hash-table
     (database-sequences db) (getf s :sequences)
     (lambda (ss)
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
         sequence))
     #'pg-sequence-name)
    (catalog-load-hash-table (database-publications db) (getf s :publications)
                             #'publication-from-sexp #'pg-publication-name)
    (catalog-load-hash-table (database-routines db) (getf s :routines)
                             #'routine-from-sexp #'pg-routine-signature)
    (validate-restored-index-methods db)
    (validate-partition-catalog db :restoring t)
    (index-database-routines db)
    (dolist (entry (getf s :language-acls))
      (setf (gethash (car entry) (database-language-acls db))
            (catalog-acl-from-sexp (cdr entry))))
    (dolist (entry (getf s :native-routine-namespaces))
      (setf (gethash (car entry) (database-native-routine-namespaces db)) (cdr entry)))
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
               (:inherit (setf (pg-role-inherit-p candidate) value))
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
    (dolist (change changes)
      (destructuring-bind (name expected replacement) change
        (unless (eq expected (gethash name previous))
          (ereport "40001" "role ~s changed concurrently" name))
        (setf (gethash name next) replacement)))
    (let ((memberships (sql-role-memberships (loop for role being the hash-values of next collect role))))
      (dolist (change changes)
        (dolist (entry (pg-role-memberships (third change)))
          (when (sql-role-membership-p (second entry) (third entry) :member memberships)
            (ereport "40001" "role membership changed concurrently")))))
    next))

(defun catalog-bootstrap-role ()
  (make-pg-role :oid 10 :name "postgres" :login-p t :superuser-p t :replication-p t))

(defun catalog-role-by-name (name roles)
  (or (find name roles :key #'pg-role-name :test #'string=)
      (ereport "42704" "role \"~a\" does not exist" name)))

(defun replacement-role-membership (old role-id member options revoke-p)
  "Build the replacement row, preserving unmentioned grant options and its OID."
  (when (or (not revoke-p) (and old options))
    (list (if old (first old) (allocate-oid)) role-id (pg-role-oid member) +bootstrap-role-oid+
          (getf options :admin (fifth old))
          (getf options :inherit (if old (sixth old) (pg-role-inherit-p member)))
          (getf options :set (or (null old) (seventh old))))))

(defun stage-role-membership-change (backend ast)
  "Stage role memberships on cloned role records, publishing the statement as one change."
  (with-write-catalog-locks
    (let* ((roles (sql-visible-roles))
           (granted-roles (mapcar (lambda (name) (catalog-role-by-name name roles)) (getf ast :roles)))
           (members (mapcar (lambda (name) (catalog-role-by-name name roles)) (getf ast :members)))
           (changes (copy-tree (backend-role-changes backend)))
           (memberships (sql-role-memberships roles))
           (revoke-p (eq (getf ast :type) :revoke-role-membership))
           (unchanged nil))
      (dolist (member members)
        (let* ((name (pg-role-name member))
               (pending (assoc name changes :test #'string=))
               (candidate (copy-pg-role (if pending (third pending) member))))
          (when (and (< (pg-role-oid member) +first-normal-object-id+)
                     (/= (pg-role-oid member) +bootstrap-role-oid+))
            (ereport "0A000" "cannot change membership of a predefined role"))
          (dolist (granted granted-roles)
            (let* ((role-id (pg-role-oid granted))
                   (member-id (pg-role-oid member))
                   (old (find role-id (pg-role-memberships candidate) :key #'second)))
              (when (and (not revoke-p) (= role-id 6171))
                (ereport "0A000" "role \"pg_database_owner\" cannot have explicit members"))
              (unless (or revoke-p old)
                (when (or (= member-id role-id)
                          (sql-role-membership-p role-id member-id :member memberships))
                  (ereport "0LP01" "role \"~a\" is a member of role \"~a\""
                           (pg-role-name granted) name)))
              (let ((new (replacement-role-membership old role-id candidate (getf ast :options) revoke-p)))
                (cond
                  ((equal new old)
                   (when (or (not revoke-p) (null old))
                     (push (list name (pg-role-name granted)) unchanged)))
                  (t
                   (setf (pg-role-memberships candidate)
                         (remove old (pg-role-memberships candidate) :test #'eq)
                         memberships (remove old memberships :test #'eq))
                   (when new
                     (push new (pg-role-memberships candidate))
                     (push new memberships)))))))
          (unless (equal (pg-role-memberships candidate) (pg-role-memberships member))
            (if pending
                (setf (third pending) candidate)
                (push (list name (gethash name (catalog-roles *catalog*)) candidate) changes)))))
      (setf (backend-role-changes backend) changes)
      (nreverse unchanged))))

(defun stage-catalog-role-change (backend ast)
  "Prepare a role change visible only inside BACKEND's transaction."
  (let* ((specifier (getf ast :name))
         (name (if (eq specifier :session-role) (backend-startup-user backend) specifier))
         (options (getf ast :options))
         (create-p (eq (getf ast :type) :create-role)))
    (when (member (getf ast :type) '(:create-role :alter-role))
      (cond
        ((uiop:string-prefix-p "pg_" name)
         (ereport "42939" "role name \"~a\" is reserved" name :detail
                  (if create-p "Role names starting with \"pg_\" are reserved."
                      "Cannot alter reserved roles.")))
        ((or (string= name "none") (and create-p (string= name "public")))
         (ereport "42939" "role name \"~a\" is reserved" name))))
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
  (list* (pg-role-oid role) (pg-role-name role) (pg-role-login-p role)
         (pg-role-superuser-p role) (pg-role-replication-p role) (pg-role-verifier role)
         (pg-role-function-grants role) (pg-role-native-rewind-p role)
         (cond ((not (pg-role-inherit-p role)) (list (pg-role-memberships role) nil))
               ((pg-role-memberships role) (list (pg-role-memberships role))))))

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
    (:read-binary-file-all-missing "pg_read_binary_file" "text" "boolean")
    (:read-binary-file-off-len "pg_read_binary_file" "text" "bigint" "bigint")
    (:read-binary-file-range "pg_read_binary_file" "text" "bigint" "bigint" "boolean")))

(defun catalog-role-from-sexp (encoded)
  (destructuring-bind (oid name login-p superuser-p replication-p verifier
                       &optional grants native-rewind-p memberships (inherit-p t))
      encoded
    (unless (and (typep oid '(unsigned-byte 32)) (stringp name)
                 (typep login-p 'boolean) (typep superuser-p 'boolean)
                 (typep replication-p 'boolean) (typep native-rewind-p 'boolean)
                 (typep inherit-p 'boolean)
                 (<= 1 (length (string->bytes name)) 63) (not (find (code-char 0) name))
                 (if (string= name "postgres") (= oid 10) (>= oid +first-normal-object-id+)))
      (error "invalid role identity in catalog image"))
    (unless (and (list-length grants)
                 (every (lambda (grant) (assoc grant *rewind-function-grant-signatures*)) grants))
      (error "invalid role function grants in catalog image"))
    (unless (and (list-length memberships)
                 (every (lambda (entry)
                          (and (= (list-length entry) 7)
                               (every (lambda (value) (typep value '(unsigned-byte 32)))
                                      (subseq entry 0 4))
                               (= (third entry) oid)
                               (= (fourth entry) +bootstrap-role-oid+)
                               (every (lambda (value) (typep value 'boolean)) (nthcdr 4 entry))))
                        memberships))
      (error "invalid role memberships in catalog image"))
    (make-pg-role :oid oid :name name :login-p login-p :superuser-p superuser-p
                  :replication-p replication-p :verifier (catalog-role-verifier-from-sexp verifier)
                  :function-grants (copy-list grants) :native-rewind-p native-rewind-p
                  :memberships (copy-tree memberships) :inherit-p inherit-p)))

(defun catalog-decode-roles (entries)
  (let ((roles (make-hash-table :test #'equal))
        (oids (make-hash-table :test #'eql)))
    (dolist (entry entries roles)
      (let ((role (catalog-role-from-sexp entry)))
        (when (or (gethash (pg-role-name role) roles) (gethash (pg-role-oid role) oids))
          (error "duplicate role identity in catalog image"))
        (setf (gethash (pg-role-name role) roles) role
              (gethash (pg-role-oid role) oids) t)))))

(defun catalog-to-sexp (cat &optional view (table-encoder #'class-to-sexp)
                              (index-encoder #'index-to-sexp))
  `(:cluster-identity ,(catalog-cluster-identity cat)
    :next-oid ,(catalog-next-oid cat)
    :databases ,(loop for db being the hash-values of (catalog-databases cat)
                      collect (database-to-sexp
                               (if (and view (eql (database-oid db) (database-oid view))) view db)
                               table-encoder index-encoder))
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
