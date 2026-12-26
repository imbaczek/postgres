;;;; Loaded through the control REPL of a disposable, single-client server.
(in-package #:pg)

(defvar *scan-probe-counts* nil)
(defvar *scan-probe-limit* *buf-borrow-limit-pages*)

(defun scan-probe-install ()
  "Compare vector identity at the pin boundary and count alternate read paths.
Statement resource counters record I/O but do not distinguish pins from copies.
Install once per disposable process, outside all timed measurements."
  (let ((pin (symbol-function 'buf-pin-shared-page))
        (acquire (symbol-function 'buf-acquire-read-page)))
    (flet ((record (kind)
             (when (and *backend* *scan-probe-counts*)
               (incf (gethash kind *scan-probe-counts* 0)))))
      (setf (symbol-function 'buf-pin-shared-page)
            (lambda (handle page)
              (let ((result (funcall pin handle page)))
                (record (if (eq result page) :borrowed :copied))
                result))
            (symbol-function 'buf-acquire-read-page)
            (lambda (handle node block &optional (fork :main) scratch)
              (let ((result (funcall acquire handle node block fork scratch)))
                (when result
                  (record :acquired)
                  (when (buf-page-handle-borrow-registry handle) (record :registered)))
                result)))
      (dolist (entry '((buf-read . :direct_reads)
                       (buf-read-clean-page . :clean)
                       (smgr-clean-hit-locked . :hits)
                       (smgr-cached-index-meta-locked . :meta)
                       (smgr-read-home-page . :reads)
                       (wal-dirty-fill-spilled-page . :spill)))
        (let ((original (symbol-function (car entry)))
              (kind (cdr entry)))
          (setf (symbol-function (car entry))
                (lambda (&rest args)
                  (declare (dynamic-extent args))
                  (record kind)
                  (apply original args))))))))

(defun scan-probe-start (force-copies-p)
  (setf *buf-borrow-limit-pages* (if force-copies-p 0 *scan-probe-limit*)
        *scan-probe-counts* (make-hash-table)))

(defun scan-probe-finish ()
  (let ((counts (shiftf *scan-probe-counts* nil)))
    (setf *buf-borrow-limit-pages* *scan-probe-limit*)
    (format t "~&PAGES")
    (dolist (key '(:acquired :borrowed :copied :registered :direct_reads
                   :clean :hits :meta :reads :spill))
      (format t " ~a=~d" key (gethash key counts 0)))
    (sb-thread:with-mutex (*buf-borrow-lock*)
      (format t " RETAINED=~d~%" (hash-table-count *buf-borrowed-pages*)))))
