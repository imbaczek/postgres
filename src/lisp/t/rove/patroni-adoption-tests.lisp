;;;; Patroni adoption adjunct inventory checks.

(in-package #:pg)

(rove:deftest patroni-adoption-validates-ordered-controller-adjuncts
    (let* ((empty #xCBF29CE484222325)
           (auth (mapcar (lambda (name) (list name 0 empty))
                         '("authentication.initialized" "pg_hba.conf" "pg_ident.conf")))
           (signal (list "standby.signal" 0 empty))
           (config (list "postgresql.conf" 1 1))
           (dynamic (list "patroni.dynamic.json" 1 2))
           (entries (append auth (list signal config dynamic))))
      (rove:ok (equal entries (physical-adoption-attempt-auth-copy entries)))
      (rove:ok (equal (append auth (list signal config))
                      (physical-adoption-attempt-auth-copy
                       (append auth (list signal config)))))
      (rove:ok (rove:signals
                (physical-adoption-attempt-auth-copy
                 (append auth (list config signal dynamic))) 'error))
      (rove:ok (rove:signals
                (physical-adoption-attempt-auth-copy
                 (append auth (list signal dynamic))) 'error))
      (rove:ok (rove:signals
                (physical-adoption-attempt-auth-copy
                 (append auth (list signal config config))) 'error))
      (rove:ok (rove:signals
                (physical-adoption-attempt-auth-copy
                 (append auth (list signal config (list "unexpected.conf" 1 3)))) 'error))
      (rove:ok (rove:signals
                (physical-adoption-attempt-auth-copy
                 (append auth (list signal (list "postgresql.conf" 0 empty)))) 'error))
      (rove:ok (rove:signals
                (physical-adoption-attempt-auth-copy
                 (append auth (list (list "standby.signal" 1 1) config))) 'error))))

(rove:deftest patroni-adoption-refuses-unpreserved-configuration-includes
    (with-test-temp-dir (directory "patroni-adoption-config-")
      (let ((*pgdata* directory))
        (with-open-file (stream (merge-pathnames "postgresql.conf" directory)
                                :direction :output :if-exists :error)
          (write-line "include 'postgresql.base.conf'" stream))
        (with-open-file (stream (merge-pathnames "postgresql.base.conf" directory)
                                :direction :output :if-exists :error)
          (write-line "port = '5432'" stream))
        (rove:ok (physical-patroni-adoption-check-config-includes))
        (with-open-file (stream (merge-pathnames "postgresql.base.conf" directory)
                                :direction :output :if-exists :supersede)
          (write-line "include_dir 'unpreserved'" stream))
        (rove:ok (rove:signals
                  (physical-patroni-adoption-check-config-includes) 'error))
        (with-open-file (stream (merge-pathnames "postgresql.base.conf" directory)
                                :direction :output :if-exists :supersede)
          (write-line "port = '5432'" stream))
        (with-open-file (stream (merge-pathnames "postgresql.auto.conf" directory)
                                :direction :output :if-exists :error)
          (write-line "include_if_exists 'unpreserved.conf'" stream))
        (rove:ok (rove:signals
                  (physical-patroni-adoption-check-config-includes) 'error)))))

(rove:deftest patroni-adoption-requires-canonical-active-config
    (with-test-temp-dir (directory "patroni-adoption-profile-")
      (let* ((*pgdata* directory)
             (settings (make-hash-table :test #'equal)))
        (setf (gethash "primary_conninfo" settings)
              (list :value "host=127.0.0.1" :source :file)
              (gethash "config_file" settings)
              (list :value (namestring (merge-pathnames "postgresql.conf" directory))
                    :source :override))
        (rove:ok (physical-patroni-adoption-profile settings))
        (setf (getf (gethash "config_file" settings) :value)
              (namestring (merge-pathnames "custom.conf" directory)))
        (rove:ok (rove:signals
                  (physical-patroni-adoption-profile settings) 'error)))))

(rove:deftest patroni-adoption-retained-controller-content-check
    (let* ((empty #xCBF29CE484222325)
           (auth (list (list "authentication.initialized" 0 empty)
                       (list "pg_hba.conf" 1 1)
                       (list "pg_ident.conf" 0 empty)
                       (list "standby.signal" 0 empty)
                       (list "postgresql.conf" 1 2)))
           (attempt (list :stage (list :auth-files auth)))
           (stage (loop for name in '("authentication.initialized" "pg_hba.conf"
                                      "pg_ident.conf" "postgresql.conf" "standby.signal")
                        collect (list name (list (list name :file #o600 1 2 3 4)))))
           (live (copy-tree stage)))
      (rove:ok (physical-adoption-install-retained-content-p attempt stage live))
      (setf (seventh (first (second (assoc "pg_hba.conf" live :test #'equal)))) 5)
      (rove:ok (not (physical-adoption-install-retained-content-p
                     attempt stage live)))))

(rove:deftest patroni-adoption-retry-cleans-only-unpublished-workspace
    (with-test-temp-dir (parent "patroni-adoption-retry-")
      (let ((root (merge-pathnames "data/" parent))
            (scratch nil))
        (ensure-directories-exist root)
        (sb-posix:chmod (namestring root) #o700)
        (with-open-file (stream (merge-pathnames ".pg_lisp.lock" root)
                                :direction :output :if-exists :error)
          (write-string "" stream))
        (let ((*pgdata* root))
          (call-with-physical-adoption-owner
           root
           (lambda (owner)
             (let ((journal (physical-adoption-install-path root)))
               (rove:ok
                (rove:signals
                 (physical-patroni-adoption-with-workspace
                  owner :install journal
                  (lambda (workspace)
                    (setf scratch workspace)
                    (with-open-file (stream (merge-pathnames "payload" workspace)
                                            :direction :output :if-exists :error)
                      (write-line "clone" stream))
                    (error "retryable proof failure")))
                 'error))
               (rove:ok (not (physical-adoption-path-present-p scratch)))
               (rove:ok
                (rove:signals
                 (physical-patroni-adoption-with-workspace
                  owner :install journal
                  (lambda (workspace)
                    (setf scratch workspace)
                    (with-open-file (stream journal :direction :output
                                                    :if-exists :error)
                      (write-line "published" stream))
                    (error "post-publication failure")))
                 'error))
               (rove:ok (physical-adoption-path-present-p scratch))))
           :constructor #'make-physical-patroni-adoption-owner)))))

(rove:deftest patroni-adoption-rejects-writable-workspace-parent
    (with-test-temp-dir (parent "patroni-adoption-writable-parent-")
      (let ((root (merge-pathnames "data/" parent)))
        (ensure-directories-exist root)
        (sb-posix:chmod (namestring root) #o700)
        (with-open-file (stream (merge-pathnames ".pg_lisp.lock" root)
                                :direction :output :if-exists :error)
          (write-string "" stream))
        (let ((*pgdata* root))
          (call-with-physical-adoption-owner
           root
           (lambda (owner)
             (let ((workspace (physical-patroni-adoption-workspace
                               owner :install 0))
                   (reached nil))
               (unwind-protect
                    (progn
                      (sb-posix:chmod (namestring parent) #o777)
                      (rove:ok
                       (rove:signals
                        (physical-patroni-adoption-with-workspace
                         owner :install (physical-adoption-install-path root)
                         (lambda (path) (declare (ignore path))
                           (setf reached t)))
                        'error))
                      (rove:ok (not reached))
                      (rove:ok (not (physical-adoption-path-present-p workspace))))
                 (sb-posix:chmod (namestring parent) #o700))))
           :constructor #'make-physical-patroni-adoption-owner)))))

(rove:deftest patroni-adoption-retry-preserves-published-workspace-after-root-rebind
    (with-test-temp-dir (parent "patroni-adoption-root-rebind-")
      (let ((root (merge-pathnames "data/" parent))
            (moved (merge-pathnames "moved-data/" parent))
            (scratch nil))
        (ensure-directories-exist root)
        (sb-posix:chmod (namestring root) #o700)
        (with-open-file (stream (merge-pathnames ".pg_lisp.lock" root)
                                :direction :output :if-exists :error)
          (write-string "" stream))
        (let ((*pgdata* root))
          (call-with-physical-adoption-owner
           root
           (lambda (owner)
             (let ((journal (physical-adoption-install-path root)))
               (rove:ok
                (rove:signals
                 (physical-patroni-adoption-with-workspace
                  owner :install journal
                  (lambda (workspace)
                    (setf scratch workspace)
                    (with-open-file (stream journal :direction :output
                                                    :if-exists :error)
                      (write-line "published" stream))
                    (sb-posix:rename (string-right-trim "/" (namestring root))
                                     (string-right-trim "/" (namestring moved)))
                    (sb-posix:mkdir (namestring root) #o700)
                    (error "root rebound")))
                 'error))
               (rove:ok (physical-adoption-path-present-p scratch))
               (rove:ok (physical-adoption-path-present-p
                         (merge-pathnames (file-namestring journal) moved)))))
           :constructor #'make-physical-patroni-adoption-owner)))))

(rove:deftest patroni-adoption-retry-preserves-replaced-sibling
    (with-test-temp-dir (parent "patroni-adoption-sibling-rebind-")
      (let ((root (merge-pathnames "data/" parent))
            (moved (merge-pathnames "original-workspace/" parent))
            (scratch nil))
        (ensure-directories-exist root)
        (sb-posix:chmod (namestring root) #o700)
        (with-open-file (stream (merge-pathnames ".pg_lisp.lock" root)
                                :direction :output :if-exists :error)
          (write-string "" stream))
        (let ((*pgdata* root))
          (call-with-physical-adoption-owner
           root
           (lambda (owner)
             (rove:ok
              (rove:signals
               (physical-patroni-adoption-with-workspace
                owner :install (physical-adoption-install-path root)
                (lambda (workspace)
                  (setf scratch workspace)
                  (sb-posix:rename (string-right-trim "/" (namestring workspace))
                                   (string-right-trim "/" (namestring moved)))
                  (sb-posix:mkdir (namestring workspace) #o700)
                  (error "workspace rebound")))
               'error))
             (rove:ok (physical-adoption-path-present-p scratch))
             (rove:ok (physical-adoption-path-present-p moved)))
           :constructor #'make-physical-patroni-adoption-owner)))))
