;;;; Parse and Bind operations, column formats and prepared-statement context.

(in-package #:pg)

(defun extended-initial-parameter-types (ast oids)
  "Allocate parameter slots, leaving absent, zero and UNKNOWNOID slots inferable."
  (let ((count (length oids)))
    (labels ((visit (node)
               (cond
                 ((sql-derived-relation-p node)
                  (visit (sql-derived-relation-query node)))
                 ((consp node)
                  (if (eq (first node) :parameter)
                      (let ((index (second node)))
                        (unless (<= 1 index #xffff)
                          (ereport "42P02" "there is no parameter $~a" index))
                        (setf count (max count index)))
                      (loop for tail = node then (cdr tail)
                            while (consp tail) do (visit (car tail))))))))
      ;; Inline routine bodies use the routine's declared arguments, not
      ;; the parameters of the protocol statement that defines the routine.
      ;; COPY's query is analyzed at Execute without external parameters.
      (unless (member (getf ast :type) '(:create-function :copy-to :copy-from))
        (visit ast)))
    (let ((types (make-array count :initial-element nil)))
      (loop for oid in oids for slot from 0
            unless (member oid '(0 705))
              do (setf (svref types slot) (extended-type-from-oid oid)))
      types)))

(defun extended-empty-parameter-type (oid)
  "Resolve a declared OID at Bind for a SQL string without a statement."
  (if (= oid 705)
      :text
      (or (sql-type-from-oid oid)
          (ereport "XX000" "cache lookup failed for type ~d" oid))))

(defun extended-session-setting-statement-p (ast)
  "Identify utility statements whose analysis needs no relation snapshot."
  (member (getf ast :type) '(:set :reset :show)))

(defun extended-standalone-utility-p (ast)
  "These statements do not need a planning snapshot at Parse or Bind.
At Execute the top-level transaction checks must see any preceding pipeline."
  (or (concurrent-index-ddl-p ast) (database-ddl-p ast) (eq (getf ast :type) :vacuum)))

(defun extended-apply-parse (stream state operation)
  (destructuring-bind (kind name sql oids &aux (activity-text (publish-backend-activity-query *backend* sql)))
      operation
    (declare (ignore kind))
    (when (zerop (length name))
      (remhash "" (extended-query-state-statements state)))
    (when (and (plusp (length name)) (gethash name (extended-query-state-statements state)))
      (ereport "42P05" "prepared statement already exists"))
    (let* ((statements (parse-statements sql :collect-statement-text-p *statement-statistics-store*))
           (ast (first statements))
           (standalone (extended-standalone-utility-p ast))
           ;; With no expression to analyze, keep the declared OIDs verbatim.
           (types (if ast (extended-initial-parameter-types ast oids) (coerce oids 'vector))))
      (check-restricted-sql-statements statements)
      (when (rest statements)
        (ereport "42601" "cannot insert multiple commands into a prepared statement"))
      (unless (or (null ast) standalone (extended-catalog-ddl-p ast)
                  (member (getf ast :type)
                          '(:insert :update :delete :merge :select :do :call :copy-from :copy-to :declare-cursor
                            :fetch-cursor :move-cursor :deallocate :show :reset :explain :analyze))
                  (and (eq (getf ast :type) :set)
                       (not (getf ast :transaction-options-p))
                       (not (getf ast :session-characteristics-p))))
        (ereport "0A000" "unsupported statement in extended query"))
      (when (and (not standalone) (eq (backend-state *backend*) :idle))
        (sb-sys:without-interrupts
          (begin-query-transaction)
          (setf (extended-query-state-implicit-p state) t)))
      (when (and ast (eq (backend-state *backend*) :aborted))
        (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
      ;; Parse establishes the repeatable-read horizon; planned relation
      ;; readers remain registered until transaction end.
      (let* ((*query-parameter-types* types)
             (*fold-window-frame-offsets-p* nil)
             (*unresolved-query-parameter-occurrences* nil)
             (*prepared-routine-bindings*
               (make-prepared-routine-bindings :search-path (effective-sql-search-path)))
             (*prepared-coercions* nil)
             (*record-prepared-coercions-p* t)
             (signature
               (cond ((or (null ast) standalone (extended-catalog-ddl-p ast)
                          (member (getf ast :type) '(:do :copy-from :copy-to)))
                      nil)
                     ((extended-session-setting-statement-p ast)
                      (extended-result-signature (extended-statement-result-columns ast)))
                     (t
                      (with-statement-snapshot
                          (snapshot (lambda (registration) (statement-start registration nil)))
                        (extended-result-signature (extended-statement-result-columns ast t))))))
             (statement (make-extended-statement :ast ast :types types :result-signature signature
                                                 :coercions *prepared-coercions*
                                                 :routine-bindings *prepared-routine-bindings*
                                                 :activity-text activity-text)))
        (validate-query-parameter-occurrences)
        (let ((unknown (position nil types)))
          (when unknown
            (report-unresolved-query-parameter (1+ unknown))))
        (setf (gethash name (extended-query-state-statements state)) statement))
      (unless (eq (backend-state *backend*) :idle)
        (incf (backend-command-id *backend*)))
      (write-message stream #\1 #()))))

(defun publish-extended-prepared-analysis (statement)
  "Keep the validated dependency bindings and their coercions together."
  (sb-sys:without-interrupts
    (setf (extended-statement-routine-bindings statement) *prepared-routine-bindings*
          (extended-statement-coercions statement) *prepared-coercions*)))

(defun decode-extended-bind-parameters (types formats ranges payload &optional raw-oids-p)
  "Decode fields in wire order and verify the spool before portal initialization."
  (let* ((uniform-format (case (length formats) (0 0) (1 (first formats))))
         (format-vector (unless uniform-format (coerce formats 'vector)))
         (values (make-array (length ranges))))
    (loop for range in ranges for index from 0
          for type-id = (aref types index)
          for type = (if raw-oids-p (extended-empty-parameter-type type-id) type-id)
          for format = (or uniform-format (aref format-vector index))
          do (when (and range (eq type :pg-node-tree))
               (ereport "0A000" "cannot accept a value of type pg_node_tree"))
             (when (and (= format 1) (eq type :aclitem))
               (report-missing-aclitem-binary-input))
             (when (and (= format 1)
                        (not (or (extended-binary-format type)
                                 (and (null range) (eq type :pg-node-tree)))))
               (ereport "0A000" "unsupported binary parameter format"))
             (setf (aref values index)
                   (if (null range) +null+
                       (let* ((spooled (extended-bind-spool-p payload))
                              (bytes (if spooled (extended-bind-spool-field payload range) payload))
                              (start (if spooled 0 (car range)))
                              (end (+ start (cdr range))))
                         (if (= format 0)
                             (or (and (member type '(:int2 :int4 :int8))
                                      (sql-plain-decimal-integer bytes start end type))
                                 (let ((text (decode-extended-parameter-text bytes start end)))
                                   (if (eq type :void) 0 (sql-cast-value text :text type -1))))
                             (if spooled
                                 (extended-binary-input bytes type (1+ index))
                                 (extended-binary-input bytes type (1+ index) start end)))))))
    (when (extended-bind-spool-p payload) (extended-verify-bind-spool payload))
    values))

(defun extended-apply-bind (stream state operation payload)
  (destructuring-bind (kind portal name formats ranges results) operation
    (declare (ignore kind))
    (let* ((statement (gethash name (extended-query-state-statements state)))
           (*prepared-coercions* (when statement (extended-statement-coercions statement)))
           (*record-prepared-coercions-p* nil)
           (standalone (and statement (extended-standalone-utility-p (extended-statement-ast statement)))))
      (unless statement (ereport "26000" "prepared statement does not exist"))
      (publish-backend-activity-query *backend* (extended-statement-activity-text statement) :immutable-p t)
      (when (eq (backend-state *backend*) :aborted)
        (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
      (when (and (not standalone) (eq (backend-state *backend*) :idle))
        (sb-sys:without-interrupts
          (begin-query-transaction)
          (setf (extended-query-state-implicit-p state) t)))
      (when (and (plusp (length portal)) (gethash portal (extended-query-state-portals state)))
        (ereport "42P03" "portal already exists"))
      (when (zerop (length portal)) (extended-drop-portal state ""))
      (unless (= (length ranges) (length (extended-statement-types statement)))
        (ereport "08P01" "bind parameter count mismatch"))
      (unless (and (or (null (rest formats)) (= (length formats) (length ranges)))
                   (every (lambda (format) (member format '(0 1))) formats))
        (ereport "08P01" "invalid parameter formats"))
      ;; Bind admits relation readers before taking a SELECT snapshot.
      ;; Admit the RR horizon first so those readers cannot block TRUNCATE
      ;; while waiting for its schema writer lease. DML in RC still snapshots
      ;; at Execute.
      (when (and (not standalone)
                 (extended-statement-ast statement)
                 (eq (backend-isolation-level *backend*) :repeatable-read)
                 (not (eq (getf (extended-statement-ast statement) :type) :do))
                 (not (extended-catalog-ddl-p (extended-statement-ast statement)))
                 (not (extended-session-setting-statement-p (extended-statement-ast statement))))
        (unless (recovery-in-progress-p)
          (prepare-xid-wraparound-for-statement *backend*))
        (ensure-transaction-snapshot *backend* (backend-command-id *backend*))
        (setf (backend-first-snapshot-set *backend*) t))
      (let* ((*prepared-routine-bindings* (extended-statement-routine-bindings statement))
             (returns-rows-p (extended-statement-returns-rows-p statement))
             (type (getf (extended-statement-ast statement) :type))
             (select-p (eq type :select))
             (dml-p (member type '(:insert :update :delete :merge)))
             (utility-rows-p (and returns-rows-p (not (or select-p dml-p))))
             (*query-parameter-types* (extended-statement-types statement))
             (bound-call (when (eq type :call)
                           (prepare-call-statement (extended-statement-ast statement))))
             (columns (when (or utility-rows-p (eq type :call))
                        (extended-check-result-signature
                         statement (extended-statement-result-columns (extended-statement-ast statement)
                                                                      t bound-call))))
             (result-formats (when utility-rows-p (extended-select-result-formats results columns)))
             (types (extended-statement-types statement))
             (values (decode-extended-bind-parameters
                      types formats ranges payload (null type))))
        (let ((bound (make-extended-portal :statement statement :values values :bound-call bound-call
                                           :returns-rows-p returns-rows-p
                                           :result-columns columns :result-formats result-formats)))
          (cond (select-p
                 (let ((*admitting-prepared-bootstrap-plans-p* t))
                   (extended-initialize-select-portal bound :result-format-codes results)))
                (dml-p
                 (extended-initialize-dml-portal bound results)))
          (sb-sys:without-interrupts
            (when select-p
              (setf (prepared-routine-bindings-bootstrap-planned-p *prepared-routine-bindings*) t))
            (publish-extended-prepared-analysis statement)
            (setf (gethash portal (extended-query-state-portals state)) bound))
          (let ((*buffered-select-stream* (and select-p stream)))
            (write-message stream #\2 #())))))))

(defmacro with-prepared-statement-bindings
    ((statement &key (values nil values-p) (routine-bindings-form nil routine-bindings-p) publish-p)
     &body body)
  "Bind prepared-statement analysis/execution dynamic variables around BODY.
When VALUES is supplied, bind *QUERY-PARAMETER-VALUES* to it.
When ROUTINE-BINDINGS-FORM is supplied, use it instead of the statement's bindings.
PUBLISH-P is a compile-time boolean flag controlling PUBLISH-EXTENDED-PREPARED-ANALYSIS."
  (let ((stmt (gensym "STATEMENT")))
    `(let* ((,stmt ,statement)
            (*query-parameter-types* (extended-statement-types ,stmt))
            ,@(when values-p
                `((*query-parameter-values* ,values)))
            (*prepared-coercions* (extended-statement-coercions ,stmt))
            (*record-prepared-coercions-p* nil)
            (*prepared-routine-bindings*
              ,(if routine-bindings-p
                   routine-bindings-form
                   `(extended-statement-routine-bindings ,stmt))))
       ,(if publish-p
            `(multiple-value-prog1 (progn ,@body)
               (publish-extended-prepared-analysis ,stmt))
            `(progn ,@body)))))
