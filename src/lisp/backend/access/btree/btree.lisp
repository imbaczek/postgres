;;;; btree.lisp -- file-backed unique/duplicate B+tree index.
;;;;
;;;; Page 0 is the meta page, page 1 the initial root (also a leaf).
;;;; Internal pages carry (separator, child) entries where the separator is
;;;; the smallest key in the child subtree; the first entry may have an empty
;;;; separator (minus infinity). Leaf pages carry (key, heap TID) entries.
;;;; Heap visibility guards stale entries until VACUUM removes their TIDs.

(in-package #:pg)

(defconstant +btree-meta-magic+ #x42545245)   ; "BTRE"
(defun btree-page-type (page) (aref page +pd-flags-off+))
(defun set-btree-page-type (page type)
  (setf (aref page +pd-flags-off+) type)
  (page-set-u16 page +pd-checksum-off+ 0)
  page)

(defun empty-key ()
  (make-array 0 :element-type '(unsigned-byte 8)))

(defstruct btree-storage-key logical payload return-tuple)

(declaim (inline btree-logical-key))

(defun btree-logical-key (key)
  (if (btree-storage-key-p key) (btree-storage-key-logical key) key))

(defun key-compare (a b)
  (setf a (btree-logical-key a) b (btree-logical-key b))
  (compare-octet-vector-to-span a b 0 (length b)))

(defun key< (a b) (minusp (key-compare a b)))
(defun key= (a b) (zerop (key-compare a b)))

;;; ---- entry encoding ----

(declaim (inline btree-segmented-payload))
(defun btree-segmented-payload (key)
  (when (btree-storage-key-p key) (btree-storage-key-payload key)))

(defconstant +btree-leaf-key-length-mask+ #x1fff)

(defun btree-pack-key (key)
  "Return only the comparison bytes and their length field. Segmented
keys keep their compressed representation through page splits."
  (let* ((segmented (btree-segmented-payload key))
         (payload (or segmented (btree-logical-key key)))
         (size (length payload)))
    (when (> size +btree-leaf-key-length-mask+)
      (ereport "54000" "index entry is too large"))
    (values payload (if segmented (logior #x8000 size) size))))

(defconstant +btree-return-flag+ #x2000)
(defconstant +btree-return-tag+ #x4901)
(defconstant +btree-return-prefix+ (- +heap-tuple-natts-off+ 2)
  "Bytes omitted before the format tag and the heap attribute count.")
(defconstant +btree-return-header-size+ (- (maxalign +size-of-heap-tuple-header+) +btree-return-prefix+))
(defconstant +btree-max-return-item-size+ 2704
  "BTMaxItemSize on an 8 KiB PostgreSQL page, including its heap TID.")

(declaim (inline btree-return-tuple))
(defun btree-return-tuple (key)
  (when (btree-storage-key-p key) (btree-storage-key-return-tuple key)))

(defun btree-key-with-tuple (key tuple)
  "Keep the return image out of logical keys and internal separators.
Each tuple belongs to exactly one TID, even for equal comparison keys."
  (when (> (+ 8 (length (btree-pack-key key)) (length tuple)) +btree-max-return-item-size+)
    (ereport "54000" "index row size exceeds btree maximum ~d" +btree-max-return-item-size+))
  (make-btree-storage-key :logical (btree-logical-key key)
                          :payload (btree-segmented-payload key)
                          :return-tuple tuple))

(defun map-btree-key-segments (entry start end function)
  "Validate segment boundaries and pass each payload's offsets and raw size to FUNCTION."
  (declare (dynamic-extent function))
  (loop with position = start
        while (< position end)
        do (when (> (+ position 9) end) (ereport "XX001" "invalid index key segment"))
           (let* ((flag (aref entry position))
                  (stored (page-u32 entry (+ position 1)))
                  (raw (page-u32 entry (+ position 5)))
                  (payload (+ position 9))
                  (next (+ payload stored)))
             (unless (and (<= next end) (<= raw 1073741819)
                          (or (= flag 1) (and (zerop flag) (= stored raw))))
               (ereport "XX001" "invalid index key segment"))
             (funcall function flag payload next raw)
             (setf position next))))

(defun btree-unpack-key (entry field)
  "Decode a segmented key and retain its original storage for future page rewrites."
  (let* ((segmented-p (logbitp 15 field))
         (length (logand field #x7fff))
         (end (+ 2 length)))
    (when (> end (length entry)) (ereport "XX001" "invalid index key length"))
    (if (not segmented-p)
        (values (subseq entry 2 end) end)
        (let ((first nil)
              (rest nil)
              (size 0))
          (map-btree-key-segments
           entry 2 end
           (lambda (flag start next raw)
             (let ((segment (if (= flag 1)
                                (pglz-decompress entry raw :start start :end next)
                                (subseq entry start next))))
               (incf size raw)
               (if first (push segment rest) (setf first segment)))))
          (let ((logical (cond (rest
                                (let ((out (make-array size :element-type '(unsigned-byte 8))))
                                  (replace out first)
                                  (loop with offset = (length first)
                                        for segment in (nreverse rest)
                                        do (replace out segment :start1 offset)
                                           (incf offset (length segment)))
                                  out))
                               (first first)
                               (t (empty-key)))))
            (values (make-btree-storage-key :logical logical :payload (subseq entry 2 end))
                    end))))))

(defun encode-leaf-entry (key block off &optional destination)
  (multiple-value-bind (payload field) (btree-pack-key key)
    (let* ((klen (length payload))
           (tuple (btree-return-tuple key))
           (size (+ 8 klen (length tuple)))
           (v (if (and destination (= (length destination) size))
                  destination
                  (make-array size :element-type '(unsigned-byte 8)))))
      (page-set-u16 v 0 (if tuple (logior +btree-return-flag+ field) field))
      (when tuple (replace v tuple :start1 (+ 8 klen)))
      (replace v payload :start1 2)
      (page-set-u32 v (+ 2 klen) block)
      (page-set-u16 v (+ 6 klen) off)
      v)))

(defconstant +btree-posting-flag+ #x4000)
(defconstant +btree-max-posting-tids+ 200)

(defstruct btree-leaf-posting key entries count)

(defun btree-leaf-entry-key (entry)
  (if (btree-leaf-posting-p entry) (btree-leaf-posting-key entry) (first entry)))

(defun btree-allocate-posting-item (key count)
  "Prepare a posting header and shared key. Return the item and TID offset."
  (multiple-value-bind (payload field) (btree-pack-key key)
    (let* ((key-end (+ 2 (length payload)))
           (item (make-array (+ key-end (* 6 count)) :element-type '(unsigned-byte 8))))
      (page-set-u16 item 0 (logior +btree-posting-flag+ field))
      (replace item payload :start1 2)
      (values item key-end))))

(defun encode-leaf-posting (posting &optional (count (btree-leaf-posting-count posting)))
  "Encode one shared key followed by the first COUNT ordered six-byte TIDs."
  (multiple-value-bind (item key-end)
      (btree-allocate-posting-item (btree-leaf-posting-key posting) count)
    (loop repeat count for (nil block off) in (btree-leaf-posting-entries posting)
          for position from key-end by 6
          do (page-set-u32 item position block)
             (page-set-u16 item (+ position 4) off))
    item))

(defun btree-posting-span-limit (key-length &optional (space (floor +blcksz+ 6)))
  "Bound a physical posting, including alignment and its line pointer."
  (let ((available (* +maxalign+ (floor (- space +size-of-item-id+) +maxalign+))))
    (min +btree-max-posting-tids+ (floor (- available 2 key-length) 6))))

(defun btree-posting-tid-limit (key)
  (btree-posting-span-limit (length (btree-pack-key key))))

(defun btree-pack-leaf-entries (entries)
  "Compact adjacent byte-identical singletons in the caller's sorted list.
Keep existing postings intact so compaction never enlarges a page.
Bound new postings to roughly one sixth of a page, as in C nbtree
deduplication. Return NIL without modifying ENTRIES if no group fits."
  (flet ((same-singleton-key-p (key entry)
           (and entry (not (btree-leaf-posting-p entry))
                (not (btree-return-tuple key)) (not (btree-return-tuple (first entry)))
                (key= key (first entry)))))
    (loop with changed-p = nil
          for tail on entries
          for entry = (first tail)
          for rest = (rest tail)
          unless (btree-leaf-posting-p entry)
            do (let ((key (first entry)))
                 (when (same-singleton-key-p key (first rest))
                   (let ((limit (btree-posting-tid-limit key)))
                     (when (>= limit 2)
                       (let ((group (list entry))
                             (count 1))
                         (loop while (and (< count limit)
                                          (same-singleton-key-p key (first rest)))
                               do (push (pop rest) group)
                                  (incf count))
                         (setf changed-p t
                               (first tail) (make-btree-leaf-posting
                                             :key key :entries (nreverse group) :count count)
                               (rest tail) rest))))))
          finally (return (when changed-p entries)))))

(defun encode-internal-entry (key child)
  (multiple-value-bind (payload field) (btree-pack-key key)
    (let* ((klen (length payload))
           (v (make-array (+ 2 klen 4) :element-type '(unsigned-byte 8)
                                       :initial-element 0)))
      (page-set-u16 v 0 field)
      (replace v payload :start1 2)
      (page-set-u32 v (+ 2 klen) child)
      v)))

(defun decode-internal-entry (v)
  (multiple-value-bind (key end) (btree-unpack-key v (page-u16 v 0))
    (unless (= (length v) (+ end 4))
      (ereport "XX001" "invalid index internal entry"))
    (cons key (page-u32 v end))))

(defun btree-new-page (internal-p)
  (let ((page (wal-init-private-page)))
    (set-btree-page-type page (if internal-p +btree-page-internal+ +btree-page-leaf+))
    page))

(defun btree-append-entry (page entry internal-p &optional workspace)
  "Append one entry. Bulk leaves carry either an encoded posting or a
packed TID. Reuse WORKSPACE only for singleton encodings after the copy."
  (page-add-item page
                 (cond (internal-p (encode-internal-entry (car entry) (cdr entry)))
                       ((and workspace (vectorp (cdr entry))) (cdr entry))
                       (workspace
                        (let ((tid (cdr entry)))
                          (setf (car workspace)
                                (encode-leaf-entry (car entry) (ash tid -16)
                                                   (ldb (byte 16 0) tid) (car workspace)))))
                       ((btree-leaf-posting-p entry) (encode-leaf-posting entry))
                       (t (encode-leaf-entry (first entry) (second entry) (third entry))))
                 :allow-reuse nil))

(defun btree-page-build (entries internal-p)
  (let ((page (btree-new-page internal-p)))
    (dolist (entry entries page)
      (unless (btree-append-entry page entry internal-p)
        ;; No reader has seen this attempt. Packing or splitting
        ;; can reuse its cleared page on the next build.
        (wal-recycle-retired-dirty-page page t)
        (return nil)))))

(defun leaf-entry-less-p (a b)
  (let ((c (key-compare (first a) (first b))))
    (if (zerop c)
        (or (< (second a) (second b))
            (and (= (second a) (second b))
                 (< (third a) (third b))))
        (minusp c))))

(defun btree-merge-posting-insert (posting entry)
  "Insert into the affected posting, spilling its largest TID if it reaches the size limit."
  (let ((key (btree-leaf-posting-key posting))
        (left nil)
        (right (btree-leaf-posting-entries posting))
        (count (1+ (btree-leaf-posting-count posting))))
    (loop while (and right (leaf-entry-less-p (first right) entry))
          do (push (pop right) left))
    (let ((members (nreconc left (cons entry right))))
      (if (<= count (btree-posting-tid-limit key))
          (list (make-btree-leaf-posting :key key :entries members :count count))
          (list (make-btree-leaf-posting :key key :entries (butlast members) :count (1- count))
                (car (last members)))))))

(defun btree-insert-packed-leaf-entry (entries new-entry)
  "Insert in TID order while preserving the original partition of unaffected postings."
  (let ((prefix nil))
    (loop for tail on entries
          for item = (first tail)
          for members = (when (btree-leaf-posting-p item) (btree-leaf-posting-entries item))
          for first-entry = (if members (first members) item)
          do (when (not (leaf-entry-less-p first-entry new-entry))
               (return-from btree-insert-packed-leaf-entry
                 (nreconc prefix (cons new-entry tail))))
             (when (and members (not (leaf-entry-less-p (car (last members)) new-entry)))
               (return-from btree-insert-packed-leaf-entry
                 (nreconc prefix (nconc (btree-merge-posting-insert item new-entry)
                                        (rest tail)))))
             (push item prefix))
    (nreconc prefix (list new-entry))))

;;; ---- meta ----

(defun btree-init-unlocked (relfilenode)
  (with-wal-page-batch
    ;; Recheck while holding the page-batch lock: two initializers can both
    ;; observe an empty relation before either enters this batch.
    (unless (zerop (buf-nblocks relfilenode))
      (return-from btree-init-unlocked (values)))
    (let ((meta (page-init)))
      (set-btree-page-type meta +btree-page-meta+)
      (page-set-u32 meta 24 +btree-meta-magic+)
      (page-set-u16 meta 28 0)
      (page-set-u32 meta 30 1)
      (buf-write relfilenode 0 meta :main :take-ownership)
      (buf-write relfilenode 1 (btree-new-page nil) :main :take-ownership)
      (btree-record-mutation relfilenode))
    (mark-dirty relfilenode))
  (values))

(defun btree-init (relfilenode)
  (with-btree-relation-lock (relfilenode)
    (unless (or (current-relation-replacement relfilenode :main)
                (probe-file (relation-file-path relfilenode)))
      (smgr-create relfilenode))
    (btree-init-unlocked relfilenode)))

(defun btree-decode-meta (meta)
  (when (and meta (= (page-u32 meta 24) +btree-meta-magic+))
    (values (page-u16 meta 28) (page-u32 meta 30))))

(defstruct (btree-equality-probe-workspace (:conc-name btree-probe-))
  "Keep separate spill caches for the metapage and root. Alternating reads
would evict each other. Clean pages still use normal buffer admission."
  (meta (make-buf-spill-read-cache :spill-only-p t) :read-only t)
  (branch (make-buf-spill-read-cache :spill-only-p t) :read-only t)
  leaf)

(defvar *btree-equality-probe-pages* nil
  "Optional statement workspace for B-tree probes and metapage reads.")

(defun btree-read-meta (relfilenode &optional root-handle)
  (multiple-value-bind (level root) (buf-cached-index-meta relfilenode #'btree-decode-meta root-handle)
    (when level (return-from btree-read-meta (values level root))))
  (unless (buf-has-at-least-nblocks-p relfilenode 2)
    (ereport "XX001" "index storage is incomplete for relation ~a" relfilenode))
  (with-buf-read-page (meta relfilenode 0 :main
                            (and *btree-equality-probe-pages* (btree-probe-meta *btree-equality-probe-pages*)))
    (multiple-value-bind (level root) (btree-decode-meta meta)
      (unless level (ereport "XX000" "index meta page is corrupt"))
      (values level root))))

(defmacro with-btree-root-page ((page level block relfilenode &optional scratch) &body body)
  "Read the root under the caller's index lease and release it on every exit.
The metapage lookup can pin a visible clean root. Other versions need
ordinary page acquisition, including private and pending WAL pages."
  (let ((handle (gensym "HANDLE-"))
        (node (gensym "NODE-")))
    `(let ((,node ,relfilenode))
       (with-buf-page-handle (,handle)
         (multiple-value-bind (,level ,block) (btree-read-meta ,node ,handle)
           (let ((,page (or (buf-page-handle-page ,handle)
                            (buf-acquire-read-page ,handle ,node ,block :main ,scratch))))
             (unless ,page (ereport "XX000" "index page ~a is missing" ,block))
             ,@body))))))

(defun btree-write-meta (relfilenode level root)
  (let ((meta (buf-read relfilenode 0)))
    (page-set-u16 meta 28 level)
    (page-set-u32 meta 30 root)
    (buf-write relfilenode 0 meta :main :take-ownership)
    (mark-dirty relfilenode))
  (values))

(declaim (inline btree-leaf-item-shape))

(declaim (inline btree-leaf-item-fits-p))

(defun btree-leaf-item-fits-p (upper start size page-size)
  "Check that the leaf item can contain a key header and one complete TID."
  (and (>= size 8) (<= upper start (+ start size) page-size)))

(declaim (inline btree-return-header-p))

(defun btree-return-header-p (bytes tuple end)
  "Check the marker and exclude external pointers before accepting a
typed image from a leaf or a checksummed private build run."
  (and (>= (- end tuple) +btree-return-header-size+)
       (= +btree-return-tag+ (page-u16 bytes tuple))
       (not (logtest +heap-hasexternal+
                     (page-u16 bytes (+ tuple (- +heap-tuple-infomask-off+ +btree-return-prefix+)))))))

(defun btree-leaf-item-shape (page start size &optional decline-invalid-p)
  "Return the key field, TID count, key end and optional tuple start.
A leaf stores a singleton, a posting (bit 14) or one TID followed by
a typed return tuple (bit 13). Bit 15 marks a segmented key. All three
bits are outside the length of any item on an 8 KiB page."
  (flet ((invalid (message)
           (when decline-invalid-p (return-from btree-leaf-item-shape nil))
           (ereport "XX001" message)))
    (unless (btree-leaf-item-fits-p (page-upper page) start size (length page))
      (invalid "invalid index leaf entry"))
    (let* ((field (page-u16 page start))
           (key-field (logandc2 field (logior +btree-posting-flag+ +btree-return-flag+)))
           (key-size (+ 2 (logand key-field #x7fff)))
           (tid-bytes (- size key-size))
           (key-end (+ start key-size)))
      (cond ((logbitp 14 field)
             (multiple-value-bind (count remainder) (floor tid-bytes 6)
               (unless (and (not (logbitp 13 field))
                            (<= 2 count +btree-max-posting-tids+) (zerop remainder))
                 (invalid "invalid index leaf posting"))
               (values key-field count key-end)))
            ((logbitp 13 field)
             (let ((tuple (+ key-end 6)))
               (unless (and (>= tuple +btree-return-prefix+) (<= size +btree-max-return-item-size+)
                            (btree-return-header-p page tuple (+ start size)))
                 (invalid "invalid index leaf return tuple"))
               (values key-field 1 key-end tuple)))
            (t
             (unless (= tid-bytes 6)
               (invalid "invalid index leaf entry"))
             (values key-field 1 key-end))))))

(defun btree-page-entries (page internal-p &optional preserve-postings-p)
  "Decode detached entries. Preserve physical posting boundaries for insertion."
  (let ((entries nil)
        (postings-p nil))
    (do-live-page-items (page offnum off len)
      (if internal-p
          (push (decode-internal-entry (subseq page off (+ off len))) entries)
          (multiple-value-bind (field count key-end tuple) (btree-leaf-item-shape page off len)
            (let ((key (btree-unpack-key (subseq page off key-end) field)))
              (when tuple (setf key (btree-key-with-tuple key (subseq page tuple (+ off len)))))
              (cond ((and preserve-postings-p (> count 1))
                     (setf postings-p t)
                     (push (make-btree-leaf-posting
                            :key key :count count
                            :entries (loop repeat count for position from key-end by 6
                                           collect (list key (page-u32 page position)
                                                         (page-u16 page (+ position 4)))))
                           entries))
                    (t
                     (loop repeat count for position from key-end by 6
                           do (push (list key (page-u32 page position) (page-u16 page (+ position 4)))
                                    entries))))))))
    (values (nreverse entries) postings-p)))

(declaim (inline btree-internal-item-shape))

(defun btree-internal-item-shape (page start length value-size &optional decline-invalid-p)
  "Validate an internal item extent and return the key field and downlink position.
DECLINE-INVALID-P returns NIL when the extent cannot certify a shortcut."
  (unless (and (>= length (+ 2 value-size))
               (<= (page-upper page) start (+ start length) (length page)))
    (when decline-invalid-p (return-from btree-internal-item-shape nil))
    (ereport "XX001" "invalid B-tree page entry"))
  (let ((field (page-u16 page start))
        (key-end (- (+ start length) value-size)))
    (unless (= key-end (+ start 2 (logand field #x7fff)))
      (when decline-invalid-p (return-from btree-internal-item-shape nil))
      (ereport "XX001" "invalid B-tree page entry"))
    (values field key-end)))

(declaim (inline btree-tid-key))

(defun btree-tid-key (block offset)
  "Pack a leaf TID into one integer for probes, index builds and vacuum."
  (declare (type (unsigned-byte 32) block)
           (type (unsigned-byte 16) offset))
  (logior (ash block 16) offset))

(declaim (inline packed-tid-block packed-tid-offset))

(defun packed-tid-block (tid)
  (ash tid -16))

(defun packed-tid-offset (tid)
  (ldb (byte 16 0) tid))

(declaim (inline btree-write-packed-tid))

(defun btree-write-packed-tid (buffer offset tid)
  (page-set-u32 buffer offset (packed-tid-block tid))
  (page-set-u16 buffer (+ offset 4) (packed-tid-offset tid)))

(declaim (inline btree-read-packed-tid))
(defun btree-read-packed-tid (bytes position)
  (btree-tid-key (page-u32 bytes position) (page-u16 bytes (+ position 4))))
