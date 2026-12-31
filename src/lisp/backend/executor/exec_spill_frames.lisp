;;;; Stream framing for hash records, sort runs and bounded merge reads.

(in-package #:pg)

(defconstant +hash-spill-int32-tag+ 1)
(defconstant +hash-spill-text-tag+ 2)
(defconstant +hash-spill-int32-record-bytes+ 9)

(defconstant +hash-spill-int64-tag+ 3)
(defconstant +hash-spill-int64-record-bytes+ 13)

(defconstant +hash-spill-uuid-tag+ 5)

(defconstant +hash-spill-inet4-tag+ 6)

(defconstant +hash-spill-inet6-tag+ 7)

(defun write-hash-spill-address-record (stream pathname tag bytes prefix source)
  "Encode one UUID or INET key and its single source identity."
  (let ((size (+ 5 (length bytes) (if prefix 1 0)))
        (state (hash-spill-state stream)))
    (query-temp-check-space pathname size)
    (hash-spill-write-octet stream state tag)
    (when prefix (hash-spill-write-octet stream state prefix))
    (hash-spill-write-bytes stream state bytes 0 (length bytes))
    (write-hash-spill-u32 stream state source)
    (query-temp-account-space pathname size stream)
    t))

(defun try-write-hash-spill-scalar-record (stream pathname value)
  "Encode a supported singleton key with one source identity and no origins."
  (when (and (consp value) (consp (cdr value)) (consp (cddr value)) (null (cdddr value))
             (null (second value)))
    (let ((row (first value))
          (presence (third value)))
      (when (and (typep row '(simple-vector 1)) (typep presence '(simple-vector 1))
                 (typep (svref presence 0) '(unsigned-byte 32)))
        (let ((key (svref row 0))
              (source (svref presence 0)))
          (typecase key
            ((signed-byte 64)
             (let* ((state (hash-spill-state stream))
                    (wide-p (not (typep key '(signed-byte 32))))
                    (size (if wide-p +hash-spill-int64-record-bytes+ +hash-spill-int32-record-bytes+)))
               (query-temp-check-space pathname size)
               (hash-spill-write-octet stream state (if wide-p +hash-spill-int64-tag+ +hash-spill-int32-tag+))
               (write-hash-spill-u32 stream state (ldb (byte 32 0) key))
               (when wide-p (write-hash-spill-u32 stream state (ldb (byte 32 32) key)))
               (write-hash-spill-u32 stream state source)
               (query-temp-account-space pathname size stream)
               t))
            (sql-uuid
             (write-hash-spill-address-record stream pathname +hash-spill-uuid-tag+
                                              (sql-uuid-bytes key) nil source))
            (pg.sql-types::sql-inet
             (multiple-value-bind (address prefix) (sql-inet-parts key)
               ;; The byte-span writer needs a simple array. The compact encoder
               ;; already copies any octet vector, including adjustable addresses.
               (when (typep address '(simple-array (unsigned-byte 8) (*)))
                 (let ((tag (ecase (length address)
                              (4 +hash-spill-inet4-tag+)
                              (16 +hash-spill-inet6-tag+))))
                   (write-hash-spill-address-record stream pathname tag address prefix source)))))))))))

(defconstant +hash-spill-compact-tag+ 4)

(defconstant +hash-spill-frame-limit+ +blcksz+
  "Bound compact hash spill scratch to one page per call, independent of partition count.")

(defun try-write-hash-spill-compact-record (stream pathname value)
  "Use bounded stack scratch so open partitions retain only their existing I/O buffers."
  (let ((buffer (make-array +hash-spill-frame-limit+ :element-type '(unsigned-byte 8))))
    (declare (dynamic-extent buffer))
    (let ((size (encode-query-sort-spill-item value buffer)))
      (when size
        (query-temp-check-space pathname (1+ size))
        (let ((state (hash-spill-state stream)))
          (hash-spill-write-octet stream state +hash-spill-compact-tag+)
          (hash-spill-write-bytes stream state buffer 0 size))
        (query-temp-account-space pathname (1+ size) stream)
        t))))

(defun read-hash-spill-compact-record (stream state)
  "Read one bounded frame through the existing buffered hash input."
  (let* ((high (hash-spill-read-octet stream state))
         (low (hash-spill-read-octet stream state))
         (size (and high low (logior (ash high 8) low))))
    (unless (and size (<= 3 size +hash-spill-frame-limit+))
      (error "Invalid compact hash spill frame length"))
    (let ((buffer (make-array +hash-spill-frame-limit+ :element-type '(unsigned-byte 8))))
      (declare (dynamic-extent buffer))
      (unless (= size (hash-spill-read-bytes stream state buffer 2 size))
        (error "Truncated compact hash spill frame"))
      (decode-query-sort-spill-item buffer size))))

(defun query-spill-write-record (stream value)
  (let* ((pathname (query-temp-path-for-stream stream))
         (hash-output-p (typep stream 'hash-spill-output))
         (output (cond
                   ((null pathname) stream)
                   ((and hash-output-p
                         (or (try-write-hash-spill-scalar-record stream pathname value)
                             (try-write-hash-spill-compact-record stream pathname value)))
                    (return-from query-spill-write-record nil))
                   (hash-output-p
                    (or (hash-spill-quota-writer stream)
                        (setf (hash-spill-quota-writer stream)
                              (make-instance 'query-temp-limited-character-stream
                                             :stream stream :pathname pathname))))
                   (t (make-instance 'query-temp-limited-character-stream
                                     :stream stream :pathname pathname)))))
    (let ((*print-pretty* nil)
          (*print-readably* t)
          (*print-circle* t)
          (*print-length* nil)
          (*print-level* nil)
          (*print-base* 10)
          (*print-radix* nil)
          (*package* (find-package '#:pg)))
      (when hash-output-p (write-char (code-char +hash-spill-text-tag+) output))
      (query-spill-write-value output value)
      (terpri output))))

(defun call-with-counted-query-spill-read (stream reader &optional (prefix-bytes 0))
  "Attribute spill bytes to the active execution, including a consumed prefix."
  (declare (dynamic-extent reader))
  (let* ((usage *statement-resource-usage*)
         (start (when (and usage (typep stream '(or file-stream hash-spill-input))) (file-position stream))))
    (multiple-value-prog1 (funcall reader)
      (when start
        (let ((end (file-position stream)))
          (when end
            (charge-statement-resource statement-resource-usage-spill-read-bytes (+ (- end start) prefix-bytes) usage)))))))

(defun query-spill-read-text-record (stream)
  (let ((*read-eval* nil)
        (*readtable* *query-spill-readtable*)
        (*package* (find-package '#:pg)))
    (let ((value (read stream nil +query-spill-eof+)))
      (if (eq value +query-spill-eof+)
          +query-spill-eof+
          (query-spill-decode value)))))

(defun read-hash-spill-address-record (stream state tag)
  "Read one UUID or INET key into owned storage and restore its source identity."
  (let* ((inet-p (/= tag +hash-spill-uuid-tag+))
         (width (if (= tag +hash-spill-inet4-tag+) 4 16))
         (prefix (when inet-p (hash-spill-read-octet stream state)))
         (bytes (make-array width :element-type '(unsigned-byte 8))))
    (unless (and (or (not inet-p) prefix)
                 (= width (hash-spill-read-bytes stream state bytes 0 width)))
      (error "Truncated hash spill address"))
    (let ((key (if inet-p (make-query-spill-inet bytes prefix) (%make-sql-uuid bytes)))
          (source (read-hash-spill-u32 stream state)))
      (list (vector key) nil (vector source)))))

(defun read-hash-spill-record (stream)
  (let ((tag (loop for character = (read-char stream nil nil)
                   unless (eql character #\Newline) return (and character (char-code character)))))
    (cond
      ((null tag) +query-spill-eof+)
      ((= tag +hash-spill-int32-tag+)
       (let* ((state (hash-spill-state stream))
              (key (read-hash-spill-u32 stream state))
              (source (read-hash-spill-u32 stream state)))
         (list (vector (signed-word-value key 32)) nil (vector source))))
      ((= tag +hash-spill-int64-tag+)
       (let* ((state (hash-spill-state stream))
              (low (read-hash-spill-u32 stream state))
              (high (read-hash-spill-u32 stream state))
              (source (read-hash-spill-u32 stream state))
              (signed-high (signed-word-value high 32)))
         (list (vector (logior low (ash signed-high 32))) nil (vector source))))
      ((or (= tag +hash-spill-uuid-tag+) (= tag +hash-spill-inet4-tag+) (= tag +hash-spill-inet6-tag+))
       (read-hash-spill-address-record stream (hash-spill-state stream) tag))
      ((= tag +hash-spill-compact-tag+)
       (read-hash-spill-compact-record stream (hash-spill-state stream)))
      ((= tag +hash-spill-text-tag+)
       (let ((value (query-spill-read-text-record stream)))
         (when (eq value +query-spill-eof+) (error "Truncated text hash spill record"))
         value))
      (t (error "Invalid hash spill record tag")))))

(defun query-spill-read-record (stream)
  (call-with-counted-query-spill-read
   stream
   (lambda ()
     (if (typep stream 'hash-spill-input)
         (read-hash-spill-record stream)
         (query-spill-read-text-record stream)))))

(declaim (inline write-compact-sort-spill-frame))

(defun write-compact-sort-spill-frame (stream pathname buffer start end)
  "Write one or more complete encoded frames and apply ordinary temporary-file accounting."
  (let ((size (- end start)))
    (query-temp-check-space pathname size)
    (write-sequence buffer stream :start start :end end)
    (query-temp-account-space pathname size stream)))

(defun compact-sort-frame-end (frames start)
  (+ start (logior (ash (aref frames start) 8) (aref frames (1+ start)))))

(defun write-text-sort-spill-item (stream pathname item &optional wire-text-slots)
  "Write the general representation after a compact encoding failed in an empty buffer."
  (query-temp-check-space pathname 1)
  (write-byte #xff stream)
  (query-temp-account-space pathname 1 stream)
  (query-spill-write-record
   stream
   (if wire-text-slots
       ;; The general format must retain the SQL text representation.
       (map 'vector (lambda (value slot)
                      (if (and (= slot 1) (typep value '(vector (unsigned-byte 8))))
                          (bytes->string value :compact-ascii-p t)
                          value))
            item wire-text-slots)
       item)))

(defun write-query-sort-spill-item (stream pathname buffer item &optional wire-text-slots)
  "Write ITEM to the owned sort run and account for its temporary-file bytes."
  (let ((size (encode-query-sort-spill-item item buffer 0 (length buffer) wire-text-slots)))
    (if size
        (write-compact-sort-spill-frame stream pathname buffer 0 size)
        (write-text-sort-spill-item stream pathname item wire-text-slots))))

(defstruct (sort-merge-frame (:constructor %make-sort-merge-frame (bytes slots)))
  bytes slots item)

(defun make-sort-merge-frame (capacity slots key-count)
  "Own one encoded frame and comparison item for an intermediate merge input."
  (let ((frame (%make-sort-merge-frame (make-array capacity :element-type '(unsigned-byte 8))
                                       slots)))
    (setf (sort-merge-frame-item frame)
          (make-query-sort-item 0 (make-array key-count) frame))
    frame))

(defun decode-sort-merge-frame (frame size header)
  "Decode only the comparison keys and preserve the original frame for writing."
  ;; The query-sort-item vector stores the sequence and keys in its first two slots.
  (let* ((bytes (sort-merge-frame-bytes frame))
         (item (sort-merge-frame-item frame))
         (sequence (decode-query-sort-spill-item bytes size nil 0
                                                 (sort-merge-frame-slots frame)
                                                 (svref item 1))))
    (when sequence
      (setf (aref bytes 0) header
            (aref bytes 1) (logand size 255)
            (svref item 0) sequence)
      item)))

(declaim (inline account-compact-spill-read))

(defun account-compact-spill-read (stream size)
  (when (and *statement-resource-usage*
             (typep stream '(or file-stream hash-spill-input)))
    (charge-statement-resource statement-resource-usage-spill-read-bytes size)))

(defun read-query-sort-spill-item (stream buffer &optional wire-text-slots merge-frame reusable-vector reuse-mode)
  "Read and account for one sort record, or return the spill EOF marker.
MERGE-FRAME is private to one intermediate input and reused only after its item is written."
  (let ((header (read-byte stream nil nil)))
    (cond
      ((null header) +query-spill-eof+)
      ((= header #xff)
       (call-with-counted-query-spill-read
        stream
        (lambda ()
          (let ((*read-eval* nil)
                (*readtable* *query-spill-readtable*)
                (*package* (find-package '#:pg)))
            (let ((item (read-preserving-whitespace stream)))
              (unless (eql (read-char stream nil nil) #\Newline)
                (error "Invalid sort spill record terminator"))
              (query-spill-decode item))))
        1))
      (t
       (let* ((size (logior (ash header 8) (read-byte stream)))
              (frame (and merge-frame (not wire-text-slots)
                          (<= size (length (sort-merge-frame-bytes merge-frame)))
                          merge-frame))
              (buffer (if frame (sort-merge-frame-bytes frame) buffer)))
         (unless (and (<= 3 size (length buffer))
                      (= size (read-sequence buffer stream :start 2 :end size)))
           (error "Invalid sort spill frame length"))
         ;; The validated frame length already includes the header bytes.
         (prog1 (or (when frame (decode-sort-merge-frame frame size header))
                    (decode-query-sort-spill-item buffer size wire-text-slots 0 nil nil reusable-vector (if (eq reuse-mode :envelope) 0 2)))
           (account-compact-spill-read stream size)))))))

(defun make-compact-spill-block-reader (stream buffer wire-text-slots)
  "Replay a sealed sequential spill until a text record requires the stream reader."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer))
  (let ((position 0)
        (end 0)
        (block-offset (file-position stream))
        (stream-reader-p nil))
    (declare (type fixnum position end))
    (labels ((refill ()
               (let ((remaining (- end position)))
                 (when (plusp remaining)
                   (replace buffer buffer :start2 position :end2 end))
                 (incf block-offset position)
                 (setf position 0
                       end (read-sequence buffer stream :start remaining))))
             (next ()
               (when (= position end)
                 (refill)
                 (when (zerop end) (return-from next +query-spill-eof+)))
               (when (= (aref buffer position) #xff)
                 ;; The fallback reads a textual record from the bivalent stream.
                 ;; Use the ordinary reader thereafter to avoid seeking per record.
                 (file-position stream (+ block-offset position))
                 (setf stream-reader-p t)
                 (return-from next (read-query-sort-spill-item stream buffer wire-text-slots)))
               (when (< (- end position) 2)
                 (refill)
                 (when (< end 2) (error 'end-of-file :stream stream)))
               (let ((size (logior (ash (aref buffer position) 8)
                                   (aref buffer (1+ position)))))
                 (unless (<= 3 size (length buffer))
                   (error "Invalid sort spill frame length"))
                 (when (< (- end position) size)
                   (refill)
                   (when (< end size) (error "Invalid sort spill frame length")))
                 (let ((start position))
                   (incf position size)
                   (prog1 (decode-query-sort-spill-item buffer position wire-text-slots start)
                     (account-compact-spill-read stream size))))))
      (lambda ()
        (if stream-reader-p
            (read-query-sort-spill-item stream buffer wire-text-slots)
            (next))))))
