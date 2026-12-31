;;;; Resolve relation dependencies and recheck foreign keys before catalog publication.
(in-package #:pg)

(defstruct catalog-object-address
  (database-oid nil :read-only t)
  (kind nil :read-only t)
  (object-oid nil :read-only t)
  (sub-id 0 :read-only t))

(define-catalog-codec catalog-object-address make-catalog-object-address
  (:database-oid catalog-object-address-database-oid :database-oid)
  (:kind catalog-object-address-kind :kind)
  (:object-oid catalog-object-address-object-oid :object-oid)
  (:sub-id catalog-object-address-sub-id :sub-id :default 0 :omit-default t))

(defun catalog-relation-address (database object &optional (sub-id 0))
  "Identify a relation or column independently of its name and physical storage."
  (multiple-value-bind (kind oid)
      (etypecase object
        (pg-class (values :table (pg-class-oid object)))
        (pg-index (values :index (pg-index-oid object))))
    (make-catalog-object-address :database-oid (database-oid database)
                                 :kind kind :object-oid oid :sub-id sub-id)))

(declaim (inline index-build-input-columns))

(defun index-build-input-columns (index)
  "All one-based heap inputs. Keep the separately recorded expression
dependencies independent of INCLUDE for ALTER COLUMN TYPE."
  (let ((keys (or (pg-index-referenced-columns index) (pg-index-columns index)))
        (include (pg-index-include-columns index)))
    (if include (append keys include) keys)))

(defun catalog-index-owner-compatible-p (index table)
  "Check the owning relation and key column dependencies without allocating addresses."
  (and table
       (eql (pg-index-table-oid index) (pg-class-oid table))
       (let ((column-count (length (pg-class-columns table))))
         (every (lambda (attnum)
                  (and (integerp attnum) (<= 1 attnum column-count)
                       (not (pg-column-dropped-p (aref (pg-class-columns table) (1- attnum))))))
                (index-build-input-columns index)))))

(defun stored-expression-references-attnum-p (expression attnum)
  "Find a cooked column reference for this table's physical attribute number."
  (and (consp expression)
       (or (and (eq (first expression) :col) (eql (second expression) attnum))
           (stored-expression-references-attnum-p (car expression) attnum)
           (stored-expression-references-attnum-p (cdr expression) attnum))))

(defun catalog-foreign-key-columns-live-p (table attnums)
  (let ((columns (pg-class-columns table)))
    (every (lambda (attnum)
             (and (<= 1 attnum (length columns))
                  (not (pg-column-dropped-p (aref columns (1- attnum))))))
           attnums)))

(defun validate-catalog-foreign-key-dependencies (database)
  "Reject a detached catalog image that would leave a surviving foreign key unresolved."
  (let ((tables (database-tables database))
        (indexes (database-indexes database))
        (tables-by-oid nil)
        (indexes-by-oid nil))
    (loop for child being the hash-values of tables
          do (dolist (constraint (pg-class-foreign-keys child))
               (unless tables-by-oid
                 (setf tables-by-oid (make-hash-table :test #'eql)
                       indexes-by-oid (make-hash-table :test #'eql))
                 (maphash (lambda (name table)
                            (declare (ignore name))
                            (setf (gethash (pg-class-oid table) tables-by-oid) table))
                          tables)
                 (maphash (lambda (name index)
                            (declare (ignore name))
                            (setf (gethash (pg-index-oid index) indexes-by-oid) index))
                          indexes))
               (let* ((parent-oid (pg-foreign-key-referenced-table-oid constraint))
                      (parent (gethash parent-oid tables-by-oid))
                      (index (gethash (pg-foreign-key-referenced-index-oid constraint) indexes-by-oid))
                      (keys (pg-foreign-key-referenced-columns constraint)))
                 (unless (and parent index (eql parent-oid (pg-index-table-oid index))
                              (pg-index-valid-p index) (pg-index-live-p index)
                              (pg-index-ready-p index) (pg-index-unique-p index)
                              (null (pg-index-predicate index))
                              (null (pg-index-expression-keys index))
                              (= (length keys) (length (pg-index-columns index)))
                              (subsetp keys (pg-index-columns index) :test #'eql)
                              (catalog-foreign-key-columns-live-p parent keys)
                              (catalog-foreign-key-columns-live-p child (pg-foreign-key-columns constraint)))
                   (ereport "2BP01" "catalog change would remove a dependency of foreign key ~s on table ~s"
                            (pg-foreign-key-name constraint) (pg-class-name child)))))))
  (values))
