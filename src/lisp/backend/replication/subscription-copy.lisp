;;;; Stream snapshot rows to the target in bounded, transactional batches.

(in-package #:pg)

(defconstant +logical-copy-chunk-bytes+ (* 8 1024 1024))

(defconstant +logical-copy-max-spilled-owners+ 32
  "Bound the scratch descriptors retained by a copy chunk.")

(defun logical-copy-row-size (row)
  (+ 32 (* 16 (length row))
     (loop for value across row when value
           sum (cond ((logical-wire-field-p value) (logical-wire-field-size value))
                     ((logical-binary-bytea-p value)
                      (let ((data (logical-binary-bytea-data value)))
                        (if (logical-wire-binary-field-p data) (logical-wire-binary-field-size data) (length data))))
                     (t (bounded-utf8-size value))))))

(defun logical-copy-chunk-limit (test-limit failpoint action)
  (if (null test-limit)
      +logical-copy-chunk-bytes+
      (progn
        (unless (and (string-equal (or failpoint "")
                                   "after-copy-chunk-commit")
                     (string-equal (or action "") "crash"))
          (error "test copy chunk limit requires the copy-chunk crash failpoint"))
        (let ((limit (ignore-errors
                      (parse-integer test-limit :junk-allowed nil))))
          (unless (and limit (<= 1 limit +logical-copy-chunk-bytes+))
            (error "PG_LISP_TEST_COPY_CHUNK_BYTES must be between 1 and ~d"
                   +logical-copy-chunk-bytes+))
          limit))))

(defun logical-copy-chunk-limit-bytes ()
  (logical-copy-chunk-limit
   (sb-ext:posix-getenv "PG_LISP_TEST_COPY_CHUNK_BYTES")
   (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT")
   (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_ACTION")))

(defun logical-copy-target-chunk (target table columns rows)
  (when rows
    (logical-target-transaction
     target
     (lambda ()
       (dolist (row (nreverse rows))
         (logical-test-failpoint :before-copy-row-change table)
         (logical-target-query
          target (logical-bound-query
                  (lambda (stream) (logical-write-copy-insert stream table columns row))))
         (logical-test-failpoint :after-copy-row-change table)))
     :before-commit
     (lambda ()
       (logical-test-failpoint :before-copy-chunk-commit table))
     :after-commit
     (lambda ()
       (logical-test-failpoint :after-copy-chunk-commit table)))))

(defvar *logical-copy-binary-bytea* nil)

(defvar *logical-copy-exporter* nil)

(defun logical-copy-validate-description (columns actual)
  (unless (and (= (length columns) (length actual))
               (every (lambda (expected column)
                        (and (equal (pg-client-column-name expected) (pg-client-column-name column))
                             (= (pg-client-column-type-oid expected) (pg-client-column-type-oid column))
                             (= (pg-client-column-typmod expected) (pg-client-column-typmod column))
                             (= (pg-client-column-format column)
                                (if (and *logical-copy-binary-bytea* (= (pg-client-column-type-oid expected) 17)) 1 0))))
                      columns actual))
    (error "initial copy RowDescription changed")))

(defun logical-copy-source-table (source target table &optional (validate-schema #'logical-validate-copy-schema)
                                                        (source-query (format nil "SELECT * FROM ~a" table)))
  (let ((columns (funcall validate-schema source target table))
        (rows '()) (owners '()) (chunk-bytes 0) (spilled-owners 0)
        (field-budget (make-logical-wire-field-budget))
        (chunk-limit (logical-copy-chunk-limit-bytes)))
    (labels ((release-owners ()
               (sb-sys:without-interrupts
                 (let ((failure nil))
                   (unwind-protect
                        (dolist (owner owners)
                          (handler-case (close-logical-wire-field-owner owner)
                            (error (condition) (unless failure (setf failure condition)))))
                     (setf owners nil rows nil chunk-bytes 0 spilled-owners 0))
                   (when failure (error failure)))))
             (flush-chunk ()
               (when rows
                 (unwind-protect
                      (logical-copy-target-chunk target table columns rows)
                   (release-owners))))
             (consume-row (row row-columns owner)
               (logical-copy-validate-description columns row-columns)
               (let ((row-bytes (logical-copy-row-size row)))
                 (when (and rows (> (+ chunk-bytes row-bytes) chunk-limit))
                   (flush-chunk))
                 ;; Publish both references before the reader can transfer ownership.
                 (sb-sys:without-interrupts
                   (push owner owners)
                   (push row rows)
                   (incf chunk-bytes row-bytes)
                   (when (and owner (logical-wire-field-owner-stream owner)) (incf spilled-owners)))
                 ;; Bound simultaneously retained anonymous file descriptors as well as bytes.
                 (when (or (> row-bytes chunk-limit) (>= spilled-owners +logical-copy-max-spilled-owners+))
                   (flush-chunk))
                 :retain)))
      (unwind-protect
           (progn
             ;; Each source row owns its slices through its target chunk commit.
             (multiple-value-bind (rows description)
                 (pg-client-query source
                                  (if *logical-copy-binary-bytea*
                                      (make-pg-client-select-query
                                       source-query
                                       (mapcar (lambda (column) (if (= (pg-client-column-type-oid column) 17) 1 0)) columns))
                                      source-query)
                                  :on-row-with-owner #'consume-row :field-budget field-budget)
               (declare (ignore rows))
               (logical-copy-validate-description columns description))
             (flush-chunk))
        (release-owners)))))
