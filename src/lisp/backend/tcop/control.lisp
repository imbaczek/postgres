;;;; Optional operator REPL and Swank listeners. Both allow arbitrary Lisp execution.

(in-package #:pg)

;; A symbol, not a gensym, so the tag survives a reload: a connection that is
;; already blocked on CATCH keeps seeing the QUIT that the redefined function
;; throws.
(defvar *control-quit-tag* 'control-repl-quit)

(defun quit ()
  "Close the current control REPL connection."
  (throw *control-quit-tag* nil))

(defvar *control-socket-path* nil)

(defun cleanup-control-socket ()
  "Remove the Unix control socket, if one was created."
  (when *control-socket-path*
    (ignore-errors (delete-file *control-socket-path*))
    (setf *control-socket-path* nil)))

(defun enable-cleanup ()
  "Arrange for the Unix control socket to be removed on exit.

SIGTERM/SIGINT/SIGQUIT are handled by the shutdown machinery in
postmaster.lisp; each shutdown mode exits through SB-EXT:EXIT and runs this
hook."
  (pushnew 'cleanup-control-socket sb-ext:*exit-hooks*)
  (values))

(defun private-control-socket-path (path)
  "Resolve PATH inside a directory owned by this user with mode 0700 or stricter."
  (let* ((path (pathname path))
         (directory (truename
                     (merge-pathnames
                      (make-pathname :name nil :type nil :defaults path)
                      *default-pathname-defaults*)))
         (status (sb-posix:stat (namestring directory)))
         (mode (sb-posix:stat-mode status)))
    (unless (and (= (logand mode sb-posix:s-ifmt) sb-posix:s-ifdir)
                 (= (sb-posix:stat-uid status) (sb-posix:getuid))
                 (= (logand mode #o700) #o700)
                 (zerop (logand mode #o077)))
      (error "control socket directory must be owned by this user and mode 0700: ~a"
             directory))
    (make-pathname :directory (pathname-directory directory)
                   :name (pathname-name path)
                   :type (pathname-type path)
                   :version nil)))

(defun make-local-listener (path)
  "Return a listening AF_UNIX stream socket bound to PATH.

The socket node and its owner-only parent directory are both restricted:
this listener evaluates arbitrary Lisp."
  (let ((s (make-instance 'sb-bsd-sockets:local-socket
                          :type :stream :protocol 0))
        (bound nil))
    (handler-case
        (progn
          (sb-bsd-sockets:socket-bind s (namestring path))
          (setf bound t)
          (sb-posix:chmod (namestring path) #o700)
          (sb-bsd-sockets:socket-listen s 16)
          s)
      (error (e)
        (ignore-errors (sb-bsd-sockets:socket-close s))
        (when bound
          (ignore-errors (delete-file path)))
        (error "cannot create protected control socket ~a: ~a" path e)))))

(defun control-accept-loop (listener name)
  (loop
    (let ((sock (accept-connection-or-nil listener name)))
      (when sock
        (sb-thread:make-thread
         (lambda () (control-serve sock))
         :name "pg control connection")))))

(defun control-eval (stream form)
  "Evaluate FORM, printing its values (or an error) to STREAM."
  (handler-case
      (format stream "~&~{~s~^~%~}~%"
              (multiple-value-list
               (cond
                 ((and (consp form) (eq (first form) 'reload) (null (rest form)))
                  (reload))
                 ((and (consp form) (member (first form) '(physical-base-backup physical-standby-base-backup logical-slot-base-copy))
                       (= (length form) 3) (every #'stringp (rest form)))
                  ;; Literal arguments only: do not evaluate arbitrary argument
                  ;; expressions outside live admission. The backup owns its gate.
                  (funcall (first form) (second form) (third form)))
                 ((and (consp form)
                       (member (first form) '(physical-recovery-enable-streaming physical-recovery-replay physical-recovery-restartpoint physical-recovery-prepare-shutdown physical-recovery-promote physical-follow-stop))
                       (null (rest form)))
                  (funcall (first form)))
                 ((and (consp form) (eq (first form) 'physical-recovery-select-history)
                       (= (length form) 4) (integerp (second form)) (stringp (third form))
                       (listp (fourth form)) (= (length (fourth form)) +wal-end-of-recovery-record-size+)
                       (every (lambda (byte) (typep byte '(unsigned-byte 8))) (fourth form)))
                  (physical-recovery-select-history
                   (second form) (third form) (coerce (fourth form) '(vector (unsigned-byte 8)))))
                 ((and (consp form) (eq (first form) 'physical-follow-start)
                       (= (length form) 4) (stringp (second form))
                       (integerp (third form)) (stringp (fourth form)))
                  (physical-follow-start (second form) (third form) (fourth form)))
                 ((and (consp form) (eq (first form) 'physical-follow-retarget)
                       (member (length form) '(3 4))
                       (stringp (second form)) (integerp (third form))
                       (or (= (length form) 3) (stringp (fourth form))))
                  (physical-follow-retarget (second form) (third form)
                                            (if (= (length form) 4) (fourth form) "follow")))
                 ((and (consp form) (eq (first form) 'physical-follow-retarget-conninfo)
                       (member (length form) '(2 4 6 8 10)) (stringp (second form))
                       (loop for (key value) on (cddr form) by #'cddr
                             always (case key
                                      ((:prefix :fallback) (stringp value))
                                      (:slot (or (null value) (stringp value)))
                                      (:mode (member value '(:database :physical)))))
                       (= (length (cddr form))
                          (* 2 (length (remove-duplicates
                                        (loop for (key value) on (cddr form) by #'cddr
                                              collect key))))))
                  (apply #'physical-follow-retarget-conninfo (rest form)))
                 (t (with-live-operation (eval form))))))
    (error (e)
      (format stream "~&;; error: ~a~%" e))))

(defun read-control-form (stream)
  "Read one form, with reader evaluation disabled.

The binding must cover READ only: EVAL may run code that reads source (a
reload, say), which legitimately uses #. for compile-time constants."
  (let ((*read-eval* nil))
    (read stream nil :eof)))

(defun control-read-eval-loop (stream)
  "Read forms from STREAM until EOF, printing each result."
  (loop
    (format stream "~&pg> ")
    (finish-output stream)
    (let ((form (handler-case (read-control-form stream)
                  (error (e)
                    (format stream "~&;; read error: ~a~%" e)
                    :skip))))
      (cond
        ((eq form :eof) (return))
        ((eq form :skip))
        (t (control-eval stream form))))))

(defun control-serve (sock)
  "Read-eval-print loop for one control connection."
  (let ((stream nil))
    (unwind-protect
         (handler-case
             (progn
               (setf stream (sb-bsd-sockets:socket-make-stream
                             sock :input t :output t
                             :element-type 'character :buffering :line))
               (let ((*standard-output* stream)
                     (*error-output* stream)
                     (*trace-output* stream)
                     (*query-io* stream)
                     (*package* (find-package '#:pg)))
                 (format stream "~&pg-lisp control REPL~%server ~a, package ~a~%~
                                 (reload) reloads code, (quit) disconnects.~%"
                         *server-version* (package-name *package*))
                 (finish-output stream)
                 (catch *control-quit-tag*
                   (control-read-eval-loop stream))
                 (format stream "~&bye~%")))
           ;; A client that vanished shows up as a stream error; anything else
           ;; is a bug worth logging.
           (stream-error () nil)
           (error (e)
             (format *error-output* "~&pg-lisp: control connection error: ~a~%"
                     e)
             nil))
      (when stream
        (ignore-errors (finish-output stream))
        (ignore-errors (close stream)))
      (ignore-errors (sb-bsd-sockets:socket-close sock)))))

(defun start-control-plane (&key port socket-path)
  "Start the control REPL on loopback TCP PORT and/or Unix SOCKET-PATH.

Both are optional; with neither, no control plane is started."
  (when socket-path
    (setf socket-path (private-control-socket-path socket-path)))
  (let ((local-listener nil)
        (tcp-listener nil)
        (local-path (and socket-path (pathname socket-path)))
        (started nil))
    (unwind-protect
         (progn
           ;; Bind and secure every requested endpoint before accepting on any
           ;; of them. A local-socket permission failure must not leave TCP REPL
           ;; threads serving while startup unwinds.
           (when local-path
             (setf local-listener (make-local-listener local-path)))
           (when port
             (setf tcp-listener (make-listener "127.0.0.1" port)))
           (when local-listener
             (setf *control-socket-path* (namestring local-path)))
           (when (or port local-path)
             (enable-cleanup))
           (when local-listener
             (sb-thread:make-thread
              (lambda () (control-accept-loop local-listener "control unix"))
              :name "pg control unix")
             (format t "~&pg-lisp: control REPL on ~a~%"
                     (namestring local-path)))
           (when tcp-listener
             (sb-thread:make-thread
              (lambda () (control-accept-loop tcp-listener "control tcp"))
              :name "pg control tcp")
             (format t "~&pg-lisp: control REPL on 127.0.0.1:~a~%" port))
           (when (or port local-path)
             (finish-output))
           (setf started t)
           (values))
      (unless started
        (setf *control-socket-path* nil)
        (when local-listener
          (ignore-errors (sb-bsd-sockets:socket-close local-listener)))
        (when local-listener
          (ignore-errors (delete-file local-path)))
        (when tcp-listener
          (ignore-errors (sb-bsd-sockets:socket-close tcp-listener)))))))

(defun start-swank-listener (port bind-address)
  "Start the optional Swank listener on BIND-ADDRESS and PORT."
  (when port
    (let* ((package (find-package "SWANK"))
           (create-server (and package (find-symbol "CREATE-SERVER" package)))
           (global-debugger (and package (find-symbol "*GLOBAL-DEBUGGER*" package))))
      (unless (and create-server (fboundp create-server))
        (error "pinned Swank system is not loaded"))
      ;; A Swank connection can still debug its own requests, but must not
      ;; redirect unhandled errors from SQL or control threads to Emacs.
      (when global-debugger
        (set global-debugger nil))
      (handler-case
          (funcall create-server :port port
                                 :interface bind-address
                                 :style :spawn
                                 :dont-close t)
        (error (e)
          (error "cannot start Swank on ~a:~a: ~a" bind-address port e)))
      (setf *swank-listener-enabled-p* t)
      (format t "~&pg-lisp: Swank listening on ~a:~a~%" bind-address port)
      (finish-output)))
  (values))
