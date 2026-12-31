;;;; Session tracking policy and attribution for prepared SELECT and DML.

(in-package #:pg)

(defun statement-tracking-enabled-p (toplevel)
  "Check the current session's tracking mode for the statement's nesting level."
  (let ((mode (and *backend*
                   (gethash "pg_stat_statements.track" (backend-settings *backend*) "top"))))
    (or (equal mode "all") (and toplevel (equal mode "top")))))

(defun statement-tracking-store ()
  "Return the store and nesting classification for a new statement."
  (let ((store *statement-statistics-store*)
        (toplevel (not (or *statement-nested-p* *active-statement-observation*))))
    (values (when (and store (statement-tracking-enabled-p toplevel)) store)
            toplevel)))

(defun statement-track-planning-p ()
  (equal "on" (gethash "pg_stat_statements.track_planning" (backend-settings *backend*))))

(defun begin-planned-statement-observation (store toplevel queryid planning-ticks &optional text)
  "Attach a resolved workload identity and publish successful planning."
  (when queryid
    (when toplevel
      (sb-thread:with-mutex (*live-operation-lock*)
        (setf (backend-activity-queryid *backend*) queryid)))
    (when store
      (let* ((database (get-database (backend-database *backend*)))
             (user (backend-startup-user *backend*))
             (role (and user (authentication-committed-role user)))
             (userid (cond (role (pg-role-oid role))
                           ((equal user "postgres") +bootstrap-role-oid+))))
        (when (and database userid)
          (let ((key (list userid (database-oid database) toplevel queryid)))
            (when planning-ticks
              (store-statement-statistics-phase
               store key :planning (statement-observation-milliseconds planning-ticks) 0 text))
            (make-statement-observation :store store :key key :text text)))))))
