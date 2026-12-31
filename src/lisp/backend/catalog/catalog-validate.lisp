;;;; Recheck concurrent DDL against the latest committed definitions.

(in-package #:pg)

(defun validate-catalog-sequence-dependencies (database name dependencies &optional (kind "table"))
  (dolist (dependency dependencies)
    (let ((current (gethash (car dependency) (database-sequences database))))
      (unless (and current (= (pg-sequence-oid current) (cdr dependency)))
        (ereport "40001" "sequence ~a referenced by ~a ~a changed during transaction"
                 (car dependency) kind name)))))

(defun catalog-publication-filter-column-conflict-p (publications base replacement)
  "Detect a filter installed while a same-OID descriptor change was private."
  (loop for publication being the hash-values of publications
        for entry = (publication-table-entry publication (pg-class-name base))
        for filter = (getf entry :filter)
          thereis
          (when filter
            (let ((expression (analyze-expr filter base))
                  (new-columns (pg-class-columns replacement)))
              (loop for old across (pg-class-columns base)
                    for slot from 0
                    for new = (and (< slot (length new-columns)) (aref new-columns slot))
                      thereis
                      (and (not (pg-column-dropped-p old))
                           (or (null new) (pg-column-dropped-p new)
                               (not (string= (pg-column-name old) (pg-column-name new)))
                               (not (eq (pg-column-type old) (pg-column-type new)))
                               (not (eql (pg-column-typmod old) (pg-column-typmod new))))
                           (stored-expression-references-attnum-p expression (pg-column-attnum old))))))))

(defun validate-catalog-table-dependencies (database publications entry name)
  "Recheck dependencies whose DDL can commit independently of relation admission."
  (let ((base (catalog-transaction-entry-base entry))
        (object (catalog-transaction-entry-object entry)))
    (when (and base (or (null object) (/= (pg-class-oid base) (pg-class-oid object)))
               (catalog-explicit-publication-table-p database base))
      (ereport "40001" "publication membership of table ~a changed during transaction" name))
    (when (and base object (= (pg-class-oid base) (pg-class-oid object))
               (catalog-publication-filter-column-conflict-p publications base object))
      (ereport "40001" "publication filter of table ~a changed during transaction" name))
    (validate-catalog-sequence-dependencies
     database name (catalog-transaction-entry-sequence-dependencies entry))))

(defun catalog-transaction-bound-routines (transaction)
  "Avoid copying the routine map when no body or return type can depend on a relation."
  (flet ((bound-p (routine)
           (or (pg-routine-sql-body routine) (pg-routine-result-row-type-oid routine))))
    (when (or (loop for routine being the hash-values of
                                                      (database-routines (catalog-transaction-database transaction))
                      thereis (bound-p routine))
              (loop for key being the hash-keys of (catalog-transaction-names transaction)
                      using (hash-value entry)
                    for object = (catalog-transaction-entry-object entry)
                      thereis (and (eq (car key) :routine) object (bound-p object))))
      (loop for routine being the hash-values of (catalog-transaction-merged-name-map transaction :routine)
            when (bound-p routine) collect routine))))

(defun validate-catalog-bound-query-dependencies (transaction)
  "Ensure the commit image retains the relation and column identities of bound queries."
  (let* ((tables (catalog-transaction-merged-name-map transaction :table))
         (views (loop for table being the hash-values of tables
                      when (pg-class-view-definition table) collect table))
         (routines (catalog-transaction-bound-routines transaction)))
    (when (or views routines)
      (let ((row-types (when (some #'pg-routine-result-row-type-oid routines) (make-hash-table :test #'eql)))
            (table-oids (make-hash-table :test #'eql))
            (index-oids (make-hash-table :test #'eql))
            (sequence-oids nil))
        (loop for table being the hash-values of tables
              do (setf (gethash (pg-class-oid table) table-oids) table)
                 (when row-types (setf (gethash (pg-class-row-type-oid table) row-types) t)))
        (loop for index being the hash-values of (catalog-transaction-merged-name-map transaction :index)
              when (and (pg-index-logical-visible-p index)
                        (gethash (pg-index-table-oid index) table-oids))
                do (setf (gethash (pg-index-oid index) index-oids) t))
        (labels ((check-relations (name kind relations attributes)
                   (dolist (oid relations)
                     (unless (or (gethash oid table-oids) (gethash oid index-oids)
                                 (lookup-sql-system-relation oid))
                       (ereport "40001" "relation with OID ~d referenced by ~a ~a changed during transaction"
                                oid kind name)))
                   (loop for (oid attnum type typmod) in attributes
                         for table = (or (gethash oid table-oids) (lookup-sql-system-relation oid))
                         for column = (and table (find attnum (pg-class-columns table) :key #'pg-column-attnum))
                         unless (and column (not (pg-column-dropped-p column)))
                           do (ereport "40001"
                                       "column of relation with OID ~d referenced by ~a ~a changed during transaction"
                                       oid kind name)
                         when (and type (or (not (eq type (pg-column-type column)))
                                            (not (eql (or typmod -1) (or (pg-column-typmod column) -1)))))
                           do (ereport "40001"
                                       "type of column of relation with OID ~d referenced by ~a ~a changed during transaction"
                                       oid kind name)))
                 (check-sequences (name dependencies)
                   (when dependencies
                     (unless sequence-oids
                       (setf sequence-oids (make-hash-table :test #'eql))
                       (loop for sequence being the hash-values of
                                                                (catalog-transaction-merged-name-map transaction :sequence)
                             do (setf (gethash (pg-sequence-oid sequence) sequence-oids) t)))
                     (dolist (oid dependencies)
                       (unless (gethash oid sequence-oids)
                         (ereport "40001" "sequence with OID ~d referenced by function ~a changed during transaction"
                                  oid name))))))
          (dolist (view views)
            (let ((definition (pg-class-view-definition view)))
              (check-relations (pg-class-name view) "view"
                               (pg-view-definition-dependencies definition)
                               (pg-view-definition-attribute-dependencies definition))))
          (dolist (routine routines)
            (let ((body (pg-routine-sql-body routine))
                  (name (pg-routine-name routine)))
              (let ((oid (pg-routine-result-row-type-oid routine)))
                (when (and oid (not (gethash oid row-types)))
                  (ereport "40001" "return type of function ~a changed during transaction" name)))
              (when body
                (check-relations name "function"
                                 (pg-sql-routine-body-relation-dependencies body)
                                 (pg-sql-routine-body-attribute-dependencies body))
                (check-sequences name (pg-sql-routine-body-sequence-dependencies body))))))))))

(defun validate-catalog-routine-dependencies (transaction)
  "Ensure the commit image retains the callees of stored scalar expressions."
  (let* ((entries (catalog-transaction-names transaction))
         (retired-p
           (loop for key being the hash-keys of entries using (hash-value entry)
                 for base = (catalog-transaction-entry-base entry)
                 for object = (catalog-transaction-entry-object entry)
                   thereis (and (eq (car key) :routine) base
                                (or (null object) (/= (pg-routine-oid base) (pg-routine-oid object))))))
         (routines nil)
         (oids nil))
    (labels ((check-oid (oid owner)
               (unless oids
                 (setf routines (catalog-transaction-merged-name-map transaction :routine)
                       oids (make-hash-table :test #'eql))
                 (maphash (lambda (key routine)
                            (declare (ignore key))
                            (setf (gethash (pg-routine-oid routine) oids) t))
                          routines))
               (unless (gethash oid oids)
                 (ereport "40001" "function with OID ~d referenced by ~a changed during transaction"
                          oid owner)))
             (check-object (object)
               (typecase object
                 (pg-index
                  (map-index-expression-routine-oids
                   (lambda (oid) (check-oid oid (pg-index-name object))) object))
                 (pg-routine
                  (map-routine-dependency-oids
                   (lambda (oid) (check-oid oid (pg-routine-name object))) object))
                 (pg-class
                  (let ((definition (pg-class-view-definition object)))
                    (if definition
                        (dolist (oid (pg-view-definition-routine-dependencies definition))
                          (check-oid oid (pg-class-name object)))
                        (map-table-expression-routine-oids
                         (lambda (oid) (check-oid oid (pg-class-name object))) object)))))))
      (if retired-p
          (flet ((check-entry (key object)
                   (declare (ignore key))
                   (check-object object)))
            (maphash #'check-entry (catalog-transaction-merged-name-map transaction :routine))
            (maphash #'check-entry (catalog-transaction-merged-name-map transaction :table))
            (maphash #'check-entry (catalog-transaction-merged-name-map transaction :index)))
          (maphash (lambda (key entry)
                     (declare (ignore key))
                     (check-object (catalog-transaction-entry-object entry)))
                   entries)))))

(defun catalog-transaction-validate-row-type-names (transaction tables)
  "Reject catalog races that give two table row types the same public name."
  (when (loop for key being the hash-keys of (catalog-transaction-names transaction) using (hash-value entry)
              for table = (catalog-transaction-entry-object entry)
              for base = (catalog-transaction-entry-base entry)
                thereis (and (eq (car key) :table) table (pg-class-row-type-oid table)
                             (or (null base)
                                 (not (equal (pg-class-row-array-name table)
                                             (pg-class-row-array-name base))))))
    (let ((used (make-hash-table :test #'equal :size (* 2 (hash-table-count tables)))))
      (flet ((note-name (name)
               (when name
                 (when (gethash name used)
                   (ereport "40001" "catalog type name ~a conflicts with another type" name))
                 (setf (gethash name used) t))))
        (maphash
         (lambda (name table)
           (note-name name)
           (note-name (pg-class-row-array-name table)))
         tables)))))

(defun catalog-transaction-validate (transaction database)
  "Reject conflicts under the catalog lock and return the validated merged table map."
  (unless (eq database (catalog-transaction-database transaction))
    (ereport "40001" "database catalog changed during transaction"))
  (maphash (lambda (name edit)
             (destructuring-bind (base generation replacement) edit
               (declare (ignore replacement))
               (unless (and (eq (gethash name (database-publications database)) base)
                            (= (pg-publication-generation base) generation))
                 (ereport "40001" "publication ~a changed during transaction" name))))
           (catalog-transaction-publication-edits transaction))
  (maphash (lambda (address observation)
             (declare (ignore address))
             (destructuring-bind (name base version) observation
               (let ((current (gethash name (database-tables database))))
                 (unless (and (eq current base)
                              (equal version (catalog-relation-definition-version current)))
                   (ereport "40001" "catalog definition of index owner ~a changed during transaction" name)))))
           (catalog-transaction-dependencies transaction))
  (maphash (lambda (key entry)
             (let* ((name (cdr key))
                    (current (gethash name (catalog-transaction-name-map database (car key)))))
               (unless (and (eql current (catalog-transaction-entry-base entry))
                            (equal (catalog-relation-definition-version current)
                                   (catalog-transaction-entry-base-version entry)))
                 (ereport "40001" "catalog definition of relation ~a changed during transaction" name))
               (when (and (member (car key) '(:table :index))
                          (catalog-transaction-entry-object entry)
                          (or (gethash name (database-sequences database))
                              (catalog-transaction-lookup
                               transaction (ecase (car key) (:table :index) (:index :table)) name)))
                 (ereport "40001" "catalog name ~a conflicts with another relation" name))
               (when (eq (car key) :table)
                 (validate-catalog-table-dependencies
                  database (catalog-transaction-publications transaction database) entry name))
               (let ((object (catalog-transaction-entry-object entry)))
                 (let ((bindings (catalog-transaction-entry-index-routine-bindings entry)))
                   (when bindings
                     (validate-index-build-routine-bindings
                      bindings (lambda (oid)
                                 (catalog-transaction-find-by-oid transaction :routine oid)))
                     (validate-index-build-logical-capture bindings database)))
                 (when (and (eq (car key) :routine) object)
                   (validate-catalog-sequence-dependencies
                    database (pg-routine-name object)
                    (catalog-transaction-entry-sequence-dependencies entry) "function"))
                 (when (and (eq (car key) :index) object
                            (not (catalog-index-owner-compatible-p
                                  object (catalog-transaction-find-by-oid transaction :table
                                                                          (pg-index-table-oid object)))))
                   (ereport "40001" "catalog index ~a has an incompatible owning table" name)))))
           (catalog-transaction-names transaction))
  (let ((tables (catalog-transaction-merged-name-map transaction :table)))
    (when (plusp (hash-table-count (catalog-transaction-names transaction)))
      (catalog-transaction-validate-row-type-names transaction tables)
      (validate-catalog-bound-query-dependencies transaction)
      (validate-catalog-routine-dependencies transaction))
    (loop for (name . dependencies) in (catalog-transaction-logical-sequence-dependencies transaction)
          do (validate-catalog-sequence-dependencies database name dependencies))
    tables))

(defun validate-catalog-sequence-drops (transaction image)
  "Reject a sequence drop whose dependents survived in the commit image."
  (loop for key being the hash-keys of (catalog-transaction-names transaction)
          using (hash-value entry)
        when (and (eq (car key) :sequence) (null (catalog-transaction-entry-object entry)))
          do (let ((name (cdr key))
                   (oid (pg-sequence-oid (catalog-transaction-entry-base entry))))
               (when (or
                      (loop for routine being the hash-values of (database-routines image)
                              thereis (member name (catalog-routine-default-sequence-names routine)
                                              :test #'string=))
                      (loop for table being the hash-values of (database-tables image)
                            for view = (pg-class-view-definition table)
                              thereis (if view
                                          (rassoc oid (pg-view-definition-sequence-dependencies view)
                                                  :test #'eql)
                                          (member name (catalog-table-sequence-names table :static-only-p t) :test #'string=)))
                      (loop for publication being the hash-values of (database-publications image)
                            for sequences = (pg-publication-sequences publication)
                              thereis (and (listp sequences) (member name sequences :test #'string=))))
                 (ereport "40001" "dependencies of sequence ~a changed during transaction" name)))))

(defun catalog-table-expression-relation-matches-p (table matches)
  "Test MATCHES on bound regclass identities in live column defaults and checks."
  (or (loop for column across (pg-class-columns table)
              thereis (and (not (pg-column-dropped-p column))
                           (catalog-stored-expression-relation-matches-p
                            (pg-column-default-expression column) matches)))
      (some (lambda (check)
              (catalog-stored-expression-relation-matches-p (getf check :expression) matches))
            (pg-class-checks table))))

(defun validate-catalog-regclass-drops (transaction image)
  "Reject publication if a surviving expression depends on a displaced relation."
  (flet ((identity-oid (object)
           (etypecase object
             (null nil)
             (pg-class (pg-class-oid object))
             (pg-index (pg-index-oid object)))))
    (let ((oids
            (loop for key being the hash-keys of (catalog-transaction-names transaction)
                    using (hash-value entry)
                  when (member (car key) '(:table :index))
                    append (let ((old (identity-oid (catalog-transaction-entry-base entry)))
                                 (new (identity-oid (catalog-transaction-entry-object entry))))
                             (when (and old (not (eql old new))) (list old))))))
      ;; A rename removes the old name while keeping the OID visible.
      (when oids
        (loop for entry being the hash-values of (catalog-transaction-names transaction)
              for object = (catalog-transaction-entry-object entry)
              when (or (pg-class-p object) (pg-index-p object))
                do (setf oids (delete (identity-oid object) oids))))
      (flet ((displaced-p (oid) (member oid oids :test #'eql)))
        (when (and oids
                   (or (loop for routine being the hash-values of (database-routines image)
                               thereis (catalog-routine-relation-matches-p routine #'displaced-p))
                       (loop for table being the hash-values of (database-tables image)
                               thereis (catalog-table-expression-relation-matches-p table #'displaced-p))))
          (ereport "40001" "stored regclass dependencies changed during relation drop"))))))

(defun validate-staged-regclass-references (transaction image)
  "Reject staged defaults whose bound table or index disappeared before publication."
  (let ((live-oids nil))
    (labels ((missing-p (oid)
               (unless live-oids
                 (setf live-oids (make-hash-table :test #'eql))
                 (loop for table being the hash-values of (database-tables image)
                       do (setf (gethash (pg-class-oid table) live-oids) t))
                 (loop for index being the hash-values of (database-indexes image)
                       when (pg-index-logical-visible-p index)
                         do (setf (gethash (pg-index-oid index) live-oids) t)))
               (not (gethash oid live-oids))))
      (loop for key being the hash-keys of (catalog-transaction-names transaction)
              using (hash-value entry)
            for object = (catalog-transaction-entry-object entry)
            when (and object
                      (case (car key)
                        (:table (catalog-table-expression-relation-matches-p object #'missing-p))
                        (:routine (catalog-routine-relation-matches-p object #'missing-p))))
              do (ereport "40001" "relation referenced by stored expression changed during transaction")))))

(defun validate-staged-native-routine-identities (transaction image)
  "Check both sides of any changed native/stored signature in the merged catalog."
  (let ((changed-oids nil))
    (maphash
     (lambda (key entry)
       (case (car key)
         (:routine
          (let ((routine (catalog-transaction-entry-object entry)))
            (when routine
              (let* ((oid (pg-routine-oid routine))
                     (name (pg-routine-name routine))
                     (namespace (sql-namespace-oid (pg-routine-schema routine)))
                     (signature (mapcar #'sql-native-signature-type-oid
                                        (pg-routine-argument-types routine))))
                (when (sql-native-procedure-by-oid oid) (pushnew oid changed-oids))
                ;; A concurrent rename can restore a bootstrap signature and
                ;; remove the override before this stored routine is published.
                (loop for (nil types native-oid) in (visible-native-procedure-entries name image nil)
                      when (and (eql namespace (sql-native-routine-namespace-oid native-oid image nil))
                                (equal signature (mapcar #'sql-native-signature-type-oid types))
                                (sql-native-procedure-by-oid native-oid))
                        do (pushnew native-oid changed-oids))))))
         (:native-routine-namespace (pushnew (cdr key) changed-oids))))
     (catalog-transaction-names transaction))
    (dolist (oid changed-oids)
      (validate-native-routine-namespace-signature oid image))))
