;;;; Private staging directories and startup cleanup for base backups.

(in-package #:pg)

(defvar *physical-backup-stage-lock* (sb-thread:make-mutex :name "native backup stages"))

;; A source owns only the container named for its current device, inode,
;; system identifier and canonical path digest.  The owner record also checks
;; the full path, so startup does not sweep an old reseed or relocated cluster.
(defun physical-backup-stage-container (&optional (catalog *catalog*))
  (unless (and *postmaster-data-lock* (open-stream-p *postmaster-data-lock*))
    (error "native backup stages require data directory ownership"))
  (let* ((data (truename *pgdata*))
         (parts (pathname-directory data))
         (stat (sb-posix:stat (namestring data))))
    (unless (and catalog (stringp (car (last parts))))
      (error "native backup stages require durable cluster identity"))
    (merge-pathnames (format nil ".pg-native-backups-~x-~x-~16,'0x-~16,'0x/"
                             (sb-posix:stat-dev stat) (sb-posix:stat-ino stat)
                             (catalog-system-identifier catalog)
                             (physical-store-update-digest #xCBF29CE484222325
                                                           (string->bytes (namestring data))))
                     (make-pathname :directory (butlast parts) :defaults data))))

(defun physical-backup-stage-owner-bytes (catalog)
  (let* ((data (truename *pgdata*)) (stat (sb-posix:stat (namestring data))))
    (string->bytes (format nil "PGNATIVEBACKUPSTAGES1~%~d ~d ~d~%~a~%"
                           (sb-posix:stat-dev stat) (sb-posix:stat-ino stat)
                           (catalog-system-identifier catalog) (namestring data)))))

(defun physical-backup-open-directory (path)
  (port-open-file (string-right-trim "/" (namestring path))
                  (logior sb-posix:o-rdonly sb-posix:o-directory
                          sb-posix:o-nofollow)))

(defun physical-backup-check-stage-directory (fd)
  (let ((stat (sb-posix:fstat fd)))
    (unless (and (sb-posix:s-isdir (sb-posix:stat-mode stat))
                 (= (sb-posix:stat-uid stat) (sb-posix:geteuid))
                 (= #o700 (logand #o777 (sb-posix:stat-mode stat))))
      (error "native backup stage directory is not private"))))

(defun physical-backup-open-stage-container (catalog &key create)
  (let* ((root (physical-backup-stage-container catalog))
         (owner (physical-backup-stage-owner-bytes catalog))
         (created nil))
    (unless (query-temp-lstat root)
      (unless create (return-from physical-backup-open-stage-container nil))
      (sb-posix:mkdir (string-right-trim "/" (namestring root)) #o700)
      (setf created t))
    (let ((fd (physical-backup-open-directory root)) (success nil))
      (unwind-protect
           (progn
             (physical-backup-check-stage-directory fd)
             (let ((marker (pathname (query-temp-fd-child-path fd ".owner"))))
               (when created
                 (with-open-file (stream marker :direction :output :if-exists :error
                                                :element-type '(unsigned-byte 8))
                   (sb-posix:fchmod (sb-sys:fd-stream-fd stream) #o600)
                   (write-sequence owner stream)
                   (fsync-stream stream))
                 (sb-posix:fsync fd)
                 (fsync-directory (uiop:pathname-parent-directory-pathname root)))
               (multiple-value-bind (stream size) (open-bounded-regular-file marker 16384)
                 (unwind-protect
                      (let* ((stat (sb-posix:fstat (sb-sys:fd-stream-fd stream)))
                             (bytes (make-array size :element-type '(unsigned-byte 8))))
                        (unless (and (= (sb-posix:stat-uid stat) (sb-posix:geteuid))
                                     (= 1 (sb-posix:stat-nlink stat))
                                     (= #o600 (logand #o777 (sb-posix:stat-mode stat)))
                                     (= size (read-sequence bytes stream))
                                     (equalp owner bytes))
                          (error "native backup stage owner does not match PGDATA")))
                   (close stream))))
             (setf success t)
             (values fd root))
        (unless success (sb-posix:close fd))))))

(defun physical-backup-stage-name-p (name)
  (and (= 12 (length name)) (uiop:string-prefix-p "stage." name)
       (every (lambda (char) (or (and (char<= #\a char #\z)) (and (char<= #\A char #\Z))
                                 (and (char<= #\0 char #\9))))
              (subseq name 6))))

;; Remove children through directory descriptors, without following symlinks.
;; Callers validate the owner and stage directory before allowing removal.
(defun physical-backup-remove-stage-tree (parent name &key mount expected)
  (let ((path (query-temp-fd-child-path parent name))
        (observed (when mount (physical-image-file-facts parent name))))
    (flet ((check (actual)
             (let ((original (or expected observed)))
               (unless (and (= mount (ninth actual))
                            (equal (subseq original 0 3) (subseq actual 0 3))
                            (= (fifth original) (fifth actual)))
                 (error "native backup stage cleanup found a different object or mount")))))
      (when observed (check observed))
      (let ((stat (sb-posix:lstat path)))
        (if (sb-posix:s-isdir (sb-posix:stat-mode stat))
            (let ((fd (physical-backup-open-directory (pathname path))))
              (unwind-protect
                   (progn
                     (when observed (check (physical-image-file-facts fd)))
                     (multiple-value-bind (names complete) (query-temp-directory-entry-names fd)
                       (unless complete (error "native backup stage enumeration failed"))
                       (dolist (child names)
                         (physical-backup-remove-stage-tree fd child :mount mount)))
                     (when observed (check (physical-image-file-facts parent name)))
                     (sb-posix:rmdir path))
                (sb-posix:close fd)))
            (progn
              (when observed (check (physical-image-file-facts parent name)))
              (sb-posix:unlink path)))))))

(defun physical-backup-cleanup-stages ()
  (sb-thread:with-mutex (*physical-backup-stage-lock*)
    (when (probe-file (catalog-path))
      (let ((catalog (load-catalog)))
        (multiple-value-bind (fd root) (physical-backup-open-stage-container catalog)
          (declare (ignore root))
          (when fd
            (unwind-protect
                 (multiple-value-bind (names complete) (query-temp-directory-entry-names fd)
                   (unless complete (error "native backup stage container enumeration failed"))
                   (dolist (name names)
                     (when (physical-backup-stage-name-p name)
                       (let ((child (physical-backup-open-directory
                                     (pathname (query-temp-fd-child-path fd name)))))
                         (unwind-protect (physical-backup-check-stage-directory child)
                           (sb-posix:close child)))
                       (physical-backup-remove-stage-tree fd name)))
                   (sb-posix:fsync fd))
              (sb-posix:close fd))))))))

(defun physical-backup-create-stage ()
  (sb-thread:with-mutex (*physical-backup-stage-lock*)
    (multiple-value-bind (fd root) (physical-backup-open-stage-container *catalog* :create t)
      (unwind-protect
           (uiop:ensure-directory-pathname
            (sb-posix:mkdtemp (namestring (merge-pathnames "stage.XXXXXX" root))))
        (sb-posix:close fd)))))

(defun physical-backup-delete-stage (stage &key missing-ok)
  (sb-thread:with-mutex (*physical-backup-stage-lock*)
    (multiple-value-bind (fd root) (physical-backup-open-stage-container *catalog*)
      (unless fd (error "native backup stage container disappeared"))
      (unwind-protect
           (let ((name (car (last (pathname-directory stage)))))
             (unless (and (physical-backup-stage-name-p name)
                          (equal (truename root)
                                 (truename (uiop:pathname-parent-directory-pathname stage))))
               (error "native backup stage cleanup has a foreign path"))
             (when (or (not missing-ok)
                       (query-temp-lstat (pathname (query-temp-fd-child-path fd name))))
               (physical-backup-remove-stage-tree fd name)
               (sb-posix:fsync fd)))
        (sb-posix:close fd)))))
