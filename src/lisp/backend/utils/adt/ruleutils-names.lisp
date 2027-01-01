;;;; Identifier and literal quoting and display names for catalog types.

(in-package #:pg)

(defun catalog-sql-quote-ident (name)
  (with-output-to-string (stream)
    (write-char #\" stream)
    (loop for char across name
          do (when (char= char #\") (write-char #\" stream))
             (write-char char stream))
    (write-char #\" stream)))

(defparameter +sql-keywords-needing-identifier-quotes+
  (let ((keywords (make-hash-table :test #'equal)))
    (dolist (name '("all" "analyse" "analyze" "and" "any" "array" "as" "asc"
                    "asymmetric" "both" "case" "cast" "check" "collate" "column" "constraint"
                    "create" "current_catalog" "current_date" "current_role" "current_time" "current_timestamp" "current_user" "default"
                    "deferrable" "desc" "distinct" "do" "else" "end" "except" "false"
                    "fetch" "for" "foreign" "from" "grant" "group" "having" "in"
                    "initially" "intersect" "into" "lateral" "leading" "limit" "localtime" "localtimestamp"
                    "not" "null" "offset" "on" "only" "or" "order" "placing"
                    "primary" "references" "returning" "select" "session_user" "some" "symmetric" "system_user"
                    "table" "then" "to" "trailing" "true" "union" "unique" "user"
                    "using" "variadic" "when" "where" "window" "with"))
      (setf (gethash name keywords) :reserved))
    (dolist (name '("authorization" "binary" "collation" "concurrently" "cross" "current_schema" "freeze" "full"
                    "ilike" "inner" "is" "isnull" "join" "left" "like" "natural"
                    "notnull" "outer" "overlaps" "right" "similar" "tablesample" "verbose"))
      (setf (gethash name keywords) :type-function))
    (dolist (name '("between" "bigint" "bit" "boolean" "char" "character" "coalesce" "dec"
                    "decimal" "exists" "extract" "float" "greatest" "grouping" "inout" "int"
                    "integer" "interval" "json" "json_array" "json_arrayagg" "json_exists" "json_object" "json_objectagg"
                    "json_query" "json_scalar" "json_serialize" "json_table" "json_value" "least" "merge_action" "national"
                    "nchar" "none" "normalize" "nullif" "numeric" "out" "overlay" "position"
                    "precision" "real" "row" "setof" "smallint" "substring" "time" "timestamp"
                    "treat" "trim" "values" "varchar" "xmlattributes" "xmlconcat" "xmlelement" "xmlexists"
                    "xmlforest" "xmlnamespaces" "xmlparse" "xmlpi" "xmlroot" "xmlserialize" "xmltable"))
      (setf (gethash name keywords) :column))
    keywords)
  "Non-unreserved keywords from parser/kwlist.h. SQL display quotes every
entry. The ColId grammar also admits unquoted column-name keywords.")

(defun catalog-display-identifier (name)
  "Render an identifier with PostgreSQL's minimal quoting rules."
  (if (and (plusp (length name))
           (find (char name 0) "abcdefghijklmnopqrstuvwxyz_")
           (every (lambda (character) (find character "abcdefghijklmnopqrstuvwxyz_0123456789")) name)
           (not (gethash name +sql-keywords-needing-identifier-quotes+)))
      name
      (catalog-sql-quote-ident name)))

(defun catalog-sql-literal (value)
  (with-output-to-string (stream)
    (write-char #\' stream)
    (loop for char across value
          do (when (char= char #\') (write-char #\' stream))
             (write-char char stream))
    (write-char #\' stream)))

(defun catalog-expression-type-sql (type typmod)
  "Render an expression type and its effective typmod for canonical replay."
  (case type
    (:date "date") (:time (if (minusp typmod) "time" (format nil "time(~d)" typmod)))
    (:timetz (format nil "time~a with time zone" (if (minusp typmod) "" (format nil "(~d)" typmod))))
    ((:timestamp :timestamptz)
     (format nil "timestamp~a~a" (if (minusp typmod) "" (format nil "(~d)" typmod))
             (if (eq type :timestamptz) " with time zone" "")))
    (:interval
     (multiple-value-bind (range precision) (sql-interval-typmod-components typmod)
       (if (and (not (minusp typmod)) (/= precision #xffff)
                (/= range #x7fff) (not (logbitp 12 range)))
           (format nil "\"interval\"(~d,~d)" range precision)
           (format nil "interval~a" (sql-interval-typmod-sql typmod)))))
    (:numeric (if (< typmod 4) "numeric"
                  (multiple-value-bind (precision scale) (sql-numeric-typmod-components typmod)
                    (format nil "numeric(~d,~d)" precision scale))))
    (:varchar (let ((length (sql-varchar-typmod-length typmod)))
                (if length (format nil "varchar(~d)" length) "varchar")))
    ((:varchar-array :bit-array :varbit-array :date-array :time-array :timetz-array :timestamp-array
                     :timestamptz-array :interval-array)
     (concatenate 'string (catalog-expression-type-sql (sql-array-element-type type) typmod) "[]"))
    (:bit (if (minusp typmod) "\"bit\"" (format nil "bit(~d)" typmod)))
    (:varbit (if (minusp typmod) "bit varying" (format nil "bit varying(~d)" typmod)))
    ((:int2 :int4 :int8 :float4 :float8 :bool :uuid :inet :text :json :jsonb :bytea :name
            :oid :oid-array :oid8 :regclass :regcollation :regcollation-array :pg-lsn :pg-lsn-array :xid :xid-array :xid8 :char :int2vector :text-array :name-array :bytea-array :json-array :jsonb-array :inet-array
      :bool-array :int2-array :int4-array :int8-array :uuid-array :xid8-array :oid8-array)
     (sql-type-display-name type))
    (otherwise (ereport "0A000" "cannot serialize stored expression type ~a" type))))

(defparameter +sql-catalog-pseudotypes+
  '((:unknown 705 "unknown" -2 #\c #\p)
    (:variadic-any 2276 "any" 4 #\i #\p)
    (:anyarray 2277 "anyarray" -1 #\d #\x)
    (:anyelement 2283 "anyelement" 4 #\i #\p)
    (:anynonarray 2776 "anynonarray" 4 #\i #\p)
    (:anycompatible 5077 "anycompatible" 4 #\i #\p)
    (:anycompatiblearray 5078 "anycompatiblearray" -1 #\d #\x)
    (:trigger 2279 "trigger" 4 #\i #\p)
    (:language-handler 2280 "language_handler" 4 #\i #\p)
    (:internal 2281 "internal" 8 #\d #\p)
    (:table-am-handler 269 "table_am_handler" 4 #\i #\p)
    (:index-am-handler 325 "index_am_handler" 4 #\i #\p))
  "Catalog identities for pseudotypes used in native signatures and index storage.")

(defun sql-type-catalog-category (type)
  "Return the pg_type.dat category for a supported type or signature type."
  (case type
    ((:int2vector :oidvector) #\A)
    (:bool #\B)
    ((:date :time :timetz :timestamp :timestamptz) #\D)
    (:inet #\I)
    ((:int2 :int4 :int8 :oid :oid8 :float4 :float8 :numeric) #\N)
    ((:any :variadic-any :anyarray :anyelement :anynonarray :anycompatible
      :anycompatiblearray :cstring :internal :trigger :language-handler :record :record-array
           :void :table-am-handler :index-am-handler) #\P)
    ((:name :text :varchar) #\S)
    (:interval #\T)
    ((:bit :varbit) #\V)
    (:unknown #\X)
    ((:char :pg-node-tree) #\Z)
    (otherwise
     (cond ((sql-array-element-type type) #\A)
           ((pg.sql-types::sql-oid-alias-type-p type) #\N)
           (t #\U)))))

(defun sql-type-catalog-preferred-p (type)
  "Return the pg_type.dat preference flag used within a type category."
  (case type
    ((:bool :text :oid :float8 :inet :timestamptz :interval :varbit) t)
    (otherwise nil)))

(defun sql-format-type-name (type typmod)
  "Render a supported type for inspection, using PostgreSQL's display spelling."
  (let ((element (sql-array-element-type type))
        (modified-p (and (integerp typmod) (>= typmod 0))))
    (cond
      (element (concatenate 'string (sql-format-type-name element typmod) "[]"))
      ((member type '(:any :variadic-any)) "\"any\"")
      ((third (assoc type +sql-catalog-pseudotypes+)))
      ((eq type :xid) "xid")
      ((eq type :bit)
       (cond (modified-p (format nil "bit(~d)" typmod))
             ((eq typmod +null+) "bit")
             (t "\"bit\"")))
      ((not modified-p) (sql-type-display-name type))
      ((eq type :varbit) (format nil "bit varying(~d)" typmod))
      ((eq type :varchar)
       (let ((length (sql-varchar-typmod-length typmod)))
         (if length (format nil "character varying(~d)" length) "character varying")))
      ((eq type :interval) (format nil "interval~a" (sql-interval-typmod-sql typmod)))
      ((eq type :numeric) (catalog-expression-type-sql type typmod))
      ((member type '(:time :timetz :timestamp :timestamptz))
       (format nil "~a(~d) ~a time zone"
               (if (member type '(:time :timetz)) "time" "timestamp")
               typmod (if (member type '(:timetz :timestamptz)) "with" "without")))
      (t (sql-type-display-name type)))))

(defun sql-catalog-pseudotype-display-name (oid)
  (let ((entry (find oid +sql-catalog-pseudotypes+ :key #'second)))
    (when entry (sql-format-type-name (first entry) +null+))))

(defun sql-format-type (oid typmod)
  (cond ((eq oid +null+) +null+)
        ((zerop oid) "-")
        (t (let ((type (or (sql-type-from-oid oid)
                           (first (find oid +sql-catalog-pseudotypes+ :key #'second)))))
             (if type (sql-format-type-name type typmod) (or (sql-named-type-output oid) "???"))))))
