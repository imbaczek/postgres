;;;; catalog-index.lisp -- Catalog relation lookup and index definitions.

(in-package #:pg)

(defun find-column (class name)
  (loop for col across (pg-class-columns class)
        when (and (not (pg-column-dropped-p col)) (string= (pg-column-name col) name))
          return col))

(defun resolve-column-or-error (table name)
  (let ((col (find-column table name)))
    (unless col
      (ereport "42703" "column \"~a\" does not exist" name))
    col))

(defun resolve-attnums (table names)
  (mapcar (lambda (n)
            (pg-column-attnum (resolve-column-or-error table n)))
          names))

(defun find-index-by-oid (oid &optional db)
  (let ((transaction (and (null db) (backend-catalog-transaction *backend*))))
    (if transaction
        (catalog-transaction-find-by-oid transaction :index oid)
        (loop for idx being the hash-values of (database-indexes (or db (current-database)))
              when (= (pg-index-oid idx) oid)
                return idx))))

(defun find-table-by-oid (oid)
  (let ((transaction (backend-catalog-transaction *backend*)))
    (if transaction
        (catalog-transaction-find-by-oid transaction :table oid)
        (loop for table being the hash-values of (database-tables (current-database))
              when (= (pg-class-oid table) oid)
                return table))))

(defun table-indexes (class &optional db predicate)
  (let ((transaction (and *backend* (null db) (backend-catalog-transaction *backend*))))
    (if transaction
        (catalog-transaction-table-indexes transaction class predicate)
        (loop for oid in (pg-class-indexes class)
              for idx = (find-index-by-oid oid db)
              when (and idx (or (null predicate) (funcall predicate idx)))
                collect idx))))

(defun ready-unique-indexes (class)
  (table-indexes class nil (lambda (index)
                             (and (pg-index-ready-p index) (pg-index-unique-p index)))))

(defun index-has-expressions-p (index)
  (or (pg-index-predicate index) (pg-index-expression-keys index)))

(defun usable-plain-index-p (index)
  "Is this a live, ready and valid index on unmodified columns without a predicate?"
  (and (pg-index-live-p index)
       (pg-index-ready-p index)
       (pg-index-valid-p index)
       (not (index-has-expressions-p index))))

(defun usable-plain-unique-index-p (index)
  "True when an equality probe covers the whole column key, including during index DDL."
  (and (pg-index-unique-p index) (usable-plain-index-p index)))

(defun index-key-specifications (index)
  "Return plain attribute numbers and analyzed expressions in B-tree order."
  (or (pg-index-expression-keys index) (pg-index-columns index)))

(defun index-attribute-specifications (index)
  "All index attributes in physical order. Only INDEX-KEY-SPECIFICATIONS
participate in comparisons, uniqueness checks and replica identity."
  (append (index-key-specifications index) (pg-index-include-columns index)))

(declaim (inline index-build-input-columns))

(defun index-build-input-columns (index)
  "All one-based heap inputs. Keep the separately recorded expression
dependencies independent of INCLUDE for ALTER COLUMN TYPE."
  (let ((keys (or (pg-index-referenced-columns index) (pg-index-columns index)))
        (include (pg-index-include-columns index)))
    (if include (append keys include) keys)))

(defun index-leaf-format (table keys include)
  "The tagged key can return lossless scalar representations. A key
that normalizes values, such as numeric, needs additional typed data.
Expression indexes can store included values but cannot supply a scan."
  (let ((columns (pg-class-columns table)))
    (flet ((type-at (attnum) (pg-column-type (aref columns (1- attnum)))))
      (cond ((and keys (null include)
                  (every (lambda (attnum) (btree-return-key-layout (type-at attnum))) keys))
             :key-v1)
            ((and (or keys include)
                  (every (lambda (attnum)
                           (or (column-fixed-size (aref columns (1- attnum)))
                               (member (type-at attnum) '(:text :varchar :bytea :numeric))))
                         (append keys include)))
             :tuple-v1)
            (include (ereport "0A000" "unsupported data type in covering index"))))))

(defun index-stores-tuple-p (index)
  (eq :tuple-v1 (pg-index-leaf-format index)))

(defun index-types (idx class)
  (let ((columns (pg-class-columns class)))
    (loop for key in (index-key-specifications idx)
          collect (if (integerp key)
                      (pg-column-type (aref columns (1- key)))
                      (expr-type key)))))

(defun index-values (idx values)
  (loop for attnum in (pg-index-columns idx)
        collect (aref values (1- attnum))))

(defconstant +toast-index-target+
  (floor (- +blcksz+ (maxalign (+ +size-of-page-header+ +size-of-item-id+))) 16)
  "C heaptoast.h TOAST_INDEX_TARGET: one sixteenth of MaxHeapTupleSize.")

(defun index-inherited-compression-p (physical)
  "An existing datum can remain compressed after SET STORAGE changes
the policy for new values. External values have already been detoasted
and checked by the heap reader before index encoding."
  (or (heap-compressed-varlena-p physical)
      (and (heap-external-varlena-p physical)
           (< (logand (heap-external-varlena-external-info physical) #x3fffffff)
              (- (heap-external-varlena-raw-size physical) 4)))))

(defun index-compression-payload (column value &key key inherited)
  "Return the datum bytes when index_form_tuple would try compression.
Do not form a second tuple just to measure a known short value. A
comparison key includes at least a tag and two terminator bytes for
text and bytea. SBCL base strings are ASCII. A fixnum coefficient needs
at most six base-10000 groups, including the scale alignment digits."
  (let ((type (pg-column-type column)))
    (when (and (not (eq value +null+)) (heap-varlena-type-p type)
               (or inherited
                   (and (case type
                          ((:text :varchar :bytea)
                           (> (cond (key (1+ (length key)))
                                    ((or (eq type :bytea) (typep value 'base-string)) (+ (length value) 4))
                                    (t (+ (* 4 (length value)) 4)))
                              +toast-index-target+))
                          (:numeric (and (not (sql-numeric-special-p value))
                                         (not (typep (sql-numeric-coefficient value) 'fixnum))))
                          (otherwise t))
                        (find (pg-column-effective-storage column) "xm"))))
      (let ((raw (heap-encode-varlena-payload value type)))
        (when (or inherited (> (+ (length raw) 4) +toast-index-target+)) raw)))))

(defun index-storage-key (index table values &optional physical-values)
  "Encode VALUES, retaining independently compressed eligible column segments.
The segments preserve their storage representation across B-tree page rewrites."
  (let ((keys (pg-index-expression-keys index)))
    (when (and (consp (first keys)) (null (rest keys)))
      ;; A computed key has no physical heap segment to preserve.
      (return-from index-storage-key (encode-index-key values (list (expr-type (first keys)))))))
  (let ((parts nil)
        (compressed-p nil)
        (single-value-p (and values (null (rest values)))))
    (loop for value in values
          for key in (index-key-specifications index)
          for column = (when (integerp key) (aref (pg-class-columns table) (1- key)))
          for type = (if column (pg-column-type column) (expr-type key))
          for raw = (or (encode-single-index-component value type)
                        (encode-index-key (list value) (list type)))
          for physical = (and column physical-values (aref physical-values (1- key)))
          for compressed = (and (or (index-inherited-compression-p physical)
                                    (and column (index-compression-payload column value :key raw)))
                                (pglz-compress raw))
          do (when (and single-value-p (not compressed))
               (return-from index-storage-key raw))
             (when compressed (setf compressed-p t))
             (push (list raw compressed) parts))
    (setf parts (nreverse parts))
    (let ((logical (if (and parts (null (rest parts)))
                       (caar parts)
                       (apply #'concatenate '(vector (unsigned-byte 8)) (mapcar #'first parts)))))
      (if (not compressed-p)
          logical
          (let* ((size (loop for (raw compressed) in parts sum (+ 9 (length (or compressed raw)))))
                 (payload (make-array size :element-type '(unsigned-byte 8)))
                 (position 0))
            ;; Segment headers can outweigh a modest compression saving.
            (when (>= size (length logical))
              (return-from index-storage-key logical))
            (loop for (raw compressed) in parts
                  for bytes = (or compressed raw)
                  do (setf (aref payload position) (if compressed 1 0))
                     (page-set-u32 payload (+ position 1) (length bytes))
                     (page-set-u32 payload (+ position 5) (length raw))
                     (replace payload bytes :start1 (+ position 9))
                     (incf position (+ 9 (length bytes))))
            (make-btree-storage-key :logical logical :payload payload))))))

(defun index-tuple-columns (index table)
  "Store included values and keys whose comparison bytes lose information.
Numeric keys need only an int2 display scale alongside the ordered
digits. Numeric INCLUDE attributes have no key, so store them in full.
Computed keys do not participate in index-only scans."
  (let ((columns (pg-class-columns table)))
    (coerce
     (append (loop for attnum in (pg-index-columns index)
                   for column = (aref columns (1- attnum))
                   for type = (pg-column-type column)
                   unless (btree-return-key-layout type)
                     collect (if (eq type :numeric)
                                 (make-pg-column :attnum attnum :type :int2)
                                 column))
             (loop for attnum in (pg-index-include-columns index)
                   collect (aref columns (1- attnum))))
     'vector)))

(defun index-return-layout (index table &key image-only-p)
  "Map the return image and reversible key components to heap slots.
IMAGE-ONLY-P requires a consumer that needs no comparison key values."
  (let* ((columns (pg-class-columns table))
         (keys (unless image-only-p
                 (map 'vector (lambda (attnum) (aref columns (1- attnum)))
                      (pg-index-columns index))))
         (image (when (index-stores-tuple-p index) (index-tuple-columns index table))))
    (make-btree-return-layout
     :width (length columns)
     :keys (when keys (btree-return-key-fields keys))
     :image (when image (bind-index-return-image image))
     :buffer (when image (make-array (length image))))))

(defun index-return-value (column value &optional physical)
  "Try inline compression at TOAST_INDEX_TARGET as in index_form_tuple.
The ordinary heap planner works toward a whole-row target and may use
external pointers, which cannot be stored here."
  (when (heap-external-varlena-p value)
    (ereport "XX000" "unmaterialized external value in index tuple"))
  (when (heap-compressed-varlena-p physical)
    (return-from index-return-value physical))
  ;; TOAST may have compressed a small datum before moving it out
  ;; of line. Restore that representation even after SET STORAGE.
  ;; The index threshold applies only to a new compression attempt.
  (let ((raw (index-compression-payload column value :inherited (index-inherited-compression-p physical))))
    (or (and raw (toast-compress-datum raw)) value)))

(defun index-scale-column-p (column table)
  "Only numeric keys have a different type in the return image."
  (and (eq (pg-column-type column) :int2)
       (eq (pg-column-type (aref (pg-class-columns table) (1- (pg-column-attnum column)))) :numeric)))

(defun index-tuple-values (table columns row &optional physical (buffer (make-array (length columns))))
  "Gather the typed image in index order. BUFFER can be reused after
forming the tuple because the tuple writer owns the output octets."
  (loop for column across columns for i from 0
        for slot = (1- (pg-column-attnum column))
        for value = (aref row slot)
        do (setf (svref buffer i)
                 (cond ((eq value +null+) +null+)
                       ((index-scale-column-p column table)
                        (if (sql-numeric-special-p value) 0 (sql-numeric-scale value)))
                       (t (index-return-value column value (and physical (aref physical slot)))))))
  buffer)

(defun index-key-with-return-tuple (index table row key tuple &optional physical)
  "Also enforce the PostgreSQL size limit on a wide numeric key.
Its ordered digits can occupy less space than a packed Numeric datum.
Near the limit, measure the original attributes in index order as in
index_form_tuple, replacing the aligned heap header with the index header.
The native page limit applies independently in BTREE-KEY-WITH-TUPLE."
  ;; Even the most compact digit groups save less than half the
  ;; space of packed Numeric. Avoid a second layout for ordinary keys.
  (when (and (> (+ (length (btree-logical-key key)) (length tuple))
                (floor +btree-max-return-item-size+ 2))
             (loop for attnum in (pg-index-columns index)
                     thereis (eq (pg-column-type (aref (pg-class-columns table) (1- attnum))) :numeric)))
    (let* ((columns (map 'vector (lambda (n) (aref (pg-class-columns table) (1- n)))
                         (append (pg-index-columns index) (pg-index-include-columns index))))
           (values (index-tuple-values table columns row physical)))
      (multiple-value-bind (size offsets data mask header) (heap-tuple-layout values columns)
        (declare (ignore offsets data))
        (let ((index-header (if (logtest mask +heap-hasnull+) 16 8)))
          (when (> (maxalign (+ index-header (- size header))) +btree-max-return-item-size+)
            (ereport "54000" "index row size exceeds btree maximum ~d" +btree-max-return-item-size+))))))
  ;; Keep the aligned datum offsets and null bitmap from the heap codec.
  ;; The version tag and attribute count are the first words on disk.
  (let ((image (subseq tuple +btree-return-prefix+)))
    (page-set-u16 image 0 +btree-return-tag+)
    (btree-key-with-tuple key image)))

(defun index-row-storage-key (index table keys row &optional physical)
  "Use the comparison codec for navigation and the heap datum codec for
a returnable image. The latter preserves numeric scale and float signs.
ROW is the logical row. No heap storage descriptor can outlive it here."
  (let ((key (index-storage-key index table keys physical)))
    (if (index-stores-tuple-p index)
        (let* ((columns (index-tuple-columns index table))
               (values (index-tuple-values table columns row physical)))
          (index-key-with-return-tuple index table row key
                                       (form-heap-tuple values columns 0 0 0 0 0)
                                       physical))
        key)))

;;; ---- DDL helpers (caller holds the write lock) ----

(defun relation-name-in-use-p (db name)
  (or (gethash name (database-tables db))
      (gethash name (database-indexes db))
      (gethash name (database-sequences db))))

(defun check-new-relation-name (db name)
  (when (relation-name-in-use-p db name)
    (ereport "42P07" "relation \"~a\" already exists" name)))

(defun generate-index-name (db table-name suffix &optional reserved-names
                                                   (name-in-use-p #'relation-name-in-use-p))
  (let ((base (format nil "~a_~a" table-name suffix)))
    (loop for n from 0
          for candidate = (if (zerop n) base (format nil "~a~a" base n))
          unless (or (funcall name-in-use-p db candidate)
                     (member candidate reserved-names :test #'string=))
            return candidate)))

(defun generate-unique-index-name (db table-name table attnums &optional reserved-names
                                                                 (name-in-use-p #'relation-name-in-use-p))
  "Generate PostgreSQL's default unique-constraint name for ATTNUMS."
  (generate-index-name
   db table-name
   (format nil "~{~a~^_~}_key"
           (distinct-index-attribute-names
            (mapcar (lambda (attnum)
                      (pg-column-name (aref (pg-class-columns table) (1- attnum))))
                    attnums)))
   reserved-names name-in-use-p))

(defun check-index-key-count (columns)
  ;; Match INDEX_MAX_KEYS in pg_config_manual.h, counting repeated positions.
  (when (> (length columns) 32)
    (ereport "54011" "cannot use more than 32 columns in an index")))

(defparameter +sql-catalog-prefix-operators+
  '((:int8 473 1230 "int8abs" "@")
    (:int8 484 462 "int8um" "-")
    (:int4 558 212 "int4um" "-")
    (:int2 559 213 "int2um" "-")
    (:float4 584 206 "float4um" "-")
    (:float8 585 220 "float8um" "-")
    (:float4 590 207 "float4abs" "@")
    (:float8 595 221 "float8abs" "@")
    (:float8 596 230 "dsqrt" "|/")
    (:float8 597 231 "dcbrt" "||/")
    (:int2 682 1253 "int2abs" "@")
    (:int4 773 1251 "int4abs" "@")
    (:interval 1336 1168 "interval_um" "-")
    (:numeric 1751 1771 "numeric_uminus" "-")
    (:numeric 1763 1704 "numeric_abs" "@")
    (:bit 1794 1676 "bitnot" "~")
    (:inet 2634 2627 "inetnot" "~")
    (:int2 1877 1895 "int2not" "~")
    (:int4 1883 1901 "int4not" "~")
    (:int8 1889 1907 "int8not" "~")
    (:int8 1916 1910 "int8up" "+")
    (:int2 1917 1911 "int2up" "+")
    (:int4 1918 1912 "int4up" "+")
    (:float4 1919 1913 "float4up" "+")
    (:float8 1920 1914 "float8up" "+")
    (:numeric 1921 1915 "numeric_uplus" "+"))
  "Operand type, operator OID, procedure OID, procedure name and operator name from C.")

(defun sql-catalog-prefix-operator (operator operand-type)
  "Find the catalog entry for an exact prefix operator signature."
  (loop for entry in +sql-catalog-prefix-operators+
        when (and (eq (first entry) operand-type)
                  (string= (fifth entry) operator))
          return entry))

(defparameter +sql-catalog-comparison-operators+
  '((:int2 "=" 94 94 519 63 101 105 "int2eq" "int2eq" 10002 1976 3 t)
    (:int2 "<>" 519 519 94 145 102 106 "int2ne" "int2ne")
    (:int2 "<" 95 520 524 64 103 107 "int2lt" "int2lt" 10000 1976 1)
    (:int2 "<=" 522 524 520 148 336 386 "int2le" "int2le" 10001 1976 2)
    (:int2 ">" 520 95 522 146 104 108 "int2gt" "int2gt" 10004 1976 5)
    (:int2 ">=" 524 522 95 151 337 398 "int2ge" "int2ge" 10003 1976 4)
    (:anyarray "=" 1070 1070 1071 744 101 105 "array_eq" "array_eq" 10237 397 3 t)
    (:anyarray "<>" 1071 1071 1070 390 102 106 "array_ne" "array_ne")
    (:anyarray "<" 1072 1073 1075 391 103 107 "array_lt" "array_lt" 10235 397 1)
    (:anyarray "<=" 1074 1075 1073 393 336 386 "array_le" "array_le" 10236 397 2)
    (:anyarray ">" 1073 1072 1074 392 104 108 "array_gt" "array_gt" 10239 397 5)
    (:anyarray ">=" 1075 1074 1072 396 337 398 "array_ge" "array_ge" 10238 397 4)
    (:jsonb "=" 3240 3240 3241 4043 101 105 "jsonb_eq" "jsonb_eq" 10458 4033 3 t)
    (:jsonb "<>" 3241 3241 3240 4038 102 106 "jsonb_ne" "jsonb_ne")
    (:jsonb "<" 3242 3243 3245 4039 103 107 "jsonb_lt" "jsonb_lt" 10456 4033 1)
    (:jsonb "<=" 3244 3245 3243 4041 336 386 "jsonb_le" "jsonb_le" 10457 4033 2)
    (:jsonb ">" 3243 3242 3244 4040 104 108 "jsonb_gt" "jsonb_gt" 10460 4033 5)
    (:jsonb ">=" 3245 3244 3242 4042 337 398 "jsonb_ge" "jsonb_ge" 10459 4033 4)
    (:interval "=" 1330 1330 1331 1162 101 105 "interval_eq" "interval_eq" 10182 1982 3 t)
    (:interval "<>" 1331 1331 1330 1163 102 106 "interval_ne" "interval_ne")
    (:interval "<" 1332 1334 1335 1164 103 107 "interval_lt" "interval_lt" 10180 1982 1)
    (:date "<" 1095 1097 1098 1087 103 107 "date_lt" "date_lt" 10125 434 1 nil)
    (:date "<=" 1096 1098 1097 1088 336 386 "date_le" "date_le" 10126 434 2 nil)
    (:date "=" 1093 1093 1094 1086 101 105 "date_eq" "date_eq" 10127 434 3 t)
    (:date "<>" 1094 1094 1093 1091 102 106 "date_ne" "date_ne" nil nil nil nil)
    (:date ">=" 1098 1096 1095 1090 337 398 "date_ge" "date_ge" 10128 434 4 nil)
    (:date ">" 1097 1095 1096 1089 104 108 "date_gt" "date_gt" 10129 434 5 nil)
    (:timestamp "<" 2062 2064 2065 2054 103 107 "timestamp_lt" "timestamp_lt" 10140 434 1 nil)
    (:timestamp "<=" 2063 2065 2064 2055 336 386 "timestamp_le" "timestamp_le" 10141 434 2 nil)
    (:timestamp "=" 2060 2060 2061 2052 101 105 "timestamp_eq" "timestamp_eq" 10142 434 3 t)
    (:timestamp "<>" 2061 2061 2060 2053 102 106 "timestamp_ne" "timestamp_ne" nil nil nil nil)
    (:timestamp ">=" 2065 2063 2062 2056 337 398 "timestamp_ge" "timestamp_ge" 10143 434 4 nil)
    (:timestamp ">" 2064 2062 2063 2057 104 108 "timestamp_gt" "timestamp_gt" 10144 434 5 nil)
    (:timestamptz "<" 1322 1324 1325 1154 103 107 "timestamptz_lt" "timestamp_lt" 10155 434 1 nil)
    (:timestamptz "<=" 1323 1325 1324 1155 336 386 "timestamptz_le" "timestamp_le" 10156 434 2 nil)
    (:timestamptz "=" 1320 1320 1321 1152 101 105 "timestamptz_eq" "timestamp_eq" 10157 434 3 t)
    (:timestamptz "<>" 1321 1321 1320 1153 102 106 "timestamptz_ne" "timestamp_ne" nil nil nil nil)
    (:timestamptz ">=" 1325 1323 1322 1156 337 398 "timestamptz_ge" "timestamp_ge" 10158 434 4 nil)
    (:timestamptz ">" 1324 1322 1323 1157 104 108 "timestamptz_gt" "timestamp_gt" 10159 434 5 nil)
    (:date "<" 2345 2375 2348 2338 103 107 "date_lt_timestamp" "date_lt_timestamp" 10130 434 1 nil :timestamp)
    (:date "<=" 2346 2374 2349 2339 336 386 "date_le_timestamp" "date_le_timestamp" 10131 434 2 nil :timestamp)
    (:date "=" 2347 2373 2350 2340 101 105 "date_eq_timestamp" "date_eq_timestamp" 10132 434 3 nil :timestamp)
    (:date "<>" 2350 2376 2347 2343 102 106 "date_ne_timestamp" "date_ne_timestamp" nil nil nil nil :timestamp)
    (:date ">=" 2348 2372 2345 2342 337 398 "date_ge_timestamp" "date_ge_timestamp" 10133 434 4 nil :timestamp)
    (:date ">" 2349 2371 2346 2341 104 108 "date_gt_timestamp" "date_gt_timestamp" 10134 434 5 nil :timestamp)
    (:date "<" 2358 2388 2361 2351 103 107 "date_lt_timestamptz" "date_lt_timestamptz" 10135 434 1 nil :timestamptz)
    (:date "<=" 2359 2387 2362 2352 336 386 "date_le_timestamptz" "date_le_timestamptz" 10136 434 2 nil :timestamptz)
    (:date "=" 2360 2386 2363 2353 101 105 "date_eq_timestamptz" "date_eq_timestamptz" 10137 434 3 nil :timestamptz)
    (:date "<>" 2363 2389 2360 2356 102 106 "date_ne_timestamptz" "date_ne_timestamptz" nil nil nil nil :timestamptz)
    (:date ">=" 2361 2385 2358 2355 337 398 "date_ge_timestamptz" "date_ge_timestamptz" 10138 434 4 nil :timestamptz)
    (:date ">" 2362 2384 2359 2354 104 108 "date_gt_timestamptz" "date_gt_timestamptz" 10139 434 5 nil :timestamptz)
    (:timestamp "<" 2371 2349 2374 2364 103 107 "timestamp_lt_date" "timestamp_lt_date" 10145 434 1 nil :date)
    (:timestamp "<=" 2372 2348 2375 2365 336 386 "timestamp_le_date" "timestamp_le_date" 10146 434 2 nil :date)
    (:timestamp "=" 2373 2347 2376 2366 101 105 "timestamp_eq_date" "timestamp_eq_date" 10147 434 3 nil :date)
    (:timestamp "<>" 2376 2350 2373 2369 102 106 "timestamp_ne_date" "timestamp_ne_date" nil nil nil nil :date)
    (:timestamp ">=" 2374 2346 2371 2368 337 398 "timestamp_ge_date" "timestamp_ge_date" 10148 434 4 nil :date)
    (:timestamp ">" 2375 2345 2372 2367 104 108 "timestamp_gt_date" "timestamp_gt_date" 10149 434 5 nil :date)
    (:timestamp "<" 2534 2544 2537 2520 103 107 "timestamp_lt_timestamptz" "timestamp_lt_timestamptz" 10150 434 1 nil :timestamptz)
    (:timestamp "<=" 2535 2543 2538 2521 336 386 "timestamp_le_timestamptz" "timestamp_le_timestamptz" 10151 434 2 nil :timestamptz)
    (:timestamp "=" 2536 2542 2539 2522 101 105 "timestamp_eq_timestamptz" "timestamp_eq_timestamptz" 10152 434 3 nil :timestamptz)
    (:timestamp "<>" 2539 2545 2536 2525 102 106 "timestamp_ne_timestamptz" "timestamp_ne_timestamptz" nil nil nil nil :timestamptz)
    (:timestamp ">=" 2537 2541 2534 2524 337 398 "timestamp_ge_timestamptz" "timestamp_ge_timestamptz" 10153 434 4 nil :timestamptz)
    (:timestamp ">" 2538 2540 2535 2523 104 108 "timestamp_gt_timestamptz" "timestamp_gt_timestamptz" 10154 434 5 nil :timestamptz)
    (:timestamptz "<" 2384 2362 2387 2377 103 107 "timestamptz_lt_date" "timestamptz_lt_date" 10160 434 1 nil :date)
    (:timestamptz "<=" 2385 2361 2388 2378 336 386 "timestamptz_le_date" "timestamptz_le_date" 10161 434 2 nil :date)
    (:timestamptz "=" 2386 2360 2389 2379 101 105 "timestamptz_eq_date" "timestamptz_eq_date" 10162 434 3 nil :date)
    (:timestamptz "<>" 2389 2363 2386 2382 102 106 "timestamptz_ne_date" "timestamptz_ne_date" nil nil nil nil :date)
    (:timestamptz ">=" 2387 2359 2384 2381 337 398 "timestamptz_ge_date" "timestamptz_ge_date" 10163 434 4 nil :date)
    (:timestamptz ">" 2388 2358 2385 2380 104 108 "timestamptz_gt_date" "timestamptz_gt_date" 10164 434 5 nil :date)
    (:timestamptz "<" 2540 2538 2543 2527 103 107 "timestamptz_lt_timestamp" "timestamptz_lt_timestamp" 10165 434 1 nil :timestamp)
    (:timestamptz "<=" 2541 2537 2544 2528 336 386 "timestamptz_le_timestamp" "timestamptz_le_timestamp" 10166 434 2 nil :timestamp)
    (:timestamptz "=" 2542 2536 2545 2529 101 105 "timestamptz_eq_timestamp" "timestamptz_eq_timestamp" 10167 434 3 nil :timestamp)
    (:timestamptz "<>" 2545 2539 2542 2532 102 106 "timestamptz_ne_timestamp" "timestamptz_ne_timestamp" nil nil nil nil :timestamp)
    (:timestamptz ">=" 2543 2535 2540 2531 337 398 "timestamptz_ge_timestamp" "timestamptz_ge_timestamp" 10168 434 4 nil :timestamp)
    (:timestamptz ">" 2544 2534 2541 2530 104 108 "timestamptz_gt_timestamp" "timestamptz_gt_timestamp" 10169 434 5 nil :timestamp)
    (:interval "<=" 1333 1335 1334 1165 336 386 "interval_le" "interval_le" 10181 1982 2)
    (:interval ">" 1334 1332 1333 1167 104 108 "interval_gt" "interval_gt" 10184 1982 5)
    (:interval ">=" 1335 1333 1332 1166 337 398 "interval_ge" "interval_ge" 10183 1982 4)
    (:timetz "=" 1550 1550 1551 1352 101 105 "timetz_eq" "timetz_eq" 10177 2000 3 t)
    (:timetz "<>" 1551 1551 1550 1353 102 106 "timetz_ne" "timetz_ne")
    (:timetz "<" 1552 1554 1555 1354 103 107 "timetz_lt" "timetz_lt" 10175 2000 1)
    (:timetz "<=" 1553 1555 1554 1355 336 386 "timetz_le" "timetz_le" 10176 2000 2)
    (:timetz ">" 1554 1552 1553 1357 104 108 "timetz_gt" "timetz_gt" 10179 2000 5)
    (:timetz ">=" 1555 1553 1552 1356 337 398 "timetz_ge" "timetz_ge" 10178 2000 4)
    (:inet "=" 1201 1201 1202 920 101 105 "network_eq" "network_eq" 10197 1974 3 t)
    (:inet "<>" 1202 1202 1201 925 102 106 "network_ne" "network_ne")
    (:inet "<" 1203 1205 1206 921 103 107 "network_lt" "network_lt" 10195 1974 1)
    (:inet "<=" 1204 1206 1205 922 336 386 "network_le" "network_le" 10196 1974 2)
    (:inet ">" 1205 1203 1204 923 104 108 "network_gt" "network_gt" 10199 1974 5)
    (:inet ">=" 1206 1204 1203 924 337 398 "network_ge" "network_ge" 10198 1974 4)
    (:time "=" 1108 1108 1109 1145 101 105 "time_eq" "time_eq" 10172 1996 3 t)
    (:time "<>" 1109 1109 1108 1106 102 106 "time_ne" "time_ne")
    (:time "<" 1110 1112 1113 1102 103 107 "time_lt" "time_lt" 10170 1996 1)
    (:time "<=" 1111 1113 1112 1103 336 386 "time_le" "time_le" 10171 1996 2)
    (:time ">" 1112 1110 1111 1104 104 108 "time_gt" "time_gt" 10174 1996 5)
    (:time ">=" 1113 1111 1110 1105 337 398 "time_ge" "time_ge" 10173 1996 4)
    (:int4 "=" 96 96 518 65 101 105 "int4eq" "int4eq" 10017 1976 3 t)
    (:int4 "<>" 518 518 96 144 102 106 "int4ne" "int4ne")
    (:int4 "<" 97 521 525 66 103 107 "int4lt" "int4lt" 10015 1976 1)
    (:int4 "<=" 523 525 521 149 336 386 "int4le" "int4le" 10016 1976 2)
    (:int4 ">" 521 97 523 147 104 108 "int4gt" "int4gt" 10019 1976 5)
    (:int4 ">=" 525 523 97 150 337 398 "int4ge" "int4ge" 10018 1976 4)
    (:int8 "=" 410 410 411 467 101 105 "int8eq" "int8eq" 10032 1976 3 t)
    (:int8 "<>" 411 411 410 468 102 106 "int8ne" "int8ne")
    (:int8 "<" 412 413 415 469 103 107 "int8lt" "int8lt" 10030 1976 1)
    (:int8 "<=" 414 415 413 471 336 386 "int8le" "int8le" 10031 1976 2)
    (:int8 ">" 413 412 414 470 104 108 "int8gt" "int8gt" 10034 1976 5)
    (:int8 ">=" 415 414 412 472 337 398 "int8ge" "int8ge" 10033 1976 4)
    (:int8 "=" 416 15 417 474 101 105 "int84eq" "int84eq" 10042 1976 3 t :int4)
    (:int8 "<>" 417 36 416 475 102 106 "int84ne" "int84ne" nil nil nil nil :int4)
    (:int8 "<" 418 76 430 476 103 107 "int84lt" "int84lt" 10040 1976 1 nil :int4)
    (:int8 ">" 419 37 420 477 104 108 "int84gt" "int84gt" 10044 1976 5 nil :int4)
    (:int8 "<=" 420 82 419 478 336 386 "int84le" "int84le" 10041 1976 2 nil :int4)
    (:int8 ">=" 430 80 418 479 337 398 "int84ge" "int84ge" 10043 1976 4 nil :int4)
    (:int8 "=" 1868 1862 1869 1856 101 105 "int82eq" "int82eq" 10037 1976 3 t :int2)
    (:int8 "<>" 1869 1863 1868 1857 102 106 "int82ne" "int82ne" nil nil nil nil :int2)
    (:int8 "<" 1870 1865 1873 1858 103 107 "int82lt" "int82lt" 10035 1976 1 nil :int2)
    (:int8 ">" 1871 1864 1872 1859 104 108 "int82gt" "int82gt" 10039 1976 5 nil :int2)
    (:int8 "<=" 1872 1867 1871 1860 336 386 "int82le" "int82le" 10036 1976 2 nil :int2)
    (:int8 ">=" 1873 1866 1870 1861 337 398 "int82ge" "int82ge" 10038 1976 4 nil :int2)
    (:int4 "=" 15 416 36 852 101 105 "int48eq" "int48eq" 10027 1976 3 t :int8)
    (:int4 "<>" 36 417 15 853 102 106 "int48ne" "int48ne" nil nil nil nil :int8)
    (:int4 "<" 37 419 82 854 103 107 "int48lt" "int48lt" 10025 1976 1 nil :int8)
    (:int4 ">" 76 418 80 855 104 108 "int48gt" "int48gt" 10029 1976 5 nil :int8)
    (:int4 "<=" 80 430 76 856 336 386 "int48le" "int48le" 10026 1976 2 nil :int8)
    (:int4 ">=" 82 420 37 857 337 398 "int48ge" "int48ge" 10028 1976 4 nil :int8)
    (:int4 "=" 533 532 539 159 101 105 "int42eq" "int42eq" 10022 1976 3 t :int2)
    (:int4 "<" 535 536 543 161 103 107 "int42lt" "int42lt" 10020 1976 1 nil :int2)
    (:int4 ">" 537 534 541 163 104 108 "int42gt" "int42gt" 10024 1976 5 nil :int2)
    (:int4 "<>" 539 538 533 165 102 106 "int42ne" "int42ne" nil nil nil nil :int2)
    (:int4 "<=" 541 542 537 167 336 386 "int42le" "int42le" 10021 1976 2 nil :int2)
    (:int4 ">=" 543 540 535 169 337 398 "int42ge" "int42ge" 10023 1976 4 nil :int2)
    (:int2 "=" 1862 1868 1863 1850 101 105 "int28eq" "int28eq" 10012 1976 3 t :int8)
    (:int2 "<>" 1863 1869 1862 1851 102 106 "int28ne" "int28ne" nil nil nil nil :int8)
    (:int2 "<" 1864 1871 1867 1852 103 107 "int28lt" "int28lt" 10010 1976 1 nil :int8)
    (:int2 ">" 1865 1870 1866 1853 104 108 "int28gt" "int28gt" 10014 1976 5 nil :int8)
    (:int2 "<=" 1866 1873 1865 1854 336 386 "int28le" "int28le" 10011 1976 2 nil :int8)
    (:int2 ">=" 1867 1872 1864 1855 337 398 "int28ge" "int28ge" 10013 1976 4 nil :int8)
    (:int2 "=" 532 533 538 158 101 105 "int24eq" "int24eq" 10007 1976 3 t :int4)
    (:int2 "<" 534 537 542 160 103 107 "int24lt" "int24lt" 10005 1976 1 nil :int4)
    (:int2 ">" 536 535 540 162 104 108 "int24gt" "int24gt" 10009 1976 5 nil :int4)
    (:int2 "<>" 538 539 532 164 102 106 "int24ne" "int24ne" nil nil nil nil :int4)
    (:int2 "<=" 540 543 536 166 336 386 "int24le" "int24le" 10006 1976 2 nil :int4)
    (:int2 ">=" 542 541 534 168 337 398 "int24ge" "int24ge" 10008 1976 4 nil :int4)
    (:bool "<" 58 59 1695 56 103 107 "boollt" "boollt" 10205 424 1)
    (:bool "<=" 1694 1695 59 1691 336 386 "boolle" "boolle" 10206 424 2)
    (:bool "=" 91 91 85 60 101 105 "booleq" "booleq" 10207 424 3 t)
    (:bool "<>" 85 85 91 84 102 106 "boolne" "boolne")
    (:bool ">=" 1695 1694 58 1692 337 398 "boolge" "boolge" 10208 424 4)
    (:bool ">" 59 58 1694 57 104 108 "boolgt" "boolgt" 10209 424 5)
    (:bytea "=" 1955 1955 1956 1948 101 105 "byteaeq" "byteaeq" 10122 428 3 t)
    (:bytea "<>" 1956 1956 1955 1953 102 106 "byteane" "byteane")
    (:bytea "<" 1957 1959 1960 1949 103 107 "bytealt" "bytealt" 10120 428 1)
    (:bytea "<=" 1958 1960 1959 1950 336 386 "byteale" "byteale" 10121 428 2)
    (:bytea ">" 1959 1957 1958 1951 104 108 "byteagt" "byteagt" 10124 428 5)
    (:bytea ">=" 1960 1958 1957 1952 337 398 "byteage" "byteage" 10123 428 4)
    (:oid "=" 607 607 608 184 101 105 "oideq" "oideq" 10047 1989 3 t)
    (:oid "<>" 608 608 607 185 102 106 "oidne" "oidne")
    (:oid "<" 609 610 612 716 103 107 "oidlt" "oidlt" 10045 1989 1)
    (:oid "<=" 611 612 610 717 336 386 "oidle" "oidle" 10046 1989 2)
    (:oid ">" 610 609 611 1638 104 108 "oidgt" "oidgt" 10049 1989 5)
    (:oid ">=" 612 611 609 1639 337 398 "oidge" "oidge" 10048 1989 4)
    (:uuid "=" 2972 2972 2973 2956 101 105 "uuid_eq" "uuid_eq" 10252 2968 3 t)
    (:uuid "<>" 2973 2973 2972 2959 102 106 "uuid_ne" "uuid_ne")
    (:uuid "<" 2974 2975 2977 2954 103 107 "uuid_lt" "uuid_lt" 10250 2968 1)
    (:uuid "<=" 2976 2977 2975 2955 336 386 "uuid_le" "uuid_le" 10251 2968 2)
    (:uuid ">" 2975 2974 2976 2958 104 108 "uuid_gt" "uuid_gt" 10254 2968 5)
    (:uuid ">=" 2977 2976 2974 2957 337 398 "uuid_ge" "uuid_ge" 10253 2968 4)
    (:float4 "=" 620 620 621 287 101 105 "float4eq" "float4eq" 10072 1970 3 t)
    (:float4 "<>" 621 621 620 288 102 106 "float4ne" "float4ne")
    (:float4 "<" 622 623 625 289 103 107 "float4lt" "float4lt" 10070 1970 1)
    (:float4 ">" 623 622 624 291 104 108 "float4gt" "float4gt" 10074 1970 5)
    (:float4 "<=" 624 625 623 290 336 386 "float4le" "float4le" 10071 1970 2)
    (:float4 ">=" 625 624 622 292 337 398 "float4ge" "float4ge" 10073 1970 4)
    (:float8 "=" 670 670 671 293 101 105 "float8eq" "float8eq" 10082 1970 3 t)
    (:float8 "<>" 671 671 670 294 102 106 "float8ne" "float8ne")
    (:float8 "<" 672 674 675 295 103 107 "float8lt" "float8lt" 10080 1970 1)
    (:float8 "<=" 673 675 674 296 336 386 "float8le" "float8le" 10081 1970 2)
    (:float8 ">" 674 672 673 297 104 108 "float8gt" "float8gt" 10084 1970 5)
    (:float8 ">=" 675 673 672 298 337 398 "float8ge" "float8ge" 10083 1970 4)
    (:float4 "=" 1120 1130 1121 299 101 105 "float48eq" "float48eq" 10077 1970 3 t :float8)
    (:float4 "<>" 1121 1131 1120 300 102 106 "float48ne" "float48ne" nil nil nil nil :float8)
    (:float4 "<" 1122 1133 1125 301 103 107 "float48lt" "float48lt" 10075 1970 1 nil :float8)
    (:float4 ">" 1123 1132 1124 303 104 108 "float48gt" "float48gt" 10079 1970 5 nil :float8)
    (:float4 "<=" 1124 1135 1123 302 336 386 "float48le" "float48le" 10076 1970 2 nil :float8)
    (:float4 ">=" 1125 1134 1122 304 337 398 "float48ge" "float48ge" 10078 1970 4 nil :float8)
    (:float8 "=" 1130 1120 1131 305 101 105 "float84eq" "float84eq" 10087 1970 3 t :float4)
    (:float8 "<>" 1131 1121 1130 306 102 106 "float84ne" "float84ne" nil nil nil nil :float4)
    (:float8 "<" 1132 1123 1135 307 103 107 "float84lt" "float84lt" 10085 1970 1 nil :float4)
    (:float8 ">" 1133 1122 1134 309 104 108 "float84gt" "float84gt" 10089 1970 5 nil :float4)
    (:float8 "<=" 1134 1125 1133 308 336 386 "float84le" "float84le" 10086 1970 2 nil :float4)
    (:float8 ">=" 1135 1124 1132 310 337 398 "float84ge" "float84ge" 10088 1970 4 nil :float4)
    (:numeric "=" 1752 1752 1753 1718 101 105 "numeric_eq" "numeric_eq" 10202 1988 3 t)
    (:numeric "<>" 1753 1753 1752 1719 102 106 "numeric_ne" "numeric_ne")
    (:numeric "<" 1754 1756 1757 1722 103 107 "numeric_lt" "numeric_lt" 10200 1988 1)
    (:numeric "<=" 1755 1757 1756 1723 336 386 "numeric_le" "numeric_le" 10201 1988 2)
    (:numeric ">" 1756 1754 1755 1720 104 108 "numeric_gt" "numeric_gt" 10204 1988 5)
    (:numeric ">=" 1757 1755 1754 1721 337 398 "numeric_ge" "numeric_ge" 10203 1988 4)
    (:pg-lsn "=" 3222 3222 3223 3233 101 105 "pg_lsn_eq" "pg_lsn_eq" 10257 3253 3 t)
    (:pg-lsn "<>" 3223 3223 3222 3236 102 106 "pg_lsn_ne" "pg_lsn_ne")
    (:pg-lsn "<" 3224 3225 3227 3231 103 107 "pg_lsn_lt" "pg_lsn_lt" 10255 3253 1)
    (:pg-lsn ">" 3225 3224 3226 3235 104 108 "pg_lsn_gt" "pg_lsn_gt" 10259 3253 5)
    (:pg-lsn "<=" 3226 3227 3225 3232 336 386 "pg_lsn_le" "pg_lsn_le" 10256 3253 2)
    (:pg-lsn ">=" 3227 3226 3224 3234 337 398 "pg_lsn_ge" "pg_lsn_ge" 10258 3253 4)
    (:xid8 "=" 5068 5068 5072 5084 101 105 "xid8eq" "xid8eq" 10057 5067 3 t)
    (:xid8 "<>" 5072 5072 5068 5085 102 106 "xid8ne" "xid8ne")
    (:xid8 "<" 5073 5074 5076 5034 103 107 "xid8lt" "xid8lt" 10055 5067 1)
    (:xid8 ">" 5074 5073 5075 5035 104 108 "xid8gt" "xid8gt" 10059 5067 5)
    (:xid8 "<=" 5075 5076 5074 5036 336 386 "xid8le" "xid8le" 10056 5067 2)
    (:xid8 ">=" 5076 5075 5073 5037 337 398 "xid8ge" "xid8ge" 10058 5067 4)
    (:oid8 "=" 6443 6443 6444 6449 101 105 "oid8eq" "oid8eq" 10052 6460 3 t)
    (:oid8 "<>" 6444 6444 6443 6450 102 106 "oid8ne" "oid8ne")
    (:oid8 "<" 6445 6446 6448 6451 103 107 "oid8lt" "oid8lt" 10050 6460 1)
    (:oid8 ">" 6446 6445 6447 6453 104 108 "oid8gt" "oid8gt" 10054 6460 5)
    (:oid8 "<=" 6447 6448 6446 6452 336 386 "oid8le" "oid8le" 10051 6460 2)
    (:oid8 ">=" 6448 6447 6445 6454 337 398 "oid8ge" "oid8ge" 10053 6460 4)
    (:bit "<" 1786 1787 1789 1595 103 107 "bitlt" "bitlt" 10210 423 1)
    (:bit "<=" 1788 1789 1787 1594 336 386 "bitle" "bitle" 10211 423 2)
    (:bit "<>" 1785 1785 1784 1582 102 106 "bitne" "bitne" nil 423 nil)
    (:bit "=" 1784 1784 1785 1581 101 105 "biteq" "biteq" 10212 423 3)
    (:bit ">" 1787 1786 1788 1593 104 108 "bitgt" "bitgt" 10214 423 5)
    (:bit ">=" 1789 1788 1786 1592 337 398 "bitge" "bitge" 10213 423 4)
    (:varbit "<" 1806 1807 1809 1671 103 107 "varbitlt" "bitlt" 10215 2002 1)
    (:varbit "<=" 1808 1809 1807 1670 336 386 "varbitle" "bitle" 10216 2002 2)
    (:varbit "<>" 1805 1805 1804 1667 102 106 "varbitne" "bitne" nil 2002 nil)
    (:varbit "=" 1804 1804 1805 1666 101 105 "varbiteq" "biteq" 10217 2002 3)
    (:varbit ">" 1807 1806 1808 1669 104 108 "varbitgt" "bitgt" 10219 2002 5)
    (:varbit ">=" 1809 1808 1806 1668 337 398 "varbitge" "bitge" 10218 2002 4))
  "C comparison metadata. Entries record the type, operator, operator OID,
commutator, negator, function OID, restriction and join estimators, function
name and source, optional B-tree member OID, family and strategy, and whether
C marks the operator as hash-joinable. The optional right input type
defaults to the left input type.")

(defparameter +sql-catalog-inet-operators+
  '((:inet "<<" 931 933 0 927 3560 3561 "network_sub" "network_sub")
    (:inet "<<=" 932 934 0 928 3560 3561 "network_subeq" "network_subeq")
    (:inet ">>" 933 931 0 929 3560 3561 "network_sup" "network_sup")
    (:inet ">>=" 934 932 0 930 3560 3561 "network_supeq" "network_supeq")
    (:inet "&&" 3552 3552 0 3551 3560 3561 "network_overlap" "network_overlap")
    (:inet "&" 2635 0 0 2628 0 0 "inetand" "inetand" nil nil nil nil nil :inet)
    (:inet "|" 2636 0 0 2629 0 0 "inetor" "inetor" nil nil nil nil nil :inet)
    (:inet "+" 2637 2638 0 2630 0 0 "inetpl" "inetpl" nil nil nil nil :int8 :inet)
    (:int8 "+" 2638 2637 0 2631 0 0 "int8pl_inet" "" nil nil nil nil :inet :inet)
    (:inet "-" 2639 0 0 2632 0 0 "inetmi_int8" "inetmi_int8" nil nil nil nil :int8 :inet)
    (:inet "-" 2640 0 0 2633 0 0 "inetmi" "inetmi" nil nil nil nil nil :int8))
  "C operator and callable identities for binary inet operators.")

(defparameter +sql-catalog-bit-binary-operators+
  '((:bit "&" 1791 1791 0 1673 0 0 "bitand" "bit_and" nil nil nil nil :bit :bit)
    (:bit "|" 1792 1792 0 1674 0 0 "bitor" "bit_or" nil nil nil nil :bit :bit)
    (:bit "#" 1793 1793 0 1675 0 0 "bitxor" "bitxor" nil nil nil nil :bit :bit)
    (:bit "<<" 1795 0 0 1677 0 0 "bitshiftleft" "bitshiftleft" nil nil nil nil :int4 :bit)
    (:bit ">>" 1796 0 0 1678 0 0 "bitshiftright" "bitshiftright" nil nil nil nil :int4 :bit)
    (:varbit "||" 1797 0 0 1679 0 0 "bitcat" "bitcat" nil nil nil nil :varbit :varbit))
  "C operator and callable identities for binary bit-string operations.")

(defparameter +sql-catalog-array-predicate-operators+
  '((:anyarray "&&" 2750 2750 0 2747 3817 3818 "arrayoverlap" "arrayoverlap")
    (:anyarray "@>" 2751 2752 0 2748 3817 3818 "arraycontains" "arraycontains")
    (:anyarray "<@" 2752 2751 0 2749 3817 3818 "arraycontained" "arraycontained"))
  "Array predicate signatures shared by pg_operator and scalar function resolution.")

(defparameter +sql-catalog-jsonb-predicates+
  '((:jsonb "@>" 3246 3250 0 4046 5040 5041 "jsonb_contains" "jsonb_contains" 10462 4036 7)
    (:jsonb "?" 3247 0 0 4047 5040 5041 "jsonb_exists" "jsonb_exists" 10463 4036 9 nil :text)
    (:jsonb "?|" 3248 0 0 4048 5040 5041 "jsonb_exists_any" "jsonb_exists_any" 10464 4036 10 nil :text-array)
    (:jsonb "?&" 3249 0 0 4049 5040 5041 "jsonb_exists_all" "jsonb_exists_all" 10465 4036 11 nil :text-array)
    (:jsonb "<@" 3250 3246 0 4050 5040 5041 "jsonb_contained" "jsonb_contained"))
  "pg_operator and pg_amop identities for jsonb_ops. The commutator
of containment is callable but cannot use the index with a column on the left.")

(defparameter +sql-catalog-text-pattern-operators+
  '((:text "~~" 1209 0 1210 850 1819 1825 "textlike" "textlike" 16020 16018 3)
    (:text "!~~" 1210 0 1209 851 1822 1828 "textnlike" "textnlike")
    (:text "~~*" 1627 0 1628 1633 1814 1816 "texticlike" "texticlike" 16021 16018 4)
    (:text "!~~*" 1628 0 1627 1634 1815 1817 "texticnlike" "texticnlike"))
  "Only the positive text pattern operators are gin_trgm_ops strategies.")

(defparameter +sql-catalog-binary-operators+
  (append '((:aclitem "=" 974 974 0 1062 101 105 "aclitemeq" "aclitem_eq" nil nil nil t)
            (:aclitem-array "+" 966 0 0 1035 0 0 "aclinsert" "aclinsert" nil nil nil nil :aclitem :aclitem-array)
            (:aclitem-array "-" 967 0 0 1036 0 0 "aclremove" "aclremove" nil nil nil nil :aclitem :aclitem-array)
            (:aclitem-array "@>" 968 0 0 1037 0 0 "aclcontains" "aclcontains" nil nil nil nil :aclitem)
            (:text "^@" 3877 0 0 3696 3437 3438 "starts_with" "text_starts_with")
            (:text "%" 16016 16016 0 16015 5040 5041 "similarity_op" "similarity_op" 16019 16018 1)
            (:pg-lsn "-" 3228 0 0 3237 0 0 "pg_lsn_mi" "pg_lsn_mi" nil nil nil nil :pg-lsn :numeric)
            (:pg-lsn "+" 5025 5026 0 5022 0 0 "pg_lsn_pli" "pg_lsn_pli" nil nil nil nil :numeric :pg-lsn)
            (:numeric "+" 5026 5025 0 5023 0 0 "numeric_pl_pg_lsn" "" nil nil nil nil :pg-lsn :pg-lsn)
            (:pg-lsn "-" 5027 0 0 5024 0 0 "pg_lsn_mii" "pg_lsn_mii" nil nil nil nil :numeric :pg-lsn))
          +sql-catalog-inet-operators+
          +sql-catalog-bit-binary-operators+
          +sql-catalog-array-predicate-operators+
          +sql-catalog-jsonb-predicates+
          +sql-catalog-text-pattern-operators+
          +sql-catalog-comparison-operators+)
  "Binary operator catalog rows share the comparison metadata layout.
An optional result type after the right input type overrides the default BOOL.")

(defparameter +sql-btree-support+
  '((10046 :int2 :int2 1 350 "btint2cmp")
    (10048 :int2 :int2 4 5051 "btequalimage")
    (10050 :int2 :int4 1 2190 "btint24cmp")
    (10051 :int2 :int8 1 2192 "btint28cmp")
    (10055 :int4 :int4 1 351 "btint4cmp")
    (10057 :int4 :int4 4 5051 "btequalimage")
    (10059 :int4 :int8 1 2188 "btint48cmp")
    (10060 :int4 :int2 1 2191 "btint42cmp")
    (10064 :int8 :int8 1 842 "btint8cmp")
    (10066 :int8 :int8 4 5051 "btequalimage")
    (10068 :int8 :int4 1 2189 "btint84cmp")
    (10069 :int8 :int2 1 2193 "btint82cmp")
    (10047 :int2 :int2 2 3129 "btint2sortsupport")
    (10049 :int2 :int2 6 6402 "btint2skipsupport")
    (10052 :int2 :int8 3 4130 "in_range_int2_int8")
    (10053 :int2 :int4 3 4131 "in_range_int2_int4")
    (10054 :int2 :int2 3 4132 "in_range_int2_int2")
    (10056 :int4 :int4 2 3130 "btint4sortsupport")
    (10058 :int4 :int4 6 6403 "btint4skipsupport")
    (10061 :int4 :int8 3 4127 "in_range_int4_int8")
    (10062 :int4 :int4 3 4128 "in_range_int4_int4")
    (10063 :int4 :int2 3 4129 "in_range_int4_int2")
    (10065 :int8 :int8 2 3131 "btint8sortsupport")
    (10067 :int8 :int8 6 6404 "btint8skipsupport")
    (10070 :int8 :int8 3 4126 "in_range_int8_int8")
    (10003 :bool :bool 1 1693 "btboolcmp" 424)
    (10004 :bool :bool 6 6408 "btboolskipsupport" 424)
    (10005 :bool :bool 4 5051 "btequalimage" 424)
    (10008 :bytea :bytea 1 1954 "byteacmp" 428)
    (10009 :bytea :bytea 2 3331 "bytea_sortsupport" 428)
    (10010 :bytea :bytea 4 5051 "btequalimage" 428)
    (10119 :pg-lsn :pg-lsn 1 3251 "pg_lsn_cmp" 3253)
    (10120 :pg-lsn :pg-lsn 4 5051 "btequalimage" 3253)
    (10131 :xid8 :xid8 1 5096 "xid8cmp" 5067)
    (10132 :xid8 :xid8 4 5051 "btequalimage" 5067)
    (10083 :oid8 :oid8 1 6463 "btoid8cmp" 6460)
    (10084 :oid8 :oid8 2 6464 "btoid8sortsupport" 6460)
    (10085 :oid8 :oid8 4 5051 "btequalimage" 6460)
    (10086 :oid8 :oid8 6 6465 "btoid8skipsupport" 6460)
    (10079 :oid :oid 1 356 "btoidcmp" 1989)
    (10080 :oid :oid 2 3134 "btoidsortsupport" 1989)
    (10081 :oid :oid 4 5051 "btequalimage" 1989)
    (10082 :oid :oid 6 6405 "btoidskipsupport" 1989)
    (10113 :uuid :uuid 1 2960 "uuid_cmp" 2968)
    (10114 :uuid :uuid 2 3300 "uuid_sortsupport" 2968)
    (10115 :uuid :uuid 4 5051 "btequalimage" 2968)
    (10116 :uuid :uuid 6 6410 "uuid_skipsupport" 2968)
    (10035 :float4 :float4 1 354 "btfloat4cmp" 1970)
    (10036 :float4 :float4 2 3132 "btfloat4sortsupport" 1970)
    (10037 :float4 :float8 1 2194 "btfloat48cmp" 1970)
    (10038 :float8 :float8 1 355 "btfloat8cmp" 1970)
    (10039 :float8 :float8 2 3133 "btfloat8sortsupport" 1970)
    (10040 :float8 :float4 1 2195 "btfloat84cmp" 1970)
    (10041 :float8 :float8 3 4139 "in_range_float8_float8" 1970)
    (10042 :float4 :float8 3 4140 "in_range_float4_float8" 1970)
    (10000 :anyarray :anyarray 1 382 "btarraycmp" 397)
    (10130 :jsonb :jsonb 1 4044 "jsonb_cmp" 4033)
    (10014 :date :date 1 1092 "date_cmp" 434)
    (10015 :date :date 2 3136 "date_sortsupport" 434)
    (10016 :date :date 4 5051 "btequalimage" 434)
    (10017 :date :date 6 6407 "date_skipsupport" 434)
    (10020 :timestamp :timestamp 1 2045 "timestamp_cmp" 434)
    (10021 :timestamp :timestamp 2 3137 "timestamp_sortsupport" 434)
    (10022 :timestamp :timestamp 4 5051 "btequalimage" 434)
    (10023 :timestamp :timestamp 6 6409 "timestamp_skipsupport" 434)
    (10026 :timestamptz :timestamptz 1 1314 "timestamptz_cmp" 434 "timestamp_cmp")
    (10027 :timestamptz :timestamptz 2 3137 "timestamp_sortsupport" 434)
    (10028 :timestamptz :timestamptz 4 5051 "btequalimage" 434)
    (10029 :timestamptz :timestamptz 6 6409 "timestamp_skipsupport" 434)
    (10018 :date :timestamp 1 2344 "date_cmp_timestamp" 434)
    (10019 :date :timestamptz 1 2357 "date_cmp_timestamptz" 434)
    (10024 :timestamp :date 1 2370 "timestamp_cmp_date" 434)
    (10025 :timestamp :timestamptz 1 2526 "timestamp_cmp_timestamptz" 434)
    (10030 :timestamptz :date 1 2383 "timestamptz_cmp_date" 434)
    (10031 :timestamptz :timestamp 1 2533 "timestamptz_cmp_timestamp" 434)
    (10032 :date :interval 3 4133 "in_range" 434 "in_range_date_interval")
    (10033 :timestamp :interval 3 4134 "in_range" 434 "in_range_timestamp_interval")
    (10034 :timestamptz :interval 3 4135 "in_range" 434 "in_range_timestamptz_interval")
    (10043 :inet :inet 1 926 "network_cmp" 1974)
    (10044 :inet :inet 2 5033 "network_sortsupport" 1974)
    (10045 :inet :inet 4 5051 "btequalimage" 1974)
    (10071 :interval :interval 1 1315 "interval_cmp" 1982)
    (10072 :interval :interval 3 4136 "in_range_interval_interval" 1982)
    (10096 :time :time 1 1107 "time_cmp" 1996)
    (10097 :time :time 4 5051 "btequalimage" 1996)
    (10098 :time :interval 3 4137 "in_range_time_interval" 1996)
    (10099 :timetz :timetz 1 1358 "timetz_cmp" 2000)
    (10100 :timetz :timetz 4 5051 "btequalimage" 2000)
    (10101 :timetz :interval 3 4138 "in_range_timetz_interval" 2000)
    (10076 :numeric :numeric 1 1769 "numeric_cmp" 1988)
    (10077 :numeric :numeric 2 3283 "numeric_sortsupport" 1988)
    (10078 :numeric :numeric 3 4141 "in_range_numeric_numeric" 1988)
    (10001 :bit :bit 1 1596 "bitcmp" 423)
    (10002 :bit :bit 4 5051 "btequalimage" 423)
    (10102 :varbit :varbit 1 1672 "varbitcmp" 2002 "bitcmp")
    (10103 :varbit :varbit 4 5051 "btequalimage" 2002))
  "Admitted pg_amproc entries and support routines. The family OID
defaults to integer_ops. The catalog source name defaults to the procedure name.")

(defparameter +sql-btree-operator-classes+
  '((10000 "array_ops" 397 "array_ops" 2277 :bytea-array :jsonb-array :inet-array :pg-lsn-array :xid8-array :oid8-array)
    (10002 "bit_ops" 423 "bit_ops" 1560 :bit)
    (10003 "bool_ops" 424 "bool_ops" 16 :bool)
    (10006 "bytea_ops" 428 "bytea_ops" 17 :bytea)
    (3122 "date_ops" 434 "datetime_ops" 1082 :date)
    (10012 "float4_ops" 1970 "float_ops" 700 :float4)
    (3123 "float8_ops" 1970 "float_ops" 701 :float8)
    (1979 "int2_ops" 1976 "integer_ops" 21 :int2)
    (1978 "int4_ops" 1976 "integer_ops" 23 :int4)
    (3124 "int8_ops" 1976 "integer_ops" 20 :int8)
    (10022 "interval_ops" 1982 "interval_ops" 1186 :interval)
    (10089 "jsonb_ops" 4033 "jsonb_ops" 3802 :jsonb)
    (10028 "name_ops" 1994 "text_ops" 19 :name)
    (3125 "numeric_ops" 1988 "numeric_ops" 1700 :numeric)
    (1981 "oid_ops" 1989 "oid_ops" 26 :oid :regcollation)
    (10068 "pg_lsn_ops" 3253 "pg_lsn_ops" 3220 :pg-lsn)
    (10053 "xid8_ops" 5067 "xid8_ops" 5069 :xid8)
    (8285 "oid8_ops" 6460 "oid8_ops" 6437 :oid8)
    (3126 "text_ops" 1994 "text_ops" 25 :text :varchar)
    (10015 "inet_ops" 1974 "network_ops" 869 :inet)
    (10038 "time_ops" 1996 "time_ops" 1083 :time)
    (3128 "timestamp_ops" 434 "datetime_ops" 1114 :timestamp)
    (3127 "timestamptz_ops" 434 "datetime_ops" 1184 :timestamptz)
    (10041 "timetz_ops" 2000 "timetz_ops" 1266 :timetz)
    (10066 "uuid_ops" 2968 "uuid_ops" 2950 :uuid)
    (10043 "varbit_ops" 2002 "varbit_ops" 1562 :varbit))
  "Default B-tree operator classes for indexable types. Each entry records
the C bootstrap class and family identities, input type OID, and Lisp types
that use the class. The text class also covers binary-compatible varchar.")

(defun sql-btree-operator-class-oid (type)
  (loop for (oid nil nil nil nil . types) in +sql-btree-operator-classes+
        when (member type types) return oid))

(defun check-index-key-type (type)
  "Reject types whose non-NULL values lack a B-tree key encoding."
  (unless (sql-btree-operator-class-oid type)
    (ereport "42704" "data type ~a has no default operator class for access method btree"
             (if (member type '(:json :json-array)) "json" (string-downcase type)))))

(defun check-index-definition (table cols)
  "Validate supported index attributes before reserving an OID or skipping a name."
  (check-index-key-count cols)
  (dolist (attnum cols)
    (check-index-key-type (pg-column-type (aref (pg-class-columns table) (1- attnum))))))

(defun distinct-index-attribute-names (base-names)
  "Assign stable, distinct names in key order, clipping UTF-8 before adding a suffix."
  (let ((seen (make-hash-table :test #'equal)))
    (loop for base in base-names
          collect (loop for number from 0
                        for suffix = (if (zerop number) "" (format nil "~d" number))
                        for name = (concatenate 'string (sql-name-input base (- 63 (length suffix))) suffix)
                        unless (gethash name seen)
                          do (setf (gethash name seen) t)
                             (return name)))))

(defun make-index-object (oid name table cols
                          &key unique primary constraint nulls-not-distinct expression-keys
                            predicate referenced-columns key-names include-columns (method :btree))
  "Create detached INDEX metadata with a previously reserved object ID."
  (when include-columns
    (check-index-key-count (append (or expression-keys cols) include-columns)))
  (make-pg-index :oid oid
                 :name name
                 :relfilenode oid
                 :table-oid (pg-class-oid table)
                 :method method
                 :columns cols
                 :include-columns include-columns
                 :leaf-format (when (eq method :btree) (index-leaf-format table cols include-columns))
                 :expression-keys expression-keys
                 :key-names (or key-names
                                (distinct-index-attribute-names
                                 (loop for attnum in (append cols include-columns)
                                       collect (pg-column-name
                                                (aref (pg-class-columns table) (1- attnum))))))
                 :predicate predicate
                 :referenced-columns referenced-columns
                 :unique-p unique
                 :primary-p primary
                 :constraint-p (or primary constraint)
                 :constraint-oid (when (or primary constraint) (allocate-oid))
                 :nulls-not-distinct-p nulls-not-distinct))

(defun publish-index* (db index table)
  "Install INDEX in the database and its owning table.
A concurrent build initially publishes it unready and invalid."
  (check-new-relation-name db (pg-index-name index))
  (unless (= (pg-index-table-oid index) (pg-class-oid table))
    (ereport "XX000" "index \"~a\" belongs to another table"
             (pg-index-name index)))
  (setf (gethash (pg-index-name index) (database-indexes db)) index)
  (pushnew (pg-index-oid index) (pg-class-indexes table) :test #'=)
  index)

(defun create-index* (db name table cols
                      &key unique primary constraint nulls-not-distinct include-columns)
  (check-index-definition table cols)
  (check-new-relation-name db name)
  (when (and constraint (table-constraint-name-used-p table name db))
    (ereport "42710" "constraint ~s for relation ~s already exists" name (pg-class-name table)))
  (let* ((oid (allocate-oid))
         (idx (make-index-object oid name table cols
                                 :unique unique :include-columns include-columns
                                 :primary primary
                                 :constraint constraint
                                 :nulls-not-distinct nulls-not-distinct)))
    (btree-init oid)
    (publish-index* db idx table)))

(defun rename-index* (db old-name new-name)
  "Rename an index relation, retaining its OID and physical index file."
  (let ((idx (gethash old-name (database-indexes db))))
    (unless idx (ereport "42704" "index ~s does not exist" old-name))
    (unless (string= old-name new-name)
      (let ((table (loop for table being the hash-values of (database-tables db)
                         when (= (pg-class-oid table) (pg-index-table-oid idx)) return table)))
        (when (and (pg-index-constraint-p idx) table
                   (find new-name (pg-class-checks table)
                         :key (lambda (check) (getf check :name)) :test #'string=))
          (ereport "42710" "constraint ~s already exists" new-name)))
      (check-new-relation-name db new-name)
      (remhash old-name (database-indexes db))
      (setf (pg-index-name idx) new-name
            (gethash new-name (database-indexes db)) idx))
    idx))
