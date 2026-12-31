;;;; Session setting names and entry points shared by startup, transactions and SQL.

(in-package #:pg)

(declaim (ftype function session-finish-transaction-settings session-normalize-synchronous-commit
                session-set-synchronous-commit session-synchronous-commit-value
                session-synchronous-commit-wait-mode session-synchronous-commit-settings-row))

(declaim (ftype function session-synchronous-commit-policy))

(defparameter *session-local-descriptor-names*
  '("work_mem" "temp_file_limit" "enable_indexonlyscan" "enable_partition_pruning" "pg_trgm.similarity_threshold")
  "Settings for which SET LOCAL can use the descriptor's normalizer.")

(defparameter *session-local-setting-names*
  (append '("application_name" "synchronous_commit" "search_path" "timezone")
          *session-local-descriptor-names*))

(declaim (ftype function startup-reload-settings session-apply-startup-options session-extra-setting-p
                session-set-extra-setting session-extra-setting-value session-reset-all-settings
                session-timeout-settings-row))

(declaim (ftype function startup-setting-show-value startup-check-session-setting sql-setting-value))

(defvar *session-setting-reports-suppressed-p* nil)
