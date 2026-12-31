;;;; Independent materialized reference encoders for WAL replay and boundary tests.

(in-package #:pg)

(defstruct logical-fragment event start end)

(defun logical-plan-event-fragments (events fragment-limit transaction-limit)
  "Plan slices of ordered EVENTS without copying their octets.
Reject oversized transactions before any WAL record is published."
  (unless (and (integerp fragment-limit) (plusp fragment-limit)
               (integerp transaction-limit) (plusp transaction-limit))
    (error "invalid logical fragmentation limits"))
  (let ((total 0) (fragments '()))
    (dolist (event events)
      (let ((size (length event)))
        (unless (plusp size) (error "empty logical WAL event"))
        (incf total size)
        (when (> total transaction-limit)
          (error "logical transaction exceeds its WAL change limit"))
        (loop for start from 0 below size by fragment-limit
              for end = (min size (+ start fragment-limit))
              do (push (make-logical-fragment :event event :start start :end end)
                       fragments))))
    (nreverse fragments)))

(defun logical-encode-fragment (index count fragment)
  "Encode one planned slice with its batch position and event bounds."
  (let* ((event (logical-fragment-event fragment))
         (start (logical-fragment-start fragment))
         (end (logical-fragment-end fragment))
         (buffer (make-array 0 :element-type '(unsigned-byte 8)
                               :adjustable t :fill-pointer 0)))
    (unless (and (integerp index) (integerp count) (<= 0 index) (< index count)
                 (typep event '(vector (unsigned-byte 8)))
                 (integerp start) (integerp end) (<= 0 start) (< start end)
                 (<= end (length event)))
      (error "invalid logical WAL fragment"))
    (logical-write-u32 buffer +logical-fragment-tag+)
    (logical-write-u32 buffer index)
    (logical-write-u32 buffer count)
    (logical-write-u32 buffer (length event))
    (logical-write-u32 buffer start)
    (logical-write-u32 buffer (- end start))
    (loop for position from start below end
          do (vector-push-extend (aref event position) buffer))
    buffer))

(defun logical-encode-chunk (index count events)
  (let ((buffer (make-array 0 :element-type '(unsigned-byte 8)
                              :adjustable t :fill-pointer 0)))
    (logical-write-u32 buffer index)
    (logical-write-u32 buffer count)
    (logical-write-u32 buffer (length events))
    (dolist (event events)
      (logical-write-u32 buffer (length event))
      (emit-output-octets buffer event))
    buffer))
