;;;; Receive bounded text and binary fields with optional spill ownership.

(in-package #:pg)

(declaim (inline make-logical-wire-cursor))

(defstruct logical-wire-cursor stream remaining bytes)

(defun logical-wire-byte (cursor)
  (let ((remaining (logical-wire-cursor-remaining cursor))
        (bytes (logical-wire-cursor-bytes cursor)))
    (when (zerop remaining)
      (error "truncated logical replication frame"))
    (let ((byte (if bytes
                    (aref bytes (- (length bytes) remaining))
                    (read-byte (logical-wire-cursor-stream cursor) nil nil))))
      (unless byte (error "logical replication connection ended during a frame"))
      (decf (logical-wire-cursor-remaining cursor))
      byte)))

(defun logical-wire-uint (cursor size)
  "Read one network word, staying within the current protocol frame."
  (declare (type (member 2 4 8) size))
  (let ((bytes (logical-wire-cursor-bytes cursor))
        (remaining (logical-wire-cursor-remaining cursor)))
    (unless (<= size remaining)
      (error "truncated logical replication frame"))
    (if bytes
        (let ((offset (- (length bytes) remaining)))
          (declare (type fixnum offset))
          (prog1
              (with-wire-octets (data bytes)
                (declare (inline bytes-to-u16 bytes-to-u32))
                (ecase size
                  (2 (bytes-to-u16 data offset))
                  (4 (bytes-to-u32 data offset))
                  (8 (bytes-to-u64 data offset))))
            (decf (logical-wire-cursor-remaining cursor) size)))
        (loop with stream = (logical-wire-cursor-stream cursor)
              with value of-type (unsigned-byte 64) = 0
              repeat size
              for byte = (read-byte stream nil nil)
              do (unless byte (error "logical replication connection ended during a frame"))
                 (decf (logical-wire-cursor-remaining cursor))
                 (setf value (logior (ash value 8) byte))
              finally (return value)))))

(defun logical-wire-octets (cursor size)
  (let ((remaining (logical-wire-cursor-remaining cursor))
        (source (logical-wire-cursor-bytes cursor)))
    (unless (<= size remaining)
      (error "truncated logical replication value"))
    (if source
        (let* ((start (- (length source) remaining))
               (bytes (subseq source start (+ start size))))
          (decf (logical-wire-cursor-remaining cursor) size)
          bytes)
        (let ((bytes (make-array size :element-type '(unsigned-byte 8))))
          (loop for position = 0 then next
                while (< position size)
                for next = (read-sequence bytes (logical-wire-cursor-stream cursor) :start position)
                do (when (= next position) (error "logical replication connection ended during a value"))
                   (decf (logical-wire-cursor-remaining cursor) (- next position)))
          bytes))))

(defun logical-wire-write-text (cursor size output &optional octet-consumer)
  "Validate SIZE UTF-8 bytes, writing decoded characters to OUTPUT when supplied.
OCTET-CONSUMER, when supplied, receives each bounded input block."
  (unless (<= size (logical-wire-cursor-remaining cursor))
    (error "truncated logical replication value"))
  (let ((remaining size) (needed 0) (code 0) (minimum 0))
    (loop while (plusp remaining) do
      (let* ((count (min remaining 65536))
             (bytes (logical-wire-octets cursor count)))
        (decf remaining count)
        (loop for byte across bytes do
          (if (zerop needed)
              (cond
                ((< byte #x80) (when output (write-char (code-char byte) output)))
                ((<= #xc2 byte #xdf) (setf needed 1 code (logand byte #x1f) minimum #x80))
                ((<= #xe0 byte #xef) (setf needed 2 code (logand byte #x0f) minimum #x800))
                ((<= #xf0 byte #xf4) (setf needed 3 code (logand byte #x07) minimum #x10000))
                (t (error "invalid UTF-8 in logical replication value")))
              (progn
                (unless (<= #x80 byte #xbf)
                  (error "invalid UTF-8 in logical replication value"))
                (setf code (logior (ash code 6) (logand byte #x3f)))
                (decf needed)
                (when (zerop needed)
                  (unless (and (<= minimum code #x10ffff) (not (<= #xd800 code #xdfff)))
                    (error "invalid UTF-8 in logical replication value"))
                  (when output (write-char (code-char code) output))))))
        (when octet-consumer (funcall octet-consumer bytes))))
    (unless (zerop needed) (error "truncated UTF-8 in logical replication value"))))

(defun logical-wire-text (cursor size)
  "Decode a field from the frame or from bounded stream blocks.
A field fitting one input block needs no intermediate character stream."
  (let ((source (logical-wire-cursor-bytes cursor))
        (remaining (logical-wire-cursor-remaining cursor)))
    (unless (<= size remaining)
      (error "truncated logical replication value"))
    (cond (source
           (let ((start (- (length source) remaining)))
             (prog1 (bytes->string source :start start :end (+ start size) :compact-ascii-p t)
               (decf (logical-wire-cursor-remaining cursor) size))))
          ((<= size 65536)
           (bytes->string (logical-wire-octets cursor size) :compact-ascii-p t))
          (t (with-output-to-string (output)
               (logical-wire-write-text cursor size output))))))

(defparameter *logical-wire-resident-field-budget* (* 4 1024 1024)
  "Conservative budget for retained field strings per receiver scope.")

(defstruct (logical-wire-field-budget (:constructor make-logical-wire-field-budget
                                          (&optional (limit *logical-wire-resident-field-budget*))))
  limit (used 0))

(defstruct logical-wire-field-owner stream (size 0) (active-p t)
           (budget (make-logical-wire-field-budget)) (resident-bytes 0))

(defstruct logical-wire-field owner offset size crc)

(defstruct logical-wire-binary-field owner offset size crc)

(defparameter *logical-wire-field-spill-threshold* (* 1024 1024))

(defun close-logical-wire-field-owner (owner)
  "Expire OWNER and close its anonymous file once, including on nonlocal exits."
  (when owner
    (sb-sys:without-interrupts
      (when (logical-wire-field-owner-active-p owner)
        (setf (logical-wire-field-owner-active-p owner) nil)
        (decf (logical-wire-field-budget-used (logical-wire-field-owner-budget owner))
              (logical-wire-field-owner-resident-bytes owner))
        (setf (logical-wire-field-owner-resident-bytes owner) 0)
        (when (logical-wire-field-owner-stream owner)
          (close (logical-wire-field-owner-stream owner) :abort t)))))
  (values))

(defun logical-wire-field-open (owner)
  "Open an anonymous, process-owned scratch file for OWNER."
  (unless (logical-wire-field-owner-active-p owner)
    (error "logical field owner is closed"))
  (or (logical-wire-field-owner-stream owner)
      (sb-sys:without-interrupts
        (loop repeat 100
              for path = (merge-pathnames
                          (format nil "pg-logical-field-~d-~d"
                                  (sb-posix:getpid) (random most-positive-fixnum))
                          (uiop:temporary-directory))
              do (let ((fd nil) (stream nil) (published nil))
                   (unwind-protect
                        (progn
                          (setf fd (handler-case
                                       (port-open-file (namestring path)
                                                       (logior sb-posix:o-rdwr sb-posix:o-creat
                                                               sb-posix:o-excl sb-posix:o-nofollow) #o600)
                                     (sb-posix:syscall-error () nil)))
                          (when fd
                            (sb-posix:unlink (namestring path))
                            (setf stream (sb-sys:make-fd-stream
                                          fd :input t :output t
                                          :element-type '(unsigned-byte 8)))
                            (setf (logical-wire-field-owner-stream owner) stream
                                  published t)
                            (return stream)))
                     (unless published
                       (when fd
                         (if stream (close stream :abort t) (sb-posix:close fd))
                         (ignore-errors (sb-posix:unlink (namestring path)))))))
              finally (error "could not create logical receiver scratch file")))))

(defun logical-wire-binary-field-capture (owner cursor size)
  "Spool raw binary bytes without UTF-8 interpretation."
  (unless (and (logical-wire-field-owner-active-p owner)
               (<= size (logical-wire-cursor-remaining cursor))
               (<= (+ size (logical-wire-field-owner-size owner)) +max-query-message-size+))
    (error "invalid logical binary field length"))
  (let* ((stream (logical-wire-field-open owner))
         (offset (logical-wire-field-owner-size owner)))
    (unless (file-position stream offset) (error "cannot seek logical receiver scratch file"))
    (multiple-value-bind (sink metrics) (make-checked-output-sink size stream)
      (loop for remaining = size then (- remaining count)
            while (plusp remaining)
            for count = (min remaining 65536)
            do (funcall sink (logical-wire-octets cursor count)))
      (multiple-value-bind (written crc) (funcall metrics)
        (unless (= written size) (error "invalid logical binary field size"))
        (setf (logical-wire-field-owner-size owner) (+ offset size))
        (make-logical-wire-binary-field :owner owner :offset offset :size size :crc crc)))))

(defun logical-wire-binary-field-visit (field sink)
  "Visit a scoped binary field in bounded blocks and verify its checksum."
  (let* ((owner (logical-wire-binary-field-owner field))
         (stream (and (logical-wire-field-owner-active-p owner) (logical-wire-field-owner-stream owner)))
         (size (logical-wire-binary-field-size field)))
    (unless (and stream (<= (+ (logical-wire-binary-field-offset field) size)
                            (logical-wire-field-owner-size owner)))
      (error "logical binary field has expired"))
    (finish-output stream)
    (unless (file-position stream (logical-wire-binary-field-offset field)) (error "cannot seek logical binary field"))
    (multiple-value-bind (counting metrics) (make-checked-output-sink size)
      (let ((cursor (make-logical-wire-cursor :stream stream :remaining size)))
        (loop for remaining = size then (- remaining count)
              while (plusp remaining)
              for count = (min remaining 65536)
              for bytes = (logical-wire-octets cursor count)
              do (funcall counting bytes) (when sink (funcall sink bytes))))
      (multiple-value-bind (read-size crc) (funcall metrics)
        (unless (and (= read-size size) (= crc (logical-wire-binary-field-crc field)))
          (error "logical binary field checksum mismatch")))))
  (values))

(defstruct logical-binary-bytea data)

(defun logical-binary-bytea-visit (value sink)
  (let ((data (logical-binary-bytea-data value)))
    (if (logical-wire-binary-field-p data)
        (logical-wire-binary-field-visit data sink)
        (loop for start from 0 below (length data) by 65536
              do (funcall sink (subseq data start (min (length data) (+ start 65536))))))))

(defun logical-wire-field-capture (owner cursor size)
  "Validate and spool one field in OWNER, publishing only a complete slice."
  (unless (and (logical-wire-field-owner-active-p owner)
               (<= size (logical-wire-cursor-remaining cursor))
               (<= (+ size (logical-wire-field-owner-size owner)) +max-query-message-size+))
    (error "invalid logical receiver field length"))
  (let* ((stream (logical-wire-field-open owner))
         (offset (logical-wire-field-owner-size owner)))
    (unless (file-position stream offset) (error "cannot seek logical receiver scratch file"))
    (multiple-value-bind (sink metrics) (make-checked-output-sink size stream)
      (logical-wire-write-text cursor size nil sink)
      (multiple-value-bind (written crc) (funcall metrics)
        (unless (= written size) (error "invalid logical receiver field size"))
        (setf (logical-wire-field-owner-size owner) (+ offset size))
        (make-logical-wire-field :owner owner :offset offset :size size :crc crc)))))

(defun logical-wire-reserve-field (owner size)
  "Reserve a conservative resident charge before decoding one field."
  (sb-sys:without-interrupts
    (unless (logical-wire-field-owner-active-p owner)
      (error "logical field owner is closed"))
    (let* ((budget (logical-wire-field-owner-budget owner))
           (charge (+ 64 (* 4 size))))
      (when (<= (+ (logical-wire-field-budget-used budget) charge)
                (logical-wire-field-budget-limit budget))
        (incf (logical-wire-field-budget-used budget) charge)
        (incf (logical-wire-field-owner-resident-bytes owner) charge)
        t))))

(defun logical-wire-received-field (cursor size owner)
  "Return a string or a scoped slice for one text-format field."
  (cond
    ((null owner) (logical-wire-text cursor size))
    ((or (> size *logical-wire-field-spill-threshold*)
         (not (logical-wire-reserve-field owner size)))
     (logical-wire-field-capture owner cursor size))
    (t (logical-wire-text cursor size))))

(defun logical-wire-received-binary-bytea (cursor size owner)
  "Read a binary bytea as an owned bounded field or a small octet vector."
  (make-logical-binary-bytea
   :data (if (and owner (or (> size *logical-wire-field-spill-threshold*)
                            (not (logical-wire-reserve-field owner size))))
             (logical-wire-binary-field-capture owner cursor size)
             (logical-wire-octets cursor size))))

(defun logical-wire-field-visit (field output)
  "Verify FIELD and optionally write its decoded characters to OUTPUT."
  (let* ((owner (logical-wire-field-owner field))
         (stream (and (logical-wire-field-owner-active-p owner)
                      (logical-wire-field-owner-stream owner)))
         (size (logical-wire-field-size field)))
    (unless (and stream (<= (+ (logical-wire-field-offset field) size)
                            (logical-wire-field-owner-size owner)))
      (error "logical receiver field has expired"))
    (finish-output stream)
    (unless (file-position stream (logical-wire-field-offset field))
      (error "cannot seek logical receiver field"))
    (multiple-value-bind (sink metrics) (make-checked-output-sink size)
      (logical-wire-write-text (make-logical-wire-cursor :stream stream :remaining size)
                               size output sink)
      (multiple-value-bind (read-size crc) (funcall metrics)
        (unless (and (= read-size size) (= crc (logical-wire-field-crc field)))
          (error "logical receiver field checksum mismatch")))))
  (values))
