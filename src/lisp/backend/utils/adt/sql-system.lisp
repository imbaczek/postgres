;;;; Session, signaling, sequence and replication functions over backend state.

(in-package #:pg)

;;; Backend signaling takes an integer PID and a bigint timeout.
;;; The strict builtin evaluator handles NULL before coercion.

(defun admin-pid-arg (value)
  (let ((n (cond
             ((integerp value) value)
             ((stringp value)
              (handler-case-nonfatal
               (parse-integer value :junk-allowed nil)
               (e
                (ereport "22P02"
                         "invalid input syntax for type integer: \"~a\""
                         value))))
             (t (ereport "22P02"
                         "invalid input syntax for type integer: \"~a\""
                         value)))))
    (unless (<= +int4-min+ n +int4-max+)
      (ereport "22003" "integer out of range"))
    n))

(defun sql-cancel-backend (pid)
  (admin-cancel-backend (admin-pid-arg pid)))

(defun admin-timeout-arg (value)
  (let ((n (cond
             ((integerp value) value)
             ((stringp value)
              (handler-case-nonfatal
               (parse-integer value :junk-allowed nil)
               (e
                (ereport "22P02"
                         "invalid input syntax for type bigint: \"~a\""
                         value))))
             (t (ereport "22P02"
                         "invalid input syntax for type bigint: \"~a\""
                         value)))))
    (unless (<= +int8-min+ n +int8-max+)
      (ereport "22003" "bigint out of range"))
    n))

(defun sql-last-wal-receive-lsn ()
  (or (getf *physical-recovery-state* :receive-lsn) +null+))

(defun sql-last-wal-replay-lsn ()
  (or *last-replay-lsn* +null+))

(defun check-sql-current-wal-position ()
  "Reject the current WAL position functions on a server in recovery."
  (when (recovery-in-progress-p)
    (ereport "55000" "recovery is in progress"
             :hint "WAL control functions cannot be executed during recovery.")))

(defun sql-create-restore-point (name)
  "Only a superuser may create a durable restore point on the primary."
  (sql-strict-let ((name name))
    (unless (nth-value 1 (sql-current-role-identity))
      (ereport "42501" "permission denied for function pg_create_restore_point"))
    (check-sql-current-wal-position)
    (when (eq *wal-level* :minimal)
      (ereport "55000" "WAL level not sufficient for creating a restore point"))
    (unless (and (<= 1 (length (string->bytes name)) 63) (not (find (code-char 0) name)))
      (ereport "22023" "restore point name must contain 1 to 63 non-NUL bytes"))
    (wal-create-restore-point name)))

(defun sql-current-wal-lsn ()
  (check-sql-current-wal-position)
  (sb-thread:with-mutex (*wal-lock*)
    (wal-current-written-lsn-under-lock)))

(defun sql-current-wal-insert-lsn ()
  "Return the end of the last inserted WAL record on the primary."
  (check-sql-current-wal-position)
  *wal-end-lsn*)

(defun sql-current-wal-flush-lsn ()
  (check-sql-current-wal-position)
  *wal-durable-lsn*)

(defun sql-last-xact-replay-timestamp ()
  (let ((timestamp (or *last-replay-xact-timestamp* 0)))
    (if (zerop timestamp) +null+ timestamp)))

(defun sql-logical-replica-identity-columns (table-name)
  (with-write-lock
    (let ((table (and (stringp table-name) (lookup-table table-name))))
      (unless table
        (ereport "42P01" "relation \"~a\" does not exist" table-name))
      (format nil "~{~d~^,~}"
              (sort (copy-list (logical-project-identity
                                (logical-live-column-slots table)
                                (logical-table-replica-identity table)))
                    #'<)))))

(defun sql-logical-publication-definition (name)
  (with-write-lock
    (let ((publication (lookup-publication name))
          (db (current-database)))
      (unless publication
        (ereport "42704" "publication \"~a\" does not exist" name))
      (catalog-readable-data-string (publication-definition-data publication db)))))

(defun sql-logical-table-definition (name)
  (with-write-lock
    (let ((table (lookup-table name)))
      (unless table
        (ereport "42P01" "table \"~a\" does not exist" name))
      (when (pg-class-view-definition table)
        (ereport "42809" "relation \"~a\" is a view" name))
      (require-ordinary-table table "logical table export")
      (catalog-table-definition-sql table))))

(defun sql-logical-sequence-state (name)
  (with-write-lock
    (let ((sequence (lookup-sequence name)))
      (unless sequence
        (ereport "42P01" "sequence \"~a\" does not exist" name))
      (catalog-readable-data-string
       (list :name (pg-sequence-name sequence)
             :oid (pg-sequence-oid sequence)
             :start (pg-sequence-start-value sequence)
             :increment (pg-sequence-increment sequence)
             :min (pg-sequence-min-value sequence)
             :max (pg-sequence-max-value sequence)
             :last (pg-sequence-last-value sequence)
             :called (pg-sequence-called-p sequence))))))

(defun sql-logical-replication-bootstrap ()
  (with-write-lock
    (catalog-readable-data-string
     (catalog-replication-bootstrap-data (current-database) *current-snapshot* t))))

(defun sql-backend-pid ()
  (if *backend* (backend-pid *backend*) 0))

(defun sql-current-xact-id ()
  "Assign and return the current top-level transaction ID."
  (prevent-recovery-primary-operation "pg_current_xact_id()")
  (get-current-top-xid))

(defun sql-current-xact-id-if-assigned ()
  "Read the current top-level transaction ID without assigning it."
  (or (backend-xid *backend*) +null+))

(defun sql-txid-current ()
  "Return the backend's top-level transaction ID, assigning it at execution.
Reject recovery before assignment. The deprecated SQL int8 result interprets
the full 64-bit ID as a signed value."
  (let ((xid (sql-current-xact-id)))
    (if (logbitp 63 xid) (- xid (ash 1 64)) xid)))

(defun sql-version ()
  (format nil "PostgreSQL ~a (pg-lisp 0.1)" *server-version*))

(defun sql-lisp-runtime ()
  (format nil "~a ~a" (lisp-implementation-type) (lisp-implementation-version)))

(defun sql-cluster-identity ()
  (catalog-cluster-identity *catalog*))

(defun sql-logical-transactional-ddl-supported ()
  "Reject a publisher hierarchy before subscriber setup can alter either endpoint."
  (with-write-lock-if-needed
    (require-unpartitioned-session "logical subscription publisher"))
  (wal-native-slot-plugin-p "pg_lisp_transactional"))

(defun sql-current-database ()
  (backend-database *backend*))

(defun sql-system-user ()
  "Return the connection's authenticated identity, or SQL NULL for trust."
  (or (and *backend* (backend-authenticated-system-user *backend*)) +null+))

(defun sql-terminate-backend (pid &optional (timeout 0))
  (admin-terminate-backend (admin-pid-arg pid) (admin-timeout-arg timeout)))

(defun sql-nextval (name &optional expected-oid)
  (unless (stringp name) (ereport "42883" "nextval expects one sequence name string"))
  (if expected-oid
      (sequence-nextval name expected-oid)
      (sequence-nextval (check-sequence-function-relation name t))))

(defun sql-currval (name &optional expected-oid)
  (unless (stringp name) (ereport "42883" "currval expects one sequence name string"))
  (if expected-oid
      (with-write-lock-if-needed
        (sequence-currval name expected-oid))
      (sequence-currval (check-sequence-function-relation name t))))

(defun sql-setval (name value &optional (is-called t) expected-oid)
  (unless (and (stringp name) (integerp value) (member is-called '(t nil)))
    (ereport "42883" "setval expects a sequence name, int8 value, and optional boolean"))
  (if expected-oid
      (sequence-setval name value is-called expected-oid)
      (sequence-setval (check-sequence-function-relation name t) value is-called)))

(defun view-call-sequence-oid (call)
  (let ((name (first (third call))))
    (when (eq (first name) :const)
      (when (getf (cddr name) :view-missing-regclass-oid)
        (ereport "XX000" "could not open relation with OID ~d"
                 (getf (cddr name) :view-missing-regclass-oid)))
      (when (getf (cddr name) :view-nonsequence-oid)
        (ereport "42809" "\"~a\" is not a sequence" (second name)))
      (getf (cddr name) :view-sequence-oid))))

(defun sequence-call-target (call argument)
  "Return the name and admitted OID used by the sequence primitives."
  (unless (integerp argument)
    (return-from sequence-call-target (values argument (view-call-sequence-oid call))))
  (with-write-lock-if-needed
    (let* ((system (sql-system-relation-definition argument))
           (name (or (and system (sql-system-relation-descriptor-name system))
                     (sql-public-relation-name-by-oid argument (current-database))))
           (sequence (and name (not system) (lookup-sequence name))))
      (unless name
        (ereport "XX000" "could not open relation with OID ~d" argument))
      (unless (and sequence (= (pg-sequence-oid sequence) argument))
        (ereport "42809" "\"~a\" is not a sequence" name))
      (values name argument))))

(defun eval-sql-nextval (call arguments)
  (multiple-value-bind (name oid) (sequence-call-target call (first arguments))
    (sql-nextval name oid)))

(defun eval-sql-currval (call arguments)
  (multiple-value-bind (name oid) (sequence-call-target call (first arguments))
    (sql-currval name oid)))

(defun eval-sql-setval (call arguments)
  (destructuring-bind (name value &optional (is-called t)) arguments
    (multiple-value-bind (target oid) (sequence-call-target call name)
      (sql-setval target value is-called oid))))
