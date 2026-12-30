;;;; flight-recorder.lisp -- Opt-in probes for one live SQL connection.

(in-package #:pg)

(declaim (inline flight-ticks))

(defun flight-ticks (&optional (clock sb-unix:clock-monotonic))
  "Keep internal time units but resolve short waits. Some Linux SBCL
builds use CLOCK_MONOTONIC_COARSE for GET-INTERNAL-REAL-TIME."
  (multiple-value-bind (seconds nanos) (sb-unix:clock-gettime clock)
    (+ (* seconds internal-time-units-per-second)
       (floor (* nanos internal-time-units-per-second) 1000000000))))

(defstruct recorded-frame
  "A dispatch owns this frame until publication. Published frames are immutable."
  (sequence 0) type (started 0) (elapsed 0) unwound
  (signals 0) last-signal ddl-restart-p reported
  (relation-wait 0) (xid-wait 0) resources calls)

(defstruct flight-recorder
  "Hold a bounded ring for one backend without keeping that backend alive."
  id pid target frames stop-on samples call-sites installed
  (tag (gensym "PG-FLIGHT-"))
  (lock (sb-thread:make-mutex :name "pg flight recorder"))
  (started (flight-ticks)) (captured 0) triggered closed)

(defvar *flight-recorder* nil)
(defvar *flight-recorder-id* 0)
(defvar *recorded-frame* nil)

(defun new-flight-recorder (backend id capacity stop-on resources &optional count-calls)
  (check-type capacity (integer 1 1024))
  (when (and stop-on (not (and (stringp stop-on) (plpgsql-sqlstate-code-p stop-on))))
    (error "Expected a five-character SQLSTATE"))
  (make-flight-recorder :id id :pid (backend-pid backend)
                        :target (sb-ext:make-weak-pointer backend)
                        :frames (make-array capacity :initial-element nil)
                        :stop-on (copy-seq stop-on)
                        :call-sites (ecase count-calls
                                      ((nil) nil)
                                      (:index-only '(index-only-page-visible-p index-scan-heap-page
                                                     btree-scan-current-values)))
                        :samples (when resources (make-lock-observation))))

(defun publish-recorded-frame (recorder frame)
  "Publish a completed frame once. Never modify it again after this point."
  (sb-thread:with-mutex ((flight-recorder-lock recorder))
    (unless (or (flight-recorder-closed recorder) (flight-recorder-triggered recorder))
      (let* ((frames (flight-recorder-frames recorder))
             (count (flight-recorder-captured recorder))
             (trigger (flight-recorder-stop-on recorder)))
        (sb-sys:without-interrupts
          (setf (recorded-frame-sequence frame) (1+ count)
                (svref frames (mod count (length frames))) frame
                (flight-recorder-captured recorder) (1+ count)
                (flight-recorder-triggered recorder)
                (and trigger (equal trigger (recorded-frame-reported frame))))))))
  (values))

(defun close-flight-recorder (recorder)
  "Drop the ring on detach. An idle backend's stack can keep the recorder
itself reachable until its next dispatch, even across a full GC."
  (sb-thread:with-mutex ((flight-recorder-lock recorder))
    (setf (flight-recorder-closed recorder) t
          (flight-recorder-frames recorder) nil
          (flight-recorder-samples recorder) nil)))

(defun flight-microseconds (ticks)
  (round (* ticks 1000000) internal-time-units-per-second))

(defstruct recorded-resources
  (cpu (flight-ticks sb-unix:clock-thread-cputime-id))
  (bytes (sb-ext:get-bytes-consed)) (gc sb-ext:*gc-run-time*)
  (commit-calls 0) (commit-ticks 0) (commit-wal-bytes 0)
  counters)

(defun describe-flight-resources (usage)
  "Describe detached totals, or preserve the marker for an unavailable sample.
CPU time belongs to the target thread. Allocation and GC time are process-wide."
  (unless (recorded-resources-p usage) (return-from describe-flight-resources usage))
  (let ((totals (recorded-resources-counters usage)))
    (list :thread-cpu-us (flight-microseconds (recorded-resources-cpu usage))
          :process-bytes-consed (recorded-resources-bytes usage)
          :process-gc-us (flight-microseconds (recorded-resources-gc usage))
          :commit-calls (recorded-resources-commit-calls usage)
          :commit-us (flight-microseconds (recorded-resources-commit-ticks usage))
          :commit-wal-bytes (recorded-resources-commit-wal-bytes usage)
          :storage (loop for event in (storage-observation-events)
                         for i from 0 append (list event (svref totals i)))
          :mutexes (loop for class in (lock-observation-classes)
                         for i from (length (storage-observation-events)) by 2
                         for wait = (svref totals i)
                         for hold = (svref totals (1+ i))
                         unless (and (zerop wait) (zerop hold))
                           collect (list class :wait-us (flight-microseconds wait)
                                               :hold-us (flight-microseconds hold))))))

(defun describe-recorded-frame (frame)
  "Return only scalars and detached diagnostic data."
  (list :sequence (recorded-frame-sequence frame)
        :type (recorded-frame-type frame)
        :start-us (flight-microseconds (recorded-frame-started frame))
        :elapsed-us (flight-microseconds (recorded-frame-elapsed frame))
        :unwound (recorded-frame-unwound frame)
        :signals (recorded-frame-signals frame)
        :last-signal (copy-seq (recorded-frame-last-signal frame))
        :ddl-restart-available (recorded-frame-ddl-restart-p frame)
        :reported (copy-seq (recorded-frame-reported frame))
        :relation-wait-us (flight-microseconds (recorded-frame-relation-wait frame))
        :xid-wait-us (flight-microseconds (recorded-frame-xid-wait frame))
        :calls (copy-alist (recorded-frame-calls frame))
        :resources (describe-flight-resources (recorded-frame-resources frame))))

(defun describe-flight-recorder (recorder limit)
  "Capture the newest LIMIT completed frames, in chronological order.
A concurrent close either wins before the capture or leaves our copy intact."
  (check-type limit (integer 0 1024))
  (multiple-value-bind (captured triggered capacity recent)
      (sb-thread:with-mutex ((flight-recorder-lock recorder))
        (when (flight-recorder-closed recorder)
          (return-from describe-flight-recorder nil))
        (let* ((frames (flight-recorder-frames recorder))
               (capacity (length frames))
               (end (flight-recorder-captured recorder)))
          (values end (flight-recorder-triggered recorder) capacity
                  (loop for i from (- end (min limit capacity end)) below end
                        collect (svref frames (mod i capacity))))))
    (list :id (flight-recorder-id recorder) :pid (flight-recorder-pid recorder)
          :capacity capacity :captured captured :overwritten (max 0 (- captured capacity))
          :triggered triggered :frames (mapcar #'describe-recorded-frame recent))))

(defun flight-counter-indices ()
  "Lay out storage events, followed by one wait/hold pair per mutex class."
  (coerce (append (mapcar #'storage-observation-offset (storage-observation-events))
                  (loop for class in (lock-observation-classes)
                        for offset = (lock-observation-offset class)
                        append (list offset (+ offset +lock-duration-width+))))
          'simple-vector))

(defun finish-flight-resources (usage)
  "Replace the private sample array with detached totals before publication.
LOCK-OBSERVATION-SNAPSHOT also copies 640 histogram buckets and would
build lists on every dispatch."
  (let* ((cpu (flight-ticks sb-unix:clock-thread-cputime-id))
         (bytes (sb-ext:get-bytes-consed))
         (gc sb-ext:*gc-run-time*)
         (samples (recorded-resources-counters usage))
         (indices (load-time-value (flight-counter-indices) t))
         (totals (make-array (length indices))))
    (declare (type (simple-array (unsigned-byte 64) (*)) samples))
    (loop for index across indices for i from 0
          do (setf (svref totals i) (aref samples index)))
    (setf (recorded-resources-cpu usage) (- cpu (recorded-resources-cpu usage))
          (recorded-resources-bytes usage) (- bytes (recorded-resources-bytes usage))
          (recorded-resources-gc usage) (- gc (recorded-resources-gc usage))
          (recorded-resources-counters usage) totals)))

(defun record-frontend-frame (recorder next stream type-byte length-bytes payload)
  "Record one dispatch, including cleanup and nonlocal exits.
Only the target's own thread can use its samples or publish a frame.
Report :BUSY if another observer already owns the lock counters."
  (flet ((dispatch () (funcall next stream type-byte length-bytes payload)))
    (unless (and *backend* (eq *backend* (sb-ext:weak-pointer-value (flight-recorder-target recorder)))
                 (eq (backend-thread *backend*) sb-thread:*current-thread*)
                 (not *recorded-frame*)
                 (not (flight-recorder-closed recorder))
                 (not (flight-recorder-triggered recorder)))
      (return-from record-frontend-frame (dispatch)))
    (let* ((requested (flight-recorder-samples recorder))
           (samples (and requested (not *lock-observation*) (fill requested 0)))
           (start (flight-ticks))
           (usage (cond (samples (make-recorded-resources :counters samples))
                        (requested :busy)))
           (frame (make-recorded-frame :type (code-char type-byte) :unwound t :resources usage
                                       :calls (loop for name in (flight-recorder-call-sites recorder)
                                                    collect (cons name 0)))))
      (unwind-protect
           (let ((*recorded-frame* frame))
             (multiple-value-prog1
                 (if samples (let ((*lock-observation* samples)) (dispatch)) (dispatch))
               (setf (recorded-frame-unwound frame) nil)))
        (when samples (finish-flight-resources usage))
        (setf (recorded-frame-elapsed frame) (- (flight-ticks) start)
              (recorded-frame-started frame) (- start (flight-recorder-started recorder)))
        (publish-recorded-frame recorder frame)))))

(defun record-commit-call (next)
  "Measure COMMIT-TRANSACTION calls including exits that unwind.
The observed WAL is a subset of the frame total, even for an implicit commit."
  (let ((usage (and *recorded-frame* (recorded-frame-resources *recorded-frame*))))
    (if (recorded-resources-p usage)
        (let* ((samples (recorded-resources-counters usage))
               (slot (load-time-value (storage-observation-offset :wal-bytes)))
               (bytes (aref samples slot))
               (start (flight-ticks)))
          (unwind-protect (funcall next)
            (incf (recorded-resources-commit-calls usage))
            (incf (recorded-resources-commit-ticks usage) (- (flight-ticks) start))
            (incf (recorded-resources-commit-wal-bytes usage) (- (aref samples slot) bytes))))
        (funcall next))))

(defun record-relation-wait (next &optional deadline)
  (if *recorded-frame*
      (let ((event (backend-activity-wait-event *backend*))
            (start (flight-ticks)))
        (unwind-protect (funcall next deadline)
          (let ((ticks (- (flight-ticks) start)))
            (case event
              (:relation (incf (recorded-frame-relation-wait *recorded-frame*) ticks))
              (:transactionid (incf (recorded-frame-xid-wait *recorded-frame*) ticks))))))
      (funcall next deadline)))

(defun recorded-sqlstate (condition)
  (let ((state (and (typep condition 'pg-error) (pg-error-sqlstate condition))))
    (if (and (stringp state) (plpgsql-sqlstate-code-p state))
        (copy-seq state)
        "XX000")))

(defun record-error-signal (next &rest args)
  "Observe EREPORT before an outer handler can catch the condition.
Do not invoke a restart or retain a condition, restart, or message."
  (declare (dynamic-extent args))
  (if *recorded-frame*
      (handler-bind
          ((pg-error
             (lambda (condition)
               (incf (recorded-frame-signals *recorded-frame*))
               (setf (recorded-frame-last-signal *recorded-frame*) (recorded-sqlstate condition)
                     (recorded-frame-ddl-restart-p *recorded-frame*)
                     (not (null (find-restart 'stage-partition-ddl condition)))))))
        (apply next args))
      (apply next args)))

(defun record-error-response (next stream condition)
  "Record a SQLSTATE only after the ErrorResponse writer returns successfully."
  (multiple-value-prog1 (funcall next stream condition)
    (when *recorded-frame*
      (setf (recorded-frame-reported *recorded-frame*) (recorded-sqlstate condition)))))

(defun flight-recorder-backend-under-lock (pid)
  "Return only an admitted SQL backend under the registry mutex.
LOOKUP-BACKEND also includes provisional connections and WAL senders."
  (let ((backend (gethash pid *backend-registry*)))
    (when (and backend (eq :sql (gethash backend *backend-admission-classes*)))
      backend)))

(defun flight-recorder-backend (pid)
  (sb-thread:with-mutex (*backend-registry-lock*)
    (or (flight-recorder-backend-under-lock pid)
        (error "No admitted SQL backend for PID ~S" pid))))

(defun make-flight-call-counter (name)
  "Count entries through NAME's global function definition, including calls
that unwind. Pass all arguments and values through without retaining them."
  (lambda (next &rest args)
    (declare (dynamic-extent args))
    (when *recorded-frame*
      (let ((pair (assoc name (recorded-frame-calls *recorded-frame*))))
        (when pair (incf (cdr pair)))))
    (apply next args)))

(defun make-flight-recorder-hook-plan (recorder)
  ;; Install dispatch last and remove it first. An invocation already in
  ;; progress can finish, but cannot publish to a closed recorder.
  (let ((hooks
          (list (cons 'wait-for-relation-change #'record-relation-wait)
                (cons 'ereport #'record-error-signal)
                (cons 'ereport-fatal #'record-error-signal)
                (cons 'send-error-response #'record-error-response)
                (cons 'dispatch-frontend-frame
                      (lambda (next stream type header body)
                        (record-frontend-frame recorder next stream type header body))))))
    (dolist (name (flight-recorder-call-sites recorder))
      (push (cons name (make-flight-call-counter name)) hooks))
    (when (flight-recorder-samples recorder)
      (push (cons 'commit-transaction #'record-commit-call) hooks))
    hooks))

(defun detach-flight-recorder (recorder)
  "Close publication before removing this recorder's installed hooks."
  (close-flight-recorder recorder)
  (dolist (name (flight-recorder-installed recorder))
    (sb-int:unencapsulate name (flight-recorder-tag recorder)))
  (setf *flight-recorder* nil))

(defun start-flight-recorder (pid &key (capacity 64) stop-on (resources t) count-calls)
  "Attach to one SQL connection and return an ID for STOP-FLIGHT-RECORDER.
Set COUNT-CALLS to :INDEX-ONLY to count VM tests, heap page requests and
leaf reads. These wrappers also run on untargeted connections.
STOP-ON freezes the ring on a matching ErrorResponse inside dispatch.
A fatal error can unwind to the connection loop before it is sent. Stop
explicitly to remove the probes even after a freeze or disconnect."
  (call-with-reload-definitions
   (lambda ()
     (when *flight-recorder* (error "A flight recorder is already attached"))
     (let ((recorder (new-flight-recorder (flight-recorder-backend pid)
                                          (incf *flight-recorder-id*) capacity stop-on resources count-calls)))
       (sb-sys:without-interrupts
         (unwind-protect
              (progn
                (dolist (hook (make-flight-recorder-hook-plan recorder))
                  (let ((installed (cons (car hook) (flight-recorder-installed recorder))))
                    (sb-int:encapsulate (car hook) (flight-recorder-tag recorder) (cdr hook))
                    (setf (flight-recorder-installed recorder) installed)))
                (setf *flight-recorder* recorder)
                (flight-recorder-id recorder))
           (unless *flight-recorder* (detach-flight-recorder recorder))))))))

(defun current-flight-recorder (id)
  (when (and *flight-recorder* id (not (eql id (flight-recorder-id *flight-recorder*))))
    (error "Stale flight recorder ID"))
  *flight-recorder*)

(defun flight-recorder-snapshot (&key id (limit 32))
  "Return a detached snapshot, or NIL if no recorder is installed."
  (let* ((recorder (call-with-reload-definitions (lambda () (current-flight-recorder id))))
         (snapshot (when recorder (describe-flight-recorder recorder limit))))
    (when snapshot
      (let ((backend (lookup-backend (flight-recorder-pid recorder))))
        (list* :connected
               (and backend (eq backend (sb-ext:weak-pointer-value (flight-recorder-target recorder))))
               :stop-on (copy-seq (flight-recorder-stop-on recorder))
               snapshot)))))

(defun print-flight-snapshot (snapshot &optional (stream *standard-output*))
  "Print a compact timeline from a detached snapshot. Durations are in microseconds."
  (when snapshot
    (format stream "~&Recorder ~d on PID ~d, ~d captured, ~d overwritten~:[~;, frozen~]~%"
            (getf snapshot :id) (getf snapshot :pid)
            (getf snapshot :captured) (getf snapshot :overwritten) (getf snapshot :triggered))
    (format stream "    #  msg   wall us    CPU us   lock us  commit us    WAL B  commit B   raised  sent   DDL restart~%")
    (dolist (frame (getf snapshot :frames))
      (let* ((data (getf frame :resources))
             (usage (and (listp data) data)))
        (format stream "~5d  ~3s ~9d ~9@a ~9d  ~9@a ~8@a ~9@a   ~5a   ~5a  ~a~%"
                (getf frame :sequence) (getf frame :type) (getf frame :elapsed-us)
                (getf usage :thread-cpu-us "-")
                (+ (getf frame :relation-wait-us) (getf frame :xid-wait-us))
                (getf usage :commit-us "-") (getf (getf usage :storage) :wal-bytes "-")
                (getf usage :commit-wal-bytes "-")
                (or (getf frame :last-signal) "-") (or (getf frame :reported) "-")
                (if (getf frame :ddl-restart-available) "available" "-"))
        (when (getf frame :calls)
          (format stream "         ~{~a=~d~^  ~}~%"
                  (loop for (name . count) in (getf frame :calls) append (list name count)))))))
  (values))

(defun stop-flight-recorder (id)
  "Remove only this recorder's probes. Reject a stale handle."
  (check-type id (integer 1 *))
  (call-with-reload-definitions
   (lambda ()
     (let ((recorder (current-flight-recorder id)))
       (when recorder
         (sb-sys:without-interrupts (detach-flight-recorder recorder))
         :stopped)))))
