;;;; Initialize and execute DML portals with retained RETURNING rows.

(in-package #:pg)

(defun extended-initialize-dml-portal (portal result-format-codes)
  (let* ((statement (extended-portal-statement portal))
         (owner (make-extended-portal-execution-owner portal))
         (execution (make-extended-dml-execution :owner owner)))
    (with-extended-portal-initialization (portal execution)
      (with-query-execution-owner (owner)
        (unless (recovery-in-progress-p)
          (prepare-xid-wraparound-for-statement *backend*))
        ;; Disallow isolation changes after Bind has admitted the query.
        (setf (backend-first-snapshot-set *backend*) t)
        (multiple-value-bind (store toplevel) (statement-tracking-store)
          (with-dml-plan-retry
            (multiple-value-bind (prepared observation queryid)
                (prepare-observed-dml (extended-statement-ast statement) store toplevel)
              (let* ((targets (getf prepared :returning))
                     (columns (when (extended-portal-returns-rows-p portal)
                                (extended-check-result-signature
                                 statement (mapcar #'target->result-column targets))))
                     (formats (when columns (extended-select-result-formats result-format-codes columns))))
                ;; Admission checks the advertised signature. Install it in
                ;; this owner's bindings before validating the candidate.
                (setf *select-expected-result-columns* columns
                      *select-result-formats* formats)
                (setf (extended-dml-execution-prepared execution)
                      (bind-dml-portal-relations prepared (get-current-reader-xid))
                      (extended-dml-execution-targets execution) targets
                      (extended-dml-execution-observation execution) observation
                      (extended-dml-execution-queryid execution) queryid)
                (when columns
                  (setf (extended-portal-result-columns portal) columns
                        (extended-portal-result-formats portal) formats))))))))))

(defun extended-materialize-dml-portal (stream portal execution)
  ;; Run mutations once and retain a sealed result for later pulls. The receiver
  ;; pins the statement snapshot while its original registration is still live;
  ;; spool adoption and publication wait until statement execution returns.
  (let ((owner (extended-dml-execution-owner execution))
        (resource nil)
        (closer #'close-query-row-spool)
        (received nil)
        (targets nil)
        (complete nil)
        (original-fatal nil))
    (unwind-protect
         (handler-case
             (progn
               (call-with-query-execution-owner
                owner
                (lambda ()
                  ;; The closer owns a mutable resource cell before any acquisition.
                  ;; Terminal invalidation may discard every runtime slot independently.
                  (query-execution-owner-add-cleanup
                   owner (lambda () (when resource (funcall closer resource))))
                  (sb-sys:without-interrupts
                    (setf resource (make-query-row-spool)
                          (extended-dml-execution-spool execution) resource
                          *dml-returning-spool* resource))
                  (let* ((statement (extended-portal-statement portal))
                         (*statement-command-start-advance-p* nil)
                         (*dml-bound-preparation*
                           (cons (extended-statement-ast statement)
                                 (extended-dml-execution-prepared execution)))
                         (*dml-returning-receiver*
                           (lambda (spool result-targets result-tag count)
                             (declare (ignore result-tag count))
                             (when (or received (not (eq spool resource)))
                               (error "unexpected deferred RETURNING receiver"))
                             ;; Copy/register while the active statement token still pins
                             ;; this snapshot. Publication waits for the outer unwind.
                             (query-execution-owner-pin-snapshot owner *current-snapshot*)
                             (setf received t targets result-targets))))
                    (execute-statement stream (extended-statement-ast statement)))
                  (unless received (error "RETURNING execution did not produce a sealed spool"))
                  (sb-sys:without-interrupts
                    (let ((store (adopt-sealed-query-row-spool resource)))
                      (setf resource store
                            closer #'close-query-replay-store
                            (extended-dml-execution-store execution) store
                            (extended-dml-execution-spool execution) nil
                            *dml-returning-spool* nil)
                      (setf (extended-dml-execution-iterator execution)
                            (make-query-replay-reader store)
                            (extended-dml-execution-targets execution) targets
                            (extended-dml-execution-ready-p execution) t)))))
               (setf complete t))
           (pg-error (condition)
             (when (fatal-error-p condition) (setf original-fatal condition))
             (error condition)))
      (sb-sys:without-interrupts
        (unless complete
          ;; Publish failure before another interrupt can preempt cleanup.
          ;; If cleanup also signals FATAL, preserve an original FATAL.
          (setf (extended-dml-execution-failed-p execution) t)
          (flet ((report-cleanup (condition)
                   (handler-case
                       (format *error-output* "~&incomplete RETURNING cleanup: ~a~%" condition)
                     (error (failure)
                       (when (fatal-error-p failure) (error (or original-fatal failure))))
                     (sb-ext:timeout () nil))))
            (handler-case
                (multiple-value-bind (closed failures)
                    (sb-sys:with-local-interrupts (extended-close-portal portal t))
                  (unless closed (report-cleanup failures)))
              (error (condition)
                (if (fatal-error-p condition)
                    (error (or original-fatal condition))
                    (report-cleanup condition)))
              (sb-ext:timeout (condition) (report-cleanup condition))))))))
  (values))

(defun call-with-extended-dml-observation (execution function)
  "Measure one mutation run, retaining only its query identity afterward."
  (declare (dynamic-extent function))
  (let ((*dml-statement-observation* (extended-dml-execution-observation execution)))
    (multiple-value-prog1 (call-with-statement-execution-slice *dml-statement-observation* function)
      (finish-statement-observation *dml-statement-observation* :success)
      (setf (extended-dml-execution-observation execution) nil))))

(defun extended-execute-dml-portal (stream portal limit)
  ;; The first Execute materializes the statement; subsequent calls only read
  ;; its store. As with SELECT, an exact row limit suspends without an EOF probe.
  (let ((execution (extended-dml-execution-for portal))
        (count 0))
    (unless execution (ereport "55000" "portal has no initialized RETURNING execution"))
    (when (extended-dml-execution-failed-p execution)
      (ereport "55000" "portal cannot be run"))
    (handler-case
        (progn
          (unless (extended-dml-execution-ready-p execution)
            (call-with-extended-dml-observation
             execution (lambda () (extended-materialize-dml-portal stream portal execution))))
          (unless (extended-dml-execution-at-end-p execution)
            (call-with-query-execution-owner
             (extended-dml-execution-owner execution)
             (lambda ()
               (multiple-value-bind (delivered at-end)
                   (extended-send-portal-rows
                    stream (extended-dml-execution-iterator execution)
                    (extended-dml-execution-targets execution) limit :values-only-p t)
                 (setf count delivered
                       (extended-dml-execution-at-end-p execution) at-end)))))
          (if (extended-dml-execution-at-end-p execution)
              (progn
                (send-command-complete
                 stream
                 (ecase (getf (extended-statement-ast (extended-portal-statement portal)) :type)
                   (:insert "INSERT 0")
                   (:update "UPDATE")
                   (:delete "DELETE")
                   (:merge "MERGE"))
                 count)
                t)
              (suspend-extended-portal stream)))
      (error (condition)
        (setf (extended-dml-execution-failed-p execution) t)
        (error condition)))))
