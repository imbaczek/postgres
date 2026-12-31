;;;; SQL access to the authorized parts of a sealed rewind image.

(in-package #:pg)

(defun rewind-readable-file-p (name)
  ;; Catalog, WAL and configuration files can contain credentials. Native
  ;; rewind transfers its sealed image over the physical replication path.
  (or (member name '("PG_VERSION" "global/pg_control" "pg_xact") :test #'equal)
      (physical-backup-reuse-path-p name)))

(defun require-rewind-function-grant (function)
  (let* ((user (backend-startup-user *backend*))
         (role (authentication-committed-role user)))
    (unless (if role
                (or (pg-role-superuser-p role) (member function (pg-role-function-grants role)))
                (string= user "postgres"))
      (ereport "42501" "permission denied for rewind file function"))))

(defun call-with-rewind-file-image (function)
  (let ((fd nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (progn
             (setf fd (port-open-file
                       (string-right-trim "/" (namestring *pgdata*))
                       (logior sb-posix:o-rdonly sb-posix:o-directory
                               sb-posix:o-nofollow)))
             (sb-sys:with-local-interrupts
               (call-with-physical-image-directory fd function :primary)))
        (when fd (sb-posix:close fd))))))

(defun rewind-readable-directory-p (name)
  (member name '("." "base" "global") :test #'equal))

(defun rewind-image-directory-fd (name)
  (if (string= name ".")
      (physical-image-context-root-fd *physical-image-context*)
      (cdr (assoc name (physical-image-context-children *physical-image-context*) :test #'equal))))

(defun sql-rewind-stat-file (name missing-ok)
  (require-rewind-function-grant :stat-file)
  (when (or (eq name +null+) (eq missing-ok +null+)) (return-from sql-rewind-stat-file +null+))
  (unless (or (rewind-readable-directory-p name) (rewind-readable-file-p name))
    (ereport "42501" "file is outside the rewind read scope"))
  (let ((stat
          (call-with-rewind-file-image
           (lambda (directory)
             (if (rewind-readable-directory-p name)
                 (sb-posix:fstat (rewind-image-directory-fd name))
                 (with-physical-image-input (stream (rewind-file-image-path name directory)
                                                    :element-type '(unsigned-byte 8)
                                                    :if-does-not-exist nil)
                   (when stream (sb-posix:fstat (sb-sys:fd-stream-fd stream)))))))))
    (unless stat
      (if (eq missing-ok t) (return-from sql-rewind-stat-file +null+)
          (ereport "58P01" "rewind source file does not exist")))
    (make-sql-record :fields +rewind-stat-file-result-fields+
                     :values (vector (sb-posix:stat-size stat)
                                     (unix-seconds-to-postgres-timestamp (sb-posix:stat-atime stat))
                                     (unix-seconds-to-postgres-timestamp (sb-posix:stat-mtime stat))
                                     (unix-seconds-to-postgres-timestamp (sb-posix:stat-ctime stat))
                                     +null+
                                     (not (null (sb-posix:s-isdir (sb-posix:stat-mode stat))))))))

(defun make-rewind-directory-result-iterator (name missing-ok include-dot-dirs)
  (require-rewind-function-grant :ls-dir)
  (when (member +null+ (list name missing-ok include-dot-dirs))
    (return-from make-rewind-directory-result-iterator (lambda () (values nil nil))))
  (unless (rewind-readable-directory-p name)
    (ereport "42501" "directory is outside the rewind read scope"))
  (let ((entries
          (call-with-rewind-file-image
           (lambda (root)
             (declare (ignore root))
             (let* ((root-p (string= name "."))
                    (path (physical-image-fd-path (rewind-image-directory-fd name)))
                    (names (directory-entry-names path :follow-symlinks t
                                                       :maximum-entries 100000
                                                       :maximum-name-bytes (* 16 1024 1024))))
               (nconc (when (eq include-dot-dirs t) (list "." ".."))
                      (remove-if-not
                       (lambda (leaf)
                         (if root-p
                             (or (rewind-readable-directory-p leaf) (rewind-readable-file-p leaf))
                             (rewind-readable-file-p (concatenate 'string name "/" leaf))))
                       names)))))))
    (lambda ()
      (when entries
        (values (pop entries) t)))))

(defun patroni-slot-state-file-name (path)
  "Recognize the exact SQL path used to copy a logical slot."
  (let ((prefix "pg_replslot/")
        (suffix "/state"))
    (when (and (uiop:string-prefix-p prefix path)
               (uiop:string-suffix-p path suffix)
               (> (length path) (+ (length prefix) (length suffix))))
      (let ((name (subseq path (length prefix) (- (length path) (length suffix)))))
        (when (slot-state-valid-name-p name) name)))))

(defun sql-read-logical-slot-state (name)
  "Read a durable logical slot image from the active primary."
  (let* ((user (backend-startup-user *backend*))
         (role (authentication-committed-role user)))
    (unless (if role
                (or (pg-role-superuser-p role) (role-can-rewind-native-p role))
                (string= user "postgres"))
      (ereport "42501" "permission denied for logical slot state")))
  (when (recovery-in-progress-p)
    (ereport "55000" "logical slot state can only be exported on the primary"))
  (sb-thread:with-mutex (*wal-lock*)
    (let ((slot (wal-find-usable-replication-slot-under-lock name)))
      (unless (and slot (wal-logical-slot-p slot)
                   (eq :reserved (wal-replication-slot-wal-status slot))
                   (wal-replication-slot-logical-provenance slot)
                   (null (wal-replication-slot-child-owner slot))
                   (wal-replication-slot-confirmed-flush-lsn slot)
                   (running-xacts-normal-xid-p (wal-replication-slot-catalog-xmin slot)))
        (ereport "58P01" "copyable logical slot state does not exist"))
      (slot-state-read
       (wal-replication-slot-directory) name
       (lambda (bytes expected-name)
         (wal-decode-replication-slot bytes expected-name)
         (unless (equalp bytes (wal-encode-replication-slot slot))
           (ereport "55000" "logical slot state differs from the registered slot"))
         bytes)))))

(defun rewind-file-image-path (name directory)
  "Resolve an admitted file name through its held parent descriptor."
  (let ((separator (position #\/ name)))
    (if separator
        (merge-pathnames (subseq name (1+ separator))
                         (physical-image-fd-path
                          (rewind-image-directory-fd (subseq name 0 separator))))
        (merge-pathnames name directory))))

(defun read-authorized-rewind-binary-file (grant name offset length missing-ok ranged-p)
  "Read within the rewind file scope after checking the exact overload's grant."
  (require-rewind-function-grant grant)
  (when (member +null+ (list name offset length missing-ok))
    (return-from read-authorized-rewind-binary-file +null+))
  (unless ranged-p
    (let ((slot-name (patroni-slot-state-file-name name)))
      (when slot-name
        (return-from read-authorized-rewind-binary-file
          (handler-case (sql-read-logical-slot-state slot-name)
            (pg-error (condition)
              (if (and missing-ok (equal (pg-error-sqlstate condition) "58P01"))
                  +null+
                  (error condition))))))))
  (unless (rewind-readable-file-p name)
    (ereport "42501" "file is outside the rewind read scope"))
  (when (and ranged-p (minusp length))
    (ereport "22023" "requested length cannot be negative"))
  (call-with-rewind-file-image
   (lambda (directory)
     (with-physical-image-input (stream (rewind-file-image-path name directory)
                                        :element-type '(unsigned-byte 8) :if-does-not-exist nil)
       (unless stream
         (if missing-ok (return-from read-authorized-rewind-binary-file +null+)
             (ereport "58P01" "rewind source file does not exist")))
       (let* ((size (sb-posix:stat-size (sb-posix:fstat (sb-sys:fd-stream-fd stream))))
              (start (if (minusp offset) (+ size offset) offset))
              (count (min (or length size) (max 0 (- size start)))))
         (when (minusp start)
           (ereport "22023" "requested offset precedes the start of the file"))
         (when (> count (* 16 1024 1024))
           (ereport "54000" "rewind file read exceeds the 16 MiB limit"))
         (let ((result (make-array count :element-type '(unsigned-byte 8))))
           (unless (or (zerop count) (file-position stream start))
             (ereport "58030" "could not seek rewind source file"))
           (let ((read (read-sequence result stream)))
             (if (= read count) result (subseq result 0 read)))))))))

(defun sql-rewind-read-binary-file (name &optional (offset 0 ranged-p) length missing-ok)
  (read-authorized-rewind-binary-file
   (if ranged-p :read-binary-file-range :read-binary-file)
   name offset length missing-ok ranged-p))

(defun sql-rewind-read-binary-file-all-missing (name missing-ok)
  (read-authorized-rewind-binary-file :read-binary-file-all-missing name 0 nil missing-ok nil))

(defun sql-rewind-read-binary-file-off-len (name offset length)
  (read-authorized-rewind-binary-file :read-binary-file-off-len name offset length nil t))
