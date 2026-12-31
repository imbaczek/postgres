;;;; Track suspended query owners, reload waits and executable state.

(in-package #:pg)

(defstruct (query-execution-owner (:constructor %make-query-execution-owner))
  ;; The creating thread owns the retained bindings, snapshot and resources.
  ;; The global census keeps the owner visible until cleanup really completes.
  backend thread bindings snapshot-registration temp-owner cleanup-functions
  (state :open))

(defvar *query-execution-owner* nil)

(defvar *query-executor-tables* nil
  "Physical scan tables retained by this query owner until it closes.")

(defvar *query-execution-owners* (make-hash-table :test #'eq))

(defvar *query-execution-owner-lock*
  (sb-thread:make-mutex :name "pg persistent query owners"))

(defvar *query-execution-owner-cv*
  (sb-thread:make-waitqueue :name "pg persistent query owner change"))

(defvar *query-owner-wakeup-requested-p* nil
  "Waiters set this under the registry mutex before sleeping. A registry
update broadcasts and clears it under the same mutex. Multiple waiters
share the request, so cancellation must leave it set even if that causes
one extra broadcast.")

(defmacro with-query-execution-owner-registry-update (&body body)
  "Publish a census change and wake reload waiters under the registry lock."
  `(sb-thread:with-mutex (*query-execution-owner-lock*)
     ,@body
     (when *query-owner-wakeup-requested-p*
       (sb-thread:condition-broadcast *query-execution-owner-cv*)
       (setf *query-owner-wakeup-requested-p* nil))))

(defvar *query-execution-owner-reload-wait-hook* nil)

(defun mark-query-execution-owner-data-only (owner)
  "Keep a materialized cursor registered for cleanup without blocking reload."
  (with-query-execution-owner-registry-update
    (when (gethash owner *query-execution-owners*)
      (setf (gethash owner *query-execution-owners*) :data-only))))

(defun executable-query-owner-mode-p (mode)
  "A missing registry entry or a fully materialized cursor cannot block reload."
  (and mode (not (eq mode :data-only))))

(defun query-execution-owner-reload-state (&optional executable-only-p)
  "Copy the registered owners for cleanup or reload."
  (sb-thread:with-mutex (*query-execution-owner-lock*)
    (loop for owner being the hash-keys of *query-execution-owners* using (hash-value mode)
          when (or (not executable-only-p) (executable-query-owner-mode-p mode)) collect owner)))

(defun query-execution-owner-thread-retains-state-p (&optional (thread sb-thread:*current-thread*))
  (sb-thread:with-mutex (*query-execution-owner-lock*)
    (loop for owner being the hash-keys of *query-execution-owners* using (hash-value mode)
            thereis (and (executable-query-owner-mode-p mode)
                         (eq thread (query-execution-owner-thread owner))))))

(defun wait-for-reload-condition (queue mutex check-cancel)
  "Return with MUTEX owned, including after an SBCL timed wait releases it.
A timed-out wait leaves MUTEX unowned; check cancellation in that state and
reacquire before returning. Caller cleanup must permit cancellation while unowned.
Without CHECK-CANCEL, use the ordinary untimed condition wait."
  (when check-cancel (funcall check-cancel))
  (if check-cancel
      (unless (sb-thread:condition-wait queue mutex :timeout 0.05)
        (funcall check-cancel)
        (sb-sys:without-interrupts
          (sb-sys:allow-with-interrupts (sb-thread:grab-mutex mutex))))
      (sb-thread:condition-wait queue mutex))
  (when check-cancel (funcall check-cancel))
  (values))

(defun wait-for-query-execution-owners (owners &optional check-cancel)
  "Wait with admission reopened until the captured owners retire or become data-only.
An unrelated query must not trigger another drain during a suspended portal's
Execute or Close. The next closed census checks later arrivals."
  (when *query-execution-owner-reload-wait-hook*
    (funcall *query-execution-owner-reload-wait-hook* owners))
  (sb-thread:with-mutex (*query-execution-owner-lock*)
    (loop while (loop for owner in owners
                      for mode = (gethash owner *query-execution-owners*)
                        thereis (executable-query-owner-mode-p mode))
          ;; An unrelated owner may have changed. Request another wakeup
          ;; whenever the captured owners still block reload.
          do (setf *query-owner-wakeup-requested-p* t)
             (wait-for-reload-condition *query-execution-owner-cv* *query-execution-owner-lock*
                                        check-cancel)))
  (values))

(defun query-execution-owners-for-backend (backend &optional retained)
  "Copy BACKEND's registered owners except RETAINED, including pending cleanup.
Check the count under the census lock so an empty backend skips the global
scan even when other sessions have many suspended portals."
  (sb-thread:with-mutex (*query-execution-owner-lock*)
    (unless (and backend (zerop (backend-query-owner-count backend)))
      (loop for owner being the hash-keys of *query-execution-owners*
            when (and (eq backend (query-execution-owner-backend owner))
                      (not (member owner retained :test #'eq)))
              collect owner))))
