;;;; Qualified names and SQL object signatures.

(in-package #:pg)

(defun parse-optionally-qualified-name (p)
  "Return the object name and its optional schema as separate values."
  (let ((first (pident p)))
    (if (match-punct p #\.)
        (values (pident p) first)
        (values first nil))))

(defun parse-relation-reference (p)
  (let ((name (pident p)))
    (if (match-punct p #\.)
        (make-sql-relation-name :schema name :name (pident p))
        name)))

(defun parse-mutation-relation-identifier (p)
  "Reject unsupported dotted literal names before legacy mutation name handling."
  (let ((name (pident p)))
    (when (find #\. name)
      (ereport "0A000" "dotted literal relation identifiers are not supported for mutations"))
    name))

(defun parse-dml-target (p)
  "Keep a schema-qualified DML target in the same form as a FROM relation."
  (let ((name (parse-mutation-relation-identifier p)))
    (if (match-punct p #\.)
        (make-sql-relation-name :schema name :name (parse-mutation-relation-identifier p))
        name)))

(defun parse-public-ddl-relation (p)
  "Keep explicit public qualification through relation lookup."
  (let ((reference (parse-dml-target p)))
    (when (and (sql-relation-name-p reference)
               (not (string= (sql-relation-name-schema reference) "public")))
      (ereport "0A000" "storage DDL in schema ~s is not supported"
               (sql-relation-name-schema reference)))
    reference))

(defun parse-public-ddl-relation-name (p)
  "Normalize a supported public name for a catalog keyed by base name."
  (let ((reference (parse-public-ddl-relation p)))
    (values (sql-relation-base-name reference)
            (when (sql-relation-name-p reference) (sql-relation-name-schema reference)))))

(defun parse-ident-list (p)
  (loop collect (pident p) while (match-punct p #\,)))

(defun parse-reg-routine-name (parser)
  "Read the dotted identifiers of a routine identity."
  (loop collect (pident parser) while (match-punct parser #\.)))

(defun require-current-database-reference (parts)
  (unless (equal (first parts) (backend-database *backend*))
    (ereport "0A000" "cross-database references are not implemented: ~{~a~^.~}" parts)))

(defun sql-reg-routine-name (parts)
  "Resolve a routine identity's optional database and explicit schema."
  (case (length parts)
    (1 (values (first parts) (effective-sql-search-path)))
    (2 (values (second parts) (list (first parts))))
    (3
     (require-current-database-reference parts)
     (values (third parts) (list (second parts))))
    (otherwise
     (ereport "42601" "improper qualified name (too many dotted names): ~{~a~^.~}" parts))))

(defun parse-qualified-function-tail (parser database schema)
  "Normalize the name after two qualifiers, leaving the opening parenthesis."
  (let* ((quoted (token-quoted-p (pcur parser)))
         (parts (list* database schema (parse-reg-routine-name parser))))
    (unless (punct-p parser #\() (syntax-error parser "expected a function call"))
    (multiple-value-bind (name schemas) (sql-reg-routine-name parts)
      (values name (first schemas) quoted))))

(defun parse-routine-ddl-name (parser)
  "Preserve an explicit schema in a routine DDL target."
  (let ((parts (parse-reg-routine-name parser)))
    (values (if (rest parts)
                (multiple-value-bind (name schemas) (sql-reg-routine-name parts)
                  (make-sql-relation-name :schema (first schemas) :name name))
                (first parts))
            parts)))

(defun parse-view-name (p)
  (let ((name (pident p)))
    (if (match-punct p #\.)
        (make-sql-relation-name :schema name :name (pident p))
        name)))

(defun read-plpgsql-identifier (p)
  ;; pl_reserved_kwlist.h lists the reserved words that require quoting in procedural names.
  (when (and (eq (pkind p) :ident) (not (token-quoted-p (pcur p)))
             (member (pval p) '("all" "begin" "by" "case" "declare" "else" "end"
                                "for" "foreach" "from" "if" "in" "into" "loop"
                                "not" "null" "or" "then" "to" "using" "when" "while")
                     :test #'string=))
    (syntax-error p))
  (pident p))

(defvar *plpgsql-source* nil
  "Source text for distinguishing numbered procedural targets from SQL parameters.")

(defun parse-plpgsql-target (p)
  (if (eq (pkind p) :parameter)
      (let ((start (token-pos (pnext p))))
        ;; A procedural target uses its spelling, while SQL parameters use a number.
        (multiple-value-bind (number end) (scan-sql-parameter *plpgsql-source* start)
          (declare (ignore number))
          (subseq *plpgsql-source* start end)))
      (let ((name (read-plpgsql-identifier p)))
        (if (match-punct p #\.) (cons name (read-plpgsql-identifier p)) name))))

(defun parse-plpgsql-target-list (p)
  (loop collect (parse-plpgsql-target p) while (match-punct p #\,)))

(defun plpgsql-qualified-target-p (p)
  "Recognize a dotted target before interpreting a contextual keyword."
  (and (eq (pkind p) :ident)
       (let ((dot (pcur p 1))
             (name (pcur p 2)))
         (and dot (eq (token-kind dot) :punct) (string= (token-value dot) ".")
              name (eq (token-kind name) :ident)))))

(defun match-plpgsql-into-strict (p)
  (and (kw-p p "strict")
       (not (plpgsql-qualified-target-p p))
       (match-kw p "strict")))
