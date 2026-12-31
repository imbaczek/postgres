;;;; exec_iterator.lisp -- same-thread resumable rows and appendable replay storage.
(in-package #:pg)

;; Recursive entry points for node factories. Dispatch lives in exec_cursor.
(declaim (ftype (function (t t &optional t) *) make-physical-plan-iterator)
         (ftype (function (t t) *) make-count-input-iterator))

(defvar *sql-open-iterators* nil)

;; NEXT returns (values row present-p); a false PRESENT-P means exhaustion,
;; including when ROW itself can be NIL.  Exhaustion does not close the iterator:
;; its owner must close it on normal completion, early stop, or error.  CLOSE is
;; idempotent, releases the captured callbacks, and unregisters the iterator.
;; When dynamically bound, *SQL-OPEN-ITERATORS* tracks live iterators for cleanup.
(defstruct (sql-iterator (:constructor %make-sql-iterator))
  ;; Additional values are optional datum origins, TOAST slice context, and
  ;; source presence.  Presence NIL is unknown; #() is known empty.  Borrowed
  ;; carriers are immutable and must be copied when retained.
  ;; NIL NEXT-FUNCTION marks closing or closed. EOF alone leaves it present.
  next-function close-function release-function registry slot)

;; Portal owners retain the same registry across suspension and resume.
;; Like ResourceOwnerRemember, keep small sets in an array. Each iterator
;; knows its slot, so removal stays constant time even for wide plans.
(defstruct (sql-iterator-registry
            (:print-object
             (lambda (registry stream)
               (print-unreadable-object (registry stream :type t :identity t)))))
  (items (make-array 8 :initial-element nil) :type simple-vector)
  (count 0 :type fixnum))

(defun register-sql-iterator (registry iterator)
  "Retain ITERATOR in REGISTRY on its owner's thread until it closes."
  (let ((n (sql-iterator-registry-count registry))
        (items (sql-iterator-registry-items registry)))
    (when (= n (length items))
      (setf items (replace (make-array (* 2 n) :initial-element nil) items)
            (sql-iterator-registry-items registry) items))
    (sb-sys:without-interrupts
      (setf (svref items n) iterator
            (sql-iterator-registry iterator) registry
            (sql-iterator-slot iterator) n
            (sql-iterator-registry-count registry) (1+ n)))))

(defun unregister-sql-iterator (iterator)
  "Remove ITERATOR on its owner's thread under CLOSE-SQL-ITERATOR's interrupt mask.
Use its retained registry even when a nested query is active. Move the last
iterator into the vacated slot and update its slot index."
  (let ((registry (sql-iterator-registry iterator)))
    (when registry
      (let* ((items (sql-iterator-registry-items registry))
             (n (decf (sql-iterator-registry-count registry)))
             (tail (svref items n))
             (slot (sql-iterator-slot iterator)))
        (setf (svref items slot) tail
              (sql-iterator-slot tail) slot
              (svref items n) nil
              (sql-iterator-registry iterator) nil)))))

(defun open-sql-iterators (registry)
  "Snapshot before callbacks close other iterators and rearrange live slots."
  (loop with items = (sql-iterator-registry-items registry)
        for i below (sql-iterator-registry-count registry)
        collect (svref items i)))

(defun make-sql-iterator (next &optional close release)
  ;; RELEASE is for short ownership cleanup that must survive an interrupted
  ;; CLOSE.  It runs in the protected cleanup even if CLOSE signals an error;
  ;; page-handle release therefore belongs here rather than in CLOSE alone.
  (unless next (error "SQL iterator requires a pull function"))
  (let ((iterator (%make-sql-iterator :next-function next :close-function close
                                      :release-function release)))
    (when *sql-open-iterators* (register-sql-iterator *sql-open-iterators* iterator))
    iterator))

(declaim (inline sql-iterator-next-after-poll))

(defun sql-iterator-next-after-poll (iterator)
  "Forward a pull from a wrapper that already checked for interrupts."
  (let ((next (sql-iterator-next-function iterator)))
    (when next (funcall next))))

(defun sql-iterator-next (iterator)
  (check-for-interrupts)
  (sql-iterator-next-after-poll iterator))

(defun close-sql-iterator (iterator)
  (sb-sys:without-interrupts
    (when (and iterator (sql-iterator-next-function iterator))
      ;; Mark closed before a callback can recursively pull or close this iterator.
      (setf (sql-iterator-next-function iterator) nil)
      (unwind-protect
           (sb-sys:with-local-interrupts
             (when (sql-iterator-close-function iterator)
               (funcall (sql-iterator-close-function iterator))))
        (unwind-protect
             (when (sql-iterator-release-function iterator)
               (funcall (sql-iterator-release-function iterator)))
          (unregister-sql-iterator iterator)
          (setf (sql-iterator-close-function iterator) nil
                (sql-iterator-release-function iterator) nil)))))
  (values))

(defun map-sql-iterator (iterator callback)
  (loop
    (multiple-value-bind (row present origins toast-context presence) (sql-iterator-next iterator)
      (declare (ignore toast-context))
      (unless present (return))
      (let ((*query-row-origins* (and *datum-origin-capture* origins))
            (*query-row-presence* presence))
        (when (eq (funcall callback row) :stop) (return :stop))))))

;; A store owns its producer, spool, and all readers.  Each reader has an
;; independent position; only a reader at the shared frontier advances the
;; producer, appending a copied row for the others.  EOF closes the producer
;; and seals the spool.  Rows are copied both into and out of the store.
;; Closing a reader releases only that reader; closing the store closes every
;; reader and the producer, then releases the spool and any temporary file.
;; The spool can spill while readers are active, so readers open and seek their
;; own input streams when disk storage first becomes necessary.
(defstruct (query-replay-store (:constructor %make-query-replay-store))
  ;; Capture flags describe the spool layout.  An adopted RETURNING spool has
  ;; raw rows and must not be decoded as a metadata-bearing spool.
  producer spool eof-p readers closed-p
  ;; A sealed indexed source may decode private entries by ordinal
  ;; instead of materializing a second array of resident rows.
  fetch-entry
  (first-index 0 :type fixnum)
  (capture-origins-p nil :read-only t)
  (capture-presence-p nil :read-only t)
  (memory-rows (make-array 0 :adjustable t :fill-pointer 0)))

(defun table-row-presence (identity table &optional through-parent)
  "Source IDs are positive fixnums. Put a leaf OID in a disjoint range
beside its source so joins, subplans and spill replay retain both."
  (if (and table (or through-parent (pg-class-partition-bound table)))
      (vector identity (- (pg-class-oid table)))
      (vector identity)))

(defun combine-query-row-presence (left right)
  (when (and (simple-vector-p left) (simple-vector-p right))
    (concatenate 'simple-vector left right)))

(defun make-source-presence-iterator (input relation)
  ;; A CTE, derived table, or worktable is a new source: discard inner source
  ;; identities and report the identity of this scan for every produced row.
  (let ((presence (vector (ensure-select-source-identity relation))))
    (make-sql-iterator
     (lambda ()
       (multiple-value-bind (row present origins) (sql-iterator-next input)
         (values row present origins nil (and present presence))))
     (lambda () (close-sql-iterator input)))))

(defun cached-query-row-presence (left right cache)
  "Reuse the last immutable source identity vector, including across spill replay."
  (when (and (simple-vector-p left) (simple-vector-p right))
    (let ((previous (car cache))
          (split (length left)))
      (if (and previous
               (= (length previous) (+ split (length right)))
               (loop for i below split always (eql (svref left i) (svref previous i)))
               (loop for i below (length right)
                     always (eql (svref right i) (svref previous (+ split i)))))
          previous
          (setf (car cache) (combine-query-row-presence left right))))))

(defun make-query-replay-store (producer &optional (memory-limit (effective-query-work-memory-bytes)) hash-spill-p compact-p indexed-p)
  "Own a replay spool and retain row origins and source presence when needed."
  (%make-query-replay-store :producer producer
                            :spool (if (or compact-p indexed-p)
                                       (make-compact-query-row-spool memory-limit indexed-p)
                                       (make-query-row-spool memory-limit hash-spill-p))
                            :capture-origins-p *datum-origin-capture*
                            :capture-presence-p t))

(defun make-indexed-replay-view (count source)
  "Expose an already materialized sequence to replay readers.
A vector supplies immutable (row . presence) entries. A function decodes
private entries by ordinal. Its second argument is NIL for owned results
or a reader-local scratch cell for read-only access until the next pull."
  (let ((spool (make-compact-query-row-spool (effective-query-work-memory-bytes) t)))
    (query-row-spool-seal spool)
    (setf (query-row-spool-count spool) count)
    (etypecase source
      (simple-vector (assert (= count (length source))))
      (function))
    (%make-query-replay-store :spool spool :eof-p t :capture-presence-p t
                              :memory-rows (when (simple-vector-p source) source)
                              :fetch-entry (when (functionp source) source))))

(defun close-query-replay-store (store)
  "Close STORE's readers and producer, then release its spool and temporary file.
If reader cleanup is interrupted, the remaining cleanup still runs.
Repeated calls have no effect."
  (sb-sys:without-interrupts
    (unless (query-replay-store-closed-p store)
      (setf (query-replay-store-closed-p store) t)
      (let ((spool (query-replay-store-spool store)))
        (unwind-protect
             (sb-sys:with-local-interrupts
               (dolist (reader (copy-list (query-replay-store-readers store)))
                 (close-sql-iterator reader)))
          (unwind-protect
               (close-sql-iterator (query-replay-store-producer store))
            (unwind-protect
                 (progn
                   (close-query-row-spool spool)
                   (when (query-row-spool-pathname spool)
                     (delete-query-temp-file (query-row-spool-pathname spool))))
              (setf (query-row-spool-rows spool) nil
                    (query-replay-store-memory-rows store) nil
                    (query-replay-store-fetch-entry store) nil
                    (query-replay-store-readers store) nil
                    (query-replay-store-producer store) nil)))))))
  (values))

(defvar *adopted-query-row-spools* (make-hash-table :test #'eq :weakness :key)
  "Spools whose ownership has been transferred to a replay store.")

(defvar *adopted-query-row-spools-lock*
  (sb-thread:make-mutex :name "adopted query row spools"))

(defun adopt-sealed-query-row-spool (spool)
  "Transfer a sealed SPOOL once to a replay store with independent readers.

The caller must retain the spool's temporary-file scope until the store closes
and publish the returned store within its own protected cleanup scope.  The
store owns the spool after adoption; readers do not own it.  The store has no
producer, and the spool cannot be adopted again.  If indexing in-memory rows fails after
ownership is claimed, close the newly created store."
  (unless (query-row-spool-sealed-p spool)
    (error "Cannot adopt an unsealed query row spool"))
  (let ((store (%make-query-replay-store :spool spool :eof-p t
                                         :capture-origins-p nil))
        (claimed nil)
        (complete nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (progn
             (sb-thread:with-mutex (*adopted-query-row-spools-lock*)
               (when (gethash spool *adopted-query-row-spools*)
                 (error "Query row spool was already adopted"))
               (setf (gethash spool *adopted-query-row-spools*) t
                     claimed t))
             (prog1
                 (sb-sys:with-local-interrupts
                   (unless (query-row-spool-pathname spool)
                     (let* ((count (query-row-spool-count spool))
                            (rows (make-array count)))
                       (loop for row in (query-row-spool-rows spool)
                             for index downfrom (1- count)
                             do (setf (svref rows index) row))
                       (sb-sys:without-interrupts
                         (setf (query-replay-store-memory-rows store) rows
                               (query-row-spool-rows spool) nil))))
                   store)
               (setf complete t)))
        (when (and claimed (not complete))
          (close-query-replay-store store))))))

(defun sequential-compact-replay-p (spool)
  (and (query-row-spool-compact-p spool)
       (not (query-row-spool-indexed-p spool))
       (not (query-row-spool-wire-text-slots spool))))

(defun replay-buffer-limit (spool)
  "Keep the default frame size for small budgets and cap growth at one quarter."
  (max +query-sort-spill-buffer-size+
       (min +query-compact-spill-max-frame-size+
            (floor (query-row-spool-memory-limit spool) 4))))

(defun datum-origins-for-spill (origins)
  "Represent detached origins with ordinary vectors and lists for sort/spill."
  (when origins
    (map 'vector
         (lambda (origin)
           (when origin
             (list (datum-origin-external-p origin)
                   (and (datum-origin-compressed origin)
                        (heap-compressed-varlena-payload (datum-origin-compressed origin)))
                   (datum-origin-descriptor origin))))
         origins)))

(defun datum-origins-from-spill (origins)
  "Restore owned detached origins after a row has been copied or spilled."
  (when origins
    (map 'vector
         (lambda (origin)
           (when origin
             (make-datum-origin :external-p (first origin)
                                :compressed (and (second origin)
                                                 (make-heap-compressed-varlena :payload (copy-seq (second origin))))
                                :descriptor (and (third origin) (copy-seq (third origin))))))
         origins)))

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

(defun replay-presence-pair-p (store)
  "Use (row . presence) when a replay item needs no origin slot.
Hash spill has its own scalar codec for triples. Adopted raw rows carry no metadata."
  (and (query-replay-store-capture-presence-p store)
       (not (query-replay-store-capture-origins-p store))
       (not (query-row-spool-hash-spill-p (query-replay-store-spool store)))))

(defconstant +replay-index-entry-bytes+ 16
  "Allowance per row for the growable in-memory replay index.")

(defun append-query-replay-row (store row &optional (origins *query-row-origins*)
                                            (presence *query-row-presence*) owned-row-p)
  "Copy borrowed values only when the replay spool can retain them in memory.
OWNED-ROW-P transfers ROW and its contents to the store. Origins and
presence remain borrowed and follow the ordinary copying rules."
  (let* ((spool (query-replay-store-spool store))
         (capture-origins-p (query-replay-store-capture-origins-p store))
         (capture-presence-p (query-replay-store-capture-presence-p store))
         ;; Both spill encoders finish reading the supplied values before returning.
         (copy-p (not (or (query-row-spool-output-stream spool)
                          (query-row-spool-hash-spill-p spool)))))
    (flet ((retained (value)
             (if copy-p (copy-query-sort-value value) value)))
      (declare (inline retained))
      (let* ((payload (if owned-row-p row (retained row)))
             (item (cond ((replay-presence-pair-p store) (cons payload (retained presence)))
                         ((or capture-origins-p capture-presence-p)
                          (list payload
                                (when capture-origins-p (retained (datum-origins-for-spill origins)))
                                (when capture-presence-p (retained presence))))
                         (t payload))))
        (unless (query-row-spool-pathname spool)
          (incf (query-row-spool-memory-bytes spool) +replay-index-entry-bytes+))
        (flet ((spill (target) (spill-query-replay-rows target item)))
          (declare (dynamic-extent #'spill))
          (let ((charge (nth-value 1 (query-row-spool-append spool item #'spill))))
            ;; A later narrow row may trigger spill. Use the memory estimate
            ;; now to avoid sizing retained arrays again when the file opens.
            (when (and charge (> charge +query-sort-spill-buffer-size+)
                       (sequential-compact-replay-p spool))
              (setf (query-row-spool-compact-buffer-size spool) (replay-buffer-limit spool)))))
        (if (query-row-spool-pathname spool)
            (setf (query-replay-store-memory-rows store) nil)
            (vector-push-extend item (query-replay-store-memory-rows store)))))))

(defun trim-indexed-replay-prefix (store before)
  "Discard resident rows below the absolute ordinal BEFORE.
The caller guarantees no reader can revisit them. Compact in batches so
the retained suffix costs at most one rescan per discarded row. Once a
file opens its offsets stay fixed for the rest of the partition."
  (let* ((spool (query-replay-store-spool store))
         (count (query-row-spool-count spool))
         (drop (- before (query-replay-store-first-index store)))
         (keep (- count drop)))
    (when (and (>= drop keep)
               (not (query-row-spool-pathname spool))
               (not (query-row-spool-sealed-p spool))
               (>= (* 2 (query-row-spool-memory-bytes spool)) (query-row-spool-memory-limit spool)))
      (assert (and (query-row-spool-indexed-p spool) (query-row-spool-compact-p spool)
                   (not (query-row-spool-wire-text-slots spool)) (<= 0 keep)))
      (let ((rows (query-row-spool-rows spool))
            (index (make-array keep :adjustable t :fill-pointer keep))
            (bytes 0))
        ;; The spool list is newest first. Rebuild the forward index and
        ;; include the same index allowance as append.
        (loop for cell on rows
              for slot downfrom (1- keep) to 0
              do (setf (aref index slot) (car cell))
                 (incf bytes (+ +replay-index-entry-bytes+ (compact-query-row-charge (car cell) nil)))
                 (when (zerop slot) (setf (cdr cell) nil)))
        (when (zerop keep) (setf rows nil))
        (setf (query-row-spool-rows spool) rows
              (query-row-spool-memory-bytes spool) bytes
              (query-row-spool-count spool) keep
              (query-replay-store-memory-rows store) index
              (query-replay-store-first-index store) before)))))

(defun seal-query-replay-store (store)
  (setf (query-replay-store-eof-p store) t)
  (close-sql-iterator (query-replay-store-producer store))
  (query-row-spool-seal (query-replay-store-spool store)))

(defun ensure-query-replay-row (store index)
  "Pull through spool-local INDEX, or drain this partition when INDEX is NIL.
A private replay producer may return :OWNED-REPLAY-ROW as a sixth
value to transfer the complete payload. Metadata remains borrowed."
  (let ((spool (query-replay-store-spool store)))
    (loop while (and (or (null index) (>= index (query-row-spool-count spool)))
                     (not (query-replay-store-eof-p store)))
          do (multiple-value-bind (row present origins toast-context presence ownership)
                 (sql-iterator-next (query-replay-store-producer store))
               (declare (ignore toast-context))
               (if present
                   (append-query-replay-row store row origins presence (eq ownership :owned-replay-row))
                   (seal-query-replay-store store))))))

(defun scalar-replay-row-p (row)
  "Can the slot values be shared without exposing mutable spool data?"
  (and (simple-vector-p row)
       (loop for value across row
             always (or (numberp value) (symbolp value)))))

(defun restore-query-replay-row (store value candidate-p borrow-memory-p values-only-p row-mode copy-resident-row)
  "Apply candidate selection before copying a replay item into its consumer's row."
  (let* ((origins-p (query-replay-store-capture-origins-p store))
         (presence-p (query-replay-store-capture-presence-p store))
         (row (if (or origins-p presence-p) (first value) value))
         (owned-p (or (query-row-spool-pathname (query-replay-store-spool store))
                      (query-replay-store-fetch-entry store))))
    (case (if candidate-p (funcall candidate-p row) t)
      ((nil) (values nil t))
      (:count-match (values #() t))
      (otherwise
       (values (cond ((or owned-p borrow-memory-p (eq row-mode :read-only)
                          (and row-mode (scalar-replay-row-p row))) row)
                     (copy-resident-row (funcall copy-resident-row row))
                     (t (copy-query-sort-value row)))
               t
               (when (and origins-p (not values-only-p))
                 (datum-origins-from-spill (second value)))
               nil
               (when (and presence-p (not values-only-p))
                 (let ((presence (if (replay-presence-pair-p store) (cdr value) (third value))))
                   (if (or owned-p row-mode) presence (copy-query-sort-value presence)))))))))

(defun check-query-replay-reader-options (store bookmark-p borrow-memory-p values-only-p)
  (let* ((spool (query-replay-store-spool store))
         (sealed-p (query-row-spool-sealed-p spool)))
    (when (and bookmark-p (not (query-row-spool-indexed-p spool)) (not sealed-p))
      (error "Replay bookmarks require a sealed or indexed spool"))
    (when (and borrow-memory-p
               (or (not sealed-p)
                   (and (not values-only-p)
                        (or (query-replay-store-capture-origins-p store)
                            (query-replay-store-capture-presence-p store)))))
      (error "Borrowing replay rows requires a sealed spool without metadata"))))

(defun capture-replay-bookmark (index offset scratch)
  "Use reader-local storage only when the caller consumes each position before the next capture."
  (if scratch
      (progn (setf (car scratch) index (cdr scratch) offset) scratch)
      (cons index offset)))

(defun make-query-replay-reader (store &key candidate-p rewind-p borrow-memory-p bookmark-p values-only-p
                                         wire-text-slots row-mode copy-resident-row)
  "By default return owned rows. BORROW-MEMORY-P requires a sealed spool.
COPY-RESIDENT-ROW replaces the default deep copy for resident rows only.
Spilled and borrowed rows bypass it. Shared parts must be read-only and
remain valid after another reader causes the spool to spill.
ROW-MODE :COPY-SLOTS permits borrowing immutable scalars and presence vectors.
:READ-ONLY also borrows mutable values for a synchronous scalar consumer.
In both modes presence is immutable. No caller may mutate a borrowed value.
VALUES-ONLY-P omits origin and presence output and permits borrowing the row payload of a metadata spool.
WIRE-TEXT-SLOTS is for synchronous terminal wire output. Marked fields read from
compact records can borrow octets until the next pull from this reader.
Indexed :READ-ONLY rows expire on the next pull. CANDIDATE-P may inspect, but must not retain or modify,
the borrowed row before copying it. A rejected row advances the position and
returns NIL with PRESENT-P true, preserving its ordinal for callers tracking
matches across replays. :COUNT-MATCH returns an empty vector without copying the row.
With REWIND-P, return a second function that rewinds a sealed replay.
A spilled reader reuses its stream and buffer but discards buffered offsets.
With BOOKMARK-P, the second value captures or restores positions shared by its readers.
With BOOKMARK-P :BORROW the position is read-only and expires on this reader's next capture.
Unsealed stores require an index so bookmarks remain valid after spill."
  ;; Each reader owns its stream. Closing the store closes every live reader.
  (let* ((indexed-p (query-row-spool-indexed-p (query-replay-store-spool store)))
         (index 0) (input nil) (offset nil) (first-offset nil) (reader nil) (compact-buffer nil)
         (block-reader nil) (stream-index nil)
         (position-cell (when (eq bookmark-p :borrow) (cons nil nil)))
         (scratch (when (and (eq row-mode :read-only) (query-replay-store-fetch-entry store)) (list nil)))
         (direct-p (and (eq row-mode :read-only) (not candidate-p) (not values-only-p)
                        (replay-presence-pair-p store))))
    (check-query-replay-reader-options store bookmark-p borrow-memory-p values-only-p)
    (setf reader
          (make-sql-iterator
           (lambda ()
             (when (query-replay-store-closed-p store)
               (error "Cannot read a closed query replay store"))
             ;; Bookmarks retain absolute partition ordinals across prefix trims.
             (let* ((spool (query-replay-store-spool store))
                    (local-index (- index (query-replay-store-first-index store))))
               (when (and (>= local-index (query-row-spool-count spool))
                          (not (query-replay-store-eof-p store)))
                 (ensure-query-replay-row store local-index))
               (when (< local-index (query-row-spool-count spool))
                 (let* ((recent (and indexed-p (not wire-text-slots)
                                     (recent-spool-frame-start spool local-index)))
                        (value
                          (cond
                            (recent (decode-recent-spool-frame spool recent))
                            ((query-replay-store-fetch-entry store)
                             (funcall (query-replay-store-fetch-entry store) local-index scratch))
                            ((query-row-spool-pathname spool)
                             (flet ((read-row ()
                                      (cond (block-reader (funcall block-reader))
                                            (compact-buffer
                                             (read-query-sort-spill-item input compact-buffer wire-text-slots))
                                            (t (query-spill-read-record input)))))
                               (when (query-row-spool-output-stream spool)
                                 (finish-output (query-row-spool-output-stream spool)))
                               (unless input
                                 (let ((compact-p (query-row-spool-compact-p spool))
                                       (hash-spill-p (query-row-spool-hash-spill-p spool)))
                                   (when compact-p (setf compact-buffer (make-query-row-spill-buffer spool)))
                                   (setf input (open-query-temp-input (query-row-spool-pathname spool)
                                                                      compact-p hash-spill-p))
                                   (when (and compact-p (not hash-spill-p) (not indexed-p)
                                              (not bookmark-p) (query-row-spool-sealed-p spool))
                                     (setf block-reader
                                           (make-compact-spill-block-reader input compact-buffer wire-text-slots))))
                                 (setf first-offset (file-position input))
                                 (unless indexed-p
                                   (if (and bookmark-p offset)
                                       (file-position input offset)
                                       (dotimes (skip local-index) (read-row)))
                                   (setf offset (file-position input))))
                               ;; A private stream stays at the next row across appends.
                               ;; Invalidate before decoding so a failed read must seek again.
                               (when (and indexed-p (not (eql (shiftf stream-index nil) local-index)))
                                 (file-position input (query-row-spool-offset spool local-index)))
                               (if (or indexed-p (query-row-spool-sealed-p spool))
                                   (prog1 (read-row)
                                     (when (and bookmark-p (not indexed-p))
                                       (setf offset (file-position input))))
                                   (progn
                                     (file-position input offset)
                                     (prog1 (read-row)
                                       (setf offset (file-position input)))))))
                            (t (aref (query-replay-store-memory-rows store) local-index)))))
                   (when (eq value +query-spill-eof+)
                     (ereport "XX001" "unexpected end of spilled query rows"))
                   (incf index)
                   (when (and indexed-p input (not recent)) (setf stream-index (1+ local-index)))
                   (if direct-p
                       (values (car value) t nil nil (cdr value))
                       (restore-query-replay-row store value candidate-p borrow-memory-p
                                                 values-only-p row-mode copy-resident-row))))))
           (lambda ()
             (setf compact-buffer nil block-reader nil)
             (when input (finish-query-temp-stream input nil))
             (setf (query-replay-store-readers store)
                   (delete reader (query-replay-store-readers store) :test #'eq)))))
    (push reader (query-replay-store-readers store))
    (cond (bookmark-p
           (values reader
                   (lambda (&optional (bookmark nil restore-p))
                     (if restore-p
                         (progn
                           (setf index (car bookmark)
                                 offset (unless indexed-p (or (cdr bookmark) first-offset)))
                           (when (and input offset) (file-position input offset)))
                         (capture-replay-bookmark index (unless indexed-p offset) position-cell)))))
          (rewind-p
           (values reader
                   (lambda ()
                     (when (query-row-spool-sealed-p (query-replay-store-spool store))
                       (when input
                         (unless (file-position input first-offset)
                           (error "Cannot rewind query replay spill"))
                         (when (and compact-buffer (not indexed-p))
                           (setf block-reader
                                 (make-compact-spill-block-reader input compact-buffer wire-text-slots))))
                       (setf index 0 offset nil stream-index (when input 0))
                       t))))
          (t reader))))

(defun make-buffered-sql-iterator (producer &optional input)
  (let ((store nil) (reader nil) (capture-p *datum-origin-capture*))
    (make-sql-iterator
     (lambda ()
       (let ((*datum-origin-capture* capture-p))
         (unless store
           (setf store (make-query-replay-store nil))
           (funcall producer (lambda (row) (append-query-replay-row store row)))
           (query-row-spool-seal (query-replay-store-spool store))
           (setf (query-replay-store-eof-p store) t
                 reader (make-query-replay-reader store)))
         (sql-iterator-next reader)))
     (lambda ()
       (when reader (close-sql-iterator reader))
       (when store (close-query-replay-store store))
       (when input (close-sql-iterator input))))))
