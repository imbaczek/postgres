;;;; exec_relation_access.lisp -- Relation registration and catalog revalidation.

(in-package #:pg)

(defmacro with-registered-relation-access
    ((relfilenodes xid mode) relation-expression validation-form &body body)
  "Register relation users before validating catalog state under *WRITE-LOCK*.

MODE is the literal :READ or :WRITE.  Readers register the complete set
atomically and use the reader identity helper, which preserves an existing
virtual ID across a role change.  Writers must register exactly one relation."
  (let* ((captured-relfilenodes (gensym "CAPTURED-RELFILENODES-"))
         (register-form
           (ecase mode
             (:read
              `(register-relation-readers ,captured-relfilenodes ,xid))
             (:write
              `(progn
                 (unless (= (length ,captured-relfilenodes) 1)
                   (error "write registration requires exactly one relation"))
                 (register-relation-writer
                  (first ,captured-relfilenodes) ,xid))))))
    `(let* ((,captured-relfilenodes
              (remove-duplicates (copy-list ,relation-expression) :test #'=))
            (,relfilenodes ,captured-relfilenodes)
            (,xid ,(if (eq mode :read)
                       '(get-current-reader-xid)
                       '(get-current-xid))))
       (declare (ignorable ,relfilenodes ,xid))
       ,register-form
       (with-write-lock ,validation-form)
       ,@body)))

(defmacro with-registered-table ((table relfilenode xid mode) &body body)
  "Register TABLE for the transaction, then revalidate it under the write lock.

MODE is the literal :READ or :WRITE. Registration remains until the XID ends."
  (let ((table-value (gensym "TABLE-"))
        (relfilenode-value (gensym "RELFILENODE-"))
        (registered-relfilenodes (gensym "REGISTERED-RELFILENODES-")))
    `(let* ((,table-value ,table)
            (,relfilenode-value (pg-class-relfilenode ,table-value)))
       (with-registered-relation-access
           (,registered-relfilenodes ,xid ,mode)
           (list ,relfilenode-value)
           (ensure-current-table ,table-value)
         (let ((,relfilenode ,relfilenode-value))
           ,@body)))))

(defun select-index-current-p (table idx)
  (and (pg-index-valid-p idx)
       (= (pg-index-table-oid idx) (pg-class-oid table))
       (member idx (table-indexes table) :test #'eq)))

(defun select-relation-reader-relfilenodes (relations)
  "Capture TOAST identities in RELATIONS and return reader relfilenodes.
Include each non-virtual table, its TOAST heap and index when present, and
its selected scan index.  The captured TOAST identities are revalidated after
reader registration."
  (mapcan (lambda (spec)
            (unless (getf spec :virtual-p)
              (let* ((table (getf spec :table))
                     (toast (pg-class-toast table))
                     (toast-nodes (when toast
                                    (list (pg-toast-relfilenode toast)
                                          (pg-toast-index-relfilenode toast))))
                     (path (getf spec :path))
                     (index (and (eq (select-scan-path-kind path) :index-scan)
                                 (select-scan-path-index path))))
                (unless (loop for key in spec by #'cddr thereis (eq key :registered-toast))
                  (nconc spec (list :registered-toast nil
                                    :registered-toast-nodes nil)))
                (setf (getf spec :registered-toast) toast
                      (getf spec :registered-toast-nodes) toast-nodes)
                (append (list (pg-class-relfilenode table))
                        toast-nodes
                        (when index (list (pg-index-relfilenode index)))))))
          relations))

(defun revalidate-select-relations (relations)
  "Revalidate registered RELATIONS under the caller's write lock.
Signal an error if a table, its columns, or its captured TOAST identity changed.
Replace stale index paths in the copied relation specifications with SeqScans."
  (dolist (spec relations)
    (let ((table (getf spec :table)))
      ;; The admitted relation list retains the immutable descriptor for the
      ;; portal lifetime. Check its identity at admission without a heap lock.
      (when (and (pg-class-view-definition table)
                 (not (eq table (lookup-table-by-name (pg-class-name table)))))
        (ereport "42P01" "view \"~a\" changed during query planning" (pg-class-name table))))
    (unless (getf spec :virtual-p)
      (let* ((table (getf spec :table))
             (path (getf spec :path))
             (index (and (eq (select-scan-path-kind path) :index-scan)
                         (select-scan-path-index path))))
        (ensure-current-table table)
        (let ((toast (pg-class-toast table)))
          (unless (and (eq toast (getf spec :registered-toast))
                       (equal (when toast
                                (list (pg-toast-relfilenode toast)
                                      (pg-toast-index-relfilenode toast)))
                              (getf spec :registered-toast-nodes)))
            (ereport "0A000" "TOAST storage changed during query planning")))
        (unless (eq (getf spec :columns) (pg-class-columns table))
          (ereport "0A000" "table definition changed during query planning"))
        (when (and index (not (select-index-current-p table index)))
          ;; The old index reader remains registered until transaction end.
          (setf (getf spec :path) (make-select-scan-path :kind :seq-scan)))))))

(defmacro with-registered-select-relations ((registered-relations relations)
                                            &body body)
  "Protect every relation and access path before evaluating BODY.

All heap/index reader registrations happen before the catalog mutex is taken
to revalidate the planned table and index identities.  This keeps the
registration-to-DDL handoff free of a lock-order inversion."
  (let ((relation-list (gensym "RELATIONS-"))
        (xid (gensym "XID-"))
        (registered-relfilenodes (gensym "REGISTERED-RELFILENODES-")))
    `(let ((,relation-list (mapcar #'copy-list ,relations)))
       (with-registered-relation-access
           (,registered-relfilenodes ,xid :read)
           (select-relation-reader-relfilenodes ,relation-list)
           (revalidate-select-relations ,relation-list)
         (let ((,registered-relations ,relation-list))
           ,@body)))))
