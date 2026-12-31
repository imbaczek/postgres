;;;; Initialize and retire execution owners, including savepoint rollback.

(in-package #:pg)

(defun invalidate-extended-dml-execution (execution)
  (setf (extended-dml-execution-failed-p execution) t
        (extended-dml-execution-observation execution) nil
        (extended-dml-execution-prepared execution) nil
        (extended-dml-execution-targets execution) nil
        (extended-dml-execution-iterator execution) nil
        (extended-dml-execution-store execution) nil
        (extended-dml-execution-spool execution) nil)
  (values))

(defun close-extended-select-execution (portal failed-p discard-observation-p)
  (let ((execution (extended-select-execution-for portal)))
    (when execution
      (when failed-p (setf (extended-select-execution-failed-p execution) t))
      (multiple-value-bind (closed failures)
          (close-query-execution-owner (extended-select-execution-owner execution))
        (unless closed (return-from close-extended-select-execution (values nil failures))))
      (finish-statement-observation
       (extended-select-execution-observation execution)
       (if (or discard-observation-p (extended-select-execution-failed-p execution))
           :failed :success))
      (setf (extended-select-execution-observation execution) nil
            (extended-select-execution-plan execution) nil
            (extended-select-execution-targets execution) nil
            (extended-select-execution-terminal-rescan execution) nil
            (extended-select-execution-iterator execution) nil)
      (unless failed-p
        (setf (extended-portal-execution portal) nil))))
  t)

(defun extended-close-portal (portal &optional failed-p discard-observation-p)
  ;; Failed cleanup keeps its owner reachable for retry. After cleanup, a
  ;; failed portal retains its execution marker to reject resumption. Normal
  ;; close clears the execution slot.
  (setf (extended-portal-show-rows portal) nil
        (extended-portal-explain-output portal) nil)
  (let ((owner (extended-portal-hold-owner portal)))
    (when owner
      (multiple-value-bind (closed failures) (close-query-execution-owner owner)
        (unless closed (return-from extended-close-portal (values nil failures))))
      (setf (extended-portal-hold-owner portal) nil
            (extended-portal-hold-targets portal) nil
            (extended-portal-scroll-spool portal) nil)))
  (let ((owner (extended-portal-fetch-owner portal)))
    (when owner
      (when failed-p (setf (extended-portal-fetch-failed-p portal) t))
      (multiple-value-bind (closed failures) (close-query-execution-owner owner)
        (unless closed (return-from extended-close-portal (values nil failures))))
      (setf (extended-portal-fetch-owner portal) nil
            (extended-portal-fetch-iterator portal) nil
            (extended-portal-fetch-targets portal) nil)))
  (multiple-value-bind (closed failures)
      (close-extended-select-execution portal failed-p discard-observation-p)
    (unless closed (return-from extended-close-portal (values nil failures))))
  (let ((execution (extended-dml-execution-for portal)))
    (when execution
      (when failed-p (setf (extended-dml-execution-failed-p execution) t))
      (multiple-value-bind (closed failures)
          (close-query-execution-owner (extended-dml-execution-owner execution))
        (unless closed (return-from extended-close-portal (values nil failures))))
      (invalidate-extended-dml-execution execution)
      (unless failed-p
        (setf (extended-portal-execution portal) nil))))
  t)

(defun extended-drop-portal (state name)
  (let ((portal (gethash name (extended-query-state-portals state))))
    (when portal
      (remhash name (extended-query-state-portals state))
      (unless (extended-close-portal portal)
        (ereport "58030" "portal cleanup remains incomplete"))))
  (values))

(defun restore-savepoint-portals (checkpoint)
  (when *extended-query-state*
    (let* ((portals (extended-query-state-portals *extended-query-state*))
           (discard
             (loop for name being the hash-keys of portals using (hash-value portal)
                   unless (member portal checkpoint :test #'eq) collect name)))
      (dolist (name discard)
        (let ((portal (gethash name portals)))
          (unless (extended-close-portal portal nil t)
            (ereport "58030" "portal cleanup remains incomplete"))
          (remhash name portals))))))

(defun make-extended-portal-execution-owner (portal &key suppress-datum-origins defer-temp-p)
  "Capture the portal's parameters and result settings in its owner."
  (let ((*query-parameter-types* (extended-statement-types (extended-portal-statement portal)))
        (*query-parameter-values* (extended-portal-values portal))
        (*select-result-formats* (extended-portal-result-formats portal))
        (*select-expected-result-columns* (extended-portal-result-columns portal))
        (*select-suppress-description* t)
        (*datum-origin-capture* (unless suppress-datum-origins *datum-origin-capture*)))
    (make-query-execution-owner :defer-temp-p defer-temp-p)))

(defmacro with-extended-portal-initialization ((portal execution) &body body)
  "Attach the execution before acquisition so cleanup can retire a partial Bind."
  (let ((actual-portal (gensym "PORTAL-"))
        (complete (gensym "COMPLETE-")))
    `(let ((,actual-portal ,portal)
           (,complete nil))
       (unwind-protect
            (progn
              (setf (extended-portal-execution ,actual-portal) ,execution)
              (multiple-value-prog1 (progn ,@body)
                (setf ,complete t)))
         (unless ,complete (extended-close-portal ,actual-portal))))))

(defun extended-portal-retainable-owner (portal)
  "Return a live owner whose portal can survive unrelated subtransaction failure."
  (or (let ((select (extended-select-execution-for portal)))
        (when (and select (not (extended-select-execution-failed-p select)))
          (extended-select-execution-owner select)))
      (let ((dml (extended-dml-execution-for portal)))
        (when (and dml (not (extended-dml-execution-failed-p dml)))
          (extended-dml-execution-owner dml)))
      (unless (extended-portal-fetch-failed-p portal)
        (extended-portal-fetch-owner portal))))

(defun extended-clear-portals-for-backend (backend &key discard-observations-p retain-pending-hold-p)
  (when backend
    (let* ((state (or (backend-extended-query-state backend)
                      (and (eq backend *backend*) *extended-query-state*)))
           (portals (when state
                      (loop for portal being the hash-values of
                                                             (extended-query-state-portals state) collect portal)))
           (checkpoint (and *preserve-failed-extended-portals*
                            (first (backend-savepoints backend))))
           (retained
             (loop for portal in portals
                   when (or (and (eq backend *backend*) (eq portal *preserved-procedural-wire-portal*))
                            (extended-portal-held-p portal)
                            (and retain-pending-hold-p (extended-portal-hold-owner portal))
                            (and checkpoint
                                 (member portal (backend-savepoint-portal-checkpoint checkpoint) :test #'eq)
                                 (or (extended-portal-show-rows portal)
                                     (extended-portal-explain-output portal)
                                     (extended-portal-retainable-owner portal))))
                     collect portal))
           (owners
             (loop for portal in retained
                   for owner = (or (extended-portal-hold-owner portal)
                                   (extended-portal-retainable-owner portal))
                   when owner collect owner))
           (fatal nil))
      (when state
        (unless *preserve-failed-extended-portals*
          (maphash (lambda (name portal)
                     (unless (member portal retained :test #'eq)
                       (remhash name (extended-query-state-portals state))))
                   (extended-query-state-portals state)))
        (setf (extended-query-state-executed-in-cycle-p state) nil))
      (dolist (portal portals)
        (unless (member portal retained :test #'eq)
          (handler-case (extended-close-portal portal *preserve-failed-extended-portals* discard-observations-p)
            (pg-error (condition)
              (when (and (fatal-error-p condition) (null fatal)) (setf fatal condition))))))
      (let ((pending
              (handler-case (close-query-execution-owners-for-backend backend owners)
                (pg-error (condition)
                  (when (and (fatal-error-p condition) (null fatal)) (setf fatal condition))
                  (query-execution-owners-for-backend backend owners)))))
        (when fatal (error fatal))
        pending))))

(defun forget-extended-query-state (backend)
  (when backend
    (clear-backend-command-id-used backend)
    (let ((state (backend-extended-query-state backend)))
      ;; No frontend execution can resume after this terminal boundary.
      (when state
        (loop for portal being the hash-values of (extended-query-state-portals state)
              for execution = (extended-portal-execution portal)
              do (etypecase execution
                   (null)
                   (extended-select-execution
                    (setf (extended-select-execution-failed-p execution) t
                          (extended-select-execution-plan execution) nil
                          (extended-select-execution-targets execution) nil
                          (extended-select-execution-iterator execution) nil))
                   (extended-dml-execution
                    (invalidate-extended-dml-execution execution))))
        (clrhash (extended-query-state-portals state)))
      (retire-query-execution-owners-for-backend backend)
      (setf (backend-extended-query-state backend) nil)))
  (values))

(defun exec-deallocate (stream ast)
  "Remove session statement names while retaining portals already bound to them."
  (let* ((state (extended-query-state-for-backend *backend*))
         (statements (extended-query-state-statements state))
         (name (getf ast :name)))
    (if name
        (unless (remhash name statements)
          (ereport "26000" "prepared statement \"~a\" does not exist" name))
        (sb-sys:without-interrupts
          (let ((unnamed (gethash "" statements)))
            (clrhash statements)
            (when unnamed (setf (gethash "" statements) unnamed)))))
    (send-command-complete stream (if name "DEALLOCATE" "DEALLOCATE ALL"))))

(defun exec-close-cursor (stream ast)
  (let* ((state (or *extended-query-state* (extended-query-state-for-backend *backend*)))
         (name (getf ast :name))
         (portals (extended-query-state-portals state)))
    (if name
        (progn
          (unless (gethash name portals) (ereport "34000" "cursor \"~a\" does not exist" name))
          (extended-drop-portal state name))
        (dolist (portal-name (loop for key being the hash-keys of portals
                                   collect key))
          (extended-drop-portal state portal-name)))
    (send-command-complete stream (if name "CLOSE CURSOR" "CLOSE CURSOR ALL"))))
