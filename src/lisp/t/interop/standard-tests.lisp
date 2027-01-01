(in-package #:pg-interop-tests)

(defvar *standard-stream-test-boundaries* nil)

(defvar *standard-stream-test-feedback* nil)

(defun call-with-owned-standard-stream (function)
  (call-with-standard-slot-fixture
   (lambda ()
     (pg::create-standard-logical-slot "native_slot" :nothing)
     (let ((*standard-stream-test-boundaries* nil)
           (*standard-stream-test-feedback* nil))
       (setf *standard-stream-test-boundaries*
             (pg::with-write-lock
               (loop for xid from 9 to 11 collect
                                          (pg::wal-commit-transaction xid #'values :source-id 'standard-stream-fixture))))
       (destructuring-bind (first second end) *standard-stream-test-boundaries*
         (let ((write (- end 10)) (flush (1+ first)) (apply (- end 5)))
           (assert (< *standard-slot-test-boundary* first flush second write apply end))
           (setf *standard-stream-test-feedback* (list write flush apply))))
       (pg::call-with-logical-replication-slot
        "native_slot"
        (lambda (slot)
          (let ((pg::*wal-logical-slot-read-progress*
                  (third *standard-stream-test-boundaries*)))
            (funcall function
                     (pg::make-standard-stream
                      :slot-name "native_slot" :slot-object slot
                      :emit-floor pg::*wal-logical-slot-read-progress*
                      :scan-cursor *standard-slot-test-boundary*
                      :safe-frontier *standard-slot-test-boundary*
                      :reported-flush *standard-slot-test-boundary*
                      :restart-floor *standard-slot-test-restart*)
                     slot))))))))

(defun standard-test-feedback (write flush apply &optional reply)
  (let ((payload (pg::make-payload)))
    (pg::payload-push-byte payload (char-code #\r))
    (pg::replication-push-u64 payload write)
    (pg::replication-push-u64 payload flush)
    (pg::replication-push-u64 payload apply)
    (pg::replication-push-i64 payload 0)
    (pg::payload-push-byte payload (if reply 1 0))
    payload))

(deftest standard-feedback-resume-and-unaligned-confirmation
    (call-with-owned-standard-stream
     (lambda (state slot)
       (destructuring-bind (first second end) *standard-stream-test-boundaries*
         (destructuring-bind (write flush apply) *standard-stream-test-feedback*
           (pg::standard-accept-feedback state
                                         (standard-test-feedback write flush apply t))
           (ok (= *standard-slot-test-boundary*
                  (pg::wal-replication-slot-confirmed-flush-lsn slot)))
           (ok (pg::standard-stream-reply-p state))
           (pg::standard-note-frontier state first)
           (pg::standard-acknowledge-flush state)
           (ok (= first (pg::wal-replication-slot-confirmed-flush-lsn slot))
               "a lost-feedback resume claim confirms only the safely scanned prefix")
           (ok (= *standard-slot-test-restart* (pg::wal-replication-slot-restart-lsn slot))
               "the pre-boundary active XID still pins its earlier WAL")
           (clrhash (pg::wal-replication-slot-pending-xids slot))
           (pg::standard-note-frontier state second (list (cons second 43) (cons flush 42)))
           (ok (not (eql 42 (pg::wal-replication-slot-catalog-xmin slot))))
           (pg::standard-acknowledge-flush state)
           (ok (= flush (pg::wal-replication-slot-confirmed-flush-lsn slot)))
           (ok (= first (pg::wal-replication-slot-restart-lsn slot))
               "an interior flush retains an aligned restart floor")
           (let ((decoded (pg::wal-read-replication-slot
                           (pg::wal-replication-slot-path "native_slot"))))
             (ok (= flush (pg::wal-replication-slot-confirmed-flush-lsn decoded)))
             (ok (= first (pg::wal-replication-slot-restart-lsn decoded)))
             (ok (= 42 (pg::wal-replication-slot-catalog-xmin decoded)))
             (ok (= 42 (pg::wal-replication-slot-catalog-xmin slot))))
           (pg::standard-accept-feedback state (standard-test-feedback 0 0 0))
           (ok (= flush (pg::wal-replication-slot-confirmed-flush-lsn slot)))
           (ok (equal (list (list second (cons second 43) (cons flush 42)))
                      (pg::standard-stream-pending-boundaries state)))
           (ok (equal "22023"
                      (sqlstate-of
                       (pg::standard-accept-feedback
                        state (standard-test-feedback (1+ end) (1+ end) (1+ end)))))))))))

(deftest standard-feedback-status-keeps-logical-positions-independent
    (call-with-owned-standard-stream
     (lambda (state slot)
       (let* ((pg::*wal-sender-registry* (make-hash-table :test #'eq))
              (backend (pg::make-backend :pid 2350 :replication-mode :database))
              (pg::*wal-sender* (pg::wal-sender-register backend))
              (write (first *standard-stream-test-feedback*))
              (flush (second *standard-stream-test-feedback*))
              (apply (third *standard-stream-test-feedback*)))
         (unwind-protect
              (progn
                (pg::standard-accept-feedback state (standard-test-feedback write flush apply))
                (let ((snapshot (first (pg::wal-sender-snapshots))))
                  (ok (= write (getf snapshot :write-lsn)))
                  (ok (= flush (getf snapshot :flush-lsn)))
                  (ok (= apply (getf snapshot :replay-lsn)))
                  (ok (= *standard-slot-test-boundary*
                         (pg::wal-replication-slot-confirmed-flush-lsn slot))))
                (pg::standard-accept-feedback state (standard-test-feedback 0 0 0))
                (ok (zerop (getf (first (pg::wal-sender-snapshots)) :flush-lsn))))
           (pg::wal-sender-unregister backend pg::*wal-sender*))))))

(deftest logical-startup-status-reports-slot-restart-before-copy
    (call-with-standard-slot-fixture
     (lambda ()
       (pg::create-standard-logical-slot "status_start" :nothing)
       (let* ((slot (gethash "status_start" pg::*wal-replication-slots*))
              (restart (pg::wal-replication-slot-restart-lsn slot))
              (requested (pg::wal-replication-slot-confirmed-flush-lsn slot))
              (pg::*wal-sender-registry* (make-hash-table :test #'eq))
              (original (symbol-function 'pg::send-copy-both-response))
              (sender nil) (seen nil))
         (setf (pg::backend-pid pg::*backend*) 2356
               (pg::backend-replication-mode pg::*backend*) :database
               sender (pg::wal-sender-register pg::*backend*))
         (unwind-protect
              (progn
                (ok (< restart requested))
                (setf (symbol-function 'pg::send-copy-both-response)
                      (lambda (stream)
                        (declare (ignore stream))
                        (setf seen (pg::wal-sender-status-sent-lsn pg::*wal-sender*))
                        (throw 'stop-before-copy :stopped)))
                (ok (eq :stopped
                        (catch 'stop-before-copy
                          (pg::start-standard-logical-replication
                           nil (pg::parse-replication-command
                                (format nil "START_REPLICATION SLOT status_start LOGICAL ~a (proto_version '1', publication_names 'unused')"
                                        (pg::wal-format-lsn requested)))))))
                (ok (= restart seen))
                (ok (null (pg::wal-replication-slot-active-owner slot)))
                (ok (equal "startup" (getf (first (pg::wal-sender-snapshots)) :state))))
           (setf (symbol-function 'pg::send-copy-both-response) original)
           (pg::wal-sender-unregister pg::*backend* sender))))))

(deftest standard-feedback-preserves-private-ack-rules
    (call-with-owned-standard-stream
     (lambda (state slot)
       (declare (ignore state))
       (destructuring-bind (first second end) *standard-stream-test-boundaries*
         (declare (ignore end))
         (ok (eq slot (pg::wal-acknowledge-standard-replication-slot "native_slot" 0 0 0)))
         (ok (equal "22023"
                    (sqlstate-of
                     (pg::wal-acknowledge-standard-replication-slot
                      "native_slot" first *standard-slot-test-boundary* (1- first)))))
         (let ((pg::*wal-logical-slot-owner* nil))
           (ok (equal "55006"
                      (sqlstate-of
                       (pg::wal-acknowledge-standard-replication-slot
                        "native_slot" first *standard-slot-test-boundary* second)))))))))

(deftest standard-start-negotiation
    (dolist (version '(1 2 3 4))
      (let* ((command
               (pg::parse-replication-command
                (format nil "START_REPLICATION SLOT \"native_slot\" LOGICAL 0/00000000 (proto_version '~d', streaming 'off', binary 'false', two_phase 'false', origin 'any', publication_names '\"Pub One\", second')" version))))
        (ok (= version (pg::logical-replication-command-protocol-version command)))
        (ok (equal '("Pub One" "second") (pg::standard-publication-names command)))))
  (ok (pg::parse-replication-command
       "START_REPLICATION SLOT s LOGICAL 0/0 (proto_version '4', publication_names 'p', binary 'true')"))
  (ok (pg::parse-replication-command
       "START_REPLICATION SLOT s LOGICAL 0/0 (proto_version '2', binary_bytea 'true')"))
  (dolist (options '("proto_version '4', publication_names 'p', streaming 'on'"
                     "proto_version '4', publication_names 'p', streaming 'parallel'"
                     "proto_version '4', publication_names 'p', messages 'true'"
                     "proto_version '4', publication_names 'p', two_phase 'true'"
                     "proto_version '4', publication_names 'p', origin 'none'"
                     "proto_version '4', proto_version '4', publication_names 'p'"
                     "publication_names 'p'"
                     "proto_version '4', publication_names p"))
    (ok (handler-case
            (progn (pg::parse-replication-command
                    (format nil "START_REPLICATION SLOT s LOGICAL 0/0 (~a)" options)) nil)
          (pg::pg-error () t)) options)))

(deftest standard-commit-positions-and-replay-floor
    (let* ((transaction (pg::make-logical-transaction
                         :xid 7 :commit-record-lsn 160 :commit-lsn 192 :commit-timestamp 0))
           (begin (pg::pgoutput-build-begin transaction :standard))
           (commit (pg::pgoutput-build-commit transaction :standard)))
      (ok (equalp (octets '(66 0 0 0 0 0 0 0 160 0 0 0 0 0 0 0 0 0 0 0 7)) begin))
      (ok (equalp (octets '(67 0 0 0 0 0 0 0 0 160 0 0 0 0 0 0 0 192 0 0 0 0 0 0 0 0))
                  commit))
      (ok (pg::standard-transaction-visible-p transaction 0))
      (ok (pg::standard-transaction-visible-p transaction 160))
      (ok (pg::standard-transaction-visible-p transaction 161))
      (ok (pg::standard-transaction-visible-p transaction 170)
          "a flush inside the commit record does not certify the transaction")
      (ok (not (pg::standard-transaction-visible-p transaction 192)))
      (ok (not (pg::standard-transaction-visible-p transaction 256)))))

(deftest standard-source-commit-timestamps
    (dolist (timestamp '(0 1 -1 726000000000001 9223372036854775807 -9223372036854775808))
      (ok (= timestamp
             (pg::wal-decode-commit-timestamp (pg::wal-encode-commit-timestamp timestamp)))))
  (dolist (payload '(#() #(1 2 3) #(0 1 2 3 4 5 6 7 8)))
    (ok (handler-case (progn (pg::wal-decode-commit-timestamp payload) nil)
          (error (condition) (search "invalid payload" (princ-to-string condition))))))
  (ok (equalp (octets '(8 7 6 5 4 3 2 1))
              (pg::wal-encode-commit-timestamp #x0102030405060708)))
  (let* ((timestamp #x0102030405060708)
         (transaction (pg::make-logical-transaction
                       :xid 7 :commit-record-lsn 160 :commit-lsn 192
                       :commit-timestamp timestamp)))
    (ok (= timestamp (pg::replication-read-u64
                      (pg::pgoutput-build-begin transaction :standard) 9)))
    (ok (= timestamp (pg::replication-read-u64
                      (pg::pgoutput-build-commit transaction :standard) 18)))))

(defun call-with-standard-socket-pair (function)
  (let ((listener (pg::make-listener "127.0.0.1" 0))
        (client (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp))
        (server nil) (input nil) (output nil))
    (unwind-protect
         (progn
           (multiple-value-bind (address port) (sb-bsd-sockets:socket-name listener)
             (declare (ignore address))
             (sb-bsd-sockets:socket-connect
              client (sb-bsd-sockets:make-inet-address "127.0.0.1") port))
           (setf server (pg::accept-connection listener)
                 output (pg::socket->stream server)
                 input (pg::socket->stream client))
           (funcall function (pg::make-standard-stream :stream output :socket server) input))
      (pg::close-connection server output)
      (pg::close-connection client input)
      (ignore-errors (sb-bsd-sockets:socket-close listener)))))

(deftest standard-catchup-waits-for-a-read-that-exhausts-wal
    (call-with-standard-socket-pair
     (lambda (state input)
       (declare (ignore input))
       (let* ((pg::*wal-sender-registry* (make-hash-table :test #'eq))
              (pg::*backend* (pg::make-backend :pid 2357 :replication-mode :database))
              (sender (pg::wal-sender-register pg::*backend*))
              (poll (symbol-function 'pg::standard-poll-feedback))
              (reader (symbol-function 'pg::wal-logical-slot-read-transactions))
              (polls 0) (reads 0) (seen nil))
         (setf (pg::standard-stream-pending-count state) pg::+standard-stream-boundary-limit+
               (pg::standard-stream-scan-cursor state) 128)
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::standard-poll-feedback)
                      (lambda (stream)
                        (when (> (incf polls) 1)
                          (push (getf (first (pg::wal-sender-snapshots)) :state) seen))
                        (when (= polls 2) (setf (pg::standard-stream-pending-count stream) 0))
                        (when (= polls 4) (setf (pg::standard-stream-stop-reason stream) :disconnect)))
                      (symbol-function 'pg::wal-logical-slot-read-transactions)
                      (lambda (&rest arguments)
                        (declare (ignore arguments))
                        (values nil 128 (= (incf reads) 2))))
                (pg::call-with-wal-sender-stream (lambda () (pg::standard-stream-loop state)))
                (ok (= reads 2))
                (ok (equal '("catchup" "catchup" "streaming") (nreverse seen))))
           (setf (symbol-function 'pg::standard-poll-feedback) poll
                 (symbol-function 'pg::wal-logical-slot-read-transactions) reader)
           (pg::wal-sender-unregister pg::*backend* sender))))))

(deftest native-logical-catchup-requires-reader-exhaustion
    (dolist (exhausted '(nil t))
      (let* ((pg::*wal-sender-registry* (make-hash-table :test #'eq))
             (pg::*backend* (pg::make-backend :pid 2358 :replication-mode :database))
             (sender (pg::wal-sender-register pg::*backend*))
             (reader (symbol-function 'pg::wal-logical-slot-read-transactions))
             (keepalive (symbol-function 'pg::send-replication-keepalive))
             (seen nil))
        (unwind-protect
             (progn
               (setf (symbol-function 'pg::wal-logical-slot-read-transactions)
                     (lambda (&rest arguments)
                       (declare (ignore arguments))
                       (values nil 128 exhausted))
                     (symbol-function 'pg::send-replication-keepalive)
                     (lambda (&rest arguments)
                       (declare (ignore arguments))
                       (setf seen (getf (first (pg::wal-sender-snapshots)) :state))
                       (throw 'stop-keepalive :stopped)))
               (ok (eq :stopped
                       (catch 'stop-keepalive
                         (pg::call-with-wal-sender-stream
                          (lambda () (pg::stream-logical-replication-loop nil "unused" 128))))))
               (ok (equal (if exhausted "streaming" "catchup") seen)))
          (setf (symbol-function 'pg::wal-logical-slot-read-transactions) reader
                (symbol-function 'pg::send-replication-keepalive) keepalive)
          (pg::wal-sender-unregister pg::*backend* sender)))))

(deftest standard-copydone-finishes-current-partial-frame
    (call-with-standard-socket-pair
     (lambda (state input)
       (let ((original (symbol-function 'pg::standard-poll-feedback))
             (polls 0)
             (payload (make-array 100 :element-type '(unsigned-byte 8) :initial-element 90)))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::standard-poll-feedback)
                      (lambda (ignored)
                        (declare (ignore ignored))
                        (when (= (incf polls) 2)
                          (setf (pg::standard-stream-stop-reason state) :done))))
                (ok (pg::standard-write-frame state #\d payload))
                (ok (eq :done (pg::standard-stream-stop-reason state)))
                (ok (not (pg::standard-stream-raw-partial-p state)))
                (ok (pg::standard-write-frame state #\c #() :finish-copy t))
                (sb-ext:with-timeout 2
                  (multiple-value-bind (kind bytes) (pg::pg-client-frame input)
                    (ok (char= kind #\d))
                    (ok (equalp payload bytes)))
                  (multiple-value-bind (kind bytes) (pg::pg-client-frame input)
                    (ok (char= kind #\c))
                    (ok (zerop (length bytes))))))
           (setf (symbol-function 'pg::standard-poll-feedback) original))))))

(deftest standard-cancel-during-partial-frame-closes-transport
    (call-with-standard-socket-pair
     (lambda (state input)
       (let ((original (symbol-function 'pg::standard-poll-feedback))
             (polls 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::standard-poll-feedback)
                      (lambda (ignored)
                        (declare (ignore ignored))
                        (when (= (incf polls) 2)
                          (pg::ereport "57014" "injected cancellation"))))
                (ok (equal "57014" (sqlstate-of (pg::standard-write-frame
                                                 state #\d (make-array 100 :element-type '(unsigned-byte 8))))))
                (ok (not (open-stream-p (pg::standard-stream-stream state))))
                (sb-ext:with-timeout 2
                  (ok (equalp (octets '(100 0 0 0 104)) (pg::read-exact-bytes input 5)))
                  (ok (null (read-byte input nil nil))
                      "no ErrorResponse is appended inside the incomplete frame")))
           (setf (symbol-function 'pg::standard-poll-feedback) original))))))

(deftest standard-streamed-frame-finishes-after-copydone
    (call-with-standard-socket-pair
     (lambda (state input)
       (let ((original (symbol-function 'pg::standard-poll-feedback))
             (polls 0)
             (payload (make-array 100 :element-type '(unsigned-byte 8) :initial-element 90)))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::standard-poll-feedback)
                      (lambda (ignored)
                        (declare (ignore ignored))
                        (when (= (incf polls) 2)
                          (setf (pg::standard-stream-stop-reason state) :done))))
                (ok (pg::standard-write-streamed-frame
                     state #\d (length payload) (lambda (sink) (funcall sink payload))))
                (ok (eq :done (pg::standard-stream-stop-reason state)))
                (ok (not (pg::standard-stream-raw-partial-p state)))
                (sb-ext:with-timeout 2
                  (multiple-value-bind (kind bytes) (pg::pg-client-frame input)
                    (ok (char= kind #\d))
                    (ok (equalp bytes payload)))))
           (setf (symbol-function 'pg::standard-poll-feedback) original))))))

(deftest standard-streamed-frame-cancel-closes-partial-transport
    (call-with-standard-socket-pair
     (lambda (state input)
       (let ((original (symbol-function 'pg::standard-poll-feedback)) (polls 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::standard-poll-feedback)
                      (lambda (ignored)
                        (declare (ignore ignored))
                        (when (= (incf polls) 2)
                          (pg::ereport "57014" "injected cancellation"))))
                (ok (equal "57014"
                           (sqlstate-of
                            (pg::standard-write-streamed-frame
                             state #\d 100 (lambda (sink) (funcall sink (make-array 100 :element-type '(unsigned-byte 8))))))))
                (ok (not (open-stream-p (pg::standard-stream-stream state))))
                (sb-ext:with-timeout 2
                  (ok (equalp (octets '(100 0 0 0 104)) (pg::read-exact-bytes input 5)))
                  (ok (null (read-byte input nil nil)))))
           (setf (symbol-function 'pg::standard-poll-feedback) original))))))

(deftest standard-copy-frames-retry-short-sends
    (dolist (streamed '(nil t))
      (call-with-standard-socket-pair
       (lambda (state input)
         (let* ((original (symbol-function 'pg::standard-send-socket-chunk))
                (calls 0) (blocked nil) (retried nil)
                (storage (make-array 50 :element-type '(unsigned-byte 8) :initial-element 201))
                (payload (make-array 30 :element-type '(unsigned-byte 8)
                                        :displaced-to storage :displaced-index-offset 3 :fill-pointer 20)))
           (dotimes (i 20) (setf (aref payload i) (+ 41 i)))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::standard-send-socket-chunk)
                        (lambda (socket bytes size)
                          (case (incf calls)
                            (1 (setf blocked bytes) nil)
                            (otherwise
                             (when (= calls 2) (setf retried (eq bytes blocked)))
                             (funcall original socket bytes (min size 1))))))
                  (ok (if streamed
                          (pg::standard-write-streamed-frame
                           state #\d (length payload) (lambda (sink) (funcall sink payload)) :poll #'identity)
                          (pg::standard-write-frame state #\d payload :poll #'identity)))
                  (ok retried)
                  (ok (= calls (+ 1 5 (length payload))))
                  (sb-ext:with-timeout 2
                    (multiple-value-bind (kind bytes) (pg::pg-client-frame input)
                      (ok (char= kind #\d))
                      (ok (equalp bytes payload)))))
             (setf (symbol-function 'pg::standard-send-socket-chunk) original)))))))

(deftest standard-frame-stop-after-blocked-header
    (call-with-standard-socket-pair
     (lambda (state input)
       (let ((original (symbol-function 'pg::standard-send-socket-chunk))
             (attempts 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::standard-send-socket-chunk)
                      (lambda (socket bytes size)
                        (declare (ignore socket bytes size))
                        (when (> (incf attempts) 1) (error "retried after stop"))
                        nil))
                (ok (not (pg::standard-write-frame
                          state #\d (octets '(1 2))
                          :poll (lambda (stream)
                                  (when (plusp attempts)
                                    (setf (pg::standard-stream-stop-reason stream) :done))))))
                (ok (= 1 attempts))
                (ok (not (pg::standard-stream-raw-partial-p state))))
           (setf (symbol-function 'pg::standard-send-socket-chunk) original))
         (ok (pg::standard-write-frame state #\c #() :finish-copy t :poll #'identity))
         (sb-ext:with-timeout 2
           (ok (char= #\c (pg::pg-client-frame input))))))))

(deftest standard-frame-respects-live-prefix
    (call-with-standard-socket-pair
     (lambda (state input)
       (let ((payload (make-array 96 :element-type '(unsigned-byte 8) :initial-element 239
                                     :adjustable t :fill-pointer 3)))
         (replace payload #(9 8 7))
         (ok (pg::standard-write-frame state #\d payload :poll #'identity))
         (ok (pg::standard-write-frame state #\c #() :poll #'identity))
         ;; The second header must follow the live prefix immediately.
         (sb-ext:with-timeout 2
           (let ((bytes (make-array 13 :element-type '(unsigned-byte 8))))
             (ok (= 13 (read-sequence bytes input)))
             (ok (equalp bytes #(100 0 0 0 7 9 8 7 99 0 0 0 4)))))))))

(deftest subscriber-reads-fragmented-socket-frame
    (call-with-standard-socket-pair
     (lambda (state input)
       (let* ((payload (pg::make-payload))
              (frame (pg::make-payload))
              (runtime (pg::make-logical-subscription-runtime
                        :options (pg::make-logical-subscription-options) :transaction-open-p t))
              (original (symbol-function 'pg::logical-pgoutput-apply-operation))
              (seen nil) (writer nil))
         (unwind-protect
              (progn
                (pg::payload-push-byte payload (char-code #\w))
                (dotimes (i 24) (pg::payload-push-byte payload 0))
                (pg::payload-push payload #(73 0 0 0 7 78 0 1 116 0 0 0 4 240 159 153 130))
                (pg::payload-push-byte frame (char-code #\d))
                (pg::payload-push frame (pg::u32-to-bytes (+ 4 (length payload))))
                (pg::payload-push frame payload)
                (setf (symbol-function 'pg::logical-pgoutput-apply-operation)
                      (lambda (receiver operation) (declare (ignore receiver)) (setf seen operation))
                      writer (sb-thread:make-thread
                              (lambda ()
                                (loop for byte across frame do
                                  (write-byte byte (pg::standard-stream-stream state))
                                  (force-output (pg::standard-stream-stream state))
                                  (sleep 0.001)))))
                (sb-ext:with-timeout 5
                  (pg::logical-read-stream-operation runtime (pg::make-pg-client :stream input)))
                (sb-thread:join-thread writer)
                (setf writer nil)
                (ok (equalp seen (list #\I 7 (vector "🙂")))))
           (unwind-protect
                (when writer (sb-thread:join-thread writer))
             (setf (symbol-function 'pg::logical-pgoutput-apply-operation) original)))))))

(deftest standard-streamed-row-matches-existing-frame
    (call-with-standard-socket-pair
     (lambda (state input)
       (let* ((poll (symbol-function 'pg::standard-poll-feedback))
              (clock (symbol-function 'pg::postgres-current-timestamp))
              (change (pg::make-logical-change
                       :kind :insert :database-oid 7 :relation-oid 701 :relation-name "items"
                       :columns '((:attnum 1 :name "id" :type :int4 :typmod -1)
                                  (:attnum 2 :name "value" :type :text :typmod -1))
                       :new-values #(7 "hé🙂")))
              (expected (pg::payload-push (pg::make-payload) #(119 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 30))))
         (unwind-protect
              (progn
                (pg::payload-push expected (pg::pgoutput-build-row-change change))
                (setf (symbol-function 'pg::standard-poll-feedback) (lambda (state) (declare (ignore state)))
                      (symbol-function 'pg::postgres-current-timestamp) (lambda () 30))
                (ok (pg::standard-xlog-row state change))
                (sb-ext:with-timeout 2
                  (multiple-value-bind (kind bytes) (pg::pg-client-frame input)
                    (ok (char= kind #\d))
                    (ok (equalp bytes expected)))))
           (setf (symbol-function 'pg::standard-poll-feedback) poll
                 (symbol-function 'pg::postgres-current-timestamp) clock))))))

(deftest standard-streamed-frame-stop-before-header
    (call-with-standard-socket-pair
     (lambda (state input)
       (declare (ignore input))
       (let ((original (symbol-function 'pg::standard-poll-feedback)) (produced nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::standard-poll-feedback)
                      (lambda (ignored)
                        (declare (ignore ignored))
                        (setf (pg::standard-stream-stop-reason state) :done)))
                (ok (not (pg::standard-write-streamed-frame
                          state #\d 1 (lambda (sink) (setf produced t) (funcall sink 1)))))
                (ok (not produced))
                (ok (not (pg::standard-stream-raw-partial-p state))))
           (setf (symbol-function 'pg::standard-poll-feedback) original))))))

(deftest standard-timeout-is-a-disconnect
    (call-with-owned-standard-stream
     (lambda (state slot)
       (declare (ignore slot))
       (setf (pg::standard-stream-last-reply-time state)
             (- (get-internal-real-time) (* 61 internal-time-units-per-second)))
       (ok (handler-case (progn (pg::standard-stream-check state) nil)
             (pg::standard-replication-timeout () t))))))

(defun standard-test-truncate-data ()
  '(:tables ("a" "b") :relation-oids (10 11)
    :relations ((:oid 10 :name "a" :key-attnums (1)
                 :columns ((:attnum 1 :name "id" :type :int4 :typmod -1)))
                (:oid 11 :name "b" :key-attnums (1)
                 :columns ((:attnum 1 :name "id" :type :int4 :typmod -1))))))

(defun standard-test-truncate-change (data)
  (pg::make-logical-change
   :kind :truncate
   :publication-selection '((:relation-oid 10 :publications ((:name "p" :oid 100 :generation 1 :filter-result nil)))
                            (:relation-oid 11 :publications nil))
   :event-payload (pg::catalog-readable-data-string data)))

(deftest standard-truncate-announces-relation-before-first-change
    (let* ((change (standard-test-truncate-change (standard-test-truncate-data)))
           (transaction (pg::make-logical-transaction :xid 7 :commit-record-lsn 160
                                                      :commit-lsn 192 :commit-timestamp 0
                                                      :changes (list change)))
           (state (pg::make-standard-stream :emit-floor 0))
           (original (symbol-function 'pg::standard-xlog-data))
           (frames nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg::standard-xlog-data)
                   (lambda (ignored payload &optional (end 0))
                     (declare (ignore ignored))
                     (push (list (code-char (aref payload 0)) end) frames)
                     t))
             (ok (pg::standard-send-scoped-transaction state transaction '("p")))
             (ok (equal '((#\B 0) (#\R 0) (#\T 0) (#\C 192)) (nreverse frames))))
        (setf (symbol-function 'pg::standard-xlog-data) original))))

(deftest standard-native-truncate-selection
    (let* ((selection '("p"))
           (data (standard-test-truncate-data))
           (change (standard-test-truncate-change data))
           (transaction (pg::make-logical-transaction
                         :xid 1 :commit-record-lsn 160 :commit-lsn 192
                         :changes (list change))))
      (let ((changes (pg::standard-transaction-changes transaction selection)))
        (ok (eq :truncate (caar changes)))
        (ok (equal '(10) (mapcar #'pg::logical-change-relation-oid (cdar changes))))
        (ok (equal "a" (pg::logical-change-relation-name (second (first changes))))))
      (setf data (copy-tree data))
      (setf (getf (first (getf data :relations)) :key-attnums) nil
            (pg::logical-change-event-payload change) (pg::catalog-readable-data-string data))
      (ok (null (pg::logical-change-key-attnums
                 (second (first (pg::standard-transaction-changes transaction selection))))))
      (setf (pg::logical-change-event-payload change) "(:TABLES (\"a\"))")
      (ok (equal "0A000" (sqlstate-of (pg::standard-transaction-changes transaction selection))))))

(deftest standard-fragmented-feedback-and-copydone-boundary
    (call-with-owned-standard-stream
     (lambda (state slot)
       (declare (ignore slot))
       (let* ((path (merge-pathnames "fragmented-feedback" pg::*pgdata*))
              (feedback (standard-test-feedback 0 0 0))
              (available 0)
              (original (symbol-function 'pg::standard-input-ready-p)))
         (with-open-file (output path :direction :output :element-type '(unsigned-byte 8))
           (write-byte (char-code #\d) output)
           (write-sequence (pg::u32-to-bytes 38) output)
           (write-sequence feedback output)
           (write-byte (char-code #\c) output)
           (write-sequence (pg::u32-to-bytes 4) output)
           (write-byte (char-code #\Q) output))
         (with-open-file (input path :element-type '(unsigned-byte 8))
           (setf (pg::standard-stream-stream state) input)
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::standard-input-ready-p)
                        (lambda (ignored)
                          (declare (ignore ignored))
                          (< (file-position input) available)))
                  (loop for exposed from 1 below 39
                        do (setf available exposed)
                           (ok (null (pg::standard-read-feedback-frame state)))
                           (ok (= exposed (pg::standard-stream-input-count state))))
                  (setf available 39)
                  (ok (pg::standard-read-feedback-frame state))
                  (ok (zerop (pg::standard-stream-input-count state)))
                  (setf available 45)
                  (ok (pg::standard-read-feedback-frame state))
                  (ok (eq :done (pg::standard-stream-stop-reason state)))
                  (ok (null (pg::standard-read-feedback-frame state)))
                  (ok (= 44 (file-position input)))
                  (ok (= (char-code #\Q) (read-byte input))))
             (setf (symbol-function 'pg::standard-input-ready-p) original)))))))

(deftest standard-shutdown-completion-uses-the-terminal-guard-and-one-frame
    (call-with-standard-socket-pair
     (lambda (state input)
       (let ((guard (symbol-function 'pg::wal-sender-check-logical-shutdown-completion))
             (poll (symbol-function 'pg::standard-poll-feedback))
             (checks 0))
         (unwind-protect
              (progn
                (setf (pg::standard-stream-stop-reason state) :shutdown
                      (symbol-function 'pg::wal-sender-check-logical-shutdown-completion)
                      (lambda (slot)
                        (ok (eq slot (pg::standard-stream-slot-object state)))
                        (incf checks)
                        t)
                      (symbol-function 'pg::standard-poll-feedback)
                      (lambda (reader)
                        (declare (ignore reader))
                        (error "terminal output must not consume feedback")))
                (ok (pg::standard-finish-shutdown state))
                (ok (>= checks 2))
                (ok (not (pg::standard-stream-raw-partial-p state)))
                (ok (not (open-stream-p (pg::standard-stream-stream state))))
                (sb-ext:with-timeout 2
                  (multiple-value-bind (kind payload) (pg::pg-client-frame input)
                    (ok (char= kind #\C))
                    (ok (equalp payload #(67 79 80 89 32 48 0))))
                  (ok (null (read-byte input nil nil)))))
           (setf (symbol-function 'pg::wal-sender-check-logical-shutdown-completion) guard
                 (symbol-function 'pg::standard-poll-feedback) poll))))))

(deftest standard-shutdown-completion-refuses-an-unowned-frame
    (call-with-standard-socket-pair
     (lambda (state input)
       (setf (pg::standard-stream-stop-reason state) :shutdown)
       (let ((pg::*wal-sender-stream-token* nil))
         (ok (signals (pg::standard-finish-shutdown state) 'error)))
       (ok (not (open-stream-p (pg::standard-stream-stream state))))
       (sb-ext:with-timeout 2
         (ok (null (read-byte input nil nil)))))))

(deftest private-feedback-retains-fragments-without-a-new-timeout-or-copydone
    (call-with-owned-standard-stream
     (lambda (state slot)
       (let* ((path (merge-pathnames "private-fragmented-feedback" pg::*pgdata*))
              (feedback (standard-test-feedback 64 64 64))
              (available 0)
              (partial-callbacks 0)
              (confirmed (pg::wal-replication-slot-confirmed-flush-lsn slot))
              (original (symbol-function 'pg::standard-input-ready-p)))
         (with-open-file (output path :direction :output :element-type '(unsigned-byte 8))
           (write-byte (char-code #\d) output)
           (write-sequence (pg::u32-to-bytes 38) output)
           (write-sequence feedback output)
           (write-byte (char-code #\c) output)
           (write-sequence (pg::u32-to-bytes 4) output))
         (with-open-file (input path :element-type '(unsigned-byte 8))
           (setf (pg::standard-stream-stream state) input
                 (pg::standard-stream-last-reply-time state)
                 (- (get-internal-real-time) (* 120 internal-time-units-per-second)))
           (unwind-protect
                (progn
                  (setf (symbol-function 'pg::standard-input-ready-p)
                        (lambda (reader)
                          (declare (ignore reader))
                          (< (file-position input) available)))
                  (loop for exposed from 1 below 39
                        do (setf available exposed)
                           (ok (null (pg::standard-read-feedback-frame
                                      state :allow-copy-done nil
                                      :accept-feedback
                                      (lambda (reader payload)
                                        (declare (ignore reader payload))
                                        (incf partial-callbacks)))))
                           (ok (= exposed (pg::standard-stream-input-count state))))
                  (ok (zerop partial-callbacks))
                  (setf available 39)
                  (let ((status (pg::logical-stream-read-status input state)))
                    (ok (= 64 (getf status :write) (getf status :flush) (getf status :apply))))
                  (ok (zerop (pg::standard-stream-input-count state)))
                  (ok (= confirmed (pg::wal-replication-slot-confirmed-flush-lsn slot)))
                  (setf available 44)
                  (ok (equal "08P01" (sqlstate-of (pg::logical-stream-read-status input state)))))
             (setf (symbol-function 'pg::standard-input-ready-p) original)))))))

(deftest private-raw-output-disconnect-cannot-advance-sent-progress
    (call-with-standard-socket-pair
     (lambda (state input)
       (declare (ignore input))
       (let ((original (symbol-function 'pg::standard-write-frame))
             (pg::*backend* (pg::make-backend :socket (pg::standard-stream-socket state)))
             (slot (pg::make-wal-replication-slot :name "private_output"))
             (writes 0)
             (sent 0))
         (unwind-protect
              (progn
                (setf (symbol-function 'pg::standard-write-frame)
                      (lambda (&rest arguments)
                        (declare (ignore arguments))
                        (incf writes)
                        nil))
                (ok (signals
                     (pg::call-with-logical-stream-io
                      (pg::standard-stream-stream state) slot
                      (lambda (reader)
                        (declare (ignore reader))
                        (pg::send-logical-progress (pg::standard-stream-stream state) 64)
                        (incf sent)))
                     'pg::logical-stream-disconnect))
                (ok (= 1 writes))
                (ok (zerop sent)))
           (setf (symbol-function 'pg::standard-write-frame) original))))))
