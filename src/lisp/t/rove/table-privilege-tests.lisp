;;;; Relation ownership and MAINTAIN grants use ordinary catalog transactions.
(in-package #:pg)

(cl-spec:defproperty table-privileges-round-trip
    ((owner (range integer 16384 4294967295)) (variant (range integer 0 2)))
  (:about class-from-sexp)
  (:trials (:normal 64))
  (let* ((acl (case variant
                (0 nil)
                (1 (catalog-acl-from-sexp nil))
                (2 (sql-acldefault (char-code #\r) owner))))
         (table (make-pg-class :oid 17000 :name "t" :columns #() :relfilenode 17000
                               :owner owner :acl acl))
         (image (class-to-sexp table))
         (restored (class-from-sexp image)))
    (and (= owner (pg-class-owner restored))
         (equalp acl (pg-class-acl restored))
         (class-matches-sexp-p restored image)
         (progn
           (setf (pg-class-acl restored) (if acl nil (catalog-acl-from-sexp nil)))
           (not (class-matches-sexp-p restored image))))))

(rove:deftest relation-privileges-survive-the-catalog-codec
    (unit-check-property 'table-privileges-round-trip)
  (let* ((catalog (make-catalog))
         (db (make-database :name "postgres" :oid 5))
         (table (make-pg-class :oid 17000 :name "t" :columns #() :relfilenode 17000))
         (owner (make-pg-role :oid 17001 :name "owner")))
    (setf (gethash "postgres" (catalog-databases catalog)) db
          (gethash "t" (database-tables db)) table
          (gethash "owner" (catalog-roles catalog)) owner)
    (let* ((data (catalog-to-sexp catalog))
           (item (car (getf (car (getf data :databases)) :tables)))
           (right (sql-acl-rights-mask "m")))
      (flet ((restore ()
               (gethash "t" (database-tables
                             (gethash "postgres" (catalog-databases (catalog-from-sexp data)))))))
        (rove:ok (= +bootstrap-role-oid+ (pg-class-owner (restore))))
        (setf (getf item :owner) 17001
              (getf item :acl) (list (list 0 17001 right 0)))
        (setf (car (getf (car (getf data :databases)) :tables)) item)
        (let ((restored (restore)))
          (rove:ok (= 17001 (pg-class-owner restored)))
          (rove:ok (equal (getf item :acl) (catalog-acl-to-sexp (pg-class-acl restored)))))
        (setf (getf item :owner) 17002)
        (rove:ok (rove:signals (restore) 'error))
        (setf (getf item :owner) 17001)
        (dolist (invalid (list (list (list 17002 17001 right 0))
                               (list (list 10 17002 right 0))
                               (list (list 0 17001 right right))
                               (list (list 10 17001 right 1))
                               (list (list 10 17001 0 0))
                               (list (list 10 17001 (sql-acl-rights-mask "U") 0))
                               (list (list 10 17001 right 0) (list 10 17001 right right))))
          (setf (getf item :acl) invalid)
          (rove:ok (rove:signals (restore) 'error)))))))

(rove:deftest maintenance-login-admission-reads-one-catalog-state
    (let* ((catalog (make-catalog))
           (lock (sb-thread:make-mutex :name "maintenance admission test"))
           (backend (make-backend :startup-user "maint"))
           (role (make-pg-role :oid 17001 :name "maint" :login-p t))
           (entered (sb-thread:make-semaphore :count 0))
           (release (sb-thread:make-semaphore :count 0))
           (original (symbol-function 'role-can-maintain-login-p))
           (worker nil)
           (result nil))
      (setf (gethash "maint" (catalog-roles catalog)) role)
      (unwind-protect
           (progn
             (setf (symbol-function 'role-can-maintain-login-p)
                   (lambda (current database)
                     (declare (ignore current database))
                     (sb-thread:signal-semaphore entered)
                     (sb-thread:wait-on-semaphore release)
                     t))
             (setf worker
                   (sb-thread:make-thread
                    (lambda ()
                      (let ((*catalog* catalog)
                            (*backend* backend)
                            (*write-lock* lock))
                        (setf result
                              (handler-case
                                  (progn
                                    (authentication-check-role-admission "maint" nil "postgres")
                                    :admitted)
                                (error (condition) condition)))))))
             (rove:ok (sb-thread:wait-on-semaphore entered :timeout 5))
             (rove:ok (eq worker (sb-thread:mutex-owner lock)))
             (sb-thread:signal-semaphore release)
             (sb-thread:join-thread worker)
             (rove:ok (eq result :admitted))
             (rove:ok (backend-maintenance-only-p backend)))
        (sb-thread:signal-semaphore release)
        (when (and worker (sb-thread:thread-alive-p worker))
          (sb-thread:join-thread worker))
        (setf (symbol-function 'role-can-maintain-login-p) original))))
