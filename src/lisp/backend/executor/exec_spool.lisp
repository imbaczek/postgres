;;;; Replayable row spools, scroll offsets and join match maps.

(in-package #:pg)

(defstruct (query-row-spool (:constructor %make-query-row-spool))
  (rows nil)
  (count 0)
  (memory-bytes 0)
  (memory-limit (effective-query-work-memory-bytes))
  pathname
  output-stream
  sealed-p
  scroll-p
  (scroll-anchor-index 0)
  (scroll-anchor-offset 0)
  hash-spill-p
  compact-p
  wire-text-slots
  (compact-buffer-size +query-sort-spill-buffer-size+)
  compact-output-buffer
  (recent-count 0)
  (recent-end 0)
  indexed-p
  index-pathname
  index-stream
  index-buffer)

(defun make-query-row-spill-buffer (spool)
  "Use the same frame capacity for each reader, even after sealing frees the writer."
  (make-query-sort-spill-buffer (query-row-spool-compact-buffer-size spool)))

(defun make-query-row-spool (&optional (memory-limit (effective-query-work-memory-bytes)) hash-spill-p scroll-p)
  (%make-query-row-spool :memory-limit (max 1 memory-limit)
                         :hash-spill-p hash-spill-p :scroll-p scroll-p))

(defun make-compact-query-row-spool (&optional (memory-limit (effective-query-work-memory-bytes)) indexed-p)
  "Use compact spill records and, when INDEXED-P, record their byte offsets."
  (%make-query-row-spool :memory-limit (max 1 memory-limit) :compact-p t :indexed-p indexed-p))

(defconstant +query-scroll-spool-footer-size+ 17)

(defun append-query-row-spool-offset (spool offset)
  (let ((stream (query-row-spool-index-stream spool))
        (pathname (query-row-spool-index-pathname spool))
        (buffer (query-row-spool-index-buffer spool)))
    (query-temp-check-space pathname (length buffer))
    (page-set-u64 buffer 0 offset)
    (write-sequence buffer stream)
    (query-temp-account-space pathname (length buffer) stream)))

(defun query-row-spool-offset (spool index)
  "Return the byte position of a spilled row. Preserve append position for an open spool."
  (check-type index (integer 0 *))
  (when (>= index (query-row-spool-count spool))
    (return-from query-row-spool-offset nil))
  (let* ((stream (query-row-spool-index-stream spool))
         (buffer (query-row-spool-index-buffer spool))
         (append-position (unless (query-row-spool-sealed-p spool)
                            (finish-output stream)
                            (file-position stream))))
    (unwind-protect
         (progn
           (file-position stream (* index (length buffer)))
           (call-with-counted-query-spill-read
            stream (lambda ()
                     (unless (= (read-sequence buffer stream) (length buffer))
                       (error "Truncated query spool offset index"))
                     (page-u64 buffer 0))))
      (when append-position (file-position stream append-position)))))

(defun recent-spool-offset-position (buffer ordinal)
  "The first cached frame's offset occupies the final two bytes."
  (- (length buffer) (* 2 ordinal)))

(defun write-compact-spool-row (spool stream row)
  "Keep recent indexed frames in the existing writer buffer until it fills.
Frames grow from the front and their starting offsets from the back.
Return a cached frame's end for publication after the index write.
Every frame still goes to disk and through the normal quota checks."
  (let ((buffer (or (query-row-spool-compact-output-buffer spool)
                    (setf (query-row-spool-compact-output-buffer spool)
                          (make-query-row-spill-buffer spool))))
        (path (query-row-spool-pathname spool))
        (slots (query-row-spool-wire-text-slots spool)))
    (when (and (query-row-spool-indexed-p spool) (<= (length buffer) #x10000))
      (let* ((count (1+ (query-row-spool-recent-count spool)))
             (start (query-row-spool-recent-end spool))
             (limit (recent-spool-offset-position buffer count))
             (size (encode-query-sort-spill-item row buffer start limit slots)))
        (when size
          (let ((end (+ start size)))
            (write-compact-sort-spill-frame stream path buffer start end)
            (page-set-u16 buffer limit start)
            (return-from write-compact-spool-row end)))
        ;; Retry with the entire buffer, including space for the offset table.
        (setf (query-row-spool-recent-count spool) 0
              (query-row-spool-recent-end spool) 0)))
    (write-query-sort-spill-item stream path buffer row slots)
    nil))

(defun recent-spool-frame-start (spool index)
  "Locate an unsealed spill frame without moving any reader's file cursor."
  (let* ((count (query-row-spool-recent-count spool))
         (first (- (query-row-spool-count spool) count))
         (buffer (query-row-spool-compact-output-buffer spool)))
    (when (and buffer (<= first index) (< index (query-row-spool-count spool)))
      (page-u16 buffer (recent-spool-offset-position buffer (1+ (- index first)))))))

(defun decode-recent-spool-frame (spool start)
  "Decode an owned result so a later append can reuse the writer buffer."
  (let* ((buffer (query-row-spool-compact-output-buffer spool))
         (size (logior (ash (aref buffer start) 8) (aref buffer (1+ start)))))
    (decode-query-sort-spill-item buffer (+ start size) nil start)))

(defun query-row-spool-write-row (spool row)
  "Write a normal spill record, with a backward link for a scroll spool."
  (let* ((stream (query-row-spool-output-stream spool))
         (start (when (or (query-row-spool-scroll-p spool) (query-row-spool-index-stream spool))
                  (file-position stream))))
    (let ((end (if (query-row-spool-compact-p spool)
                   (write-compact-spool-row spool stream row)
                   (progn (query-spill-write-record stream row) nil))))
      (when (query-row-spool-index-stream spool)
        (append-query-row-spool-offset spool start)
        (when end
          (incf (query-row-spool-recent-count spool))
          (setf (query-row-spool-recent-end spool) end))))
    (when (query-row-spool-scroll-p spool)
      ;; The ASCII footer has a fixed byte width even for multibyte row values.
      (let ((output (make-instance 'query-temp-limited-character-stream
                                   :stream stream :pathname (query-row-spool-pathname spool))))
        (format output "~16,'0x~%" start)))))

(defun query-row-spool-spill (spool)
  "Move buffered rows to a query temporary file in their original order.
Publish the pathname and stream with interrupts masked so spool cleanup owns
both before writing can be interrupted."
  (unless (query-row-spool-output-stream spool)
    (sb-sys:without-interrupts
      (multiple-value-bind (pathname stream) (open-query-temp-output (query-row-spool-compact-p spool)
                                                                     (query-row-spool-hash-spill-p spool))
        (setf (query-row-spool-pathname spool) pathname
              (query-row-spool-output-stream spool) stream))
      (when (query-row-spool-indexed-p spool)
        (multiple-value-bind (pathname stream) (open-query-temp-io)
          (setf (query-row-spool-index-pathname spool) pathname
                (query-row-spool-index-stream spool) stream
                (query-row-spool-index-buffer spool) (make-array 8 :element-type '(unsigned-byte 8))))))
    (let ((rows (nreverse (query-row-spool-rows spool)))
          (complete nil))
      (unwind-protect
           (progn
             (dolist (row rows)
               (query-row-spool-write-row spool row))
             (setf complete t))
        ;; A partially written prefix is not a suffix of the resident rows.
        (unless complete
          (setf (query-row-spool-recent-count spool) 0
                (query-row-spool-recent-end spool) 0))))
    (setf (query-row-spool-rows spool) nil
          (query-row-spool-memory-bytes spool) 0))
  spool)

(defun sequential-compact-replay-p (spool)
  (and (query-row-spool-compact-p spool)
       (not (query-row-spool-indexed-p spool))
       (not (query-row-spool-wire-text-slots spool))))

(defun replay-buffer-limit (spool)
  "Keep the default frame size for small budgets and cap growth at one quarter."
  (max +query-sort-spill-buffer-size+
       (min +query-compact-spill-max-frame-size+
            (floor (query-row-spool-memory-limit spool) 4))))

(defun spill-query-replay-rows (spool incoming)
  "Select a sequential replay format before opening the spill file.
Start with the capacity selected for retained rows. If the incoming
row needs a larger frame, try the spool limit. The chosen capacity
remains fixed once the writer opens."
  (when (sequential-compact-replay-p spool)
    (let ((buffer (make-query-row-spill-buffer spool))
          (limit (replay-buffer-limit spool)))
      (flet ((fits (item)
               (check-for-interrupts)
               (encode-query-sort-spill-item item buffer)))
        (unless (or (fits incoming)
                    (and (> limit (length buffer))
                         (progn
                           (setf buffer (make-query-sort-spill-buffer limit))
                           (fits incoming)))
                    (some #'fits (query-row-spool-rows spool)))
          (setf buffer nil)))
      (if buffer
          (setf (query-row-spool-compact-buffer-size spool) (length buffer)
                (query-row-spool-compact-output-buffer spool) buffer)
          (setf (query-row-spool-compact-p spool) nil))))
  (query-row-spool-spill spool))

(defun query-row-spool-append (spool row &optional (spill #'query-row-spool-spill) temp-owner copy-row)
  "Retain ROW, using SPILL when the spool first needs a file.
TEMP-OWNER lets a producer under a different scope append in memory
without switching scopes. Open and write spill files under TEMP-OWNER.
If COPY-ROW is supplied, use it only when retaining a borrowed row in memory.
Spill writers finish encoding borrowed rows before returning.
Return the row index and, for an in-memory row, its charge in bytes."
  (declare (dynamic-extent spill copy-row))
  (when (query-row-spool-sealed-p spool)
    (error "Cannot append to a sealed query row spool"))
  (let* ((output (query-row-spool-output-stream spool))
         (row-bytes (unless (or output (query-row-spool-hash-spill-p spool))
                      (if (query-row-spool-compact-p spool)
                          (compact-query-row-charge row (query-row-spool-wire-text-slots spool))
                          (query-spill-record-size row))))
         (spill-p (and (not output)
                       (or (query-row-spool-hash-spill-p spool)
                           (> (+ row-bytes (query-row-spool-memory-bytes spool))
                              (query-row-spool-memory-limit spool))))))
    (flet ((append-row ()
             (when spill-p (funcall spill spool))
             (if (query-row-spool-output-stream spool)
                 (query-row-spool-write-row spool row)
                 (progn
                   (push (if copy-row (funcall copy-row row) row) (query-row-spool-rows spool))
                   (incf (query-row-spool-memory-bytes spool) row-bytes)))))
      (declare (inline append-row) (dynamic-extent #'append-row))
      (if (and temp-owner (or output spill-p))
          (call-with-query-temp-owner temp-owner #'append-row nil)
          (append-row)))
    (values (prog1 (query-row-spool-count spool)
              (incf (query-row-spool-count spool)))
            (unless (query-row-spool-output-stream spool) row-bytes))))

(defun query-row-spool-seal (spool)
  "Close the output successfully before marking SPOOL ready for reading."
  (unless (query-row-spool-sealed-p spool)
    (when (query-row-spool-output-stream spool)
      (finish-query-temp-stream (query-row-spool-output-stream spool) t)
      (setf (query-row-spool-output-stream spool) nil))
    (when (query-row-spool-index-stream spool)
      (finish-output (query-row-spool-index-stream spool)))
    (setf (query-row-spool-compact-output-buffer spool) nil
          (query-row-spool-sealed-p spool) t))
  spool)

(defun close-query-row-spool (spool)
  "Abort any remaining spool output; the file scope retains unresolved ownership."
  (when (query-row-spool-output-stream spool)
    (abort-query-temp-stream (query-row-spool-output-stream spool)
                             (query-row-spool-pathname spool))
    (setf (query-row-spool-output-stream spool) nil))
  (let ((index (query-row-spool-index-stream spool))
        (pathname (query-row-spool-index-pathname spool)))
    (when index
      (abort-query-temp-stream index pathname)
      (setf (query-row-spool-index-stream spool) nil))
    (when pathname
      (delete-query-temp-file pathname)
      (setf (query-row-spool-index-pathname spool) nil)))
  (setf (query-row-spool-compact-output-buffer spool) nil
        (query-row-spool-index-buffer spool) nil)
  (values))

(defun discard-query-row-spool (spool)
  "Close an unshared spool and release its file quota now. Closing alone
leaves the data file available for adoption until the query scope ends."
  (unwind-protect (close-query-row-spool spool)
    (when (query-row-spool-pathname spool)
      (delete-query-temp-file (query-row-spool-pathname spool)))))

(defmacro with-query-spill-resource
    ((resource constructor closer &optional (memory-limit nil memory-limit-p))
     &body body)
  "Bind a spill resource and always call CLOSER, including on nonlocal exit."
  (let ((constructor-form (if memory-limit-p
                              `(,constructor ,memory-limit)
                              `(,constructor))))
    `(let ((,resource ,constructor-form))
       (unwind-protect
            (progn ,@body)
         (,closer ,resource)))))

(defmacro with-query-row-spool
    ((spool &optional (memory-limit nil memory-limit-p)) &body body)
  `(with-query-spill-resource
       (,spool make-query-row-spool close-query-row-spool
               ,@(when memory-limit-p (list memory-limit)))
     ,@body))

(defun query-scroll-spool-previous-offset (stream)
  "Find the preceding record from the byte boundary after its footer."
  (let* ((end (file-position stream))
         (footer (- end +query-scroll-spool-footer-size+)))
    (unless (and (>= footer 0) (file-position stream footer))
      (error "Invalid scroll spill footer position"))
    (let* ((line (read-line stream nil nil))
           (start (and line (= (length line) (1- +query-scroll-spool-footer-size+))
                       (parse-integer line :radix 16 :junk-allowed nil))))
      (unless (and start (<= 0 start) (< start footer) (file-position stream start))
        (error "Invalid scroll spill record offset"))
      start)))

(defun map-query-scroll-spool-range (spool start end function)
  "Visit cached zero-based rows START through END inclusive, in either direction."
  (let ((count (query-row-spool-count spool)))
    (unless (and (query-row-spool-scroll-p spool) (<= 0 start (1- count)) (<= 0 end (1- count)))
      (error "Scroll spool range is outside cached rows"))
    (if (query-row-spool-pathname spool)
        (progn
          (when (query-row-spool-output-stream spool)
            (finish-output (query-row-spool-output-stream spool)))
          (with-query-temp-input (stream (query-row-spool-pathname spool))
            (labels ((next-record ()
                       (prog1 (query-spill-read-record stream)
                         (when (eql (peek-char nil stream nil nil) #\Newline)
                           (read-char stream))
                         (let ((footer (read-line stream nil nil)))
                           (unless (and footer (= (length footer) (1- +query-scroll-spool-footer-size+)))
                             (error "Invalid scroll spill footer")))))
                     (prior-record ()
                       (let ((offset (query-scroll-spool-previous-offset stream)))
                         (prog1 (query-spill-read-record stream)
                           (file-position stream offset))))
                     (visit (reader)
                       (check-for-interrupts)
                       (let ((row (funcall reader)))
                         (when (eq row +query-spill-eof+) (error "Scroll spool ended early"))
                         row)))
              (let* ((ascending-p (<= start end))
                     (boundary (if ascending-p start (1+ start)))
                     (anchor (query-row-spool-scroll-anchor-index spool))
                     (index (cond ((<= (abs (- boundary anchor)) (min boundary (- count boundary)))
                                   (file-position stream (query-row-spool-scroll-anchor-offset spool))
                                   anchor)
                                  ((<= boundary (- count boundary)) 0)
                                  (t (file-position stream :end) count))))
                (loop repeat (max 0 (- boundary index)) do (visit #'next-record))
                (loop repeat (max 0 (- index boundary))
                      do (check-for-interrupts) (query-scroll-spool-previous-offset stream))
                (loop repeat (1+ (abs (- end start)))
                      do (funcall function (visit (if ascending-p #'next-record #'prior-record))))
                (setf (query-row-spool-scroll-anchor-index spool) (if ascending-p (1+ end) end)
                      (query-row-spool-scroll-anchor-offset spool) (file-position stream))))))
        (let* ((ascending-p (<= start end))
               (rows (query-row-spool-rows spool))
               (first (if ascending-p start (- count start 1))))
          (loop repeat (1+ (abs (- end start)))
                for row in (nthcdr first (if ascending-p (reverse rows) rows))
                do (check-for-interrupts) (funcall function row)))))
  (values))

(defun map-query-row-spool-prefix (spool callback)
  ;; Snapshot the record count and flush an active writer before reading.  Values
  ;; passed to CALLBACK are borrowed; callers retaining them must copy them.
  ;; Unlike map-query-row-spool, this does not require a sealed spool.
  (let ((count (query-row-spool-count spool)))
    (if (query-row-spool-pathname spool)
        (let* ((compact-p (query-row-spool-compact-p spool))
               (buffer (when compact-p (make-query-row-spill-buffer spool))))
          (when (query-row-spool-output-stream spool)
            (finish-output (query-row-spool-output-stream spool)))
          (with-query-temp-input (stream (query-row-spool-pathname spool)
                                         compact-p (query-row-spool-hash-spill-p spool))
            (dotimes (index count)
              (check-for-interrupts)
              (let ((row (if compact-p
                             (read-query-sort-spill-item stream buffer)
                             (query-spill-read-record stream))))
                (when (eq row +query-spill-eof+) (error "Query spool prefix ended early"))
                (when (eq (funcall callback row index) :stop)
                  (return-from map-query-row-spool-prefix :stop))))))
        (loop for row in (reverse (query-row-spool-rows spool))
              for index below count
              do (check-for-interrupts)
                 (when (eq (funcall callback row index) :stop)
                   (return-from map-query-row-spool-prefix :stop))))
    (values)))

(defun map-query-row-spool (spool callback)
  (unless (query-row-spool-sealed-p spool)
    (error "Cannot read an unsealed query row spool"))
  (if (query-row-spool-pathname spool)
      (let* ((compact-p (query-row-spool-compact-p spool))
             (buffer (when compact-p (make-query-row-spill-buffer spool))))
        (with-query-temp-input (stream (query-row-spool-pathname spool)
                                       compact-p (query-row-spool-hash-spill-p spool))
          (loop for index from 0
                for row = (if compact-p
                              (read-query-sort-spill-item stream buffer)
                              (query-spill-read-record stream))
                until (eq row +query-spill-eof+)
                do (when (eq (funcall callback row index) :stop)
                     (return-from map-query-row-spool :stop)))
          (values)))
      (loop for row in (reverse (query-row-spool-rows spool))
            for index from 0
            do (when (eq (funcall callback row index) :stop)
                 (return-from map-query-row-spool :stop))
            finally (return (values)))))

(defstruct (query-match-map (:constructor %make-query-match-map))
  (bytes (make-array 0 :element-type '(unsigned-byte 8)
                       :adjustable t :fill-pointer 0))
  (count 0)
  (memory-limit 1)
  pathname
  hash-spill-p
  io-stream
  (finished-p nil))

(defun make-query-match-map (&optional (memory-limit (effective-query-work-memory-bytes)) hash-spill-p expected-count)
  (let ((limit (max 1 memory-limit)))
    (%make-query-match-map
     :memory-limit limit :hash-spill-p hash-spill-p
     :bytes (make-array (min (or expected-count 0) limit)
                        :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))))

(defun query-match-map-spill (match-map)
  (unless (query-match-map-io-stream match-map)
    (multiple-value-bind (pathname stream) (open-query-temp-io (query-match-map-hash-spill-p match-map))
      (setf (query-match-map-pathname match-map) pathname
            (query-match-map-io-stream match-map) stream)
      (let* ((bytes (query-match-map-bytes match-map))
             (byte-count (length bytes)))
        (query-temp-check-space pathname byte-count)
        (write-sequence bytes stream)
        (query-temp-account-space pathname byte-count stream))
      (setf (query-match-map-bytes match-map)
            (make-array 0 :element-type '(unsigned-byte 8)
                          :adjustable t :fill-pointer 0))))
  match-map)

(defun query-match-map-append (match-map)
  (when (query-match-map-finished-p match-map)
    (error "Cannot append to a finished query match map"))
  (when (and (null (query-match-map-io-stream match-map))
             (>= (fill-pointer (query-match-map-bytes match-map))
                 (query-match-map-memory-limit match-map)))
    (query-match-map-spill match-map))
  (if (query-match-map-io-stream match-map)
      (let* ((stream (query-match-map-io-stream match-map))
             (pathname (query-temp-path-for-stream stream)))
        (query-temp-check-space pathname 1)
        (file-position stream (query-match-map-count match-map))
        (write-byte 0 stream)
        (query-temp-account-space pathname 1 stream))
      (let* ((bytes (query-match-map-bytes match-map))
             (capacity (array-total-size bytes)))
        ;; Keep the backing vector within the limit as well as its filled prefix.
        (when (= (fill-pointer bytes) capacity)
          (setf bytes (adjust-array bytes (min (query-match-map-memory-limit match-map)
                                               (max 1 (* 2 capacity))))
                (query-match-map-bytes match-map) bytes))
        (vector-push 0 bytes)))
  (prog1 (query-match-map-count match-map)
    (incf (query-match-map-count match-map))))

(defun query-match-map-mark (match-map index &optional (value 1))
  (unless (<= 0 index (1- (query-match-map-count match-map)))
    (error "Query match-map index is out of bounds: ~a" index))
  (if (query-match-map-io-stream match-map)
      (progn
        (file-position (query-match-map-io-stream match-map) index)
        (write-byte value (query-match-map-io-stream match-map))
        (charge-statement-resource statement-resource-usage-spill-written-bytes))
      (setf (aref (query-match-map-bytes match-map) index) value))
  (values))

(defun query-match-map-finish (match-map)
  (when (query-match-map-io-stream match-map)
    (finish-output (query-match-map-io-stream match-map)))
  (setf (query-match-map-finished-p match-map) t)
  match-map)

(defun query-match-map-byte (match-map index)
  "Read a cached byte, including while entries are still being appended."
  (unless (<= 0 index (1- (query-match-map-count match-map)))
    (error "Query match-map index is out of bounds: ~a" index))
  (if (query-match-map-io-stream match-map)
      (let ((stream (query-match-map-io-stream match-map)))
        (file-position stream index)
        (prog1 (read-byte stream)
          (charge-statement-resource statement-resource-usage-spill-read-bytes)))
      (aref (query-match-map-bytes match-map) index)))

(defun query-match-map-matched-p (match-map index)
  (unless (query-match-map-finished-p match-map)
    (error "Cannot read an unfinished query match map"))
  (= 1 (query-match-map-byte match-map index)))

(defun close-query-match-map (match-map)
  "Abort the match-map stream; the file scope retains unresolved ownership."
  (when (query-match-map-io-stream match-map)
    (abort-query-temp-stream (query-match-map-io-stream match-map)
                             (query-match-map-pathname match-map))
    (setf (query-match-map-io-stream match-map) nil))
  (values))

(defmacro with-query-match-map
    ((match-map &optional (memory-limit nil memory-limit-p)) &body body)
  `(with-query-spill-resource
       (,match-map make-query-match-map close-query-match-map
                   ,@(when memory-limit-p (list memory-limit)))
     ,@body))
