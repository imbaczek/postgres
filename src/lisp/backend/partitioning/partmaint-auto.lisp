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
  last-phase
  last-error
  last-success-at
  (work 0)
  pending-analyze)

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
  (let ((basis (partition-auto-basis policy descriptor source-id))
        (cell (partition-auto-grid-cell policy clock)))
    (unless (equal basis (partition-auto-entry-basis entry))
      (when (or (plusp (partition-auto-entry-failures entry))
                (> (partition-auto-entry-next-at entry)
                   (+ now (partition-auto-delay +partition-auto-poll-seconds+))))
        (setf (partition-auto-entry-next-at entry) 0))
      (setf (partition-auto-entry-basis entry) basis
            (partition-auto-entry-failures entry) 0
            (partition-auto-entry-last-error entry) nil))
    (unless (eql cell (partition-auto-entry-cell entry))
      (setf (partition-auto-entry-cell entry) cell)
      (when (and (zerop (partition-auto-entry-failures entry))
                 (> (partition-auto-entry-next-at entry)
                    (+ now (partition-auto-delay +partition-auto-poll-seconds+))))
        (setf (partition-auto-entry-next-at entry)
              (+ now (partition-auto-delay +partition-auto-poll-seconds+)))))
    basis))

(defun partition-auto-phase (database parent policy clock previous)
  "Classify one current UTC grid cell without starting a catalog transaction."
  (let ((create (some (lambda (row) (not (string= (aref row 3) "present")))
                      (partition-maintenance-policy-plan parent policy clock database)))
        (retain (and (partition-maintenance-policy-retention-count policy)
                     (partition-retention-targets
                      (pg-class-partitioning parent) policy clock 1))))
    (cond ((and create retain)
           (if (eq previous :create) :retention :create))
          (create :create)
          (retain :retention))))

(defun partition-auto-delay (seconds)
  (* seconds internal-time-units-per-second))

(defun partition-auto-record (source-id key phase count &optional condition)
  "Record a completed turn only if it still belongs to the writable source."
  (sb-thread:with-mutex (*partition-auto-lock*)
    (when (equal source-id *partition-auto-source-id*)
      (let ((entry (gethash key *partition-auto-entries*))
            (now (get-internal-real-time)))
        (when entry
          (setf (partition-auto-entry-last-phase entry) phase
                (partition-auto-entry-last-attempt-at entry) now)
          (if condition
              (let* ((failures (min 6 (1+ (partition-auto-entry-failures entry))))
                     (conflict (and (typep condition 'pg-error)
                                    (member (pg-error-sqlstate condition)
                                            '("42P07" "42P17" "2BP01" "55000")
                                            :test #'string=))))
                (setf (partition-auto-entry-failures entry) failures
                      (partition-auto-entry-last-error entry) (princ-to-string condition)
                      (partition-auto-entry-next-at entry)
                      (+ now (partition-auto-delay
                              (if conflict 60 (min 60 (ash 1 failures)))))))
              (setf (partition-auto-entry-failures entry) 0
                    (partition-auto-entry-last-error entry) nil
                    (partition-auto-entry-last-success-at entry) (postgres-current-timestamp)
                    (partition-auto-entry-work entry)
                    (+ (partition-auto-entry-work entry) count)
                    (partition-auto-entry-next-at entry)
                    (+ now (partition-auto-delay +partition-auto-poll-seconds+)))))))))

(defun partition-auto-current-policy-p (parent-oid basis)
  (with-catalog-read-lock
    (let* ((parent (find-table-by-oid parent-oid))
           (policy (and parent (pg-class-partition-maintenance-policy parent))))
      (and policy
           (partition-maintenance-policy-enabled-p policy)
           (partition-maintenance-policy-automatic-p policy)
           (= (partition-maintenance-policy-revision policy) (second basis))
           (= (partition-descriptor-generation (pg-class-partitioning parent))
              (third basis))))))

(defun partition-auto-deliver-analyze (source-id key created)
  "Keep committed leaves in the scheduler entry until P15 accepts each request."
  (sb-thread:with-mutex (*partition-auto-lock*)
    (when (equal source-id *partition-auto-source-id*)
      (let ((entry (gethash key *partition-auto-entries*)))
        (when entry
          (dolist (oid created)
            (pushnew oid (partition-auto-entry-pending-analyze entry)))))))
  (loop
    for oid = (sb-thread:with-mutex (*partition-auto-lock*)
                (let ((entry (gethash key *partition-auto-entries*)))
                  (and entry (first (partition-auto-entry-pending-analyze entry)))))
    while oid
    do (request-forced-autoanalyze oid)
       (sb-thread:with-mutex (*partition-auto-lock*)
         (let ((entry (gethash key *partition-auto-entries*)))
           (when entry
             (setf (partition-auto-entry-pending-analyze entry)
                   (remove oid (partition-auto-entry-pending-analyze entry)
                           :test #'eql))))))
  (values))

(defun run-partition-auto-job (parent-oid key-type clock phase source-id key basis stop-p)
  "Run one action in the dedicated backend; a later pass replans after commit."
  (unless (and (not (funcall stop-p)) (partition-auto-ready-p source-id)
               (or (eq phase :analyze)
                   (partition-auto-current-policy-p parent-oid basis)))
    (return-from run-partition-auto-job :stale))
  (unless (eq phase :analyze)
    (wal-test-pause :before-partition-auto-action))
  (setf (backend-statement-deadline *backend*)
        (+ (get-internal-real-time)
           (ceiling (* +partition-auto-turn-ms+ internal-time-units-per-second) 1000)))
  (unwind-protect
       (handler-case
           (if (eq phase :analyze)
               (progn
                 (partition-auto-deliver-analyze source-id key nil)
                 (partition-auto-record source-id key phase 0)
                 :completed)
               (multiple-value-bind (count created)
                   (ecase phase
                     (:create
                      (run-partition-maintenance parent-oid clock 1 key-type
                                                 (second basis)))
                     (:retention
                      (values (nth-value 1
                                         (run-partition-retention
                                          parent-oid clock 1 key-type (second basis)))
                              nil)))
                 (check-for-interrupts)
                 (unless (and (not (funcall stop-p)) (partition-auto-ready-p source-id))
                   (abort-transaction)
                   (return-from run-partition-auto-job :stale))
                 (if (plusp count)
                     (commit-transaction)
                     (abort-transaction))
                 (partition-auto-deliver-analyze source-id key created)
                 (partition-auto-record source-id key phase count)
                 :completed))
         (error (condition)
           (unless (eq (backend-state *backend*) :idle)
             (ignore-errors (abort-transaction)))
           (partition-auto-record source-id key phase 0 condition)
           (when (or (fatal-error-p condition)
                     (and (typep condition 'pg-error)
                          (string= "57014" (pg-error-sqlstate condition))))
             (error condition))
           :failed))
    (clear-statement-timeout)))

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
                  (when (and policy
                             (member (partition-maintenance-policy-key-type policy)
                                     '(:int8 :timestamp :timestamptz)))
                    (let* ((as-of (partition-auto-policy-clock policy clock))
                           (key (partition-auto-key database parent))
                           (prior (gethash key *partition-auto-entries*))
                           (pending (and prior
                                         (partition-auto-entry-pending-analyze prior))))
                      (when (or pending
                                (and (partition-maintenance-policy-enabled-p policy)
                                     (partition-maintenance-policy-automatic-p policy)))
                        (let ((entry (or prior
                                         (setf (gethash key *partition-auto-entries*)
                                               (make-partition-auto-entry)))))
                          (setf (gethash key live) t)
                          (handler-case-noninterrupt
                           (let ((basis (if pending
                                            (partition-auto-entry-basis entry)
                                            (partition-auto-refresh-entry
                                             entry policy (pg-class-partitioning parent)
                                             source-id as-of now))))
                             (when (<= (partition-auto-entry-next-at entry) now)
                               (let ((phase (if pending
                                                :analyze
                                                (partition-auto-phase
                                                 database parent policy as-of
                                                 (partition-auto-entry-last-phase entry)))))
                                 (if phase
                                     (when (or (null best-at)
                                               (< (partition-auto-entry-last-attempt-at entry)
                                                  best-at))
                                       (setf best (list database parent as-of phase
                                                        source-id key basis)
                                             best-at
                                             (partition-auto-entry-last-attempt-at entry)))
                                     (setf (partition-auto-entry-last-attempt-at entry) now
                                           (partition-auto-entry-next-at entry)
                                           (+ now (partition-auto-delay
                                                   +partition-auto-idle-seconds+)))))))
                           (condition
                            (setf (partition-auto-entry-last-error entry)
                                  (princ-to-string condition)
                                  (partition-auto-entry-next-at entry)
                                  (+ now (partition-auto-delay 60)))))))))))
              (database-tables database)))
           (catalog-databases *catalog*))
          (maphash (lambda (key entry)
                     (declare (ignore entry))
                     (unless (gethash key live)
                       (remhash key *partition-auto-entries*)))
                   *partition-auto-entries*)))
      (when best
        (destructuring-bind (database parent as-of phase source key basis) best
          (values database parent nil (pg-class-heap-generation parent)
                  (lambda (stop-p)
                    (run-partition-auto-job
                     (pg-class-oid parent)
                     (partition-maintenance-policy-key-type
                      (pg-class-partition-maintenance-policy parent))
                     as-of phase source key basis stop-p))))))))

(register-maintenance-job-source :partition-maintenance #'next-partition-auto-job)
