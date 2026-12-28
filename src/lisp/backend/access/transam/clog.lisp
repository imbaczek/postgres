;;;; clog.lisp -- commit log (2 status bits per XID, 4 XIDs per byte).

(in-package #:pg)

(defconstant +clog-in-progress+ 0)
(defconstant +clog-committed+ 1)
(defconstant +clog-aborted+ 2)

(defvar *clog-lock* (sb-thread:make-mutex :name "pg clog lock"))
(defvar *clog-stream* nil)
(defvar *clog-stream-extents* (make-hash-table :test #'eq :weakness :key)
  "Known byte extent of each opened status stream, owned by the CLOG lock.")

(defun clog-path ()
  (merge-pathnames "pg_xact" *pgdata*))

(defun clog-init (&key initialize)
  "Open transaction status storage. INITIALIZE permits creation for bootstrap."
  (sb-thread:with-mutex (*clog-lock*) (clog-init-under-lock initialize))
  (values))

(defun xid32-of (xid)
  "Return the TransactionId stored in a tuple or pg_xact entry."
  (logand xid +xid-mask+))

(defun clog-byte-index (xid) (floor (xid32-of xid) 4))
(declaim (inline clog-bit-shift))
(defun clog-bit-shift (xid) (* 2 (logand xid 3)))

(defvar *clog-pending-commits* (make-hash-table :test #'eql)
  "Process-local map from 32-bit XID to completion, protected by CLOG lock.
Reserved, inserting and published entries read as IN_PROGRESS. Accepted entries
provide a committed overlay while raw bits remain IN_PROGRESS. Committed entries
remain logically committed during materialization. Readers take CLOG alone;
writers take WAL then CLOG. Production transaction owners hold their completions;
the FIFO retains queued owners. This map provides status lookup and retains debt
across reload.")

(defstruct (clog-commit-tag
            (:constructor %make-clog-commit-tag (xid incarnation timeline terminal-end)))
  ;; Full XID, local WAL store incarnation, timeline and exact terminal end
  ;; identify the owner of a pending commit; none may change after staging.
  (xid 0 :read-only t)
  (incarnation nil :read-only t)
  (timeline 0 :read-only t)
  (terminal-end 0 :read-only t))

(defstruct (clog-commit-completion
            (:constructor %make-clog-commit-completion (tag owner state)))
  ;; TAG fixes the WAL identity and planned terminal end. OWNER links back to
  ;; the publication holding this completion. The map retains both through an
  ;; ambiguous terminal attempt. STATE is protected by CLOG lock. Only an
  ;; unattempted reservation can be cancelled. Published is still invisible;
  ;; accepted is logically committed while raw CLOG remains IN_PROGRESS.
  ;; Committed enters durable materialization; materialized has left the map.
  (tag nil :read-only t)
  (owner nil :read-only t)
  (state :reserved))

(defun clog-check-planned-commit-under-wal-lock (xid end)
  "Validate a future terminal boundary while the caller holds WAL lock."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-check-healthy)
  (unless (and *wal-ready* *wal-storage-incarnation*
               (typep xid '(integer 3 18446744073709551615))
               (>= (xid32-of xid) +first-normal-xid+)
               (typep end '(integer 1 18446744073709551615))
               (> end *wal-end-lsn*))
    (wal-invalid-input "invalid planned CLOG commit boundary"))
  (values))

(defun clog-check-completion-under-lock (completion owner &key materialized-p uninstalled-reservation-p)
  "Check owner, WAL identity and map membership with WAL and CLOG locks held.
MATERIALIZED-P also permits an already retired completion.
UNINSTALLED-RESERVATION-P permits a reserved completion absent from the map
when installation failed."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (assert (sb-thread:holding-mutex-p *clog-lock*))
  (wal-check-healthy)
  (unless (and (clog-commit-completion-p completion)
               (eq owner (clog-commit-completion-owner completion)))
    (wal-invalid-input "foreign CLOG completion owner"))
  (let ((tag (clog-commit-completion-tag completion)))
    (unless (and (clog-commit-tag-p tag)
                 (eq *wal-storage-incarnation* (clog-commit-tag-incarnation tag))
                 (eql *wal-insert-timeline* (clog-commit-tag-timeline tag))
                 (or (and uninstalled-reservation-p
                          (eq :reserved (clog-commit-completion-state completion))
                          (not (nth-value 1
                                          (gethash (xid32-of (clog-commit-tag-xid tag))
                                                   *clog-pending-commits*))))
                     (and materialized-p
                          (eq :materialized (clog-commit-completion-state completion)))
                     (eq completion
                         (gethash (xid32-of (clog-commit-tag-xid tag))
                                  *clog-pending-commits*))))
      (wal-invalid-input "CLOG completion identity changed")))
  (values))

(defun clog-reserve-commit-under-wal-lock (xid end owner)
  "Reserve an IN_PROGRESS slot for OWNER and a planned terminal end.
Caller holds WAL lock, masks interrupts through ownership handoff, and must
cancel before beginning the insertion attempt or finish under a failure fence.
For a publication, link the completion to OWNER before installing it in the
map, so unwind can find even an uninstalled reservation. The map retains OWNER
if the terminal outcome is ambiguous."
  (clog-check-planned-commit-under-wal-lock xid end)
  (unless owner (wal-invalid-input "CLOG reservation needs an owner"))
  (sb-thread:with-mutex (*clog-lock*)
    (let ((key (xid32-of xid)))
      (when (gethash key *clog-pending-commits*)
        (wal-invalid-input "CLOG slot is already reserved"))
      (unless *clog-stream* (clog-init-under-lock))
      (unless (= +clog-in-progress+ (clog-read-status-under-lock xid))
        (wal-invalid-input "CLOG reservation would replace a terminal status"))
      (let* ((tag (%make-clog-commit-tag xid *wal-storage-incarnation* *wal-insert-timeline* end))
             (completion (%make-clog-commit-completion tag owner :reserved)))
        (when (wal-page-publication-p owner)
          (unless (null (wal-page-publication-completion owner))
            (wal-invalid-input "publication already owns a CLOG reservation"))
          (setf (wal-page-publication-completion owner) completion)
          (wal-test-pause :before-clog-reservation-install))
        (setf (gethash key *clog-pending-commits*) completion)
        completion))))

(defun clog-cancel-reserved-commit-under-wal-lock (completion owner)
  "Release OWNER's reservation before any terminal insertion attempt."
  (sb-thread:with-mutex (*clog-lock*)
    (clog-check-completion-under-lock completion owner)
    (unless (eq :reserved (clog-commit-completion-state completion))
      (wal-invalid-input "attempted terminal CLOG reservation cannot be cancelled"))
    (remhash (xid32-of (clog-commit-tag-xid (clog-commit-completion-tag completion)))
             *clog-pending-commits*)
    (setf (clog-commit-completion-state completion) :cancelled))
  (values))

(defun clog-begin-reserved-commit-under-wal-lock (completion owner)
  "Mark the terminal insertion attempt before append; cancellation is now unsafe.
The caller must retain the completion and fence an incomplete attempt."
  (sb-thread:with-mutex (*clog-lock*)
    (clog-check-completion-under-lock completion owner)
    (unless (eq :reserved (clog-commit-completion-state completion))
      (wal-invalid-input "CLOG terminal attempt has already begun"))
    (setf (clog-commit-completion-state completion) :inserting))
  (values))

(defun clog-publish-reserved-commit-under-wal-lock (completion owner end)
  "Publish after append using its actual END, which must match the reservation.
The status remains IN_PROGRESS until acceptance or durable completion."
  (sb-thread:with-mutex (*clog-lock*)
    (clog-check-completion-under-lock completion owner)
    (let ((tag (clog-commit-completion-tag completion)))
      (clog-check-commit-tag-under-wal-lock tag)
      (unless (and (eq :inserting (clog-commit-completion-state completion))
                   (eql end (clog-commit-tag-terminal-end tag))
                   (eql end *wal-end-lsn*))
        (wal-invalid-input "CLOG terminal differs from its reservation"))
      (setf (clog-commit-completion-state completion) :published)))
  (values))

(defun clog-materialize-completion-under-lock (completion &key fsync)
  "Write and retire a committed completion with CLOG lock held.
Caller must first verify its WAL boundary is durable and fence write failure."
  (assert (sb-thread:holding-mutex-p *clog-lock*))
  (let ((tag (clog-commit-completion-tag completion)))
    (clog-write-status-under-lock (clog-commit-tag-xid tag) +clog-committed+ :fsync fsync)
    (remhash (xid32-of (clog-commit-tag-xid tag)) *clog-pending-commits*)
    (setf (clog-commit-completion-state completion) :materialized))
  (values))

(defun clog-complete-reserved-commit-under-wal-lock (completion owner &key fsync)
  "Materialize OWNER's published completion only after its terminal WAL is durable.
Caller holds WAL lock and must fail-stop on an incomplete or ambiguous write.
An already materialized completion may be checked again."
  (sb-thread:with-mutex (*clog-lock*)
    (clog-check-completion-under-lock completion owner :materialized-p t)
    (let ((tag (clog-commit-completion-tag completion)))
      (clog-check-commit-tag-under-wal-lock tag)
      (unless (and (member (clog-commit-completion-state completion)
                           '(:published :accepted :committed :materialized))
                   (<= (clog-commit-tag-terminal-end tag) *wal-durable-lsn*))
        (wal-invalid-input "reserved CLOG commit is not durably published"))
      (unless (eq :materialized (clog-commit-completion-state completion))
        (setf (clog-commit-completion-state completion) :committed)
        (clog-materialize-completion-under-lock completion :fsync fsync))))
  (values))

(defun clog-check-publication-under-lock
    (owner &key (terminal-end (wal-page-publication-terminal-end owner)) publishing-p)
  "Check the publication's CLOG obligation under WAL and CLOG locks.
Transactions need a matching completion; maintenance has XID zero and none.
Return true for an installed map entry. Maintenance and already materialized
completions have no entry."
  (assert (sb-thread:holding-mutex-p *clog-lock*))
  (let ((completion (wal-page-publication-completion owner)))
    (unless (case (wal-page-publication-kind owner)
              (:transaction (clog-commit-completion-p completion))
              (:maintenance (and (null completion)
                                 (eql 0 (wal-page-publication-xid owner))
                                 (null (wal-page-publication-resets owner)))))
      (wal-invalid-input "publication has an invalid CLOG obligation"))
    (when completion
      (clog-check-completion-under-lock completion owner :materialized-p (not publishing-p))
      (let ((tag (clog-commit-completion-tag completion)))
        (clog-check-commit-tag-under-wal-lock tag)
        (multiple-value-bind (installed present-p)
            (gethash (xid32-of (clog-commit-tag-xid tag)) *clog-pending-commits*)
          (unless (and (eql (clog-commit-tag-xid tag) (wal-page-publication-xid owner))
                       (eql (clog-commit-tag-terminal-end tag) terminal-end)
                       (if publishing-p
                           (and (eq :published (clog-commit-completion-state completion))
                                (eq installed completion))
                           (case (clog-commit-completion-state completion)
                             ((:published :accepted :committed) (eq installed completion))
                             (:materialized (not present-p)))))
            (wal-invalid-input "queued CLOG completion differs from its publication"))
          present-p)))))

(defun clog-check-publication-handoff-under-wal-lock (owner end)
  "Check a published completion against the actual end before queue handoff."
  (sb-thread:with-mutex (*clog-lock*)
    (clog-check-publication-under-lock owner :terminal-end end :publishing-p t))
  (values))

(defun clog-check-queued-commits-under-wal-lock ()
  "Check both the FIFO's obligations and the pending map under WAL then CLOG.
Caller has already validated the FIFO links. Each installed completion matches
its XID slot and points back to its unique owner, so equal counts rule out
orphan entries without searching the FIFO again for each map entry."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (sb-thread:with-mutex (*clog-lock*)
    (let ((installed (loop for owner = *wal-pending-page-publication* then (wal-page-publication-next owner)
                           while owner count (clog-check-publication-under-lock owner))))
      (unless (= installed (hash-table-count *clog-pending-commits*))
        (wal-invalid-input "pending CLOG completion has no queued owner"))))
  (values))

(defun clog-accept-publication-under-wal-lock (owner)
  "Make a linked pending transaction logically committed without writing CLOG.
Validate the exact FIFO owner and completion before changing its state under WAL
then CLOG lock. The transition performs no I/O or callbacks."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-check-page-publication-queue-under-lock)
  (clog-check-queued-commits-under-wal-lock)
  (unless (and (wal-page-publication-p owner)
               (eq :pending (wal-page-publication-state owner))
               (loop for queued = *wal-pending-page-publication*
                       then (wal-page-publication-next queued)
                     while queued thereis (eq owner queued)))
    (wal-invalid-input "CLOG acceptance requires a linked pending publication"))
  (sb-thread:with-mutex (*clog-lock*)
    (clog-check-publication-under-lock owner)
    (let ((completion (wal-page-publication-completion owner)))
      (unless (and completion
                   (eq :published (clog-commit-completion-state completion)))
        (wal-invalid-input "CLOG acceptance requires an unaccepted transaction"))
      (setf (clog-commit-completion-state completion) :accepted)))
  (values))

(defun clog-release-unattempted-publication-under-wal-lock (completion owner)
  "Cancel an unattempted reservation, including one not yet installed.
Return NIL after an insertion attempt, leaving its owner for failure handling."
  (unless (and (wal-page-publication-p owner)
               (eq completion (wal-page-publication-completion owner)))
    (wal-invalid-input "publication lost its CLOG reservation"))
  (sb-thread:with-mutex (*clog-lock*)
    (clog-check-completion-under-lock completion owner :uninstalled-reservation-p t)
    (when (eq :reserved (clog-commit-completion-state completion))
      (remhash (xid32-of (clog-commit-tag-xid (clog-commit-completion-tag completion)))
               *clog-pending-commits*)
      (setf (clog-commit-completion-state completion) :cancelled)
      (return-from clog-release-unattempted-publication-under-wal-lock t)))
  nil)

(defun clog-require-no-pending-under-lock ()
  (assert (sb-thread:holding-mutex-p *clog-lock*))
  (unless (zerop (hash-table-count *clog-pending-commits*))
    (wal-invalid-input "pending CLOG commits prevent storage replacement"))
  (values))

(defun clog-require-no-pending-commits ()
  "Check pending debt under CLOG lock.
Callers must also provide their existing quiescence or WAL exclusion: this
snapshot alone cannot prevent a new stage."
  (sb-thread:with-mutex (*clog-lock*)
    (clog-require-no-pending-under-lock)))

(defun clog-install-stream-under-lock (stream)
  "Publish STREAM and its initial extent together under the CLOG lock."
  (assert (sb-thread:holding-mutex-p *clog-lock*))
  (setf (gethash stream *clog-stream-extents*) (file-length stream)
        *clog-stream* stream))

(defun clog-open-read-only ()
  "Open existing CLOG for a static recovery reader."
  (sb-thread:with-mutex (*clog-lock*)
    (sb-sys:without-interrupts
      (let ((stream (open (clog-path) :direction :input
                                      :element-type '(unsigned-byte 8) :if-does-not-exist :error))
            (installed nil))
        (unwind-protect
             (progn
               (clog-install-stream-under-lock stream)
               (setf installed t))
          (unless installed (close stream))))))
  (values))

(defun clog-init-under-lock (&optional initialize)
  ;; Reopening storage cannot discard pending commits.
  (assert (sb-thread:holding-mutex-p *clog-lock*))
  (clog-require-no-pending-under-lock)
  (let* ((path (clog-path))
         (existed (probe-file path)))
    (sb-sys:without-interrupts
      (let ((stream (open path :direction :io :element-type '(unsigned-byte 8)
                               :if-exists :overwrite :if-does-not-exist (if initialize :create :error)))
            (installed nil))
        (unwind-protect
             (progn
               (clog-install-stream-under-lock stream)
               (setf installed t))
          (unless installed (close stream)))))
    (unless existed
      (fsync-stream *clog-stream*)
      (fsync-directory *pgdata*)))
  (values))

(defun clog-transfer-byte-under-lock (position &optional value)
  "Read one raw status byte or write VALUE, including zero, without moving
the stream position. The CLOG lock serializes access to the open file.
A missing byte beyond the known extent reads as zero. A shorter file signals
truncation."
  (let ((buffer (make-array 1 :element-type '(unsigned-byte 8))))
    (declare (dynamic-extent buffer))
    (unless (open-stream-p *clog-stream*)
      (error "transaction status stream is closed"))
    (when value
      (unless (output-stream-p *clog-stream*)
        (error "transaction status stream is read-only"))
      (setf (aref buffer 0) value))
    (let ((count (port-transfer-file-bytes
                  (sb-sys:fd-stream-fd *clog-stream*) buffer 1 position value)))
      (cond ((plusp count) (aref buffer 0))
            ((< (min position (file-length *clog-stream*))
                (gethash *clog-stream* *clog-stream-extents* 0))
             (ereport "XX001" "transaction status file ~a is truncated at byte ~d"
                      (clog-path) position))
            (t 0)))))

(defun clog-read-status-under-lock (xid)
  (assert (sb-thread:holding-mutex-p *clog-lock*))
  (if *clog-stream*
      (ldb (byte 2 (clog-bit-shift xid))
           (clog-transfer-byte-under-lock (clog-byte-index xid)))
      +clog-in-progress+))

(defun clog-file-extent ()
  "Return the current byte extent, checking that known bytes are still present."
  (sb-thread:with-mutex (*clog-lock*)
    (when *clog-stream*
      (let ((extent (file-length *clog-stream*)))
        (when (< extent (gethash *clog-stream* *clog-stream-extents* 0))
          (ereport "XX001" "transaction status file ~a is truncated" (clog-path)))
        extent))))

(defun clog-write-status-under-lock (xid status &key fsync)
  ;; Preserve neighboring packed statuses using the raw byte. The logical
  ;; pending overlay remains separate from this read-modify-write.
  ;; The positional write reaches the file directly. FSYNC requests durability.
  (assert (sb-thread:holding-mutex-p *clog-lock*))
  (unless *clog-stream* (clog-init-under-lock))
  (let ((pos (clog-byte-index xid)) (shift (clog-bit-shift xid)))
    (let ((old (clog-transfer-byte-under-lock pos)))
      (clog-transfer-byte-under-lock pos (dpb status (byte 2 shift) old))
      (let ((extent (gethash *clog-stream* *clog-stream-extents* 0)))
        (when (>= pos extent)
          (setf (gethash *clog-stream* *clog-stream-extents*) (1+ pos))))
      (when fsync (fsync-stream *clog-stream*))))
  (values))

(defun clog-check-commit-boundary-under-wal-lock (xid end)
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-check-healthy)
  (unless (and *wal-ready* *wal-storage-incarnation*
               (typep xid '(integer 3 18446744073709551615))
               (>= (xid32-of xid) +first-normal-xid+)
               (typep end '(integer 1 18446744073709551615))
               (<= end *wal-end-lsn*))
    (wal-invalid-input "invalid pending CLOG commit boundary"))
  (values))

(defun clog-check-commit-tag-under-wal-lock (tag)
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless (clog-commit-tag-p tag) (wal-invalid-input "invalid pending CLOG tag"))
  (clog-check-commit-boundary-under-wal-lock
   (clog-commit-tag-xid tag) (clog-commit-tag-terminal-end tag))
  (unless (and (eq *wal-storage-incarnation* (clog-commit-tag-incarnation tag))
               (eql *wal-insert-timeline* (clog-commit-tag-timeline tag)))
    (wal-invalid-input "pending CLOG tag belongs to another WAL store"))
  (values))

(defvar *clog-terminal-status-cache* nil
  "Bounded visibility cache for terminal statuses keyed by full XID.")

(defconstant +clog-terminal-cache-buckets+ 128)

(defconstant +clog-terminal-cache-bucket-offset+ 4)

(defconstant +clog-terminal-window-slot+
  (+ +clog-terminal-cache-bucket-offset+ (* 2 +clog-terminal-cache-buckets+)))
(defconstant +clog-visibility-window-bytes+ 512)
(defconstant +clog-visibility-window-xids+ (* 4 +clog-visibility-window-bytes+))

(declaim (inline make-clog-terminal-status-cache))

(defun make-clog-terminal-status-cache ()
  "Allocate two hot pairs, direct-mapped buckets and a lazy read-ahead slot."
  (make-array (1+ +clog-terminal-window-slot+) :initial-element nil))

(defstruct clog-visibility-window
  "One aligned range of packed CLOG bytes in a scan's terminal cache.
BASE is a full XID, so a repeated low word in a later epoch cannot hit."
  stream base end
  (bytes (make-array +clog-visibility-window-bytes+ :element-type '(unsigned-byte 8))))

(declaim (sb-ext:maybe-inline clog-window-status))

(defun clog-window-status (window xid)
  "Return only immutable statuses. A zero slot might already have a
pending commit or a new on-disk status and must use the live lookup."
  (declare (optimize (speed 3)))
  (when (and window *clog-stream* (eq *clog-stream* (clog-visibility-window-stream window))
             (<= (clog-visibility-window-base window) xid)
             (< xid (clog-visibility-window-end window)))
    (let ((status (ldb (byte 2 (clog-bit-shift xid))
                       (aref (the (simple-array (unsigned-byte 8) (*)) (clog-visibility-window-bytes window))
                             (ash (- xid (clog-visibility-window-base window)) -2)))))
      (when (or (= status +clog-committed+) (= status +clog-aborted+)) status))))

(defun clog-prefetch-terminal-status (cache xid)
  "Fetch a packed range on nearby misses. Like the individual cache entries,
terminal bits are immutable for this scan. A reservation requires a raw zero,
so only the live lookup needs to consult pending completions."
  (let* ((last (svref cache 0))
         (window (svref cache +clog-terminal-window-slot+))
         (base (logandc2 xid (1- +clog-visibility-window-xids+))))
    (when (and last (<= (abs (- last xid)) +clog-visibility-window-xids+)
               *clog-stream*
               (not (and window (eql base (clog-visibility-window-base window))
                         (eq *clog-stream* (clog-visibility-window-stream window)))))
      (sb-thread:with-mutex (*clog-lock*)
        (when (and *clog-stream* (open-stream-p *clog-stream*))
          (unless window
            (setf window (make-clog-visibility-window)
                  (svref cache +clog-terminal-window-slot+) window))
          ;; Invalidate before overwriting bytes in case a refill fails.
          (setf (clog-visibility-window-stream window) nil)
          (let* ((bytes (clog-visibility-window-bytes window))
                 (start (clog-byte-index base))
                 (count (port-transfer-file-bytes (sb-sys:fd-stream-fd *clog-stream*)
                                                  bytes (length bytes) start nil)))
            (when (and (< count (length bytes))
                       (< (+ start count) (gethash *clog-stream* *clog-stream-extents* 0)))
              (ereport "XX001" "transaction status file ~a is truncated" (clog-path)))
            (setf (clog-visibility-window-base window) base
                  (clog-visibility-window-end window) (+ base (* 4 count))
                  (clog-visibility-window-stream window) *clog-stream*)
            (clog-window-status window xid)))))))

(defun clog-get (xid)
  "Return logical status from the pending completion or raw CLOG bits.
An accepted completion reads committed while its raw status remains IN_PROGRESS."
  (sb-thread:with-mutex ((briefly-wait-for-mutex *clog-lock*))
    (let ((completion (gethash (xid32-of xid) *clog-pending-commits*)))
      (if completion
          (ecase (clog-commit-completion-state completion)
            ((:reserved :inserting :published) +clog-in-progress+)
            ((:accepted :committed) +clog-committed+))
          (clog-read-status-under-lock xid)))))

(defun clog-outcome-pending-p (xid)
  "Distinguish an open transaction from an ordered commit or abort.
A reserved CLOG encoding cannot prove an outcome for WAL publication."
  (let ((status (clog-get xid)))
    (cond ((= status +clog-in-progress+) t)
          ((or (= status +clog-committed+) (= status +clog-aborted+)) nil)
          (t (error "invalid CLOG status ~d for active transaction ~d" status xid)))))

(defun clog-get-for-visibility (xid)
  (declare (optimize (speed 3)) (inline clog-window-status))
  (let ((cache *clog-terminal-status-cache*))
    (cond ((null cache) (clog-get xid))
          ((eql xid (svref cache 0)) (svref cache 1))
          ((eql xid (svref cache 2)) (svref cache 3))
          ;; The packed window already owns immutable statuses. Streaming
          ;; through it need not evict the hot pairs or rewrite a bucket.
          ((clog-window-status (svref cache +clog-terminal-window-slot+) xid))
          (t (let* ((slot (+ +clog-terminal-cache-bucket-offset+
                             (* 2 (logand xid (1- +clog-terminal-cache-buckets+)))))
                    (status (if (eql xid (svref cache slot))
                                (svref cache (1+ slot))
                                (or (clog-prefetch-terminal-status cache xid)
                                    (clog-get xid)))))
               (when (or (eql status +clog-committed+) (eql status +clog-aborted+))
                 ;; Session probes can reuse this vector after cancellation.
                 ;; Publish each key last so unwinding can only lose a hit.
                 (flet ((publish (index key value)
                          (setf (svref cache index) nil
                                (svref cache (1+ index)) value
                                (svref cache index) key)))
                   (publish slot xid status)
                   (publish 2 (svref cache 0) (svref cache 1))
                   (publish 0 xid status)))
               status)))))

(defun clog-set (xid status &key fsync)
  "Write raw status, rejecting a slot owned by a pending commit."
  (sb-thread:with-mutex (*clog-lock*)
    (when (gethash (xid32-of xid) *clog-pending-commits*)
      (wal-invalid-input "direct CLOG write would replace a pending commit"))
    (clog-write-status-under-lock xid status :fsync fsync))
  (values))

(defun clog-fsync ()
  "Sync raw CLOG bytes; this does not materialize pending commits."
  (sb-thread:with-mutex (*clog-lock*)
    (when *clog-stream*
      (fsync-stream *clog-stream*))))

(defun clog-reset-file-under-wal-lock (fsync-function fsync-directory-function &optional epoch-plan)
  "Replace CLOG only after page, CLOG and temporary cleanup debt are absent.
Check under WAL lock before closing the file. After the replacement file and
its directory are durable and the file is reopened, publish the new store
identity and any prepared writer epoch from the validated plan."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-require-no-pending-page-publication)
  (wal-require-no-temp-cleanup-under-lock)
  (unless epoch-plan
    (require-primary-wal-writer-retired-under-lock)
    (setf epoch-plan (prepare-primary-wal-writer-clog-reset-under-lock)))
  (validate-primary-wal-writer-clog-reset-plan-under-lock epoch-plan)
  (sb-thread:with-mutex (*clog-lock*)
    (clog-require-no-pending-under-lock)
    (when *clog-stream*
      (close *clog-stream*)
      (setf *clog-stream* nil))
    (let ((path (clog-path)))
      (with-atomic-output (stream path (make-pathname :type "tmp" :defaults path)
                                  *pgdata* :element-type '(unsigned-byte 8)
                                  :fsync-stream-function fsync-function
                                  :fsync-directory-function fsync-directory-function)
        (declare (ignore stream))))
    (clog-init-under-lock))
  (publish-primary-wal-writer-clog-reset-under-lock epoch-plan)
  (values))

(defun clog-reset-under-wal-lock
    (fsync-function fsync-directory-function wal-reset-p &optional begin-publication)
  "Settle primary page debt, then require no debt through reset and epoch change.
Caller holds WAL lock. Prepare the plan before logging the reset; that log applies
dirty pages and can retire their shared scratch. The file helper then requires
an empty temp domain before closing CLOG. Replay and cold reset require debt to
be absent already."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (when (and wal-reset-p *wal-ready*) (wal-settle-page-publications-under-lock))
  (wal-require-no-pending-storage)
  (unless (and wal-reset-p *wal-ready*)
    (require-primary-wal-writer-retired-under-lock))
  (let ((plan (prepare-primary-wal-writer-clog-reset-under-lock)))
    (when begin-publication (funcall begin-publication))
    (when (and wal-reset-p *wal-ready*) (wal-log-clog-reset-under-lock))
    (clog-reset-file-under-wal-lock fsync-function fsync-directory-function plan)))

(defun clog-reset (&key (fsync-function #'fsync-stream)
                     (fsync-directory-function #'fsync-directory)
                     (wal-reset-p t))
  "Reset CLOG under the WAL publication fence.
On the primary, freeze every heap reference from the old XID cycle before
emptying the file. Replay with WAL-RESET-P NIL applies the already logged
freeze, page and reset transition. A caller already holding WAL must supply
its own critical publication fence."
  (if (sb-thread:holding-mutex-p *wal-lock*)
      (clog-reset-under-wal-lock fsync-function fsync-directory-function wal-reset-p)
      (with-wal-publication-fence (begin-publication)
        (clog-reset-under-wal-lock fsync-function fsync-directory-function
                                   wal-reset-p #'begin-publication)))
  (values))

(defun clog-recover (next-xid)
  "Leave commit replay to startup recovery after the CLOG file is open."
  (declare (ignore next-xid))
  ;; A zero CLOG status is IN_PROGRESS only while its full XID is present in
  ;; *ACTIVE-XIDS*. After restart that set is empty, so the same entry is
  ;; treated as ABORTED without scanning the entire transaction-ID history.
  (values))
