;;;; Binary wire type support and numeric output shared by Bind and DataRow.

(in-package #:pg)

(defun extended-binary-type-p (type)
  (let ((element (sql-array-element-type type)))
    (if element
        (or (eq type :aclitem-array) (extended-binary-type-p element))
        (member type '(:bool :int2 :int2vector :oidvector :int4 :int8 :float4 :float8 :date :time :timetz
                       :timestamp :timestamptz :interval :bit :varbit :pg-lsn :oid8 :xid8 :xid :oid
                       :regclass :regtype :regnamespace :regcollation :regproc :regprocedure :regoperator :uuid :name :char :text
                       :varchar :cstring :bytea :json :jsonb :numeric :inet :record :void)))))

(defun extended-binary-output-type-p (type)
  "Include types whose output is available despite restricted input."
  (or (eq type :pg-node-tree) (extended-binary-type-p type)))

(defun extended-binary-numeric-output (value)
  "Produce numeric_send's network-order base-10000 representation."
  (let ((special (case value (:numeric-nan #xc000)
                       (:numeric-positive-infinity #xd000)
                       (:numeric-negative-infinity #xf000))))
    (if special
        (concatenate '(vector (unsigned-byte 8))
                     (u16-to-bytes 0) (u16-to-bytes 0)
                     (u16-to-bytes special) (u16-to-bytes (if (= special #xc000) 0 32)))
        (let* ((packed (sql-numeric-to-packed-octets value))
               (header (page-u16 packed 4))
               (short (= (logand header #xc000) #x8000))
               (offset (if short 6 8))
               (weight (if short
                           (let ((w (logand header #x7f))) (if (logbitp 6 w) (- w 128) w))
                           (let ((w (page-u16 packed 6))) (if (logbitp 15 w) (- w 65536) w))))
               (sign (if (if short (logbitp 13 header) (logbitp 14 header)) #x4000 0))
               (count (/ (- (length packed) offset) 2))
               (result (make-array (+ 8 (* 2 count)) :element-type '(unsigned-byte 8))))
          (replace result (u16-to-bytes count))
          (replace result (u16-to-bytes (logand weight #xffff)) :start1 2)
          (replace result (u16-to-bytes sign) :start1 4)
          (replace result (u16-to-bytes (sql-numeric-scale value)) :start1 6)
          (dotimes (i count)
            (replace result (u16-to-bytes (page-u16 packed (+ offset (* 2 i))))
                     :start1 (+ 8 (* 2 i))))
          result))))
