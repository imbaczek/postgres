;;;; SQL record, array and oidvector representations shared by storage and expression evaluation.

(in-package #:pg)

(defstruct sql-record fields values)

(defstruct sql-array
  ;; Elements are flat in row-major order and may contain +null+. Dimensions
  ;; and lower bounds have equal lengths; their dimension product is the element
  ;; count. Empty arrays use an empty vector and NIL for both lists.
  element-type-id
  elements
  dimensions
  lower-bounds)

(defstruct (sql-oidvector (:include sql-array)
                          (:constructor %make-sql-oidvector)))

(defun make-sql-oidvector (elements)
  "Construct the one-dimensional, zero-based layout used by oidvector."
  (%make-sql-oidvector :element-type-id :oid :elements elements
                       :dimensions (list (length elements)) :lower-bounds '(0)))

(defun copy-query-datum (value)
  "Detach compound SQL data in the current allocation region. COPY-TREE
shares vector storage and cannot preserve record and array metadata alone.
Copy packed sequences directly and borrow immutable heap scalars. A sort
arena must remain visible to the GC while it holds these borrowed values.
Keep expression evaluation on the ordinary heap."
  (cond
    ((sql-oidvector-p value)
     (make-sql-oidvector (copy-query-datum (sql-array-elements value))))
    ((sql-array-p value)
     (make-sql-array :element-type-id (copy-query-datum (sql-array-element-type-id value))
                     :elements (copy-query-datum (sql-array-elements value))
                     :dimensions (copy-query-datum (sql-array-dimensions value))
                     :lower-bounds (copy-query-datum (sql-array-lower-bounds value))))
    ((sql-record-p value)
     (make-sql-record :fields (copy-query-datum (sql-record-fields value))
                      :values (copy-query-datum (sql-record-values value))))
    ((consp value)
     ;; Iterate over list spines: a run can contain many thousands of items.
     (let* ((head (cons (copy-query-datum (car value)) nil))
            (tail head))
       (loop for rest = (cdr value) then (cdr rest)
             while (consp rest)
             do (setf (cdr tail) (cons (copy-query-datum (car rest)) nil)
                      tail (cdr tail))
             finally (setf (cdr tail) (copy-query-datum rest)))
       head))
    ((stringp value) (copy-seq value))
    ((vectorp value)
     (if (or (bit-vector-p value) (typep value '(vector (unsigned-byte 8))))
         (copy-seq value)
         (let ((copy (make-array (length value)
                                 :element-type (array-element-type value))))
           (dotimes (index (length value) copy)
             (setf (aref copy index) (copy-query-datum (aref value index)))))))
    (t value)))
