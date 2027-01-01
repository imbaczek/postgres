;;;; Coordinate copy attempts and publish progress at the exported snapshot.

(in-package #:pg)

(defun logical-copy-delay-if-configured ()
  (let ((delay (logical-copy-delay-seconds)))
    (when (and delay (plusp delay))
      (format *error-output* "pg-lisp-subscribe: snapshot imported; copy pause ~a seconds~%"
              delay)
      (finish-output *error-output*)
      (sleep delay))))

(defun logical-import-copy-snapshot (source token)
  (pg-client-query source "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
  (handler-case
      (progn
        (pg-client-query
         source (format nil "SET TRANSACTION SNAPSHOT ~a"
                        (logical-sql-literal token)))
        :imported)
    (pg-client-error (condition)
      (if (string= (pg-client-error-sqlstate condition) "22023")
          :expired
          (error condition)))))

(defun logical-persist-copy-ready (options target boundary)
  (let* ((slot (logical-subscription-options-slot-name options))
         (before (lambda () (logical-test-failpoint :before-copy-ready-commit slot boundary)))
         (after (lambda () (logical-test-failpoint :after-copy-ready-commit slot boundary))))
    (if (eq (logical-subscription-options-mode options) :standard)
        (logical-standard-persist-state target options "ready" boundary
                                        :before-commit before :after-commit after)
        (logical-persist-progress target slot boundary "ready" nil
                                  :before-commit before :after-commit after))))

(defun logical-copy-data-and-finish (options target source boundary
                                     &key (validate-schema #'logical-validate-copy-schema) queries)
  "Keep reset/copy/snapshot commit/durable READY ordering shared across modes."
  (let ((slot (logical-subscription-options-slot-name options))
        (*logical-copy-binary-bytea* (logical-subscription-options-binary-copy-p options)))
    (when (eq (logical-subscription-options-mode options) :standard)
      (unless (equal (mapcar #'car queries) (logical-subscription-options-tables options))
        (error "missing standard publication copy queries")))
    (logical-test-failpoint :before-copy-reset slot boundary)
    (logical-reset-target-tables target (logical-subscription-options-tables options))
    (logical-test-failpoint :after-copy-reset slot boundary)
    (if queries
        (loop for (table . query) in queries
              do (logical-copy-source-table source target table validate-schema query))
        (dolist (table (logical-subscription-options-tables options))
          (logical-copy-source-table source target table validate-schema)))
    (pg-client-query source "COMMIT")
    (when *logical-copy-exporter* (pg-client-query *logical-copy-exporter* "COMMIT"))
    (logical-test-failpoint :after-copy-snapshot-transaction-commit slot boundary)
    (logical-persist-copy-ready options target boundary))
  :ready)

(defun logical-copy-from-exported-snapshot (options target boundary token)
  (let ((source (logical-startup-source-client options)))
    (unwind-protect
         (if (eq (logical-import-copy-snapshot source token) :expired)
             :snapshot-expired
             (progn
               (format *error-output*
                       "pg-lisp-subscribe: snapshot imported at ~a~%" boundary)
               (finish-output *error-output*)
               (logical-copy-delay-if-configured)
               (let* ((source-bootstrap
                        (logical-read-replication-bootstrap source))
                      (target-bootstrap
                        (logical-read-replication-bootstrap target)))
                 ;; Validate existing target definitions before pg_dump-style
                 ;; schema creation or any sequence/data mutation.
                 (logical-validate-existing-replication-bootstrap
                  source target source-bootstrap target-bootstrap options)
                 (logical-bootstrap-create-schema target source-bootstrap target-bootstrap)
                 (logical-validate-replication-bootstrap
                  source target source-bootstrap
                  (logical-read-replication-bootstrap target) options))
               (dolist (table (logical-subscription-options-tables options))
                 (logical-validate-copy-schema source target table))
               ;; Sequence values are non-MVCC; apply the boundary capture only
               ;; after every schema and replica-identity check has succeeded.
               (logical-bootstrap-set-sequence-state
                target (logical-read-replication-bootstrap source))
               (logical-copy-data-and-finish options target source boundary)
               :ready))
      (when source (pg-client-close source)))))

(defun logical-copy-or-reseed (options target progress)
  (if (and progress
           (string= (getf progress :state) "copying")
           (getf progress :token)
           (getf progress :lsn))
      (when (eq (logical-copy-from-exported-snapshot
                 options target (getf progress :lsn) (getf progress :token))
                :snapshot-expired)
        (format *error-output*
                "pg-lisp-subscribe: exported snapshot expired; reseeding~%")
        (logical-create-copy-state options target))
      (logical-create-copy-state options target)))

(defun logical-create-copy-state (options target)
  (logical-require-transactional-ddl target)
  (multiple-value-bind (boundary token) (logical-create-source-slot options)
    (let ((slot (logical-subscription-options-slot-name options)))
      (logical-test-failpoint
       :after-source-slot-created-before-copying-progress slot boundary)
      (logical-persist-initial-progress
       target options slot boundary "copying" token)
      (logical-test-failpoint :after-copying-progress-commit slot boundary)
      (logical-copy-from-exported-snapshot options target boundary token))))
