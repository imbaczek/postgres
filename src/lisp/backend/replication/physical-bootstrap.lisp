;;;; Base-image inventory and durable file copying for native backups.
(in-package #:pg)

(defvar *physical-bootstrap-test-hook* nil)

(defun physical-bootstrap-test-point (point target)
  (when *physical-bootstrap-test-hook*
    (funcall *physical-bootstrap-test-hook* point target)))

(defun physical-bootstrap-target (directory)
  "Require an existing empty target outside the source directory hierarchy."
  (let ((target (truename (uiop:ensure-directory-pathname directory)))
        (source (truename *pgdata*)))
    (when (or (uiop:subpathp target source) (uiop:subpathp source target)
              (uiop:directory-files target) (uiop:subdirectories target))
      (error "physical backup target must be empty and separate from source"))
    target))

(defun physical-bootstrap-mark-target (target)
  "Persist the recovery guard before placing any database files in TARGET."
  (fsync-directory (uiop:pathname-parent-directory-pathname target))
  (with-open-file (stream (merge-pathnames "recovery.required" target)
                          :direction :output :if-exists :error :if-does-not-exist :create)
    (write-string (bytes->string (physical-recovery-marker-bytes)) stream)
    (fsync-stream stream))
  (fsync-directory target))

(defun physical-bootstrap-history-inventory (timeline)
  "Return the selected timeline history and available ancestor histories for a backup.
Validate the selected lineage before constructing the inventory."
  (let ((history (timeline-check-lineage (timeline-read-history timeline))))
    (sort (loop for entry in history
                for ancestor = (timeline-history-entry-timeline entry)
                when (and (> ancestor 1)
                          (or (= ancestor timeline)
                              (probe-file (timeline-history-path ancestor *pgdata*))))
                  collect (concatenate 'string "pg_wal/" (timeline-history-filename ancestor)))
          #'string<)))

(defun physical-bootstrap-relation-inventory ()
  (loop for relfilenode being the hash-keys of (catalog-physical-relfilenode-set *catalog*)
        collect (format nil "base/~d" relfilenode)
        when (probe-file (relation-file-path relfilenode :visibility))
          collect (format nil "base/~d.vm" relfilenode)))

(defun physical-bootstrap-cluster-inventory (checkpoint-start)
  "List the cluster files common to backup and the replay check of required files."
  (let ((files (list "PG_VERSION" "pg_xact" "global/pg_control"
                     "global/pg_catalog.dat" "global/pg_wal_control")))
    (when (authentication-entry-exists-p (pgdata-path "global/pg_bootstrap_scram"))
      (push "global/pg_bootstrap_scram" files))
    (let* ((restart checkpoint-start)
           (last (and (plusp *wal-durable-lsn*) (floor (1- *wal-durable-lsn*) +wal-segment-size+))))
      (when last
        (loop for segment from (floor restart +wal-segment-size+) to last
              do (push (concatenate 'string "pg_wal/" (file-namestring (wal-segment-path segment))) files))))
    (append files (physical-bootstrap-history-inventory *wal-insert-timeline*))))

(defun physical-bootstrap-inventory (&optional (checkpoint-start (wal-checkpoint-record-start)))
  "Return only durable cluster state and catalog-referenced relation forks."
  (sort (append (physical-bootstrap-relation-inventory)
                (physical-bootstrap-cluster-inventory checkpoint-start)) #'string<))

(defun physical-bootstrap-derived-wal-image ()
  "Return a control image and decoded tuple when the base must drop local metadata."
  (multiple-value-bind (checkpoint durable snapshot insertion checkpoint-timeline namespace metadata)
      (wal-read-control-fields)
    (let ((reference (getf metadata :retained-reference)))
      (when reference
        (wal-require-supported-timelines insertion checkpoint-timeline)
        (unless (and snapshot (> checkpoint (getf reference :end)))
          (error "base backup checkpoint does not supersede its historical archive"))))
    (multiple-value-bind (copied derived-p) (wal-control-base-metadata metadata)
      (when derived-p
        (values (wal-encode-control-image
                 checkpoint durable snapshot :timeline insertion
                 :checkpoint-timeline checkpoint-timeline :namespace namespace :metadata copied)
                (list checkpoint durable snapshot insertion checkpoint-timeline namespace copied))))))

(defun physical-bootstrap-derived-wal-control (target)
  "Derive target control when source control contains local-only metadata.
Validate an archive reference against the checkpoint, then remove local archive
metadata from the copied control. Preserve the checksum version and other control facts,
write and read back the tuple, and hash the target bytes. Return NIL when no
derivation is needed. The source control remains unchanged."
  (multiple-value-bind (bytes expected) (physical-bootstrap-derived-wal-image)
    (when bytes
      (let ((path (merge-pathnames "global/pg_wal_control" target)))
        (wal-ensure-directory-durable (uiop:pathname-directory-pathname path))
        (wal-atomic-write-bytes path bytes)
        (let ((actual (recovery-read-bytes path :maximum (1+ +wal-control-maximum-bytes+))))
          (unless (and (equalp bytes actual)
                       (equal (multiple-value-list (wal-decode-control-line (bytes->string actual))) expected))
            (error "base backup control readback differs from its new checkpoint"))
          (list "global/pg_wal_control" (length actual)
                (physical-store-update-digest #xCBF29CE484222325 actual)))))))

(defun physical-backup-private-file-p (name)
  (or (bootstrap-scram-path-p name)
      (equal name "global/pg_catalog.dat")))

(defun physical-bootstrap-copy-file (relative target &key limit mode)
  "Copy and fsync a stable source file or exact prefix, returning its length and checksum.
Each read writes and hashes the same bytes.  A requested prefix must be complete."
  (when (bootstrap-scram-path-p relative)
    (multiple-value-bind (verifier text) (read-bootstrap-scram-verifier)
      (declare (ignore verifier))
      (let ((destination (merge-pathnames relative target))
            (bytes (string->bytes text)))
        (wal-ensure-directory-durable (uiop:pathname-directory-pathname destination))
        (unless (authentication-create-file destination text)
          (error "bootstrap verifier already exists in backup target"))
        (physical-bootstrap-test-point :after-file target)
        (return-from physical-bootstrap-copy-file
          (list relative (length bytes) (physical-store-update-digest #xCBF29CE484222325 bytes))))))
  (when (equal relative "global/pg_wal_control")
    (let ((derived (physical-bootstrap-derived-wal-control target)))
      (when derived
        (physical-bootstrap-test-point :after-file target)
        (return-from physical-bootstrap-copy-file derived))))
  (let* ((source (merge-pathnames relative *pgdata*))
         (destination (merge-pathnames relative target))
         (parent (uiop:pathname-directory-pathname destination))
         (digest #xCBF29CE484222325)
         (length 0)
         (buffer (make-array 65536 :element-type '(unsigned-byte 8))))
    (wal-ensure-directory-durable parent)
    (with-open-file (input source :element-type '(unsigned-byte 8))
      (with-atomic-output
          (output destination (make-pathname :type "tmp" :defaults destination)
                  parent :element-type '(unsigned-byte 8)
                  :mode (or mode (when (physical-backup-private-file-p relative) #o600)))
        (loop for count = (read-sequence buffer input
                                         :end (if limit (min (length buffer) (- limit length))
                                                  (length buffer)))
              while (plusp count)
              do (write-sequence buffer output :end count)
                 (incf length count)
                 (setf digest (physical-store-update-digest-span digest buffer 0 count)))
        (when (and limit (/= length limit))
          (error "physical base backup file ~a is shorter than its durable prefix" relative))))
    (physical-bootstrap-test-point :after-file target)
    (list relative length digest)))
