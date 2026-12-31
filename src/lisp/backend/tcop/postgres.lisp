;;;; Dispatch simple and extended frontend messages and drive the backend loop.

(in-package #:pg)

;;; ---- query dispatch ----

(defun transaction-ending-statement-p (statement)
  (member (getf statement :type) '(:commit :rollback)))

(defun frontend-frame-envelope-valid-p (length-bytes payload)
  "Check only bounded frame shape needed to choose a reload-drain lane."
  (and length-bytes
       (= (length length-bytes) 4)
       (let ((length (bytes-to-u32 length-bytes 0)))
         (and (<= 4 length +max-query-message-size+)
              payload
              (= (if (extended-bind-spool-p payload)
                     (extended-bind-spool-size payload)
                     (length payload))
                 (- length 4))))))

(defun simple-query-frame-needs-drain-p (length-bytes payload)
  "Route malformed query frames through drain so their fatal error can clean up.

The admitted decoder repeats these checks authoritatively."
  (or (not (frontend-frame-envelope-valid-p length-bytes payload))
      (let ((terminator (simple-query-terminator payload)))
        (or (null terminator)
            (simple-query-payload-starts-with-transaction-end-p
             payload terminator)))))

(defun handle-simple-query-frame (stream type-byte length-bytes payload)
  (let* ((backend *backend*)
         (drain-command-p
           (simple-query-frame-needs-drain-p length-bytes payload))
         (query nil)
         (suffix-start nil)
         (prefix-before-reload nil))
    (with-backend-query-execution (:backend backend :cleanup :query-state)
      (progn
        (handler-case
            (progn
              ;; Only transactions and already-admitted sessions captured at
              ;; gate closure can continue through the drain lane.
              (with-live-operation-query-dispatch (drain-command-p)
                (report-hot-standby-status stream)
                (setf query
                      (query-string
                       (decode-frontend-message
                        type-byte length-bytes payload)))
                (when *extended-query-state*
                  (extended-drop-portal *extended-query-state* "")
                  (remhash "" (extended-query-state-statements *extended-query-state*)))
                (if (eq *live-operation-current-lane* :drain)
                    (multiple-value-bind (statements parsed-p)
                        ;; Parse the entire message before executing anything so
                        ;; syntax errors after COMMIT are found before commit.
                        (exec-simple-query
                         stream query :prepare-only-p t
                         :start-execution-p nil :finish-execution-p nil)
                      (cond
                        ((not parsed-p)
                         (send-ready-for-query
                          stream (transaction-status-char)))
                        (t
                         (let ((ending-position
                                 (position-if
                                  #'transaction-ending-statement-p statements)))
                           (if ending-position
                               (let* ((prefix-end (1+ ending-position))
                                      (prefix (subseq statements 0 prefix-end)))
                                 (multiple-value-bind (result completed-p)
                                     (exec-simple-query
                                      stream query :statements prefix
                                      :start-execution-p nil
                                      :finish-execution-p nil)
                                   (declare (ignore result))
                                   (if (and completed-p
                                            (< prefix-end (length statements)))
                                       ;; Once COMMIT/ROLLBACK ends the captured
                                       ;; transaction, unrelated suffix work must
                                       ;; wait for normal admission.
                                       (setf suffix-start prefix-end
                                             prefix-before-reload prefix)
                                       (send-ready-for-query
                                        stream (transaction-status-char)))))
                               ;; A captured transaction may need another query
                               ;; to release an XID held by counted work.
                               (progn
                                 (exec-simple-query
                                  stream query :statements statements
                                  :start-execution-p nil
                                  :finish-execution-p nil)
                                 (send-ready-for-query
                                  stream (transaction-status-char))))))))
                    ;; Like dest.c, flush small results at ReadyForQuery, even
                    ;; for batches. Drain prefixes can wait for readmission
                    ;; before the suffix and must deliver their own replies.
                    (let ((*buffered-select-stream* stream))
                      (exec-simple-query
                       stream query
                       :start-execution-p nil :finish-execution-p nil)
                      (send-ready-for-query stream
                                            (transaction-status-char)))))
              (when suffix-start
                (with-live-operation
                  (multiple-value-bind (reparsed reparsed-p)
                      (exec-simple-query
                       stream query :prepare-only-p t
                       :start-execution-p nil :finish-execution-p nil)
                    (if reparsed-p
                        (let* ((ending-position
                                 (position-if
                                  #'transaction-ending-statement-p reparsed))
                               (reparsed-prefix-end
                                 (and ending-position (1+ ending-position)))
                               (reparsed-prefix
                                 (and reparsed-prefix-end
                                      (subseq reparsed 0 reparsed-prefix-end))))
                          (if (and reparsed-prefix-end
                                   (= reparsed-prefix-end suffix-start)
                                   (equal reparsed-prefix prefix-before-reload)
                                   (< reparsed-prefix-end (length reparsed)))
                              ;; Use ASTs from the newly loaded parser. The
                              ;; equality guard prevents skipping/replaying SQL.
                              (exec-simple-query
                               stream query :statements
                               (nthcdr reparsed-prefix-end reparsed)
                                            :start-execution-p nil :finish-execution-p nil)
                              (send-error-response
                               stream
                               (make-condition
                                'pg-error :sqlstate "0A000"
                                          :message
                                          "query suffix changed during reload; retry it separately"))))
                        ;; PREPARE-ONLY already sent the parse error.
                        (values))
                    (send-ready-for-query stream (transaction-status-char))))))
          (pg-error (condition)
            (if (fatal-error-p condition)
                (error condition)
                (with-live-operation-captured-backend-cleanup
                  (note-query-error)
                  (send-error-response stream condition)
                  (send-ready-for-query stream (transaction-status-char)))))))
      )))

(defun handle-simple-query (stream message)
  "Dispatch an already-constructed simple-query message.

This entry point is useful to in-image callers; the wire loop uses
HANDLE-SIMPLE-QUERY-FRAME so decoding occurs after admission."
  (let ((payload (frontend-message-payload message)))
    (handle-simple-query-frame
     stream (char-code (frontend-message-type message))
     (u32-to-bytes (+ 4 (length payload))) payload)))

(defun clear-backend-extended-portals (&key discard-observations-p)
  "Clear extended portals for *BACKEND*, preserving failed ones when aborted."
  (let ((*preserve-failed-extended-portals* (eq (backend-state *backend*) :aborted)))
    (extended-clear-portals-for-backend *backend* :discard-observations-p discard-observations-p)))

(defun abort-and-restore-session (backend stream)
  "Abort any non-idle transaction on BACKEND and restore session settings."
  (unless (eq (backend-state backend) :idle) (abort-transaction))
  (restore-session-settings stream))

(defun handle-extended-query-frame (stream type-byte length-bytes payload)
  ;; Keep the deadline across suspended and empty Executes. Sync and
  ;; completed nonempty Executes end it. Errors discard execution state.
  (let ((state *extended-query-state*) (*extended-execute-keep-deadline-p* nil))
    (with-backend-query-execution (:cleanup :dispatch)
      (handler-case
          (progn
            (when (extended-query-state-statement-deadline state)
              (setf (backend-statement-deadline *backend*)
                    (extended-query-state-statement-deadline state)))
            (if (extended-bind-spool-p payload)
                (unless (and (= type-byte (char-code #\B))
                             (frontend-frame-envelope-valid-p length-bytes payload))
                  (malformed-protocol-message "invalid spooled Bind frame"))
                (validate-frontend-frame type-byte length-bytes payload))
            (when (and (eq *live-operation-current-lane* :drain)
                       (/= type-byte (char-code #\S)))
              (ereport "0A000" "extended query cannot start work during reload drain"))
            (arm-statement-timeout)
            (check-for-interrupts)
            (unless (= type-byte (char-code #\S))
              (setf (extended-query-state-in-cycle-p state) t))
            (unless (and (extended-query-state-ignore-until-sync state)
                         (/= type-byte (char-code #\S)))
              (flet ((dispatch (operation)
                       (extended-apply-operation stream operation payload)))
                (declare (dynamic-extent #'dispatch))
                (if (extended-bind-spool-p payload)
                    (progn
                      (extended-verify-bind-spool payload)
                      (dispatch (extended-parse-bind-spool payload)))
                    (call-with-parsed-extended-frame (code-char type-byte) payload #'dispatch))))
            (setf (extended-query-state-statement-deadline state)
                  (unless (or (= type-byte (char-code #\S))
                              (and (= type-byte (char-code #\E))
                                   (not *extended-execute-keep-deadline-p*)))
                    (backend-statement-deadline *backend*))))
        (error (condition)
          (when (fatal-error-p condition) (error condition))
          (let ((implicit (extended-query-state-implicit-p state)))
            (note-query-error)
            (when *physical-slot-cold-cleanup-owner*
              (send-error-response stream condition)
              (finish-output stream)
              (return-from handle-extended-query-frame :terminate))
            (setf (extended-query-state-statement-deadline state) nil
                  (extended-query-state-executed-in-cycle-p state) nil)
            (clear-backend-extended-portals :discard-observations-p t)
            (when implicit
              (abort-and-restore-session *backend* stream))
            (setf (extended-query-state-implicit-p state) nil
                  (extended-query-state-ignore-until-sync state) t)
            (send-error-response stream condition)
            (when (= type-byte (char-code #\S))
              (setf (extended-query-state-ignore-until-sync state) nil
                    (extended-query-state-in-cycle-p state) nil)
              (send-ready-for-query stream (transaction-status-char))))))))
  :continue)

(defun handle-extended-implicit-simple-query (stream type-byte length-bytes payload)
  "Run a Simple Query while an extended implicit transaction is still open."
  (let ((state *extended-query-state*) (backend *backend*) (completed nil) (cleaned nil))
    (with-backend-query-execution (:backend backend :cleanup :dispatch)
      (let* ((message (decode-frontend-message type-byte length-bytes payload))
             (query (query-string message)))
        (extended-drop-portal state "")
        (remhash "" (extended-query-state-statements state))
        (setf (extended-query-state-statement-deadline state) nil)
        (multiple-value-bind (statements parsed-p)
            (exec-simple-query stream query :prepare-only-p t
                                            :start-execution-p nil :finish-execution-p nil)
          (when (and parsed-p
                     (not (every (lambda (statement)
                                   (member (getf statement :type)
                                           '(:select :insert :update :delete :merge :set :reset :show :do :deallocate
                                             :begin :commit :rollback)))
                                 statements)))
            (setf parsed-p nil)
            (send-error-response stream
                                 (make-condition 'pg-error :sqlstate "0A000"
                                                           :message "utility command in an extended implicit transaction is not supported")))
          (when (and parsed-p (eq *live-operation-current-lane* :drain))
            (let ((ending (position-if #'transaction-ending-statement-p statements)))
              (when (and ending (< (1+ ending) (length statements)))
                (setf parsed-p nil)
                (send-error-response stream
                                     (make-condition 'pg-error :sqlstate "0A000"
                                                               :message "mixed query suffix cannot run during reload drain")))))
          (when parsed-p
            (let ((*extended-simple-multi-p* (not (null (rest statements))))
                  (*deferred-command-completes* nil))
              (multiple-value-bind (result ok)
                  (exec-simple-query stream query :statements statements
                                                  :start-execution-p nil :finish-execution-p nil)
                (declare (ignore result))
                (setf completed ok))
              (when completed
                (handler-case
                    (progn
                      (when (and *extended-simple-multi-p*
                                 (eq (backend-state backend) :in-progress)
                                 (not (backend-explicit backend)))
                        (commit-transaction))
                      (dolist (response (nreverse *deferred-command-completes*))
                        (apply #'send-command-complete response)))
                  (error (condition)
                    (when (fatal-error-p condition) (error condition))
                    (setf completed nil)
                    (unless (backend-explicit backend)
                      (abort-and-restore-session backend stream))
                    (clear-backend-extended-portals)
                    (setf (extended-query-state-implicit-p state) nil cleaned t)
                    (send-error-response stream condition))))))
          (unless (or completed cleaned)
            (unless (backend-explicit backend)
              (abort-and-restore-session backend stream)))
          (when (or (not completed) (eq (backend-state backend) :idle)
                    (backend-explicit backend))
            (setf (extended-query-state-implicit-p state) nil
                  (extended-query-state-executed-in-cycle-p state) nil)
            (when (or (not completed) (eq (backend-state backend) :idle))
              (clear-backend-extended-portals)))
          (send-ready-for-query stream (transaction-status-char))))))
  :continue)

(defun extended-frontend-frame-p (type-byte)
  (find (code-char type-byte) "PBESCHD"))

(defun %dispatch-frontend-frame (stream type-byte length-bytes payload)
  "Admit a raw frame before protocol validation."
  (when (and (eq (backend-replication-mode *backend*) :physical)
             (not (string= (backend-startup-user *backend*) "postgres"))
             (not (member (code-char type-byte) '(#\Q #\X))))
    (ereport-fatal "08P01" "physical replication requires simple-query protocol"))
  (cond
    ((and *extended-query-state*
          (extended-query-state-ignore-until-sync *extended-query-state*)
          (not (member (code-char type-byte) '(#\S #\X))))
     (unless (frontend-frame-envelope-valid-p length-bytes payload)
       (with-live-operation-query-dispatch (t)
         (validate-frontend-frame type-byte length-bytes payload)))
     :continue)
    ;; Query dispatch needs its byte-only classifier first so an already-active
    ;; transaction can still send COMMIT/ROLLBACK while reload drains.
    ((and (= type-byte (char-code #\Q))
          (member (backend-replication-mode *backend*) '(:database :physical))
          (or (eq (backend-replication-mode *backend*) :physical)
              (replication-query-payload-p payload)))
     (handle-replication-query-frame stream type-byte length-bytes payload)
     :continue)
    ((= type-byte (char-code #\Q))
     (when (and *extended-query-state* (extended-query-state-implicit-p *extended-query-state*)
                (not (extended-query-state-executed-in-cycle-p *extended-query-state*)))
       (with-live-operation-query-dispatch (t)
         (validate-frontend-frame type-byte length-bytes payload)
         (when (eq (backend-state *backend*) :in-progress) (commit-transaction))
         (setf (extended-query-state-implicit-p *extended-query-state*) nil
               (extended-query-state-executed-in-cycle-p *extended-query-state*) nil)
         (clear-backend-extended-portals)))
     (if (and *extended-query-state* (extended-query-state-implicit-p *extended-query-state*))
         (handle-extended-implicit-simple-query stream type-byte length-bytes payload)
         (prog1 (handle-simple-query-frame stream type-byte length-bytes payload)
           (when *extended-query-state*
             (setf (extended-query-state-statement-deadline *extended-query-state*) nil))
           (when (and *extended-query-state*
                      (member (backend-state *backend*) '(:idle :aborted)))
             (when (eq (backend-state *backend*) :idle)
               (setf (extended-query-state-implicit-p *extended-query-state*) nil))
             (clear-backend-extended-portals)))))
    ;; COPY messages already queued by a client may outlive a failed COPY.
    ((find (code-char type-byte) "dcf")
     (with-live-operation
       (validate-frontend-frame type-byte length-bytes payload)
       :continue))
    ((extended-frontend-frame-p type-byte)
     (handle-extended-query-frame stream type-byte length-bytes payload))
    ;; A captured active session may terminate during drain so its transaction
    ;; cleanup can complete. Idle sessions wait for ordinary admission.
    ((= type-byte (char-code #\X))
     (with-live-operation-query-dispatch (t)
       (validate-frontend-frame type-byte length-bytes payload)
       :terminate))
    ((and *extended-query-state* (extended-query-state-in-cycle-p *extended-query-state*))
     (handle-extended-query-frame stream type-byte length-bytes payload))
    ((not (frontend-frame-envelope-valid-p length-bytes payload))
     ;; Bad frame shape must reach fatal validation during drain so it can
     ;; release any transaction holding up the reload.
     (with-live-operation-query-dispatch (t)
       (validate-frontend-frame type-byte length-bytes payload)
       :continue))
    (t
     (with-live-operation
       (validate-frontend-frame type-byte length-bytes payload)
       (malformed-protocol-message "unsupported frontend message type")))))

(defun dispatch-frontend-frame (stream type-byte length-bytes payload)
  "Dispatch a frame, then drain recycling without waiting for admission or owner exit.
Preserve all dispatch values, including secondary values, for the caller."
  (let ((*extended-query-state*
          (or *extended-query-state* (extended-query-state-for-backend *backend*))))
    (multiple-value-call
        (lambda (&rest results)
          (declare (dynamic-extent results))
          (unless (eq (first results) :terminate) (wal-finish-pending-slot-recycling))
          (values-list results))
      (%dispatch-frontend-frame stream type-byte length-bytes payload))))

;;; ---- backend loop ----

(defun read-backend-frame (stream header bodies)
  "Return the type byte, length word and body, or NIL at initial EOF.
Leave missing fields NIL for admitted validation, including a short body
or invalid length. Unlike READ-MESSAGE-FRAME, return a large Bind's byte
count without consuming it so the caller can spool it. Short extended
messages borrow exact-size storage through dispatch. Names and SQL are
decoded strings. Bind decodes text and copies binary fields before publication."
  (declare (type (simple-array (unsigned-byte 8) (4)) header)
           (type simple-vector bodies)
           (inline bytes-to-u32)
           (optimize (speed 3)))
  (with-backend-client-read-wait
    (let ((type (read-byte stream nil nil)))
      (unless type (return-from read-backend-frame nil))
      (unless (= 4 (read-sequence header stream))
        (return-from read-backend-frame (values type nil nil)))
      (let* ((length (bytes-to-u32 header 0))
             (size (- length 4)))
        (values type header
                (cond ((not (<= 4 length +max-query-message-size+)) nil)
                      ((and (= type (char-code #\B)) (> length (* 1024 1024))) size)
                      ((and (< size (length bodies))
                            (or (zerop size) (member (code-char type) '(#\B #\E #\P #\C #\D))))
                       (let ((buffer (or (svref bodies size)
                                         (setf (svref bodies size)
                                               (make-array size :element-type '(unsigned-byte 8))))))
                         (when (or (zerop size) (= size (read-sequence buffer stream))) buffer)))
                      (t (read-exact-bytes stream size))))))))

(defun backend-loop (stream)
  "Process frontend messages until termination or suppressed output closes the session."
  (let ((*backend-mutex-spins* nil)
        (*simple-scan-cache* (list nil))
        (*simple-range-cache* (list nil))
        (*simple-dml-cache* (list nil))
        (*simple-query-parses* (make-array 16 :initial-element nil))
        (*simple-query-token-buffer* nil)
        (*session-index-leaf-scratch* (list nil))
        (*session-index-branches* nil)
        (*session-toast-index* :cold)
        (*session-visibility-probe* :cold)
        (*session-query-owner-scratch* (list nil))
        (*session-dml-scratch* (make-dml-scratch))
        (header (make-array 4 :element-type '(unsigned-byte 8)))
        (bodies (make-array 256 :initial-element nil)))
    (loop
      (when *physical-slot-cold-cleanup-owner* (return))
      (when (wal-sender-backend-stopping-p *backend*)
        (ereport-fatal "57P01" "WAL sender is stopping"))
      (check-backend-frontend-output)
      (multiple-value-bind (type length-bytes payload) (read-backend-frame stream header bodies)
        (unless type (return))
        ;; Extended queries amortize local frame admission and validated
        ;; catalog and branch reads even on a single connection. The
        ;; unlocked backend count remains only a scheduling hint.
        (if (or (> *n-backends* 1) (extended-frontend-frame-p type))
            (setf *backend-mutex-spins* (or *backend-mutex-spins* +mutex-spin-limit+)
                  *session-index-branches* (or *session-index-branches* :cold))
            (setf *backend-mutex-spins* nil *session-index-branches* nil))
        (flet ((dispatch (body)
                 (when (eq (dispatch-frontend-frame stream type length-bytes body) :terminate)
                   (return))))
          (if (integerp payload)
              (let ((complete nil))
                (unwind-protect
                     (call-with-extended-bind-spool
                      stream payload
                      (lambda (spool crc)
                        (setf complete t)
                        (dispatch (make-extended-bind-spool :stream spool :size payload :crc crc))))
                  (unless complete (close stream :abort t))))
              (dispatch payload)))))))
