;;;; Check and stage view creation, replacement and removal.

(in-package #:pg)

(defun view-ddl-relation-name (reference creation-p)
  (let ((schema (and (sql-relation-name-p reference)
                     (sql-relation-name-schema reference))))
    (cond ((and schema (not (string= schema "public")))
           (ereport "0A000" "view DDL in schema \"~a\" is not supported" schema))
          ((and creation-p (null schema)) (ensure-sql-creation-schema)))
    (sql-relation-base-name reference)))

(defun view-output-columns (prepared aliases)
  (let ((targets (getf prepared :targets))
        (seen (make-hash-table :test #'equal)))
    (when (> (length aliases) (length targets))
      (ereport "42601" "CREATE VIEW specifies more column names than columns"))
    (map 'vector #'identity
         (loop for target in targets for attnum from 1
               for name = (if aliases (pop aliases) (getf target :name))
               do (when (gethash name seen)
                    (ereport "42701" "column \"~a\" specified more than once" name))
                  (setf (gethash name seen) t)
               collect (make-pg-column :name name :attnum attnum
                                       :type (getf target :type)
                                       :typmod (getf target :typmod)
                                       :collation-oid (or (getf target :collation-oid)
                                                          (expr-collation (getf target :expr))))))))

(defun check-view-replacement-columns (previous columns)
  (let ((old-columns (pg-class-columns previous)))
    (when (> (length old-columns) (length columns))
      (ereport "42P16" "cannot drop columns from view"))
    (loop for old across old-columns for new across columns
          unless (string= (pg-column-name old) (pg-column-name new))
            do (ereport "42P16" "cannot change name of view column \"~a\" to \"~a\""
                        (pg-column-name old) (pg-column-name new))
          unless (and (eq (pg-column-type old) (pg-column-type new))
                      (eql (pg-column-typmod old) (pg-column-typmod new)))
            do (ereport "42P16" "cannot change data type of view column \"~a\""
                        (pg-column-name old))
          do (let ((old-oid (sql-column-collation-oid old))
                   (new-oid (sql-column-collation-oid new)))
               (unless (= old-oid new-oid)
                 (ereport "42P16" "cannot change collation of view column \"~a\" from ~a to ~a"
                          (pg-column-name old)
                          (sql-collation-display-name old-oid)
                          (sql-collation-display-name new-oid)))))))

(defun exec-stage-create-view (stream ast)
  (let* ((name (view-ddl-relation-name (getf ast :name) t))
         (transaction (begin-catalog-ddl)))
    (with-write-catalog-locks
      (let* ((previous (catalog-transaction-lookup transaction :table name))
             (*expanding-view-oids* (when previous (list (pg-class-oid previous)))))
        (when (and (staged-relation-name-in-use-p transaction name)
                   (not (and previous (getf ast :replace))))
          (ereport "42P07" "relation \"~a\" already exists" name))
        (when (and previous (not (pg-class-view-definition previous)))
          (ereport "42809" "\"~a\" is not a view" name))
        (admit-staged-view-ddl transaction)
        (multiple-value-bind (prepared query dependencies attribute-dependencies sequence-dependencies
                              routine-dependencies)
            (analyze-view-query (getf ast :query))
          (let ((columns (view-output-columns prepared (getf ast :aliases))))
            (if previous
                (check-view-replacement-columns previous columns)
                (stage-catalog-row-array-displacement transaction name))
            (loop for column across columns
                  for type = (pg-column-type column)
                  when (member type '(:cstring :cstring-array :record-array))
                    do (ereport "42P16" "column \"~a\" has pseudo-type ~a"
                                (pg-column-name column)
                                (sql-type-display-name (if (eq type :cstring-array) :cstring type))))
            (dolist (oid dependencies)
              (let ((relation (catalog-transaction-find-by-oid transaction :table oid)))
                (when relation
                  (catalog-transaction-observe-table transaction relation))))
            (catalog-transaction-stage
             transaction :table name
             (make-pg-class :oid (if previous (pg-class-oid previous) (allocate-oid))
                            :row-type-oid (if previous (pg-class-row-type-oid previous) (allocate-oid))
                            :row-array-type-oid (if previous (pg-class-row-array-type-oid previous) (allocate-oid))
                            :row-array-name (if previous (pg-class-row-array-name previous)
                                                (catalog-row-array-name (current-database) name))
                            :name name :columns columns
                            :view-definition
                            (make-pg-view-definition
                             :query query :source (getf ast :source)
                             :owner (if previous
                                        (pg-view-definition-owner (pg-class-view-definition previous))
                                        (current-user-name))
                             :dependencies dependencies
                             :attribute-dependencies attribute-dependencies
                             :routine-dependencies routine-dependencies
                             :sequence-dependencies sequence-dependencies)))))))
    (send-command-complete stream "CREATE VIEW")))

(defun exec-stage-drop-view (stream ast)
  (let ((transaction (begin-catalog-ddl))
        (cascade-p (getf ast :cascade))
        (roots nil)
        (cascade nil))
    (with-write-lock
      (dolist (reference (getf ast :names))
        (let* ((name (view-ddl-relation-name reference nil))
               (relation (lookup-sql-relation reference)))
          (cond ((and relation (pg-class-view-definition relation))
                 (pushnew relation roots))
                ((or relation
                     (and (or (sql-relation-name-p reference)
                              (member "public" (effective-sql-search-path) :test #'string=))
                          (staged-relation-name-in-use-p transaction name)))
                 (ereport "42809" "\"~a\" is not a view" name))
                ((getf ast :if-exists)
                 (send-notice stream (format nil "view ~s does not exist, skipping" name)
                              "NOTICE" "42P01"))
                (t (ereport "42P01" "view \"~a\" does not exist" name)))))
      (when (and roots cascade-p)
        (setf cascade (multiple-value-list (plan-stored-regclass-cascade transaction roots)))))
    (when roots
      (acquire-transaction-relation-locks
       (append (loop for dependency in (third cascade)
                     collect (pg-class-relfilenode (first dependency)))
               (with-write-lock (cascade-index-relation-locks (fourth cascade)))))
      (with-write-catalog-locks
        (dolist (view roots) (ensure-current-table view))
        (admit-staged-view-ddl transaction)
        (if cascade-p
            (apply #'stage-stored-regclass-cascade transaction cascade)
            (check-stored-regclass-drop-dependencies (catalog-transaction-database transaction) roots))
        (stage-dependent-view-drops transaction roots cascade-p)
        (dolist (view roots)
          (catalog-transaction-stage transaction :table (pg-class-name view) nil))))
    (send-command-complete stream "DROP VIEW")))
