;;;; Dispatch replication commands after the sender implementations are loaded.

(in-package #:pg)

(defun parse-replication-command (query)
  (let* ((words (replication-command-words query))
         (verb (and words (string-upcase (first words)))))
    (cond
      ((equal verb "IDENTIFY_SYSTEM")
       (unless (= (length words) 1)
         (ereport "42601" "IDENTIFY_SYSTEM does not accept options"))
       (make-logical-replication-command :type :identify))
      ((equal verb "SHOW")
       (unless (= (length words) 2) (ereport "42601" "expected SHOW setting"))
       (make-logical-replication-command
        :type :show :options (list (cons "name" (replication-command-identifier (second words))))))
      ((equal verb "TIMELINE_HISTORY") (parse-timeline-history-command words))
      ((equal verb "BASE_BACKUP_NATIVE") (parse-native-physical-backup words))
      ((assoc verb *physical-backup-lease-wire-verbs* :test #'equal)
       (parse-native-backup-lease-command words))
      ((equal verb "PREPARE_FOLLOW") (parse-native-physical-prepare words))
      ((equal verb "PROVE_RETAINED") (parse-native-physical-prove-retained words))
      ((equal verb "IDENTIFY_REWIND_ORIGIN")
       (unless (= (length words) 1) (ereport "42601" "IDENTIFY_REWIND_ORIGIN does not accept options"))
       (make-logical-replication-command :type :physical-identify-rewind-origin))
      ((equal verb "RELEASE_FOLLOW") (parse-native-physical-release words))
      ((equal verb "RELEASE_BOOTSTRAP") (parse-native-physical-bootstrap-release words))
      ((equal verb "CREATE_REPLICATION_SLOT") (parse-create-replication-slot words))
      ((equal verb "DROP_REPLICATION_SLOT")
       (unless (or (= (length words) 2)
                   (and (= (length words) 3) (string-equal (third words) "WAIT")))
         (ereport "42601" "expected DROP_REPLICATION_SLOT name [WAIT]"))
       (let ((name (replication-command-identifier (second words))))
         (unless (wal-valid-replication-slot-name-p name)
           (ereport "42602" "invalid replication slot name ~s" name))
         (make-logical-replication-command :type :drop :slot-name name
                                           :options (when (third words)
                                                      (list (cons "wait" t))))))
      ((and (equal verb "START_REPLICATION")
            (not (and (>= (length words) 4) (string-equal (fourth words) "LOGICAL"))))
       (parse-native-physical-start words))
      ((equal verb "START_REPLICATION")
       (unless (and (<= 5 (length words))
                    (string-equal (second words) "SLOT")
                    (string-equal (fourth words) "LOGICAL"))
         (ereport "42601" "expected START_REPLICATION SLOT name LOGICAL lsn"))
       (let ((name (replication-command-identifier (third words))))
         (unless (wal-valid-replication-slot-name-p name)
           (ereport "42602" "invalid replication slot name ~s" name))
         (multiple-value-bind (version options)
             (parse-start-replication-options (nthcdr 5 words))
           (make-logical-replication-command
            :type :start :slot-name name
            :requested-lsn (parse-replication-start-lsn (fifth words))
            :protocol-version version :options options))))
      (t (ereport "42601" "unsupported replication command")))))

(defun replication-result-columns ()
  (mapcar (lambda (name)
            (make-result-column :name name :type-oid +textoid+ :typlen -1))
          '("slot_name" "consistent_point" "snapshot_name" "output_plugin")))

(defun identify-replication-system (stream)
  "Return system identity and a WAL position paired with its timeline.
On a standby, receipt ahead of replay is reported only on the replay timeline."
  (send-row-description
   stream (list (make-result-column :name "systemid" :type-oid +textoid+ :typlen -1)
                (make-result-column :name "timeline" :type-oid +int8oid+ :typlen 8)
                (make-result-column :name "xlogpos" :type-oid +textoid+ :typlen -1)
                (make-result-column :name "dbname" :type-oid +textoid+ :typlen -1)))
  (multiple-value-bind (flushed timeline)
      (if (recovery-in-progress-p) (physical-recovery-identify-position)
          (sb-thread:with-mutex (*wal-lock*) (values *wal-durable-lsn* *wal-insert-timeline*)))
    (send-data-row-text
     stream (list (format nil "~d" (catalog-system-identifier)) (format nil "~d" timeline)
                  (wal-format-lsn flushed)
                  (unless (eq (backend-replication-mode *backend*) :physical)
                    (backend-database *backend*)))))
  (send-command-complete stream "IDENTIFY_SYSTEM")
  (send-ready-for-query stream (transaction-status-char)))

(defun send-create-replication-slot-result (stream name boundary token &optional (plugin "pg_lisp"))
  (send-row-description stream (replication-result-columns))
  (send-data-row-text
   stream (list name (wal-format-lsn boundary) token plugin))
  (send-command-complete stream "CREATE_REPLICATION_SLOT")
  (send-ready-for-query stream (transaction-status-char)))

(defun create-replication-slot-command (stream command)
  (let* ((name (logical-replication-command-slot-name command))
         (plugin (logical-replication-command-plugin command))
         (snapshot (logical-replication-command-snapshot-action command))
         (*wal-new-slot-profile*
           (if (assoc "binary_bytea" (logical-replication-command-options command) :test #'equal)
               :binary-bytea :text))
         (replace-pending-p
           (not (null (assoc "replace_pending" (logical-replication-command-options command)
                             :test #'equal)))))
    ;; Drain before the lifecycle mutex: an older writer may need it to finish.
    (call-with-logical-capture-armed
     (lambda ()
       ;; Serialize DROP until the success row is sent.
       (sb-thread:with-mutex (*logical-slot-lifecycle-lock*)
         (when replace-pending-p
           (handler-case
               (wal-drop-replication-slot name nil
                                          (database-oid (current-database)))
             (pg-error (condition)
               (unless (string= "42704" (pg-error-sqlstate condition))
                 (error condition)))))
         (multiple-value-bind (boundary token)
             (if (wal-native-slot-plugin-p plugin)
                 (create-exported-logical-snapshot-slot name plugin)
                 (create-standard-logical-slot name snapshot))
           (send-create-replication-slot-result stream name boundary token plugin))))
     :activation (make-wal-logical-info-activation
                  :slot-name name :replace-pending-p replace-pending-p))))

(defun drop-replication-slot-command (stream command)
  (let ((name (logical-replication-command-slot-name command))
        (wait-p (assoc "wait" (logical-replication-command-options command)
                       :test #'equal)))
    (loop
      (check-for-interrupts)
      (when (handler-case
                (with-live-operation
                  ;; Never retain the lifecycle lock or reload admission while
                  ;; WAIT sleeps for an active sender to release its slot.
                  (sb-thread:with-mutex (*logical-slot-lifecycle-lock*)
                    (wal-drop-replication-slot name)
                    (release-exported-logical-snapshot-for-slot name))
                  t)
              (pg-error (condition)
                (unless (and wait-p (equal "55006" (pg-error-sqlstate condition)))
                  (error condition))
                nil))
        (return))
      (sleep 0.01))
    (with-live-operation
      (send-command-complete stream "DROP_REPLICATION_SLOT")
      (send-ready-for-query stream (transaction-status-char)))))

(defun require-physical-replication-command-privilege (backend command-type)
  (when (eq (backend-replication-mode backend) :physical)
    (let* ((user (backend-startup-user backend))
           (role (authentication-committed-role user)))
      (unless (or (if role (pg-role-replication-p role) (string= user "postgres"))
                  (and (role-can-rewind-native-p role)
                       (member command-type
                               '(:identify :timeline-history :show :physical-identify-rewind-origin
                                 :physical-lease-capture-rewind :physical-lease-replay-rewind
                                 :physical-lease-prove-rewind :physical-lease-status
                                 :physical-lease-prepare-follow :physical-lease-cancel-follow
                                 :physical-lease-handoff :physical-lease-abort
                                 :physical-lease-cleanup-selected))))
        (ereport "42501" "command is outside the native rewind replication scope")))))

(defun validate-replication-command-context (command)
  "Enforce transaction and recovery restrictions before touching replication state."
  (when (eq (backend-state *backend*) :aborted)
    (ereport "25P02"
             "current transaction is aborted, commands ignored until end of transaction block"))
  (require-physical-replication-command-privilege *backend* (logical-replication-command-type command))
  (check-recovery-available)
  (when (and (eq (backend-replication-mode *backend*) :physical)
             (member (logical-replication-command-type command) '(:create :start)))
    (ereport "55000" "logical decoding requires a database connection"))
  ;; Cleanup is admitted during recovery and still checks its exact owner.
  ;; Other guarded commands retain their recovery write guard.
  (unless (member (logical-replication-command-type command) '(:identify :timeline-history :show :physical-release :physical-bootstrap-release
                                                               :physical-lease-status :physical-lease-abort :physical-lease-cancel-follow
                                                               :physical-lease-cleanup-selected))
    (prevent-recovery-write "logical replication state change"))
  (when (and (eq (logical-replication-command-type command) :create)
             (eq (logical-replication-command-snapshot-action command) :export)
             (backend-explicit *backend*))
    (ereport "25001" "EXPORT_SNAPSHOT cannot run inside a transaction block"))
  (when (and (member (logical-replication-command-type command) '(:start :physical-start :physical-backup :physical-prepare :physical-prove :physical-release :physical-bootstrap-release :timeline-history
                                                                  :physical-lease-capture :physical-lease-status :physical-lease-abort :physical-lease-handoff
                                                                  :physical-lease-cleanup-selected
                                                                  :physical-lease-prepare-follow :physical-lease-cancel-follow
                                                                  :physical-lease-prove-rewind :physical-lease-capture-rewind :physical-lease-replay-rewind
                                                                  :physical-identify-rewind-origin))
             (backend-explicit *backend*))
    (ereport "25001" "~a cannot run inside a transaction block"
             (case (logical-replication-command-type command)
               (:timeline-history "TIMELINE_HISTORY")
               (:physical-backup "BASE_BACKUP_NATIVE")
               (:physical-lease-capture "CAPTURE_BACKUP_NATIVE")
               (:physical-lease-capture-rewind "CAPTURE_REWIND_NATIVE")
               (:physical-lease-replay-rewind "REPLAY_REWIND_NATIVE")
               (:physical-lease-status "BACKUP_LEASE_STATUS")
               (:physical-lease-abort "BACKUP_LEASE_ABORT")
               (:physical-lease-handoff "BACKUP_LEASE_HANDOFF")
               (:physical-lease-cleanup-selected "BACKUP_LEASE_CLEANUP_SELECTED")
               (:physical-lease-prepare-follow "BACKUP_LEASE_PREPARE_FOLLOW")
               (:physical-lease-cancel-follow "BACKUP_LEASE_CANCEL_FOLLOW")
               (:physical-lease-prove-rewind "BACKUP_LEASE_PROVE_REWIND")
               (:physical-prepare "PREPARE_FOLLOW")
               (:physical-prove "PROVE_RETAINED")
               (:physical-identify-rewind-origin "IDENTIFY_REWIND_ORIGIN")
               (:physical-release "RELEASE_FOLLOW")
               (:physical-bootstrap-release "RELEASE_BOOTSTRAP")
               (otherwise "START_REPLICATION")))))

(defun handle-replication-query-frame (stream type-byte length-bytes payload)
  (with-backend-query-execution (:backend *backend* :cleanup :query-state)
    (handler-case
        (let* ((query
                 (with-live-operation
                   (query-string (decode-frontend-message type-byte length-bytes payload)
                                 :compact-ascii-p nil)))
               (command (with-live-operation
                          (progn
                            (when (and (eq (backend-replication-mode *backend*) :physical)
                                       (not (replication-query-payload-p payload)))
                              (ereport "0A000" "cannot execute SQL in a physical replication connection"))
                            (parse-replication-command query)))))
          (with-live-operation (validate-replication-command-context command))
          (case (logical-replication-command-type command)
            (:identify
             (with-live-operation (identify-replication-system stream)))
            (:show
             (with-live-operation
               (let ((name (cdr (assoc "name" (logical-replication-command-options command) :test #'string=))))
                 (when (and (not (string= (backend-startup-user *backend*) "postgres"))
                            (not (member name '("wal_segment_size" "data_directory_mode") :test #'string-equal)))
                   (ereport "42501" "setting is outside the replication SQL scope"))
                 (exec-show stream (list :name name)))
               (send-ready-for-query stream (transaction-status-char))))
            (:timeline-history
             (with-live-operation
               (send-timeline-history stream
                                      (cdr (assoc "timeline" (logical-replication-command-options command)
                                                  :test #'string=)))))
            (:create
             (with-live-operation
               (create-replication-slot-command stream command)))
            (:drop (drop-replication-slot-command stream command))
            (:physical-start (start-native-physical-replication stream command))
            (:physical-backup (start-native-physical-backup stream command))
            ((:physical-lease-capture :physical-lease-capture-rewind)
             (start-native-backup-lease-capture stream command))
            (:physical-lease-replay-rewind (start-native-rewind-replay stream command))
            ((:physical-lease-status :physical-lease-abort :physical-lease-handoff
                                     :physical-lease-cleanup-selected
              :physical-lease-prepare-follow :physical-lease-cancel-follow :physical-lease-prove-rewind)
             (execute-native-backup-lease-command stream command))
            (:physical-prepare (prepare-native-physical-follow stream command))
            (:physical-prove (prove-native-physical-retained stream command))
            (:physical-identify-rewind-origin (identify-native-rewind-origin stream))
            (:physical-release (release-native-physical-follow stream command))
            (:physical-bootstrap-release (release-native-physical-bootstrap stream command))
            (:start
             (start-logical-replication
              stream (logical-replication-command-slot-name command)
              (logical-replication-command-requested-lsn command) command))))
      (pg-error (condition)
        (if (fatal-error-p condition)
            (error condition)
            (with-live-operation-captured-backend-cleanup
              (note-query-error)
              (send-error-response stream condition)
              (send-ready-for-query stream (transaction-status-char))))))))
