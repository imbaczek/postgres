;;;; Measure admission in a disposable scheduler process, without sampling SQL.
(in-package #:pg)

(defstruct partition-turn
  parent phase started acquired tokens (held 0) (work 0) (outcome "-"))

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
  ;; The admission callback runs after publishing reader blockers and before
  ;; draining existing users. An interrupted acquisition can release twice.
  (observe-partition-function
   'acquire-relation-build-locks
   (lambda (original nodes &optional xid wait-readers-p on-acquired)
     (if (and *partition-turn* wait-readers-p on-acquired)
         (funcall original nodes xid wait-readers-p
                  (lambda (relations token)
                    (funcall on-acquired relations token)
                    (unless (partition-turn-tokens *partition-turn*)
                      (setf (partition-turn-acquired *partition-turn*) (get-internal-real-time)))
                    (push token (partition-turn-tokens *partition-turn*))))
         (funcall original nodes xid wait-readers-p on-acquired))))
  (observe-partition-function
   'release-relation-build-locks
   (lambda (original nodes token)
     (multiple-value-prog1 (funcall original nodes token)
       (when (and *partition-turn* (member token (partition-turn-tokens *partition-turn*)))
         (setf (partition-turn-tokens *partition-turn*)
               (delete token (partition-turn-tokens *partition-turn*)))
         (unless (partition-turn-tokens *partition-turn*)
           (setf (partition-turn-held *partition-turn*)
                 (max (partition-turn-held *partition-turn*)
                      (- (get-internal-real-time) (partition-turn-acquired *partition-turn*)))))))))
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
     ;; The single P14 backend can publish status before returning.
     ;; Drain that turn before removing the hooks and reading its timings.
     (sb-thread:with-mutex (*partition-turn-lock*)
       (let ((*partition-turn* (make-partition-turn :parent oid :phase phase
                                                    :started (get-internal-real-time))))
         (unwind-protect
              (apply original oid key-type clock phase args)
           (push *partition-turn* *partition-turns*))))))
  (setf *partition-observer-start* (get-internal-real-time)))

(defun stop-partition-observer ()
  (sb-thread:with-mutex (*partition-turn-lock*)
    (dolist (entry *partition-observer-functions*)
      (setf (symbol-function (car entry)) (cdr entry)))
    (setf *partition-observer-functions* nil)
    (flet ((micros (ticks) (round (* 1000000 ticks) internal-time-units-per-second)))
      (dolist (turn (reverse *partition-turns*))
        (assert (null (partition-turn-tokens turn)))
        (format t "~&TURN ~D ~A ~D ~D ~D ~A~%"
                (partition-turn-parent turn) (partition-turn-phase turn)
                (micros (- (partition-turn-started turn) *partition-observer-start*))
                (micros (partition-turn-held turn))
                (partition-turn-work turn) (partition-turn-outcome turn))))))

(defun partition-batch-finished-p (name initial created)
  (with-catalog-read-lock
    (let* ((db (gethash "postgres" (catalog-databases *catalog*)))
           (parent (gethash name (database-tables db)))
           (ranges (partition-descriptor-ranges (pg-class-partitioning parent))))
      (and (= (+ initial created) (length ranges))
           (zerop (partition-auto-pending-analyze-count db parent))
           (sb-thread:with-mutex (*maintenance-counters-lock*)
             (= created
                (loop for bound across ranges
                      for leaf = (partition-member-table bound db)
                      for entry = (gethash (pg-class-relfilenode leaf) *maintenance-counters*)
                      count (and entry
                                 (plusp (analyze-counters-auto-count
                                         (maintenance-counters-analyze entry)))))))))))

(defun wait-for-partition-work (name initial created)
  "Poll in one precompiled control call. Repeated control evaluations dominated allocation."
  (loop repeat 600
        when (partition-batch-finished-p name initial created) return t
          do (sleep 0.05)))
