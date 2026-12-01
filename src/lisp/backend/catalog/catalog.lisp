;;;; catalog.lisp -- Catalog structures, identity, and shared catalog state.

(in-package #:pg)

(defstruct pg-column
  name
  type              ; :int4 | :int8 | :varchar
  typmod            ; n+4 for varchar(n), else -1
  attnum
  notnull
  default-sequence-name
  default-expression
  default-sql
  storage
  (missing-value +null+)
  dropped-p)

(defun pg-column-effective-storage (column)
  "Return COLUMN's explicit storage policy or its type default."
  (or (pg-column-storage column) (sql-type-storage-code (pg-column-type column))))

;; Optional metadata owned by one pg-class, modeling the TOAST table and its
;; index identities (as in catalog/toasting.c).  This scaffold does not create
;; relations or implement external-value storage; the OIDs and relfilenodes are
;; distinct identities, and relfrozenxid belongs to the TOAST heap.

(defstruct pg-toast
  oid relfilenode index-oid index-relfilenode relfrozenxid)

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
  validated-p)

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
  (sequence-dependencies nil :read-only t))

(defstruct pg-class
  oid
  name
  relfilenode
  (relfrozenxid +first-normal-xid+)
  columns           ; simple-vector of pg-column, attnum order
  indexes           ; list of index OIDs
  checks
  foreign-keys
  toast
  view-definition
  statistics)       ; derived ANALYZE estimates; raw samples remain transient

(defstruct pg-index
  oid
  name
  relfilenode
  table-oid
  columns           ; ordinary keys as attnums
  expression-keys   ; ordered attnums and analyzed scalar expressions
  predicate
  referenced-columns
  unique-p
  primary-p
  constraint-p      ; a table constraint depends on this index
  nulls-not-distinct-p
  (ready-p t)                  ; maintained by writers
  (live-p t)                   ; false in the durable dead phase before unlink
  (logical-visible-p t)         ; present in logical bootstrap and DDL contracts
  valid-p)           ; false for legacy indexes that may be incomplete

(defstruct pg-column-statistics
  null-fraction
  distinct-count
  most-common-values
  histogram-bounds)

(defstruct pg-table-statistics
  row-count
  sample-count
  average-tuple-bytes
  columns)

(defstruct pg-sequence
  oid name increment start-value min-value max-value last-value called-p)

(defstruct pg-publication
  oid name all-tables-p tables sequences generation
  (publish-actions '(:insert :update :delete :truncate)))

(defun pg-index-constraint-owned-p (index)
  "Return whether a table constraint depends on INDEX.

Older catalogs have no CONSTRAINT field, but did persist PRIMARY."
  (or (pg-index-constraint-p index)
      (pg-index-primary-p index)))

(defstruct pg-routine
  "Persistent callable descriptor. Argument types participate in identity."
  oid schema name argument-types argument-names argument-defaults result-type result-fields language source owner
  (generation 0) (volatility :volatile) strict-p returns-set-p)

(defstruct database
  name
  oid
  (tables (make-hash-table :test #'equal))
  (indexes (make-hash-table :test #'equal))
  (sequences (make-hash-table :test #'equal))
  (routines (make-hash-table :test #'equal))
  (publications (make-hash-table :test #'equal))
  (applied-logical-event-ids (make-hash-table :test #'equal)))

(defun new-catalog-cluster-identity ()
  (with-open-file (entropy #p"/dev/urandom" :element-type '(unsigned-byte 8))
    (with-output-to-string (identity)
      (format identity "~36r-" (get-universal-time))
      (dotimes (i 16)
        (format identity "~2,'0X" (read-byte entropy))))))

(defstruct (pg-role (:print-function print-pg-role))
  oid name login-p superuser-p replication-p verifier function-grants native-rewind-p)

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

;;; ---- serialization ----
