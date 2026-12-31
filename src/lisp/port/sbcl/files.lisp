;;;; files.lisp -- durable page I/O over SBCL file streams.

(in-package #:pg)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

(defconstant +postmaster-o-cloexec+ #o2000000
  "Linux bits/fcntl-linux.h O_CLOEXEC, shared by storage and postmaster descriptors.
SB-POSIX does not export this flag in the supported SBCL.")

(sb-alien:define-alien-routine ("flock" physical-store-flock) sb-alien:int
  (fd sb-alien:int) (operation sb-alien:int))

(defun port-try-exclusive-file-lock (fd)
  "Try to take a nonblocking exclusive lock on the open file description."
  ;; LOCK_EX | LOCK_NB.
  (zerop (physical-store-flock fd 6)))

(defun port-open-file (path flags &optional (mode 0) (inheritance :close-on-exec))
  "Open PATH with native flags and return a caller-owned descriptor.
Set close-on-exec atomically by default. :INHERIT passes FLAGS through unchanged."
  (sb-posix:open path (ecase inheritance
                        (:close-on-exec (logior flags +postmaster-o-cloexec+))
                        (:inherit flags))
                 mode))

(defstruct (port-file-lock-identity (:constructor %make-port-file-lock-identity)
                                    (:copier nil))
  (fd nil :read-only t)
  (device nil :read-only t)
  (inode nil :read-only t))

(defun port-capture-file-lock-identity (stream)
  (let* ((fd (sb-sys:fd-stream-fd stream))
         (stat (sb-posix:fstat fd)))
    (%make-port-file-lock-identity :fd fd :device (sb-posix:stat-dev stat)
                                   :inode (sb-posix:stat-ino stat))))

(defun port-private-file-identity-p (stat device inode)
  (and (sb-posix:s-isreg (sb-posix:stat-mode stat))
       (= 1 (sb-posix:stat-nlink stat))
       (= (sb-posix:geteuid) (sb-posix:stat-uid stat))
       (zerop (logand #o077 (sb-posix:stat-mode stat)))
       (= device (sb-posix:stat-dev stat))
       (= inode (sb-posix:stat-ino stat))))

(defun port-file-lock-identity-matches-p (identity stream path)
  (let ((fd (port-file-lock-identity-fd identity))
        (device (port-file-lock-identity-device identity))
        (inode (port-file-lock-identity-inode identity)))
    (and (open-stream-p stream)
         (= fd (sb-sys:fd-stream-fd stream))
         (port-private-file-identity-p (sb-posix:lstat (namestring path)) device inode)
         (port-private-file-identity-p (sb-posix:fstat fd) device inode))))

(defstruct (port-data-directory-identity (:constructor %make-port-data-directory-identity)
                                         (:copier nil))
  (device nil :read-only t)
  (inode nil :read-only t)
  (lock nil :read-only t)
  (pid nil :read-only t))

(defun port-capture-data-directory-identity (directory lock pid-stream)
  "Save the root identity and the open lock and PID file identities for revalidation.
The caller retains both streams and closes them."
  (let ((root (sb-posix:lstat (namestring directory))))
    (%make-port-data-directory-identity
     :device (sb-posix:stat-dev root) :inode (sb-posix:stat-ino root)
     :lock (port-capture-file-lock-identity lock)
     :pid (port-capture-file-lock-identity pid-stream))))

(defun port-owned-data-directory-p (stat)
  (and (sb-posix:s-isdir (sb-posix:stat-mode stat))
       (= (sb-posix:geteuid) (sb-posix:stat-uid stat))
       (member (logand #o777 (sb-posix:stat-mode stat)) '(#o700 #o750))))

(defun directory-pathname (path)
  "Return PATH as an absolute directory pathname (trailing slash).

Relative data directories are resolved against the current working
directory, matching PostgreSQL.  Making them absolute matters because
CL's RENAME-FILE merges a relative target with the source's directory."
  (let* ((s (string path))
         (with-slash (if (and (> (length s) 0)
                              (char= (char s (1- (length s))) #\/))
                         s
                         (concatenate 'string s "/")))
         (pn (pathname with-slash)))
    (if (eq (first (pathname-directory pn)) :absolute)
        pn
        (merge-pathnames pn (uiop:getcwd)))))

(defun port-validate-data-directory (directory)
  "Check the resolved PGDATA directory's type, owner, and permissions."
  (unless (port-owned-data-directory-p (sb-posix:stat directory))
    (error "data directory has wrong type, ownership or permissions; require 0700 or 0750")))

(defun port-check-data-directory-identity (identity directory lock pid-stream)
  "Verify the root and both named bindings against the borrowed open files.
The root must retain its owner, accepted mode and identity. Each open file
and its named entry must identify the captured private regular file.
The caller checks the exclusive lock separately."
  (let ((root (sb-posix:lstat (namestring directory))))
    (unless (and (port-owned-data-directory-p root)
                 (= (port-data-directory-identity-device identity) (sb-posix:stat-dev root))
                 (= (port-data-directory-identity-inode identity) (sb-posix:stat-ino root)))
      (error "postmaster data directory identity changed")))
  (flet ((check (file stream name)
           (let ((path (merge-pathnames name directory)))
             (unless (port-file-lock-identity-matches-p file stream path)
               (error "postmaster ownership file identity changed: ~a" path)))))
    (check (port-data-directory-identity-lock identity) lock ".pg_lisp.lock")
    (check (port-data-directory-identity-pid identity) pid-stream "postmaster.pid")))

(defun port-data-directory-lock-key (identity)
  "Return the device and inode expected by the existing physical owner scopes."
  (let ((lock (port-data-directory-identity-lock identity)))
    (values (port-file-lock-identity-device lock) (port-file-lock-identity-inode lock))))

(defun port-open-private-lock-file (path &key existing-only)
  "Open a dedicated regular lock file. The caller owns the returned stream.
EXISTING-ONLY requires an existing private file and leaves its mode unchanged."
  (let* ((fd (port-open-file (namestring path)
                             (logior sb-posix:o-rdwr (if existing-only 0 sb-posix:o-creat)
                                     sb-posix:o-nonblock sb-posix:o-nofollow) #o600))
         (success nil))
    (unwind-protect
         (let ((stat (sb-posix:fstat fd)))
           (unless (and (sb-posix:s-isreg (sb-posix:stat-mode stat))
                        (= (sb-posix:stat-uid stat) (sb-posix:geteuid))
                        (= (sb-posix:stat-nlink stat) 1))
             (error "data ownership lock is not a dedicated regular file"))
           (unless (= #o600 (logand #o7777 (sb-posix:stat-mode stat)))
             (when existing-only (error "offline recovery requires a private data lock"))
             (sb-posix:fchmod fd #o600))
           (prog1 (sb-sys:make-fd-stream fd :input t :output t
                                            :element-type '(unsigned-byte 8) :auto-close t)
             (setf success t)))
      (unless success (sb-posix:close fd)))))

(defun port-acquire-data-directory-lock (stream)
  "Try a nonblocking exclusive lock on STREAM and return it, or signal failure.
The caller must keep STREAM open while the lock is needed and close it on exit."
  (unless (port-try-exclusive-file-lock (sb-sys:fd-stream-fd stream))
    (error "data directory is already owned by another pg-lisp process"))
  stream)

(sb-alien:define-alien-routine ("mkostemp" port-mkostemp) sb-alien:int
  (template (* (sb-alien:unsigned 8))) (flags sb-alien:int))

;; Rename names relative to held directory descriptors for anchored publication.

(sb-alien:define-alien-routine ("renameat" port-renameat) sb-alien:int
  (from-directory sb-alien:int) (from sb-alien:c-string)
  (to-directory sb-alien:int) (to sb-alien:c-string))

(sb-alien:define-alien-routine ("linkat" port-linkat) sb-alien:int
  (from-directory sb-alien:int) (from sb-alien:c-string)
  (to-directory sb-alien:int) (to sb-alien:c-string) (flags sb-alien:int))

(sb-alien:define-alien-routine ("unlinkat" port-unlinkat) sb-alien:int
  (directory sb-alien:int) (name sb-alien:c-string) (flags sb-alien:int))

(defun open-exclusive-temporary-file (template)
  "Create a private temporary inode from TEMPLATE with close-on-exec set atomically.
The caller must establish cleanup before calling and mask interrupts until the
returned descriptor and path are recorded. Ownership then passes to the caller;
an incomplete return closes the descriptor and removes any known temporary path."
  (let* ((bytes (concatenate '(vector (unsigned-byte 8))
                             (sb-ext:string-to-octets (namestring template) :external-format :utf-8)
                             #(0)))
         (fd nil) (path nil) (complete nil))
    (when (find 0 bytes :end (1- (length bytes))) (error "NUL in temporary file template"))
    (unwind-protect
         (sb-sys:with-pinned-objects (bytes)
           (sb-sys:without-interrupts
             (setf fd (port-mkostemp
                       (sb-alien:sap-alien (sb-sys:vector-sap bytes) (* (sb-alien:unsigned 8)))
                       +postmaster-o-cloexec+))
             (when (minusp fd)
               (let ((errno (sb-alien:get-errno)))
                 (error 'sb-posix:syscall-error :name 'mkostemp :errno errno)))
             (setf path (pathname (sb-ext:octets-to-string
                                   bytes :end (1- (length bytes)) :external-format :utf-8))
                   complete t)
             (values fd path)))
      (unless complete
        (when (and fd (not (minusp fd))) (ignore-errors (sb-posix:close fd)))
        (when path (ignore-errors (sb-posix:unlink (namestring path))))))))

(defun open-bounded-regular-file (path maximum &optional writable)
  "Open PATH as a bounded regular file and return its stream and byte size.
Check the opened descriptor before allocating a buffer. Do not follow a final
symlink or block opening a FIFO. The caller owns and must close the stream."
  (let ((fd (port-open-file (namestring path)
                            (logior (if writable sb-posix:o-rdwr sb-posix:o-rdonly)
                                    sb-posix:o-nofollow sb-posix:o-nonblock)))
        (stream nil))
    (unwind-protect
         (let* ((stat (sb-posix:fstat fd)) (size (sb-posix:stat-size stat)))
           (unless (and (sb-posix:s-isreg (sb-posix:stat-mode stat)) (<= 0 size maximum))
             (error "invalid bounded regular file: ~a" path))
           (setf stream (sb-sys:make-fd-stream fd :input t :output writable
                                                  :element-type '(unsigned-byte 8)))
           (values stream size))
      (unless stream (sb-posix:close fd)))))

(defun read-bounded-regular-file (path maximum &key (minimum 0) stabilize)
  "Read the descriptor's checked byte count, enforcing MINIMUM and MAXIMUM.
With STABILIZE, open read-write and sync the checked file then its parent before
reading from the same descriptor. The caller must exclude concurrent renames.
Otherwise inspection reads do not sync. Reject short reads and close on every exit;
callers needing a coherent view across publications must compare control images."
  (multiple-value-bind (stream size) (open-bounded-regular-file path maximum stabilize)
    (unwind-protect
         (progn
           (unless (<= minimum size) (error "invalid regular metadata length: ~a" path))
           (when stabilize
             (fsync-stream stream)
             (fsync-directory (uiop:pathname-directory-pathname path)))
           (let ((bytes (make-array size :element-type '(unsigned-byte 8))))
             (unless (= size (read-sequence bytes stream)) (error "short regular file read: ~a" path))
             bytes))
      (close stream))))

(defun physical-file-exclusive-flock-generic-p (text inode)
  ;; Accept the current Linux fdinfo format only when one whole-file advisory
  ;; write flock and the fdinfo inode both identify INODE.  Keep the input and
  ;; numeric fields bounded and reject ambiguous or incomplete lock records.
  (flet ((fields (line)
           (remove "" (uiop:split-string line :separator '(#\Space #\Tab)) :test #'equal))
         (unsigned (value radix positive)
           (and (<= 1 (length value) 20)
                (every (lambda (character) (digit-char-p character radix)) value)
                (or (not positive) (some (lambda (character) (char/= character #\0)) value)))))
    (and (stringp text) (<= (length text) 4096)
         (let* ((lines (uiop:split-string text :separator '(#\Newline)))
                (locks (remove-if-not
                        (lambda (line) (and (<= 5 (length line)) (string= "lock:" line :end2 5))) lines))
                (identities (remove-if-not
                             (lambda (line) (and (<= 4 (length line)) (string= "ino:" line :end2 4))) lines)))
           (and (= 1 (length locks)) (= 1 (length identities))
                (let ((row (fields (first locks)))
                      (identity (fields (first identities))))
                  (and (= 9 (length row)) (= 2 (length identity))
                       (equal "lock:" (first row)) (equal "ino:" (first identity))
                       (unsigned (second identity) 10 t)
                       (= inode (parse-integer (second identity)))
                       (< 1 (length (second row)))
                       (char= #\: (char (second row) (1- (length (second row)))))
                       (unsigned (subseq (second row) 0 (1- (length (second row)))) 10 t)
                       (equal '("FLOCK" "ADVISORY" "WRITE") (subseq row 2 5))
                       (unsigned (sixth row) 10 t)
                       (equal '("0" "EOF") (subseq row 7))
                       (let ((file (uiop:split-string (seventh row) :separator '(#\:))))
                         (and (= 3 (length file))
                              (unsigned (first file) 16 nil)
                              (unsigned (second file) 16 nil)
                              (unsigned (third file) 10 t)
                              (= inode (parse-integer (third file))))))))))))

(defun physical-file-exclusive-flock-p (text inode)
  ;; Use stack scratch for simple strings and unsigned 64-bit inode values,
  ;; rejecting text longer than 4096 characters.  Other input types use the
  ;; generic parser to preserve their existing behavior.
  (declare (optimize (speed 3) (safety 2) (debug 1)))
  (if (and (typep text 'simple-string) (typep inode '(unsigned-byte 64)))
      (and (<= (length text) 4096)
           (let ((spans (make-array 18 :element-type '(unsigned-byte 32))))
             (declare (dynamic-extent spans))
             (%fdinfo-flock-p text inode spans)))
      (physical-file-exclusive-flock-generic-p text inode)))

(defun physical-file-fdinfo-text (buffer end)
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer) (type fixnum end)
           (optimize (speed 3) (safety 2) (debug 1)))
  ;; A decoding condition can retain its input.  Copy non-ASCII data before
  ;; decoding so a malformed input cannot retain the caller's stack buffer.
  (sb-ext:octets-to-string
   (if (loop for index fixnum below end always (< (aref buffer index) 128))
       buffer
       (copy-seq buffer))
   :end end :external-format :ascii))

(defun physical-file-holds-exclusive-flock-p (borrowed-fd)
  ;; BORROWED-FD stays with its caller.  This function owns and closes only
  ;; the fdinfo descriptor or its stream.  Proc files can report a zero stat
  ;; size, so read a bounded buffer and use the extra byte to detect overflow.
  ;; The surrounding fstats and fdinfo describe evidence at this check, while
  ;; the caller remains responsible for the lock descriptor's lifetime.
  (let ((before (sb-posix:fstat borrowed-fd))
        (fd nil) (stream nil)
        (buffer (make-array 4097 :element-type '(unsigned-byte 8) :initial-element 0)))
    (declare (dynamic-extent buffer))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (setf fd (port-open-file (format nil "/proc/self/fdinfo/~d" borrowed-fd)
                                      (logior sb-posix:o-rdonly sb-posix:o-nofollow
                                              sb-posix:o-nonblock))
                   stream (sb-sys:make-fd-stream fd :input t :element-type '(unsigned-byte 8))))
           (let ((length (read-sequence buffer stream))
                 (after (sb-posix:fstat borrowed-fd)))
             (and (<= length 4096)
                  (= (sb-posix:stat-dev before) (sb-posix:stat-dev after))
                  (= (sb-posix:stat-ino before) (sb-posix:stat-ino after))
                  (physical-file-exclusive-flock-p
                   (physical-file-fdinfo-text buffer length)
                   (sb-posix:stat-ino after)))))
      (if stream (close stream) (when fd (sb-posix:close fd))))))

(defvar *physical-file-flock-revocation-state*
  (list (make-hash-table :test #'eq :weakness :key)
        (sb-thread:make-mutex :name "file lock revocation"))
  "Keep observed flock loss and its mutex across live reloads.")

;; The weak registry retains observed lock loss while its stream or owner lives.
;; Rechecking an already revoked owner does not mark a replacement stream.
;; Registry updates use the mutex with interrupts deferred.  The descriptor
;; probe permits local interrupts, then latches a failed observation before an
;; interrupt can escape.  Checks on both sides of the probe see concurrent loss.
(destructuring-bind (revoked lock) *physical-file-flock-revocation-state*
  (defun physical-file-revoke-flock (stream &optional owner)
    (sb-sys:without-interrupts
      (sb-thread:with-mutex (lock)
        (unless (and owner (gethash owner revoked))
          (when (streamp stream) (setf (gethash stream revoked) t)))
        (when owner (setf (gethash owner revoked) t))))
    (values))

  (defun physical-file-check-exclusive-flock (stream &optional owner)
    (unless (streamp stream)
      (physical-file-revoke-flock stream owner)
      (error "physical file lost its exclusive lock"))
    (flet ((check-revocation ()
             (when (sb-sys:without-interrupts
                     (sb-thread:with-mutex (lock)
                       (when (or (gethash stream revoked)
                                 (and owner (gethash owner revoked)))
                         (when owner (setf (gethash owner revoked) t))
                         t)))
               (error "physical file lost its exclusive lock"))))
      (check-revocation)
      ;; The probe can be interrupted.  Mask only the transition from an
      ;; ordinary failed observation to permanent revocation.
      (sb-sys:without-interrupts
        (unless (sb-sys:with-local-interrupts
                  (handler-case-noninterrupt
                   (and (open-stream-p stream)
                        (physical-file-holds-exclusive-flock-p (sb-sys:fd-stream-fd stream)))
                   (condition nil)))
          (sb-thread:with-mutex (lock)
            (setf (gethash stream revoked) t)
            (when owner (setf (gethash owner revoked) t)))
          (error "physical file lost its exclusive lock")))
      (check-revocation))
    t))

(defun open-relation-file (pathname &key create)
  (when create (ensure-directories-exist pathname))
  (open pathname
        :direction :io
        :element-type '(unsigned-byte 8)
        :if-exists :overwrite
        :if-does-not-exist (if create :create :error)))

(defun relation-nblocks (stream)
  (let ((len (file-length stream)))
    (floor len +blcksz+)))

(defvar *port-positional-relation-io-p* nil
  "Select positional relation writes. Relation reads always use positional I/O.")

;; Keep the pinned buffer address unboxed at the foreign call.
(declaim (inline %port-relation-pread %port-relation-pwrite))

(sb-alien:define-alien-routine ("pread" %port-relation-pread) sb-alien:long
  (fd sb-alien:int) (buffer sb-alien:system-area-pointer)
  (length sb-alien:unsigned-long) (offset sb-alien:long))

(sb-alien:define-alien-routine ("pwrite" %port-relation-pwrite) sb-alien:long
  (fd sb-alien:int) (buffer sb-alien:system-area-pointer)
  (length sb-alien:unsigned-long) (offset sb-alien:long))

(declaim (inline port-transfer-file-span))

(defun port-transfer-file-span (address size offset write-p transfer)
  "Retry interrupted and partial transfers, advancing both byte offsets.
Inline TRANSFER so the pinned address stays unboxed across system calls."
  (loop with done = 0
        while (< done size)
        for position = (+ offset done)
        for count = (funcall transfer (sb-sys:sap+ address done) (- size done) position)
        do (cond ((plusp count) (incf done count))
                 ((zerop count)
                  (when write-p (error "short positional file write"))
                  (return done))
                 (t
                  (let ((errno (sb-alien:get-errno)))
                    (unless (= errno sb-posix:eintr)
                      (error "positional file ~a failed at byte ~d (errno ~d)"
                             (if write-p "write" "read") position errno)))))
        finally (return done)))

(defun port-transfer-file-bytes (fd bytes size offset write-p &optional (start 0))
  "Transfer up to SIZE bytes between BYTES at START and the file at OFFSET.
Leave the file position unchanged so a spilled page can be read directly
into a WAL record without a seek, a temporary array or a second copy.
Borrow displaced octet storage for writes. Stage non-simple reads until the
transfer finishes so an error cannot partially change the caller's buffer."
  (unless (and (typep start 'fixnum) (typep size 'fixnum)
               (<= 0 start (+ start size) (length bytes)))
    (error "invalid positional I/O span at ~s for ~s bytes" start size))
  (let* ((buffer (if (or (typep bytes '(simple-array (unsigned-byte 8) (*)))
                         (and write-p (typep bytes '(vector (unsigned-byte 8)))))
                     bytes
                     (make-array size :element-type '(unsigned-byte 8))))
         (buffer-start (if (eq bytes buffer) start 0))
         (done 0))
    (when (and write-p (not (eq buffer bytes)))
      (replace buffer bytes :start2 start :end2 (+ start size)))
    (sb-kernel:with-array-data ((storage buffer) (base buffer-start) (end (+ buffer-start size)))
      (declare (ignore end))
      (sb-sys:with-pinned-objects (storage)
        (setf done
              (port-transfer-file-span
               (sb-sys:sap+ (sb-sys:vector-sap storage) base) size offset write-p
               (lambda (address count position)
                 (if write-p
                     (%port-relation-pwrite fd address count position)
                     (%port-relation-pread fd address count position)))))))
    (when (and (not write-p) (not (eq buffer bytes)))
      (replace bytes buffer :start1 start :end2 done))
    done))

(sb-alien:define-alien-type port-relation-iovec
    (sb-alien:struct port-relation-iovec
                     (base sb-alien:system-area-pointer)
                     (length sb-alien:unsigned-long)))

(sb-alien:define-alien-routine ("pwritev" %port-relation-pwritev) sb-alien:long
  (fd sb-alien:int)
  (iov sb-alien:system-area-pointer)
  (count sb-alien:int)
  (offset sb-alien:long))

(sb-alien:define-alien-type port-relation-iovec-array
    (sb-alien:array port-relation-iovec 16))

(defconstant +port-relation-write-vector-limit+
  (/ (sb-alien:alien-size port-relation-iovec-array :bytes)
     (sb-alien:alien-size port-relation-iovec :bytes)))

(defun port-write-relation-vector (stream block bytes offsets)
  "Write full pages from one pinned vector without changing STREAM's position."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes))
  (let ((fd (sb-sys:fd-stream-fd stream))
        (count (length offsets))
        (position (* block +blcksz+))
        (first 0))
    (assert (<= 1 count +port-relation-write-vector-limit+))
    (sb-sys:with-pinned-objects (bytes)
      (sb-alien:with-alien ((entries port-relation-iovec-array))
        ;; Keep DEREF inside SLOT. Binding the alien struct as a loop variable
        ;; makes SBCL allocate a wrapper per entry on both passes.
        (macrolet ((field (index name)
                     `(sb-alien:slot (sb-alien:deref entries ,index) ',name)))
          (loop for offset in offsets
                for index from 0
                do (assert (<= 0 offset (+ offset +blcksz+) (length bytes)))
                   (setf (field index base) (sb-sys:sap+ (sb-sys:vector-sap bytes) offset)
                         (field index length) +blcksz+))
          (loop with remaining = (* count +blcksz+)
                for transferred = (%port-relation-pwritev
                                   fd (sb-alien:alien-sap (sb-alien:addr (sb-alien:deref entries first)))
                                   (- count first) position)
                do (cond ((= transferred remaining) (return))
                         ((plusp transferred)
                          (decf remaining transferred)
                          (incf position transferred)
                          (loop while (plusp transferred)
                                for size = (field first length)
                                do (if (>= transferred size)
                                       (progn (decf transferred size) (incf first))
                                       (setf (field first base) (sb-sys:sap+ (field first base) transferred)
                                             (field first length) (- size transferred)
                                             transferred 0))))
                         ((zerop transferred) (error "short vectored relation write"))
                         (t (let ((errno (sb-alien:get-errno)))
                              (unless (= errno sb-posix:eintr)
                                (error "vectored relation write failed at byte ~d (errno ~d)"
                                       position errno))))))))))
  (values))

(defun port-write-relation-span (stream block bytes size)
  "Write SIZE bytes starting at BLOCK, preserving the selected I/O mode."
  (if *port-positional-relation-io-p*
      (port-transfer-file-bytes (sb-sys:fd-stream-fd stream) bytes size (* block +blcksz+) t)
      (progn
        (unless (file-position stream (* block +blcksz+))
          (error "could not position relation for writing"))
        (write-sequence bytes stream :end size)
        (finish-output stream)))
  (values))

(defun port-read-relation-span (stream block bytes size)
  "Read up to SIZE bytes at BLOCK without changing STREAM's position.
Relation writers finish buffered output before releasing the storage lock."
  (port-transfer-file-bytes (sb-sys:fd-stream-fd stream) bytes size (* block +blcksz+) nil))

(defun read-page (stream block &optional scratch)
  "Read BLOCK into SCRATCH or a fresh page. Return NIL on a short read."
  (let ((buf (or scratch (make-array +blcksz+ :element-type '(unsigned-byte 8)))))
    (assert (= (length buf) +blcksz+))
    (let ((n (port-read-relation-span stream block buf +blcksz+)))
      (if (< n +blcksz+)
          nil
          buf))))

(defun write-page (stream block page)
  (port-write-relation-span stream block page (length page)))

(defun fsync-stream (stream)
  (finish-output stream)
  (sb-posix:fsync (sb-sys:fd-stream-fd stream)))

(defun fsync-directory (dir)
  "Sync DIR after a rename. Keep the descriptor owned across interrupts."
  (sb-sys:without-interrupts
    (let ((fd (port-open-file (namestring dir) (logior sb-posix:o-rdonly sb-posix:o-directory))))
      (unwind-protect
           (sb-sys:with-local-interrupts (sb-posix:fsync fd))
        (sb-posix:close fd)))))

;; Optional limits are enforced during readdir, counting entries and encoded
;; UTF-8 name bytes.  NIL imposes no limit; cleanup closes the
;; directory even when decoding, enumeration, or a bound check fails.

(defun directory-entry-names (path &key follow-symlinks maximum-entries maximum-name-bytes)
  "Return the raw entry names in PATH, or NIL if PATH is initially absent.

Do not resolve child names; hidden entries and dangling links are included.
FOLLOW-SYMLINKS permits the directory itself to be a symlink.  An enumeration
error is reported rather than returning a partial inventory."
  (unless (every (lambda (bound) (or (null bound) (typep bound '(integer 0 *))))
                 (list maximum-entries maximum-name-bytes))
    (error "invalid directory inventory bound"))
  (let* ((trimmed (string-right-trim "/" (namestring path)))
         (name (if (zerop (length trimmed)) "/" trimmed))
         (stat (handler-case (funcall (if follow-symlinks #'sb-posix:stat #'sb-posix:lstat) name)
                 (sb-posix:syscall-error (condition)
                   (unless (= (sb-posix:syscall-errno condition) sb-posix:enoent)
                     (error condition))))))
    (when stat
      (unless (= #o040000 (logand #o170000 (sb-posix:stat-mode stat)))
        (error "directory inventory requires an ordinary directory: ~a" path))
      (let ((directory (sb-posix:opendir name)))
        (unwind-protect
             (loop with count = 0 and name-bytes = 0
                   for entry = (progn (sb-alien:set-errno 0) (sb-posix:readdir directory))
                   for errno = (sb-alien:get-errno)
                   for item = (unless (sb-alien:null-alien entry) (sb-posix:dirent-name entry))
                   do (when (and (sb-alien:null-alien entry) (not (zerop errno)))
                        (error "could not read directory ~a: errno ~d" path errno))
                   until (sb-alien:null-alien entry)
                   unless (member item '("." "..") :test #'string=)
                     do (when (or (and maximum-entries (> (incf count) maximum-entries))
                                  (and maximum-name-bytes
                                       (> (incf name-bytes
                                                (length (sb-ext:string-to-octets item :external-format :utf-8)))
                                          maximum-name-bytes)))
                          (error "directory inventory exceeds its entry or name bound"))
                     and collect item)
          (sb-posix:closedir directory))))))

(defun durable-state-file-paths (directory type)
  "Sync the inventory directory, including when empty, then return sorted raw
entry names of TYPE as paths. If absent, sync its parent without creating it.
The caller excludes concurrent changes; the reader validates selected entries."
  (let ((entries (directory-entry-names directory)))
    (handler-case (fsync-directory directory)
      (sb-posix:syscall-error (condition)
        (if (and (= (sb-posix:syscall-errno condition) sb-posix:enoent) (null entries))
            (fsync-directory (uiop:pathname-parent-directory-pathname directory))
            (error condition))))
    (loop for name in (sort entries #'string<)
          when (equal (pathname-type name) type)
            collect (merge-pathnames name directory))))

(defvar *logical-test-failpoint-hook* nil)

(defvar *logical-test-failpoint-lock*
  (sb-thread:make-mutex :name "logical replication test failpoint"))

(defvar *logical-test-failpoint-count* 0)

(defvar *logical-test-failpoint-fired-p* nil)

(defun logical-test-failpoint-lsn-value (text)
  (let ((slash (and (stringp text) (position #\/ text))))
    (unless (and slash (plusp slash) (< slash (1- (length text))))
      (error "invalid logical test failpoint LSN ~s" text))
    (+ (ash (parse-integer text :end slash :radix 16) 32)
       (parse-integer text :start (1+ slash) :radix 16))))

(defun logical-test-failpoint-position-after-p (details threshold-text)
  (or (null threshold-text)
      (let ((position (second details)))
        (and (integerp position)
             (> position (logical-test-failpoint-lsn-value threshold-text))))))

(defun logical-test-failpoint-guard-open-p (guard-file)
  (or (null guard-file) (probe-file guard-file)))

(defun logical-test-failpoint-selected-p (point &optional details)
  (let ((selected (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT")))
    (when (and selected
               (string-equal selected (string-downcase (symbol-name point))))
      (let ((object (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_OBJECT")))
        (when (and object (not (equal object (first details))))
          (return-from logical-test-failpoint-selected-p nil)))
      (let ((guard-file
              (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_GUARD_FILE")))
        (unless (logical-test-failpoint-guard-open-p guard-file)
          (return-from logical-test-failpoint-selected-p nil)))
      (let ((after-text
              (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_LSN_AFTER")))
        ;; Boundary and acknowledgement hooks may repeat for keepalives. An
        ;; optional LSN threshold targets the first durable progress beyond a
        ;; known marker instead of counting unrelated replies.
        (unless (logical-test-failpoint-position-after-p details after-text)
          (return-from logical-test-failpoint-selected-p nil))
        (let* ((hit-text
                 (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_HIT"))
               (hit (if hit-text
                        (parse-integer hit-text :junk-allowed nil)
                        1)))
          (unless (plusp hit)
            (error "PG_LISP_TEST_FAILPOINT_HIT must be positive"))
          (sb-thread:with-mutex (*logical-test-failpoint-lock*)
            (unless *logical-test-failpoint-fired-p*
              (incf *logical-test-failpoint-count*)
              (when (= *logical-test-failpoint-count* hit)
                (setf *logical-test-failpoint-fired-p* t)
                t))))))))

(defun logical-test-failpoint-mark-once (path point)
  (ensure-directories-exist path)
  (if (probe-file path)
      nil
      (handler-case
          (with-open-file (stream path
                                  :direction :output
                                  :if-exists :error
                                  :if-does-not-exist :create)
            (format stream "~a ~a~%" point (sb-posix:getpid))
            (finish-output stream)
            (fsync-stream stream)
            (fsync-directory
             (make-pathname :name nil :type nil :defaults path))
            t)
        (file-error (condition)
          (if (probe-file path) nil (error condition))))))

(defun logical-test-failpoint (point &rest details)
  "Run a private, disabled-by-default replication failpoint."
  (when *logical-test-failpoint-hook*
    (apply *logical-test-failpoint-hook* point details))
  (when (logical-test-failpoint-selected-p point details)
    (let* ((action (or (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_ACTION")
                       "error"))
           (once-file
             (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_ONCE_FILE")))
      (when (and (string-equal action "crash") (null once-file))
        (error "crash failpoints require PG_LISP_TEST_FAILPOINT_ONCE_FILE"))
      (when (or (null once-file)
                (logical-test-failpoint-mark-once once-file point))
        (cond
          ((string-equal action "crash")
           (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill)
           (error "SIGKILL returned at logical failpoint ~a" point))
          ((string-equal action "error")
           (error "injected error at logical failpoint ~a" point))
          ((string-equal action "pause")
           (let ((release-file
                   (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_RELEASE_FILE")))
             (unless release-file
               (error "pause failpoints require PG_LISP_TEST_FAILPOINT_RELEASE_FILE"))
             (loop until (probe-file release-file) do (sleep 0.05))))
          (t
           (error "unknown logical failpoint action ~s" action))))))
  (values))

(defun open-atomic-image-file (temporary-path mode synchronous-write-p)
  "Create a fresh staging inode. The caller serializes use of this name.
A crash can leave a regular file behind. Unlink it before retrying so a stale
link cannot redirect a write to the file being replaced."
  (let ((name (namestring temporary-path)))
    (flet ((create ()
             (port-open-file name (logior sb-posix:o-wronly sb-posix:o-creat
                                          sb-posix:o-excl sb-posix:o-nofollow
                                          (if synchronous-write-p sb-posix:o-sync 0))
                             (or mode #o666))))
      (handler-case (create)
        (sb-posix:syscall-error (condition)
          (cond
            ((= sb-posix:enoent (sb-posix:syscall-errno condition))
             (ensure-directories-exist temporary-path))
            ((= sb-posix:eexist (sb-posix:syscall-errno condition))
             (unless (sb-posix:s-isreg (sb-posix:stat-mode (sb-posix:lstat name)))
               (error condition))
             (sb-posix:unlink name))
            (t (error condition)))
          (create))))))

(defun atomic-replace-file (target-path temporary-path directory contents
                            &key (element-type 'character) mode
                              (fsync-function #'sb-posix:fsync fsync-function-supplied-p) fsync-stream-function
                              (rename-function #'sb-posix:rename) before-rename after-rename
                              (fsync-directory-function #'fsync-directory))
  "Write and sync TEMPORARY-PATH before atomically replacing TARGET-PATH.
CONTENTS is a stream writer or a complete byte vector. The latter can go
straight to the descriptor. RENAME-FUNCTION must return on success.
Sync DIRECTORY after rename to make the new name durable."
  (when (and (vectorp contents) fsync-stream-function)
    (error "byte images require descriptor sync"))
  (let* ((owned nil)
         (slot-file-p (equal (pathname-type target-path) "slot"))
         (synchronous-write-p
           ;; One block is the measured cutoff for synchronous writes. The
           ;; transfer handles partial writes. Slot failpoints and explicit
           ;; sync callbacks retain their separate sync boundary.
           (and (vectorp contents) (<= 1 (length contents) +blcksz+)
                (not fsync-function-supplied-p) (not slot-file-p))))
    (flet ((slot-failpoint (point)
             (when slot-file-p (logical-test-failpoint point target-path))))
      (sb-sys:without-interrupts
        (unwind-protect
             (progn
               (let ((fd nil) (stream nil) (synced nil))
                 (unwind-protect
                      (progn
                        (setf fd (open-atomic-image-file temporary-path mode synchronous-write-p)
                              owned t)
                        (unless (vectorp contents)
                          (setf stream (sb-sys:make-fd-stream fd :output t :element-type element-type)))
                        (sb-sys:with-local-interrupts
                          (when mode (sb-posix:fchmod fd mode))
                          (slot-failpoint :slot-file-before-write)
                          (if stream
                              (progn (funcall contents stream) (finish-output stream))
                              (port-transfer-file-bytes fd contents (length contents) 0 t))
                          (slot-failpoint :slot-file-after-write)
                          (slot-failpoint :slot-file-before-fsync)
                          (cond (fsync-stream-function (funcall fsync-stream-function stream))
                                ((not synchronous-write-p) (funcall fsync-function fd)))
                          (setf synced t)
                          (slot-failpoint :slot-file-after-fsync)))
                   (cond (stream (close stream :abort (not synced)))
                         (fd (sb-posix:close fd)))))
               (sb-sys:with-local-interrupts
                 (slot-failpoint :slot-file-before-rename)
                 (when before-rename (funcall before-rename)))
               ;; A successful rename consumes the temporary name. Retire it
               ;; before a pending interrupt can unwind through cleanup.
               (funcall rename-function (namestring temporary-path) (namestring target-path))
               (setf owned nil)
               (sb-sys:with-local-interrupts
                 (when after-rename (funcall after-rename))
                 (slot-failpoint :slot-file-after-rename)
                 (slot-failpoint :slot-file-before-directory-fsync)
                 (funcall fsync-directory-function directory)
                 (slot-failpoint :slot-file-after-directory-fsync-before-memory-publication)))
          (when owned (ignore-errors (delete-file temporary-path)))))))
  (values))

(defmacro with-posix-fds (bindings &body body)
  "Bind POSIX file descriptors and close each non-NIL descriptor in reverse order.
Each binding is (VAR &optional INIT-FORM)."
  (labels ((expand (remaining)
             (if (null remaining)
                 `(progn ,@body)
                 (destructuring-bind (var &optional init) (car remaining)
                   `(let ((,var ,init))
                      (unwind-protect
                           ,(expand (cdr remaining))
                        (when ,var (sb-posix:close ,var))))))))
    (expand bindings)))

(defmacro with-atomic-output ((stream target-path temporary-path directory
                               &rest options)
                              &body body)
  "Write BODY to a temporary file and atomically replace TARGET-PATH."
  `(atomic-replace-file ,target-path ,temporary-path ,directory
                        (lambda (,stream) ,@body)
                        ,@options))
