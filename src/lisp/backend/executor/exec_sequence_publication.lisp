;;;; exec_sequence_publication.lisp -- Sequence and publication commands.

(in-package #:pg)

(defun exec-create-sequence (stream ast)
  (let* ((db (current-database))
         (name (getf ast :name))
         (increment (getf ast :increment))
         (start (getf ast :start))
         (minimum (getf ast :min))
         (maximum (getf ast :max))
         (created nil))
    (call-with-logical-ddl-durability-rollback
     ast
     (lambda ()
       (when created
         (remhash name (database-sequences db))))
     (lambda ()
       (unless (check-new-relation-name db name :if-not-exists (getf ast :if-not-exists))
         (send-relation-exists-notice stream name)
         (send-command-complete stream "CREATE SEQUENCE")
         (return-from exec-create-sequence nil))
       (multiple-value-bind (default-min default-max)
           (sequence-default-limits increment)
         (setf minimum (or minimum default-min)
               maximum (or maximum default-max))
         (unless (and (sequence-value-range-p minimum)
                      (sequence-value-range-p maximum)
                      (< minimum maximum))
           (ereport "22023" "MINVALUE (~a) must be less than MAXVALUE (~a)"
                    minimum maximum))
         (unless (<= minimum start maximum)
           (ereport "22023" "sequence start value is out of bounds (~a..~a)"
                    minimum maximum))
         (setf (gethash name (database-sequences db))
               (make-pg-sequence :oid (allocate-oid) :name name
                                 :increment increment :start-value start
                                 :min-value minimum :max-value maximum
                                 :last-value start :called-p nil)
               created t))
       (save-catalog :final-ddl-p t :logical-event
                     (logical-catalog-event-for-ast ast))))
    (send-command-complete stream "CREATE SEQUENCE")))

(defun exec-alter-sequence (stream ast)
  (let* ((db (current-database))
         (name (getf ast :name))
         (previous nil))
    (call-with-logical-ddl-durability-rollback
     ast
     (lambda ()
       (when previous (setf (gethash name (database-sequences db)) previous)))
     (lambda ()
       (let ((sequence (gethash name (database-sequences db))))
         (unless sequence
           (ereport "42P01" "sequence \"~a\" does not exist" name))
         (setf previous (copy-pg-sequence sequence))
         (when (getf ast :increment)
           (let ((increment (getf ast :increment)))
             (unless (and (sequence-value-range-p increment) (not (zerop increment)))
               (ereport "22023" "sequence increment must be a nonzero int8"))
             ;; AlterSequence() in src/backend/commands/sequence.c retains
             ;; current bounds and state when only INCREMENT changes. Defaults
             ;; are selected by init_params() for CREATE or explicit bound edits.
             (setf (pg-sequence-increment sequence) increment)
             (unless (<= (pg-sequence-min-value sequence)
                         (pg-sequence-start-value sequence)
                         (pg-sequence-max-value sequence))
               (ereport "22023" "sequence start value is out of bounds"))))
         (when (getf ast :restart)
           (let ((restart (getf ast :restart)))
             (unless (and (sequence-value-range-p restart)
                          (<= (pg-sequence-min-value sequence) restart
                              (pg-sequence-max-value sequence)))
               (ereport "22003" "sequence restart value is out of bounds"))
             (setf (pg-sequence-last-value sequence) restart
                   (pg-sequence-called-p sequence) nil)))
         (incf (pg-sequence-definition-revision sequence))
         (save-catalog :final-ddl-p t :logical-event
                       (logical-catalog-event-for-ast ast)))))
    (send-command-complete stream "ALTER SEQUENCE")))

(defun sequence-default-references (db sequence-name)
  (loop for table being the hash-values of (database-tables db)
        when (member sequence-name (catalog-table-sequence-names table :static-only-p t) :test #'string=)
          collect (list (pg-class-name table) sequence-name)))

(defun exec-drop-sequence (stream ast)
  (let ((db (current-database))
        (names (getf ast :names))
        (if-exists (getf ast :if-exists))
        (removed '())
        (publication-state '()))
    (call-with-logical-ddl-durability-rollback
     ast
     (lambda ()
       (dolist (entry removed)
         (setf (gethash (car entry) (database-sequences db)) (cdr entry)))
       (dolist (entry publication-state)
         (setf (pg-publication-sequences (first entry)) (second entry)
               (pg-publication-generation (first entry)) (third entry))))
     (lambda ()
       (dolist (name names)
         (let ((sequence (gethash name (database-sequences db))))
           (unless (or sequence if-exists)
             (ereport "42P01" "sequence \"~a\" does not exist" name))
           (when (and sequence
                      (loop for table being the hash-values of (database-tables db)
                            for view = (pg-class-view-definition table)
                              thereis (and view
                                           (rassoc (pg-sequence-oid sequence)
                                                   (pg-view-definition-sequence-dependencies view)
                                                   :test #'eql))))
             (ereport "2BP01" "cannot drop sequence \"~a\" because a view depends on it" name))
           (when (and sequence
                      (loop for routine being the hash-values of (database-routines db)
                              thereis (catalog-sql-routine-body-uses-sequence-p routine (pg-sequence-oid sequence))))
             (ereport "2BP01" "cannot drop sequence \"~a\" because a function depends on it" name))
           (when (and sequence (sequence-default-references db name))
             (ereport "2BP01" "cannot drop sequence \"~a\" because a column default depends on it"
                      name))
           (when (and sequence
                      (loop for routine being the hash-values of (database-routines db)
                              thereis (member name (catalog-routine-default-sequence-names routine)
                                              :test #'string=)))
             (ereport "2BP01" "cannot drop sequence \"~a\" because a function default depends on it"
                      name))))
       (dolist (name names)
         (let ((sequence (gethash name (database-sequences db))))
           (if sequence
               (progn
                 (push (cons name sequence) removed)
                 (maphash
                  (lambda (publication-name publication)
                    (declare (ignore publication-name))
                    (let ((published (pg-publication-sequences publication)))
                      (when (and (not (eq published :all))
                                 (member name published :test #'string=))
                        (pushnew
                         (list publication published
                               (pg-publication-generation publication))
                         publication-state :key #'first)
                        (setf (pg-publication-sequences publication)
                              (remove name published :test #'string=))
                        (incf (pg-publication-generation publication)))))
                  (database-publications db))
                 (remhash name (database-sequences db)))
               (when if-exists
                 (send-notice stream
                              (format nil "sequence \"~a\" does not exist, skipping" name))))))
       (save-catalog :final-ddl-p t :logical-event
                     (logical-catalog-event-for-ast ast))))
    (send-command-complete stream "DROP SEQUENCE")))

(defun invalid-publication-filter-node-p (node walk)
  "Apply publicationcmds.c's simple-expression restriction before checking
immutability. Index expressions also admit array subscripts, slices and
IS JSON. A pgoutput predicate must use the smaller set of built-in nodes."
  (declare (ignore walk))
  (let ((tag (first node)))
    (unless (consp tag) ; structural lists of operands
      (or (catalog-routine-dependency-oid node)
          (and (eq tag :cast)
               (not (sql-function-or-binary-cast-p (expr-type (second node)) (expr-type node))))
          (not (member tag '(:col :const :bool :scalar-array-const :not :is-null :is-bool :and :or
                             :case :simple-case :case-test :array :coalesce :array-length
                             :unary :concat :join-relabel :in :binop :any :all :func :cast :nullif)))))))

(defun analyze-publication-filter (raw table)
  "Bind publicationcmds.c's simple immutable predicates at DDL time.
An index can track dependencies on stored routines. A publication cannot
run one on behalf of a replication client, even if marked immutable."
  (let* ((*persistent-expression-context* :untracked)
         (*select-set-functions-allowed-p* nil)
         (context "PUBLICATION WHERE")
         (filter (coerce-boolean-expression (analyze-stored-expression raw context table) context)))
    (when (some-local-plan-expression #'invalid-publication-filter-node-p filter)
      (ereport "0A000" "invalid publication WHERE expression"))
    (handler-case (validate-index-expression filter context (constantly nil))
      (pg-error (e)
        (if (equal "42P17" (pg-error-sqlstate e))
            (ereport "0A000" "invalid publication WHERE expression")
            (error e))))))

(defun validate-publication-table-entry (entry db)
  "Resolve a new member once. ALTER on other members preserves the bound filter."
  (let* ((name (getf entry :name))
         (table (gethash name (database-tables db)))
         (oid (getf entry :table-oid))
         (filter (getf entry :filter)))
    (unless (and table (or (null oid) (eql oid (pg-class-oid table))))
      (ereport "42P01" "publication table \"~a\" does not exist" name))
    (when (pg-class-view-definition table)
      (ereport "22023" "cannot add view \"~a\" to a publication" name))
    (require-ordinary-table table "logical publication")
    (if oid entry
        (list :name name :table-oid (pg-class-oid table)
              :filter (and filter (analyze-publication-filter filter table))))))

(defun validate-publication-definition (publication db)
  (unless (every (lambda (action) (member action '(:insert :update :delete :truncate)))
                 (pg-publication-publish-actions publication))
    (ereport "0A000" "unsupported publication actions"))
  (if (pg-publication-all-tables-p publication)
      (require-unpartitioned-database db "FOR ALL TABLES publications")
      (let ((names (mapcar (lambda (entry) (getf entry :name))
                           (pg-publication-tables publication))))
        (when (/= (length names)
                  (length (remove-duplicates names :test #'string=)))
          (ereport "42710" "publication lists a table more than once"))
        (setf (pg-publication-tables publication)
              (loop for entry in (pg-publication-tables publication)
                    collect (validate-publication-table-entry entry db)))))
  (unless (eq (pg-publication-sequences publication) :all)
    (when (/= (length (pg-publication-sequences publication))
              (length (remove-duplicates
                       (pg-publication-sequences publication)
                       :test #'string=)))
      (ereport "42710" "publication lists a sequence more than once"))
    (dolist (name (pg-publication-sequences publication))
      (unless (gethash name (database-sequences db))
        (ereport "42P01" "publication sequence \"~a\" does not exist" name))))
  publication)

(defun assign-publication-member-oids (publication previous)
  "Give each pg_publication_rel row its own identity, as in publication_add_relation.
SET TABLE retains unchanged rows. Replacing a predicate and changing it back
must still leave evidence of an intervening change for a stopped subscriber."
  (let ((prior (make-hash-table :test #'eql)))
    (when previous
      (dolist (entry (pg-publication-tables previous))
        (setf (gethash (getf entry :table-oid) prior) entry)))
    (setf (pg-publication-tables publication)
          (loop for entry in (pg-publication-tables publication)
                for old = (gethash (getf entry :table-oid) prior)
                collect (cond ((getf entry :member-oid) entry)
                              ((and old (catalog-expression-matches-sexp-p
                                         (getf entry :filter) (catalog-expression-to-sexp (getf old :filter))))
                               old)
                              (t (list* :member-oid (allocate-oid) entry)))))))

(defun exec-create-publication (stream ast)
  (let* ((db (current-database))
         (name (getf ast :name))
         (publication
           (make-pg-publication :name name
                                :all-tables-p (getf ast :all-tables-p)
                                :tables (copy-tree (getf ast :tables))
                                :sequences (copy-tree (getf ast :sequences))
                                :generation 1
                                :publish-actions
                                (copy-list (getf ast :publish-actions
                                                 '(:insert :update :delete :truncate)))))
         (created nil))
    (call-with-logical-ddl-durability-rollback
     ast
     (lambda ()
       (when created
         (remhash name (database-publications db))))
     (lambda ()
       (when (gethash name (database-publications db))
         (ereport "42710" "publication \"~a\" already exists" name))
       (validate-publication-definition publication db)
       (setf (pg-publication-oid publication) (allocate-oid))
       (assign-publication-member-oids publication nil)
       (setf (gethash name (database-publications db)) publication
             created t)
       (save-catalog :final-ddl-p t :logical-event
                     (logical-catalog-event-for-ast ast))))
    (send-command-complete stream "CREATE PUBLICATION")))

(defun alter-publication-tables (publication ast)
  (let ((entries (copy-tree (pg-publication-tables publication))))
    (when (and (pg-publication-all-tables-p publication)
               (not (eq (getf ast :action) :set-table)))
      (ereport "0A000" "use ALTER PUBLICATION SET TABLE before editing an all-tables publication"))
    (case (getf ast :action)
      (:add-table
       (dolist (entry (getf ast :tables))
         (when (find (getf entry :name) entries
                     :key (lambda (current) (getf current :name))
                     :test #'string=)
           (ereport "42710" "publication table \"~a\" is already present"
                    (getf entry :name)))
         (push (copy-tree entry) entries)))
      (:drop-table
       (dolist (entry (getf ast :tables))
         (let ((name (getf entry :name)))
           (unless (find name entries :key (lambda (current)
                                             (getf current :name))
                                      :test #'string=)
             (ereport "42704" "publication table \"~a\" is not present" name))
           (setf entries
                 (remove name entries :key (lambda (current)
                                             (getf current :name))
                                      :test #'string=)))))
      (:set-table (setf entries (copy-tree (getf ast :tables)))))
    (setf (pg-publication-tables publication) (nreverse entries)
          (pg-publication-all-tables-p publication) nil)))

(defun alter-publication-sequences (publication ast)
  (let ((sequences (pg-publication-sequences publication)))
    (case (getf ast :action)
      (:add-sequence
       (when (eq sequences :all)
         (ereport "42710" "publication already includes all sequences"))
       (setf sequences (copy-list sequences))
       (dolist (name (getf ast :sequences))
         (when (member name sequences :test #'string=)
           (ereport "42710" "publication sequence \"~a\" is already present" name))
         (push name sequences)))
      (:drop-sequence
       (when (eq sequences :all)
         (ereport "0A000" "use ALTER PUBLICATION SET SEQUENCES before dropping a sequence"))
       (setf sequences (copy-list sequences))
       (dolist (name (getf ast :sequences))
         (unless (member name sequences :test #'string=)
           (ereport "42704" "publication sequence \"~a\" is not explicitly present" name))
         (setf sequences (remove name sequences :test #'string=))))
      (:set-sequences
       (setf sequences (copy-tree (getf ast :sequences)))))
    (setf (pg-publication-sequences publication) sequences)))

(defun exec-alter-publication (stream ast)
  (let* ((db (current-database))
         (name (getf ast :name))
         (previous nil))
    (call-with-logical-ddl-durability-rollback
     ast
     (lambda ()
       (when previous
         (setf (gethash name (database-publications db)) previous)))
     (lambda ()
       (let ((current (gethash name (database-publications db))))
         (unless current
           (ereport "42704" "publication \"~a\" does not exist" name))
         (setf previous current)
         (let ((candidate (copy-pg-publication current)))
           (setf (pg-publication-tables candidate)
                 (copy-tree (pg-publication-tables current))
                 (pg-publication-sequences candidate)
                 (copy-tree (pg-publication-sequences current)))
           (cond
             ((eq (getf ast :action) :set-options)
              (setf (pg-publication-publish-actions candidate)
                    (copy-list (getf ast :publish-actions))))
             ((member (getf ast :action) '(:add-table :drop-table :set-table))
              (alter-publication-tables candidate ast))
             (t (alter-publication-sequences candidate ast)))
           (incf (pg-publication-generation candidate))
           (validate-publication-definition candidate db)
           (assign-publication-member-oids candidate current)
           (setf (gethash name (database-publications db)) candidate)
           (save-catalog :final-ddl-p t :logical-event (logical-catalog-event-for-ast ast))))))
    (send-command-complete stream "ALTER PUBLICATION")))

(defun exec-drop-publication (stream ast)
  (let ((db (current-database))
        (if-exists (getf ast :if-exists))
        (removed '()))
    (call-with-logical-ddl-durability-rollback
     ast
     (lambda ()
       (dolist (entry removed)
         (setf (gethash (car entry) (database-publications db)) (cdr entry))))
     (lambda ()
       (dolist (name (getf ast :names))
         (unless (or (gethash name (database-publications db)) if-exists)
           (ereport "42704" "publication \"~a\" does not exist" name)))
       (dolist (name (getf ast :names))
         (let ((publication (gethash name (database-publications db))))
           (if publication
               (progn (push (cons name publication) removed)
                      (remhash name (database-publications db)))
               (when if-exists
                 (send-notice stream
                              (format nil "publication \"~a\" does not exist, skipping"
                                      name))))))
       (save-catalog :final-ddl-p t :logical-event
                     (logical-catalog-event-for-ast ast))))
    (send-command-complete stream "DROP PUBLICATION")))
