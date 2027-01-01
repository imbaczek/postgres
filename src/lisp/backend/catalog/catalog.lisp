;;;; catalog.lisp -- Catalog structures, identity, and shared catalog state.

(in-package #:pg)

(defstruct pg-toast
  "Separate heap and index identities for one relation's TOAST storage.
RELFROZENXID belongs to the TOAST heap."
  oid relfilenode index-oid index-relfilenode relfrozenxid vacuum-page-estimate)

(defstruct pg-foreign-key
  oid name
  columns
  referenced-table-oid
  referenced-index-oid
  referenced-columns
  (update-action :no-action)
  (delete-action :no-action)
  (match-type :simple)
  deferrable-p
  initially-deferred-p
  validated-p
  ;; Referenced DELETE/UPDATE, then referencing INSERT/UPDATE.
  trigger-oids)

(defstruct sql-relation-name schema name)

(defstruct sql-derived-relation query)

(defstruct view-relation-reference
  "A relation OID and the qualifier visible when the view was defined."
  (oid nil :read-only t)
  (name nil :read-only t)
  (attributes nil :read-only t))

(defstruct pg-view-definition
  "Definition-time query bindings and their dependency identities.
The owning PG-CLASS stores the output descriptor in attnum order."
  (query nil :read-only t)
  (source nil :read-only t)
  (owner "postgres" :read-only t)
  (dependencies nil :read-only t)
  (attribute-dependencies nil :read-only t)
  (routine-dependencies nil :read-only t)
  (sequence-dependencies nil :read-only t))

(defstruct partition-bound
  "One leaf's half-open interval. Only MINVALUE and MAXVALUE are unbounded.
A name speeds up catalog lookup. The child OID proves the name still refers
to the same table. ATTNUM is the parent's key. CHILD-SLOTS, when needed,
maps parent attributes to leaf positions. Both sides of the link are
immutable once staged."
  (parent-oid nil :read-only t)
  (attnum nil :read-only t)
  (oid nil :read-only t)
  (name nil :read-only t)
  (lower nil :read-only t)
  (upper nil :read-only t)
  (child-slots nil :read-only t))

(defstruct (partition-descriptor (:constructor %make-partition-descriptor))
  "One generation of a RANGE parent's routing table. RANGES contains
nonoverlapping bounds in ascending order. Publish a new vector for DDL
so a retained plan never sees part of a change."
  (parent-oid nil :read-only t)
  (attnum nil :read-only t)
  (type nil :read-only t)
  (generation nil :read-only t)
  (ranges #() :type simple-vector :read-only t))

(defstruct partition-maintenance-policy
  "Durable RANGE parent policy. All boundaries derive from the original anchor."
  (parent-oid nil :read-only t)
  (key-type nil :read-only t)
  (origin nil :read-only t)
  (stride-kind nil :read-only t)
  (stride nil :read-only t)
  (horizon nil :read-only t)
  (retention-count nil :read-only t)
  (retention-action nil :read-only t)
  (automatic-p nil :read-only t)
  (enabled-p t :read-only t)
  (revision 1 :read-only t))

(defconstant +partition-automation-min-fixed-stride+ 60000000)

(defconstant +partition-automation-min-int8-stride+ 60)

(defun automatic-partition-stride-supported-p (key-type kind amount)
  "Bound automatic work to at most one new cell per minute in its key units."
  (case key-type
    (:int8 (and (eq kind :fixed)
                (>= amount +partition-automation-min-int8-stride+)))
    ((:timestamp :timestamptz)
     (or (eq kind :months)
         (and (eq kind :fixed)
              (>= amount +partition-automation-min-fixed-stride+))))))

(defconstant +bootstrap-role-oid+ 10)

(defstruct pg-class
  oid
  (owner +bootstrap-role-oid+)
  acl               ; immutable explicit ACL, NIL uses the owner's default
  row-type-oid
  row-array-type-oid
  row-array-name
  name
  relfilenode
  (heap-generation 0)
  (relfrozenxid +first-normal-xid+)
  columns           ; simple-vector of pg-column, attnum order
  indexes           ; list of index OIDs
  checks
  foreign-keys
  toast
  view-definition
  partitioning      ; storage-free RANGE parent
  partition-maintenance-policy
  (partition-autoanalyze-pending-p nil) ; survives a crash after automatic leaf creation
  (partition-has-children-hint nil) ; relhassubclass survives last DETACH until ANALYZE
  partition-bound   ; membership constraint of one ordinary heap
  autovacuum-options
  (definition-revision 0)
  vacuum-page-estimate  ; (relfilenode unfrozen-fraction frozen-pages visible-pages pages [reltuples])
  statistics)       ; derived ANALYZE estimates; raw samples remain transient

(defstruct pg-index
  oid
  name
  relfilenode
  table-oid
  partitioned-p
  (partition-has-children-hint nil) ; index-specific relhassubclass history
  parent-index-oid
  (method :btree)
  opclass           ; single-column lossy class OID, B-tree defaults follow key types
  pages-per-range   ; explicit BRIN option, NIL selects the method default
  columns           ; ordinary comparison keys as attnums
  include-columns   ; non-key heap attnums, including repeated positions
  leaf-format       ; NIL, :key-v1 or :tuple-v1
  expression-keys   ; ordered attnums and analyzed scalar expressions
  key-collations    ; optional per-key overrides, NIL entries inherit from the key
  key-names         ; definition-time names of index attributes
  predicate
  referenced-columns
  unique-p
  primary-p
  constraint-p      ; a table constraint depends on this index
  constraint-oid
  nulls-not-distinct-p
  (ready-p t)                  ; maintained by writers
  (live-p t)                   ; false in the durable dead phase before unlink
  (logical-visible-p t)         ; present in logical bootstrap and DDL contracts
  valid-p)           ; false for legacy indexes that may be incomplete

(defstruct pg-column-statistics
  null-fraction
  distinct-count
  most-common-values
  histogram-bounds
  correlation
  page-extrema
  gin-token-frequencies)

(defstruct pg-table-statistics
  row-count
  sample-count
  average-tuple-bytes
  columns)

(defun current-vacuum-page-estimate (relation)
  "Use only the page counts measured on the current heap."
  (multiple-value-bind (node estimate)
      (etypecase relation
        (pg-class (values (pg-class-relfilenode relation) (pg-class-vacuum-page-estimate relation)))
        (pg-toast (values (pg-toast-relfilenode relation) (pg-toast-vacuum-page-estimate relation))))
    (when (eql (first estimate) node) estimate)))

(defun pg-class-reltuples (relation)
  "Return the last VACUUM or ANALYZE row estimate and its page count.
VACUUM records a sixth field without replacing column statistics. ANALYZE
replaces both estimates and stores the row count in its statistics object.
Older catalog entries may have a row count without a page count."
  (let ((current (current-vacuum-page-estimate relation))
        (statistics (and (pg-class-p relation) (pg-class-statistics relation))))
    (values (or (sixth current) (and statistics (pg-table-statistics-row-count statistics)))
            (fifth current))))

(defstruct pg-sequence
  oid name increment start-value min-value max-value last-value called-p
  (definition-revision 0))

(defparameter +sequence-relation-columns+
  (vector (make-pg-column :attnum 1 :name "last_value" :type :int8 :notnull t)
          (make-pg-column :attnum 2 :name "log_cnt" :type :int8 :notnull t)
          (make-pg-column :attnum 3 :name "is_called" :type :bool :notnull t))
  "Read-only tuple descriptor for pg_attribute and COPY column resolution.")

(defstruct pg-publication
  oid name all-tables-p tables sequences generation
  (publish-actions '(:insert :update :delete :truncate)))

(defstruct pg-sql-routine-body
  "Immutable SQL-standard body with catalog identities resolved at definition time."
  (syntax nil :read-only t)
  (relation-dependencies nil :read-only t)
  (attribute-dependencies nil :read-only t)
  (routine-dependencies nil :read-only t)
  (sequence-dependencies nil :read-only t))

(defstruct pg-routine
  "Persistent callable descriptor. Argument types participate in identity."
  oid schema name argument-types argument-names argument-defaults result-type result-fields language source owner
  (generation 0) (volatility :volatile) (parallel :unsafe) strict-p returns-set-p sql-body description cost rows leakproof-p procedure-p
  ;; Optional declaration-order modes for procedures with OUT or INOUT slots.
  parameter-modes result-row-type-oid)

(defun pg-routine-variadic-element-type (routine)
  "Return the element type of a stored routine's final variadic input."
  (when (member :variadic (pg-routine-parameter-modes routine))
    (sql-array-element-type (car (last (pg-routine-argument-types routine))))))

(defun pg-routine-declared-outputs-p (routine)
  "Whether declaration-order modes include OUT or INOUT parameters."
  (some (lambda (mode) (member mode '(:out :inout)))
        (pg-routine-parameter-modes routine)))

(defun procedure-parameter-declarations (routine)
  "Return declaration-order names, types, modes and defaults for a procedure."
  (let ((types (pg-routine-argument-types routine))
        (names (pg-routine-argument-names routine))
        (defaults (pg-routine-argument-defaults routine))
        (outputs (pg-routine-result-fields routine)))
    (loop for mode in (or (pg-routine-parameter-modes routine)
                          (make-list (length types) :initial-element :in))
          collect (if (eq mode :out)
                      (destructuring-bind (name type) (pop outputs)
                        (list name type mode nil))
                      (prog1 (list (pop names) (pop types) mode (pop defaults))
                        (when (eq mode :inout) (pop outputs)))))))

(defun pg-routine-effective-cost (routine)
  (or (pg-routine-cost routine) 100.0f0))

(defun pg-routine-effective-rows (routine)
  (if (pg-routine-returns-set-p routine) (or (pg-routine-rows routine) 1000.0f0) 0.0f0))

(defun clamp-routine-row-estimate (rows)
  "Apply C's planner row bounds and rounding to a routine catalog estimate."
  (if (sb-ext:float-infinity-p rows) (round 1.0d100) (max 1 (round rows))))

(defstruct sql-aclitem grantee grantor privileges grant-options)

(defstruct database
  name
  oid
  ;; Internal workers are not registered connections. Protect their claim
  ;; with the catalog mutex and never serialize it.
  (maintenance-users 0 :type fixnum)
  (tables (make-hash-table :test #'equal))
  (indexes (make-hash-table :test #'equal))
  (sequences (make-hash-table :test #'equal))
  (routines (make-hash-table :test #'equal))
  routine-oid-index
  routine-name-index
  (publications (make-hash-table :test #'equal))
  (language-acls (make-hash-table :test #'eql))
  ;; Native procedures keep their bootstrap descriptors and stable OIDs.
  (native-routine-namespaces (make-hash-table :test #'eql))
  (applied-logical-event-ids (make-hash-table :test #'equal)))

(defun database-template-p (database)
  "Only the two initdb templates can serve as protected templates."
  (member (database-oid database) '(1 4)))

(defun database-allow-connections-p (database)
  ;; template0 is the immutable clean source.
  (not (eql 4 (database-oid database))))

(defun database-empty-p (database)
  "A fresh database may replace only a source with no database-local state.
Check the persistent maps in DATABASE-TO-SEXP, ignoring derived lookup caches."
  (flet ((empty (map) (zerop (hash-table-count map))))
    (and (empty (database-tables database))
         (empty (database-indexes database))
         (empty (database-sequences database))
         (empty (database-routines database))
         (empty (database-publications database))
         (empty (database-language-acls database))
         (empty (database-native-routine-namespaces database))
         (empty (database-applied-logical-event-ids database)))))

(defun index-database-routines (database)
  "Derive lookup indexes from the routine map before publishing it."
  (let ((routines (database-routines database))
        (oids (make-hash-table))
        (names (make-hash-table :test #'equal)))
    (maphash (lambda (signature routine)
               (setf (gethash (pg-routine-oid routine) oids) routine)
               (push (cons signature routine) (gethash (pg-routine-name routine) names)))
             routines)
    (maphash (lambda (name entries)
               (setf (gethash name names) (nreverse entries)))
             names)
    (setf (database-routine-oid-index database) oids
          (database-routine-name-index database) (cons routines names))))

(defun new-catalog-cluster-identity ()
  (with-open-file (entropy #p"/dev/urandom" :element-type '(unsigned-byte 8))
    (with-output-to-string (identity)
      (format identity "~36r-" (get-universal-time))
      (dotimes (i 16)
        (format identity "~2,'0X" (read-byte entropy))))))

(defstruct (pg-role (:print-function print-pg-role))
  oid name login-p superuser-p replication-p verifier function-grants native-rewind-p memberships (inherit-p t))

(defun print-pg-role (role stream depth)
  (declare (ignore depth))
  (print-unreadable-object (role stream :type t)
    (format stream "~s" (pg-role-name role))))

(defstruct catalog
  (cluster-identity (new-catalog-cluster-identity))
  (next-oid +first-normal-object-id+)
  (databases (make-hash-table :test #'equal))
  (roles (make-hash-table :test #'equal)))

(defvar *catalog* nil)

(defun catalog-system-identifier (&optional (catalog *catalog*))
  "Stable protocol systemid: FNV-1a-64 of the durable UTF8 cluster identity.
The projection is part of the protocol contract; preserve its constants and
the original private cluster identity when loading or migrating catalogs."
  (let ((hash #xCBF29CE484222325))
    (loop for octet across (string->bytes (catalog-cluster-identity catalog))
          do (setf hash (logand #xFFFFFFFFFFFFFFFF
                                (* (logxor hash octet) #x100000001B3))))
    hash))

(defun check-primary-catalog-identity (catalog metadata)
  (when (and metadata
             (/= (catalog-system-identifier catalog) (getf metadata :system-id)))
    (error "primary control and catalog system identifiers differ")))

(defvar *catalog-mutex* (sb-thread:make-mutex :name "pg catalog mutex"))
(defvar *catalog-oldest-relfrozenxid* nil)
;; Incremented only after a catalog image has been durably committed.
(defvar *catalog-durable-generation* 0)
(defvar *catalog-save-error-after-durable-p* nil)
(defvar *logical-event-apply-id* nil)

(defvar *logical-source-schema-precondition* nil)

(defvar *logical-event-schema-contract* nil)

(defvar *catalog-logical-event-publication-p* nil)

(declaim (ftype function logical-validate-schema-contract-under-write-lock))

(defvar *logical-event-apply-lock*
  (sb-thread:make-mutex :name "logical event apply mutex"))
(declaim (ftype function logical-sequence-state-event))
