;;;; Relation OID resolution, invalidation and regclass I/O.

(in-package #:pg)

(defun regclass-definition-version (relation)
  "Snapshot the catalog fields whose publication can invalidate a regclass constant."
  (typecase relation
    (pg-sequence
     ;; Current value changes do not publish a new definition.
     (cons (pg-sequence-oid relation) (pg-sequence-definition-revision relation)))
    (pg-class
     ;; PostgreSQL invalidates on changed pg_class estimates, independently
     ;; of whether ANALYZE refreshed the per-column statistics.
     (let* ((replacement (current-relation-replacement (pg-class-relfilenode relation) :main))
            (statistics (unless replacement (pg-class-statistics relation))))
       (list (pg-class-name relation)
             ;; The first private replacement and its later publication each
             ;; invalidate existing plans. Repeated private truncations reuse it.
             (pg-class-heap-generation relation)
             (not (null replacement))
             ;; A staged index changes visible membership before pg_class is published.
             (sort (if (and *backend* (backend-catalog-transaction *backend*))
                       (mapcar #'pg-index-oid (table-indexes relation))
                       (copy-list (pg-class-indexes relation)))
                   #'<)
             (copy-tree (pg-class-autovacuum-options relation))
             (and statistics (pg-table-statistics-row-count statistics))
             (unless replacement (copy-list (pg-class-vacuum-page-estimate relation)))
             (catalog-relation-definition-version relation))))
    (t (catalog-relation-definition-version relation))))

(defun sql-public-relation-oid (name database &optional observe-definition-p)
  "Find a public relation OID and optionally snapshot its definition."
  (let* ((transaction (backend-catalog-transaction *backend*))
         (relation (or (lookup-table-by-name name database)
                       (if transaction
                           (catalog-transaction-lookup transaction :index name)
                           (gethash name (database-indexes database)))
                       (gethash name (catalog-visible-sequences database)))))
    (values (etypecase relation
              (null nil)
              (pg-class (pg-class-oid relation))
              (pg-index (pg-index-oid relation))
              (pg-sequence (pg-sequence-oid relation)))
            (when observe-definition-p
              (regclass-definition-version relation)))))

(defun sql-visible-sequence-by-oid (oid database)
  (catalog-sequence-by-oid oid (catalog-visible-sequences database)))

(defun sql-public-relation-by-oid (oid database)
  (or (find-table-by-oid oid)
      (find-index-by-oid oid)
      (sql-visible-sequence-by-oid oid database)))

(defun sql-public-relation-name-by-oid (oid database)
  (let ((relation (sql-public-relation-by-oid oid database)))
    (etypecase relation
      (null nil)
      (pg-class (pg-class-name relation))
      (pg-index (pg-index-name relation))
      (pg-sequence (pg-sequence-name relation)))))

(defun sql-public-relation-visible-p (name path)
  (and (member "public" path :test #'string=)
       (or (string= (first path) "public")
           (not (sql-system-relation-definition name)))))

(defun local-relation-cache-key-p (transaction key)
  "Keep private relation definitions out of the committed observation cache."
  (let* ((names (when transaction (catalog-transaction-names transaction)))
         (entries (when (and names (plusp (hash-table-count names))) names))
         (replacements (when *backend* (backend-relation-replacements *backend*)))
         (oid (unless (stringp key) (if (consp key) (cdr key) key)))
         (table (when (or entries replacements)
                  (if oid (find-table-by-oid oid) (lookup-table-by-name key))))
         (table-oid (when table (pg-class-oid table))))
    (flet ((affected-p (object kind oid-of)
             (and object
                  (or (and oid (eql oid (funcall oid-of object)))
                      (and table-oid (eq kind :index)
                           (eql table-oid (pg-index-table-oid object)))))))
      (or (and table replacements
               (current-relation-replacement (pg-class-relfilenode table) :main))
          (and entries
               (or (and (stringp key)
                        (or (gethash (cons :table key) entries)
                            (gethash (cons :index key) entries)
                            (gethash (cons :sequence key) entries)))
                   (loop for entry-key being the hash-keys of entries using (hash-value entry)
                         for kind = (car entry-key)
                         for oid-of = (case kind
                                        (:table #'pg-class-oid)
                                        (:index #'pg-index-oid)
                                        (:sequence #'pg-sequence-oid))
                           thereis (and oid-of
                                        (or (affected-p (catalog-transaction-entry-base entry) kind oid-of)
                                            (affected-p (catalog-transaction-entry-object entry) kind oid-of))))))))))

(defun read-relation-name-cache-key (key &optional (observe-definition-p t) (database (current-database)))
  "Read the live value and definition associated with a no-lock cache key."
  (etypecase key
    (string (sql-public-relation-oid key database observe-definition-p))
    (cons (sql-public-relation-name-by-oid (cdr key) database))
    (integer (values key
                     (regclass-definition-version
                      (sql-public-relation-by-oid key database))))))

(defun synchronize-relation-name-cache-generation ()
  "Accept published catalog changes at a catalog invalidation boundary.
The caller holds the catalog write lock."
  (unless (eql (backend-relation-name-cache-generation *backend*) *catalog-durable-generation*)
    (let ((cache (backend-relation-name-cache *backend*))
          (transaction (backend-catalog-transaction *backend*)))
      (when cache
        (let ((database (current-database))
              (private-changes-p
                (or (and transaction (plusp (hash-table-count (catalog-transaction-names transaction))))
                    (backend-relation-replacements *backend*))))
          (let ((committed-name-maps-p
                  (and (not private-changes-p)
                       (or (null transaction) (eq database (catalog-transaction-database transaction)))))
                (tables (database-tables database))
                (indexes (database-indexes database))
                (sequences (database-sequences database)))
            (maphash (lambda (key entry)
                       (when (cond
                               ((and committed-name-maps-p (stringp key) (null (car entry)))
                                ;; A name miss has no definition to compare.
                                (or (gethash key tables) (gethash key indexes)
                                    (gethash key sequences)))
                               ((and private-changes-p (local-relation-cache-key-p transaction key)) t)
                               (t
                                (multiple-value-bind (value version)
                                    (read-relation-name-cache-key key t database)
                                  (not (and (equal value (car entry))
                                            (equal version (cdr entry)))))))
                         (remhash key cache)))
                     cache)))))
    (setf (backend-relation-name-cache-generation *backend*) *catalog-durable-generation*)))

(defun call-with-no-lock-relation-cache (key &optional observe-definition-p)
  "Keep an observed catalog value until the next accepting boundary.
Dropping observations at a fixed capacity would make previously seen names
look cold and accept peer DDL before PostgreSQL's catcache would."
  (when (and *backend* (not (backend-explicit *backend*)))
    (synchronize-relation-name-cache-generation))
  (if (and *backend*
           (not (local-relation-cache-key-p (backend-catalog-transaction *backend*) key)))
      (let ((cache (or (backend-relation-name-cache *backend*)
                       (setf (backend-relation-name-cache *backend*)
                             (make-hash-table :test #'equal)))))
        (multiple-value-bind (entry found-p) (gethash key cache)
          (if found-p
              (values (car entry) (cdr entry))
              (progn
                ;; A cold name or output lookup scans pg_class. A numeric
                ;; input keeps its OID without a syscache lookup in C.
                ;; SearchCatCacheMiss accepts changes when its scan takes a
                ;; new AccessShareLock and releases that lock after the scan.
                (when (and (not (integerp key))
                           (not (member (sql-system-relation-descriptor-oid
                                         (sql-system-relation-definition "pg_class"))
                                        (backend-virtual-relation-reads *backend*)
                                        :test #'eql)))
                  (synchronize-relation-name-cache-generation))
                (multiple-value-bind (oid version) (read-relation-name-cache-key key)
                  (setf (gethash key cache) (cons oid version))
                  (values oid version))))))
      (read-relation-name-cache-key key (or observe-definition-p *backend*))))

(defun observe-numeric-regclass-oid (oid)
  "Observe the definition of a numeric regclass constant without changing its value."
  (with-write-lock-if-needed
    (call-with-no-lock-relation-cache oid)))

(defun cached-public-relation-oid (name observe-definition-p)
  (call-with-no-lock-relation-cache name observe-definition-p))

(defun resolve-sql-regclass-input (text &optional (error-p t) observe-definition-p)
  "Resolve a regclass literal using the effective SQL relation namespace."
  (cond
    ((string= text "-") 0)
    ((and (plusp (length text)) (every (lambda (c) (find c "0123456789")) text))
     (let ((oid (sql-oid-input text)))
       (if observe-definition-p
           (values oid (nth-value 1 (observe-numeric-regclass-oid oid)) oid)
           oid)))
    (t
     (let* ((reference (parse-view-reference-text text))
            (name (sql-relation-base-name reference))
            (schemas (if (sql-relation-name-p reference)
                         (list (sql-relation-name-schema reference))
                         (effective-sql-search-path))))
       (with-write-lock-if-needed
         (block lookup
           (dolist (schema schemas)
             (multiple-value-bind (oid version)
                 (cond ((string= schema "public")
                        (cached-public-relation-oid name observe-definition-p))
                       ((string= schema "pg_catalog")
                        (let ((entry (sql-system-relation-definition name)))
                          (when entry (sql-system-relation-descriptor-oid entry)))))
               (when oid
                 (return-from lookup
                   (values oid version (when (string= schema "public") name))))))
           (when error-p (ereport "42P01" "relation ~s does not exist" text))))))))

(defun sql-regclass-input (text)
  (resolve-sql-regclass-input text))

(defun sql-to-regclass (text)
  "Use the regclass input rules, returning SQL NULL on invalid input."
  (handler-case
      (or (resolve-sql-regclass-input text nil) +null+)
    (pg-error (condition)
      (if (member (pg-error-sqlstate condition) '("42602" "22P02" "22003")
                  :test #'string=)
          +null+
          (error condition)))))

(defun sql-regclass-output (oid &optional qualify-all-p use-session-cache-p)
  "Render a safely quoted name, optionally qualifying it independently of search path."
  (when (zerop oid) (return-from sql-regclass-output "-"))
  (with-write-lock-if-needed
    (let* ((database (current-database))
           (catalog (sql-system-relation-definition oid))
           (path (effective-sql-search-path))
           (name (if catalog
                     (sql-system-relation-descriptor-name catalog)
                     (if use-session-cache-p
                         (call-with-no-lock-relation-cache (cons :output oid))
                         (sql-public-relation-name-by-oid oid database)))))
      (if name
          (let ((qualify-p
                  (or qualify-all-p
                      (if catalog
                          (and (string= (first path) "public")
                               (if use-session-cache-p
                                   (cached-public-relation-oid name nil)
                                   (sql-public-relation-oid name database)))
                          (not (sql-public-relation-visible-p name path))))))
            (format nil "~a~a" (if qualify-p (if catalog "pg_catalog." "public.") "")
                    (if use-session-cache-p
                        (catalog-display-identifier name)
                        (catalog-sql-quote-ident name))))
          (format nil "~d" oid)))))

(defun sql-table-is-visible (oid)
  "Apply relation-name shadowing to the effective SQL search path."
  (with-write-lock
    (let* ((database (current-database))
           (catalog (sql-system-relation-definition oid))
           (public-name (unless catalog (sql-public-relation-name-by-oid oid database)))
           (path (effective-sql-search-path)))
      (cond
        (catalog
         (or (not (string= (first path) "public"))
             (not (sql-public-relation-oid
                   (sql-system-relation-descriptor-name catalog) database))))
        (public-name
         (sql-public-relation-visible-p public-name path))
        ;; Owned TOAST relations exist but their namespace is never in the
        ;; supported search path. An unknown OID instead yields SQL NULL.
        (t (catalog-map-visible-relations
            (lambda (name table)
              (declare (ignore name))
              (let ((toast (pg-class-toast table)))
                (when (and toast (or (= oid (pg-toast-oid toast))
                                     (= oid (pg-toast-index-oid toast))))
                  (return-from sql-table-is-visible nil))))
            database :table)
           +null+)))))
