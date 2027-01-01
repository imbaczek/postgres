;;;; Unit tests for authentication policy validation, HBA matching, backup I/O, and rewind SQL scope.
(in-package #:pg)

(defun auth-test-settings (hba-path ident-path &key implicit-hba implicit-ident)
  (let ((settings (make-hash-table :test #'equal)))
    (setf (gethash "hba_file" settings)
          (list :value (namestring hba-path) :implicit-path implicit-hba))
    (setf (gethash "ident_file" settings)
          (list :value (namestring ident-path) :implicit-path implicit-ident))
    settings))

(defun auth-test-write-text (path text)
  (with-open-file (stream path :direction :output :if-exists :supersede
                               :element-type 'character :external-format :utf-8)
    (write-string text stream))
  path)

(rove:deftest auth-policy-text-and-copy-bounds
    (rove:ok (authentication-text-within-bound-p ""))
  (rove:ok (authentication-text-within-bound-p "host all all 127.0.0.1/32 trust"))
  (rove:ok (authentication-text-within-bound-p (string #\Space)))
  (rove:ok (not (authentication-text-within-bound-p 42)))
  (rove:ok (not (authentication-text-within-bound-p (make-string 1048577 :initial-element #\a))))
  ;; Multi-byte UTF-8 exceeding 1 MiB byte budget while under 1 MiB char count.
  (rove:ok (not (authentication-text-within-bound-p
                 (make-string 600000 :initial-element (code-char #x00e9)))))
  (rove:ok (authentication-text-within-bound-p (string (code-char #x00e9))))
  (rove:ok (authentication-text-within-bound-p (string (code-char #x20ac))))
  (rove:ok (authentication-text-within-bound-p (string (code-char #x1f600))))
  ;; Surrogate code points are rejected.
  (rove:ok (not (authentication-text-within-bound-p (string (code-char #xd800)))))

  ;; Ident validation accepts empty and comment-only files, rejects mappings and NUL.
  (rove:ok (equal "" (ident-validate-text "" "pg_ident.conf")))
  (rove:ok (equal "# comment only
"
                  (ident-validate-text "# comment only
" "pg_ident.conf")))
  (rove:ok (rove:signals (ident-validate-text "map user pguser" "pg_ident.conf") 'simple-error))
  (rove:ok (rove:signals (ident-validate-text (string (code-char 0)) "pg_ident.conf") 'simple-error))

  ;; Deep copy of rule and policy isolates mutations and reparses complete policies.
  (let* ((hba-text (format nil "host all all 127.0.0.1/32 scram-sha-256~%"))
         (rules (hba-parse-text hba-text :source "pg_hba.conf"))
         (mismatched-rules (hba-parse-text "host all all 127.0.0.1/32 trust" :source "stale"))
         (copied-rule (authentication-copy-rule (first rules))))
    (setf (aref (hba-rule-network copied-rule) 0) 10)
    (rove:ok (= 127 (aref (hba-rule-network (first rules)) 0)))
    (let* ((hba-path #P"/tmp/pg_hba.conf")
           (ident-path #P"/tmp/pg_ident.conf")
           ;; Supply mismatched :rules to prove complete-policy copy reparses hba-text.
           (policy (make-authentication-policy :rules mismatched-rules
                                               :hba-text hba-text
                                               :ident-text "# ok
"
                                               :hba-path hba-path
                                               :ident-path ident-path))
           (settings (auth-test-settings hba-path ident-path))
           (copy (authentication-copy-policy policy)))
      (rove:ok (authentication-complete-policy-p policy))
      (rove:ok (authentication-policy-settings-p policy settings))
      (rove:ok (not (authentication-policy-settings-p policy
                                                      (auth-test-settings #P"/tmp/other.conf" ident-path))))
      (rove:ok (eq :scram (hba-rule-method (first (authentication-policy-rules copy)))))
      (rove:ok (null (authentication-copy-policy nil)))))

  ;; Incomplete policy retains explicit rule tree.
  (let* ((rules (hba-parse-text "host all all 127.0.0.1/32 trust" :source "mem"))
         (incomplete (make-authentication-policy :rules rules :hba-text "" :ident-text ""))
         (copy (authentication-copy-policy incomplete)))
    (rove:ok (not (authentication-complete-policy-p incomplete)))
    (rove:ok (eq :trust (hba-rule-method (first (authentication-policy-rules copy)))))))

(rove:deftest auth-policy-startup-and-authorize
    ;; startup-last-parameter returns the last occurrence.
    (rove:ok (equal "bob"
                    (startup-last-parameter '(("user" . "alice") ("database" . "db1") ("user" . "bob"))
                                            "user")))
  (rove:ok (null (startup-last-parameter '(("user" . "alice")) "database")))

  ;; authentication-clip-name truncates cleanly at 63 bytes and rejects split UTF-8.
  (rove:ok (equal "alice" (authentication-clip-name "alice")))
  (rove:ok (= 63 (length (authentication-clip-name (make-string 80 :initial-element #\x)))))
  (let ((split-utf8 (concatenate 'string
                                 (make-string 62 :initial-element #\a)
                                 (string (code-char #x00e9)))))
    (rove:ok (signals-sqlstate-p "22021" (authentication-clip-name split-utf8))))

  ;; authentication-startup-identities defaults database to user and blanks it for physical replication.
  (multiple-value-bind (user db)
      (authentication-startup-identities '(("user" . "alice")) nil)
    (rove:ok (equal "alice" user))
    (rove:ok (equal "alice" db)))
  (multiple-value-bind (user db)
      (authentication-startup-identities '(("user" . "repl") ("database" . "ignored")) :physical)
    (rove:ok (equal "repl" user))
    (rove:ok (equal "" db)))
  (rove:ok (signals-sqlstate-p "28000"
                               (authentication-startup-identities '(("database" . "postgres")) nil)))

  ;; IPv4 and IPv6 formatting.
  (rove:ok (equal "127.0.0.1" (authentication-peer-text #(127 0 0 1))))
  (rove:ok (equal "::1" (authentication-peer-text #(0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1))))

  ;; authentication-authorize covers trust, scram, reject, implicit-reject, physical, and nil policy.
  (let* ((hba (format nil "~{~a~%~}"
                      '("host all trust_u 127.0.0.1/32 trust"
                        "host all scram_u 127.0.0.1/32 scram-sha-256"
                        "host all reject_u 127.0.0.1/32 reject"
                        "host replication reject_u 127.0.0.1/32 reject")))
         (policy (make-authentication-policy
                  :rules (hba-parse-text hba :source "pg_hba.conf")
                  :hba-text hba :ident-text ""
                  :hba-path #P"/tmp/pg_hba.conf" :ident-path #P"/tmp/pg_ident.conf"))
         (loopback #(127 0 0 1)))
    (rove:ok (signals-sqlstate-p "28000"
                                 (authentication-authorize nil "trust_u" "postgres" loopback nil)))
    (rove:ok (eq t (authentication-authorize policy "trust_u" "postgres" loopback nil)))
    (rove:ok (eq :scram (authentication-authorize policy "scram_u" "postgres" loopback nil)))
    (rove:ok (signals-sqlstate-p "28000"
                                 (authentication-authorize policy "reject_u" "postgres" loopback nil)))
    (rove:ok (signals-sqlstate-p "28000"
                                 (authentication-authorize policy "reject_u" "" loopback :physical)))
    (rove:ok (signals-sqlstate-p "28000"
                                 (authentication-authorize policy "unknown_u" "postgres" loopback nil)))
    (rove:ok (signals-sqlstate-p "28000"
                                 (authentication-authorize policy "unknown_u" "" loopback :physical)))))

(rove:deftest auth-policy-scram-helpers-and-files
    (rove:ok (bootstrap-scram-path-p "global/pg_bootstrap_scram"))
  (rove:ok (not (bootstrap-scram-path-p "pg_hba.conf")))
  (rove:ok (equalp #(0 15 16 255) (bootstrap-scram-hex "000f10ff" 4)))
  (rove:ok (rove:signals (bootstrap-scram-hex "00ff" 4) 'simple-error))
  (rove:ok (rove:signals (bootstrap-scram-hex "00zz" 2) 'simple-error))

  (with-test-temp-dir (dir "pg-auth-policy-test-")
    (let* ((hba-path (merge-pathnames "pg_hba.conf" dir))
           (ident-path (merge-pathnames "pg_ident.conf" dir))
           (settings (auth-test-settings hba-path ident-path))
           (hba-text (format nil "host all all 127.0.0.1/32 trust~%"))
           (ident-text (format nil "# empty ident~%"))
           (backup-dir (merge-pathnames "backup/" dir)))
      (ensure-directories-exist backup-dir)
      ;; Publish files via authentication-create-file without overwriting.
      (rove:ok (authentication-create-file hba-path hba-text))
      (rove:ok (not (authentication-create-file hba-path "ignored")))
      (rove:ok (authentication-create-file ident-path ident-text))
      (multiple-value-bind (rules text) (hba-read-file hba-path)
        (rove:ok (= 1 (length rules)))
        (rove:ok (equal hba-text text)))
      (rove:ok (equal ident-text (ident-read-file ident-path)))
      (let ((policy (authentication-read-policy settings)))
        (rove:ok (authentication-complete-policy-p policy))
        (let ((*startup-installed-configuration*
                (make-startup-configuration :authentication policy)))
          (let ((captured (authentication-capture-policy)))
            (rove:ok (authentication-write-backup-policy captured backup-dir))
            (rove:ok (equal hba-text
                            (authentication-read-text (merge-pathnames "pg_hba.conf" backup-dir))))
            (rove:ok (equal ident-text
                            (authentication-read-text (merge-pathnames "pg_ident.conf" backup-dir))))
            ;; Second backup write to the same directory must fail.
            (rove:ok (rove:signals (authentication-write-backup-policy captured backup-dir)
                                   'simple-error)))))
      ;; Invalid ident file is tolerated (logged) and replaced with empty string.
      (auth-test-write-text ident-path "badmap sysuser pguser
")
      (let* ((log-output (make-string-output-stream))
             (policy (let ((*error-output* log-output))
                       (authentication-read-policy settings))))
        (rove:ok (equal "" (authentication-policy-ident-text policy)))
        (rove:ok (plusp (length (get-output-stream-string log-output)))))
      ;; authentication-entry-exists-p
      (rove:ok (authentication-entry-exists-p hba-path))
      (rove:ok (not (authentication-entry-exists-p (merge-pathnames "missing" dir)))))))

(rove:deftest auth-policy-role-admission-and-rewind-sql-scope
    (with-test-catalog (db :database "postgres" :oid 1)
      (let* ((roles (catalog-roles *catalog*))
             (nologin (make-pg-role :oid 2001 :name "nologin_u" :login-p nil))
             (plain (make-pg-role :oid 2002 :name "plain_u" :login-p t))
             (repl (make-pg-role :oid 2003 :name "repl_u" :login-p t :replication-p t))
             (rewind (make-pg-role :oid 2004 :name "rewind_u" :login-p t :native-rewind-p t
                                   :function-grants '(:ls-dir :stat-file
                                                      :read-binary-file :read-binary-file-range))))
        (setf (gethash "nologin_u" roles) nologin
              (gethash "plain_u" roles) plain
              (gethash "repl_u" roles) repl
              (gethash "rewind_u" roles) rewind)

        (rove:ok (role-can-rewind-native-p rewind))
        (rove:ok (not (role-can-rewind-native-p plain)))
        (rove:ok (signals-sqlstate-p "28000"
                                     (authentication-check-role-admission "missing_u" nil "postgres")))
        (rove:ok (signals-sqlstate-p "28000"
                                     (authentication-check-role-admission "nologin_u" nil "postgres")))
        (rove:ok (signals-sqlstate-p "42501"
                                     (authentication-check-role-admission "plain_u" :physical "postgres")))
        (rove:ok (signals-sqlstate-p "42501"
                                     (authentication-check-role-admission "plain_u" nil "postgres")))
        (rove:ok (null (authentication-check-role-admission "repl_u" :physical "postgres")))
        (rove:ok (null (authentication-check-role-admission "rewind_u" :physical "postgres")))
        (rove:ok (null (authentication-check-role-admission "rewind_u" nil "postgres")))
        (rove:ok (null (authentication-check-role-admission "postgres" nil "postgres")))

        ;; Rewind SQL scope checks.
        (let ((*backend* (make-backend :database "postgres" :startup-user "rewind_u")))
          (rove:ok (restricted-sql-session-p))
          (rove:ok (rewind-slot-name-list-p '(:parameter 1)))
          (rove:ok (rewind-slot-name-list-p '(:array-literal ((:const "s1") (:const "s2")))))
          (rove:ok (not (rewind-slot-name-list-p '(:array-literal ((:const 1))))))
          (rove:ok (rewind-sql-expression-p '(:func "pg_is_in_recovery" nil :schema "pg_catalog")))
          (rove:ok (not (rewind-sql-expression-p '(:func "pg_terminate_backend" ((:const 1))))))
          (rove:ok (rewind-sql-expression-p '(:binop "||" (:const "a") (:const "b"))))
          (rove:ok (rewind-sql-expression-p '(:cast (:const "t") :bool)))
          (rove:ok (rewind-sql-expression-p '(:not (:bool t))))
          (rove:ok (rewind-sql-expression-p '(:and (:bool t) (:bool nil))))
          (rove:ok (null (check-restricted-sql-statements
                          (parse-statements "BEGIN; SELECT pg_catalog.pg_is_in_recovery(); COMMIT"))))
          (rove:ok (null (check-restricted-sql-statements
                          (parse-statements
                           "SELECT slot_name, catalog_xmin FROM pg_catalog.pg_get_replication_slots() WHERE NOT pg_catalog.pg_is_in_recovery() AND slot_name = ANY(ARRAY['s1'])"))))
          (rove:ok (signals-sqlstate-p "42501"
                                       (check-restricted-sql-statements
                                        (parse-statements "DROP TABLE important"))))))))
