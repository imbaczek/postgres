(in-package #:pg-physical-tests)

(defun authentication-test-manifest ()
  (list :version 3 :system-id 123 :cluster-identity "auth#identity"
        :timeline 1 :checkpoint 152 :checkpoint-start 32 :end 152
        :next-xid 3 :source-pin "copy" :files '(("PG_VERSION" 3 9)) :auth-policy-required 1 :checksum-intent 0))

(cl-spec:defproperty authentication-manifest-required-flag-is-exact
    ((value (range integer -2 3)))
  (:about pg::recovery-check-manifest-schema)
  (:trials (:normal 200))
  (let ((manifest (authentication-test-manifest)))
    (setf (getf manifest :auth-policy-required) value)
    (eql (= value 1)
         (handler-case (progn (pg::recovery-check-manifest-schema manifest) t)
           (error () nil)))))

(deftest generated-authentication-manifest-required-flag
    (let ((data (cl-spec:result-data
                 (cl-spec:run-property 'authentication-manifest-required-flag-is-exact :seed 42))))
      (ok (eq :passed (getf data :status)) (format nil "~s" data))))

(deftest authentication-backup-manifest-requires-exact-required-fields
    (let ((good (authentication-test-manifest)))
      (ok (eq good (pg::recovery-check-manifest-schema good)))
      (dolist (bad (list (append good '(:auth-policy-required 1))
                         (append good '(:checksum-intent 0))
                         (append '(:auth-policy-required 1) good)
                         (let ((copy (copy-list good)))
                           (remf copy :auth-policy-required) copy)
                         (let ((copy (copy-list good)))
                           (remf copy :checksum-intent) copy)))
        (ok (signals (pg::recovery-check-manifest-schema bad))))
      (dolist (value '(1.0 nil 2))
        (let ((bad (copy-list good)))
          (setf (getf bad :auth-policy-required) value)
          (ok (signals (pg::recovery-check-manifest-schema bad)))))
      (setf (getf good :version) 2)
      (ok (signals (pg::recovery-check-manifest-schema good)))))

(deftest rewind-backup-stream-rejects-changed-authentication-metadata
    (with-physical-store-directory (root)
      (let* ((manifest (authentication-test-manifest))
             (hba (merge-pathnames "pg_hba.conf" root))
             (frames nil))
        (write-recovery-manifest-text root (pg::physical-bootstrap-manifest-text manifest))
        (dolist (name '("recovery.required" "physical-recovery.control"
                        "pg_ident.conf" "authentication.initialized"))
          (write-startup-config (merge-pathnames name root) "metadata"))
        (write-startup-config hba "host all all all reject")
        (let* ((entries (pg::physical-backup-bundle-entries root manifest))
               (digest (nth-value 1 (pg::recovery-read-manifest root)))
               (base (pg::physical-backup-lease-captured-base manifest digest))
               (request (backup-lease-test-request))
               (other (copy-tree request))
               (seal-digest (pg::physical-rewind-write-stage-seal root request base entries)))
          (ok (equal entries (pg::physical-rewind-stage-sealed-entries root request base manifest seal-digest)))
          (setf (getf other :token) (make-string 64 :initial-element #\b))
          (ok (signals (pg::physical-rewind-stage-sealed-entries root other base manifest seal-digest) 'error))
          (let ((different-base (copy-list base)))
            (incf (getf different-base :manifest-digest))
            (ok (signals (pg::physical-rewind-stage-sealed-entries root request different-base manifest seal-digest)
                         'error)))
          (write-startup-config hba "host all all all trust")
          (ok (equal manifest (pg::recovery-read-manifest root)))
          (ok (signals (pg::physical-backup-send-bundle
                        root manifest (lambda (frame) (push frame frames))
                        :expected-entries entries)
                       'error))
          (ok (null frames))
          (let ((replacement (pg::physical-backup-bundle-entries root manifest)))
            (pg::physical-rewind-write-stage-seal root request base replacement)
            (ok (signals (pg::physical-rewind-stage-sealed-entries root request base manifest seal-digest)
                         'error))))
        (let ((digest (nth-value 1 (pg::recovery-read-manifest root))))
          (ok (pg::physical-backup-bundle-entries root manifest :manifest-digest digest))
          (write-recovery-manifest-text
           root (concatenate 'string (pg::physical-bootstrap-manifest-text manifest) " "))
          (ok (equal manifest (pg::recovery-read-manifest root)))
          (ok (signals (pg::physical-backup-bundle-entries root manifest :manifest-digest digest)
                       'error))))))

(deftest authentication-backup-verifier-is-bounded-and-private
    (with-physical-store-directory (root)
      (let* ((manifest (authentication-test-manifest))
             (name "global/pg_bootstrap_scram")
             (path (merge-pathnames name root))
             (text (format nil "PGSCRAM1 4096 ~a ~a ~a~%"
                           (make-string 32 :initial-element #\a)
                           (make-string 64 :initial-element #\b)
                           (make-string 64 :initial-element #\c))))
        (push (list name 256 0) (getf manifest :files))
        (ok (signals (pg::recovery-check-manifest-schema manifest) 'error))
        (setf (second (first (getf manifest :files))) (length text))
        (ok (eq manifest (pg::recovery-check-manifest-schema manifest)))
        (write-recovery-manifest-text root (pg::physical-bootstrap-manifest-text manifest))
        (ensure-directories-exist path)
        (pg::authentication-create-file (merge-pathnames "authentication.initialized" root)
                                        pg::*authentication-marker-text*)
        (pg::authentication-create-file (merge-pathnames "pg_hba.conf" root)
                                        (format nil "host all all 127.0.0.1/32 trust~%"))
        (pg::authentication-create-file (merge-pathnames "pg_ident.conf" root)
                                        (format nil "# mappings~%"))
        (ok (signals (pg::authentication-check-backup-policy root) 'error))
        (ok (pg::authentication-create-file path text))
        (ok (not (signals (pg::authentication-check-backup-policy root) 'error)))
        (sb-posix:chmod (namestring path) #o644)
        (ok (signals (pg::authentication-check-backup-policy root) 'error)))))

(deftest authentication-required-backup-never-bootstraps-missing-adjuncts
    (call-with-pid-owner
     (lambda (root)
       (write-recovery-manifest-text
        root (pg::physical-bootstrap-manifest-text
              (authentication-test-manifest)))
       (multiple-value-bind (native overrides) (pg::startup-cli-inputs (list "-D" (namestring root)))
         (let ((settings (pg::startup-load-settings native overrides)))
           (ok (signals (pg::authentication-prepare-startup settings)))
           (dolist (name '("pg_hba.conf" "pg_ident.conf" "authentication.initialized"))
             (ok (not (probe-file (merge-pathnames name root)))))
           (write-startup-config (merge-pathnames "pg_hba.conf" root) "host all all all reject")
           (write-startup-config (merge-pathnames "pg_ident.conf" root) "# local mappings")
           (write-startup-config (pg::authentication-marker-path root) pg::*authentication-marker-text*)
           (ok (pg::authentication-prepare-startup settings))
           (write-startup-config (merge-pathnames "pg_hba.conf" root)
                                 "host all alice 127.0.0.1/32 reject")
           (ok (pg::authentication-prepare-startup settings))
           (delete-file (merge-pathnames "pg_ident.conf" root))
           (ok (signals (pg::authentication-prepare-startup settings))))))))

(deftest authentication-backup-copies-the-installed-generation-without-source-path-reads
    (with-physical-store-directory (root)
      (let* ((source (merge-pathnames "source/" root))
             (target (merge-pathnames "target/" root))
             (hba (merge-pathnames "pg_hba.conf" source))
             (ident (merge-pathnames "pg_ident.conf" source)))
        (write-startup-config hba "host all all all reject")
        (write-startup-config ident "# preserve comments")
        (ensure-directories-exist (merge-pathnames "placeholder" target))
        (multiple-value-bind (native overrides)
            (pg::startup-cli-inputs (list "-D" (namestring source)))
          (let* ((settings (pg::startup-load-settings native overrides))
                 (pg::*authentication-policy* (pg::authentication-read-policy settings))
                 (pg::*startup-installed-configuration*
                   (pg::startup-prepare-installation settings native overrides pg::*authentication-policy*)))
            (write-startup-config hba "host all all all md5")
            (delete-file ident)
            (pg::authentication-write-backup-policy (pg::authentication-capture-policy) target)
            (ok (equal "host all all all reject"
                       (nth-value 1 (pg::hba-read-file (merge-pathnames "pg_hba.conf" target)))))
            (ok (equal "# preserve comments" (pg::ident-read-file (merge-pathnames "pg_ident.conf" target))))
            (ok (pg::authentication-check-marker target))
            (ok (signals (pg::authentication-write-backup-policy pg::*authentication-policy* target)))))))
  (let ((pg::*startup-installed-configuration* nil) (pg::*authentication-policy* nil))
    (ok (signals (pg::authentication-capture-policy)))))

(deftest authentication-interrupted-backup-never-initializes-default-policy
    (dolist (existing-hba '(nil t))
      (call-with-pid-owner
       (lambda (root)
         (pg::physical-bootstrap-mark-target root)
         (when existing-hba
           (write-startup-config (merge-pathnames "pg_hba.conf" root) "host all all all reject"))
         (multiple-value-bind (native overrides) (pg::startup-cli-inputs (list "-D" (namestring root)))
           (ok (signals (pg::authentication-prepare-startup
                         (pg::startup-load-settings native overrides))))
           (ok (not (probe-file (merge-pathnames "pg_ident.conf" root))))
           (ok (not (probe-file (pg::authentication-marker-path root))))
           (if existing-hba
               (ok (equal "host all all all reject"
                          (nth-value 1 (pg::hba-read-file (merge-pathnames "pg_hba.conf" root)))))
               (ok (not (probe-file (merge-pathnames "pg_hba.conf" root))))))))))
