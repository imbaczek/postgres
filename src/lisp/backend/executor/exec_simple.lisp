;;;; exec_simple.lisp -- Table DDL admission, TRUNCATE, and logical event application.

(in-package #:pg)

(defmacro with-table-ddl ((table &key refresh-snapshot indexes wait-readers ast)
                          &body body)
  "Gate TABLE and INDEXES and revalidate TABLE before publishing BODY.
BODY must revalidate indexes as needed. AST identifies the DDL for a fresh schema
precondition under the write and catalog locks, after acquiring the gates."
  (let* ((table-value (gensym "TABLE-"))
         (index-values (gensym "INDEXES-"))
         (relfilenodes (gensym "RELFILENODES-"))
         (publication
           `(with-write-catalog-locks
              (ensure-current-table ,table-value)
              (call-with-logical-ddl-publication-under-lock
               ,ast (lambda () ,@body)))))
    `(with-schema-write-lock
       (let* ((,table-value ,table)
              (,index-values ,indexes)
              (,relfilenodes
                (cons (pg-class-relfilenode ,table-value)
                      (mapcar #'pg-index-relfilenode ,index-values))))
         (with-relation-build-locks (,relfilenodes ,wait-readers)
           ,(if refresh-snapshot
                `(let ((*current-snapshot* (refresh-statement-snapshot)))
                   ,publication)
                publication))))))

(defun ddl-p (ast)
  (member (getf ast :type)
          '(:create-table :drop-table :create-view :drop-view :create-index :drop-index
            :create-function :alter-function :drop-function :comment-function :language-acl :alter-index :alter-table :create-sequence :alter-sequence
            :drop-sequence :apply-sequence-state
            :create-publication :alter-publication
            :drop-publication)))

(defun catalog-change-p (ast)
  "Return whether AST changes durable catalog state, including ANALYZE."
  (or (ddl-p ast) (eq (getf ast :type) :analyze)))

(defun truncate-table-storage-state (table)
  "Capture every storage identity that TRUNCATE must replace under catalog locks."
  (let ((toast (pg-class-toast table)))
    (list (pg-class-relfilenode table)
          (mapcar (lambda (index) (cons index (pg-index-relfilenode index)))
                  (table-indexes table))
          toast
          (when toast (pg-toast-relfilenode toast))
          (when toast (pg-toast-index-relfilenode toast)))))

(defun check-no-pending-foreign-key-events (table)
  "Protect tuple identities in pending events from storage replacement."
  (let ((oid (pg-class-oid table)))
    (when (loop for (child parent) in (backend-deferred-foreign-key-checks *backend*)
                  thereis (or (eql oid (pg-class-oid child)) (eql oid (pg-class-oid parent))))
      (ereport "55006" "cannot change storage of table ~s because it has pending foreign key checks"
               (pg-class-name table)))))

(defun check-truncate-table-not-in-use (table)
  "Reject storage replacement while this backend retains an executor for TABLE.

An initialized portal can retain its executor after execution completes,
until Close releases it.  Transaction reader registrations alone do not imply
that an executor is still using the table.  Relation gates exclude other backends,
but cannot protect a retained executor in this backend from its own TRUNCATE."
  (when (some (lambda (owner)
                (and (eq *backend* (query-execution-owner-backend owner))
                     (not (query-execution-owner-closed-p owner))
                     (find (pg-class-oid table)
                           (query-execution-owner-binding owner '*query-executor-tables*)
                           :key #'pg-class-oid :test #'eql)))
              (query-execution-owner-reload-state))
    (ereport "55006" "cannot TRUNCATE \"~a\" because it is being used by active queries in this session"
             (pg-class-name table))))

(defun exec-truncate (stream ast)
  "Replace table, index and TOAST storage while retaining gates through transaction end.
Recheck identities after waiting and under catalog locks before changing storage."
  (get-current-xid)
  ;; TRUNCATE can replace storage covered by our retained snapshot. Give up
  ;; export eligibility before taking the schema write side.
  (release-backend-transaction-schema-lease *backend*)
  (acquire-transaction-schema-write-lock *backend*)
  (let ((names nil) (oids nil) (relations nil) (tables nil))
    (with-schema-write-lock
      (let* ((captured
               (with-write-lock
                 (mapcar
                  (lambda (name)
                    (let ((table (resolve-table-or-error name)))
                      (check-no-pending-foreign-key-events table)
                      (check-truncate-table-not-in-use table)
                      (cons table (truncate-table-storage-state table))))
                  (remove-duplicates (getf ast :tables) :test #'equal :from-end t))))
             (targets (mapcar #'car captured))
             (index-nodes
               (loop for entry in captured
                     for state = (cdr entry)
                     append (append (mapcar #'cdr (second state))
                                    (when (fifth state) (list (fifth state))))))
             (nodes
               (append index-nodes
                       (loop for entry in captured
                             for state = (cdr entry)
                             append (cons (first state)
                                          (when (fourth state) (list (fourth state))))))))
        (dolist (target targets)
          (dolist (reference (referencing-foreign-keys target))
            (unless (member (car reference) targets :test #'eq)
              (ereport "0A000" "cannot truncate a table referenced in a foreign key constraint"))))
        (loop
          (acquire-transaction-relation-locks nodes)
          (let ((current
                  (with-write-lock
                    (mapcar (lambda (table)
                              (ensure-current-table table)
                              (cons table (truncate-table-storage-state table)))
                            targets))))
            (when (equal captured current) (return))
            (setf captured current
                  index-nodes
                  (loop for entry in captured
                        for state = (cdr entry)
                        append (append (mapcar #'cdr (second state))
                                       (when (fifth state) (list (fifth state)))))
                  nodes
                  (append index-nodes
                          (loop for entry in captured
                                for state = (cdr entry)
                                append (cons (first state)
                                             (when (fourth state) (list (fourth state)))))))))
        (with-btree-relation-locks (index-nodes)
          (with-write-catalog-locks
            (dolist (entry captured)
              (ensure-current-table (car entry))
              (unless (equal (cdr entry) (truncate-table-storage-state (car entry)))
                (ereport "55000" "relation \"~a\" changed while waiting for truncate lock"
                         (pg-class-name (car entry)))))
            (dolist (node nodes)
              (transaction-replace-relation node))
            (accept-relation-catalog-changes)
            (dolist (table targets)
              (note-maintenance-storage-reset (pg-class-relfilenode table) :truncate-p t)
              (dolist (index (table-indexes table))
                (btree-init (pg-index-relfilenode index)))
              (let* ((toast (pg-class-toast table))
                     (node (and toast (pg-toast-relfilenode toast))))
                (when toast
                  ;; C reports TRUNCATE only for the parent. TOAST gets new
                  ;; storage but retains changes from earlier in this transaction.
                  (note-maintenance-storage-reset node :rewrite-from node)
                  (btree-init (pg-toast-index-relfilenode toast))))
              (push (copy-seq (pg-class-name table)) names)
              (push (pg-class-oid table) oids)
              (push table tables)
              (push (logical-relation-description table) relations))))))
    (logical-note-transaction-event
     :truncate (list :tables (nreverse names) :relation-oids (nreverse oids)
                     :relations (nreverse relations))
     :publication-selection
     (with-write-lock (logical-capture-publications (nreverse tables) :truncate))))
  (send-command-complete stream "TRUNCATE TABLE"))

(defun exec-apply-sequence-state (stream ast)
  (let* ((state (getf ast :state))
         (name (getf state :name))
         (oid (getf state :oid))
         (definition (getf state :definition))
         (last (getf state :last))
         (called (getf state :called))
         (db (current-database))
         (previous nil))
    (unless (and (stringp name)
                 (and (integerp oid) (<= 1 oid #xFFFFFFFF))
                 (stringp definition)
                 (sequence-value-range-p last)
                 (member called '(t nil)))
      (ereport "08P01" "invalid replicated sequence state"))
    (call-with-logical-ddl-durability-rollback
     ast
     (lambda ()
       (when previous
         (setf (gethash name (database-sequences db)) previous)))
     (lambda ()
       (let ((sequence (gethash name (database-sequences db))))
         (unless sequence
           (ereport "42P01" "replicated sequence \"~a\" does not exist" name))
         (unless (string= definition (catalog-sequence-definition-sql sequence))
           (ereport "55000"
                    "replicated sequence \"~a\" definition does not match publisher"
                    name))
         ;; Sequence state events carry values only. ALTER SEQUENCE is a
         ;; separate ordered DDL event and must establish matching definitions.
         (setf previous (copy-pg-sequence sequence)
               (pg-sequence-last-value sequence) last
               (pg-sequence-called-p sequence) called)
         (save-catalog :final-ddl-p t :logical-event (logical-sequence-state-event name)))))
    (send-command-complete stream "APPLY LOGICAL EVENT")))

(defun logical-event-ddl-ast (payload)
  (getf (logical-validate-ddl-event-envelope
         (logical-read-data-string payload))
        :ast))

(defun logical-event-sequence-state-ast (payload)
  (let* ((state (logical-read-data-string payload))
         (source-database-oid (getf state :database-oid)))
    (unless (and (integerp source-database-oid)
                 (<= 1 source-database-oid #xFFFFFFFF))
      (ereport "08P01" "invalid replicated sequence event database"))
    (list :type :apply-sequence-state :state state)))

(defun reject-logical-transaction-ddl-private-table (name)
  (when (and *applying-transaction-ddl* (logical-private-metadata-table-name-p name))
    (ereport "42501" "replicated DDL cannot target subscriber metadata relation ~s" name)))

(defun exec-apply-logical-transaction-ddl (stream payload)
  "Stage an ordered operation or record the schema contract for target commit."
  (unless (and (backend-explicit *backend*) (eq (backend-state *backend*) :in-progress))
    (ereport "25001" "transactional logical DDL requires an explicit apply transaction"))
  (multiple-value-bind (ast contract) (logical-decode-transaction-ddl payload)
    (let* ((transaction (backend-catalog-transaction *backend*))
           (state (and transaction (catalog-transaction-logical-apply-state transaction))))
      (cond
        (contract
         (unless (eq state :pending)
           (ereport "08P01" "unexpected transactional logical DDL schema contract"))
         (setf (catalog-transaction-logical-apply-state transaction) contract))
        (ast
         (when (consp state)
           (ereport "08P01" "transactional logical DDL follows its schema contract"))
         (let ((*applying-transaction-ddl* t))
           (recovery-check-statement ast)
           (execute-in-transaction (make-broadcast-stream) ast))
         (setf (catalog-transaction-logical-apply-state
                (backend-catalog-transaction *backend*)) :pending)))))
  (send-command-complete stream "APPLY LOGICAL EVENT"))

(defun exec-apply-logical-event (stream command)
  (unless (and *backend*
               (string= (or (backend-application-name *backend*) "")
                        "pg-lisp-subscribe-apply"))
    (ereport "42501" "APPLY LOGICAL EVENT is restricted to the replication worker"))
  (let ((key (getf command :event-key))
        (lsn (getf command :event-lsn))
        (payload (getf command :payload)))
    (unless (and (stringp key) (<= 1 (length key) 1024)
                 (integerp lsn) (<= 1 lsn #xFFFFFFFFFFFFFFFF)
                 (stringp payload))
      (ereport "08P01" "invalid logical replication event envelope"))
    (when (string= key "transaction-ddl")
      (return-from exec-apply-logical-event
        (exec-apply-logical-transaction-ddl stream payload)))
    (when (or (backend-explicit *backend*) (not (eq (backend-state *backend*) :idle)))
      (ereport "25001" "APPLY LOGICAL EVENT cannot run inside a transaction block"))
    (sb-thread:with-mutex (*logical-event-apply-lock*)
      (let* ((db (current-database))
             (last-lsn (with-write-lock
                         (gethash key
                                  (database-applied-logical-event-ids db)))))
        (when (and last-lsn (>= last-lsn lsn))
          (send-command-complete stream "APPLY LOGICAL EVENT")
          (return-from exec-apply-logical-event nil)))
      (let* ((envelope (logical-read-data-string payload))
             (kind (if (getf envelope :ast) :ddl :sequence-state))
             (schema-contract
               (when (eq kind :ddl)
                 (logical-validate-ddl-event-envelope envelope)))
             (event-ast (ecase kind
                          (:ddl (getf schema-contract :ast))
                          (:sequence-state
                           (logical-event-sequence-state-ast payload))))
             (*logical-event-apply-id* (cons key lsn))
             (*logical-event-schema-contract* schema-contract))
        ;; The subscriber's precondition is checked inside the schema write
        ;; lease; save-catalog checks the expected post-shape before WAL commit.
        ;; This follows the apply-then-feedback ordering in logical/worker.c.
        (execute-in-transaction (make-broadcast-stream) event-ast)))
    (send-command-complete stream "APPLY LOGICAL EVENT")))
