;;;; analyze-builtins.lisp -- Scalar builtin descriptors and their registry.

(in-package #:pg)

(defstruct scalar-builtin name argument-types result-type volatility strict-p evaluator
  implicit-arguments-p (defer-decorated-coercion-p t))

(defun make-replay-control-builtin (name result-type)
  "Register the SQL signature and pass its name to the shared replay operation."
  (make-scalar-builtin :name name :result-type result-type :volatility :volatile
                       :strict-p t :evaluator (lambda () (physical-replay-pause-command name))))

(defun make-numeric-builtin (name argument-types result-type evaluator)
  "Register a strict immutable signature using the numeric diagnostic path."
  (make-scalar-builtin :name name :argument-types argument-types :result-type result-type
                       :volatility :immutable :strict-p t :evaluator evaluator
                       :implicit-arguments-p :numeric))

(defun make-numeric-comparison-builtin (name predicate)
  (make-numeric-builtin name '(:numeric :numeric) :bool
                        (lambda (left right)
                          (funcall predicate (sql-numeric-compare left right)))))

(defun make-numeric-arithmetic-builtin (name operator)
  (make-numeric-builtin name '(:numeric :numeric) :numeric
                        (lambda (left right)
                          (sql-numeric-arithmetic operator left right))))

(defun make-gcd-lcm-builtin (name type lcm-p)
  (make-numeric-builtin name (list type type) type
                        (if (eq type :numeric)
                            (lambda (left right) (sql-numeric-gcd-lcm left right lcm-p))
                            (lambda (left right) (sql-integer-gcd-lcm left right type lcm-p)))))

(defun make-float-trig-builtin (name &optional (arity 1))
  (make-numeric-builtin name (make-list arity :initial-element :float8) :float8
                        (lambda (x &optional y) (sql-float-trig name x y))))

(defun make-integer-bitwise-builtin (name type operator right-type)
  (make-numeric-builtin name (list type right-type) type
                        (lambda (left right) (sql-integer-bitwise operator left right type))))

(defun integer-catalog-builtins ()
  "Describe each integer-width helper using the shared operator implementations."
  (loop for (prefix type) in '(("int2" :int2) ("int4" :int4) ("int8" :int8))
        append
        (list (make-numeric-builtin (concatenate 'string prefix "abs") (list type) type
                                    (let ((width type))
                                      (lambda (value) (sql-integer-abs value width))))
              (make-numeric-builtin (concatenate 'string prefix "not") (list type) type 'lognot)
              (make-numeric-builtin (concatenate 'string prefix "mod") (list type type) type
                                    'sql-integer-mod)
              (make-integer-bitwise-builtin (concatenate 'string prefix "and") type "&" type)
              (make-integer-bitwise-builtin (concatenate 'string prefix "or") type "|" type)
              (make-integer-bitwise-builtin (concatenate 'string prefix "xor") type "#" type)
              (make-integer-bitwise-builtin (concatenate 'string prefix "shl") type "<<" :int4)
              (make-integer-bitwise-builtin (concatenate 'string prefix "shr") type ">>" :int4))))

(defun overloaded-math-builtins ()
  "Describe fixed math kernels selected by the numeric coercion rules."
  (append
   (loop for name in '("abs" "sign" "round" "trunc" "ceil" "ceiling" "floor")
         append
         (let ((function name))
           (list (make-numeric-builtin name '(:float8) :float8
                                       (lambda (value) (sql-float-basic-function function value)))
                 (make-numeric-builtin name '(:numeric) :numeric
                                       (lambda (value) (sql-numeric-basic-function function value))))))
   (loop for type in '(:int2 :int4 :int8)
         collect (let ((width type))
                   (make-numeric-builtin "abs" (list type) type
                                         (lambda (value) (sql-integer-abs value width)))))
   (list (make-numeric-builtin "abs" '(:float4) :float4
                               (lambda (value) (sql-float-basic-function "abs" value)))
         (make-numeric-builtin "round" '(:numeric :int4) :numeric
                               (lambda (value scale) (sql-numeric-round-or-trunc value scale t)))
         (make-numeric-builtin "trunc" '(:numeric :int4) :numeric
                               (lambda (value scale) (sql-numeric-round-or-trunc value scale nil)))
         (make-numeric-builtin "sqrt" '(:float8) :float8 'sql-float-sqrt)
         (make-numeric-builtin "sqrt" '(:numeric) :numeric 'sql-numeric-sqrt)
         (make-numeric-builtin "ln" '(:float8) :float8 'sql-float-ln)
         (make-numeric-builtin "ln" '(:numeric) :numeric 'sql-numeric-ln)
         (make-numeric-builtin "exp" '(:float8) :float8 'sql-float-exp)
         (make-numeric-builtin "exp" '(:numeric) :numeric 'sql-numeric-exp)
         (make-numeric-builtin "log" '(:numeric :numeric) :numeric 'sql-numeric-log))
   (loop for name in '("log" "log10")
         append (list (make-numeric-builtin name '(:float8) :float8 'sql-float-log10)
                      (make-numeric-builtin name '(:numeric) :numeric
                                            (lambda (value) (sql-numeric-log 10 value)))))
   (loop for name in '("pow" "power")
         append (list (make-numeric-builtin name '(:float8 :float8) :float8 'sql-float-power)
                      (make-numeric-builtin name '(:numeric :numeric) :numeric 'sql-numeric-power)))))

(defun make-json-conversion-builtin (name argument-types result-type evaluator)
  "Register a strict conversion whose evaluator also takes the analyzed input type."
  (make-scalar-builtin :name name :argument-types argument-types :result-type result-type
                       :volatility :stable :strict-p t :evaluator (cons :typed-first evaluator)))

(defun make-json-constructor-builtin (name argument-types result-type)
  "Register a non-strict constructor that needs its analyzed argument types and VARIADIC marker."
  (make-scalar-builtin :name name :argument-types argument-types :result-type result-type
                       :volatility :stable :evaluator '(:call eval-json-constructor analyze-json-constructor)))

(defun make-minmax-builtin (name better-p)
  "Register MinMaxExpr evaluation while keeping the syntax outside function lookup."
  (make-scalar-builtin :name name :argument-types '(:common-type) :result-type :common-type
                       :volatility :immutable :implicit-arguments-p :syntax-only
                       :evaluator (list :call (lambda (call arguments)
                                                (declare (ignore call))
                                                (sql-minmax better-p arguments)))))

(defun make-named-volatile-builtin (name parameters result-type evaluator)
  "Describe a strict volatile call and its named binding parameters."
  (make-scalar-builtin :name name :argument-types (mapcar #'second parameters) :result-type result-type
                       :volatility :volatile :strict-p t
                       :evaluator (list* :named evaluator parameters)))

(defparameter *scalar-builtin-descriptors*
  (let ((registry (make-hash-table :test #'equal)))
    (dolist (builtin
             (list (make-scalar-builtin :name "pg_backend_pid" :result-type :int4
                                        :volatility :stable :strict-p t :evaluator 'sql-backend-pid)
                   (make-scalar-builtin :name "txid_current" :result-type :int8
                                        :volatility :stable :strict-p t :evaluator 'sql-txid-current)
                   (make-scalar-builtin :name "pg_is_in_recovery" :result-type :bool
                                        :volatility :volatile :strict-p t :evaluator 'recovery-in-progress-p)
                   (make-scalar-builtin :name "pg_last_wal_receive_lsn" :result-type :pg-lsn
                                        :volatility :volatile :strict-p t :evaluator 'sql-last-wal-receive-lsn)
                   (make-scalar-builtin :name "pg_last_wal_replay_lsn" :result-type :pg-lsn
                                        :volatility :volatile :strict-p t :evaluator 'sql-last-wal-replay-lsn)
                   (make-scalar-builtin :name "pg_current_wal_lsn" :result-type :pg-lsn
                                        :volatility :volatile :strict-p t :evaluator 'sql-current-wal-lsn)
                   (make-scalar-builtin :name "pg_current_wal_flush_lsn" :result-type :pg-lsn
                                        :volatility :volatile :strict-p t :evaluator 'sql-current-wal-flush-lsn)
                   (make-scalar-builtin :name "pg_last_xact_replay_timestamp" :result-type :timestamptz
                                        :volatility :volatile :strict-p t :evaluator 'sql-last-xact-replay-timestamp)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:text)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:text :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:oid :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition)
                   (make-scalar-builtin :name "pg_get_viewdef" :argument-types '(:oid :int4)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-view-definition)
                   (make-scalar-builtin :name "pg_postmaster_start_time" :result-type :timestamptz
                                        :volatility :stable :strict-p t :evaluator 'postmaster-start-timestamp)
                   (make-replay-control-builtin "pg_wal_replay_pause" :void)
                   (make-replay-control-builtin "pg_wal_replay_resume" :void)
                   (make-replay-control-builtin "pg_is_wal_replay_paused" :bool)
                   (make-replay-control-builtin "pg_get_wal_replay_pause_state" :text)
                   (make-scalar-builtin :name "pg_wal_lsn_diff" :argument-types '(:pg-lsn :pg-lsn)
                                        :result-type :numeric :volatility :immutable :strict-p t
                                        :evaluator 'sql-wal-lsn-diff :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "pg_walfile_name" :argument-types '(:pg-lsn)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-wal-filename :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "length" :argument-types '(:text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length :implicit-arguments-p t)
                   (make-scalar-builtin :name "length" :argument-types '(:bytea)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length)
                   (make-scalar-builtin :name "uuid_hash" :argument-types '(:uuid)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-uuid-hash)
                   (make-scalar-builtin :name "uuid_hash_extended" :argument-types '(:uuid :int8)
                                        :result-type :int8 :volatility :immutable :strict-p t
                                        :evaluator 'sql-uuid-hash-extended :implicit-arguments-p t)
                   (make-scalar-builtin :name "octet_length" :argument-types '(:text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-text-octet-length :implicit-arguments-p t)
                   (make-scalar-builtin :name "octet_length" :argument-types '(:bytea)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length)
                   (make-scalar-builtin :name "char_length" :argument-types '(:text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length :implicit-arguments-p t)
                   (make-scalar-builtin :name "character_length" :argument-types '(:text)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'length :implicit-arguments-p t)
                   (make-scalar-builtin :name "lower" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-lower-c :implicit-arguments-p t)
                   (make-scalar-builtin :name "current_setting" :argument-types '(:text)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-setting-value :implicit-arguments-p t)
                   (make-scalar-builtin :name "current_setting" :argument-types '(:text :bool)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-setting-value :implicit-arguments-p t
                                        :defer-decorated-coercion-p :always)
                   (make-scalar-builtin :name "set_config" :argument-types '(:text :text :bool)
                                        :result-type :text :volatility :volatile
                                        :evaluator 'set-config-value :implicit-arguments-p t)
                   (make-scalar-builtin :name "nextval" :argument-types '(:text)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-nextval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "currval" :argument-types '(:text)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-currval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "setval" :argument-types '(:text :int8)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-setval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "setval" :argument-types '(:text :int8 :bool)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator '(:call eval-sql-setval) :implicit-arguments-p :sequence)
                   (make-scalar-builtin :name "pg_cancel_backend" :argument-types '(:int4)
                                        :result-type :bool :volatility :volatile
                                        :evaluator 'sql-cancel-backend :implicit-arguments-p :admin)
                   (make-scalar-builtin :name "pg_terminate_backend" :argument-types '(:int4)
                                        :result-type :bool :volatility :volatile
                                        :evaluator 'sql-terminate-backend :implicit-arguments-p :admin)
                   (make-scalar-builtin :name "pg_terminate_backend" :argument-types '(:int4 :int8)
                                        :result-type :bool :volatility :volatile
                                        :evaluator 'sql-terminate-backend :implicit-arguments-p :admin)
                   (make-named-volatile-builtin
                    "pg_create_physical_replication_slot"
                    '(("slot_name" :name :required) ("immediately_reserve" :bool nil) ("temporary" :bool nil))
                    '(:record . +physical-slot-create-result-fields+) 'sql-create-physical-slot)
                   (make-named-volatile-builtin
                    "pg_create_logical_replication_slot"
                    '(("slot_name" :name :required) ("plugin" :name :required)
                      ("temporary" :bool nil) ("twophase" :bool nil) ("failover" :bool nil))
                    '(:record . +physical-slot-create-result-fields+) 'sql-create-logical-slot)
                   (make-named-volatile-builtin
                    "pg_replication_slot_advance"
                    '(("slot_name" :name :required) ("upto_lsn" :pg-lsn :required))
                    '(:record . +physical-slot-advance-result-fields+) 'sql-advance-replication-slot)
                   (make-named-volatile-builtin
                    "pg_drop_replication_slot" '((nil :name :required)) :void 'sql-drop-replication-slot)
                   (make-scalar-builtin :name "pg_lisp_acquire_subscription" :argument-types '(:text)
                                        :result-type :bool :volatility :volatile :implicit-arguments-p :identity
                                        :evaluator 'logical-acquire-subscription-owner)
                   (make-scalar-builtin :name "pg_lisp_replica_identity_columns" :argument-types '(:any)
                                        :result-type :varchar :implicit-arguments-p :identity
                                        :evaluator 'sql-logical-replica-identity-columns)
                   (make-scalar-builtin :name "pg_lisp_publication_definition" :argument-types '(:any)
                                        :result-type :varchar :implicit-arguments-p :identity
                                        :evaluator 'sql-logical-publication-definition)
                   (make-scalar-builtin :name "pg_lisp_table_definition" :argument-types '(:any)
                                        :result-type :varchar :implicit-arguments-p :identity
                                        :evaluator 'sql-logical-table-definition)
                   (make-scalar-builtin :name "pg_lisp_sequence_state" :argument-types '(:any)
                                        :result-type :varchar :implicit-arguments-p :identity
                                        :evaluator 'sql-logical-sequence-state)
                   (make-scalar-builtin :name "pg_lisp_replication_bootstrap" :result-type :varchar
                                        :evaluator 'sql-logical-replication-bootstrap)
                   ;; The rewind evaluators check grants before honoring SQL NULL.
                   (make-scalar-builtin :name "pg_read_binary_file" :argument-types '(:text)
                                        :result-type :bytea :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil :evaluator 'sql-rewind-read-binary-file)
                   (make-scalar-builtin :name "pg_read_binary_file" :argument-types '(:text :int8 :int8 :bool)
                                        :result-type :bytea :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil :evaluator 'sql-rewind-read-binary-file)
                   (make-scalar-builtin :name "pg_stat_file" :argument-types '(:text :bool)
                                        :result-type '(:record . +rewind-stat-file-result-fields+)
                                        :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil :evaluator 'sql-rewind-stat-file)
                   (make-scalar-builtin :name "pg_ls_dir" :argument-types '(:text :bool :bool)
                                        :result-type :text :volatility :volatile :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil
                                        :evaluator '(:iterator make-rewind-directory-result-iterator))
                   (make-scalar-builtin :name "pg_get_replication_slots" :result-type '(:record . +replication-slot-result-fields+)
                                        :volatility :stable :implicit-arguments-p :catalog-nullary
                                        :evaluator '(:iterator make-replication-slot-result-iterator))
                   (make-scalar-builtin :name "pg_get_publication_tables" :argument-types '(:text-array)
                                        :result-type '(:record . +publication-table-result-fields+) :volatility :stable :strict-p t
                                        :evaluator '(:iterator make-publication-table-result-iterator analyze-publication-table-call))
                   (make-scalar-builtin :name "pg_get_publication_tables" :argument-types '(:text-array :oid)
                                        :result-type '(:record . +publication-table-result-fields+) :volatility :stable :strict-p t
                                        :evaluator '(:iterator make-publication-table-result-iterator))
                   (make-scalar-builtin :name "pg_stat_get_wal_senders" :result-type '(:record . +wal-sender-result-fields+)
                                        :volatility :stable :evaluator '(:iterator make-wal-sender-result-iterator))
                   (make-scalar-builtin :name "pg_stat_get_activity" :argument-types '(:int4) :result-type '(:record . +activity-result-fields+)
                                        :volatility :stable :implicit-arguments-p t
                                        :evaluator '(:iterator make-activity-result-iterator))
                   (make-scalar-builtin :name "pg_stat_statements" :argument-types '(:bool)
                                        :result-type '(:record . +statement-statistics-result-fields+)
                                        :volatility :volatile :strict-p t
                                        :evaluator '(:iterator make-statement-statistics-result-iterator))
                   (make-scalar-builtin :name "pg_stat_statements_info"
                                        :result-type '(:record . +statement-statistics-info-fields+)
                                        :volatility :volatile
                                        :evaluator '(:iterator make-statement-statistics-info-iterator))
                   (make-named-volatile-builtin
                    "pg_stat_statements_reset"
                    '(("userid" :oid 0) ("dbid" :oid 0) ("queryid" :int8 0) ("minmax_only" :bool nil))
                    :timestamptz 'sql-statement-statistics-reset)
                   (make-scalar-builtin :name "pg_stat_get_wal_receiver" :result-type '(:record . +wal-receiver-result-fields+)
                                        :volatility :stable :evaluator 'wal-receiver-result)
                   (make-scalar-builtin :name "pg_control_checkpoint" :result-type '(:record . +control-checkpoint-result-fields+)
                                        :volatility :volatile :strict-p t
                                        :evaluator 'native-control-checkpoint-result)
                   (make-named-volatile-builtin
                    "pg_promote" '(("wait" :bool t) ("wait_seconds" :int4 60)) :bool 'pg-promote)
                   (make-scalar-builtin :name "pg_reload_conf" :result-type :bool
                                        :volatility :volatile :strict-p t :evaluator 'admin-request-reload)
                   (make-scalar-builtin :name "pg_reload_code" :result-type :bool
                                        :volatility :volatile :strict-p t :evaluator 'admin-request-reload)
                   (make-scalar-builtin :name "pg_get_replica_identity_index" :argument-types '(:oid)
                                        :result-type :oid :volatility :stable :strict-p t
                                        :evaluator 'sql-replica-identity-index :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "pg_get_expr" :argument-types '(:pg-node-tree :oid)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-get-expr :implicit-arguments-p t
                                        :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "version" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'sql-version)
                   (make-scalar-builtin :name "pg_lisp_runtime" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'sql-lisp-runtime)
                   (make-scalar-builtin :name "pg_lisp_transactional_ddl_supported" :result-type :bool
                                        :volatility :stable :strict-p t
                                        :evaluator 'sql-logical-transactional-ddl-supported)
                   ;; Keep the native cluster identity's planner classification open.
                   (make-scalar-builtin :name "pg_lisp_cluster_identity" :result-type :varchar
                                        :strict-p t :evaluator 'sql-cluster-identity)
                   (make-scalar-builtin :name "pg_export_snapshot" :result-type :text
                                        :volatility :volatile :strict-p t :evaluator 'export-transaction-snapshot)
                   (make-scalar-builtin :name "current_database" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'sql-current-database)
                   (make-scalar-builtin :name "current_catalog" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'sql-current-database)
                   (make-scalar-builtin :name "current_schema" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'current-schema-name)
                   (make-scalar-builtin :name "current_user" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'current-user-name)
                   (make-scalar-builtin :name "session_user" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'current-user-name)
                   (make-scalar-builtin :name "user" :result-type :text
                                        :volatility :stable :strict-p t :evaluator 'current-user-name)
                   (make-scalar-builtin :name "chr" :argument-types '(:int4) :result-type :text
                                        :volatility :immutable :strict-p t :evaluator 'sql-chr
                                        :implicit-arguments-p t)
                   (make-scalar-builtin :name "substr" :argument-types '(:text :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substr" :argument-types '(:text :int4 :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substr" :argument-types '(:bytea :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substr" :argument-types '(:bytea :int4 :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "similar_to_escape" :argument-types '(:text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-similar-regex-pattern :implicit-arguments-p t)
                   (make-scalar-builtin :name "similar_to_escape" :argument-types '(:text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-similar-regex-pattern :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:text :text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-similar-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:text :text)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-regex-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:text :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:text :int4 :int4)
                                        :result-type :text :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:bytea :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-scalar-builtin :name "substring" :argument-types '(:bytea :int4 :int4)
                                        :result-type :bytea :volatility :immutable :strict-p t
                                        :evaluator 'sql-substring :implicit-arguments-p t)
                   (make-numeric-builtin "dsqrt" '(:float8) :float8 'sql-float-sqrt)
                   (make-numeric-builtin "dexp" '(:float8) :float8 'sql-float-exp)
                   (make-numeric-builtin "dlog1" '(:float8) :float8 'sql-float-ln)
                   (make-numeric-builtin "dlog10" '(:float8) :float8 'sql-float-log10)
                   (make-numeric-builtin "float4abs" '(:float4) :float4
                                         (lambda (value) (sql-float-basic-function "abs" value)))
                   (make-numeric-builtin "float8abs" '(:float8) :float8
                                         (lambda (value) (sql-float-basic-function "abs" value)))
                   (make-numeric-builtin "dround" '(:float8) :float8
                                         (lambda (value) (sql-float-basic-function "round" value)))
                   (make-numeric-builtin "dtrunc" '(:float8) :float8
                                         (lambda (value) (sql-float-basic-function "trunc" value)))
                   (make-numeric-builtin "dpow" '(:float8 :float8) :float8 'sql-float-power)
                   (make-numeric-builtin "numeric_abs" '(:numeric) :numeric
                                         (lambda (value) (sql-numeric-basic-function "abs" value)))
                   (make-numeric-builtin "numeric_sqrt" '(:numeric) :numeric 'sql-numeric-sqrt)
                   (make-numeric-builtin "numeric_exp" '(:numeric) :numeric 'sql-numeric-exp)
                   (make-numeric-builtin "numeric_ln" '(:numeric) :numeric 'sql-numeric-ln)
                   (make-numeric-builtin "numeric_log" '(:numeric :numeric) :numeric 'sql-numeric-log)
                   (make-numeric-builtin "width_bucket" '(:anycompatible :anycompatiblearray)
                                         :int4 'sql-width-bucket-array)
                   (make-numeric-builtin "width_bucket" '(:float8 :float8 :float8 :int4)
                                         :int4 'sql-width-bucket-range)
                   (make-numeric-builtin "width_bucket" '(:numeric :numeric :numeric :int4)
                                         :int4 'sql-width-bucket-range)
                   (make-numeric-builtin "numeric_power" '(:numeric :numeric) :numeric 'sql-numeric-power)
                   (make-numeric-builtin "pi" nil :float8 (lambda () pi))
                   (make-float-trig-builtin "cbrt")
                   (make-float-trig-builtin "dcbrt")
                   (make-float-trig-builtin "degrees")
                   (make-float-trig-builtin "radians")
                   (make-float-trig-builtin "sin")
                   (make-float-trig-builtin "cos")
                   (make-float-trig-builtin "tan")
                   (make-float-trig-builtin "cot")
                   (make-float-trig-builtin "asin")
                   (make-float-trig-builtin "acos")
                   (make-float-trig-builtin "atan")
                   (make-float-trig-builtin "atan2" 2)
                   (make-float-trig-builtin "sind")
                   (make-float-trig-builtin "cosd")
                   (make-float-trig-builtin "tand")
                   (make-float-trig-builtin "cotd")
                   (make-float-trig-builtin "asind")
                   (make-float-trig-builtin "acosd")
                   (make-float-trig-builtin "atand")
                   (make-float-trig-builtin "atan2d" 2)
                   (make-float-trig-builtin "sinh")
                   (make-float-trig-builtin "cosh")
                   (make-float-trig-builtin "tanh")
                   (make-float-trig-builtin "asinh")
                   (make-float-trig-builtin "acosh")
                   (make-float-trig-builtin "atanh")
                   (make-numeric-comparison-builtin "numeric_eq" #'zerop)
                   (make-numeric-comparison-builtin "numeric_ne" #'(lambda (order) (not (zerop order))))
                   (make-numeric-comparison-builtin "numeric_gt" #'plusp)
                   (make-numeric-comparison-builtin "numeric_ge" #'(lambda (order) (not (minusp order))))
                   (make-numeric-comparison-builtin "numeric_lt" #'minusp)
                   (make-numeric-comparison-builtin "numeric_le" #'(lambda (order) (not (plusp order))))
                   (make-numeric-builtin "numeric_cmp" '(:numeric :numeric) :int4 'sql-numeric-compare)
                   (make-numeric-builtin "numeric_smaller" '(:numeric :numeric) :numeric 'sql-numeric-smaller)
                   (make-numeric-builtin "numeric_larger" '(:numeric :numeric) :numeric 'sql-numeric-larger)
                   (make-numeric-builtin "numeric_inc" '(:numeric) :numeric 'sql-numeric-increment)
                   (make-numeric-builtin "numeric_uminus" '(:numeric) :numeric 'sql-numeric-negate)
                   (make-numeric-builtin "numeric_uplus" '(:numeric) :numeric 'identity)
                   (make-numeric-arithmetic-builtin "numeric_add" "+")
                   (make-numeric-arithmetic-builtin "numeric_sub" "-")
                   (make-numeric-arithmetic-builtin "numeric_mul" "*")
                   (make-numeric-arithmetic-builtin "numeric_div" "/")
                   (make-numeric-arithmetic-builtin "numeric_mod" "%")
                   (make-numeric-arithmetic-builtin "mod" "%")
                   (make-numeric-builtin "div" '(:numeric :numeric) :numeric 'sql-numeric-div-trunc)
                   (make-numeric-builtin "numeric_div_trunc" '(:numeric :numeric) :numeric 'sql-numeric-div-trunc)
                   (make-numeric-builtin "mod" '(:int2 :int2) :int2 'sql-integer-mod)
                   (make-numeric-builtin "mod" '(:int4 :int4) :int4 'sql-integer-mod)
                   (make-numeric-builtin "mod" '(:int8 :int8) :int8 'sql-integer-mod)
                   (make-gcd-lcm-builtin "gcd" :int4 nil)
                   (make-gcd-lcm-builtin "gcd" :int8 nil)
                   (make-gcd-lcm-builtin "gcd" :numeric nil)
                   (make-gcd-lcm-builtin "lcm" :int4 t)
                   (make-gcd-lcm-builtin "lcm" :int8 t)
                   (make-gcd-lcm-builtin "lcm" :numeric t)
                   (make-numeric-builtin "scale" '(:numeric) :int4 'sql-finite-numeric-scale)
                   (make-numeric-builtin "min_scale" '(:numeric) :int4 'sql-finite-numeric-min-scale)
                   (make-numeric-builtin "trim_scale" '(:numeric) :numeric 'sql-numeric-trim-scale)
                   (make-numeric-builtin "factorial" '(:int8) :numeric 'sql-factorial)
                   (make-scalar-builtin :name "random" :result-type :float8
                                        :volatility :volatile :strict-p t :evaluator 'sql-random-float :implicit-arguments-p :random)
                   (make-scalar-builtin :name "random" :argument-types '(:int4 :int4)
                                        :result-type :int4 :volatility :volatile :strict-p t
                                        :evaluator 'sql-random-integer :implicit-arguments-p :random)
                   (make-scalar-builtin :name "random" :argument-types '(:int8 :int8)
                                        :result-type :int8 :volatility :volatile :strict-p t
                                        :evaluator 'sql-random-integer :implicit-arguments-p :random)
                   (make-scalar-builtin :name "random" :argument-types '(:numeric :numeric)
                                        :result-type :numeric :volatility :volatile :strict-p t
                                        :evaluator 'sql-random-numeric :implicit-arguments-p :random)
                   (make-scalar-builtin :name "setseed" :argument-types '(:float8)
                                        :result-type :void :volatility :volatile :strict-p t
                                        :evaluator 'sql-setseed :implicit-arguments-p :random)
                   (make-scalar-builtin :name "array_length" :argument-types '(:anyarray :int4)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-array-length :implicit-arguments-p t)
                   (make-scalar-builtin :name "array_lower" :argument-types '(:anyarray :int4)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-array-lower :implicit-arguments-p t)
                   (make-scalar-builtin :name "array_upper" :argument-types '(:anyarray :int4)
                                        :result-type :int4 :volatility :immutable :strict-p t
                                        :evaluator 'sql-array-upper :implicit-arguments-p t)
                   (make-scalar-builtin :name "array_to_string" :argument-types '(:anyarray :text)
                                        :result-type :text :volatility :stable :strict-p t
                                        :evaluator 'sql-array-to-string :implicit-arguments-p t)
                   (make-scalar-builtin :name "array_to_string" :argument-types '(:anyarray :text :text)
                                        :result-type :text :volatility :stable
                                        :evaluator 'sql-array-to-string :implicit-arguments-p t)
                   (make-scalar-builtin :name "string_to_array" :argument-types '(:text :text)
                                        :result-type :text-array :volatility :immutable
                                        :evaluator 'sql-string-to-array :implicit-arguments-p t)
                   (make-scalar-builtin :name "string_to_array" :argument-types '(:text :text :text)
                                        :result-type :text-array :volatility :immutable
                                        :evaluator 'sql-string-to-array :implicit-arguments-p t)
                   (make-minmax-builtin "greatest" #'plusp)
                   (make-minmax-builtin "least" #'minusp)
                   (make-json-constructor-builtin "json_build_array" nil :json)
                   (make-json-constructor-builtin "json_build_array" '(:variadic-any) :json)
                   (make-json-constructor-builtin "json_build_object" nil :json)
                   (make-json-constructor-builtin "json_build_object" '(:variadic-any) :json)
                   (make-json-constructor-builtin "jsonb_build_array" nil :jsonb)
                   (make-json-constructor-builtin "jsonb_build_array" '(:variadic-any) :jsonb)
                   (make-json-constructor-builtin "jsonb_build_object" nil :jsonb)
                   (make-json-constructor-builtin "jsonb_build_object" '(:variadic-any) :jsonb)
                   (make-json-conversion-builtin "to_json" '(:anyelement) :json 'sql-typed-to-json)
                   (make-json-conversion-builtin "to_jsonb" '(:anyelement) :jsonb 'sql-typed-to-jsonb)
                   (make-json-conversion-builtin "row_to_json" '(:record) :json 'sql-typed-to-json)
                   (make-json-conversion-builtin "row_to_json" '(:record :bool) :json 'sql-typed-to-json)
                   (make-json-conversion-builtin "array_to_json" '(:anyarray) :json 'sql-typed-to-json)
                   (make-json-conversion-builtin "array_to_json" '(:anyarray :bool) :json 'sql-typed-to-json)
                   (make-scalar-builtin :name "json_typeof" :argument-types '(:json) :result-type :text
                                        :volatility :immutable :strict-p t :evaluator 'sql-json-source-kind)
                   (make-scalar-builtin :name "jsonb_set"
                                        :argument-types '(:jsonb :text-array :jsonb)
                                        :result-type :jsonb :volatility :immutable :strict-p t
                                        :evaluator 'sql-jsonb-set-call :implicit-arguments-p t)
                   (make-scalar-builtin :name "jsonb_set"
                                        :argument-types '(:jsonb :text-array :jsonb :bool)
                                        :result-type :jsonb :volatility :immutable :strict-p t
                                        :evaluator 'sql-jsonb-set-call :implicit-arguments-p t)
                   (make-scalar-builtin :name "jsonb_insert"
                                        :argument-types '(:jsonb :text-array :jsonb)
                                        :result-type :jsonb :volatility :immutable :strict-p t
                                        :evaluator 'sql-jsonb-insert-call :implicit-arguments-p t)
                   (make-scalar-builtin :name "jsonb_insert"
                                        :argument-types '(:jsonb :text-array :jsonb :bool)
                                        :result-type :jsonb :volatility :immutable :strict-p t
                                        :evaluator 'sql-jsonb-insert-call :implicit-arguments-p t)
                   (make-scalar-builtin :name "jsonb_typeof" :argument-types '(:jsonb) :result-type :text
                                        :volatility :immutable :strict-p t :evaluator 'sql-jsonb-kind)
                   (make-scalar-builtin :name "json_array_length" :argument-types '(:json) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-json-source-array-length)
                   (make-scalar-builtin :name "jsonb_array_length" :argument-types '(:jsonb) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-jsonb-array-length)
                   (make-scalar-builtin :name "get_byte" :argument-types '(:bytea :int4) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-get-byte
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "set_byte" :argument-types '(:bytea :int4 :int4) :result-type :bytea
                                        :volatility :immutable :strict-p t :evaluator 'sql-set-byte
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "get_bit" :argument-types '(:bytea :int8) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-bytea-get-bit
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "get_bit" :argument-types '(:bit :int4) :result-type :int4
                                        :volatility :immutable :strict-p t :evaluator 'sql-bit-get-bit
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "set_bit" :argument-types '(:bytea :int8 :int4) :result-type :bytea
                                        :volatility :immutable :strict-p t :evaluator 'sql-bytea-set-bit
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)
                   (make-scalar-builtin :name "set_bit" :argument-types '(:bit :int4 :int4) :result-type :bit
                                        :volatility :immutable :strict-p t :evaluator 'sql-bit-set-bit
                                        :implicit-arguments-p t :defer-decorated-coercion-p nil)))
      (push builtin (gethash (scalar-builtin-name builtin) registry)))
    (dolist (builtin (append (integer-catalog-builtins) (overloaded-math-builtins)))
      (push builtin (gethash (scalar-builtin-name builtin) registry)))
    registry))
