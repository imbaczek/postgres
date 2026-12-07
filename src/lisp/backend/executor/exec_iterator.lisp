;;;; exec_iterator.lisp -- same-thread resumable rows and appendable replay storage.
(in-package #:pg)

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
  next-function close-function release-function closed-p)

(defun make-sql-iterator (next &optional close release)
  ;; RELEASE is for short ownership cleanup that must survive an interrupted
  ;; CLOSE.  It runs in the protected cleanup even if CLOSE signals an error;
  ;; page-handle release therefore belongs here rather than in CLOSE alone.
  (let ((iterator (%make-sql-iterator :next-function next :close-function close
                                      :release-function release)))
    (when *sql-open-iterators* (setf (gethash iterator *sql-open-iterators*) t))
    iterator))

(declaim (inline sql-iterator-next-after-poll))

(defun sql-iterator-next-after-poll (iterator)
  "Forward a pull from a wrapper that already checked for interrupts."
  (unless (sql-iterator-closed-p iterator)
    (funcall (sql-iterator-next-function iterator))))

(defun sql-iterator-next (iterator)
  (check-for-interrupts)
  (sql-iterator-next-after-poll iterator))

(defun close-sql-iterator (iterator)
  (sb-sys:without-interrupts
    (when (and iterator (not (sql-iterator-closed-p iterator)))
      (setf (sql-iterator-closed-p iterator) t)
      (unwind-protect
           (sb-sys:with-local-interrupts
             (when (sql-iterator-close-function iterator)
               (funcall (sql-iterator-close-function iterator))))
        (unwind-protect
             (when (sql-iterator-release-function iterator)
               (funcall (sql-iterator-release-function iterator)))
          (when *sql-open-iterators* (remhash iterator *sql-open-iterators*))
          (setf (sql-iterator-next-function iterator) nil
                (sql-iterator-close-function iterator) nil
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
  (capture-origins-p nil :read-only t)
  (capture-presence-p nil :read-only t)
  (memory-rows (make-array 0 :adjustable t :fill-pointer 0)))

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

(defun close-query-replay-store (store)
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

(defun append-query-replay-row (store row &optional (origins *query-row-origins*)
                                            (presence *query-row-presence*))
  "Copy borrowed values only when the replay spool can retain them in memory."
  (let* ((spool (query-replay-store-spool store))
         (capture-origins-p (query-replay-store-capture-origins-p store))
         (capture-presence-p (query-replay-store-capture-presence-p store))
         ;; Both spill encoders finish reading the supplied values before returning.
         (copy-p (not (or (query-row-spool-output-stream spool)
                          (query-row-spool-hash-spill-p spool)))))
    (flet ((retained (value)
             (if copy-p (copy-query-sort-value value) value)))
      (declare (inline retained))
      (let* ((payload (retained row))
             (item (if (or capture-origins-p capture-presence-p)
                       (list payload
                             (when capture-origins-p (retained (datum-origins-for-spill origins)))
                             (when capture-presence-p (retained presence)))
                       payload)))
        (unless (query-row-spool-pathname spool)
          (incf (query-row-spool-memory-bytes spool) 16))
        (query-row-spool-append spool item)
        (if (query-row-spool-pathname spool)
            (setf (query-replay-store-memory-rows store) nil)
            (vector-push-extend item (query-replay-store-memory-rows store)))))))

(defun ensure-query-replay-row (store index)
  "Pull through INDEX, or drain this partition when INDEX is NIL."
  (let ((spool (query-replay-store-spool store)))
    (loop while (and (or (null index) (>= index (query-row-spool-count spool)))
                     (not (query-replay-store-eof-p store)))
          do (multiple-value-bind (row present origins toast-context presence)
                 (sql-iterator-next (query-replay-store-producer store))
               (declare (ignore toast-context))
               (if present
                   (append-query-replay-row store row origins presence)
                   (progn
                     (setf (query-replay-store-eof-p store) t)
                     (close-sql-iterator (query-replay-store-producer store))
                     (query-row-spool-seal spool)))))))

(defun make-query-replay-reader (store &key candidate-p rewind-memory-p borrow-memory-p bookmark-p values-only-p
                                         wire-text-slots)
  "Read owned rows unless BORROW-MEMORY-P is set for a sealed spool.
VALUES-ONLY-P omits origin and presence output and permits borrowing the row payload of a metadata spool.
WIRE-TEXT-SLOTS is for synchronous terminal wire output. Marked fields read from
compact records can borrow octets until the next pull from this reader.
Borrowed rows are read-only and valid while the store is open. CANDIDATE-P may inspect, but must not retain or modify,
the borrowed row before copying it. A rejected row advances the position and
returns NIL with PRESENT-P true, preserving its ordinal for callers tracking
matches across replays. :COUNT-MATCH returns an empty vector without copying the row.
With REWIND-MEMORY-P, also return a function that
rewinds a fully cached reader and reports whether reuse was possible.
With BOOKMARK-P, the second value captures or restores positions shared by its readers.
Unsealed stores require an index so bookmarks remain valid after spill."
  ;; Each reader keeps its own position and input stream. Closing a reader
  ;; releases that stream; closing the store also closes every live reader.
  (let* ((indexed-p (query-row-spool-indexed-p (query-replay-store-spool store)))
         (index 0) (input nil) (offset nil) (first-offset nil) (reader nil) (compact-buffer nil)
         (block-reader nil)
         (capture-origins-p (query-replay-store-capture-origins-p store))
         (capture-presence-p (query-replay-store-capture-presence-p store))
         (metadata-p (or capture-origins-p capture-presence-p)))
    (when (and bookmark-p (not indexed-p)
               (not (query-row-spool-sealed-p (query-replay-store-spool store))))
      (error "Replay bookmarks require a sealed or indexed spool"))
    (when (and borrow-memory-p
               (or (and metadata-p (not values-only-p))
                   (not (query-row-spool-sealed-p (query-replay-store-spool store)))))
      (error "Borrowing replay rows requires a sealed spool without metadata"))
    (setf reader
          (make-sql-iterator
           (lambda ()
             (when (query-replay-store-closed-p store)
               (error "Cannot read a closed query replay store"))
             (let ((spool (query-replay-store-spool store)))
               (when (and (>= index (query-row-spool-count spool))
                          (not (query-replay-store-eof-p store)))
                 (ensure-query-replay-row store index))
               (when (< index (query-row-spool-count spool))
                 (let ((value
                         (if (query-row-spool-pathname spool)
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
                                   (when compact-p (setf compact-buffer (make-query-sort-spill-buffer)))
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
                                       (dotimes (skip index) (read-row)))
                                   (setf offset (file-position input))))
                               (when (and indexed-p (null offset))
                                 (setf offset (query-row-spool-offset spool index))
                                 (when (query-row-spool-sealed-p spool)
                                   (file-position input offset)))
                               (if (query-row-spool-sealed-p spool)
                                   (prog1 (read-row)
                                     (when (and bookmark-p (not indexed-p))
                                       (setf offset (file-position input))))
                                   (progn
                                     (file-position input offset)
                                     (prog1 (read-row)
                                       (setf offset (file-position input))))))
                             (aref (query-replay-store-memory-rows store) index))))
                   (when (eq value +query-spill-eof+)
                     (ereport "XX001" "unexpected end of spilled query rows"))
                   (incf index)
                   (let ((row (if metadata-p (first value) value))
                         (disk-p (query-row-spool-pathname spool)))
                     (case (if candidate-p (funcall candidate-p row) t)
                       ((nil) (values nil t))
                       (:count-match (values #() t))
                       (otherwise
                        (values (if (or disk-p borrow-memory-p) row (copy-query-sort-value row)) t
                                (when (and capture-origins-p (not values-only-p))
                                  (datum-origins-from-spill (second value)))
                                nil
                                (when (and capture-presence-p (not values-only-p))
                                  (if disk-p (third value) (copy-query-sort-value (third value))))))))))))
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
                         (cons index (unless indexed-p offset))))))
          (rewind-memory-p
           (values reader
                   (lambda ()
                     (when (and (query-replay-store-eof-p store)
                                (not (query-row-spool-pathname (query-replay-store-spool store))))
                       (setf index 0)
                       t))))
          (t reader))))
