(in-package #:pg)

(defvar *wal-resource-parameters-test-hook* nil
  "Optional test hook at resource WAL and control publication boundaries.")

(defun wal-resource-parameters-test-point (point end)
  "Call the test hook with the publication point and record end."
  (when *wal-resource-parameters-test-hook*
    (funcall *wal-resource-parameters-test-hook* point end)))

(defun wal-publish-resource-parameters-under-lock (parameters end timeline)
  "Save a durable record's tuple and coordinates under the WAL lock.
Read back the complete control image before installing the new memory copy."
  (unless (and (wal-control-metadata-valid-p *wal-control-metadata*)
               (resource-parameters-valid-p parameters)
               (typep end '(integer 1 18446744073709551615))
               (<= end *wal-durable-lsn*)
               (eql timeline *wal-insert-timeline*))
    (error "invalid primary resource publication"))
  (let ((published
          (let ((*wal-control-metadata*
                  (append
                   (loop for (key value) on *wal-control-metadata* by #'cddr
                         unless (member key '(:resource-parameters :resource-lsn :resource-timeline))
                           append (list key value))
                   (list :resource-parameters (resource-parameters-values parameters)
                         :resource-lsn end :resource-timeline timeline))))
            (wal-save-control-fields *wal-checkpoint-lsn* *wal-durable-lsn*)
            (let ((actual (multiple-value-list (wal-read-control-fields))))
              (unless (equal actual
                             (list *wal-checkpoint-lsn* *wal-durable-lsn*
                                   *wal-checkpoint-snapshot* *wal-insert-timeline*
                                   *wal-checkpoint-timeline* *wal-segment-namespace*
                                   *wal-control-metadata*))
                (error "resource control readback differs from published image"))
              (seventh actual)))))
    (setf *wal-control-metadata* published))
  (values))

(defun wal-report-resource-parameters (parameters)
  "Report a primary tuple, returning its durable record end.
Validate control identity, then settle predecessors before comparing or publishing.
A poisoned settlement skips this operation and fail-stops after unlocking. Preflight
and lock waits remain interruptible unless already masked. Publication masks
interrupts; incomplete publication poisons WAL. Legacy append and flush I/O can
themselves call fail-stop while WAL is held."
  (prevent-recovery-primary-operation "primary resource reporting")
  (unless (resource-parameters-valid-p parameters) (error "invalid resource parameters"))
  (let ((started nil) (completed nil) (failure nil) (result nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (sb-sys:with-local-interrupts
             (sb-thread:with-mutex (*wal-lock*)
               (wal-check-healthy)
               (unless (and *wal-ready* (wal-control-metadata-valid-p *wal-control-metadata*))
                 (error "primary control identity is not initialized"))
               (handler-case (wal-settle-page-publications-under-lock)
                 (error (condition)
                   (if *wal-poisoned* (setf failure condition) (error condition))))
               (unless failure
                 (if (equal (resource-parameters-values parameters)
                            (getf *wal-control-metadata* :resource-parameters))
                     (setf result (getf *wal-control-metadata* :resource-lsn))
                     (sb-sys:without-interrupts
                       (unwind-protect
                            (handler-case
                                (progn
                                  (setf started t)
                                  (wal-append-batch-start)
                                  (wal-append-record +wal-record-parameter-change+ 0
                                                     (wal-encode-resource-parameters parameters))
                                  (wal-flush)
                                  (wal-resource-parameters-test-point :after-wal-flush *wal-end-lsn*)
                                  (wal-publish-resource-parameters-under-lock
                                   parameters *wal-end-lsn* *wal-insert-timeline*)
                                  (wal-resource-parameters-test-point :after-control-save *wal-end-lsn*)
                                  (setf result *wal-end-lsn* completed t))
                              (error (condition) (setf failure condition)))
                         (unless completed (setf *wal-poisoned* t))))))))
        (cond
          (failure (wal-fail-stop failure))
          ((and started (not completed))
           (when (fboundp 'request-fast-shutdown)
             (ignore-errors (funcall (symbol-function 'request-fast-shutdown))))))))
    result))

(defun wal-recover-resource-parameters (record)
  "Publish the latest replayed primary tuple under WAL exclusion.
An equal position must match control; older records do not replace it. Later
values replace earlier ones even when they decrease."
  (let* ((parameters (wal-parameter-change-record-info record))
         (end (wal-record-end record))
         (prior (getf *wal-control-metadata* :resource-lsn)))
    (cond
      ((or (null prior) (> end prior))
       (wal-publish-resource-parameters-under-lock parameters end *wal-insert-timeline*))
      ((= end prior)
       (unless (and (eql *wal-insert-timeline* (getf *wal-control-metadata* :resource-timeline))
                    (equal (resource-parameters-values parameters)
                           (getf *wal-control-metadata* :resource-parameters)))
         (error "resource WAL differs from control at its published position")))))
  (values))

(defun resource-recovery-admission (local fact hot-standby)
  "Compare installed capacity with a positioned source fact without changing state.
Return :DISABLED when hot standby is off, :UNKNOWN when the fact is absent, or
:READY or :INSUFFICIENT with the ordered list of shortfalls."
  (unless (resource-parameters-valid-p local) (error "invalid installed resource parameters"))
  (when (and fact (not (wal-resource-fact-valid-p fact)))
    (error "invalid recovery resource fact"))
  (cond
    ((not hot-standby) :disabled)
    ((null fact) :unknown)
    (t
     (let ((shortfalls (resource-parameters-shortfalls local (wal-control-resource-parameters fact))))
       (values (if shortfalls :insufficient :ready) shortfalls)))))
