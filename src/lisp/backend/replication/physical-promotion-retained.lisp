(in-package #:pg)

;; Retained archive protection across promotion.
;;
;; A pending request and the committed primary each own a process-local root.
;; These roots protect objects from local collection; they provide no cross-process
;; coordination or promotion authority.  The durable controls select the root.
;; Validate the complete archive before registering an owner or changing files.
;; Startup holds command and reload quiescence, then restartpoint-start and
;; history locks for pending restoration.  Root reconciliation reads selected
;; control outside the archive mutex, then rechecks owner state under the mutex
;; before installing protection.
;;
;; Register the primary owner before removing recovery controls.  Remove pending
;; control last and sync the directory, then retire the pending owner only after
;; reading back the complete primary tuple and confirming pending control is gone.
;; The archive endpoint is the fixed child fork, even after later checkpoints.
;; Read-only checks do not restore the process-local registry.

(defvar *physical-promotion-retained-owners* (make-hash-table :test #'equal))

(defun physical-promotion-retained-identity (system-id reference)
  "Return the archive identity after checking its control reference."
  (unless (and (typep system-id '(unsigned-byte 64)) (wal-retained-reference-valid-p reference))
    (error "invalid retained promotion archive reference"))
  (list :system-id system-id :base-timeline (getf reference :base-timeline)
        :base (getf reference :base) :manifest-digest (getf reference :manifest-digest)))

(defun physical-promotion-retained-parent-history (history)
  "Project committed child history back to its parent and fixed fork."
  (timeline-check-lineage history)
  (unless (second history) (error "retained promotion archive requires a committed child history"))
  (let* ((parent (timeline-history-entry-timeline (second history)))
         (fork (timeline-history-entry-begin (first history)))
         (projected (mapcar #'copy-timeline-history-entry (rest history))))
    (unless (eql fork (timeline-history-entry-end (first projected)))
      (error "retained promotion archive has a contradictory child fork"))
    (setf (timeline-history-entry-end (first projected)) nil)
    (timeline-check-lineage projected)
    (values parent fork projected)))

(defun call-with-physical-promotion-retained-check
    (system-id reference parent history end digest function)
  "Check the endpoint and pass FUNCTION the identity and an index validator.
The caller must validate the entire selected inventory with this validator.
Registration and inspection use the same proofs, each on one fresh read."
  (handler-case
      (let* ((identity (physical-promotion-retained-identity system-id reference))
             (fork (getf reference :end)) (base (getf reference :base)))
        (unless (and (eql parent (timeline-history-entry-timeline (first history)))
                     (or (null end) (= end fork))
                     (or (null digest) (= digest (getf reference :end-digest)))
                     (timeline-prefix-boundary-p parent fork history)
                     (if (= fork base) (= parent (getf reference :base-timeline))
                         (= parent (timeline-at-point (1- fork) history))))
          (error "reference differs from its parent or applied endpoint"))
        (flet ((check-index (index)
                 (unless (and (eql parent (getf index :history-target))
                              (= (length history) (length (physical-retained-inventory-check index)))
                              (getf index :base-overlap))
                   (error "root differs from its parent ancestry or lacks base overlap"))
                 (physical-store-check-retained-coverage
                  (%make-physical-store :base-lsn base :floor-lsn fork :floor-digest (getf reference :end-digest))
                  (getf index :entries))))
          (funcall function identity #'check-index)))
    (pg-error (condition) (error condition))
    (error (condition) (error "invalid retained promotion archive: ~a" condition))))

(defun physical-promotion-check-retained-reference
    (system-id reference parent history &key end digest on-record check-segment
                                          (directory (physical-recovery-retained-directory)) (reader #'physical-retained-object-read))
  "Validate the root, ancestry, base overlap and extent coverage without mutation."
  (call-with-physical-promotion-retained-check
   system-id reference parent history end digest
   (lambda (identity check-index)
     (physical-retained-inventory-load directory (getf reference :root-id) identity history
                                       :check-index check-index :on-record on-record :reader reader :check-segment check-segment))))

(defun physical-promotion-check-primary-retained (snapshot history metadata &key on-record)
  "Validate an optional primary archive against the child history fork.
A later checkpoint does not move that fork. ON-RECORD sees validated records
throughout the selected root, including those past a caller's proof endpoint."
  (let ((reference (getf metadata :retained-reference)))
    (when reference
      (multiple-value-bind (parent fork projected) (physical-promotion-retained-parent-history history)
        (unless (eql parent (getf snapshot :prev-timeline))
          (error "retained promotion archive differs from checkpoint parent"))
        (physical-promotion-check-retained-reference
         (getf metadata :system-id) reference parent projected :end fork :on-record on-record)))))

(defun physical-promotion-pending-retained-history (control source-history &optional slot-history)
  "Check pending control fields before scanning the root on its parent history."
  (let ((reference (getf control :retained-reference)))
    (when reference
      (unless (and (eql 3 (getf control :phase))
                   (every (lambda (pair) (eql (getf control (first pair)) (getf reference (second pair))))
                          '((:timeline :base-timeline) (:checkpoint :base) (:manifest-digest :manifest-digest)
                            (:applied :end))))
        (error "invalid retained promotion archive pending boundary"))
      (let* ((parent (getf control :applied-timeline (getf control :timeline)))
             (text (if (= parent 1) "" (bytes->string (timeline-history-bytes parent))))
             (history (timeline-check-lineage (timeline-parse-history parent text))))
        (when (and slot-history (not (equalp slot-history history)))
          (error "parent history changed during promotion slot validation"))
        (when source-history
          (physical-retained-project-history source-history
                                             (physical-promotion-retained-identity (getf control :system-id) reference)
                                             parent text (getf control :applied)))
        history))))

(defun physical-promotion-check-pending-retained (control metadata &optional source-history check-segment slot-history)
  "Validate an optional pending archive against the applied boundary and digest.
This reads objects but does not register a root or change files."
  (let ((history (physical-promotion-pending-retained-history control source-history slot-history)))
    (when history
      (values (physical-promotion-check-retained-reference
               (getf control :system-id) (getf control :retained-reference)
               (timeline-history-entry-timeline (first history)) history
               :end (getf control :applied) :digest (getf metadata :prefix-digest) :check-segment check-segment)
              history))))

(defun physical-promotion-retained-owner (kind)
  "Return the process-local owner for KIND and this data directory."
  (unless (member kind '(:pending :primary)) (error "invalid promotion archive owner kind"))
  (let ((key (list kind (namestring (physical-retained-root-directory *pgdata*)))))
    (sb-thread:with-mutex (*physical-retained-inventory-publish-lock*)
      (or (gethash key *physical-promotion-retained-owners*)
          (setf (gethash key *physical-promotion-retained-owners*) (gensym "PROMOTION-ARCHIVE"))))))

(defun physical-promotion-reconcile-retained
    (kind system-id reference parent history end digest read-selected &key expected-archive-key check-segment)
  "Register the exact promotion root after durable readback and one held scan.
A failed selection must never retire protection as if the root were absent."
  (call-with-physical-promotion-retained-check
   system-id reference parent history end digest
   (lambda (identity check-index)
     (physical-retained-root-reconcile
      (physical-promotion-retained-owner kind) (physical-recovery-retained-directory) identity history
      (lambda ()
        (let ((selected (funcall read-selected)))
          (unless (eql selected (getf reference :root-id))
            (error "retained promotion archive selection changed"))
          selected))
      :expected-archive-key expected-archive-key :check-index check-index :check-segment check-segment))))

(defun physical-promotion-pending-root-selection (expected)
  "Recheck the complete pending control before selecting its root."
  (let ((control (physical-recovery-read-control *pgdata*)))
    (unless (equalp control expected) (error "retained promotion archive pending control changed"))
    (getf (getf control :retained-reference) :root-id)))

(defun physical-promotion-restore-pending-retained (control metadata &optional source-history check-segment slot-history)
  "Validate and reconcile the pending owner with the selected durable root."
  (let ((history (physical-promotion-pending-retained-history control source-history slot-history)))
    (when history
      (physical-promotion-reconcile-retained
       :pending (getf control :system-id) (getf control :retained-reference)
       (timeline-history-entry-timeline (first history)) history
       (getf control :applied) (getf metadata :prefix-digest)
       (lambda () (physical-promotion-pending-root-selection control)) :check-segment check-segment)
      (physical-promotion-test-point :after-pending-retained-registration))))

(defun physical-promotion-ensure-pending-retained (state metadata &optional (store *physical-receive-store*))
  "Restore pending protection only for the reference selected by STATE."
  (when (getf state :retained-reference)
    (let ((control (physical-recovery-read-control *pgdata*)))
      (unless (equal (getf state :retained-reference) (getf control :retained-reference))
        (error "retained promotion archive pending reference changed"))
      (physical-promotion-restore-pending-retained
       control metadata (when store (physical-store-retained-history store))))))

(defun physical-promotion-primary-root-selection (expected)
  "Recheck the complete primary control tuple before selecting its root."
  (let ((fields (multiple-value-list (wal-read-control-fields))))
    (unless (equalp fields expected) (error "retained promotion archive primary control changed"))
    (getf (getf (seventh fields) :retained-reference) :root-id)))

(defun physical-promotion-register-checked-primary (fields history &key expected-archive-key check-segment)
  "Register exactly the checkpoint and history just checked under exclusion.
Reopen durable control during reconciliation even with a prechecked tuple."
  (let* ((metadata (seventh fields)) (reference (getf metadata :retained-reference)))
    (if reference
        (multiple-value-bind (parent fork projected) (physical-promotion-retained-parent-history history)
          (unless (eql parent (getf (third fields) :prev-timeline))
            (error "retained promotion archive differs from checkpoint parent"))
          (physical-promotion-reconcile-retained
           :primary (getf metadata :system-id) reference parent projected fork nil
           (lambda () (physical-promotion-primary-root-selection fields))
           :expected-archive-key expected-archive-key :check-segment check-segment))
        (physical-promotion-primary-root-selection fields))
    fields))

(defun physical-promotion-checked-child-history (fields)
  "Require the actual child checkpoint and parsed history for this control."
  (multiple-value-bind (snapshot history checked)
      (physical-promotion-check-child-checkpoint (fourth fields) (fifth fields))
    (unless (and (equal snapshot (third fields)) (equalp checked (seventh fields)))
      (error "retained promotion archive child checkpoint changed"))
    history))

(defun physical-promotion-restore-primary-retained (&key expected-archive-key)
  "Check committed child control and register any selected primary root."
  (let ((fields (multiple-value-list (wal-read-control-fields))))
    (if (getf (seventh fields) :retained-reference)
        (physical-promotion-register-checked-primary
         fields (physical-promotion-checked-child-history fields) :expected-archive-key expected-archive-key)
        fields)))

(defun physical-promotion-retire-pending-retained (fields)
  "Retire pending protection after primary readback and pending control removal."
  (let* ((metadata (seventh fields)) (reference (getf metadata :retained-reference)))
    (when reference
      (physical-retained-root-retire
       (physical-promotion-retained-owner :pending) (physical-recovery-retained-directory)
       (getf reference :root-id)
       (physical-promotion-retained-identity (getf metadata :system-id) reference)
       (lambda ()
         (physical-promotion-primary-root-selection fields)
         (when (wal-namespace-file-stat (physical-recovery-control-path) t)
           (error "retained promotion archive pending control has not been retired"))
         nil)))))

(defun physical-follow-retained-segment
    (reference identity history segment &optional
                                          (directory (physical-recovery-retained-directory)) (reader #'physical-retained-object-read))
  "Read SEGMENT from the selected source root and verify its inventory.
The base overlap supplies physical prefix bytes, not logical coverage before
base. In the base segment, compare the extent prefix with the immutable overlap."
  ;; Use the same reader for the index, extent and overlap.
  (let* ((index (physical-retained-inventory-read-index
                 directory (getf reference :root-id) identity history reader))
         (entries (getf index :entries))
         (entry (find segment entries :from-end t
                                      :key (lambda (item) (getf (third item) :segment))))
         (overlap (getf index :base-overlap))
         (base (getf reference :base))
         (base-segment (floor (1- base) +wal-segment-size+)))
    (unless (and overlap
                 (= (getf index :history-target)
                    (timeline-history-entry-timeline (first history))))
      (error "historical source root lacks its base overlap or exact history"))
    (physical-store-check-retained-coverage
     (%make-physical-store :base-lsn base :floor-lsn (getf reference :end)
                           :floor-digest (getf reference :end-digest))
     entries)
    (multiple-value-bind (metadata bytes)
        (if entry
            (physical-retained-extent-decode
             (funcall reader directory :extent (first entry)
                      +physical-retained-image-limit+))
            (if (= segment base-segment)
                (values-list (physical-retained-inventory-read-overlap directory index reader))
                (error "historical source segment is outside retained coverage")))
      (when (and entry (not (equal metadata (third entry))))
        (error "historical source extent differs from selected inventory"))
      (when (= segment base-segment)
        (multiple-value-bind (ignored prefix)
            (values-list (physical-retained-inventory-read-overlap directory index reader))
          (declare (ignore ignored))
          (unless (and (<= (length prefix) (length bytes))
                       (equalp prefix (subseq bytes 0 (length prefix))))
            (error "historical source prefix differs from its immutable base overlap"))))
      (values bytes (if entry (getf metadata :file-timeline)
                        (getf identity :base-timeline))))))

(defun physical-source-lineage-live-segment (source-timeline segment history &optional (namespace :timeline) allow-ancestor (end *wal-durable-lsn*))
  "Copy a selected lineage segment, bounded by durable WAL and END.
ALLOW-ANCESTOR permits an eligible older timeline for public slot coverage and
bounded retained-timeline follow.  Ordinary follow requires the current source.
A present but invalid newer carrier is an error, not a reason to fall back."
  ;; Reject an ineligible ancestor by its filename before reading its payload.
  ;; Startup can classify this typed condition as unavailable current WAL.
  (multiple-value-bind (stream timeline size)
      (wal-lineage-open-segment segment history 0 namespace)
    (unwind-protect
         (progn
           (unless (or allow-ancestor (= timeline source-timeline))
             (error 'wal-lineage-segment-unavailable
                    :segment segment :namespace namespace :reason :current-carrier))
           (let ((bytes (make-array
                         (min (wal-lineage-effective-size size segment timeline history)
                              (max 0 (- (min end *wal-durable-lsn*) (* segment +wal-segment-size+))))
                         :element-type '(unsigned-byte 8))))
             (unless (= (length bytes) (read-sequence bytes stream))
               (error "historical source live prefix is truncated"))
             (values bytes timeline)))
      (close stream))))

(defun physical-follow-source-live-segment (pin segment history)
  (physical-source-lineage-live-segment (physical-source-pin-timeline pin) segment history))

(defun physical-source-call-with-retained-segment (fields system-id source history segment function)
  "Read a segment under WAL exclusion from the committed primary root.
Check the writer and control against the actual promotion parent and fork, then
hold a root reader lease while rechecking control, reading immutable objects and
calling FUNCTION with the bytes, carrier timeline and actual promotion fork."
  (unless (sb-thread:holding-mutex-p *wal-lock*)
    (error "source root reader requires WAL exclusion"))
  (when (recovery-in-progress-p)
    (error "source root cannot read as a primary during recovery"))
  (let* ((metadata (seventh fields))
         (reference (getf metadata :retained-reference))
         (identity (physical-promotion-retained-identity system-id reference)))
    (unless (and (eql (getf metadata :system-id) (getf identity :system-id))
                 (eql (fourth fields) source))
      (error "historical source root differs from its current writer"))
    (multiple-value-bind (parent fork projected)
        (physical-promotion-retained-parent-history history)
      (unless (and (= fork (getf reference :end))
                   (= parent (getf (third fields) :prev-timeline)))
        (error "historical source root differs from its committed fork"))
      (call-with-physical-retained-root-reader
       (lambda ()
         (physical-promotion-primary-root-selection fields)
         (multiple-value-bind (bytes timeline)
             (physical-follow-retained-segment reference identity projected segment)
           (funcall function bytes timeline fork)))
       (physical-promotion-retained-owner :primary)
       (physical-recovery-retained-directory) identity (getf reference :root-id)))))

(defun physical-source-lineage-segment (system-id source-timeline history segment &optional logical-start allow-ancestor)
  "Select a validated source segment under WAL exclusion.
The source root is bound to its own base, identity, control reference, projected
parent history and fixed fork; those need not equal the receiver's base or
manifest. Retained logical coverage runs from base to fork. A logical read before
base requires an eligible live file in the selected lineage. At the fork,
compare the live prefix with retained ancestry before returning those bytes.
ALLOW-ANCESTOR permits an eligible live ancestor for public slot coverage; the
private follow caller leaves it false."
  (unless (sb-thread:holding-mutex-p *wal-lock*)
    (error "historical source segment requires WAL exclusion"))
  (when (recovery-in-progress-p)
    (error "historical source cannot read as a primary during recovery"))
  (let* ((fields (multiple-value-list (wal-read-control-fields)))
         (reference (getf (seventh fields) :retained-reference))
         (origin (* segment +wal-segment-size+)))
    (if (or (null reference) (>= origin (getf reference :end))
            (< segment (floor (1- (getf reference :base)) +wal-segment-size+)))
        (physical-source-lineage-live-segment
         source-timeline segment history *wal-segment-namespace* allow-ancestor)
        (physical-source-call-with-retained-segment
         fields system-id source-timeline history segment
         (lambda (bytes timeline fork)
           (if (or (< fork (+ origin +wal-segment-size+))
                   (and logical-start (< logical-start (getf reference :base))))
               (multiple-value-bind (live child)
                   (physical-source-lineage-live-segment
                    source-timeline segment history *wal-segment-namespace* allow-ancestor)
                 (unless (and (<= (length bytes) (length live))
                              (equalp bytes (subseq live 0 (length bytes))))
                   (error "historical source child prefix differs from retained ancestry"))
                 (values (if (< fork (+ origin +wal-segment-size+))
                             live (subseq live 0 (length bytes)))
                         child))
               (values bytes timeline)))))))

(defun physical-follow-source-bounded-segment (pin segment logical-start history)
  "Read ancestry through the requested fork, which may precede the root fork.
Clip the root at that bound without requiring the latest child EOR.  If the
requested logical read starts before the root base, compare the live prefix through
the bound before using it.  An invalid present carrier is an error."
  (unless (sb-thread:holding-mutex-p *wal-lock*)
    (error "bounded source segment requires WAL exclusion"))
  (when (recovery-in-progress-p)
    (error "bounded source cannot read as a primary during recovery"))
  (let* ((fields (multiple-value-list (wal-read-control-fields)))
         (reference (getf (seventh fields) :retained-reference))
         (origin (* segment +wal-segment-size+))
         (end (physical-follow-pin-end-lsn pin))
         (source (physical-source-pin-timeline pin)))
    (labels ((live ()
               (physical-source-lineage-live-segment
                source segment history *wal-segment-namespace* t end))
             (clip (bytes)
               (subseq bytes 0 (min (length bytes) (max 0 (- end origin))))))
      (if (or (null reference) (>= origin (getf reference :end))
              (< segment (floor (1- (getf reference :base)) +wal-segment-size+)))
          (live)
          (physical-source-call-with-retained-segment
           fields (physical-source-pin-system-id pin) source history segment
           (lambda (bytes timeline fork)
             (unless (<= end fork)
               (error "bounded source endpoint exceeds its committed fork"))
             (if (and logical-start (< logical-start (getf reference :base)))
                 (multiple-value-bind (prefix carrier) (live)
                   (let ((required (clip bytes)))
                     (unless (and (<= (length required) (length prefix))
                                  (equalp required (subseq prefix 0 (length required))))
                       (error "bounded live prefix differs from retained ancestry")))
                   (values prefix carrier))
                 (values (clip bytes) timeline))))))))

(defun physical-follow-source-segment (pin segment &optional logical-start)
  "Read the selected lineage for a private follow pin.
Ordinary same-timeline and descendant pins require the current source when
live WAL is needed; a retained-timeline pin permits bounded ancestral WAL."
  (physical-follow-pin-check-source pin)
  (if (eq :retained-timeline (physical-follow-anchor-kind (physical-follow-pin-anchor pin)))
      (physical-follow-source-bounded-segment pin segment logical-start (physical-follow-pin-history pin))
      (physical-source-lineage-segment
       (physical-source-pin-system-id pin) (physical-source-pin-timeline pin)
       (physical-follow-pin-history pin) segment logical-start)))

(defun physical-follow-source-cached-segment (pin segment cursor)
  "Return one cached source prefix, refreshing when its selection changes.
The key binds PIN, segment, runtime and control identity, timeline, root and
whether CURSOR is before the retained base. At the old end, refresh if durable
WAL advanced; crossing the base changes the key."
  (let* ((fields (multiple-value-list (wal-read-control-fields)))
         (reference (getf (seventh fields) :retained-reference))
         (key (list pin segment *wal-insert-timeline* (catalog-system-identifier)
                    (fourth fields) (getf (seventh fields) :system-id) reference
                    (and reference (< cursor (getf reference :base)))))
         (cached (when *physical-follow-source-read-cache*
                   (car *physical-follow-source-read-cache*))))
    (if (and cached (equal key (first cached))
             (or (< cursor (+ (* segment +wal-segment-size+) (length (second cached))))
                 (= *wal-durable-lsn* (fourth cached))))
        (values (second cached) (third cached))
        (multiple-value-bind (bytes timeline)
            (physical-follow-source-segment pin segment cursor)
          (when *physical-follow-source-read-cache*
            (setf (car *physical-follow-source-read-cache*)
                  (list key bytes timeline *wal-durable-lsn*)))
          (values bytes timeline)))))

(defun physical-follow-source-read-next (pin cursor)
  "Read the next complete record from PIN's confirmed position through its endpoint.
Recheck source identity and ready state, lineage, rotation gaps and durability;
return the record, its bytes and the pin endpoint under WAL exclusion."
  (let ((end (physical-follow-pin-end-lsn pin)))
    (when (recovery-in-progress-p)
      (wal-invalid-input "historical sender cannot continue during recovery"))
    (physical-follow-pin-check-source pin)
    (unless (and (physical-follow-pin-ready-p pin)
                 (typep cursor '(unsigned-byte 64))
                 (<= (or (physical-source-pin-confirmed-lsn pin)
                         (physical-source-pin-consistent-lsn pin))
                     cursor end))
      (wal-invalid-input "historical source cursor is outside its ready pin"))
    (when (= cursor end)
      (return-from physical-follow-source-read-next (values nil nil end)))
    (let* ((history (physical-follow-pin-history pin))
           (segment (floor cursor +wal-segment-size+))
           (offset (mod cursor +wal-segment-size+))
           (bytes nil) (timeline nil))
      (multiple-value-setq (bytes timeline) (physical-follow-source-cached-segment pin segment cursor))
      (when (= offset (length bytes))
        (unless (plusp offset) (error "historical source rotation has an empty segment"))
        (incf segment)
        (setf offset 0)
        (multiple-value-setq (bytes timeline) (physical-follow-source-cached-segment pin segment cursor)))
      (let* ((record (wal-lineage-read-record bytes segment offset (length bytes)))
             (start (wal-record-start record)))
        (when (> start cursor) (wal-lineage-check-gap cursor record history))
        (unless (<= (wal-record-end record) end)
          (error "historical source record is beyond durable WAL"))
        (physical-retained-extent-check-record
         record cursor (timeline-at-point (1- cursor) history) history timeline)
        (values record (subseq bytes offset (+ offset (- (wal-record-end record) start)))
                end)))))

(defun physical-follow-source-check-ready-range (pin)
  "Scan a ready PIN's confirmed suffix through durable WAL under WAL ownership.
Startup uses this full check before listeners. Future follow admission must avoid
placing an unbounded scan in a writer critical section."
  (let ((cursor (physical-source-pin-confirmed-lsn pin))
        (end (physical-follow-pin-end-lsn pin))
        (*physical-follow-source-read-cache* (list nil)))
    (loop while (< cursor end)
          do (let ((record (physical-follow-source-read-next pin cursor)))
               (unless record (error "ready historical source lacks its durable suffix"))
               (setf cursor (wal-record-end record))))
    t))

(defun physical-promotion-retained-parent-selection (state store)
  "Select the replay parent and its digest from the receive history chain.
Use NIL for the base timeline.  A later selected target does not supply the
parent's digest.  The caller holds the receive-store mutex."
  (let* ((parent (physical-recovery-replay-timeline state))
         (text (if (= parent 1) "" (bytes->string (timeline-history-bytes parent))))
         (selection (unless (= parent (physical-store-timeline store))
                      (or (loop for item = (physical-store-selection store) then (getf item :previous)
                                while item when (eql parent (getf item :target)) return item)
                          (error "promotion parent is absent from receive history")))))
    (when (and selection (not (string= text (getf selection :history-text))))
      (error "promotion parent history differs from receive selection"))
    (values parent text (getf selection :digest))))

(defun physical-promotion-ensure-retained-directory (&optional parent)
  "Prepare the retained directory under PARENT's named root and held FD.
Use mkdirat and no-follow openat, check directory identity and device, and sync
both directory and root. The NIL path uses ordinary directory preparation.
Do not recurse through /proc FD aliases to sync ancestors: they are not PGDATA
parents. Retained ownership canonicalizes the directory after this operation."
  (if (null parent)
      (wal-ensure-directory-durable (physical-recovery-retained-directory))
      (progn
        (unless (and (consp parent) (pathnamep (car parent))
                     (uiop:absolute-pathname-p (car parent))
                     (uiop:directory-pathname-p (car parent))
                     (typep (cdr parent) 'fixnum) (not (minusp (cdr parent))))
          (error "promotion retained directory requires a named root and held descriptor"))
        (let ((root (cdr parent)) (name "pg_physical_retained") (fd nil))
          (physical-image-check-target (car parent) root)
          (when (and (not (zerop (physical-image-mkdirat root name #o700)))
                     (/= sb-posix:eexist (sb-alien:get-errno)))
            (error "cannot prepare promotion retained directory"))
          (sb-sys:without-interrupts
            (unwind-protect
                 (progn
                   (setf fd (physical-image-openat
                             root name (logior sb-posix:o-rdonly sb-posix:o-directory
                                               sb-posix:o-nofollow +postmaster-o-cloexec+) 0))
                   (when (minusp fd) (setf fd nil) (error "cannot open promotion retained directory"))
                   (physical-image-check-directory fd (sb-posix:stat-dev (sb-posix:fstat root)))
                   (unless (equal (physical-image-file-facts fd) (physical-image-file-facts root name))
                     (error "promotion retained directory changed"))
                   (sb-posix:fsync fd)
                   (sb-posix:fsync root)
                   (physical-image-check-target (car parent) root)
                   (unless (equal (physical-image-file-facts fd) (physical-image-file-facts root name))
                     (error "promotion retained directory changed after sync")))
              (when fd (sb-posix:close fd))))))))

(defun physical-promotion-retained-source (state metadata fork store &optional parent)
  "Check receive provenance and prepare any missing base overlap.
The caller holds the store mutex.  Check identity, archive path, floor and
digest, full source control and the proven prefix, then restore source ownership.
If the source root lacks overlap, capture the manifest-bound base WAL prefix;
missing or corrupt base bytes fail.  At the base, the source root may be absent.  Beyond
the base, an unrooted source requires reseeding.
The optional parent pair is forwarded for held-root directory preparation."
  (physical-store-check-retained-identity store)
  (physical-promotion-ensure-retained-directory parent)
  (let* ((identity (physical-store-retained-identity store))
         (expected (physical-store-control-snapshot store))
         (digest (getf metadata :prefix-digest))
         (root (physical-store-retained-root store))
         (history (physical-store-retained-history store)))
    (unless (and (equal identity
                        (list :system-id (getf state :system-id) :base-timeline (getf state :timeline)
                              :base (getf state :end) :manifest-digest (getf state :manifest-digest)))
                 (equal (physical-retained-root-directory (physical-store-retained-directory store))
                        (physical-retained-root-directory (physical-recovery-retained-directory)))
                 (= fork (physical-store-floor-lsn store))
                 (= digest (physical-store-floor-digest store))
                 (= (physical-store-written-lsn store) (physical-store-flushed-lsn store))
                 (or (= fork (physical-store-base-lsn store)) root)
                 (= digest (physical-store-prefix-digest-under-lock store fork)))
      (error "promotion lacks retained receive provenance at its applied fork; reseed required"))
    (physical-store-read-retained-control store expected)
    (let ((index (nth-value 1 (physical-store-check-retained-root store))))
      (values identity expected history
              (unless (getf index :base-overlap)
                (multiple-value-bind (overlap bytes) (physical-retained-overlap-capture state *pgdata*)
                  (physical-retained-overlap-encode overlap bytes)))))))

(defun physical-promotion-publish-retained-intent (state metadata fork make-pending &optional parent-root)
  "Publish a fork-bounded root and durable pending control under store ownership.
Hold the receive-store mutex through source validation, overlap capture, history
projection, control publication, full receive and pending control readback, and
pending owner handoff.  Keep the source owner.  At the base fork, the projected
root has protected overlap and the fixed seed but no extents.  An uncertain
control write retains its hold; the caller fences recovery on failure.
The optional parent pair is forwarded for held-root directory preparation."
  (let ((store *physical-receive-store*))
    (with-physical-store (store)
      (multiple-value-bind (identity source-control history overlap-image)
          (apply #'physical-promotion-retained-source state metadata fork store
                 (when parent-root (list parent-root)))
        (multiple-value-bind (parent text parent-digest)
            (physical-promotion-retained-parent-selection state store)
          (let ((expected nil) (pending nil))
            (physical-retained-project-history history identity parent text fork)
            (call-with-physical-retained-root-update
             (lambda (initial hold)
               (declare (ignore initial))
               (let* ((overlap (when overlap-image
                                 (physical-retained-root-stage-overlap hold parent text overlap-image)))
                      (root (physical-retained-root-project-prefix
                             hold (physical-store-retained-root store) history parent text parent-digest
                             fork (getf metadata :prefix-digest) :base-overlap overlap
                             :source-owner (physical-store-retained-owner store)))
                      (reference (list :root-id root :base-timeline (getf identity :base-timeline)
                                       :base (getf identity :base) :manifest-digest (getf identity :manifest-digest)
                                       :end fork :end-digest (getf metadata :prefix-digest))))
                 (physical-promotion-test-point :after-retained-intent-publication)
                 (multiple-value-bind (bytes selected) (funcall make-pending reference)
                   (setf expected (physical-recovery-decode-control bytes) pending selected)
                   (physical-recovery-persist-control-bytes bytes +db-in-archive-recovery+)
                   (physical-promotion-test-point :after-retained-intent-control))
                 root))
             (physical-promotion-retained-owner :pending) (physical-recovery-retained-directory)
             identity parent text nil
             :read-selected
             (lambda ()
               (physical-store-read-retained-control store source-control)
               (physical-promotion-pending-root-selection expected)))
            (physical-promotion-test-point :after-retained-intent-handoff)
            pending))))))
