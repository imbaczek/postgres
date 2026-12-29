;;;; exec_table_index.lisp -- Table and index creation, validation, and removal.

(in-package #:pg)

(defun check-distinct-constraint-columns (table attnums primary-p)
  (loop for attnum in attnums
        for offset from 0
        when (position attnum attnums :end offset)
          do (ereport "42701" "column \"~a\" appears twice in ~a constraint"
                      (pg-column-name
                       (aref (pg-class-columns table) (1- attnum)))
                      (if primary-p "primary key" "unique"))))

(defun fsync-index (idx)
  (smgr-fsync (pg-index-relfilenode idx)))

(defun index-build-toast-reader (relfilenode function)
  "Read TOAST under the parent build gate and, when needed, an index lease.
The gate has drained writers, so a build already holding the write lock can read
without acquiring the TOAST index lock in the wrong order. Otherwise acquire a
read lease to protect the index lookup."
  (if (sb-thread:holding-mutex-p *write-lock*)
      (funcall function)
      (call-with-btree-relation-read-lock relfilenode function)))

(defun index-build-predicate-columns (index)
  "Collect the predicate's attribute dependencies once per heap scan."
  (let ((predicate (pg-index-predicate index))
        (columns nil))
    (when predicate
      (flet ((visit (node walk)
               (declare (ignore walk))
               (when (eq (first node) :col)
                 (pushnew (second node) columns :test #'eql))
               nil))
        (declare (dynamic-extent #'visit))
        (some-local-plan-expression #'visit predicate)))
    columns))

(defun index-build-external-attributes-p (values columns)
  (some (lambda (attnum) (heap-external-varlena-p (aref values (1- attnum)))) columns))

(defun index-build-physical-values (index tuple)
  "Save compression and external metadata for plain keys and INCLUDE."
  (let ((values (htup-values tuple))
        (compressed (htup-physical-compressed tuple))
        (keys (index-attribute-specifications index)))
    (when (some (lambda (key)
                  (and (integerp key)
                       (let ((slot (1- key)))
                         (or (and compressed (aref compressed slot))
                             (heap-external-varlena-p (aref values slot))))))
                keys)
      (let ((physical (copy-seq values)))
        (when compressed
          (dolist (key keys)
            (when (integerp key)
              (let ((slot (1- key)))
                (when (aref compressed slot)
                  (setf (aref physical slot) (aref compressed slot)))))))
        physical))))

(defun materialize-index-build-attributes (table tuple snapshot columns)
  (materialize-select-tuple table tuple (statement-protection-snapshot snapshot)
                            :index-reader #'index-build-toast-reader
                            :demand (cons table columns) :retain-external-p t))

(defun index-build-key (index table tuple snapshot &optional (predicate-columns (index-build-predicate-columns index)))
  "Evaluate the predicate before fetching external attributes needed only by the key."
  (let* ((values (htup-values tuple))
         (predicate-external (index-build-external-attributes-p values predicate-columns))
         ;; A predicate can materialize a plain key column in place.
         (physical (when predicate-external (index-build-physical-values index tuple))))
    (when predicate-external
      (materialize-index-build-attributes table tuple snapshot predicate-columns))
    (when (index-tuple-qualifies-p index values)
      (let* ((columns (index-build-input-columns index))
             (external (index-build-external-attributes-p values columns)))
        (when (and (not predicate-external) (or external (htup-physical-compressed tuple)))
          (setf physical (index-build-physical-values index tuple)))
        (when external
          (materialize-index-build-attributes table tuple snapshot columns))
        (let ((keys (evaluate-index-key index values)))
          (values (index-row-storage-key index table keys values physical) keys))))))

(defun check-index-build-uniqueness (index table snapshot key name)
  "Reject a conflicting version visible to the build horizon."
  (let ((heap (pg-class-relfilenode table))
        (columns (pg-class-columns table)))
    (btree-scan-equal
     (pg-index-relfilenode index) key
     (lambda (tid)
       (let ((candidate (heapam-get-tuple heap (car tid) (cdr tid) columns)))
         (when (and candidate (htup-visible-p candidate snapshot))
           (ereport "23505" "could not create unique index \"~a\"" name)))))))

(defun call-with-index-build-inserter (index table snapshot unique name scan &key snapshot-filtered-p)
  "Batch physical keys while this build is the only index writer.
Ordinary builds hold the table gate. Concurrent builds finish this scan
before publishing readiness. For a unique index, only an increasing
prefix above the old right edge can omit visibility probes. Flush before
checking the first out-of-order key, then keep checking in scan order.
Only a batch that halves its item count through posting lists earns
a larger next batch. Cap it at 4096 rows to bound the writer lock
and charge the larger vector against work memory. Plain keys need
short batches because splits invalidate their precomputed routes.
The first plain batch after a packed run restores the small capacity.
SNAPSHOT-FILTERED-P means the scan has already checked every candidate against
SNAPSHOT, so even an out-of-order key needs no tuple for that check.
Neither expression evaluation nor heap access runs under the batch lock."
  (let* ((node (pg-index-relfilenode index))
         (keys (make-array 256))
         (count 0) (tids nil)
         (memory (effective-query-work-memory-bytes))
         (limit (min (* 8 +blcksz+) memory))
         ;; 256 bytes per row allows a short key, TID, vector slot and
         ;; the packing workspace. Actual key sizes still limit the run.
         (posting-capacity (min 4096 (floor memory 256)))
         (remaining limit)
         (last nil)
         (batching-p t))
    (labels ((write-run ()
               (with-btree-relation-lock (node)
                 (btree-insert-build-batch node keys count (nreverse tids) unique remaining)))
             (flush-run ()
               (when tids
                 (let* ((posting-p (write-run))
                        (expanded-p (and posting-p (> posting-capacity 256)))
                        (capacity (if expanded-p posting-capacity 256)))
                   (if (= capacity (length keys))
                       (fill keys nil :end count)
                       (setf keys (make-array capacity)))
                   (setf tids nil count 0
                         remaining (if expanded-p (- (* capacity 256) (* capacity 8) 16) limit)))))
             (add-key (block offset key tuple values)
               (when (and batching-p (btree-private-build-key-p key))
                 ;; TID list cell, TID pair, vector header and aligned key data.
                 (let ((size (+ 48 (align-up (length key) 16))))
                   (when (and (<= size limit)
                              (or (not unique)
                                  (if last (key< last key)
                                      (with-btree-relation-lock (node)
                                        (btree-right-edge-below-bound-p
                                         node (make-btree-scan-bound :prefix key))))))
                     (when (or (= count (length keys)) (> size remaining)) (flush-run))
                     (setf (svref keys count) key)
                     (incf count)
                     (decf remaining size)
                     (push (cons block offset) tids)
                     (when unique (setf last key))
                     (return-from add-key nil))))
               (when batching-p
                 (flush-run)
                 (when unique (setf batching-p nil)))
               (when (and (index-key-requires-uniqueness-check-p index values unique)
                          (or snapshot-filtered-p (htup-visible-p tuple snapshot)))
                 (check-index-build-uniqueness index table snapshot key name))
               (btree-insert node key block offset)))
      (funcall scan #'add-key)
      (when tids (write-run)))))

(defun map-concurrent-index-keys (index table snapshot function &optional built-snapshot)
  "Read through the last key or predicate input. During validation, test
the build horizon on the page before decoding any attributes, as only
newly visible versions can need a missing entry."
  (let* ((*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (predicate-columns (index-build-predicate-columns index))
         (inputs (index-build-input-columns index))
         (last-slot (1- (reduce #'max inputs :initial-value 0))))
    (heapam-scan
     (pg-class-relfilenode table) (pg-class-columns table) snapshot
     (lambda (tuple)
       (unless built-snapshot (check-for-interrupts))
       (multiple-value-bind (key values) (index-build-key index table tuple snapshot predicate-columns)
         (when key (funcall function tuple key values))))
     :decode-through last-slot
     :raw-filter (if built-snapshot
                     (lambda (page start limit infomask)
                       (declare (ignore infomask))
                       (check-for-interrupts)
                       (when (< (- limit start) +size-of-heap-tuple-header+)
                         (ereport "XX001" "invalid heap tuple bounds"))
                       (not (heap-page-item-visible-p page start built-snapshot)))
                     (index-build-raw-filter index (pg-class-columns table))))))

(defun try-concurrent-column-scan (index table snapshot insert)
  "Read one fixed-width key and its TID without allocating a heap tuple.
The ordinary column reader handles short tuples and NULLs. A fixed-width
key has no compressed or external representation to preserve. INSERT
consumes the one-element value list before the next row is read."
  (let* ((keys (index-key-specifications index))
         (columns (pg-class-columns table))
         (slot (and (integerp (first keys)) (1- (first keys)))))
    (when (and slot (not (index-stores-tuple-p index)) (null (rest keys)) (null (pg-index-predicate index))
               (notany #'pg-column-dropped-p columns)
               (column-fixed-size (aref columns slot)))
      (multiple-value-bind (reader fallback) (make-scalar-page-reader table slot snapshot)
        (when reader
          (let ((*clog-terminal-status-cache* (make-clog-terminal-status-cache))
                (values (list nil)))
            (heapam-scan
             (pg-class-relfilenode table) columns snapshot
             (lambda (block offnum)
               (funcall insert block offnum (index-storage-key index table values) nil values))
             :tid-only-p t
             :raw-filter (lambda (page start limit infomask)
                           (check-for-interrupts)
                           (setf (car values)
                                 (read-visible-scalar-value reader fallback page start limit infomask))
                           t))
            t))))))

(defun build-concurrent-index (index table snapshot)
  "Build from one MVCC horizon while table writers still ignore this index."
  (with-wal-write-scratch
    (call-with-index-build-inserter
     index table snapshot (pg-index-unique-p index) (pg-index-name index)
     (lambda (insert)
       (unless (try-concurrent-column-scan index table snapshot insert)
         (map-concurrent-index-keys
          index table snapshot
          (lambda (tuple key values)
            (funcall insert (htup-block tuple) (htup-offnum tuple) key tuple values)))))
     :snapshot-filtered-p t)))

(defun concurrent-index-validation-conflict (table tuple cursor)
  "Return the live conflict or XID wait that can still affect TUPLE's key."
  (let ((wait nil))
    (loop for tid = (btree-cursor-next-tid cursor)
          while tid
          finally (return wait)
          do
             (let ((candidate (heapam-get-tuple (pg-class-relfilenode table)
                                                (car tid) (cdr tid) (pg-class-columns table))))
               (when candidate
                 (let ((status (unique-conflict-status candidate nil)))
                   (cond
                     ((eq status :violation)
                      ;; The source tuple might have been replaced since the
                      ;; validation snapshot. Its successor can live under this key.
                      (let* ((source (heapam-get-tuple (pg-class-relfilenode table)
                                                       (htup-block tuple) (htup-offnum tuple)
                                                       (pg-class-columns table)))
                             (source-status (and source (unique-conflict-status source nil))))
                        (return (if (eq source-status :free) nil source-status))))
                     ((consp status) (setf wait status)))))))))

(defun validate-concurrent-index-tuple (index table tuple key unique)
  "Insert a reference-snapshot TID once, serializing with ordinary index writes."
  (let ((node (pg-index-relfilenode index))
        (block (htup-block tuple))
        (offset (htup-offnum tuple)))
    (loop
      (check-for-interrupts)
      (let ((status
              (with-btree-relation-lock (node)
                (let ((cursor (open-btree-equal-cursor-unlocked node key))
                      (matching nil))
                  (loop for tid = (btree-cursor-next-tid cursor)
                        while tid
                        do (setf matching t)
                           (when (and (= block (car tid)) (= offset (cdr tid)))
                             (return-from validate-concurrent-index-tuple nil)))
                  (with-write-lock
                    (let ((conflict
                            (when (and unique matching)
                              (concurrent-index-validation-conflict
                               table tuple (open-btree-equal-cursor-unlocked node key)))))
                      (unless conflict (btree-insert-unlocked node key block offset))
                      conflict))))))
        (cond
          ((null status) (return))
          ((eq status :violation)
           (ereport "23505" "could not create unique index \"~a\"" (pg-index-name index)))
          (t (wait-for-xid (cdr status))))))))

(defun validate-concurrent-index (index table snapshot built-snapshot)
  "Add missing TIDs visible to the reference snapshot.
Every version visible to BUILT-SNAPSHOT was indexed by the completed build.
The heap maintenance gate keeps these versions and their index entries stable
between scans. Checking the original horizon avoids probing the index for
unchanged rows, even when one key has many entries."
  (map-concurrent-index-keys
   index table snapshot
   (lambda (tuple key values)
     (validate-concurrent-index-tuple index table tuple key
                                      (index-key-requires-uniqueness-check-p index values)))
   built-snapshot))

(defun bind-fixed-index-writer (column)
  "Bind the component width and tag once for a plain index build.
Inlining the signed conversion here avoids allocating a positive bignum
for each int8 and timestamp value in FIXED-INDEX-KEY-COMPONENT."
  (let ((type (pg-column-type column))
        (width (column-fixed-size column)))
    (if (signed-scan-datum-type-p type)
        (let ((tag (fixed-index-key-component 0 type)))
          (declare (type (unsigned-byte 8) tag) (type (integer 2 8) width))
          (lambda (key at value)
            (declare (type (simple-array (unsigned-byte 8) (*)) key)
                     (type fixnum at) (type (signed-byte 64) value) (optimize (speed 3)))
            (write-fixed-index-key-component key at tag
                                             (the (unsigned-byte 64) (signed-index-bits value width))
                                             width)))
        (lambda (key at value)
          (multiple-value-bind (tag bits length) (fixed-index-key-component value type)
            (when (and tag (= width length))
              (write-fixed-index-key-component key at tag bits width)))))))

(defun bind-composite-build-key (keys columns layout)
  "Bind the key writers for fixed-size components. LAYOUT supplies
offsets into a canonical heap page. Without it, read the slots of
a row already decoded for a covering tuple. Defer NULLs, varying
widths and encodings with a different width to INDEX-STORAGE-KEY."
  (let ((size 0)
        (parts nil))
    (dolist (key keys)
      (unless (integerp key) (return-from bind-composite-build-key nil))
      (let* ((slot (1- key))
             (column (aref columns slot))
             (type (pg-column-type column))
             (width (column-fixed-size column)))
        ;; Exclude fixed heap types without a scalar B-tree component.
        (when (or (not width) (member type '(:name :uuid :timetz :xid)))
          (return-from bind-composite-build-key nil))
        (push (list (if layout (aref (cdr layout) slot) slot) (bind-fixed-index-writer column) size) parts)
        (incf size (1+ width))))
    (setf parts (nreverse parts))
    (lambda (source off)
      (let ((key (index-key-buffer size nil)))
        (loop for (field write position) in parts
              for value = (if layout (funcall (cdr field) source (+ off (car field)))
                              (svref source field))
              unless (and (not (eq value +null+)) (funcall write key position value)) return nil
                finally (return key))))))

(defun index-build-insert-mask (page off len my-xid)
  "Recognize a retained insert before bypassing full tuple deformation.
Any update, delete or uncertain status still needs the pruning check."
  (when (>= len +size-of-heap-tuple-header+)
    (let ((mask (page-u16 page (+ off +heap-tuple-infomask-off+)))
          (xmin (full-xid-from-32 (page-u32 page (+ off +heap-tuple-xmin-off+)))))
      (when (and (not (logtest +heap-xmin-invalid+ mask))
                 (zerop (page-u32 page (+ off +heap-tuple-xmax-off+)))
                 (or (eql my-xid xmin) (xid-committed-p xmin)))
        mask))))

(defun inline-index-build-reader (keys columns my-xid)
  "Build a plain key in one allocation from fixed fields and at most
one inline text attribute. The fixed layout cannot locate fields after
that attribute. Use the canonical scan decoder to visit an owned row
buffer and a validated UTF-8 span. Defer compression, escaping and all
noncanonical rows to INDEX-STORAGE-KEY."
  (let ((slot (canonical-varlena-slot columns))
        (row (make-array (length columns)))
        (fixed 0) (texts 0) (parts nil))
    (unless (and slot (member (pg-column-type (aref columns slot)) '(:text :varchar)))
      (return-from inline-index-build-reader nil))
    (dolist (key keys)
      (unless (integerp key) (return-from inline-index-build-reader nil))
      (let* ((position (1- key))
             (column (aref columns position))
             (width (column-fixed-size column)))
        (cond ((= position slot) (incf texts) (push nil parts))
              (width
               (incf fixed (1+ width))
               (push (list position (bind-fixed-index-writer column) width) parts))
              (t (return-from inline-index-build-reader nil)))))
    (setf parts (nreverse parts))
    (flet ((encode (page start end)
             (declare (type (simple-array (unsigned-byte 8) (*)) page)
                      (type fixnum start end)
                      (optimize (speed 3)))
             ;; The receiver may only borrow PAGE until it returns.
             (when (and (plusp texts)
                        (or (> (+ (- end start) 4) +toast-index-target+)
                            (position 0 page :start start :end end)))
               (return-from encode :defer))
             (let* ((size (- end start))
                    (key (index-key-buffer (+ fixed (* texts (+ size 3))) nil))
                    (at 0))
               (declare (type (simple-array (unsigned-byte 8) (*)) key))
               (dolist (part parts key)
                 (cond (part
                        (destructuring-bind (position write width) part
                          (unless (funcall write key at (svref row position)) (return :defer))
                          (incf at (1+ width))))
                       (t
                        (setf (aref key at) +btree-text-key-tag+)
                        (replace key page :start1 (1+ at) :start2 start :end2 end)
                        (incf at (+ size 3))
                        (setf (aref key (- at 2)) 0 (aref key (1- at)) 0)))))))
      (let ((decode (make-canonical-heap-row-reader columns nil :varlena-only-p t :wire-text-receiver #'encode)))
        (when decode
          (lambda (page off len)
            (let ((mask (index-build-insert-mask page off len my-xid)))
              (when (and mask (funcall decode page off (+ off len) mask row))
                (let ((key (svref row slot)))
                  (when (typep key '(simple-array (unsigned-byte 8) (*))) key))))))))))

(defun fixed-index-build-reader (layout my-xid filter accept &key composite attribute type evaluate)
  "Bind the precomputed field readers to the retained-version checks."
  (lambda (page off len)
    (block read-key
      (let ((mask (index-build-insert-mask page off len my-xid)))
        (unless (and mask (canonical-fixed-heap-row-p page off (+ off len) mask layout))
          (return-from read-key nil)))
      (flet ((read-value (field)
               (funcall (cdr field) page (+ off (car field)))))
        (when (and filter (not (funcall accept (read-value filter))))
          (return-from read-key :excluded))
        (when composite (return-from read-key (funcall composite page off)))
        (let ((value (read-value attribute)))
          (encode-single-index-component
           (if evaluate (funcall evaluate value) value) type))))))

(defun bind-index-build-predicate (predicate)
  "Require an entire bare-column comparison. The leading-term binder alone
can return a prefilter that still needs a residual expression."
  (when (and (eq (first predicate) :binop)
             (or (eq (first (third predicate)) :col)
                 (eq (first (fourth predicate)) :col)))
    (bind-leading-integer-comparison predicate)))

(defun bind-inline-covering-suffix (table image last row)
  "Prepare a covering image ending in one short, inline datum.
The ordinary tuple writer re-encodes the logical value. A build may
copy the validated datum, including its length word, when both layouts
use the same representation. Decline altered storage, compressed or
external datums, and anything that might require index compression."
  (let* ((columns (pg-class-columns table))
         (column (aref columns last))
         (type (pg-column-type column))
         (n (length image))
         (fixed (and (plusp n) (subseq image 0 (1- n))))
         (prefix (and fixed (eq column (aref image (1- n)))
                      (member type '(:bytea :text :varchar :numeric))
                      (every #'column-fixed-size fixed)
                      (notany #'pg-column-dropped-p columns)
                      (make-fixed-heap-row-layout (subseq columns 0 last))))
         (read (and prefix (make-scan-slot-reader columns row nil nil prefix))))
    (when read
      (let ((values (make-array (length fixed) :initial-element 0))
            (scratch nil))
        (multiple-value-bind (size offsets data image-mask hoff) (heap-tuple-layout values fixed)
          (lambda (page off limit infomask)
            (when (and (typep page '(simple-array (unsigned-byte 8) (*)))
                       (funcall read page off limit infomask))
              (let ((pos (inline-varlena-field-cursor page off limit (car prefix)
                                                      (align-up (car prefix) (column-align column)))))
                (multiple-value-bind (begin end) (heap-inline-varlena-range page pos limit t)
                  (when (and begin (<= (+ 4 (- end begin)) +toast-index-target+)
                             (= (- begin pos) (plain-varlena-header-size column (- end begin)))
                             (case type
                               (:bytea t)
                               (:numeric (sql-numeric-from-varlena-payload page :start begin :end end))
                               (otherwise (%utf8-span-valid-p page begin end))))
                    (let* ((start (if (= 1 (- begin pos)) size (align-up size (column-align column))))
                           (length (+ start (- end pos))))
                      (setf scratch (zeroed-heap-tuple-buffer length scratch))
                      (write-heap-tuple-header scratch 0 0 0 0 0 n (logior image-mask +heap-hasvarwidth+) hoff)
                      (fill-heap-tuple scratch (index-tuple-values table fixed row nil values) fixed offsets data)
                      (replace scratch page :start1 start :start2 pos :end2 end))))))))))))

(defun make-covering-index-build-reader (idx table my-xid)
  "Bind the image writer once for plain covering keys. The raw fixed
key reader cannot preserve typed values. Decode only through the last
input and leave pruning, compression provenance and external access
to the full heap path."
  (unless (or (pg-index-predicate idx) (pg-index-expression-keys idx))
    (let* ((columns (pg-class-columns table))
           (last (1- (reduce #'max (index-build-input-columns idx))))
           (row (make-array (length columns)))
           (prefix (unless (some #'pg-column-dropped-p columns)
                     (make-fixed-heap-row-layout (subseq columns 0 (1+ last)))))
           (read-prefix (make-scan-slot-reader columns row nil nil prefix))
           (encode (bind-composite-build-key (pg-index-columns idx) columns nil))
           (image (index-tuple-columns idx table))
           (suffix (and encode (bind-inline-covering-suffix table image last row)))
           (n (length image))
           (values (make-array n))
           (scratch nil)
           (writer (make-heap-batch-writer image 0 0
                                           (cons (make-array n) (make-array n))
                                           (make-array n :initial-element nil))))
      (lambda (page off len)
        (let ((mask (index-build-insert-mask page off len my-xid)))
          (when mask
            (or (when suffix
                  (let* ((tuple (funcall suffix page off (+ off len) mask))
                         (key (and tuple (funcall encode row nil))))
                    (when key (index-key-with-return-tuple idx table row key tuple))))
                (multiple-value-bind (input compressed external)
                    (if (and read-prefix (funcall read-prefix page off (+ off len) mask))
                        row
                        (deform-heap-tuple page columns :start off :limit (+ off len)
                          :destination row :metadata :compression :decode-through last))
                  (unless (or compressed external)
                    (index-key-with-return-tuple idx table input
                                                 (or (and encode (funcall encode input nil))
                                                     (index-storage-key idx table (index-values idx input)))
                                                 (setf scratch (funcall writer (index-tuple-values table image input nil values) scratch))))))))))))

(defun make-index-build-key-reader (idx columns my-xid)
  "Read plain columns or one native integer call on canonical fixed rows.
A valid insert by this transaction or a committed transaction with no
xmax cannot be pruned. Other headers and layouts need the full heap path.
Return :EXCLUDED only for an exact false predicate and NIL to defer."
  (let* ((keys (index-key-specifications idx))
         (key (first keys))
         (predicate (pg-index-predicate idx)))
    (unless (and key (not (index-stores-tuple-p idx)) (notany #'pg-column-dropped-p columns))
      (return-from make-index-build-key-reader nil))
    (multiple-value-bind (evaluate slot)
        (if (integerp key) (values nil (1- key)) (native-unary-integer-column key))
      (unless slot (return-from make-index-build-key-reader nil))
      (multiple-value-bind (filter-slot accept) (bind-index-build-predicate predicate)
        (when (and predicate (not accept)) (return-from make-index-build-key-reader nil))
        (let ((layout (make-fixed-heap-row-layout columns)))
          (unless layout
            (return-from make-index-build-key-reader
              (and (not predicate) (inline-index-build-reader keys columns my-xid))))
          (let ((filter (and accept (aref (cdr layout) filter-slot))))
            (if (or (rest keys)
                    (and (integerp key) (signed-scan-datum-type-p (pg-column-type (aref columns slot)))))
                (let ((encode (bind-composite-build-key keys columns layout)))
                  (when encode
                    (fixed-index-build-reader layout my-xid filter accept :composite encode)))
                (let ((attribute (aref (cdr layout) slot))
                      (type (if evaluate (expr-type key) (pg-column-type (aref columns slot)))))
                  (fixed-index-build-reader layout my-xid filter accept
                                            :attribute attribute :type type :evaluate evaluate)))))))))

(defun index-build-raw-filter (index columns)
  "Skip decoding rows rejected by an exact partial index comparison.
The complete key reader needs a fixed layout. Even with a variable tail
or a unique build, the scan predicate can test a fixed integer prefix.
Keep survivors and uncertain layouts for normal predicate evaluation."
  (when (and (pg-index-predicate index) (notany #'pg-column-dropped-p columns))
    (multiple-value-bind (slot accept) (bind-index-build-predicate (pg-index-predicate index))
      (let ((reject (and accept (make-integer-column-page-predicate columns slot accept t))))
        (when reject
          (lambda (page start limit infomask)
            (if (nth-value 1 (funcall reject page start limit infomask))
                (progn (check-for-interrupts) nil)
                t)))))))

(defun index-build-column-value (index table tuple snapshot slot)
  (let ((row (htup-values tuple)))
    (when (heap-external-varlena-p (aref row slot))
      (materialize-index-build-attributes table tuple snapshot (pg-index-columns index)))
    (aref row slot)))

(defun make-index-build-column-reader (table slot snapshot my-xid)
  "Reuse the scalar scan decoder for retained plain fixed-width keys.
A SELECT's visibility test alone could discard an old or concurrent
version. Defer those headers to the ordinary index build horizon check."
  (let ((columns (pg-class-columns table)))
    (when (and (column-fixed-size (aref columns slot)) (notany #'pg-column-dropped-p columns))
      (multiple-value-bind (reader fallback) (make-scalar-page-reader table slot snapshot)
        (when reader
          (lambda (page off len)
            (let ((mask (index-build-insert-mask page off len my-xid)))
              (when mask
                (read-visible-scalar-value reader fallback page off (+ off len) mask)))))))))

(defun index-build-visible-page-p (page horizon)
  "Certify an insert-only page without pruning or freezing it. An index
build visits only retained versions. Setting ALL_VISIBLE requires a
separate check of every slot, including any pending LP_DEAD cleanup.
Leave mixed inserters and uncertain headers to VACUUM."
  (declare (inline heap-page-xid-fields page-u16) (optimize (speed 3)))
  (let ((inserter nil)
        (reference *next-xid*))
    (do-page-items (page slot offset flags len)
      (unless (= flags +lp-unused+)
        (unless (= flags +lp-normal+) (return-from index-build-visible-page-p nil))
        (check-heap-edit-bounds page offset len)
        (when (logtest (logior +heap-xmin-invalid+ +heap-xmax-committed+
                               +heap-xmax-locked-only+ +heap-xmax-is-multi+)
                       (page-u16 page (+ offset +heap-tuple-infomask-off+)))
          (return-from index-build-visible-page-p nil))
        (multiple-value-bind (xmin xmax) (heap-page-xid-fields page (+ offset +heap-tuple-xmin-off+))
          (unless (and (zerop xmax) (or (not inserter) (eql xmin inserter)))
            (return-from index-build-visible-page-p nil))
          (setf inserter xmin))))
    (and inserter
         (vacuum-visible-inserter-p inserter (full-xid-from-32 inserter reference)
                                    horizon +first-normal-xid+))))

(defun make-index-build-visibility-writer (node horizon)
  "Accumulate visibility hints while the ordinary build gate excludes
writers and VACUUM. As in on-access pruning, only old committed rows
can justify a bit. Preserve existing bits and write each changed VM
page once. Its proof remains valid even if index publication fails."
  (let ((current nil) (map nil) (new-p nil) (changed nil))
    (labels ((flush ()
               (when changed
                 (with-wal-page-batch
                   (if new-p (visibilitymap-extend-page node current map)
                       (buf-write node current map :visibility :take-ownership)))
                 (setf changed nil)))
             (observe (block page)
               (multiple-value-bind (vm-block offset shift) (visibilitymap-location block)
                 (unless (eql current vm-block)
                   (flush)
                   (setf current vm-block map (buf-read node current :visibility) new-p (not map))
                   (when new-p (setf map (page-init))))
                 (let ((mask (ash +vm-all-visible-bit+ shift)))
                   (when (and (not (logtest mask (aref map offset)))
                              (index-build-visible-page-p page horizon))
                     (setf (aref map offset) (logior (aref map offset) mask)
                           changed t))))))
      (values #'observe #'flush))))

(defun map-index-build-entries (idx table snapshot removal-horizon function
                                &key keys-only value-slot detached-p (first-block 0) past-block)
  "Visit retained TIDs and keys. KEYS-ONLY callers need no tuple or SQL values.
VALUE-SLOT passes one logical datum, including NULL, without encoding a key."
  (let* ((*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (my-xid (and *backend* (backend-xid *backend*)))
         (heap (pg-class-relfilenode table))
         (columns (pg-class-columns table))
         (handle (make-buf-page-handle))
         (end (or past-block (buf-nblocks heap)))
         (*smgr-read-window* (when (or value-slot keys-only)
                               (make-sequential-scan-window end first-block)))
         (replacement (current-relation-replacement heap :main))
         (scratch (cond (*smgr-read-window* (smgr-read-window-scratch *smgr-read-window*))
                        (replacement (make-page))))
         (reader (cond (value-slot (make-index-build-column-reader table value-slot snapshot my-xid))
                       ((and keys-only (index-stores-tuple-p idx))
                        (make-covering-index-build-reader idx table my-xid))
                       (keys-only (make-index-build-key-reader idx columns my-xid))))
         (filter (unless reader (index-build-raw-filter idx columns)))
         (predicate-columns (index-build-predicate-columns idx)))
    (multiple-value-bind (observe finish)
        (when (and detached-p *wal-ready* (not replacement)
                   (not (or (pg-index-predicate idx) (pg-index-expression-keys idx)
                            (current-relation-replacement heap :visibility))))
          (make-index-build-visibility-writer heap removal-horizon))
      (loop for block from first-block below end
            do (check-for-interrupts)
               (when *vacuum-stop-requested-p* (check-vacuum-stop block))
               (with-buf-read-page (page heap block :main scratch handle)
                 (when page
                   (when observe (funcall observe block page))
                   (do-live-page-items (page offnum off len)
                     (let ((key (and reader (funcall reader page off len))))
                       (if key
                           (cond (value-slot (funcall function block offnum key))
                                 ((not (eq key :excluded)) (funcall function block offnum key nil nil)))
                           (let ((tuple (heapam-deform-page-item page block offnum off len columns nil nil my-xid filter)))
                             (when (and tuple
                                        (or (and (eql my-xid (htup-xmin tuple)) (zerop (htup-xmax tuple)))
                                            (not (tuple-prunable-p (htup-xmin tuple)
                                                                   (htup-xmax tuple)
                                                                   removal-horizon))))
                               (if value-slot
                                   (funcall function block offnum
                                            (index-build-column-value idx table tuple snapshot value-slot))
                                   (multiple-value-bind (key vals)
                                       (index-build-key idx table tuple snapshot predicate-columns)
                                     (when key (funcall function block offnum key tuple vals))))))))))))
      (when finish (funcall finish)))))

(defun sort-private-index-entries (entries budget)
  "Preserve physical TID order within each key. Relink the existing conses for
short equal-width keys. The executor's integer-pair radix sort requires two
signed key vectors and a permutation workspace, which this spool lacks."
  (let* ((sample (btree-logical-key (caar entries)))
         (width (length sample))
         (prefix width)
         (comparisons 0))
    (flet ((general-sort ()
             (stable-sort entries (lambda (a b)
                                    (when (zerop (logand (incf comparisons) 4095))
                                      (check-for-interrupts))
                                    (key< (first a) (first b))))))
      (unless (and (<= width 24) (>= budget 4160))
        (return-from sort-private-index-entries (general-sort)))
      (loop for (stored) in entries for key = (btree-logical-key stored) for index from 0
            do (when (zerop (logand index 4095)) (check-for-interrupts))
               (unless (= (length key) width)
                 (return-from sort-private-index-entries (general-sort)))
               (loop for i below prefix
                     unless (= (aref key i) (aref sample i))
                       do (setf prefix i) (return))))
    (let ((heads (make-array 256))
          (tails (make-array 256)))
      (loop for offset downfrom (1- width) to prefix
            do (fill heads nil)
               ;; Each pass preserves the order established by lower bytes.
               (loop for index from 0 while entries
                     for cell = entries
                     for digit = (aref (btree-logical-key (caar cell)) offset)
                     do (when (zerop (logand index 4095)) (check-for-interrupts))
                        (setf entries (cdr cell))
                        (if (aref heads digit)
                            (setf (cdr (aref tails digit)) cell)
                            (setf (aref heads digit) cell))
                        (setf (aref tails digit) cell))
               (loop for digit downfrom 255 to 0
                     when (aref heads digit)
                       do (setf (cdr (aref tails digit)) entries
                                entries (aref heads digit)))))
    entries))

(defun write-index-build-run (entries width register-run)
  "Spill sorted fixed-width keys, ordered TIDs and CRC32C. Use the
leaf item's key-length field for the posting count or typed image
length. Each run has one format and a known comparison width. A SQL
sort envelope would require decoding those ordered bytes."
  (declare (type fixnum width) (optimize (speed 3)))
  (with-query-temp-output (path output t register-run)
    (let ((buffer (make-query-sort-spill-buffer))
          (used 0))
      (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
               (type fixnum used))
      (loop for (key . tid) in entries
            for posting = (vectorp tid)
            for tuple of-type (or null (simple-array (unsigned-byte 8) (*))) = (btree-return-tuple key)
            for size of-type fixnum = (if posting (length tid) (+ width 8 (length tuple)))
            do (when (> (+ used size 4) (length buffer))
                 (check-for-interrupts)
                 (write-compact-sort-spill-frame output path buffer 0 used)
                 (setf used 0))
               (if posting
                   (progn
                     (replace buffer (the (simple-array (unsigned-byte 8) (*)) tid) :start1 used)
                     (page-set-u16 buffer used (truncate (- size width 2) 6)))
                   (let ((offset (+ used width 2)))
                     (page-set-u16 buffer used (if tuple (length tuple) 1))
                     (replace buffer (the (simple-array (unsigned-byte 8) (*)) (btree-logical-key key)) :start1 (+ used 2))
                     (btree-write-packed-tid buffer offset tid)
                     (when tuple (replace buffer tuple :start1 (+ offset 6)))))
               (page-set-u32 buffer (+ used size) (wal-crc32 buffer used (+ used size)))
               (incf used (+ size 4)))
      (when (plusp used)
        (write-compact-sort-spill-frame output path buffer 0 used)))
    path))

(defun load-index-build-runs (node runs width count &optional tuple-p)
  "Merge nonunique keys directly into unpublished B-tree leaves.
Runs cover consecutive stretches of the heap, so the first physical
TID orders a whole posting against the same key from another run."
  (declare (type (integer 0 24) width) (inline page-u16 page-u32) (optimize (speed 3)))
  (let* ((start (+ width 2))
         (minimum (+ start 6 4))
         (limit (btree-posting-span-limit width)))
    (labels ((read-entry (input buffer consumed)
               (declare (type (simple-array (unsigned-byte 8) (*)) buffer))
               (let ((end (read-sequence buffer input :end minimum)))
                 (when (zerop end) (return-from read-entry +query-spill-eof+))
                 (unless (= end minimum) (error "Truncated index build run"))
                 (let* ((field (page-u16 buffer 0))
                        (n (if tuple-p 1 field))
                        (size (+ start (* 6 n) (if tuple-p field 0))))
                   (unless (if tuple-p
                               (and (>= field +btree-return-header-size+)
                                    (<= size +btree-max-return-item-size+))
                               (<= 1 n limit))
                     (error "Invalid index build run count"))
                   (when (and (> (+ size 4) end)
                              (/= (+ size 4) (read-sequence buffer input :start end :end (+ size 4))))
                     (error "Truncated index build run"))
                   (unless (= (page-u32 buffer size) (wal-crc32 buffer 0 size))
                     (error "Index build run checksum mismatch"))
                   (account-compact-spill-read input (+ size 4))
                   (decf count n)
                   (let* ((entry (or consumed (cons (make-array width :element-type '(unsigned-byte 8)) nil)))
                          (old (cdr entry)))
                     (replace (the (simple-array (unsigned-byte 8) (*)) (car entry)) buffer :start2 2 :end2 start)
                     (cond
                       ((and (not tuple-p) (= n 1))
                        (setf (cdr entry) (btree-read-packed-tid buffer start)))
                       (t
                        (when (and tuple-p (not (btree-return-header-p buffer (+ start 6) size)))
                          (error "Invalid return tuple in index build run"))
                        (page-set-u16 buffer 0 (logior width (if tuple-p +btree-return-flag+ +btree-posting-flag+)))
                        (setf (cdr entry) (if (and (vectorp old) (= (length old) size))
                                              (replace (the (simple-array (unsigned-byte 8) (*)) old) buffer :end2 size)
                                              (subseq buffer 0 size)))))
                     entry))))
             (first-tid (entry)
               (let ((tid (cdr entry)))
                 (if (vectorp tid)
                     (locally (declare (type (simple-array (unsigned-byte 8) (*)) tid))
                       (btree-read-packed-tid tid start))
                     tid)))
             (before-p (left right)
               (let ((order (compare-octet-vector-to-span (car left) (car right) 0 width)))
                 (if (zerop order) (< (first-tid left) (first-tid right)) (minusp order)))))
      (let ((iterator (make-query-sort-merge-iterator runs nil :reuse-mode t :read-item #'read-entry
                                                               :item-less-p #'before-p)))
        (flet ((next ()
                 (let ((entry (sql-iterator-next iterator)))
                   (when (or (minusp count) (and (null entry) (plusp count)))
                     (error "Unexpected index build run length"))
                   entry)))
          (unwind-protect
               (btree-build-private node (list (next)) :detached-p t :next-leaf #'next)
            (close-sql-iterator iterator)))))))

(defun replayable-index-build-p (idx postings-p)
  "A private build may exhaust its sort budget and restart in heap order.
Only detached nonunique indexes may repeat native integer evaluations.
Unique builds must keep duplicate checks ordered against expression errors."
  (and (or (null (pg-index-predicate idx))
           (and postings-p (nth-value 1 (bind-index-build-predicate (pg-index-predicate idx)))))
       (every (lambda (key)
                (or (integerp key) (and postings-p (native-unary-integer-column key))))
              (index-key-specifications idx))))

(defun try-private-index-build (idx table snapshot removal-horizon &optional detached-p)
  "Sort replayable keys before writing the first index page.
Restore heap order before stable sorting so each
nonunique posting keeps TIDs in physical order. Unique and replacement
builds retain the distinct-key check before loading resident entries.
Only a detached nonunique index can merge spilled runs. All fallbacks
precede the first page write so the ordinary scan starts on an empty tree."
  (let* ((node (pg-index-relfilenode idx))
         (memory (effective-query-work-memory-bytes))
         (tuple-p (index-stores-tuple-p idx))
         (mergeable-p (and detached-p (not (pg-index-unique-p idx))))
         (postings-p (and mergeable-p (not tuple-p)))
         ;; Reserve 64 KiB for output, radix buckets and run metadata.
         ;; During merge, allow 128 KiB per input for buffering and
         ;; cap the run count so parent downlinks fit as leaves drain.
         ;; A finite temp quota must not displace WAL scratch space.
         (fan-in (if (and mergeable-p (not (effective-query-temp-file-limit *backend*)))
                     (min 32 (floor memory 131072)) 0))
         (limit (if (>= fan-in 2) (- memory 65536) memory))
         (budget limit)
         (ordered t)
         (entries nil)
         (runs nil)
         (count 0)
         (width nil))
    (unless (and (or detached-p (current-relation-replacement node :main))
                 (replayable-index-build-p idx postings-p))
      (return-from try-private-index-build nil))
    (labels ((sorted ()
               (let* ((input (nreverse entries))
                      (result (if ordered input
                                  (sort-private-index-entries input (+ budget (- memory limit))))))
                 (cond (postings-p (btree-pack-private-postings result))
                       ((and tuple-p (not (pg-index-unique-p idx))) result)
                       (ordered result)
                       (t
                        (loop for (left right) on result for position from 0 while right
                              when (zerop (logand position 4095)) do (check-for-interrupts)
                                when (key= (first left) (first right))
                                  do (return-from try-private-index-build nil))
                        result))))
             (spill ()
               ;; Bound open inputs and parent downlinks during the merge.
               ;; Use fixed-width uncompressed comparison keys. Return
               ;; tuples vary in length but never form part of a downlink.
               (unless width (setf width (length (btree-logical-key (caar entries)))))
               (unless (and (<= width 24)
                            (loop for (key) in entries
                                  always (and (= (length (btree-logical-key key)) width)
                                              (not (btree-segmented-payload key)))))
                 (return-from try-private-index-build nil))
               (write-index-build-run (sorted) width (lambda (path) (push path runs)))
               (setf budget limit entries nil ordered t))
             (collect-key (block offnum key tuple values)
               (declare (ignore tuple values))
               (unless (or tuple-p (btree-private-build-key-p key))
                 (return-from try-private-index-build nil))
               (let ((size (if tuple-p
                               (+ 128 (align-up (length (btree-logical-key key)) 16)
                                  (align-up (length (btree-storage-key-payload key)) 16)
                                  (align-up (length (btree-return-tuple key)) 16))
                               (+ 48 (align-up (length key) 16)))))
                 (when (> size budget)
                   (unless (and entries (< (1+ (length runs)) fan-in))
                     (return-from try-private-index-build nil))
                   (spill))
                 (decf budget size))
               (when entries
                 (let ((order (key-compare (caar entries) key)))
                   (when (and (zerop order) (not postings-p)
                              (or (not tuple-p) (pg-index-unique-p idx)))
                     (return-from try-private-index-build nil))
                   (when (plusp order) (setf ordered nil))))
               (incf count)
               (push (cons key (btree-tid-key block offnum)) entries)))
      (with-query-temp-files
        (unwind-protect
             (progn
               (map-index-build-entries idx table snapshot removal-horizon #'collect-key :keys-only t :detached-p detached-p)
               (cond (runs (spill) (load-index-build-runs node runs width count tuple-p))
                     (entries (btree-build-private node (sorted) :detached-p detached-p)))
               t)
          (dolist (path runs) (delete-query-temp-file path)))))))

(defun map-lossy-index-build-values (index table snapshot removal-horizon function
                                     &key detached-p (first-block 0) past-block)
  (map-index-build-entries index table snapshot removal-horizon function
                           :detached-p detached-p :value-slot (1- (first (pg-index-columns index)))
                           :first-block first-block :past-block past-block))

(defun build-gin-index (index table snapshot removal-horizon &optional detached-p)
  (call-with-gin-accumulator
   index
   (lambda (add)
     (map-lossy-index-build-values
      index table snapshot removal-horizon
      (lambda (block offset value)
        (funcall add value (btree-tid-key block offset)))
      :detached-p detached-p))
   :building-p t))

(defun build-brin-index (index table snapshot removal-horizon &optional detached-p)
  "Scan in heap order as in brinbuild. Seal each range, including
empty ranges and a partial last one. Only the current map page needs
to be private. The table DDL gate protects the heap extent."
  (let* ((node (pg-index-relfilenode index))
         (width (brin-pages-per-range index))
         (ranges (max 1 (ceiling (buf-nblocks (pg-class-relfilenode table)) width)))
         (range 0)
         (summary (make-brin-summary))
         (page nil))
    (labels ((finish-range ()
               (let ((block (brin-map-block range)))
                 (unless page (setf page (brin-new-page index block)))
                 (brin-store-summary page range summary)
                 (incf range)
                 (when (or (= range ranges) (/= block (brin-map-block range)))
                   (with-btree-relation-lock (node)
                     (with-index-page-update (node)
                       (buf-write node block page :main :take-ownership)))
                   (setf page nil))
                 (setf summary (make-brin-summary))))
             (accept (block offset value)
               (declare (ignore offset))
               (loop while (>= block (* (1+ range) width)) do (finish-range))
               (brin-add-value summary value)))
      (map-lossy-index-build-values index table snapshot removal-horizon #'accept :detached-p detached-p)
      (loop while (< range ranges) do (finish-range)))))

(defun build-index-entries (idx table &key unique name detached-p (removal-horizon (vacuum-data-oldest-xmin)))
  "Populate IDX with heap versions retained by REMOVAL-HORIZON.
DETACHED-P identifies the unpublished, freshly allocated CREATE INDEX target.
The default horizon includes local activity and physical slots.

UNIQUE checks only tuples visible to the fresh statement snapshot. The caller
holds the table DDL gate, which has drained other writers and maintenance
before this removal horizon is captured."
  (with-wal-write-scratch
    (let ((snapshot *current-snapshot*))
      (if (btree-index-p idx)
          (unless (try-private-index-build idx table snapshot removal-horizon detached-p)
            (call-with-index-build-inserter
             idx table snapshot unique name
             (lambda (insert)
               (map-index-build-entries idx table snapshot removal-horizon insert :keys-only (not unique) :detached-p detached-p))))
          (funcall (index-am-build (index-access-method (pg-index-method idx)))
                   idx table snapshot removal-horizon detached-p))
      (setf (pg-index-valid-p idx) t))
    (values)))

(defun build-unique-index (idx table name)
  (build-index-entries idx table :unique t :name name))

(defun check-not-null-existing (table attnums constraint-name)
  (do-table-tuples (tuple table)
    (let ((values (htup-values tuple)))
      (dolist (attnum attnums)
        (when (eq (aref values (1- attnum)) +null+)
          (let ((col (aref (pg-class-columns table) (1- attnum))))
            (ereport "23502"
                     "column \"~a\" of relation \"~a\" contains null values"
                     (pg-column-name col)
                     (or constraint-name (pg-class-name table)))))))))

(defun table-not-null-reserved-names (columns constraints)
  "Names installed in the table catalog pass, before key indexes exist."
  (remove nil
          (append (loop for constraint in constraints
                        when (eq (getf constraint :kind) :check)
                          collect (getf constraint :name))
                  (loop for column in columns
                        append (cons (getf column :notnull-name)
                                     (mapcar (lambda (check) (getf check :name))
                                             (getf column :checks)))))))

(defun table-constraint-reserved-names (columns constraints)
  "Collect explicit names that must be preserved during default index naming."
  (remove nil
          (append (mapcar (lambda (constraint) (getf constraint :name)) constraints)
                  (loop for column in columns
                        append (list* (getf column :notnull-name)
                                      (getf column :primary-name)
                                      (getf column :unique-name)
                                      (mapcar (lambda (check) (getf check :name))
                                              (getf column :checks)))))))

(defun exec-create-table (stream ast)
  (let* ((name (getf ast :name))
         (db nil)
         (existing nil))
    ;; Catalog hash tables are mutated by DDL under the write lock.  Capture a
    ;; consistent existence check before doing any work outside that lock.
    (with-write-lock
      (setf db (current-database)
            existing (relation-name-in-use-p db name)))
    (when existing
      (if (getf ast :if-not-exists)
          (progn
            (send-notice stream
                         (format nil "relation \"~a\" already exists, skipping" name)
                         "NOTICE" "42P07")
            (send-command-complete stream "CREATE TABLE")
            (return-from exec-create-table nil))
          (ereport "42P07" "relation \"~a\" already exists" name)))
    (let ((cols (getf ast :columns))
          (constraints (getf ast :constraints)))
      (let ((names (mapcar (lambda (c) (getf c :name)) cols)))
        (when (/= (length names)
                  (length (remove-duplicates names :test #'string=)))
          (ereport "42701" "column specified more than once")))
      (let ((pk-count (+ (count-if (lambda (c) (getf c :primary)) cols)
                         (count-if (lambda (c) (eq (getf c :kind) :primary))
                                   constraints))))
        (when (> pk-count 1)
          (ereport "42P16"
                   "multiple primary keys for table \"~a\" are not allowed"
                   name)))
      (with-logical-ddl-publication (ast)
        (let* ((*catalog-save-error-after-durable-p* nil)
               (reserved-names (table-constraint-reserved-names cols constraints))
               (array-owner (catalog-row-array-relation db name))
               (prior-array-name (when array-owner (pg-class-row-array-name array-owner)))
               (class (create-table* db name cols reserved-names (getf ast :autovacuum-options)
                                     (table-not-null-reserved-names cols constraints)))
               (durable-generation *catalog-durable-generation*)
               (terminal-appended nil))
          ;; Once the terminal catalog WAL record is appended, recovery owns the
          ;; outcome even if a later flush or catalog image write fails. Do not
          ;; drop the table or its owned relations after that point.
          (with-error-cleanup
              (e (unless (or terminal-appended *catalog-save-error-after-durable-p*
                             (> *catalog-durable-generation* durable-generation))
                   (progn
                     ;; CREATE TABLE is one statement. A failed constraint
                     ;; build must not leave earlier indexes published.
                     (when (eq class (lookup-table name))
                       (drop-table* db name))
                     (when array-owner
                       (setf (pg-class-row-array-name array-owner) prior-array-name))
                     (save-catalog :applied-logical-event-id nil))))
            (install-table-expressions class cols constraints)
            (dolist (c (remove-if (lambda (c) (eq (getf c :kind) :check)) constraints))
              (let ((attnums (resolve-attnums class (getf c :columns)))
                    (include (resolve-attnums class (getf c :include))))
                (check-distinct-constraint-columns class attnums
                                                   (eq (getf c :kind) :primary))
                (case (getf c :kind)
                  (:primary
                   (dolist (attnum attnums)
                     (catalog-set-column-not-null class (aref (pg-class-columns class) (1- attnum)) t))
                   (let ((idx (create-index*
                               db
                               (or (getf c :name)
                                   (generate-index-name db name "pkey" reserved-names))
                               class attnums :unique t :primary t :include-columns include
                               :constraint t)))
                     (build-unique-index idx class (pg-index-name idx))
                     (fsync-index idx)))
                  (:unique
                   (let ((idx (create-index*
                               db
                               (or (getf c :name)
                                   (generate-unique-index-name
                                    db name class (append attnums include) reserved-names))
                               class attnums :unique t :include-columns include
                               :constraint t
                               :nulls-not-distinct
                               (getf c :nulls-not-distinct))))
                     (build-unique-index idx class (pg-index-name idx))
                     (fsync-index idx))))))
            (dolist (idx (table-indexes class))
              ;; CREATE TABLE starts with an empty heap; table-level indexes
              ;; have been built above and inline indexes are empty here.
              (setf (pg-index-valid-p idx) t)
              (fsync-index idx))
            (save-catalog :final-ddl-p t :logical-event
                          (logical-catalog-event-for-ast ast)
                          :on-record-appended (lambda () (setf terminal-appended t)))
            (let ((toast (pg-class-toast class)))
              (note-maintenance-created-heaps (pg-class-relfilenode class)
                                              (when toast (pg-toast-relfilenode toast)))))))
      (send-command-complete stream "CREATE TABLE"))))

(defun check-no-dependent-view (relation relations)
  (multiple-value-bind (oid kind name)
      (etypecase relation
        (pg-class (values (pg-class-oid relation) "table" (pg-class-name relation)))
        (pg-index (values (pg-index-oid relation) "index" (pg-index-name relation))))
    (let ((dependent (first (dependent-views relations oid))))
      (when dependent
        (ereport "2BP01" "cannot drop ~a ~s because view ~s depends on it"
                 kind name (pg-class-name dependent))))))

(defun exec-drop-table (stream ast)
  (let* ((names (getf ast :names))
         (if-exists (getf ast :if-exists))
         (db nil)
         (relations nil)
         (relfilenodes nil)
         (dropped-names nil))
    (with-write-lock
      (setf db (current-database)
            relations
            (remove-duplicates
             (mapcar (lambda (reference)
                       (let ((class (lookup-sql-user-relation reference t))
                             (name (sql-relation-base-name reference)))
                         (unless (or class if-exists)
                           (ereport "42P01" "table \"~a\" does not exist" name))
                         (cons name class)))
                     names)
             :test (lambda (left right)
                     (and (eq (cdr left) (cdr right))
                          (equal (car left) (car right))))
             :from-end t)
            relfilenodes
            (loop for entry in relations
                  for class = (cdr entry)
                  when class collect (pg-class-relfilenode class)))
      (when (some (lambda (entry) (partition-table-p (cdr entry))) relations)
        (invoke-restart 'stage-partition-ddl relations)))
    (with-relation-build-locks (relfilenodes t)
      (with-logical-ddl-publication (ast)
        ;; A concurrent DROP/CREATE may have replaced a name while we waited.
        ;; Never delete a relation whose gate was not part of this operation.
        (dolist (entry relations)
          (let* ((name (car entry))
                 (original (cdr entry))
                 (current (gethash name (database-tables db))))
            (when (and original (partition-table-p current)
                       (eql (pg-class-oid original) (pg-class-oid current)))
              (invoke-restart 'stage-partition-ddl relations))
            (when (and original
                       (not (eq original current))
                       (not if-exists))
              (if current
                  (ereport "55000" "table \"~a\" changed while waiting for lock"
                           name)
                  (ereport "42P01" "table \"~a\" does not exist" name)))))
        (let ((tables (loop for (name . original) in relations
                            when (and original (eq original (gethash name (database-tables db))))
                              collect original)))
          (check-stored-regclass-drop-dependencies
           db (append tables (loop for table in tables append (table-indexes table)))))
        (with-catalog-mutation-rollback (db)
          (dolist (entry relations)
            (let* ((name (car entry))
                   (original (cdr entry))
                   (current (gethash name (database-tables db))))
              (if (and original (eq original current))
                  (progn
                    (check-no-dependent-view current (database-tables db))
                    (dolist (index (table-indexes current))
                      (check-no-dependent-view index (database-tables db)))
                    (drop-table* db name)
                    (push name dropped-names))
                  (send-notice stream
                               (format nil "table \"~a\" does not exist, skipping"
                                       name)))))
          (cond (dropped-names
                 (let ((replay (copy-list ast)))
                   (setf (getf replay :names) (nreverse dropped-names))
                   (save-catalog :final-ddl-p t :logical-event
                                 (logical-catalog-event-for-ast replay))))
                (*logical-event-schema-contract*
                 (logical-validate-schema-contract-under-write-lock
                  (getf *logical-event-schema-contract* :schema-after) :after))))))
    (send-command-complete stream "DROP TABLE")))

(defun drop-index-relation-lock-set (entries table-lookup)
  "Return each index and owning heap relfilenode from captured ENTRIES."
  (loop for entry in entries
        for index = (cdr entry)
        for table = (when index
                      (funcall table-lookup (pg-index-table-oid index)))
        when (partition-index-p index)
          do (ereport "2BP01" "cannot drop index ~s in a partition hierarchy" (pg-index-name index))
        when index
          append (cons (pg-index-relfilenode index)
                       (when table (list (pg-class-relfilenode table))))))

(defun expression-index-definition-p (ast)
  (or (getf ast :index-keys) (getf ast :predicate)))

(defun assign-index-definition-identity (definition oid)
  "Give a detached index and its provisional storage the same identity."
  (setf (pg-index-oid definition) oid
        (pg-index-relfilenode definition) oid)
  definition)

(defun allocate-index-definition (table ast columns)
  "Analyze a detached index before allocating its persistent storage identity."
  (assign-index-definition-identity
   (if (expression-index-definition-p ast)
       (make-analyzed-index-object nil (getf ast :name) table ast)
       (make-plain-index-definition table ast columns))
   (allocate-detached-index-oid)))

(defun exec-create-index (stream ast)
  "Build privately while holding the table gate, then publish the index.
OID reservation, build, file sync and detached relfile cleanup stay outside the
final publication scope. Under the write and catalog locks, revalidate and capture
a fresh schema precondition before mutation, event creation and durable save or
catalog rollback.
Release these locks before waiting for commit or sending replies."
  (let* ((*catalog-save-error-after-durable-p* nil)
         (name (getf ast :name))
         (advanced-p (expression-index-definition-p ast))
         (columns (getf ast :columns))
         (if-not-exists (and (null *logical-event-apply-id*) (getf ast :if-not-exists)))
         (db nil)
         (table nil)
         (existing nil)
         (skipped nil))
    (with-write-lock
      (setf db (current-database)
            table (resolve-table-or-error (getf ast :table)))
      (check-index-key-count (append (or (getf ast :index-keys) columns) (getf ast :include)))
      (setf existing (relation-name-in-use-p db name))
      (when (and existing (not advanced-p))
        (let ((attnums (resolve-attnums table columns)))
          (when if-not-exists (plain-index-opclass table attnums ast)))))
    (when existing
      (if if-not-exists
          (progn
            (send-notice stream
                         (format nil "relation \"~a\" already exists, skipping" name)
                         "NOTICE" "42P07")
            (send-command-complete stream "CREATE INDEX")
            (return-from exec-create-index nil))
          (ereport "42P07" "relation \"~a\" already exists" name)))
    (with-relation-build-lock ((pg-class-relfilenode table))
      (let ((*current-snapshot* (refresh-statement-snapshot))
            (idx nil)
            (routine-bindings nil)
            (preserve-relfile nil))
        ;; The table gate prevents schema changes and writers while the build
        ;; runs. Resolve the columns and reserve the OID only after the gate is
        ;; acquired, using a durable reservation before creating the relfile.
        (with-write-catalog-locks
          (setf table (admitted-partition-table table))
          (let ((attnums (unless advanced-p (resolve-attnums table columns))))
            (setf existing (relation-name-in-use-p db name))
            (when existing
              (if if-not-exists
                  (setf skipped t)
                  (ereport "42P07" "relation \"~a\" already exists" name)))
            (when (and skipped (not advanced-p)) (plain-index-opclass table attnums ast))
            (unless skipped
              (setf idx (allocate-index-definition table ast attnums)
                    routine-bindings (index-build-routine-bindings idx)))))
        (unless skipped
          (handler-case
              (progn
                (initialize-index-storage idx)
                (build-index-entries idx table :detached-p t :unique (pg-index-unique-p idx) :name name)
                (fsync-index idx)
                (wal-test-pause :after-ordinary-index-build)
                (with-logical-ddl-publication (ast)
                  (ensure-current-table table)
                  (setf existing (relation-name-in-use-p db name))
                  (when existing
                    (if if-not-exists
                        (setf skipped t)
                        (ereport "42P07" "relation \"~a\" already exists" name)))
                  (unless skipped
                    (validate-index-build-routine-bindings routine-bindings #'sql-stored-routine-by-oid)
                    (validate-index-build-logical-capture routine-bindings db))
                  (let ((durable-generation *catalog-durable-generation*))
                    (handler-case
                        (progn
                          (if skipped
                              (progn
                                (wal-defer-relation-delete (pg-index-relfilenode idx))
                                (save-catalog :final-ddl-p t :applied-logical-event-id nil))
                              (progn
                                (publish-index* db idx table)
                                (save-catalog :final-ddl-p t :logical-event
                                              (logical-catalog-event-for-ast ast)))))
                      (error (publish-condition)
                        ;; Do not roll back memory if WAL has published this
                        ;; catalog image: later writes must keep maintaining
                        ;; any index that restart recovery will restore.
                        (if (or *catalog-save-error-after-durable-p*
                                (> *catalog-durable-generation* durable-generation))
                            (setf preserve-relfile t)
                            ;; Keep catalog readers behind *write-lock* while
                            ;; undoing a publication that was not durable.
                            (when (eq idx (gethash name (database-indexes db)))
                              (remhash name (database-indexes db))
                              (setf (pg-class-indexes table)
                                    (delete (pg-index-oid idx)
                                            (pg-class-indexes table)))))
                        (error publish-condition))))))
            (error (condition)
              ;; Before publication, no reader can know this relfilenode, so
              ;; discard its pages together with a catalog save.
              (unless (or preserve-relfile *wal-poisoned*)
                (handler-case
                    (with-write-catalog-locks
                      (wal-defer-relation-delete (pg-index-relfilenode idx))
                      (save-catalog :applied-logical-event-id nil))
                  (error (cleanup-condition)
                    (declare (ignore cleanup-condition)))))
              (error condition))))))
    (when skipped
      (send-notice stream
                   (format nil "relation \"~a\" already exists, skipping" name)
                   "NOTICE" "42P07"))
    (send-command-complete stream "CREATE INDEX")))

(defun refresh-index-ddl-target (name original &optional if-exists)
  "Follow catalog versions of the same locked index, never a replacement."
  (let ((current (lookup-index name)))
    (cond
      ((and current (= (pg-index-oid current) (pg-index-oid original))
            (eql (pg-index-relfilenode current) (pg-index-relfilenode original)))
       current)
      (current
       (ereport "55000" "index \"~a\" changed while waiting for lock" name))
      ((not if-exists)
       (ereport "42704" "index \"~a\" does not exist" name)))))

(defun logical-index-drop-ast (database ast entries)
  "Exclude local-only indexes and relations that appeared after target capture."
  (let ((names
          (loop for (name . index) in entries
                for current = (gethash name (database-indexes database))
                when (or (null current)
                         (and (eq index current) (pg-index-logical-visible-p current)))
                  collect name)))
    (when names
      (let ((event (copy-list ast)))
        (setf (getf event :names) names)
        event))))

(defun logical-index-ddl-event (ast)
  "Verify the received event's target shape even when local cleanup emits no event."
  (cond
    (ast (logical-catalog-event-for-ast ast))
    (*logical-event-schema-contract*
     (logical-validate-schema-contract-under-write-lock
      (getf *logical-event-schema-contract* :schema-after) :after)
     nil)))

(defun exec-drop-index (stream ast)
  (let* ((names (getf ast :names))
         (if-exists (getf ast :if-exists))
         (database nil)
         (entries nil)
         (relfilenodes nil))
    (with-write-lock
      (setf database (current-database)
            entries (mapcar (lambda (name) (cons name (lookup-index name))) names)
            relfilenodes (drop-index-relation-lock-set entries #'find-table-by-oid)))
    (dolist (entry entries)
      (unless (or (cdr entry) if-exists)
        (ereport "42704" "index \"~a\" does not exist" (car entry))))
    (with-relation-build-locks (relfilenodes t)
      (with-logical-ddl-publication (ast)
        (dolist (entry entries)
          (when (cdr entry)
            (setf (cdr entry) (refresh-index-ddl-target (car entry) (cdr entry) if-exists))
            (when (partition-index-p (cdr entry))
              (ereport "2BP01" "index ~s was attached to a partitioned index" (car entry)))
            (when (cdr entry)
              (check-no-dependent-view (cdr entry) (database-tables database)))))
        ;; Preflight every dependency before changing any part of a multi-index drop.
        (loop for (name . index) in entries
              when (and index (pg-index-constraint-p index))
                do (let ((table (find-table-by-oid (pg-index-table-oid index))))
                     (ereport "2BP01"
                              "cannot drop index \"~a\" because constraint \"~a\" on table \"~a\" requires it"
                              name name (if table (pg-class-name table) "?"))))
        (check-stored-regclass-drop-dependencies database (remove nil (mapcar #'cdr entries)))
        (let ((logical-ast (logical-index-drop-ast database ast entries)))
          (with-catalog-mutation-rollback (database)
            (loop for (name . index) in entries
                  do (if (and index (eq index (gethash name (database-indexes database))))
                         (drop-index* database name)
                         (send-notice stream (format nil "index \"~a\" does not exist, skipping" name))))
            (save-catalog :final-ddl-p t :logical-event (logical-index-ddl-event logical-ast))))))
    (send-command-complete stream "DROP INDEX")))
