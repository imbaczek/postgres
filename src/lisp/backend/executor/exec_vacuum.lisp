;;;; exec_vacuum.lisp -- VACUUM command entry point.

(in-package #:pg)

(defun analyze-relation-after-vacuum (original)
  "Refresh the descriptor after a rewrite and skip a relation that disappeared."
  (loop for table = (current-maintenance-table original)
        for first-p = t then nil
        while table
        for node = (pg-class-relfilenode table)
        do (when first-p (wal-test-pause :after-vacuum-analyze-lookup))
           (call-with-analyze-lock
            node
            (lambda ()
              (when (eq table (current-maintenance-table original))
                (let ((*current-snapshot* (refresh-statement-snapshot)))
                  (return-from analyze-relation-after-vacuum
                    (analyze-locked-relation table node))))))))

(defun vacuum-statement-relation (stream original ast)
  ;; VACUUM participates in wraparound admission and keeps CLOG stable.
  (prepare-xid-wraparound-for-statement *backend*)
  (with-statement-snapshot (snapshot #'begin-maintenance-statement-snapshot)
    (let ((table (current-maintenance-table original)))
      (unless table
        (warn-vanished-maintenance-table stream original "vacuum")
        (return-from vacuum-statement-relation))
      (unless (pg-class-partitioning table)
        (if (getf ast :full-p)
            (with-schema-write-lock
              (vacuum-full-table table :freeze-p (getf ast :freeze-p)))
            (vacuum-table table :freeze-p (getf ast :freeze-p))))
      (when (getf ast :analyze-p)
        (wal-test-pause :before-vacuum-analyze)
        ;; FULL can replace a leaf descriptor while retaining its OID.
        (if (pg-class-partitioning table)
            (analyze-partitioned-relation table)
            (analyze-relation-after-vacuum table))))))

(defun exec-vacuum (stream ast)
  (when (or (backend-explicit *backend*) (backend-implicit-query-block *backend*))
    (ereport "25001" "VACUUM cannot run inside a transaction block"))
  (multiple-value-bind (targets only-partitions)
      (resolve-maintenance-tables ast)
    (dolist (name only-partitions)
      (send-notice stream
                   (format nil "VACUUM ONLY of partitioned table ~s has no effect" name)
                   "WARNING" "01000"))
    (if (getf ast :full-p)
        (dolist (original targets)
          (vacuum-statement-relation stream original ast))
        (with-maintenance-field-batch
          (dolist (original targets)
            (vacuum-statement-relation stream original ast)))))
  (send-command-complete stream "VACUUM"))
