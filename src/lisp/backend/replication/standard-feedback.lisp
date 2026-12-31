;;;; Track logical COPY feedback, flush boundaries and shutdown admission.

(in-package #:pg)

(defconstant +standard-stream-boundary-limit+ 1024)

(define-condition standard-replication-timeout (error) ())

(defstruct standard-stream
  stream socket slot-name slot-object publication-names
  emit-floor scan-cursor safe-frontier reported-flush restart-floor
  (pending-boundaries nil) pending-tail (pending-count 0)
  (input (make-array 39 :element-type '(unsigned-byte 8)))
  (input-count 0) input-length stop-reason reply-p raw-partial-p
  (last-send-time (get-internal-real-time))
  (last-reply-time (get-internal-real-time)))

(defun standard-note-frontier (state boundary &optional catalog-evidence)
  "Track only fully sent/filtered batch boundaries, bounded independently of WAL."
  (let ((confirmed (wal-replication-slot-confirmed-flush-lsn
                    (standard-stream-slot-object state))))
    (setf (standard-stream-safe-frontier state)
          (max boundary (standard-stream-safe-frontier state)))
    (if (<= boundary confirmed)
        (setf (standard-stream-restart-floor state)
              (max boundary (standard-stream-restart-floor state)))
        (let ((entry (list (cons boundary catalog-evidence))))
          (when (>= (standard-stream-pending-count state) +standard-stream-boundary-limit+)
            (error "standard replication boundary queue is full"))
          (if (standard-stream-pending-tail state)
              (setf (cdr (standard-stream-pending-tail state)) entry)
              (setf (standard-stream-pending-boundaries state) entry))
          (setf (standard-stream-pending-tail state) entry)
          (incf (standard-stream-pending-count state))))))

(defun standard-acknowledge-flush (state)
  "Persist exact flush with its aligned floor before retiring boundary entries."
  (let* ((slot (standard-stream-slot-object state))
         (flush (min (standard-stream-reported-flush state)
                     (standard-stream-safe-frontier state)))
         (safe (standard-stream-safe-frontier state))
         (remaining (standard-stream-pending-boundaries state))
         (floor (standard-stream-restart-floor state))
         (count (standard-stream-pending-count state))
         (catalog-evidence nil))
    (when (and (> flush (wal-replication-slot-confirmed-flush-lsn slot)) (<= flush safe))
      (loop while remaining
            do (destructuring-bind (boundary . snapshots) (first remaining)
                 (dolist (evidence snapshots)
                   (when (and (<= (car evidence) flush)
                              (or (null catalog-evidence)
                                  (> (cdr evidence) (cdr catalog-evidence))))
                     (setf catalog-evidence evidence)))
                 (when (> boundary flush) (return))
                 (setf floor boundary)
                 (pop remaining)
                 (decf count)))
      (logical-test-failpoint :before-slot-acknowledgment (standard-stream-slot-name state) flush)
      (wal-acknowledge-standard-replication-slot
       (standard-stream-slot-name state) flush floor safe catalog-evidence)
      (setf (standard-stream-pending-boundaries state) remaining
            (standard-stream-pending-count state) count
            (standard-stream-restart-floor state) floor)
      (unless remaining (setf (standard-stream-pending-tail state) nil)))))

(defun standard-accept-feedback (state payload)
  "Use flush alone; native apply/write may differ and resume claims may lead scans."
  (unless (and (= (length payload) 34) (= (aref payload 0) (char-code #\r))
               (member (aref payload 33) '(0 1)))
    (ereport-fatal "08P01" "invalid standard standby status"))
  (let ((flush (replication-read-u64 payload 9)))
    (when (> flush (max (standard-stream-safe-frontier state)
                        (standard-stream-emit-floor state)))
      (ereport "22023" "standby flush is past sent or requested replication progress"))
    (setf (standard-stream-reported-flush state)
          (max flush (standard-stream-reported-flush state))
          (standard-stream-last-reply-time state) (get-internal-real-time))
    (when (= (aref payload 33) 1) (setf (standard-stream-reply-p state) t))
    (prog1 (standard-acknowledge-flush state)
      (wal-sender-note-reply *wal-sender*
                             (replication-read-u64 payload 1) flush
                             (replication-read-u64 payload 17)
                             (replication-read-i64 payload 25)))))

(defun standard-stream-check (state &key (check-timeout t))
  (check-for-interrupts)
  (sb-thread:with-mutex (*wal-lock*)
    (wal-check-healthy)
    (let ((slot (gethash (standard-stream-slot-name state) *wal-replication-slots*)))
      (unless (and (eq slot (standard-stream-slot-object state))
                   (eq (wal-replication-slot-active-owner slot) *wal-logical-slot-owner*))
        (ereport "55006" "standard replication slot is no longer owned"))
      (when (eq (wal-replication-slot-wal-status slot) :lost)
        (ereport "55000" "standard replication slot has lost its WAL"))))
  (when (and check-timeout
             (> (- (get-internal-real-time) (standard-stream-last-reply-time state))
                (* 60 internal-time-units-per-second)))
    (error 'standard-replication-timeout)))

(defun standard-input-ready-p (state)
  ;; Retain fd-stream read-ahead from the command parser. With one byte reader,
  ;; readiness guarantees the next read never waits for the rest of a frame.
  (or (listen (standard-stream-stream state))
      (sb-sys:wait-until-fd-usable
       (sb-bsd-sockets:socket-file-descriptor (standard-stream-socket state))
       :input 0 nil)))

(defun standard-input-header-length (bytes)
  (let ((type (code-char (aref bytes 0)))
        (length (bytes-to-u32 bytes 1)))
    (unless (case type
              (#\d (= length 38))
              ((#\c #\X) (= length 4)))
      (ereport-fatal "08P01" "invalid frontend frame in standard CopyBoth mode"))
    (1+ length)))

(defun standard-read-feedback-frame (state &key (accept-feedback #'standard-accept-feedback) (allow-copy-done t))
  "Consume at most one frame, retaining partial input and following command bytes."
  (when (standard-stream-stop-reason state)
    (return-from standard-read-feedback-frame nil))
  (let ((bytes (standard-stream-input state)))
    (loop while (standard-input-ready-p state)
          for byte = (read-byte (standard-stream-stream state) nil nil)
          do (unless byte
               (when (plusp (standard-stream-input-count state))
                 (ereport-fatal "08P01" "truncated standard replication feedback"))
               (setf (standard-stream-stop-reason state) :disconnect)
               (return nil))
             (setf (aref bytes (standard-stream-input-count state)) byte)
             (incf (standard-stream-input-count state))
             (when (= (standard-stream-input-count state) 5)
               (setf (standard-stream-input-length state)
                     (standard-input-header-length bytes)))
             (when (eql (standard-stream-input-count state)
                        (standard-stream-input-length state))
               (case (code-char (aref bytes 0))
                 (#\d (funcall accept-feedback state (subseq bytes 5 39)))
                 (#\c
                  (unless allow-copy-done
                    (ereport-fatal "08P01" "expected a standby status update in CopyBoth mode"))
                  (setf (standard-stream-stop-reason state) :done))
                 (#\X
                  (unless allow-copy-done
                    (ereport-fatal "08P01" "expected a standby status update in CopyBoth mode"))
                  (setf (standard-stream-stop-reason state) :disconnect)))
               (setf (standard-stream-input-count state) 0
                     (standard-stream-input-length state) nil)
               (return t)))))

(defun standard-poll-feedback (state)
  (wal-sender-shutdown-observe)
  (with-live-operation
    (standard-stream-check state)
    (loop repeat 16
          while (and (not (standard-stream-stop-reason state))
                     (standard-read-feedback-frame state)))))

(defun standard-poll-shutdown-completion (state)
  "Keep validating the released slot while the shutdown completion is written."
  (check-for-interrupts)
  (unless (eq :shutdown (standard-stream-stop-reason state))
    (error "logical shutdown completion has no shutdown reason"))
  (wal-sender-check-logical-shutdown-completion (standard-stream-slot-object state)))
