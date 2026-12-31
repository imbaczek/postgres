;;;; Validate retained WAL and restore physical slots after a restart.

(in-package #:pg)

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
