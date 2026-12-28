;;;; Patroni configuration reload and receiver status compatibility.
(in-package #:pg)

(rove:deftest patroni-conninfo-retains-passfile-without-password
    (let* ((info (%make-physical-libpq-connection-info
                  :parameters (list (list "host" (string->bytes "127.0.0.1"))
                                    (list "passfile" (string->bytes "/tmp/pg'pass"))
                                    (list "password" (string->bytes "secret")))))
           (shown (physical-libpq-public-connection-info info)))
      (rove:ok (search "host='127.0.0.1'" shown))
      (rove:ok (search "passfile='/tmp/pg\\'pass'" shown))
      (rove:ok (not (search "secret" shown)))
      (rove:ok (not (search "password=" shown)))))

(rove:deftest patroni-wal-receiver-status-hides-details-from-ordinary-role
    (let ((old-statistics (symbol-function 'physical-follow-statistics))
          (old-viewer (symbol-function 'activity-viewer))
          (statistics (list :pid 42 :status "streaming"
                            :conninfo "passfile='/tmp/pgpass'")))
      (unwind-protect
           (progn
             (setf (symbol-function 'physical-follow-statistics)
                   (lambda () statistics)
                   (symbol-function 'activity-viewer)
                   (lambda () (values 123 nil nil)))
             (let ((values (sql-record-values (wal-receiver-result))))
               (rove:ok (= 42 (aref values 0)))
               (rove:ok (every (lambda (value) (eq +null+ value)) (subseq values 1))))
             (setf (symbol-function 'activity-viewer)
                   (lambda () (values 10 t nil)))
             (let ((values (sql-record-values (wal-receiver-result))))
               (rove:ok (equal "streaming" (aref values 1)))
               (rove:ok (equal "passfile='/tmp/pgpass'" (aref values 14)))))
        (setf (symbol-function 'physical-follow-statistics) old-statistics
              (symbol-function 'activity-viewer) old-viewer))))
