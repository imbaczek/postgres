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

(defvar *toast-value-id-lock* (sb-thread:make-mutex :name "TOAST value ID hint"))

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
  "Choose an unused nonzero OID under the TOAST index writer lease.
Dead and aborted entries reserve their IDs until vacuum removes them.
Different indexes can safely start at the same hint. Keep the hint mutex
out of the I/O path and advance the hint only if it is still current."
  (let* ((index-node (pg-toast-index-relfilenode toast))
         (start (sb-thread:with-mutex (*toast-value-id-lock*) *toast-next-value-id*)))
    (unless (typep start '(integer 1 4294967295))
      (error "Invalid TOAST value ID candidate"))
    (unless (buf-has-at-least-nblocks-p index-node 2)
      (ereport "XX001" "TOAST index is missing"))
    (loop for candidate = start then next
          for next = (if (= candidate #xffffffff) 1 (1+ candidate))
          unless (toast-index-value-id-in-use-p index-node candidate)
            do (sb-thread:with-mutex (*toast-value-id-lock*)
                 (when (= *toast-next-value-id* start)
                   (setf *toast-next-value-id* next)))
               (return candidate)
          when (= next start)
            do (ereport "54000" "TOAST value ID space is exhausted"))))

(defun toast-pointer-storage-size (toast pointer)
  "Validate POINTER ownership and size fields and return stored and raw sizes."
  (let* ((info (heap-external-varlena-external-info pointer))
         (size (heap-external-varlena-stored-size pointer))
         (method (ash info -30))
         (raw (heap-external-varlena-raw-size pointer)))
    (unless (and (= (heap-external-varlena-id-width pointer) 4)
                 (typep (heap-external-varlena-value-id pointer) '(integer 1 4294967295))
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

(defun toast-compress-datum (raw)
  "Keep a compressed datum only if its header and payload save space."
  (let ((compressed (toast-compressed-payload raw)))
    (when (and compressed (< (+ 4 (length compressed)) (- (length raw) 2)))
      (make-heap-compressed-varlena :payload compressed))))

(defun check-toast-compressed-header (payload raw-size)
  (unless (and (> (length payload) 4)
               (= (page-u32 payload 0) raw-size))
    (ereport "XX001" "invalid compressed TOAST header")))

(defun toast-decompress-payload (payload raw-size)
  "Validate tcinfo and return the RAW-SIZE octets in compressed PAYLOAD."
  (check-toast-compressed-header payload raw-size)
  (pglz-decompress payload raw-size :start 4))

(defun toast-insert-chunks-unlocked (heap-node index-node payload value-id xid cid)
  "Insert consecutive chunk keys under the same index writer lock.
HEAPAM-INSERT copies the chunk into a tuple before returning. A displaced
view into PAYLOAD lives only for that call and needs no separate byte copy."
  (declare (type (vector (unsigned-byte 8)) payload)
           (type (integer 1 4294967295) value-id)
           (optimize (speed 3)))
  (loop with size = (length payload)
        with multiple-p = (> size +toast-oid-chunk-size+)
        with route = (when multiple-p (make-btree-insert-route))
        for start from 0 below size by +toast-oid-chunk-size+
        for sequence from 0
        for chunk = (if multiple-p
                        (make-array (min (- size start) +toast-oid-chunk-size+)
                                    :element-type '(unsigned-byte 8)
                                    :displaced-to payload :displaced-index-offset start)
                        payload)
        do (multiple-value-bind (block offset)
               (heapam-insert heap-node *toast-chunk-columns* (vector value-id sequence chunk)
                              xid cid :maintenance-p t)
             (btree-insert-unlocked index-node (toast-chunk-key value-id sequence)
                                    block offset nil nil route))
        finally (note-maintenance-changes heap-node (ceiling size +toast-oid-chunk-size+) 0 0)))

(defun toast-store-value-unlocked (toast datum value-id xid cid)
  "Store a planned datum under the TOAST index writer lock and return its pointer.
DATUM is an encoded byte vector or a compressed datum validated at its source.
As in toast_save_datum, preserve the compressed bytes and read the logical
length from tcinfo. VALUE-ID is an unused ID, or NIL to allocate one.
The chunks own their bytes. Abort the transaction after any partial write."
  (let* ((compressed (heap-compressed-varlena-p datum))
         (payload (if compressed (heap-compressed-varlena-payload datum) datum))
         (size (progn (check-type payload (vector (unsigned-byte 8))) (length payload)))
         (raw-size (if compressed (and (> size 4) (page-u32 payload 0)) size)))
    (unless (and (typep raw-size '(integer 1 1073741819))
                 (or (not compressed) (< size raw-size))
                 (or (null value-id) (typep value-id '(integer 1 4294967295))))
      (error "Invalid TOAST value or ID"))
    (let* ((automatic-p (null value-id))
           (value-id (or value-id (toast-allocate-value-id-unlocked toast)))
           (index-node (pg-toast-index-relfilenode toast))
           (heap-node (pg-toast-relfilenode toast)))
      ;; The allocator already checked this ID under the same index lease.
      (unless automatic-p
        (unless (buf-has-at-least-nblocks-p index-node 2)
          (ereport "XX001" "TOAST index is missing"))
        (when (toast-index-value-id-in-use-p index-node value-id)
          (error "TOAST value ID is already in use")))
      (toast-insert-chunks-unlocked heap-node index-node payload value-id xid cid)
      (make-heap-external-varlena :raw-size (+ 4 raw-size)
                                  :external-info size :value-id value-id
                                  :relation-id (pg-toast-oid toast) :id-width 4))))

(defun toast-planning-values (values reuse compressed-reuse)
  "Copy the logical row and overlay reusable pointers and compressed datums.
The planner can now change any slot without altering the SQL row."
  (let ((physical (copy-seq values)))
    (when reuse
      (loop for pointer across reuse for i from 0
            when pointer do (setf (aref physical i) pointer)))
    (when compressed-reuse
      (loop for value across compressed-reuse for i from 0
            when value do (setf (aref physical i) value)))
    physical))

(defun toast-plan-tuple (values columns &key (external-p t) reuse compressed-reuse)
  "Plan compression and externalization phases according to column storage.
Return the private physical row, slots chosen for external storage and
their encoded datums indexed by slot. Replace each placeholder with the
pointer returned after saving its datum. EXTERNAL-P requires a TOAST table."
  (let* ((physical (toast-planning-values values reuse compressed-reuse))
         (attempted (make-array (length columns) :initial-element nil))
         (selected nil)
         (payloads nil)
         (cached nil)
         (header (heap-tuple-header-size physical))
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
                                    (toast-compress-datum raw))))
                 (when compressed
                   (setf (aref physical index) compressed
                         (aref cached index) nil))))
             (externalize (index)
               (push index selected)
               ;; The next layout replaces CACHED entries with pointer bytes.
               ;; Keep each chosen encoding so the store need not encode it again.
               (unless payloads
                 (setf payloads (make-array (length columns) :initial-element nil)))
               (let ((datum (aref physical index)))
                 (setf (aref payloads index)
                       (if (heap-compressed-varlena-p datum) datum (aref cached index))))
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
                        (values physical (nreverse selected) payloads))))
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
      (values physical (nreverse selected) payloads))))

(defun toast-externalize-tuple-unlocked (toast values columns xid cid &optional reuse compressed-reuse)
  "Return a physical tuple while keeping VALUES usable for SQL and replication.
REUSE holds external pointers from the claimed old tuple for unchanged columns.
When TOAST is present the caller holds its index writer lease. The caller
must abort after errors."
  (multiple-value-bind (physical indexes payloads)
      (toast-plan-tuple values columns :external-p (not (null toast))
                                       :reuse reuse :compressed-reuse compressed-reuse)
    (dolist (index indexes)
      (setf (aref physical index)
            (toast-store-value-unlocked toast (aref payloads index) nil xid cid)))
    physical))

(defun toast-check-chunk-key (values key id)
  "Check the complete index key against its heap row and return the sequence."
  (let* ((sequence (aref values 1))
         (limit (length key))
         (next (and (eql (aref values 0) id)
                    (match-fixed-index-key-component key 0 limit id :oid))))
    (unless (and next (typep sequence '(signed-byte 32))
                 (eql limit (match-fixed-index-key-component key next limit sequence :int4)))
      (ereport "XX001" "TOAST index points to the wrong chunk"))
    sequence))

(defun toast-chunk-valid-p (sequence data expected size &optional length-only)
  "Check the sequence and exact stored length, including a full last chunk.
Only deletion may substitute a checked inline byte count for the payload."
  (let ((remaining (- size (* expected +toast-oid-chunk-size+))))
    (and (eql expected sequence) (plusp remaining)
         (let ((needed (min remaining +toast-oid-chunk-size+)))
           (if (and length-only (heap-inline-octet-count-p data))
               (= (heap-inline-octet-count-size data) needed)
               (and (vectorp data) (= (length data) needed)
                    (or (typep data '(vector (unsigned-byte 8)))
                        (every (lambda (octet) (typep octet '(unsigned-byte 8))) data))))))))

(defun toast-map-value-chunks-unlocked (toast pointer size function)
  "Validate and visit every visible indexed chunk under the caller's index lease."
  (let ((id (heap-external-varlena-value-id pointer))
        (heap-node (pg-toast-relfilenode toast))
        (expected 0))
    (btree-map-prefix-entries-unlocked
     (pg-toast-index-relfilenode toast) (encode-single-index-component id :oid)
     (lambda (entry)
       (let ((tuple (heapam-get-tuple heap-node (second entry) (third entry) *toast-chunk-columns* t)))
         (when tuple
           (let* ((values (htup-values tuple))
                  (sequence (toast-check-chunk-key values (first entry) id))
                  (data (aref values 2)))
             (unless (toast-chunk-valid-p sequence data expected size)
               (ereport "XX001" "invalid TOAST chunk ~a" sequence))
             (funcall function data expected)
             (incf expected))))))
    (unless (= expected (ceiling size +toast-oid-chunk-size+))
      (ereport "XX001" "missing TOAST chunk ~a" expected)))
  (values))

(defun toast-read-sizes (toast pointer snapshot)
  "Validate a parent snapshot and return the pointer's stored and raw sizes.
The caller keeps SNAPSHOT registered throughout the read. Chunk visibility
follows the parent version, even after its deleting transaction commits."
  (unless (and snapshot
               (sb-thread:with-mutex (*snapshot-count-lock*)
                 (gethash snapshot *active-snapshot-set*)))
    (error "TOAST fetch requires an active snapshot"))
  (toast-pointer-storage-size toast pointer))

(defun toast-read-index-node (toast)
  (let ((node (pg-toast-index-relfilenode toast)))
    (when (< (buf-nblocks node) 2)
      (ereport "XX001" "TOAST index is missing"))
    node))

(defun toast-decompress-slice-unlocked (toast pointer size raw-size start length &optional consume-byte)
  "Stream PGLZ from the leased index. Check tcinfo on the first chunk and
validate the whole stream even when the caller only wants a slice."
  (pglz-decompress-slice
   raw-size start length (- size 4)
   (lambda (consume)
     (toast-map-value-chunks-unlocked
      toast pointer size
      (lambda (data sequence)
        (when (zerop sequence)
          (check-toast-compressed-header data raw-size))
        (loop for i from (if (zerop sequence) 4 0) below (length data)
              do (funcall consume (aref data i))))))
   :octet-consumer consume-byte))

(defun toast-fetch-value (toast pointer snapshot &key (index-reader #'call-with-btree-relation-read-lock)
                                                   retain-compressed-p)
  "Read all chunks under one index lease while SNAPSHOT protects the parent.
Return decoded bytes. When requested, also return a detached compressed
datum from that same read so a rewrite can preserve its physical form."
  (multiple-value-bind (size raw-size compressed-p) (toast-read-sizes toast pointer snapshot)
    (funcall index-reader (toast-read-index-node toast)
             (lambda ()
               (let ((payload (make-array size :element-type '(unsigned-byte 8))))
                 (toast-map-value-chunks-unlocked
                  toast pointer size
                  (lambda (data sequence)
                    (replace payload data :start1 (* sequence +toast-oid-chunk-size+))))
                 (if compressed-p
                     (values (toast-decompress-payload payload raw-size)
                             (when retain-compressed-p (make-heap-compressed-varlena :payload payload)))
                     payload))))))

(defun toast-map-value-octets (toast pointer snapshot consume-byte consume-chunk
                               &key (index-reader #'call-with-btree-relation-read-lock))
  "Visit validated chunks under the parent snapshot and index lease.
PGLZ emits individual bytes to CONSUME-BYTE. Uncompressed values can
pass whole spans to CONSUME-CHUNK without a callback per byte."
  (multiple-value-bind (size raw-size compressed-p) (toast-read-sizes toast pointer snapshot)
    (funcall index-reader (toast-read-index-node toast)
             (lambda ()
               (if compressed-p
                   (toast-decompress-slice-unlocked toast pointer size raw-size 0 0 consume-byte)
                   (toast-map-value-chunks-unlocked
                    toast pointer size
                    (lambda (data sequence)
                      (declare (ignore sequence))
                      (check-for-interrupts)
                      (funcall consume-chunk data)))))))
  (values))

(defun toast-raw-value-size (toast pointer snapshot)
  "Return raw octet length from a validated pointer protected by SNAPSHOT.
Like PostgreSQL toast_raw_datum_size, this does not inspect TOAST chunks."
  (nth-value 1 (toast-read-sizes toast pointer snapshot)))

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

(defun toast-read-slice-chunk (heap-node index-node id sequence size)
  "Fetch exactly one visible chunk of an uncompressed slice.
Use a point lookup so corruption outside the requested slice stays untouched."
  (let ((row nil))
    (dolist (tid (btree-search-unlocked index-node (toast-chunk-key id sequence)))
      (let ((tuple (heapam-get-tuple heap-node (car tid) (cdr tid) *toast-chunk-columns* t)))
        (when tuple
          (when row (ereport "XX001" "missing or duplicate TOAST chunk"))
          (setf row (htup-values tuple)))))
    (unless row (ereport "XX001" "missing or duplicate TOAST chunk"))
    (let ((bytes (aref row 2)))
      (unless (and (eql (aref row 0) id) (typep bytes '(vector (unsigned-byte 8)))
                   (toast-chunk-valid-p (aref row 1) bytes sequence size))
        (ereport "XX001" "invalid TOAST chunk"))
      bytes)))

(defun toast-copy-slice-chunk (result begin end bytes sequence)
  "Copy the intersection of one validated chunk with [BEGIN, END)."
  (declare (type (simple-array (unsigned-byte 8) (*)) result)
           (type (vector (unsigned-byte 8)) bytes)
           (type (integer 0 1073741823) begin end sequence))
  (let* ((start (* sequence +toast-oid-chunk-size+))
         (from (max begin start)))
    (replace result bytes :start1 (- from begin)
                          :start2 (- from start)
                          :end2 (min (length bytes) (- end start)))))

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
  (multiple-value-bind (size raw-size compressed-p) (toast-read-sizes toast pointer snapshot)
    (let* ((id (heap-external-varlena-value-id pointer))
           (heap-node (pg-toast-relfilenode toast))
           (index-node (toast-read-index-node toast))
           (begin (min start raw-size))
           (end (min raw-size (+ begin length)))
           (result nil))
      (when (= begin end)
        (return-from toast-fetch-value-slice (make-array 0 :element-type '(unsigned-byte 8))))
      (when compressed-p
        (return-from toast-fetch-value-slice
          (funcall index-reader index-node
                   (lambda ()
                     (toast-decompress-slice-unlocked toast pointer size raw-size begin (- end begin))))))
      (setf result (make-array (- end begin) :element-type '(unsigned-byte 8)))
      (funcall index-reader index-node
               (lambda ()
                 (loop for sequence from (floor begin +toast-oid-chunk-size+)
                         to (floor (1- end) +toast-oid-chunk-size+)
                       for bytes = (toast-read-slice-chunk heap-node index-node id sequence size)
                       do (toast-copy-slice-chunk result begin end bytes sequence))))
      result)))

(defun toast-plan-chunk-deletion (toast pointer xid prefix-workspace)
  "Validate every chunk before returning new claims in index order.
Read the complete prefix before borrowing a heap page. Preserve the priority
of index, ownership and deletion conflicts over a malformed chunk sequence.
Only a previous aborted deletion may be overwritten."
  (let* ((size (toast-pointer-storage-size toast pointer))
         (id (heap-external-varlena-value-id pointer))
         (index-node (pg-toast-index-relfilenode toast))
         (expected 0)
         (invalid nil)
         (tids nil))
    (unless (buf-has-at-least-nblocks-p index-node 2)
      (ereport "XX001" "TOAST index is missing"))
    (let ((entries (btree-prefix-entries-unlocked
                    index-node (encode-single-index-component id :oid) prefix-workspace)))
      (call-with-buf-read-page-cache
       (pg-toast-relfilenode toast)
       (lambda (read-page)
         (loop for (key block offnum) in entries
               for page = (funcall read-page block)
               for tuple = (when page
                             (heapam-deform-page-item page block offnum *toast-chunk-columns* t '(2)))
               when tuple
                 do (let* ((values (htup-values tuple))
                           (sequence (toast-check-chunk-key values key id))
                           (old-xmax (htup-xmax tuple)))
                      (unless (or (zerop old-xmax) (= old-xmax xid) (xid-aborted-p old-xmax))
                        (error "TOAST chunk is already being deleted"))
                      (unless (or invalid (toast-chunk-valid-p sequence (aref values 2) expected size t))
                        (setf invalid sequence))
                      (incf expected)
                      (unless (= old-xmax xid)
                        (push (btree-tid-key block offnum) tids)))))))
    (when invalid (ereport "XX001" "invalid TOAST chunk ~a" invalid))
    (unless (= expected (ceiling size +toast-oid-chunk-size+))
      (ereport "XX001" "missing TOAST chunk ~a" expected))
    (nreverse tids)))

(defconstant +toast-delete-batch-chunks+ 64
  "Maximum number of chunks to sort across values under a TOAST index lease.")

(defun map-toast-delete-batches (pointers function)
  "Keep a single large value intact. Bound other groups by stored chunks
even for highly compressed data. Each descriptor and the full sequence
are checked under the writer lease before the group can publish."
  (when pointers
    (if (null (cdr pointers))
        (funcall function pointers)
        (let ((pending nil) (chunks 0))
          (flet ((flush ()
                   (when pending
                     (funcall function (nreverse pending))
                     (setf pending nil chunks 0))))
            (dolist (pointer pointers)
              (let ((estimate (max 1 (ceiling (heap-external-varlena-stored-size pointer)
                                              +toast-oid-chunk-size+))))
                (when (> (+ estimate chunks) +toast-delete-batch-chunks+) (flush))
                (push pointer pending)
                (incf chunks estimate)))
            (flush)))))
  (values))

(defun toast-publish-chunk-deletions (heap tids xid cid)
  "Claim each distinct TID once, rereading its heap page under the page lock.
Sort the bounded batch by physical location so a shared page needs only
one edit. A larger list belongs to one validated value with distinct TIDs.
Keep that case linear in the value size by sorting just the page runs."
  (let* ((bounded (<= (length tids) +toast-delete-batch-chunks+))
         (pending (if bounded (sort tids #'<) tids))
         (deleted 0))
    (loop while pending
          for block = (packed-tid-block (car pending))
          for offsets = (loop while (and pending (= block (packed-tid-block (car pending))))
                              for tid = (pop pending)
                              unless (eql (car pending) tid) collect (packed-tid-offset tid))
          do (unless bounded (setf offsets (sort offsets #'<)))
             (unless (heapam-set-page-xmax heap block offsets xid cid)
               (ereport "XX001" "TOAST chunk disappeared during deletion"))
             (incf deleted (length offsets)))
    (note-maintenance-changes heap 0 0 deleted))
  (values))

(defun toast-delete-batch-unlocked (toast batch xid cid)
  "Validate a whole group under the caller's TOAST index writer lease.
The workspace is valid because publication changes only the heap."
  (let* ((workspace (and (cdr batch)
                         (make-btree-prefix-scan-workspace (pg-toast-index-relfilenode toast))))
         (tids (loop for pointer in batch
                     nconc (toast-plan-chunk-deletion toast pointer xid workspace))))
    (toast-publish-chunk-deletions (pg-toast-relfilenode toast) tids xid cid)))

(defun toast-delete-values-unlocked (toast pointers xid cid)
  "Delete one tuple's values under a continuous writer lease, also used
when copying deleted tuples during a rewrite. A failure after publication
requires transaction abort or savepoint rollback."
  (map-toast-delete-batches pointers
                            (lambda (batch) (toast-delete-batch-unlocked toast batch xid cid))))
