;;;; Reconstruct stored mutation statements from bound routine syntax.

(in-package #:pg)

(defun stored-routine-indirect-insert-input (prepared statement column-name render)
  "Restore input slot order after analysis groups partial writes by physical column."
  (let* ((table (getf prepared :table))
         (targets (getf (resolve-bound-routine-dml-targets statement table) :column-targets))
         (groups (group-insert-column-targets table targets))
         (names (make-array (length targets)))
         (inputs (getf prepared :indirect-input-rows))
         (source (getf prepared :insert-source))
         (rows (if source
                   (list (mapcar (lambda (item) (getf item :expr)) (getf prepared :source-assignments)))
                   (getf prepared :rows))))
    (values
     (loop for row in rows
           for first-p = t then nil
           for values = (make-array (length targets))
           do (loop for (attnum . entries) in groups
                    for expression in row
                    for parts = (stored-routine-assignment-parts expression render)
                    do (loop for (slot) in entries
                             for (suffix . value) in parts
                             do (when first-p
                                  (setf (aref names slot)
                                        (concatenate 'string (funcall column-name attnum) suffix)))
                                (setf (aref values slot) value)))
           unless source collect (if inputs
                                     (map 'list #'cdr (pop inputs))
                                     (coerce values 'list)))
     (coerce names 'list))))

(defun write-stored-routine-insert-input (stream prepared statement column-name render)
  "Render an INSERT input from its bound columns and analyzed rows or query."
  (multiple-value-bind (rows names)
      (if (getf statement :column-targets)
          (stored-routine-indirect-insert-input prepared statement column-name render)
          (values (getf prepared :rows) (mapcar column-name (getf prepared :attnums))))
    (when names
      (format stream " (~{~a~^, ~})" names))
    (cond
      ((getf statement :default-values) (write-string " DEFAULT VALUES" stream))
      ((getf prepared :insert-source)
       (let* ((source (getf prepared :insert-source))
              (*catalog-routine-parameter-names* nil)
              (sql (render-view-query-body source
                                           (mapcar (lambda (item) (getf item :name))
                                                   (getf source :targets)))))
         (unless sql (ereport "0A000" "cannot deparse stored INSERT source"))
         (format stream " ~a" sql)))
      (t
       (format stream (if (rest rows) " VALUES ~{(~{~a~^,~})~^, ~}" "~%   VALUES ~{(~{~a~^, ~})~}")
               (mapcar (lambda (row) (mapcar render row)) rows))))))

(defun stored-routine-assignment-parts (expression render)
  "Recover ordered target suffixes and values from nested subscript assignments."
  (if (and (consp expression) (member (first expression) '(:array-assign :array-slice-assign)))
      (loop with assignments = nil
            for node = expression then (second node)
            while (and (consp node) (member (first node) '(:array-assign :array-slice-assign)))
            do (let ((suffix
                       (if (eq (first node) :array-assign)
                           (format nil "~{[~a]~}" (mapcar render (third node)))
                           (format nil "~{[~a:~a]~}"
                                   (loop for (lower upper) in (third node)
                                         append (list (if lower (funcall render lower) "")
                                                      (if upper (funcall render upper) "")))))))
                 (push (cons suffix (fourth node))
                       assignments))
            finally (return assignments))
      (list (cons "" expression))))

(defun stored-routine-assignment-sql (assignments render)
  "Render SET fields, emitting each shared subquery once in its original output order."
  (let ((groups (make-hash-table :test #'eq))
        (parts nil))
    (loop for (column . expression) in assignments
          do (loop for (suffix . value) in (stored-routine-assignment-parts expression render)
                   for name = (concatenate 'string column suffix)
                   for assignment-p = (and (consp value) (eq (first value) :assignment))
                   for position = (and assignment-p (getf (cddr value) :set-position))
                   for input = (if assignment-p (second value) value)
                   for index = (and (consp input) (eq (first input) :subplan)
                                    (getf (cddr input) :output-index))
                   do (if index
                          (let* ((descriptor (second input))
                                 (names (or (gethash descriptor groups)
                                            (let ((names (make-array
                                                          (length (getf (sql-subplan-prepared descriptor) :targets))
                                                          :initial-element nil)))
                                              (setf (gethash descriptor groups) names)
                                              (push (list (and position (- position index)) names input) parts)
                                              names))))
                            (setf (aref names index) name))
                          (push (list position name value) parts))))
    (loop for (nil names value) in
                                (stable-sort (nreverse parts) #'<
                                             :key (lambda (part) (or (first part) most-positive-fixnum)))
          collect (if (stringp names)
                      (format nil "~a = ~a" names (funcall render value))
                      (format nil "(~{~a~^, ~}) = ~a" (coerce names 'list)
                              (funcall render value))))))

(defun write-stored-routine-conflict (stream conflict column-name render)
  "Render conflict arbitration and the update arm from their bound attributes."
  (write-string " ON CONFLICT" stream)
  (cond ((getf conflict :constraint)
         (format stream " ON CONSTRAINT ~a"
                 (catalog-display-identifier (getf conflict :constraint))))
        ((getf conflict :inference)
         (format stream "(~{~a~^, ~})"
                 (loop for (key collation class) in (getf conflict :inference)
                       collect (format nil "~a~@[ COLLATE ~a~]~@[ ~a~]"
                                       (if (eq (first key) :col)
                                           (funcall column-name (second key))
                                           (format nil "(~a)" (funcall render key)))
                                       (when collation (sql-collation-display-name collation))
                                       class)))
         (when (getf conflict :arbiter-predicate)
           (format stream " WHERE ~a" (funcall render (getf conflict :arbiter-predicate))))))
  (ecase (getf conflict :action)
    (:nothing (write-string " DO NOTHING" stream))
    (:update
     (format stream " DO UPDATE SET ~{~a~^, ~}"
             (stored-routine-assignment-sql
              (loop for (column . target) in (getf conflict :sets)
                    collect (cons (funcall column-name (pg-column-attnum column))
                                  (getf target :expr)))
              render))
     (when (getf conflict :where-target)
       (format stream " WHERE ~a" (funcall render (getf (getf conflict :where-target) :expr)))))))

(defun stored-dml-source-value-name (index attribute)
  (if attribute
      (format nil "~a~d" attribute index)
      (format nil "row~d" index)))

(defun render-stored-routine-dml-source (source used-slots source-values)
  "Project the joined input by physical slot so mutation expressions can address it."
  (let* ((relations (getf source :relations))
         (width (select-scope-width (getf source :scope)))
         (query (copy-list source))
         (*catalog-routine-parameter-names* nil))
    (setf (getf query :targets)
          (loop for slot from 1 to width
                for relation = (find-if (lambda (item)
                                          (< (getf item :offset) slot
                                             (+ (getf item :offset) (getf item :width) 1)))
                                        relations)
                for column = (and relation
                                  (aref (getf relation :columns)
                                        (- slot (getf relation :offset) 1)))
                collect (list :expr (if (and (gethash slot used-slots) column (not (pg-column-dropped-p column)))
                                        (list :col slot)
                                        (list :const +null+ :type :text)))))
    (setf (getf query :targets)
          (nconc (getf query :targets)
                 (loop for (index . attribute) in source-values
                       for expression = (if attribute
                                            (list :tableoid nil :source-index (1- index))
                                            (list :whole-row nil nil :source-index (1- index)))
                       collect (list :expr expression))))
    (or (render-view-query-body query
                                (append (loop for slot from 1 to width collect (format nil "c~d" slot))
                                        (loop for (index . attribute) in source-values
                                              collect (stored-dml-source-value-name index attribute))))
        (ereport "0A000" "cannot deparse stored DML source"))))

(defun write-stored-routine-returning (stream options returning)
  (when returning
    (format stream "~%   RETURNING ")
    (when options
      (format stream "WITH (~{~a~^, ~}) "
              (loop for key in '(:old :new)
                    for keyword in '("OLD" "NEW")
                    for alias = (getf options key)
                    when alias collect (format nil "~a AS ~a" keyword
                                               (catalog-display-identifier alias)))))
    (format stream "~{~a~^, ~}" returning)))

(defun render-stored-merge-arm (arm column-name render)
  (with-output-to-string (stream)
    (format stream "~%   WHEN ~a"
            (ecase (getf arm :match)
              (:matched "MATCHED")
              (:not-matched-by-source "NOT MATCHED BY SOURCE")
              (:not-matched-by-target "NOT MATCHED")))
    (when (getf arm :condition)
      (format stream " AND ~a" (funcall render (getf arm :condition))))
    (write-string " THEN " stream)
    (ecase (getf arm :action)
      (:nothing (write-string "DO NOTHING" stream))
      (:delete (write-string "DELETE" stream))
      (:update
       (format stream "UPDATE SET ~{~a~^, ~}"
               (stored-routine-assignment-sql
                (loop for (column . expression) in (getf arm :sets)
                      collect (cons (funcall column-name (pg-column-attnum column)) expression))
                render)))
      (:insert
       (write-string "INSERT" stream)
       (if (getf arm :default-values)
           (write-string " DEFAULT VALUES" stream)
           (progn
             (when (getf arm :attnums)
               (format stream " (~{~a~^, ~})" (mapcar column-name (getf arm :attnums))))
             (when (getf arm :overriding)
               (format stream " OVERRIDING ~a VALUE" (symbol-name (getf arm :overriding))))
             (format stream " VALUES (~{~a~^, ~})" (mapcar render (getf arm :values)))))))))

(defun write-stored-routine-dml-tail (stream prepared source source-alias used-source-slots source-values
                                      options column-name render returning-item)
  (let* ((kind (getf prepared :dml-type))
         (merge-p (eq kind :merge))
         (where (when (getf prepared :where) (funcall render (getf prepared :where))))
         (merge-on (when merge-p (funcall render (getf prepared :on))))
         (merge-arms (when merge-p
                       (mapcar (lambda (arm) (render-stored-merge-arm arm column-name render))
                               (getf prepared :arms))))
         (returning (mapcar returning-item (getf prepared :returning))))
    (when source
      (format stream "~%   ~a (~a) AS ~a"
              (if (or merge-p (eq kind :delete)) "USING" "FROM")
              (render-stored-routine-dml-source source used-source-slots (reverse (car source-values)))
              source-alias))
    (when where (format stream "~%   WHERE ~a" where))
    (when merge-p
      (format stream "~%   ON ~a" merge-on)
      (dolist (arm merge-arms) (write-string arm stream)))
    (write-stored-routine-returning stream options returning)))

(defun write-stored-routine-dml-target (stream prepared statement table alias qualifier visible)
  "Write the shared statement prefix and preserve the target's name and alias."
  (when (getf prepared :ctes)
    (let* ((*catalog-routine-parameter-names* nil)
           (prefix (render-view-with-clause (getf prepared :ctes))))
      (unless prefix (ereport "0A000" "cannot deparse stored DML CTEs"))
      (write-string prefix stream)))
  (let* ((kind (getf statement :type))
         (merge-p (eq kind :merge))
         (name (pg-class-name table)))
    (write-string (ecase kind
                    (:insert "INSERT INTO ") (:update "UPDATE ") (:delete "DELETE FROM ")
                    (:merge "MERGE INTO "))
                  stream)
    (when (or (getf statement :only) (and merge-p (getf statement :only-p)))
      (write-string "ONLY " stream))
    (unless (and visible (typep visible 'pg-class) (= (pg-class-oid visible) (pg-class-oid table)))
      (write-string "public." stream))
    (write-string (catalog-display-identifier name) stream)
    (when (and merge-p (getf statement :include-descendants-p)) (write-string " *" stream))
    (unless (equal alias name)
      (format stream " AS ~a" qualifier))))

(defun render-stored-sql-routine-dml (routine statement)
  "Render a stored mutation against current names on the bound target relation."
  (let* ((prepared (analyze-dml-subqueries statement :deparse-p t))
         (table (getf prepared :table))
         (columns (pg-class-columns table))
         (width (length columns))
         (source (getf prepared :dml-source))
         (merge-p (eq (getf statement :type) :merge))
         (used-source-slots (when source (make-hash-table :test #'eql)))
         (source-values (when source (list nil)))
         (options (getf statement :returning-options))
         (old (or (getf options :old) "old"))
         (new (or (getf options :new) "new"))
         (source-count (if source (length (select-scope-relations (getf source :scope))) 0))
         (row-identities (getf prepared :returning-identities))
         (row-images (when row-identities
                       (remove nil (list (when (aref row-identities 1) old)
                                         (when (aref row-identities 2) new)))))
         (name (pg-class-name table))
         (alias (or (getf statement :alias) name))
         (qualifier (catalog-display-identifier alias))
         (source-alias (loop for name = "dml_source" then (concatenate 'string name "_")
                             unless (member name (list alias old new (pg-routine-name routine)) :test #'equal)
                               return name))
         (visible (lookup-sql-relation name))
         (*catalog-routine-parameter-qualifier* (pg-routine-name routine))
         (*catalog-routine-parameter-names*
           (unless (member *catalog-routine-parameter-qualifier* (list alias old new "excluded") :test #'equal)
             (pg-routine-argument-names routine))))
    (labels ((column-name (attnum)
               (unless (<= 1 attnum (length columns))
                 (ereport "0A000" "cannot deparse stored DML column reference"))
               (catalog-display-identifier (pg-column-name (aref columns (1- attnum)))))
             (slot-name (slot)
               (column-name (1+ (mod (1- slot) width))))
             (source-offset (scope)
               (ecase scope ((nil) width) (:conflict (* 2 width)) (:returning (* 3 width))))
             (render-column (slot scope)
               (let ((offset (source-offset scope)))
                 (cond
                   ((<= 1 slot offset)
                    (format nil "~a.~a"
                            (cond ((<= slot width) qualifier)
                                  ((eq scope :conflict) "excluded")
                                  ((<= slot (* 2 width)) (catalog-display-identifier old))
                                  (t (catalog-display-identifier new)))
                            (slot-name slot)))
                   ((and source (< offset slot (+ offset (select-scope-width (getf source :scope)) 1)))
                    (let ((source-slot (- slot offset)))
                      (setf (gethash source-slot used-source-slots) t)
                      (format nil "~a.c~d" source-alias source-slot)))
                   ((and merge-p (eq scope :returning)
                         (= slot (1+ (+ offset (select-scope-width (getf source :scope))))))
                    "MERGE_ACTION()")
                   (t (ereport "0A000" "cannot deparse stored DML column reference")))))
             (render (expression &optional scope)
               (if (eq expression :default)
                   "DEFAULT"
                   (catalog-canonical-expression-sql
                    expression table
                    (lambda (slot) (render-column slot scope))
                    nil
                    (lambda (descriptor)
                      (let ((*catalog-routine-parameter-names* nil))
                        (render-view-sublink descriptor
                                             (lambda (outer) (render outer scope)))))
                    (lambda (index &optional attribute)
                      (let ((image (when (and row-images (eq scope :returning)
                                              (integerp index) (> index source-count))
                                     (nth (- index source-count 1) row-images))))
                        (cond (image
                               (let ((name (catalog-display-identifier image)))
                                 (if attribute (format nil "~a.~a" name attribute) name)))
                              ((eql index 0)
                               (if attribute
                                   (format nil "~a.~a" qualifier attribute)
                                   (format nil "(CASE WHEN TRUE THEN ~a.* END)" qualifier)))
                              ((and (eq scope :conflict) (eql index 1))
                               (if attribute
                                   (format nil "excluded.~a" attribute)
                                   "(CASE WHEN TRUE THEN excluded.* END)"))
                              ((and source (integerp index) (<= 1 index (length (getf source :relations))))
                               (pushnew (cons index attribute) (car source-values) :test #'equal)
                               (format nil "~a.~a" source-alias
                                       (stored-dml-source-value-name index attribute)))
                              (t (ereport "0A000" "cannot deparse stored DML row reference")))))
                    :ordinary-view)))
             (returning-item (target)
               (let* ((expression (getf target :expr))
                      (output-name (getf target :name))
                      (sql (render expression :returning)))
                 (if (and output-name (not (equal output-name "?column?"))
                          (not (and (eq (first expression) :col)
                                    (<= (second expression) (* 3 width))
                                    (equal (catalog-display-identifier output-name)
                                           (slot-name (second expression))))))
                     (format nil "~a AS ~a" sql (catalog-display-identifier output-name))
                     sql))))
      (with-output-to-string (stream)
        (write-stored-routine-dml-target stream prepared statement table alias qualifier visible)
        (case (getf statement :type)
          (:insert
           (write-stored-routine-insert-input stream prepared statement #'column-name #'render)
           (when (getf prepared :conflict)
             (write-stored-routine-conflict
              stream (getf prepared :conflict) #'column-name
              (lambda (expression) (render expression :conflict)))))
          (:update
           (format stream " SET ~{~a~^, ~}"
                   (stored-routine-assignment-sql
                    (loop for (column . expression) in (getf prepared :sets)
                          collect (cons (column-name (pg-column-attnum column)) expression))
                    #'render))))
        (write-stored-routine-dml-tail stream prepared source source-alias used-source-slots source-values
                                       options #'column-name #'render #'returning-item)))))
