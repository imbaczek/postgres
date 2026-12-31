;;;; Wall-clock readings for Unix time and PostgreSQL timestamps.

(in-package #:pg)

(defconstant +postgres-epoch-unix-seconds+ 946684800
  "Unix time at 2000-01-01 00:00:00 UTC, the origin of PostgreSQL timestamps.")

(defconstant +postgres-epoch-unix-microseconds+ (* 1000000 +postgres-epoch-unix-seconds+))

(declaim (inline unix-seconds-to-postgres-timestamp postgres-timestamp-to-unix-seconds))

(defun unix-seconds-to-postgres-timestamp (seconds)
  (declare (type integer seconds))
  (* 1000000 (- seconds +postgres-epoch-unix-seconds+)))

(defun postgres-timestamp-to-unix-seconds (timestamp)
  "Return the whole Unix second containing a finite PostgreSQL timestamp."
  (declare (type integer timestamp))
  (+ +postgres-epoch-unix-seconds+ (floor timestamp 1000000)))

(defun current-unix-microseconds ()
  "Read wall time once, returning microseconds and whole seconds since 1970."
  (multiple-value-bind (seconds microseconds) (sb-ext:get-time-of-day)
    (values (+ (* seconds 1000000) microseconds) seconds)))

(defun postgres-current-timestamp ()
  "Microseconds since PostgreSQL's 2000-01-01 epoch, as GetCurrentTimestamp."
  (- (current-unix-microseconds) +postgres-epoch-unix-microseconds+))
