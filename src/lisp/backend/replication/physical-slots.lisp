(in-package #:pg)

;;; Durable physical slot state and primary startup validation.
;;; Slot ownership is process-local; the image records retention identity and
;;; restart state, not the active owner.

(defun physical-slot-horizons-valid-p (horizons)
  "Check optional normal FullTransactionIds without conflating data and catalog."
  (or (null horizons)
      (and (typep horizons '(cons t (cons t null)))
           (some #'identity horizons)
           (every (lambda (xid)
                    (or (null xid)
                        (and (typep xid '(unsigned-byte 64)) (<= 3 (ldb (byte 32 0) xid)))))
                  horizons))))

(defun physical-slot-state-valid-p (slot)
  "Check physical kind and durable field shape, including the paired nullable
restart LSN and timeline. Logical provenance, child owner, confirmed timeline
and cause must be NIL. A null restart or lost slot does not retain WAL."
  (let ((restart (wal-replication-slot-restart-lsn slot))
        (timeline (wal-replication-slot-restart-timeline slot)))
    (and (eq :physical (wal-replication-slot-kind slot))
         (wal-valid-replication-slot-name-p (wal-replication-slot-name slot))
         (typep (wal-replication-slot-system-id slot) '(unsigned-byte 64))
         (null (wal-replication-slot-database-oid slot))
         (null (wal-replication-slot-plugin slot))
         (null (wal-replication-slot-consistent-lsn slot))
         (null (wal-replication-slot-logical-provenance slot))
         (null (wal-replication-slot-child-owner slot))
         (null (wal-replication-slot-confirmed-timeline slot))
         (null (wal-replication-slot-invalidation-cause slot))
         (null (wal-replication-slot-confirmed-flush-lsn slot))
         (zerop (hash-table-count (wal-replication-slot-pending-xids slot)))
         (or (and (null restart) (null timeline))
             (and (typep restart '(integer 1 18446744073709551615))
                  (typep timeline '(integer 1 4294967295))))
         (member (wal-replication-slot-wal-status slot) '(:reserved :lost))
         (member (wal-replication-slot-temporary-p slot) '(nil t))
         (physical-slot-horizons-valid-p (physical-slot-horizons slot))
         (typep (wal-replication-slot-inactive-since slot) '(signed-byte 64)))))

(defun physical-slot-check-position (slot system-id history frontier)
  "Check slot identity and lineage against FRONTIER; return a reserved restart.
A null or lost restart needs no WAL coverage."
  (unless (and (physical-slot-state-valid-p slot)
               (eql system-id (wal-replication-slot-system-id slot))
               (typep frontier '(unsigned-byte 64)))
    (error "physical slot belongs to another cluster or has invalid durable state"))
  (timeline-check-lineage history)
  (let ((restart (wal-replication-slot-restart-lsn slot)))
    (when (and restart (eq :reserved (wal-replication-slot-wal-status slot)))
      (unless (and (<= restart frontier)
                   (timeline-prefix-boundary-p
                    (wal-replication-slot-restart-timeline slot) restart history))
        (error "physical slot restart is outside durable source history"))
      restart)))

(defun physical-slot-range-checker (slots system-id history frontier)
  "Validate every slot's position and return a checker for the union of ranges.
Each restart covers a suffix of the same history through FRONTIER. Feed the
checker each final segment prefix in ascending order, then call it with NIL
for both arguments to prove completion. It retains at most one segment.
Return NIL if no bytes are required, else also return the earliest restart."
  (let ((restart frontier) (name nil)
                           (previous-end nil) (previous-bytes nil))
    (dolist (slot slots)
      (let ((position (physical-slot-check-position slot system-id history frontier)))
        (when (and position (< position restart))
          (setf restart position name (wal-replication-slot-name slot)))))
    (when name
      (let ((next (floor restart +wal-segment-size+))
            (last (floor (1- frontier) +wal-segment-size+)))
        (values
         (lambda (segment bytes)
           (cond ((null segment)
                  (when (<= next last)
                    (error "physical slot ~a lacks required WAL in segment ~a" name next)))
                 ((<= next segment)
                  (let ((origin (* segment +wal-segment-size+)))
                    (unless (and (= next segment) (<= next last)
                                 (typep bytes '(vector (unsigned-byte 8)))
                                 (<= 1 (length bytes) +wal-segment-size+)
                                 (or (< segment last) (<= (- frontier origin) (length bytes))))
                      (error "physical slot ~a lacks required WAL in segment ~a" name next))
                    (when (and previous-end (< previous-end origin))
                      (wal-lineage-scan-segment
                       (constantly nil) previous-bytes (1- segment)
                       (length previous-bytes) 0 previous-end history
                       (timeline-history-entry-timeline (first history)) nil)
                      (wal-lineage-check-gap
                       previous-end (wal-lineage-read-record bytes segment 0 (length bytes)) history))
                    (incf next)
                    (setf previous-end (+ origin (length bytes))
                          previous-bytes bytes)))))
         restart)))))

(defun physical-slot-check-retained-range (slot system-id history frontier read-segment)
  "Check one slot using the source's random-access segment reader."
  (multiple-value-bind (check restart) (physical-slot-range-checker (list slot) system-id history frontier)
    (when check
      (loop for segment from (floor restart +wal-segment-size+) to (floor (1- frontier) +wal-segment-size+)
            do (funcall check segment (funcall read-segment segment (max restart (* segment +wal-segment-size+)))))
      (funcall check nil nil)))
  slot)

(declaim (ftype function physical-source-lineage-segment))

(defun physical-slot-check-primary-wal (slot system-id)
  "Under WAL exclusion, check retained coverage against durable primary history.
Eligible ancestor segments may satisfy a public physical slot."
  (sb-thread:with-mutex (*wal-lock*)
    (when (recovery-in-progress-p)
      (error "physical slot primary validation cannot run during recovery"))
    (let* ((timeline *wal-insert-timeline*)
           (history (timeline-check-lineage
                     (timeline-parse-history
                      timeline (if (= timeline 1) "" (bytes->string (timeline-history-bytes timeline)))))))
      (physical-slot-check-retained-range
       slot system-id history *wal-durable-lsn*
       (lambda (segment cursor)
         (physical-source-lineage-segment system-id timeline history segment cursor t))))))

;;; Standby startup validates the slot batch against retained and received WAL.
;;; Startup isolation or exclusive quiescence keeps the mutable spool stable.

(defun physical-slot-check-receive-chain (store index replay &key restart-positions prefix-positions on-record)
  "Scan retained extents and spool once from base through floor to durable flush.
Check native gaps, the FNV floor and flush digests, and a replay record boundary.
The caller protects the root and excludes changes to the receive spool."
  (let* ((history (physical-store-retained-history store))
         (cursor (physical-store-base-lsn store))
         (digest #xCBF29CE484222325)
         (floor (physical-store-floor-lsn store))
         (floor-seen (= cursor floor))
         (replay-seen (= cursor replay)))
    (setf restart-positions (remove cursor restart-positions)
          prefix-positions (remove cursor prefix-positions))
    (when (and floor-seen (/= digest (physical-store-floor-digest store)))
      (error "physical slot receive floor has an invalid base digest"))
    (physical-follow-map-active-prefix
     store index
     (lambda (record raw)
       (unless (= cursor (wal-record-start record))
         (wal-lineage-check-gap cursor record history))
       (setf cursor (wal-record-end record)
             digest (physical-store-update-digest digest raw)
             restart-positions (remove cursor
                                       (remove (wal-record-start record) restart-positions))
             prefix-positions (remove cursor prefix-positions))
       (when (= cursor replay) (setf replay-seen t))
       (when (= cursor floor)
         (unless (= digest (physical-store-floor-digest store))
           (error "physical slot archive and receive floor digests differ"))
         (setf floor-seen t))
       (when (and (> cursor floor) (not floor-seen))
         (error "physical slot archive skipped the receive floor"))
       (when on-record (funcall on-record record)))
     (physical-store-base-lsn store))
    (unless (and floor-seen replay-seen
                 (= cursor (physical-store-flushed-lsn store))
                 (= digest (physical-store-flushed-digest store)))
      (error "physical slot WAL does not reach its replay and durable receive boundaries"))
    (when (or restart-positions prefix-positions)
      (error "logical slot positions lack exact boundaries in retained receive WAL"))
    t))

(defun physical-slot-check-standby-control (state system-id replay)
  "Match recovery phase, system identity and base provenance to durable control;
require replay to cover both the base and durable applied position."
  (let ((control (physical-recovery-read-control *pgdata*)))
    (unless (and (member (getf state :phase) '(1 2))
                 (eql (getf state :phase) (getf control :phase))
                 (eql system-id (getf state :system-id))
                 (every (lambda (key) (eql (getf state key) (getf control key)))
                        '(:system-id :timeline :manifest-digest :checkpoint))
                 (typep replay '(unsigned-byte 64))
                 (<= (getf state :end) replay)
                 (<= (getf control :applied) replay))
      (error "physical slot standby identity or replay differs from durable recovery"))
    control))

(defun physical-slot-check-standby-overlap (state restarts)
  "Verify the manifest-bound base overlap and reject restarts before its segment."
  (multiple-value-bind (bytes entry)
      (physical-recovery-read-base-overlap state *pgdata*)
    (declare (ignore entry))
    (let ((origin (- (getf state :end) (length bytes))))
      (unless (every (lambda (restart) (>= restart origin)) restarts)
        (error "physical slot restart precedes the immutable standby overlap")))))

(defun physical-slot-check-standby-receive (store state replay &key restart-positions prefix-positions)
  "Check receive identity and replay against a checked candidate, then recheck
its control tuple. The caller holds a root lease and excludes spool mutation;
the candidate and snapshot recheck alone do not protect the spool."
  (unless (and (eql (physical-store-system-id store) (getf state :system-id))
               (eql (physical-store-timeline store) (getf state :timeline))
               (eql (physical-store-base-lsn store) (getf state :end))
               (equal (physical-store-retained-identity store)
                      (physical-recovery-retained-identity state))
               (<= replay (physical-store-flushed-lsn store)))
    (error "physical slot receive store differs from its immutable recovery base"))
  (let* ((snapshot (physical-store-control-snapshot store))
         (candidate (physical-follow-copy-checked-store store))
         (index (physical-follow-controller-index candidate)))
    (physical-recovery-check-store-point candidate replay (physical-recovery-replay-timeline state))
    (physical-slot-check-receive-chain candidate index replay
                                       :restart-positions restart-positions
                                       :prefix-positions prefix-positions)
    (unless (physical-receive-control-equal-p snapshot (physical-store-control-snapshot store))
      (error "physical slot receive state changed during validation"))
    (physical-store-read-retained-control store snapshot))
  t)

(defun physical-slot-check-standby-slots (slots system-id)
  "Validate a batch against durable recovery identity and applied and replay pairs.
For reserved restarts, check base overlap and scan the protected receive chain
once, regardless of slot count. Null and lost slots require no WAL reads.

Call only during owned startup or equivalent exclusive quiescence: the caller
must exclude receive, replay, compaction and other spool changes for the entire
proof. The root lease protects retained objects, not the mutable spool. There
are only startup calls in production."
  (unless (recovery-in-progress-p)
    (error "physical slot standby validation requires verified recovery"))
  (let* ((state (copy-tree *physical-recovery-state*))
         (replay *last-replay-lsn*)
         (control (physical-slot-check-standby-control state system-id replay))
         (store *physical-receive-store*)
         (history (if store (physical-store-retained-history store)
                      (timeline-check-lineage
                       (timeline-parse-history
                        (getf state :timeline)
                        (if (= 1 (getf state :timeline)) ""
                            (bytes->string (timeline-history-bytes (getf state :timeline))))))))
         (restarts (remove nil (mapcar
                                (lambda (slot)
                                  (physical-slot-check-position slot system-id history replay))
                                slots))))
    (unless (eq (not (null store)) (= 2 (getf state :phase)))
      (error "physical slot recovery phase differs from receive storage"))
    (unless
        (if store
            (and (<= (physical-store-base-lsn store) (getf control :applied)
                     replay (physical-store-flushed-lsn store))
                 (eql (physical-recovery-replay-timeline state)
                      (physical-store-prefix-timeline store replay))
                 (eql (getf control :applied-timeline (getf control :timeline))
                      (physical-store-prefix-timeline store (getf control :applied))))
            (and (= replay (getf state :end))
                 (eql (physical-recovery-replay-timeline state) (getf state :timeline))
                 (eql (getf control :applied-timeline (getf control :timeline))
                      (getf state :timeline))))
      (error "physical slot standby replay pair differs from its durable receive history"))
    (when restarts
      (physical-slot-check-standby-overlap state restarts)
      (if store
          (physical-follow-call-with-receive-root
           store (lambda () (physical-slot-check-standby-receive store state replay)))
          (unless (= replay (getf state :end))
            (error "physical slot recovery beyond base requires a durable receive store"))))
    (unless (and (equalp state *physical-recovery-state*)
                 (= replay *last-replay-lsn*)
                 (equalp control (physical-recovery-read-control *pgdata*)))
      (error "physical slot recovery witnesses changed during validation")))
  t)

(defun physical-slot-startup-system-id ()
  "Read the durable catalog identity for slot restoration. Primary slot loading
precedes catalog initialization, so startup must not invent an identity."
  (unless (probe-file (catalog-path))
    (error "physical slot startup requires the durable cluster catalog"))
  (catalog-system-identifier (load-catalog)))

(defun physical-slot-restore (slot inactive-since)
  "Remove temporary slots at startup and set the persistent inactive timestamp.
Validate primary WAL here; standby slots are checked together after loading."
  (cond
    ;; Never remove a temporary directory belonging to a live generation.
    ((wal-replication-slot-temporary-p slot)
     (let* ((name (wal-replication-slot-name slot))
            (root (wal-replication-slot-directory)))
       (when (gethash name *wal-replication-slots*)
         (error "startup temporary slot removal found a live generation"))
       (slot-state-drop root name (slot-state-claim-drop root name)))
     nil)
    (t
     (unless (recovery-in-progress-p)
       (physical-slot-check-primary-wal slot (physical-slot-startup-system-id)))
     (setf (wal-replication-slot-inactive-since slot) inactive-since)
     slot)))

(defun physical-slot-image-p (bytes)
  (let ((magic (string->bytes "PGPHYSICALSLOT1 ")))
    (and (>= (length bytes) (length magic))
         (loop for index below (length magic) always (= (aref bytes index) (aref magic index))))))

(defun physical-slot-encode (slot)
  "Encode checked durable slot fields with a checksum. Active and temporary
owners and pending process state are not persisted."
  (unless (physical-slot-state-valid-p slot) (error "invalid physical replication slot state"))
  (let* ((base-prefix (format nil "PGPHYSICALSLOT1 ~a ~d ~a ~a ~a ~d ~d"
                              (wal-replication-slot-name slot) (wal-replication-slot-system-id slot)
                              (or (wal-replication-slot-restart-timeline slot) "-")
                              (or (wal-replication-slot-restart-lsn slot) "-")
                              (string-downcase (symbol-name (wal-replication-slot-wal-status slot)))
                              (if (wal-replication-slot-temporary-p slot) 1 0)
                              (wal-replication-slot-inactive-since slot)))
         (horizons (physical-slot-horizons slot))
         (prefix (if horizons
                     (format nil "~a ~:[-~;~:*~d~] ~:[-~;~:*~d~]" base-prefix
                             (first horizons) (second horizons))
                     base-prefix))
         (crc (wal-crc32 (string->bytes prefix))))
    (string->bytes (format nil "~a ~8,'0X~%" prefix crc))))

(defun physical-slot-number (text &key nullable signed)
  (when (and nullable (equal text "-")) (return-from physical-slot-number nil))
  (unless (and (stringp text) (<= 1 (length text) 20)
               (let ((start (if (and signed (char= (char text 0) #\-)) 1 0)))
                 (and (< start (length text))
                      (every (lambda (char) (find char "0123456789")) (subseq text start)))))
    (error "invalid physical replication slot integer"))
  (let ((value (parse-integer text)))
    (unless (typep value (if signed '(signed-byte 64) '(unsigned-byte 64)))
      (error "physical replication slot integer is out of range"))
    value))

(defun physical-slot-decode (bytes name)
  "Decode a bounded, checksummed image and check its name and physical fields.
The returned slot has fresh process-local ownership and transaction state."
  (unless (and (typep bytes '(vector (unsigned-byte 8))) (<= 1 (length bytes) 2048)
               (= 10 (aref bytes (1- (length bytes))))
               (every (lambda (byte) (or (= byte 10) (<= 32 byte 126))) bytes))
    (error "invalid physical replication slot image"))
  (let* ((text (bytes->string (subseq bytes 0 (1- (length bytes)))))
         (fields (wal-split-fields text))
         (prefix-end (position #\Space text :from-end t))
         (crc (car (last fields))))
    (unless (and (member (length fields) '(9 11)) (equal (first fields) "PGPHYSICALSLOT1")
                 (equal name (second fields)) (wal-valid-replication-slot-name-p name)
                 (member (sixth fields) '("reserved" "lost") :test #'equal)
                 (member (seventh fields) '("0" "1") :test #'equal)
                 (= 8 (length crc))
                 (every (lambda (char) (find char "0123456789ABCDEFabcdef")) crc)
                 (= (parse-integer crc :radix 16)
                    (wal-crc32 (string->bytes (subseq text 0 prefix-end)))))
      (error "physical replication slot name, schema or checksum differs"))
    (let ((slot (make-wal-replication-slot
                 :name name :kind :physical :system-id (physical-slot-number (third fields))
                 :restart-timeline (physical-slot-number (fourth fields) :nullable t)
                 :restart-lsn (physical-slot-number (fifth fields) :nullable t)
                 :consistent-lsn nil :confirmed-flush-lsn nil :plugin nil
                 :wal-status (if (equal (sixth fields) "reserved") :reserved :lost)
                 :temporary-p (equal (seventh fields) "1")
                 :inactive-since (physical-slot-number (eighth fields) :signed t))))
      (when (= 11 (length fields))
        (setf (physical-slot-horizons slot)
              (list (physical-slot-number (ninth fields) :nullable t)
                    (physical-slot-number (tenth fields) :nullable t))))
      (unless (physical-slot-state-valid-p slot) (error "invalid decoded physical replication slot state"))
      slot)))

(defun wal-check-physical-slot-create (name)
  "Check the shared slot namespace and capacity while holding the WAL lock."
  (unless (wal-valid-replication-slot-name-p name)
    (ereport "42602" "invalid replication slot name ~s" name))
  (physical-slot-check-name-under-lock name)
  (when (gethash name *wal-replication-slots*)
    (ereport "42710" "replication slot ~s already exists" name))
  (wal-check-replication-slot-capacity))

(defun physical-slot-owned-by-backend-p (slot backend)
  "Test whether BACKEND is the temporary physical slot's creator."
  (when (wal-replication-slot-p slot)
    (physical-slot-check-name-under-lock (wal-replication-slot-name slot)))
  (and backend (wal-physical-slot-p slot)
       (wal-replication-slot-temporary-p slot)
       (eq backend (wal-replication-slot-temporary-owner slot))
       (physical-slot-check-temporary-owner-under-lock slot backend)))

(defun physical-slot-publish-create-under-lock (name restart timeline temporary)
  "Create and publish a slot while holding the WAL lock.
If creation may have published state but fails, retain its name and WAL floor
and reject normal use until startup validates the state."
  (wal-check-healthy)
  (wal-check-physical-slot-create name)
  (let ((publication-receipt (list :unpublished))
        (completed nil)
        (system-id (catalog-system-identifier)))
    (multiple-value-bind (lifetime bind-lifetime finish-lifetime)
        (when temporary (physical-slot-make-lifetime-under-lock name system-id publication-receipt))
      (let ((slot (make-wal-replication-slot
                   :name name :kind :physical :system-id system-id
                   :restart-lsn restart :restart-timeline timeline
                   :consistent-lsn nil :confirmed-flush-lsn nil :plugin nil
                   :temporary-p temporary :temporary-owner (when temporary *backend*)
                   :temporary-lifetime lifetime
                   :active-owner (when temporary *backend*)
                   :active-owner-backend (when temporary *backend*)
                   :inactive-since (postgres-current-timestamp)))
            (*physical-slot-lifetime-create* lifetime))
        (when bind-lifetime (funcall bind-lifetime slot))
        (unwind-protect
             (progn
               (setf (gethash name *wal-replication-slots*) slot)
               (wal-create-replication-slot-file slot publication-receipt)
               (when finish-lifetime (funcall finish-lifetime slot t))
               (setf (wal-replication-slot-inactive-since slot) (postgres-current-timestamp)
                     completed t))
          (wal-finish-replication-slot-creation-under-lock slot publication-receipt completed)
          (when finish-lifetime (funcall finish-lifetime slot completed)))
        slot))))

(defun physical-slot-primary-reserve-under-lock ()
  "Reserve the durable checkpoint redo position while holding the WAL lock."
  (let* ((snapshot *wal-checkpoint-snapshot*)
         (restart (getf snapshot :redo))
         (timeline (getf snapshot :timeline *wal-checkpoint-timeline*)))
    (unless (and (typep restart '(integer 1 18446744073709551615))
                 (<= restart *wal-durable-lsn*))
      (error "physical slot reservation requires a durable checkpoint redo position"))
    (values restart timeline)))

(defun physical-slot-standby-reservation-under-store-lock (store)
  "Prove the standby floor from the base or restartpoint under the store lock."
  (check-physical-recovery-work)
  (physical-store-check-live store)
  (let* ((state *physical-recovery-state*)
         (floor (physical-store-floor-lsn store))
         (base (getf state :end))
         (snapshot (physical-store-control-snapshot store)))
    (unless (and (= (physical-store-system-id store) (getf state :system-id)
                    (catalog-system-identifier))
                 (= (physical-store-base-lsn store) base)
                 (= (physical-store-timeline store) (getf state :timeline))
                 (<= base floor *last-replay-lsn* (physical-store-flushed-lsn store)))
      (error "physical slot reservation differs from verified standby storage"))
    (physical-store-read-retained-control store snapshot)
    (if (= floor base)
        (physical-recovery-read-base-overlap state *pgdata*)
        (let* ((metadata (physical-restartpoint-read state))
               (reference (physical-retained-root-current
                           (physical-store-retained-owner store))))
          (unless (and metadata
                       (= floor (getf metadata :lsn))
                       (= (physical-store-floor-digest store) (getf metadata :prefix-digest))
                       (physical-store-retained-root store)
                       (eql reference (physical-store-retained-root store)))
            (error "physical slot reservation lacks a checked restartpoint and retained root"))))
    (values floor (physical-store-prefix-timeline store floor))))

(defun physical-slot-check-live-admission ()
  "Require admitted work or owned, fully drained quiescence for recovery access."
  (unless (or (plusp *live-operation-depth*)
              (and (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
                   (not *live-operation-drain-open*)))
    (error "physical slot recovery operation requires admission or owned quiescence")))

(defun physical-slot-create-standby (name temporary)
  "Reserve a proven recovery floor under admission or owned quiescence.
When a receive store exists, hold its lock before taking the WAL lock; otherwise
verify the base floor before publishing under WAL."
  (physical-slot-check-live-admission)
  (check-physical-recovery-work)
  (let ((store *physical-receive-store*))
    (labels ((publish (restart timeline)
               (sb-sys:without-interrupts
                 (sb-thread:with-mutex (*wal-lock*)
                   (physical-slot-publish-create-under-lock name restart timeline temporary)))))
      (if store
          (sb-thread:with-mutex ((physical-store-mutex store))
            (multiple-value-bind (restart timeline)
                (physical-slot-standby-reservation-under-store-lock store)
              (publish restart timeline)))
          (let ((state *physical-recovery-state*))
            (unless (and (= 1 (getf state :phase))
                         (= *last-replay-lsn* (getf state :end))
                         (= (catalog-system-identifier) (getf state :system-id)))
              (error "physical slot reservation requires a verified base recovery floor"))
            (physical-recovery-read-base-overlap state *pgdata*)
            (publish (getf state :end) (getf state :timeline)))))))

(defun wal-create-physical-replication-slot (name &key immediately-reserve temporary)
  "Create a durable physical slot, optionally reserving WAL and a session owner."
  (when (and temporary (null *backend*))
    (error "temporary physical slot requires a backend owner"))
  (when temporary (physical-slot-check-temporary-creation-admission))
  (sb-thread:with-mutex (*wal-lock*)
    (wal-check-physical-slot-create name))
  (when (and immediately-reserve (not (recovery-in-progress-p))
             (not (typep (getf *wal-checkpoint-snapshot* :redo)
                         '(integer 1 18446744073709551615))))
    (wal-checkpoint))
  (wal-ensure-directory-durable (wal-replication-slot-directory))
  (if (and immediately-reserve (recovery-in-progress-p))
      (physical-slot-create-standby name temporary)
      (sb-sys:without-interrupts
        (sb-thread:with-mutex (*wal-lock*)
          (multiple-value-bind (restart timeline)
              (when immediately-reserve (physical-slot-primary-reserve-under-lock))
            (physical-slot-publish-create-under-lock name restart timeline temporary))))))

(defun physical-slot-recovery-write-lsn ()
  "Return the standby write endpoint, or the base end before a store exists."
  (if *physical-receive-store*
      (physical-store-written-lsn *physical-receive-store*)
      (getf *physical-recovery-state* :end)))

(defun physical-slot-recovery-durable-lsn ()
  "Return the standby flushed endpoint, or the base end before a store exists."
  (if *physical-receive-store*
      (physical-store-flushed-lsn *physical-receive-store*)
      (getf *physical-recovery-state* :end)))

(defun physical-slot-current-prefix-timeline (lsn)
  "Find the timeline containing the prefix ending at LSN for slot advancement."
  (if (recovery-in-progress-p)
      (if *physical-receive-store*
          (physical-store-prefix-timeline *physical-receive-store* lsn)
          (getf *physical-recovery-state* :timeline))
      (if (= *wal-insert-timeline* 1) 1
          (timeline-at-point
           (1- lsn) (timeline-check-lineage
                     (timeline-parse-history
                      *wal-insert-timeline* (bytes->string (timeline-history-bytes *wal-insert-timeline*))))))))

(declaim (ftype function physical-replay-catalog-evidence-at))

(declaim (ftype function physical-follow-copy-replay-candidate))

(defun physical-slot-retained-catalog-evidence (store replay target)
  "Recover a catalog horizon from the checked applied prefix through TARGET."
  (assert (not (sb-thread:holding-mutex-p *wal-lock*)))
  (sb-thread:with-mutex ((physical-store-mutex store))
    (physical-store-check-live store)
    (physical-store-read-retained-control store (physical-store-control-snapshot store))
    (physical-follow-call-with-receive-root
     store
     (lambda ()
       (let ((candidate (physical-follow-copy-replay-candidate store))
             (*wal-recovery-reservation-batch-clean-p* nil)
             (evidence nil))
         ;; The original mutex prevents spool mutation. The checked copy may
         ;; take its own mutex as the mapper reads the durable records.
         (setf (physical-store-mutex candidate) (sb-thread:make-mutex))
         (physical-slot-check-receive-chain
          candidate (physical-follow-controller-index candidate) replay
          :on-record
          (lambda (record)
            (let ((end (wal-record-end record)) (type (wal-record-type record)))
              (when (<= end target)
                (cond
                  ((= type +wal-record-batch-start+)
                   (wal-note-recovery-batch-record record))
                  ((= type +wal-record-running-xacts+)
                   (let ((xmin (running-xacts-catalog-xmin
                                (wal-validate-empty-metadata-terminal
                                 record *wal-recovery-reservation-batch-clean-p*))))
                     (setf *wal-recovery-reservation-batch-clean-p* nil)
                     (when xmin
                       (setf evidence (list end xmin (physical-store-prefix-timeline candidate end))))))
                  (t
                   (setf *wal-recovery-reservation-batch-clean-p* nil)
                   (when (or (= type +wal-record-end-of-recovery+) (= type +wal-record-clog-reset+))
                     (setf evidence nil))))))))
         evidence)))))

(defun physical-slot-standby-logical-advance-p (slot frontier)
  (and slot *physical-receive-store*
       (wal-logical-slot-p slot)
       (equal "pgoutput" (wal-replication-slot-plugin slot))
       (null (wal-replication-slot-child-owner slot))
       (wal-replication-slot-logical-provenance slot)
       (eq :reserved (wal-replication-slot-wal-status slot))
       (wal-replication-slot-confirmed-flush-lsn slot)
       (logical-slot-standby-policy-covers-p
        slot (getf *physical-recovery-state* :source-logical-fact) frontier)))

(defun physical-slot-prepare-retained-catalog-evidence (name target)
  "Capture a standby slot and replay position before reading retained WAL."
  (multiple-value-bind (slot store replay)
      (sb-thread:with-mutex (*wal-lock*)
        (let* ((slot (wal-find-usable-replication-slot-under-lock name))
               (store *physical-receive-store*)
               (replay *last-replay-lsn*)
               (confirmed (and slot (wal-replication-slot-confirmed-flush-lsn slot))))
          (when (and (recovery-in-progress-p)
                     (physical-slot-standby-logical-advance-p slot replay)
                     (null (wal-replication-slot-active-owner slot))
                     (<= confirmed (min target replay))
                     (null (physical-replay-catalog-evidence-at (min target replay))))
            (values slot store replay))))
    (when slot
      (let ((evidence (physical-slot-retained-catalog-evidence store replay (min target replay))))
        (when evidence
          (list slot store evidence))))))

(defun wal-advance-standby-logical-slot-under-lock (slot target frontier &optional retained)
  "Save a pgoutput filter position without releasing its proven restart anchor."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((confirmed (wal-replication-slot-confirmed-flush-lsn slot))
        (name (wal-replication-slot-name slot)))
    (unless (physical-slot-standby-logical-advance-p slot frontier)
      (ereport "55000" "logical slot ~s cannot advance in standby recovery" name))
    (when (wal-replication-slot-active-owner slot)
      (ereport "55006" "replication slot ~s is active" name))
    (when (< target confirmed)
      (ereport "55000" "cannot advance replication slot ~s backwards" name))
    (destructuring-bind (&optional end xmin timeline)
        (or (physical-replay-catalog-evidence-at target)
            (and (eq slot (first retained)) (eq *physical-receive-store* (second retained))
                 (third retained)))
      (let ((candidate (wal-copy-replication-slot-with-profile slot)))
        (when (and end (eql timeline (physical-slot-current-prefix-timeline end)))
          (logical-slot-apply-catalog-evidence candidate target (cons end xmin)))
        (when (> target confirmed)
          (setf (wal-replication-slot-confirmed-flush-lsn candidate) target
                (wal-replication-slot-confirmed-timeline candidate)
                (physical-slot-current-prefix-timeline target)))
        (when (or (> target confirmed)
                  (not (eql (wal-replication-slot-catalog-xmin slot)
                            (wal-replication-slot-catalog-xmin candidate))))
          (logical-slot-save-update-under-lock slot candidate))))
    target))

(defun wal-advance-physical-replication-slot (name target &key allow-standby-logical)
  "Advance a reserved slot up to durable primary WAL or standby replay.
Save the candidate before changing the stable slot object; TARGET may be an
interior position on a standby."
  (unless (typep target '(integer 1 18446744073709551615))
    (ereport "22023" "invalid target WAL LSN"))
  (when (recovery-in-progress-p)
    (physical-slot-check-live-admission)
    (check-physical-recovery-work))
  (let ((retained (when allow-standby-logical
                    (physical-slot-prepare-retained-catalog-evidence name target))))
    (sb-sys:without-interrupts
      (sb-thread:with-mutex (*wal-lock*)
        (wal-check-healthy)
        (let* ((frontier (if (recovery-in-progress-p) *last-replay-lsn* *wal-durable-lsn*))
               (target (min target frontier))
               (slot (wal-find-usable-replication-slot-under-lock name)))
          (unless slot (ereport "42704" "replication slot ~s does not exist" name))

          (unless (wal-physical-slot-p slot)
            (progn
              (when (and allow-standby-logical (recovery-in-progress-p))
                (return-from wal-advance-physical-replication-slot
                  (wal-advance-standby-logical-slot-under-lock slot target frontier retained)))
              (ereport "0A000" "logical slot SQL advancement is not supported")))
          (when (and (wal-replication-slot-active-owner slot)
                     (not (physical-slot-owned-by-backend-p slot *backend*)))
            (ereport "55006" "replication slot ~s is active" name))
          (unless (and (eq :reserved (wal-replication-slot-wal-status slot))
                       (wal-replication-slot-restart-lsn slot))
            (ereport "55000" "replication slot ~s has never reserved WAL or is invalidated" name))
          (when (< target (wal-replication-slot-restart-lsn slot))
            (ereport "55000" "cannot advance replication slot ~s backwards" name))
          (when (> target (wal-replication-slot-restart-lsn slot))
            (let ((candidate (wal-copy-replication-slot-with-profile slot))
                  (timeline (physical-slot-current-prefix-timeline target)))
              (setf (wal-replication-slot-restart-lsn candidate) target
                    (wal-replication-slot-restart-timeline candidate) timeline)
              (wal-save-replication-slot candidate)
              (setf (wal-replication-slot-restart-lsn slot) target
                    (wal-replication-slot-restart-timeline slot) timeline)))
          (setf (wal-replication-slot-inactive-since slot) (postgres-current-timestamp))
          target)))))

(defun physical-slot-retained-for-cold-cleanup-p (slot)
  (let ((capability (wal-replication-slot-temporary-lifetime slot)))
    (and capability
         (physical-slot-lifetime-call-under-lock capability :cold-cleanup-retained-p slot))))

(defun wal-cleanup-backend-physical-slots (backend)
  "Drop temporary slots owned by BACKEND, checking each captured generation."
  (when backend
    (let ((slots
            (sb-thread:with-mutex (*wal-lock*)
              (physical-slot-check-names-under-lock)
              (loop for slot being the hash-values of *wal-replication-slots*
                    when (and (not (wal-replication-slot-creation-failed-p slot))
                              (not (physical-slot-retained-for-cold-cleanup-p slot))
                              (physical-slot-owned-by-backend-p slot backend))
                      collect slot)))
          (*backend* backend))
      (dolist (slot slots)
        (handler-case
            (wal-drop-replication-slot (wal-replication-slot-name slot) slot)
          (physical-slot-cold-cleanup-refusal (condition)
            (sb-thread:with-mutex (*wal-lock*)
              (physical-slot-lifetime-call-under-lock
               (wal-replication-slot-temporary-lifetime slot)
               :adopt-cold-cleanup slot condition))
            ;; Release WAL before taking the admission mutex to wake waiters.
            (call-with-live-operation-lock-if-needed
             (lambda () (sb-thread:condition-broadcast *live-operation-cv*))))))))
  (values))
