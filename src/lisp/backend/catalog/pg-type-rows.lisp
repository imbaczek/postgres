;;;; Collations, composite row types and pg_type projection.

(in-package #:pg)

(defconstant +sql-default-collation-oid+ 100)
(defconstant +sql-c-collation-oid+ 950)

(defconstant +sql-posix-collation-oid+ 951)

(defparameter +sql-supported-collations+
  (list (list +sql-default-collation-oid+ "default" #\d +null+ -1 "database's default collation")
        (list +sql-c-collation-oid+ "C" #\c "C" -1 "standard C collation")
        (list +sql-posix-collation-oid+ "POSIX" #\c "POSIX" -1 "standard POSIX collation")
        (list 962 "ucs_basic" #\b "C" 6 "sorts by Unicode code point, C character semantics")))

(defun sql-collation-rows ()
  "Project fixed C-semantics collations for the UTF-8 server."
  (loop for (oid name provider locale encoding) in +sql-supported-collations+
        for builtin-p = (char= provider #\b)
        for libc-locale = (if builtin-p +null+ locale)
        collect (vector oid name 11 (char-code provider) t encoding +bootstrap-role-oid+
                        libc-locale libc-locale (if builtin-p locale +null+)
                        +null+ (if builtin-p "1" +null+))))

(defun resolve-sql-collation (name schema &optional missing-ok)
  "Resolve a collation from the projected pg_catalog namespace."
  (or (when (or (null schema) (string= schema "pg_catalog"))
        (first (find name +sql-supported-collations+ :key #'second :test #'string=)))
      (unless missing-ok
        (ereport "42704" "collation ~a does not exist" name))))

(defun sql-regcollation-input (text)
  "Read a registered collation name or numeric OID."
  (cond ((string= text "-") 0)
        ((and (plusp (length text)) (every (lambda (c) (find c "0123456789")) text))
         (sql-oid-input text))
        (t
         (flet ((invalid () (ereport "42602" "invalid name syntax")))
           (let ((parts (mapcar #'sql-name-input
                                (or (split-sql-identifier-list text #\. #'invalid) (invalid)))))
             (multiple-value-bind (name schemas) (sql-reg-routine-name parts)
               (or (some (lambda (schema) (resolve-sql-collation name schema t)) schemas)
                   (ereport "42704" "collation \"~{~a~^.~}\" for encoding \"UTF8\" does not exist"
                            parts))))))))

(defun sql-collation-display-name (oid)
  "Return the SQL identifier for a supported input collation."
  (let ((entry (find oid +sql-supported-collations+ :key #'first :test #'=)))
    (if entry (catalog-display-identifier (second entry)) +null+)))

(defun sql-regcollation-output (oid)
  (if (zerop oid)
      "-"
      (let ((name (sql-collation-display-name oid)))
        (if (eq name +null+) (format nil "~d" oid) name))))

(defun sql-collation-is-visible (oid)
  "Report whether a projected collation can resolve unqualified in the UTF-8 database."
  (if (find oid +sql-supported-collations+ :key #'first :test #'=) t +null+))

(defun sql-type-collation-oid (type)
  (case (or (sql-array-element-type type) type)
    (:name +sql-c-collation-oid+)
    ((:text :varchar :pg-node-tree) +sql-default-collation-oid+)
    (otherwise 0)))

(defun sql-column-collation-oid (column)
  "Return the explicit collation or the column type default."
  (or (pg-column-collation-oid column)
      (sql-type-collation-oid (pg-column-type column))))

(defun trigram-column-collation-p (column)
  (member (sql-column-collation-oid column)
          (list +sql-default-collation-oid+ +sql-c-collation-oid+ +sql-posix-collation-oid+)))

(defun sql-type-is-visible (oid)
  "Report whether the effective path resolves the type's catalog name to OID."
  (let* ((type (sql-type-from-oid oid))
         (name (or (when type (sql-type-catalog-name type))
                   (third (find oid +sql-catalog-pseudotypes+ :key #'second :test #'=)))))
    (unless name
      (multiple-value-bind (domain array-p) (information-domain-by-oid oid)
        (when domain
          (setf name (if array-p (concatenate 'string "_" (second domain)) (second domain))))))
    (unless name
      (multiple-value-bind (relation array-p)
          (when *backend* (sql-composite-row-type-by-oid oid t))
        (when relation
          (setf name (if array-p (pg-class-row-array-name relation) (pg-class-name relation))))))
    (if name (eql oid (sql-visible-type-name-oid name nil))
        +null+)))

(defun call-with-type-catalog-read-lock (function)
  "Read type metadata both during locked analysis and during execution."
  (declare (dynamic-extent function))
  (with-write-lock-if-needed
    (funcall function)))

(defun sql-composite-row-type-by-oid (oid &optional include-arrays-p)
  "Find the visible relation for OID and return a second value for array types."
  (call-with-type-catalog-read-lock
   (lambda ()
     (catalog-map-visible-relations
      (lambda (name table)
        (declare (ignore name))
        (cond ((eql oid (pg-class-row-type-oid table))
               (return-from sql-composite-row-type-by-oid table))
              ((and include-arrays-p (eql oid (pg-class-row-array-type-oid table)))
               (return-from sql-composite-row-type-by-oid (values table t)))))
      (current-database) :table)))
  nil)

(defun sql-catalog-type-name-oid (name)
  (second (or (find name +sql-catalog-pseudotypes+ :test #'equal :key #'third)
              (find name +sql-expression-types+ :test #'equal
                                                :key (lambda (entry) (sql-type-catalog-name (first entry)))))))

(defun sql-visible-type-name-oid (name schema &optional array-syntax-p)
  "Resolve the first matching catalog type and then apply any array suffix."
  (dolist (namespace (if schema (list schema) (effective-sql-search-path)))
    (cond
      ((equal namespace "pg_catalog")
       (let ((oid (sql-catalog-type-name-oid name)))
         (when oid
           (return (if array-syntax-p
                       (let* ((type (sql-type-from-oid oid))
                              (array (and type (sql-array-type type))))
                         (when array (type-oid array)))
                       oid)))))
      ((equal namespace "information_schema")
       (let ((oid (information-domain-type-oid name array-syntax-p)))
         (when oid (return oid))))
      ((and *backend* (equal namespace "public"))
       (multiple-value-bind (oid found-p)
           (call-with-type-catalog-read-lock
            (lambda ()
              (let ((relation (lookup-table-by-name name)))
                (cond ((and relation (pg-class-row-type-oid relation))
                       (values (if array-syntax-p (pg-class-row-array-type-oid relation)
                                   (pg-class-row-type-oid relation)) t))
                      ((not array-syntax-p)
                       (let ((owner (catalog-row-array-relation (current-database) name)))
                         (when owner (values (pg-class-row-array-type-oid owner) t))))))))
         (when found-p (return oid)))))))

(defun resolve-named-row-type (type)
  "Resolve raw type syntax at analysis time, after earlier statements have run."
  (destructuring-bind (tag name schema &optional bound-oid) type
    (declare (ignore tag))
    (let ((oid (or bound-oid (sql-visible-type-name-oid name schema))))
      (unless (and oid (sql-composite-row-type-by-oid oid))
        (when (and schema (not (find schema (sql-namespace-rows)
                                     :key (lambda (row) (aref row 1)) :test #'string=)))
          (ereport "3F000" "schema ~s does not exist" schema))
        (ereport "42704" "type \"~@[~a.~]~a\" does not exist" schema name))
      oid)))

(defun named-row-fields (oid)
  "Build compact SQL record fields from the current descriptor, skipping physical holes."
  (let ((table (or (sql-composite-row-type-by-oid oid)
                   (ereport "42704" "type with OID ~d does not exist" oid))))
    (loop for column across (pg-class-columns table)
          unless (pg-column-dropped-p column)
            collect (list (pg-column-name column) (pg-column-type column) (pg-column-typmod column)))))

(defun routine-result-fields (routine)
  "Only OUT and TABLE fields belong to the signature. Named row layouts can change."
  (let ((oid (pg-routine-result-row-type-oid routine)))
    (if oid (named-row-fields oid) (pg-routine-result-fields routine))))

(defun sql-named-row-type-output (oid)
  (multiple-value-bind (relation array-p)
      (when (and *backend* (not (sql-type-from-oid oid)))
        (sql-composite-row-type-by-oid oid t))
    (when relation
      (let* ((name (pg-class-name relation))
             (qualified (catalog-display-identifier name))
             (visible-p (eql (pg-class-row-type-oid relation) (sql-visible-type-name-oid name nil))))
        (concatenate 'string (if visible-p "" "public.") qualified (if array-p "[]" ""))))))

(defun sql-named-type-output (oid)
  "Render catalog domains and composite types with search-path qualification."
  (unless (sql-type-from-oid oid)
    (multiple-value-bind (domain array-p) (information-domain-by-oid oid)
      (if domain
          (let ((name (second domain)))
            (concatenate 'string (if (eql (first domain) (sql-visible-type-name-oid name nil))
                                     "" "information_schema.")
                         name (if array-p "[]" "")))
          (sql-named-row-type-output oid)))))

(defun sql-type-row (oid name namespace length align storage collation category kind
                     &key (relation 0) (element 0) (array 0) (owner +bootstrap-role-oid+)
                       preferred-p (base 0) (typmod -1))
  "Keep catalog layout identical across scalar, composite, domain and array types."
  (vector oid name namespace length (char-code align) (char-code storage) collation
          relation element array owner +null+ (char-code category) preferred-p
          (char-code kind) nil base typmod
          ;; All installed element types use pg_type.h's default delimiter.
          (char-code #\,)))

(defun information-domain-type-rows ()
  (let ((schema (sql-namespace-oid "information_schema")))
    (loop for (oid name type typmod array) in +information-schema-domains+
          for collation = (sql-system-field-collation-oid type)
          collect (sql-type-row oid name schema (sql-expression-type-length type)
                                (sql-type-alignment-code type) (sql-type-storage-code type)
                                collation (sql-type-catalog-category type) #\d
                                :array array :base (type-oid type) :typmod typmod)
          collect (sql-type-row array (concatenate 'string "_" name) schema -1
                                (sql-type-alignment-code (sql-array-type type))
                                #\x collation #\A #\b :element oid))))

(defun sql-composite-type-rows ()
  "Snapshot the table and view row types visible to the current transaction."
  (with-write-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (let ((oid (pg-class-row-type-oid table))
               (array-oid (pg-class-row-array-type-oid table))
               (array-name (pg-class-row-array-name table)))
           (when oid
             (push (sql-type-row oid name 2200 -1 #\d #\x 0 #\C #\c :relation (pg-class-oid table)
                                                                    :array (or array-oid 0) :owner (pg-class-owner table)) rows))
           (when (and oid array-oid array-name)
             (push (sql-type-row array-oid array-name 2200 -1 #\d #\x 0 #\A #\b
                                 :element oid :owner (pg-class-owner table)) rows))))
       (current-database) :table)
      (sort rows #'< :key (lambda (row) (aref row 0))))))

(defun sql-type-rows ()
  "Expose expression types, native pseudotypes, domains and row types."
  (nconc
   (loop for (type oid length array-element) in +sql-expression-types+
         for element = (or array-element (case type (:int2vector :int2) (:oidvector :oid)
                                               (:name :char)))
         for array = (sql-array-type type)
         collect (sql-type-row oid (sql-type-catalog-name type) 11 length
                               (sql-type-alignment-code type) (sql-type-storage-code type)
                               (sql-type-collation-oid type) (sql-type-catalog-category type)
                               (if (member type '(:record :record-array :cstring :void)) #\p #\b)
                               :element (if element (type-oid element) 0)
                               :array (if array (type-oid array) 0)
                               :preferred-p (sql-type-catalog-preferred-p type)))
   (loop for (type oid name length alignment storage) in +sql-catalog-pseudotypes+
         collect (sql-type-row oid name 11 length alignment storage 0 (sql-type-catalog-category type)
                               #\p :preferred-p (sql-type-catalog-preferred-p type)))
   (information-domain-type-rows)
   (when *backend* (sql-composite-type-rows))))

(defun sql-system-field-collation-oid (type)
  "Bootstrap catalog fields use C for every collatable type."
  (if (zerop (sql-type-collation-oid type)) 0 +sql-c-collation-oid+))

(defun sql-descriptor-column-collation (descriptor type)
  "Bootstrap fields and information_schema identifier and character
domains use C. Ordinary virtual views use their result types' defaults."
  (if (or (char= (sql-system-relation-descriptor-kind descriptor) #\r)
          (equal (sql-system-relation-descriptor-schema descriptor) "information_schema"))
      (sql-system-field-collation-oid type)
      (sql-type-collation-oid type)))
