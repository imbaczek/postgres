;;;; Certified gaps, page images and LZ4 record encoding.

(in-package #:pg)

(defvar *wal-certified-page-gaps-p* t
  "Omit verified zero gaps from maintenance and small INSERT images.")

(declaim (inline wal-certified-page-gap))

(defun wal-certified-page-gap (reference)
  (if (wal-dirty-reference-p reference)
      (wal-dirty-reference-certified-zero-gap reference)
      0))

(defun wal-page-gap-savings (keys)
  "Each omitted zero interval costs four bytes for its position and length."
  (loop for key in keys
        for gap = (wal-certified-page-gap (gethash key *wal-page-cache*))
        when (> gap 4) sum (- gap 4)))

(defun wal-copy-page-without-gap (payload start page offset lower gap)
  "Emit the native gap descriptor and the page bytes on either side."
  (page-set-u16 payload start lower)
  (page-set-u16 payload (+ start 2) gap)
  (replace payload page :start1 (+ start 4) :start2 offset :end2 (+ offset lower))
  (replace payload page :start1 (+ start 4 lower)
                        :start2 (+ offset lower gap) :end2 (+ offset +blcksz+))
  (+ start 4 (- +blcksz+ gap)))

(defun wal-encode-certified-page-gap (payload offset key reference xids lsn gap scratch &optional redo)
  "Stamp a compact image without changing the resident dirty page.
Eligible gaps that consist entirely of zeros can be checksummed in the encoded payload.
Compact redo also needs a checksum of the complete stamped page, so stamp
its private scratch copy before removing the gap."
  (destructuring-bind (relfilenode fork block) key
    (unless (and lsn (eq fork :main) (> gap 4))
      (error "invalid certified WAL page gap"))
    (unless (equal key (wal-dirty-reference-key reference))
      (error 'wal-dirty-store-error :cause "scratch page key mismatch"))
    (let* ((resident (wal-dirty-reference-page reference))
           (encoded-crc-table
             (when (and (null redo) (or (wal-large-encoded-gap-p gap)
                                        #+linux
                                        (wal-split-encoded-gap-p gap))
                        (typep resident '(simple-array (unsigned-byte 8) (*)))
                        (= (length resident) +blcksz+)
                        (typep payload '(simple-array (unsigned-byte 8) (*))))
               (wal-encoded-gap-crc-table)))
           (page (if encoded-crc-table resident scratch)))
      (unless encoded-crc-table
        (if resident
            (copy-private-page resident scratch)
            (wal-dirty-fill-spilled-page key reference scratch 0)))
      (let ((lower (page-lower page))
            (upper (page-upper page))
            (start (+ offset 12)))
        (unless (and (<= +size-of-page-header+ lower upper +blcksz+)
                     (= gap (- upper lower)))
          (error "certified WAL gap disagrees with page header"))
        (when (and encoded-crc-table (not (wal-page-gap-zero-p page lower upper)))
          ;; Keep the source bytes in the fallback checksum so the reader can
          ;; detect a certified gap that actually contains data.
          (copy-private-page page scratch)
          (setf page scratch encoded-crc-table nil))
        (unless encoded-crc-table
          (wal-stamp-page page lsn relfilenode block fork))
        (when redo
          (wal-set-u32 redo +wal-vacuum-result-crc-offset+ (wal-crc32 page)))
        (wal-copy-page-without-gap payload start page 0 lower gap)
        (when encoded-crc-table
          (let* ((page-start (+ start 4))
                 (page-end (+ page-start (- +blcksz+ gap))))
            (page-set-u64 payload (+ page-start +pd-lsn-off+) lsn)
            (page-set-u16 payload (+ page-start +pd-checksum-off+)
                          (wal-encoded-gap-checksum payload page-start page-end lower gap
                                                    relfilenode block encoded-crc-table))))
        (wal-put-page-image-fields payload offset relfilenode fork block xids :infer
                                   (+ 4 (- +blcksz+ gap)) +wal-page-image-gap-flag+)))))

(defun wal-copy-dirty-page-into (key reference payload start)
  "Fill a full page span from the version held by the publication."
  (cond ((and (wal-dirty-reference-p reference) (null (wal-dirty-reference-page reference)))
         (unless (equal key (wal-dirty-reference-key reference))
           (error 'wal-dirty-store-error :cause "scratch page key mismatch"))
         (wal-dirty-fill-spilled-page key reference payload start))
        (t (replace payload (wal-dirty-read-reference key reference) :start1 start))))

(defun wal-encode-primary-page-images (keys image-bytes lsn prefix-length &optional buffer gap-scratch vacuum-edits)
  "Encode primary pages into their final payload spans, reusing an exact-size BUFFER.
IMAGE-BYTES accounts for certified gaps when GAP-SCRATCH is supplied.
VACUUM-EDITS parallels KEYS for compact WAL. Fill each result checksum
while the private stamped page is still available."
  (let* ((size (+ prefix-length 4 image-bytes))
         (payload (if (and buffer (= (length buffer) size))
                      buffer
                      (make-array size :element-type '(unsigned-byte 8))))
         (offset (+ prefix-length 4)))
    (fill payload 0 :end prefix-length)
    (wal-set-u32 payload prefix-length (length keys))
    (dolist (key keys)
      (destructuring-bind (relfilenode fork block) key
        (let* ((reference (gethash key *wal-page-cache*))
               (xids (gethash key *wal-page-cache-xids*))
               (start (+ offset 12))
               (redo (when vacuum-edits (wal-vacuum-edit-redo (pop vacuum-edits))))
               (gap (if gap-scratch (wal-certified-page-gap reference) 0)))
          (unless reference (error "planned WAL page disappeared"))
          (if (> gap 4)
              (setf offset (wal-encode-certified-page-gap payload offset key reference xids lsn gap gap-scratch redo))
              (progn
                (wal-copy-dirty-page-into key reference payload start)
                (when lsn
                  (wal-stamp-page payload lsn relfilenode block fork start (+ start +blcksz+)))
                (when redo
                  (wal-set-u32 redo +wal-vacuum-result-crc-offset+ (wal-crc32 payload start (+ start +blcksz+))))
                (setf offset
                      (wal-put-page-image-fields payload offset relfilenode fork block xids :infer)))))))
    (unless (= offset (length payload))
      (error "WAL page-image size changed after planning"))
    payload))

(defun wal-encode-lz4-primary-page-record (raw prefix &optional work-buffer borrow-result-p)
  "Pack a raw page record before assigning its final LSN and page checksums.
A borrowed result shares the work buffer. The fifth value marks its payload end."
  (let* ((cursor (+ prefix 4))
         (output cursor)
         (encoded (if (and work-buffer (>= (length work-buffer) (length raw)))
                      work-buffer
                      (make-array (length raw) :element-type '(unsigned-byte 8))))
         (pages nil))
    (replace encoded raw :end2 cursor)
    (loop repeat (wal-u32 raw prefix)
          for source = (+ cursor 12)
          for target = (+ output 12)
          for source-end = (+ source +blcksz+)
          for next = (+ source-end 4 (* 8 (logand (wal-u32 raw source-end) #x3fffffff)))
          for fork-tag = (wal-u32 raw (+ cursor 4))
          for compressed = (wal-compress-lz4-page-tail raw source encoded
                                                       (+ target 2 +wal-lz4-page-prefix-size+))
          for target-end = (+ target (if (plusp compressed)
                                         (+ 2 +wal-lz4-page-prefix-size+ compressed)
                                         +blcksz+))
          do (replace encoded raw :start1 output :end1 target :start2 cursor :end2 source)
             (when (plusp compressed)
               (wal-set-u32 encoded (+ output 4) (logior fork-tag +wal-page-image-lz4-flag+))
               (page-set-u16 encoded target compressed))
             (replace encoded raw :start1 target-end :start2 source-end :end2 next)
             (push (list source target compressed (wal-u32 raw cursor)
                         (wal-page-fork-from-id fork-tag) (wal-u32 raw (+ cursor 8)))
                   pages)
             (setf cursor next
                   output (+ target-end (- next source-end))))
    (unless (= cursor (length raw))
      (error "invalid source size for compressed WAL page record"))
    (let* ((length (+ +wal-header-size+ (- output prefix)))
           (start (wal-next-record-start length))
           (lsn (+ start length)))
      (dolist (entry pages)
        (destructuring-bind (source target compressed node fork block) entry
          (wal-stamp-page raw lsn node block fork source (+ source +blcksz+))
          (if (plusp compressed)
              (replace encoded raw :start1 (+ target 2)
                                   :start2 source :end2 (+ source +wal-lz4-page-prefix-size+))
              (replace encoded raw :start1 target :start2 source :end2 (+ source +blcksz+)))))
      (values (if borrow-result-p encoded (subseq encoded 0 output))
              start lsn encoded output))))
