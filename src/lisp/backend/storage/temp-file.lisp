;;;; Owned temporary files, stream acquisition and per-backend space accounting.

(in-package #:pg)

(defun create-query-temp-scope-directory (directory)
  "Create a private directory exclusively; do not adopt an existing name."
  (sb-posix:mkdir (namestring directory) #o700)
  directory)

(defun query-temp-scope-directory ()
  "Return the configured directory or create and publish a private scope directory."
  (enter-query-temp-owner *query-temp-cleanup-owner*)
  (or *query-temp-scope-directory*
      (if *query-temp-directory*
          ;; The configured directory can be bound inside the scope.
          ;; Publish its borrowed status before exposing the pathname.
          (let ((path (uiop:ensure-directory-pathname (pathname *query-temp-directory*))))
            (setf (query-temp-cleanup-owner-temporary-directory *query-temp-cleanup-owner*) path
                  *query-temp-scope-directory* path))
          (let* ((instance (or *query-temp-instance-directory* (initialize-query-temp-storage)))
                 (scope (merge-pathnames
                         (format nil "session-~d-query-~d/"
                                 *query-temp-session-id* (next-query-temp-sequence))
                         instance)))
            (query-temp-private-directory instance)
            (sb-sys:without-interrupts
              (create-query-temp-scope-directory scope)
              (setf (query-temp-cleanup-owner-temporary-directory *query-temp-cleanup-owner*) nil
                    *query-temp-scope-directory* scope
                    (query-temp-cleanup-owner-directory *query-temp-cleanup-owner*) scope))))))

(defun query-temp-file-pathname ()
  (ensure-query-temp-acquisition-ready)
  (let* ((sequence (next-query-temp-sequence))
         (directory (query-temp-scope-directory))
         (name (format nil "pg-query-~36r-~36r-~36r.tmp"
                       (get-universal-time) (sb-posix:getpid) sequence)))
    (merge-pathnames name directory)))

(defun register-query-temp-file (pathname)
  (unless *query-temp-file-scope-active-p*
    (error "Query spill files must be created inside WITH-QUERY-TEMP-FILES"))
  (when *query-temp-quota*
    (setf (gethash pathname (query-temp-quota-file-sizes *query-temp-quota*)) 0))
  pathname)

(defun register-query-temp-stream-path (stream pathname)
  "Record the stream's path for quota accounting and lookup.

The scope entry, not this mapping alone, owns the stream."
  (setf (gethash stream (query-temp-quota-stream-paths *query-temp-quota*)) pathname))

(defun open-and-register-query-temp-file (pathname opener &key creates-p)
  "Reserve ownership before calling OPENER and publish its stream before registration.
CREATES-P transfers ownership of the new pathname as well as the stream.
OPENER owns partial acquisition until it returns a stream."
  (declare (dynamic-extent opener))
  (ensure-query-temp-acquisition-ready)
  ;; Allocate tracking tables before OPENER can create a file or return a stream.
  (when *query-temp-quota*
    (query-temp-quota-file-sizes *query-temp-quota*)
    (query-temp-quota-stream-paths *query-temp-quota*))
  (let ((entry (make-query-temp-stream-entry :pathname pathname))
        (registered-p nil))
    (push entry (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))
    (sb-sys:without-interrupts
      (unwind-protect
           (let ((stream (funcall opener pathname)))
             (when stream
               (setf (query-temp-stream-entry-stream entry) stream
                     (query-temp-stream-entry-delete-p entry) creates-p)
               (when creates-p (register-query-temp-file pathname))
               (register-query-temp-stream-path stream pathname)
               (setf registered-p t))
             stream)
        (unless registered-p
          (abort-query-temp-stream (query-temp-stream-entry-stream entry) pathname)
          (prune-query-temp-stream-entries))))))

(defun open-unique-query-temp-file (opener)
  (unless *query-temp-file-scope-active-p*
    (error "Query spill files must be created inside WITH-QUERY-TEMP-FILES"))
  (loop repeat 100
        for pathname = (query-temp-file-pathname)
        for stream = (open-and-register-query-temp-file pathname opener :creates-p t)
        when stream
          do (return-from open-unique-query-temp-file (values pathname stream)))
  (error "Could not create a unique query spill file"))

(defun open-query-temp-output (&optional bivalent-p hash-spill-p)
  (open-unique-query-temp-file
   (lambda (path)
     (if hash-spill-p
         (open-hash-spill-stream path :output)
         (open path :direction :output :if-exists nil
                    :if-does-not-exist :create :external-format :utf-8
                    :element-type (if bivalent-p :default 'character))))))

(defun open-query-temp-io (&optional hash-spill-p)
  (open-unique-query-temp-file
   (lambda (path)
     (if hash-spill-p
         (open-hash-spill-stream path :io)
         (open path :direction :io :element-type '(unsigned-byte 8)
                    :if-exists nil :if-does-not-exist :create)))))

(defun open-query-temp-input (pathname &optional bivalent-p hash-spill-p)
  (open-and-register-query-temp-file
   pathname
   (lambda (path)
     (if hash-spill-p
         (open-hash-spill-stream path :input)
         (open path :direction :input :external-format :utf-8
                    :element-type (if bivalent-p :default 'character))))))

(defun query-temp-path-for-stream (stream)
  "Looking up an unrelated stream must not allocate a quota table."
  (let ((paths (and *query-temp-quota* (query-temp-quota-stream-path-map *query-temp-quota*))))
    (when paths (gethash stream paths))))

(defun query-temp-owned-stream-pathname (stream)
  "Find STREAM's path in explicit ownership or the quota lookup."
  (or (when *query-temp-cleanup-owner*
        (let ((entry (find stream (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*)
                           :key #'query-temp-stream-entry-stream :test #'eq)))
          (when entry (query-temp-stream-entry-pathname entry))))
      (query-temp-path-for-stream stream)))

(defun finish-query-temp-stream (stream normal-p)
  "Close normally on success, or make guarded abort cleanup on abnormal exit.

Normal close errors propagate; a still-open stream remains owned."
  (check-query-temp-owner-domain *query-temp-cleanup-owner*)
  (when stream
    (if normal-p
        (unwind-protect (close stream) (discharge-query-temp-stream stream))
        (abort-query-temp-stream stream (query-temp-owned-stream-pathname stream))))
  (values))

(defun call-with-query-temp-stream-cleanup (function closer)
  "Call FUNCTION with cleanup installed and tell CLOSER whether it returned normally."
  (let ((normal-p nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (multiple-value-prog1 (sb-sys:with-local-interrupts (funcall function))
             (setf normal-p t))
        (funcall closer normal-p)))))

(defmacro with-query-temp-input ((stream pathname &optional bivalent-p hash-spill-p) &body body)
  "Open an owned input stream for BODY and attempt closure on every exit.

The scope retains ownership if closure cannot be confirmed."
  (let ((normal (gensym "NORMAL-")))
    `(let ((,stream nil))
       (call-with-query-temp-stream-cleanup
        (lambda ()
          (sb-sys:without-interrupts
            (setf ,stream (open-query-temp-input ,pathname ,bivalent-p ,hash-spill-p)))
          ,@body)
        (lambda (,normal) (finish-query-temp-stream ,stream ,normal))))))

(defmacro with-query-temp-output ((pathname stream &optional bivalent-p on-open) &body body)
  "Own an output stream before opening it; the surrounding file scope owns PATHNAME.

ON-OPEN records the pathname for narrower cleanup before interrupts resume.
Normal close errors propagate; abnormal cleanup preserves the original exit."
  (let ((normal (gensym "NORMAL-")))
    `(let ((,pathname nil) (,stream nil))
       (declare (ignorable ,pathname))
       (call-with-query-temp-stream-cleanup
        (lambda ()
          (sb-sys:without-interrupts
            (multiple-value-setq (,pathname ,stream)
              (open-query-temp-output ,@(when bivalent-p (list bivalent-p))))
            ,@(when on-open `((funcall ,on-open ,pathname))))
          ,@body)
        (lambda (,normal) (finish-query-temp-stream ,stream ,normal))))))

(defun query-temp-character-utf8-size (character)
  (let ((code (char-code character)))
    (cond
      ((<= code #x7f) 1)
      ((<= code #x7ff) 2)
      ((<= code #xffff) 3)
      (t 4))))

(defun query-temp-string-utf8-size (string start end)
  (loop for index from start below end
        sum (query-temp-character-utf8-size (char string index))))

(defun query-temp-check-space (pathname bytes)
  (when (and pathname *query-temp-quota*)
    (let* ((quota *query-temp-quota*)
           (limit (query-temp-quota-limit quota))
           (used (query-temp-quota-used-bytes quota)))
      (when (and limit (> (+ used bytes) limit))
        (ereport "53400"
                 "temporary file size exceeds temp_file_limit (~d bytes)"
                 limit))))
  (values))

(defun query-temp-account-space (pathname bytes &optional stream)
  (when (and pathname stream)
    (charge-statement-resource statement-resource-usage-spill-written-bytes bytes))
  (when (and pathname *query-temp-space-sample*)
    (let* ((sample *query-temp-space-sample*)
           (files (or (query-temp-space-sample-file-bytes sample)
                      (setf (query-temp-space-sample-file-bytes sample)
                            (make-hash-table :test #'equal)))))
      (incf (gethash pathname files 0) bytes)
      (setf (query-temp-space-sample-peak-bytes sample)
            (max (query-temp-space-sample-peak-bytes sample)
                 (incf (query-temp-space-sample-live-bytes sample) bytes)))))
  (when (and pathname *query-temp-quota*)
    (incf (query-temp-quota-used-bytes *query-temp-quota*) bytes)
    (incf (gethash pathname
                   (query-temp-quota-file-sizes *query-temp-quota*)
                   0)
          bytes)
    (query-temp-test-pause-after-write stream))
  (values))

(defun query-temp-test-pause-after-write (&optional stream)
  "Test hook used to SIGKILL the server after it has written a spill record."
  (unless *query-temp-test-pause-initialized-p*
    (setf *query-temp-test-ready-file*
          (sb-ext:posix-getenv "PG_QUERY_TEMP_TEST_READY_FILE")
          *query-temp-test-release-file*
          (sb-ext:posix-getenv "PG_QUERY_TEMP_TEST_RELEASE_FILE")
          *query-temp-test-pause-initialized-p* t))
  (when (and *query-temp-test-ready-file*
             *query-temp-test-release-file*
             (not *query-temp-test-pause-done-p*))
    (setf *query-temp-test-pause-done-p* t)
    (when stream
      (finish-output stream))
    (with-open-file (stream *query-temp-test-ready-file*
                            :direction :output
                            :if-exists :supersede
                            :if-does-not-exist :create)
      (write-line "spill-written" stream))
    (loop until (probe-file *query-temp-test-release-file*)
          do (sleep 0.01)))
  (values))

(defclass query-temp-limited-character-stream
    (sb-gray:fundamental-character-output-stream)
  ((stream :initarg :stream :reader query-temp-limited-underlying-stream)
   (pathname :initarg :pathname :reader query-temp-limited-pathname)))

(defmethod sb-gray:stream-write-char
    ((stream query-temp-limited-character-stream) character)
  (let* ((pathname (query-temp-limited-pathname stream))
         (bytes (query-temp-character-utf8-size character)))
    (query-temp-check-space pathname bytes)
    (write-char character (query-temp-limited-underlying-stream stream))
    (query-temp-account-space
     pathname bytes (query-temp-limited-underlying-stream stream)))
  character)

(defmethod sb-gray:stream-write-string
    ((stream query-temp-limited-character-stream) string
     &optional (start 0) end)
  (let* ((end (or end (length string)))
         (pathname (query-temp-limited-pathname stream))
         (bytes (query-temp-string-utf8-size string start end)))
    (query-temp-check-space pathname bytes)
    (write-string string (query-temp-limited-underlying-stream stream)
                  :start start :end end)
    (query-temp-account-space
     pathname bytes (query-temp-limited-underlying-stream stream)))
  string)
