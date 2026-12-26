;;;; lwlock.lisp -- coarse locks for the MVP.

(in-package #:pg)

(defvar *write-lock* (sb-thread:make-mutex :name "pg write lock"))
(defvar *catalog-lock* (sb-thread:make-mutex :name "pg catalog lock"))
(defvar *buffer-lock* (sb-thread:make-mutex :name "pg buffer lock"))

(defconstant +mutex-spin-limit+ 64)

(defvar *backend-mutex-spins* nil
  "Per-session wait budget. Only frontend dispatch binds it to a count.")

(defun wait-for-brief-mutex-release (mutex)
  "Adapt like PostgreSQL's finish_spin_delay. A quick release restores the
budget, while a preempted owner or a single shared CPU makes it shrink."
  (loop repeat *backend-mutex-spins*
        do (sb-ext:spin-loop-hint)
           (unless (sb-thread:mutex-owner mutex)
             (setf *backend-mutex-spins* +mutex-spin-limit+)
             (return))
        finally (setf *backend-mutex-spins* (max 1 (- *backend-mutex-spins* 4)))))

(declaim (inline briefly-wait-for-mutex))

(defun briefly-wait-for-mutex (mutex)
  "Give a short critical section time to finish before entering a kernel wait.
Immediate blocking can cost more than the protected work. The owner is
only a hint. Callers still acquire the mutex normally."
  (when (and *backend-mutex-spins* (sb-thread:mutex-owner mutex))
    (wait-for-brief-mutex-release mutex))
  mutex)

(defvar *catalog-read-token* nil
  "Weak catalog identity shared by prepared scans until the next potential edit.")

(defvar *lock-observation* nil
  "Optional fixed-size counters for a controlled run across all backends.")

(defconstant +lock-duration-width+ 33)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun lock-observation-classes ()
    '(:write :catalog :smgr :wal-page :wal-publish :wal-snapshot :btree-write :smgr-io :page-content :heap-extension))

  (defun storage-observation-events ()
    '(:reads :writes :clean-hits :borrows :page-copies :page-reuse :wal-bytes :page-retries))

  (defun lock-observation-offset (kind)
    (* 2 +lock-duration-width+ (position kind (lock-observation-classes))))

  (defun storage-observation-offset (event)
    (+ (* 2 +lock-duration-width+ (length (lock-observation-classes)))
       (position event (storage-observation-events)))))

(defun make-lock-observation ()
  (make-array (+ (* 2 +lock-duration-width+ (length (lock-observation-classes)))
                 (length (storage-observation-events)))
              :element-type '(unsigned-byte 64) :initial-element 0))

(defun record-lock-sample (samples offset wait hold)
  "Record a completed acquisition after release. Each row starts with total
ticks, followed by a zero bucket and power-of-two ranges with an open tail."
  (declare (type (simple-array (unsigned-byte 64) (*)) samples)
           (type (and fixnum unsigned-byte) offset wait hold))
  (flet ((bucket (ticks)
           (1+ (min (- +lock-duration-width+ 2) (integer-length ticks)))))
    (let ((end (+ offset +lock-duration-width+)))
      (sb-sys:without-interrupts
        ;; The two bucket increments bracket both totals. Snapshot reads
        ;; them in reverse order to detect concurrent updates.
        (sb-ext:atomic-incf (aref samples (+ offset (bucket wait))))
        (sb-ext:atomic-incf (aref samples offset) wait)
        (sb-ext:atomic-incf (aref samples end) hold)
        (sb-ext:atomic-incf (aref samples (+ end (bucket hold)))))))
  (values))

(defun lock-observation-row (samples kind)
  "Copy a consistent row after disabling collection. A backend already
inside an observed scope can finish during the copy. Read completions
first and starts last. Equal counts imply that every start seen by
the reader was complete before it read the totals."
  (let* ((wait (lock-observation-offset kind))
         (hold (+ wait +lock-duration-width+)))
    (flet ((buckets (index)
             (loop for i from (1+ index) below (+ index +lock-duration-width+)
                   collect (aref samples i))))
      (loop repeat 1000
            for holds = (sb-thread:barrier (:read) (buckets hold))
            for total-wait = (aref samples wait)
            for total-hold = (sb-thread:barrier (:read) (aref samples hold))
            for waits = (buckets wait)
            when (= (reduce #'+ waits) (reduce #'+ holds))
              return (list kind total-wait waits total-hold holds)
            do (sb-thread:thread-yield)
            finally (error "Lock observation still changing for ~s" kind)))))

(defun lock-observation-snapshot (samples)
  "Return detached rows. Drain holders first for an exact cut across classes."
  (append
   (loop for kind in (lock-observation-classes)
         collect (lock-observation-row samples kind))
   (loop for event in (storage-observation-events)
         collect (list event (aref samples (storage-observation-offset event))))))

(defmacro note-storage-event (event &optional (count 1))
  (let ((samples (gensym "SAMPLES")))
    `(let ((,samples *lock-observation*))
       (when ,samples
         (sb-ext:atomic-incf (aref (the (simple-array (unsigned-byte 64) (*)) ,samples)
                                   ,(storage-observation-offset event))
                             ,count)))))

(defmacro with-lock-observation ((acquired releasing kind) &body body)
  "Bracket ownership with ACQUIRED and RELEASING. Include retries and spin
time in the wait. Charge the original counters after releasing ownership.
Scopes that do not reach RELEASING produce no sample."
  (let ((samples (gensym "SAMPLES"))
        (start (gensym "START"))
        (entered (gensym "ENTERED"))
        (end (gensym "END")))
    `(let* ((,samples *lock-observation*)
            (,start (when ,samples (get-internal-real-time)))
            (,entered nil)
            (,end nil))
       (flet ((,acquired ()
                (when ,samples (setf ,entered (get-internal-real-time))))
              (,releasing ()
                (when ,entered (setf ,end (get-internal-real-time)))))
         (declare (inline ,acquired ,releasing))
         (unwind-protect (progn ,@body)
           (when ,end
             (record-lock-sample ,samples ,(lock-observation-offset kind)
                                 (- ,entered ,start) (- ,end ,entered))))))))

(defmacro with-observed-mutex ((kind mutex &key (wait-p t)) &body body)
  (let ((acquired (gensym "ACQUIRED"))
        (releasing (gensym "RELEASING"))
        (run (gensym "RUN")))
    `(flet ((,run () ,@body))
       (declare (dynamic-extent #',run))
       (if *lock-observation*
           (with-lock-observation (,acquired ,releasing ,kind)
             (sb-thread:with-mutex (,mutex :wait-p ,wait-p)
               (,acquired)
               (unwind-protect (,run) (,releasing))))
           (sb-thread:with-mutex (,mutex :wait-p ,wait-p) (,run))))))

(defmacro with-catalog-read-lock (&body body)
  "Inspect the catalog under writer exclusion without invalidating prior reads.
Only use for operations that cannot edit shared descriptors."
  `(with-observed-mutex (:write (briefly-wait-for-mutex *write-lock*)) ,@body))

(defmacro with-write-lock (&body body)
  "Revoke saved dependency checks before editing, even if DDL later aborts."
  `(with-observed-mutex (:write (briefly-wait-for-mutex *write-lock*))
     (when *catalog-read-token*
       (setf *catalog-read-token* nil)
       (sb-thread:barrier (:write)))
     ,@body))

(defmacro with-write-lock-if-needed (&body body)
  "Execute BODY holding *WRITE-LOCK*, acquiring it only if not already held."
  (let ((thunk (gensym "THUNK")))
    `(flet ((,thunk () ,@body))
       (declare (dynamic-extent #',thunk))
       (if (sb-thread:holding-mutex-p *write-lock*)
           (,thunk)
           (with-write-lock (,thunk))))))

(defmacro with-catalog-lock (&body body)
  `(with-observed-mutex (:catalog *catalog-lock*) ,@body))

(defmacro with-write-catalog-locks (&body body)
  "Run BODY with the write lock acquired before the catalog lock."
  `(with-write-lock
     (with-catalog-lock ,@body)))

(defmacro with-buffer-lock (&body body)
  `(sb-thread:with-mutex (*buffer-lock*) ,@body))
