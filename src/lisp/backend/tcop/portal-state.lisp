;;;; Prepared statements, portals and per-connection extended query state.

(in-package #:pg)

(defstruct extended-statement ast
           ;; Empty statements retain raw OIDs until Bind. Others use analyzed type IDs.
           types activity-text coercions routine-bindings parameter-scan
           (result-signature nil :read-only t))

(defstruct extended-portal statement values (executed-p nil)
           (returns-rows-p nil :read-only t)
           result-columns result-formats bound-call call-failed-p sql-cursor-p cursor-on-row-p
           scroll-spool scroll-p (cursor-position 0)
           hold-p hold-owner hold-targets held-p (hold-row-offset 0)
           fetch-owner fetch-iterator fetch-targets fetch-ready-p fetch-failed-p
           execution show-rows explain-output (explain-offset 0) explain-failed-p)

(defstruct extended-select-execution owner plan targets iterator observation queryid terminal-rescan (at-end-p nil) (failed-p nil))

(defstruct extended-dml-execution owner prepared targets spool store iterator observation queryid
           (ready-p nil) (at-end-p nil) (failed-p nil))

(defvar *extended-execute-keep-deadline-p* nil
  "True when an Execute leaves the current command deadline armed.")

(defmacro with-portal-failure-guard ((&body on-error) &body body)
  "Run BODY, executing ON-ERROR before re-signaling if an unhandled ERROR escapes."
  (let ((condition (gensym "CONDITION")))
    `(handler-case (progn ,@body)
       (error (,condition)
         ,@on-error
         (error ,condition)))))

(defun extended-portal-select-p (portal)
  (eq (getf (extended-statement-ast (extended-portal-statement portal)) :type) :select))

(defstruct extended-query-state
  (statements (make-hash-table :test #'equal))
  (portals (make-hash-table :test #'equal))
  (ignore-until-sync nil)
  (in-cycle-p nil)
  (statement-deadline nil)
  (executed-in-cycle-p nil)
  (implicit-p nil))

(defvar *extended-query-state* nil)

(defun extended-query-state-for-backend (backend)
  "Get or initialize session state on the owning backend's frontend thread.
The state survives transaction boundaries until terminal backend cleanup."
  (or (backend-extended-query-state backend)
      (setf (backend-extended-query-state backend) (make-extended-query-state))))

(defun extended-select-execution-for (portal)
  (let ((execution (extended-portal-execution portal)))
    (when (extended-select-execution-p execution) execution)))

(defun extended-dml-execution-for (portal)
  (let ((execution (extended-portal-execution portal)))
    (when (extended-dml-execution-p execution) execution)))

(defun capture-savepoint-portals ()
  (when *extended-query-state*
    (loop for portal being the hash-values of (extended-query-state-portals *extended-query-state*)
          collect portal)))

;; Pre-commit cursor materialization and execution cleanup need the executor.
;; Transaction exit calls both directly once the whole system is loaded.
(declaim (ftype (function (t) t) prepare-extended-holdable-portals)
         (ftype (function (t &key (:discard-observations-p t) (:retain-pending-hold-p t)) t)
                extended-clear-portals-for-backend))

(defun publish-extended-held-portals (backend)
  (let ((state (backend-extended-query-state backend)))
    (when state
      (loop for portal being the hash-values of (extended-query-state-portals state)
            for owner = (extended-portal-hold-owner portal)
            when (and owner (not (extended-portal-held-p portal)))
              do (mark-query-execution-owner-data-only owner)
                 (setf (extended-portal-held-p portal) t)))))

(defun suspend-extended-portal (stream)
  "Report suspension and retain the current extended-query statement deadline."
  (setf *extended-execute-keep-deadline-p* t)
  (write-message stream #\s #())
  nil)
