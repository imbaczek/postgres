;;;; Heap tuple and datum descriptors, physical layout and generated reader tables.

(in-package #:pg)

(defvar *datum-origin-capture* nil
  "When true, retain detached compression provenance for query projection.")

(defvar *query-row-origins* nil
  "Per-slot compression provenance for the row currently emitted.")

(defvar *query-row-presence* nil)

(defstruct datum-origin compressed external-p descriptor)

(defstruct htup
  block
  offnum
  ctid-block
  ctid-offnum
  xmin
  xmax
  cid
  infomask
  values
  physical-compressed
  origins)

(defmacro define-heap-array-types (&rest elements)
  "Project the supported array element types into the heap codec's layout tables."
  (let ((entries
          (loop for element in elements
                for array = (or (sql-array-type element)
                                (error "no SQL array type for ~a" element))
                collect (list element array (type-oid element)
                              (sql-expression-type-length element)
                              (ecase (sql-type-alignment-code array) (#\i 4) (#\d 8))))))
    `(progn
       (defun heap-varlena-array-element-type (type)
         (case type
           ,@(loop for (element array) in entries collect (list array element))))
       (defun heap-varlena-alignment (type)
         (case type
           ,@(loop for (nil array nil nil alignment) in entries
                   when (/= alignment 4) collect (list array alignment))
           (otherwise 4)))
       (defun sql-array-fixed-element-width (type)
         (case type
           ,@(loop for (element nil nil width) in entries
                   when (plusp width) collect (list element width))))
       (defun sql-varlena-array-element-oid (type)
         (ecase type
           ,@(loop for (element nil oid) in entries collect (list element oid)))))))

(define-heap-array-types :bytea :json :jsonb :bool :int2 :int4 :int8 :text :varchar :uuid :bit :varbit :inet :oid :xid :oid8 :xid8 :pg-lsn :regcollation :name)

(defun heap-varlena-type-p (type)
  "Recognize the variable-width types implemented by the physical heap codec."
  (or (member type '(:varchar :text :json :jsonb :bytea :inet :numeric :bit :varbit))
      (heap-varlena-array-element-type type)))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defparameter *fixed-heap-readers*
    '((:bool heap-read-bool) (:uuid sql-uuid-from-octets) (:name heap-read-name)
      (:int2 heap-read-int2) (:int4 heap-read-int4) (:int8 heap-read-int8)
      (:oid page-u32) (:xid page-u32) (:regcollation page-u32)
      (:oid8 page-u64) (:xid8 page-u64) (:pg-lsn page-u64)
      (:float4 heap-read-float4) (:float8 heap-read-float8)
      (:date heap-read-int4) (:time heap-read-int8) (:timetz heap-read-timetz)
      (:timestamp heap-read-int8) (:timestamptz heap-read-int8) (:interval heap-read-interval))
    "Compile the same fixed-width readers into precomputed layouts and the null-aware decoder."))

(defmacro define-heap-column-layout ()
  "Compile registry metadata for the heap codec's fixed-width scalar types."
  `(progn
     (defun column-align (col)
       (let ((type (pg-column-type col)))
         (case type
           ,@(loop for (type) in *fixed-heap-readers*
                   collect (list type (ecase (sql-type-alignment-code type)
                                        (#\c 1) (#\s 2) (#\i 4) (#\d 8))))
           (otherwise
            (if (heap-varlena-type-p type)
                (heap-varlena-alignment type)
                1)))))
     (defun column-fixed-size (col)
       (case (pg-column-type col)
         ,@(loop for (type) in *fixed-heap-readers*
                 collect (list type (sql-expression-type-length type)))))
     (defun fixed-heap-column-reader (column)
       (case (pg-column-type column)
         ,@(loop for (type reader) in *fixed-heap-readers*
                 collect `(,type #',reader))))))

(define-heap-column-layout)

(defconstant +vartag-ondisk-oid+ 18)

(defconstant +vartag-ondisk-oid8+ 4)

(defconstant +external-varlena-fixed-size+ 14)

;; Physical on-disk TOAST descriptor (varatt_external_oid / _oid8 in
;; varatt.h), not the value it references. RAW-SIZE is the original size
;; including the four-byte header; EXTERNAL-INFO holds the saved size without
;; that header in its low 30 bits and the compression method in its high two.
;; VALUE-ID identifies the value in the TOAST table, RELATION-ID identifies the
;; table, and ID-WIDTH selects a 4- or 8-byte value ID. These are copied scalar
;; fields; the descriptor owns neither TOAST storage nor materialized data.
;; The codec preserves the fields as opaque bits and checks their widths, not
;; whether sizes, compression method, or IDs describe a valid TOAST value.

(defstruct heap-external-varlena
  raw-size external-info value-id relation-id id-width)

;; PAYLOAD is the PostgreSQL tcinfo word followed by a PGLZ stream.
(defstruct heap-compressed-varlena payload)

(defun make-owned-datum-origin (external-p payload descriptor)
  "Detach both octet sequences. COPY-DATUM-ORIGIN only copies the structure,
leaving the compressed payload and the TOAST descriptor shared."
  (make-datum-origin :external-p external-p
                     :compressed (and payload (make-heap-compressed-varlena :payload (copy-seq payload)))
                     :descriptor (and descriptor (copy-seq descriptor))))

(defun copy-owned-datum-origin (origin)
  "Keep a scalar subquery result independent of the current heap row."
  (when origin
    (let ((compressed (datum-origin-compressed origin)))
      (make-owned-datum-origin (datum-origin-external-p origin)
                               (and compressed (heap-compressed-varlena-payload compressed))
                               (datum-origin-descriptor origin)))))

(defun heap-tuple-header-size (values)
  "Reserve a null bitmap only when the tuple actually contains SQL NULL."
  (maxalign (+ +size-of-heap-tuple-header+
               (if (find +null+ values :test #'eq) (ceiling (length values) 8) 0))))
