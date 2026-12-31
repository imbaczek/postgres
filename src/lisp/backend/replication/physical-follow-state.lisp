;;;; One receiver generation, its active client and its monitoring counters.

(in-package #:pg)

(define-condition physical-follow-terminal-error (simple-error) ())

(defstruct (physical-follow-runtime (:print-function physical-libpq-print-private-object))
  "Process-local state shared by one receiver and replay worker generation.
CONFIG is the runtime's private saved configuration. TRANSITION requests a
controller handoff. Lifecycle and client ownership use the follow lock; runtime
publication and retirement also use the generation fence. STOPPED-P stops both
workers; RECEIVER-STOPPED-P stops receipt alone."
  host port pin config generation transition limit next-timeline archive-only-p
  (stopped-p nil) (receiver-stopped-p nil) (connected-p nil) last-error client receiver-thread replay-thread)

(define-condition physical-follow-receiver-stopped (physical-client-stopped) ()
  (:documentation "The runtime stopped receipt before client registration completed."))

(defun physical-follow-receiver-stopped-p (runtime)
  "Whether either the receiver-only or the all-workers stop was requested."
  (or (physical-follow-runtime-stopped-p runtime)
      (physical-follow-runtime-receiver-stopped-p runtime)))

(defun physical-follow-require-runtime-generation (runtime)
  (physical-follow-require-generation (physical-follow-runtime-generation runtime)))

(defun physical-follow-authorize-receiver (runtime)
  "Check the claimed generation and recovery availability under admission."
  (with-live-operation
    (physical-follow-require-runtime-generation runtime)
    (check-recovery-available))
  t)

(defvar *physical-follow-runtime* nil)

(defun physical-follow-runtime-binding (runtime)
  (fifth (physical-follow-runtime-config runtime)))

(defun physical-follow-runtime-receive-timeline (runtime)
  "Return the selected receive timeline, which can differ from applied replay."
  (let ((binding (physical-follow-runtime-binding runtime)))
    (if binding
        (let ((after (getf binding :after))) (or (eighth after) (second after)))
        (if (and (physical-follow-runtime-archive-only-p runtime) *physical-receive-store*)
            (physical-store-selected-timeline *physical-receive-store*)
            (getf *physical-recovery-state* :timeline)))))

(defvar *physical-follow-statistics* nil
  "Session-tagged receiver telemetry, protected by *PHYSICAL-FOLLOW-LOCK*.")

(defvar *physical-follow-last-end-lsn* 0
  "C's latestWalEnd survives receiver exit/reconnect within a server process.")

(defun physical-follow-connection-description (runtime)
  "Describe the successful native plaintext connection, without libpq-only defaults."
  (let ((client (physical-follow-runtime-client runtime)))
    (when (typep client 'physical-libpq-channel)
      (return-from physical-follow-connection-description
        (physical-libpq-public-connection-info (physical-libpq-channel-info client)))))
  (let ((host (with-output-to-string (stream)
                (write-char (code-char 39) stream)
                (loop for character across (physical-follow-runtime-host runtime)
                      do (when (member (char-code character) '(39 92))
                           (write-char (code-char 92) stream))
                         (write-char character stream))
                (write-char (code-char 39) stream))))
    (format nil "host=~a port=~d user=postgres dbname=postgres application_name=pg_lisp_physical_receiver replication=database sslmode=disable"
            host (physical-follow-runtime-port runtime))))

(defun physical-follow-monitor-start (runtime cursor)
  "Publish C's connecting state with stale sender details cleared."
  (with-physical-follow-generation-operation
    (let ((now (postgres-current-timestamp)))
      (with-physical-follow-lock
        (physical-follow-require-runtime-generation runtime)
        (setf *physical-follow-statistics*
              (list :runtime runtime :pid (sb-thread:thread-os-tid sb-thread:*current-thread*)
                    :public-slot (physical-follow-config-public-slot (physical-follow-runtime-config runtime))
                    :receive-start-lsn cursor :receive-start-tli (physical-follow-runtime-receive-timeline runtime)
                    :last-send-time now :last-receipt-time now
                    :latest-end-lsn *physical-follow-last-end-lsn*
                    :latest-end-time now)
              (physical-follow-runtime-connected-p runtime) nil)))))

(defun physical-follow-monitor-connected (runtime)
  "Publish sender details only after native streaming is established."
  (with-physical-follow-generation-operation
    (with-physical-follow-lock
      (physical-follow-require-runtime-generation runtime)
      (when (eq runtime (getf *physical-follow-statistics* :runtime))
        (let* ((client (physical-follow-runtime-client runtime))
               (info (when (typep client 'physical-libpq-channel)
                       (physical-libpq-channel-info client))))
          (setf (getf *physical-follow-statistics* :host)
                (if info (physical-libpq-display-octets (physical-libpq-connection-info-host info))
                    (physical-follow-runtime-host runtime))
                (getf *physical-follow-statistics* :port)
                (if info (physical-libpq-connection-info-port info) (physical-follow-runtime-port runtime))
                (getf *physical-follow-statistics* :conninfo) (physical-follow-connection-description runtime)
                (physical-follow-runtime-connected-p runtime) t
                (physical-follow-runtime-last-error runtime) nil))))))

(defun physical-follow-monitor-message (runtime end send-time)
  "Match ProcessWalSndrMessage without using source end as local progress."
  (with-physical-follow-generation-operation
    (let ((now (postgres-current-timestamp)))
      (with-physical-follow-lock
        (physical-follow-require-runtime-generation runtime)
        (when (eq runtime (getf *physical-follow-statistics* :runtime))
          (when (< (getf *physical-follow-statistics* :latest-end-lsn) end)
            (setf (getf *physical-follow-statistics* :latest-end-time) send-time))
          (setf *physical-follow-last-end-lsn* end
                (getf *physical-follow-statistics* :latest-end-lsn) end
                (getf *physical-follow-statistics* :last-send-time) send-time
                (getf *physical-follow-statistics* :last-receipt-time) now))))))

(defun physical-follow-monitor-stop (runtime)
  (call-with-physical-follow-generation-fence
   (lambda ()
     (with-physical-follow-lock
       (setf (physical-follow-runtime-connected-p runtime) nil)
       (when (eq runtime (getf *physical-follow-statistics* :runtime))
         (setf *physical-follow-statistics* nil))))))

(defun physical-follow-statistics ()
  "Copy receiver metadata and real spool write/flush; never infer a live receiver from a spool."
  (let ((store *physical-receive-store*))
    (when store
      ;; Do not wait for a store mutex while holding the lifecycle lock.
      (sb-thread:with-mutex ((physical-store-mutex store))
        (with-physical-follow-lock
          (let* ((runtime *physical-follow-runtime*)
                 (statistics *physical-follow-statistics*))
            (when (and runtime (eq runtime (getf statistics :runtime)))
              (append (copy-list statistics)
                      (list :status (cond ((physical-follow-runtime-stopped-p runtime) "stopping")
                                          ((physical-follow-runtime-connected-p runtime) "streaming")
                                          (t "connecting"))
                            :written-lsn (physical-store-written-lsn store)
                            :flushed-lsn (physical-store-flushed-lsn store)
                            :received-tli (physical-store-prefix-timeline store (physical-store-flushed-lsn store)))))))))))

(defparameter *physical-receive-flush-bytes* (* 1024 1024)
  "Batch native flushes while busy; a keepalive flushes all completed records.")

(defun physical-follow-reject (message)
  (error 'physical-follow-terminal-error :format-control "~a" :format-arguments (list message)))

(defvar *physical-follow-test-hook* nil
  "Optional test hook for reconciliation and config publication cuts.")

(defun physical-follow-test-point (point)
  "Invoke the optional test hook at a reconciliation or config publication cut."
  (when *physical-follow-test-hook* (funcall *physical-follow-test-hook* point)))
