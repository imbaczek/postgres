;;;; exec_vacuum.lisp -- VACUUM command entry point.

(in-package #:pg)

(defun analyze-relation-after-vacuum (oid)
  "Register the current descriptor for OID and skip a relation that disappeared."
  (let ((previous-reader (backend-virtual-reader-xid *backend*)))
    (unwind-protect
         (loop for table = (with-write-lock (find-table-by-oid oid))
               for first-p = t then nil
               while table
               for node = (pg-class-relfilenode table)
               do (when first-p (wal-test-pause :after-vacuum-analyze-lookup))
                  (block retry-analyze
                    (with-registered-relation-access (nodes reader :read)
                        (list node)
                        (unless (eq table (find-table-by-oid oid))
                          (return-from retry-analyze))
                      (let ((*current-snapshot* (refresh-statement-snapshot)))
                        (return-from analyze-relation-after-vacuum
                          (analyze-registered-relation table node))))))
      ;; VACUUM bypasses the ordinary autocommit transaction end.
      (let ((reader (backend-virtual-reader-xid *backend*)))
        (when (and reader (not previous-reader))
          (release-xid reader *backend*))))))

(defun vacuum-statement-relation (stream original ast)
  ;; VACUUM participates in wraparound admission and keeps CLOG stable.
  (prepare-xid-wraparound-for-statement *backend*)
  (with-statement-snapshot
      (snapshot
       (lambda (registration)
         (let ((*concurrent-index-snapshot-safe-p* t))
           (begin-statement-snapshot *backend*
                                     (backend-command-id *backend*)
                                     registration))))
    (let ((table (current-maintenance-table original)))
      (unless table
        (warn-vanished-maintenance-table stream original "vacuum")
        (return-from vacuum-statement-relation))
      (if (getf ast :full-p)
          (with-schema-write-lock
            (vacuum-full-table table :freeze-p (getf ast :freeze-p)))
          (vacuum-table table :freeze-p (getf ast :freeze-p)))
      (when (getf ast :analyze-p)
        (wal-test-pause :before-vacuum-analyze)
        ;; FULL can replace the descriptor while retaining the OID.
        (analyze-relation-after-vacuum (pg-class-oid table))))))

(defun exec-vacuum (stream ast)
  (when (or (backend-explicit *backend*) (backend-implicit-query-block *backend*))
    (ereport "25001" "VACUUM cannot run inside a transaction block"))
  (dolist (original (resolve-maintenance-tables ast))
    (vacuum-statement-relation stream original ast))
  (send-command-complete stream "VACUUM"))
