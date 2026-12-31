;;;; Bounded UTF-8 output for SQL values, wire frames and replication.

(in-package #:pg)

(defun emit-output-octets (buffer octets)
  (if (functionp buffer)
      (funcall buffer octets)
      (loop for byte across octets do (vector-push-extend byte buffer)))
  buffer)

(defclass utf8-output-stream (sb-gray:fundamental-character-output-stream)
  ((buffer :initarg :buffer :reader utf8-output-buffer)
   (characters :initarg :characters :initform (make-array 4096 :element-type 'character :fill-pointer 0)
               :reader utf8-output-characters)
   (size :initform 0 :accessor utf8-output-size)))

(defun emit-utf8-span (stream string start end)
  "Count a bounded UTF-8 block after the sink accepts it."
  (let ((buffer (utf8-output-buffer stream)))
    (incf (utf8-output-size stream)
          (if buffer
              (let ((octets (sb-ext:string-to-octets string :start start :end end :external-format :utf-8)))
                (emit-output-octets buffer octets)
                (length octets))
              (utf8-span-size string start end)))))

(defun flush-utf8-output (stream)
  (let ((characters (utf8-output-characters stream)))
    (unless (zerop (length characters))
      (emit-utf8-span stream characters 0 (length characters))
      (setf (fill-pointer characters) 0))))

(defmethod sb-gray:stream-write-char ((stream utf8-output-stream) character)
  (let ((characters (utf8-output-characters stream)))
    (vector-push character characters)
    (when (= (length characters) (array-total-size characters))
      (flush-utf8-output stream)))
  character)

(defun write-utf8-blocks (stream string start end &key reject-nul-p direct-limit)
  "Batch full blocks directly and retain partial blocks for the next write.
Check each span after any callbacks that may have changed the remaining input.
DIRECT-LIMIT may exceed the character scratch size for a sink that accepts
larger blocks. Both bounds are at most 4096 characters."
  (let* ((end (or end (length string)))
         (characters (utf8-output-characters stream))
         (capacity (array-total-size characters)))
    (loop while (< start end)
          do (let* ((used (fill-pointer characters))
                    (direct (and (zerop used) (>= (- end start) capacity)))
                    (count (min (if direct (or direct-limit capacity) (- capacity used)) (- end start)))
                    (next (+ start count)))
               (when (and reject-nul-p (position (code-char 0) string :start start :end next))
                 (error "SQL query contains a null byte"))
               (if direct
                   (emit-utf8-span stream string start next)
                   (let ((filled (+ used count)))
                     (setf (fill-pointer characters) filled)
                     (replace characters string :start1 used :start2 start :end2 next)
                     (when (= filled capacity)
                       (flush-utf8-output stream))))
               (setf start next))))
  string)

(defmethod sb-gray:stream-write-string ((stream utf8-output-stream) string
                                        &optional (start 0) end)
  ;; Subclasses can validate characters or check limits in STREAM-WRITE-CHAR.
  (if (eq (class-of stream) (load-time-value (find-class 'utf8-output-stream)))
      (write-utf8-blocks stream string start end)
      (call-next-method)))

(defmacro with-utf8-output ((out sink &key (class ''utf8-output-stream) capacity) &body body)
  "Emit UTF-8 blocks to SINK or just count them when SINK is NIL.
Flush the final partial block only on success and return the byte count.
A small constant CAPACITY keeps private frame attempts inexpensive."
  (when capacity (check-type capacity (integer 1 4096)))
  `(let ((,out (make-instance ,class :buffer ,sink
                              ,@(when capacity
                                  `(:characters (make-array ,capacity :element-type 'character :fill-pointer 0))))))
     ,@body
     (flush-utf8-output ,out)
     (utf8-output-size ,out)))
