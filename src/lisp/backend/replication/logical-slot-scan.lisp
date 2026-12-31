;;;; Standard feedback, verified resume positions and retained WAL access.

(in-package #:pg)

(declaim (ftype function call-with-logical-replication-slot))

;; Imported reads do not grant ACK publication.  Check that fence before
;; persisting standard feedback, even if the reader has returned progress.

(defun wal-acknowledge-standard-replication-slot
    (name acknowledged-lsn restart-floor sent-lsn &optional catalog-evidence)
  "Persist exact standard feedback while retaining an aligned decoding cursor.
RESTART-FLOOR is a complete batch boundary at or below the reported flush,
tracked by the bounded sender. SENT-LSN never includes an unfinished frame."
  (sb-thread:with-mutex (*wal-lock*)
    (wal-check-healthy)
    (let ((slot (wal-find-usable-replication-slot-under-lock name)))
      (unless slot
        (ereport "42704" "replication slot ~s does not exist" name))
      (wal-check-slot-ack-publication-under-lock slot)
      (unless (and *wal-logical-slot-owner*
                   (eq *wal-logical-slot-owner*
                       (wal-replication-slot-active-owner slot)))
        (ereport "55006" "replication slot is not owned by this reader"))
      (when (eq (wal-replication-slot-wal-status slot) :lost)
        (ereport "55000" "replication slot has lost its WAL"))
      (unless (equal (wal-replication-slot-plugin slot) "pgoutput")
        (ereport "55000" "standard feedback requires a pgoutput slot"))
      (unless (and (integerp acknowledged-lsn)
                   (<= 0 acknowledged-lsn #xFFFFFFFFFFFFFFFF))
        (ereport "22023" "invalid standard feedback position"))
      (when (<= acknowledged-lsn (wal-replication-slot-confirmed-flush-lsn slot))
        (return-from wal-acknowledge-standard-replication-slot slot))
      (unless (and (integerp acknowledged-lsn) (integerp restart-floor)
                   (integerp sent-lsn) (integerp *wal-logical-slot-read-progress*)
                   (<= 0 acknowledged-lsn sent-lsn
                       *wal-logical-slot-read-progress* *wal-durable-lsn*)
                   (<= (wal-replication-slot-restart-lsn slot)
                       restart-floor acknowledged-lsn))
        (ereport "22023" "standard feedback is outside safe replication progress"))
      (wal-persist-replication-slot-ack-under-lock
       slot acknowledged-lsn restart-floor catalog-evidence))))

(defun wal-check-logical-start-under-lock (slot name requested-lsn)
  "Check start bounds and return confirmed LSN, or NIL for initial copy."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-check-healthy)
  (unless slot (ereport "42704" "replication slot \"~a\" does not exist" name))
  (when (eq (wal-replication-slot-wal-status slot) :lost)
    (ereport "55000" "replication slot \"~a\" has lost its WAL" name))
  (unless (wal-replication-slot-database-oid slot)
    (ereport "55000" "logical replication slot has no database binding"))
  (let ((confirmed (wal-replication-slot-confirmed-flush-lsn slot)))
    (if (null confirmed)
        (unless (= requested-lsn (wal-replication-slot-consistent-lsn slot))
          (ereport "22023" "initial logical replication must start at the consistent LSN"))
        (unless (<= confirmed requested-lsn *wal-durable-lsn*)
          (ereport "22023" "logical replication start LSN is outside retained durable WAL")))
    confirmed))

(defun wal-logical-slot-validate-start-position (name requested-lsn &key (validate-wal t))
  "Validate the requested initial or resumed stream boundary for NAME.
With VALIDATE-WAL false, check only current slot state before acquiring the
reader owner; the owned caller must repeat the full check."
  (unless (and (integerp requested-lsn) (<= 0 requested-lsn #xFFFFFFFFFFFFFFFF))
    (ereport "22023" "invalid logical replication start LSN"))
  (if validate-wal
      (call-with-logical-slot-terminal-check
       name requested-lsn
       (lambda (slot)
         (let ((confirmed (wal-check-logical-start-under-lock slot name requested-lsn)))
           (values (or (null confirmed) (= confirmed requested-lsn)) nil)))
       (lambda (slot found)
         (let ((confirmed (wal-check-logical-start-under-lock slot name requested-lsn)))
           (when (and confirmed (> requested-lsn confirmed) (not found))
             (ereport "22023" "logical replication start LSN must be a terminal WAL batch")))))
      (sb-thread:with-mutex (*wal-lock*)
        (wal-check-logical-start-under-lock
         (wal-find-usable-replication-slot-under-lock name) name requested-lsn)))
  (values))

(defun wal-check-logical-resume-under-lock (slot name requested-lsn)
  "Check resume bounds and reader ownership; return the confirmed LSN.
The caller must bind the actual reader owner."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-check-healthy)
  (unless slot (ereport "42704" "replication slot \"~a\" does not exist" name))
  (unless (eq (wal-replication-slot-active-owner slot) *wal-logical-slot-owner*)
    (ereport "55006" "logical replication slot is not owned by this reader"))
  (let ((confirmed (wal-replication-slot-confirmed-flush-lsn slot)))
    (unless confirmed (ereport "55000" "initial copy requires its consistent-point handshake"))
    (unless (and (integerp requested-lsn) (<= confirmed requested-lsn *wal-durable-lsn*))
      (ereport "22023" "resume status is outside confirmed durable WAL"))
    confirmed))

(defun wal-logical-slot-accept-resume-position (name requested-lsn)
  "Confirm a target's durable marker as the first status on a resumed stream.
Recheck current slot permission after proving the boundary before saving it."
  (unless *wal-logical-slot-owner*
    (ereport "55000" "logical replication slot is not owned by this reader"))
  (call-with-logical-slot-terminal-check
   name requested-lsn
   (lambda (slot)
     (let ((confirmed (wal-check-logical-resume-under-lock slot name requested-lsn)))
       (if (= confirmed requested-lsn)
           (progn (setf *wal-logical-slot-read-progress* requested-lsn)
                  (values t requested-lsn))
           (values nil nil))))
   (lambda (slot found)
     (let ((confirmed (wal-check-logical-resume-under-lock slot name requested-lsn)))
       (when (> requested-lsn confirmed)
         (unless found (ereport "22023" "resume status must name a terminal WAL batch"))
         (wal-persist-replication-slot-ack-under-lock slot requested-lsn))
       (setf *wal-logical-slot-read-progress* requested-lsn)
       requested-lsn))))

(defstruct wal-retained-slot-scan
  name slot owner database plugin timeline namespace start end cursor pin continuation)

(defun wal-retained-slot-scan-validate-under-lock (scan)
  "Recheck the slot, owner, pin, timeline and namespace before reading.
These checks fence supported source switches while the scan is active. CLOG
reset can change the internal writer incarnation without replacing the selected
WAL source or invalidating the retention pin, so it is not compared here."
  (wal-check-healthy)
  (let ((slot (wal-find-usable-replication-slot-under-lock (wal-retained-slot-scan-name scan))))
    (unless (and (eq slot (wal-retained-slot-scan-slot scan))
                 (eq (wal-replication-slot-active-owner slot) (wal-retained-slot-scan-owner scan))
                 (eq (wal-replication-slot-wal-status slot) :reserved)
                 (eql (wal-replication-slot-database-oid slot) (wal-retained-slot-scan-database scan))
                 (equal (wal-replication-slot-plugin slot) (wal-retained-slot-scan-plugin scan))
                 (eql *wal-insert-timeline* (wal-retained-slot-scan-timeline scan))
                 (eq *wal-segment-namespace* (wal-retained-slot-scan-namespace scan))
                 (eql (gethash (wal-retained-slot-scan-pin scan) *wal-snapshot-retention-pins*)
                      (wal-retained-slot-scan-start scan)))
      (error "logical replication slot changed or lost retained WAL during scan"))))

(defstruct (wal-retained-slot-scan-scope (:constructor %make-wal-retained-slot-scan-scope))
  ;; The dispatch closes over the frozen principal and its revocation state.
  (scan nil :read-only t) (purpose nil :read-only t)
  (thread nil :read-only t) (mutex nil :read-only t)
  (dispatch nil :read-only t))

(defvar *wal-retained-slot-scan-scopes* nil)

(defun wal-retained-slot-scan-check-frozen-under-lock (scan snapshot)
  "Check the frozen principal; only the scan cursor may change."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless (and
           (equal (wal-retained-slot-scan-name scan) (wal-retained-slot-scan-name snapshot))
           (eq (wal-retained-slot-scan-slot scan) (wal-retained-slot-scan-slot snapshot))
           (eq (wal-retained-slot-scan-owner scan) (wal-retained-slot-scan-owner snapshot))
           (eql (wal-retained-slot-scan-database scan) (wal-retained-slot-scan-database snapshot))
           (equal (wal-retained-slot-scan-plugin scan) (wal-retained-slot-scan-plugin snapshot))
           (eql (wal-retained-slot-scan-timeline scan) (wal-retained-slot-scan-timeline snapshot))
           (eq (wal-retained-slot-scan-namespace scan) (wal-retained-slot-scan-namespace snapshot))
           (eql (wal-retained-slot-scan-start scan) (wal-retained-slot-scan-start snapshot))
           (eql (wal-retained-slot-scan-end scan) (wal-retained-slot-scan-end snapshot))
           (eq (wal-retained-slot-scan-pin scan) (wal-retained-slot-scan-pin snapshot))
           (eq (wal-retained-slot-scan-continuation scan)
               (wal-retained-slot-scan-continuation snapshot)))
    (error "logical retained scan changed its frozen principal"))
  (wal-retained-slot-scan-validate-under-lock scan)
  t)

(defun wal-retained-slot-scan-capture-scope-under-lock (scan purpose)
  "Capture a private snapshot and revocable, purpose-bound scan scope.
Release removes the original pin even if the scan was changed."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((snapshot (copy-wal-retained-slot-scan scan))
        (thread sb-thread:*current-thread*) (mutex *wal-lock*) (active t) (failed nil))
    (setf (wal-retained-slot-scan-name snapshot) (copy-seq (wal-retained-slot-scan-name scan))
          (wal-retained-slot-scan-plugin snapshot) (copy-seq (wal-retained-slot-scan-plugin scan)))
    (%make-wal-retained-slot-scan-scope
     :scan scan :purpose (ecase purpose (:stream :stream) (:terminal-check :terminal-check))
     :thread thread :mutex mutex
     :dispatch
     (lambda (operation)
       (unless (and (eq thread sb-thread:*current-thread*) (eq mutex *wal-lock*)
                    (sb-thread:holding-mutex-p mutex))
         (error "logical retained scan principal changed thread or WAL mutex"))
       (ecase operation
         (:check
          (unless (and active (not failed))
            (error "logical retained scan principal ended or failed"))
          (sb-sys:without-interrupts
            (let ((complete nil))
              (unwind-protect
                   (multiple-value-prog1
                       (sb-sys:with-local-interrupts
                         (wal-retained-slot-scan-check-frozen-under-lock scan snapshot))
                     (setf complete t))
                (unless complete (setf failed t))))))
         (:release
          (sb-sys:without-interrupts
            (setf active nil)
            (remhash (wal-retained-slot-scan-pin snapshot) *wal-snapshot-retention-pins*))))))))

(defun wal-retained-slot-scan-check-scope-under-lock (scan)
  "Check the registered scan on its owning thread and WAL mutex.
A foreign or copied scan is rejected before checking the live scope."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((scope (find scan *wal-retained-slot-scan-scopes*
                     :key #'wal-retained-slot-scan-scope-scan :test #'eq)))
    (unless (and scope
                 (eq sb-thread:*current-thread* (wal-retained-slot-scan-scope-thread scope))
                 (eq *wal-lock* (wal-retained-slot-scan-scope-mutex scope)))
      (error "logical retained scan has no live principal on this thread and WAL mutex"))
    (funcall (wal-retained-slot-scan-scope-dispatch scope) :check)
    scan))

(defun wal-retained-slot-scan-release-scope-under-lock (scope)
  "Revoke SCOPE and remove its captured retention pin."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (funcall (wal-retained-slot-scan-scope-dispatch scope) :release))

(declaim (ftype function logical-slot-check-primary-history logical-slot-primary-history-under-lock))

(declaim (ftype function logical-wal-reusable-continuation logical-slot-wal-scan-start-position
                logical-wal-certify-boundary))

(defun call-with-wal-retained-slot-scan (name from-lsn upto-lsn function &key replay-from-restart)
  "Capture a durable slot horizon and pin its retained start for FUNCTION.
Check known provenance against primary history before installing the pin.
This checks lineage geometry, not exact WAL bytes, slot lifetime or import
authority. With REPLAY-FROM-RESTART, capture and pin the restart anchor under
that same lock and pass the requested output position as FUNCTION's second
argument. The value :KNOWN enables replay only for slots with provenance;
other slots retain the one-argument callback. A matching, rechecked continuation
may start at the requested position. Stale evidence at admission falls back to
restart replay; a source change after pinning aborts the scan. The reader must
independently prove the anchor's position role."
  (let ((scan nil) (requested nil) (replay nil) (continuation nil)
                   (scope nil) (owned-pin nil)
                   (*wal-retained-slot-scan-scopes* *wal-retained-slot-scan-scopes*))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (sb-thread:with-mutex (*wal-lock*)
               (wal-check-healthy)
               (let* ((slot (wal-find-usable-replication-slot-under-lock name))
                      (owner (and slot (wal-replication-slot-active-owner slot)))
                      (start (and slot (or from-lsn (wal-replication-slot-confirmed-flush-lsn slot)
                                           (wal-replication-slot-consistent-lsn slot))))
                      (end (or upto-lsn *wal-durable-lsn*)))
                 (unless slot (ereport "42704" "replication slot does not exist"))
                 (unless (and *wal-logical-slot-owner* (eq owner *wal-logical-slot-owner*))
                   (ereport "55000" "logical replication slot is not owned by this reader"))
                 (unless (eq (wal-replication-slot-wal-status slot) :reserved)
                   (ereport "55000" "logical replication slot has lost its WAL"))
                 (unless (wal-replication-slot-confirmed-flush-lsn slot)
                   (ereport "55000" "logical replication slot initial copy is not acknowledged"))
                 (unless (and (integerp (wal-replication-slot-database-oid slot)) start)
                   (ereport "55000" "logical replication slot is not initialized"))
                 (unless (and (integerp start) (>= start (wal-replication-slot-restart-lsn slot)))
                   (ereport "22023" "logical replication cursor is outside retained WAL"))
                 (unless (and (integerp end) (<= start end *wal-durable-lsn*))
                   (ereport "22023" "logical replication read end is outside durable WAL"))
                 (when (wal-replication-slot-logical-provenance slot)
                   (logical-slot-check-primary-history
                    slot (logical-slot-primary-history-under-lock)))
                 (setf requested start
                       replay (and replay-from-restart
                                   (or (not (eq replay-from-restart :known))
                                       (wal-replication-slot-logical-provenance slot))))
                 (when replay
                   (setf continuation (logical-wal-reusable-continuation slot requested end)
                         start (if continuation requested (wal-replication-slot-restart-lsn slot))))
                 (let ((pin (gensym "LOGICAL-SCAN-PIN-")))
                   (setf scan (make-wal-retained-slot-scan
                               :name name :slot slot :owner owner
                               :database (wal-replication-slot-database-oid slot)
                               :plugin (copy-seq (wal-replication-slot-plugin slot))
                               :timeline *wal-insert-timeline* :namespace *wal-segment-namespace*
                               :start start :end end :cursor start :pin pin :continuation continuation))
                   (setf owned-pin pin
                         (gethash pin *wal-snapshot-retention-pins*) start
                         scope (wal-retained-slot-scan-capture-scope-under-lock scan :stream))
                   (push scope *wal-retained-slot-scan-scopes*)))))
           (if replay
               (funcall function scan requested)
               (funcall function scan)))
      (when owned-pin
        (sb-sys:without-interrupts
          (sb-thread:with-mutex (*wal-lock*)
            (if scope
                (wal-retained-slot-scan-release-scope-under-lock scope)
                (remhash owned-pin *wal-snapshot-retention-pins*))))))))

(defun wal-retained-slot-scan-next (scan)
  "Copy one retained durable record under the lock, then validate it outside."
  (let ((bytes nil) (record-lsn nil))
    (sb-thread:with-mutex (*wal-lock*)
      (wal-retained-slot-scan-validate-under-lock scan)
      (let ((cursor (wal-retained-slot-scan-cursor scan))
            (end (wal-retained-slot-scan-end scan))
            (gap-remaining nil))
        (when (= cursor end) (return-from wal-retained-slot-scan-next nil))
        (when (> cursor end) (error "retained WAL scan passed its durable horizon"))
        (loop
          for segment = (floor cursor +wal-segment-size+)
          for offset = (mod cursor +wal-segment-size+)
          for path = (wal-segment-path segment (wal-retained-slot-scan-timeline scan)
                                       (wal-retained-slot-scan-namespace scan))
          do (let ((stream nil) (size nil))
               (unwind-protect
                    (progn
                      (sb-sys:without-interrupts
                        (multiple-value-setq (stream size)
                          (open-bounded-regular-file path +wal-segment-size+)))
                      (cond
                        ((> offset size) (error "retained WAL scan offset exceeds segment"))
                        ((= offset size)
                         (let ((next (* (1+ segment) +wal-segment-size+)))
                           (when (or gap-remaining (zerop offset))
                             (error "empty retained WAL segment"))
                           (unless (<= next end) (error "retained WAL scan stops before its horizon"))
                           (setf gap-remaining (- +wal-segment-size+ offset)
                                 cursor next)))
                        (t
                         (when (< (- size offset) +wal-header-size+)
                           (error "incomplete retained WAL header"))
                         (unless (file-position stream offset) (error "cannot seek retained WAL"))
                         (let ((header (make-array +wal-header-size+ :element-type '(unsigned-byte 8))))
                           (unless (= (read-sequence header stream) +wal-header-size+)
                             (error "cannot read retained WAL header"))
                           (let ((length (wal-u32 header 8)))
                             (when (and gap-remaining (<= length gap-remaining))
                               (error "invalid retained WAL segment rotation gap"))
                             (unless (and (<= +wal-header-size+ length +wal-segment-size+)
                                          (<= (+ offset length) size +wal-segment-size+)
                                          (<= (+ cursor length) end))
                               (error "invalid or incomplete retained WAL record"))
                             (setf bytes (make-array length :element-type '(unsigned-byte 8))
                                   record-lsn cursor)
                             (unless (file-position stream offset) (error "cannot seek retained WAL"))
                             (unless (= (read-sequence bytes stream) length)
                               (error "cannot read retained WAL record")))))))
                 (when stream (close stream))))
          when bytes do (return))))
    (let ((record (wal-decode-record bytes record-lsn)))
      (wal-require-ordinary-record-type (wal-record-type record))
      (setf (wal-retained-slot-scan-cursor scan) (wal-record-end record))
      record)))

(defun wal-logical-slot-acknowledge (name acknowledged-lsn)
  "Acknowledge scanned WAL after all preceding row changes are durable."
  (unless *wal-logical-slot-owner*
    (ereport "55000" "logical replication slot is not owned by this reader"))
  (unless (and (integerp acknowledged-lsn)
               (integerp *wal-logical-slot-read-progress*)
               (<= acknowledged-lsn *wal-logical-slot-read-progress*))
    (ereport "22023" "logical acknowledgment is past the reader's progress LSN"))
  (wal-acknowledge-replication-slot
   name acknowledged-lsn *wal-logical-slot-owner*))
