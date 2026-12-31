;;;; Decode fragmented WAL records and assemble bounded logical events.
(in-package #:pg)

(defun logical-fragment-payload-p (payload)
  "Recognize the reserved fragment tag, which cannot be a valid legacy index."
  (and (>= (length payload) 4)
       (= (logical-read-u32 (make-logical-cursor :bytes payload)) +logical-fragment-tag+)))

(defun logical-decode-fragment (payload)
  "Decode a fragment header and bytes without assembling or trusting its total."
  (let* ((cursor (make-logical-cursor :bytes payload))
         (tag (logical-read-u32 cursor))
         (index (logical-read-u32 cursor))
         (count (logical-read-u32 cursor))
         (total (logical-read-u32 cursor))
         (offset (logical-read-u32 cursor))
         (size (logical-read-u32 cursor)))
    (unless (and (= tag +logical-fragment-tag+) (plusp count) (< index count)
                 (plusp total) (plusp size) (<= (+ offset size) total)
                 (= (+ +logical-fragment-header-size+ size) (length payload)))
      (error "invalid logical WAL fragment payload"))
    (values index count total offset (logical-read-octets cursor size))))

(defstruct (logical-fragment-assembler
            (:constructor make-logical-fragment-assembler (limit)))
  limit (bytes 0) buffer (received 0))

(defun logical-assemble-event-fragment (state total offset bytes)
  "Append one validated fragment; return the completed event or NIL.
LIMIT bounds the total declared bytes across the batch before allocation."
  (let ((size (length bytes))
        (buffer (logical-fragment-assembler-buffer state)))
    (unless (and (typep bytes '(vector (unsigned-byte 8)))
                 (integerp total) (plusp total)
                 (integerp offset) (not (minusp offset))
                 (plusp size) (<= (+ offset size) total))
      (error "invalid logical WAL fragment bounds"))
    (cond
      (buffer
       (unless (and (= total (length buffer))
                    (= offset (logical-fragment-assembler-received state)))
         (error "logical WAL fragments are out of order")))
      (t
       (unless (zerop offset)
         (error "logical WAL event does not start at offset zero"))
       (let ((next (+ total (logical-fragment-assembler-bytes state))))
         (when (> next (logical-fragment-assembler-limit state))
           (error "logical WAL transaction exceeds its change limit"))
         (setf buffer (make-array total :element-type '(unsigned-byte 8)))
         (setf (logical-fragment-assembler-bytes state) next
               (logical-fragment-assembler-buffer state) buffer))))
    (replace buffer bytes :start1 offset)
    (setf (logical-fragment-assembler-received state) (+ offset size))
    (when (= (+ offset size) total)
      (setf (logical-fragment-assembler-buffer state) nil
            (logical-fragment-assembler-received state) 0)
      buffer)))

(defun logical-finish-fragment-assembly (state)
  "Require an event boundary before accepting a transaction terminal."
  (when (logical-fragment-assembler-buffer state)
    (error "logical WAL transaction ends within an event"))
  (values))
