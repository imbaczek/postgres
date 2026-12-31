;;;; Own the frontend socket and backend registration through final cleanup.

(in-package #:pg)

(defun finish-backend-connection (backend sock stream)
  "Finish through the backend's captured cleanup lane.
Always unregister after backend cleanup, even if cleanup exits abnormally, and
finish outer connection accounting after unregistering."
  (with-live-operation-backend-shutdown-cleanup (backend)
    (unwind-protect
         (close-connection sock stream)
      ;; Install accounting before unregistering: a concurrent administrator may
      ;; have retained this backend from a registry lookup and interrupt it
      ;; immediately after removal. Keep both transitions indivisible to that
      ;; asynchronous termination.
      (sb-sys:without-interrupts
        (unwind-protect
             (when backend
               (unwind-protect
                    (progn
                      (wal-sender-unregister backend)
                      (forget-extended-query-state backend)
                      (wal-cleanup-backend-physical-slots backend)
                      (logical-release-subscription-owner backend))
                 (unregister-backend backend)))
          (connection-finished))))))

(defun startup-client-hostname (socket)
  "Resolve an opted-in TCP peer before acquiring the startup admission lock."
  (let ((configuration (startup-capture-configuration)))
    (when (and configuration
               (startup-setting-value (startup-configuration-settings configuration) "log_hostname"))
      (let ((peer (sb-bsd-sockets:socket-peername socket)))
        (when (and (vectorp peer) (member (length peer) '(4 16)))
          (handler-case
              (let ((name (sb-bsd-sockets:host-ent-name
                           (sb-bsd-sockets:get-host-by-address peer))))
                (when (and (plusp (length name))
                           (not (every (lambda (character) (find character "0123456789.")) name))
                           (not (every (lambda (character) (find character "0123456789ABCDEFabcdef:")) name)))
                  name))
            (sb-bsd-sockets:name-service-error () nil)))))))

(defun receive-client-startup (stream)
  "Bound startup packet reads with the configured deadline, as BackendInitialize does."
  (let ((seconds (startup-authentication-timeout-seconds (startup-capture-configuration))))
    (handler-case
        (sb-sys:with-deadline (:seconds seconds)
          (read-startup-until-ready stream))
      (sb-sys:deadline-timeout () nil))))

(defun handle-connection (sock)
  (let ((stream nil)
        (backend nil))
    (unwind-protect
         (handler-case
             (progn
               (setf stream (socket->stream sock))
               (let ((*backend* (make-backend :stream stream
                                              :socket sock
                                              :activity-backend-start (current-unix-microseconds)
                                              :activity-starting-p t
                                              :database "postgres"
                                              :thread sb-thread:*current-thread*
                                              :pid (sb-thread:thread-os-tid
                                                    sb-thread:*current-thread*)))
                     (*output-stream* stream)
                     (*sql-prng-state* nil)
                     (*sql-search-path-cache* '(nil))
                     (*sql-regex-cache* nil)
                     (*sql-regex-scratch* nil))
                 (setf backend *backend*)
                 ;; Track the connection before any blocking startup read so
                 ;; fast shutdown can interrupt a client stalled in its first
                 ;; header. CancelRequest removes this provisional backend once
                 ;; its request code is known.
                 (register-backend backend)
                 ;; A dropped connection must not strand an open transaction.
                 (unwind-protect
                      (let ((body (receive-client-startup stream)))
                        (when body
                          (when *dead-end-startup-p*
                            (ereport-fatal "53300" "sorry, too many clients already"))
                          (setf (backend-client-hostname backend) (startup-client-hostname sock))
                          (when (eq (process-startup stream body) :authentication-timeout)
                            (return-from handle-connection))
                          ;; Use the startup identity even if the source changed before registration.
                          (when (backend-replication-mode *backend*)
                            (wal-sender-register *backend* (backend-replication-source-id *backend*)))
                          ;; Reuse this backend's registered protocol state across frames.
                          ;; Connection teardown remains responsible for retiring it.
                          (let ((*extended-query-state* (extended-query-state-for-backend backend)))
                            (backend-loop stream))))
                   ;; Fast teardown cannot wait behind a closed reload gate.
                   ;; MAIN retires its captured transaction after all clients exit.
                   (when (and *backend*
                              (or (backend-xid *backend*)
                                  (not (eq (backend-state *backend*) :idle))))
                     (cond
                       (*physical-slot-cold-cleanup-owner* nil)
                       ((>= (shutdown-mode) +fast-shutdown+)
                        (postmaster-remember-abandoned-backend *backend*))
                       (t
                        (with-live-operation-cold-cleanup-fallback ()
                          (with-live-operation-transaction-drain
                            (end-backend-session)))))))))
           (pg-error (e)
             (with-live-operation-backend-shutdown-cleanup (backend)
               (when stream (ignore-errors (send-error-response stream e)))))
           (error (e)
             (with-live-operation-backend-shutdown-cleanup (backend)
               (when stream
                 (ignore-errors
                  (send-error-response
                   stream
                   (make-condition 'pg-error :sqlstate "XX000"
                                             :message (princ-to-string e))))))))
      ;; Send the final error and close the socket *before* unregistering:
      ;; during a fast shutdown the last connection's CONNECTION-FINISHED exits
      ;; the process, and the client must still receive its FATAL.
      (unwind-protect
           (finish-backend-connection backend sock stream)
        (request-cold-slot-reconciliation-exit backend)))))

(defun serve (host port)
  (let ((listener (make-listener host port)))
    (postmaster-note-listener listener)
    (loop
      (let ((ready (sb-sys:wait-until-fd-usable
                    (sb-bsd-sockets:socket-file-descriptor listener)
                    :input 0.1 nil))
            (sock nil)
            (slot nil)
            (stop nil)
            (accept-error nil))
        ;; ACCEPT is called only after readiness and while holding the same
        ;; lock that shutdown uses to stop the listener.  Counting the socket
        ;; in this critical section closes the accept/accounting race.
        (sb-thread:with-mutex (*accept-lock*)
          (setf stop (or *accept-stop-requested* *physical-slot-cold-cleanup-owner*))
          (when (and ready (not stop))
            (handler-case
                (setf sock (accept-connection listener))
              (error (e)
                (setf accept-error e)))
            (when sock
              (setf slot (connection-started)))))
        (when stop
          (return))
        (when accept-error
          (format *error-output* "~&pg-lisp: backend accept: ~a~%" accept-error)
          (sleep 0.1))
        (when sock
          (if slot
              (handler-case
                  (sb-thread:make-thread
                   (lambda ()
                     (let ((*query-temp-session-id* (next-query-temp-session-id))
                           (*dead-end-startup-p* (eq slot :dead-end)))
                       (handle-connection sock)))
                   :name "pg backend")
                (error (e)
                  (format *error-output* "~&pg-lisp: backend: ~a~%" e)
                  (let ((*dead-end-startup-p* (eq slot :dead-end)))
                    (unwind-protect (ignore-errors (close-connection sock nil))
                      (connection-finished)))))
              (ignore-errors (close-connection sock nil))))))))
