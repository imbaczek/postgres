;;;; Receive, bound and verify a native base image before publication.

(in-package #:pg)

(defun physical-backup-read-frame (next)
  (let ((frame (funcall next)))
    (unless (and (typep frame '(vector (unsigned-byte 8))) (<= 1 (length frame) 65536))
      (error "invalid or truncated native backup bundle frame"))
    frame))

(defun physical-backup-file-header (header name maximum &optional expected (tag #\F))
  (unless (and (>= (length header) 21) (= (aref header 0) (char-code tag)))
    (error "native backup bundle lacks its expected file"))
  (let ((length (bytes-to-u32 header 1)))
    (unless (and (<= 1 length 512) (= (length header) (+ 21 length))
                 (equalp (string->bytes name) (subseq header 5 (+ 5 length))))
      (error "native backup bundle file name or header is invalid"))
    (let ((size (replication-read-u64 header (+ 5 length)))
          (digest (replication-read-u64 header (+ 13 length))))
      (unless (and (<= size maximum)
                   (or (null expected) (and (= size (second expected)) (= digest (third expected)))))
        (error "native backup bundle file disagrees with its manifest or bound"))
      (values size digest))))

;; Consume exactly the declared data extent and its end frame while checking
;; the digest; the caller owns the output stream and its durability.

(defun physical-backup-read-page-reference (frame offset remaining reader)
  "Read an offered local page and verify its length and digest against the reference."
  (unless (and reader (= (length frame) 17) (zerop (mod offset +blcksz+))
               (<= +blcksz+ remaining) (= offset (replication-read-u64 frame 1)))
    (error "invalid native backup page reference"))
  (let* ((digest (replication-read-u64 frame 9))
         (page (funcall reader offset digest)))
    (unless (and (typep page '(vector (unsigned-byte 8)))
                 (= (length page) +blcksz+)
                 (= digest (physical-store-update-digest #xCBF29CE484222325 page)))
      (error "native backup page reference disagrees with the target"))
    page))

(defun physical-backup-receive-file-content (size expected-digest next output &optional relative page-reader)
  "Receive file data and return its digest after checking the end frame.
Validate each data extent or page reference before writing it. Hash the assembled
bytes against the sealed file digest. The caller checks the header and owns output."
  (let ((digest #xCBF29CE484222325))
    (loop with remaining = size
          while (plusp remaining)
          for frame = (physical-backup-read-frame next)
          do (multiple-value-bind (bytes start)
                 (case (code-char (aref frame 0))
                   (#\D (values frame 1))
                   (#\P (values (physical-backup-read-page-reference
                                 frame (- size remaining) remaining page-reader) 0))
                   (otherwise (error "invalid native backup file data extent")))
               (let ((count (- (length bytes) start)))
                 (unless (<= 1 count remaining) (error "invalid native backup file data extent"))
                 (setf digest (physical-store-update-digest-span digest bytes start (length bytes)))
                 (write-sequence bytes output :start start)
                 (when (and relative *physical-image-test-hook* (< count remaining))
                   (finish-output output)
                   (funcall *physical-image-test-hook* :after-partial-receive relative))
                 (decf remaining count))))
    (let ((end (physical-backup-read-frame next)))
      (unless (and (= (length end) 1) (= (aref end 0) (char-code #\E))
                   (= expected-digest digest))
        (error "native backup file end or checksum is invalid")))
    digest))

;; Descriptor-scoped receipt creates relative to held directories; the legacy
;; path retains its existing pathname-based file creation and sync behavior.

(defun call-with-private-backup-file-output (path function)
  (sb-sys:without-interrupts
    (let ((fd nil) (stream nil))
      (unwind-protect
           (progn
             (setf fd (port-open-file (namestring path)
                                      (logior sb-posix:o-wronly sb-posix:o-creat sb-posix:o-excl
                                              sb-posix:o-nofollow)
                                      #o600))
             (sb-posix:fchmod fd #o600)
             (setf stream (sb-sys:make-fd-stream fd :output t :element-type '(unsigned-byte 8)))
             (sb-sys:with-local-interrupts (funcall function stream)))
        (if stream (close stream) (when fd (sb-posix:close fd)))))))

(defun physical-backup-receive-file (directory name maximum next &key expected (timeline 1) reuse read-page)
  (unless (physical-backup-bundle-path-p name timeline)
    (error "invalid native backup destination path"))
  (let ((header (physical-backup-read-frame next)))
    (when (= (aref header 0) (char-code #\R))
      (unless (and reuse expected (physical-backup-reuse-path-p name))
        (error "unexpected native backup relation reuse"))
      (physical-image-require-output-context directory)
      (physical-backup-file-header header name maximum expected #\R)
      (funcall reuse expected)
      (return-from physical-backup-receive-file expected))
    (multiple-value-bind (size expected-digest)
        (physical-backup-file-header header name maximum expected)
      (let ((digest
              (if *physical-image-context*
                  (call-with-physical-image-output
                   directory name
                   (lambda (output)
                     (physical-backup-receive-file-content
                      size expected-digest next output name
                      (when (and expected read-page (physical-backup-reuse-path-p name))
                        (lambda (offset digest) (funcall read-page name offset digest))))))
                  (let* ((path (merge-pathnames name directory))
                         (parent (uiop:pathname-directory-pathname path)))
                    (wal-ensure-directory-durable parent)
                    (flet ((receive (output)
                             (multiple-value-prog1
                                 (physical-backup-receive-file-content size expected-digest next output)
                               (fsync-stream output))))
                      (prog1 (if (physical-backup-private-file-p name)
                                 (call-with-private-backup-file-output path #'receive)
                                 (with-open-file (output path :direction :output :if-exists :error
                                                              :if-does-not-exist :create :element-type '(unsigned-byte 8))
                                   (receive output)))
                        (fsync-directory parent)))))))
        (list name size digest)))))

;; The descriptor route checks all received names, including metadata, against
;; the manifest.  This snapshot is not a substitute for an installation check.

;; Reseed installation mode requires a descriptor scope and admits only the two
;; auxiliary guard names at the root.  Child inventories remain strict.
;; A future caller must check guard contents and identities before and after
;; image verification.
(defun physical-backup-check-received-inventory (directory manifest &key reseed-installation)
  (unless (member reseed-installation '(nil t)) (error "invalid reseed installation inventory mode"))
  (when (and reseed-installation (null *physical-image-context*))
    (error "guarded reseed inventory requires its descriptor scope"))
  (when *physical-image-context*
    (physical-image-check-inventory
     directory (append (mapcar #'first (physical-backup-metadata-bounds))
                       (mapcar #'first (getf manifest :files))
                       (when reseed-installation '(".pg_lisp.lock" "physical-reseed.install"))))))

;; Bound the file count and metadata sizes before receiving the manifest and
;; its inventory.  Check order, paths, sizes and checksums, then verify the
;; immutable recovery image and copied authentication policy before publication.
(defun physical-backup-receive-bundle (directory next &key reuse read-page)
  (let ((digest #xCBF29CE484222325)
        (magic (string->bytes "PGNATIVEBACKUP1")))
    (flet ((receive-frame ()
             (let ((frame (physical-backup-read-frame next)))
               (setf digest (physical-store-update-digest digest frame))
               frame)))
      (let* ((header (receive-frame))
             (count-offset (1+ (length magic))))
        (unless (and (= (length header) (+ count-offset 4))
                     (= (aref header 0) (char-code #\B))
                     (equalp magic (subseq header 1 count-offset)))
          (error "invalid native backup bundle header"))
        (let ((count (bytes-to-u32 header count-offset)))
          (unless (<= 6 count 1000000) (error "invalid native backup bundle file count"))
          (physical-backup-receive-file directory "physical-backup.manifest" 16777216 #'receive-frame)
          (let ((manifest (recovery-check-manifest-schema (recovery-read-manifest directory))))
            (when (get-properties manifest '(:logical-slot-copy-id))
              (error "ordinary native backup bundles cannot receive logical slot copy adjuncts"))
            (unless (= count (+ 6 (length (getf manifest :files))))
              (error "native backup bundle inventory disagrees with its manifest"))
            (dolist (entry (rest (physical-backup-metadata-bounds)))
              (physical-backup-receive-file directory (first entry) (second entry) #'receive-frame))
            (dolist (entry (getf manifest :files))
              (physical-backup-receive-file directory (first entry) (second entry) #'receive-frame
                                            :expected entry :timeline (getf manifest :timeline)
                                            :reuse reuse :read-page read-page))
            (let ((end (physical-backup-read-frame next)))
              (unless (and (= 13 (length end)) (= (aref end 0) (char-code #\Z))
                           (= count (bytes-to-u32 end 1)) (= digest (replication-read-u64 end 5)))
                (error "native backup bundle completion or checksum is invalid")))
            (let ((*pgdata* directory))
              (unless (zerop (getf (physical-recovery-read-control directory) :phase))
                (error "native backup bundle is not an immutable base image"))
              (physical-recovery-verify-base-state)
              (authentication-check-backup-policy directory)
              (physical-backup-check-received-inventory directory manifest))
            manifest))))))
