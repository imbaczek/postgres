;;;; Open subscriber connections and manage target transactions.

(in-package #:pg)

(defun logical-target-query (client query)
  (pg-client-query client query))

(defun logical-target-transaction
    (client function &key before-commit after-commit)
  (logical-target-query client "BEGIN")
  (handler-case
      (multiple-value-prog1
          (funcall function)
        (when before-commit (funcall before-commit))
        (logical-target-query client "COMMIT")
        (when after-commit (funcall after-commit)))
    (error (condition)
      (ignore-errors (logical-target-query client "ROLLBACK"))
      (error condition))))

(defun logical-assert-one-row-affected (tag operation)
  (let* ((separator (and tag (position #\Space tag :from-end t)))
         (count (and separator (ignore-errors
                                (parse-integer tag :start (1+ separator))))))
    (unless (eql count 1)
      (error "logical ~a expected one target row, got ~a" operation (or tag "no command tag")))))

(defparameter +logical-replication-format-options+
  "-c DateStyle=ISO,MDY -c IntervalStyle=postgres -c extra_float_digits=3 -c TimeZone=UTC -c bytea_output=hex")

(defun logical-source-format-options (options)
  "Keep standard copy expressions on the built-in operators used by pgoutput.
The standard queries qualify public tables explicitly. Native catalog replay
also issues unqualified queries, so it retains the normal source path."
  (if (eq (logical-subscription-options-mode options) :standard)
      (concatenate 'string +logical-replication-format-options+ " -c search_path=pg_catalog")
      +logical-replication-format-options+))

(defun logical-startup-replication-client (options)
  (pg-client-connect
   (logical-subscription-options-source-host options)
   (logical-subscription-options-source-port options)
   (logical-subscription-options-source-database options)
   :replication-p t :application-name "pg-lisp-subscribe"
   :options (logical-source-format-options options)))

(defun logical-startup-source-client (options)
  (pg-client-connect
   (logical-subscription-options-source-host options)
   (logical-subscription-options-source-port options)
   (logical-subscription-options-source-database options)
   :application-name "pg-lisp-subscribe-copy"
   :options (logical-source-format-options options)))

(defun logical-read-source-identity (options)
  "Preflight publisher identity and slot eligibility before reseed can change either side."
  (with-pg-client (source (logical-startup-source-client options))
    (let* ((rows (pg-client-query
                  source
                  "SELECT pg_catalog.pg_lisp_cluster_identity(), pg_catalog.pg_lisp_transactional_ddl_supported()"))
           (row (first rows)))
      (unless (and row (stringp (aref row 0)) (plusp (length (aref row 0))))
        (error "publisher returned no durable cluster identity"))
      ;; Discover an unsupported publisher before reseeding can drop its slot.
      (unless (and (= (length row) 2) (equal (aref row 1) "t"))
        (error "publisher does not support transactional DDL"))
      (let ((existing (pg-client-query
                       source
                       (format nil "SELECT slot_type, plugin FROM pg_replication_slots WHERE slot_name = ~a"
                               (logical-sql-literal
                                (logical-subscription-options-slot-name options))))))
        (when (and existing
                   (or (not (equal (aref (first existing) 0) "logical"))
                       (not (equal (aref (first existing) 1) "pg_lisp_transactional"))))
          (error "source slot is not a replaceable native copy slot")))
      (aref row 0))))

(defun logical-startup-target-client (options)
  (pg-client-connect
   (logical-subscription-options-target-host options)
   (logical-subscription-options-target-port options)
   (logical-subscription-options-target-database options)
   :application-name "pg-lisp-subscribe-apply"
   :options (concatenate 'string +logical-replication-format-options+
                         " -c synchronous_commit=local")))

(defun logical-require-transactional-ddl (target)
  "Check the target before replacing a source slot or starting its stream."
  (let ((rows (pg-client-query target "SELECT pg_catalog.pg_lisp_transactional_ddl_supported()")))
    (unless (and (= (length rows) 1) (equal (aref (first rows) 0) "t"))
      (error "target cannot apply transactional DDL"))))

(defun logical-create-source-slot (options)
  (let ((slot (logical-subscription-options-slot-name options)))
    (with-pg-client (client (logical-startup-replication-client options))
      (let* ((binary (logical-subscription-binary-profile-p options))
             (command (format nil "CREATE_REPLICATION_SLOT ~a LOGICAL pg_lisp_transactional (snapshot 'export'~a, replace_pending 'true')"
                              slot (if binary ", binary_bytea 'true'" "")))
             (row (first (pg-client-query client command))))
        (unless (and row (= (length row) 4)
                     (equal (aref row 3) "pg_lisp_transactional")
                     (equal (aref row 0) slot))
          (error "source returned an invalid replication slot result"))
        (values (aref row 1) (aref row 2))))))

(defun logical-copy-delay-seconds ()
  (let ((milliseconds (sb-ext:posix-getenv "PG_LISP_SUBSCRIBE_COPY_DELAY_MS")))
    (when milliseconds
      (let ((value (ignore-errors (parse-integer milliseconds))))
        (unless (and value (<= 0 value 60000))
          (error "PG_LISP_SUBSCRIBE_COPY_DELAY_MS must be 0..60000"))
        (/ value 1000.0)))))
