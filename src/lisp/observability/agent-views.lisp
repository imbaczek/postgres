;;;; agent-views.lisp -- Operator-selected snapshots for off-server inspection.

(in-package #:pg)

(defstruct (agent-window
            (:constructor %make-agent-window (recorder offset count ticks))
            (:print-object
             (lambda (window stream)
               (print-unreadable-object (window stream :type t)))))
  "An operator's mark in a single recorder. Never pass this object to an agent."
  (recorder nil :read-only t)
  (offset 0 :read-only t)
  (count 0 :read-only t)
  (ticks 0 :read-only t))

(defmacro with-agent-lock ((mutex) &body body)
  "Decline capture on contention, even when called by the lock owner."
  (let ((lock (gensym "LOCK")))
    `(let ((,lock ,mutex))
       (unless (sb-thread:holding-mutex-p ,lock)
         (sb-thread:with-mutex (,lock :wait-p nil) ,@body)))))

(defun current-agent-recorder ()
  "Match the original backend by identity. Never nest recorder, registry
or definition locks. The ring's closed bit serializes capture with detach."
  (let ((recorder (with-agent-lock (*reload-definition-lock*) *flight-recorder*)))
    (when recorder
      (with-agent-lock (*backend-registry-lock*)
        (let ((backend (flight-recorder-backend-under-lock (flight-recorder-pid recorder))))
          (when (and backend (eq backend (sb-ext:weak-pointer-value (flight-recorder-target recorder))))
            recorder))))))

(defun mark-agent-window (id pid count)
  "Mark the next COUNT dispatches in the operator's current recorder.
Start between requests on an exclusively assigned connection. Return NIL
on a mismatch or a busy lock. Only the operator retains the mark."
  (let ((recorder (current-agent-recorder)))
    (when (and recorder (eql id (flight-recorder-id recorder))
               (eql pid (flight-recorder-pid recorder))
               (typep count '(integer 1 16)))
      (multiple-value-bind (offset ticks)
          (with-agent-lock ((flight-recorder-lock recorder))
            (unless (or (flight-recorder-closed recorder) (flight-recorder-triggered recorder)
                        (> count (length (flight-recorder-frames recorder))))
              (values (flight-recorder-captured recorder)
                      (- (flight-ticks) (flight-recorder-started recorder)))))
        (when offset (%make-agent-window recorder offset count ticks))))))

(defun agent-window-frames (window)
  "Pin only complete, immutable frames. A concurrent close either wins
before we take the ring lock or leaves the entire selection intact.
Recheck recorder identity after copying and reject frames started at or before the mark."
  (let* ((recorder (agent-window-recorder window))
         (offset (agent-window-offset window))
         (count (agent-window-count window))
         (copy (make-array count)))
    (when (with-agent-lock ((flight-recorder-lock recorder))
            (let* ((frames (flight-recorder-frames recorder))
                   (capacity (length frames))
                   (written (- (flight-recorder-captured recorder) offset)))
              (when (and (not (flight-recorder-closed recorder))
                         (<= count written capacity))
                (dotimes (i count t)
                  (setf (svref copy i) (svref frames (mod (+ offset i) capacity)))))))
      (when (and (eq recorder (current-agent-recorder))
                 (every (lambda (frame)
                          (> (recorded-frame-started frame) (agent-window-ticks window)))
                        copy))
        copy))))

(defun agent-condition-label (state)
  "Keep only explicitly named outcomes. SQLSTATE itself can carry user data."
  (cond ((null state) "none")
        ((equal state "57014") "cancel")
        ((equal state "22012") "division")
        ((equal state "23505") "unique")
        (t "other")))

(defun agent-diagnostic-row (frame)
  (vector (agent-condition-label (recorded-frame-last-signal frame))
          (agent-condition-label (recorded-frame-reported frame))
          (if (recorded-frame-unwound frame) :json-true :json-false)
          (flight-microseconds (recorded-frame-relation-wait frame))
          (flight-microseconds (recorded-frame-xid-wait frame))))

(defun agent-tuning-row (frame)
  (let ((usage (recorded-frame-resources frame)))
    (flet ((calls (name)
             (or (cdr (assoc name (recorded-frame-calls frame))) :json-null)))
      (vector (if (recorded-resources-p usage)
                  (flight-microseconds (recorded-resources-cpu usage))
                  :json-null)
              (calls 'index-only-page-visible-p)
              (calls 'index-scan-heap-page)
              (calls 'btree-scan-current-values)))))

(defun agent-flight-view (window role)
  "Return one role's JSON projection of exactly the marked dispatches.
Reject a partial or overwritten range, including a dispatch that was
already in progress at the mark. No agent controls these arguments."
  (when (and (agent-window-p window) (member role '(:diagnostician :tuner)))
    (let ((frames (agent-window-frames window)))
      (when frames
        (sql-jsonb-output
         (make-sql-jsonb
          (ecase role
            (:diagnostician (vector "diagnostician" (map 'vector #'agent-diagnostic-row frames)))
            (:tuner (vector "tuner" (map 'vector #'agent-tuning-row frames))))))))))

(defun agent-replay-positions (state store)
  "Read scalars from these particular recovery and receive objects.
The SQL wrappers consult the globals again and would lose that binding."
  (when state
    (list (getf state :receive-lsn) *last-replay-lsn*
          (if store (physical-store-selected-timeline store)
              (or (getf state :history-target) (getf state :timeline)))
          (physical-recovery-replay-timeline state)
          (getf state :required-applied) (getf state :phase))))

(defun agent-recovery-row (receive replay received-on applied-on required phase)
  "Withhold a pending promotion and the interval between a new control
frontier and publication of its replay cursor. Never compare across forks."
  (unless (or (eql phase 3)
              (and required replay (< replay required)))
    (vector "recovery"
            (cond ((not (and (typep received-on '(integer 1 *))
                             (eql received-on applied-on)
                             (typep receive '(integer 1 *))
                             (typep replay '(integer 1 *)))) "unknown")
                  ((< replay receive) "pending")
                  ((= replay receive) "level")
                  (t "unknown")))))

(defun stable-agent-replay-row (state store positions)
  "A flush may advance :RECEIVE-LSN without replacing STATE."
  (when (and (equal positions (agent-replay-positions state store))
             (eq state *physical-recovery-state*) (eq store *physical-receive-store*)
             (not *physical-recovery-failed-p*))
    (if state (apply #'agent-recovery-row positions) (vector "primary" "n/a"))))

(defun agent-replay-view ()
  "Sample through the trusted control REPL under live operation admission.
Compare only local positions on one timeline. LEVEL makes no claim about
the primary. Two matching reads are evidence, never authority to promote."
  (let* ((state *physical-recovery-state*)
         (store *physical-receive-store*)
         (positions (sb-thread:barrier (:read) (agent-replay-positions state store)))
         (row (stable-agent-replay-row state store positions)))
    (when row
      (sql-jsonb-output (make-sql-jsonb (vector "watcher" (vector row)))))))
