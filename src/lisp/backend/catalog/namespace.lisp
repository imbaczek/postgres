;;;; namespace.lisp -- name resolution helpers.

(in-package #:pg)

(defstruct sql-record fields values)

(defparameter +partition-tree-result-fields+
  '(("relid" :regclass) ("parentrelid" :regclass)
    ("isleaf" :bool) ("level" :int4))
  "SQL result fields shared by pg_partition_tree and its catalog metadata.")

(defparameter +physical-slot-create-result-fields+
  '(("slot_name" :name) ("lsn" :pg-lsn)))

(defparameter +physical-slot-advance-result-fields+
  '(("slot_name" :name) ("end_lsn" :pg-lsn)))

(defparameter +rewind-stat-file-result-fields+
  '(("size" :int8) ("access" :timestamptz) ("modification" :timestamptz)
    ("change" :timestamptz) ("creation" :timestamptz) ("isdir" :bool)))

(defparameter +control-checkpoint-result-fields+
  '(("checkpoint_lsn" :pg-lsn) ("redo_lsn" :pg-lsn) ("redo_wal_file" :text)
    ("timeline_id" :int4) ("prev_timeline_id" :int4)
    ("full_page_writes" :bool) ("logical_decoding" :bool) ("next_xid" :text)
    ("next_oid" :oid8) ("next_multixact_id" :xid) ("next_multi_offset" :int8)
    ("oldest_xid" :xid) ("oldest_xid_dbid" :oid) ("oldest_active_xid" :xid)
    ("oldest_multi_xid" :xid) ("oldest_multi_dbid" :oid)
    ("oldest_commit_ts_xid" :xid) ("newest_commit_ts_xid" :xid)
    ("data_page_checksum_version" :int4) ("checkpoint_time" :timestamptz))
  "Fixed 20-column SQL descriptor for pg_control_checkpoint().")

(defstruct sql-array
  ;; Elements are flat in row-major order and may contain +null+. Dimensions
  ;; and lower bounds have equal lengths; their dimension product is the element
  ;; count. Empty arrays use an empty vector and NIL for both lists.
  element-type-id
  elements
  dimensions
  lower-bounds)

(defstruct (sql-oidvector (:include sql-array)
                          (:constructor %make-sql-oidvector)))

(defun make-sql-oidvector (elements)
  "Construct the one-dimensional, zero-based layout used by oidvector."
  (%make-sql-oidvector :element-type-id :oid :elements elements
                       :dimensions (list (length elements)) :lower-bounds '(0)))

(defparameter +publication-table-result-fields+
  '(("pubid" :oid) ("relid" :oid) ("attrs" :int2vector) ("qual" :pg-node-tree)))

(defparameter +wal-sender-result-fields+
  '(("pid" :int4) ("state" :text) ("sent_lsn" :pg-lsn) ("write_lsn" :pg-lsn)
    ("flush_lsn" :pg-lsn) ("replay_lsn" :pg-lsn) ("write_lag" :interval)
    ("flush_lag" :interval) ("replay_lag" :interval) ("sync_priority" :int4)
    ("sync_state" :text) ("reply_time" :timestamptz)))

(defparameter +sql-language-catalog+
  '((:internal 12 "internal" nil nil 0 0 2246 "built-in functions")
    (:c 13 "c" nil nil 0 0 2247 "dynamically-loaded C functions")
    (:sql 14 "sql" nil t 0 0 2248 "SQL-language functions")
    (:plpgsql 15995 "plpgsql" t t 15996 15997 15998 "PL/pgSQL procedural language"))
  "Catalog identities for routine languages. PL/pgSQL uses a reserved virtual
OID because pg-lisp provides it directly without installing an extension.")

(defun sql-routine-language-oid (language)
  (second (or (assoc language +sql-language-catalog+)
              (error "Unknown routine language ~s" language))))

(defun sql-language-entry (identity)
  (if (stringp identity)
      (find identity +sql-language-catalog+ :key #'third :test #'string=)
      (find identity +sql-language-catalog+ :key #'second)))

(defun sql-language-acl (oid &optional (database (and *backend* *catalog* (current-database)))
                               (committed (and database (database-language-acls database))))
  "Read the explicitly stored ACL through the current catalog transaction."
  (when committed
    (let ((transaction (and *backend* (backend-catalog-transaction *backend*))))
      (if (and transaction (eq (catalog-transaction-database transaction) database))
          (catalog-transaction-lookup transaction :language-acl oid committed)
          (gethash oid committed)))))

(defun sql-language-acl-or-default (oid &optional (stored-acl (sql-language-acl oid)))
  "Return the effective ACL, reusing a previously read stored ACL when supplied."
  (or stored-acl (sql-acldefault (char-code #\l) +bootstrap-role-oid+)))

(defun sql-language-rows ()
  (let* ((database (and *backend* *catalog* (current-database)))
         (committed (and database (database-language-acls database))))
    (loop for (nil oid name procedural-p trusted-p handler inline validator) in +sql-language-catalog+
          collect (vector oid name +bootstrap-role-oid+ procedural-p trusted-p handler inline validator
                          (or (sql-language-acl oid database committed) +null+)))))

(defconstant +pg-read-all-stats-role-oid+ 3375)

(defun sql-visible-roles ()
  (let ((roles (and *catalog* (catalog-roles *catalog*)))
        (changes (and *backend* (backend-role-changes *backend*))))
    (append (loop for (oid name) in `((6171 "pg_database_owner")
                                      (6181 "pg_read_all_data")
                                      (6182 "pg_write_all_data")
                                      (3373 "pg_monitor")
                                      (3374 "pg_read_all_settings")
                                      (,+pg-read-all-stats-role-oid+ "pg_read_all_stats")
                                      (3377 "pg_stat_scan_tables")
                                      (4569 "pg_read_server_files")
                                      (4570 "pg_write_server_files")
                                      (4571 "pg_execute_server_program")
                                      (4200 "pg_signal_backend")
                                      (4544 "pg_checkpoint")
                                      (6337 "pg_maintain")
                                      (4550 "pg_use_reserved_connections")
                                      (6304 "pg_create_subscription")
                                      (6392 "pg_signal_autovacuum_worker"))
                  unless (or (and roles (gethash name roles))
                             (assoc name changes :test #'string=))
                    collect (make-pg-role :oid oid :name name))
            (mapcar #'third changes)
            (when roles
              (loop for role being the hash-values of roles
                    unless (assoc (pg-role-name role) changes :test #'string=)
                      collect role))
            (unless (or (and roles (gethash "postgres" roles))
                        (assoc "postgres" changes :test #'string=))
              (list (catalog-bootstrap-role))))))

(defparameter +bootstrap-role-memberships+
  `((10000 3374 3373 10 nil t t)
    (10001 ,+pg-read-all-stats-role-oid+ 3373 10 nil t t)
    (10002 3377 3373 10 nil t t))
  "OID, role, member, grantor, and ADMIN, INHERIT, and SET flags from pg_auth_members.")

(defun sql-role-memberships (&optional (roles (sql-visible-roles)))
  "Combine bootstrap grants with the grants carried by the visible roles."
  (append +bootstrap-role-memberships+ (mapcan (lambda (role) (copy-list (pg-role-memberships role))) roles)))

(defun sql-role-membership-rows ()
  (mapcar (lambda (entry) (coerce entry 'vector)) (sql-role-memberships)))

(defun sql-role-membership-p (member target mode &optional (memberships (sql-role-memberships)))
  "Follow membership grants allowed by MODE, using one visit per role."
  (let ((pending (list member))
        (visited nil))
    (loop while pending
          for role = (pop pending)
          unless (member role visited)
            do (push role visited)
               (loop for (nil granted grantee nil admin-p inherit-p set-p)
                       in memberships
                     when (and (eql grantee role)
                               (case mode (:usage inherit-p) (:set set-p) (otherwise t)))
                       do (when (and (eql granted target)
                                     (or (not (eq mode :admin)) admin-p))
                            (return-from sql-role-membership-p t))
                          (push granted pending)))
    nil))

(defconstant +sql-acl-name-limit+ 63)
(defparameter +sql-acl-privileges+
  #((#\a . "INSERT") (#\r . "SELECT") (#\w . "UPDATE") (#\d . "DELETE")
    (#\D . "TRUNCATE") (#\x . "REFERENCES") (#\t . "TRIGGER") (#\X . "EXECUTE")
    (#\U . "USAGE") (#\C . "CREATE") (#\T . "TEMPORARY") (#\c . "CONNECT")
    (#\s . "SET") (#\A . "ALTER SYSTEM") (#\m . "MAINTAIN")))

(defparameter +sql-acl-rights+ (map 'string #'car +sql-acl-privileges+))

(defun sql-acl-name-character-p (character &optional input-p)
  (let ((code (char-code character)))
    (or (<= 48 code 57) (<= 65 code 90) (<= 97 code 122)
        (= code 95) (and input-p (>= code 128)))))

(defun read-sql-acl-name (text start)
  (let ((end (length text))
        (position (or (position-if-not #'pg.sql-runtime::sql-array-space-p text :start start)
                      (length text)))
        (quoted nil)
        (bytes 0))
    (flet ((emit (character output)
             (let ((code (char-code character)))
               (incf bytes (cond ((< code #x80) 1) ((< code #x800) 2)
                                 ((< code #x10000) 3) (t 4))))
             (when (> bytes +sql-acl-name-limit+)
               (ereport "42622" "identifier too long"
                        :detail "Identifier must be less than 64 characters."))
             (write-char character output)))
      (let ((name
              (with-output-to-string (output)
                (loop while (< position end)
                      for character = (char text position)
                      do (cond ((char= character #\")
                                (incf position)
                                (if (and quoted (< position end)
                                         (char= (char text position) #\"))
                                    (progn (emit character output) (incf position))
                                    (setf quoted (not quoted))))
                               ((or quoted (sql-acl-name-character-p character t))
                                (emit character output)
                                (incf position))
                               (t (return)))))))
        (values name (or (position-if-not #'pg.sql-runtime::sql-array-space-p text :start position)
                         end))))))

(defun sql-acl-role-oid (name roles)
  (let ((role (find name roles :key #'pg-role-name :test #'string=)))
    (unless role (ereport "42704" "role \"~a\" does not exist" name))
    (pg-role-oid role)))

(defun sql-aclitem-input (text &optional (roles (sql-visible-roles)))
  "Parse a scalar ACL item and bind role names to the visible role identifiers."
  (let* ((end (length text))
         (privileges 0)
         (grant-options 0)
         (last-mode 0))
    (multiple-value-bind (name position) (read-sql-acl-name text 0)
      (unless (and (< position end) (char= (char text position) #\=))
        (unless (member name '("group" "user") :test #'string=)
          (ereport "22P02" "unrecognized key word: \"~a\"" name
                   :hint "ACL key word must be \"group\" or \"user\"."))
        (multiple-value-setq (name position) (read-sql-acl-name text position))
        (when (zerop (length name))
          (ereport "22P02" "missing name"
                   :hint "A name must follow the \"group\" or \"user\" key word.")))
      (unless (and (< position end) (char= (char text position) #\=))
        (ereport "22P02" "missing \"=\" sign"))
      (incf position)
      (loop while (< position end)
            for character = (char text position)
            for code = (char-code character)
            while (or (char= character #\*) (<= 65 code 90) (<= 97 code 122))
            do (if (char= character #\*)
                   (setf grant-options (logior grant-options last-mode))
                   (let ((index (position character +sql-acl-rights+)))
                     (unless index
                       (ereport "22P02" "invalid mode character: must be one of \"~a\""
                                +sql-acl-rights+))
                     (setf last-mode (ash 1 index))))
               (setf privileges (logior privileges last-mode))
               (incf position))
      (let ((grantee (if (zerop (length name)) 0 (sql-acl-role-oid name roles)))
            (grantor +bootstrap-role-oid+))
        (if (and (< position end) (char= (char text position) #\/))
            (progn
              (multiple-value-setq (name position) (read-sql-acl-name text (1+ position)))
              (when (zerop (length name))
                (ereport "22P02" "a name must follow the \"/\" sign"))
              (setf grantor (sql-acl-role-oid name roles)))
            (when *output-stream*
              (send-notice *output-stream* (format nil "defaulting grantor to user ID ~d" grantor)
                           "WARNING" "0L000")))
        (when (position-if-not #'pg.sql-runtime::sql-array-space-p text :start position)
          (ereport "22P02" "extra garbage at the end of the ACL specification"))
        (make-sql-aclitem :grantee grantee :grantor grantor
                          :privileges privileges :grant-options grant-options)))))

(defun sql-acl-name-output (name)
  (if (every #'sql-acl-name-character-p name)
      name
      (catalog-sql-quote-ident name)))

(defun write-sql-acl-role (oid roles output)
  (let ((role (find oid roles :key #'pg-role-oid)))
    (if role
        (write-string (sql-acl-name-output (pg-role-name role)) output)
        (princ oid output))))

(defun sql-aclitem-output (value)
  "Render an ACL item using current role names, or its numeric OIDs after a drop."
  ;; Catalog projections can already contain canonical ACL strings.
  (if (stringp value)
      value
      (let ((roles (sql-visible-roles)))
        (with-output-to-string (output)
          (unless (zerop (sql-aclitem-grantee value))
            (write-sql-acl-role (sql-aclitem-grantee value) roles output))
          (write-char #\= output)
          (loop for right across +sql-acl-rights+ for bit from 0
                do (when (logbitp bit (sql-aclitem-privileges value)) (write-char right output))
                   (when (logbitp bit (sql-aclitem-grant-options value)) (write-char #\* output)))
          (write-char #\/ output)
          (write-sql-acl-role (sql-aclitem-grantor value) roles output)))))

(defparameter +sql-default-acl-rights+
  '((#\c "" "") (#\r "" "arwdDxtm") (#\s "" "rwU") (#\d "Tc" "CTc")
    (#\f "X" "X") (#\l "U" "U") (#\L "" "rw") (#\n "" "UC")
    (#\p "" "sA") (#\t "" "C") (#\F "" "U") (#\S "" "U") (#\T "U" "U"))
  "Object abbreviation followed by PUBLIC and owner privileges in C acldefault order.")

(defun sql-acl-rights-mask (rights)
  (reduce #'logior rights
          :key (lambda (right) (ash 1 (position right +sql-acl-rights+)))
          :initial-value 0))

(defun sql-acldefault (abbreviation owner)
  "Return the built-in ACL for OWNER before applying configurable default grants."
  (let ((defaults (assoc (code-char abbreviation) +sql-default-acl-rights+)))
    (unless defaults
      (ereport "22023" "unrecognized object type abbreviation: \"~a\""
               (if (<= 32 abbreviation 126)
                   (code-char abbreviation)
                   (format nil "\\~3,'0o" abbreviation))))
    (destructuring-bind (object-type public-rights owner-rights) defaults
      (declare (ignore object-type))
      (sql-routine-metadata-array
       :aclitem
       (loop for grantee in (list 0 owner)
             for rights in (list public-rights owner-rights)
             when (plusp (length rights))
               collect (make-sql-aclitem :grantee grantee :grantor owner
                                         :privileges (sql-acl-rights-mask rights)
                                         :grant-options 0))))))

(defparameter +aclexplode-result-fields+
  '(("grantor" :oid) ("grantee" :oid) ("privilege_type" :text) ("is_grantable" :bool)))

(defun checked-sql-acl-items (acl)
  "Validate an ACL array and return its entries in storage order."
  (unless (eq (sql-array-element-type-id acl) :aclitem)
    (ereport "22023" "ACL array contains wrong data type"))
  (unless (= (length (sql-array-dimensions acl)) 1)
    (ereport "22023" "ACL arrays must be one-dimensional"))
  (let ((items (sql-array-elements acl)))
    (when (find +null+ items)
      (ereport "22004" "ACL arrays must not contain null values"))
    items))

(defun sql-acl-contains-p (acl value)
  "Find a single matching grantee and grantor with all requested rights."
  (let* ((items (checked-sql-acl-items acl))
         (roles (when (or (stringp value) (some #'stringp items))
                  (sql-visible-roles)))
         (needle (if (stringp value) (sql-aclitem-input value roles) value))
         (privileges (sql-aclitem-privileges needle))
         (options (sql-aclitem-grant-options needle)))
    (loop for entry across items
          for item = (if (stringp entry) (sql-aclitem-input entry roles) entry)
            thereis (and (= (sql-aclitem-grantee item) (sql-aclitem-grantee needle))
                         (= (sql-aclitem-grantor item) (sql-aclitem-grantor needle))
                         (= (logand (sql-aclitem-privileges item) privileges) privileges)
                         (= (logand (sql-aclitem-grant-options item) options) options)))))

(defun sql-acl-insert (acl item)
  (declare (ignore acl item))
  (ereport "0A000" "aclinsert is no longer supported"))

(defun sql-acl-remove (acl item)
  (declare (ignore acl item))
  (ereport "0A000" "aclremove is no longer supported"))

(defun make-aclexplode-iterator (acl)
  "Emit one record per privilege in ACL array order and canonical privilege order."
  (when (eq acl +null+)
    (return-from make-aclexplode-iterator
      (make-status-record-iterator +aclexplode-result-fields+ nil)))
  (let* ((items (checked-sql-acl-items acl))
         (roles (when (some #'stringp items) (sql-visible-roles)))
         (index 0)
         (bit 0)
         (item nil))
    (lambda ()
      (block next
        (loop while (< index (length items))
              do (unless item
                   (let ((value (aref items index)))
                     ;; Catalog ACL projections already hold canonical text.
                     (setf item (if (stringp value) (sql-aclitem-input value roles) value))))
                 (loop while (< bit (length +sql-acl-rights+))
                       for current = bit
                       do (incf bit)
                          (when (logbitp current (sql-aclitem-privileges item))
                            (return-from next
                              (values
                               (make-sql-record
                                :fields +aclexplode-result-fields+
                                :values (vector (sql-aclitem-grantor item)
                                                (sql-aclitem-grantee item)
                                                (cdr (aref +sql-acl-privileges+ current))
                                                (logbitp current (sql-aclitem-grant-options item))))
                               t))))
                 (incf index)
                 (setf bit 0 item nil))
        (values nil nil)))))

(defun sql-roles-rows ()
  "Project the supported role attributes and C defaults without exposing verifiers."
  (loop for role in (sql-visible-roles)
        for oid = (pg-role-oid role)
        for bootstrap-p = (= oid +bootstrap-role-oid+)
        collect (vector (pg-role-name role) (pg-role-superuser-p role)
                        (pg-role-inherit-p role) bootstrap-p bootstrap-p (pg-role-login-p role)
                        (pg-role-replication-p role) -1 "********"
                        +null+ bootstrap-p +null+ oid)))

(defun sql-authid-rows ()
  "Return role identities without exposing password verifiers."
  (loop for role in (sql-visible-roles)
        collect (vector (pg-role-oid role) (pg-role-name role))))

(defparameter +activity-result-fields+
  '(("datid" :oid) ("pid" :int4) ("usesysid" :oid) ("application_name" :text)
    ("state" :text) ("query" :text) ("wait_event_type" :text) ("wait_event" :text)
    ("xact_start" :timestamptz) ("query_start" :timestamptz)
    ("backend_start" :timestamptz) ("state_change" :timestamptz)
    ("client_addr" :inet) ("client_hostname" :text) ("client_port" :int4)
    ("backend_xid" :xid) ("backend_xmin" :xid) ("backend_type" :text)
    ("ssl" :bool) ("sslversion" :text) ("sslcipher" :text) ("sslbits" :int4)
    ("ssl_client_dn" :text) ("ssl_client_serial" :numeric) ("ssl_issuer_dn" :text)
    ("gss_auth" :bool) ("gss_princ" :text) ("gss_enc" :bool) ("gss_delegation" :bool)
    ("leader_pid" :int4) ("query_id" :int8))
  "The OUT fields of PostgreSQL's native pg_stat_get_activity routine.")

(defun sql-wal-sender-row (snapshot)
  "Convert a detached sender snapshot to C's twelve-column status record.
Report its captured priority and synchronous state; unknown positions and lag are NULL."
  (flet ((nullable-position (key)
           (let ((value (getf snapshot key)))
             (if (or (null value) (zerop value)) +null+ value))))
    (vector (getf snapshot :pid) (getf snapshot :state)
            (nullable-position :sent-lsn) (nullable-position :write-lsn)
            (nullable-position :flush-lsn) (nullable-position :replay-lsn)
            +null+ +null+ +null+ (getf snapshot :sync-priority)
            (getf snapshot :sync-state) (nullable-position :reply-time))))

(defun make-status-record-iterator (fields rows)
  "Return records from the captured rows using the supplied field descriptors."
  (lambda ()
    (if rows
        (values (make-sql-record :fields fields :values (pop rows)) t)
        (values nil nil))))

(defun make-wal-sender-result-iterator ()
  (make-status-record-iterator +wal-sender-result-fields+
                               (mapcar #'sql-wal-sender-row (wal-sender-snapshots))))

(defun activity-viewer ()
  "Snapshot the viewer's role and inherited grants for one activity scan."
  (multiple-value-bind (viewer superuser-p) (sql-current-role-identity)
    (if (or superuser-p (null viewer))
        (values viewer superuser-p nil)
        ;; Role commits replace the catalog map, so this traversal can keep
        ;; its snapshot without taking a write lock during a view scan.
        (let ((memberships (sql-role-memberships)))
          (values viewer
                  (or (eql viewer +pg-read-all-stats-role-oid+)
                      (sql-role-membership-p viewer +pg-read-all-stats-role-oid+ :usage memberships))
                  memberships)))))

(defun activity-details-visible-p (owner viewer privileged-p memberships)
  "Apply the viewer's inherited role privileges to one activity owner."
  (or privileged-p
      (and viewer (integerp owner)
           (or (eql viewer owner) (sql-role-membership-p viewer owner :usage memberships)))))

(defun activity-client-inet (address)
  (if address
      (make-sql-inet :address address :prefix (* 8 (length address)))
      +null+))

(defun make-activity-result-iterator (pid)
  "Snapshot activity for the selected backend, or all for SQL NULL."
  (make-status-record-iterator
   +activity-result-fields+
   (sql-activity-snapshot-rows (if (eql pid -1) +null+ pid)
                               #'sql-native-activity-row :include-starting-p t)))

(defparameter +wal-receiver-result-fields+
  '(("pid" :int4) ("status" :text) ("receive_start_lsn" :pg-lsn)
    ("receive_start_tli" :int4) ("written_lsn" :pg-lsn) ("flushed_lsn" :pg-lsn)
    ("received_tli" :int4) ("last_msg_send_time" :timestamptz)
    ("last_msg_receipt_time" :timestamptz) ("latest_end_lsn" :pg-lsn)
    ("latest_end_time" :timestamptz) ("slot_name" :text) ("sender_host" :text)
    ("sender_port" :int4) ("conninfo" :text)))

(defun wal-receiver-result ()
  "Return C's nullable receiver record; show only PID without pg_read_all_stats.
The conninfo includes a passfile path for Patroni, so its status fields need C's
role gate. The native pin is not a physical slot."
  (let ((statistics (physical-follow-statistics))
        (privileged-p (nth-value 1 (activity-viewer))))
    (when statistics
      (flet ((value (key &optional zero-is-null)
               (let ((value (getf statistics key)))
                 (if (or (not privileged-p) (null value)
                         (and zero-is-null (zerop value)))
                     +null+ value))))
        (return-from wal-receiver-result
          (make-sql-record
           :fields +wal-receiver-result-fields+
           :values (vector (or (getf statistics :pid) +null+) (value :status)
                           (value :receive-start-lsn t) (value :receive-start-tli)
                           (value :written-lsn t) (value :flushed-lsn t) (value :received-tli)
                           (value :last-send-time t) (value :last-receipt-time t)
                           (value :latest-end-lsn t) (value :latest-end-time t)
                           (value :public-slot) (value :host) (value :port) (value :conninfo))))))
    +null+))

(defun publication-table-result-rows (names &optional (relation-id nil relation-p))
  "Match the variadic SRF and C20's missing-publication-tolerant relation overload."
  (when (or (eq names +null+) (and relation-p (eq relation-id +null+)))
    (return-from publication-table-result-rows nil))
  (when (sql-array-p names)
    (unless (eq (sql-array-element-type-id names) :text)
      (ereport "42804" "publication names must be a text array"))
    (setf names (sql-array-elements names)))
  (unless (and (vectorp names) (not (stringp names)))
    (ereport "42804" "publication names must be a text array"))
  (with-write-lock
    (let* ((database (current-database))
           (publications (catalog-transaction-publications
                          (and *backend* (backend-catalog-transaction *backend*)) database))
           (rows nil))
      (when (and relation-p (not (find-table-by-oid relation-id)))
        (return-from publication-table-result-rows nil))
      (when (find +null+ names :test #'eq)
        (ereport "22004" "null array element not allowed"))
      (loop for name across names
            for publication = (gethash name publications)
            do (unless (or publication relation-p)
                 (ereport "42704" "publication ~s does not exist" name))
               (when publication
                 (unless (pg-publication-oid publication)
                   (error "Publication has no durable OID"))
                 (dolist (table
                          (sort (loop for table-name in
                                                     (publication-selected-table-names publication database)
                                      for table = (gethash table-name (database-tables database))
                                      when (or (not relation-p) (= relation-id (pg-class-oid table)))
                                        collect table)
                                #'< :key #'pg-class-oid))
                   (let ((entry (publication-table-entry publication (pg-class-name table))))
                     (when (getf entry :filter)
                       (ereport "0A000" "publication row-filter pg_node_tree output is not supported"))
                     (push (make-sql-record
                            :fields +publication-table-result-fields+
                            :values (vector
                                     (pg-publication-oid publication) (pg-class-oid table)
                                     (let ((attnums (loop for column across (pg-class-columns table)
                                                          unless (pg-column-dropped-p column)
                                                            collect (pg-column-attnum column))))
                                       (if attnums (coerce attnums 'vector) +null+))
                                     +null+))
                           rows)))))
      (nreverse rows))))

(defun make-publication-table-result-iterator (names &optional (relation-id nil relation-p))
  (let ((rows (if relation-p (publication-table-result-rows names relation-id)
                  (publication-table-result-rows names))))
    (lambda ()
      (if rows (values (pop rows) t) (values nil nil)))))

(defun sql-relation-base-name (reference)
  "Return a relation identifier without interpreting dots inside a quoted name."
  (typecase reference
    (sql-relation-name (sql-relation-name-name reference))
    (view-relation-reference (view-relation-reference-name reference))
    (t reference)))

(defun session-search-path ()
  "Return the raw per-session search_path, including the PostgreSQL default."
  (if *backend*
      (gethash "search_path" (backend-settings *backend*) "\"$user\", public")
      "\"$user\", public"))

(defun split-sql-identifier-list (text separator invalid)
  "Follow C SplitIdentifierString for a delimited identifier list."
  (declare (dynamic-extent invalid))
  (let ((position 0)
        (end (length text))
        (names nil))
    (labels ((space-p (character) (member (char-code character) '(9 10 11 12 13 32)))
             (skip-space ()
               (loop while (and (< position end) (space-p (char text position)))
                     do (incf position)))
             (read-name ()
               (when (= position end) (funcall invalid))
               (if (= (char-code (char text position)) 34)
                   (progn
                     (incf position)
                     (with-output-to-string (output)
                       (loop
                         (when (= position end) (funcall invalid))
                         (let ((character (char text position)))
                           (incf position)
                           (if (= (char-code character) 34)
                               (if (and (< position end)
                                        (= (char-code (char text position)) 34))
                                   (progn (write-char character output) (incf position))
                                   (return))
                               (write-char character output))))))
                   (let ((start position))
                     (loop while (and (< position end)
                                      (char/= (char text position) separator)
                                      (not (space-p (char text position))))
                           do (incf position))
                     (when (= start position) (funcall invalid))
                     (map 'string
                          (lambda (character)
                            (if (<= 65 (char-code character) 90)
                                (code-char (+ (char-code character) 32))
                                character))
                          (subseq text start position))))))
      (skip-space)
      (when (= position end) (return-from split-sql-identifier-list nil))
      (loop
        (push (read-name) names)
        (skip-space)
        (when (= position end) (return (nreverse names)))
        (unless (char= (char text position) separator) (funcall invalid))
        (incf position)
        (skip-space)))))

(defun search-path-identifiers (text &optional (parameter "search_path"))
  (split-sql-identifier-list text #\,
                             (lambda () (ereport "22023" "invalid value for parameter ~s: ~s" parameter text))))

(defun parse-sql-search-path (text)
  "Resolve existing schemas from C-style search_path identifiers."
  (remove-duplicates
   (remove-if-not (lambda (name) (member name '("public" "pg_catalog") :test #'string=))
                  (search-path-identifiers text))
   :test #'string= :from-end t))

(defun explicit-sql-search-path ()
  "Resolve existing explicit schemas without implicitly adding pg_catalog."
  (parse-sql-search-path (session-search-path)))

(defvar *session-setting-reports-suppressed-p* nil)

(defun set-session-search-path (value &optional local-p)
  "Validate and save the search path and report changes at the next boundary."
  (let* ((reset-p (or (eq value +null+) (eq value :default)))
         (text (unless reset-p value)))
    (when text (parse-sql-search-path text))
    (session-assign-setting-binding "search_path" text reset-p local-p)
    (session-search-path)))

(defun set-config-value (name value local-p)
  "Set a supported session binding and return its effective display value."
  (when (and *backend* (backend-savepoints *backend*)
             (not (and (stringp name) (member name *session-local-setting-names* :test #'string-equal))))
    (ereport "0A000" "set_config is not supported with an active savepoint"))
  (when (eq name +null+)
    (ereport "22004" "SET requires parameter name"))
  (startup-check-session-setting (string-downcase name))
  (when (string-equal name "timezone")
    (return-from set-config-value
      (session-set-timezone value (and local-p (not (eq local-p +null+))))))
  (when (string-equal name "application_name")
    (return-from set-config-value
      (session-set-application-name value (and local-p (not (eq local-p +null+))))))
  (when (string-equal name "synchronous_commit")
    (session-set-synchronous-commit value (and local-p (not (eq local-p +null+))))
    (return-from set-config-value (session-synchronous-commit-value)))
  (when (member name *session-local-descriptor-names* :test #'string-equal)
    (let ((setting (string-downcase name)))
      (session-assign-descriptor-setting setting value (and local-p (not (eq local-p +null+))))
      (return-from set-config-value (session-extra-setting-value setting))))
  (when (session-extra-setting-p (string-downcase name))
    (when (and local-p (not (eq local-p +null+)))
      (ereport "0A000" "transaction-local settings are not supported"))
    (return-from set-config-value (session-set-extra-setting (string-downcase name) value)))
  (unless (string-equal name "search_path")
    (ereport "42704" "unrecognized configuration parameter \"~a\"" name))
  (set-session-search-path value (and local-p (not (eq local-p +null+)))))

(defun ensure-sql-creation-schema ()
  "Refuse unqualified creation when no supported creation schema exists."
  (let ((schema (first (explicit-sql-search-path))))
    (unless schema (ereport "3F000" "no schema has been selected to create in"))
    (unless (string= schema "public")
      (ereport "0A000" "creation in schema \"~a\" is not supported" schema))))

(defvar *sql-search-path-cache* nil
  "One (setting . effective path) entry per connection. NIL disables caching.")

(defun effective-sql-search-path ()
  "Return the read-only lookup order, including implicit pg_catalog.
The supported schemas are fixed and independent of role. Compare the raw
setting on every use so SET LOCAL and rollback take effect immediately."
  (let ((text (session-search-path)))
    (if (and *sql-search-path-cache* (equal text (car *sql-search-path-cache*)))
        (cdr *sql-search-path-cache*)
        (let* ((schemas (parse-sql-search-path text))
               (path (if (member "pg_catalog" schemas :test #'string=)
                         schemas
                         (cons "pg_catalog" schemas))))
          (when *sql-search-path-cache*
            (setf *sql-search-path-cache* (cons (copy-seq text) path)))
          path))))

(defun sql-system-relation-p (table)
  "Identify executor-backed catalogs by identity, not a user table name."
  (not (null (sql-system-relation-definition (pg-class-oid table)))))

(defparameter +sql-publication-fields+
  ;; Name, exposed type, not-null flag, original Anum_pg_publication_*.
  '(("oid" :oid t 1) ("pubname" :name t 2) ("pubowner" :oid t 3)
    ("puballtables" :bool t 4) ("puballsequences" :bool t 5)
    ("pubinsert" :bool t 6) ("pubupdate" :bool t 7) ("pubdelete" :bool t 8)
    ("pubtruncate" :bool t 9) ("pubviaroot" :bool t 10) ("pubgencols" :char t 11)))

(defparameter +sql-settings-fields+
  '(("name" :text nil 1) ("setting" :text nil 2) ("unit" :text nil 3)
    ("context" :text nil 7) ("vartype" :text nil 8) ("source" :text nil 9)
    ("enumvals" :text-array nil 12)
    ("sourcefile" :text nil 15) ("sourceline" :int4 nil 16)
    ("pending_restart" :bool nil 17)))

(defparameter +sql-replication-slot-fields+
  '(("slot_name" :name nil 1) ("plugin" :name nil 2) ("slot_type" :text nil 3)
    ("datoid" :oid nil 4) ("database" :name nil 5) ("temporary" :bool nil 6)
    ("active" :bool nil 7) ("active_pid" :int4 nil 8) ("xmin" :xid nil 9)
    ("catalog_xmin" :xid nil 10) ("restart_lsn" :pg-lsn nil 11)
    ("confirmed_flush_lsn" :pg-lsn nil 12) ("wal_status" :text nil 13)
    ("safe_wal_size" :int8 nil 14) ("two_phase" :bool nil 15)
    ("two_phase_at" :pg-lsn nil 16) ("inactive_since" :timestamptz nil 17)
    ("conflicting" :bool nil 18) ("invalidation_reason" :text nil 19)
    ("failover" :bool nil 20) ("synced" :bool nil 21)
    ("slotsync_skip_reason" :text nil 22) ("retained_wal_bytes" :int8 t 23)))

(defparameter +replication-slot-result-fields+
  (loop for (name type) in +sql-replication-slot-fields+
        unless (member name '("database" "retained_wal_bytes") :test #'string=)
          collect (list name type)))

(defstruct (sql-system-relation-descriptor
            (:constructor %make-sql-system-relation-descriptor
                (oid name kind rows fields attribute-count)))
  (oid nil :read-only t)
  (name nil :read-only t)
  (kind nil :read-only t)
  (rows nil :read-only t)
  (fields nil :read-only t)
  (attribute-count nil :read-only t))

(defun make-sql-system-relation-descriptor (oid name kind rows fields)
  (%make-sql-system-relation-descriptor
   oid name kind rows fields (reduce #'max fields :key #'fourth)))

(defparameter +sql-statement-statistics-fields+
  '(("userid" :oid t 1) ("dbid" :oid t 2) ("toplevel" :bool t 3)
    ("queryid" :int8 nil 4) ("query" :text nil 5) ("plans" :int8 t 6)
    ("total_plan_time" :float8 t 7) ("min_plan_time" :float8 t 8)
    ("max_plan_time" :float8 t 9) ("mean_plan_time" :float8 t 10)
    ("stddev_plan_time" :float8 t 11) ("calls" :int8 t 12)
    ("total_exec_time" :float8 t 13) ("min_exec_time" :float8 t 14)
    ("max_exec_time" :float8 t 15) ("mean_exec_time" :float8 t 16)
    ("stddev_exec_time" :float8 t 17) ("rows" :int8 t 18)
    ("shared_blks_hit" :int8 nil 19) ("shared_blks_read" :int8 nil 20)
    ("shared_blks_dirtied" :int8 nil 21) ("shared_blks_written" :int8 nil 22)
    ("local_blks_hit" :int8 nil 23) ("local_blks_read" :int8 nil 24)
    ("local_blks_dirtied" :int8 nil 25) ("local_blks_written" :int8 nil 26)
    ("temp_blks_read" :int8 nil 27) ("temp_blks_written" :int8 nil 28)
    ("shared_blk_read_time" :float8 nil 29) ("shared_blk_write_time" :float8 nil 30)
    ("local_blk_read_time" :float8 nil 31) ("local_blk_write_time" :float8 nil 32)
    ("temp_blk_read_time" :float8 nil 33) ("temp_blk_write_time" :float8 nil 34)
    ("wal_records" :int8 nil 35) ("wal_fpi" :int8 nil 36) ("wal_bytes" :numeric nil 37)
    ("wal_buffers_full" :int8 nil 38)
    ("jit_functions" :int8 nil 39) ("jit_generation_time" :float8 nil 40)
    ("jit_inlining_count" :int8 nil 41) ("jit_inlining_time" :float8 nil 42)
    ("jit_optimization_count" :int8 nil 43) ("jit_optimization_time" :float8 nil 44)
    ("jit_emission_count" :int8 nil 45) ("jit_emission_time" :float8 nil 46)
    ("jit_deform_count" :int8 nil 47) ("jit_deform_time" :float8 nil 48)
    ("parallel_workers_to_launch" :int8 nil 49) ("parallel_workers_launched" :int8 nil 50)
    ("generic_plan_calls" :int8 nil 51) ("custom_plan_calls" :int8 nil 52)
    ("stats_since" :timestamptz t 53) ("minmax_stats_since" :timestamptz t 54)))

(defparameter +statement-statistics-result-fields+
  (mapcar (lambda (field) (list (first field) (second field)))
          +sql-statement-statistics-fields+))

(defparameter +statement-statistics-info-fields+
  '(("dealloc" :int8) ("stats_reset" :timestamptz)))

(defparameter +sql-activity-view-fields+
  '(("datid" :oid nil 1) ("datname" :name nil 2) ("pid" :int4 t 3) ("leader_pid" :int4 nil 4)
    ("usesysid" :oid nil 5) ("usename" :name nil 6)
    ("application_name" :text t 7) ("client_addr" :inet nil 8)
    ("client_hostname" :text nil 9) ("client_port" :int4 nil 10)
    ("backend_start" :timestamptz nil 11)
    ("xact_start" :timestamptz nil 12) ("query_start" :timestamptz nil 13)
    ("state_change" :timestamptz nil 14)
    ("wait_event_type" :text nil 15) ("wait_event" :text nil 16) ("state" :text nil 17)
    ("backend_xid" :xid nil 18) ("backend_xmin" :xid nil 19) ("query_id" :int8 nil 20) ("query" :text nil 21) ("backend_type" :text nil 22)))

(defun sql-empty-feature-catalog-rows ()
  "Describe catalog objects whose DDL the engine does not currently support."
  nil)

(defun sql-statistics-object-columns (oid)
  "Return SQL NULL for unknown extended-statistics objects."
  (declare (ignore oid))
  +null+)

(defconstant +sql-default-tablespace-oid+ 1663)
(defconstant +sql-global-tablespace-oid+ 1664)

(defparameter +sql-table-analyze-fields+
  '(("relid" :oid t 1) ("schemaname" :name t 2) ("relname" :name t 3)
    ("n_mod_since_analyze" :int8 t 17)
    ("last_analyze" :timestamptz nil 21) ("last_autoanalyze" :timestamptz nil 22)
    ("analyze_count" :int8 t 25) ("autoanalyze_count" :int8 t 26)
    ("total_analyze_time" :float8 t 29) ("total_autoanalyze_time" :float8 t 30)))

(defparameter +sql-statement-pressure-fields+
  '(("shard" :int4 t 1) ("entries" :int8 t 2) ("capacity" :int8 t 3)
    ("text_bytes" :int8 t 4) ("text_budget" :int8 t 5) ("evictions" :int8 t 6)))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun sql-statement-resource-projection (&optional usage errors cancellations)
    "Pair each SQL column with the form that reads it. Both the per-query
and per-shard rows append these fields to different identifying columns."
    `(("relation_reads" (statement-resource-usage-relation-reads ,usage))
      ("clean_cache_hits" (statement-resource-usage-clean-cache-hits ,usage))
      ("relation_writes" (statement-resource-usage-relation-writes ,usage))
      ("spill_read_bytes" (statement-resource-usage-spill-read-bytes ,usage))
      ("spill_written_bytes" (statement-resource-usage-spill-written-bytes ,usage))
      ("wal_records" (statement-resource-usage-wal-records ,usage))
      ("wal_bytes" (statement-resource-usage-wal-bytes ,usage))
      ("execution_errors" ,errors)
      ("execution_cancellations" ,cancellations))))

(defun sql-statement-resource-fields (start)
  (loop for (name) in (sql-statement-resource-projection)
        for number from start collect (list name :int8 t number)))

(defparameter +sql-system-relations+
  ;; Catalog OIDs and original attribute numbers follow the pinned C tree.
  ;; The sequence view OID is from that tree's unmodified initdb catalog.
  (list
   (make-sql-system-relation-descriptor 15990 "pg_stat_statements" #\v
                                        'sql-statement-statistics-rows
                                        +sql-statement-statistics-fields+)
   (make-sql-system-relation-descriptor
    15991 "pg_stat_statements_info" #\v 'sql-statement-statistics-info-rows
    '(("dealloc" :int8 t 1) ("stats_reset" :timestamptz nil 2)))
   (make-sql-system-relation-descriptor 15992 "pg_stat_activity" #\v
                                        'sql-activity-view-rows +sql-activity-view-fields+)
   (make-sql-system-relation-descriptor
    15993 "pg_stat_statements_resources" #\v 'sql-statement-statistics-resource-rows
    (append '(("userid" :oid t 1) ("dbid" :oid t 2) ("toplevel" :bool t 3) ("queryid" :int8 nil 4))
            (sql-statement-resource-fields 5)))
   (make-sql-system-relation-descriptor
    15994 "pg_lisp_runtime_stats" #\v 'sql-lisp-runtime-stats-rows
    '(("gc_cpu_time_ms" :float8 t 1) ("allocated_bytes" :int8 t 2)
      ("dynamic_heap_bytes" :int8 t 3) ("build_revision" :text nil 4)))
   (make-sql-system-relation-descriptor
    15988 "pg_lisp_stat_statement_pressure" #\v 'sql-statement-statistics-pressure-rows
    +sql-statement-pressure-fields+)
   (make-sql-system-relation-descriptor
    15989 "pg_lisp_stat_statement_shards" #\v 'sql-statement-statistics-shard-rows
    (append +sql-statement-pressure-fields+
            '(("calls" :int8 t 7) ("rows" :int8 t 8) ("total_exec_time" :float8 t 9))
            (sql-statement-resource-fields 10)))
   (make-sql-system-relation-descriptor 12155 "pg_stat_all_tables" #\v
                                        'sql-all-table-analyze-rows +sql-table-analyze-fields+)
   (make-sql-system-relation-descriptor 12174 "pg_stat_user_tables" #\v
                                        'sql-user-table-analyze-rows +sql-table-analyze-fields+)
   (make-sql-system-relation-descriptor 12109 "pg_settings" #\v
                                        'startup-settings-rows +sql-settings-fields+)
   (make-sql-system-relation-descriptor 3381 "pg_statistic_ext" #\r 'sql-empty-feature-catalog-rows
                                        '(("oid" :oid t 1) ("stxrelid" :oid t 2)
                                          ("stxname" :name t 3) ("stxnamespace" :oid t 4)
                                          ("stxowner" :oid t 5) ("stxkeys" :int2vector t 6)
                                          ("stxstattarget" :int2 nil 7) ("stxkind" :char-array t 8)
                                          ("stxexprs" :pg-node-tree nil 9)))
   (make-sql-system-relation-descriptor 2611 "pg_inherits" #\r 'sql-inherits-rows
                                        '(("inhrelid" :oid t 1) ("inhparent" :oid t 2)
                                          ("inhseqno" :int4 t 3) ("inhdetachpending" :bool t 4)))
   (make-sql-system-relation-descriptor 3350 "pg_partitioned_table" #\r
                                        'sql-partitioned-table-rows
                                        '(("partrelid" :oid t 1) ("partstrat" :char t 2)
                                          ("partnatts" :int2 t 3) ("partdefid" :oid t 4)
                                          ("partattrs" :int2vector t 5)
                                          ("partclass" :oidvector t 6)
                                          ("partcollation" :oidvector t 7)
                                          ("partexprs" :pg-node-tree nil 8)))
   (make-sql-system-relation-descriptor 3256 "pg_policy" #\r 'sql-empty-feature-catalog-rows
                                        '(("oid" :oid t 1) ("polname" :name t 2)
                                          ("polrelid" :oid t 3) ("polcmd" :char t 4)
                                          ("polpermissive" :bool t 5) ("polroles" :oid-array t 6)
                                          ("polqual" :pg-node-tree nil 7)
                                          ("polwithcheck" :pg-node-tree nil 8)))
   (make-sql-system-relation-descriptor 1260 "pg_authid" #\r 'sql-authid-rows
                                        '(("oid" :oid t 1) ("rolname" :name t 2)))
   (make-sql-system-relation-descriptor 1261 "pg_auth_members" #\r 'sql-role-membership-rows
                                        '(("oid" :oid t 1) ("roleid" :oid t 2) ("member" :oid t 3)
                                          ("grantor" :oid t 4) ("admin_option" :bool t 5)
                                          ("inherit_option" :bool t 6) ("set_option" :bool t 7)))
   (make-sql-system-relation-descriptor 12110 "pg_roles" #\v 'sql-roles-rows
                                        '(("rolname" :name t 1) ("rolsuper" :bool t 2)
                                          ("rolinherit" :bool t 3) ("rolcreaterole" :bool t 4)
                                          ("rolcreatedb" :bool t 5) ("rolcanlogin" :bool t 6)
                                          ("rolreplication" :bool t 7) ("rolconnlimit" :int4 t 8)
                                          ("rolpassword" :text t 9) ("rolvaliduntil" :timestamptz nil 10)
                                          ("rolbypassrls" :bool t 11) ("rolconfig" :text-array nil 12)
                                          ("oid" :oid t 13)))
   (make-sql-system-relation-descriptor 1262 "pg_database" #\r 'sql-database-rows
                                        '(("oid" :oid t 1) ("datname" :name t 2)
                                          ("datdba" :oid t 3) ("encoding" :int4 t 4)
                                          ("datlocprovider" :char t 5)
                                          ("datcollate" :text t 13) ("datctype" :text t 14)
                                          ("datlocale" :text nil 15) ("daticurules" :text nil 16)
                                          ("datacl" :aclitem-array nil 18)
                                          ("dattablespace" :oid t 12)))
   (make-sql-system-relation-descriptor 1213 "pg_tablespace" #\r 'sql-tablespace-rows
                                        '(("oid" :oid t 1) ("spcname" :name t 2)
                                          ("spcowner" :oid t 3) ("spcacl" :aclitem-array nil 4)
                                          ("spcoptions" :text-array nil 5)))
   (make-sql-system-relation-descriptor 2618 "pg_rewrite" #\r 'sql-rewrite-rows
                                        '(("oid" :oid t 1) ("rulename" :name t 2)
                                          ("ev_class" :oid t 3) ("ev_type" :char t 4)
                                          ("ev_enabled" :char t 5) ("is_instead" :bool t 6)))
   (make-sql-system-relation-descriptor 2608 "pg_depend" #\r 'sql-dependency-rows
                                        '(("classid" :oid t 1) ("objid" :oid t 2)
                                          ("objsubid" :int4 t 3) ("refclassid" :oid t 4)
                                          ("refobjid" :oid t 5) ("refobjsubid" :int4 t 6)
                                          ("deptype" :char t 7)))
   (make-sql-system-relation-descriptor 2224 "pg_sequence" #\r 'sql-sequence-rows
                                        '(("seqrelid" :oid t 1) ("seqtypid" :oid t 2)
                                          ("seqstart" :int8 t 3) ("seqincrement" :int8 t 4)
                                          ("seqmax" :int8 t 5) ("seqmin" :int8 t 6)
                                          ("seqcache" :int8 t 7) ("seqcycle" :bool t 8)))
   (make-sql-system-relation-descriptor 1259 "pg_class" #\r 'sql-class-rows
                                        '(("oid" :oid t 1) ("relname" :name t 2)
                                          ("relnamespace" :oid t 3) ("relkind" :char t 18)
                                          ("relnatts" :int2 t 19) ("relreplident" :char t 27)
                                          ("reltoastrelid" :oid t 14) ("relispartition" :bool t 28)
                                          ("reloftype" :oid t 5) ("relam" :oid t 7)
                                          ("reltablespace" :oid t 9) ("relhasindex" :bool t 15)
                                          ("relpersistence" :char t 17) ("relchecks" :int2 t 20)
                                          ("relhasrules" :bool t 21) ("relhastriggers" :bool t 22)
                                          ("relrowsecurity" :bool t 24) ("relforcerowsecurity" :bool t 25)
                                          ("relpartbound" :pg-node-tree nil 34) ("reloptions" :text-array nil 33)
                                          ("reltuples" :float4 t 11) ("relallfrozen" :int4 t 13)
                                          ("relallvisible" :int4 t 12) ("relpages" :int4 t 10)
                                          ("relfrozenxid" :xid t 30) ("relowner" :oid t 6)
                                          ("relfilenode" :oid t 8) ("reltype" :oid t 4)
                                          ("relhassubclass" :bool t 23)))
   (make-sql-system-relation-descriptor 2620 "pg_trigger" #\r 'sql-trigger-rows
                                        '(("oid" :oid t 1) ("tgrelid" :oid t 2) ("tgparentid" :oid t 3)
                                          ("tgname" :name t 4) ("tgfoid" :oid t 5) ("tgtype" :int2 t 6)
                                          ("tgenabled" :char t 7) ("tgisinternal" :bool t 8)
                                          ("tgconstrrelid" :oid t 9) ("tgconstrindid" :oid t 10)
                                          ("tgconstraint" :oid t 11) ("tgdeferrable" :bool t 12)
                                          ("tginitdeferred" :bool t 13) ("tgnargs" :int2 t 14)
                                          ("tgattr" :int2vector t 15) ("tgargs" :bytea t 16)
                                          ("tgqual" :pg-node-tree nil 17) ("tgoldtable" :name nil 18)
                                          ("tgnewtable" :name nil 19)))
   (make-sql-system-relation-descriptor 2601 "pg_am" #\r 'sql-access-method-rows
                                        '(("oid" :oid t 1) ("amname" :name t 2)
                                          ("amhandler" :regproc t 3) ("amtype" :char t 4)))
   (make-sql-system-relation-descriptor 2617 "pg_operator" #\r 'sql-operator-rows
                                        '(("oid" :oid t 1) ("oprname" :name t 2)
                                          ("oprnamespace" :oid t 3) ("oprowner" :oid t 4)
                                          ("oprkind" :char t 5) ("oprcanmerge" :bool t 6)
                                          ("oprcanhash" :bool t 7) ("oprleft" :oid t 8)
                                          ("oprright" :oid t 9) ("oprresult" :oid t 10)
                                          ("oprcom" :oid t 11) ("oprnegate" :oid t 12)
                                          ("oprcode" :regproc t 13) ("oprrest" :regproc t 14)
                                          ("oprjoin" :regproc t 15)))
   (make-sql-system-relation-descriptor 2602 "pg_amop" #\r 'sql-access-method-operator-rows
                                        '(("oid" :oid t 1) ("amopfamily" :oid t 2)
                                          ("amoplefttype" :oid t 3) ("amoprighttype" :oid t 4)
                                          ("amopstrategy" :int2 t 5) ("amoppurpose" :char t 6)
                                          ("amopopr" :oid t 7) ("amopmethod" :oid t 8)
                                          ("amopsortfamily" :oid t 9)))
   (make-sql-system-relation-descriptor 2603 "pg_amproc" #\r 'sql-access-method-procedure-rows
                                        '(("oid" :oid t 1) ("amprocfamily" :oid t 2)
                                          ("amproclefttype" :oid t 3) ("amprocrighttype" :oid t 4)
                                          ("amprocnum" :int2 t 5) ("amproc" :regproc t 6)))
   (make-sql-system-relation-descriptor 2616 "pg_opclass" #\r 'sql-operator-class-rows
                                        '(("oid" :oid t 1) ("opcmethod" :oid t 2)
                                          ("opcname" :name t 3) ("opcnamespace" :oid t 4)
                                          ("opcowner" :oid t 5) ("opcfamily" :oid t 6)
                                          ("opcintype" :oid t 7) ("opcdefault" :bool t 8)
                                          ("opckeytype" :oid t 9)))
   (make-sql-system-relation-descriptor 2753 "pg_opfamily" #\r 'sql-operator-family-rows
                                        '(("oid" :oid t 1) ("opfmethod" :oid t 2)
                                          ("opfname" :name t 3) ("opfnamespace" :oid t 4)
                                          ("opfowner" :oid t 5)))
   (make-sql-system-relation-descriptor 1249 "pg_attribute" #\r 'sql-attribute-rows
                                        '(("attrelid" :oid t 1) ("attname" :name t 2)
                                          ("atttypid" :oid t 3) ("attnum" :int2 t 5)
                                          ("atttypmod" :int4 t 6) ("attnotnull" :bool t 13)
                                          ("attgenerated" :char t 17) ("attisdropped" :bool t 18)
                                          ("attstorage" :char t 11) ("atthasmissing" :bool t 15)
                                          ("atthasdef" :bool t 14) ("attidentity" :char t 16)
                                          ("attcollation" :oid t 21)
                                          ("attcompression" :char t 12) ("attstattarget" :int2 nil 22)
                                          ("attlen" :int2 t 4)))
   (make-sql-system-relation-descriptor 3456 "pg_collation" #\r 'sql-collation-rows
                                        '(("oid" :oid t 1) ("collname" :name t 2)
                                          ("collnamespace" :oid t 3) ("collprovider" :char t 5)
                                          ("collisdeterministic" :bool t 6) ("collencoding" :int4 t 7)
                                          ("collowner" :oid t 4) ("collcollate" :text nil 8)
                                          ("collctype" :text nil 9) ("colllocale" :text nil 10)
                                          ("collicurules" :text nil 11) ("collversion" :text nil 12)))
   (make-sql-system-relation-descriptor 2609 "pg_description" #\r 'sql-description-rows
                                        '(("objoid" :oid t 1) ("classoid" :oid t 2)
                                          ("objsubid" :int4 t 3) ("description" :text t 4)))
   (make-sql-system-relation-descriptor 2396 "pg_shdescription" #\r 'sql-shared-description-rows
                                        '(("objoid" :oid t 1) ("classoid" :oid t 2)
                                          ("description" :text t 3)))
   (make-sql-system-relation-descriptor 2605 "pg_cast" #\r 'sql-cast-rows
                                        '(("oid" :oid t 1) ("castsource" :oid t 2)
                                          ("casttarget" :oid t 3) ("castfunc" :oid t 4)
                                          ("castcontext" :char t 5) ("castmethod" :char t 6)))
   (make-sql-system-relation-descriptor 2604 "pg_attrdef" #\r 'sql-attribute-default-rows
                                        '(("adrelid" :oid t 2) ("adnum" :int2 t 3)
                                          ("adbin" :pg-node-tree t 4)))
   (make-sql-system-relation-descriptor 2612 "pg_language" #\r 'sql-language-rows
                                        '(("oid" :oid t 1) ("lanname" :name t 2)
                                          ("lanowner" :oid t 3) ("lanispl" :bool t 4)
                                          ("lanpltrusted" :bool t 5) ("lanplcallfoid" :oid t 6)
                                          ("laninline" :oid t 7) ("lanvalidator" :oid t 8)
                                          ("lanacl" :aclitem-array nil 9)))
   (make-sql-system-relation-descriptor 1255 "pg_proc" #\r 'sql-procedure-rows
                                        '(("oid" :oid t 1) ("proname" :name t 2)
                                          ("pronamespace" :oid t 3) ("proowner" :oid t 4)
                                          ("prolang" :oid t 5)
                                          ("procost" :float4 t 6) ("prorows" :float4 t 7)
                                          ("provariadic" :oid t 8) ("prosupport" :regproc t 9)
                                          ("prokind" :char t 10) ("prosecdef" :bool t 11)
                                          ("proleakproof" :bool t 12) ("proisstrict" :bool t 13)
                                          ("proretset" :bool t 14) ("provolatile" :char t 15)
                                          ("proparallel" :char t 16) ("pronargs" :int2 t 17)
                                          ("pronargdefaults" :int2 t 18) ("prorettype" :oid t 19)
                                          ("proargtypes" :oidvector t 20)
                                          ("proallargtypes" :oid-array nil 21)
                                          ("proargmodes" :char-array nil 22)
                                          ("proargnames" :text-array nil 23) ("proargdefaults" :pg-node-tree nil 24)
                                          ("protrftypes" :oid-array nil 25)
                                          ("prosrc" :text t 26) ("probin" :text nil 27)
                                          ("prosqlbody" :pg-node-tree nil 28)
                                          ("proconfig" :text-array nil 29) ("proacl" :aclitem-array nil 30)))
   (make-sql-system-relation-descriptor 1247 "pg_type" #\r 'sql-type-rows
                                        '(("oid" :oid t 1) ("typname" :name t 2)
                                          ("typnamespace" :oid t 3) ("typlen" :int2 t 5)
                                          ("typalign" :char t 23) ("typstorage" :char t 24)
                                          ("typcollation" :oid t 29) ("typrelid" :oid t 12)
                                          ("typelem" :oid t 14) ("typarray" :oid t 15)
                                          ("typowner" :oid t 4) ("typacl" :aclitem-array nil 32)
                                          ("typcategory" :char t 8) ("typispreferred" :bool t 9)
                                          ("typtype" :char t 7)))
   (make-sql-system-relation-descriptor 3501 "pg_enum" #\r 'sql-empty-feature-catalog-rows
                                        '(("oid" :oid t 1) ("enumtypid" :oid t 2)
                                          ("enumsortorder" :float4 t 3) ("enumlabel" :name t 4)))
   (make-sql-system-relation-descriptor 2610 "pg_index" #\r 'sql-index-rows
                                        '(("indexrelid" :oid t 1) ("indrelid" :oid t 2)
                                          ("indisunique" :bool t 5) ("indisprimary" :bool t 7)
                                          ("indisvalid" :bool t 11) ("indkey" :int2vector t 16)
                                          ("indnkeyatts" :int2 t 4)
                                          ("indisready" :bool t 13) ("indislive" :bool t 14)
                                          ("indisclustered" :bool t 10) ("indisreplident" :bool t 15)
                                          ("indimmediate" :bool t 9) ("indnullsnotdistinct" :bool t 6)
                                          ("indpred" :pg-node-tree nil 21) ("indnatts" :int2 t 3)
                                          ("indclass" :oidvector t 18) ("indcollation" :oidvector t 17)))
   (make-sql-system-relation-descriptor 2606 "pg_constraint" #\r 'sql-table-constraint-rows
                                        '(("oid" :oid t 1) ("conname" :name t 2)
                                          ("connamespace" :oid t 3) ("contype" :char t 4)
                                          ("condeferrable" :bool t 5) ("condeferred" :bool t 6)
                                          ("conenforced" :bool t 7) ("convalidated" :bool t 8)
                                          ("conrelid" :oid t 9) ("conindid" :oid t 11)
                                          ("confrelid" :oid t 13) ("confupdtype" :char t 14)
                                          ("confdeltype" :char t 15) ("confmatchtype" :char t 16)
                                          ("conkey" :int2-array nil 21) ("confkey" :int2-array nil 22)
                                          ("conperiod" :bool t 20) ("conparentid" :oid t 12)
                                          ("conislocal" :bool t 17) ("coninhcount" :int2 t 18)
                                          ("connoinherit" :bool t 19)))
   (make-sql-system-relation-descriptor 2615 "pg_namespace" #\r 'sql-namespace-rows
                                        '(("oid" :oid t 1) ("nspname" :name t 2)
                                          ("nspowner" :oid t 3) ("nspacl" :aclitem-array nil 4)))
   (make-sql-system-relation-descriptor 6104 "pg_publication" #\r 'sql-publication-rows
                                        +sql-publication-fields+)
   (make-sql-system-relation-descriptor 6237 "pg_publication_namespace" #\r 'sql-empty-feature-catalog-rows
                                        '(("oid" :oid t 1) ("pnpubid" :oid t 2)
                                          ("pnnspid" :oid t 3)))
   (make-sql-system-relation-descriptor 6106 "pg_publication_rel" #\r 'sql-publication-relation-rows
                                        '(("prpubid" :oid t 2) ("prrelid" :oid t 3)
                                          ("prexcept" :bool t 4) ("prqual" :pg-node-tree nil 5)
                                          ("prattrs" :int2vector nil 6)))
   (make-sql-system-relation-descriptor 12072 "pg_views" #\v 'sql-view-rows
                                        '(("schemaname" :name nil 1) ("viewname" :name nil 2)
                                          ("viewowner" :name nil 3) ("definition" :text nil 4)))
   (make-sql-system-relation-descriptor 12073 "pg_publication_sequences" #\v
                                        'sql-publication-sequence-rows
                                        '(("pubname" :name nil 1) ("schemaname" :name nil 2)
                                          ("sequencename" :name nil 3)))
   (make-sql-system-relation-descriptor 12283 "pg_replication_slots" #\v
                                        'sql-replication-slot-rows
                                        +sql-replication-slot-fields+)))

(defparameter *sql-system-relation-index*
  (let ((index (make-hash-table :test #'equal)))
    (dolist (entry +sql-system-relations+ index)
      (setf (gethash (sql-system-relation-descriptor-name entry) index) entry
            (gethash (sql-system-relation-descriptor-oid entry) index) entry)))
  "Index the static pg_catalog descriptors by exact name and OID. Rebuild
with the descriptor list on reload. Public relations use the live catalog.")

(defun sql-system-relation-definition (identity)
  (values (gethash identity *sql-system-relation-index*)))

(defun sql-system-row-source (table)
  (let ((descriptor (sql-system-relation-definition (pg-class-oid table))))
    (when descriptor (sql-system-relation-descriptor-rows descriptor))))

(defun write-sql-statement-phase (row offset phase)
  (let ((count (statement-phase-statistics-count phase)))
    (setf (aref row offset) count
          (aref row (+ offset 1)) (statement-phase-statistics-total phase)
          (aref row (+ offset 2)) (statement-phase-statistics-minimum phase)
          (aref row (+ offset 3)) (statement-phase-statistics-maximum phase)
          (aref row (+ offset 4)) (statement-phase-statistics-mean phase)
          (aref row (+ offset 5))
          (if (> count 1)
              (sqrt (/ (max 0.0d0 (statement-phase-statistics-m2 phase)) count))
              0.0d0))))

(defun sql-lisp-runtime-stats-rows ()
  "Sample process-wide SBCL counters without running a collection."
  (let ((revision (startup-setting-show-value "pg_lisp.build_revision")))
    (list (vector (internal-time-ticks->milliseconds sb-ext:*gc-run-time*)
                  (sb-ext:get-bytes-consed)
                  (sb-kernel:dynamic-usage)
                  (if (and revision (plusp (length revision))) revision +null+)))))

(defmacro sql-statement-resource-row ((usage errors cancellations) &rest prefix)
  "Emit the SQL-STATEMENT-RESOURCE-FIELDS suffix without an intermediate vector."
  (let* ((data (gensym "USAGE"))
         (columns (sql-statement-resource-projection data errors cancellations)))
    `(let ((,data ,usage))
       (vector ,@prefix ,@(mapcar #'second columns)))))

(defun sql-statement-statistics-shard-row (shard index totals-p)
  "Sample one shard under its mutex. Walk the FIFO so that a large store
after a reset costs only as much as its live entries."
  (let ((calls 0) (rows 0) (milliseconds 0.0d0) (errors 0) (canceled 0)
                  (capacity (statement-statistics-shard-capacity shard))
                  (budget (statement-statistics-shard-text-budget shard))
                  (usage (when totals-p (make-statement-resource-usage))))
    (multiple-value-bind (count bytes evictions)
        (sb-thread:with-mutex ((statement-statistics-shard-mutex shard))
          (when totals-p
            (loop for entry = (statement-statistics-shard-oldest shard)
                    then (statement-statistics-entry-next entry)
                  while entry
                  when (third (statement-statistics-entry-key entry))
                    do (let ((phase (statement-statistics-entry-execution entry))
                             (resources (statement-statistics-entry-resources entry)))
                         (incf calls (statement-phase-statistics-count phase))
                         (incf rows (statement-statistics-entry-rows entry))
                         (incf milliseconds (statement-phase-statistics-total phase))
                         (incf errors (statement-statistics-entry-execution-errors entry))
                         (incf canceled (statement-statistics-entry-execution-cancellations entry))
                         (when resources (add-statement-resource-usage usage resources)))))
          (values (hash-table-count (statement-statistics-shard-entries shard))
                  (statement-statistics-shard-text-bytes shard)
                  (statement-statistics-shard-evictions shard)))
      (if totals-p
          (sql-statement-resource-row (usage errors canceled)
                                      index count capacity bytes budget evictions calls rows milliseconds)
          (vector index count capacity bytes budget evictions)))))

(defun sql-statement-statistics-shard-rows (&optional (totals-p t))
  "Capacity covers the whole shard. Execution totals count only top-level statements.
Totals cover retained entries and can decrease after eviction or reset.
As in SNAPSHOT-STATEMENT-STATISTICS, shards are sampled independently."
  (unless (nth-value 1 (activity-viewer))
    (ereport "42501" "permission denied to read statement shard statistics"))
  (loop for shard across (or *statement-statistics-store* #())
        for index from 0
        do (check-for-interrupts)
        collect (sql-statement-statistics-shard-row shard index totals-p)))

(defun sql-statement-statistics-pressure-rows ()
  "Read only occupancy, text charge and evictions. Selecting fewer columns
from the full view still walks every retained statement."
  (sql-statement-statistics-shard-rows nil))

(defun sql-statement-statistics-info-rows ()
  (let ((store *statement-statistics-store*))
    (when store
      (multiple-value-bind (evictions reset-time) (statement-statistics-info store)
        (list (vector evictions (or reset-time +null+)))))))

(defun make-statement-statistics-info-iterator ()
  (make-status-record-iterator +statement-statistics-info-fields+
                               (sql-statement-statistics-info-rows)))

(defun sql-statement-statistics-reset (&optional (userid 0) (dbid 0) (queryid 0) minmax-only)
  "Clear cumulative statistics and return the PostgreSQL timestamp of the reset."
  (let* ((name (and *backend* (backend-startup-user *backend*)))
         (role (and name *catalog* (gethash name (catalog-roles *catalog*))))
         (store *statement-statistics-store*))
    (unless (if role (pg-role-superuser-p role) (equal name "postgres"))
      (ereport "42501" "permission denied for function pg_stat_statements_reset"))
    (if store
        (reset-statement-statistics store (lambda () (sql-current-local-microseconds nil nil))
                                    userid dbid queryid minmax-only)
        +null+)))

(defun sql-current-role-identity ()
  (let* ((name (and *backend* (backend-startup-user *backend*)))
         (role (and name (authentication-committed-role name))))
    (values (cond (role (pg-role-oid role))
                  ((equal name "postgres") +bootstrap-role-oid+))
            (if role (pg-role-superuser-p role) (equal name "postgres")))))

(defun sql-statement-statistics-resource-rows ()
  "Report completed execution resources in native units."
  (let ((store *statement-statistics-store*))
    (when store
      (multiple-value-bind (userid superuser-p) (sql-current-role-identity)
        (loop with empty-usage = (make-statement-resource-usage)
              for entry in (snapshot-statement-statistics store nil)
              for resources = (statement-statistics-entry-resources entry)
              for usage = (or resources empty-usage)
              for errors = (statement-statistics-entry-execution-errors entry)
              for cancellations = (statement-statistics-entry-execution-cancellations entry)
              when (or resources (plusp errors) (plusp cancellations))
                collect
                (destructuring-bind (owner database toplevel queryid)
                    (statement-statistics-entry-key entry)
                  (sql-statement-resource-row (usage errors cancellations)
                                              owner database toplevel
                                              (if (or superuser-p (eql userid owner)) queryid +null+))))))))

(defun sql-statement-statistics-rows (&optional (showtext t))
  "Adapt detached cumulative entries to the supported pg_stat_statements columns."
  (let ((store *statement-statistics-store*))
    (when store
      (multiple-value-bind (userid superuser-p) (sql-current-role-identity)
        (loop for entry in (snapshot-statement-statistics store showtext)
              when (or (plusp (statement-phase-statistics-count
                               (statement-statistics-entry-planning entry)))
                       (plusp (statement-phase-statistics-count
                               (statement-statistics-entry-execution entry))))
                collect
                (destructuring-bind (owner database toplevel queryid)
                    (statement-statistics-entry-key entry)
                  (let* ((visible-p (or superuser-p (eql userid owner)))
                         (row (make-array (length +sql-statement-statistics-fields+)
                                          :initial-element +null+)))
                    (setf (aref row 0) owner
                          (aref row 1) database
                          (aref row 2) toplevel
                          (aref row 3) (if visible-p queryid +null+)
                          (aref row 4) (cond ((not showtext) +null+)
                                             (visible-p
                                              (or (statement-statistics-entry-text entry) +null+))
                                             (t "<insufficient privilege>"))
                          (aref row 17) (statement-statistics-entry-rows entry)
                          (aref row 52) (statement-statistics-entry-stats-since entry)
                          (aref row 53) (statement-statistics-entry-minmax-stats-since entry))
                    (write-sql-statement-phase row 5 (statement-statistics-entry-planning entry))
                    (write-sql-statement-phase row 11 (statement-statistics-entry-execution entry))
                    row)))))))

(defun make-statement-statistics-result-iterator (showtext)
  (make-status-record-iterator +statement-statistics-result-fields+
                               (unless (eq showtext +null+)
                                 (sql-statement-statistics-rows showtext))))

(defun backend-wait-event-labels (event)
  "Return the SQL wait class and name for a published backend wait."
  (case event
    (:relation (values "Lock" "relation"))
    (:transactionid (values "Lock" "transactionid"))
    (:btree (values "LWLock" "BtreeRelation"))
    (:client-read (values "Client" "ClientRead"))
    (:client-write (values "Client" "ClientWrite"))
    (:data-file-read (values "IO" "DataFileRead"))
    (:data-file-write (values "IO" "DataFileWrite"))
    (:wal-write (values "IO" "WALWrite"))
    (:wal-sync (values "IO" "WALSync"))
    (:sync-rep (values "IPC" "SyncRep"))
    (otherwise (values +null+ +null+))))

(defun activity-backend-xid-under-lock (backend)
  "Report the low word of an XID still registered to this backend."
  (let ((xid (backend-xid backend)))
    (if (and xid (eq backend (gethash xid *active-xid-backends*)))
        (logand xid +xid-mask+)
        +null+)))

(defun sql-activity-view-row (backend client-address viewer privileged-p memberships &optional client-port xmin
                                                                                       (xid (sb-thread:with-mutex (*xid-lock*)
                                                                                              (activity-backend-xid-under-lock backend))))
  "Capture a coherent activity snapshot before copying and formatting its fields."
  (let* ((name (backend-startup-user backend))
         (role (authentication-committed-role name))
         (userid (cond (role (pg-role-oid role))
                       ((equal name "postgres") +bootstrap-role-oid+)
                       (t +null+)))
         (visible-p (activity-details-visible-p userid viewer privileged-p memberships))
         (database-oid (backend-database-oid backend)))
    (multiple-value-bind (application started query-start state-change wait state queryid query replication)
        (sb-thread:with-mutex (*live-operation-lock*)
          (sb-thread:with-mutex ((backend-frame-lock backend))
            ;; These strings are replaced on publication, so the captured
            ;; references remain valid after releasing the activity mutex.
            (values (backend-application-name backend)
                    (and visible-p (backend-transaction-start-unix-microseconds backend))
                    (and visible-p (backend-activity-query-start backend))
                    (and visible-p (backend-activity-state-change backend))
                    (and visible-p (backend-activity-wait-event backend))
                    (when visible-p
                      (cond ((backend-activity-starting-p backend) "starting")
                            ((backend-executing backend) "active")
                            ((eq (backend-state backend) :aborted) "idle in transaction (aborted)")
                            ((eq (backend-state backend) :in-progress) "idle in transaction")
                            (t "idle")))
                    (and visible-p (backend-activity-queryid backend))
                    (and visible-p (backend-activity-query backend))
                    (backend-replication-mode backend))))
      (multiple-value-bind (wait-type wait-name) (backend-wait-event-labels wait)
        (flet ((timestamp (stamp)
                 (if stamp (sql-current-local-microseconds nil stamp) +null+)))
          (values
           (vector (or database-oid +null+)
                   (if database-oid (backend-database backend) +null+)
                   (backend-pid backend) +null+ userid name
                   (copy-seq (or application ""))
                   (activity-client-inet (and visible-p client-address))
                   (let ((hostname (and visible-p (backend-client-hostname backend))))
                     (if hostname (copy-seq hostname) +null+))
                   (if (and visible-p client-port) client-port +null+)
                   (timestamp (and visible-p (backend-activity-backend-start backend)))
                   (timestamp started) (timestamp query-start) (timestamp state-change)
                   wait-type wait-name (or state +null+)
                   xid
                   (if xmin (logand xmin +xid-mask+) +null+)
                   (or queryid +null+)
                   (cond (query (copy-seq query))
                         (visible-p +null+)
                         (t "<insufficient privilege>"))
                   (if visible-p (if replication "walsender" "client backend") +null+))
           visible-p))))))

(defun sql-native-activity-row (row visible-p)
  "Project a captured activity row in pg_stat_get_activity OUT order."
  (let ((transport-flag (if visible-p nil +null+)))
    (vector (aref row 0) (aref row 2) (aref row 4) (aref row 6)
            (aref row 16) (aref row 20) (aref row 14) (aref row 15)
            (aref row 11) (aref row 12) (aref row 10) (aref row 13)
            (aref row 7) (aref row 8) (aref row 9) (aref row 17) (aref row 18)
            (aref row 21) transport-flag +null+ +null+ +null+ +null+ +null+ +null+
            transport-flag +null+ transport-flag transport-flag (aref row 3) (aref row 19))))

(defun sql-activity-snapshot-rows (pid project &key include-starting-p)
  "Copy backend membership before sampling activity and applying its visibility policy."
  (multiple-value-bind (viewer privileged-p memberships) (activity-viewer)
    (let ((backends
            (sb-thread:with-mutex (*backend-registry-lock*)
              (loop for backend being the hash-values of *backend-registry*
                    for admitted = (gethash backend *backend-admission-classes*)
                    when (and (or admitted include-starting-p)
                              (or (eq pid +null+) (= pid (backend-pid backend))))
                      collect (list backend admitted
                                    (gethash backend *backend-client-addresses*)
                                    (gethash backend *backend-client-ports*))))))
      (multiple-value-bind (xmins xids)
          (sb-thread:with-mutex (*xid-lock*)
            (values (active-snapshot-xmins-by-backend)
                    (mapcar (lambda (entry) (activity-backend-xid-under-lock (car entry)))
                            backends)))
        (mapcar (lambda (entry xid)
                  (destructuring-bind (backend admitted address port) entry
                    (if admitted
                        (multiple-value-bind (row visible-p)
                            (sql-activity-view-row backend address viewer privileged-p memberships port
                                                   (gethash backend xmins) xid)
                          (funcall project row visible-p))
                        ;; A provisional backend has no authenticated catalog identity.
                        (let ((row (make-array (length +sql-activity-view-fields+)
                                               :initial-element +null+)))
                          (setf (aref row 2) (backend-pid backend)
                                (aref row 6) (copy-seq (or (backend-application-name backend) "")))
                          (funcall project row nil)))))
                backends xids)))))

(defun sql-activity-view-rows ()
  (sql-activity-snapshot-rows +null+
                              (lambda (row visible-p)
                                (declare (ignore visible-p))
                                row)))

(defun sql-tablespace-rows ()
  "Expose the two built-in tablespaces supported by cluster storage."
  (list (vector +sql-default-tablespace-oid+ "pg_default" +bootstrap-role-oid+ +null+ +null+)
        (vector +sql-global-tablespace-oid+ "pg_global" +bootstrap-role-oid+ +null+ +null+)))

(defun sql-tablespace-location (oid)
  "Built-in tablespaces and the current database default have no external location."
  (if (or (zerop oid) (= oid +sql-default-tablespace-oid+) (= oid +sql-global-tablespace-oid+))
      ""
      (ereport "58P01" "could not stat file ~s: No such file or directory"
               (format nil "pg_tblspc/~d" oid))))

(defun sql-tablespace-size (identity)
  "Measure the files in one built-in tablespace using pg-lisp's flat storage layout."
  (let* ((subdirectory
           (if (stringp identity)
               (cond ((string= identity "pg_default") "base/")
                     ((string= identity "pg_global") "global/")
                     (t (ereport "42704" "tablespace ~s does not exist" identity)))
               (cond ((= identity +sql-default-tablespace-oid+) "base/")
                     ((= identity +sql-global-tablespace-oid+) "global/")
                     (t (ereport "42704" "tablespace with OID ~d does not exist" identity)))))
         (directory (uiop:directory-exists-p (pgdata-path subdirectory))))
    (if directory
        (loop for path in (uiop:directory-files directory)
              do (check-for-interrupts)
              sum (handler-case (sb-posix:stat-size (sb-posix:stat (namestring path)))
                    (sb-posix:syscall-error (condition)
                      (if (= (sb-posix:syscall-errno condition) sb-posix:enoent)
                          0
                          (error condition)))))
        +null+)))

(defun sql-database-rows ()
  "Project live database identities and the cluster's fixed UTF-8 metadata."
  (with-write-lock
    (let ((rows nil))
      (maphash (lambda (name database)
                 ;; Databases use the bootstrap owner, built-in collation,
                 ;; and implicit privileges. There is no per-database override.
                 (push (vector (database-oid database) name +bootstrap-role-oid+ 6
                               (char-code #\b) "C" "C" "C" +null+ +null+
                               +sql-default-tablespace-oid+) rows))
               (catalog-databases *catalog*))
      rows)))

(defun sql-find-database (identity)
  "Resolve a database by name or OID while the caller holds the catalog lock."
  (let ((databases (catalog-databases *catalog*)))
    (if (stringp identity)
        (gethash identity databases)
        (loop for db being the hash-values in databases
              when (= (database-oid db) identity) return db))))

(defun map-sql-privileges (privileges function)
  "Visit every comma-separated privilege after trimming SQL whitespace."
  (loop for start = 0 then (1+ end)
        for end = (position #\, privileges :start start)
        do (funcall function
                    (string-trim '(#\Space #\Tab #\Newline #\Return #\Page #\Vt)
                                 (subseq privileges start end)))
        while end))

(defun sql-makeaclitem (grantee grantor privileges grantable-p)
  "Construct an ACL value from role OIDs and comma-separated privilege names."
  (let ((rights 0))
    (map-sql-privileges
     privileges
     (lambda (privilege)
       (let ((index
               (when (every (lambda (character) (< (char-code character) 128)) privilege)
                 (position (if (string-equal privilege "TEMP") "TEMPORARY" privilege)
                           +sql-acl-privileges+ :key #'cdr :test #'string-equal))))
         (unless index
           (ereport "22023" "unrecognized privilege type: \"~a\"" privilege))
         (setf rights (logior rights (ash 1 index))))))
    (make-sql-aclitem :grantee grantee :grantor grantor :privileges rights
                      :grant-options (if grantable-p rights 0))))

(defun sql-aclitem-equal-p (left right)
  "Compare role OIDs, privileges and grant options for typed and catalog ACL items."
  (when (or (stringp left) (stringp right))
    (let ((roles (sql-visible-roles)))
      (when (stringp left) (setf left (sql-aclitem-input left roles)))
      (when (stringp right) (setf right (sql-aclitem-input right roles)))))
  (and (= (sql-aclitem-grantee left) (sql-aclitem-grantee right))
       (= (sql-aclitem-grantor left) (sql-aclitem-grantor right))
       (= (sql-aclitem-privileges left) (sql-aclitem-privileges right))
       (= (sql-aclitem-grant-options left) (sql-aclitem-grant-options right))))

(defun sql-aclitem-hash-sum (value)
  "Return the low word of PostgreSQL's ACL hash sum.
Grant options occupy the high word of the rights field."
  (let ((item (if (stringp value) (sql-aclitem-input value) value)))
    (ldb (byte 32 0)
         (+ (sql-aclitem-grantee item) (sql-aclitem-grantor item)
            (sql-aclitem-privileges item)))))

(defun sql-aclitem-hash (value)
  (let ((sum (sql-aclitem-hash-sum value)))
    (- (logxor sum #x80000000) #x80000000)))

(defun sql-aclitem-hash-extended (value seed)
  "Hash the ACL sum with PostgreSQL's unsigned-word hash when SEED is nonzero."
  (let ((sum (sql-aclitem-hash-sum value)))
    (if (zerop seed)
        sum
        ;; A native-order four-byte input adds the same word to the hash state.
        (let ((bytes (make-array 4 :element-type '(unsigned-byte 8))))
          (dotimes (index 4)
            (setf (aref bytes index)
                  (ldb (byte 8 (* 8 #+big-endian (- 3 index) #-big-endian index)) sum)))
          (postgres-hash-octets-extended bytes seed)))))

(defun sql-role-specifier-name (specifier)
  "Resolve SQL identity keywords without treating quoted role names as keywords."
  (case specifier
    (:current-role (current-user-name))
    (:session-role (backend-startup-user *backend*))
    (otherwise specifier)))

(defun sql-privilege-role-identity (identity &optional public-p)
  "Resolve a role name or OID. Accept the PUBLIC pseudo-role when PUBLIC-P is true."
  (when (and public-p (equal identity "public"))
    (return-from sql-privilege-role-identity (values 0 nil)))
  (let ((role (with-write-lock
                (if (stringp identity)
                    (find identity (sql-visible-roles) :key #'pg-role-name :test #'string=)
                    (find identity (sql-visible-roles) :key #'pg-role-oid)))))
    (when (and (stringp identity) (null role))
      (ereport "42704" "role \"~a\" does not exist" identity))
    (values (if role (pg-role-oid role) identity)
            (and role (pg-role-superuser-p role)))))

(defun sql-language-privilege-p (oid role usage-p grant-option-p)
  "Check requested rights against one ACL and the viewer's inherited roles."
  (let ((right (sql-acl-rights-mask "U"))
        (memberships (sql-role-memberships)))
    (flet ((has-role (grantee)
             (or (eql role grantee)
                 (and role (sql-role-membership-p role grantee :usage memberships)))))
      (or (and grant-option-p (has-role +bootstrap-role-oid+))
          (some (lambda (item)
                  (let ((grantee (sql-aclitem-grantee item)))
                    (and (or (zerop grantee) (has-role grantee))
                         (or (and usage-p (logtest right (sql-aclitem-privileges item)))
                             (and grant-option-p (logtest right (sql-aclitem-grant-options item)))))))
                (sql-array-elements (sql-language-acl-or-default oid)))))))

(defun check-language-usage (language)
  "Require USAGE when creating a routine or executing an inline body."
  (multiple-value-bind (role superuser-p) (sql-current-role-identity)
    (unless (or superuser-p (sql-language-privilege-p (sql-routine-language-oid language) role t nil))
      (ereport "42501" "permission denied for language ~a"
               (third (assoc language +sql-language-catalog+))))))

(defmacro with-privilege-role ((oid superuser-p role &optional public-p) &body body)
  "Bind OID and SUPERUSER-P from ROLE if provided, or from the current session role.
When PUBLIC-P is true, accept the PUBLIC pseudo-role."
  (let ((role-var (gensym "ROLE")))
    `(let ((,role-var ,role))
       (multiple-value-bind (,oid ,superuser-p)
           (if ,role-var
               (sql-privilege-role-identity ,role-var ,public-p)
               (sql-current-role-identity))
         ,@body))))

(defun map-sql-privilege-clauses (privileges handler)
  "Invoke HANDLER on each privilege string; reject unrecognized values with 22023."
  (map-sql-privileges
   privileges
   (lambda (privilege)
     (unless (funcall handler privilege)
       (ereport "22023" "unrecognized privilege type: \"~a\"" privilege)))))

(defun sql-has-language-privilege (identity privileges &optional role)
  "Check C's language ACL for a subject or the current user."
  (with-privilege-role (oid superuser-p role t)
    (let ((language (sql-language-entry identity))
          (usage-p nil)
          (grant-option-p nil))
      (when (and (null language) (stringp identity))
        (ereport "42704" "language \"~a\" does not exist" identity))
      (map-sql-privilege-clauses
       privileges
       (lambda (privilege)
         (cond ((string-equal privilege "USAGE") (setf usage-p t) t)
               ((string-equal privilege "USAGE WITH GRANT OPTION") (setf grant-option-p t) t))))
      (if (or language superuser-p)
          (and (or usage-p grant-option-p)
               (or superuser-p (sql-language-privilege-p (second language) oid usage-p grant-option-p)))
          +null+))))

(defun sql-has-database-privilege (identity privileges &optional role)
  "Check PostgreSQL's implicit database ACL for a subject or the current user."
  (with-privilege-role (oid superuser-p role t)
    (let ((database (with-write-lock (sql-find-database identity)))
          (all-p (or superuser-p (eql oid +bootstrap-role-oid+)))
          (granted-p nil))
      (when (and (null database) (stringp identity))
        (ereport "3D000" "database \"~a\" does not exist" identity))
      (map-sql-privilege-clauses
       privileges
       (lambda (privilege)
         (cond
           ((member privilege '("CONNECT" "TEMP" "TEMPORARY") :test #'string-equal)
            (setf granted-p t) t)
           ((member privilege '("CREATE" "CREATE WITH GRANT OPTION"
                                "CONNECT WITH GRANT OPTION" "TEMP WITH GRANT OPTION"
                                "TEMPORARY WITH GRANT OPTION") :test #'string-equal)
            (when all-p (setf granted-p t)) t))))
      ;; The superuser bypass in PostgreSQL precedes the OID existence check.
      (if (or database superuser-p) granted-p +null+))))

(defun sql-role-has-language-privilege (role language privileges)
  (sql-has-language-privilege language privileges role))

(defun sql-role-has-database-privilege (role database privileges)
  (sql-has-database-privilege database privileges role))

(defun sql-has-role (identity privileges &optional role)
  "Check role privileges for a subject or the current user."
  (with-privilege-role (oid superuser-p role)
    (let ((target (if (stringp identity) (sql-privilege-role-identity identity) identity))
          (granted-p nil))
      (map-sql-privilege-clauses
       privileges
       (lambda (privilege)
         (cond
           ((member privilege '("USAGE" "MEMBER" "SET") :test #'string-equal)
            (let ((mode (cond ((string-equal privilege "USAGE") :usage)
                              ((string-equal privilege "SET") :set)
                              (t :member))))
              (when (or superuser-p (eql oid target) (sql-role-membership-p oid target mode))
                (setf granted-p t)))
            t)
           ((member privilege '("USAGE WITH GRANT OPTION" "USAGE WITH ADMIN OPTION"
                                "MEMBER WITH GRANT OPTION" "MEMBER WITH ADMIN OPTION"
                                "SET WITH GRANT OPTION" "SET WITH ADMIN OPTION")
                    :test #'string-equal)
            (when (or superuser-p (and (not (eql oid target))
                                       (sql-role-membership-p oid target :admin)))
              (setf granted-p t))
            t))))
      granted-p)))

(defun sql-role-has-role (subject target privileges)
  (sql-has-role target privileges subject))

(defun sql-shared-description-rows ()
  "Project shared descriptions for the bootstrap objects admitted by this cluster."
  (with-write-lock
    (let ((database (sql-find-database "postgres")))
      (when database
        (list (vector (database-oid database) 1262
                      "default administrative connection database"))))))

(defun sql-shared-object-description (oid catalog-name)
  "Look up a description using the same shared catalog rows as SQL scans."
  (let ((catalog (sql-system-relation-definition catalog-name)))
    (or (when catalog
          (let ((class-oid (sql-system-relation-descriptor-oid catalog)))
            (loop for row in (sql-shared-description-rows)
                  when (and (= oid (aref row 0)) (= class-oid (aref row 1)))
                    return (aref row 2))))
        +null+)))

(defun sql-storage-nodes-size (nodes)
  "Measure the persisted main and visibility-map forks of each storage node."
  (loop for node in nodes
        do (check-for-interrupts)
        sum (+ (smgr-relation-file-size node :main)
               (smgr-relation-file-size node :visibility))))

(defun sql-relation-size-nodes (oid include-indexes-p)
  "Resolve OID to its storage, attached indexes if requested, and presence."
  (declare (ftype function catalog-relation-storage-nodes))
  (let ((relation (or (find-table-by-oid oid) (find-index-by-oid oid)))
        (database (current-database)))
    (when relation
      (return-from sql-relation-size-nodes
        (values (catalog-relation-storage-nodes relation)
                (when (and include-indexes-p (pg-class-p relation))
                  (remove nil (mapcar #'pg-index-relfilenode (table-indexes relation))))
                t)))
    (catalog-map-visible-relations
     (lambda (name table)
       (declare (ignore name))
       (let ((toast (pg-class-toast table)))
         (when toast
           (cond ((= oid (pg-toast-oid toast))
                  (return-from sql-relation-size-nodes
                    (values (list (pg-toast-relfilenode toast))
                            (when include-indexes-p (list (pg-toast-index-relfilenode toast)))
                            t)))
                 ((= oid (pg-toast-index-oid toast))
                  (return-from sql-relation-size-nodes
                    (values (list (pg-toast-index-relfilenode toast)) nil t)))))))
     database :table)
    ;; These catalog rows have no physical relation fork in pg-lisp.
    (values nil nil
            (or (find oid +sql-system-relations+ :key #'sql-system-relation-descriptor-oid)
                (loop for sequence being the hash-values of (catalog-visible-sequences database)
                        thereis (= oid (pg-sequence-oid sequence)))))))

(defun sql-measure-relation-size (oid mode &optional (fork-name "main"))
  "Measure a visible relation's persisted forks before its storage can be replaced."
  (with-write-lock
    (multiple-value-bind (table-nodes index-nodes found-p)
        (sql-relation-size-nodes oid (member mode '(:indexes :total)))
      (when found-p (accept-relation-catalog-changes))
      (if found-p
          (ecase mode
            (:fork
             (let ((fork (cond ((string= fork-name "main") :main)
                               ((string= fork-name "vm") :visibility)
                               ((member fork-name '("fsm" "init") :test #'string=) nil)
                               (t (ereport "22023" "invalid fork name"
                                           :hint "Valid fork names are \"main\", \"fsm\", \"vm\", and \"init\".")))))
               (if (and fork table-nodes)
                   (smgr-relation-file-size (first table-nodes) fork)
                   0)))
            (:table (sql-storage-nodes-size table-nodes))
            (:indexes (sql-storage-nodes-size index-nodes))
            (:total (+ (sql-storage-nodes-size table-nodes)
                       (sql-storage-nodes-size index-nodes))))
          +null+))))

(defun sql-indexes-size (oid)
  (sql-measure-relation-size oid :indexes))

(defun sql-total-relation-size (oid)
  (sql-measure-relation-size oid :total))

(defun sql-relation-size (oid &optional (fork-name "main"))
  "Measure one fork of the addressed relation itself."
  (sql-measure-relation-size oid :fork fork-name))

(defun sql-relation-filenode (oid)
  "Return the live main-fork identity of a relation with physical storage."
  (with-write-lock
    (or (first (sql-relation-size-nodes oid nil)) +null+)))

(defun sql-relation-filepath (oid)
  "Return the main fork's path relative to the data directory."
  (declare (ftype function relation-file-relative-path))
  (let ((filenode (sql-relation-filenode oid)))
    (if (eq filenode +null+) +null+
        (relation-file-relative-path filenode :main))))

(defun sql-filenode-relation (tablespace filenode)
  "Find the visible owner of a physical node in the current database."
  (when (and (plusp filenode)
             (or (zerop tablespace) (= tablespace +sql-default-tablespace-oid+)))
    (with-write-lock
      (let ((database (current-database)))
        (catalog-map-visible-relations
         (lambda (name table)
           (declare (ignore name))
           (when (eql filenode (pg-class-relfilenode table))
             (return-from sql-filenode-relation (pg-class-oid table)))
           (let ((toast (pg-class-toast table)))
             (when toast
               (cond ((eql filenode (pg-toast-relfilenode toast))
                      (return-from sql-filenode-relation (pg-toast-oid toast)))
                     ((eql filenode (pg-toast-index-relfilenode toast))
                      (return-from sql-filenode-relation (pg-toast-index-oid toast)))))))
         database :table)
        (catalog-map-visible-relations
         (lambda (name index)
           (declare (ignore name))
           (when (eql filenode (pg-index-relfilenode index))
             (return-from sql-filenode-relation (pg-index-oid index))))
         database :index))))
  +null+)

(defun sql-table-size (oid)
  (sql-measure-relation-size oid :table))

(defun sql-database-size (identity)
  "Measure the committed relation forks owned by one database.
Relation files share base/ across databases, so use catalog ownership to exclude
shared cluster files and other databases. An empty database has zero bytes."
  (declare (ftype function catalog-relation-storage-nodes))
  (let ((nodes
          (with-write-lock
            (let ((database (or (sql-find-database identity)
                                (if (stringp identity)
                                    (ereport "3D000" "database ~s does not exist" identity)
                                    (ereport "42704" "database with OID ~d does not exist" identity)))))
              (delete-duplicates
               (loop for relations in (list (database-tables database) (database-indexes database))
                     nconc (loop for relation being the hash-values in relations
                                 nconc (catalog-relation-storage-nodes relation)))
               :test #'eql)))))
    (sql-storage-nodes-size nodes)))

(defparameter +sql-namespace-oids+
  '(("pg_catalog" . 11) ("pg_toast" . 99) ("public" . 2200)))

(defun sql-namespace-oid (name)
  "Return the OID of an admitted schema name, or NIL."
  (cdr (assoc name +sql-namespace-oids+ :test #'string=)))

(defun sql-namespace-rows ()
  "Expose the built-in schemas and their installed ownership and ACLs."
  (flet ((acl (owner)
           (make-sql-array :element-type-id :aclitem
                           :elements (vector (sql-makeaclitem owner owner "USAGE,CREATE" nil)
                                             (sql-makeaclitem 0 owner "USAGE" nil))
                           :dimensions '(2) :lower-bounds '(1))))
    (list (vector (sql-namespace-oid "pg_catalog") "pg_catalog" +bootstrap-role-oid+ (acl +bootstrap-role-oid+))
          (vector (sql-namespace-oid "pg_toast") "pg_toast" +bootstrap-role-oid+ +null+)
          (vector (sql-namespace-oid "public") "public" 6171 (acl 6171)))))

(defun sql-regnamespace-input (text)
  (cond
    ((string= text "-") 0)
    ((and (plusp (length text)) (every (lambda (c) (find c "0123456789")) text))
     (sql-oid-input text))
    (t
     (let ((name (parse-view-reference-text text)))
       (when (sql-relation-name-p name)
         (ereport "42602" "invalid schema name ~s" text))
       (or (sql-namespace-oid name)
           (ereport "3F000" "schema ~s does not exist" name))))))

(defun sql-regnamespace-output (oid)
  (if (zerop oid)
      "-"
      (or (car (rassoc oid +sql-namespace-oids+ :test #'eql))
          (format nil "~d" oid))))

(defun sql-replication-slot-row (row)
  "Adapt the private logical WAL snapshot to typed SQL values and column order."
  (flet ((lsn (slot)
           (let ((value (aref row slot)))
             (if (eq value +null+) value (sql-pg-lsn-input value)))))
    (vector (aref row 0) (aref row 1) (lsn 2) (lsn 3) (aref row 5) (aref row 4)
            (aref row 6) "logical" (aref row 7) nil
            (if (string= (aref row 5) "lost") "wal_removed" +null+) nil nil)))

(defun sql-public-replication-slot-row (slot policy keep-mb)
  "Build a public view row while the caller holds write and WAL locks.
Lost slots expose NULL restart while retaining their saved floor internally.
The retained-byte extension measures from the durable or flushed endpoint."
  (let* ((physical (wal-physical-slot-p slot))
         (restart (wal-replication-slot-restart-lsn slot))
         (lost (eq :lost (wal-replication-slot-wal-status slot)))
         (horizons (when (and physical (not lost)) (physical-slot-horizons slot)))
         (xmin (first horizons))
         (catalog-xmin (unless lost
                         (if physical (second horizons) (wal-replication-slot-catalog-xmin slot))))
         (database-oid (wal-replication-slot-database-oid slot))
         (database (when database-oid
                     (loop for database being the hash-values of (catalog-databases *catalog*)
                           when (eql database-oid (database-oid database))
                             return (database-name database))))
         (backend (wal-replication-slot-active-owner-backend slot))
         (inactive (wal-replication-slot-inactive-since slot))
         (durable (if (recovery-in-progress-p) (physical-slot-recovery-durable-lsn) *wal-durable-lsn*)))
    (flet ((nullable (value) (if (null value) +null+ value)))
      (vector (wal-replication-slot-name slot) (nullable (wal-replication-slot-plugin slot))
              (if physical "physical" "logical") (nullable database-oid) (nullable database)
              (wal-replication-slot-temporary-p slot)
              (not (null (wal-replication-slot-active-owner slot)))
              (if backend (backend-pid backend) +null+)
              (if xmin (xid32-of xmin) +null+)
              (if catalog-xmin (xid32-of catalog-xmin) +null+)
              (if lost +null+ (nullable restart))
              (nullable (wal-replication-slot-confirmed-flush-lsn slot))
              (wal-slot-catalog-status slot policy keep-mb)
              (wal-slot-safe-wal-bytes slot policy keep-mb)
              nil +null+ (if (zerop inactive) +null+ inactive)
              (if physical +null+ nil) (if lost "wal_removed" +null+)
              nil nil +null+ (if (or lost (null restart)) 0 (max 0 (- durable restart)))))))

(declaim (ftype function startup-retention-inputs))

(defun sql-replication-slot-rows ()
  "Snapshot both slot kinds under write-before-WAL locking.
Capture policy and keep size once for every row in the snapshot."
  (with-write-lock
    (sb-thread:with-mutex (*wal-lock*)
      (multiple-value-bind (policy keep-mb) (startup-retention-inputs)
        (loop for slot being the hash-values of *wal-replication-slots*
              collect (sql-public-replication-slot-row slot policy keep-mb))))))

(defun make-replication-slot-result-iterator ()
  "Project the public snapshot to the 21 columns of pg_get_replication_slots."
  (let ((rows (sql-replication-slot-rows))
        (positions (mapcar (lambda (field)
                             (position (first field) +sql-replication-slot-fields+
                                       :key #'first :test #'string=))
                           +replication-slot-result-fields+)))
    (lambda ()
      (if rows
          (let ((row (pop rows)))
            (values (make-sql-record
                     :fields +replication-slot-result-fields+
                     :values (map 'vector (lambda (position) (aref row position)) positions))
                    t))
          (values nil nil)))))

(defun sql-rewrite-rows ()
  "Project the implicit SELECT rule of each visible stored view.
The read-only rule OID is the view OID within this catalog."
  (with-write-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (when (pg-class-view-definition table)
           (let ((oid (pg-class-oid table)))
             (push (vector oid "_RETURN" oid (char-code #\1) (char-code #\O) t) rows))))
       (current-database) :table)
      rows)))

(defun sql-get-rule-definition (oid &optional pretty)
  "Deparse the implicit SELECT rule of the corresponding stored view."
  (declare (ignore pretty))
  (with-write-lock
    (let ((view (find-table-by-oid oid)))
      (if (and view (pg-class-view-definition view))
          (format nil "CREATE RULE \"_RETURN\" AS ON SELECT TO public.~a DO INSTEAD ~a;"
                  (catalog-display-identifier (pg-class-name view))
                  (string-right-trim '(#\; #\Space #\Newline #\Tab)
                                     (view-definition-display-sql view)))
          +null+))))

(defun sql-view-rows ()
  "Snapshot public view metadata using the session's transaction-private catalog."
  (with-write-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name relation)
         (let ((definition (pg-class-view-definition relation)))
           (when definition
             (push (vector "public" name (pg-view-definition-owner definition)
                           (view-definition-display-sql relation :ordinary-view))
                   rows))))
       (current-database) :table)
      (sort rows #'string< :key (lambda (row) (aref row 1))))))

(defun sql-get-view-definition (identity &optional pretty-or-width)
  "Return a view definition by OID or SQL relation name in the current catalog."
  (with-write-lock-if-needed
    (let* ((relation (etypecase identity
                       (integer (find-table-by-oid identity))
                       (string (sql-relation-or-error (parse-view-reference-text identity)))))
           (definition (and relation (pg-class-view-definition relation))))
      (or (and definition (view-definition-display-sql relation (or pretty-or-width :ordinary-view))) +null+))))

(defun regclass-definition-version (relation)
  "Snapshot the catalog fields whose publication can invalidate a regclass constant."
  (typecase relation
    (pg-sequence
     ;; Current value changes do not publish a new definition.
     (cons (pg-sequence-oid relation) (pg-sequence-definition-revision relation)))
    (pg-class
     ;; PostgreSQL invalidates on changed pg_class estimates, independently
     ;; of whether ANALYZE refreshed the per-column statistics.
     (let* ((replacement (current-relation-replacement (pg-class-relfilenode relation) :main))
            (statistics (unless replacement (pg-class-statistics relation))))
       (list (pg-class-name relation)
             ;; The first private replacement and its later publication each
             ;; invalidate existing plans. Repeated private truncations reuse it.
             (pg-class-heap-generation relation)
             (not (null replacement))
             ;; A staged index changes visible membership before pg_class is published.
             (sort (if (and *backend* (backend-catalog-transaction *backend*))
                       (mapcar #'pg-index-oid (table-indexes relation))
                       (copy-list (pg-class-indexes relation)))
                   #'<)
             (copy-tree (pg-class-autovacuum-options relation))
             (and statistics (pg-table-statistics-row-count statistics))
             (unless replacement (copy-list (pg-class-vacuum-page-estimate relation)))
             (catalog-relation-definition-version relation))))
    (t (catalog-relation-definition-version relation))))

(defun sql-public-relation-oid (name database &optional observe-definition-p)
  "Find a public relation OID and optionally snapshot its definition."
  (let* ((transaction (backend-catalog-transaction *backend*))
         (relation (or (lookup-table-by-name name database)
                       (if transaction
                           (catalog-transaction-lookup transaction :index name)
                           (gethash name (database-indexes database)))
                       (gethash name (catalog-visible-sequences database)))))
    (values (etypecase relation
              (null nil)
              (pg-class (pg-class-oid relation))
              (pg-index (pg-index-oid relation))
              (pg-sequence (pg-sequence-oid relation)))
            (when observe-definition-p
              (regclass-definition-version relation)))))

(defun sql-visible-sequence-by-oid (oid database)
  (catalog-sequence-by-oid oid (catalog-visible-sequences database)))

(defun sql-public-relation-by-oid (oid database)
  (or (find-table-by-oid oid)
      (find-index-by-oid oid)
      (sql-visible-sequence-by-oid oid database)))

(defun sql-public-relation-name-by-oid (oid database)
  (let ((relation (sql-public-relation-by-oid oid database)))
    (etypecase relation
      (null nil)
      (pg-class (pg-class-name relation))
      (pg-index (pg-index-name relation))
      (pg-sequence (pg-sequence-name relation)))))

(defun sql-public-relation-visible-p (name path)
  (and (member "public" path :test #'string=)
       (or (string= (first path) "public")
           (not (sql-system-relation-definition name)))))

(defun local-relation-cache-key-p (transaction key)
  "Keep private relation definitions out of the committed observation cache."
  (let* ((names (when transaction (catalog-transaction-names transaction)))
         (entries (when (and names (plusp (hash-table-count names))) names))
         (replacements (when *backend* (backend-relation-replacements *backend*)))
         (oid (unless (stringp key) (if (consp key) (cdr key) key)))
         (table (when (or entries replacements)
                  (if oid (find-table-by-oid oid) (lookup-table-by-name key))))
         (table-oid (when table (pg-class-oid table))))
    (flet ((affected-p (object kind oid-of)
             (and object
                  (or (and oid (eql oid (funcall oid-of object)))
                      (and table-oid (eq kind :index)
                           (eql table-oid (pg-index-table-oid object)))))))
      (or (and table replacements
               (current-relation-replacement (pg-class-relfilenode table) :main))
          (and entries
               (or (and (stringp key)
                        (or (gethash (cons :table key) entries)
                            (gethash (cons :index key) entries)
                            (gethash (cons :sequence key) entries)))
                   (loop for entry-key being the hash-keys of entries using (hash-value entry)
                         for kind = (car entry-key)
                         for oid-of = (case kind
                                        (:table #'pg-class-oid)
                                        (:index #'pg-index-oid)
                                        (:sequence #'pg-sequence-oid))
                           thereis (and oid-of
                                        (or (affected-p (catalog-transaction-entry-base entry) kind oid-of)
                                            (affected-p (catalog-transaction-entry-object entry) kind oid-of))))))))))

(defun read-relation-name-cache-key (key &optional (observe-definition-p t) (database (current-database)))
  "Read the live value and definition associated with a no-lock cache key."
  (etypecase key
    (string (sql-public-relation-oid key database observe-definition-p))
    (cons (sql-public-relation-name-by-oid (cdr key) database))
    (integer (values key
                     (regclass-definition-version
                      (sql-public-relation-by-oid key database))))))

(defun synchronize-relation-name-cache-generation ()
  "Accept published catalog changes at a catalog invalidation boundary.
The caller holds the catalog write lock."
  (unless (eql (backend-relation-name-cache-generation *backend*) *catalog-durable-generation*)
    (let ((cache (backend-relation-name-cache *backend*))
          (transaction (backend-catalog-transaction *backend*)))
      (when cache
        (let ((database (current-database))
              (private-changes-p
                (or (and transaction (plusp (hash-table-count (catalog-transaction-names transaction))))
                    (backend-relation-replacements *backend*))))
          (let ((committed-name-maps-p
                  (and (not private-changes-p)
                       (or (null transaction) (eq database (catalog-transaction-database transaction)))))
                (tables (database-tables database))
                (indexes (database-indexes database))
                (sequences (database-sequences database)))
            (maphash (lambda (key entry)
                       (when (cond
                               ((and committed-name-maps-p (stringp key) (null (car entry)))
                                ;; A name miss has no definition to compare.
                                (or (gethash key tables) (gethash key indexes)
                                    (gethash key sequences)))
                               ((and private-changes-p (local-relation-cache-key-p transaction key)) t)
                               (t
                                (multiple-value-bind (value version)
                                    (read-relation-name-cache-key key t database)
                                  (not (and (equal value (car entry))
                                            (equal version (cdr entry)))))))
                         (remhash key cache)))
                     cache)))))
    (setf (backend-relation-name-cache-generation *backend*) *catalog-durable-generation*)))

(defun call-with-no-lock-relation-cache (key &optional observe-definition-p)
  "Keep an observed catalog value until the next accepting boundary.
Dropping observations at a fixed capacity would make previously seen names
look cold and accept peer DDL before PostgreSQL's catcache would."
  (when (and *backend* (not (backend-explicit *backend*)))
    (synchronize-relation-name-cache-generation))
  (if (and *backend*
           (not (local-relation-cache-key-p (backend-catalog-transaction *backend*) key)))
      (let ((cache (or (backend-relation-name-cache *backend*)
                       (setf (backend-relation-name-cache *backend*)
                             (make-hash-table :test #'equal)))))
        (multiple-value-bind (entry found-p) (gethash key cache)
          (if found-p
              (values (car entry) (cdr entry))
              (progn
                ;; A cold name or output lookup scans pg_class. A numeric
                ;; input keeps its OID without a syscache lookup in C.
                ;; SearchCatCacheMiss accepts changes when its scan takes a
                ;; new AccessShareLock and releases that lock after the scan.
                (when (and (not (integerp key))
                           (not (member (sql-system-relation-descriptor-oid
                                         (sql-system-relation-definition "pg_class"))
                                        (backend-virtual-relation-reads *backend*)
                                        :test #'eql)))
                  (synchronize-relation-name-cache-generation))
                (multiple-value-bind (oid version) (read-relation-name-cache-key key)
                  (setf (gethash key cache) (cons oid version))
                  (values oid version))))))
      (read-relation-name-cache-key key (or observe-definition-p *backend*))))

(defun observe-numeric-regclass-oid (oid)
  "Observe the definition of a numeric regclass constant without changing its value."
  (with-write-lock-if-needed
    (call-with-no-lock-relation-cache oid)))

(defun cached-public-relation-oid (name observe-definition-p)
  (call-with-no-lock-relation-cache name observe-definition-p))

(defun resolve-sql-regclass-input (text &optional (error-p t) observe-definition-p)
  "Resolve a regclass literal using the effective SQL relation namespace."
  (cond
    ((string= text "-") 0)
    ((and (plusp (length text)) (every (lambda (c) (find c "0123456789")) text))
     (let ((oid (sql-oid-input text)))
       (if observe-definition-p
           (values oid (nth-value 1 (observe-numeric-regclass-oid oid)) oid)
           oid)))
    (t
     (let* ((reference (parse-view-reference-text text))
            (name (sql-relation-base-name reference))
            (schemas (if (sql-relation-name-p reference)
                         (list (sql-relation-name-schema reference))
                         (effective-sql-search-path))))
       (with-write-lock-if-needed
         (block lookup
           (dolist (schema schemas)
             (multiple-value-bind (oid version)
                 (cond ((string= schema "public")
                        (cached-public-relation-oid name observe-definition-p))
                       ((string= schema "pg_catalog")
                        (let ((entry (sql-system-relation-definition name)))
                          (when entry (sql-system-relation-descriptor-oid entry)))))
               (when oid
                 (return-from lookup
                   (values oid version (when (string= schema "public") name))))))
           (when error-p (ereport "42P01" "relation ~s does not exist" text))))))))

(defun sql-regclass-input (text)
  (resolve-sql-regclass-input text))

(defun sql-to-regclass (text)
  "Use the regclass input rules, returning SQL NULL on invalid input."
  (handler-case
      (or (resolve-sql-regclass-input text nil) +null+)
    (pg-error (condition)
      (if (member (pg-error-sqlstate condition) '("42602" "22P02" "22003")
                  :test #'string=)
          +null+
          (error condition)))))

(defun sql-regclass-output (oid &optional qualify-all-p use-session-cache-p)
  "Render a safely quoted name, optionally qualifying it independently of search path."
  (when (zerop oid) (return-from sql-regclass-output "-"))
  (with-write-lock-if-needed
    (let* ((database (current-database))
           (catalog (sql-system-relation-definition oid))
           (path (effective-sql-search-path))
           (name (if catalog
                     (sql-system-relation-descriptor-name catalog)
                     (if use-session-cache-p
                         (call-with-no-lock-relation-cache (cons :output oid))
                         (sql-public-relation-name-by-oid oid database)))))
      (if name
          (let ((qualify-p
                  (or qualify-all-p
                      (if catalog
                          (and (string= (first path) "public")
                               (if use-session-cache-p
                                   (cached-public-relation-oid name nil)
                                   (sql-public-relation-oid name database)))
                          (not (sql-public-relation-visible-p name path))))))
            (format nil "~a~a" (if qualify-p (if catalog "pg_catalog." "public.") "")
                    (if use-session-cache-p
                        (catalog-display-identifier name)
                        (catalog-sql-quote-ident name))))
          (format nil "~d" oid)))))

(defun partition-catalog-relation (oid)
  "Resolve a visible table or index that can own a partition link."
  (or (find-table-by-oid oid) (find-index-by-oid oid)))

(defun partition-catalog-parent-oid (relation)
  (etypecase relation
    (pg-class
     (let ((bound (pg-class-partition-bound relation)))
       (when bound (partition-bound-parent-oid bound))))
    (pg-index (pg-index-parent-index-oid relation))))

(defun partition-catalog-parent-p (relation)
  (etypecase relation
    (pg-class (not (null (pg-class-partitioning relation))))
    (pg-index (pg-index-partitioned-p relation))))

(defun partition-catalog-child-oids (relation)
  "Snapshot direct children; index links use the same visible catalog as pg_inherits."
  (etypecase relation
    (pg-class
     (map 'list #'partition-bound-oid
          (partition-descriptor-ranges (pg-class-partitioning relation))))
    (pg-index
     (let ((children nil)
           (oid (pg-index-oid relation)))
       (catalog-map-visible-relations
        (lambda (name child)
          (declare (ignore name))
          (when (eql (pg-index-parent-index-oid child) oid)
            (push (pg-index-oid child) children)))
        (current-database) :index)
       (nreverse children)))))

(defun partition-catalog-ancestor-oids (oid)
  "Return one-level table or index ancestry from the caller's catalog view."
  (let ((relation (partition-catalog-relation oid)))
    (when relation
      (let ((parent-oid (partition-catalog-parent-oid relation)))
        (cond (parent-oid (list oid parent-oid))
              ((partition-catalog-parent-p relation) (list oid)))))))

(defun make-partition-tree-iterator (oid)
  "Snapshot a one-level table or index tree, including a leaf queried as root."
  (make-status-record-iterator
   +partition-tree-result-fields+
   (with-catalog-read-lock
     (let* ((relation (partition-catalog-relation oid))
            (parent-oid (and relation (partition-catalog-parent-oid relation))))
       (cond
         (parent-oid
          (list (vector oid parent-oid t 0)))
         ((and relation (partition-catalog-parent-p relation))
          (cons (vector oid +null+ nil 0)
                (loop for child-oid in (partition-catalog-child-oids relation)
                      collect (vector child-oid oid t 1)))))))))

(defun sql-get-partkeydef (oid)
  "Describe the supported one-column RANGE key for a visible parent."
  (with-catalog-read-lock
    (let* ((table (find-table-by-oid oid))
           (descriptor (and table (pg-class-partitioning table))))
      (if descriptor
          (format nil "RANGE (~a)"
                  (catalog-display-identifier
                   (pg-column-name
                    (aref (pg-class-columns table)
                          (1- (partition-descriptor-attnum descriptor))))))
          +null+))))

(defun sql-partition-bound-endpoint-display (value type)
  "Render an accepted RANGE endpoint in the session's SQL output format."
  (case value
    (:minvalue "MINVALUE")
    (:maxvalue "MAXVALUE")
    (otherwise (catalog-sql-literal (value->text value type)))))

(defstruct sql-partition-bound
  "Detached catalog value: deparse remains valid after the leaf is detached."
  type lower upper)

(defun sql-partition-bound-output (value)
  "Deparse a captured RANGE bound without consulting live partition metadata."
  (format nil "FOR VALUES FROM (~a) TO (~a)"
          (sql-partition-bound-endpoint-display
           (sql-partition-bound-lower value) (sql-partition-bound-type value))
          (sql-partition-bound-endpoint-display
           (sql-partition-bound-upper value) (sql-partition-bound-type value))))

(defparameter +sql-partition-bound-prefix+
  (format nil "~cPGB|" (code-char 31))
  "Private scalar token for a captured, typed RANGE bound.")

(defun sql-partition-bound-encode-endpoint (value)
  (case value
    (:minvalue "MIN")
    (:maxvalue "MAX")
    (otherwise (write-to-string value :base 10 :radix nil))))

(defun sql-partition-bound-encode (value)
  "Keep catalog node values scalar through sort, grouping, and spill paths."
  (when value
    (format nil "~a~a|~a|~a" +sql-partition-bound-prefix+
            (ecase (sql-partition-bound-type value)
              (:int8 "i") (:timestamp "t") (:timestamptz "z"))
            (sql-partition-bound-encode-endpoint (sql-partition-bound-lower value))
            (sql-partition-bound-encode-endpoint (sql-partition-bound-upper value)))))

(defun sql-partition-bound-decode-endpoint (text)
  (cond ((string= text "MIN") :minvalue)
        ((string= text "MAX") :maxvalue)
        ((and (plusp (length text)) (<= (length text) 20))
         (handler-case
             (let ((value (parse-integer text :junk-allowed nil)))
               (when (<= (- (expt 2 63)) value (1- (expt 2 63))) value))
           (parse-error () nil)))))

(defun sql-partition-bound-decode (text)
  "Recognize only the private fixed-field scalar format, never read Lisp syntax."
  (when (and (stringp text)
             (<= (length +sql-partition-bound-prefix+) (length text))
             (string= +sql-partition-bound-prefix+ text
                      :end2 (length +sql-partition-bound-prefix+)))
    (let* ((start (length +sql-partition-bound-prefix+))
           (first (position #\| text :start start))
           (second (and first (position #\| text :start (1+ first)))))
      (when (and first second (null (position #\| text :start (1+ second))))
        (let* ((type (cond ((string= text "i" :start1 start :end1 first) :int8)
                           ((string= text "t" :start1 start :end1 first) :timestamp)
                           ((string= text "z" :start1 start :end1 first) :timestamptz)))
               (lower (sql-partition-bound-decode-endpoint
                       (subseq text (1+ first) second)))
               (upper (sql-partition-bound-decode-endpoint
                       (subseq text (1+ second)))))
          (when (and type lower upper)
            (make-sql-partition-bound :type type :lower lower :upper upper)))))))

(defun sql-partition-bound-value (table)
  "Capture the typed bound while the pg_class row is materialized."
  (let ((bound (pg-class-partition-bound table)))
    (when bound
      (let* ((attnum (partition-child-attnum bound (partition-bound-attnum bound)))
             (column (aref (pg-class-columns table) (1- attnum))))
        (make-sql-partition-bound
         :type (pg-column-type column)
         :lower (partition-bound-lower bound)
         :upper (partition-bound-upper bound))))))

(defun make-partition-ancestors-iterator (oid)
  "Snapshot the input partition and its immediate parent in catalog order."
  (let ((ancestors (with-catalog-read-lock (partition-catalog-ancestor-oids oid))))
    (lambda ()
      (if ancestors
          (values (pop ancestors) t)
          (values nil nil)))))

(defun sql-partition-root (oid)
  "Return the supported RANGE root for a visible parent or leaf."
  (with-catalog-read-lock
    (let ((ancestors (partition-catalog-ancestor-oids oid)))
      (if ancestors (car (last ancestors)) +null+))))

(defun sql-table-is-visible (oid)
  "Apply relation-name shadowing to the effective SQL search path."
  (with-write-lock
    (let* ((database (current-database))
           (catalog (sql-system-relation-definition oid))
           (public-name (unless catalog (sql-public-relation-name-by-oid oid database)))
           (path (effective-sql-search-path)))
      (cond
        (catalog
         (or (not (string= (first path) "public"))
             (not (sql-public-relation-oid
                   (sql-system-relation-descriptor-name catalog) database))))
        (public-name
         (sql-public-relation-visible-p public-name path))
        ;; Owned TOAST relations exist but their namespace is never in the
        ;; supported search path. An unknown OID instead yields SQL NULL.
        (t (catalog-map-visible-relations
            (lambda (name table)
              (declare (ignore name))
              (let ((toast (pg-class-toast table)))
                (when (and toast (or (= oid (pg-toast-oid toast))
                                     (= oid (pg-toast-index-oid toast))))
                  (return-from sql-table-is-visible nil))))
            database :table)
           +null+)))))

(defconstant +sql-heap-access-method-oid+ 2)
(defparameter +sql-supported-access-methods+
  `((,+sql-heap-access-method-oid+ "heap" #\t 3 "heap_tableam_handler" :table-am-handler
                                   "heap table access method" "row-oriented heap table access method handler")
    (,+sql-btree-access-method-oid+ "btree" #\i 330 "bthandler" :index-am-handler
                                    "b-tree index access method" "btree index access method handler")
    (,+sql-gin-access-method-oid+ "gin" #\i 333 "ginhandler" :index-am-handler
                                  "GIN index access method" "gin index access method handler")
    (,+sql-brin-access-method-oid+ "brin" #\i 335 "brinhandler" :index-am-handler
                                   "block range index (BRIN) access method" "brin index access method handler"))
  "Bootstrap access methods for native tables and indexes.
Each entry records the method OID, name, kind, handler OID, handler name,
handler result type, method description, and handler description.")

(defun sql-access-method-rows ()
  (loop for (oid name kind handler) in +sql-supported-access-methods+
        collect (vector oid name handler (char-code kind))))

(defun sql-opclass-is-visible (oid)
  "All supported operator classes are in the implicitly visible pg_catalog."
  (if (or (assoc oid +sql-btree-operator-classes+) (assoc oid +lossy-index-classes+)) t +null+))

(defun sql-opfamily-is-visible (oid)
  "All supported operator families are in the implicitly visible pg_catalog."
  (if (or (find oid +sql-btree-operator-classes+ :key #'third)
          (find oid +lossy-index-classes+ :key #'third)) t +null+))

(defun sql-catalog-binary-operator (operator left right)
  "Find a built-in binary operator by its exact operand types."
  (find-if (lambda (entry)
             (and (eq (first entry) left)
                  (eq (or (nth 14 entry) left) right)
                  (string= (second entry) operator)))
           +sql-catalog-binary-operators+))

(defun sql-regoperator-input (text)
  "Resolve an exact catalogued operator signature or a numeric OID."
  (if (and (plusp (length text)) (every (lambda (char) (find char "0123456789")) text))
      (sql-oid-input text)
      (multiple-value-bind (operator schema left right) (parse-regoperator-reference text)
        (or (and (or (null schema) (string= schema "pg_catalog"))
                 (if (null left)
                     (second (sql-catalog-prefix-operator operator right))
                     (third (sql-catalog-binary-operator operator left right))))
            (ereport "42883" "operator does not exist: ~a" text)))))

(defun sql-catalog-operator-by-oid (oid)
  (find oid +sql-catalog-binary-operators+ :key #'third))

(defun sql-catalog-binary-negator (operator left right)
  "Return the name of the exact signature's pg_operator.oprnegate, if any."
  (let ((oid (fifth (sql-catalog-binary-operator operator left right))))
    (when (and oid (plusp oid))
      (second (sql-catalog-operator-by-oid oid)))))

(defun sql-catalog-prefix-operator-by-oid (oid)
  (find oid +sql-catalog-prefix-operators+ :key #'second))

(defun sql-operator-is-visible (oid)
  "All admitted operators are in the implicitly visible pg_catalog."
  (if (or (sql-catalog-operator-by-oid oid) (sql-catalog-prefix-operator-by-oid oid)) t +null+))

(defun sql-operator-description (oid)
  "Return the C bootstrap description for an admitted operator."
  (let ((prefix (sql-catalog-prefix-operator-by-oid oid)))
    (when prefix
      (return-from sql-operator-description
        (cdr (assoc (fifth prefix)
                    '(("-" . "negate") ("@" . "absolute value")
                      ("|/" . "square root") ("||/" . "cube root")
                      ("+" . "unary plus") ("~" . "bitwise not"))
                    :test #'string=)))))
  (case oid
    (966 (return-from sql-operator-description "add/update ACL item"))
    (967 (return-from sql-operator-description "remove ACL item"))
    ((968 2751) (return-from sql-operator-description "contains"))
    (2750 (return-from sql-operator-description "overlaps"))
    (2752 (return-from sql-operator-description "is contained by")))
  (let* ((entry (sql-catalog-operator-by-oid oid))
         (operator (second entry)))
    (when entry
      (when (eq (first entry) :bit)
        (cond ((string= operator "<<") (return-from sql-operator-description "bitwise shift left"))
              ((string= operator ">>") (return-from sql-operator-description "bitwise shift right"))))
      (cdr (assoc operator
                  '(("^@" . "starts with") ("=" . "equal") ("<>" . "not equal")
                    ("<" . "less than") ("<=" . "less than or equal")
                    (">" . "greater than") (">=" . "greater than or equal")
                    ("<<" . "is subnet") ("<<=" . "is subnet or equal")
                    (">>" . "is supernet") (">>=" . "is supernet or equal")
                    ("&&" . "overlaps (is subnet or supernet)")
                    ("&" . "bitwise and") ("|" . "bitwise or") ("#" . "bitwise exclusive or")
                    ("-" . "subtract") ("+" . "add") ("||" . "concatenate"))
                  :test #'string=)))))

(defun sql-regoperator-output (oid)
  "Render the signature for an admitted built-in operator."
  (let ((prefix (sql-catalog-prefix-operator-by-oid oid)))
    (when prefix
      (return-from sql-regoperator-output
        (format nil "~a(NONE,~a)" (fifth prefix)
                (sql-format-type-name (first prefix) +null+)))))
  (let ((entry (sql-catalog-operator-by-oid oid)))
    (if entry
        (destructuring-bind (left operator &optional oid commutator negator function restriction
                                             join name source member family strategy hash-p right result)
            entry
          (declare (ignore oid commutator negator function restriction join name source member family strategy hash-p result))
          (format nil "~a(~a,~a)" operator
                  (sql-format-type-name left +null+)
                  (sql-format-type-name (or right left) +null+)))
        (format nil "~d" oid))))

(defun sql-operator-rows ()
  (nconc
   (loop for (type operator oid commutator negator function restriction join
                   nil nil nil nil nil hash-p right result)
           in +sql-catalog-binary-operators+
         for type-oid = (sql-native-signature-type-oid type)
         collect (vector oid operator 11 +bootstrap-role-oid+ (char-code #\b)
                         (and (string= operator "=") (not (eq type :aclitem)))
                         hash-p type-oid (sql-native-signature-type-oid (or right type)) (type-oid (or result :bool))
                         commutator negator function restriction join))
   (loop for (type oid function nil operator) in +sql-catalog-prefix-operators+
         for type-oid = (type-oid type)
         collect (vector oid operator 11 +bootstrap-role-oid+ (char-code #\l)
                         nil nil 0 type-oid type-oid 0 0 function 0 0))))

(defun sql-access-method-operator-rows ()
  (nconc
   (loop for (type nil operator nil nil nil nil nil nil nil oid family strategy nil right)
           in +sql-catalog-binary-operators+
         when strategy
           collect (vector oid family (sql-native-signature-type-oid type)
                           (sql-native-signature-type-oid (or right type)) strategy (char-code #\s)
                           operator (if (find family +lossy-index-classes+ :key #'third)
                                        +sql-gin-access-method-oid+ +sql-btree-access-method-oid+) 0))
   (loop for (left nil operator nil nil nil nil nil nil nil nil nil strategy nil right)
           in +sql-catalog-comparison-operators+
         for (nil family nil base . types) = (assoc left +brin-minmax-members+)
         for position = (position (or right left) types)
         when (and position strategy)
           collect (vector (+ base (* position 5) (1- strategy)) family
                           (type-oid left) (type-oid (or right left)) strategy (char-code #\s)
                           operator +sql-brin-access-method-oid+ 0))))

(defun sql-access-method-procedure-rows ()
  "Project support numbers and procedure identities from pg_amproc.dat."
  (nconc
   (loop for (oid left right support-number procedure-oid nil family) in +sql-btree-support+
         collect (vector oid (or family 1976) (sql-native-signature-type-oid left)
                         (sql-native-signature-type-oid right) support-number procedure-oid))
   (loop for (number procedure) in +gin-jsonb-support+
         for oid from 10289
         collect (vector oid 4036 (type-oid :jsonb) (type-oid :jsonb) number procedure))
   (loop for (number procedure) in +gin-trigram-support+
         for oid from 16026
         collect (vector oid 16018 (type-oid :text) (type-oid :text) number procedure))
   (loop for (type family first) in +brin-minmax-members+
         for input = (type-oid type)
         append (loop for (number procedure) in +brin-minmax-support+
                      for oid from first
                      collect (vector oid family input input number procedure)))))

(defun sql-btree-key-storage-description (input-oid)
  "Return the storage OID and length override for an operator class, when present."
  ;; C's name_ops stores a cstring rather than the padded name datum.
  (when (= input-oid (type-oid :name))
    (values (type-oid :cstring) (sql-expression-type-length :cstring))))

(defun sql-operator-class-rows ()
  (nconc
   (loop for (oid name family nil type) in +sql-btree-operator-classes+
         collect (vector oid +sql-btree-access-method-oid+ name 11
                         +bootstrap-role-oid+ family type t (or (sql-btree-key-storage-description type) 0)))
   (loop for (oid name family nil type method storage explicit) in +lossy-index-classes+
         collect (vector oid (index-am-oid (index-access-method method)) name 11
                         +bootstrap-role-oid+ family (type-oid type) (not explicit) (type-oid storage)))))

(defun sql-operator-family-rows ()
  (let ((seen (make-hash-table)))
    (flet ((families (classes method)
             (loop for (nil nil oid name nil am) in classes
                   unless (gethash oid seen)
                     collect (vector oid (or method (index-am-oid (index-access-method am)))
                                     name 11 +bootstrap-role-oid+)
                     and do (setf (gethash oid seen) t))))
      (nconc (families +sql-btree-operator-classes+ +sql-btree-access-method-oid+)
             (families +lossy-index-classes+ nil)))))

(defun sql-index-operator-class-vector (types)
  (make-sql-oidvector (map 'vector #'sql-btree-operator-class-oid types)))

(defun sql-class-index-reloptions (index)
  (let ((pages (pg-index-pages-per-range index)))
    (if pages
        (make-sql-array :element-type-id :text :elements (vector (format nil "pages_per_range=~d" pages))
                        :dimensions '(1) :lower-bounds '(1))
        +null+)))

(defun sql-class-autovacuum-reloptions (table &optional toast-p)
  "Expose explicit heap or owned TOAST policy in pg_class.reloptions."
  (let ((entries
          (loop for (key value) on (pg-class-autovacuum-options table) by #'cddr
                for toast-key = (car (rassoc key +toast-autovacuum-option-keys+))
                when (eq toast-p (not (null toast-key)))
                  collect (format nil "~(~a~)=~a"
                                  (or toast-key key)
                                  (catalog-autovacuum-option-text key value)))))
    (if entries
        (make-sql-array :element-type-id :text :elements (coerce entries 'vector)
                        :dimensions (list (length entries)) :lower-bounds '(1))
        +null+)))

(defparameter +sql-ri-trigger-procedures+
  '((1644 "RI_FKey_check_ins") (1645 "RI_FKey_check_upd")
    (1646 "RI_FKey_cascade_del") (1647 "RI_FKey_cascade_upd")
    (1648 "RI_FKey_restrict_del") (1649 "RI_FKey_restrict_upd")
    (1650 "RI_FKey_setnull_del") (1651 "RI_FKey_setnull_upd")
    (1652 "RI_FKey_setdefault_del") (1653 "RI_FKey_setdefault_upd")
    (1654 "RI_FKey_noaction_del") (1655 "RI_FKey_noaction_upd"))
  "PostgreSQL procedure identities for the supported referential hooks.")

(defun sql-map-foreign-key-triggers (function)
  "Visit the enforcing hooks of transaction-visible foreign keys under the catalog lock."
  (catalog-map-visible-relations
   (lambda (name child)
     (declare (ignore name))
     (dolist (constraint (pg-class-foreign-keys child))
       (let ((parent-oid (pg-foreign-key-referenced-table-oid constraint))
             (child-oid (pg-class-oid child)))
         (loop for oid in (pg-foreign-key-trigger-oids constraint)
               for event in '(:delete :update :insert :update)
               for action in (list (pg-foreign-key-delete-action constraint)
                                   (pg-foreign-key-update-action constraint) nil nil)
               for procedure = (if action
                                   (+ (ecase action
                                        (:cascade 1646) (:restrict 1648) (:set-null 1650)
                                        (:set-default 1652) (:no-action 1654))
                                      (if (eq event :update) 1 0))
                                   (if (eq event :update) 1645 1644))
               for can-defer = (or (null action) (eq action :no-action))
               do (funcall function oid event procedure (not (null action))
                           (if action parent-oid child-oid) (if action child-oid parent-oid)
                           constraint (and can-defer (pg-foreign-key-deferrable-p constraint))
                           (and can-defer (pg-foreign-key-initially-deferred-p constraint)))))))
   (current-database) :table))

(defun sql-trigger-name (oid action-p)
  (format nil "RI_ConstraintTrigger_~a_~d" (if action-p "a" "c") oid))

(defun sql-trigger-rows ()
  (with-write-lock
    (let ((rows nil)
          (attributes (make-sql-array :element-type-id :int2 :elements #()
                                      :dimensions '(0) :lower-bounds '(0)))
          (arguments (make-array 0 :element-type '(unsigned-byte 8))))
      (sql-map-foreign-key-triggers
       (lambda (oid event procedure action-p table other-table constraint deferrable deferred)
         (push (vector oid table 0 (sql-trigger-name oid action-p) procedure
                       (ecase event (:insert 5) (:delete 9) (:update 17)) (char-code #\O) t
                       other-table (pg-foreign-key-referenced-index-oid constraint)
                       (pg-foreign-key-oid constraint) deferrable deferred 0
                       attributes arguments +null+ +null+ +null+)
               rows)))
      rows)))

(defun sql-get-trigger-definition (oid &optional pretty)
  (with-write-lock
    (let ((path (effective-sql-search-path)))
      (flet ((relation-name (relation qualify-p)
               (let ((name (pg-class-name (find-table-by-oid relation))))
                 (concatenate 'string
                              (if (or qualify-p (not (sql-public-relation-visible-p name path)))
                                  "public." "")
                              (catalog-display-identifier name)))))
        (sql-map-foreign-key-triggers
         (lambda (trigger event procedure action-p table other-table constraint deferrable deferred)
           (declare (ignore constraint))
           (when (= oid trigger)
             (return-from sql-get-trigger-definition
               (format nil "CREATE CONSTRAINT TRIGGER ~a AFTER ~a ON ~a FROM ~a ~:[NOT ~;~]DEFERRABLE INITIALLY ~:[IMMEDIATE~;DEFERRED~] FOR EACH ROW EXECUTE FUNCTION ~a"
                       (catalog-display-identifier (sql-trigger-name trigger action-p))
                       (symbol-name event) (relation-name table (not pretty))
                       (relation-name other-table nil) deferrable deferred
                       (sql-regproc-output procedure t))))))))
    +null+))

(defun sql-class-row (oid name kind columns &key (namespace 2200) (toast-oid 0) (filenode 0) partition-p has-children
                                              (identity #\n) has-index has-triggers (check-count 0) (reloptions +null+)
                                              (reltuples -1.0f0) (all-frozen 0) (all-visible 0) (pages 0) (frozen-xid 0) (row-type 0)
                                              (bound-sql +null+) (index-method +sql-btree-access-method-oid+))
  (vector oid name namespace (char-code kind) columns (char-code identity) toast-oid partition-p
          0 (case kind
              ((#\r #\t) +sql-heap-access-method-oid+)
              ((#\i #\I) index-method)
              (otherwise 0))
          0 has-index (char-code #\p) check-count (char= kind #\v)
          has-triggers nil nil bound-sql reloptions reltuples all-frozen all-visible pages (ldb (byte 32 0) (or frozen-xid 0))
          +bootstrap-role-oid+ filenode row-type has-children))

(defun sql-dependency-rows ()
  "Expose normal and internal dependencies of visible catalog objects."
  (with-write-lock
    (let* ((rows nil)
           (database (current-database))
           (class-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_class")))
           (type-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_type")))
           (proc-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_proc")))
           (rewrite-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_rewrite")))
           (namespace-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_namespace")))
           (language-oid (sql-system-relation-descriptor-oid (sql-system-relation-definition "pg_language")))
           (public-oid (sql-namespace-oid "public"))
           (plpgsql-oid (sql-routine-language-oid :plpgsql)))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (let ((view (pg-class-view-definition table))
               (oid (pg-class-oid table)))
           (when view
             ;; SQL-REWRITE-ROWS uses the view OID for its implicit rule.
             (push (vector rewrite-oid oid 0 class-oid oid 0 (char-code #\i)) rows)
             (dolist (callee (pg-view-definition-routine-dependencies view))
               (push (vector rewrite-oid oid 0 proc-oid callee 0 (char-code #\n)) rows))
             (map-class-dependency-addresses
              (lambda (relation attnum)
                (unless (sql-system-relation-definition relation)
                  (push (vector rewrite-oid oid 0 class-oid relation attnum (char-code #\n)) rows)))
              (append (pg-view-definition-dependencies view)
                      (mapcar #'cdr (pg-view-definition-sequence-dependencies view)))
              (pg-view-definition-attribute-dependencies view))))
         (dolist (constraint (pg-class-foreign-keys table))
           (dolist (trigger (pg-foreign-key-trigger-oids constraint))
             (push (vector 2620 trigger 0 2606 (pg-foreign-key-oid constraint) 0 (char-code #\i)) rows)))
         (let ((toast (pg-class-toast table)))
           (when toast
             (push (vector class-oid (pg-toast-oid toast) 0
                           class-oid (pg-class-oid table) 0 (char-code #\i))
                   rows))))
       database :table)
      (catalog-map-visible-relations
       (lambda (name index)
         (declare (ignore name))
         ;; C records key expressions and the predicate separately.
         (dolist (part '(:keys :predicate))
           (let ((oids nil))
             (map-index-expression-routine-oids (lambda (oid) (pushnew oid oids :test #'eql)) index part)
             (dolist (oid oids)
               (push (vector class-oid (pg-index-oid index) 0 proc-oid oid 0 (char-code #\n))
                     rows)))))
       database :index)
      (catalog-map-visible-relations
       (lambda (signature routine)
         (declare (ignore signature))
         (let ((routine-oid (pg-routine-oid routine)))
           (flet ((record-dependency (refclass oid attnum)
                    (push (vector proc-oid routine-oid 0 refclass oid attnum (char-code #\n)) rows)))
             ;; ProcedureCreate records the namespace and language, but only
             ;; public and PL/pgSQL are unpinned among the admitted objects.
             (when (string= (pg-routine-schema routine) "public")
               (record-dependency namespace-oid public-oid 0))
             (when (eq (pg-routine-language routine) :plpgsql)
               (record-dependency language-oid plpgsql-oid 0))
             (when (pg-routine-result-row-type-oid routine)
               (record-dependency type-oid (pg-routine-result-row-type-oid routine) 0))
             ;; ProcedureCreate records body and parameter defaults together.
             (let ((oids nil))
               (map-routine-dependency-oids (lambda (oid) (pushnew oid oids :test #'eql)) routine)
               (dolist (oid oids) (record-dependency proc-oid oid 0)))
             (map-routine-class-dependencies
              (lambda (oid attnum)
                (unless (sql-system-relation-definition oid)
                  (record-dependency class-oid oid attnum)))
              routine database))))
       database :routine)
      (catalog-map-visible-relations
       (lambda (oid override)
         (let ((namespace (native-routine-override-namespace override)))
           (when (and (eql namespace public-oid) (not (sql-stored-routine-by-oid oid)))
             (push (vector proc-oid oid 0 namespace-oid namespace 0 (char-code #\n)) rows))))
       database :native-routine-namespace)
      rows)))

(defun sql-sequence-rows ()
  "Expose live sequence definitions. Supported sequences are bigint, uncached, and non-cycling."
  (with-write-lock
    (loop for sequence being the hash-values of (catalog-visible-sequences (current-database))
          collect (vector (pg-sequence-oid sequence) (type-oid :int8)
                          (pg-sequence-start-value sequence) (pg-sequence-increment sequence)
                          (pg-sequence-max-value sequence) (pg-sequence-min-value sequence)
                          1 nil))))

(defun sql-table-analyze-rows (include-toast-p)
  "Snapshot analysis counters for visible heaps in the current database."
  (with-catalog-read-lock
    (sb-thread:with-mutex (*maintenance-counters-lock*)
      (let ((rows nil))
        (flet ((emit (oid schema name node)
                 (let* ((entry (gethash node *maintenance-counters*))
                        (stats (if entry (maintenance-counters-analyze entry)
                                   (staged-analyze-counters node))))
                   (push (vector oid schema name
                                 (if stats (analyze-counters-changes stats) 0)
                                 (or (and stats (analyze-counters-last stats)) +null+)
                                 (or (and stats (analyze-counters-last-auto stats)) +null+)
                                 (if stats (analyze-counters-count stats) 0)
                                 (if stats (analyze-counters-auto-count stats) 0)
                                 (if stats (float (analyze-counters-total-ms stats) 1d0) 0d0)
                                 (if stats (float (analyze-counters-total-auto-ms stats) 1d0) 0d0))
                         rows))))
          (catalog-map-visible-relations
           (lambda (name table)
             (let ((node (pg-class-relfilenode table))
                   (toast (pg-class-toast table)))
               (when (or node (pg-class-partitioning table))
                 (emit (pg-class-oid table) "public" name
                       (table-admission-node table))
                 (when (and include-toast-p toast)
                   (emit (pg-toast-oid toast) "pg_toast"
                         (format nil "pg_toast_~d" (pg-class-oid table))
                         (pg-toast-relfilenode toast))))))
           (current-database) :table))
        rows))))

(defun sql-user-table-analyze-rows ()
  (sql-table-analyze-rows nil))

(defun sql-all-table-analyze-rows ()
  (sql-table-analyze-rows t))

(defun sql-inherits-rows ()
  "List the immediate table and index links in the caller's catalog view."
  (with-write-lock
    (let ((rows nil)
          (database (current-database)))
      (flet ((emit (name object)
               (declare (ignore name))
               (etypecase object
                 (pg-class
                  (let ((bound (pg-class-partition-bound object)))
                    (when bound
                      (push (vector (pg-class-oid object) (partition-bound-parent-oid bound) 1 nil) rows))))
                 (pg-index
                  (when (pg-index-parent-index-oid object)
                    (push (vector (pg-index-oid object) (pg-index-parent-index-oid object) 1 nil) rows))))))
        (catalog-map-visible-relations #'emit database :table)
        (catalog-map-visible-relations #'emit database :index))
      rows)))

(defun sql-partitioned-table-rows ()
  "Expose each visible RANGE parent using PostgreSQL's partition-key catalog shape."
  (with-catalog-read-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (let ((descriptor (pg-class-partitioning table)))
           (when descriptor
             (push (vector (pg-class-oid table) (char-code #\r) 1 0
                           (vector (partition-descriptor-attnum descriptor))
                           (sql-index-operator-class-vector
                            (list (partition-descriptor-type descriptor)))
                           (make-sql-oidvector #(0)) +null+)
                   rows))))
       (current-database) :table)
      rows)))

(defun sql-class-rows ()
  "Snapshot implemented catalog relations and persisted user objects."
  (with-write-lock
    (let ((database (current-database))
          (trigger-tables (make-hash-table :test #'eql))
          (partitioned-tables (make-hash-table :test #'eql))
          (rows (loop for entry in +sql-system-relations+
                      collect (sql-class-row (sql-system-relation-descriptor-oid entry)
                                             (sql-system-relation-descriptor-name entry)
                                             (sql-system-relation-descriptor-kind entry)
                                             (sql-system-relation-descriptor-attribute-count entry)
                                             :namespace 11))))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (when (and (pg-class-partitioning table)
                    (pg-class-partition-has-children-hint table))
           (setf (gethash (pg-class-oid table) partitioned-tables) t))
         (dolist (constraint (pg-class-foreign-keys table))
           (when (pg-foreign-key-trigger-oids constraint)
             (setf (gethash (pg-class-oid table) trigger-tables) t
                   (gethash (pg-foreign-key-referenced-table-oid constraint) trigger-tables) t))))
       database :table)
      (catalog-map-visible-relations
       (lambda (name table)
         (let* ((toast (pg-class-toast table))
                (parent-oid (pg-class-oid table))
                (view-p (pg-class-view-definition table))
                (reltuples (pg-class-reltuples table))
                (vacuum-estimate (current-vacuum-page-estimate table)))
           (push (sql-class-row parent-oid name (table-relation-kind table)
                                (length (pg-class-columns table))
                                :partition-p (not (null (pg-class-partition-bound table)))
                                :bound-sql (or (sql-partition-bound-encode
                                                (sql-partition-bound-value table)) +null+)
                                :has-children (gethash parent-oid partitioned-tables)
                                :row-type (or (pg-class-row-type-oid table) 0)
                                :toast-oid (if toast (pg-toast-oid toast) 0)
                                :filenode (or (pg-class-relfilenode table) 0)
                                :identity (if view-p #\n #\d)
                                :frozen-xid (if view-p 0 (pg-class-relfrozenxid table))
                                :has-index (not (null (table-indexes table)))
                                :has-triggers (gethash parent-oid trigger-tables)
                                :check-count (length (pg-class-checks table))
                                :reltuples (float (or reltuples -1) 1.0f0)
                                :pages (if (and (pg-class-partitioning table)
                                                (pg-class-statistics table))
                                           -1 (or (fifth vacuum-estimate) 0))
                                :all-frozen (or (third vacuum-estimate) 0)
                                :all-visible (or (fourth vacuum-estimate) (third vacuum-estimate) 0)
                                :reloptions (sql-class-autovacuum-reloptions table))
                 rows)
           (when toast
             (let ((toast-name (format nil "pg_toast_~d" parent-oid))
                   (estimate (current-vacuum-page-estimate toast)))
               (push (sql-class-row (pg-toast-oid toast) toast-name #\t 3
                                    :namespace 99 :has-index t :filenode (pg-toast-relfilenode toast)
                                    :frozen-xid (pg-toast-relfrozenxid toast)
                                    :pages (or (fifth estimate) 0)
                                    :reltuples (if (sixth estimate) (float (sixth estimate) 1.0f0) -1.0f0)
                                    :all-visible (or (fourth estimate) 0)
                                    :all-frozen (or (third estimate) 0)
                                    :reloptions (sql-class-autovacuum-reloptions table t))
                     rows)
               (push (sql-class-row (pg-toast-index-oid toast)
                                    (concatenate 'string toast-name "_index") #\i 2 :namespace 99
                                    :filenode (pg-toast-index-relfilenode toast))
                     rows)))))
       database :table)
      (catalog-map-visible-relations
       (lambda (name index)
         (push (sql-class-row (pg-index-oid index) name (if (pg-index-partitioned-p index) #\I #\i)
                              (length (index-attribute-specifications index))
                              :index-method (index-am-oid (index-access-method (pg-index-method index)))
                              :reloptions (sql-class-index-reloptions index)
                              :partition-p (not (null (pg-index-parent-index-oid index)))
                              :has-children (pg-index-partition-has-children-hint index)
                              :filenode (or (pg-index-relfilenode index) 0))
               rows))
       database :index)
      (maphash (lambda (name sequence)
                 (push (sql-class-row (pg-sequence-oid sequence) name #\S 3) rows))
               (catalog-visible-sequences database))
      (sort rows #'< :key (lambda (row) (aref row 0))))))

(defconstant +sql-default-collation-oid+ 100)
(defconstant +sql-c-collation-oid+ 950)

(defconstant +sql-posix-collation-oid+ 951)

(defparameter +sql-supported-collations+
  (list (list +sql-default-collation-oid+ "default" #\d +null+ -1 "database's default collation")
        (list +sql-c-collation-oid+ "C" #\c "C" -1 "standard C collation")
        (list +sql-posix-collation-oid+ "POSIX" #\c "POSIX" -1 "standard POSIX collation")
        (list 962 "ucs_basic" #\b "C" 6 "sorts by Unicode code point, C character semantics")))

(defparameter +sql-scalar-cast-functions+
  '((10000 :int8 :int2 714 "int82" nil #\a)
    (10001 :int8 :int4 480 "int84" nil #\a)
    (10002 :int8 :float4 652 "i8tof" t #\i)
    (10003 :int8 :float8 482 "i8tod" t #\i)
    (10004 :int8 :numeric 1781 "int8_numeric" t #\i)
    (10005 :int2 :int8 754 "int28" t #\i)
    (10006 :int2 :int4 313 "i2toi4" t #\i)
    (10037 :int8 :oid 1287 "i8tooid" nil #\i :immutable "convert int8 to oid")
    (10040 :oid :int8 1288 "oidtoi8" t #\a :immutable "convert oid to int8")
    (10136 :oid :oid8 6436 "oidtooid8" nil #\a :immutable "convert oid to oid8")
    (10146 :name :text 406 "name_text" t #\i :immutable "convert name to text")
    (10148 :name :varchar 1401 "name_text" t #\a :immutable "convert name to varchar")
    (10152 :text :name 407 "text_name" t #\i :immutable "convert text to name")
    (10154 :varchar :name 1400 "text_name" t #\i :immutable "convert varchar to name")
    (10155 :int2 :bytea 6367 "int2_bytea" t #\e :immutable "convert int2 to bytea")
    (10156 :int4 :bytea 6368 "int4_bytea" t #\e :immutable "convert int4 to bytea")
    (10157 :int8 :bytea 6369 "int8_bytea" t #\e :immutable "convert int8 to bytea")
    (10158 :bytea :int2 6370 "bytea_int2" nil #\e :immutable "convert bytea to int2")
    (10159 :bytea :int4 6371 "bytea_int4" nil #\e :immutable "convert bytea to int4")
    (10160 :bytea :int8 6372 "bytea_int8" nil #\e :immutable "convert bytea to int8")
    (10161 :bytea :uuid 6511 "bytea_uuid" nil #\e :immutable "convert bytea to uuid")
    (10162 :uuid :bytea 6510 "uuid_bytea" t #\e :immutable "convert uuid to bytea")
    (10007 :int2 :float4 236 "i2tof" t #\i)
    (10008 :int2 :float8 235 "i2tod" t #\i)
    (10009 :int2 :numeric 1782 "int2_numeric" t #\i)
    (10010 :int4 :int8 481 "int48" t #\i)
    (10011 :int4 :int2 314 "i4toi2" nil #\a)
    (10012 :int4 :float4 318 "i4tof" t #\i)
    (10013 :int4 :float8 316 "i4tod" t #\i)
    (10014 :int4 :numeric 1740 "int4_numeric" t #\i)
    (10015 :float4 :int8 653 "ftoi8" nil #\a)
    (10016 :float4 :int2 238 "ftoi2" nil #\a)
    (10017 :float4 :int4 319 "ftoi4" nil #\a)
    (10018 :float4 :float8 311 "ftod" t #\i)
    (10019 :float4 :numeric 1742 "float4_numeric" t #\a)
    (10020 :float8 :int8 483 "dtoi8" nil #\a)
    (10021 :float8 :int2 237 "dtoi2" nil #\a)
    (10022 :float8 :int4 317 "dtoi4" nil #\a)
    (10023 :float8 :float4 312 "dtof" nil #\a)
    (10024 :float8 :numeric 1743 "float8_numeric" t #\a)
    (10025 :numeric :int8 1779 "numeric_int8" nil #\a)
    (10026 :numeric :int2 1783 "numeric_int2" nil #\a)
    (10027 :numeric :int4 1744 "numeric_int4" nil #\a)
    (10028 :numeric :float4 1745 "numeric_float4" nil #\i)
    (10029 :numeric :float8 1746 "numeric_float8" nil #\i)
    (10172 :date :timestamp 2024 "date_timestamp" nil #\i :immutable "convert date to timestamp")
    (10173 :date :timestamptz 1174 "date_timestamptz" nil #\i :stable "convert date to timestamp with time zone")
    (10174 :time :interval 1370 "time_interval" t #\i :immutable "convert time to interval")
    (10175 :time :timetz 2047 "time_timetz" nil #\i :stable "convert time to time with time zone")
    (10176 :timestamp :date 2029 "timestamp_date" nil #\a :immutable "convert timestamp to date")
    (10177 :timestamp :time 1316 "timestamp_time" nil #\a :immutable "convert timestamp to time")
    (10178 :timestamp :timestamptz 2028 "timestamp_timestamptz" nil #\i :stable "convert timestamp to timestamp with time zone")
    (10179 :timestamptz :date 1178 "timestamptz_date" nil #\a :stable "convert timestamp with time zone to date")
    (10180 :timestamptz :time 2019 "timestamptz_time" nil #\a :stable "convert timestamp with time zone to time")
    (10181 :timestamptz :timestamp 2027 "timestamptz_timestamp" nil #\a :stable "convert timestamp with time zone to timestamp")
    (10182 :timestamptz :timetz 1388 "timestamptz_timetz" nil #\a :stable "convert timestamp with time zone to time with time zone")
    (10183 :interval :time 1419 "interval_time" nil #\a :immutable "convert interval to time")
    (10184 :timetz :time 2046 "timetz_time" nil #\a :immutable "convert time with time zone to time"))
  "Bootstrap cast OID, input and result types, procedure OID, C name,
leakproof flag, coercion context and optional volatility and description.")

(defun sql-scalar-cast-function (source target)
  "Find the canonical function behind an admitted scalar cast."
  (find-if (lambda (entry) (and (eq (second entry) source) (eq (third entry) target)))
           +sql-scalar-cast-functions+))

(defparameter +sql-builtin-casts+
  '((10034 :int4 :bool 2557 #\e #\f)
    (10035 :bool :int4 2558 #\e #\f)
    (10038 :int2 :oid 313 #\i #\f)
    (10039 :int4 :oid 0 #\i #\b)
    (10041 :oid :int4 0 #\a #\b)
    (10042 :oid :regproc 0 #\i #\b)
    (10043 :regproc :oid 0 #\i #\b)
    (10044 :int8 :regproc 1287 #\i #\f)
    (10045 :int2 :regproc 313 #\i #\f)
    (10047 :regproc :int8 1288 #\a #\f)
    (10046 :int4 :regproc 0 #\i #\b)
    (10048 :regproc :int4 0 #\a #\b)
    (10049 :regproc :regprocedure 0 #\i #\b)
    (10050 :regprocedure :regproc 0 #\i #\b)
    (10051 :oid :regprocedure 0 #\i #\b)
    (10052 :regprocedure :oid 0 #\i #\b)
    (10053 :int8 :regprocedure 1287 #\i #\f)
    (10054 :int2 :regprocedure 313 #\i #\f)
    (10056 :regprocedure :int8 1288 #\a #\f)
    (10055 :int4 :regprocedure 0 #\i #\b)
    (10057 :regprocedure :int4 0 #\a #\b)
    (10067 :oid :regoperator 0 #\i #\b)
    (10068 :regoperator :oid 0 #\i #\b)
    (10069 :int8 :regoperator 1287 #\i #\f)
    (10070 :int2 :regoperator 313 #\i #\f)
    (10072 :regoperator :int8 1288 #\a #\f)
    (10071 :int4 :regoperator 0 #\i #\b)
    (10073 :regoperator :int4 0 #\a #\b)
    (10074 :oid :regclass 0 #\i #\b)
    (10075 :regclass :oid 0 #\i #\b)
    (10076 :int8 :regclass 1287 #\i #\f)
    (10077 :int2 :regclass 313 #\i #\f)
    (10079 :regclass :int8 1288 #\a #\f)
    (10078 :int4 :regclass 0 #\i #\b)
    (10080 :regclass :int4 0 #\a #\b)
    (10081 :oid :regcollation 0 #\i #\b)
    (10082 :regcollation :oid 0 #\i #\b)
    (10083 :int8 :regcollation 1287 #\i #\f)
    (10084 :int2 :regcollation 313 #\i #\f)
    (10086 :regcollation :int8 1288 #\a #\f)
    (10085 :int4 :regcollation 0 #\i #\b)
    (10087 :regcollation :int4 0 #\a #\b)
    (10088 :oid :regtype 0 #\i #\b)
    (10089 :regtype :oid 0 #\i #\b)
    (10090 :int8 :regtype 1287 #\i #\f)
    (10091 :int2 :regtype 313 #\i #\f)
    (10093 :regtype :int8 1288 #\a #\f)
    (10092 :int4 :regtype 0 #\i #\b)
    (10094 :regtype :int4 0 #\a #\b)
    (10118 :oid :regnamespace 0 #\i #\b)
    (10119 :regnamespace :oid 0 #\i #\b)
    (10120 :int8 :regnamespace 1287 #\i #\f)
    (10121 :int2 :regnamespace 313 #\i #\f)
    (10123 :regnamespace :int8 1288 #\a #\f)
    (10122 :int4 :regnamespace 0 #\i #\b)
    (10124 :regnamespace :int4 0 #\a #\b)
    (10132 :int8 :oid8 0 #\i #\b)
    (10133 :int2 :oid8 754 #\i #\f)
    (10134 :int4 :oid8 481 #\i #\f)
    (10135 :oid8 :int8 0 #\a #\b)
    (10138 :text :varchar 0 #\i #\b)
    (10141 :varchar :text 0 #\i #\b)
    (10165 :pg-node-tree :text 0 #\i #\b)
    (10203 :bit :varbit 0 #\i #\b)
    (10204 :varbit :bit 0 #\i #\b)
    (10210 :inet :text 730 #\a #\f)
    (10211 :bool :text 2971 #\a #\f)
    (10215 :inet :varchar 730 #\a #\f)
    (10216 :bool :varchar 2971 #\a #\f)
    (10234 :json :jsonb 0 #\a #\i)
    (10235 :jsonb :json 0 #\a #\i)
    (10236 :jsonb :bool 3556 #\e #\f)
    (10237 :jsonb :numeric 3449 #\e #\f)
    (10238 :jsonb :int2 3450 #\e #\f)
    (10239 :jsonb :int4 3451 #\e #\f)
    (10240 :jsonb :int8 3452 #\e #\f)
    (10241 :jsonb :float4 3453 #\e #\f)
    (10242 :jsonb :float8 2580 #\e #\f))
  "Bootstrap pg_cast rows whose source, target and cast function are available.
The row OIDs follow the PostgreSQL 20 bootstrap catalog. Coercion via I/O
and synthesized array coercions without a pg_cast row are omitted.")

(defun sql-cast-rows ()
  (nconc
   (loop for (oid source target function nil nil context) in +sql-scalar-cast-functions+
         collect (vector oid (type-oid source) (type-oid target) function
                         (char-code context) (char-code #\f)))
   (loop for (oid source target function context method) in +sql-builtin-casts+
         collect (vector oid (type-oid source) (type-oid target) function
                         (char-code context) (char-code method)))))

(defun sql-collation-rows ()
  "Project fixed C-semantics collations for the UTF-8 server."
  (loop for (oid name provider locale encoding) in +sql-supported-collations+
        for builtin-p = (char= provider #\b)
        for libc-locale = (if builtin-p +null+ locale)
        collect (vector oid name 11 (char-code provider) t encoding +bootstrap-role-oid+
                        libc-locale libc-locale (if builtin-p locale +null+)
                        +null+ (if builtin-p "1" +null+))))

(defun resolve-sql-collation (name schema &optional missing-ok)
  "Resolve a collation from the projected pg_catalog namespace."
  (or (when (or (null schema) (string= schema "pg_catalog"))
        (first (find name +sql-supported-collations+ :key #'second :test #'string=)))
      (unless missing-ok
        (ereport "42704" "collation ~a does not exist" name))))

(defun sql-regcollation-input (text)
  "Read a registered collation name or numeric OID."
  (cond ((string= text "-") 0)
        ((and (plusp (length text)) (every (lambda (c) (find c "0123456789")) text))
         (sql-oid-input text))
        (t
         (flet ((invalid () (ereport "42602" "invalid name syntax")))
           (let ((parts (mapcar #'sql-name-input
                                (or (split-sql-identifier-list text #\. #'invalid) (invalid)))))
             (multiple-value-bind (name schemas) (sql-reg-routine-name parts)
               (or (some (lambda (schema) (resolve-sql-collation name schema t)) schemas)
                   (ereport "42704" "collation \"~{~a~^.~}\" for encoding \"UTF8\" does not exist"
                            parts))))))))

(defun sql-collation-display-name (oid)
  "Return the SQL identifier for a supported input collation."
  (let ((entry (find oid +sql-supported-collations+ :key #'first :test #'=)))
    (if entry (catalog-display-identifier (second entry)) +null+)))

(defun sql-regcollation-output (oid)
  (if (zerop oid)
      "-"
      (let ((name (sql-collation-display-name oid)))
        (if (eq name +null+) (format nil "~d" oid) name))))

(defun sql-collation-is-visible (oid)
  "Report whether a projected collation can resolve unqualified in the UTF-8 database."
  (if (find oid +sql-supported-collations+ :key #'first :test #'=) t +null+))

(defun sql-type-collation-oid (type)
  (case (or (sql-array-element-type type) type)
    (:name +sql-c-collation-oid+)
    ((:text :varchar :pg-node-tree) +sql-default-collation-oid+)
    (otherwise 0)))

(defun sql-column-collation-oid (column)
  "Return the explicit collation or the column type default."
  (or (pg-column-collation-oid column)
      (sql-type-collation-oid (pg-column-type column))))

(defun trigram-column-collation-p (column)
  (member (sql-column-collation-oid column)
          (list +sql-default-collation-oid+ +sql-c-collation-oid+ +sql-posix-collation-oid+)))

(defun sql-type-is-visible (oid)
  "Report whether the effective path resolves the type's catalog name to OID."
  (let* ((type (sql-type-from-oid oid))
         (name (or (when type (sql-type-catalog-name type))
                   (third (find oid +sql-catalog-pseudotypes+ :key #'second :test #'=)))))
    (unless name
      (multiple-value-bind (relation array-p)
          (when *backend* (sql-composite-row-type-by-oid oid t))
        (when relation
          (setf name (if array-p (pg-class-row-array-name relation) (pg-class-name relation))))))
    (if name (eql oid (sql-visible-type-name-oid name nil))
        +null+)))

(defun call-with-type-catalog-read-lock (function)
  "Read type metadata both during locked analysis and during execution."
  (declare (dynamic-extent function))
  (with-write-lock-if-needed
    (funcall function)))

(defun sql-composite-row-type-by-oid (oid &optional include-arrays-p)
  "Find the visible relation for OID and return a second value for array types."
  (call-with-type-catalog-read-lock
   (lambda ()
     (catalog-map-visible-relations
      (lambda (name table)
        (declare (ignore name))
        (cond ((eql oid (pg-class-row-type-oid table))
               (return-from sql-composite-row-type-by-oid table))
              ((and include-arrays-p (eql oid (pg-class-row-array-type-oid table)))
               (return-from sql-composite-row-type-by-oid (values table t)))))
      (current-database) :table)))
  nil)

(defun sql-catalog-type-name-oid (name)
  (second (or (find name +sql-catalog-pseudotypes+ :test #'equal :key #'third)
              (find name +sql-expression-types+ :test #'equal
                                                :key (lambda (entry) (sql-type-catalog-name (first entry)))))))

(defun sql-visible-type-name-oid (name schema &optional array-syntax-p)
  "Resolve the first matching catalog type and then apply any array suffix."
  (dolist (namespace (if schema (list schema) (effective-sql-search-path)))
    (cond
      ((equal namespace "pg_catalog")
       (let ((oid (sql-catalog-type-name-oid name)))
         (when oid
           (return (if array-syntax-p
                       (let* ((type (sql-type-from-oid oid))
                              (array (and type (sql-array-type type))))
                         (when array (type-oid array)))
                       oid)))))
      ((and *backend* (equal namespace "public"))
       (multiple-value-bind (oid found-p)
           (call-with-type-catalog-read-lock
            (lambda ()
              (let ((relation (lookup-table-by-name name)))
                (cond ((and relation (pg-class-row-type-oid relation))
                       (values (if array-syntax-p (pg-class-row-array-type-oid relation)
                                   (pg-class-row-type-oid relation)) t))
                      ((not array-syntax-p)
                       (let ((owner (catalog-row-array-relation (current-database) name)))
                         (when owner (values (pg-class-row-array-type-oid owner) t))))))))
         (when found-p (return oid)))))))

(defun resolve-named-row-type (type)
  "Resolve raw type syntax at analysis time, after earlier statements have run."
  (destructuring-bind (tag name schema &optional bound-oid) type
    (declare (ignore tag))
    (let ((oid (or bound-oid (sql-visible-type-name-oid name schema))))
      (unless (and oid (sql-composite-row-type-by-oid oid))
        (when (and schema (not (find schema (sql-namespace-rows)
                                     :key (lambda (row) (aref row 1)) :test #'string=)))
          (ereport "3F000" "schema ~s does not exist" schema))
        (ereport "42704" "type \"~@[~a.~]~a\" does not exist" schema name))
      oid)))

(defun named-row-fields (oid)
  "Build compact SQL record fields from the current descriptor, skipping physical holes."
  (let ((table (or (sql-composite-row-type-by-oid oid)
                   (ereport "42704" "type with OID ~d does not exist" oid))))
    (loop for column across (pg-class-columns table)
          unless (pg-column-dropped-p column)
            collect (list (pg-column-name column) (pg-column-type column) (pg-column-typmod column)))))

(defun routine-result-fields (routine)
  "Only OUT and TABLE fields belong to the signature. Named row layouts can change."
  (let ((oid (pg-routine-result-row-type-oid routine)))
    (if oid (named-row-fields oid) (pg-routine-result-fields routine))))

(defun sql-named-row-type-output (oid)
  (multiple-value-bind (relation array-p)
      (when (and *backend* (not (sql-type-from-oid oid)))
        (sql-composite-row-type-by-oid oid t))
    (when relation
      (let* ((name (pg-class-name relation))
             (qualified (catalog-display-identifier name))
             (visible-p (eql (pg-class-row-type-oid relation) (sql-visible-type-name-oid name nil))))
        (concatenate 'string (if visible-p "" "public.") qualified (if array-p "[]" ""))))))

(defun sql-composite-type-rows ()
  "Snapshot the table and view row types visible to the current transaction."
  (with-write-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (let ((oid (pg-class-row-type-oid table))
               (array-oid (pg-class-row-array-type-oid table))
               (array-name (pg-class-row-array-name table)))
           (when oid
             (push (vector oid name 2200 -1 (char-code #\d) (char-code #\x) 0 (pg-class-oid table)
                           0 (or (pg-class-row-array-type-oid table) 0) +bootstrap-role-oid+ +null+
                           (char-code #\C) nil (char-code #\c))
                   rows))
           (when (and oid array-oid array-name)
             (push (vector array-oid array-name 2200 -1 (char-code #\d) (char-code #\x) 0 0
                           oid 0 +bootstrap-role-oid+ +null+ (char-code #\A) nil (char-code #\b))
                   rows))))
       (current-database) :table)
      (sort rows #'< :key (lambda (row) (aref row 0))))))

(defun sql-type-rows ()
  "Expose expression types and the pseudotypes used in native signatures."
  (nconc
   (loop for (type oid length array-element) in +sql-expression-types+
         for element = (or array-element (case type (:int2vector :int2) (:oidvector :oid)
                                               (:name :char)))
         for array = (sql-array-type type)
         collect (vector oid (sql-type-catalog-name type) 11 length
                         (char-code (sql-type-alignment-code type))
                         (char-code (sql-type-storage-code type))
                         (sql-type-collation-oid type) 0
                         (if element (type-oid element) 0) (if array (type-oid array) 0)
                         +bootstrap-role-oid+ +null+
                         (char-code (sql-type-catalog-category type))
                         (sql-type-catalog-preferred-p type)
                         (char-code (if (member type '(:record :record-array :cstring :void)) #\p #\b))))
   (loop for (type oid name length alignment storage) in +sql-catalog-pseudotypes+
         collect (vector oid name 11 length (char-code alignment) (char-code storage)
                         0 0 0 0 +bootstrap-role-oid+ +null+
                         (char-code (sql-type-catalog-category type))
                         (sql-type-catalog-preferred-p type) (char-code #\p)))
   (when *backend* (sql-composite-type-rows))))

(defun sql-routine-metadata-array (element-type elements)
  (make-sql-array :element-type-id element-type :elements (coerce elements 'vector)
                  :dimensions (list (length elements)) :lower-bounds '(1)))

(defun sql-stored-procedure-row (routine owner-oid)
  "Project persistent routine metadata using the original pg_proc attribute numbers."
  (let* ((inputs (pg-routine-argument-types routine))
         (fields (pg-routine-result-fields routine))
         (declarations (when (pg-routine-parameter-modes routine)
                         (append (procedure-parameter-declarations routine)
                                 (unless (pg-routine-declared-outputs-p routine)
                                   (loop for (name type) in fields
                                         collect (list name type :table nil))))))
         (names (if declarations
                    (mapcar #'first declarations)
                    (append (pg-routine-argument-names routine) (mapcar #'first fields)))))
    (vector (pg-routine-oid routine) (pg-routine-name routine)
            (sql-namespace-oid (pg-routine-schema routine)) owner-oid
            (sql-routine-language-oid (pg-routine-language routine))
            (pg-routine-effective-cost routine) (pg-routine-effective-rows routine)
            (let ((element (pg-routine-variadic-element-type routine)))
              (if element (type-oid element) 0))
            0 (char-code (if (pg-routine-procedure-p routine) #\p #\f)) nil (pg-routine-leakproof-p routine) (pg-routine-strict-p routine)
            (pg-routine-returns-set-p routine)
            (char-code (ecase (pg-routine-volatility routine)
                         (:immutable #\i) (:stable #\s) (:volatile #\v)))
            (char-code (ecase (pg-routine-parallel routine)
                         (:safe #\s) (:restricted #\r) (:unsafe #\u)))
            (length inputs) (count-if #'identity (pg-routine-argument-defaults routine))
            (or (pg-routine-result-row-type-oid routine) (type-oid (pg-routine-result-type routine)))
            (make-sql-oidvector (map 'vector #'type-oid inputs))
            (cond (declarations
                   (sql-routine-metadata-array :oid (mapcar (lambda (entry) (type-oid (second entry))) declarations)))
                  (fields
                   (sql-routine-metadata-array :oid (mapcar #'type-oid (append inputs (mapcar #'second fields)))))
                  (t +null+))
            (cond (declarations
                   (sql-routine-metadata-array
                    :char (loop for (nil nil mode) in declarations
                                collect (char-code (ecase mode (:in #\i) (:out #\o) (:inout #\b)
                                                          (:variadic #\v) (:table #\t))))))
                  (fields
                   (sql-routine-metadata-array
                    :char (append (make-list (length inputs) :initial-element (char-code #\i))
                                  (make-list (length fields) :initial-element (char-code #\t)))))
                  (t +null+))
            (if (some #'identity names)
                (sql-routine-metadata-array :text (mapcar (lambda (name) (or name "")) names))
                +null+)
            (sql-routine-default-list-sql inputs (pg-routine-argument-defaults routine))
            +null+                     ; no transforms
            (pg-routine-source routine)
            +null+                     ; no secondary source
            (if (pg-routine-sql-body routine)
                (with-standard-io-syntax
                  (prin1-to-string (list :pg-lisp-sql-body
                                         (sql-routine-body-to-sexp (pg-routine-sql-body routine)))))
                +null+)
            +null+                     ; no routine-local settings
            ;; A NULL ACL denotes the implicit defaults.
            +null+)))

(defun sql-procedure-rows ()
  "Expose native routines and the session's transaction-visible stored routines."
  (with-write-lock
    (let* ((roles (sort (sql-visible-roles) #'< :key #'pg-role-oid))
           (rows nil)
           (replaced-oids (make-hash-table))
           (owner-oids (make-hash-table :test #'equal)))
      (dolist (role roles)
        (setf (gethash (pg-role-name role) owner-oids) (pg-role-oid role)))
      (catalog-map-visible-relations
       (lambda (signature routine)
         (declare (ignore signature))
         (let ((owner-oid (gethash (pg-routine-owner routine) owner-oids)))
           (unless owner-oid
             (ereport "XX000" "routine owner ~s is missing from the catalog" (pg-routine-owner routine)))
           (setf (gethash (pg-routine-oid routine) replaced-oids) t)
           (push (sql-stored-procedure-row routine owner-oid) rows)))
       (current-database) :routine)
      (nconc rows (sql-native-procedure-rows roles replaced-oids)))))

(defun sql-attribute-default-rows ()
  "Snapshot defaults from the relation definitions visible to this transaction."
  (with-write-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (loop for column across (pg-class-columns table)
               unless (pg-column-dropped-p column)
                 do (let ((default (catalog-column-default-display-sql column)))
                      (when default
                        (push (vector (pg-class-oid table) (pg-column-attnum column) default) rows)))))
       (current-database) :table)
      rows)))

(defun sql-publication-filter-display (entry table)
  (let ((filter (getf entry :filter)))
    (if filter
        (catalog-canonical-expression-sql (analyze-expr filter table) table)
        +null+)))

(defun sql-index-predicate-display (index &optional table)
  "Render the stored predicate against the transaction-visible table columns.
Ordinary indexes have no predicate and need no table lookup."
  (let* ((predicate (pg-index-predicate index))
         (owner (and predicate (or table (find-table-by-oid (pg-index-table-oid index))))))
    (if owner
        (catalog-canonical-expression-sql predicate owner)
        +null+)))

(defun sql-get-catalog-expression (expression relation-oid &optional pretty)
  "Deparse captured RANGE bounds and supported stored catalog expressions."
  (with-write-lock
    (let ((bound (sql-partition-bound-decode expression)))
      (when bound
        (return-from sql-get-catalog-expression
          (if (or (zerop relation-oid)
                  (nth-value 2 (sql-relation-size-nodes relation-oid nil)))
              (sql-partition-bound-output bound)
              +null+))))
    (let ((table (find-table-by-oid relation-oid)))
      (cond
        ((or (sql-native-routine-catalog-body-p expression)
             (and (stringp expression) (eql (search "(:PG-LISP-SQL-BODY " expression) 0)))
         (ereport "22023" "input is a query, not an expression"))
        ((zerop relation-oid) (sql-routine-default-catalog-expression expression))
        ((null table) +null+)
        ((loop for column across (pg-class-columns table)
                 thereis (and (not (pg-column-dropped-p column))
                              (equal expression (catalog-column-default-display-sql column))))
         expression)
        ((let ((index (find expression (table-indexes table) :test #'equal
                                                             :key (lambda (index) (sql-index-predicate-display index table)))))
           (when (and index (pg-index-predicate index))
             (catalog-display-expression-sql (pg-index-predicate index) table pretty))))
        ((let* ((database (current-database))
                (publications (catalog-transaction-publications
                               (and *backend* (backend-catalog-transaction *backend*)) database)))
           (loop for publication being the hash-values of publications
                 for entry = (publication-table-entry publication (pg-class-name table))
                   thereis (and (getf entry :filter)
                                (equal expression (sql-publication-filter-display entry table)))))
         expression)
        (t (ereport "0A000" "pg_get_expr only supports stored defaults, index predicates, publication filters and partition bounds"))))))

(defun sql-attribute-row (oid name type number typmod notnull &optional storage dropped-p missing-p has-default-p
                                                                (collation (sql-type-collation-oid type)) index-key-p)
  (let ((type-oid (type-oid type)))
    (multiple-value-bind (key-oid key-length)
        (when index-key-p (sql-btree-key-storage-description type-oid))
      (vector oid name (if dropped-p 0 (or key-oid type-oid)) number (or typmod -1) notnull 0 dropped-p
              (char-code (or storage (sql-type-storage-code type))) missing-p has-default-p 0
              (if dropped-p 0 collation) 0 +null+
              (or key-length (sql-expression-type-length type))))))

(defun sql-system-field-collation-oid (type)
  "Bootstrap catalog fields use C for every collatable type."
  (if (zerop (sql-type-collation-oid type)) 0 +sql-c-collation-oid+))

(defun sql-attribute-rows ()
  "Expose original attribute numbers; virtual executor slots remain dense internally."
  (with-write-lock
    (let ((database (current-database)) (rows nil))
      (dolist (entry +sql-system-relations+)
        (loop for (name type notnull number) in (sql-system-relation-descriptor-fields entry)
              for collation = (if (char= (sql-system-relation-descriptor-kind entry) #\r)
                                  (sql-system-field-collation-oid type)
                                  (sql-type-collation-oid type))
              do (push (sql-attribute-row
                        (sql-system-relation-descriptor-oid entry) name type number -1 notnull
                        nil nil nil nil collation)
                       rows)))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (loop for column across (pg-class-columns table)
               do (push (sql-attribute-row
                         (pg-class-oid table) (pg-column-name column) (pg-column-type column)
                         (pg-column-attnum column) (pg-column-typmod column)
                         (pg-column-notnull column) (pg-column-effective-storage column)
                         (pg-column-dropped-p column)
                         (not (eq (pg-column-missing-value column) +null+))
                         (and (not (pg-column-dropped-p column))
                              (not (null (or (pg-column-default-sql column)
                                             (pg-column-default-sequence-name column)))))
                         (sql-column-collation-oid column)) rows))
         (let ((toast (pg-class-toast table)))
           (when toast
             (dolist (relation (list (cons (pg-toast-oid toast) t)
                                     (cons (pg-toast-index-oid toast) nil)))
               (loop for (column type) in '(("chunk_id" :oid) ("chunk_seq" :int4) ("chunk_data" :bytea))
                     for number from 1
                     when (or (cdr relation) (< number 3))
                       do (push (sql-attribute-row (car relation) column type number -1 nil #\p) rows))))))
       database :table)
      (catalog-map-visible-relations
       (lambda (name index)
         (declare (ignore name))
         (let ((table (find-table-by-oid (pg-index-table-oid index)))
               (nkeys (length (index-key-specifications index))))
           (loop for key in (index-attribute-specifications index) for number from 1
                 for names = (pg-index-key-names index) then (cdr names)
                 for column = (when (integerp key) (aref (pg-class-columns table) (1- key)))
                 for storage = (and (eq :gin (pg-index-method index))
                                    (seventh (assoc (pg-index-opclass index) +lossy-index-classes+)))
                 do (push (if column
                              (sql-attribute-row (pg-index-oid index) (or (car names) (pg-column-name column))
                                                 (or storage (pg-column-type column))
                                                 number (if storage -1 (pg-column-typmod column))
                                                 nil (unless storage (pg-column-effective-storage column)) nil nil nil
                                                 (if (<= number nkeys) (sql-column-collation-oid column) 0)
                                                 (<= number nkeys))
                              (sql-attribute-row (pg-index-oid index) (or (car names) "expr") (expr-type key)
                                                 number (expr-typmod key) nil nil nil nil nil
                                                 (expr-collation key) t))
                          rows))))
       database :index)
      (maphash
       (lambda (name sequence)
         (declare (ignore name))
         (loop for (column type) in '(("last_value" :int8) ("log_cnt" :int8) ("is_called" :bool))
               for number from 1
               do (push (sql-attribute-row (pg-sequence-oid sequence) column type number -1 t)
                        rows)))
       (catalog-visible-sequences database))
      (sort rows (lambda (left right)
                   (or (< (aref left 0) (aref right 0))
                       (and (= (aref left 0) (aref right 0))
                            (< (aref left 3) (aref right 3)))))))))

(defun sql-table-constraint-rows ()
  "Snapshot the table constraints visible to this catalog transaction."
  (with-write-lock
    (let ((rows nil))
      (flet ((action-code (action)
               (char-code (ecase action (:no-action #\a) (:restrict #\r) (:cascade #\c)
                                 (:set-null #\n) (:set-default #\d))))
             (attnum-array (attnums)
               (make-sql-array :element-type-id :int2 :elements (coerce attnums 'simple-vector)
                               :dimensions (list (length attnums)) :lower-bounds '(1))))
        (catalog-map-visible-relations
         (lambda (name table)
           (declare (ignore name))
           (loop for column across (pg-class-columns table)
                 for identity = (pg-column-not-null-constraint column)
                 when (and identity (pg-column-notnull column) (not (pg-column-dropped-p column)))
                   do (let ((space (char-code #\Space)))
                        (push (vector (getf identity :oid) (getf identity :name) 2200 (char-code #\n)
                                      nil nil t t (pg-class-oid table) 0 0 space space space
                                      (attnum-array (list (pg-column-attnum column))) +null+ nil 0 t 0 nil)
                              rows)))
           (dolist (check (pg-class-checks table))
             (let ((oid (getf check :oid))
                   (columns (catalog-check-expression-attnums (getf check :expression)))
                   (space (char-code #\Space)))
               (when oid
                 (push (vector oid (getf check :name) 2200 (char-code #\c)
                               nil nil t (getf check :validated)
                               (pg-class-oid table) 0 0 space space space
                               (if columns (attnum-array columns) +null+) +null+ nil 0 t 0 nil)
                       rows))))
           (dolist (constraint (pg-class-foreign-keys table))
             (push (vector (pg-foreign-key-oid constraint) (pg-foreign-key-name constraint)
                           2200 (char-code #\f)
                           (pg-foreign-key-deferrable-p constraint)
                           (pg-foreign-key-initially-deferred-p constraint)
                           t (pg-foreign-key-validated-p constraint)
                           (pg-class-oid table) (pg-foreign-key-referenced-index-oid constraint)
                           (pg-foreign-key-referenced-table-oid constraint)
                           (action-code (pg-foreign-key-update-action constraint))
                           (action-code (pg-foreign-key-delete-action constraint))
                           (char-code (ecase (pg-foreign-key-match-type constraint)
                                        (:simple #\s) (:full #\f) (:partial #\p)))
                           (attnum-array (pg-foreign-key-columns constraint))
                           (attnum-array (pg-foreign-key-referenced-columns constraint))
                           nil 0 t 0 t)
                   rows)))
         (current-database) :table)
        (catalog-map-visible-relations
         (lambda (name index)
           (when (pg-index-constraint-p index)
             (let ((space (char-code #\Space)))
               (push (vector (pg-index-constraint-oid index) name 2200
                             (char-code (if (pg-index-primary-p index) #\p #\u))
                             nil nil t t (pg-index-table-oid index) (pg-index-oid index)
                             0 space space space (attnum-array (pg-index-columns index))
                             +null+ nil 0 t 0 t)
                     rows))))
         (current-database) :index))
      (sort rows #'< :key (lambda (row) (aref row 0))))))

(defun sql-foreign-key-definition (constraint table parent)
  (flet ((columns (table attnums)
           (mapcar (lambda (attnum) (catalog-index-key-sql attnum table t)) attnums))
         (action (action)
           (ecase action (:no-action nil) (:restrict "RESTRICT") (:cascade "CASCADE")
                  (:set-null "SET NULL") (:set-default "SET DEFAULT"))))
    (with-output-to-string (stream)
      (let ((parent-name (pg-class-name parent)))
        (format stream "FOREIGN KEY (~{~a~^, ~}) REFERENCES ~a~a(~{~a~^, ~})"
                (columns table (pg-foreign-key-columns constraint))
                (if (sql-public-relation-visible-p parent-name (effective-sql-search-path)) "" "public.")
                (catalog-display-identifier parent-name)
                (columns parent (pg-foreign-key-referenced-columns constraint))))
      (ecase (pg-foreign-key-match-type constraint)
        (:simple nil)
        (:full (write-string " MATCH FULL" stream))
        (:partial (write-string " MATCH PARTIAL" stream)))
      (format stream "~@[ ON UPDATE ~a~]~@[ ON DELETE ~a~]"
              (action (pg-foreign-key-update-action constraint))
              (action (pg-foreign-key-delete-action constraint)))
      (when (pg-foreign-key-deferrable-p constraint)
        (write-string " DEFERRABLE" stream))
      (when (pg-foreign-key-initially-deferred-p constraint)
        (write-string " INITIALLY DEFERRED" stream))
      (unless (pg-foreign-key-validated-p constraint)
        (write-string " NOT VALID" stream)))))

(defun sql-get-constraint-definition (oid &optional pretty)
  (with-write-lock
    (catalog-map-visible-relations
     (lambda (name table)
       (declare (ignore name))
       (let ((column (find oid (pg-class-columns table)
                           :key (lambda (column)
                                  (and (pg-column-notnull column) (not (pg-column-dropped-p column))
                                       (getf (pg-column-not-null-constraint column) :oid))))))
         (when column
           (return-from sql-get-constraint-definition
             (format nil "NOT NULL ~a" (catalog-display-identifier (pg-column-name column))))))
       (let ((check (find oid (pg-class-checks table) :key (lambda (candidate) (getf candidate :oid)))))
         (when check
           (return-from sql-get-constraint-definition
             (format nil "CHECK (~a)~:[ NOT VALID~;~]"
                     (catalog-check-expression-sql check table :display-p t :pretty pretty)
                     (getf check :validated)))))
       (let ((constraint (find oid (pg-class-foreign-keys table) :key #'pg-foreign-key-oid)))
         (when constraint
           (let ((parent (find-table-by-oid (pg-foreign-key-referenced-table-oid constraint))))
             (unless parent
               (ereport "XX000" "missing referenced relation for constraint ~a" oid))
             (return-from sql-get-constraint-definition
               (sql-foreign-key-definition constraint table parent))))))
     (current-database) :table)
    (catalog-map-visible-relations
     (lambda (name index)
       (declare (ignore name))
       (when (and (pg-index-constraint-p index) (= oid (pg-index-constraint-oid index)))
         (let ((table (find-table-by-oid (pg-index-table-oid index))))
           (unless table
             (ereport "XX000" "missing relation for constraint ~a" oid))
           (return-from sql-get-constraint-definition
             (catalog-table-constraint-sql index table :definition-only-p t)))))
     (current-database) :index)
    +null+))

(defun sql-index-rows ()
  (with-write-lock
    (let ((database (current-database))
          (tables (make-hash-table))
          (rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (setf (gethash (pg-class-oid table) tables) table)
         (let ((toast (pg-class-toast table)))
           (when toast
             (push (vector (pg-toast-index-oid toast) (pg-toast-oid toast)
                           t t t #(1 2) 2 t t nil nil t nil +null+ 2
                           (sql-index-operator-class-vector '(:oid :int4))
                           (make-sql-oidvector #(0 0)))
                   rows))))
       database :table)
      (catalog-map-visible-relations
       (lambda (name index)
         (declare (ignore name))
         (let* ((keys (index-key-specifications index))
                (attributes (index-attribute-specifications index))
                (table (gethash (pg-index-table-oid index) tables)))
           (push (vector (pg-index-oid index) (pg-index-table-oid index)
                         (pg-index-unique-p index) (pg-index-primary-p index)
                         (pg-index-valid-p index)
                         (map 'vector (lambda (key) (if (integerp key) key 0)) attributes)
                         (length keys) (pg-index-ready-p index) (pg-index-live-p index)
                         nil nil t (pg-index-nulls-not-distinct-p index)
                         (sql-index-predicate-display index)
                         (length attributes) (if (pg-index-opclass index)
                                                 (make-sql-oidvector (vector (pg-index-opclass index)))
                                                 (sql-index-operator-class-vector (index-types index table)))
                         (make-sql-oidvector
                          (map 'vector
                               (lambda (key)
                                 (if (integerp key)
                                     (sql-column-collation-oid (aref (pg-class-columns table) (1- key)))
                                     (expr-collation key)))
                               keys)))
                 rows)))
       database :index)
      rows)))

(defun sql-get-index-definition (oid &optional (column 0) pretty)
  "Render visible index metadata using the same key and predicate SQL as bootstrap."
  (with-write-lock
    (let* ((index (find-index-by-oid oid))
           (table (and index (find-table-by-oid (pg-index-table-oid index)))))
      (cond
        ((null table) +null+)
        ((zerop column)
         (catalog-standalone-index-definition-sql
          index table :display-p t :pretty pretty
                      :qualify-p (or (not pretty)
                                     (not (sql-public-relation-visible-p (pg-class-name table)
                                                                         (effective-sql-search-path))))))
        ((<= 1 column (length (index-attribute-specifications index)))
         (catalog-index-key-sql (nth (1- column) (index-attribute-specifications index)) table t pretty))
        (t "")))))

(defun sql-replica-identity-index (oid)
  (with-write-lock
    (let ((relation (sql-public-relation-by-oid oid (current-database))))
      (etypecase relation
        (pg-class
         (let ((index (find-if (lambda (index)
                                 (and (pg-index-primary-p index) (pg-index-valid-p index)))
                               (table-indexes relation))))
           (if index (pg-index-oid index) +null+)))
        (pg-sequence +null+)
        (pg-index
         (ereport "42809" "cannot open relation \"~a\"" (pg-index-name relation)
                  :detail "This operation is not supported for indexes."))
        (null
         (if (sql-system-relation-definition oid)
             +null+
             (ereport "XX000" "could not open relation with OID ~a" oid)))))))

(defun sql-publication-sequence-rows ()
  "Expose selected sequence objects; owned-column bootstrap is a separate extension."
  (with-write-lock
    (let* ((database (current-database))
           (publications (catalog-transaction-publications
                          (and *backend* (backend-catalog-transaction *backend*)) database))
           (visible (catalog-visible-sequences database)))
      (loop for publication in
                            (sort (loop for pub being the hash-values of publications collect pub)
                                  #'string< :key #'pg-publication-name)
            append
            (let ((sequences
                    (if (eq (pg-publication-sequences publication) :all)
                        (loop for sequence being the hash-values of visible collect sequence)
                        (remove nil (mapcar (lambda (name) (gethash name visible))
                                            (pg-publication-sequences publication))))))
              (loop for sequence in (sort sequences #'string< :key #'pg-sequence-name)
                    collect (vector (pg-publication-name publication) "public"
                                    (pg-sequence-name sequence))))))))

(defun sql-result-column-attnum (table-oid slot)
  "Separate dense virtual-row slots from original catalog attribute numbers."
  (let* ((descriptor (sql-system-relation-definition table-oid))
         (fields (and descriptor (sql-system-relation-descriptor-fields descriptor))))
    (if (and fields slot (<= 1 slot (length fields)))
        (fourth (nth (1- slot) fields))
        slot)))

(defun make-sql-system-relation (descriptor)
  "Build fresh executor metadata with dense, one-based column slots."
  (let ((oid (sql-system-relation-descriptor-oid descriptor)))
    (make-pg-class
     :oid oid :name (sql-system-relation-descriptor-name descriptor) :relfilenode (1- oid)
     :columns
     (coerce (loop for (column-name type notnull) in (sql-system-relation-descriptor-fields descriptor)
                   for attnum from 1
                   collect (make-pg-column :name column-name :type type :typmod -1
                                           :attnum attnum :notnull notnull))
             'vector))))

(defun sql-relation-is-publishable (oid)
  "Return whether an existing relation is eligible for logical publication."
  (let ((row (find oid (sql-class-rows) :key (lambda (row) (aref row 0)))))
    (if row
        (and (eql (aref row 2) 2200)
             (not (null (member (code-char (aref row 3)) '(#\r #\S)))))
        +null+)))

(defun sql-publication-relation-rows ()
  "Expose explicit table membership. All-table publications have no member rows."
  (with-write-lock
    (let* ((database (current-database))
           (publications (catalog-transaction-publications
                          (and *backend* (backend-catalog-transaction *backend*)) database)))
      (loop for publication being the hash-values of publications
            unless (pg-publication-all-tables-p publication)
              append (loop for entry in (pg-publication-tables publication)
                           for table = (lookup-table-by-name (getf entry :name))
                           for oid = (getf entry :table-oid)
                           when (and table (not (pg-class-view-definition table))
                                     (or (null oid) (= oid (pg-class-oid table))))
                             collect (vector (pg-publication-oid publication)
                                             (pg-class-oid table) nil
                                             (sql-publication-filter-display entry table)
                                             +null+))))))

(defun sql-publication-rows ()
  "Snapshot the publication catalog in C column order."
  (with-write-lock
    (let* ((database (current-database))
           (publications (loop for pub being the hash-values of
                                                             (catalog-transaction-publications
                                                              (and *backend* (backend-catalog-transaction *backend*)) database)
                               collect pub)))
      (loop for publication in (sort publications #'string< :key #'pg-publication-name)
            for actions = (pg-publication-publish-actions publication)
            collect (vector
                     (or (pg-publication-oid publication) +null+)
                     (pg-publication-name publication)
                     +bootstrap-role-oid+
                     (not (null (pg-publication-all-tables-p publication)))
                     (eq (pg-publication-sequences publication) :all)
                     (not (null (member :insert actions)))
                     (not (null (member :update actions)))
                     (not (null (member :delete actions)))
                     (not (null (member :truncate actions)))
                     ;; Unsupported partition/generated-column options cannot be set.
                     nil (char-code #\n))))))

(defun lookup-sql-system-relation (name)
  "Return read-only supported catalog columns from their shared descriptor."
  (let ((entry (sql-system-relation-definition name)))
    (when entry
      (make-sql-system-relation entry))))

(defstruct prepared-routine-bindings search-path calls relations regclass-literals virtual-relation-reads bootstrap-planned-p)

(defvar *prepared-routine-bindings* nil
  "Routine and relation selections for one extended-protocol statement.")

(defvar *admitting-prepared-bootstrap-plans-p* nil
  "True while admitting a prepared SELECT's executable plan at Bind.")

(defun observe-prepared-relation (reference table)
  "Record the identity and definition of a resolved prepared-query relation."
  (when (and *prepared-routine-bindings* (not (sql-system-relation-p table)))
    (let* ((bindings *prepared-routine-bindings*)
           (relations (or (prepared-routine-bindings-relations bindings)
                          (setf (prepared-routine-bindings-relations bindings)
                                (make-hash-table :test #'eql)))))
      (unless (gethash reference relations)
        (setf (gethash reference relations)
              (cons table (catalog-relation-definition-version table))))))
  table)

(defun lookup-sql-relation (reference)
  "Resolve SQL schema qualification and search order without changing raw lookup."
  (let* ((name (sql-relation-base-name reference))
         (schemas (if (sql-relation-name-p reference)
                      (list (sql-relation-name-schema reference))
                      (effective-sql-search-path))))
    (loop for schema in schemas
          for table = (cond
                        ((string= schema "pg_catalog")
                         (lookup-sql-system-relation name))
                        ((string= schema "public")
                         (lookup-table-by-name name)))
          when table return (observe-prepared-relation reference table))))

(defun missing-sql-relation (reference)
  (ereport "42P01" "relation \"~a\" does not exist"
           (if (sql-relation-name-p reference)
               (format nil "~a.~a" (sql-relation-name-schema reference)
                       (sql-relation-name-name reference))
               reference)))

(defun sql-relation-or-error (reference)
  "Resolve an existing SQL relation, reporting its original identifier."
  (or (lookup-sql-relation reference)
      (missing-sql-relation reference)))

(defun lookup-bound-routine-target (reference)
  "Resolve a stored mutation by OID and verify the attributes it intends to use."
  (let ((table (find-table-by-oid (view-relation-reference-oid reference))))
    (when table
      (loop for (attnum name type typmod) in (view-relation-reference-attributes reference)
            for column = (find attnum (pg-class-columns table) :key #'pg-column-attnum)
            unless (and column (not (pg-column-dropped-p column))
                        (eq type (pg-column-type column))
                        (eql typmod (pg-column-typmod column)))
              do (ereport "0A000" "column \"~a\" of stored routine target \"~a\" has changed"
                          name (pg-class-name table))))
    table))

(defun lookup-sql-user-relation (name &optional partitioned-p)
  "Resolve a writable relation, preserving missing-object handling for IF EXISTS."
  (let ((table (if (view-relation-reference-p name)
                   (lookup-bound-routine-target name)
                   (lookup-sql-relation name))))
    (when (and table (sql-system-relation-p table))
      (ereport "0A000" "operation on read-only catalog relation is not supported"))
    (when (and table (pg-class-view-definition table))
      (ereport "42809" "operation on read-only view \"~a\" is not supported"
               (pg-class-name table)))
    (when (and table (pg-class-partitioning table) (not partitioned-p))
      (ereport "0A000" "operation requires a physical table, got partitioned table ~s"
               (pg-class-name table)))
    table))

(defun resolve-table-or-error (name &optional partitioned-p)
  (or (lookup-sql-user-relation name partitioned-p)
      (missing-sql-relation name)))

(defun resolve-column-or-error (table name)
  (let ((col (find-column table name)))
    (unless col
      (ereport "42703" "column \"~a\" does not exist" name))
    col))

(defun current-schema-name ()
  (or (first (explicit-sql-search-path)) +null+))

(defun sql-current-schemas (include-implicit-p)
  "Return the current relation lookup path as a name array."
  (let* ((schemas (if include-implicit-p (effective-sql-search-path) (explicit-sql-search-path)))
         (elements (map 'vector #'copy-seq schemas)))
    (make-sql-array :element-type-id :name :elements elements
                    :dimensions (when schemas (list (length elements)))
                    :lower-bounds (when schemas '(1)))))

(defun current-user-name ()
  (if *backend* (backend-startup-user *backend*) "postgres"))
