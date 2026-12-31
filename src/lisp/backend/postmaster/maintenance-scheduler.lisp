;;;; Run mandatory vacuums first and share remaining turns across maintenance sources.

(in-package #:pg)

(defstruct maintenance-scheduler
  thread
  (wake (sb-thread:make-semaphore))
  stop-requested-p)

(defvar *maintenance-scheduler* nil)
(defvar *maintenance-scheduler-closed-p* nil)
(defvar *maintenance-scheduler-lock* (sb-thread:make-mutex :name "maintenance scheduler"))

(defun maintenance-scheduler-stop-p (scheduler)
  (or (shutdown-in-progress-p)
      (sb-thread:with-mutex (*maintenance-scheduler-lock*)
        (maintenance-scheduler-stop-requested-p scheduler))))

(defvar *maintenance-job-sources* nil
  "Ordered names and relation-job selectors sharing the primary maintenance worker.")

(defun register-maintenance-job-source (name selector)
  "Register a bounded selector returning DATABASE, TABLE, NODE, the captured
PG-CLASS-HEAP-GENERATION, and a job function. NODE is NIL only for a
storage-free RANGE parent.
A NIL database means no ready job. The job function receives a stop predicate
and must recheck the captured incarnation under its own operation-specific gates."
  (check-type name (and symbol (not null)))
  (check-type selector function)
  (when (eq name :autovacuum)
    (error "autovacuum is a reserved maintenance job source"))
  (sb-thread:with-mutex (*maintenance-scheduler-lock*)
    (setf *maintenance-job-sources*
          (append (remove name *maintenance-job-sources* :key #'car :test #'eq)
                  (list (cons name selector))))
    (when *maintenance-scheduler*
      (sb-thread:signal-semaphore (maintenance-scheduler-wake *maintenance-scheduler*))))
  name)

(defun unregister-maintenance-job-source (name)
  "Prevent subsequent polls. A pass that already captured the source may finish."
  (sb-thread:with-mutex (*maintenance-scheduler-lock*)
    (setf *maintenance-job-sources*
          (remove name *maintenance-job-sources* :key #'car :test #'eq)))
  (values))

(defun invoke-maintenance-source (name function)
  "Contain a failed turn without masking fatal server errors.
A selector returns a database or NIL, so :FAILED always consumes the turn."
  (handler-case-nonfatal (funcall function)
                         (condition
                          ;; A phase's private backend may have already unwound.
                          (when *wal-poisoned* (error condition))
                          (format *error-output* "~&maintenance job ~a: ~a~%" name condition)
                          :failed)))

(defun maintenance-target-current-p (database table node generation)
  (with-write-lock
    (maintenance-target-current-under-lock-p database table node generation)))

(defun dispatch-autovacuum-job (job retry-after stop-requested-p &optional (selection :autovacuum))
  (when (and job (not (funcall stop-requested-p)))
    (invoke-maintenance-source
     :autovacuum
     (lambda () (perform-automatic-maintenance job retry-after stop-requested-p selection)))
    t))

(defun next-autoanalyze-job ()
  "Select one eligible user heap. Prefer the least recently attempted group,
then its highest score. Delay retries even when admission or sampling fails."
  (when (autovacuum-enabled-p)
    (let* ((now (get-internal-real-time))
           (earliest now) (best 0) database table candidate)
      (with-catalog-read-lock
        (sb-thread:with-mutex (*maintenance-counters-lock*)
          (loop for db being the hash-values of (catalog-databases *catalog*)
                do (loop for relation being the hash-values of (database-tables db)
                         for node = (pg-class-relfilenode relation)
                         for entry = (and node
                                          (or (gethash node *maintenance-counters*)
                                              (and (forced-autoanalyze-target-p relation)
                                                   (ensure-maintenance-counters-under-lock node))))
                         for retry = (and entry (maintenance-counters-analyze-retry-at entry))
                         for score = (and retry (<= retry earliest)
                                          (or (autoanalyze-score relation entry)
                                              (and (forced-autoanalyze-target-p relation)
                                                   1.0d0)))
                         when (and score (or (< retry earliest) (> score best)))
                           do (setf database db table relation candidate entry
                                    earliest retry best score)))
          (when candidate
            (setf (maintenance-counters-analyze-retry-at candidate)
                  (+ now +maintenance-retry-delay+))
            (let* ((node (pg-class-relfilenode table))
                   (key (autovacuum-job-key database table node :heap))
                   (job (list database table node key)))
              (values database table node (fourth key)
                      (lambda (stop-p)
                        (perform-automatic-maintenance
                         job *maintenance-vacuum-retry-after* stop-p
                         :autoanalyze))))))))))

(register-maintenance-job-source :autoanalyze #'next-autoanalyze-job)

(defun dispatch-registered-maintenance-job (source stop-p)
  "Revalidate a selected heap or storage-free RANGE parent before dispatch.
The job must recheck its policy and catalog basis under its own gates."
  (multiple-value-bind (database table node generation job)
      (invoke-maintenance-source
       (car source)
       (lambda ()
         (multiple-value-bind (database table node generation job) (funcall (cdr source))
           (when database
             (check-type database database)
             (check-type table pg-class)
             (check-type node (or null integer))
             (when (null node)
               (unless (and (pg-class-partitioning table)
                            (null (pg-class-relfilenode table)))
                 (error "storage-free maintenance target must be a RANGE parent")))
             (check-type job function)
             (check-type generation (integer 0)))
           (values database table node generation job))))
    (or (eq database :failed)
        (when (and database (not (funcall stop-p))
                   (maintenance-target-current-p database table node generation)
                   (not (funcall stop-p)))
          (call-with-maintenance-backend
           database (string-downcase (symbol-name (car source)))
           (lambda () (invoke-maintenance-source (car source) (lambda () (funcall job stop-p)))))
          t))))

(defun next-mandatory-vacuum-job (next-xid oldest retry-after now attempted
                                  &optional (max-age +autovacuum-freeze-max-age+) local-deadline)
  "Try each ready overdue heap once before reopening the round.
At the round boundary let ordinary sources take one dispatch pass."
  (let ((job (when (or (and oldest (> (- next-xid oldest) max-age))
                       (and local-deadline (> next-xid local-deadline)))
               (mandatory-vacuum-candidate next-xid retry-after now max-age attempted))))
    (if job
        (setf (gethash (fourth job) attempted) t)
        (clrhash attempted))
    job))

(defun maintenance-dispatch-pass (retry-after stop-p survey last-source mandatory-attempted)
  (unless (funcall stop-p)
    (let ((*maintenance-vacuum-retry-after* retry-after)
          (now (get-internal-real-time))
          (next-xid (next-full-xid))
          (oldest *catalog-oldest-relfrozenxid*))
      (maphash (lambda (key deadline)
                 (when (<= deadline now) (remhash key retry-after)))
               retry-after)
      (when (dispatch-autovacuum-job
             (next-mandatory-vacuum-job next-xid oldest retry-after now mandatory-attempted
                                        (installed-autovacuum-freeze-max-age)
                                        *catalog-earliest-table-freeze-deadline*)
             retry-after stop-p :mandatory)
        (return-from maintenance-dispatch-pass last-source))
      (let* ((enabled-p (autovacuum-enabled-p))
             (registered (sb-thread:with-mutex (*maintenance-scheduler-lock*)
                           *maintenance-job-sources*))
             (sources (cons (cons :autovacuum nil) registered))
             (tail (cdr (member last-source sources :key #'car :test #'eq)))
             (ordered (append tail (ldiff sources tail))))
        (when enabled-p (run-maintenance-survey-slice survey))
        (or (loop for source in ordered
                  until (funcall stop-p)
                  when (if (cdr source)
                           (dispatch-registered-maintenance-job source stop-p)
                           (dispatch-autovacuum-job
                            (ordinary-vacuum-candidate retry-after now enabled-p) retry-after stop-p))
                    return (car source))
            last-source)))))

(defun maintenance-scheduler-main (scheduler)
  (let ((retry-after (make-hash-table :test #'equal))
        (survey (make-maintenance-survey))
        (mandatory-attempted (make-hash-table :test #'equal))
        (last-source nil))
    (flet ((stop-p () (maintenance-scheduler-stop-p scheduler)))
      (loop for *maintenance-poll-delay* = 1
            until (stop-p)
            do (unless (recovery-in-progress-p)
                 (handler-case-nonfatal
                  (call-with-live-operation
                   (lambda ()
                     (setf last-source
                           (maintenance-dispatch-pass retry-after #'stop-p survey last-source
                                                      mandatory-attempted)))
                   nil)
                  (condition
                   ;; A job's backend can already have unwound here.
                   (when *wal-poisoned* (error condition))
                   (format *error-output* "~&maintenance scheduler pass failed: ~a~%" condition))))
               (sb-thread:wait-on-semaphore (maintenance-scheduler-wake scheduler)
                                            :timeout *maintenance-poll-delay*)))))

(defun start-maintenance-scheduler ()
  "Start the single maintenance worker independently of extension worker capacity."
  (unless (shutdown-in-progress-p)
    (sb-thread:with-mutex (*maintenance-scheduler-lock*)
      (unless *maintenance-scheduler-closed-p*
        (or *maintenance-scheduler*
            (let ((scheduler (make-maintenance-scheduler)))
              (sb-sys:without-interrupts
                (setf (maintenance-scheduler-thread scheduler)
                      (sb-thread:make-thread
                       (lambda ()
                         (handler-case (maintenance-scheduler-main scheduler)
                           (error (condition)
                             (format *error-output* "~&maintenance scheduler stopped: ~a~%" condition))))
                       :name "maintenance scheduler")
                      *maintenance-scheduler* scheduler))))))))

(defun stop-maintenance-scheduler ()
  "Wake and join the scheduler outside live admission before storage shutdown."
  (when (plusp *live-operation-depth*)
    (error "maintenance scheduler shutdown requires no operation admission"))
  (let ((scheduler
          (sb-thread:with-mutex (*maintenance-scheduler-lock*)
            (setf *maintenance-scheduler-closed-p* t)
            (when *maintenance-scheduler*
              (setf (maintenance-scheduler-stop-requested-p *maintenance-scheduler*) t)
              (sb-thread:signal-semaphore (maintenance-scheduler-wake *maintenance-scheduler*))
              *maintenance-scheduler*))))
    (when scheduler
      (let ((timeout (list :timeout)))
        (when (eq timeout (sb-thread:join-thread (maintenance-scheduler-thread scheduler)
                                                 :timeout 5 :default timeout))
          (error "maintenance scheduler did not stop before storage shutdown")))))
  (values))
