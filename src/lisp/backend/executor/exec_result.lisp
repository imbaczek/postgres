;;;; Project result metadata and deliver rows to a frontend.

(in-package #:pg)

(defun target->result-column (target)
  (let* ((whole-row (expression-named-row-metadata (getf target :expr)))
         (oid (or (expression-named-row-type-oid (getf target :expr)) (type-oid (getf target :type))))
         (table-oid (or (getf whole-row :table-oid) (getf target :table-oid))))
    (make-result-column :name (getf target :name)
                        :table-oid table-oid
                        :attnum (if whole-row 0 (sql-result-column-attnum table-oid (getf target :attnum)))
                        :type-oid oid
                        :typlen (sql-expression-type-length (getf target :type))
                        :typmod (getf target :typmod)
                        :format 0)))

(defvar *select-suppress-description* nil)

(defvar *select-expected-result-columns* nil)

(defvar *select-frontend-output-p* nil
  "True while a read-only SELECT sends result rows to its frontend.
Only frontend I/O, not row construction, may park standby replay admission.")

(defmacro with-select-frontend-write ((stream) &body body)
  "Pair a standby SELECT socket park with its ClientWrite timing.
The generic wait wrapper also covers non-SELECT writes; this narrower scope
starts the wait after row encoding and ends it before admission is restored."
  (let ((output-stream (gensym "SELECT-STREAM-")))
    `(let ((,output-stream ,stream))
       (flet ((write-now ()
                (with-backend-client-write-wait (,output-stream) ,@body)))
         (declare (dynamic-extent #'write-now))
         (call-with-select-frontend-write ,output-stream #'write-now)))))

(defun write-frontend-frame-buffer (stream buffer end flush-p)
  "Write BUFFER through END and optionally flush STREAM.
END can be zero for a flush alone. Close STREAM if transmission fails."
  (when (backend-frontend-output-suppressed-p stream)
    (return-from write-frontend-frame-buffer nil))
  (let ((complete nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (sb-sys:with-local-interrupts
             (with-select-frontend-write (stream)
               (when (plusp end) (write-sequence buffer stream :end end))
               (when flush-p (force-output stream)))
             (setf complete t))
        (unless complete (ignore-errors (close stream :abort t)))))))

(defmacro with-frontend-frame-batch ((stream buffer used drain) &body body)
  "Keep complete frames in BUFFER through USED until (DRAIN flush-p).
STREAM and BUFFER name lexical variables. BUFFER may be allocated lazily.
Drain before any other message to this stream and even on a later row error."
  (let ((outer (gensym "OUTER")) (before (gensym "BEFORE"))
                                 (end (gensym "END")) (flush (gensym "FLUSH")) (destination (gensym "DESTINATION")))
    `(let ((,used 0) (,outer *before-frontend-message*))
       (labels ((,drain (,flush)
                  ;; The writer closes on failure. Never retry a partially sent run.
                  (sb-sys:without-interrupts
                    (let ((,end ,used))
                      (setf ,used 0)
                      (sb-sys:allow-with-interrupts
                        (write-frontend-frame-buffer ,stream ,buffer ,end ,flush)))))
                (,before (,destination)
                  (when ,outer (funcall ,outer ,destination))
                  (when (and (eq ,stream ,destination) (plusp ,used)) (,drain nil))))
         (declare (dynamic-extent #',before))
         (when ,outer (funcall ,outer ,stream))
         (let ((*before-frontend-message* #',before))
           (unwind-protect (progn ,@body)
             (when (plusp ,used) (,drain nil))))))))

(defun send-preflighted-row (stream values targets flush-p &optional copy-prefix)
  "Preflight every field before sending a DataRow or a binary COPY row.
For COPY the prefix contains the file header on the first row and zero
bytes thereafter. Keep one final byte private until all checks succeed."
  (multiple-value-bind (fields size encoded-p)
      (preflight-select-data-row values targets)
    (when (> (+ size (length copy-prefix)) #x7fffffff)
      (ereport "54000" "COPY frame exceeds the size limit"))
    (let ((complete nil) (last-byte nil)
                         (frame (and (not copy-prefix) encoded-p (make-select-data-row-frame size fields))))
      (labels ((emit (octets)
                 (when (plusp (length octets))
                   (with-select-frontend-write (stream)
                     (when last-byte (write-byte last-byte stream))
                     (when (> (length octets) 1)
                       (write-sequence octets stream :end (1- (length octets)))))
                   (setf last-byte (aref octets (1- (length octets)))))))
        (sb-sys:without-interrupts
          (unwind-protect
               (sb-sys:with-local-interrupts
                 (if frame
                     (with-select-frontend-write (stream)
                       (write-sequence frame stream))
                     (progn
                       (emit (vector (char-code (if copy-prefix #\d #\D))))
                       (emit (u32-to-bytes (+ size (length copy-prefix))))
                       (when copy-prefix (emit copy-prefix))
                       (emit (u16-to-bytes (length targets)))
                       (loop for field across fields do (emit-data-row-field field #'emit))
                       (unless last-byte (error "empty DataRow frame"))
                       (with-select-frontend-write (stream)
                         (write-byte last-byte stream))))
                 (when (or flush-p (null frame))
                   (with-select-frontend-write (stream)
                     (force-output stream)))
                 (setf complete t))
            (unless complete (ignore-errors (close stream :abort t))))))))
  (values))

(defun send-select-data-row (stream values targets &optional (flush-p t) frame-buffer)
  "Preflight every field, then write a DataRow.
FRAME-BUFFER, when supplied, is reusable scratch for small frames.
Small encoded frames may stay in the stream buffer when FLUSH-P is false.
Large fields are emitted in chunks and checked against their preflight values.
Close the stream on a failed write, since a partial frame cannot be retried."
  (check-select-data-row-layout values (length targets))
  (when frame-buffer
    (let ((end (encode-small-select-data-row values targets frame-buffer)))
      (when end
        (write-frontend-frame-buffer stream frame-buffer end flush-p)
        (return-from send-select-data-row (values)))))
  (send-preflighted-row stream values targets flush-p))

(defun send-select-row (stream row targets &optional (flush-p t) frame-buffer)
  (send-select-data-row stream (car row) targets flush-p frame-buffer))

(defvar *select-data-row-buffer-in-use-p* nil
  "Keep nested encoders from overwriting the backend buffer while a batch is pending.")

(defun select-data-row-buffer ()
  (let ((backend (unless *select-data-row-buffer-in-use-p* *backend*)))
    (or (and backend (backend-select-data-row-buffer backend))
        (let ((buffer (make-array +select-data-row-buffer-size+
                                  :element-type '(unsigned-byte 8))))
          (when backend
            (setf (backend-select-data-row-buffer backend) buffer))
          buffer))))

(defun send-select-row-frame (stream row targets flush-p)
  "Send a single frame immediately, borrowing the backend buffer only
while no outer encoder owns it. Oversized fields still use streaming."
  (let ((buffer (and *backend* (not *select-data-row-buffer-in-use-p*)
                     ;; A failed attempt would render large composites twice.
                     (loop for value across row
                           never (or (sql-array-p value) (sql-record-p value)))
                     (select-data-row-buffer)))
        (*select-data-row-buffer-in-use-p* t))
    (send-select-data-row stream row targets flush-p buffer)))

;; Keep the producer and its two local frame writers in one call frame.
(declaim (inline call-with-select-row-batch))

(defun call-with-select-row-batch (stream targets flush-p function)
  "Give FUNCTION a row writer taking values and a zero-based index, and a
writer for encoded runs. Send the first row promptly. Batch the remaining complete frames
in a private or leased buffer. Drain before another message or a borrowed run."
  (declare (dynamic-extent function))
  (let ((width (length targets)) (buffer nil) (packed nil) (integer-text-p nil)
                                 (*select-data-row-buffer-in-use-p* *select-data-row-buffer-in-use-p*))
    (with-frontend-frame-batch (stream buffer used drain)
      (flet ((emit (row index)
               (when (zerop index)
                 (return-from emit (send-select-row-frame stream row targets flush-p)))
               (check-select-data-row-layout row width)
               (unless buffer
                 ;; As in printtup_prepare_info, inspect the target list once.
                 (setf integer-text-p (and (every #'zerop *select-result-formats*)
                                           (every (lambda (target)
                                                    (member (getf target :type) '(:int2 :int4 :int8)))
                                                  targets))
                       buffer (select-data-row-buffer)
                       *select-data-row-buffer-in-use-p* t))
               (let ((end (if integer-text-p
                              (encode-integer-text-data-row row buffer used)
                              (encode-small-select-data-row row targets buffer used))))
                 (when (and (null end) (plusp used))
                   (drain nil)
                   (setf end (encode-small-select-data-row row targets buffer)))
                 (if end
                     (setf used end)
                     (send-select-data-row stream row targets nil))))
             (emit-run (octets)
               (check-type octets (vector (unsigned-byte 8)))
               (setf packed t)
               (when (plusp used) (drain nil))
               (write-frontend-frame-buffer stream octets (length octets) nil)))
        (declare (dynamic-extent #'emit #'emit-run))
        (multiple-value-prog1
            (funcall function #'emit #'emit-run)
          (when (or buffer packed) (drain flush-p)))))))
