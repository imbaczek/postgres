;;;; Choose the durable seed and scan the replay prefix without publishing state.

(in-package #:pg)

(defstruct physical-replay-seed
  start timeline next-xid checkpoint reservation source-xids
  resource-fact fpw-fact logical-fact)

(defun physical-follow-replay-seed (store base applied restartpoint)
  "Check RESTARTPOINT against the durable pointer and choose a replay seed.
A published generation supplies the seed. Without one, use BASE and require
the full prefix. Check the seed's timeline, history and
prefix digest against STORE, and require the seed not to pass APPLIED. The
caller supplies a verified BASE and protects PGDATA and the retained root.
Return a replay seed with any resource, FPW and logical facts."
  (multiple-value-bind (metadata catalog prefix digest) (physical-restartpoint-read base)
    (declare (ignore catalog prefix))
    (unless (equal restartpoint
                   (when metadata (list (getf metadata :lsn) digest)))
      (error "follow restartpoint witness differs from its durable pointer"))
    (let* ((start (if metadata (getf metadata :lsn) (getf base :end)))
           (timeline (if metadata (getf metadata :replay-timeline (getf metadata :timeline))
                         (getf base :timeline)))
           (next (getf (or metadata base) :next-xid))
           (snapshot (copy-tree (getf (or metadata base) :source-checkpoint)))
           (reservation (copy-tree (getf (or metadata base) :source-reservation))))
      (unless (and (<= (physical-store-floor-lsn store) start
                       (first applied))
                   (typep next '(integer 3 18446744073709551616))
                   (or metadata (= start (physical-store-base-lsn store))))
        (error "follow replay lacks a usable base or restartpoint"))
      (physical-recovery-check-store-point store start timeline)
      (when metadata
        (physical-recovery-check-history-reference
         store (getf metadata :history-target) (getf metadata :history-digest))
        (unless (= (getf metadata :prefix-digest) (physical-store-prefix-digest store start))
          (error "follow restartpoint differs from its receive prefix")))
      (when snapshot
        (unless (and (wal-checkpoint-snapshot-valid-p snapshot)
                     (<= (getf snapshot :end) start)
                     (or metadata (= timeline (getf snapshot :timeline))))
          (error "follow replay seed has an invalid source checkpoint")))
      (when reservation
        (unless (and (physical-source-reservation-valid-p reservation)
                     (= start (getf reservation :through))
                     (or (not (getf reservation :complete))
                         (<= next (1+ (getf reservation :bound)))))
          (error "follow replay seed has an invalid allocation frontier")))
      (make-physical-replay-seed
       :start start :timeline timeline :next-xid next :checkpoint snapshot
       :reservation reservation :source-xids (copy-tree (getf metadata :source-xids))
       :resource-fact (physical-restartpoint-resource-seed metadata base store start)
       :fpw-fact (physical-restartpoint-fpw-seed metadata base store start)
       :logical-fact (physical-restartpoint-logical-seed metadata base store start)))))

;; Keep optional policy facts at the applied and required boundaries.

(defun physical-follow-scan-policy-fields (applied-fpw required-fpw applied-logical required-logical)
  (append
   (when (or applied-fpw required-fpw)
     (list :applied-fpw-fact applied-fpw :required-fpw-fact required-fpw))
   (when (or applied-logical required-logical)
     (list :applied-logical-fact applied-logical :required-logical-fact required-logical))))

;; The first value retains the applied and required boundary facts.  The second
;; value holds the logical fact and checkpoint at the last completed boundary.
;; With an open tail, terminal T can precede the fully consumed horizon L.

(defun physical-follow-check-restartpoint-witness (witness terminal timeline next resource fpw logical)
  "Check the completed boundary and each fact field present in WITNESS."
  (let ((length (length witness)))
    (unless (and (equal (subseq witness 0 3) (list terminal timeline next))
                 (or (< length 4) (equal (fourth witness) resource))
                 (or (< length 5) (equal (fifth witness) fpw))
                 (or (< length 6) (equal (sixth witness) logical)))
      (error "follow replay differs from its restartpoint visibility"))))

(defun physical-follow-initialize-replay-context (seed required)
  "Bind the private replay state's checkpoint and required position to this scan."
  (setf (getf *physical-recovery-state* :replay-timeline) (physical-replay-seed-timeline seed)
        (getf *physical-recovery-state* :source-checkpoint) (physical-replay-seed-checkpoint seed)
        (getf *physical-recovery-state* :required-applied) (first required)
        (getf *physical-recovery-state* :required-timeline) (second required)))

(defun physical-follow-check-required-facts (base required observed terminal timeline next resource fpw logical)
  "Check a scan boundary against the saved minimum. A later seed may
already have advanced its XIDs and resource facts beyond that position."
  (if (= terminal (first required))
      (progn
        (unless (= next observed)
          (error "follow replay differs from required XID visibility"))
        (when (and (loop for key in base by #'cddr thereis (eq key :required-resource-fact))
                   (not (equal resource (getf base :required-resource-fact))))
          (error "follow replay differs from required resource facts")))
      (unless (and (> terminal (first required)) (>= next observed))
        (error "follow restartpoint loses required XID visibility")))
  (physical-fpw-required-fact fpw (getf base :required-fpw-fact)
                              terminal timeline (first required) (second required))
  (physical-logical-required-fact logical (getf base :required-logical-fact)
                                  terminal timeline (first required) (second required)))

;; Shared read-only scan from a supplied seed and record mapper.  Callers must
;; establish the seed and durable-position authority appropriate to their use.
(defun physical-follow-scan-replay-from-seed-core
    (candidate verified-base applied required observed seed map-records allow-open-tail
     &key witness policy logical-policy-only-p)
  "Scan from SEED without redo or publication. APPLIED and REQUIRED are clean boundaries.
If REQUIRED precedes SEED, check visibility and required FPW and logical
coverage, retaining saved minimum facts at their own boundary. A historical
WITNESS has LSN, timeline and next XID, optionally followed by resource, FPW
and logical facts. Return the disposition and copied facts at both boundaries.
A policy fence must leave a clean batch boundary. An allowed open tail may remain.
LOGICAL-POLICY-ONLY-P is for the archive and transcript proofs that have
no receive files and derive no storage authority from the observed edits."
  (let ((start (physical-replay-seed-start seed))
        (timeline (physical-replay-seed-timeline seed))
        (next (physical-replay-seed-next-xid seed))
        (snapshot (physical-replay-seed-checkpoint seed))
        (reservation (physical-replay-seed-reservation seed))
        (source-xids (physical-replay-seed-source-xids seed))
        (resource-fact (physical-replay-seed-resource-fact seed))
        (fpw-fact (physical-replay-seed-fpw-fact seed))
        (logical-fact (physical-replay-seed-logical-fact seed)))
    (let* ((*physical-recovery-state* (copy-tree verified-base))
           (*physical-receive-store* candidate)
           (terminal start) (disposition nil) (applied-seen nil) (required-seen nil) (required-next nil)
           (witness-seen (null witness))
           (applied-resource-fact nil) (required-resource-fact nil)
           (fpw-fact (physical-fpw-copy-fact fpw-fact))
           (logical-fact (physical-logical-copy-fact logical-fact))
           (completed-checkpoint snapshot)
           (applied-logical-fact nil) (required-logical-fact nil)
           (applied-fpw-fact nil) (required-fpw-fact nil)
           (history (lambda () (physical-recovery-resource-history candidate *physical-recovery-state*)))
           (anchor-scope (physical-make-page-anchor-scope candidate history (lambda () policy)))
           (*wal-recovery-page-anchor-reader* nil)
           (removed (make-hash-table :test #'eql)))
      (physical-follow-initialize-replay-context seed required)
      (when fpw-fact (physical-fpw-check-fact fpw-fact (funcall history) start timeline))
      (setf logical-fact
            (physical-recovery-scan-checkpoint-logical snapshot logical-fact start timeline))
      (when logical-fact (physical-logical-check-fact logical-fact (funcall history) start timeline))
      (when (< (first required) start)
        (physical-follow-check-required-facts
         verified-base required observed start timeline next resource-fact fpw-fact logical-fact)
        (setf required-logical-fact (physical-logical-copy-fact (getf verified-base :required-logical-fact)))
        (setf required-seen t required-next observed
              required-fpw-fact (physical-fpw-copy-fact (getf verified-base :required-fpw-fact))))
      (labels ((note-boundary ()
                 (when (and witness (= terminal (first witness)))
                   (physical-follow-check-restartpoint-witness
                    witness terminal timeline next resource-fact fpw-fact logical-fact)
                   (setf witness-seen t))
                 (when (equal applied (list terminal timeline))
                   (setf applied-seen t applied-resource-fact (copy-tree resource-fact)
                         applied-fpw-fact (physical-fpw-copy-fact fpw-fact)
                         applied-logical-fact (physical-logical-copy-fact logical-fact)))
                 (when (equal required (list terminal timeline))
                   (physical-follow-check-required-facts
                    verified-base required observed terminal timeline next resource-fact fpw-fact logical-fact)
                   (setf required-logical-fact (physical-logical-copy-fact logical-fact))
                   (setf required-seen t required-next next
                         required-resource-fact (copy-tree resource-fact)
                         required-fpw-fact (physical-fpw-copy-fact fpw-fact)))))
        (note-boundary)
        (with-physical-replay-staging ()
          (setf disposition
                (funcall
                 map-records
                 (lambda (record raw)
                   (when (and (not logical-policy-only-p) (wal-compact-page-record-p record))
                     (setf *wal-recovery-page-anchor-reader* (funcall anchor-scope record timeline)))
                   (if (= (wal-record-type record) +wal-record-end-of-recovery+)
                       (setf timeline (physical-history-cross-eor candidate record raw terminal timeline)
                             reservation (physical-source-reservation-next reservation record next)
                             source-xids (physical-source-xids-next source-xids record next))
                       (progn
                         (multiple-value-setq (next reservation source-xids)
                           (physical-replay-observe-source-record
                            record next reservation source-xids fpw-fact logical-fact))
                         (physical-history-accept-record
                          record (getf verified-base :cluster-identity) removed
                          :logical-policy-only-p logical-policy-only-p)
                         (when (= (wal-record-type record) +wal-record-checkpoint+)
                           (setf (getf *physical-recovery-state* :source-checkpoint)
                                 (wal-checkpoint-record-snapshot record)))))
                   (unless *wal-recovery-group-active*
                     (multiple-value-setq (resource-fact fpw-fact logical-fact)
                       (pg.physical-replay-facts:physical-replay-terminal-facts-next
                        resource-fact fpw-fact logical-fact record timeline
                        (physical-replay-resolve-boundary-history
                         history record resource-fact fpw-fact logical-fact t)))
                     (setf terminal (wal-record-end record)
                           completed-checkpoint (getf *physical-recovery-state* :source-checkpoint))
                     (note-boundary)))
                 start))
          (unless (and applied-seen required-seen witness-seen
                       (if (member disposition '(:timeline-target-reached :timeline-history-unavailable))
                           (not *wal-recovery-group-active*)
                           (or (and allow-open-tail *wal-recovery-group-active*)
                               (and (not *wal-recovery-group-active*)
                                    (= terminal (physical-store-flushed-lsn candidate))))))
            (error "follow replay does not reach clean recovery boundaries"))))
      (values
       (append (list :disposition disposition :start start :terminal terminal :timeline timeline :next-xid next
                     :required-next-xid required-next
                     :applied-resource-fact applied-resource-fact :required-resource-fact required-resource-fact
                     :reservation reservation :source-xids source-xids)
               (physical-follow-scan-policy-fields
                applied-fpw-fact required-fpw-fact applied-logical-fact required-logical-fact))
       (list :logical-fact (physical-logical-copy-fact logical-fact)
             :source-checkpoint (copy-tree completed-checkpoint))))))

;; The ordinary replay path retains its durable required-position checks and
;; dynamic seed context before calling the shared scanner.
(defun physical-follow-scan-replay-from-seed
    (candidate verified-base applied required observed seed map-records allow-open-tail &optional witness policy)
  "Check the durable required position, then scan a stable candidate from SEED."
  (let ((*physical-recovery-state* (copy-tree verified-base))
        (*physical-receive-store* candidate))
    (physical-follow-initialize-replay-context seed required)
    (physical-recovery-check-store-point candidate (first required) (second required)))
  (physical-follow-scan-replay-from-seed-core
   candidate verified-base applied required observed seed map-records allow-open-tail
   :witness witness :policy policy))

(defun physical-follow-scan-replay (candidate verified-base applied required observed restartpoint
                                    &key allow-open-tail)
  "Validate the durable seed and scan its retained suffix without redo."
  (physical-follow-scan-replay-from-seed
   candidate verified-base applied required observed
   (physical-follow-replay-seed candidate verified-base applied restartpoint)
   (lambda (function start)
     (physical-store-map-durable-records candidate function :start-lsn start))
   allow-open-tail))

(defun physical-follow-check-source-history (store history)
  (unless (physical-store-history-extends-p (physical-store-retained-history store) history)
    (error "source follow history rewrites local ancestry"))
  t)

(defun physical-follow-check-policy-publication (result binding)
  "Require saved witnesses for reconstructed required FPW and logical evidence."
  (when (and (getf result :required-fpw-fact)
             (null (getf (getf binding :recovery) :fpw-fact)))
    (error "pending follow binding lacks reconstructed FPW evidence; prepare a new binding"))
  (when (and (getf result :required-logical-fact)
             (null (getf (getf binding :recovery) :logical-fact)))
    (error "pending follow binding lacks reconstructed logical evidence; prepare a new binding"))
  result)

(defun physical-follow-validate-candidate-replay (candidate verified-base binding)
  "Validate a private pending candidate without redo or publication.
Candidate proof remains strict for pending or new bindings. Same-timeline
receipt may have an open tail; complete records are still checked.
The saved required fact is checked at the witnessed recovery boundary."
  (physical-follow-binding-check binding)
  (setf verified-base (copy-tree verified-base)
        (getf verified-base :required-applied) (first (getf binding :required))
        (getf verified-base :required-timeline) (second (getf binding :required))
        (getf verified-base :required-resource-fact)
        (copy-tree (getf (getf binding :recovery) :resource-fact))
        (getf verified-base :required-fpw-fact)
        (physical-fpw-copy-fact (getf (getf binding :recovery) :fpw-fact))
        (getf verified-base :required-logical-fact)
        (physical-logical-copy-fact (getf (getf binding :recovery) :logical-fact)))
  (physical-follow-check-source-history candidate (nth-value 0 (physical-follow-anchor-check (getf binding :anchor))))
  (unless (and (physical-receive-control-matches-p (physical-store-control-snapshot candidate) (getf binding :after))
               (eql (getf verified-base :system-id) (physical-store-system-id candidate))
               (eql (getf verified-base :timeline) (physical-store-timeline candidate))
               (eql (getf verified-base :end) (physical-store-base-lsn candidate))
               (eql (getf verified-base :manifest-digest) (nth 9 (getf binding :after)))
               (equal (getf verified-base :cluster-identity)
                      (getf (getf binding :recovery) :cluster-identity)))
    (error "follow replay candidate differs from its verified base or binding"))
  (physical-follow-check-policy-publication
   (physical-follow-scan-replay
    candidate verified-base (getf binding :applied) (getf binding :required)
    (getf (getf binding :recovery) :observed-next-xid)
    (getf (getf binding :recovery) :restartpoint)
    :allow-open-tail
    (or (eq :same-timeline (physical-follow-anchor-kind (getf binding :anchor)))
        (and (equal (getf binding :before) (getf binding :after))
             (< (physical-store-flushed-lsn candidate)
                (nth-value 1 (physical-follow-anchor-check (getf binding :anchor)))))))
   binding))
