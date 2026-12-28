;;;; Exact-fork former-primary admission for an unmodified Patroni controller.
(in-package #:pg)

(defun physical-patroni-adoption-workspace (owner kind attempt)
  "Name a same-filesystem private workspace with exclusive creation."
  (let* ((root (physical-adoption-owner-directory owner))
         (parent (uiop:pathname-parent-directory-pathname root))
         (name (format nil ".pg-lisp-patroni-~x-~(~a~)-~d-~d/"
                       (physical-adoption-owner-inode owner) kind
                       (sb-posix:getpid) attempt)))
    (merge-pathnames name parent)))

(defun physical-patroni-adoption-check-parent (owner parent-fd)
  "Require a held, same-mount parent namespace controlled by the server user.
A writable parent could let another principal substitute a sibling between
exclusive mkdirat and the first workspace identity observation."
  (let* ((root (physical-adoption-owner-directory owner))
         (parent (uiop:pathname-parent-directory-pathname root))
         (fact (physical-image-file-facts parent-fd))
         (stat (sb-posix:lstat (namestring parent))))
    (unless (and (= (physical-adoption-install-mount-id root) (ninth fact))
                 (= (sb-posix:stat-dev stat) (first fact))
                 (= (sb-posix:stat-ino stat) (second fact))
                 (= (fifth fact) (sb-posix:geteuid))
                 (= (sb-posix:stat-uid stat) (fifth fact))
                 (sb-posix:s-isdir (sb-posix:stat-mode stat))
                 (zerop (logand #o022 (third fact)))
                 (zerop (logand #o022 (sb-posix:stat-mode stat))))
      (error "Patroni adoption requires a stable, server-owned private parent"))
    fact))

(defun physical-patroni-adoption-create-workspace (owner kind parent-fd)
  "Create an exclusive private workspace under the held same-mount parent.
Return its path and first statx identity together so cleanup cannot bind to a
later sibling occupying the name."
  (physical-adoption-check-owner owner)
  (let ((parent-fact (physical-patroni-adoption-check-parent owner parent-fd)))
    (loop for attempt from 0 below 4096
          for path = (physical-patroni-adoption-workspace owner kind attempt)
          for name = (car (last (pathname-directory path)))
          for result = (physical-image-mkdirat parent-fd name #o700)
          do (cond
               ((zerop result)
                (let ((created (physical-image-file-facts parent-fd name)))
                  (unless (and (= (first created) (physical-adoption-owner-device owner))
                               (= (ninth created) (ninth parent-fact))
                               (= #o700 (logand #o7777 (third created)))
                               (= (fifth created) (sb-posix:geteuid))
                               (equal (subseq created 0 2)
                                      (physical-adoption-stage-directory-identity path)))
                    (error "Patroni adoption workspace name changed after creation"))
                  (physical-adoption-check-owner owner)
                  (physical-patroni-adoption-check-parent owner parent-fd)
                  (sb-posix:fsync parent-fd)
                  (return-from physical-patroni-adoption-create-workspace
                    (values path created))))
               ((/= (sb-alien:get-errno) sb-posix:eexist)
                (error "cannot create exclusive Patroni adoption workspace: errno ~d"
                       (sb-alien:get-errno)))))
    (error "Patroni adoption exhausted private workspace names")))

(defun physical-patroni-adoption-with-workspace (owner kind journal function)
  "Remove this invocation's private clone on an ordinary pre-journal error.
A published journal owns its workspace; a process crash leaves it for manual
inspection. Cleanup requires the original owner, held root and created sibling
identity, so a rebound PGDATA or workspace cannot authorize deletion."
  (let* ((root (physical-adoption-owner-directory owner))
         (parent (uiop:pathname-parent-directory-pathname root)))
    (unless (equal (uiop:pathname-directory-pathname journal) root)
      (error "Patroni adoption workspace journal is outside the owned root"))
    (let ((fd (physical-backup-open-directory parent)))
      (unwind-protect
           (multiple-value-bind (workspace expected)
               (physical-patroni-adoption-create-workspace owner kind fd)
             (let ((name (car (last (pathname-directory workspace)))))
               (handler-case
                   (funcall function workspace)
                 (error (condition)
                   (handler-case
                       (progn
                         (physical-adoption-check-owner owner)
                         (physical-patroni-adoption-check-parent owner fd)
                         (call-with-physical-directory-root
                          owner
                          (lambda (root-fd root-path)
                            (declare (ignore root-path))
                            (unless (physical-adoption-path-present-p
                                     (pathname
                                      (query-temp-fd-child-path
                                       root-fd (file-namestring journal))))
                              (physical-backup-remove-stage-tree
                               fd name :mount (ninth expected) :expected expected)
                              (sb-posix:fsync fd)))))
                     (error (cleanup-error)
                       (warn "Patroni adoption workspace cleanup could not complete: ~a"
                             cleanup-error)))
                   (error condition)))))
        (sb-posix:close fd)))))

(defun physical-patroni-adoption-profile (settings)
  "Use the controller's current upstream route for fresh or resumed adoption."
  (let ((conninfo (startup-setting-value settings "primary_conninfo"))
        (config (startup-setting-value settings "config_file")))
    (unless (equal config (namestring (merge-pathnames "postgresql.conf" *pgdata*)))
      (error "Patroni adoption requires the preserved PGDATA postgresql.conf"))
    (unless (and (typep conninfo '(or string (vector (unsigned-byte 8))))
                 (plusp (length conninfo)))
      (error "Patroni standby adoption requires primary_conninfo"))
    (make-physical-libpq-profile conninfo :mode :physical)))

(defun physical-patroni-adoption-check-config-includes ()
  "Admit only the pinned Patroni base include inside this PGDATA.
The installer preserves named controller files; arbitrary include paths would
survive the first parsed start but could disappear at the next cold start."
  (dolist (name '("postgresql.conf" "postgresql.base.conf" "postgresql.auto.conf"))
    (let ((path (merge-pathnames name *pgdata*)))
      (when (physical-adoption-path-present-p path)
        (with-open-stream (stream (startup-open-config path 1048576))
          (loop for line = (read-line stream nil nil)
                while line
                do (multiple-value-bind (key value) (startup-config-line line)
                     (when (member key '("include" "include_if_exists" "include_dir")
                                   :test #'equal)
                       (unless (and (equal name "postgresql.conf")
                                    (equal key "include")
                                    (equal (startup-input-text value)
                                           "postgresql.base.conf")
                                    (physical-adoption-path-present-p
                                     (merge-pathnames "postgresql.base.conf" *pgdata*)))
                         (error "Patroni adoption cannot preserve this configuration include")))))))))
  t)

(defun physical-patroni-adoption-terminal-follow-p ()
  "Use the startup journal identity check while allowing interrupted follow progress."
  (let* ((state (physical-adoption-startup-follow-state :terminal nil))
         (plan (getf state :plan)))
    (and (= (getf state :step) (length (physical-adoption-follow-moves plan)))
         (not (getf state :partial)))))

(defun physical-patroni-adoption-finish (owner from)
  "Advance only unpublished phases; every path ends at the checked terminal journal."
  (unless (member from '(:install :handoff :follow :terminal))
    (error "invalid Patroni adoption continuation phase"))
  (when (eq from :install)
    (physical-patroni-adoption-with-workspace
     owner :install
     (physical-adoption-install-path (physical-adoption-owner-directory owner))
     (lambda (workspace)
       (physical-adoption-install-start owner workspace))))
  (when (member from '(:install :handoff))
    (physical-patroni-adoption-with-workspace
     owner :handoff
     (physical-adoption-handoff-path (physical-adoption-owner-directory owner))
     (lambda (workspace)
       (physical-adoption-handoff-start owner workspace))))
  (when (member from '(:install :handoff :follow))
    (physical-patroni-adoption-with-workspace
     owner :follow
     (physical-adoption-follow-path (physical-adoption-owner-directory owner))
     (lambda (workspace)
       (physical-adoption-follow-start owner workspace))))
  (unless (physical-patroni-adoption-terminal-follow-p)
    (error "Patroni adoption did not reach terminal fenced follow")))

(defun physical-patroni-adoption-start (settings)
  "Adopt a clean former primary only at the promoted leader's exact fork.
The remote PREPARE/PROVE commitment and journaled stage/install/handoff/follow
sequence keep the node fenced until postmaster ownership retires the terminal
follow journal. A divergent endpoint belongs to native rewind."
  (let ((profile (physical-patroni-adoption-profile settings)))
    (call-with-physical-adoption-owner
     *pgdata*
     (lambda (owner)
       (let ((client nil))
         (unwind-protect
              (progn
                (physical-patroni-adoption-check-config-includes)
                (setf client (physical-libpq-connect
                              (physical-libpq-helper-path) profile))
                (multiple-value-bind (identity fork child proof)
                    (physical-rewind-discover-history owner client :exact-fork t)
                  (declare (ignore identity fork child))
                  (let ((state (physical-adoption-inspect-primary owner)))
                    (physical-patroni-adoption-with-workspace
                     owner :stage
                     (physical-adoption-attempt-path
                      (physical-adoption-owner-directory owner))
                     (lambda (stage-directory)
                       (let ((stage (physical-adoption-stage-base
                                     state proof stage-directory
                                     (format nil "patroni_adopt_~d_~d"
                                             (sb-posix:getpid) (get-universal-time)))))
                         (physical-adoption-attempt-start-proof
                          state stage client profile))))
                    (physical-client-close client)
                    (setf client nil)
                    (physical-patroni-adoption-finish owner :install))))
           (when client (physical-client-close client)))))
     :constructor #'make-physical-patroni-adoption-owner)))

(defun physical-patroni-adoption-resume (owner profile)
  "Resume only a journaled exact-fork Patroni attempt under offline ownership.
Controller adjuncts remain present throughout installation, so Patroni can
invoke this path after an interrupted rename without losing its config."
  (let* ((record (physical-adoption-attempt-read owner))
         (auth (physical-adoption-attempt-auth-copy
                (getf (getf record :stage) :auth-files)))
         (names (mapcar #'first auth)))
    (unless (and (member "standby.signal" names :test #'equal)
                 (equal (getf (getf record :source) :conninfo)
                        (physical-libpq-profile-conninfo-datum profile))
                 (eq :standby (physical-recovery-read-signal-mode))
                 (not (physical-recovery-signal-found-p "recovery.signal")))
      (error "Patroni adoption journal or current controller route changed"))
    (physical-patroni-adoption-check-config-includes)
    (cond
      ((physical-adoption-path-present-p (physical-adoption-follow-path))
       (physical-adoption-follow-resume owner)
       (physical-patroni-adoption-finish owner :terminal))
      ((physical-adoption-path-present-p (physical-adoption-handoff-path))
       (physical-adoption-handoff-resume owner)
       (physical-patroni-adoption-finish owner :follow))
      ((physical-adoption-path-present-p (physical-adoption-install-path))
       (physical-adoption-install-resume owner)
       (physical-patroni-adoption-finish owner :handoff))
      (t
       (unless (member (getf record :phase) '(:preparing :proved))
         (error "Patroni adoption attempt cannot resume its cancelled phase"))
       (when (eq :preparing (getf record :phase))
         (physical-adoption-attempt-resume-proof owner))
       (physical-patroni-adoption-finish owner :install)))))

(defun physical-patroni-adoption-before-startup (settings)
  "Complete a requested exact-fork transition before publishing any PID.
Ordinary standby images and terminal follow retirement use normal startup."
  (let ((follow (physical-adoption-path-present-p
                 (physical-adoption-follow-path))))
    (cond
      ((and follow (physical-patroni-adoption-terminal-follow-p)) nil)
      ((or follow
           (physical-adoption-path-present-p (physical-adoption-handoff-path))
           (physical-adoption-path-present-p (physical-adoption-install-path))
           (physical-adoption-path-present-p (physical-adoption-attempt-path)))
       (let ((profile (physical-patroni-adoption-profile settings)))
         (call-with-physical-adoption-owner
          *pgdata*
          (lambda (owner) (physical-patroni-adoption-resume owner profile))
          :constructor #'make-physical-patroni-adoption-owner)))
      ((and (physical-adoption-path-present-p
             (merge-pathnames "standby.signal" *pgdata*))
            (not (physical-adoption-path-present-p
                  (physical-recovery-control-path))))
       (physical-patroni-adoption-start settings)))))
