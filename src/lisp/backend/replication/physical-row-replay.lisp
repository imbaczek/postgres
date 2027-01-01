;; physical-row-replay.lisp
;;
;; Apply certified row WAL between statements while admission is closed.
;; Incomplete snapshots impose strict XID cutoffs; covered snapshots keep their
;; source exclusion sets. Storage and reader registrations remain in place.
;; Maintenance/catalog batches wait; invalid covered commits fence recovery.

(in-package #:pg)

(defun physical-row-replay-reader-horizon ()
  "Return the maximum xmax of incomplete snapshots and the covered snapshots.

Only incomplete snapshots impose a contributor cutoff.  The covered list is
used to check commits against each snapshot's acquisition boundary.
Zero is valid when every registered snapshot is covered."
  (sb-thread:with-mutex (*snapshot-count-lock*)
    (let ((horizon 0) (registered 0) (covered nil))
      (maphash (lambda (snapshot present)
                 (when present
                   (incf registered)
                   (if (snapshot-source-xids-complete-p snapshot)
                       (push snapshot covered)
                       (setf horizon (max horizon (snapshot-xmax snapshot))))))
               *active-snapshot-set*)
      (when (and (plusp *active-snapshots*) (zerop registered))
        (error "active recovery snapshots lack visibility information"))
      (values horizon (nreverse covered)))))

(defun physical-row-replay-allowed-p (record horizon)
  ;; Parameter, FPW and logical-status changes carry no row images.
  ;; Their payloads are checked at the terminal.
  ;; Stop at the first record outside the certified row replay prefix.
  ;; Empty allocation-reservation batches are allowed; the decoder validates
  ;; that they have the required empty shape.
  (let ((type (wal-record-type record)) (xid (wal-record-xid record)))
    (cond
      ((= type +wal-record-commit+)
       (and (typep xid '(integer 3 18446744073709551615))
            (>= (xid32-of xid) 3) (>= xid horizon)))
      ((= type +wal-record-checkpoint+) (eql xid 0))
      (t (member type (list +wal-record-batch-start+ +wal-record-pages+ +wal-record-heap-claims+ +wal-record-page-inserts+
                            +wal-record-logical-changes+ +wal-record-xid-reservation+
                            +wal-record-running-xacts+ +wal-record-parameter-change+
                            +wal-record-abort+ +wal-record-restore-point+
                            +wal-record-full-page-writes-change+ +wal-record-logical-decoding-status-change+))))))

(defun physical-row-replay-check-covered-commit (record snapshots)
  "Check a source COMMIT against each covered snapshot before applying images.

Its XID must be at or above the snapshot's xmax or be in its immutable XIP.
A violation is an error; the outer replay path fences recovery."
  (when (= (wal-record-type record) +wal-record-commit+)
    (let ((xid (wal-record-xid record)))
      (dolist (snapshot snapshots)
        (unless (and (snapshot-source-xids-complete-p snapshot)
                     (or (>= xid (snapshot-xmax snapshot))
                         (member xid (snapshot-xip snapshot) :test #'=)))
          (error "source COMMIT ~d at LSN ~d violates retained snapshot coverage (xmax ~d)"
                 xid (wal-record-end record) (snapshot-xmax snapshot))))))
  (values))

(defun physical-row-replay-images-allowed-p (images horizon)
  ;; Unknown, maintenance and contributor-free images cannot pass a reader.
  ;; The horizon comes from incomplete snapshots only.  An old aborted page
  ;; contributor may be below a covered snapshot's xmax and absent from XIP;
  ;; recovery can see an incomplete transaction at the end of WAL.
  (every (lambda (image)
           (let ((xids (wal-page-image-xids image)))
             (and (eq :row (wal-page-image-provenance image)) xids
                  (every (lambda (xid)
                           (and (typep xid '(integer 3 18446744073709551615))
                                (>= (xid32-of xid) 3) (>= xid horizon)))
                         xids))))
         images))

(defun physical-row-replay-file-blocks (node fork)
  ;; Check the regular fork before extension. An absent visibility fork starts
  ;; at zero blocks; a missing main fork is an error.
  (handler-case
      (multiple-value-bind (stream size)
          (open-bounded-regular-file (relation-file-path node fork) (* +blcksz+ (ash 1 32)))
        (unwind-protect
             (progn
               (unless (zerop (mod size +blcksz+)) (error "unaligned row replay relation"))
               (/ size +blcksz+))
          (close stream)))
    (sb-posix:syscall-error (condition)
      (if (and (eq fork :visibility) (= sb-posix:enoent (sb-posix:syscall-errno condition)))
          0
          (error condition)))))

(defun physical-row-replay-check-image (image nodes sizes seen)
  "Require a known relation, a contiguous fork and a unique page in the batch.
Main sizes use the positive node number as key. A visibility key is a list,
so even a VM-first visit can cache the required main file check."
  (declare (type (simple-array (unsigned-byte 32) (*)) nodes))
  (let* ((node (wal-page-image-relfilenode image))
         (fork (wal-page-image-fork image))
         (block (wal-page-image-block image))
         (key (if (eq fork :main) node (list node fork)))
         (page (cons key block)))
    (unless (and (typep node '(integer 1 4294967295)) (member fork '(:main :visibility))
                 (typep block '(unsigned-byte 32)) (not (gethash page seen)))
      (error "unknown or duplicate row replay page"))
    (setf (gethash page seen) t)
    (unless (gethash node sizes)
      (unless (find node nodes :test #'eql) (error "unknown row replay relation"))
      (setf (gethash node sizes) (physical-row-replay-file-blocks node :main)))
    (let ((size (or (gethash key sizes) (physical-row-replay-file-blocks node fork))))
      (when (> block size) (error "row replay page skips a relation block"))
      (setf (gethash key sizes) (max size (1+ block))))))

(defun physical-row-replay-preflight-with-map (map-images)
  "Check a whole ordered batch using state shared across all record visits."
  (let ((nodes (catalog-relfilenode-search-vector *catalog*))
        (sizes (make-hash-table :test #'equal))
        (seen (make-hash-table :test #'equal)))
    (funcall map-images
             (lambda (images)
               (dolist (image images)
                 (physical-row-replay-check-image image nodes sizes seen)))))
  (values))

(defun physical-row-replay-preflight-images (images)
  (physical-row-replay-preflight-with-map (lambda (visit) (funcall visit images))))

(defun physical-row-replay-spool-allowed-p (horizon)
  (let ((allowed t))
    (wal-recovery-map-page-spool
     (lambda (images)
       (unless (physical-row-replay-images-allowed-p images horizon)
         (setf allowed nil))))
    allowed))

;;; The reader-safe replay path uses the same durable terminal publication as
;;; full replay; prospective per-record membership is not visible before it.

(defun physical-row-replay-publish-terminal (record next-xid reservation source-xids
                                             &key (resource-fact (getf *physical-recovery-state* :source-resource-fact))
                                               (fpw-fact (getf *physical-recovery-state* :source-fpw-fact))
                                               (logical-fact (getf *physical-recovery-state* :source-logical-fact)))
  "Publish source facts with the applied terminal after redo is durable."
  ;; Check the published resource fact before replaying the next record.
  ;; Publish progress only after redo; restart can repeat an unpublished batch.
  (when *physical-replay-test-hook*
    (funcall *physical-replay-test-hook* :after-redo record))
  (apply #'physical-replay-publish-progress record next-xid reservation source-xids
         (physical-replay-fact-arguments resource-fact fpw-fact logical-fact))
  (wal-clear-page-cache)
  (when *physical-replay-test-hook*
    (funcall *physical-replay-test-hook* :after-progress record))
  (physical-recovery-note-resource-limits))

(defun physical-deferred-catalog-fence ()
  "Keep a DROP closed to startup while other snapshots still defer replay.
The fence is transient. Promotion, a new branch or replay progress invalidates it."
  (let ((fence (getf *physical-recovery-state* :deferred-catalog)))
    (when (and fence *physical-receive-store*
               (physical-recovery-policy-fence-current-p
                fence *physical-receive-store* (getf *physical-recovery-state* :timeline-policy)))
      fence)))

(defun physical-row-replay-probe-catalog-p (record)
  "Inspect the first deferred catalog only once. The initdb databases cannot be dropped."
  (and (or (wal-record-catalog-outcome-p record)
           (= (wal-record-type record) +wal-record-catalog-chunk+))
       *catalog* (> (hash-table-count (catalog-databases *catalog*)) 3)
       (not (physical-deferred-catalog-fence))))

(defun physical-row-replay-check-database-conflict (record)
  "Inspect a standalone catalog commit before deferring to a reader.
DROP DATABASE cannot be transactional. Decode the staged WAL batch, including
any catalog chunks, without installing pages, changing the catalog or advancing
replay. Backend cleanup runs only when admission reopens. The next replay
attempt must still acquire quiescence and check every remaining snapshot."
  (wal-note-recovery-batch-record record)
  (let* ((payload (wal-recovery-decode-terminal record))
         (bytes (nth-value 1 (wal-decode-catalog-payload payload :borrow-image-p t)))
         (image (physical-history-read-catalog bytes)))
    (unless (equal (getf image :cluster-identity) (catalog-cluster-identity *catalog*))
      (error "deferred catalog has a foreign identity"))
    (let ((removed (when (< (length (getf image :databases)) (hash-table-count (catalog-databases *catalog*)))
                     (physical-disconnect-dropped-databases *catalog* (catalog-from-sexp image)))))
      (setf (getf *physical-recovery-state* :deferred-catalog)
            (physical-recovery-policy-fence *physical-receive-store* :dropped-database removed))))
  :deferred)

(defun physical-row-replay-prefix (horizon &optional covered)
  ;; Publish each safe terminal in order, and defer at the first unsafe batch.
  ;; Coverage checks do not replace provenance, storage or quiescence barriers.
  ;; Ordinary DML preserves heap and index versions, including during splits.
  ;; C insertion-time index pruning is not implemented; adding it requires
  ;; revisiting row certification and conflicts.
  (with-physical-replay-staging ()
    (let* ((next-xid *next-xid*)
           (resource-fact (copy-tree (getf *physical-recovery-state* :source-resource-fact)))
           (fpw-fact (physical-fpw-copy-fact (getf *physical-recovery-state* :source-fpw-fact)))
           (logical-fact (physical-logical-copy-fact (getf *physical-recovery-state* :source-logical-fact)))
           (history (lambda () (physical-recovery-resource-history
                                *physical-receive-store* *physical-recovery-state*)))
           (anchor-scope (physical-make-page-anchor-scope *physical-receive-store* history
                                                          (lambda () (getf *physical-recovery-state* :timeline-policy))))
           (*wal-recovery-page-anchor-reader* nil)
           (source-xids (copy-tree (getf *physical-recovery-state* :source-xids)))
           (reservation (copy-list (getf *physical-recovery-state* :source-reservation))))
      (when (or fpw-fact logical-fact)
        (physical-replay-check-policy-seeds
         fpw-fact logical-fact (funcall history) *last-replay-lsn* (physical-recovery-replay-timeline)))
      (physical-recovery-note-policy-exhaustion
       (physical-recovery-map-permitted-records
        *physical-receive-store*
        (lambda (record raw)
          (declare (ignore raw))
          (when *physical-resource-pause*
            (return-from physical-row-replay-prefix :resource-paused))
          (unless (or (physical-row-replay-allowed-p record horizon)
                      (physical-row-replay-probe-catalog-p record))
            (return-from physical-row-replay-prefix :deferred))
          (when (wal-compact-page-record-p record)
            (setf *wal-recovery-page-anchor-reader* (funcall anchor-scope record (physical-recovery-replay-timeline))))
          (when *physical-replay-test-hook*
            (funcall *physical-replay-test-hook* :before-record record))
          (multiple-value-setq (next-xid reservation source-xids)
            (physical-replay-observe-source-record
             record next-xid reservation source-xids fpw-fact logical-fact))
          ;; Chunks can enter the private spool. No catalog terminal may
          ;; enter the row apply path, even if it freed the last reader.
          (when (wal-record-catalog-outcome-p record)
            (return-from physical-row-replay-prefix
              (physical-row-replay-check-database-conflict record)))
          (if (wal-terminal-record-type-p (wal-record-type record))
              (sb-thread:with-mutex (*wal-lock*)
                (physical-row-replay-check-covered-commit record covered)
                (when *wal-recovery-page-spool*
                  (logical-spool-seal *wal-recovery-page-spool*))
                (unless (physical-row-replay-spool-allowed-p horizon)
                  (return-from physical-row-replay-prefix :deferred))
                (physical-row-replay-preflight-with-map #'wal-recovery-map-page-spool)
                (multiple-value-bind (candidate fpw-candidate logical-candidate)
                    (pg.physical-replay-facts:physical-replay-terminal-facts-next
                     resource-fact fpw-fact logical-fact record
                     (physical-recovery-replay-timeline)
                     (physical-replay-resolve-boundary-history
                      history record resource-fact fpw-fact logical-fact t))
                  (when (= (wal-record-type record) +wal-record-checkpoint+)
                    (wal-next-outcome-time (getf *physical-recovery-state* :outcome-max-time) record))
                  (wal-replay-record record)
                  (setf resource-fact candidate fpw-fact fpw-candidate logical-fact logical-candidate))
                (apply #'physical-row-replay-publish-terminal record next-xid reservation source-xids
                       (physical-replay-fact-arguments resource-fact fpw-fact logical-fact)))
              (wal-replay-record record)))
        :start-lsn *last-replay-lsn*) *physical-receive-store*)))
  (if *physical-resource-pause* :resource-paused *last-replay-lsn*))

(defun physical-replay-with-readers ()
  ;; Run under closed admission, retaining idle and parked SELECT snapshots
  ;; and their storage state. Active SQL has already drained from the gate.
  (unless (and (zerop *live-operation-depth*)
               (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
               (not *live-operation-drain-open*) (not *swank-listener-enabled-p*)
               *clog-stream* (output-stream-p *clog-stream*))
    (error "row replay requires owned quiescence and writable recovery CLOG"))
  (check-physical-recovery-work)
  (let ((finished nil))
    (unwind-protect
         (multiple-value-bind (horizon covered) (physical-row-replay-reader-horizon)
           (prog1 (physical-row-replay-prefix horizon covered)
             (setf finished t)))
      (unless finished (setf *physical-recovery-failed-p* t)))))
