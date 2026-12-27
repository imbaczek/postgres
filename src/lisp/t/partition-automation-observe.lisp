;;;; Measure admission in a disposable scheduler process, without sampling SQL.
(in-package #:pg)

(defstruct partition-turn
  parent phase started acquired released (work 0) (outcome "-"))

(defvar *partition-turn* nil)
(defvar *partition-turns* nil)
(defvar *partition-turn-lock* (sb-thread:make-mutex :name "test partition timings"))
(defvar *partition-observer-functions* nil)
(defvar *partition-observer-start* nil)

(defun observe-partition-function (name observer)
  (let ((original (symbol-function name)))
    (push (cons name original) *partition-observer-functions*)
    (setf (symbol-function name)
          (lambda (&rest args)
            (apply observer original args)))))

(defun start-partition-observer ()
  "Record only automatic DDL. Each turn executes in one maintenance backend."
  (assert (null *partition-observer-functions*))
  (setf *partition-turns* nil)
  (observe-partition-function
   'acquire-transaction-relation-locks
   (lambda (original nodes)
     (multiple-value-prog1 (funcall original nodes)
       (when (and *partition-turn* (backend-transaction-relation-gates *backend*)
                  (null (partition-turn-acquired *partition-turn*)))
         (setf (partition-turn-acquired *partition-turn*) (get-internal-real-time))))))
  (observe-partition-function
   'release-transaction-relation-locks
   (lambda (original backend &optional checkpoint)
     (multiple-value-prog1 (funcall original backend checkpoint)
       (when (and *partition-turn* (partition-turn-acquired *partition-turn*)
                  (null (backend-transaction-relation-gates backend)))
         (setf (partition-turn-released *partition-turn*) (get-internal-real-time))))))
  (observe-partition-function
   'partition-auto-record
   (lambda (original source key phase count &optional condition candidate)
     (when *partition-turn*
       (setf (partition-turn-work *partition-turn*) count
             (partition-turn-outcome *partition-turn*)
             (typecase condition
               (pg-error (pg-error-sqlstate condition))
               (null "-")
               (t "error"))))
     (funcall original source key phase count condition candidate)))
  (observe-partition-function
   'run-partition-auto-job
   (lambda (original oid key-type clock phase &rest args)
     (let ((*partition-turn* (make-partition-turn :parent oid :phase phase
                                                  :started (get-internal-real-time))))
       (unwind-protect
            (apply original oid key-type clock phase args)
         (sb-thread:with-mutex (*partition-turn-lock*)
           (push *partition-turn* *partition-turns*))))))
  (setf *partition-observer-start* (get-internal-real-time)))

(defun stop-partition-observer ()
  (dolist (entry *partition-observer-functions*)
    (setf (symbol-function (car entry)) (cdr entry)))
  (setf *partition-observer-functions* nil)
  (flet ((elapsed (end start)
           (cond ((null start) 0)
                 ((null end) (error "DDL gate still held at the end of the scheduler turn"))
                 (t (round (* 1000000 (- end start)) internal-time-units-per-second)))))
    (sb-thread:with-mutex (*partition-turn-lock*)
      (dolist (turn (reverse *partition-turns*))
        (format t "~&TURN ~D ~A ~D ~D ~D ~A~%"
                (partition-turn-parent turn) (partition-turn-phase turn)
                (elapsed (partition-turn-started turn) *partition-observer-start*)
                (elapsed (partition-turn-released turn) (partition-turn-acquired turn))
                (partition-turn-work turn) (partition-turn-outcome turn))))))
