;;;; PostgreSQL PGLZ stream codec.  See src/common/pg_lzcompress.c.
(in-package #:pg)

(declaim (inline pglz-process-stream))

(declaim (inline copy-pglz-match))

(defun copy-pglz-match (result out offset length)
  "Expand a validated match and return the next output index.
Use direct indexing for short matches to avoid the bulk-copy setup."
  (declare (type (simple-array (unsigned-byte 8) (*)) result)
           (type fixnum out offset length))
  (let ((end (+ out length)))
    (cond
      ((< length 32)
       (loop for index from out below end
             do (setf (aref result index) (aref result (- index offset)))))
      ((= offset 1)
       (fill result (aref result (1- out)) :start out :end end))
      (t
       (let ((source (- out offset))
             (remaining length))
         ;; As in pglz_decompress, each nonoverlapping copy can double
         ;; the prefix available to copy on the next iteration.
         (loop for available = offset then (+ available available)
               for count = (min remaining available)
               do (replace result result :start1 out :start2 source :end2 (+ source count))
                  (incf out count)
                  (decf remaining count)
               until (zerop remaining)))))
    end))

(defun pglz-process-stream (source raw-size start end decode-p)
  "Check every PGLZ token, retaining the output only for decoding."
  (check-type source (vector (unsigned-byte 8)))
  (check-type raw-size (integer 0 1073741819))
  (unless (and (integerp start) (integerp end) (<= 0 start end (length source)))
    (error "invalid PGLZ source bounds"))
  ;; No input byte can contribute more than the maximum match length.
  (when (> raw-size (* 273 (- end start)))
    (ereport "XX001" "corrupt PGLZ data"))
  (flet ((process (source)
           (declare (type (vector (unsigned-byte 8)) source))
           (let ((result (when decode-p
                           (make-array raw-size :element-type '(unsigned-byte 8))))
                 (in (the fixnum start))
                 (out 0)
                 (limit (the fixnum end)))
             (declare (type fixnum in out limit))
             (labels ((corrupt () (ereport "XX001" "corrupt PGLZ data"))
                      (next-byte ()
                        (when (>= in limit) (corrupt))
                        (prog1 (aref source in) (incf in))))
               (declare (inline next-byte))
               (loop while (< out raw-size)
                     do (let ((control (next-byte)))
                          (loop repeat 8
                                while (< out raw-size)
                                do (if (prog1 (oddp control) (setf control (ash control -1)))
                                       (let* ((first (next-byte))
                                              (second (next-byte))
                                              (offset (+ (ash (logand first #xf0) 4) second))
                                              (length (+ 3 (logand first #x0f))))
                                         (when (= length 18)
                                           (incf length (next-byte)))
                                         (when (or (zerop offset) (> offset out)
                                                   (> length (- raw-size out)))
                                           (corrupt))
                                         (if decode-p
                                             (setf out (copy-pglz-match result out offset length))
                                             (incf out length)))
                                       (let ((byte (next-byte)))
                                         (when decode-p (setf (aref result out) byte))
                                         (incf out))))))
               (unless (= in limit) (corrupt))
               result))))
    (declare (inline process))
    (if (typep source '(simple-array (unsigned-byte 8) (*)))
        (locally (declare (optimize (speed 3))) (process source))
        (process source))))

(defun pglz-decompress (source raw-size &key (start 0) (end (length source)))
  "Decode a bounded stream, rejecting malformed records and trailing bytes with XX001."
  (pglz-process-stream source raw-size start end t))

(defun pglz-validate (source raw-size &key (start 0) (end (length source)))
  "Check a bounded PGLZ stream without allocating its decoded contents."
  (pglz-process-stream source raw-size start end nil)
  t)

(declaim (ftype (function () t) check-for-interrupts))

(defun pglz-decompress-slice (raw-size start length compressed-size producer &key octet-consumer)
  "Decode and validate an entire PGLZ stream, retaining only a requested slice.
PRODUCER calls its argument with each unsigned byte of the compressed stream."
  (check-type raw-size (integer 0 1073741819))
  (unless (and (integerp start) (integerp length) (integerp compressed-size)
               (<= 0 start raw-size) (<= 0 length (- raw-size start))
               (<= 0 compressed-size))
    (error "invalid PGLZ slice bounds"))
  (when (> raw-size (* 273 compressed-size))
    (ereport "XX001" "corrupt PGLZ data"))
  (let ((result (make-array length :element-type '(unsigned-byte 8)))
        (history (make-array 4096 :element-type '(unsigned-byte 8)))
        (out 0) (in 0) (control 0) (bits 0) (first 0) (offset 0) (match-length 0)
        (state (if (zerop raw-size) :done :control)))
    (labels ((corrupt () (ereport "XX001" "corrupt PGLZ data"))
             (emit (byte)
               (when (and (plusp out) (zerop (logand out #xffff)))
                 (check-for-interrupts))
               (when (>= out raw-size) (corrupt))
               (setf (aref history (logand out 4095)) byte)
               (when octet-consumer (funcall octet-consumer byte))
               (when (and (>= out start) (< out (+ start length)))
                 (setf (aref result (- out start)) byte))
               (incf out))
             (next-token ()
               (setf state
                     (cond ((= out raw-size) :done)
                           ((zerop bits) :control)
                           ((oddp control) :first)
                           (t :literal)))
               (unless (or (zerop bits) (eq state :done))
                 (setf control (ash control -1))
                 (decf bits)))
             (copy-match ()
               (when (or (zerop offset) (> offset out)
                         (> match-length (- raw-size out)))
                 (corrupt))
               (dotimes (i match-length)
                 (declare (ignorable i))
                 (emit (aref history (logand (- out offset) 4095))))
               (next-token))
             (consume (byte)
               (unless (typep byte '(unsigned-byte 8)) (corrupt))
               (incf in)
               (when (> in compressed-size) (corrupt))
               (case state
                 (:control (setf control byte bits 8) (next-token))
                 (:literal (emit byte) (next-token))
                 (:first (setf first byte state :second))
                 (:second
                  (setf offset (+ (ash (logand first #xf0) 4) byte)
                        match-length (+ 3 (logand first #x0f)))
                  (if (= match-length 18)
                      (setf state :extension)
                      (copy-match)))
                 (:extension (incf match-length byte) (copy-match))
                 (otherwise (corrupt)))))
      (funcall producer #'consume)
      (unless (and (= in compressed-size) (eq state :done) (= out raw-size))
        (corrupt))
      result)))

(defvar *pglz-history-cache* (list nil)
  "One idle match table across all SQL workers. Unlike C's process-private
static history, a worker must claim this table before modifying it.
Concurrent or recursive calls can always allocate their own table.")

(defun pglz-encode (source start size recent)
  "Encode SIZE bytes from a flat octet array using private match history."
  (declare (type (simple-array (unsigned-byte 8) (*)) source)
           (type (simple-array fixnum (65536)) recent)
           (type fixnum start size)
           (optimize (speed 3)))
  (fill recent -1)
  (let* ((result-max (floor (* size 75) 100))
         ;; A final three-byte tag can cross the rejection threshold by two.
         (capacity (+ result-max 2))
         (output (make-array (min capacity 8192) :element-type '(unsigned-byte 8)))
         (pos 0) (out 0) (found-match nil))
    (declare (type fixnum pos out))
    (labels ((emit (byte)
               (setf (aref output out) byte)
               (incf out))
             (octet (i) (aref source (+ start i)))
             (hash-at (p)
               (logand #xffff
                       (logxor (ash (octet p) 8)
                               (ash (octet (1+ p)) 4)
                               (octet (+ p 2)))))
             (remember (p)
               (when (< (+ p 2) size)
                 (setf (aref recent (hash-at p)) p))))
      (declare (inline emit octet hash-at remember))
      (loop while (< pos size)
            do (let ((control-pos out)
                     (control 0))
                 ;; Reserve a control byte and up to eight three-byte tags.
                 (when (and (> (+ out 25) (length output)) (< (length output) capacity))
                   (setf output (replace (make-array (min capacity (* 2 (length output)))
                                                     :element-type '(unsigned-byte 8))
                                         output)))
                 (incf out)
                 (loop for bit below 8
                       while (< pos size)
                       do (when (or (>= out result-max)
                                    (and (not found-match) (>= out 1024)))
                            (return-from pglz-encode nil))
                          (let ((match 0) (offset 0))
                            (when (< (+ pos 2) size)
                              (let* ((key (hash-at pos))
                                     (candidate (aref recent key))
                                     (distance (- pos candidate)))
                                (when (and (>= candidate 0) (<= distance 4095))
                                  (loop while (and (< match 273)
                                                   (< (+ pos match) size)
                                                   (= (octet (+ candidate match))
                                                      (octet (+ pos match))))
                                        do (incf match))
                                  (when (>= match 3) (setf offset distance)))))
                            (if (>= match 3)
                                (progn
                                  (setf found-match t
                                        control (logior control (ash 1 bit)))
                                  (emit
                                   (logior (ash (ash offset -8) 4)
                                           (min 15 (- match 3))))
                                  (emit (logand offset #xff))
                                  (when (>= match 18)
                                    (emit (- match 18)))
                                  (dotimes (i match) (remember (+ pos i)))
                                  (incf pos match))
                                (progn
                                  (emit (octet pos))
                                  (remember pos)
                                  (incf pos)))))
                 (setf (aref output control-pos) control)))
      (when (< out result-max) (subseq output 0 out)))))

(defun pglz-compress (source)
  "Return raw PGLZ stream octets for SOURCE, without a varlena header.
Return NIL for input shorter than 32 bytes or when this bounded recent-match
heuristic does not produce a stream meeting the default size threshold.
Match choices need not be identical to PostgreSQL's compressor."
  (check-type source (vector (unsigned-byte 8)))
  (let ((size (length source)))
    (when (< size 32) (return-from pglz-compress nil))
    (let* ((cached (car *pglz-history-cache*))
           (recent (if (and cached
                            (eq cached (sb-ext:compare-and-swap (car *pglz-history-cache*) cached nil)))
                       cached
                       (make-array 65536 :element-type 'fixnum))))
      (unwind-protect
           (sb-kernel:with-array-data ((bytes source) (start 0) (end size))
             (declare (ignore end))
             (pglz-encode bytes start size recent))
        (sb-ext:compare-and-swap (car *pglz-history-cache*) nil recent)))))
