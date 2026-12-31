;;;; Data-only logical payloads and transaction DDL contract validation.

(in-package #:pg)

(defun logical-read-data-string (text)
  "Read one data-only S-expression, rejecting evaluation and trailing forms."
  (let ((eof (gensym "LOGICAL-EVENT-EOF-")))
    (with-input-from-string (stream text)
      (with-standard-io-syntax
        (let* ((*read-eval* nil)
               (value (read stream nil eof)))
          (when (eq value eof)
            (error "logical event payload is empty"))
          (unless (eq (read stream nil eof) eof)
            (error "logical event payload has trailing data"))
          value)))))

(defun logical-proper-nonempty-list-p (value)
  (and (consp value) (handler-case (list-length value) (type-error () nil))))

(defun logical-ddl-acyclic-ast-p (ast)
  "Allow shared parser subforms while rejecting cycles in a decoded AST."
  (let ((visited (make-hash-table :test #'eq))
        (pending (list (cons nil ast))))
    (loop while pending
          for (finished . node) = (pop pending)
          when (consp node)
            do (if finished
                   (setf (gethash node visited) :done)
                   (case (gethash node visited)
                     (:visiting (return-from logical-ddl-acyclic-ast-p nil))
                     (:done)
                     (otherwise
                      (setf (gethash node visited) :visiting)
                      (push (cons t node) pending)
                      (when (consp (cdr node)) (push (cons nil (cdr node)) pending))
                      (when (consp (car node)) (push (cons nil (car node)) pending))))))
    t))

(defun logical-ddl-autovacuum-options-p (options)
  "Accept only the typed table options emitted by CREATE TABLE and ALTER TABLE SET."
  (or (null options)
      (and (logical-proper-nonempty-list-p options)
           (evenp (length options))
           (loop with seen = nil
                 for (key value) on options by #'cddr
                 for base = (or (car (rassoc key +toast-autovacuum-option-keys+)) key)
                 always (and (not (member key seen))
                             (valid-autovacuum-option-value-p base value))
                 do (push key seen)))))

(defun logical-alter-table-replay-fields (ast)
  (when (stringp (getf ast :table))
    (case (getf ast :action)
      (:alter-column-type
       (when (and (stringp (getf ast :column))
                  (member (getf ast :target-type) '(:int4 :int8))
                  (eql (getf ast :target-typmod) -1)
                  (or (null (getf ast :using)) (logical-proper-nonempty-list-p (getf ast :using))))
         '(:type :table :action :column :target-type :target-typmod :using)))
      (:set-autovacuum-options
       (let ((options (getf ast :autovacuum-options)))
         (when (and options (logical-ddl-autovacuum-options-p options))
           '(:type :table :action :autovacuum-options))))
      (:reset-autovacuum-options
       (let ((keys (getf ast :autovacuum-options)))
         (when (and (logical-proper-nonempty-list-p keys)
                    (every (lambda (key)
                             (or (rassoc key +toast-autovacuum-option-keys+)
                                 (member key +autovacuum-table-option-keys+)))
                           keys))
           '(:type :table :action :autovacuum-options)))))))

(defun logical-transaction-ddl-ast-p (ast)
  "Check the statement kind, fields and object names before staging a replay operation."
  (when (and (logical-proper-nonempty-list-p ast)
             (logical-supported-ddl-ast-p ast)
             (logical-ddl-acyclic-ast-p ast))
    (let ((allowed
            (case (getf ast :type)
              (:create-table
               (when (and (stringp (getf ast :name))
                          (logical-proper-nonempty-list-p (getf ast :columns))
                          (logical-ddl-autovacuum-options-p (getf ast :autovacuum-options)))
                 '(:type :name :columns :constraints :if-not-exists :autovacuum-options)))
              (:create-index
               (let ((columns (getf ast :columns)) (keys (getf ast :index-keys)))
                 (when (and (stringp (getf ast :name)) (stringp (getf ast :table))
                            (supported-index-options-p ast)
                            (let ((include (getf ast :include)))
                              (or (not include)
                                  (and (logical-proper-nonempty-list-p include)
                                       (every #'stringp include))))
                            (if keys
                                (and (null columns) (logical-proper-nonempty-list-p keys))
                                (and (logical-proper-nonempty-list-p columns) (every #'stringp columns)))
                            (member (getf ast :unique) '(nil t))
                            (member (getf ast :nulls-not-distinct) '(nil t)))
                   '(:type :name :table :columns :index-keys :include :predicate :unique
                     :if-not-exists :concurrently :nulls-not-distinct :method :opclass :pages-per-range))))
              (:alter-table (logical-alter-table-replay-fields ast))
              ((:drop-table :drop-index)
               (let ((names (getf ast :names)))
                 (when (and (logical-proper-nonempty-list-p names) (every #'stringp names))
                   '(:type :names :if-exists :concurrently)))))))
      (and allowed
           (not (or (getf ast :concurrently) (getf ast :if-exists) (getf ast :if-not-exists)))
           (loop for (key value) on ast by #'cddr always (member key allowed))))))

(defun logical-expand-transaction-schema-after (before compressed)
  "Restore unchanged catalog sections by sharing the corresponding before lists."
  (when (and (logical-schema-contract-valid-p before)
             (logical-plist-has-exact-keys-p compressed '(:tables :indexes :sequences)))
    (let ((after (loop for (key entries) on compressed by #'cddr
                       append (list key (if (eq entries :unchanged)
                                            (getf before key)
                                            entries)))))
      (when (logical-schema-contract-valid-p after) after))))

(defun logical-decode-transaction-ddl (payload &optional database-oid)
  "Return a replay AST or, as the second value, the transaction's final schema contract."
  (let ((envelope (logical-read-data-string payload)))
    (when (logical-proper-nonempty-list-p envelope)
      (let ((source (getf envelope :database-oid)))
        (when (and (eql (getf envelope :version) 1)
                   (integerp source) (<= 1 source #xffffffff)
                   (or (null database-oid) (eql database-oid source)))
          (cond
            ((and (logical-plist-has-exact-keys-p envelope '(:version :database-oid :ast))
                  (logical-transaction-ddl-ast-p (getf envelope :ast)))
             (return-from logical-decode-transaction-ddl (getf envelope :ast)))
            ((logical-plist-has-exact-keys-p
              envelope '(:version :database-oid :schema-before :schema-after))
             (let ((after (logical-expand-transaction-schema-after
                           (getf envelope :schema-before) (getf envelope :schema-after))))
               (when after
                 (setf (getf envelope :schema-after) after)
                 (return-from logical-decode-transaction-ddl (values nil envelope))))))))))
  (ereport "08P01" "invalid transactional logical DDL envelope"))
