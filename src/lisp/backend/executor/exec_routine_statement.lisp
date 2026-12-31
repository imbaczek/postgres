;;;; Statement snapshot boundaries and RETURNING ownership shared by SQL and PL/pgSQL.

(in-package #:pg)

(defvar *plpgsql-transaction-segment* 0
  "Detect a transaction boundary when unwinding a nested statement snapshot.")

(defun call-with-fresh-routine-snapshot (function)
  "Advance the command ID, run FUNCTION and restore the caller's snapshot."
  (declare (dynamic-extent function))
  (let ((saved-snapshot (backend-snapshot *backend*))
        (segment *plpgsql-transaction-segment*)
        (*fresh-routine-statement-p* t)
        (*statement-snapshot-override* nil))
    (unwind-protect
         (with-statement-snapshot
             (snapshot (lambda (registration) (statement-start registration t)))
           (funcall function))
      (if (= segment *plpgsql-transaction-segment*)
          (setf (backend-snapshot *backend*) saved-snapshot)
          ;; The inner snapshot binding has unwound to a retired horizon.
          (setf *current-snapshot* nil)))))

(defun scalar-routine-dml-executor (statement)
  (case (getf statement :type)
    (:insert #'exec-insert)
    (:update #'exec-update)
    (:delete #'exec-delete)
    (:merge #'exec-merge)))

(defun call-with-sql-routine-statement (routine function)
  "Stable routines retain the caller snapshot; volatile statements get a fresh command ID."
  (declare (dynamic-extent function))
  (if (and *backend* (eq (pg-routine-volatility routine) :volatile))
      (call-with-fresh-routine-snapshot function)
      (let ((*fresh-routine-statement-p* nil)) (funcall function))))

(defun call-with-routine-dml-returning (executor statement &key receiver projector retained-rows live-receiver)
  "Deliver RETURNING rows through a sealed spool or a private procedural receiver.
The live receiver validates the descriptor and takes rows during execution.
A no-op sealed callback keeps statement ownership and suppresses wire output."
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot execute ~a in a read-only transaction"
             (symbol-name (getf statement :type))))
  (let* ((*defer-command-complete-p* t)
         (*deferred-command-completes* nil)
         (*select-suppress-description* nil)
         (*wal-row-page-write-p* t)
         (*dml-returning-spool* (when (getf statement :returning) (make-query-row-spool)))
         (*dml-returning-receiver* (or receiver (when live-receiver (constantly nil))))
         (*dml-returning-live-receiver*
           (when live-receiver (cons *dml-returning-spool* live-receiver)))
         (*dml-returning-spool-limit*
           (when (and *dml-returning-spool* retained-rows)
             (cons *dml-returning-spool* retained-rows)))
         (*dml-returning-spool-projector*
           (when projector (cons *dml-returning-spool* projector))))
    (unwind-protect
         (progn
           (note-backend-command-id-used)
           (funcall executor nil statement))
      (when *dml-returning-spool* (close-query-row-spool *dml-returning-spool*)))))
