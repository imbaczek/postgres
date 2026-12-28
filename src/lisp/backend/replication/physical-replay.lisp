;;;; Native standby redo; the base checkpoint remains the permanent restart floor.
(in-package #:pg)

(defvar *physical-replay-test-hook* nil)

(defun physical-recovery-scan-resource-fact (store start end seed state
                                             &key (fpw-seed nil fpw-seed-p)
                                               (logical-seed nil logical-seed-p)
                                               (checkpoint-seed nil checkpoint-seed-p)
                                               (next-xid-seed nil next-xid-seed-p))
  "Scan the retained prefix from START through END using private state, without redo.
A checkpoint may precede START; the caller must prove its stage and supply the
observed XID at START. Check bounds and seeds even for an empty range, and copy
known seeds before folding. A checkpoint ending at START can supply policy and
must agree with a known seed. Fold FPW and logical status even for resource-only
requests. Return FPW as the second value only when FPW-SEED was supplied; return
logical status as a third value only when LOGICAL-SEED was supplied, including
explicit NIL. Otherwise preserve the two-value interface."
  (unless (<= (physical-store-floor-lsn store) start end (physical-store-flushed-lsn store))
    (error "resource proof prefix is unavailable; take a fresh base backup"))
  (let ((timeline (physical-recovery-check-store-point store start)))
    (multiple-value-bind (checkpoint next stage-proven-p)
        (physical-recovery-scan-seeds
         state start checkpoint-seed checkpoint-seed-p next-xid-seed next-xid-seed-p)
      (let* ((fact (wal-copy-control-resource-fields seed))
             (fpw-fact (physical-fpw-copy-fact fpw-seed))
             (logical-fact (physical-logical-copy-fact logical-seed))
             (terminal start)
             (observed (or next 3))
             (*physical-receive-store* store)
             (*physical-recovery-state*
               (physical-recovery-scan-stage store start state checkpoint next
                                             :stage-proven-p stage-proven-p :timeline timeline))
             (*physical-history-reset-forks* nil)
             (removed (make-hash-table :test #'eql))
             (anchor-scope (physical-make-vacuum-anchor-scope store (lambda () (physical-recovery-resource-history store state))
                                                              (lambda () (getf state :timeline-policy))))
             (*wal-recovery-vacuum-anchor-reader* nil))
        (when fact
          (unless (<= (getf fact :resource-lsn) start)
            (error "resource seed is newer than its replay position"))
          (timeline-check-resource-origin fact (physical-recovery-resource-history store state)))
        (multiple-value-setq (fpw-fact logical-fact)
          (physical-recovery-scan-policy-seeds store state checkpoint start timeline fpw-fact logical-fact))
        (when (= start end)
          (return-from physical-recovery-scan-resource-fact
            (if logical-seed-p
                (values fact (when fpw-seed-p fpw-fact) logical-fact)
                (values fact (when fpw-seed-p fpw-fact)))))
        (unless (or stage-proven-p (= timeline (getf state :timeline)))
          (error "suffix scan lacks its child checkpoint and observed XID seeds"))
        (with-physical-replay-staging ()
          (block scan
            (physical-recovery-map-permitted-records
             store
             (lambda (record raw)
               (when (> (wal-record-end record) end)
                 (error "resource proof boundary is not a complete terminal"))
               (when (= (wal-record-type record) +wal-record-vacuum-pages+)
                 (setf *wal-recovery-vacuum-anchor-reader* (funcall anchor-scope record timeline)))
               (if (= (wal-record-type record) +wal-record-end-of-recovery+)
                   (setf timeline (physical-history-cross-eor
                                   store record raw terminal timeline (and stage-proven-p next)))
                   (setf observed (physical-history-observe-record
                                   record observed fpw-fact logical-fact (getf state :cluster-identity) removed)))
               (unless *wal-recovery-group-active*
                 (flet ((history () (physical-recovery-resource-history store state)))
                   (declare (dynamic-extent #'history))
                   (if (= (wal-record-type record) +wal-record-end-of-recovery+)
                       (multiple-value-setq (fpw-fact logical-fact)
                         (physical-replay-policy-facts-next fpw-fact logical-fact record timeline
                                                            (physical-replay-resolve-boundary-history
                                                             #'history record nil fpw-fact logical-fact nil)))
                       (multiple-value-setq (fact fpw-fact logical-fact)
                         (physical-replay-terminal-facts-next
                          fact fpw-fact logical-fact record timeline
                          (physical-replay-resolve-boundary-history
                           #'history record fact fpw-fact logical-fact t)))))
                 (when (= (wal-record-type record) +wal-record-checkpoint+)
                   (setf (getf *physical-recovery-state* :source-checkpoint)
                         (wal-checkpoint-record-snapshot record)))
                 (setf terminal (wal-record-end record))
                 (when (= terminal end)
                   (return-from scan
                     (if logical-seed-p
                         (values (wal-copy-control-resource-fields fact)
                                 (when fpw-seed-p (physical-fpw-copy-fact fpw-fact))
                                 (physical-logical-copy-fact logical-fact))
                         (values (wal-copy-control-resource-fields fact)
                                 (when fpw-seed-p (physical-fpw-copy-fact fpw-fact))))))))
             :start-lsn start :policy (getf state :timeline-policy))
            (error "resource proof did not reach its required boundary; take a fresh base backup")))))))

(defun physical-recovery-spool-directory ()
  (merge-pathnames "pg_physical_receive/" *pgdata*))

(defun physical-recovery-check-base-forks (manifest removed &optional reset-forks)
  "Require live base forks, allowing shrink only with an exact durable reset proof.
A reset proof permits a shorter existing file for that relation and fork; it
does not excuse a missing file or a different fork."
  (dolist (entry (getf manifest :files))
    (let ((name (first entry)))
      (when (uiop:string-prefix-p "base/" name)
        (let* ((node (parse-integer name :start 5 :junk-allowed t))
               (fork (if (string= (or (pathname-type name) "") "vm") :visibility :main)))
          (unless (gethash node removed)
            (let ((path (merge-pathnames name *pgdata*)))
              (unless (probe-file path)
                (error "still-live base relation fork is missing: ~a" name))
              (with-open-file (stream path :element-type '(unsigned-byte 8))
                (unless (or (>= (file-length stream) (second entry))
                            (and reset-forks (gethash (list node fork) reset-forks)))
                  (error "still-live base relation fork is truncated: ~a" name))))))))))

(defun physical-recovery-immutable-base-file-p (name)
  (or (member name '("PG_VERSION" "global/pg_control" "global/pg_wal_control") :test #'equal)
      (bootstrap-scram-path-p name)
      (uiop:string-prefix-p "pg_wal/" name)))

(defun physical-recovery-check-streaming-base (manifest control)
  "Validate unchanged provenance; changed relation/CLOG/catalog bytes require redo."
  (unless (and (<= (getf manifest :end) (getf control :applied))
               (<= (getf manifest :next-xid) (getf control :next-xid))
               (probe-file (clog-path))
               (probe-file (catalog-path))
               (not (probe-file (xid-wrap-marker-path))))
    (error "streaming recovery lost its required base metadata"))
  ;; These files are never changed by standby redo. Their checksums still bind
  ;; the original base, while mutable files are validated/repaired by redo.
  (let ((immutable (copy-list manifest)))
    (setf (getf immutable :files)
          (remove-if-not #'physical-recovery-immutable-base-file-p (getf manifest :files) :key #'first))
    (recovery-check-manifest-files immutable *pgdata*))
  (let ((catalog (load-catalog)))
    (unless (equal (catalog-cluster-identity catalog) (getf manifest :cluster-identity))
      (error "streaming catalog has a foreign identity")))
  (values))

(defun physical-recovery-check-live-files ()
  "Verify every mandatory file after redo. Backup inventory additionally
probes for optional visibility maps and sorts the file names for export."
  (dolist (node (catalog-physical-relfilenodes))
    (unless (probe-file (relation-file-path node))
      (error "replayed catalog references missing durable file base/~d" node)))
  (dolist (name (physical-bootstrap-cluster-inventory
                 (physical-manifest-checkpoint-start *physical-recovery-state*)))
    (unless (probe-file (merge-pathnames name *pgdata*))
      (error "replayed catalog references missing durable file ~a" name))))

(defun physical-recovery-reset-replay-history ()
  (setf *physical-replay-seen-relfilenodes* (make-hash-table :test #'eql))
  (dolist (entry (getf *physical-recovery-state* :files))
    (when (uiop:string-prefix-p "base/" (first entry))
      (setf (gethash (parse-integer (first entry) :start 5 :junk-allowed t)
                     *physical-replay-seen-relfilenodes*) t))))

(defun physical-recovery-reader-conflict-p ()
  "Call only after operation drain. Do not wait for idle transactions in the gate."
  (or (not (active-snapshots-empty-p))
      (some (lambda (backend)
              (member (backend-state backend) '(:in-progress :aborted)))
            (list-backends))))

(defun physical-recovery-save-progress (applied next-xid
                                        &key (replay-timeline (getf *physical-recovery-state* :replay-timeline
                                                                    (getf *physical-recovery-state* :timeline)))
                                          (resource-fact (getf *physical-recovery-state* :source-resource-fact))
                                          (fpw-fact (getf *physical-recovery-state* :source-fpw-fact))
                                          (logical-fact (getf *physical-recovery-state* :source-logical-fact)))
  "Publish the replay position and source facts together after redo is durable.
Copy the supplied facts into a candidate before delegation, then install the
returned state only after the control writer returns. The caller must fence an
ambiguous failure that may have advanced control on disk."
  (let ((candidate (copy-list *physical-recovery-state*)))
    (setf (getf candidate :replay-timeline) replay-timeline)
    (when (or resource-fact (getf candidate :source-resource-fact))
      (setf (getf candidate :source-resource-fact) (wal-copy-control-resource-fields resource-fact)))
    (when (or fpw-fact (getf candidate :source-fpw-fact))
      (setf (getf candidate :source-fpw-fact) (physical-fpw-copy-fact fpw-fact)))
    (when (or logical-fact (getf candidate :source-logical-fact))
      (setf (getf candidate :source-logical-fact) (physical-logical-copy-fact logical-fact)))
    (setf *physical-recovery-state* (physical-recovery-write-control candidate 2 applied next-xid))))

(defun physical-recovery-retained-directory ()
  "Return the recovery archive outside the receive spool."
  (merge-pathnames "pg_physical_retained/" *pgdata*))

(defun physical-recovery-retained-identity (&optional (state *physical-recovery-state*))
  "Build the receive inventory identity from verified recovery base state."
  (list :system-id (getf state :system-id) :base-timeline (getf state :timeline)
        :base (getf state :end) :manifest-digest (getf state :manifest-digest)))

(defun physical-recovery-open-receive-store (&key create on-open)
  ;; Forward ON-OPEN so the caller can capture the validated store before
  ;; the opener returns and take responsibility for its cleanup.
  (let ((directory (physical-recovery-spool-directory)))
    (when create
      (wal-ensure-directory-durable directory))
    (physical-store-open directory (getf *physical-recovery-state* :system-id)
                         (getf *physical-recovery-state* :timeline)
                         :create create :start-lsn (getf *physical-recovery-state* :end)
                         :retained-identity (physical-recovery-retained-identity)
                         :retained-directory (physical-recovery-retained-directory)
                         :on-open on-open)))

(defun physical-recovery-open-clog-redo ()
  ;; Open once when streaming starts. Keep the old stream if opening fails.
  (sb-thread:with-mutex (*clog-lock*)
    (let ((replacement nil) (installed nil) (previous *clog-stream*))
      (unwind-protect
           (sb-sys:without-interrupts
             (setf replacement (open (clog-path) :direction :io
                                                 :element-type '(unsigned-byte 8)
                                                 :if-exists :overwrite :if-does-not-exist :error))
             (when (< (file-length replacement) (gethash previous *clog-stream-extents* 0))
               (ereport "XX001" "transaction status file ~a is truncated" (clog-path)))
             (clog-install-stream-under-lock replacement)
             (setf installed t)
             (when previous (close previous)))
        (when (and replacement (not installed)) (close replacement)))))
  (values))

(defun physical-recovery-enable-streaming (&key (start-worker t))
  "Enter restartable native receive/replay, retaining all WAL from the base.
Direct control operation; does not promote, follow a network source or coordinate."
  (check-physical-recovery-worker-start)
  (unless (recovery-in-progress-p) (error "streaming requires a verified recovery base"))
  (when (plusp *live-operation-depth*) (error "streaming setup requires its own admission gate"))
  (sb-thread:with-mutex (*reload-run-lock*)
    (with-live-operation-quiescence
      (check-physical-recovery-worker-start)
      (when *swank-listener-enabled-p* (error "streaming setup requires Swank to be off"))
      (when (physical-recovery-reader-conflict-p) (return-from physical-recovery-enable-streaming :deferred))
      (unless *physical-receive-store*
        ;; A process may have stopped after spool creation but before phase 2.
        ;; Reuse only an empty, valid spool with this exact base and identity.
        (let ((existing (probe-file (merge-pathnames "receive.control"
                                                     (physical-recovery-spool-directory))))
              (store nil) (previous *clog-stream*) (success nil))
          (unwind-protect
               (progn
                 (physical-recovery-open-receive-store
                  :create (not existing) :on-open (lambda (opened) (setf store opened)))
                 (unless (= (physical-store-base-lsn store) (physical-store-flushed-lsn store)
                            (getf *physical-recovery-state* :end))
                   (error "unattached receive spool is not an empty base continuation"))
                 (physical-recovery-open-clog-redo)
                 (physical-recovery-save-progress *last-replay-lsn* *next-xid*)
                 (physical-recovery-reset-replay-history)
                 ;; Set the phase and store with interrupts deferred, then mark success.
                 ;; Worker startup follows this ownership transition.
                 (sb-sys:without-interrupts
                   (setf (getf *physical-recovery-state* :phase) 2
                         *physical-receive-store* store
                         success t)))
            ;; A changed CLOG stream fences recovery on failure.  Nested cleanup
            ;; still closes the captured store if closing that stream exits.
            (unless success
              (unwind-protect
                   (unless (eq previous *clog-stream*)
                     (setf *physical-recovery-failed-p* t)
                     (unwind-protect
                          (when *clog-stream* (close *clog-stream*))
                       (setf *clog-stream* nil)))
                (when store (physical-store-close store)))))))
      (when start-worker (physical-restartpoint-start-worker))
      (getf *physical-recovery-state* :phase))))

(defun physical-recovery-receive (start-lsn bytes)
  (check-physical-recovery-work)
  (when (getf *physical-recovery-state* :archive-plan)
    (error "cannot stream into targeted archive recovery"))
  (unless *physical-receive-store* (error "no native physical receiver spool"))
  (physical-store-input *physical-receive-store* start-lsn bytes))

(defun physical-recovery-flush ()
  (check-physical-recovery-work)
  (unless *physical-receive-store* (error "no native physical receiver spool"))
  (let ((flush (physical-store-flush *physical-receive-store*)))
    (setf (getf *physical-recovery-state* :receive-lsn) flush)
    flush))

(defun physical-recovery-initial-reservation (manifest)
  "Only after immutable base verification; old source formats do not prove coverage."
  (physical-recovery-checkpoint-reservation
   manifest
   (wal-read-checkpoint-record (physical-manifest-checkpoint-start manifest)
                               (getf manifest :end))
   (load-next-xid)))

(defun physical-replay-create-heap-forks (catalog)
  "Redo first appearances of parent and TOAST heap main forks at catalog terminals.
The TOAST heap is a separate relation, as is its index (see PostgreSQL's
catalog/toasting.c).  This catalog-driven replay creates heap forks only; it
must not synthesize an index or its contents.  PostgreSQL's catalog/storage.c
logs main-fork creation separately; here catalog history supplies the heap's
first-appearance evidence, including for an empty heap with no page WAL.

During streaming replay a missing previously seen heap is an error, not a new
empty fork.  Full restart resets seen history to the base inventory and replays
retained catalog/page WAL from the base; missing seen forks are tolerated during
that reconstruction, and the final live-file check must still reject any missing
referenced fork."
  (unless *physical-replay-seen-relfilenodes* (error "missing physical replay relation history"))
  (labels ((replay-heap (relfilenode)
             (let ((seen (gethash relfilenode *physical-replay-seen-relfilenodes*)))
               (unless (probe-file (relation-file-path relfilenode))
                 (cond ((not seen) (smgr-create relfilenode :redo t))
                       ((not *physical-replay-restarting-p*)
                        (error "previously replayed heap storage is missing: ~d" relfilenode))))
               (setf (gethash relfilenode *physical-replay-seen-relfilenodes*) t))))
    (maphash
     (lambda (name database)
       (declare (ignore name))
       (maphash
        (lambda (name table)
          (declare (ignore name))
          (when (pg-class-relfilenode table)
            (replay-heap (pg-class-relfilenode table)))
          (let ((toast (pg-class-toast table)))
            (when toast (replay-heap (pg-toast-relfilenode toast)))))
        (database-tables database)))
     (catalog-databases catalog))))

;;; Publish the terminal's source membership together with actual next XID and
;;; replay LSN under the XID lock, after data and control progress are durable.
;;; Copy membership so the prospective replay state remains independently owned.

(defun physical-replay-fact-arguments (resource-fact fpw-fact
                                       &optional (logical-fact (getf *physical-recovery-state* :source-logical-fact)))
  "Build fact keywords for progress publication, borrowing the supplied values.
Omit an unknown fact when no prior fact exists; pass NIL to clear a prior fact.
The progress save copies facts at the publication boundary."
  (append (when (or resource-fact (getf *physical-recovery-state* :source-resource-fact))
            (list :resource-fact resource-fact))
          (when (or fpw-fact (getf *physical-recovery-state* :source-fpw-fact))
            (list :fpw-fact fpw-fact))
          (when (or logical-fact (getf *physical-recovery-state* :source-logical-fact))
            (list :logical-fact logical-fact))))

(defconstant +physical-replay-catalog-evidence-limit+ 1024)

(defstruct physical-replay-catalog-evidence
  (next 0)
  (entries (make-array +physical-replay-catalog-evidence-limit+ :initial-element nil)))

(defun physical-replay-note-catalog-evidence (record)
  "Record a durable running-transaction terminal under the XID lock."
  (let ((type (wal-record-type record)))
    (cond
      ((or (= type +wal-record-end-of-recovery+) (= type +wal-record-clog-reset+))
       (remf *physical-recovery-state* :catalog-evidence))
      ((= type +wal-record-running-xacts+)
       (let ((xmin (running-xacts-catalog-xmin (wal-running-xacts-record-info record))))
         (when xmin
           (let* ((history (or (getf *physical-recovery-state* :catalog-evidence)
                               (setf (getf *physical-recovery-state* :catalog-evidence)
                                     (make-physical-replay-catalog-evidence))))
                  (next (physical-replay-catalog-evidence-next history)))
             (setf (aref (physical-replay-catalog-evidence-entries history) next)
                   (list (wal-record-end record) xmin
                         (getf *physical-recovery-state* :replay-timeline))
                   (physical-replay-catalog-evidence-next history)
                   (mod (1+ next) +physical-replay-catalog-evidence-limit+)))))))))

(defun physical-replay-catalog-evidence-at (target)
  "Return the newest retained running-transaction terminal at or below TARGET."
  (sb-thread:with-mutex (*xid-lock*)
    (let ((history (getf *physical-recovery-state* :catalog-evidence)))
      (when history
        (loop with entries = (physical-replay-catalog-evidence-entries history)
              with next = (physical-replay-catalog-evidence-next history)
              for distance from 1 to +physical-replay-catalog-evidence-limit+
              for item = (aref entries (mod (- next distance) +physical-replay-catalog-evidence-limit+))
              while item
              when (<= (first item) target) return item)))))

(defun physical-replay-publish-progress (record next-xid reservation source-xids &key replay-timeline
                                                                                   (resource-fact (getf *physical-recovery-state* :source-resource-fact))
                                                                                   (fpw-fact (getf *physical-recovery-state* :source-fpw-fact))
                                                                                   (logical-fact (getf *physical-recovery-state* :source-logical-fact)))
  "Make redo durable before publishing the applied terminal and source facts.
Source allocation capacity stays separate from the observed next XID.
Updating source membership does not change existing snapshots."
  (smgr-fsync-all)
  (clog-fsync)
  (fsync-directory (merge-pathnames "base/" *pgdata*))
  (fsync-directory (merge-pathnames "global/" *pgdata*))
  (apply #'physical-recovery-save-progress (wal-record-end record) next-xid
         (append (when replay-timeline (list :replay-timeline replay-timeline))
                 (physical-replay-fact-arguments resource-fact fpw-fact logical-fact)))
  (sb-thread:with-mutex (*xid-lock*)
    (physical-replay-note-catalog-evidence record)
    (setf (getf *physical-recovery-state* :source-xids) (copy-tree source-xids)
          (getf *physical-recovery-state* :source-reservation) (copy-list reservation)
          *next-xid* next-xid *xid-batch-end* next-xid
          *last-replay-lsn* (wal-record-end record))
    (multiple-value-bind (kind xid timestamp) (wal-record-outcome record)
      (declare (ignore xid))
      (when (member kind '(:commit :abort))
        (setf *last-replay-xact-timestamp* timestamp)
        (let ((maximum (getf *physical-recovery-state* :outcome-max-time)))
          (when maximum
            (setf (getf *physical-recovery-state* :outcome-max-time) (max maximum timestamp))))))
    (when (= (wal-record-type record) +wal-record-checkpoint+)
      (setf (getf *physical-recovery-state* :source-checkpoint)
            (wal-checkpoint-record-snapshot record)))))

(defun physical-replay-publish-terminal (record next-xid reservation source-xids
                                         &key (resource-fact (getf *physical-recovery-state* :source-resource-fact))
                                           (fpw-fact (getf *physical-recovery-state* :source-fpw-fact))
                                           (logical-fact (getf *physical-recovery-state* :source-logical-fact)))
  "Durably finish pages/CLOG/catalog before publishing an applied terminal.
Check resource limits after the durable terminal and its fact are published."
  (when *physical-replay-test-hook*
    (funcall *physical-replay-test-hook* :after-redo record))
  (let ((catalog (load-catalog)))
    (unless (equal (catalog-cluster-identity catalog)
                   (getf *physical-recovery-state* :cluster-identity))
      (error "replayed catalog lost the source cluster identity"))
    (when (wal-catalog-terminal-type-p (wal-record-type record))
      (physical-replay-create-heap-forks catalog)
      (let ((*catalog* catalog))
        (dolist (node (catalog-physical-relfilenodes))
          (setf (gethash node *physical-replay-seen-relfilenodes*) t))))
    (unless *physical-replay-restarting-p*
      (let ((*catalog* catalog)) (physical-recovery-check-live-files)))
    (apply #'physical-replay-publish-progress record next-xid reservation source-xids
           (physical-replay-fact-arguments resource-fact fpw-fact logical-fact))
    (setf *catalog* catalog)
    ;; Idle standby connections survive the closed replay admission gate.
    (when (wal-catalog-terminal-type-p (wal-record-type record))
      (incf *catalog-durable-generation*))
    (catalog-refresh-oldest-relfrozenxid)
    (wal-clear-page-cache))
  (when *physical-replay-test-hook*
    (funcall *physical-replay-test-hook* :after-progress record))
  (physical-recovery-note-resource-limits))

(declaim (ftype function physical-replay-selected-eor physical-replay-check-child-initialization))

(defun physical-recovery-check-resource-readiness ()
  "Before admitting a recovered standby, check the required frontier and capacity.
Hot standby rejects unknown or insufficient source facts; disabling it skips the
capacity comparison after the frontier has been reconstructed."
  (unless (resource-parameters-valid-p *installed-resource-parameters*)
    (error "resource capacity was not installed before recovery admission"))
  (physical-recovery-control-frontier *physical-recovery-state* *last-replay-lsn*)
  (when (< *last-replay-lsn* (getf *physical-recovery-state* :required-applied 0))
    (error "resource admission has not reached required recovery"))
  (multiple-value-bind (decision shortfalls)
      (resource-recovery-admission *installed-resource-parameters*
                                   (getf *physical-recovery-state* :source-resource-fact)
                                   *enable-hot-standby*)
    (case decision
      (:unknown
       (ereport "22023" "hot standby requires known source resource parameters"
                :hint "Use a backup with resource metadata or recover with hot_standby=off."))
      (:insufficient
       (ereport "22023" "recovery aborted because of insufficient parameter settings"
                :detail (format nil "~{~a~^; ~}" shortfalls)
                :hint "Restart the server after making the necessary configuration changes.")))
    decision))

(defun wal-report-installed-resource-capacity ()
  "Report installed capacity before declaring the primary ready.
Initialize primary control metadata first if it is absent."
  (unless (resource-parameters-valid-p *installed-resource-parameters*)
    (error "resource capacity was not installed before primary readiness"))
  (unless *wal-control-metadata* (wal-set-primary-state +db-in-crash-recovery+))
  (wal-report-resource-parameters *installed-resource-parameters*))

(defun physical-recovery-note-resource-limits ()
  "After publishing a replay terminal, save the first insufficient fact and pause.
Cold restart replay defers this check to startup admission."
  (when (and *installed-resource-parameters* *enable-hot-standby*
             (not *physical-replay-restarting-p*))
    (multiple-value-bind (decision shortfalls)
        (resource-recovery-admission *installed-resource-parameters*
                                     (getf *physical-recovery-state* :source-resource-fact) t)
      (sb-thread:with-mutex (*physical-replay-pause-lock*)
        (when (eq decision :insufficient)
          (unless *physical-resource-pause*
            (setf *physical-resource-pause*
                  (list :fact (copy-tree (getf *physical-recovery-state* :source-resource-fact))
                        :shortfalls (copy-tree shortfalls) :resume-requested nil))))
        (when *physical-resource-pause* :resource-paused)))))

(defun physical-make-vacuum-anchor-reader (store timeline history limit-function
                                           &optional (policy (getf *physical-recovery-state* :timeline-policy)))
  "Read compact predecessors inside the replay owner's already validated receive store.
The caller holds the store mutex through the outer replay traversal."
  (let* ((floor (physical-store-floor-lsn store))
         (selection (physical-store-selection store))
         (reader
           (wal-make-completed-page-anchor-reader
            (lambda (visitor batch-start)
              (block anchor-scan
                (physical-store-validate-prefix
                 store
                 :on-record (lambda (record raw)
                              (declare (ignore raw))
                              (when (>= (wal-record-start record) batch-start)
                                (when (> (wal-record-end record) (funcall limit-function))
                                  (return-from anchor-scan nil))
                                (unless (eq :permitted
                                            (physical-recovery-policy-record-disposition store record policy))
                                  (error "vacuum WAL predecessor crosses physical replay policy"))
                                (physical-policy-check-record-owner
                                 (wal-record-start record) (wal-record-end record) timeline history)
                                (when (eq :stop (funcall visitor record))
                                  (return-from anchor-scan nil)))))))
            :read-exact-record
            (lambda (start end crc buffer)
              (physical-policy-check-record-owner start end timeline history)
              (with-open-file (stream (physical-store-segment-path
                                       store (floor start +wal-segment-size+) timeline)
                                      :element-type '(unsigned-byte 8))
                (wal-read-primary-page-receipt stream start end crc buffer)))
            :replay-limit limit-function)))
    (lambda (batch-start start end node fork block)
      (unless (and (eq store *physical-receive-store*)
                   (= floor (physical-store-floor-lsn store))
                   (eq selection (physical-store-selection store))
                   (= timeline (physical-recovery-replay-timeline))
                   (<= floor batch-start)
                   (< batch-start start end)
                   (<= end (funcall limit-function) (physical-store-flushed-lsn store)))
        (error "vacuum WAL predecessor is outside authorized physical replay"))
      (funcall reader batch-start start end node fork block))))

(defun physical-replay-from (start-lsn)
  "Called only before listeners or under operation quiescence, with no old readers.
Stop before the next record when a published terminal causes a resource pause."
  (physical-recovery-control-frontier *physical-recovery-state* start-lsn)
  (with-physical-replay-staging ()
    (let* ((next-xid *next-xid*)
           (resource-fact (wal-copy-control-resource-fields (getf *physical-recovery-state* :source-resource-fact)))
           (fpw-fact (physical-fpw-copy-fact (getf *physical-recovery-state* :source-fpw-fact)))
           (logical-fact (physical-logical-copy-fact (getf *physical-recovery-state* :source-logical-fact)))
           (resource-history (lambda ()
                               (physical-recovery-resource-history
                                *physical-receive-store* *physical-recovery-state*)))
           (source-xids (copy-tree (getf *physical-recovery-state* :source-xids)))
           (reservation (copy-list (getf *physical-recovery-state* :source-reservation)))
           (anchor-scope (physical-make-vacuum-anchor-scope *physical-receive-store* resource-history
                                                            (lambda () (getf *physical-recovery-state* :timeline-policy))))
           (*wal-recovery-vacuum-anchor-reader* nil))
      (when (or fpw-fact logical-fact)
        (physical-replay-check-policy-seeds
         fpw-fact logical-fact (funcall resource-history) start-lsn (physical-recovery-replay-timeline)))
      (physical-recovery-note-policy-exhaustion
       (physical-recovery-map-permitted-records
        *physical-receive-store*
        (lambda (record raw)
          (when *physical-resource-pause*
            (return-from physical-replay-from :resource-paused))
          (when *physical-replay-test-hook*
            (funcall *physical-replay-test-hook* :before-record record))
          (if (= (wal-record-type record) +wal-record-end-of-recovery+)
              (multiple-value-setq (reservation source-xids fpw-fact logical-fact)
                (apply #'physical-replay-selected-eor record raw next-xid reservation source-xids
                       (append (when fpw-fact (list :fpw-fact fpw-fact))
                               (when logical-fact (list :logical-fact logical-fact)))))
              (progn
                (multiple-value-setq (next-xid reservation source-xids)
                  (physical-replay-observe-source-record
                   record next-xid reservation source-xids fpw-fact logical-fact))
                (multiple-value-bind (candidate fpw-candidate logical-candidate)
                    (when (wal-terminal-record-type-p (wal-record-type record))
                      (pg.physical-replay-facts:physical-replay-terminal-facts-next
                       resource-fact fpw-fact logical-fact record
                       (physical-recovery-replay-timeline)
                       (physical-replay-resolve-boundary-history
                        resource-history record resource-fact fpw-fact logical-fact t)))
                  (when (= (wal-record-type record) +wal-record-vacuum-pages+)
                    (setf *wal-recovery-vacuum-anchor-reader* (funcall anchor-scope record (physical-recovery-replay-timeline))))
                  (when (= (wal-record-type record) +wal-record-checkpoint+)
                    (wal-next-outcome-time (getf *physical-recovery-state* :outcome-max-time) record))
                  (wal-replay-record record)
                  (unless *wal-recovery-group-active*
                    (setf resource-fact candidate fpw-fact fpw-candidate logical-fact logical-candidate)
                    (apply #'physical-replay-publish-terminal record next-xid reservation source-xids
                           (physical-replay-fact-arguments resource-fact fpw-fact logical-fact)))))))
        :start-lsn start-lsn) *physical-receive-store*)))
  (if *physical-resource-pause* :resource-paused *last-replay-lsn*))

(declaim (ftype function physical-promotion-request-from-sql))

(defun physical-replay-pause-command (name)
  "Apply replay pause commands under the pause lock.
Resolve resource shutdown or target promotion after releasing the pause lock."
  (with-live-operation
    (check-recovery-available)
    (when (member name '("pg_wal_replay_pause" "pg_wal_replay_resume") :test #'string=)
      (check-physical-recovery-work))
    (unless (recovery-in-progress-p) (ereport "55000" "recovery is not in progress"))
    (let ((shutdown nil) (promote nil))
      (prog1
          (sb-thread:with-mutex (*physical-replay-pause-lock*)
            (when (and *physical-promotion-stopping-p*
                       (member name '("pg_wal_replay_pause" "pg_wal_replay_resume") :test #'string=))
              (ereport "55000" "standby promotion is ongoing"
                       :hint (format nil "~a() cannot be executed after promotion is triggered." name)))
            (cond
              ((string= name "pg_wal_replay_pause") (setf *physical-replay-paused-p* t) "")
              ((string= name "pg_wal_replay_resume")
               (cond
                 (*physical-resource-pause*
                  (setf *physical-replay-paused-p* nil
                        (getf *physical-resource-pause* :resume-requested) t shutdown t))
                 ((getf *physical-recovery-state* :archive-plan)
                  (setf promote t))
                 (t (setf *physical-replay-paused-p* nil)))
               "")
              ((string= name "pg_is_wal_replay_paused")
               (not (null (or *physical-replay-paused-p* *physical-resource-pause*))))
              ((string= name "pg_get_wal_replay_pause_state")
               (if (or *physical-replay-paused-p* *physical-resource-pause*) "paused" "not paused"))
              (t (error "unknown replay control function: ~a" name))))
        (when shutdown (request-fast-shutdown))
        (when promote (physical-promotion-request-from-sql))))))

(defun physical-recovery-replay-core ()
  "Replay complete durable batches while owning a closed admission gate.
Require no old reader transactions or Swank listener. The public replay command
checks pause first; promotion clears pause before calling this core. CLOG is
already writable; fence any error or nonlocal exit once replay starts."
  (unless (and (zerop *live-operation-depth*)
               (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
               (not *live-operation-drain-open*) (not *swank-listener-enabled-p*)
               (not (physical-recovery-reader-conflict-p)))
    (error "native replay requires owned quiescence without readers"))
  (check-physical-recovery-work)
  (unless *physical-receive-store* (error "no native physical receiver spool"))
  (let ((finished nil))
    (unwind-protect
         (progn
           (unless (and *clog-stream* (output-stream-p *clog-stream*))
             (error "recovery CLOG is not open for replay"))
           (prog1 (physical-replay-from *last-replay-lsn*) (setf finished t)))
      (unless finished (setf *physical-recovery-failed-p* t)))))

(declaim (ftype function physical-replay-with-readers))

(defun physical-recovery-replay ()
  "Apply durable batches under closed admission, deferring an unsafe reader prefix.
A resource pause remains in effect independently of a user-requested pause."
  (check-physical-recovery-work)
  (unless *physical-receive-store* (error "no native physical receiver spool"))
  (when (plusp *live-operation-depth*) (error "replay requires its own admission gate"))
  (sb-thread:with-mutex (*reload-run-lock*)
    (with-live-operation-quiescence
      (check-physical-recovery-work)
      (when *swank-listener-enabled-p* (error "native replay requires Swank to be off"))
      (sb-thread:with-mutex (*physical-replay-pause-lock*)
        (when *physical-resource-pause*
          (return-from physical-recovery-replay :resource-paused))
        (when *physical-replay-paused-p*
          (return-from physical-recovery-replay :paused)))
      (if (physical-recovery-reader-conflict-p)
          (physical-replay-with-readers)
          (physical-recovery-replay-core)))))
