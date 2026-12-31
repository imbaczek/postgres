;;;; Receive and acknowledge network WAL under one source binding.

(in-package #:pg)

(defun physical-follow-feedback (client &optional runtime)
  "Snapshot write, flush and apply under admission and the generation fence.
Send feedback outside the fence and admission."
  (when *physical-stream-test-hook* (funcall *physical-stream-test-hook* :before-feedback))
  (let ((payload
          (with-physical-follow-generation-operation
            (let ((store *physical-receive-store*) (result (make-payload)))
              (when runtime (physical-follow-require-runtime-generation runtime))
              (check-recovery-available)
              (sb-thread:with-mutex ((physical-store-mutex store))
                (physical-store-check-live store)
                (payload-push-byte result (char-code #\r))
                (pg-client-push-u64 result (physical-store-written-lsn store))
                (pg-client-push-u64 result (physical-store-flushed-lsn store))
                (pg-client-push-u64 result *last-replay-lsn*)
                (pg-client-push-u64 result (postgres-current-timestamp))
                (payload-push-byte result 0))
              result))))
    (sb-ext:with-timeout 10
      (physical-client-feedback client payload))))

(defun physical-follow-process-frame (payload &optional runtime)
  "Validate and process a frame under the generation fence.
For WAL data, publish sender telemetry before the local write.
Flush when required. The follow lock is released before store operations."
  (with-physical-follow-generation-operation
    (when runtime (physical-follow-require-runtime-generation runtime))
    (unless (and payload (plusp (length payload))) (physical-follow-reject "empty native physical frame"))
    (case (code-char (aref payload 0))
      (#\w
       (unless (<= 26 (length payload) (+ 25 65536))
         (physical-follow-reject "invalid native XLogData size"))
       (let ((start (pg-client-u64 payload 1)) (end (pg-client-u64 payload 9))
                                               (bytes (subseq payload 25)))
         (unless (<= (+ start (length bytes)) end #xffffffffffffffff)
           (physical-follow-reject "native XLogData exceeds durable source end"))
         (when runtime
           (when (and (physical-follow-runtime-limit runtime)
                      (> (+ start (length bytes)) (physical-follow-runtime-limit runtime)))
             (physical-follow-reject "native receipt crossed its unselected child fork"))
           (physical-follow-monitor-message runtime end (pg-client-i64 payload 17)))
         (physical-recovery-receive start bytes)
         ;; Match walreceiver's write-then-flush cycle rather than forcing a
         ;; manifest fsync for every tiny physical record. Feedback still exposes
         ;; written versus durable flush independently.
         (when (>= (- (physical-store-written-lsn *physical-receive-store*)
                      (physical-store-flushed-lsn *physical-receive-store*))
                   *physical-receive-flush-bytes*)
           (physical-recovery-flush))))
      (#\k
       (unless (and (= (length payload) 18) (member (aref payload 17) '(0 1)))
         (physical-follow-reject "invalid native keepalive"))
       (when runtime
         (physical-follow-monitor-message runtime (pg-client-u64 payload 1) (pg-client-i64 payload 9)))
       ;; Caught-up traffic must become durable even below the batching threshold.
       ;; The source WAL-end hint is never substituted for the local write cursor.
       (physical-recovery-flush))
      (otherwise (physical-follow-reject "unsupported native physical message")))))

(define-condition physical-follow-source-changed (simple-error)
  ((timeline :initarg :timeline :reader physical-follow-changed-timeline)))

(define-condition physical-follow-route-changed (simple-error) ())

(defun physical-follow-runtime-boundary (runtime)
  (let ((binding (physical-follow-runtime-binding runtime)))
    (when binding
      (multiple-value-bind (history fork eor) (physical-follow-anchor-check (getf binding :anchor))
        (declare (ignore fork eor))
        (let* ((position (position (physical-follow-runtime-receive-timeline runtime) history
                                   :key #'timeline-history-entry-timeline))
               (entry (when position (nth position history))))
          (unless entry (physical-follow-reject "receive timeline is absent from its source binding"))
          (values (timeline-history-entry-end entry)
                  (when (and position (plusp position))
                    (timeline-history-entry-timeline (nth (1- position) history)))))))))

(defun physical-follow-client-identity (client)
  (let ((row (sb-ext:with-timeout 10 (physical-client-identity-row client))))
    (values (pg-client-native-u64 (aref row 0))
            (pg-client-native-u64 (aref row 1) t)
            (pg-client-native-lsn (aref row 2)))))

(defun physical-follow-start-query (runtime cursor)
  "Build a native START with the private proof pin and optional public slot.
The public slot is a separate persistent source slot, not the proof pin."
  (with-live-operation
    (format nil
            "START_REPLICATION~a PHYSICAL ~a (native_format '~a', proof_pin '~a', system_id '~d', timeline '~d', base_lsn '~a', prefix_digest '~d'~a~a)"
            (let ((slot (physical-follow-config-public-slot (physical-follow-runtime-config runtime))))
              (if slot (format nil " SLOT \"~a\"" slot) ""))
            (wal-format-lsn cursor) +physical-native-format+
            (physical-follow-runtime-pin runtime) (getf *physical-recovery-state* :system-id)
            (physical-follow-runtime-receive-timeline runtime)
            (wal-format-lsn (getf *physical-recovery-state* :end))
            (physical-store-flushed-digest *physical-receive-store*)
            (if (getf *physical-recovery-state* :manifest-digest)
                (format nil ", manifest_digest '~d'" (getf *physical-recovery-state* :manifest-digest))
                "")
            (if (physical-follow-runtime-binding runtime) ", mode 'follow'" ""))))

(defun physical-follow-check-identity (rows)
  (unless (and (= (length rows) 1) (= (length (first rows)) 4)
               (equal (aref (first rows) 0)
                      (format nil "~d" (getf *physical-recovery-state* :system-id)))
               (equal (aref (first rows) 1)
                      (format nil "~d" (getf *physical-recovery-state* :timeline))))
    (physical-follow-reject "source identity or timeline differs from the native recovery base")))

(defun physical-follow-flush-on-exit (runtime)
  "Flush accepted writes while RUNTIME owns the receive store.
A superseded generation still flushes its own accepted writes; a non-owner does
nothing. A storage failure closes recovery instead of reporting a clean exit."
  (with-physical-follow-generation-operation
    (unless (with-physical-follow-lock
              (eq runtime *physical-follow-runtime*))
      (return-from physical-follow-flush-on-exit :superseded))
    (when *physical-recovery-failed-p*
      (return-from physical-follow-flush-on-exit :failed))
    (handler-case
        (let ((store *physical-receive-store*))
          (unless store (error "receiver exit lost its native receive spool"))
          (multiple-value-bind (failed written flushed)
              (sb-thread:with-mutex ((physical-store-mutex store))
                (values (or (physical-store-failed-p store) (physical-store-closed-p store))
                        (physical-store-written-lsn store) (physical-store-flushed-lsn store)))
            (cond (failed
                   ;; C's WAL write failure is PANIC. Keep recovery closed,
                   ;; but preserve an existing transport unwind.
                   (setf *physical-recovery-failed-p* t)
                   :failed)
                  ((= written flushed) flushed)
                  (t (physical-recovery-flush)))))
      (error (condition)
        (setf *physical-recovery-failed-p* t)
        (physical-follow-note-error runtime condition t)
        :failed))))

(defun physical-follow-check-exit ()
  "A joined receiver must not turn poisoned receive storage into a successful stop."
  (with-live-operation
    (check-recovery-available)
    (unless *physical-receive-store* (error "receiver exit lost its native receive spool"))
    (sb-thread:with-mutex ((physical-store-mutex *physical-receive-store*))
      (physical-store-check-live *physical-receive-store*))))

(defun physical-follow-register-runtime-client (runtime client)
  (when (call-with-live-operation-lock (lambda () *live-operation-terminal-shutdown*))
    (error 'physical-follow-receiver-stopped))
  (call-with-physical-follow-generation-fence
   (lambda ()
     (with-physical-follow-lock
       (physical-follow-require-runtime-generation runtime)
       (unless (eq runtime *physical-follow-runtime*)
         (setf (physical-follow-runtime-stopped-p runtime) t)
         (error "native physical receiver no longer owns its runtime"))
       (when (physical-follow-receiver-stopped-p runtime)
         (error 'physical-follow-receiver-stopped))
       (setf (physical-follow-runtime-client runtime) client))
     client)))

(defun physical-follow-open-runtime-client (runtime publish)
  "Reconnect using the original settings, then compare the selected route.
The saved owner supplies the mode, which the connection checks separately.
A changed route forces fresh preparation before queries or WAL. Route equality
is not authentication or proof of source identity."
  (let ((source (physical-follow-config-source (physical-follow-runtime-config runtime))))
    (if source
        (multiple-value-bind (profile owner) (physical-follow-source-profile source)
          (let ((client (physical-libpq-connect (physical-libpq-helper-path :on-spawn publish) profile :on-spawn publish)))
            (unless (equal (physical-libpq-connection-route (physical-libpq-channel-info client))
                           (physical-libpq-frozen-route owner))
              (error 'physical-follow-route-changed
                     :format-control "native physical source route changed"))
            client))
        (let ((client (sb-ext:with-timeout 10
                        (pg-client-connect (physical-follow-runtime-host runtime)
                                           (physical-follow-runtime-port runtime) "postgres"
                                           :application-name "pg_lisp_physical_receiver"
                                           :replication-p t))))
          (funcall publish client)
          (setf (sb-bsd-sockets:sockopt-tcp-nodelay (pg-client-socket client)) t)
          client))))

(defun physical-follow-call-with-client (runtime cursor function)
  (let ((client nil))
    (unwind-protect
         (progn
           (physical-follow-monitor-start runtime cursor)
           (setf client
                 (physical-follow-open-runtime-client
                  runtime (lambda (opened)
                            (sb-sys:without-interrupts
                              (physical-follow-register-runtime-client runtime opened)
                              (setf client opened)))))
           (physical-follow-register-runtime-client runtime client)
           (funcall function client))
      (unwind-protect
           (physical-follow-flush-on-exit runtime)
        (physical-follow-monitor-stop runtime)
        (with-physical-follow-lock
          (when (eq client (physical-follow-runtime-client runtime))
            (setf (physical-follow-runtime-client runtime) nil)))
        (physical-client-close client)))))

(defun physical-follow-finish-bound-stream (client runtime)
  "Flush and verify the parent fork before accepting the source's timeline switch.
Fence the local flush and verification. Feedback takes its own local snapshot;
the feedback send and network completion run outside the fence."
  (let ((limit (physical-follow-runtime-limit runtime))
        (next (physical-follow-runtime-next-timeline runtime)))
    (unless (and limit next)
      (physical-follow-reject "unexpected completion of an open source timeline"))
    (with-physical-follow-generation-operation
      (physical-follow-require-runtime-generation runtime)
      (physical-recovery-flush)
      (let ((store *physical-receive-store*))
        (sb-thread:with-mutex ((physical-store-mutex store))
          (physical-store-check-live store)
          (physical-store-check-complete-input store)
          (unless (= limit (physical-store-flushed-lsn store))
            (physical-follow-reject "parent stream ended before its durable fork")))))
    (physical-follow-feedback client runtime)
    (prog1 (sb-ext:with-timeout 10 (physical-client-finish client next limit))
      (with-live-operation (physical-follow-require-runtime-generation runtime)))))

(defun physical-follow-data-feedback-xmin ()
  "Return the data and catalog horizons at a complete, applied source transaction boundary.
Include local readers and slot pins. Return NIL until replay supplies complete
source XID coverage."
  (multiple-value-bind (xmin recovery-state replay-lsn next-xid)
      (sb-thread:with-mutex (*xid-lock*)
        (let ((source (getf *physical-recovery-state* :source-xids)))
          (when (and (getf source :complete)
                     (eql *next-xid* (getf source :next-xid))
                     (eql *last-replay-lsn* (getf source :through)))
            (let ((snapshot-xmin (oldest-active-snapshot-xmin)))
              (values (reduce #'min (getf source :running)
                              :initial-value (min *next-xid* (or snapshot-xmin *next-xid*)))
                      *physical-recovery-state*
                      *last-replay-lsn* *next-xid*)))))
    (when xmin
      (let* ((system-id (getf recovery-state :system-id))
             (history (when (and system-id (getf recovery-state :timeline))
                        (physical-recovery-resource-history *physical-receive-store* recovery-state))))
        (wal-physical-feedback-horizons xmin :logical-system-id system-id
                                             :replay-lsn replay-lsn :next-xid next-xid
                                             :logical-history history
                                             :logical-policy (getf recovery-state :source-logical-fact))))))

(defun physical-follow-horizon-feedback-payload (timestamp xmin catalog-xmin)
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\h))
    (pg-client-push-u64 payload timestamp)
    (dolist (horizon (list xmin catalog-xmin))
      (payload-push-u32 payload (if horizon (xid32-of horizon) 0))
      (payload-push-u32 payload (if horizon (ldb (byte 32 32) horizon) 0)))
    payload))

(defun physical-follow-send-horizon-feedback (client runtime sent-at sent-enabled)
  "Send periodic data feedback to the source, or clear it when disabled.
Return the last successful send time and enabled state. Wait for a valid xmin
before sending an enabled report. The data horizon protects standby readers.
The optional catalog horizon protects covered logical slots. When effective
feedback changes from enabled to disabled, send a clearing report."
  (let* ((configuration (startup-capture-configuration))
         (settings (when configuration (startup-configuration-settings configuration)))
         (interval (when settings (startup-setting-value settings "wal_receiver_status_interval")))
         (enabled (and interval (plusp interval)
                       (startup-setting-value settings "hot_standby_feedback")))
         (now (get-internal-real-time)))
    (when (and configuration *enable-hot-standby*
               (or (not (eql enabled sent-enabled))
                   (and enabled (>= (- now sent-at)
                                    (* interval internal-time-units-per-second)))))
      (multiple-value-bind (xmin catalog-xmin)
          (with-physical-follow-generation-operation
            (physical-follow-require-runtime-generation runtime)
            (check-recovery-available)
            (when enabled (physical-follow-data-feedback-xmin)))
        (when (or (not enabled) (running-xacts-normal-xid-p xmin))
          (let ((payload (physical-follow-horizon-feedback-payload
                          (postgres-current-timestamp) xmin catalog-xmin)))
            (sb-ext:with-timeout 10 (physical-client-feedback client payload)))
          (return-from physical-follow-send-horizon-feedback (values now enabled)))))
    (values sent-at sent-enabled)))

(defun physical-follow-admit-logical-slots (runtime)
  "Publish copied slots once this receiver has replayed their required WAL."
  (when (some #'logical-slot-standby-entry-covered-p *standby-logical-slots-awaiting-replay*)
    ;; A lifecycle owner can hold either lock while joining this receiver.
    (sb-thread:with-mutex (*physical-follow-command-lock* :wait-p nil)
      (sb-thread:with-mutex (*reload-run-lock* :wait-p nil)
        (with-live-operation-quiescence
          (call-with-physical-follow-generation-fence
           (lambda ()
             (physical-follow-require-runtime-generation runtime)
             (check-recovery-available)
             (logical-slot-admit-replayed-standby-entries *physical-receive-store*))))))))

(defun physical-follow-copy-stream (client runtime)
  (physical-follow-monitor-connected runtime)
  (let ((sent-at 0) (sent-enabled :unknown))
    (loop until (physical-follow-receiver-stopped-p runtime)
          do (multiple-value-bind (kind payload)
                 (physical-client-receive client)
               (case kind
                 (:data (with-live-operation (physical-follow-process-frame payload runtime)))
                 (:done
                  (unless (physical-follow-runtime-binding runtime)
                    (physical-follow-reject "unexpected native CopyDone"))
                  (return-from physical-follow-copy-stream
                    (physical-follow-finish-bound-stream client runtime)))
                 (:idle nil)
                 (otherwise (physical-follow-reject "unexpected native replication frame"))))
             (physical-follow-admit-logical-slots runtime)
             (multiple-value-setq (sent-at sent-enabled)
               (physical-follow-send-horizon-feedback client runtime sent-at sent-enabled))
             (physical-follow-feedback client runtime))))

(defun physical-follow-bound-completion (runtime result)
  "Accept retained completion only at the bound next timeline and fork.
Receipt ends there; replay remains free to reach its own policy fence."
  (with-live-operation (physical-follow-require-runtime-generation runtime))
  (when (and (eq :retained-timeline
                 (physical-follow-anchor-kind (getf (physical-follow-runtime-binding runtime) :anchor)))
             result)
    (let ((fork (physical-follow-runtime-limit runtime))
          (next (physical-follow-runtime-next-timeline runtime)))
      (unless (equal result (list :switch next fork))
        (physical-follow-reject "retained completion differs from its bound fork"))
      (return-from physical-follow-bound-completion
        (list :timeline-end :timeline (physical-follow-runtime-receive-timeline runtime)
                            :fork fork :next next))))
  result)

(defun physical-follow-bound-stream (client runtime cursor)
  (physical-follow-authorize-receiver runtime)
  (multiple-value-bind (system-id timeline) (physical-follow-client-identity client)
    (with-live-operation (physical-follow-require-runtime-generation runtime))
    (unless (= system-id (getf *physical-recovery-state* :system-id))
      (physical-follow-reject "native source system identity changed"))
    (let ((expected (getf (getf (physical-follow-runtime-binding runtime) :anchor) :source-timeline)))
      (unless (= expected timeline)
        (if (> timeline expected)
            (error 'physical-follow-source-changed :timeline timeline
                                                   :format-control "native source advanced to timeline ~d" :format-arguments (list timeline))
            (physical-follow-reject "native source timeline regressed")))))
  (multiple-value-bind (limit next) (physical-follow-runtime-boundary runtime)
    (setf (physical-follow-runtime-limit runtime) limit
          (physical-follow-runtime-next-timeline runtime) next)
    (let* ((query (physical-follow-start-query runtime cursor))
           (result (progn (physical-follow-authorize-receiver runtime)
                          (sb-ext:with-timeout 10 (physical-client-start client query)))))
      (physical-follow-bound-completion runtime
                                        (if (eq :copy-both result)
                                            (physical-follow-copy-stream client runtime)
                                            (progn
                                              (unless (and limit (= cursor limit) (equal result (list :switch next limit)))
                                                (physical-follow-reject "immediate source completion differs from its bound fork"))
                                              result))))))

(defun physical-follow-session (runtime cursor)
  (physical-follow-call-with-client
   runtime cursor
   (lambda (client)
     (if (physical-follow-runtime-binding runtime)
         (physical-follow-bound-stream client runtime cursor)
         (let ((query (physical-follow-start-query runtime cursor)))
           (physical-follow-authorize-receiver runtime)
           (sb-ext:with-timeout 10
             (physical-follow-check-identity (list (physical-client-identity-row client)))
             (physical-follow-authorize-receiver runtime)
             (unless (eq :copy-both (physical-client-start client query))
               (physical-follow-reject "unbound native stream returned a timeline switch")))
           (physical-follow-copy-stream client runtime))))))

(defun physical-follow-terminal-p (condition)
  (or (typep condition 'physical-follow-terminal-error)
      *physical-recovery-failed-p*
      (and *physical-receive-store* (physical-store-failed-p *physical-receive-store*))
      (and (typep condition 'pg-client-error)
           (not (physical-client-retryable-condition-p condition)))))

(defun physical-follow-note-error (runtime condition &optional terminal)
  (setf (physical-follow-runtime-last-error runtime) (princ-to-string condition))
  (when terminal (setf (physical-follow-runtime-stopped-p runtime) t))
  (admin-log "native physical receiver ~a: ~a" (if terminal "stopped" "retrying")
             (physical-follow-runtime-last-error runtime)))

(defun physical-follow-publish-transition (runtime transition)
  "Publish a transition only for the current runtime and generation."
  (with-physical-follow-generation-operation
    (with-physical-follow-lock
      (when (and (physical-follow-generation-current-p (physical-follow-runtime-generation runtime))
                 (eq runtime *physical-follow-runtime*)
                 (not (physical-follow-receiver-stopped-p runtime)))
        (setf (physical-follow-runtime-transition runtime) transition)))))
