;;;; System relation descriptors, original attribute numbers and virtual table metadata.

(in-package #:pg)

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

(defparameter +publication-table-result-fields+
  '(("pubid" :oid) ("relid" :oid) ("attrs" :int2vector) ("qual" :pg-node-tree)))

(defparameter +wal-sender-result-fields+
  '(("pid" :int4) ("state" :text) ("sent_lsn" :pg-lsn) ("write_lsn" :pg-lsn)
    ("flush_lsn" :pg-lsn) ("replay_lsn" :pg-lsn) ("write_lag" :interval)
    ("flush_lag" :interval) ("replay_lag" :interval) ("sync_priority" :int4)
    ("sync_state" :text) ("reply_time" :timestamptz)))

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

(defparameter +wal-receiver-result-fields+
  '(("pid" :int4) ("status" :text) ("receive_start_lsn" :pg-lsn)
    ("receive_start_tli" :int4) ("written_lsn" :pg-lsn) ("flushed_lsn" :pg-lsn)
    ("received_tli" :int4) ("last_msg_send_time" :timestamptz)
    ("last_msg_receipt_time" :timestamptz) ("latest_end_lsn" :pg-lsn)
    ("latest_end_time" :timestamptz) ("slot_name" :text) ("sender_host" :text)
    ("sender_port" :int4) ("conninfo" :text)))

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
                (oid name kind rows fields attribute-count schema)))
  (oid nil :read-only t)
  (name nil :read-only t)
  (kind nil :read-only t)
  (rows nil :read-only t)
  (fields nil :read-only t)
  (attribute-count nil :read-only t)
  (schema nil :read-only t))

(defun make-sql-system-relation-descriptor (oid name kind rows fields &optional (schema "pg_catalog"))
  (%make-sql-system-relation-descriptor
   oid name kind rows fields (reduce #'max fields :key #'fourth) schema))

(defun information-schema-descriptor (view)
  (destructuring-bind (oid name rows &rest columns) view
    (make-sql-system-relation-descriptor
     oid name #\v rows
     (loop for (label type typmod) in columns for number from 1
           collect (list label type nil number typmod))
     "information_schema")))

(defun sql-system-relation-key (identity schema)
  "Keep catalog names and OIDs allocation-free. Other schemas qualify
names in the same index and never appear in implicit pg_catalog lookups."
  (if (or (not schema) (integerp identity) (equal schema "pg_catalog"))
      identity
      (cons schema identity)))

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
  (list*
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
                                          ("datistemplate" :bool t 6) ("datallowconn" :bool t 7)
                                          ("dathasloginevt" :bool t 8) ("datconnlimit" :int4 t 9)
                                          ("dattablespace" :oid t 12)
                                          ("datcollate" :text t 13) ("datctype" :text t 14)
                                          ("datlocale" :text nil 15) ("daticurules" :text nil 16)
                                          ("datcollversion" :text nil 17) ("datacl" :aclitem-array nil 18)))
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
                                          ("relhassubclass" :bool t 23) ("relacl" :aclitem-array nil 32)))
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
                                          ("typtype" :char t 7) ("typnotnull" :bool t 25)
                                          ("typbasetype" :oid t 26) ("typtypmod" :int4 t 27)
                                          ("typdelim" :char t 11) ("typdefault" :text nil 31)))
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
                                          ("indclass" :oidvector t 18) ("indcollation" :oidvector t 17)
                                          ("indoption" :int2vector t 19) ("indexprs" :pg-node-tree nil 20)))
   (make-sql-system-relation-descriptor 2606 "pg_constraint" #\r 'sql-constraint-rows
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
                                          ("connoinherit" :bool t 19) ("contypid" :oid t 10)))
   (make-sql-system-relation-descriptor 2615 "pg_namespace" #\r 'sql-namespace-rows
                                        '(("oid" :oid t 1) ("nspname" :name t 2)
                                          ("nspowner" :oid t 3) ("nspacl" :aclitem-array nil 4)))
   (make-sql-system-relation-descriptor 6104 "pg_publication" #\r 'sql-publication-rows
                                        +sql-publication-fields+)
   (make-sql-system-relation-descriptor 6237 "pg_publication_namespace" #\r 'sql-empty-feature-catalog-rows
                                        '(("oid" :oid t 1) ("pnpubid" :oid t 2)
                                          ("pnnspid" :oid t 3)))
   (make-sql-system-relation-descriptor 6106 "pg_publication_rel" #\r 'sql-publication-relation-rows
                                        '(("oid" :oid t 1) ("prpubid" :oid t 2) ("prrelid" :oid t 3)
                                          ("prexcept" :bool t 4) ("prqual" :pg-node-tree nil 5)
                                          ("prattrs" :int2vector nil 6)))
   (make-sql-system-relation-descriptor 12072 "pg_views" #\v 'sql-view-rows
                                        '(("schemaname" :name nil 1) ("viewname" :name nil 2)
                                          ("viewowner" :name nil 3) ("definition" :text nil 4)))
   (make-sql-system-relation-descriptor 12068 "pg_publication_tables" #\v 'sql-publication-table-rows
                                        '(("pubname" :name nil 1) ("schemaname" :name nil 2)
                                          ("tablename" :name nil 3) ("attnames" :name-array nil 4)
                                          ("rowfilter" :text nil 5)))
   (make-sql-system-relation-descriptor 12073 "pg_publication_sequences" #\v
                                        'sql-publication-sequence-rows
                                        '(("pubname" :name nil 1) ("schemaname" :name nil 2)
                                          ("sequencename" :name nil 3)))
   (make-sql-system-relation-descriptor 12283 "pg_replication_slots" #\v
                                        'sql-replication-slot-rows
                                        +sql-replication-slot-fields+)
   (mapcar #'information-schema-descriptor +information-schema-views+)))

(defparameter *sql-system-relation-index*
  (let ((index (make-hash-table :test #'equal)))
    (dolist (entry +sql-system-relations+ index)
      (setf (gethash (sql-system-relation-key (sql-system-relation-descriptor-name entry)
                                              (sql-system-relation-descriptor-schema entry))
                     index) entry
            (gethash (sql-system-relation-descriptor-oid entry) index) entry)))
  "Index static relations by qualified name and OID. Rebuild
with the descriptor list on reload. Public relations use the live catalog.")

(defun sql-system-relation-definition (identity &optional schema)
  (values (gethash (sql-system-relation-key identity schema) *sql-system-relation-index*)))

(defun sql-system-row-source (table)
  (let ((descriptor (sql-system-relation-definition (pg-class-oid table))))
    (when descriptor (sql-system-relation-descriptor-rows descriptor))))

(defun sql-system-relation-p (table)
  "Identify executor-backed catalogs by identity, not a user table name."
  (not (null (sql-system-relation-definition (pg-class-oid table)))))

(defun sql-relation-schema (table)
  "Return the namespace of a relation admitted by the SQL resolver."
  (let ((entry (sql-system-relation-definition (pg-class-oid table))))
    (if entry (sql-system-relation-descriptor-schema entry) "public")))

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
     (coerce (loop for (column-name type notnull nil typmod) in (sql-system-relation-descriptor-fields descriptor)
                   for attnum from 1
                   collect (make-pg-column :name column-name :type type :typmod (or typmod -1)
                                           :attnum attnum :notnull notnull
                                           :collation-oid (sql-descriptor-column-collation descriptor type)))
             'vector))))

(defun lookup-sql-system-relation (name &optional schema)
  "Return read-only supported catalog columns from their shared descriptor."
  (let ((entry (sql-system-relation-definition name schema)))
    (when entry
      (make-sql-system-relation entry))))
