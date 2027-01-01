;;;; Column and array element metadata from the SQL-visible catalog.

(in-package #:pg)

(defun information-character-lengths (type typmod)
  "Use the UTF-8 maximum of four octets and PostgreSQL's unbounded text limit."
  (let ((maximum (when (>= typmod 0)
                   (case type
                     (:varchar (sql-varchar-typmod-length typmod))
                     ((:bit :varbit) typmod)))))
    (values (or maximum +null+)
            (if (member type '(:varchar :text))
                (if maximum (* 4 maximum) (ash 1 30))
                +null+))))

(defun information-number-precision (type typmod)
  "Return precision, radix and scale as exposed by the _pg_numeric_* views."
  (case type
    ((:int2 :int4 :int8) (values (* 8 (sql-integer-byte-width type)) 2 0))
    (:float4 (values 24 2 +null+))
    (:float8 (values 53 2 +null+))
    (:numeric
     (if (minusp typmod)
         (values +null+ 10 +null+)
         ;; information_schema.sql uses the low 16 bits even for negative
         ;; scales. The numeric arithmetic decoder instead sign-extends 11.
         (values (sql-numeric-typmod-components typmod) 10 (ldb (byte 16 0) (- typmod 4)))))
    (otherwise (values +null+ +null+ +null+))))

(defun information-time-precision (type typmod)
  (case type
    (:date 0)
    ((:time :timetz :timestamp :timestamptz) (if (minusp typmod) 6 typmod))
    (:interval
     (let ((precision (nth-value 1 (sql-interval-typmod-components typmod))))
       (if (= precision #xffff) 6 precision)))
    (otherwise +null+)))

(defun information-interval-type (type typmod)
  (when (and (eq type :interval) (>= typmod 0))
    (let ((suffix (sql-interval-typmod-sql typmod)))
      (when (and (plusp (length suffix)) (char= (char suffix 0) #\Space))
        (string-upcase (subseq suffix 1))))))

(defun information-collation (database oid)
  "Omit the database default. Return the raw collation name, without identifier quotes."
  (let ((name (unless (or (zerop oid) (= oid +sql-default-collation-oid+))
                (second (assoc oid +sql-supported-collations+)))))
    (if name
        (values database "pg_catalog" name)
        (values +null+ +null+ +null+))))

(defun information-column-row (database schema table column position type typmod not-null default collation writable)
  "Project a physical attribute number even if DROP COLUMN left a gap."
  (let* ((typmod (or typmod -1))
         (domain (and (equal schema "information_schema") (second (information-field-domain type typmod)))))
    (multiple-value-bind (chars octets) (information-character-lengths type typmod)
      (multiple-value-bind (precision radix scale) (information-number-precision type typmod)
        (multiple-value-bind (catalog namespace name) (information-collation database collation)
          (vector database schema table column position (or default +null+)
                  (information-yes-no (not not-null))
                  (if (sql-array-argument-element-type type) "ARRAY" (sql-format-type-name type +null+))
                  chars octets precision radix scale (information-time-precision type typmod)
                  (or (information-interval-type type typmod) +null+) +null+
                  +null+ +null+ +null+ catalog namespace name
                  (if domain database +null+) (if domain schema +null+) (or domain +null+)
                  database "pg_catalog" (sql-type-catalog-name type)
                  +null+ +null+ +null+ +null+ (write-to-string position)
                  "NO" "NO" +null+ +null+ +null+ +null+ +null+ "NO"
                  "NEVER" +null+ (information-yes-no writable)))))))

(defun information-domains-rows ()
  "Describe the installed SQL-standard domains. This is metadata only.
No domain creation or general domain assignment coercion is implied."
  (loop with db = (sql-current-database)
        for (nil name type typmod) in +information-schema-domains+
        collect
        (multiple-value-bind (chars octets) (information-character-lengths type typmod)
          (multiple-value-bind (precision radix scale) (information-number-precision type typmod)
            (multiple-value-bind (catalog namespace collation)
                (information-collation db (sql-system-field-collation-oid type))
              (vector db "information_schema" name (sql-format-type-name type +null+)
                      chars octets +null+ +null+ +null+ catalog namespace collation
                      precision radix scale (information-time-precision type typmod)
                      +null+ +null+ (if (eq type :timestamptz) "CURRENT_TIMESTAMP(2)" +null+)
                      db "pg_catalog" (sql-type-catalog-name type)
                      +null+ +null+ +null+ +null+ "1"))))))

(defun information-element-row (database schema table position element collation)
  "Tie an array element to its column using the same DTD identifier.
The element_types view does not propagate column length and precision."
  (multiple-value-bind (catalog namespace name) (information-collation database collation)
    (vector database schema table "TABLE" (write-to-string position)
            (sql-format-type-name element +null+)
            +null+ +null+ +null+ +null+ +null+ catalog namespace name
            +null+ +null+ +null+ +null+ +null+ +null+
            database "pg_catalog" (sql-type-catalog-name element)
            +null+ +null+ +null+ +null+ (format nil "a~d" position))))

(defun information-column-default (column table)
  "Deparse the cooked expression with catalog casts and current object
names. Replay SQL must instead preserve unambiguous original types. Like
PostgreSQL, suppress a plain DEFAULT NULL without folding expressions."
  (let* ((expression (pg-column-default-expression column))
         (value (if (eq (first expression) :assignment) (second expression) expression)))
    (cond ((null expression) (catalog-column-default-display-sql column))
          ((and (eq (first value) :const) (eq (second value) +null+)) nil)
          (t (catalog-display-expression-sql expression table nil)))))

(defun information-attribute-rows (elements-p schema relation)
  "Read the transaction overlay once. Static catalog descriptions need
no table locks. Only the columns view deparses stored defaults."
  (let ((database (sql-current-database)) (rows nil))
    (flet ((add (schema name column position type typmod not-null default collation writable)
             (if elements-p
                 (let ((element (sql-array-argument-element-type type)))
                   (when element
                     (push (information-element-row database schema name position element collation) rows)))
                 (push (information-column-row database schema name column position type typmod
                                               not-null default collation writable)
                       rows))))
      (map-information-relations
       schema relation +information-column-rights+
       (lambda (name table access)
         (declare (ignore access))
         (loop with writable = (not (pg-class-view-definition table))
               for column across (pg-class-columns table)
               unless (pg-column-dropped-p column)
                 do (add "public" name (pg-column-name column) (pg-column-attnum column)
                         (pg-column-type column) (pg-column-typmod column)
                         (and writable (pg-column-notnull column))
                         (unless elements-p (information-column-default column table))
                         (sql-column-collation-oid column) writable)))
       (lambda (entry)
         (loop for (column type not-null position typmod) in (sql-system-relation-descriptor-fields entry)
               do (add (sql-system-relation-descriptor-schema entry)
                       (sql-system-relation-descriptor-name entry) column position type typmod not-null nil
                       (sql-descriptor-column-collation entry type) nil)))))
    rows))

(defun information-columns-rows (&optional schema relation)
  (information-attribute-rows nil schema relation))

(defun information-element-types-rows (&optional schema relation)
  (information-attribute-rows t schema relation))
