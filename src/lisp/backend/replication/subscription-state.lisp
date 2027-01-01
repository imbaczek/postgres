;;;; Common subscriber relation, connection and transaction state.

(in-package #:pg)

(defstruct logical-subscription-options
  (source-host "127.0.0.1") (source-port 5433) (source-database "postgres")
  source-identity (mode :extension) publication filter-signature publication-members actual-slot (binary-bytea-p nil) (binary-copy-p nil)
  (target-host "127.0.0.1") (target-port 5433) (target-database "postgres")
  slot-name (tables '()))

(defstruct (pgoutput-column (:include logical-column)) key-p)

(defstruct pgoutput-relation oid namespace name columns)

(defstruct logical-subscription-runtime
  options target (relations (make-hash-table :test #'eql))
  (validated-relations (make-hash-table :test #'equal))
  source-client publication-monitor publication-check-time current-lsn transaction-open-p source-xid final-lsn transactional-ddl-p)

(defun logical-simple-identifier-p (value)
  (and (stringp value) (plusp (length value))
       (or (alpha-char-p (char value 0)) (char= (char value 0) #\_))
       (every (lambda (char)
                (or (alphanumericp char) (char= char #\_)))
              value)
       (string= value (string-downcase value))))

(defun logical-type-supported-p (type-oid)
  (member (sql-type-from-oid type-oid) +logical-replication-types+))

(defun logical-subscription-binary-profile-p (options)
  (and (eq (logical-subscription-options-mode options) :extension)
       (logical-subscription-options-binary-bytea-p options)
       (logical-subscription-options-binary-copy-p options)))
