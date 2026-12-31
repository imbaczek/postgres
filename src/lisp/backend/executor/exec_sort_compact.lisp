;;;; Stage compact sort frames and pack integer runs within work_mem.

(in-package #:pg)

(defmacro do-radix-sort-positions ((position size &optional (poll-first-p t)) &body body)
  "Poll between chunks while visiting positions in order.
POLL-FIRST-P is a macro option. Omit the first poll when a preceding loop checked it."
  (let ((start (gensym "START"))
        (end (gensym "END"))
        (count (gensym "COUNT")))
    `(let ((,count ,size))
       (declare (type fixnum ,count))
       (if (<= ,count +radix-sort-chunk-positions+)
           (progn
             ,@(when poll-first-p '((check-for-interrupts)))
             (loop for ,position fixnum below ,count do (progn ,@body)))
           (loop with ,start fixnum = 0
                 while (< ,start ,count)
                 do ,(if poll-first-p '(check-for-interrupts)
                         `(unless (zerop ,start) (check-for-interrupts)))
                    (let ((,end (+ ,start (min +radix-sort-chunk-positions+ (- ,count ,start)))))
                      (declare (type fixnum ,end))
                      (loop for ,position fixnum from ,start below ,end
                            do (progn ,@body))
                      (setf ,start ,end)))))))

(defun radix-sort-integer-pair-indices (indices scratch buckets leading trailing descending-leading-p descending-trailing-p)
  "Stably sort identity INDICES by signed integer keys.
Return the permutation in INDICES or SCRATCH. The caller budgets both arrays
and the 256-entry histogram in BUCKETS."
  (declare (type (simple-array (unsigned-byte 32) (*)) indices scratch buckets)
           (ignorable buckets)
           (optimize (speed 3) (safety 1)))
  (let ((size (length indices))
        (input indices) (output scratch))
    ;; SORT-KEY's expansion uses these bindings.
    (declare (ignorable size output))
    (macrolet ((sort-key (keys reverse-p type shifts)
                 `(let ((keys (the (simple-array (signed-byte ,type) (*)) ,keys)))
                    (dolist (shift ,shifts)
                      (declare (type (integer 0 56) shift))
                      (let ((mask (logxor (if ,reverse-p 255 0)
                                          (if (= shift ,(- type 8)) 128 0))))
                        (declare (type (unsigned-byte 8) mask))
                        (fill buckets 0)
                        (do-radix-sort-positions (index size)
                          (let* ((key (aref keys index))
                                 (digit (logxor mask (ldb (byte 8 shift) key))))
                            (declare (type (signed-byte ,type) key)
                                     (type (unsigned-byte 8) digit))
                            (incf (aref buckets digit))))
                        (unless (find size buckets)
                          (loop with offset fixnum = 0 for digit fixnum below 256
                                do (incf offset (shiftf (aref buckets digit) offset)))
                          (do-radix-sort-positions (position size nil)
                            (let* ((index (aref input position))
                                   (key (aref keys index))
                                   (digit (logxor mask (ldb (byte 8 shift) key))))
                              (declare (type (unsigned-byte 32) index)
                                       (type (signed-byte ,type) key)
                                       (type (unsigned-byte 8) digit))
                              (setf (aref output (aref buckets digit)) index)
                              (incf (aref buckets digit))))
                          (rotatef input output)))))))
      (flet ((order (keys reverse-p)
               (etypecase keys
                 ((simple-array (signed-byte 32) (*))
                  (sort-key keys reverse-p 32 '(0 8 16 24)))
                 ((simple-array (signed-byte 64) (*))
                  (sort-key keys reverse-p 64 '(0 8 16 24 32 40 48 56))))))
        (when trailing (order trailing descending-trailing-p))
        (order leading descending-leading-p)))
    input))

(defstruct query-sort-run-buffer
  order memory-limit items
  ;; Logical row charge for the ordinary path, tracked even in compact mode.
  (bytes 0) (max-item-bytes 1) runs spill-buffer
  compact-key-slots (compact-key-bytes 4) compact-run)

(defstruct compact-sort-run
  (frames (make-array 0 :element-type '(unsigned-byte 8)))
  (leading (make-array 0 :element-type '(signed-byte 32)))
  (trailing (make-array 0 :element-type '(signed-byte 32)))
  (offsets (make-array 0 :element-type '(unsigned-byte 32)))
  (key-bytes 4) (count 0) (used 0) pack-row unpack-row item-charge)

(defconstant +compact-sort-run-fixed-bytes+
  (+ +query-sort-spill-buffer-size+ 1024 512))

(defun compact-sort-key-slots (order)
  "Return the two projected integer slots and their required array width in bytes."
  (when (= 2 (length order))
    (loop with key-bytes = 4
          for entry in order
          for key = (car entry)
          for type = (expr-type key)
          unless (and (eq (first key) :sort-output)
                      (member type '(:int2 :int4 :int8)))
            do (return nil)
          when (eq type :int8) do (setf key-bytes 8)
            collect (1- (second key)) into slots
          finally (return (values slots key-bytes)))))

(defconstant +compact-sort-run-permutation-entry-bytes+ 8
  "Bytes per row reserved for the two unsigned 32-bit permutation arrays.")

(defun compact-sort-run-index-entry-bytes (key-bytes)
  "Charge each retained row for its 32-bit offset and both integer keys."
  (+ 4 (* 2 key-bytes)))

(defun grow-compact-sort-run-keys (run budget)
  (let* ((old (length (compact-sort-run-offsets run)))
         (key-bytes (compact-sort-run-key-bytes run))
         (entry-bytes (compact-sort-run-index-entry-bytes key-bytes))
         (element-type (if (= key-bytes 8) '(signed-byte 64) '(signed-byte 32)))
         (available (- budget +compact-sort-run-fixed-bytes+
                       (length (compact-sort-run-frames run)) (* entry-bytes old)))
         (new (min (floor available (+ entry-bytes +compact-sort-run-permutation-entry-bytes+)) (max 64 (* 2 old)))))
    ;; Old key arrays remain live until copying completes. The two
    ;; permutation arrays are reserved here and allocated at seal.
    (when (> new old)
      (let ((leading (make-array new :element-type element-type))
            (trailing (make-array new :element-type element-type))
            (offsets (make-array new :element-type '(unsigned-byte 32))))
        (replace leading (compact-sort-run-leading run))
        (replace trailing (compact-sort-run-trailing run))
        (replace offsets (compact-sort-run-offsets run))
        (setf (compact-sort-run-leading run) leading
              (compact-sort-run-trailing run) trailing
              (compact-sort-run-offsets run) offsets)
        t))))

(defun grow-compact-sort-run-frames (run required budget)
  (let* ((frames (compact-sort-run-frames run))
         (old (length frames))
         (available (- budget +compact-sort-run-fixed-bytes+ old
                       (* (+ (compact-sort-run-index-entry-bytes (compact-sort-run-key-bytes run))
                             +compact-sort-run-permutation-entry-bytes+)
                          (length (compact-sort-run-offsets run)))))
         (new (min available (max required 4096 (* 2 old)))))
    (when (>= new required)
      (let ((replacement (make-array new :element-type '(unsigned-byte 8))))
        (replace replacement frames :end2 (compact-sort-run-used run))
        (setf (compact-sort-run-frames run) replacement)))))

(defun query-sort-run-spill-workspace (buffer)
  "Return the run builder's bounded encoding scratch."
  (or (query-sort-run-buffer-spill-buffer buffer)
      (setf (query-sort-run-buffer-spill-buffer buffer) (make-query-sort-spill-buffer))))

(defun stage-compact-sort-run-item (buffer run item leading trailing budget)
  "Copy ITEM into the run and return :ACCEPTED, :FULL, or :UNSUPPORTED."
  (let ((index (compact-sort-run-count run))
        (start (compact-sort-run-used run)))
    (unless (or (< index (length (compact-sort-run-offsets run)))
                (grow-compact-sort-run-keys run budget))
      (return-from stage-compact-sort-run-item :full))
    (let ((size (encode-query-sort-spill-item
                 item (compact-sort-run-frames run) start
                 (min (+ start +query-sort-spill-buffer-size+)
                      (length (compact-sort-run-frames run))))))
      (unless size
        (let ((scratch (query-sort-run-spill-workspace buffer)))
          (setf size (encode-query-sort-spill-item item scratch))
          (unless size (return-from stage-compact-sort-run-item :unsupported))
          (let ((end (+ start size)))
            (unless (grow-compact-sort-run-frames run end budget)
              (return-from stage-compact-sort-run-item :full))
            (replace (compact-sort-run-frames run) scratch :start1 start :end1 end :end2 size))))
      (setf (aref (compact-sort-run-offsets run) index) start
            (aref (compact-sort-run-leading run) index) leading
            (aref (compact-sort-run-trailing run) index) trailing)
      (incf (compact-sort-run-count run))
      (incf (compact-sort-run-used run) size)
      :accepted)))

(defun compact-sort-run-frame-bounds (run index)
  (let ((start (aref (compact-sort-run-offsets run) index)))
    (values start (compact-sort-frame-end (compact-sort-run-frames run) start))))

(defun window-run-row-layout-p (data width fields)
  "Only the common trailing NULLs can be omitted from a packed window run."
  (and (simple-vector-p data) (= width (length data))
       (loop for i from fields below width always (eq +null+ (aref data i)))))

(defun make-integer-window-run (item order budget prefix)
  "Store decorated integer rows without a recursive frame per input.
Window keys are already evaluated. Keep one or two radix columns and
a flat array of row values, omitting only the shared trailing NULLs.
The sequence is implicit in append order. Reject a layout change before
advancing the count so ordinary sorting can resume with the same item."
  (let* ((pair (query-sort-item-row item))
         (row (and (consp pair) (cdr pair)))
         (presence (query-sort-item-with-metadata-presence item))
         (keys (length order)))
    (unless (and (simple-vector-p row) (simple-vector-p (car pair))
                 (= keys (length (car pair))) (null (query-sort-item-keys item))
                 (null (query-sort-item-with-metadata-origins item))
                 (or (null presence)
                     (and (simple-vector-p presence) (= 1 (length presence))
                          (typep (aref presence 0) 'fixnum))))
      (return-from make-integer-window-run nil))
    (let* ((width (length row))
           (fields (1+ (or (position +null+ row :test-not #'eq :from-end t) -1)))
           (stride (* 4 (+ keys fields)))
           (capacity (floor (- budget +compact-sort-run-fixed-bytes+)
                            (+ stride +compact-sort-run-permutation-entry-bytes+))))
      ;; A nullable column can look like padding in a single row. Check
      ;; the buffered rows before reserving arrays sized from work_mem.
      (flet ((fits-p (data)
               (and (window-run-row-layout-p data width fields)
                    (loop for i below fields always (typep (aref data i) '(signed-byte 32))))))
        (unless (and (plusp capacity) (fits-p row)
                     (loop for old in prefix
                           do (check-for-interrupts)
                           always (let ((saved (query-sort-item-row old)))
                                    (and (consp saved) (fits-p (cdr saved))))))
          (return-from make-integer-window-run nil)))
      (let* ((values (make-array (* capacity fields) :element-type '(signed-byte 32)))
             (first-key (make-array capacity :element-type '(signed-byte 32)))
             (second-key (when (= keys 2) (make-array capacity :element-type '(signed-byte 32))))
             (base 0)
             (saved-presence (when presence (copy-seq presence))))
        (labels ((pack (next index)
                   (when (= index capacity) (return-from pack :full))
                   (let* ((pair (query-sort-item-row next))
                          (key (car pair))
                          (data (cdr pair))
                          (sequence (query-sort-item-sequence next))
                          (offset (* index fields)))
                     (unless (and (simple-vector-p key) (= keys (length key))
                                  (window-run-row-layout-p data width fields)
                                  (null (query-sort-item-keys next))
                                  (null (query-sort-item-with-metadata-origins next))
                                  (equalp saved-presence (query-sort-item-with-metadata-presence next))
                                  (or (zerop index) (= sequence (+ base index)))
                                  (every (lambda (k) (typep k '(signed-byte 32))) key))
                       (return-from pack :unsupported))
                     (dotimes (i fields)
                       (let ((value (aref data i)))
                         (unless (typep value '(signed-byte 32)) (return-from pack :unsupported))
                         (setf (aref values (+ offset i)) value)))
                     (when (zerop index) (setf base sequence))
                     (setf (aref first-key index) (aref key 0))
                     (when second-key (setf (aref second-key index) (aref key 1)))
                     :accepted))
                 (unpack (index &optional envelope private-p)
                   ;; Only synchronous writers and read-only readers retain private buffers.
                   (let* ((item (or envelope (make-query-sort-item-with-metadata 0 nil nil nil nil)))
                          (reuse (and private-p envelope))
                          (pair (if reuse (query-sort-item-row item)
                                    (cons (make-array keys) (make-array width :initial-element +null+))))
                          (key (car pair))
                          (data (cdr pair)))
                     (setf (aref key 0) (aref first-key index))
                     (when second-key (setf (aref key 1) (aref second-key index)))
                     (dotimes (i fields)
                       (setf (aref data i) (aref values (+ (* index fields) i))))
                     (setf (query-sort-item-sequence item) (+ base index))
                     (unless reuse
                       (setf (query-sort-item-row item) pair
                             (query-sort-item-with-metadata-presence item) (when saved-presence (copy-seq saved-presence))))
                     item)))
          (make-compact-sort-run :leading first-key :trailing second-key
                                 :pack-row #'pack :unpack-row #'unpack))))))

(defun read-compact-sort-run-item (run index &optional envelope private-p)
  (when (compact-sort-run-unpack-row run)
    (return-from read-compact-sort-run-item (funcall (compact-sort-run-unpack-row run) index envelope private-p)))
  (multiple-value-bind (start end) (compact-sort-run-frame-bounds run index)
    (decode-query-sort-spill-item (compact-sort-run-frames run) end nil start)))

(defun compact-sort-run-permutation (run order)
  (let* ((count (compact-sort-run-count run))
         (indices (make-array count :element-type '(unsigned-byte 32)))
         (scratch (make-array count :element-type '(unsigned-byte 32)))
         (buckets (make-array 256 :element-type '(unsigned-byte 32))))
    (do-radix-sort-positions (index count nil)
      (setf (aref indices index) index))
    (radix-sort-integer-pair-indices
     indices scratch buckets (compact-sort-run-leading run) (compact-sort-run-trailing run)
     (order-descending-p (cdar order)) (order-descending-p (cdadr order)))))

(defun flush-compact-sort-run (buffer)
  "Publish a completed compact run with the normal query temp owner."
  (let ((run (query-sort-run-buffer-compact-run buffer))
        (order (query-sort-run-buffer-order buffer))
        (owned nil) (published nil))
    (when (plusp (compact-sort-run-count run))
      (sb-sys:without-interrupts
        (unwind-protect
             (flet ((register (path) (setf owned path)))
               (let ((metadata
                       (sb-sys:allow-with-interrupts
                         (let* ((indices (compact-sort-run-permutation run order))
                                (leading (compact-sort-run-leading run))
                                (unpack (compact-sort-run-unpack-row run))
                                (workspace (when unpack (query-sort-run-spill-workspace buffer)))
                                (used 0) (envelope nil))
                           (with-query-temp-output (path output t #'register)
                             (loop for index across indices
                                   do (check-for-interrupts)
                                      (if unpack
                                          (setf envelope (funcall unpack index envelope t)
                                                used (append-sort-spill-record output path workspace used envelope))
                                          (multiple-value-bind (start end)
                                              (compact-sort-run-frame-bounds run index)
                                            (write-compact-sort-spill-frame
                                             output path (compact-sort-run-frames run) start end))))
                             (when (plusp used)
                               (write-compact-sort-spill-frame output path workspace 0 used))
                             (list path (aref leading (aref indices 0))
                                   (aref leading (aref indices (1- (length indices))))))))))
                 (push metadata (query-sort-run-buffer-runs buffer))
                 (setf published t
                       (compact-sort-run-count run) 0
                       (compact-sort-run-used run) 0
                       (query-sort-run-buffer-bytes buffer) 0)))
          (when (and owned (not published)) (delete-query-temp-file owned)))))))

(defun compact-sort-item-keys (item slots key-bytes)
  (let ((row (query-sort-item-row item)))
    (when (and (null (query-sort-item-keys item)) (simple-vector-p row))
      (let ((leading (aref row (first slots)))
            (trailing (aref row (second slots))))
        (when (if (= key-bytes 8)
                  (and (typep leading '(signed-byte 64)) (typep trailing '(signed-byte 64)))
                  (and (typep leading '(signed-byte 32)) (typep trailing '(signed-byte 32))))
          (values leading trailing))))))

(defun start-compact-sort-run (buffer slots budget)
  "Pack the short ordinary prefix without re-evaluating its rows."
  (let* ((key-bytes (query-sort-run-buffer-compact-key-bytes buffer))
         (run (make-compact-sort-run :key-bytes key-bytes)))
    (dolist (item (reverse (query-sort-run-buffer-items buffer)))
      (multiple-value-bind (leading trailing) (compact-sort-item-keys item slots key-bytes)
        (unless (and leading (eq :accepted (stage-compact-sort-run-item buffer run item leading trailing budget)))
          (setf (query-sort-run-buffer-compact-key-slots buffer) nil)
          (return-from start-compact-sort-run nil))))
    (setf (query-sort-run-buffer-items buffer) nil
          (query-sort-run-buffer-compact-run buffer) run)
    run))

(defun make-integer-projection-run (item order budget)
  "Keep projected fixnums and NULLs in flat slots beside the evaluated
ORDER BY keys. The window layout needs row metadata and a fixed suffix
of NULLs. Here any result slot can be NULL. Readers own their row vectors."
  (let* ((row (query-sort-item-row item))
         (width (and (simple-vector-p row) (length row)))
         (keys (length order))
         (capacity (when width
                     (floor (- budget +compact-sort-run-fixed-bytes+)
                            (+ (* 8 width) (* 4 keys) +compact-sort-run-permutation-entry-bytes+)))))
    (unless (and capacity (plusp capacity)
                 (every (lambda (x) (or (typep x 'fixnum) (eq x +null+))) row))
      (return-from make-integer-projection-run nil))
    (let ((data (make-array (* capacity width)))
          (leading (make-array capacity :element-type '(signed-byte 32)))
          (trailing (when (= keys 2) (make-array capacity :element-type '(signed-byte 32))))
          (base 0))
      (labels ((pack (next index)
                 (when (= index capacity) (return-from pack :full))
                 (let ((values (query-sort-item-row next))
                       (key (query-sort-item-keys next))
                       (sequence (query-sort-item-sequence next)))
                   (unless (and (simple-vector-p values) (= width (length values))
                                (simple-vector-p key) (= keys (length key))
                                (every (lambda (x) (typep x '(signed-byte 32))) key)
                                (or (zerop index) (= sequence (+ base index))))
                     (return-from pack :unsupported))
                   (dotimes (i width)
                     (let ((value (svref values i)))
                       (unless (or (typep value 'fixnum) (eq value +null+))
                         (return-from pack :unsupported))
                       (setf (svref data (+ (* index width) i)) value)))
                   (when (zerop index) (setf base sequence))
                   (setf (aref leading index) (svref key 0))
                   (when trailing (setf (aref trailing index) (svref key 1)))
                   :accepted))
               (unpack (index &optional envelope private-p)
                 (let* ((item (or envelope (make-query-sort-item 0 nil nil)))
                        (reuse (and private-p envelope))
                        (key (if reuse (query-sort-item-keys item) (make-array keys)))
                        (values (if reuse (query-sort-item-row item) (make-array width))))
                   (setf (svref key 0) (aref leading index))
                   (when trailing (setf (svref key 1) (aref trailing index)))
                   (replace values data :start2 (* index width))
                   (setf (query-sort-item-sequence item) (+ base index)
                         (query-sort-item-keys item) key
                         (query-sort-item-row item) values)
                   item)))
        (make-compact-sort-run :leading leading :trailing trailing
                               :pack-row #'pack :unpack-row #'unpack)))))
