;;;; Admit, park and drain work while preserving ownership across nonlocal exits.

(in-package #:pg)

(defun random-cancel-key ()
  "Return a 32-bit cancel key from the operating system's entropy source."
  (with-open-file (stream #p"/dev/urandom"
                          :direction :input
                          :element-type '(unsigned-byte 8))
    (let ((bytes (make-array 4 :element-type '(unsigned-byte 8))))
      (unless (= (read-sequence bytes stream) (length bytes))
        (error "could not read a cancel key from /dev/urandom"))
      (bytes-to-u32 bytes 0))))

(defun cancel-key-matches-p (received expected)
  ;; Compare every byte before testing the accumulated difference. PostgreSQL's
  ;; procsignal.c uses timingsafe_bcmp for the same credential check.
  (let ((difference 0))
    (dotimes (i 4)
      (setf difference
            (logior difference
                    (logxor (ldb (byte 8 (* i 8)) received)
                            (ldb (byte 8 (* i 8)) expected)))))
    (zerop difference)))

(defun live-operation-lock-owned-p ()
  (eq (sb-thread:mutex-owner *live-operation-lock*)
      sb-thread:*current-thread*))

(defun call-with-live-operation-lock (function)
  "Call FUNCTION while owning the admission mutex, even across interrupts."
  (let ((acquired-p nil))
    (sb-sys:without-interrupts
      (sb-thread:grab-mutex (briefly-wait-for-mutex *live-operation-lock*))
      (setf acquired-p t)
      (unwind-protect
           (sb-sys:allow-with-interrupts (funcall function))
        (when (and acquired-p (live-operation-lock-owned-p))
          (sb-thread:release-mutex *live-operation-lock*))))))

(defmacro with-live-operation-lock (&body body)
  "Run BODY under the admission mutex without allocating a callback per frame."
  (let ((run (gensym "RUN-")))
    `(flet ((,run () ,@body))
       (declare (dynamic-extent #',run))
       (call-with-live-operation-lock #',run))))

(defun call-with-live-operation-lock-if-needed (function)
  "Call FUNCTION with the admission mutex, preserving any existing ownership."
  (sb-sys:without-interrupts
    (let ((already-owned-p (live-operation-lock-owned-p)))
      (unless already-owned-p
        (sb-thread:grab-mutex *live-operation-lock*))
      (unwind-protect
           (funcall function)
        (unless already-owned-p
          (when (live-operation-lock-owned-p)
            (sb-thread:release-mutex *live-operation-lock*))))))
  (values))

(defun live-operation-admitted-p (drain-p)
  "Return the lane admitted now, evaluating DRAIN-P under the gate lock.
The shutdown lane admits only a checked sender or its cleanup while normal
admission remains closed; the terminal fence closes every lane."
  (cond
    ((or *live-operation-terminal-shutdown* *physical-slot-cold-cleanup-owner*) nil)
    (*live-operation-admission-open* :normal)
    ((and *live-operation-shutdown-drain-open*
          *live-operation-shutdown-drain-check*
          (funcall *live-operation-shutdown-drain-check*))
     :shutdown-drain)
    ((and *live-operation-drain-open*
          (if (functionp drain-p) (funcall drain-p) drain-p))
     :drain)
    (t nil)))

(defvar *live-operation-cleanup-escape* nil)

(defun live-operation-cleanup-bypass-p ()
  "A frozen sender must wait for its own drain lane even during fast shutdown."
  (or *physical-slot-cold-cleanup-owner*
      (and (not *live-operation-shutdown-drain-check*)
           (fboundp 'shutdown-terminates-backends-p)
           (shutdown-terminates-backends-p))))

(defmacro with-live-operation-cleanup-fallback ((&body fallback) &body body)
  "Decide before admission and again on each wake. FALLBACK runs outside
the gate mutex and only before BODY has acquired an admission credit."
  (let ((done (gensym "CLEANUP-DONE-"))
        (wait (gensym "CLEANUP-WAIT-")))
    `(block ,done
       (block ,wait
         (flet ((escape () (return-from ,wait)))
           (when (live-operation-cleanup-bypass-p) (escape))
           (let ((*live-operation-cleanup-escape* #'escape))
             (return-from ,done (progn ,@body)))))
       ,@fallback)))

(defun wait-for-live-operation-admission (drain-p &optional backend)
  (when *live-operation-parked-p*
    (error "parked callbacks cannot enter live operations"))
  (with-live-operation-lock
    ;; Cleanup admission disables these checks so resource retirement can finish.
    (loop do (when (and *live-operation-cleanup-escape* (live-operation-cleanup-bypass-p))
               (funcall *live-operation-cleanup-escape*))
             (when (and *live-operation-check-cancel-p*
                        backend
                        (or (backend-termination-pending backend)
                            (backend-cancel-pending backend)))
               (check-for-interrupts))
          until (live-operation-admitted-p drain-p)
          do (when *live-operation-admission-wait-hook*
               (funcall *live-operation-admission-wait-hook*))
             (sb-thread:condition-wait *live-operation-cv*
                                       *live-operation-lock*)))
  (values))

(defun enter-live-operation-locked (lane backend)
  (when *live-operation-parked-p*
    (error "parked callbacks cannot enter live operations"))
  (sb-sys:without-interrupts
    (let ((next-count (1+ *live-operation-count*))
          (next-backend-count
            (when backend (1+ (gethash backend *live-operation-backend-counts* 0)))))
      (when backend
        (setf (gethash backend *live-operation-backend-counts*) next-backend-count))
      (setf *live-operation-count* next-count)))
  lane)

(defun try-enter-frontend-frame (backend token)
  "Publish one normal frame on its registered owner. Admission closes before
the closer takes each frame lock, so it either sees the credit or prevents
entry. A failed attempt leaves generation publication to the global path."
  (when (and *backend-mutex-spins* backend (not *live-operation-parked-p*))
    (sb-thread:with-mutex ((backend-frame-lock backend))
      (when (and (backend-frame-registered-p backend)
                 (eq (backend-thread backend) sb-thread:*current-thread*)
                 (not (backend-frame-token backend))
                 (not (backend-termination-pending backend))
                 ;; Drain predicates may run only under the global mutex.
                 *live-operation-admission-open*
                 (not *live-operation-terminal-shutdown*)
                 (not *physical-slot-cold-cleanup-owner*))
        (begin-backend-query-execution-locked backend)
        (setf (backend-frame-token backend) token)
        :normal))))

(defun adopt-frontend-frame-locked (backend)
  "Transfer a local credit to the global count with both locks held.
Like FastPathTransferRelationLocks, leave the original owner to release it."
  (when (backend-frame-token backend)
    (sb-sys:without-interrupts
      (enter-live-operation-locked :normal backend)
      (setf (backend-frame-token backend) nil))))

(defun adopt-frontend-frames ()
  "Census after closing admission under the global mutex. Registration
also uses that mutex and retirement transfers any remaining credit."
  (let ((backends (when (fboundp 'list-backends) (list-backends))))
    (dolist (backend backends backends)
      (sb-thread:with-mutex ((backend-frame-lock backend))
        (adopt-frontend-frame-locked backend)))))

(defun try-enter-live-operation (drain-p &optional backend start-query)
  "Count an operation if its admission lane remains open; never wait here."
  (with-live-operation-lock
    (sb-sys:without-interrupts
      (when start-query (begin-backend-query-execution-locked start-query))
      (when (and *live-operation-check-cancel-p*
                 backend
                 (or (backend-termination-pending backend)
                     (backend-cancel-pending backend)))
        (check-for-interrupts))
      (let ((lane (live-operation-admitted-p drain-p)))
        (when lane
          (enter-live-operation-locked lane backend))))))

(defun remove-live-operation-credit-under-lock (backend)
  (unless (plusp *live-operation-count*)
    (error "live operation count underflow"))
  (when backend
    (let ((count (gethash backend *live-operation-backend-counts*)))
      (unless (and count (plusp count))
        (error "live operation backend count underflow"))
      (if (= count 1)
          (remhash backend *live-operation-backend-counts*)
          (setf (gethash backend *live-operation-backend-counts*) (1- count)))))
  (decf *live-operation-count*)
  ;; The closer cannot finish while any active credit remains.
  (when (zerop *live-operation-count*)
    (notify-live-operation-drain))
  (values))

(defun release-live-operation-credit (backend &optional token)
  (let ((finished-p nil)
        (lock-acquired-p nil)
        (pending-interrupt nil))
    (loop until finished-p
          do (progn
               (handler-case
                   (sb-sys:without-interrupts
                     (let* ((local (and token backend (eq token (backend-frame-token backend))))
                            (lock (if local (backend-frame-lock backend) *live-operation-lock*)))
                       (when (sb-thread:grab-mutex lock :waitp nil)
                         (unwind-protect
                              ;; If adopted while taking the local lock, retry globally.
                              (when (or (not local) (eq token (backend-frame-token backend)))
                                (setf lock-acquired-p t)
                                (when token
                                  (unless (and (eq :active (live-operation-token-state token))
                                               (eq backend (live-operation-token-backend token)))
                                    (error "live operation cleanup token mismatch")))
                                (if local
                                    (setf (backend-frame-token backend) nil)
                                    (remove-live-operation-credit-under-lock backend))
                                (when token (setf (live-operation-token-state token) :released))
                                (setf finished-p t))
                           (sb-thread:release-mutex lock)))))
                 (error (condition)
                   (if lock-acquired-p (error condition)
                       (setf pending-interrupt condition))))
               (unless finished-p
                 (handler-case (sb-thread:thread-yield)
                   (error (condition) (setf pending-interrupt condition))))))
    (when pending-interrupt (error pending-interrupt)))
  (values))

(defun live-operation-parked-count ()
  (call-with-live-operation-lock
   (lambda () (hash-table-count *live-operation-parked*))))

(defun live-operation-parked-owners-under-quiescence ()
  "Copy parked ownership for the caller that owns closed, drained admission.

Validate each parked thread while holding the admission lock."
  (call-with-live-operation-lock
   (lambda ()
     (unless (and (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
                  (not *live-operation-drain-open*)
                  (zerop *live-operation-count*))
       (error "parked ownership census requires closed admission"))
     (loop for token being the hash-keys of *live-operation-parked*
           do (unless (and (eq :parked (live-operation-token-state token))
                           (sb-thread:thread-alive-p (live-operation-token-thread token)))
                (error "invalid parked operation owner"))
           collect (list token (live-operation-token-backend token)
                         (live-operation-token-thread token)
                         (copy-tree (live-operation-token-snapshot-owners token)))))))

(defun live-operation-parking-test-point (point token)
  (when *live-operation-parking-test-hook*
    (funcall *live-operation-parking-test-hook* point token)))

(defun capture-live-operation-snapshot-owners ()
  "Capture active enclosing registration tokens, generations and snapshots.

Hold the snapshot lock while reading their lifecycle state."
  (sb-thread:with-mutex (*snapshot-count-lock*)
    (loop for registration in (remove-duplicates *statement-snapshot-registrations* :test #'eq)
          do (unless (snapshot-registration-p registration)
               (error "invalid enclosing statement snapshot registration"))
             (when (snapshot-registration-releasing-p registration)
               (error "cannot park during snapshot release"))
          when (snapshot-registration-active-p registration)
            collect (list registration
                          (snapshot-registration-lifecycle-generation registration)
                          (snapshot-registration-snapshot registration)))))

(defun park-live-operation-under-lock (token owners)
  "Transfer the current operation's active credit to TOKEN under the gate lock.

The caller masks interrupts.  The operation retains one parked owner until its
credit is restored."
  (unless (and (eq token *live-operation-current-token*)
               (eq (live-operation-token-thread token) sb-thread:*current-thread*)
               (eq (live-operation-token-state token) :active))
    (error "parking requires the current active admission token"))
  (let ((backend (live-operation-token-backend token)))
    (when backend
      (sb-thread:with-mutex ((backend-frame-lock backend))
        (when (eq token (backend-frame-token backend))
          (adopt-frontend-frame-locked backend))))
    (unless (and (plusp *live-operation-count*)
                 (or (null backend) (plusp (gethash backend *live-operation-backend-counts* 0))))
      (error "parking requires the current active admission token")))
  (let ((published nil))
    (unwind-protect
         (progn
           (setf (gethash token *live-operation-parked*) t)
           (remove-live-operation-credit-under-lock (live-operation-token-backend token))
           (setf (live-operation-token-snapshot-owners token) owners
                 (live-operation-token-state token) :parked
                 published t)
           (incf *live-operation-park-generation*)
           (sb-thread:condition-broadcast *live-operation-cv*))
      (unless published (remhash token *live-operation-parked*)))))

(defun live-operation-resume-lane ()
  (if *live-operation-terminal-shutdown*
      (when (null *live-operation-quiescence-owner*) :terminal-cleanup)
      (live-operation-admitted-p t)))

(defun restore-live-operation-token (token)
  "Restore TOKEN's active credit before allowing its stack to unwind.

Defer interrupts while waiting for a resume lane.  Terminal cleanup waits for
any foreign quiescence owner to release the gate, then restores the credit
before signaling FATAL."
  (sb-sys:without-interrupts
    (let ((restored nil) (pending nil) (lane nil))
      (labels ((defer (condition)
                 (when (or (null pending) (fatal-error-p condition))
                   (setf pending condition))))
        (loop until restored
              do (handler-case
                     (sb-sys:allow-with-interrupts
                       (call-with-live-operation-lock
                        (lambda ()
                          (loop until (setf lane (live-operation-resume-lane))
                                do (sb-thread:condition-wait *live-operation-cv* *live-operation-lock*))
                          (sb-sys:without-interrupts
                            (unless (and (eq :parked (live-operation-token-state token))
                                         (gethash token *live-operation-parked*)
                                         (eq (live-operation-token-thread token) sb-thread:*current-thread*))
                              (error "parked admission ownership mismatch"))
                            (enter-live-operation-locked lane (live-operation-token-backend token))
                            (remhash token *live-operation-parked*)
                            (setf (live-operation-token-state token) :active
                                  (live-operation-token-lane token) lane
                                  (live-operation-token-snapshot-owners token) nil
                                  restored t)
                            (incf *live-operation-park-generation*)
                            (sb-thread:condition-broadcast *live-operation-cv*)))))
                   (pg-error (condition) (defer condition))
                   (sb-ext:timeout (condition) (defer condition)))))
      (setf *live-operation-current-lane* lane)
      (cond ((and pending (fatal-error-p pending)) (error pending))
            ((eq lane :terminal-cleanup)
             (ereport-fatal "57P01" "terminating connection due to administrator command"))
            (pending (error pending)))))
  (values))

(defun call-with-live-operation-parked (function)
  "Call FUNCTION while the current operation is parked, then restore its credit.

Detach owned SELECT index scans before capturing snapshots and parking admission.
The caller must make other suspended resources safe across concurrent work.  The
callback must not enter operation admission or access storage.  Cleanup restores
ownership on every exit."
  (let ((token *live-operation-current-token*))
    (unless (and (live-operation-token-p token) (plusp *live-operation-depth*)
                 (not *live-operation-parked-p*)
                 (eq :active (live-operation-token-state token)))
      (error "parking requires admitted work"))
    (when (live-operation-lock-owned-p)
      (error "cannot park while owning the admission mutex"))
    (detach-select-index-scans)
    (let ((owners (capture-live-operation-snapshot-owners)))
      (live-operation-parking-test-point :before-park token)
      (sb-sys:without-interrupts
        (unwind-protect
             (progn
               (call-with-live-operation-lock-if-needed
                (lambda () (park-live-operation-under-lock token owners)))
               (sb-sys:allow-with-interrupts
                 (let ((*live-operation-depth* 0) (*live-operation-parked-p* t))
                   (live-operation-parking-test-point :after-park token)
                   (funcall function))))
          (when (eq (live-operation-token-state token) :parked)
            (unwind-protect
                 (live-operation-parking-test-point :before-restore token)
              (restore-live-operation-token token))
            (unwind-protect
                 (live-operation-parking-test-point :after-restore token)
              (sb-sys:allow-with-interrupts
                (sb-sys:with-local-interrupts (values))))))))))

(defun call-with-select-frontend-write (stream function)
  "Park a lease-free standby SELECT while its own socket write may block.
The caller must finish all storage access and row encoding before FUNCTION.
An indexed SELECT keeps its live B-tree cursor: detaching at a buffered write
would spool the entire unread tail and could violate temp_file_limit. Other
frontend messages and mutations retain ordinary admission ownership."
  (if (and *select-frontend-output-p*
           (recovery-in-progress-p)
           *backend*
           (eq stream (backend-stream *backend*))
           (null *select-index-scans*)
           (null *btree-read-leases*)
           (live-operation-token-p *live-operation-current-token*)
           (plusp *live-operation-depth*)
           (not *live-operation-parked-p*)
           (eq :active (live-operation-token-state *live-operation-current-token*)))
      (call-with-live-operation-parked function)
      (funcall function)))

(defun leave-live-operation (&optional backend token)
  (unwind-protect
       (when (and token (eq :parked (live-operation-token-state token)))
         (restore-live-operation-token token))
    (release-live-operation-credit backend token)))

(defun finish-live-operation-drain ()
  ;; Called with *LIVE-OPERATION-LOCK* held. Drain work may finish an active
  ;; transaction when it is already needed to release an operation in flight,
  ;; but an idle transaction must not hold reload open while waiting for its
  ;; client to send another query.
  (loop while (plusp *live-operation-count*)
        do (wait-for-reload-condition *live-operation-cv* *live-operation-lock*
                                      *live-operation-drain-cancel-check*))
  ;; Close the drain lane atomically with observing an empty operation set.
  ;; Otherwise new drain work could overlap ASDF's function redefinitions.
  (setf *live-operation-drain-open* nil)
  (values))

(defun snapshot-live-operation-backends ()
  "Capture all cleanup targets and the narrower set eligible for transaction drain."
  (let ((drain-backends (make-hash-table :test #'eq))
        (cleanup-backends (make-hash-table :test #'eq)))
    (dolist (backend (adopt-frontend-frames))
      (setf (gethash backend cleanup-backends) t)
      (when (member (backend-state backend) '(:in-progress :aborted))
        (setf (gethash backend drain-backends) t)))
    (maphash (lambda (backend count)
               (when (plusp count)
                 (setf (gethash backend cleanup-backends) t
                       (gethash backend drain-backends) t)))
             *live-operation-backend-counts*)
    (values (loop for backend being the hash-keys of drain-backends collect backend)
            (loop for backend being the hash-keys of cleanup-backends collect backend))))

(defun capture-live-operation-cancel-target (body)
  "Capture the active query named by BODY under the closed gate.
The closer has already adopted local frames before releasing the gate lock."
  (let* ((pid (bytes-to-u32 body 4))
         (key (bytes-to-u32 body 8))
         (backend (lookup-backend pid)))
    (when (and backend
               (integerp (backend-cancel-key backend))
               (cancel-key-matches-p key (backend-cancel-key backend)))
      (let ((generation (backend-active-query-generation backend)))
        (when generation (cons backend generation))))))

(defun try-enter-live-operation-cancel-request (body backend)
  "Atomically admit or defer BODY while owning the admission lock."
  (when *live-operation-parked-p*
    (error "parked callbacks cannot admit or defer cancel requests"))
  (call-with-live-operation-lock
   (lambda ()
     (when *live-operation-cancel-request-admission-hook*
       (funcall *live-operation-cancel-request-admission-hook*))
     (let ((lane (live-operation-admitted-p t)))
       (cond
         (lane
          (enter-live-operation-locked lane backend))
         ((and (not *live-operation-admission-open*)
               (not *live-operation-drain-open*))
          (let ((target (capture-live-operation-cancel-target body)))
            (when target
              (push target *live-operation-pending-cancel-requests*))
            (if target :queued :ignored)))
         (t nil))))))

(defun apply-pending-live-operation-cancel-requests ()
  "Apply deferred requests only to the query active when each arrived."
  (let ((requests (nreverse *live-operation-pending-cancel-requests*)))
    (setf *live-operation-pending-cancel-requests* nil)
    (dolist (target requests)
      ;; Query start/end and request capture use this lock too. The generation check
      ;; prevents an idle cancel from leaking into a later command on this PID.
      (ignore-errors
       (let ((backend (car target))
             (generation (cdr target)))
         (when (eql generation (backend-active-query-generation backend))
           (setf (backend-cancel-pending backend) t)
           (sb-thread:condition-broadcast *live-operation-cv*))))))
  (values))

(defun restore-live-operation-admission (owner)
  (call-with-live-operation-lock-if-needed
   (lambda ()
     (when (eq *live-operation-quiescence-owner* owner)
       (apply-pending-live-operation-cancel-requests)
       (setf *live-operation-quiescence-owner* nil
             *live-operation-quiescence-owner-thread* nil
             *live-operation-drain-backends* nil
             *live-operation-cleanup-backends* nil
             *live-operation-drain-open* nil
             *live-operation-admission-open* (not *live-operation-terminal-shutdown*))
       (sb-thread:condition-broadcast *live-operation-cv*)))))

(defun fence-live-operation-shutdown ()
  "Close admission and wait for both active and parked operations to drain.

The primary finalizer separately holds reload exclusion."
  (when *live-operation-parked-p*
    (error "parked callbacks cannot start a shutdown fence"))
  (when (plusp *live-operation-depth*)
    (error "shutdown fence requires an unadmitted caller"))
  (call-with-live-operation-lock
   (lambda ()
     (when (and (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
                (plusp (hash-table-count *live-operation-parked*)))
       (error "release owned quiescence before draining parked shutdown cleanup"))
     (sb-sys:without-interrupts
       (setf *live-operation-terminal-shutdown* t
             *live-operation-admission-open* nil
             *live-operation-drain-open* nil
             *live-operation-shutdown-drain-open* nil)
       (adopt-frontend-frames)
       (sb-thread:condition-broadcast *live-operation-cv*))
     (loop while (or (plusp *live-operation-count*)
                     (plusp (hash-table-count *live-operation-parked*)))
           do (sb-thread:condition-wait *live-operation-cv* *live-operation-lock*))))
  (values))

(defun close-live-operation-admission (owner)
  (when (plusp *live-operation-depth*)
    (error "cannot reload from inside a live operation"))
  (unless owner (error "live-operation admission requires an owner"))
  (call-with-live-operation-lock
   (lambda ()
     (loop while *live-operation-quiescence-owner*
           do (when (eq *live-operation-quiescence-owner-thread*
                        sb-thread:*current-thread*)
                (error "nested live-operation quiescence is not allowed"))
              (wait-for-reload-condition *live-operation-cv* *live-operation-lock*
                                         *live-operation-drain-cancel-check*))
     (let ((finished-p nil))
       ;; Do not allow an asynchronous interrupt between claiming the gate and
       ;; installing the cleanup that releases it.
       (sb-sys:without-interrupts
         (setf *live-operation-quiescence-owner* owner
               *live-operation-quiescence-owner-thread* sb-thread:*current-thread*
               *live-operation-admission-open* nil
               *live-operation-drain-open* t)
         (unwind-protect
              (sb-sys:allow-with-interrupts
                (multiple-value-bind (drain cleanup) (snapshot-live-operation-backends)
                  (setf *live-operation-drain-backends* drain
                        *live-operation-cleanup-backends* cleanup))
                (finish-live-operation-drain)
                (setf finished-p t))
           ;; CONDITION-WAIT may unwind with the mutex held or released. Restore
           ;; the gate only after reacquiring it and confirming our ownership.
           (unless finished-p
             (restore-live-operation-admission owner)))))))
  (values))

(defun open-live-operation-admission (owner)
  (when *live-operation-before-open-hook*
    (funcall *live-operation-before-open-hook*))
  (call-with-live-operation-lock
   (lambda ()
     ;; A failed nested close must not release a different invocation's gate.
     (when (and owner (eq *live-operation-quiescence-owner* owner))
       (apply-pending-live-operation-cancel-requests)
       (sb-sys:without-interrupts
         (setf *live-operation-quiescence-owner* nil
               *live-operation-quiescence-owner-thread* nil
               *live-operation-drain-backends* nil
               *live-operation-cleanup-backends* nil
               *live-operation-drain-open* nil
               *live-operation-admission-open* (not *live-operation-terminal-shutdown*))
         (sb-thread:condition-broadcast *live-operation-cv*)))))
  (values))

(defmacro with-live-operation-internal
    ((drain-p &key check-cancel-p (wait-p t) start-query) &body body)
  ;; START-QUERY supplies the backend whose generation this admission
  ;; publishes. Its caller must already have installed query cleanup.
  (let ((outermost (gensym "OUTERMOST-"))
        (admitted (gensym "ADMITTED-"))
        (backend (gensym "BACKEND-"))
        (start (gensym "START-QUERY-"))
        (token (gensym "TOKEN-"))
        (drain-test (gensym "DRAIN-TEST-"))
        (operation-block (gensym "LIVE-OPERATION-")))
    `(let* ((,outermost (zerop *live-operation-depth*))
            (,backend *backend*)
            (,token (when ,outermost
                      (make-live-operation-token :backend ,backend :thread sb-thread:*current-thread*)))
            (,drain-test ,(when drain-p `(lambda () ,drain-p)))
            ,@(when start-query `((,start ,start-query)))
            (,admitted nil)
            (*live-operation-check-cancel-p* ,check-cancel-p))
       (if ,outermost
           (block ,operation-block
             (loop
               (sb-sys:without-interrupts
                 ;; Publish once. A retry must preserve cancellation and generation.
                 (setf ,admitted
                       ,(if start-query
                            `(or (and ,start (eq ,start ,backend)
                                      (try-enter-frontend-frame ,backend ,token))
                                 (try-enter-live-operation ,drain-test ,backend (shiftf ,start nil)))
                            `(try-enter-live-operation ,drain-test ,backend)))
                 (unless (or ,admitted ,wait-p)
                   (return-from ,operation-block nil))
                 (when ,admitted
                   (setf (live-operation-token-state ,token) :active
                         (live-operation-token-lane ,token) ,admitted)
                   (return-from ,operation-block
                     (unwind-protect
                          (sb-sys:allow-with-interrupts
                            (let ((*live-operation-depth* (1+ *live-operation-depth*))
                                  (*live-operation-current-lane* ,admitted)
                                  (*live-operation-current-token* ,token)
                                  (*live-operation-cleanup-escape* nil))
                              (progn ,@body)))
                       (leave-live-operation ,backend ,token)))))
               ;; A failed attempt holds no credit. Recheck under the mutex
               ;; before sleeping, then retry in case the lane closed again.
               (wait-for-live-operation-admission ,drain-test ,backend)))
           (let ((*live-operation-depth* (1+ *live-operation-depth*)))
             ,@(when start-query `((when ,start (begin-backend-query-execution ,start))))
             (progn ,@body))))))

(defmacro with-live-operation (&body body)
  "Run BODY while protecting its function definitions from a live reload."
  `(with-live-operation-internal (nil) ,@body))

(defmacro with-live-operation-if-admitted (&body body)
  "Run BODY without waiting for admission. Nested calls inherit the current
operation and its lane, including a drain lane."
  `(with-live-operation-internal (nil :wait-p nil) ,@body))

(defmacro with-live-operation-shutdown-cleanup (&body body)
  "Run fatal connection cleanup without waiting during backend-terminating shutdown.

Use only for sending a fatal response and releasing connection resources; this
lane must not run query or storage work."
  `(if (or *physical-slot-cold-cleanup-owner*
           (and (fboundp 'shutdown-terminates-backends-p)
                (shutdown-terminates-backends-p)))
       (progn ,@body)
       (with-live-operation-captured-backend-cleanup ,@body)))

(defmacro with-live-operation-transaction-drain (&body body)
  "Run work from a backend transaction that is already in progress."
  `(with-live-operation-internal
       ((and *backend*
             (member *backend* *live-operation-drain-backends* :test #'eq)
             (member (backend-state *backend*) '(:in-progress :aborted))))
     ,@body))

(defmacro with-live-operation-cancel-request ((request) &body body)
  "Count CancelRequest work during drain, deferring only an active query target."
  (let ((request-value (gensym "CANCEL-REQUEST-"))
        (backend (gensym "BACKEND-"))
        (decision (gensym "DECISION-"))
        (outermost (gensym "OUTERMOST-"))
        (block-name (gensym "CANCEL-REQUEST-BLOCK-")))
    `(let ((,request-value ,request)
           (,backend *backend*)
           (,outermost (zerop *live-operation-depth*)))
       (if (not ,outermost)
           (let ((*live-operation-depth* (1+ *live-operation-depth*))
                 (*live-operation-check-cancel-p* nil))
             (progn ,@body))
           (block ,block-name
             (loop
               (let ((,decision nil))
                 ;; Admission and deferral are one locked decision. If admission
                 ;; reopens, this request either enters first or queues its exact
                 ;; query target before any awakened waiter can acquire the lock.
                 (sb-sys:without-interrupts
                   (let ((*live-operation-check-cancel-p* nil))
                     (setf ,decision
                           (try-enter-live-operation-cancel-request
                            ,request-value ,backend)))
                   (cond
                     ((member ,decision '(:queued :ignored))
                      (return-from ,block-name ,decision))
                     (,decision
                      (return-from ,block-name
                        (unwind-protect
                             (sb-sys:allow-with-interrupts
                               (let ((*live-operation-depth* 1)
                                     (*live-operation-current-lane* ,decision)
                                     (*live-operation-check-cancel-p* nil))
                                 (progn ,@body)))
                          (leave-live-operation ,backend)))))))))))))

(defun capture-shutdown-drain-check ()
  (when (fboundp 'wal-sender-shutdown-cleanup-check)
    (wal-sender-shutdown-cleanup-check *backend*)))

(defun captured-backend-cleanup-p ()
  (and *backend*
       (or (member *backend* *live-operation-cleanup-backends* :test #'eq)
           (member *backend* *live-operation-drain-backends* :test #'eq))))

(defmacro with-live-operation-captured-backend-cleanup (&body body)
  "Run backend bookkeeping for a session connected when reload closed admission."
  `(let ((*live-operation-shutdown-drain-check*
           (or (capture-shutdown-drain-check) *live-operation-shutdown-drain-check*)))
     (with-live-operation-internal ((captured-backend-cleanup-p))
       ,@body)))

(defmacro with-live-operation-backend-shutdown-cleanup ((backend) &body body)
  "Admit final I/O and bookkeeping for a backend that has left command processing."
  `(let* ((*backend* ,backend)
          (*exiting-backend* *backend*)
          (*live-operation-shutdown-drain-check*
            (unless *physical-slot-cold-cleanup-owner* (capture-shutdown-drain-check))))
     (with-live-operation-cleanup-fallback ((progn ,@body))
       ;; A frozen sender may use only its designated shutdown lane during drain.
       (with-live-operation-internal
           ((and (not *live-operation-shutdown-drain-check*) (captured-backend-cleanup-p)))
         ,@body))))

(defmacro with-live-operation-query-state-cleanup (&body body)
  "Clear query admission state without waiting during backend-terminating shutdown."
  `(with-live-operation-shutdown-cleanup ,@body))

(defmacro with-live-operation-query-dispatch ((drain-command-p &key start-query) &body body)
  "Admit transaction-ending commands from captured transactions during drain."
  `(with-live-operation-internal
       ((and ,drain-command-p
             *backend*
             (member *backend* *live-operation-drain-backends* :test #'eq)
             (member (backend-state *backend*) '(:in-progress :aborted)))
        :check-cancel-p t :start-query ,start-query)
     ,@body))

(defmacro with-live-operation-quiescence (&body body)
  "Run BODY after existing live operations drain and before new ones enter."
  (let ((owner (gensym "LIVE-OPERATION-QUIESCENCE-")))
    `(let ((,owner (gensym "LIVE-OPERATION-QUIESCENCE-OWNER-")))
       (unwind-protect
            (progn
              (close-live-operation-admission ,owner)
              ,@body)
         (open-live-operation-admission ,owner)))))

(defun check-live-operation-startup-quiescence (owner)
  "Check OWNER and thread under the admission mutex and return OWNER.
Require closed lanes, no shutdown, and no active, parked or nested operation."
  (call-with-live-operation-lock
   (lambda ()
     (unless (and owner (eq owner *live-operation-quiescence-owner*)
                  (eq sb-thread:*current-thread* *live-operation-quiescence-owner-thread*)
                  (not *live-operation-admission-open*) (not *live-operation-drain-open*)
                  (not *live-operation-shutdown-drain-open*) (not *live-operation-terminal-shutdown*)
                  (zerop *live-operation-depth*) (not *live-operation-parked-p*)
                  (zerop *live-operation-count*) (zerop (hash-table-count *live-operation-parked*)))
       (error "startup requires its owned, fully drained admission gate"))
     owner)))

(defun call-with-live-operation-startup-quiescence (function)
  "Call FUNCTION with the gate owner token outside the admission mutex.
Acquire the gate or borrow the current thread's existing owner; check it before
and after FUNCTION and preserve its values.  Unwind releases only an acquired gate."
  (when (or (plusp *live-operation-depth*) *live-operation-parked-p*)
    (error "startup quiescence requires an unadmitted, unparked caller"))
  (labels ((invoke (owner)
             (check-live-operation-startup-quiescence owner)
             (multiple-value-prog1 (funcall function owner)
               (check-live-operation-startup-quiescence owner))))
    (let ((owner
            (call-with-live-operation-lock
             (lambda ()
               (when *live-operation-terminal-shutdown*
                 (error "startup cannot enter terminal shutdown admission"))
               (when (eq sb-thread:*current-thread* *live-operation-quiescence-owner-thread*)
                 (or *live-operation-quiescence-owner*
                     (error "startup admission owner is missing")))))))
      (if owner
          (invoke owner)
          (with-live-operation-quiescence
            (invoke *live-operation-quiescence-owner*))))))

(defun call-with-live-operation (function &optional (wait-p t))
  "Run FUNCTION under ordinary reload admission, optionally skipping a closed gate."
  (if wait-p
      (with-live-operation (funcall function))
      (with-live-operation-if-admitted (funcall function))))
