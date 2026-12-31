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
  "Emit numeric_send's network-order fields directly into the result.
The wire header always occupies eight bytes, even for short heap values."
  (let ((special (case value
                   (:numeric-nan #xc000)
                   (:numeric-positive-infinity #xd000)
                   (:numeric-negative-infinity #xf000))))
    (when special
      (let ((result (make-array 8 :element-type '(unsigned-byte 8) :initial-element 0)))
        (store-wire-u16 result 4 special)
        (store-wire-u16 result 6 (if (= special #xc000) 0 32))
        (return-from extended-binary-numeric-output result))))
  (multiple-value-bind (magnitude groups weight scale negative) (numeric-encoding-groups value)
    (unless (<= -32768 weight 32767)
      (error "Packed numeric weight out of range"))
    (let* ((size (+ 8 (* 2 groups)))
           (result (make-array size :element-type '(unsigned-byte 8)))
           (end (write-numeric-digits result 8 size magnitude groups #'store-wire-u16)))
      (store-wire-u16 result 0 (ash (- end 8) -1))
      (store-wire-u16 result 2 (logand weight #xffff))
      (store-wire-u16 result 4 (if negative #x4000 0))
      (store-wire-u16 result 6 scale)
      (if (= end size) result (subseq result 0 end)))))
