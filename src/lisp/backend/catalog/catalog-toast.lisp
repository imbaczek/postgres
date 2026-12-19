;;;; catalog-toast.lisp -- TOAST storage, materialization, and cleanup.

(in-package #:pg)

(defun toast-table-needed-p (columns)
  "Estimate whether COLUMNS need TOAST storage, as heapam_relation_needs_toast_table does.
A toastable column is required; an unknown maximum size or an aligned maximum
heap tuple exceeding the four-tuples-per-page threshold then warrants TOAST."
  (let ((data-length 0)
        (has-toastable nil)
        (unknown nil))
    (loop for column across columns
          for type = (pg-column-type column)
          for typmod = (pg-column-typmod column)
          for varlena-p = (heap-varlena-type-p type)
          do (setf data-length (align-up data-length (column-align column)))
             (when varlena-p (setf has-toastable t))
             (let ((size
                     (case type
                       (:varchar
                        (let ((length (sql-varchar-typmod-length typmod)))
                          (when length (+ 4 (* 4 length)))))
                       (:numeric
                        (and (>= typmod 4)
                             (+ 8 (* 2 (floor (+ (sql-numeric-typmod-components typmod) 6) 4)))))
                       (otherwise (unless varlena-p (column-fixed-size column))))))
               (if size (incf data-length size) (setf unknown t))))
    (let* ((per-page 4)
           (space (floor (- +blcksz+ (maxalign (+ +size-of-page-header+
                                                  (* per-page +size-of-item-id+))))
                         per-page))
           (threshold (- space (mod space +maxalign+)))
           (tuple-length (+ (maxalign (+ +size-of-heap-tuple-header+
                                         (ceiling (length columns) 8)))
                            (maxalign data-length))))
      (and has-toastable (or unknown (> tuple-length threshold))))))

(defun create-table-toast-storage (table &optional private-p)
  "Create eligible TABLE's owned TOAST heap and index before publishing them.
Until both are initialized and the index is fsynced, this function owns their
cleanup. Once attached, TABLE owns both nodes and catalog save makes that
ownership durable; table rollback or drop handles their eventual removal."
  (when (toast-table-needed-p (pg-class-columns table))
    (let* ((oids (if private-p
                     (with-write-catalog-locks (list (allocate-oid) (allocate-oid)))
                     (list (allocate-oid) (allocate-oid))))
           (heap-oid (first oids))
           (index-oid (second oids))
           (toast (make-pg-toast :oid heap-oid :relfilenode heap-oid
                                 :index-oid index-oid :index-relfilenode index-oid
                                 :relfrozenxid (oldest-xmin)))
           (completed nil))
      (when private-p
        (catalog-transaction-create-storage heap-oid :heap)
        (catalog-transaction-create-storage index-oid :btree)
        (return-from create-table-toast-storage (setf (pg-class-toast table) toast)))
      (unwind-protect
           (progn
             (smgr-create heap-oid)
             (btree-init index-oid)
             (wal-commit-maintenance)
             (smgr-fsync index-oid)
             (setf (pg-class-toast table) toast
                   completed t))
        (unless completed
          (ignore-errors (wal-discard-relation-pages (list heap-oid index-oid)))
          (ignore-errors (smgr-forget heap-oid :delete t))
          (ignore-errors (smgr-forget index-oid :delete t)))))))

(defconstant +toast-oid-chunk-size+
  (- (let* ((space (floor (- +blcksz+ (maxalign (+ +size-of-page-header+
                                                   (* 4 +size-of-item-id+))))
                          4)))
       (- space (mod space +maxalign+)))
     (maxalign +size-of-heap-tuple-header+) 4 4 4))

(defparameter *toast-chunk-columns*
  (vector (make-pg-column :name "chunk_id" :type :oid :typmod -1 :attnum 1)
          (make-pg-column :name "chunk_seq" :type :int4 :typmod -1 :attnum 2)
          (make-pg-column :name "chunk_data" :type :bytea :typmod -1 :attnum 3 :storage #\p)))

(defun toast-chunk-key (value-id sequence)
  "Encode the unsigned 32-bit OID and signed int4 sequence as an ordered key.
The OID encoding alone is a byte prefix of every key for that value.
For two fixed components, allocate only the final key vector."
  (if (or (eq value-id +null+) (eq sequence +null+))
      (encode-index-key (list value-id sequence) '(:oid :int4))
      (multiple-value-bind (oid-tag oid-bits oid-width) (fixed-index-key-component value-id :oid)
        (multiple-value-bind (seq-tag seq-bits seq-width) (fixed-index-key-component sequence :int4)
          (let* ((split (1+ oid-width))
                 (key (make-array (+ split 1 seq-width) :element-type '(unsigned-byte 8))))
            (write-fixed-index-key-component key 0 oid-tag oid-bits oid-width)
            (write-fixed-index-key-component key split seq-tag seq-bits seq-width))))))

(defvar *toast-next-value-id* 1
  "Next candidate TOAST value ID; the index is authoritative after restart.")

(defconstant +toast-tuple-target+
  (let* ((per-page 4)
         (space (floor (- +blcksz+ (maxalign (+ +size-of-page-header+
                                                (* per-page +size-of-item-id+))))
                       per-page)))
    (- space (mod space +maxalign+)))
  "Default target heap tuple size, based on four tuples per page.")

(defconstant +toast-tuple-target-main+
  (let ((space (- +blcksz+ (maxalign (+ +size-of-page-header+ +size-of-item-id+)))))
    (- space (mod space +maxalign+)))
  "Largest heap tuple target used before externalizing MAIN attributes.")

(defun toast-index-value-id-in-use-p (index-node value-id)
  "Check whether any chunk reserves VALUE-ID, including invisible chunks."
  (let* ((prefix (encode-index-key (list value-id) '(:oid)))
         (bound (make-btree-scan-bound :prefix prefix))
         (cursor (open-btree-scan-cursor-unlocked index-node bound bound)))
    (not (null (btree-scan-next-tid cursor)))))

(defun toast-allocate-value-id-unlocked (toast)
  "Choose an unused nonzero OID in TOAST while its index and *WRITE-LOCK* are held.
Index entries, including dead or aborted entries, reserve their ID until vacuum
removes them. The in-memory candidate is only a hint and need not survive restart."
  (let* ((index-node (pg-toast-index-relfilenode toast))
         (start *toast-next-value-id*)
         (candidate start))
    (unless (typep start '(integer 1 4294967295))
      (error "Invalid TOAST value ID candidate"))
    (unless (buf-has-at-least-nblocks-p index-node 2)
      (ereport "XX001" "TOAST index is missing"))
    (loop
      (setf *toast-next-value-id* (if (= candidate #xffffffff) 1 (1+ candidate)))
      (unless (toast-index-value-id-in-use-p index-node candidate)
        (return candidate))
      (setf candidate *toast-next-value-id*)
      (when (= candidate start)
        (ereport "54000" "TOAST value ID space is exhausted")))))

(defun toast-pointer-storage-size (toast pointer)
  "Validate POINTER ownership and size fields and return stored and raw sizes."
  (let* ((info (heap-external-varlena-external-info pointer))
         (size (logand info #x3fffffff))
         (method (ash info -30))
         (raw (heap-external-varlena-raw-size pointer)))
    (unless (and (= (heap-external-varlena-id-width pointer) 4)
                 (= (heap-external-varlena-relation-id pointer) (pg-toast-oid toast))
                 (typep raw '(integer 5 1073741823))
                 (<= 1 size (- raw 4))
                 ;; Only PGLZ (method zero) is currently supported.
                 (zerop method)
                 (or (= size (- raw 4)) (> size 4)))
      (ereport "XX001" "invalid TOAST pointer"))
    (values size (- raw 4) (< size (- raw 4)))))

(defun toast-compressed-payload (bytes)
  "Return a tcinfo-prefixed PGLZ stream for BYTES, or NIL if unsuitable."
  (let ((stream (pglz-compress bytes)))
    (when (and stream (< (+ 4 (length stream)) (length bytes)))
      (let ((payload (make-array (+ 4 (length stream))
                                 :element-type '(unsigned-byte 8))))
        ;; PGLZ's compression method ID is zero in the high two bits.
        (page-set-u32 payload 0 (length bytes))
        (replace payload stream :start1 4)
        payload))))

(defun toast-decompress-payload (payload raw-size)
  "Validate tcinfo and return the RAW-SIZE octets in compressed PAYLOAD."
  (unless (and (> (length payload) 4)
               (= (page-u32 payload 0) raw-size))
    (ereport "XX001" "invalid compressed TOAST header"))
  (pglz-decompress payload raw-size :start 4))

(defun toast-store-value-unlocked (toast bytes value-id xid cid &key compress)
  "Store BYTES as TOAST chunks, optionally using PGLZ, and return a pointer.
The caller holds TOAST's index writer lock and then *WRITE-LOCK*. VALUE-ID is an
unused nonzero 32-bit ID, or NIL to allocate one. XID and CID identify the
inserting transaction and command. BYTES contains 1 through 1073741819 octets;
chunks are copied. Abort the transaction after any partial write."
  (check-type bytes (vector (unsigned-byte 8)))
  (unless (and (<= 1 (length bytes) 1073741819)
               (or (null value-id) (typep value-id '(integer 1 4294967295))))
    (error "Invalid TOAST value or ID"))
  (let* ((automatic-p (null value-id))
         (value-id (or value-id (toast-allocate-value-id-unlocked toast)))
         (raw-size (length bytes))
         (payload (or (and compress (toast-compressed-payload bytes)) bytes))
         (index-node (pg-toast-index-relfilenode toast))
         (heap-node (pg-toast-relfilenode toast)))
    ;; The allocator already checked this ID under the same writer locks.
    (unless automatic-p
      (unless (buf-has-at-least-nblocks-p index-node 2)
        (ereport "XX001" "TOAST index is missing"))
      (when (toast-index-value-id-in-use-p index-node value-id)
        (error "TOAST value ID is already in use")))
    ;; Consecutive chunk keys increase under the same index writer lock.
    (loop with route = (when (> (length payload) +toast-oid-chunk-size+)
                         (make-btree-insert-route))
          for start from 0 below (length payload) by +toast-oid-chunk-size+
          for sequence from 0
          for end = (min (length payload) (+ start +toast-oid-chunk-size+))
          do (multiple-value-bind (block offset)
                 (heapam-insert heap-node *toast-chunk-columns*
                                (vector value-id sequence (subseq payload start end))
                                xid cid :maintenance-p t)
               (btree-insert-unlocked index-node (toast-chunk-key value-id sequence)
                                      block offset nil nil route)))
    (note-maintenance-changes heap-node (ceiling (length payload) +toast-oid-chunk-size+) 0 0)
    (make-heap-external-varlena :raw-size (+ 4 raw-size)
                                :external-info (length payload) :value-id value-id
                                :relation-id (pg-toast-oid toast) :id-width 4)))

(defun toast-plan-tuple (values columns &key (external-p t))
  "Plan compression and externalization phases according to column storage.
Return physical values, selected indexes, and the subset selected compressed.
Selected values contain placeholder pointers that the caller must replace.
VALUES remains unchanged; EXTERNAL-P says whether the relation has a TOAST table."
  (let* ((physical (copy-seq values))
         (attempted (make-array (length columns) :initial-element nil))
         (selected nil)
         (compressed-selected nil)
         (cached nil)
         (header (heap-tuple-header-size values))
         (max-data (- +toast-tuple-target+ header)))
    (labels ((layout ()
               (multiple-value-bind (size offsets encoded mask)
                   (heap-tuple-layout physical columns cached)
                 (declare (ignore offsets mask))
                 (setf cached encoded)
                 size))
             (size-at (i)
               (let ((value (aref physical i))
                     (data (aref cached i)))
                 (+ (length data) (heap-varlena-header-size value data (aref columns i)))))
             (candidate (main-p compress-p)
               (let ((best nil) (best-size (maxalign (+ 4 +external-varlena-fixed-size+))))
                 (loop for i below (length columns)
                       for value = (aref physical i)
                       for column = (aref columns i)
                       for type = (pg-column-type column)
                       for storage = (pg-column-effective-storage column)
                       when (and (heap-varlena-type-p type)
                                 (if main-p (char= storage #\m) (find storage "xe"))
                                 (not (eq value +null+))
                                 (not (heap-external-varlena-p value))
                                 (or (not compress-p)
                                     (and (not (aref attempted i))
                                          (not (heap-compressed-varlena-p value)))))
                         do (let ((size (size-at i)))
                              (when (> size best-size)
                                (setf best i best-size size))))
                 best))
             (compress-value (index)
               (setf (aref attempted index) t)
               (let* ((raw (aref cached index))
                      (compressed (unless (char= (pg-column-effective-storage (aref columns index)) #\e)
                                    (toast-compressed-payload raw))))
                 (when (and compressed (< (+ 4 (length compressed)) (- (length raw) 2)))
                   (setf (aref physical index) (make-heap-compressed-varlena :payload compressed)
                         (aref cached index) nil))))
             (externalize (index)
               (push index selected)
               (when (heap-compressed-varlena-p (aref physical index))
                 (push index compressed-selected))
               (setf (aref physical index)
                     (make-heap-external-varlena :raw-size 5 :external-info 1
                                                 :value-id 1 :relation-id 1 :id-width 4))))
      ;; Phase 1: EXTENDED compression, with immediate externalization of an
      ;; individual value that still exceeds the normal data target.
      (loop for size = (layout)
            while (> size +toast-tuple-target+)
            for best = (candidate nil t)
            while best
            do (compress-value best)
               (layout)
               (when (and external-p (> (size-at best) max-data))
                 (externalize best))
               ;; The later phases run only for rows above this target.
            finally (when (<= size +toast-tuple-target+)
                      (return-from toast-plan-tuple
                        (values physical (nreverse selected) compressed-selected))))
      ;; Phase 2: move remaining EXTENDED values to TOAST.
      (when external-p
        (loop while (> (layout) +toast-tuple-target+)
              for best = (candidate nil nil)
              while best do (externalize best)))
      ;; Phase 3: try compression of MAIN values.
      (loop while (> (layout) +toast-tuple-target+)
            for best = (candidate t t)
            while best do (compress-value best))
      ;; Phase 4: move MAIN values only above the page-derived MAIN target.
      (when external-p
        (loop while (> (layout) +toast-tuple-target-main+)
              for best = (candidate t nil)
              while best do (externalize best)))
      (values physical (nreverse selected) compressed-selected))))

(defun toast-externalize-tuple-unlocked (toast values columns xid cid &optional reuse compressed-reuse)
  "Return a physical tuple while keeping VALUES usable for SQL and replication.
REUSE holds external pointers from the claimed old tuple for unchanged columns.
The caller holds the TOAST index and write locks and must abort after errors."
  (let ((planning-values (copy-seq values)))
    (when reuse
      (loop for pointer across reuse for i from 0
            when pointer do (setf (aref planning-values i) pointer)))
    (when compressed-reuse
      (loop for value across compressed-reuse for i from 0
            when value do (setf (aref planning-values i) value)))
    (multiple-value-bind (physical indexes compressed-indexes)
        (toast-plan-tuple planning-values columns :external-p (not (null toast)))
      (when indexes
        (let ((raw-payloads (nth-value 2 (heap-tuple-layout values columns))))
          (dolist (index indexes)
            (setf (aref physical index)
                  (toast-store-value-unlocked toast (aref raw-payloads index)
                                              nil xid cid :compress (member index compressed-indexes))))))
      physical)))

(defun toast-map-value-chunks-unlocked (toast pointer size function)
  "Validate and visit every visible indexed chunk under the caller's index lease."
  (let* ((id (heap-external-varlena-value-id pointer))
         (index-node (pg-toast-index-relfilenode toast))
         (heap-node (pg-toast-relfilenode toast))
         (expected 0)
         (total (ceiling size +toast-oid-chunk-size+)))
    (btree-map-prefix-entries-unlocked
     index-node (encode-index-key (list id) '(:oid))
     (lambda (entry)
       (let ((tuple (heapam-get-tuple heap-node (second entry) (third entry)
                                      *toast-chunk-columns* t)))
         (when tuple
           (let* ((values (htup-values tuple))
                  (chunk-id (aref values 0))
                  (sequence (aref values 1))
                  (data (aref values 2))
                  (expected-size (if (= expected (1- total))
                                     (- size (* expected +toast-oid-chunk-size+))
                                     +toast-oid-chunk-size+)))
             (unless (and (= chunk-id id)
                          (equalp (first entry) (toast-chunk-key chunk-id sequence)))
               (ereport "XX001" "TOAST index points to the wrong chunk"))
             (unless (and (eql sequence expected) (< expected total)
                          (vectorp data)
                          (or (typep data '(vector (unsigned-byte 8)))
                              (every (lambda (octet) (typep octet '(unsigned-byte 8))) data))
                          (= (length data) expected-size))
               (ereport "XX001" "invalid TOAST chunk ~a" sequence))
             (funcall function data expected)
             (incf expected))))))
    (unless (= expected total)
      (ereport "XX001" "missing TOAST chunk ~a" expected)))
  (values))

(defun toast-fetch-value (toast pointer snapshot &key (index-reader #'call-with-btree-relation-read-lock))
  "Return the uncompressed bytes named by POINTER in the owning TOAST storage.
SNAPSHOT must remain active for the entire call, protecting the parent value's
lifetime; chunk visibility is parent-driven, not evaluated against SNAPSHOT.
INDEX-READER calls its zero-argument callback under a read lease on the index.
The lease covers reading, validation and assembly. Invalid pointers and missing,
misordered, extra or malformed chunks signal corruption."
  (unless (and snapshot
               (sb-thread:with-mutex (*snapshot-count-lock*)
                 (gethash snapshot *active-snapshot-set*)))
    (error "TOAST fetch requires an active snapshot"))
  (let* ((size (toast-pointer-storage-size toast pointer))
         (index-node (pg-toast-index-relfilenode toast)))
    (when (< (buf-nblocks index-node) 2)
      (ereport "XX001" "TOAST index is missing"))
    (funcall index-reader index-node
             (lambda ()
               (let ((payload (make-array size :element-type '(unsigned-byte 8)))
                     (raw-size (- (heap-external-varlena-raw-size pointer) 4)))
                 (toast-map-value-chunks-unlocked
                  toast pointer size
                  (lambda (data sequence)
                    (replace payload data :start1 (* sequence +toast-oid-chunk-size+))))
                 (if (< size raw-size)
                     (toast-decompress-payload payload raw-size)
                     payload))))))

(defun toast-fetch-compressed-value (toast pointer snapshot &key (index-reader #'call-with-btree-relation-read-lock))
  "Detach an external compressed value under SNAPSHOT; return NIL for uncompressed values.
The returned inline wrapper owns a validated PGLZ payload, not a foreign pointer."
  (unless (and snapshot
               (sb-thread:with-mutex (*snapshot-count-lock*)
                 (gethash snapshot *active-snapshot-set*)))
    (error "TOAST fetch requires an active snapshot"))
  (multiple-value-bind (size raw-size compressed-p) (toast-pointer-storage-size toast pointer)
    (when compressed-p
      (let ((index-node (pg-toast-index-relfilenode toast)))
        (when (< (buf-nblocks index-node) 2)
          (ereport "XX001" "TOAST index is missing"))
        (funcall index-reader index-node
                 (lambda ()
                   (let ((payload (make-array size :element-type '(unsigned-byte 8))))
                     (toast-map-value-chunks-unlocked
                      toast pointer size
                      (lambda (data sequence)
                        (replace payload data :start1 (* sequence +toast-oid-chunk-size+))))
                     (toast-decompress-payload payload raw-size)
                     (make-heap-compressed-varlena :payload payload))))))))

(defun toast-map-value-octets (toast pointer snapshot consume-byte consume-chunk
                               &key (index-reader #'call-with-btree-relation-read-lock))
  "Visit validated chunks under the parent snapshot and index lease.
PGLZ emits individual bytes to CONSUME-BYTE. Uncompressed values can
pass whole spans to CONSUME-CHUNK without a callback per byte."
  (unless (and snapshot
               (sb-thread:with-mutex (*snapshot-count-lock*)
                 (gethash snapshot *active-snapshot-set*)))
    (error "TOAST fetch requires an active snapshot"))
  (multiple-value-bind (size raw-size compressed-p) (toast-pointer-storage-size toast pointer)
    (let ((index-node (pg-toast-index-relfilenode toast)))
      (when (< (buf-nblocks index-node) 2)
        (ereport "XX001" "TOAST index is missing"))
      (funcall index-reader index-node
               (lambda ()
                 (if compressed-p
                     (pglz-decompress-slice
                      raw-size 0 0 (- size 4)
                      (lambda (consume)
                        (toast-map-value-chunks-unlocked
                         toast pointer size
                         (lambda (data sequence)
                           (when (zerop sequence)
                             (unless (and (> (length data) 4) (= (page-u32 data 0) raw-size))
                               (ereport "XX001" "invalid compressed TOAST header")))
                           (loop for i from (if (zerop sequence) 4 0) below (length data)
                                 do (funcall consume (aref data i))))))
                      :octet-consumer consume-byte)
                     (toast-map-value-chunks-unlocked
                      toast pointer size
                      (lambda (data sequence)
                        (declare (ignore sequence))
                        (check-for-interrupts)
                        (funcall consume-chunk data))))))))
  (values))

(defun toast-raw-value-size (toast pointer snapshot)
  "Return raw octet length from a validated pointer protected by SNAPSHOT.
Like PostgreSQL toast_raw_datum_size, this does not inspect TOAST chunks."
  (unless (and snapshot
               (sb-thread:with-mutex (*snapshot-count-lock*)
                 (gethash snapshot *active-snapshot-set*)))
    (error "TOAST fetch requires an active snapshot"))
  (nth-value 1 (toast-pointer-storage-size toast pointer)))

(defun toast-map-text-characters (toast pointer snapshot function
                                  &key (index-reader #'call-with-btree-relation-read-lock))
  "Validate complete UTF-8 under one lease, visiting each decoded character."
  (let ((needed 0) (code 0) (minimum 0) (position 0))
    (labels ((emit (value)
               (when function (funcall function (code-char value) position))
               (incf position))
             (consume (byte)
               (if (zerop needed)
                   (cond ((< byte #x80) (emit byte))
                         ((<= #xc2 byte #xdf) (setf needed 1 code (logand byte #x1f) minimum #x80))
                         ((<= #xe0 byte #xef) (setf needed 2 code (logand byte #x0f) minimum #x800))
                         ((<= #xf0 byte #xf4) (setf needed 3 code (logand byte #x07) minimum #x10000))
                         (t (error "invalid UTF-8 in TOAST text")))
                   (progn
                     (unless (<= #x80 byte #xbf) (error "invalid UTF-8 in TOAST text"))
                     (setf code (logior (ash code 6) (logand byte #x3f)))
                     (decf needed)
                     (when (zerop needed)
                       (unless (and (<= minimum code #x10ffff)
                                    (not (<= #xd800 code #xdfff)))
                         (error "invalid UTF-8 in TOAST text"))
                       (emit code)))))
             (consume-chunk (data)
               ;; A pending continuation must be checked even if this entire
               ;; chunk is ASCII. Slices still need each character position.
               (if (and (null function) (zerop needed)
                        (typep data '(simple-array (unsigned-byte 8) (*)))
                        (%octet-span-ascii-p data 0 (length data)))
                   (incf position (length data))
                   (loop for byte across data do (consume byte)))))
      (toast-map-value-octets toast pointer snapshot #'consume #'consume-chunk :index-reader index-reader)
      (unless (zerop needed) (error "truncated UTF-8 in TOAST text"))
      position)))

(defun toast-fetch-text-slice (toast pointer snapshot start count
                               &key (index-reader #'call-with-btree-relation-read-lock))
  "Return selected Unicode characters while validating the complete UTF-8 value."
  (unless (and (integerp start) (>= start 0)
               (or (null count) (and (integerp count) (>= count 0))))
    (error "invalid TOAST text slice bounds"))
  (with-output-to-string (output)
    (toast-map-text-characters
     toast pointer snapshot
     (lambda (character position)
       (when (and (>= position start)
                  (or (null count) (< (- position start) count)))
         (write-char character output)))
     :index-reader index-reader)))

(defun toast-fetch-value-slice (toast pointer snapshot start length
                                &key (index-reader #'call-with-btree-relation-read-lock))
  "Fetch up to LENGTH bytes from START, clamped to the logical value.
SNAPSHOT must protect the owning parent throughout the call. Uncompressed
values read only intersecting chunk keys under one index lease. Compressed
values validate every chunk and the full stream while retaining only the slice.
Corruption in unrequested chunks is not checked for uncompressed partial fetches.
Empty slices return without checking chunk contents, for either storage form."
  (unless (and (integerp start) (>= start 0) (integerp length) (>= length 0))
    (error "TOAST slice offset and length must be nonnegative integers"))
  (unless (and snapshot
               (sb-thread:with-mutex (*snapshot-count-lock*)
                 (gethash snapshot *active-snapshot-set*)))
    (error "TOAST fetch requires an active snapshot"))
  (multiple-value-bind (size raw-size compressed-p) (toast-pointer-storage-size toast pointer)
    (let* ((id (heap-external-varlena-value-id pointer))
           (index-node (pg-toast-index-relfilenode toast))
           (heap-node (pg-toast-relfilenode toast))
           (begin (min start raw-size))
           (end (min raw-size (+ begin length)))
           (result nil))
      (unless (typep id '(integer 1 4294967295))
        (ereport "XX001" "invalid TOAST pointer"))
      (when (< (buf-nblocks index-node) 2)
        (ereport "XX001" "TOAST index is missing"))
      (when (= begin end)
        (return-from toast-fetch-value-slice (make-array 0 :element-type '(unsigned-byte 8))))
      (when compressed-p
        (return-from toast-fetch-value-slice
          (funcall index-reader index-node
                   (lambda ()
                     (pglz-decompress-slice
                      raw-size begin (- end begin) (- size 4)
                      (lambda (consume)
                        (toast-map-value-chunks-unlocked
                         toast pointer size
                         (lambda (data sequence)
                           (when (zerop sequence)
                             (unless (and (> (length data) 4)
                                          (= (page-u32 data 0) raw-size))
                               (ereport "XX001" "invalid compressed TOAST header")))
                           (loop for i from (if (zerop sequence) 4 0) below (length data)
                                 do (funcall consume (aref data i)))))))))))
      (setf result (make-array (- end begin) :element-type '(unsigned-byte 8)))
      (funcall index-reader index-node
               (lambda ()
                 (loop for sequence from (floor begin +toast-oid-chunk-size+)
                         to (floor (1- end) +toast-oid-chunk-size+)
                       for key = (toast-chunk-key id sequence)
                       for tids = (btree-search-unlocked index-node key)
                       do (let* ((tuples (loop for tid in tids
                                               for tuple = (heapam-get-tuple heap-node (car tid) (cdr tid)
                                                                             *toast-chunk-columns* t)
                                               when tuple collect tuple))
                                 (tuple (first tuples)))
                            (unless (= (length tuples) 1)
                              (ereport "XX001" "missing or duplicate TOAST chunk"))
                            (let* ((values (htup-values tuple))
                                   (bytes (aref values 2))
                                   (chunk-start (* sequence +toast-oid-chunk-size+))
                                   (expected (min +toast-oid-chunk-size+ (- size chunk-start))))
                              (unless (and (eql (aref values 0) id)
                                           (eql (aref values 1) sequence)
                                           (typep bytes '(vector (unsigned-byte 8)))
                                           (= (length bytes) expected))
                                (ereport "XX001" "invalid TOAST chunk"))
                              (let ((from (max begin chunk-start))
                                    (to (min end (+ chunk-start expected))))
                                (replace result bytes :start1 (- from begin)
                                                      :start2 (- from chunk-start)
                                                      :end2 (- to chunk-start))))))))
      result)))

(defun toast-delete-value-unlocked (toast pointer xid cid &optional prefix-workspace)
  "Mark the chunks referenced by POINTER deleted by XID and CID.
The caller must own the parent tuple and hold the TOAST index writer lock,
then the global write lock, throughout this call.  Readers must keep the
parent tuple's snapshot active while fetching its external value; that snapshot
protects the value's lifetime even after deletion.

Validate the complete chunk sequence before marking any tuple.  An existing
aborted XMAX is replaced; this XID's own XMAX is left unchanged, making a
repeat deletion idempotent.  Any other nonzero XMAX signals a conflict.  If an
error occurs after marking begins, the caller must abort the transaction so a
partial deletion cannot commit."
  (let* ((size (toast-pointer-storage-size toast pointer))
         (id (heap-external-varlena-value-id pointer))
         (index-node (pg-toast-index-relfilenode toast))
         (heap-node (pg-toast-relfilenode toast))
         (chunks nil)
         (tids nil)
         (private-page nil))
    (unless (buf-has-at-least-nblocks-p index-node 2)
      (ereport "XX001" "TOAST index is missing"))
    (call-with-buf-read-page-cache
     heap-node
     (lambda (read-page)
       (let ((last-block nil) (last-page nil))
         (dolist (entry (btree-prefix-entries-unlocked
                         index-node (encode-index-key (list id) '(:oid)) prefix-workspace))
           (let* ((block (second entry))
                  (offnum (third entry))
                  (page (funcall read-page block))
                  (tuple (when page
                           (with-live-page-item (page offnum offset length)
                             (heapam-deform-page-item page block offnum offset length
                                                      *toast-chunk-columns* t '(2))))))
             (setf last-block block last-page page)
             (when tuple
               (let* ((values (htup-values tuple))
                      (chunk-id (aref values 0))
                      (sequence (aref values 1))
                      (old-xmax (htup-xmax tuple)))
                 (unless (and (= chunk-id id)
                              (equalp (first entry) (toast-chunk-key chunk-id sequence)))
                   (ereport "XX001" "TOAST index points to the wrong chunk"))
                 (unless (or (zerop old-xmax) (= old-xmax xid) (xid-aborted-p old-xmax))
                   (error "TOAST chunk is already being deleted"))
                 (push (cons sequence (aref values 2)) chunks)
                 (unless (= old-xmax xid) (push (cons block offnum) tids))))))
         (toast-assemble-chunks (nreverse chunks) size +toast-oid-chunk-size+ :validate-only t)
         ;; The first publication can use a copy of the last validated page.
         ;; Later runs read the latest version, including earlier changes here.
         (when (and tids last-page (eql (caar tids) last-block))
           (setf private-page (wal-copy-reusable-dirty-page last-page))))))
    (let ((deleted
            (loop while tids
                  for block = (caar tids)
                  for offsets = (loop while (and tids (= block (caar tids)))
                                      collect (cdr (pop tids)))
                  for page = (shiftf private-page nil)
                  unless (heapam-set-page-xmax heap-node block offsets xid cid page)
                    do (when page (wal-recycle-retired-dirty-page page t))
                       (ereport "XX001" "TOAST chunk disappeared during deletion")
                  sum (length offsets))))
      (note-maintenance-changes heap-node 0 0 deleted))
    (values)))
