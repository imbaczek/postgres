;;;; Column descriptors shared by the tuple codec, catalogs and SQL analysis.

(in-package #:pg)

(defstruct pg-column
  name
  type
  typmod
  attnum
  notnull
  not-null-constraint
  default-sequence-name
  default-expression
  default-sql
  storage
  collation-oid
  (missing-value +null+)
  dropped-p)

(defun pg-column-effective-storage (column)
  "Return COLUMN's explicit storage policy or its type default."
  (or (pg-column-storage column) (sql-type-storage-code (pg-column-type column))))
