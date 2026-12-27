;;;; partmaint-auto.lisp -- bounded automatic RANGE maintenance.
(in-package #:pg)

(defconstant +partition-auto-turn-ms+ 5000)
(defconstant +partition-auto-poll-seconds+ 1)

(defconstant +partition-auto-idle-seconds+ 60)

(defstruct partition-auto-entry
  basis
  cell
  (next-at 0)
  (last-attempt-at 0)
  (failures 0)
  pause-reason
  blocked-action
  last-phase
  last-attempted-phase
  last-error
  last-success-at
  (work 0))

(defvar *partition-auto-lock* (sb-thread:make-mutex :name "partition automation"))
(defvar *partition-auto-entries* (make-hash-table :test #'equal))
(defvar *partition-auto-source-id* nil)

(defun partition-auto-key (database parent)
  (list (database-oid database) (pg-class-oid parent)))

(defun partition-auto-ready-p (source-id)
  (and *catalog* *wal-ready* (not *wal-poisoned*)
       (not (recovery-in-progress-p))
       (not (shutdown-in-progress-p))
       (equal source-id (startup-current-source-incarnation))))

(defun partition-auto-basis (policy descriptor source-id)
  (list source-id
        (partition-maintenance-policy-revision policy)
        (partition-descriptor-generation descriptor)))

(defun partition-auto-policy-clock (policy timestamp)
  "Interpret bigint keys as whole Unix seconds; temporal keys use UTC microseconds."
  (if (eq (partition-maintenance-policy-key-type policy) :int8)
      (+ 946684800 (floor timestamp 1000000))
      timestamp))

(defun partition-auto-grid-cell (policy clock)
  "Use the same anchored cell as planning without constructing its target rows."
  (partition-maintenance-index
   (partition-maintenance-policy-key-type policy)
   (partition-maintenance-policy-origin policy)
   (partition-maintenance-policy-stride-kind policy)
   (partition-maintenance-policy-stride policy)
   clock))

(defun partition-auto-refresh-entry (entry policy descriptor source-id clock now)
  "Keep retries across clock cells; a structural change clears their stale basis."
  (let ((basis (partition-auto-basis policy descriptor source-id)))
    (unless (equal basis (partition-auto-entry-basis entry))
      (when (or (plusp (partition-auto-entry-failures entry))
                (> (partition-auto-entry-next-at entry)
                   (+ now (partition-auto-delay +partition-auto-poll-seconds+))))
        (setf (partition-auto-entry-next-at entry) 0))
      (setf (partition-auto-entry-basis entry) basis
            (partition-auto-entry-failures entry) 0
            (partition-auto-entry-pause-reason entry) nil
            (partition-auto-entry-blocked-action entry) nil
            (partition-auto-entry-last-error entry) nil))
    (let ((cell (partition-auto-grid-cell policy clock)))
      (unless (eql cell (partition-auto-entry-cell entry))
        (setf (partition-auto-entry-cell entry) cell)
        (when (equal (partition-auto-entry-pause-reason entry) "plan")
          (setf (partition-auto-entry-pause-reason entry) nil
                (partition-auto-entry-blocked-action entry) nil
                (partition-auto-entry-failures entry) 0
                (partition-auto-entry-last-error entry) nil
                (partition-auto-entry-next-at entry) 0))
        (when (and (zerop (partition-auto-entry-failures entry))
                   (> (partition-auto-entry-next-at entry)
                      (+ now (partition-auto-delay +partition-auto-poll-seconds+))))
          (setf (partition-auto-entry-next-at entry)
                (+ now (partition-auto-delay +partition-auto-poll-seconds+))))))
    basis))

(defun partition-auto-phase (database parent policy clock previous
                             &optional committed-p)
  "Classify one current UTC grid cell and retain its exact candidate action."
  (let ((create (find-if
                 (lambda (row) (not (string= (aref row 3) "present")))
                 (partition-maintenance-policy-plan
                  parent policy clock database committed-p)))
        (retain (and (partition-maintenance-policy-retention-count policy)
                     (first (partition-retention-targets
                             (pg-class-partitioning parent) policy clock 1)))))
    (values (cond ((and create retain)
                   (if (eq previous :create) :retention :create))
                  (create :create)
                  (retain :retention))
            create retain)))

(defparameter +partition-auto-status-fields+
  '(("parent_oid" :oid)
    ("policy_revision" :int8)
    ("descriptor_generation" :int8)
    ("key_type" :text)
    ("origin" :text)
    ("stride_kind" :text)
    ("stride" :text)
    ("horizon" :int4)
    ("retention_count" :int4)
    ("retention_action" :text)
    ("automatic" :bool)
    ("enabled" :bool)
    ("next_action" :text)
    ("next_lower" :text)
    ("next_upper" :text)
    ("last_success_at" :timestamptz)
    ("last_error" :text)
    ("retry_count" :int4)
    ("next_retry_at" :timestamptz)
    ("work_performed" :int8)
    ("pending_analyze" :int4)
    ("queue_status" :text)
    ("last_completed_phase" :text)
    ("failed_action" :text)
    ("failed_lower" :text)
    ("failed_upper" :text)))

(defun partition-auto-bound-text (value type)
  "Render sentinel bounds without passing them through a datum formatter."
  (case value
    (:minvalue "MINVALUE")
    (:maxvalue "MAXVALUE")
    (otherwise (value->text value type))))

(defun partition-auto-action-details (policy phase row bound)
  "Render the selected catalog action before its admission can change."
  (let ((type (partition-maintenance-policy-key-type policy)))
    (case phase
      (:create
       (list (aref row 3)
             (partition-auto-bound-text (aref row 0) type)
             (partition-auto-bound-text (aref row 1) type)
             (aref row 2) (aref row 4)))
      (:retention
       (list (string-downcase
              (symbol-name (partition-maintenance-policy-retention-action policy)))
             (partition-auto-bound-text (partition-bound-lower bound) type)
             (partition-auto-bound-text (partition-bound-upper bound) type))))))

(defun partition-auto-next-action (database parent policy clock entry basis-current-p)
  "Report the selected or paused action and its exact bounds."
  (when (and basis-current-p entry
             (partition-auto-entry-pause-reason entry)
             (partition-auto-entry-blocked-action entry))
    (let ((blocked (partition-auto-entry-blocked-action entry)))
      (return-from partition-auto-next-action
        (values (first blocked) (second blocked) (third blocked)))))
  (handler-case-noninterrupt
   (multiple-value-bind (phase row bound)
       (partition-auto-phase database parent policy clock
                             (and entry (partition-auto-entry-last-attempted-phase entry)) t)
     (let ((details (partition-auto-action-details policy phase row bound)))
       (values (first details) (second details) (third details))))
   (condition (values "plan" nil nil (princ-to-string condition)))))

(defun partition-auto-pending-analyze-count (database parent)
  "Count durable statistics requests on attached leaves from the captured descriptor."
  (loop for bound across (partition-descriptor-ranges (pg-class-partitioning parent))
        count (pg-class-partition-autoanalyze-pending-p
               (partition-member-table bound database))))

(defun partition-auto-analyze-ready-p (database parent)
  "Distinguish a queued P15 request from one blocked by autovacuum settings."
  (and (autovacuum-enabled-p)
       (loop for bound across (partition-descriptor-ranges (pg-class-partitioning parent))
               thereis (forced-autoanalyze-target-p
                        (partition-member-table bound database)))))

(defun partition-auto-status-row (database parent policy entry now clock basis-current-p)
  "Combine one committed policy snapshot with the current scheduler observation."
  (multiple-value-bind (action lower upper plan-error)
      (partition-auto-next-action database parent policy clock entry basis-current-p)
    (let* ((ready (partition-auto-ready-p (startup-current-source-incarnation)))
           (pending (partition-auto-pending-analyze-count database parent))
           (failed (and (null plan-error) basis-current-p entry
                        (partition-auto-entry-blocked-action entry)))
           (phase (and entry (partition-auto-entry-last-phase entry)))
           (next (and basis-current-p entry
                      (partition-auto-entry-next-at entry)))
           (retry (and basis-current-p entry
                       (null (partition-auto-entry-pause-reason entry))
                       (plusp (partition-auto-entry-failures entry))
                       next (> next now)))
           (state (cond (plan-error "invalid")
                        ((not (partition-maintenance-policy-enabled-p policy)) "disabled")
                        ((not (partition-maintenance-policy-automatic-p policy)) "manual")
                        ((not ready) "standby")
                        ((and basis-current-p entry
                              (equal (partition-auto-entry-pause-reason entry) "plan"))
                         "invalid")
                        ((and basis-current-p entry
                              (partition-auto-entry-pause-reason entry)) "paused")
                        (retry "backoff")
                        ((plusp pending)
                         (if (partition-auto-analyze-ready-p database parent)
                             "analyze" "analyze_blocked"))
                        (action "ready")
                        (t "idle"))))
      (vector (pg-class-oid parent)
              (partition-maintenance-policy-revision policy)
              (partition-descriptor-generation (pg-class-partitioning parent))
              (string-downcase (symbol-name (partition-maintenance-policy-key-type policy)))
              (value->text (partition-maintenance-policy-origin policy)
                           (partition-maintenance-policy-key-type policy))
              (string-downcase (symbol-name (partition-maintenance-policy-stride-kind policy)))
              (princ-to-string (partition-maintenance-policy-stride policy))
              (partition-maintenance-policy-horizon policy)
              (or (partition-maintenance-policy-retention-count policy) +null+)
              (if (partition-maintenance-policy-retention-action policy)
                  (string-downcase
                   (symbol-name (partition-maintenance-policy-retention-action policy)))
                  +null+)
              (partition-maintenance-policy-automatic-p policy)
              (partition-maintenance-policy-enabled-p policy)
              (or action +null+) (or lower +null+) (or upper +null+)
              (or (and entry (partition-auto-entry-last-success-at entry)) +null+)
              (or plan-error (and basis-current-p entry
                                  (partition-auto-entry-last-error entry)) +null+)
              (if (and basis-current-p entry)
                  (partition-auto-entry-failures entry) 0)
              (if retry
                  (+ (postgres-current-timestamp)
                     (ceiling (* (- next now) 1000000)
                              internal-time-units-per-second))
                  +null+)
              (if entry (partition-auto-entry-work entry) 0)
              pending
              state
              (if phase (string-downcase (symbol-name phase)) +null+)
              (if plan-error "plan" (or (first failed) +null+))
              (or (second failed) +null+)
              (or (third failed) +null+)))))

(defun make-partition-auto-status-iterator (parent-oid)
  "Show committed policy and live queue state; an empty runtime state replans after restart."
  (when (eq parent-oid +null+)
    (return-from make-partition-auto-status-iterator
      (make-status-record-iterator +partition-auto-status-fields+ nil)))
  (let ((row (with-catalog-read-lock
               (let* ((database (current-database))
                      (parent (loop for table being the hash-values of
                                                                    (database-tables database)
                                    when (eql (pg-class-oid table) parent-oid)
                                      return table))
                      (policy (and parent
                                   (pg-class-partition-maintenance-policy parent))))
                 (unless (and policy (pg-class-partitioning parent))
                   (ereport "55000" "partition maintenance policy is not configured"))
                 (let* ((now (get-internal-real-time))
                        (clock (partition-auto-policy-clock
                                policy (postgres-current-timestamp)))
                        (key (partition-auto-key database parent))
                        (basis (partition-auto-basis
                                policy (pg-class-partitioning parent)
                                (startup-current-source-incarnation))))
                   (sb-thread:with-mutex (*partition-auto-lock*)
                     (let* ((entry (gethash key *partition-auto-entries*))
                            (source-entry
                              (and entry
                                   (equal (first basis)
                                          (first (partition-auto-entry-basis entry)))
                                   entry)))
                       (partition-auto-status-row
                        database parent policy source-entry now clock
                        (and source-entry
                             (equal basis (partition-auto-entry-basis source-entry)))))))))))
    (make-status-record-iterator +partition-auto-status-fields+ (list row))))

(defun partition-auto-delay (seconds)
  (* seconds internal-time-units-per-second))

(defun partition-auto-conflict-sqlstate (condition)
  "Only persistent catalog conflicts pause the parent and need a fresh conflict lookup."
  (when (typep condition 'pg-error)
    (let ((state (pg-error-sqlstate condition)))
      (when (member state '("42P07" "42P17" "55000") :test #'string=) state))))

(defun partition-auto-failure-candidate (phase candidate conflict)
  "Use the attempted operation and captured interval, even if a name conflict
disappeared before admission. Only a duplicate-name error needs an occupant
lookup. Do that after abort and before taking the scheduler mutex."
  (cond ((or (not candidate) (eq phase :retention)) candidate)
        ((equal conflict "42P07")
         (let* ((name (fourth candidate))
                (occupant (handler-case-noninterrupt
                           (with-catalog-read-lock
                             (partition-maintenance-name-occupant name (current-database) t))
                           (condition nil))))
           (list "name_conflict" (second candidate) (third candidate) name occupant)))
        (t (list (if (equal conflict "42P17") "overlap" "create")
                 (second candidate) (third candidate)))))

(defun partition-auto-record (source-id key phase count &optional condition candidate)
  "Track attempted phases for fairness and completed phases for operator history."
  (let* ((conflict (partition-auto-conflict-sqlstate condition))
         (failed (when condition
                   (partition-auto-failure-candidate phase candidate conflict))))
    (sb-thread:with-mutex (*partition-auto-lock*)
      (when (equal source-id *partition-auto-source-id*)
        (let ((entry (gethash key *partition-auto-entries*))
              (now (get-internal-real-time)))
          (when entry
            (setf (partition-auto-entry-last-attempt-at entry) now
                  (partition-auto-entry-last-attempted-phase entry) phase)
            (if condition
                (let ((failures (1+ (partition-auto-entry-failures entry))))
                  (setf (partition-auto-entry-failures entry) failures
                        (partition-auto-entry-pause-reason entry) conflict
                        (partition-auto-entry-blocked-action entry) failed
                        (partition-auto-entry-last-error entry) (princ-to-string condition)
                        (partition-auto-entry-next-at entry)
                        (if conflict 0
                            (+ now (partition-auto-delay
                                    (min 60 (ash 1 (min failures 6))))))))
                (progn
                  (setf (partition-auto-entry-failures entry) 0
                        (partition-auto-entry-pause-reason entry) nil
                        (partition-auto-entry-blocked-action entry) nil
                        (partition-auto-entry-last-error entry) nil
                        (partition-auto-entry-next-at entry)
                        (if (plusp count) now
                            (+ now (partition-auto-delay +partition-auto-poll-seconds+))))
                  (when (plusp count)
                    (setf (partition-auto-entry-last-phase entry) phase
                          (partition-auto-entry-last-success-at entry)
                          (postgres-current-timestamp)
                          (partition-auto-entry-work entry)
                          (+ (partition-auto-entry-work entry) count))))))))))
  (values))

(defun partition-auto-current-policy (parent basis)
  "Return the matching policy under catalog protection, or NIL for a stale delivery."
  (let ((policy (and parent (pg-class-partition-maintenance-policy parent))))
    (and policy
         (partition-maintenance-policy-enabled-p policy)
         (partition-maintenance-policy-automatic-p policy)
         (= (partition-maintenance-policy-revision policy) (second basis))
         (= (partition-descriptor-generation (pg-class-partitioning parent)) (third basis))
         policy)))

(defun execute-partition-auto-action (parent-oid key-type clock phase source-id basis stop-p)
  "Return a committed action count, or NIL for stale work. Unlike a manual
AS OF, the scheduler clock can cross a policy boundary during admission.
Check it under the DDL gates and again before committing any staged change."
  (let (policy)
    (labels ((same-cell-p ()
               (= (partition-auto-grid-cell policy clock)
                  (partition-auto-grid-cell
                   policy (partition-auto-policy-clock policy (postgres-current-timestamp)))))
             (admit (parent)
               (setf policy (partition-auto-current-policy parent basis))
               (unless (and policy (same-cell-p))
                 (return-from execute-partition-auto-action nil))))
      (unwind-protect
           (let ((count (with-statement-snapshot (snapshot #'statement-start)
                          (ecase phase
                            (:create
                             (run-partition-maintenance parent-oid clock 1 key-type #'admit))
                            (:retention
                             (nth-value 1 (run-partition-retention
                                           parent-oid clock 1 key-type #'admit)))))))
             (check-for-interrupts)
             (when (and (not (funcall stop-p)) (partition-auto-ready-p source-id)
                        (same-cell-p))
               (when (plusp count)
                 (commit-transaction)
                 (wal-test-pause :after-partition-auto-commit))
               count))
        (unless (eq (backend-state *backend*) :idle)
          (abort-transaction))))))

(defun run-partition-auto-job (parent-oid key-type clock phase source-id key basis candidate stop-p)
  "Record each outcome after the dedicated backend has released its DDL gates."
  (unless (and (not (funcall stop-p)) (partition-auto-ready-p source-id)
               (with-catalog-read-lock
                 (partition-auto-current-policy (find-table-by-oid parent-oid) basis)))
    (return-from run-partition-auto-job :stale))
  (wal-test-pause :before-partition-auto-action)
  (setf (backend-statement-deadline *backend*)
        (+ (get-internal-real-time)
           (ceiling (* +partition-auto-turn-ms+ internal-time-units-per-second) 1000)))
  (unwind-protect
       (handler-case
           (let ((count (execute-partition-auto-action
                         parent-oid key-type clock phase source-id basis stop-p)))
             (unless count (return-from run-partition-auto-job :stale))
             (partition-auto-record source-id key phase count)
             (when (plusp count) (request-maintenance-follow-up))
             :completed)
         (error (condition)
           (partition-auto-record source-id key phase 0 condition candidate)
           (when (or (fatal-error-p condition)
                     (and (typep condition 'pg-error)
                          (string= "57014" (pg-error-sqlstate condition))))
             (error condition))
           :failed))
    (clear-statement-timeout)))

(defun partition-auto-clear-resolved-name-pause (entry database)
  "Release a name pause when its recorded occupant changes or disappears."
  (when (equal (partition-auto-entry-pause-reason entry) "42P07")
    (let ((blocked (partition-auto-entry-blocked-action entry)))
      (unless (and blocked (fifth blocked)
                   (eql (fifth blocked)
                        (partition-maintenance-name-occupant
                         (fourth blocked) database t)))
        (setf (partition-auto-entry-pause-reason entry) nil
              (partition-auto-entry-blocked-action entry) nil
              (partition-auto-entry-failures entry) 0
              (partition-auto-entry-last-error entry) nil
              (partition-auto-entry-next-at entry) 0)))))

(defun next-partition-auto-job ()
  "Select the oldest ready managed parent for one P14 scheduler turn."
  (let* ((source-id (startup-current-source-incarnation))
         (now (get-internal-real-time))
         (clock (postgres-current-timestamp))
         (live (make-hash-table :test #'equal))
         (best nil)
         (best-at nil))
    (when (partition-auto-ready-p source-id)
      (with-catalog-read-lock
        (sb-thread:with-mutex (*partition-auto-lock*)
          (unless (equal source-id *partition-auto-source-id*)
            (clrhash *partition-auto-entries*)
            (setf *partition-auto-source-id* source-id))
          (maphash
           (lambda (name database)
             (declare (ignore name))
             (maphash
              (lambda (table-name parent)
                (declare (ignore table-name))
                (let ((policy (pg-class-partition-maintenance-policy parent)))
                  (when policy
                    (let ((key (partition-auto-key database parent)))
                      (when (gethash key *partition-auto-entries*)
                        (setf (gethash key live) t))))
                  (when (and policy
                             (partition-maintenance-policy-enabled-p policy)
                             (partition-maintenance-policy-automatic-p policy)
                             (member (partition-maintenance-policy-key-type policy)
                                     '(:int8 :timestamp :timestamptz)))
                    (let* ((as-of (partition-auto-policy-clock policy clock))
                           (key (partition-auto-key database parent))
                           (entry (or (gethash key *partition-auto-entries*)
                                      (setf (gethash key *partition-auto-entries*)
                                            (make-partition-auto-entry)))))
                      (setf (gethash key live) t)
                      (handler-case-noninterrupt
                       (let ((basis (partition-auto-refresh-entry
                                     entry policy (pg-class-partitioning parent)
                                     source-id as-of now)))
                         (partition-auto-clear-resolved-name-pause entry database)
                         (when (and (null (partition-auto-entry-pause-reason entry))
                                    (<= (partition-auto-entry-next-at entry) now))
                           (multiple-value-bind (phase row bound)
                               (partition-auto-phase
                                database parent policy as-of
                                (partition-auto-entry-last-attempted-phase entry))
                             (if phase
                                 (when (or (null best-at)
                                           (< (partition-auto-entry-last-attempt-at entry)
                                              best-at))
                                   (setf best (list database parent as-of phase
                                                    source-id key basis
                                                    (partition-auto-action-details
                                                     policy phase row bound))
                                         best-at
                                         (partition-auto-entry-last-attempt-at entry)))
                                 (setf (partition-auto-entry-last-attempt-at entry) now
                                       (partition-auto-entry-next-at entry)
                                       (+ now (partition-auto-delay
                                               +partition-auto-idle-seconds+)))))))
                       (condition
                        (setf (partition-auto-entry-last-attempt-at entry) now
                              (partition-auto-entry-failures entry)
                              (1+ (partition-auto-entry-failures entry))
                              (partition-auto-entry-pause-reason entry) "plan"
                              (partition-auto-entry-blocked-action entry)
                              (list "plan" nil nil)
                              (partition-auto-entry-last-error entry)
                              (princ-to-string condition)
                              (partition-auto-entry-next-at entry) 0)))))))
              (database-tables database)))
           (catalog-databases *catalog*))
          (maphash (lambda (key entry)
                     (declare (ignore entry))
                     (unless (gethash key live)
                       (remhash key *partition-auto-entries*)))
                   *partition-auto-entries*)))
      (when best
        (destructuring-bind (database parent as-of phase source key basis candidate) best
          (values database parent nil (pg-class-heap-generation parent)
                  (lambda (stop-p)
                    (run-partition-auto-job
                     (pg-class-oid parent)
                     (partition-maintenance-policy-key-type
                      (pg-class-partition-maintenance-policy parent))
                     as-of phase source key basis candidate stop-p))))))))

(register-maintenance-job-source :partition-maintenance #'next-partition-auto-job)
