;;;; Shared helpers for migrated unit regressions and their legacy callers.
;;;; Keep PG symbols: macro tests deliberately intercept PG bindings with FLET.
(in-package #:pg)

(defun logical-test-columns ()
  (list (list :attnum 1 :name "id" :type :int4 :typmod -1 :notnull t)
        (list :attnum 2 :name "amount" :type :int8 :typmod -1 :notnull nil)
        (list :attnum 3 :name "label" :type :varchar :typmod 64 :notnull nil)))

(defun logical-test-change (kind database-oid relation-oid
                            &key old-values new-values (key-attnums '(1)))
  (make-logical-change :kind kind :database-oid database-oid
                       :relation-oid relation-oid :relation-name "logical_rows"
                       :columns (logical-test-columns)
                       :key-attnums key-attnums
                       :old-values old-values :new-values new-values))

(defun logical-test-chunk-record (xid index count)
  (let ((event
          (logical-encode-change
           (logical-test-change :insert 7 701 :new-values #(1 2 "chunk")))))
    (make-wal-record :type +wal-record-logical-changes+ :xid xid
                     :payload (logical-encode-chunk index count (list event)))))

(defun test-analyze-catalog-class-image-roundtrip (table)
  "Round-trip TABLE through the same readable catalog image used on disk."
  (let* ((*catalog* (make-catalog))
         (database (make-database :name "postgres" :oid 1)))
    (setf (gethash "postgres" (catalog-databases *catalog*)) database
          (gethash (pg-class-name table) (database-tables database)) table)
    (let* ((image (bytes->string (catalog-image-bytes)))
           (restored
             (with-standard-io-syntax
               (let ((*read-eval* nil))
                 (catalog-from-sexp (read-from-string image)))))
           (restored-database
             (gethash "postgres" (catalog-databases restored))))
      (gethash (pg-class-name table) (database-tables restored-database)))))

(defun test-query-message (query)
  (let* ((query-bytes (string->bytes query))
         (payload (make-array (1+ (length query-bytes))
                              :element-type '(unsigned-byte 8)
                              :initial-element 0)))
    (replace payload query-bytes)
    (make-frontend-message #\Q payload)))

(defun logical-test-capture-row-change (catalog table application-name byte-count)
  (let* ((*catalog* catalog)
         (*backend* (make-backend :xid 9902
                                  :application-name application-name
                                  :database "postgres")))
    (setf (backend-logical-change-bytes *backend*) byte-count)
    (handler-case
        (progn
          (logical-note-row-change :insert table :new-values #(1 "small"))
          (values t (backend-logical-change-bytes *backend*)))
      (error () (values nil (backend-logical-change-bytes *backend*))))))

(defun logical-test-capture-truncate-event (catalog byte-count)
  (let* ((*catalog* catalog)
         (*backend* (make-backend :xid 9903 :database "postgres")))
    (setf (backend-logical-change-bytes *backend*) byte-count)
    (handler-case
        (progn
          (logical-note-transaction-event :truncate
                                          '(:tables ("logical_rows")))
          (values t (backend-logical-change-bytes *backend*)))
      (error ()
        (values nil (backend-logical-change-bytes *backend*))))))

(defun unit-check-property (name &key (seed 42) profile expected-trials)
  "Run registered property NAME with SEED and optional PROFILE.
Assert that it passes, and when EXPECTED-TRIALS is given, that the
reported trial count equals EXPECTED-TRIALS."
  (let* ((args (if profile
                   (list :seed seed :profile profile)
                   (list :seed seed)))
         (data (cl-spec:result-data (apply #'cl-spec:run-property name args)))
         (actual-trials (getf data :trials))
         (status-ok (eq :passed (getf data :status)))
         (trials-ok (or (null expected-trials)
                        (eql expected-trials actual-trials)))
         (passed (and status-ok trials-ok)))
    (rove:ok passed
             (cond (passed (format nil "~s passed" name))
                   ((and status-ok expected-trials)
                    (format nil "~s ran ~s trials, expected ~s: ~s"
                            name actual-trials expected-trials data))
                   (t (format nil "~s" data))))))

(defmacro signals-sqlstate-p (expected &body body)
  "Return true when BODY signals a PG-ERROR whose SQLSTATE equals EXPECTED."
  (let ((expected-var (gensym "EXPECTED-"))
        (err-var (gensym "ERR-")))
    `(let ((,expected-var ,expected))
       (handler-case (progn ,@body nil)
         (pg-error (,err-var)
           (equal ,expected-var (pg-error-sqlstate ,err-var)))))))

(defmacro with-test-wal-env ((&key (xid 44) wal-ready) &body body)
  "Run BODY with isolated WAL page cache, dirty store, relation streams, and backend."
  `(let ((*relation-streams* (make-hash-table :test #'equal))
         (*wal-ready* ,wal-ready)
         (*wal-dirty-store* nil)
         (*wal-page-cache* (make-hash-table :test #'equal))
         (*wal-page-cache-xids* (make-hash-table :test #'equal))
         (*backend* (make-backend :xid ,xid)))
     ,@body))

(defmacro with-test-catalog ((db-var &key (database "postgres") (oid 1) xid) &body body)
  "Run BODY with a fresh *CATALOG*, *BACKEND*, and registered database bound to DB-VAR."
  (let ((name-var (gensym "DB-NAME-")))
    `(let* ((,name-var ,database)
            (*catalog* (make-catalog))
            (*backend* (make-backend :database ,name-var :xid ,xid))
            (,db-var (make-database :name ,name-var :oid ,oid)))
       (setf (gethash ,name-var (catalog-databases *catalog*)) ,db-var)
       ,@body)))

(defmacro with-test-temp-dir ((dir-var &optional (prefix "pg-test-")) &body body)
  "Create a private temporary directory with mkdtemp and delete it on exit."
  (let ((template-var (gensym "TEMPLATE-")))
    `(let* ((,template-var (namestring (merge-pathnames (concatenate 'string ,prefix "XXXXXX")
                                                        (uiop:temporary-directory))))
            (,dir-var (uiop:ensure-directory-pathname (sb-posix:mkdtemp ,template-var))))
       (unwind-protect
            (progn ,@body)
         (ignore-errors
          (uiop:delete-directory-tree ,dir-var :validate t :if-does-not-exist :ignore))))))
