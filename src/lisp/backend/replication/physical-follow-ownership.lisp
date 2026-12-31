;;;; Controller state and transition ownership under the lifecycle lock.

(in-package #:pg)

(defstruct (physical-follow-operation (:print-function physical-libpq-print-private-object))
  "One transition and its socket, thread, saved intent and failure context."
  host port prefix runtime config client thread cancelled-p result error context)

(defvar *physical-follow-operation* nil)
(defvar *physical-follow-controller-blocked-p* nil)
(defvar *physical-follow-controller-worker* nil)
(defvar *physical-follow-controller-stopping-p* nil)
(defvar *physical-follow-cleanup-client* nil)
(defvar *physical-follow-controller-errors* (make-hash-table :test #'equal))

(define-condition physical-follow-controller-cancelled (simple-error) ())

(defvar *physical-follow-controller-block-owner* nil)

(defvar *physical-follow-auto-error* nil)

(defvar *physical-follow-auto-retry-after* 0)

(defun physical-follow-operation-check-owner (operation)
  "Require OPERATION's current authority while holding the follow mutex."
  (unless (sb-thread:holding-mutex-p *physical-follow-lock*)
    (error "follow operation ownership check requires the follow mutex"))
  (physical-follow-require-generation (getf (physical-follow-operation-context operation) :generation))
  (when (getf (physical-follow-operation-context operation) :configured-p)
    (physical-follow-check-desired-active (getf (physical-follow-operation-context operation) :generation)))
  (unless (and (eq operation *physical-follow-operation*)
               (not (physical-follow-operation-cancelled-p operation))
               (not *physical-follow-controller-blocked-p*)
               (not *physical-follow-controller-stopping-p*))
    (error 'physical-follow-controller-cancelled :format-control "native follow transition was canceled"))
  t)

(defun physical-follow-operation-owner-current-p (operation)
  "Check current ownership without replacing an operation's original error."
  (handler-case (physical-follow-operation-check-owner operation)
    ((or physical-follow-generation-changed physical-follow-controller-cancelled) () nil)))

(defun physical-follow-operation-check (operation)
  "Require the current uncancelled operation and its captured policy.
A policy replacement cancels the operation before it can publish or launch."
  (with-physical-follow-lock
    (physical-follow-operation-check-owner operation))
  (let ((context (physical-follow-operation-context operation)))
    (when (and (getf context :policy-captured-p)
               (not (eq (getf context :timeline-policy)
                        (getf *physical-recovery-state* :timeline-policy))))
      (error 'physical-follow-controller-cancelled :format-control "native follow timeline policy changed")))
  (check-physical-recovery-worker-start)
  (unless (and (recovery-in-progress-p) *physical-receive-store*
               (eql 2 (getf *physical-recovery-state* :phase)))
    (error "native retarget requires streaming recovery"))
  t)

(defvar *physical-follow-prepare-timeout* 60)

(defun physical-follow-controller-record-error (key condition &optional operation)
  "When OPERATION is supplied, record its error only while it still owns the controller."
  (let ((message (princ-to-string condition)))
    (with-physical-follow-lock
      (when (or (null operation) (physical-follow-operation-owner-current-p operation))
        (setf (gethash key *physical-follow-controller-errors*) message))))
  nil)
