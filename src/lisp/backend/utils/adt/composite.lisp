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
