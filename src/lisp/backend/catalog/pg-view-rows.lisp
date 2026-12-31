;;;; Stored views, rewrite rules and SQL definitions.

(in-package #:pg)

(defun sql-rewrite-rows ()
  "Project the implicit SELECT rule of each visible stored view.
The read-only rule OID is the view OID within this catalog."
  (with-write-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (when (pg-class-view-definition table)
           (let ((oid (pg-class-oid table)))
             (push (vector oid "_RETURN" oid (char-code #\1) (char-code #\O) t) rows))))
       (current-database) :table)
      rows)))

(defun sql-get-rule-definition (oid &optional pretty)
  "Deparse the implicit SELECT rule of the corresponding stored view."
  (declare (ignore pretty))
  (with-write-lock
    (let ((view (find-table-by-oid oid)))
      (if (and view (pg-class-view-definition view))
          (format nil "CREATE RULE \"_RETURN\" AS ON SELECT TO public.~a DO INSTEAD ~a;"
                  (catalog-display-identifier (pg-class-name view))
                  (string-right-trim '(#\; #\Space #\Newline #\Tab)
                                     (view-definition-display-sql view)))
          +null+))))

(defun sql-view-rows ()
  "Snapshot public view metadata using the session's transaction-private catalog."
  (with-write-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name relation)
         (let ((definition (pg-class-view-definition relation)))
           (when definition
             (push (vector "public" name (pg-view-definition-owner definition)
                           (view-definition-display-sql relation :ordinary-view))
                   rows))))
       (current-database) :table)
      (sort rows #'string< :key (lambda (row) (aref row 1))))))

(defun sql-get-view-definition (identity &optional pretty-or-width)
  "Return a view definition by OID or SQL relation name in the current catalog."
  (with-write-lock-if-needed
    (let* ((relation (etypecase identity
                       (integer (find-table-by-oid identity))
                       (string (sql-relation-or-error (parse-view-reference-text identity)))))
           (definition (and relation (pg-class-view-definition relation))))
      (or (and definition (view-definition-display-sql relation (or pretty-or-width :ordinary-view))) +null+))))
