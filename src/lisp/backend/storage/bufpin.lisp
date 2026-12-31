;;;; Page handles, immutable reader pins and copy-on-ownership transitions.

(in-package #:pg)

(declaim (inline copy-private-page))

(defun copy-private-page (page &optional scratch)
  "Copy a whole page at the buffer or WAL ownership boundary. Count new
vectors separately from copies into caller-owned storage."
  (if scratch
      (progn (note-storage-event :page-reuse) (replace scratch page))
      (progn (note-storage-event :page-copies) (copy-seq page))))

;; A handle owns a read-only page version until release, even if WAL retires
;; the dirty reference or storage changes incarnation.  The registry records
;; distinct borrowed vectors and reader counts independently of WAL ownership;
;; it does not keep a dirty reference or scratch store alive.  An owned read
;; can also occupy a handle, but needs no registry entry.
(defstruct buf-page-handle
  page
  borrow-registry
  clean-key
  clean-generation)

(defvar *buf-borrow-lock* (sb-thread:make-mutex :name "pg borrowed pages"))
(defvar *buf-borrowed-pages* (make-hash-table :test #'eq))
(defvar *buf-borrow-limit-pages* 512)

(defun buf-page-borrowed-p (page)
  "Check whether a retired dirty page still has a registered reader."
  (sb-thread:with-mutex (*buf-borrow-lock*)
    (not (null (gethash page *buf-borrowed-pages*)))))

(defun buf-borrow-page (handle page)
  (sb-sys:without-interrupts
    (sb-thread:with-mutex (*buf-borrow-lock*)
      (let ((readers (gethash page *buf-borrowed-pages*)))
        (when (or readers (< (hash-table-count *buf-borrowed-pages*)
                             *buf-borrow-limit-pages*))
          (note-storage-event :borrows)
          (setf (gethash page *buf-borrowed-pages*) (1+ (or readers 0))
                (buf-page-handle-page handle) page
                (buf-page-handle-borrow-registry handle) *buf-borrowed-pages*)
          page)))))

(defun buf-pin-shared-page (handle page)
  "Keep PAGE stable before releasing the WAL or storage lock.
If the borrow budget is full, install an owned copy in HANDLE instead."
  (or (buf-borrow-page handle page)
      (setf (buf-page-handle-page handle) (copy-private-page page))))

(defun buf-borrow-retainable-p (handle)
  "Keep only shared pins and leave half the borrow budget for ordinary reads.
An owned copy or spill read must not become a private page cache."
  (let ((registry (buf-page-handle-borrow-registry handle)))
    (and registry
         (sb-thread:with-mutex (*buf-borrow-lock*)
           (<= (* 2 (hash-table-count registry)) *buf-borrow-limit-pages*)))))

(defun buf-release-page (handle)
  "Release a read handle, including after a WAL incarnation change.
Release is idempotent.  The saved registry, not the current registry, owns
the accounting entry; interrupts and deadlines cannot strand that entry."
  (sb-sys:without-interrupts
    (sb-sys:with-deadline (:seconds nil :override t)
      (let ((registry (buf-page-handle-borrow-registry handle)))
        (when registry
          (sb-thread:with-mutex (*buf-borrow-lock*)
            (let* ((page (buf-page-handle-page handle))
                   (readers (gethash page registry)))
              (if (= readers 1)
                  (remhash page registry)
                  (setf (gethash page registry) (1- readers))))))))
    (setf (buf-page-handle-page handle) nil
          (buf-page-handle-borrow-registry handle) nil
          (buf-page-handle-clean-key handle) nil
          (buf-page-handle-clean-generation handle) nil))
  (values))
