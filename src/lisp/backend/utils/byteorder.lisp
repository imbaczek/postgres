;;;; Network byte order and signed interpretation of fixed-width binary fields.

(in-package #:pg)

(declaim (sb-ext:maybe-inline bytes-to-u16))

(defun bytes-to-u16 (b off)
  (logior (ash (aref b off) 8)
          (aref b (1+ off))))

(declaim (sb-ext:maybe-inline bytes-to-u32))

(defun bytes-to-u32 (b off)
  (logior (ash (aref b off) 24)
          (ash (aref b (+ off 1)) 16)
          (ash (aref b (+ off 2)) 8)
          (aref b (+ off 3))))

(declaim (inline store-wire-u16))

(defun store-wire-u16 (buffer position value)
  "Store VALUE in network byte order in two bytes starting at POSITION."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum position)
           (type (unsigned-byte 16) value))
  (setf (aref buffer position) (ldb (byte 8 8) value)
        (aref buffer (1+ position)) (ldb (byte 8 0) value)))

(defun u16-to-bytes (v)
  (let ((b (make-array 2 :element-type '(unsigned-byte 8))))
    (store-wire-u16 b 0 (ldb (byte 16 0) v))
    b))

(declaim (inline store-wire-u32))
(defun store-wire-u32 (buffer position value)
  "Store VALUE in network byte order in four bytes starting at POSITION.
The caller must provide enough space in BUFFER."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum position)
           (type (unsigned-byte 32) value))
  (setf (aref buffer position) (ldb (byte 8 24) value)
        (aref buffer (+ position 1)) (ldb (byte 8 16) value)
        (aref buffer (+ position 2)) (ldb (byte 8 8) value)
        (aref buffer (+ position 3)) (ldb (byte 8 0) value)))

(defun u32-to-bytes (v)
  (let ((bytes (make-array 4 :element-type '(unsigned-byte 8))))
    (store-wire-u32 bytes 0 (ldb (byte 32 0) v))
    bytes))

(defmacro with-wire-octets ((data source) &body body)
  "Specialize one field decoder for ordinary octet buffers.
The fallback also accepts displaced, adjustable and general vectors. Dispatch
once outside the byte reads so the compiler can keep wide words unboxed."
  (let ((bytes (gensym "BYTES-"))
        (decode (gensym "DECODE-")))
    `(let ((,bytes ,source))
       (flet ((,decode (,data) ,@body))
         (declare (inline ,decode))
         (etypecase ,bytes
           ((simple-array (unsigned-byte 8) (*)) (,decode ,bytes))
           (vector (,decode ,bytes)))))))

(declaim (inline bytes-to-u64 store-wire-u64 signed-word-value))

(defun bytes-to-u64 (bytes offset)
  "Read an eight-byte network field. The protocol caller checks its framing."
  (declare (type fixnum offset))
  (with-wire-octets (data bytes)
    (declare (inline bytes-to-u32))
    (logior (ash (bytes-to-u32 data offset) 32)
            (bytes-to-u32 data (+ offset 4)))))

(defun store-wire-u64 (buffer position value)
  "Write eight network-order bytes into a reserved field."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum position)
           (type (unsigned-byte 64) value))
  (store-wire-u32 buffer position (ldb (byte 32 32) value))
  (store-wire-u32 buffer (+ position 4) (ldb (byte 32 0) value)))

(defun signed-word-value (value width)
  "Interpret the unsigned WIDTH-bit word VALUE as a two's complement integer."
  (if (logbitp (1- width) value) (- value (ash 1 width)) value))
