;;;; Check backup authentication requirements before installing startup defaults.

(in-package #:pg)

(defun authentication-check-backup-policy (directory)
  "Require the marker and both canonical policy files when the backup manifest
requires them. Validate the files before allowing startup to create defaults."
  (when (authentication-entry-exists-p (merge-pathnames "physical-backup.manifest" directory))
    (let ((manifest (recovery-check-manifest-schema (recovery-read-manifest directory))))
      (when (find-if #'bootstrap-scram-path-p (getf manifest :files) :key #'first)
        (let ((*pgdata* directory))
          (read-bootstrap-scram-verifier)))
      (when (eql 1 (getf manifest :auth-policy-required))
        (authentication-check-marker directory)
        (hba-read-file (merge-pathnames "pg_hba.conf" directory))
        (ident-read-file (merge-pathnames "pg_ident.conf" directory))
        t))))

(defun authentication-preflight-startup (settings)
  "Check existing policy and backup requirements before creating defaults.
An unmarked target with recovery.required but no manifest cannot acquire fresh
defaults; a marked target must retain a valid marker and readable HBA file."
  (authentication-check-backup-policy *pgdata*)
  (let ((marked (authentication-entry-exists-p (authentication-marker-path *pgdata*)))
        (hba (pathname (startup-setting-value settings "hba_file"))))
    (when (and (not marked)
               (authentication-entry-exists-p (merge-pathnames "recovery.required" *pgdata*))
               (not (authentication-entry-exists-p
                     (merge-pathnames "physical-backup.manifest" *pgdata*))))
      (error "incomplete recovery image cannot initialize authentication defaults"))
    (when marked (authentication-check-marker *pgdata*))
    (unless (and (not marked)
                 (authentication-owned-default-p settings "hba_file" "pg_hba.conf")
                 (not (authentication-entry-exists-p hba)))
      (hba-read-file hba)))
  t)

(defun authentication-prepare-startup (settings)
  "Initialize implicit PGDATA defaults only while owning the data directory.
Never replace existing files; validate the candidate and publish the marker last.
A marked cluster must not silently recreate a missing HBA file."
  (unless (and *postmaster-data-lock* (postmaster-pid-owned-p)
               (equal (truename *pgdata*) *postmaster-pid-directory*))
    (error "authentication initialization requires owned PGDATA"))
  (authentication-preflight-startup settings)
  (let ((marked (authentication-entry-exists-p (authentication-marker-path *pgdata*))))
    (unless marked
      (when (authentication-owned-default-p settings "hba_file" "pg_hba.conf")
        (authentication-create-file (merge-pathnames "pg_hba.conf" *pgdata*)
                                    *authentication-default-hba*))
      (when (authentication-owned-default-p settings "ident_file" "pg_ident.conf")
        (authentication-create-file (merge-pathnames "pg_ident.conf" *pgdata*) "")))
    (let ((policy (authentication-read-policy settings)))
      (unless marked
        (authentication-create-file (authentication-marker-path *pgdata*) *authentication-marker-text*))
      (authentication-check-marker *pgdata*)
      (fsync-directory *pgdata*)
      policy)))
