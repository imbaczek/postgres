;;;; Restore candidate timelines and archived WAL before opening a stream.

(in-package #:pg)

(declaim (ftype function startup-restore-command))

(defun physical-follow-archive-restart-file (runtime)
  "Name the oldest segment needed by the durable receive floor.
Capture the floor and its timeline together before running the restore shell."
  (with-physical-follow-generation-operation
    (physical-follow-require-runtime-generation runtime)
    (check-physical-recovery-work)
    (let ((store *physical-receive-store*))
      (sb-thread:with-mutex ((physical-store-mutex store))
        (physical-store-check-live store)
        (let* ((floor (physical-store-floor-lsn store))
               (timeline (physical-store-prefix-timeline store floor)))
          (wal-segment-filename (floor floor +wal-segment-size+) timeline :timeline))))))

(defparameter *physical-restore-stage-template* ".pg-restore.XXXXXX")

(defun physical-restore-stage-name-p (name)
  (let* ((template *physical-restore-stage-template*)
         (prefix-end (- (length template) 6)))
    (and (= (length name) (length template))
         (null (mismatch name template :end1 prefix-end :end2 prefix-end))
         (every (lambda (character)
                  (find character "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"))
                (subseq name prefix-end)))))

(defun physical-restore-remove-startup-stage (parent name)
  (handler-case
      (call-with-wal-archive-private-child
       parent name
       (lambda (fd)
         (wal-archive-check-wal-directory parent)
         (let ((facts (physical-image-file-facts fd)))
           (physical-backup-remove-stage-tree parent name :mount (ninth facts) :expected facts)
           t))
       :existing-only t)
    (error (condition)
      (admin-log "could not remove abandoned restore stage ~a: ~a" name condition)
      nil)))

(defun physical-restore-cleanup-stages-at-startup (root-fd)
  "Remove abandoned restore work below the held PGDATA directory."
  (handler-case
      (sb-sys:without-interrupts
        (let ((parent (physical-image-openat
                       root-fd "pg_wal"
                       (logior sb-posix:o-rdonly sb-posix:o-directory
                               sb-posix:o-nofollow +postmaster-o-cloexec+) 0)))
          (when (minusp parent)
            (unless (= (sb-alien:get-errno) sb-posix:enoent)
              (error "could not open WAL directory"))
            (return-from physical-restore-cleanup-stages-at-startup nil))
          (unwind-protect
               (sb-sys:with-local-interrupts
                 (wal-archive-check-wal-directory parent)
                 (multiple-value-bind (names complete) (query-temp-directory-entry-names parent)
                   (unless complete (error "could not enumerate WAL directory"))
                   (let ((removed nil))
                     (dolist (name names)
                       (when (and (physical-restore-stage-name-p name)
                                  (physical-restore-remove-startup-stage parent name))
                         (setf removed t)))
                     (when removed (sb-posix:fsync parent)))))
            (sb-posix:close parent))))
    (error (condition)
      (admin-log "could not clean abandoned restore stages: ~a" condition))))

(defun physical-restore-cleanup-owned-stages-at-startup ()
  "Pin the directory whose postmaster lock we own before opening pg_wal."
  (call-with-postmaster-ownership
   (lambda (owner)
     (sb-sys:without-interrupts
       (let ((fd (physical-backup-open-directory (postmaster-ownership-directory owner))))
         (unwind-protect
              (sb-sys:with-local-interrupts
                (let ((stat (sb-posix:fstat fd)))
                  (unless (and (= (sb-posix:stat-dev stat) (postmaster-ownership-device owner))
                               (= (sb-posix:stat-ino stat) (postmaster-ownership-inode owner)))
                    (error "restore stage cleanup requires the owned PGDATA directory")))
                (postmaster-check-ownership owner)
                (physical-restore-cleanup-stages-at-startup fd))
           (sb-posix:close fd)))))))

(defun call-with-physical-follow-restore-stage (runtime function)
  "Pass a pinned private restore directory and its checks to FUNCTION."
  (let ((parent nil) (fd nil) (name nil) (facts nil))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (setf parent (wal-archive-open-wal-directory))
             (let ((stage (sb-posix:mkdtemp
                           (namestring (merge-pathnames *physical-restore-stage-template*
                                                        (physical-image-fd-path parent))))))
               (setf name (file-namestring stage)
                     fd (physical-backup-open-directory (pathname stage))
                     facts (progn
                             (wal-archive-check-private-child parent name fd)
                             (physical-image-file-facts fd)))))
           (labels ((cancel-check ()
                      (when (or (physical-follow-receiver-stopped-p runtime)
                                (shutdown-in-progress-p)
                                (not (physical-follow-generation-current-p
                                      (physical-follow-runtime-generation runtime))))
                        (error 'physical-follow-receiver-stopped)))
                    (check ()
                      (cancel-check)
                      (wal-archive-check-wal-directory parent)
                      (wal-archive-check-private-child parent name fd)))
             (physical-follow-authorize-receiver runtime)
             (check)
             (funcall function fd #'check #'cancel-check)))
      (unwind-protect
           (when facts
             (physical-backup-remove-stage-tree parent name :mount (ninth facts) :expected facts))
        (when fd (sb-posix:close fd))
        (when parent (sb-posix:close parent))))))

(defun physical-follow-fetch-archive (runtime command system-id timeline segment &optional partial)
  "Fetch one proved extent through a private directory pinned under pg_wal."
  (call-with-physical-follow-restore-stage
   runtime
   (lambda (fd check cancel-check)
     (wal-restore-proved-segment command fd system-id timeline segment
                                 :working-directory *pgdata* :check check :partial partial
                                 :cancel-check cancel-check
                                 :restart-file (physical-follow-archive-restart-file runtime)))))

(defun physical-follow-fetch-archive-history (runtime command timeline)
  "Fetch bounded history bytes without publishing them or choosing a branch."
  (call-with-physical-follow-restore-stage
   runtime
   (lambda (fd check cancel-check)
     ;; C disables archive cleanup when probing history.
     (wal-restore-archive-file command (timeline-history-filename timeline) fd 0 +timeline-history-max-bytes+
                               *pgdata* check cancel-check "000000000000000000000000.wal"))))

(defun physical-follow-latest-archive-history (runtime command parent)
  "Return the highest consecutive archived ID above PARENT and its bytes.
As in C findNewestTimeLine, a namespace probe need not select this branch."
  (loop with latest and image
        for timeline from (1+ parent) to #xffffffff
        for bytes = (physical-follow-fetch-archive-history runtime command timeline)
        while bytes
        do (setf latest timeline image bytes)
        finally (return (values latest image))))

(defun physical-follow-admissible-archive-history (local-history cursor timeline bytes)
  "Decode a candidate and return its lineage only when it extends local receipt.
A standby can ignore an incompatible candidate; cold PITR must reject it."
  (timeline-check-lineage local-history)
  (when bytes
    (let* ((text (bytes->string bytes))
           (history (timeline-check-lineage (timeline-parse-history timeline text)))
           (parent (timeline-history-entry-timeline (first local-history)))
           (ancestor (find parent history :key #'timeline-history-entry-timeline)))
      (when (and ancestor
                 (physical-store-history-extends-p local-history history)
                 (timeline-history-entry-end ancestor)
                 (<= cursor (timeline-history-entry-end ancestor)))
        (values history text)))))

(defun physical-follow-find-archive-history (runtime command local-history cursor)
  "Return the newest consecutive archived history that extends durable receipt.
Ordinary standby discovery ignores a sibling; cold PITR rejects it at its caller."
  (let ((parent (timeline-history-entry-timeline (first local-history))))
    (multiple-value-bind (latest bytes)
        (physical-follow-latest-archive-history runtime command parent)
      (physical-follow-admissible-archive-history
       local-history cursor latest bytes))))

(defun physical-follow-fetch-archive-with-limit (runtime command system-id timeline segment limit)
  "Fetch a proved closed extent or a partial that ends exactly at the fork."
  (multiple-value-bind (bytes end)
      (physical-follow-fetch-archive runtime command system-id timeline segment)
    (cond ((and bytes (or (null limit) (<= end limit)))
           (values bytes end))
          ((and limit (plusp (mod limit +wal-segment-size+))
                (= segment (floor limit +wal-segment-size+)))
           (multiple-value-bind (partial proved-end)
               (physical-follow-fetch-archive runtime command system-id timeline segment t)
             (when (eql limit proved-end)
               (values partial proved-end)))))))

(defun physical-follow-fetch-archive-fork-prefix (runtime command system-id parent fork)
  "Fetch proof-verified parent bytes ending exactly at a rotated child fork."
  (multiple-value-bind (bytes end)
      (physical-follow-fetch-archive-with-limit
       runtime command system-id parent (floor fork +wal-segment-size+) fork)
    (when (eql fork end) bytes)))

(defun physical-follow-archive-transition (runtime command local-history cursor &optional candidate)
  "Return immediate child history and EOR evidence at the durable parent fork.
Return the child extent and the bytes covering the parent overlap as well.
The caller still has to compare that overlap and publish the selection."
  (multiple-value-bind (latest latest-text)
      (if candidate (values-list candidate)
          (physical-follow-find-archive-history runtime command local-history cursor))
    (when latest
      (let* ((parent (timeline-history-entry-timeline (first local-history)))
             (position (position parent latest :key #'timeline-history-entry-timeline))
             (child-entry (nth (1- position) latest))
             (child (timeline-history-entry-timeline child-entry)))
        (when (= cursor (timeline-history-entry-begin child-entry))
          (let* ((text (if (eq child-entry (first latest))
                           latest-text
                           (let ((bytes (physical-follow-fetch-archive-history runtime command child)))
                             (when bytes (bytes->string bytes)))))
                 (history (when text (timeline-check-lineage (timeline-parse-history child text)))))
            (unless (and history (physical-store-history-extends-p history latest)
                         (eql parent (and (second history)
                                          (timeline-history-entry-timeline (second history)))))
              (return-from physical-follow-archive-transition nil))
            (let* ((start (wal-record-start-after cursor +wal-end-of-recovery-record-size+))
                   (segment (floor start +wal-segment-size+))
                   (offset (mod start +wal-segment-size+))
                   (system-id (getf *physical-recovery-state* :system-id))
                   (child-end (timeline-history-entry-end child-entry)))
              (let ((bytes (physical-follow-fetch-archive-with-limit
                            runtime command system-id child segment child-end)))
                (when (and bytes (<= (+ offset +wal-end-of-recovery-record-size+) (length bytes)))
                  (let* ((raw (subseq bytes offset (+ offset +wal-end-of-recovery-record-size+)))
                         (record (wal-decode-record raw start)))
                    (when (= child (timeline-check-end-of-recovery record parent history))
                      (let ((fork-bytes
                              (when (plusp (mod cursor +wal-segment-size+))
                                (if (= segment (floor cursor +wal-segment-size+))
                                    bytes
                                    (physical-follow-fetch-archive-fork-prefix
                                     runtime command system-id parent cursor)))))
                        (when (or (zerop (mod cursor +wal-segment-size+)) fork-bytes)
                          (values child text raw segment bytes fork-bytes))))))))))))))

(defun physical-follow-restore-next (runtime command cursor &optional archive-limit decide)
  (let* ((timeline (physical-follow-runtime-receive-timeline runtime))
         (system-id (getf *physical-recovery-state* :system-id))
         (segment (floor cursor +wal-segment-size+))
         (limit (or (physical-follow-runtime-boundary runtime) archive-limit)))
    (labels ((fetch (number)
               (physical-follow-fetch-archive-with-limit
                runtime command system-id timeline number limit))
             (admit (number bytes end &optional predecessor)
               (when (and bytes (or (null limit) (<= end limit)))
                 (with-physical-follow-generation-operation
                   (physical-follow-require-runtime-generation runtime)
                   (check-physical-recovery-work)
                   (unless (physical-follow-receiver-stopped-p runtime)
                     (let ((flush (physical-store-admit-restored-segment
                                   *physical-receive-store* timeline number bytes end cursor
                                   :closed-predecessor predecessor :decide decide)))
                       (when flush (setf (getf *physical-recovery-state* :receive-lsn) flush))
                       flush))))))
      (unless (and limit (>= cursor limit))
        (multiple-value-bind (bytes end) (fetch segment)
          (cond ((and end (> end cursor)) (admit segment bytes end))
                ((plusp (mod cursor +wal-segment-size+))
                 (multiple-value-bind (next next-end) (fetch (1+ segment))
                   (admit (1+ segment) next next-end (when (eql end cursor) bytes))))))))))

(defun physical-follow-archive-discovery-p (runtime)
  (and (physical-follow-runtime-archive-only-p runtime)
       (null (physical-follow-runtime-binding runtime))
       (null (getf (getf *physical-recovery-state* :timeline-policy) :target))))

(defun physical-follow-publish-archive-history (runtime cursor child text eor fork-bytes)
  "Commit checked archive history while this receiver still owns receipt."
  ;; A lifecycle operation can hold either lock while joining this receiver.
  (sb-thread:with-mutex (*physical-follow-command-lock* :wait-p nil)
    (sb-thread:with-mutex (*reload-run-lock* :wait-p nil)
      (with-live-operation-quiescence
        (with-physical-follow-controller-publication (obsolete)
          (physical-follow-require-runtime-generation runtime)
          (check-physical-recovery-work)
          (unless (and (eq runtime *physical-follow-runtime*)
                       (physical-follow-archive-discovery-p runtime)
                       (not (physical-follow-receiver-stopped-p runtime)))
            (return-from physical-follow-publish-archive-history nil))
          (let* ((store *physical-receive-store*)
                 (path (timeline-history-path child *pgdata*))
                 (bytes (string->bytes text))
                 (selected nil) (finished nil))
            (when (and (wal-namespace-file-stat path t)
                       (not (equalp bytes (read-bounded-regular-file path +timeline-history-max-bytes+))))
              (error "archive candidate differs from local timeline history"))
            (unwind-protect
                 (when (setf selected (physical-store-select-archive-history
                                       store child text eor cursor fork-bytes))
                   (physical-recovery-publish-selected-history store)
                   (let ((candidate (physical-recovery-attach-selected-store *physical-recovery-state* store)))
                     (setf *physical-recovery-state*
                           (physical-recovery-write-control candidate 2 *last-replay-lsn* *next-xid*)))
                   (multiple-value-bind (source retired)
                       (sync-replication-new-source-incarnation :defer-notifications t)
                     (declare (ignore source))
                     (setf obsolete retired))
                   (setf finished t))
              (when (and (not finished) (or selected (physical-store-failed-p store)))
                (setf *physical-recovery-failed-p* t)))))))))

(defun physical-follow-restore-archive-step (runtime command cursor &key candidate decide)
  "Restore up to a discovered parent fork, then select a proved child."
  (when (physical-follow-archive-discovery-p runtime)
    (let ((history (physical-store-retained-history *physical-receive-store*)))
      (multiple-value-bind (latest latest-text)
          (cond (candidate (values-list candidate))
                ((not decide) (physical-follow-find-archive-history runtime command history cursor)))
        (when latest
          (let* ((parent (timeline-history-entry-timeline (first history)))
                 (entry (find parent latest :key #'timeline-history-entry-timeline))
                 (fork (timeline-history-entry-end entry)))
            (if (< cursor fork)
                (return-from physical-follow-restore-archive-step
                  (physical-follow-restore-next runtime command cursor fork decide))
                (multiple-value-bind (child text eor segment bytes fork-bytes)
                    (physical-follow-archive-transition runtime command history cursor (list latest latest-text))
                  (declare (ignore segment bytes))
                  (return-from physical-follow-restore-archive-step
                    (when (and child (physical-follow-publish-archive-history
                                      runtime cursor child text eor fork-bytes))
                      cursor)))))))))
  (physical-follow-restore-next runtime command cursor nil decide))

(defun physical-follow-restore-before-streaming (runtime cursor)
  "Try the archive at the durable cursor before opening a streaming connection.
Return the resulting cursor, which the caller uses to start streaming when
configured. A nonterminal restore failure ends the archive attempt. Terminal
errors and stop requests propagate."
  (let ((command (startup-restore-command)))
    (when (and command (plusp (length command)))
      (loop
        (let ((next (handler-case (physical-follow-restore-archive-step runtime command cursor)
                      (physical-client-stopped (condition) (error condition))
                      (error (condition)
                        (when (physical-follow-terminal-p condition) (error condition))
                        (admin-log "native archive recovery could not restore WAL: ~a" condition)
                        nil))))
          (unless next (return))
          (setf cursor next)))))
  cursor)
