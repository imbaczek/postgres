;;;; Historic publication membership and projected table changes.

(in-package #:pg)

(defun standard-publication-names (command)
  (let* ((options (logical-replication-command-options command))
         (word (cdr (assoc "publication_names" options :test #'equal))))
    (unless (and word (assoc "proto_version" options :test #'equal))
      (ereport "22023" "pgoutput requires proto_version and publication_names"))
    (let ((names
            (handler-case
                (search-path-identifiers (replication-command-value word))
              (pg-error () (ereport "42602" "invalid publication_names syntax")))))
      (unless names (ereport "22023" "publication_names must not be empty"))
      (mapcar #'sql-name-input names))))

(defun standard-selected-actions (names change)
  "Union historic membership across requested publications, per relation.
A subscriber seeing the old row through one filter and the new row through
another needs a single UPDATE. A publication without a filter sees both."
  (let ((history (logical-change-publication-selection change))
        (selection (make-hash-table :test #'eql)))
    (when (eq history :unknown)
      (ereport "0A000" "logical WAL lacks historic publication selection"))
    (logical-validate-publication-selection history)
    (dolist (relation history)
      (let ((oid (getf relation :relation-oid)))
        (dolist (publication (getf relation :publications))
          (when (member (getf publication :name) names :test #'string=)
            (let* ((previous (gethash oid selection))
                   (action (ecase (getf publication :transition)
                             ((nil) (logical-change-kind change))
                             (:enter :insert)
                             (:leave :delete))))
              (setf (gethash oid selection)
                    (if (and previous (not (eq previous action))) :update action)))))))
    selection))

(defun standard-selected-row (names change)
  "Preserve the captured images for other consumers and both sender passes."
  (let ((action (gethash (logical-change-relation-oid change)
                         (standard-selected-actions names change))))
    (cond ((null action) nil)
          ((eq action (logical-change-kind change)) change)
          (t
           (unless (eq :update (logical-change-kind change))
             (error "invalid historic publication transition"))
           (let ((row (copy-logical-change change)))
             (setf (logical-change-kind row) action
                   (logical-change-publication-selection row) :unknown)
             (ecase action
               (:insert (setf (logical-change-old-values row) nil))
               (:delete (setf (logical-change-new-values row) nil)))
             row)))))

(defun standard-truncate-oids (data selection)
  (let ((names (getf data :tables)) (oids (getf data :relation-oids)))
    (unless (and (listp names) (listp oids) (= (length names) (length oids))
                 (every #'stringp names)
                 (every (lambda (oid) (and (integerp oid) (< 0 oid #x100000000))) oids))
      (ereport "0A000" "TRUNCATE WAL lacks immutable relation identities"))
    (remove-if-not (lambda (oid) (eq :truncate (gethash oid selection))) oids)))

(defun standard-truncate-relations (change selection)
  (let* ((data (logical-read-data-string (logical-change-event-payload change)))
         (oids (standard-truncate-oids data selection))
         (relations (getf data :relations)))
    (mapcar
     (lambda (oid)
       (let ((description (find oid relations :key (lambda (entry) (getf entry :oid)))))
         (unless (and (logical-plist-has-exact-keys-p
                       description '(:oid :name :columns :key-attnums))
                      (stringp (getf description :name))
                      (listp (getf description :columns))
                      (listp (getf description :key-attnums)))
           (ereport "0A000" "TRUNCATE WAL lacks a supported relation descriptor"))
         (make-logical-change :kind :truncate :relation-oid oid
                              :relation-name (getf description :name)
                              :columns (getf description :columns)
                              :key-attnums (getf description :key-attnums))))
     oids)))

(defun standard-map-selected-changes (transaction names function &optional (mapper #'logical-transaction-map-changes))
  "Apply historic publication selection one change at a time."
  (funcall mapper
           transaction
           (lambda (change)
             (let ((kind (logical-change-kind change)))
               (case kind
                 ((:ddl :sequence-state) nil)
                 (:truncate
                  (let ((relations (standard-truncate-relations
                                    change (standard-selected-actions names change))))
                    (when relations (funcall function (cons :truncate relations)))))
                 ((:insert :update :delete)
                  (let ((selected (standard-selected-row names change)))
                    (when selected (funcall function selected))))
                 (otherwise (ereport "0A000" "unsupported logical row operation")))))))

(defun standard-map-selected-send-changes (transaction names function)
  (standard-map-selected-changes transaction names function #'logical-transaction-map-send-changes))
