;;;; Open a PostgreSQL frontend connection and exchange startup messages.

(in-package #:pg)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-bsd-sockets))

(define-condition pg-client-error (error)
  ((sqlstate :initarg :sqlstate :initform "XX000"
             :reader pg-client-error-sqlstate)
   (message :initarg :message :reader pg-client-error-message))
  (:report (lambda (condition stream)
             (format stream "PostgreSQL ~a: ~a"
                     (pg-client-error-sqlstate condition)
                     (pg-client-error-message condition)))))

(defstruct pg-client socket stream)

(defstruct (logical-column (:constructor nil) (:copier nil))
  "The column metadata common to a source query and a pgoutput relation."
  name type-oid (typmod -1))

(defstruct (pg-client-column (:include logical-column))
  "A RowDescription supplies a stable format for every subsequent DataRow."
  (format 0))

(defun pg-client-u64 (bytes offset)
  (unless (<= (+ offset 8) (length bytes))
    (error "truncated PostgreSQL 64-bit field"))
  (bytes-to-u64 bytes offset))

(defun pg-client-i64 (bytes offset)
  (signed-word-value (pg-client-u64 bytes offset) 64))

(defun pg-client-frame (stream)
  (multiple-value-bind (type length-bytes payload) (read-message-frame stream)
    (unless (and type length-bytes payload)
      (error "PostgreSQL connection ended during a message"))
    (values (code-char type) payload)))

(defun pg-client-error-from-payload (payload)
  (let ((position 0)
        (sqlstate "XX000")
        (message "server returned an error"))
    (loop while (< position (length payload))
          for code = (aref payload position)
          do (incf position)
             (when (zerop code) (return))
             (multiple-value-bind (value next)
                 (read-wire-cstring payload position)
               (setf position next)
               (cond
                 ((= code (char-code #\C)) (setf sqlstate value))
                 ((= code (char-code #\M)) (setf message value)))))
    (make-condition 'pg-client-error :sqlstate sqlstate :message message)))

(defun pg-client-connect (host port database &key (user "postgres")
                                               application-name replication-p options)
  (let* ((socket (make-instance 'sb-bsd-sockets:inet-socket
                                :type :stream :protocol :tcp))
         (stream nil)
         (client nil))
    (unwind-protect
         (progn
           (sb-bsd-sockets:socket-connect
            socket (sb-bsd-sockets:host-ent-address
                    (sb-bsd-sockets:get-host-by-name host)) port)
           ;; Like libpq, send the small pieces of unbuffered frontend frames
           ;; without waiting for a delayed acknowledgment of the first piece.
           (setf (sb-bsd-sockets:sockopt-tcp-nodelay socket) t)
           (setf stream
                 (sb-bsd-sockets:socket-make-stream
                  socket :input t :output t
                  :element-type '(unsigned-byte 8) :buffering :none)
                 client (make-pg-client :socket socket :stream stream))
           (pg-client-send-startup stream user database application-name replication-p options)
           (pg-client-read-startup stream)
           (setf socket nil stream nil)
           client)
      (when stream (ignore-errors (close stream :abort t)))
      (when socket (ignore-errors (sb-bsd-sockets:socket-close socket))))))

(defun pg-client-send-startup (stream user database application-name replication-p &optional options)
  (let ((body (make-payload)))
    (payload-push-u32 body +protocol-version-3-0+)
    (payload-push-cstring body "user")
    (payload-push-cstring body user)
    (payload-push-cstring body "database")
    (payload-push-cstring body database)
    (when application-name
      (payload-push-cstring body "application_name")
      (payload-push-cstring body application-name))
    (when options
      (payload-push-cstring body "options")
      (payload-push-cstring body options))
    (when replication-p
      (payload-push-cstring body "replication")
      (payload-push-cstring body "database"))
    (vector-push-extend 0 body)
    (write-sequence (u32-to-bytes (+ 4 (length body))) stream)
    (write-sequence body stream)
    (force-output stream)))

(defun pg-client-read-startup (stream)
  (loop
    (multiple-value-bind (type payload) (pg-client-frame stream)
      (case type
        (#\R
         (unless (and (= (length payload) 4) (zerop (bytes-to-u32 payload 0)))
           (error "unsupported PostgreSQL authentication request")))
        (#\E (error (pg-client-error-from-payload payload)))
        (#\Z (return))
        ((#\S #\K #\N) nil)
        (otherwise (error "unexpected startup response ~s" type))))))

(defun pg-client-close (client)
  (when client
    (ignore-errors (close (pg-client-stream client) :abort t))
    (ignore-errors (sb-bsd-sockets:socket-close (pg-client-socket client))))
  (values))

(defmacro with-pg-client-io ((stream client) &body body)
  "Close the client if a wire exchange exits before the frame is complete.
Preflight writers before entering this scope. Run consumers after leaving it."
  (let ((source (gensym "CLIENT-")) (done (gensym "COMPLETE-")))
    `(let* ((,source ,client) (,stream (pg-client-stream ,source)) (,done nil))
       (unwind-protect
            (multiple-value-prog1 (progn ,@body) (setf ,done t))
         (unless ,done
           (sb-sys:without-interrupts (pg-client-close ,source)))))))

(defmacro with-pg-clients (bindings &body body)
  "Bind PG client connections and close each non-NIL client in reverse order.
Each binding is (VAR &optional INIT-FORM)."
  (labels ((expand (remaining)
             (if (null remaining)
                 `(progn ,@body)
                 (destructuring-bind (var &optional init) (car remaining)
                   `(let ((,var ,init))
                      (unwind-protect
                           ,(expand (cdr remaining))
                        (when ,var (pg-client-close ,var))))))))
    (expand bindings)))

(defmacro with-pg-client ((var open-form) &body body)
  "Bind VAR to OPEN-FORM and close it on exit."
  `(with-pg-clients ((,var ,open-form)) ,@body))
