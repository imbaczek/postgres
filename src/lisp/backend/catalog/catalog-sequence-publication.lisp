;;;; catalog-sequence-publication.lisp -- Sequence operations and publication selection.

(in-package #:pg)

(defun sequence-value-range-p (value)
  (and (integerp value) (<= +int8-min+ value +int8-max+)))

(defun sequence-default-limits (increment)
  "Return direction-sensitive int8 bounds as sequence.c:init_params() does."
  (if (minusp increment)
      (values +int8-min+ -1)
      (values 1 +int8-max+)))

(defun lookup-executed-sequence (name expected-oid)
  "Check the admitted sequence identity before a primitive reads or changes it."
  (let ((sequence (lookup-sequence name)))
    (when (and expected-oid
               (not (and sequence (eql expected-oid (pg-sequence-oid sequence)))))
      (ereport "42P01" "view references missing sequence with OID ~d" expected-oid))
    (when sequence (accept-relation-catalog-changes))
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

(defun catalog-expression-sequence-names (expression &key validate-p static-only-p)
  "Collect stored sequence dependencies, optionally excluding late-bound text."
  ;; The registry's structure is defined after the catalog loads.
  (declare (special *scalar-builtin-descriptors*)
           (notinline scalar-builtin-implicit-arguments-p))
  (when (null expression)
    (return-from catalog-expression-sequence-names nil))
  (let ((names nil))
    (some-local-plan-expression
     (lambda (node walk)
       (declare (ignore walk))
       (when (and (eq (first node) :const) (eq (expr-type node) :regclass)
                  (integerp (second node)))
         (let* ((database (current-database))
                (oid (second node))
                ;; Commit validation also visits expressions while their
                ;; sequence is staged for removal from the visible catalog.
                (sequence (or (sql-visible-sequence-by-oid oid database)
                              (catalog-sequence-by-oid oid (database-sequences database)))))
           (when sequence (pushnew (pg-sequence-name sequence) names :test #'string=))))
       (when (and (eq (first node) :func)
                  (not (getf (cdddr node) :routine-oid))
                  (let ((builtin (first (gethash (second node) *scalar-builtin-descriptors*))))
                    (and builtin (eq (scalar-builtin-implicit-arguments-p builtin) :sequence))))
         (let* ((argument (first (third node)))
                (value (and (eq (first argument) :const) (second argument))))
           (cond ((eq (expr-type argument) :regclass)
                  ;; Only existing typed constants create dependencies.
                  ;; The sequence evaluator opens the resolved OID at execution.
                  nil)
                 ((and static-only-p (eq (first argument) :const)
                       (getf (cddr argument) :explicit-cast)) nil)
                 ((stringp value)
                  (let ((name (strip-schema value)))
                    (when (and validate-p (not (lookup-sequence name)))
                      (ereport "42P01" "sequence ~a does not exist" name))
                    (pushnew name names :test #'string=)))
                 ((and validate-p (not (eq value +null+)))
                  (ereport "0A000" "stored expressions require a constant sequence name")))))
       nil)
     expression)
    names))

(defun catalog-routine-default-sequence-names (routine)
  "Collect sequence names referenced by the routine's bound argument defaults."
  (remove-duplicates
   (loop for default in (pg-routine-argument-defaults routine)
         when (eq (first default) :bound-default)
           append (catalog-expression-sequence-names (second default) :static-only-p t))
   :test #'string=))

(defun catalog-stored-expression-relation-matches-p (expression matches)
  "Test MATCHES on each bound regclass identity in a stored scalar expression."
  (and expression
       (some-local-plan-expression
        (lambda (node walk)
          (declare (ignore walk))
          (let ((oid (and (eq (first node) :const)
                          (getf (cddr node) :stored-relation-literal-oid))))
            (and oid (funcall matches oid))))
        expression)))

(defun catalog-sql-routine-body-relation-matches-p (routine matches)
  (let ((body (pg-routine-sql-body routine)))
    (and body (some matches (pg-sql-routine-body-relation-dependencies body)))))

(defun catalog-sql-routine-body-uses-sequence-p (routine oid)
  (let ((body (pg-routine-sql-body routine)))
    (and body (member oid (pg-sql-routine-body-sequence-dependencies body) :test #'eql))))

(defun catalog-routine-relation-matches-p (routine matches)
  "Test MATCHES on bound regclass identities in argument defaults."
  (some (lambda (default)
          (and (eq (first default) :bound-default)
               (catalog-stored-expression-relation-matches-p (second default) matches)))
        (pg-routine-argument-defaults routine)))

(defun catalog-routine-call-oid (node)
  (when (eq (first node) :func)
    (getf (cdddr node) :routine-oid)))

(defun catalog-routine-dependency-oid (node)
  (if (eq (first node) :const)
      (getf (cddr node) :stored-routine-literal-oid)
      (catalog-routine-call-oid node)))

(defun catalog-expression-uses-routine-p (expression &optional oids)
  "Find a bound routine identity, optionally restricted to OIDS."
  (and expression
       (some-local-plan-expression
        (lambda (node walk)
          (declare (ignore walk))
          (let ((oid (catalog-routine-dependency-oid node)))
            (and oid (or (null oids) (member oid oids :test #'eql)))))
        expression)))

(defun map-stored-expression-routine-oids (function expression)
  "Visit bound routine identities in one persistent scalar expression."
  (when expression
    (some-local-plan-expression
     (lambda (node walk)
       (declare (ignore walk))
       (let ((oid (catalog-routine-dependency-oid node)))
         (when oid (funcall function oid)))
       nil)
     expression)))

(defun map-routine-dependency-oids (function routine)
  "Visit bound routine identities in defaults and the stored SQL body."
  (dolist (default (pg-routine-argument-defaults routine))
    (when (eq (first default) :bound-default)
      (map-stored-expression-routine-oids function (second default))))
  (let ((body (pg-routine-sql-body routine)))
    (when body
      (dolist (oid (pg-sql-routine-body-routine-dependencies body))
        (funcall function oid)))))

(defun map-class-dependency-addresses (function relation-oids attributes)
  "Visit each relation dependency, replacing whole objects with referenced columns."
  (let ((parts (make-hash-table :test #'eql)))
    (dolist (oid relation-oids)
      (setf (gethash oid parts) nil))
    ;; C's eliminate_duplicate_dependencies prefers the column addresses.
    (dolist (attribute attributes)
      (destructuring-bind (oid attnum &rest metadata) attribute
        (declare (ignore metadata))
        (unless (zerop attnum)
          (pushnew attnum (gethash oid parts) :test #'eql))))
    (maphash (lambda (oid columns)
               (if columns
                   (dolist (attnum columns) (funcall function oid attnum))
                   (funcall function oid 0)))
             parts)))

(defun map-routine-class-dependencies (function routine database)
  "Visit relation and column identities from the stored body and defaults."
  (let* ((body (pg-routine-sql-body routine))
         (oids (when body
                 (append (pg-sql-routine-body-relation-dependencies body)
                         (pg-sql-routine-body-sequence-dependencies body)))))
    (dolist (default (pg-routine-argument-defaults routine))
      (when (eq (first default) :bound-default)
        (some-local-plan-expression
         (lambda (node walk)
           (declare (ignore walk))
           (when (eq (first node) :const)
             (let* ((value (second node))
                    (oid (or (getf (cddr node) :stored-relation-literal-oid)
                             (and (eq (expr-type node) :regclass) (integerp value)
                                  (sql-visible-sequence-by-oid value database)
                                  value))))
               (when oid (pushnew oid oids :test #'eql))))
           nil)
         (second default))))
    (map-class-dependency-addresses function oids
                                    (when body (pg-sql-routine-body-attribute-dependencies body)))))

(defun map-index-expression-routine-oids (function index &optional part)
  "Visit bound routine identities in both index parts, or only PART."
  (when (or (null part) (eq part :keys))
    (dolist (key (pg-index-expression-keys index))
      (unless (integerp key)
        (map-stored-expression-routine-oids function key))))
  (when (or (null part) (eq part :predicate))
    (map-stored-expression-routine-oids function (pg-index-predicate index))))

(defun map-table-expression-routine-oids (function table)
  "Visit bound routine dependencies in live column defaults and CHECK constraints."
  (loop for column across (pg-class-columns table)
        unless (pg-column-dropped-p column)
          do (map-stored-expression-routine-oids function (pg-column-default-expression column)))
  (dolist (check (pg-class-checks table))
    (map-stored-expression-routine-oids function (getf check :expression))))

(defun catalog-table-sequence-names (table &key static-only-p)
  (remove-duplicates
   (append (loop for column across (pg-class-columns table)
                 append (append (when (pg-column-default-sequence-name column)
                                  (list (pg-column-default-sequence-name column)))
                                (catalog-expression-sequence-names
                                 (pg-column-default-expression column) :static-only-p static-only-p)))
           (loop for check in (pg-class-checks table)
                 append (catalog-expression-sequence-names
                         (getf check :expression) :static-only-p static-only-p)))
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
