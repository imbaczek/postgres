;;;; Create and recover an owned copy attempt on a standard source.

(in-package #:pg)

(defun logical-standard-copy-snapshot (options target source boundary)
  ;; SOURCE already owns the snapshot installed by CREATE ... SNAPSHOT 'use'.
  ;; Check every filter and schema before reset, then recheck the target
  ;; descriptor when each table starts its copy.
  (let ((queries (logical-standard-validate-publication source options)))
    (dolist (table (logical-subscription-options-tables options))
      (logical-standard-copy-schema source target table))
    (logical-copy-delay-if-configured)
    (logical-copy-data-and-finish options target source boundary
                                  :validate-schema #'logical-standard-copy-schema :queries queries)))

(defun logical-standard-create-copy-state (options target)
  ;; Persist intent BEFORE CREATE, including the random actual slot. A lost
  ;; CREATE response is then distinguishable from an unrelated existing slot.
  (setf (logical-subscription-options-actual-slot options) (logical-standard-new-attempt-slot))
  (logical-standard-persist-state target options "creating" nil)
  (let ((source (logical-startup-replication-client options))
        (slot (logical-subscription-options-slot-name options)))
    (unwind-protect
         (progn
           (logical-test-failpoint :after-standard-slot-intent slot)
           ;; C tablesync.c uses one RR transaction and SNAPSHOT 'use'. The
           ;; permanent slot and all SELECT copies share that exact snapshot.
           (pg-client-query source "BEGIN READ ONLY ISOLATION LEVEL REPEATABLE READ")
           (let* ((row (first (pg-client-query source
                                               (format nil "CREATE_REPLICATION_SLOT ~a LOGICAL pgoutput (SNAPSHOT 'use')"
                                                       (logical-subscription-options-actual-slot options)))))
                  (boundary (and row (aref row 1))))
             (unless (and row (= (length row) 4)
                          (equal (aref row 0) (logical-subscription-options-actual-slot options))
                          (equal (aref row 3) "pgoutput") boundary)
               (error "invalid standard replication slot result"))
             (logical-test-failpoint :after-source-slot-created-before-copying-progress slot boundary)
             (logical-standard-persist-state target options "copying" boundary)
             (logical-test-failpoint :after-copying-progress-commit slot boundary)
             (if (logical-subscription-options-binary-copy-p options)
                 (let* ((snapshot-rows (pg-client-query source "SELECT pg_export_snapshot()"))
                        (snapshot-row (first snapshot-rows))
                        (token (and snapshot-row (= (length snapshot-row) 1) (aref snapshot-row 0)))
                        (copy-source nil))
                   (unless (and (stringp token) (plusp (length token)))
                     (error "source did not export its copy snapshot"))
                   (unwind-protect
                        (progn
                          (sb-sys:without-interrupts
                            (setf copy-source (sb-sys:allow-with-interrupts
                                                (logical-startup-source-client options))))
                          (unless (eq (logical-import-copy-snapshot copy-source token) :imported)
                            (error "exported copy snapshot expired"))
                          (let ((*logical-copy-exporter* source))
                            (logical-standard-copy-snapshot options target copy-source boundary)))
                     (when copy-source (pg-client-close copy-source))))
                 (logical-standard-copy-snapshot options target source boundary))))
      (pg-client-close source))))

(defun logical-standard-resume-copy (options target progress)
  (unless (and (member (getf progress :state) '("creating" "copying") :test #'equal)
               (logical-standard-attempt-slot-p (getf progress :actual-slot)))
    (error "only an owned incomplete standard copy can be reseeded"))
  (setf (logical-subscription-options-actual-slot options) (getf progress :actual-slot))
  ;; Keep old intent until DROP is acknowledged or absence is observed. On a
  ;; lost DROP response the next retry inspects that same name again.
  (logical-standard-retire-attempt options)
  (logical-standard-create-copy-state options target))
