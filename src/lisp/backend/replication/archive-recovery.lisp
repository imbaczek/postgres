;;;; Cold archive recovery keeps receipt within the selected history.
(in-package #:pg)

(defun archive-recovery-classify (target record)
  (multiple-value-bind (outcome xid timestamp name) (wal-record-outcome record)
    (let ((side (recovery-target-decision target (wal-record-start record)
                                          :outcome outcome :xid xid :timestamp timestamp :name name)))
      (when (and (not (eq side :continue))
                 (= (wal-record-type record) +wal-record-end-of-recovery+))
        (error "cannot stop during a native timeline transition"))
      side)))

(defun archive-recovery-check-receipt (store plan)
  "Check the durable cut before redo. Recover a stop-after match if a
crash occurred between receipt and publication of the stopped control.
A stop-before record never enters the spool and can be fetched again."
  (let ((flush (physical-store-flushed-lsn store))
        (receipt (archive-recovery-plan-receipt plan))
        (target (archive-recovery-plan-target plan)))
    (cond
      (receipt
       (unless (= receipt flush)
         (error "durable WAL differs from stopped archive recovery")))
      ((or (not (archive-recovery-plan-timeline plan))
           (eq (recovery-target-kind target) :immediate))
       (unless (= flush (physical-store-base-lsn store))
         (error "unexpected archive WAL before target selection")))
      (t
       (unless (= (physical-store-base-lsn store) (physical-store-floor-lsn store))
         (error "unfinished archive recovery lost its decision prefix"))
       (physical-store-map-durable-records
        store (lambda (record raw)
                (declare (ignore raw))
                (ecase (archive-recovery-classify target record)
                  (:continue)
                  (:before (error "received WAL includes an excluded recovery target"))
                  (:after
                   (unless (= flush (wal-record-end record))
                     (error "received WAL exceeds the recovery target"))
                   (setf (getf *physical-recovery-state* :archive-match) record)))))))))

(defun archive-recovery-publish (plan)
  "Publish the pinned ancestry or the achieved stop with the visible frontier."
  (let ((state (copy-list *physical-recovery-state*)))
    (setf (getf state :archive-plan) plan
          *physical-recovery-state*
          (physical-recovery-write-control state 2 *last-replay-lsn* *next-xid*))))

(defun archive-recovery-choose-history (runtime plan command)
  "Resolve latest once, before receiving any bytes. On restart require
the same archived history until its tip is installed in the receive store."
  (let* ((store *physical-receive-store*)
         (local (physical-store-retained-history store))
         (parent (timeline-history-entry-timeline (first local)))
         (pinned (archive-recovery-plan-timeline plan))
         (goal (or pinned (recovery-target-timeline (archive-recovery-plan-target plan))))
         (cursor (physical-store-flushed-lsn store)))
    (multiple-value-bind (history text)
        (cond
          ((or (eq goal :current) (eql goal parent)) nil)
          ((eq goal :latest)
           ;; Immediate recovery is already consistent. There is no
           ;; archive suffix to choose and no need to run an external command.
           (when (and (not (eq (recovery-target-kind (archive-recovery-plan-target plan)) :immediate))
                      (plusp (length command)))
             (multiple-value-bind (latest bytes)
                 (physical-follow-latest-archive-history runtime command parent)
               (when latest
                 (multiple-value-bind (history text)
                     (physical-follow-admissible-archive-history local cursor latest bytes)
                   (unless history
                     (error "latest archived timeline ~d lacks the required archive ancestry" latest))
                   (values history text))))))
          (t
           (let ((bytes (and (> goal parent)
                             (physical-follow-fetch-archive-history runtime command goal))))
             (multiple-value-bind (history text)
                 (physical-follow-admissible-archive-history local cursor goal bytes)
               (unless history
                 (error "requested recovery timeline ~d lacks the required archive ancestry" goal))
               (values history text)))))
      (let ((tip (if history (timeline-history-entry-timeline (first history)) parent))
            (digest (when text (physical-store-update-digest #xCBF29CE484222325 (string->bytes text)))))
        (if pinned
            (when (and history (not (eql digest (archive-recovery-plan-digest plan))))
              (error "pinned archive timeline history changed during recovery"))
            (progn
              (setf (archive-recovery-plan-timeline plan) tip
                    (archive-recovery-plan-digest plan) digest)
              (archive-recovery-publish (copy-archive-recovery-plan plan))))
        (when history (list history text))))))

(declaim (ftype (function () *) physical-promotion-awaiting-child-initialization-p))

(defun archive-recovery-restore (plan)
  "Use the standby receiver's archive proof and timeline transition paths.
No worker or client may run while this cold owner selects and bounds WAL."
  (let* ((target (archive-recovery-plan-target plan))
         (command (startup-restore-command))
         (store *physical-receive-store*)
         (runtime (make-physical-follow-runtime :archive-only-p t :generation *physical-follow-desired*))
         (*physical-follow-runtime* runtime)
         (match (getf *physical-recovery-state* :archive-match))
         (excluded nil))
    (unless (or match (eq :immediate (recovery-target-kind target)) (plusp (length command)))
      (error "archive recovery requires restore_command"))
    (unless match
      (let ((candidate (archive-recovery-choose-history runtime plan command)))
        (unless (eq :immediate (recovery-target-kind target))
          (flet ((decide (record)
                   (let ((side (archive-recovery-classify target record)))
                     (unless (eq side :continue)
                       (setf match record excluded (eq side :before)))
                     side)))
            (loop until match
                  for cursor = (physical-store-flushed-lsn store)
                  for next = (physical-follow-restore-archive-step
                              runtime command cursor :decide #'decide
                              :candidate (when (< (physical-store-selected-timeline store)
                                                  (archive-recovery-plan-timeline plan))
                                           candidate))
                  unless next
                    do (error "recovery ended before configured recovery target was reached at ~a"
                              (wal-format-lsn cursor)))))))
    (when excluded
      ;; An excluded terminal must still finish a valid batch. Reuse the
      ;; read-only history scan so no page or catalog effects escape.
      (physical-recovery-proven-drops
       store (getf *physical-recovery-state* :cluster-identity)
       :start-lsn *last-replay-lsn* :required-lsn *last-replay-lsn*
       :checkpoint-seed (getf *physical-recovery-state* :source-checkpoint)
       :next-xid-seed *next-xid* :fpw-seed (getf *physical-recovery-state* :source-fpw-fact)
       :logical-seed (getf *physical-recovery-state* :source-logical-fact)
       :excluded-record match))
    (unless (integerp (physical-recovery-replay))
      (error "archive recovery cannot reach the requested replay frontier"))
    ;; A child is promotable only once its first checkpoint has
    ;; supplied the complete set of source facts, including XID allocation.
    (when (with-live-operation (physical-promotion-awaiting-child-initialization-p))
      (error "cannot stop during a native timeline transition"))
    (setf (archive-recovery-plan-start plan) (if match (wal-record-start match) *last-replay-lsn*)
          (archive-recovery-plan-end plan) (if match (wal-record-end match) *last-replay-lsn*)
          (archive-recovery-plan-receipt plan) (physical-store-flushed-lsn store))
    (remf *physical-recovery-state* :archive-match)
    (archive-recovery-publish plan)))

(defun archive-recovery-reserve-timelines ()
  "Reserve archived timeline IDs for promotion without extending replay.
Probe again under follow-command exclusion. During a pause another branch
may have appeared beyond the pinned target, even on a different ancestry."
  (let ((plan (getf *physical-recovery-state* :archive-plan)))
    (when plan
      (unless (archive-recovery-plan-start plan)
        (error "cannot promote before reaching the recovery target"))
      (let* ((tip (archive-recovery-plan-timeline plan))
             (command (startup-restore-command))
             (occupied (when (plusp (length command))
                         (physical-follow-latest-archive-history
                          (make-physical-follow-runtime :archive-only-p t :generation *physical-follow-desired*)
                          command tip))))
        (physical-follow-observe-timeline (getf *physical-recovery-state* :system-id) (or occupied tip))))))

(defun archive-recovery-startup ()
  "Reach the requested boundary or fail startup before any listener opens."
  (let ((plan (getf *physical-recovery-state* :archive-plan)))
    (when plan
      (unless *physical-receive-store*
        (unless (eql 2 (physical-recovery-enable-streaming :start-worker nil))
          (error "could not initialize archive recovery receipt")))
      (unless (archive-recovery-plan-start plan)
        (setf plan (copy-archive-recovery-plan plan))
        (archive-recovery-restore plan))
      (admin-log "recovery target reached at ~a, received through ~a, applied through ~a on timeline ~d"
                 (wal-format-lsn (archive-recovery-plan-start plan))
                 (wal-format-lsn (archive-recovery-plan-receipt plan))
                 (wal-format-lsn *last-replay-lsn*) (physical-recovery-replay-timeline)))))
