;;;; catalog-sequence-publication.lisp -- Sequence operations and publication selection.

(in-package #:pg)

(defun lookup-executed-sequence (name expected-oid)
  "Check the admitted sequence identity before a primitive reads or changes it."
  (let ((sequence (lookup-sequence name)))
    (when (and expected-oid
               (not (and sequence (eql expected-oid (pg-sequence-oid sequence)))))
      (ereport "42P01" "view references missing sequence with OID ~d" expected-oid))
    sequence))

(defun sequence-nextval (name &optional expected-oid)
  "Advance and durably save NAME before returning its next value."
  (prevent-recovery-write "nextval")
  (when (and *backend* (backend-read-only *backend*))
    (ereport "25006" "cannot execute nextval in a read-only transaction"))
  (when (and *backend* (eq (backend-state *backend*) :in-progress))
    (logical-note-xid-mutation-needs-capture-p (get-current-xid)))
  (with-write-lock
    (let* ((sequence (lookup-executed-sequence name expected-oid))
           (old-value (and sequence (pg-sequence-last-value sequence)))
           (old-called (and sequence (pg-sequence-called-p sequence))))
      (unless sequence
        (ereport "42P01" "sequence \"~a\" does not exist" name))
      (let ((value (if old-called
                       (+ old-value (pg-sequence-increment sequence))
                       old-value)))
        (unless (<= (pg-sequence-min-value sequence) value
                    (pg-sequence-max-value sequence))
          (ereport "2200H" "sequence \"~a\" has run out" name))
        (setf (pg-sequence-last-value sequence) value
              (pg-sequence-called-p sequence) t)
        (let ((generation (wal-catalog-flush-generation)))
          (handler-case
              (save-catalog :logical-event
                            (logical-sequence-state-event name))
            (error (condition)
              (unless (> (wal-catalog-flush-generation) generation)
                (setf (pg-sequence-last-value sequence) old-value
                      (pg-sequence-called-p sequence) old-called))
              (error condition))))
        (setf (gethash (pg-sequence-oid sequence)
                       (backend-sequence-currvals *backend*)) value)
        value))))

(defun sequence-currval (name &optional expected-oid)
  (let* ((sequence (lookup-executed-sequence name expected-oid))
         (value (and sequence
                     (gethash (pg-sequence-oid sequence)
                              (backend-sequence-currvals *backend*)))))
    (unless sequence
      (ereport "42P01" "sequence \"~a\" does not exist" name))
    (unless value
      (ereport "55000"
               "currval of sequence \"~a\" is not yet defined in this session"
               name))
    value))

(defun sequence-setval (name value &optional (called-p t) expected-oid)
  "Set and durably save a sequence value; this operation is not transactional."
  (prevent-recovery-write "setval")
  (when (and *backend* (backend-read-only *backend*))
    (ereport "25006" "cannot execute setval in a read-only transaction"))
  (unless (sequence-value-range-p value)
    (ereport "22003" "sequence value is out of range"))
  (when (and *backend* (eq (backend-state *backend*) :in-progress))
    (logical-note-xid-mutation-needs-capture-p (get-current-xid)))
  (with-write-lock
    (let* ((sequence (lookup-executed-sequence name expected-oid))
           (old-value (and sequence (pg-sequence-last-value sequence)))
           (old-called (and sequence (pg-sequence-called-p sequence))))
      (unless sequence
        (ereport "42P01" "sequence \"~a\" does not exist" name))
      (unless (<= (pg-sequence-min-value sequence) value
                  (pg-sequence-max-value sequence))
        (ereport "22003"
                 "setval: value ~a is out of bounds for sequence \"~a\" (~a..~a)"
                 value name (pg-sequence-min-value sequence)
                 (pg-sequence-max-value sequence)))
      (setf (pg-sequence-last-value sequence) value
            (pg-sequence-called-p sequence) (not (null called-p)))
      (let ((generation (wal-catalog-flush-generation)))
        (handler-case
            (save-catalog :logical-event
                          (logical-sequence-state-event name))
          (error (condition)
            (unless (> (wal-catalog-flush-generation) generation)
              (setf (pg-sequence-last-value sequence) old-value
                    (pg-sequence-called-p sequence) old-called))
            (error condition))))
      (when called-p
        ;; SetSequence() in src/backend/commands/sequence.c updates the current
        ;; backend's currval cache only for iscalled=true.
        (setf (gethash (pg-sequence-oid sequence)
                       (backend-sequence-currvals *backend*)) value))
      value)))

(defun publication-table-entry (publication table-name)
  (when (pg-publication-all-tables-p publication)
    (return-from publication-table-entry
      (when (gethash table-name (database-tables (current-database)))
        (list :name table-name :filter nil))))
  (let* ((entry (find table-name (pg-publication-tables publication)
                      :key (lambda (candidate) (getf candidate :name))
                      :test #'string=))
         (table (gethash table-name (database-tables (current-database))))
         (entry-oid (and entry (getf entry :table-oid))))
    (when (and entry table
               (or (null entry-oid) (= entry-oid (pg-class-oid table))))
      entry)))

(defun publication-selects-table-p (publication table-name)
  (or (pg-publication-all-tables-p publication)
      (not (null (publication-table-entry publication table-name)))))

(defun publication-selected-table-names (publication db)
  (if (pg-publication-all-tables-p publication)
      (sort (loop for name being the hash-keys of (database-tables db) using (hash-value relation)
                  unless (pg-class-view-definition relation) collect name)
            #'string<)
      (mapcar (lambda (entry) (getf entry :name))
              (remove-if-not
               (lambda (entry)
                 (let* ((table (gethash (getf entry :name)
                                        (database-tables db)))
                        (oid (getf entry :table-oid)))
                   (and table (not (pg-class-view-definition table))
                        (or (null oid) (= oid (pg-class-oid table))))))
               (pg-publication-tables publication)))))

(defun catalog-expression-sequence-names (expression &key validate-p)
  "Collect stored sequence dependencies, optionally validating their names."
  ;; The registry's structure is defined after the catalog loads.
  (declare (special *scalar-builtin-descriptors*)
           (notinline scalar-builtin-implicit-arguments-p))
  (when (null expression)
    (return-from catalog-expression-sequence-names nil))
  (let ((names nil))
    (some-local-plan-expression
     (lambda (node walk)
       (declare (ignore walk))
       (when (and (eq (first node) :func)
                  (not (getf (cdddr node) :routine-oid))
                  (let ((builtin (first (gethash (second node) *scalar-builtin-descriptors*))))
                    (and builtin (eq (scalar-builtin-implicit-arguments-p builtin) :sequence))))
         (let* ((argument (first (third node)))
                (value (and (eq (first argument) :const) (second argument))))
           (cond ((stringp value)
                  (let ((name (strip-schema value)))
                    (when (and validate-p (not (lookup-sequence name)))
                      (ereport "42P01" "sequence ~a does not exist" name))
                    (pushnew name names :test #'string=)))
                 ((and validate-p (not (eq value +null+)))
                  (ereport "0A000" "stored expressions require a constant sequence name")))))
       nil)
     expression)
    names))

(defun catalog-expression-uses-routine-p (expression &optional oids)
  "Find a bound routine identity, optionally restricted to OIDS."
  (and expression
       (some-local-plan-expression
        (lambda (node walk)
          (declare (ignore walk))
          (when (eq (first node) :func)
            (let ((oid (getf (cdddr node) :routine-oid)))
              (and oid (or (null oids) (member oid oids :test #'eql))))))
        expression)))

(defun catalog-table-sequence-names (table)
  (remove-duplicates
   (append (loop for column across (pg-class-columns table)
                 append (append (when (pg-column-default-sequence-name column)
                                  (list (pg-column-default-sequence-name column)))
                                (catalog-expression-sequence-names (pg-column-default-expression column))))
           (loop for check in (pg-class-checks table)
                 append (catalog-expression-sequence-names (getf check :expression))))
   :test #'string=))

(defun publication-sequence-names (publication db)
  (let ((selected (if (eq (pg-publication-sequences publication) :all)
                      (loop for name being the hash-keys of (database-sequences db) collect name)
                      (copy-list (pg-publication-sequences publication)))))
    (dolist (table-name (publication-selected-table-names publication db))
      (let ((table (gethash table-name (database-tables db))))
        (when table
          (dolist (name (catalog-table-sequence-names table))
            (pushnew name selected :test #'string=)))))
    (sort selected #'string<)))
