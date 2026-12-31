;;;; Partition ancestry and bounds, pg_inherits and pg_partitioned_table.

(in-package #:pg)

(defparameter +partition-tree-result-fields+
  '(("relid" :regclass) ("parentrelid" :regclass)
    ("isleaf" :bool) ("level" :int4))
  "SQL result fields shared by pg_partition_tree and its catalog metadata.")

(defun partition-catalog-relation (oid)
  "Resolve a visible table or index that can own a partition link."
  (or (find-table-by-oid oid) (find-index-by-oid oid)))

(defun partition-catalog-parent-oid (relation)
  (etypecase relation
    (pg-class
     (let ((bound (pg-class-partition-bound relation)))
       (when bound (partition-bound-parent-oid bound))))
    (pg-index (pg-index-parent-index-oid relation))))

(defun partition-catalog-parent-p (relation)
  (etypecase relation
    (pg-class (not (null (pg-class-partitioning relation))))
    (pg-index (pg-index-partitioned-p relation))))

(defun partition-catalog-child-oids (relation)
  "Snapshot direct children; index links use the same visible catalog as pg_inherits."
  (etypecase relation
    (pg-class
     (map 'list #'partition-bound-oid
          (partition-descriptor-ranges (pg-class-partitioning relation))))
    (pg-index
     (let ((children nil)
           (oid (pg-index-oid relation)))
       (catalog-map-visible-relations
        (lambda (name child)
          (declare (ignore name))
          (when (eql (pg-index-parent-index-oid child) oid)
            (push (pg-index-oid child) children)))
        (current-database) :index)
       (nreverse children)))))

(defun partition-catalog-ancestor-oids (oid)
  "Return one-level table or index ancestry from the caller's catalog view."
  (let ((relation (partition-catalog-relation oid)))
    (when relation
      (let ((parent-oid (partition-catalog-parent-oid relation)))
        (cond (parent-oid (list oid parent-oid))
              ((partition-catalog-parent-p relation) (list oid)))))))

(defun make-partition-tree-iterator (oid)
  "Snapshot a one-level table or index tree, including a leaf queried as root."
  (make-sql-record-iterator
   +partition-tree-result-fields+
   (with-catalog-read-lock
     (let* ((relation (partition-catalog-relation oid))
            (parent-oid (and relation (partition-catalog-parent-oid relation))))
       (cond
         (parent-oid
          (list (vector oid parent-oid t 0)))
         ((and relation (partition-catalog-parent-p relation))
          (cons (vector oid +null+ nil 0)
                (loop for child-oid in (partition-catalog-child-oids relation)
                      collect (vector child-oid oid t 1)))))))))

(defun sql-get-partkeydef (oid)
  "Describe the supported one-column RANGE key for a visible parent."
  (with-catalog-read-lock
    (let* ((table (find-table-by-oid oid))
           (descriptor (and table (pg-class-partitioning table))))
      (if descriptor
          (format nil "RANGE (~a)"
                  (catalog-display-identifier
                   (pg-column-name
                    (aref (pg-class-columns table)
                          (1- (partition-descriptor-attnum descriptor))))))
          +null+))))

(defun sql-partition-bound-endpoint-display (value type)
  "Render an accepted RANGE endpoint in the session's SQL output format."
  (case value
    (:minvalue "MINVALUE")
    (:maxvalue "MAXVALUE")
    (otherwise (catalog-sql-literal (value->text value type)))))

(defstruct sql-partition-bound
  "Detached catalog value: deparse remains valid after the leaf is detached."
  type lower upper)

(defun sql-partition-bound-output (value)
  "Deparse a captured RANGE bound without consulting live partition metadata."
  (format nil "FOR VALUES FROM (~a) TO (~a)"
          (sql-partition-bound-endpoint-display
           (sql-partition-bound-lower value) (sql-partition-bound-type value))
          (sql-partition-bound-endpoint-display
           (sql-partition-bound-upper value) (sql-partition-bound-type value))))

(defparameter +sql-partition-bound-prefix+
  (format nil "~cPGB|" (code-char 31))
  "Private scalar token for a captured, typed RANGE bound.")

(defun sql-partition-bound-encode-endpoint (value)
  (case value
    (:minvalue "MIN")
    (:maxvalue "MAX")
    (otherwise (write-to-string value :base 10 :radix nil))))

(defun sql-partition-bound-encode (value)
  "Keep catalog node values scalar through sort, grouping, and spill paths."
  (when value
    (format nil "~a~a|~a|~a" +sql-partition-bound-prefix+
            (ecase (sql-partition-bound-type value)
              (:int8 "i") (:timestamp "t") (:timestamptz "z"))
            (sql-partition-bound-encode-endpoint (sql-partition-bound-lower value))
            (sql-partition-bound-encode-endpoint (sql-partition-bound-upper value)))))

(defun sql-partition-bound-decode-endpoint (text)
  (cond ((string= text "MIN") :minvalue)
        ((string= text "MAX") :maxvalue)
        ((and (plusp (length text)) (<= (length text) 20))
         (handler-case
             (let ((value (parse-integer text :junk-allowed nil)))
               (when (<= (- (expt 2 63)) value (1- (expt 2 63))) value))
           (parse-error () nil)))))

(defun sql-partition-bound-decode (text)
  "Recognize only the private fixed-field scalar format, never read Lisp syntax."
  (when (and (stringp text)
             (<= (length +sql-partition-bound-prefix+) (length text))
             (string= +sql-partition-bound-prefix+ text
                      :end2 (length +sql-partition-bound-prefix+)))
    (let* ((start (length +sql-partition-bound-prefix+))
           (first (position #\| text :start start))
           (second (and first (position #\| text :start (1+ first)))))
      (when (and first second (null (position #\| text :start (1+ second))))
        (let* ((type (cond ((string= text "i" :start1 start :end1 first) :int8)
                           ((string= text "t" :start1 start :end1 first) :timestamp)
                           ((string= text "z" :start1 start :end1 first) :timestamptz)))
               (lower (sql-partition-bound-decode-endpoint
                       (subseq text (1+ first) second)))
               (upper (sql-partition-bound-decode-endpoint
                       (subseq text (1+ second)))))
          (when (and type lower upper)
            (make-sql-partition-bound :type type :lower lower :upper upper)))))))

(defun sql-partition-bound-value (table)
  "Capture the typed bound while the pg_class row is materialized."
  (let ((bound (pg-class-partition-bound table)))
    (when bound
      (let* ((attnum (partition-child-attnum bound (partition-bound-attnum bound)))
             (column (aref (pg-class-columns table) (1- attnum))))
        (make-sql-partition-bound
         :type (pg-column-type column)
         :lower (partition-bound-lower bound)
         :upper (partition-bound-upper bound))))))

(defun make-partition-ancestors-iterator (oid)
  "Snapshot the input partition and its immediate parent in catalog order."
  (let ((ancestors (with-catalog-read-lock (partition-catalog-ancestor-oids oid))))
    (lambda ()
      (if ancestors
          (values (pop ancestors) t)
          (values nil nil)))))

(defun sql-partition-root (oid)
  "Return the supported RANGE root for a visible parent or leaf."
  (with-catalog-read-lock
    (let ((ancestors (partition-catalog-ancestor-oids oid)))
      (if ancestors (car (last ancestors)) +null+))))

(defun sql-inherits-rows ()
  "List the immediate table and index links in the caller's catalog view."
  (with-write-lock
    (let ((rows nil)
          (database (current-database)))
      (flet ((emit (name object)
               (declare (ignore name))
               (etypecase object
                 (pg-class
                  (let ((bound (pg-class-partition-bound object)))
                    (when bound
                      (push (vector (pg-class-oid object) (partition-bound-parent-oid bound) 1 nil) rows))))
                 (pg-index
                  (when (pg-index-parent-index-oid object)
                    (push (vector (pg-index-oid object) (pg-index-parent-index-oid object) 1 nil) rows))))))
        (catalog-map-visible-relations #'emit database :table)
        (catalog-map-visible-relations #'emit database :index))
      rows)))

(defun sql-partitioned-table-rows ()
  "Expose each visible RANGE parent using PostgreSQL's partition-key catalog shape."
  (with-catalog-read-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (let ((descriptor (pg-class-partitioning table)))
           (when descriptor
             (push (vector (pg-class-oid table) (char-code #\r) 1 0
                           (vector (partition-descriptor-attnum descriptor))
                           (sql-index-operator-class-vector
                            (list (partition-descriptor-type descriptor)))
                           (make-sql-oidvector #(0)) +null+)
                   rows))))
       (current-database) :table)
      rows)))
