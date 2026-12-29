;;;; gram.lisp -- recursive-descent parser for the MVP SQL subset.

(in-package #:pg)

;; Scanner tokens retain a zero-based source character position, converted to
;; one-based diagnostics by SYNTAX-ERROR.  Their quoted flag prevents quoted
;; identifiers from matching keywords; numeric token values preserve spelling.

;; TOKENS is the scanner's vector, terminated by an :EOF token.  POS is a
;; zero-based cursor into that vector.  Parser routines normally leave it at
;; the next unconsumed token; advancing beyond :EOF makes PCUR return NIL,
;; which PKIND, PVAL, and SYNTAX-ERROR do not accept.
(defstruct (sql-parser (:constructor make-sql-parser
                           (&key tokens source source-fields (pos 0))))
  (tokens #() :type simple-vector :read-only t)
  (pos 0)
  source
  ;; Optional collector for literal nodes in short simple-query messages.
  source-fields
  ;; OVERLAPS requires a raw row, so grouping must not erase its origin.
  last-row-start)

(defconstant +max-routine-input-arguments+ 100
  "Maximum number of input arguments in a PostgreSQL routine signature.")

(defvar *parse-type-modifiers-p* nil
  "Preserve unary plus when parsing type modifier expressions.")

(defun pcur (p &optional (ahead 0))
  "Return the current token or look ahead AHEAD tokens. Return NIL past EOF.
A borrowed vector has only NIL slots after the EOF token."
  (declare (type sql-parser p))
  (let ((tokens (sql-parser-tokens p))
        (position (+ (sql-parser-pos p) ahead)))
    (when (< position (length tokens))
      (svref tokens position))))

(defun pnext (p)
  "Return the current token and advance the parser."
  (declare (type sql-parser p))
  (prog1 (pcur p) (incf (sql-parser-pos p))))

(defun pkind (p)
  (declare (type sql-parser p))
  (token-kind (pcur p)))

(defun pval (p)
  (declare (type sql-parser p))
  (token-value (pcur p)))

(defun at-eof-p (p)
  (declare (type sql-parser p))
  (eq (pkind p) :eof))

(defun syntax-error (p &optional message)
  (let ((tok (pcur p)))
    (ereport "42601"
             (or message
                 (if (eq (token-kind tok) :eof)
                     "syntax error at end of input"
                     (format nil "syntax error at or near \"~a\""
                             (token-value tok))))
             :position (1+ (token-pos tok)))))

(defun punctuation-string (ch)
  "Reuse the scanner's punctuation strings for frequent delimiter tests."
  (or (and (characterp ch) (sql-punctuation ch)) (string ch)))

(defmacro define-token-matchers (kind predicate matcher expecter value
                                 &key normalize)
  "Define PREDICATE, MATCHER, and EXPECTER for one parser token kind."
  `(progn
     (defun ,predicate (p ,value)
       (let ((token (pcur p)))
         (and (eq (token-kind token) ,kind)
              ,@(when (eq kind :ident) '((not (token-quoted-p token))))
              (string= (token-value token)
                       ,(if normalize `(,normalize ,value) value)))))
     (defun ,matcher (p ,value)
       (when (,predicate p ,value)
         (pnext p)
         t))
     (defun ,expecter (p ,value)
       (unless (,matcher p ,value)
         (syntax-error p (format nil "expected \"~a\"" ,value)))
       t)))

(define-token-matchers :ident kw-p match-kw expect-kw keyword)
(define-token-matchers :punct punct-p match-punct expect-punct ch
  :normalize punctuation-string)
(define-token-matchers :op op-p match-op expect-op op)

(declaim (ftype function parse-apply-logical-event))

(defmacro with-parens ((parser &key opening-consumed) &body body)
  "Evaluate BODY between required parentheses and return all its values."
  (let ((parser-value (gensym "PARSER-")))
    `(let ((,parser-value ,parser))
       ,@(unless opening-consumed
           `((expect-punct ,parser-value #\()) )
       (multiple-value-prog1
           (progn ,@body)
         (expect-punct ,parser-value #\))))))

(defun pident (p)
  (if (eq (pkind p) :ident)
      (token-value (pnext p))
      (syntax-error p "expected identifier")))

(defun parse-integer-literal (p)
  (when (eq (pkind p) :numeric) (ereport "0A000" "decimal numeric literals are not supported"))
  (if (eq (pkind p) :integer)
      (token-value (pnext p))
      (syntax-error p "expected integer literal")))

(defun parse-signed-row-count-literal (p)
  "Read a signed row-count literal without consuming postfix operators."
  (let ((negative-p (match-op p "-")))
    (unless negative-p (match-op p "+"))
    (unless (member (pkind p) '(:integer :numeric))
      (syntax-error p "expected numeric row count"))
    (let ((literal (parse-primary p)))
      (if negative-p (list :unary "-" literal) literal))))

(defun parse-string-literal (p)
  (if (eq (pkind p) :string)
      (token-value (pnext p))
      (syntax-error p "expected string literal")))

(defun parse-signed-integer-literal (p)
  (let ((negative-p (match-op p "-")))
    (* (if negative-p -1 1) (parse-integer-literal p))))

(defun clause-keyword-p (word)
  (member word
          '("with" "from" "into" "where" "order" "limit" "group" "having" "union"
            "intersect" "except" "offset" "fetch" "for" "join" "inner"
            "left" "right" "full" "outer" "cross" "on" "using"
            "natural" "asc" "desc" "window" "lateral" "returning" "conflict"
            "and" "or" "when" "then" "else" "end")
          :test #'string=))

;;; ---- statements ----

(defvar *statement-structural-tokens* nil
  "When collecting representative SQL, holds tokens whose values are part of SQL syntax.")

(defun normalized-statement-text (tokens count structural-tokens &optional (start 0))
  "Render bounded representative SQL from scanner tokens, with literal values removed."
  (let ((parameter 0)
        (length-bound 0))
    (loop for i from start below (+ start count) for token = (svref tokens i)
          for kind = (token-kind token)
          for value = (token-value token)
          do (when (eq kind :parameter) (setf parameter (max parameter value)))
             (incf length-bound
                   (cond ((member kind '(:ident :op :punct))
                          (+ 3 (* 2 (length value))))
                         ((and (stringp value) (member token structural-tokens :test #'eq))
                          (1+ (length value)))
                         (t 16)))
             (when (> length-bound 4096) (return-from normalized-statement-text nil)))
    (flet ((write-parameter (index stream)
             (write-char #\$ stream)
             (if (<= 0 index 9)
                 (write-char (code-char (+ (char-code #\0) index)) stream)
                 (format stream "~d" index))))
      (declare (inline write-parameter))
      (with-output-to-string (stream)
        (loop for i from start below (+ start count) for token = (svref tokens i) for position from 0
              for kind = (token-kind token)
              for value = (token-value token)
              do (unless (zerop position) (write-char #\Space stream))
                 (cond ((member token structural-tokens :test #'eq)
                        (format stream "~a" value))
                       ((or (member kind '(:integer :numeric :string :bit-string))
                            (and (eq kind :ident) (not (token-quoted-p token))
                                 (member value '("null" "true" "false") :test #'string=)))
                        (write-parameter (incf parameter) stream))
                       ((eq kind :parameter) (write-parameter value stream))
                       ((and (eq kind :ident) (token-quoted-p token))
                        (write-char #\" stream)
                        (loop for character across value
                              do (when (char= character #\") (write-char #\" stream))
                                 (write-char character stream))
                        (write-char #\" stream))
                       ((member kind '(:ident :op :punct)) (write-string value stream))
                       (t (return-from normalized-statement-text nil))))))))

(defun decimal-source-span-p (sql start end)
  "Recognize only plain decimal digits, without separators or radix prefixes."
  (loop for i from start below end always (sql-number-digit-p (char sql i) 10)))

(defvar *simple-query-parses* nil
  "Connection-local, length-indexed raw syntax templates for simple queries.")

(defstruct query-source-field start end activity-p)

(defun parse-statements (sql &key collect-statement-text-p collect-activity-text-p tokens return-query-p source-fields)
  "Parse SQL from scratch. Optional TOKENS are read-only scanner output for SQL."
  (let* ((tokens (or tokens (tokenize sql)))
         (p (make-sql-parser :tokens tokens :source sql :source-fields source-fields))
         (stmts '()))
    (loop
      (loop while (match-punct p #\;))
      (when (at-eof-p p)
        (return (nreverse stmts)))
      (let* ((start (sql-parser-pos p))
             (*statement-structural-tokens* (when collect-statement-text-p '(nil)))
             (statement (parse-statement p return-query-p)))
        (when (eq (getf statement :type) :create-view)
          (let ((from (token-pos (svref tokens (getf statement :view-query-start))))
                (through (token-pos (svref tokens (sql-parser-pos p)))))
            (remf statement :view-query-start)
            (setf (getf statement :source)
                  (string-right-trim '(#\Space #\Tab #\Newline #\Return)
                                     (subseq sql from through)))))
        (when (and collect-statement-text-p
                   (member (getf statement :type) '(:select :insert :update :delete :merge)))
          (let ((count (- (sql-parser-pos p) start))
                (structural-tokens *statement-structural-tokens*))
            (setf (getf statement :normalized-statement-text)
                  ;; Keep scanner tokens only for short simple-query messages.
                  (if (and (eq collect-statement-text-p :defer) (<= (length sql) 4096))
                      (lambda () (normalized-statement-text tokens count structural-tokens start))
                      (normalized-statement-text tokens count structural-tokens start)))))
        (when collect-activity-text-p
          (let ((following (sql-parser-pos p)))
            (when (or stmts
                      (loop for i from following below (length tokens) for token = (svref tokens i)
                            while (and (eq (token-kind token) :punct)
                                       (string= (token-value token) ";"))
                            finally (return (and token (not (eq (token-kind token) :eof))))))
              (let* ((from (token-pos (svref tokens start)))
                     (through (min (+ from 1024) (token-pos (svref tokens following)))))
                (let ((text (string-right-trim '(#\Space #\Tab #\Newline #\Return)
                                               (subseq sql from through))))
                  (setf (getf statement :activity-statement-text) text)
                  (when source-fields
                    (push (cons text from) (car source-fields))))))))
        (push statement stmts))
      (cond
        ((match-punct p #\;))
        ((at-eof-p p)
         (return (nreverse stmts)))
        (t
         (syntax-error p "expected \";\" or end of input"))))))

(defun prepare-query-syntax (sql statements fields)
  "Replace only surviving integer nodes from PARSE-PRIMARY. Integers
consumed or rewritten by the grammar stay fixed. Use only ASCII decimal
digits of the same width so token boundaries and source positions hold."
  (when (and (<= (length fields) 16)
             (every (lambda (stmt) (member (getf stmt :type) '(:select :update :delete :begin :commit :rollback)))
                    statements))
    (let ((digits nil))
      (labels ((freeze (node)
                 (let ((start (cdr (assoc node fields :test #'eq))))
                   (cond ((and start (stringp node))
                          (make-query-source-field :start start :end (+ start (length node)) :activity-p t))
                         (start
                          (let ((end (nth-value 2 (scan-sql-number sql start))))
                            (unless (decimal-source-span-p sql start end)
                              (return-from prepare-query-syntax nil))
                            (let ((field (make-query-source-field :start start :end end)))
                              (push field digits)
                              field)))
                         ((consp node) (cons (freeze (car node)) (freeze (cdr node))))
                         (t node)))))
        (let ((tree (freeze statements)))
          (when digits
            (list (copy-seq sql) tree (sort digits #'< :key #'query-source-field-start) #'parse-statements)))))))

(defun match-query-syntax (sql template)
  "Copy the parse tree for each execution. Rebuild activity text from
this message and leave integer type selection to normal analysis."
  (destructuring-bind (previous tree digits parser) template
    (unless (and (eq parser #'parse-statements) (= (length sql) (length previous)))
      (return-from match-query-syntax nil))
    (let ((pos 0))
      (dolist (field digits)
        (let ((start (query-source-field-start field)) (end (query-source-field-end field)))
          (unless (and (<= pos start)
                       (string= sql previous :start1 pos :start2 pos :end1 start :end2 start)
                       (decimal-source-span-p sql start end))
            (return-from match-query-syntax nil))
          (setf pos end)))
      (when (string= sql previous :start1 pos :start2 pos)
        (labels ((restore (node)
                   (cond ((consp node) (cons (restore (car node)) (restore (cdr node))))
                         ((query-source-field-p node)
                          (let ((start (query-source-field-start node)) (end (query-source-field-end node)))
                            (if (query-source-field-activity-p node)
                                (subseq sql start end)
                                (list :const (parse-integer sql :start start :end end)))))
                         (t node))))
          (restore tree))))))

(defvar *simple-query-token-buffer* nil
  "One cleared scanner vector per frontend, bounded to 64 KiB of slots on 64-bit hosts.")

(defun parse-uncached-simple-message (sql)
  "Borrow token storage only for untracked messages outside syntax reuse.
Detach it before scanning so nested parses and errors cannot reuse live data.
A single INSERT also returns its private VALUES list for one-shot analysis."
  (multiple-value-bind (tokens used)
      (tokenize sql (shiftf *simple-query-token-buffer* nil))
    (let ((statements (parse-statements sql :tokens tokens :collect-activity-text-p t)))
      (when (<= 128 (length tokens) 8192)
        (setf *simple-query-token-buffer* (fill tokens nil :end used)))
      (values statements
              (when (and (null (rest statements)) (eq (getf (first statements) :type) :insert))
                (getf (first statements) :rows))))))

(defun parse-simple-message (sql)
  "Use bounded syntax reuse only for ordinary, short, untracked SQL.
Exclude strings, parameters, casts and nested syntax with their own
source text or type resolution. A miss always uses the normal grammar."
  (when (and *simple-query-parses* (> (length sql) 256))
    (return-from parse-simple-message (parse-uncached-simple-message sql)))
  (let* ((cache *simple-query-parses*)
         (slot (and cache (mod (length sql) (length cache))))
         (old (and cache (svref cache slot))))
    (or (and old (match-query-syntax sql old))
        (let* ((tokens (tokenize sql))
               (fields
                 (when (and cache (find :integer tokens :key #'token-kind)
                            (every (lambda (token)
                                     (case (token-kind token)
                                       ((:ident :integer :eof) t)
                                       (:punct (member (token-value token) '(";" ",") :test #'equal))
                                       (:op (member (token-value token) '("=" "+" "-" "*" "<" ">" "<=" ">=")
                                                    :test #'equal))))
                                   tokens))
                   (list nil)))
               (statements (parse-statements sql :tokens tokens :collect-activity-text-p t :source-fields fields)))
          (when fields
            (setf (svref cache slot) (prepare-query-syntax sql statements (car fields))))
          statements))))

(defun parse-do (p)
  "Collect DO options while leaving the inline source opaque until execution."
  (let ((options nil))
    (loop
      (cond
        ((eq (pkind p) :string)
         (push (cons :source (parse-string-literal p)) options))
        ((match-kw p "language")
         (push (cons :language (if (eq (pkind p) :string)
                                   (parse-string-literal p)
                                   (pident p)))
               options))
        (t (return))))
    (unless options (syntax-error p "expected inline code or LANGUAGE"))
    (list :type :do :options (nreverse options))))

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

(defun parse-do-statements (p terminators)
  (loop until (and (some (lambda (keyword) (kw-p p keyword)) terminators)
                   (not (plpgsql-qualified-target-p p)))
        collect (prog1 (parse-do-procedural-statement p)
                  (expect-punct p #\;))))

(defun match-plpgsql-assignment (p)
  (or (match-op p ":=") (match-op p "=")))

(defun parse-collation-name (p)
  (let ((first (pident p)))
    (if (match-punct p #\.)
        (values (pident p) first)
        (values first nil))))

(defun named-row-syntax-p (type)
  (and (consp type) (eq (first type) :named-row)))

(defun parse-do-declarations (p)
  (when (match-kw p "declare")
    (loop until (kw-p p "begin")
          collect
          (let* ((variable (pident p))
                 (constant-p (match-kw p "constant")))
            (multiple-value-bind (type typmod) (parse-cast-type p t)
              (let* ((collation
                       (when (match-kw p "collate")
                         (multiple-value-bind (name schema) (parse-collation-name p)
                           (let ((oid (resolve-sql-collation name schema)))
                             (when (zerop (sql-type-collation-oid type))
                               (ereport "42804" "collations are not supported by type ~a"
                                        (sql-type-display-name type)))
                             oid))))
                     (default (when (or (match-kw p "default")
                                        (match-plpgsql-assignment p))
                                (parse-expr p))))
                (expect-punct p #\;)
                (cond (constant-p (list variable type typmod default collation t))
                      (collation (list variable type typmod default collation))
                      (t (list variable type typmod default)))))))))

(defun parse-do-if-branch (p)
  (let ((condition (parse-expr p)))
    (expect-kw p "then")
    (list :type :do-if :condition condition
          :then (parse-do-statements p '("elsif" "else" "end"))
          :else (cond ((match-kw p "elsif") (list (parse-do-if-branch p)))
                      ((match-kw p "else") (parse-do-statements p '("end")))))))

(defun parse-do-if (p)
  (prog1 (parse-do-if-branch p)
    (expect-kw p "end")
    (expect-kw p "if")))

(defparameter *plpgsql-condition-sqlstates*
  '(("division_by_zero" . "22012") ("data_exception" . "22000")
    ("invalid_text_representation" . "22P02") ("numeric_value_out_of_range" . "22003")
    ("null_value_not_allowed" . "22004")
    ("integrity_constraint_violation" . "23000") ("unique_violation" . "23505")
    ("foreign_key_violation" . "23503") ("not_null_violation" . "23502")
    ("check_violation" . "23514") ("raise_exception" . "P0001")
    ("no_data_found" . "P0002") ("too_many_rows" . "P0003")
    ("assert_failure" . "P0004") ("query_canceled" . "57014")
    ("undefined_table" . "42P01") ("undefined_column" . "42703")))

(defun plpgsql-sqlstate-code-p (state)
  (and (= 5 (length state))
       (every (lambda (character)
                (or (char<= #\0 character #\9) (char<= #\A character #\Z)))
              state)))

(defun parse-plpgsql-sqlstate (p)
  (let ((state (parse-string-literal p)))
    (unless (and (plpgsql-sqlstate-code-p state)
                 (not (string= state "00000")))
      (ereport "42601" "invalid SQLSTATE code ~s" state))
    state))

(defun parse-plpgsql-exception-condition (p)
  (cond ((match-kw p "others") :others)
        ((match-kw p "sqlstate") (parse-plpgsql-sqlstate p))
        (t (let ((name (pident p)))
             (or (cdr (assoc name *plpgsql-condition-sqlstates* :test #'string=))
                 (ereport "42704" "unrecognized exception condition ~s" name))))))

(defun parse-plpgsql-exception-handlers (p)
  (when (match-kw p "exception")
    (loop do (expect-kw p "when")
          collect (let ((conditions (loop collect (parse-plpgsql-exception-condition p)
                                          while (match-kw p "or"))))
                    (expect-kw p "then")
                    (list conditions (parse-do-statements p '("when" "end"))))
          while (kw-p p "when"))))

(defun read-plpgsql-identifier (p)
  ;; pl_reserved_kwlist.h lists the reserved words that require quoting in procedural names.
  (when (and (eq (pkind p) :ident) (not (token-quoted-p (pcur p)))
             (member (pval p) '("all" "begin" "by" "case" "declare" "else" "end"
                                "for" "foreach" "from" "if" "in" "into" "loop"
                                "not" "null" "or" "then" "to" "using" "when" "while")
                     :test #'string=))
    (syntax-error p))
  (pident p))

(defun parse-plpgsql-label (p)
  (when (match-op p "<<")
    (prog1 (read-plpgsql-identifier p)
      (unless (match-op p ">>") (syntax-error p "expected >> after label")))))

(defun check-plpgsql-end-label (p label)
  (when (eq (pkind p) :ident)
    (let ((end-label (read-plpgsql-identifier p)))
      (unless label
        (ereport "42601" "end label ~s specified for unlabeled block" end-label))
      (unless (string= label end-label)
        (ereport "42601" "end label ~s differs from block's label ~s" end-label label)))))

(defun parse-do-block (p &optional label)
  "Parse a BEGIN/END block of supported procedural statements."
  (let ((declarations (parse-do-declarations p)))
    (expect-kw p "begin")
    (let* ((statements (parse-do-statements p '("exception" "end")))
           (handlers (parse-plpgsql-exception-handlers p)))
      (expect-kw p "end")
      (check-plpgsql-end-label p label)
      (list :type :do-block :label label :declarations declarations :statements statements :handlers handlers))))

(defun language-acl-clause-p (p)
  "Recognize the LANGUAGE object clause before the grantee list."
  (loop for offset from 0
        for token = (pcur p offset)
        while (and token (or (eq (token-kind token) :ident)
                             (and (eq (token-kind token) :punct) (eql (token-value token) #\,))))
        when (parser-keyword-at-p p "on" offset)
          return (parser-keyword-at-p p "language" (1+ offset))
        when (or (parser-keyword-at-p p "to" offset) (parser-keyword-at-p p "from" offset))
          return nil))

(defun parse-sql-role-specifier (p)
  "Read a role name or a keyword for the current or session identity."
  (cond ((or (match-kw p "current_role") (match-kw p "current_user")) :current-role)
        ((match-kw p "session_user") :session-role)
        (t (pident p))))

(defun parse-language-acl-change (p revoke-p)
  "Parse a language privilege list and preserve the PUBLIC grantee marker."
  (let* ((grant-option-p (when (and revoke-p (match-kw p "grant"))
                           (expect-kw p "option")
                           (expect-kw p "for")
                           t))
         (privileges (if (match-kw p "all")
                         (progn (match-kw p "privileges") '("usage"))
                         (loop collect (pident p) while (match-punct p #\,)))))
    (expect-kw p "on")
    (expect-kw p "language")
    (let ((languages (loop collect (pident p) while (match-punct p #\,))))
      (expect-kw p (if revoke-p "from" "to"))
      (let ((grantees (loop collect (if (match-kw p "public") :public (parse-sql-role-specifier p))
                            while (match-punct p #\,))))
        (when (and (not revoke-p) (match-kw p "with"))
          (expect-kw p "grant")
          (expect-kw p "option")
          (setf grant-option-p t))
        (let* ((grantor (when (match-kw p "granted")
                          (expect-kw p "by")
                          (parse-sql-role-specifier p)))
               (cascade-p (when revoke-p
                            (or (match-kw p "cascade")
                                (progn (match-kw p "restrict") nil)))))
          (list :type :language-acl :revoke-p revoke-p :grant-option-p grant-option-p
                :grantor grantor :cascade-p cascade-p
                :privileges privileges :languages languages :grantees grantees))))))

(defun parse-rewind-function-grant (p)
  (expect-kw p "execute")
  (expect-kw p "on")
  (expect-kw p "function")
  (unless (string= (pident p) "pg_catalog")
    (ereport "0A000" "only pg_catalog rewind function grants are supported"))
  (expect-punct p #\.)
  (let* ((function (pident p))
         (types (with-parens (p)
                  (loop collect (pident p) while (match-punct p #\,))))
         (grant (car (rassoc (cons function types) *rewind-function-grant-signatures* :test #'equal))))
    (unless grant
      (ereport "42883" "unsupported rewind function signature"))
    (expect-kw p "to")
    (list :type :grant-role-function :name (pident p)
          :options (list (cons :grant-function grant)))))

(defun parse-membership-option-name (p)
  (cond ((match-kw p "admin") :admin)
        ((match-kw p "inherit") :inherit)
        ((match-kw p "set") :set)
        (t (syntax-error p "expected ADMIN, INHERIT, or SET"))))

(defun parse-membership-options (p)
  (when (match-kw p "with")
    (loop for option = (parse-membership-option-name p)
          for value = (cond ((or (match-kw p "option") (match-kw p "true")) t)
                            ((match-kw p "false") nil)
                            (t (syntax-error p "expected OPTION, TRUE, or FALSE")))
          append (list option value)
          while (match-punct p #\,))))

(defun parse-role-membership-change (p revoke-p)
  (let* ((removed-option (when (and revoke-p (parser-keyword-at-p p "option" 1))
                           (prog1 (parse-membership-option-name p)
                             (expect-kw p "option")
                             (expect-kw p "for"))))
         (roles (loop collect (pident p) while (match-punct p #\,))))
    (expect-kw p (if revoke-p "from" "to"))
    (let* ((members (loop collect (pident p) while (match-punct p #\,)))
           (options (if revoke-p
                        (when removed-option (list removed-option nil))
                        (parse-membership-options p))))
      ;; Only bootstrap-granted memberships exist, so there are no dependent grants.
      (when revoke-p (or (match-kw p "cascade") (match-kw p "restrict")))
      (list :type (if revoke-p :revoke-role-membership :grant-role-membership)
            :roles roles :members members :options options))))

(defun check-plpgsql-raise-parameters (format-text arguments)
  "Reject a mismatched RAISE argument list before the block can execute."
  (let ((expected
          (loop for index from 0 below (length format-text)
                when (char= (char format-text index) #\%)
                  if (and (< (1+ index) (length format-text))
                          (char= (char format-text (1+ index)) #\%))
                    do (incf index)
                else count t))
        (actual (length arguments)))
    (cond ((< actual expected) (ereport "42601" "too few parameters specified for RAISE"))
          ((> actual expected) (ereport "42601" "too many parameters specified for RAISE")))))

(defun parse-do-raise (p)
  (when (punct-p p #\;)
    (return-from parse-do-raise (list :type :do-reraise)))
  (let* ((severity (cond ((match-kw p "info") "INFO")
                         ((match-kw p "notice") "NOTICE")
                         ((match-kw p "warning") "WARNING")
                         (t (match-kw p "exception") nil)))
         (ast
           (cond
             ((eq (pkind p) :string)
              (list :type :do-raise :format (parse-string-literal p)
                    :arguments (loop while (match-punct p #\,) collect (parse-expr p))))
             ((kw-p p "using") (list :type :do-raise))
             (t
              (let* ((explicit-p (match-kw p "sqlstate"))
                     (name (unless explicit-p (pident p)))
                     (state (if explicit-p (parse-plpgsql-sqlstate p)
                                (or (cdr (assoc name *plpgsql-condition-sqlstates* :test #'string=))
                                    (ereport "42704" "unrecognized exception condition ~s" name)))))
                (list :type :do-raise :state state :condition-name name))))))
    (when severity (setf (getf ast :severity) severity))
    (when (match-kw p "using")
      (setf (getf ast :options)
            (loop for option = (cond ((match-kw p "errcode") :errcode)
                                     ((match-kw p "message") :message)
                                     ((match-kw p "detail") :detail)
                                     ((match-kw p "hint") :hint)
                                     (t (ereport "0A000" "unsupported RAISE option")))
                  do (unless (match-plpgsql-assignment p)
                       (syntax-error p "expected \"=\""))
                  collect (cons option (parse-expr p))
                  while (match-punct p #\,))))
    (when (getf ast :format)
      (check-plpgsql-raise-parameters (getf ast :format) (getf ast :arguments)))
    ast))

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

(defun parse-do-assignment (p)
  (let ((name (parse-plpgsql-target p)))
    (unless (match-plpgsql-assignment p)
      (ereport "0A000" "unsupported statement in PL/pgSQL block: ~a" name))
    (list :type :do-assign :name name :expression (parse-expr p))))

(defun parse-do-select-into (p)
  (let* ((core (parse-select-core p t))
         (into (getf core :plpgsql-into)))
    (unless into (ereport "42601" "query has no destination for result data"))
    (remf core :plpgsql-into)
    (list :type :do-select-into :query (parse-select-tail p core)
          :strict (car into) :names (cdr into))))

(defun parse-do-loop-body (p label)
  (expect-kw p "loop")
  (let ((statements (parse-do-statements p '("end"))))
    (expect-kw p "end")
    (expect-kw p "loop")
    (check-plpgsql-end-label p label)
    statements))

(defun parse-do-integer-for (p label)
  (let ((name (pident p)))
    (expect-kw p "in")
    (let* ((reverse-p (match-kw p "reverse"))
           (start (parse-expr p)))
      (unless (eq (pkind p) :dot-dot)
        (syntax-error p "expected .. in integer FOR loop"))
      (pnext p)
      (let* ((end (parse-expr p))
             (step (when (match-kw p "by") (parse-expr p))))
        (list :type :do-integer-for :label label :name name :reverse reverse-p
              :start start :end end :step step :statements (parse-do-loop-body p label))))))

(defun parse-do-loop (p condition label)
  (list :type :do-loop :label label :condition condition :statements (parse-do-loop-body p label)))

(defun parse-do-execute (p)
  (let ((query (parse-expr p)) (into nil) (using nil) (strict-p nil))
    (loop
      (cond
        ((match-kw p "into")
         (when into (syntax-error p "INTO specified more than once"))
         (setf strict-p (match-plpgsql-into-strict p) into (parse-plpgsql-target-list p)))
        ((match-kw p "using")
         (when using (syntax-error p "USING specified more than once"))
         (setf using (parse-expr-list p)))
        (t (return))))
    (list :type :do-execute :expression query :names into :strict strict-p :using using)))

(defun parse-plpgsql-diagnostics (p)
  (let ((stacked (match-kw p "stacked")))
    (unless stacked (match-kw p "current"))
    (expect-kw p "diagnostics")
    (list :type (if stacked :do-stacked-diagnostics :do-current-diagnostics)
          :assignments
          (loop collect
                (let ((name (parse-plpgsql-target p)))
                  (unless (match-plpgsql-assignment p) (syntax-error p "expected ="))
                  (let ((item (pident p)))
                    (cond
                      ((member item '("row_count" "pg_routine_oid") :test #'equal)
                       (when stacked
                         (ereport "42601" "diagnostics item ~a is not allowed in GET STACKED DIAGNOSTICS"
                                  (string-upcase item))))
                      ((member item '("message_text" "returned_sqlstate" "pg_exception_detail"
                                      "pg_exception_hint") :test #'equal)
                       (unless stacked
                         (ereport "42601" "diagnostics item ~a is not allowed in GET CURRENT DIAGNOSTICS"
                                  (string-upcase item))))
                      (t (ereport "0A000" "unsupported diagnostics item ~a" item)))
                    (list name item)))
                while (match-punct p #\,)))))

(defun parse-do-dml (p statement)
  "Attach procedural INTO targets after a DML RETURNING list."
  (let* ((into-p (and (getf statement :returning) (match-kw p "into")))
         (strict-p (and into-p (match-plpgsql-into-strict p)))
         (names (when into-p (parse-plpgsql-target-list p))))
    (list :type :do-dml :statement statement :strict strict-p :names names)))

(defun parse-plpgsql-exit (p type)
  (list :type type
        :label (when (and (eq (pkind p) :ident) (not (kw-p p "when")))
                 (read-plpgsql-identifier p))
        :condition (when (match-kw p "when") (parse-expr p))))

(defun parse-do-return-query (p)
  (if (match-kw p "execute")
      (let ((execute (parse-do-execute p)))
        (when (getf execute :names)
          (syntax-error p "INTO is not allowed in RETURN QUERY"))
        (setf (getf execute :type) :do-return-query)
        execute)
      (let ((query (parse-statement p t)))
        (unless (member (getf query :type) '(:select :call :show :explain :insert :update :delete :merge))
          (ereport "0A000" "RETURN QUERY requires SELECT, CALL, SHOW, EXPLAIN, or DML with RETURNING"))
        (list :type :do-return-query :query query))))

(defun parse-plpgsql-transaction-end (p type)
  (let ((chain-p (when (match-kw p "and")
                   (prog1 (not (match-kw p "no"))
                     (expect-kw p "chain")))))
    (list :type type :chain-p chain-p)))

(defun parse-do-procedural-statement (p)
  (let ((label (parse-plpgsql-label p)))
    (cond
      ((and (null label) (plpgsql-qualified-target-p p)) (parse-do-assignment p))
      ((or (kw-p p "begin") (kw-p p "declare")) (parse-do-block p label))
      ((match-kw p "for") (parse-do-integer-for p label))
      ((match-kw p "while") (parse-do-loop p (parse-expr p) label))
      ((kw-p p "loop") (parse-do-loop p nil label))
      (label (syntax-error p "label must precede a block or loop"))
      ((match-kw p "grant") (parse-rewind-function-grant p))
      ((at-eof-p p) (syntax-error p "expected END"))
      ((match-kw p "if") (parse-do-if p))
      ((match-kw p "raise") (parse-do-raise p))
      ((match-kw p "get") (parse-plpgsql-diagnostics p))
      ((match-kw p "return")
       (cond ((match-kw p "query") (parse-do-return-query p))
             ((match-kw p "next")
              (list :type :do-return-next :expression (unless (punct-p p #\;) (parse-expr p))))
             (t (list :type :do-return :expression (unless (punct-p p #\;) (parse-expr p))))))
      ((match-kw p "select") (parse-do-select-into p))
      ((match-kw p "execute") (parse-do-execute p))
      ((match-kw p "call") (parse-call-statement p))
      ((match-kw p "do") (parse-do p))
      ((and (or (kw-p p "commit") (kw-p p "rollback"))
            (not (let ((next (pcur p 1)))
                   (and next (eq (token-kind next) :op)
                        (member (token-value next) '(":=" "=") :test #'string=)))))
       (parse-plpgsql-transaction-end p (if (match-kw p "commit")
                                            :do-commit
                                            (progn (expect-kw p "rollback") :do-rollback))))
      ((match-kw p "insert") (parse-do-dml p (parse-insert p)))
      ((match-kw p "update") (parse-do-dml p (parse-update p)))
      ((match-kw p "delete") (parse-do-dml p (parse-delete p)))
      ((match-kw p "merge") (parse-do-dml p (parse-merge p)))
      ((match-kw p "exit") (parse-plpgsql-exit p :do-exit))
      ((match-kw p "continue") (parse-plpgsql-exit p :do-continue))
      ((match-kw p "null") (list :type :do-null))
      ((match-kw p "perform")
       (let* ((start (sql-parser-pos p))
              (*statement-structural-tokens* (when *statement-statistics-store* '(nil)))
              (query (parse-select p)))
         (when *statement-statistics-store*
           ;; PERFORM is analyzed as SELECT; preserve the corresponding
           ;; representative SQL for the nested plan.
           (let ((text (normalized-statement-text
                        (sql-parser-tokens p) (- (sql-parser-pos p) start)
                        *statement-structural-tokens* start)))
             (when text
               (setf (getf query :normalized-statement-text) (concatenate 'string "select " text)))))
         (list :type :perform :query query)))
      ((match-kw p "create")
       (expect-kw p "role")
       (parse-role-options p :create-role))
      ((match-kw p "alter")
       (expect-kw p "role")
       (parse-role-options p :alter-role))
      ((match-kw p "set")
       (let ((statement (parse-set p)))
         (when (getf statement :transaction-options-p)
           (setf (getf statement :type) :do-set-transaction))
         statement))
      ((match-kw p "reset") (parse-reset p))
      ((member (pkind p) '(:ident :parameter)) (parse-do-assignment p))
      (t (ereport "0A000" "unsupported statement in PL/pgSQL block: ~a" (pval p))))))

(defun compile-do-source (source)
  "Compile the inline source at execution and require a complete block."
  (let* ((*plpgsql-source* source)
         (p (make-sql-parser :tokens (tokenize source)))
         (block (parse-do-block p (parse-plpgsql-label p))))
    (match-punct p #\;)
    (unless (at-eof-p p) (syntax-error p "unexpected input after END"))
    block))

(defun parse-declare-cursor (p)
  (let* ((name (pident p))
         (options
           (loop for option = (cond ((match-kw p "no") (expect-kw p "scroll") :no-scroll)
                                    ((match-kw p "scroll") :scroll)
                                    ((match-kw p "binary") :binary)
                                    ((match-kw p "asensitive") :asensitive)
                                    ((match-kw p "insensitive") :insensitive))
                 while option collect option)))
    (expect-kw p "cursor")
    (let ((hold-p (cond ((match-kw p "with") (expect-kw p "hold") t)
                        ((match-kw p "without") (expect-kw p "hold") nil))))
      (expect-kw p "for")
      (list :type :declare-cursor :name name :options options :hold-p hold-p
            :query (parse-select-expression p)))))

(defun parse-fetch-cursor (p type)
  (flet ((count-start-p ()
           (or (eq (pkind p) :integer) (op-p p "+") (op-p p "-")))
         (signed-count ()
           (let ((sign (if (match-op p "-") -1 (progn (match-op p "+") 1))))
             (unless (eq (pkind p) :integer)
               (syntax-error p "expected an integer cursor count"))
             (let ((magnitude (parse-integer-literal p)))
               (when (> magnitude #x7fffffff)
                 (syntax-error p "cursor count exceeds integer range"))
               (* sign magnitude)))))
    (multiple-value-bind (direction count)
        (cond ((match-kw p "next") (values :forward 1))
              ((match-kw p "prior") (values :backward 1))
              ((match-kw p "first") (values :absolute 1))
              ((match-kw p "last") (values :absolute -1))
              ((match-kw p "absolute") (values :absolute (signed-count)))
              ((match-kw p "relative") (values :relative (signed-count)))
              ((match-kw p "all") (values :forward :all))
              ((or (kw-p p "forward") (kw-p p "backward"))
               (let ((direction (if (match-kw p "forward") :forward
                                    (progn (expect-kw p "backward") :backward))))
                 (values direction (cond ((match-kw p "all") :all)
                                         ((count-start-p) (signed-count))
                                         (t 1)))))
              ((count-start-p) (values :forward (signed-count)))
              (t (values :forward 1)))
      (or (match-kw p "from") (match-kw p "in"))
      (list :type type :name (pident p) :direction direction :count count))))

(defun parse-call-statement (p)
  (let ((reference (parse-routine-ddl-name p)))
    (expect-punct p #\()
    (multiple-value-bind (arguments variadic order) (parse-call-arguments p)
      (when order (syntax-error p))
      (list :type :call :name reference :arguments arguments :variadic variadic))))

(defun select-keyword-start-p (p)
  (or (kw-p p "select") (kw-p p "with") (kw-p p "values") (kw-p p "table")))

(defun parse-statement (p &optional return-query-p)
  (cond
    ((match-kw p "grant")
     (cond ((language-acl-clause-p p) (parse-language-acl-change p nil))
           ((kw-p p "execute") (parse-rewind-function-grant p))
           (t (parse-role-membership-change p nil))))
    ((match-kw p "revoke")
     (if (language-acl-clause-p p) (parse-language-acl-change p t)
         (parse-role-membership-change p t)))
    ((match-kw p "comment") (parse-comment-on-routine p))
    ((match-kw p "explain") (parse-explain p return-query-p))
    ((match-kw p "do") (parse-do p))
    ((match-kw p "call") (parse-call-statement p))
    ((kw-p p "with") (parse-with-select p))
    ((match-kw p "select") (parse-select p return-query-p))
    ((or (kw-p p "values") (kw-p p "table")) (parse-select-expression p))
    ((punct-p p #\() (parse-select-expression p))
    ((match-kw p "declare") (parse-declare-cursor p))
    ((match-kw p "fetch") (parse-fetch-cursor p :fetch-cursor))
    ((match-kw p "move") (parse-fetch-cursor p :move-cursor))
    ((match-kw p "close")
     (list :type :close-cursor :name (unless (match-kw p "all") (pident p))))
    ((match-kw p "deallocate")
     (when (and (kw-p p "prepare")
                (let ((next (pcur p 1)))
                  (and next (eq (token-kind next) :ident))))
       (pnext p))
     (let ((name (unless (match-kw p "all") (pident p))))
       (when (and name (zerop (length name)))
         (ereport "42601" "zero-length delimited identifier"))
       (list :type :deallocate :name name)))
    ((match-kw p "copy") (parse-copy p))
    ((match-kw p "insert") (parse-insert p))
    ((match-kw p "update") (parse-update p))
    ((match-kw p "delete") (parse-delete p))
    ((match-kw p "merge") (parse-merge p))
    ((match-kw p "truncate") (parse-truncate p))
    ((match-kw p "vacuum") (parse-vacuum p))
    ((match-kw p "analyze") (parse-analyze p))
    ((match-kw p "create") (parse-create p))
    ((match-kw p "drop") (parse-drop p))
    ((match-kw p "alter") (parse-alter p))
    ((match-kw p "apply") (parse-apply-logical-event p))
    ((match-kw p "begin")
     (match-kw p "work")
     (match-kw p "transaction")
     (append (list :type :begin) (parse-transaction-characteristics p)))
    ((match-kw p "start")
     (expect-kw p "transaction")
     (append (list :type :begin) (parse-transaction-characteristics p)))
    ((match-kw p "commit") (match-kw p "work") (match-kw p "transaction")
                           (list :type :commit))
    ((match-kw p "end") (match-kw p "work") (match-kw p "transaction")
                        (list :type :commit))
    ((match-kw p "savepoint")
     (list :type :savepoint :name (pident p)))
    ((match-kw p "release")
     (match-kw p "savepoint")
     (list :type :release-savepoint :name (pident p)))
    ((match-kw p "rollback")
     (or (match-kw p "work") (match-kw p "transaction"))
     (if (match-kw p "to")
         (progn (match-kw p "savepoint")
                (list :type :rollback-to-savepoint :name (pident p)))
         (list :type :rollback)))
    ((match-kw p "abort") (match-kw p "work") (match-kw p "transaction")
                          (list :type :rollback))
    ((match-kw p "checkpoint") (list :type :checkpoint))
    ((match-kw p "set") (parse-set p))
    ((match-kw p "show") (parse-show p))
    ((match-kw p "reset") (parse-reset p))
    (t
     (ereport "42601" "syntax error at or near \"~a\"" (pval p)))))

(defun parse-apply-logical-event (p)
  ;; Private worker command; exec-apply-logical-event checks the connection's
  ;; application name before accepting this trusted replication payload.
  (expect-kw p "logical")
  (expect-kw p "event")
  (let ((event-key (parse-string-literal p))
        (event-lsn (parse-integer-literal p))
        (payload (parse-string-literal p)))
    (list :type :apply-logical-event :event-key event-key
          :event-lsn event-lsn :payload payload)))

(defun parse-maintenance-targets (p)
  "Keep each ONLY marker with its named VACUUM or ANALYZE target."
  (flet ((target ()
           (let ((only-p (match-kw p "only")))
             (cons (parse-dml-target p) only-p))))
    (let* ((first (target))
           (rest (loop while (match-punct p #\,) collect (target))))
      (list* :table (car first) :other-tables (mapcar #'car rest)
             :only-flags (mapcar #'cdr (cons first rest)) nil))))

(defun parse-vacuum (p)
  (let ((full-p nil) (freeze-p nil) (analyze-p nil))
    (if (match-punct p #\()
        (progn
          (loop
            (cond ((match-kw p "full") (setf full-p t))
                  ((match-kw p "freeze") (setf freeze-p t))
                  ((or (match-kw p "analyze") (match-kw p "analyse"))
                   (setf analyze-p t))
                  (t (syntax-error p "expected FULL, FREEZE or ANALYZE")))
            (unless (match-punct p #\,) (return)))
          (expect-punct p #\)))
        (progn
          (setf full-p (match-kw p "full")
                freeze-p (match-kw p "freeze")
                analyze-p (or (match-kw p "analyze") (match-kw p "analyse")))))
    (list* :type :vacuum :full-p full-p :freeze-p freeze-p :analyze-p analyze-p
           (parse-maintenance-targets p))))

(defun parse-analyze (p)
  (list* :type :analyze (parse-maintenance-targets p)))

(defun parse-explain-option-value (p)
  "Read the raw utility option argument before applying option-specific rules."
  (when (or (punct-p p #\,) (punct-p p #\)))
    (return-from parse-explain-option-value (values nil :omitted)))
  (let* ((negative-p (match-op p "-"))
         (signed-p (or negative-p (match-op p "+")))
         (kind (pkind p)))
    (unless (or (member kind '(:integer :numeric))
                (and (not signed-p) (member kind '(:ident :string))))
      (syntax-error p))
    (let ((value (token-value (pnext p))))
      (values (cond ((not negative-p) value)
                    ((eq kind :integer) (- value))
                    (t (concatenate 'string "-" value)))
              kind))))

(defun decode-explain-option (name value kind)
  "Return the option property and value, or a diagnostic.
A true fourth value marks a result-descriptor error that precedes volatility checks."
  (let ((key (cdr (assoc name '(("analyze" . :analyze-p) ("timing" . :timing-p)
                                ("buffers" . :buffers-p) ("costs" . :costs-p))
                         :test #'string=))))
    (cond
      (key
       (cond ((or (eq kind :omitted) (and (eq kind :integer) (= value 1)))
              (values key t))
             ((and (eq kind :integer) (zerop value)) (values key nil))
             ((and (member kind '(:ident :string))
                   (member value '("true" "false" "on" "off") :test #'string-equal))
              (values key (not (null (member value '("true" "on") :test #'string-equal)))))
             (t (values nil nil (list "42601" "~a requires a Boolean value" name)))))
      ((string= name "format")
       (cond ((eq kind :omitted) (values nil nil (list "42601" "~a requires a parameter" name) t))
             ((and (stringp value) (string-equal value "text")) (values :format :text))
             ((and (stringp value) (string-equal value "json")) (values :format :json))
             ((and (stringp value) (member value '("xml" "yaml") :test #'string-equal))
              (values nil nil (list "0A000" "unsupported EXPLAIN format: ~a" value)))
             (t (values nil nil
                        (list "22023" "unrecognized value for EXPLAIN option \"format\": \"~a\"" value)))))
      ((member name '("verbose" "wal" "settings" "generic_plan" "summary"
                      "memory" "serialize" "io") :test #'string=)
       (values nil nil (list "0A000" "unsupported EXPLAIN option: ~a" name)))
      (t (values nil nil (list "42601" "unrecognized EXPLAIN option ~s" name))))))

(defun explain-timing-diagnostic (analyze-p timing-p)
  (when (and (eq timing-p t) (not analyze-p))
    (list "22023" "EXPLAIN option TIMING requires ANALYZE")))

(defun parse-explain (p &optional defer-options-p)
  (let ((options (list :analyze-p (match-kw p "analyze")
                       :timing-p :default :costs-p :default :format :text :buffers-p nil))
        (option-error nil))
    (when (match-punct p #\()
      (loop
        (let ((name (pident p)))
          (multiple-value-bind (value kind) (parse-explain-option-value p)
            (multiple-value-bind (key decoded diagnostic descriptor-error-p)
                (decode-explain-option name value kind)
              (cond (key (setf (getf options key) decoded))
                    ((not defer-options-p) (apply #'ereport diagnostic))
                    (descriptor-error-p (setf (getf options :descriptor-error) diagnostic))
                    (t (unless option-error (setf option-error diagnostic)))))))
        (unless (match-punct p #\,) (return)))
      (expect-punct p #\)))
    (let ((analyze-p (getf options :analyze-p))
          (timing-p (getf options :timing-p)))
      (unless option-error
        (setf option-error (explain-timing-diagnostic analyze-p timing-p)))
      (when (and option-error (not defer-options-p))
        (apply #'ereport option-error))
      (setf (getf options :timing-p) (or (eq timing-p t) (and analyze-p (not (null timing-p))))))
    (when (eq (getf options :costs-p) :default)
      (setf (getf options :costs-p) (eq (getf options :format) :json)))
    (when option-error
      (setf (getf options :option-error) option-error))
    (if (or (select-keyword-start-p p) (punct-p p #\())
        (list* :type :explain :statement (parse-select-expression p) options)
        (ereport "0A000" "EXPLAIN currently supports SELECT only"))))

;;; ---- SELECT ----

(defun parse-select-core (p &optional plpgsql-into-p)
  (let* ((distinct (match-kw p "distinct"))
         (distinct-on (when (and distinct (match-kw p "on"))
                        (expect-punct p #\()
                        (prog1 (parse-expr-list p)
                          (expect-punct p #\))))))
    (unless distinct (match-kw p "all"))
    (let* ((targets (unless (or (at-eof-p p) (punct-p p #\)) (punct-p p #\;)
                                (some (lambda (keyword) (kw-p p keyword))
                                      '("from" "where" "group" "having" "window" "union" "intersect"
                                        "except" "order" "limit" "offset" "fetch")))
                      (parse-target-list p)))
           (into (when (and plpgsql-into-p (match-kw p "into"))
                   (cons (match-plpgsql-into-strict p) (parse-plpgsql-target-list p))))
           (from nil) (from-alias nil) (only-p nil) (joins nil) (where nil) (group-by nil) (having nil))
      (when (and distinct (null targets)) (syntax-error p))
      (when (match-kw p "from")
        (multiple-value-setq (from from-alias joins only-p) (parse-from p)))
      (when (match-kw p "where") (setf where (parse-expr p)))
      (when (match-kw p "group")
        (expect-kw p "by")
        (setf group-by (parse-expr-list p)))
      (when (match-kw p "having") (setf having (parse-expr p)))
      (when (and plpgsql-into-p (null into) (match-kw p "into"))
        (setf into (cons (match-plpgsql-into-strict p) (parse-plpgsql-target-list p))))
      (list* :type :select :targets targets :from from :from-alias from-alias
             :joins joins :where where :group-by group-by :having having :distinct distinct
             :windows (when (match-kw p "window") (parse-window-clause p))
             (append (when only-p (list :only t))
                     (when distinct-on (list :distinct-on distinct-on))
                     (when into (list :plpgsql-into into)))))))

(defun values-row-targets (row)
  (loop for expression in row for index from 1
        collect (list :expr expression :alias (format nil "column~d" index))))

(defun parse-values-query (p)
  "Parse VALUES while keeping every row available for column-wise type resolution."
  (expect-kw p "values")
  (let ((first (parse-values-row p)))
    (if (punct-p p #\,)
        (let ((width (length first)))
          (list :type :select :values-rows
                (cons first
                      (loop while (match-punct p #\,)
                            for row = (parse-values-row p)
                            do (unless (= (length row) width)
                                 (ereport "42601" "VALUES lists must all be the same length"))
                            collect row))))
        (list :type :select :values-query-p t :targets (values-row-targets first)))))

(defun parse-relation-reference (p)
  (let ((name (pident p)))
    (if (match-punct p #\.)
        (make-sql-relation-name :schema name :name (pident p))
        name)))

(defun parse-table-query (p)
  "Normalize TABLE to the SELECT representation used for a wildcard relation scan."
  (let* ((only-p (match-kw p "only"))
         (source (if only-p
                     (if (punct-p p #\()
                         (with-parens (p) (parse-relation-reference p))
                         (parse-relation-reference p))
                     (prog1 (parse-relation-reference p) (match-op p "*")))))
    (list* :type :select :targets (list (list :star t)) :from source
           (when only-p (list :only t)))))

(defun parse-select-operand (p)
  (cond ((match-punct p #\()
         (with-parens (p :opening-consumed t) (parse-select-expression p)))
        ((kw-p p "values") (parse-values-query p))
        ((match-kw p "table") (parse-table-query p))
        (t (expect-kw p "select") (parse-select-core p))))

(defun parse-select-expression (p)
  (let ((query (if (kw-p p "with") (parse-with-select p)
                   (parse-select-tail p (parse-select-operand p)))))
    (unless (eq (getf query :type) :select)
      (ereport "0A000" "data-modifying statements are not allowed in a SELECT subquery"))
    query))

(defvar *validate-offset-rows-syntax-p* t)

(defun parse-standard-row-count (p)
  "Read the primary expression or signed numeric literal before ROW or ROWS."
  (if (or (op-p p "+") (op-p p "-"))
      (parse-signed-row-count-literal p)
      (parse-primary p)))

(defun parse-offset-row-count (p)
  "Read a general OFFSET expression, or the narrower SQL ROWS form."
  (let* ((start (sql-parser-pos p))
         (count (parse-expr p))
         (end (sql-parser-pos p)))
    (when (or (kw-p p "row") (kw-p p "rows"))
      (when *validate-offset-rows-syntax-p*
        ;; The suffix determines the grammar. Nested counts in this span
        ;; were already checked during the main expression parse.
        (let ((probe (copy-sql-parser p))
              (*validate-offset-rows-syntax-p* nil))
          (setf (sql-parser-pos probe) start)
          (parse-standard-row-count probe)
          (unless (= (sql-parser-pos probe) end) (syntax-error p))))
      (pnext p))
    count))

(defun parse-fetch-row-count (p)
  "Return the FETCH limit count and whether to include trailing peers."
  (unless (or (match-kw p "first") (match-kw p "next"))
    (syntax-error p "expected FIRST or NEXT after FETCH"))
  (let* ((next (pcur p 1))
         (omitted-p (and (or (kw-p p "row") (kw-p p "rows"))
                         next (eq (token-kind next) :ident) (not (token-quoted-p next))
                         (member (token-value next) '("only" "with") :test #'string=)))
         (count (if omitted-p 1 (parse-standard-row-count p))))
    (unless (or (match-kw p "row") (match-kw p "rows"))
      (syntax-error p "expected ROW or ROWS in FETCH clause"))
    (if (match-kw p "with")
        (progn (expect-kw p "ties") (values count t))
        (progn (expect-kw p "only") (values count nil)))))

(defun parse-set-operation-arm (p left distinct-kind all-kind right-parser)
  (let ((kind (if (match-kw p "all")
                  all-kind
                  (progn (match-kw p "distinct") distinct-kind))))
    (list :type :select :set-operation kind :left left :right (funcall right-parser p))))

(defun parse-intersection-tail (p left)
  (loop while (match-kw p "intersect")
        do (setf left (parse-set-operation-arm p left :intersect :intersect-all #'parse-select-operand)))
  left)

(defun parse-intersection-operand (p)
  (parse-intersection-tail p (parse-select-operand p)))

(defun parse-select-tail (p left)
  "Set operations bind more tightly than an unparenthesized ORDER BY or LIMIT."
  (setf left (parse-intersection-tail p left))
  (loop
    (cond ((match-kw p "union")
           (setf left (parse-set-operation-arm p left :union :union-all #'parse-intersection-operand)))
          ((match-kw p "except")
           (setf left (parse-set-operation-arm p left :except :except-all #'parse-intersection-operand)))
          (t (return))))
  (when (match-kw p "order")
    (when (getf left :order-by) (syntax-error p "multiple ORDER BY clauses"))
    (expect-kw p "by")
    (setf (getf left :order-by) (parse-order-list p)))
  (loop while (or (kw-p p "limit") (kw-p p "offset") (kw-p p "fetch"))
        for first-count-clause-p = t then nil
        for offset-p = (match-kw p "offset")
        for fetch-p = (and (not offset-p) (match-kw p "fetch"))
        for clause = (if offset-p "OFFSET" "LIMIT")
        for key = (if offset-p :offset :limit)
        do (unless (or offset-p fetch-p) (expect-kw p "limit"))
           (when (getf left key) (syntax-error p (format nil "multiple ~a clauses" clause)))
           ;; A new outer row-count tail replaces the inherited FETCH mode.
           (when first-count-clause-p (remf left :with-ties-p))
           (if fetch-p
               (multiple-value-bind (count with-ties-p) (parse-fetch-row-count p)
                 (when with-ties-p
                   (unless (getf left :order-by)
                     (syntax-error p "WITH TIES cannot be specified without ORDER BY"))
                   (setf (getf left :with-ties-p) t))
                 (setf (getf left key) count))
               (setf (getf left key)
                     (cond (offset-p (parse-offset-row-count p))
                           ((match-kw p "all") (list :const +null+))
                           (t (parse-expr p))))))
  ;; Sort the projected VALUES row so its expressions are evaluated only once.
  (if (and (getf left :values-query-p) (getf left :order-by))
      (let ((inner (copy-list left)))
        (remf inner :order-by)
        (remf inner :limit)
        (remf inner :with-ties-p)
        (remf inner :offset)
        (remf inner :with)
        (remf inner :with-recursive)
        (list :type :select :targets (list (list :star t))
              :from (make-sql-derived-relation :query inner)
              :order-by (getf left :order-by) :limit (getf left :limit) :offset (getf left :offset)
              :with-ties-p (getf left :with-ties-p)
              :with (getf left :with) :with-recursive (getf left :with-recursive)))
      left))

(defun parse-select (p &optional return-query-p)
  (parse-select-tail p (parse-select-core p return-query-p)))

(defun parse-qualified-target-star (p)
  (when (eq (pkind p) :ident)
    (let* ((probe (copy-sql-parser p))
           (qualifier (pident probe)))
      (when (and (match-punct probe #\.) (match-op probe "*"))
        (pident p)
        (expect-punct p #\.)
        (expect-op p "*")
        (list :qualified-star qualifier)))))

(defun parse-returning-clause (p)
  (when (match-kw p "returning")
    (let ((options nil))
      (when (match-kw p "with")
        (setf options
              (with-parens (p)
                (let ((result nil))
                  (loop
                    (let ((kind (cond ((match-kw p "old") :old)
                                      ((match-kw p "new") :new)
                                      (t (syntax-error p "expected OLD or NEW")))))
                      (when (getf result kind)
                        (ereport "42601" "~a cannot be specified multiple times" kind))
                      (expect-kw p "as")
                      (setf result (append result (list kind (pident p)))))
                    (unless (match-punct p #\,) (return result)))))))
      (values (parse-target-list p) options))))

(defun parse-target-list (p)
  (loop collect (or (when (match-op p "*") (list :star t))
                    (parse-qualified-target-star p)
                    (parse-target p))
        while (match-punct p #\,)))

(defun parse-target (p)
  (let ((expr (parse-expr p))
        (alias nil))
    (cond
      ((match-kw p "as")
       (setf alias (pident p)))
      ((and (eq (pkind p) :ident)
            (or (token-quoted-p (pcur p))
                (and (not (string= (pval p) "filter"))
                     (not (clause-keyword-p (pval p))))))
       (setf alias (pident p))))
    (list :expr expr :alias alias)))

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

(defun parse-from-item (p)
  (let ((lateral (match-kw p "lateral")))
    (when (match-punct p #\()
      (return-from parse-from-item
        (with-parens (p :opening-consumed t)
          (let ((query (parse-select-expression p)))
            (setf (getf query :lateral) lateral)
            (make-sql-derived-relation :query query)))))
    (when (and (not lateral) (match-kw p "only"))
      (return-from parse-from-item
        (values (if (punct-p p #\()
                    (with-parens (p) (parse-dml-target p))
                    (parse-dml-target p))
                nil t)))
    (let* ((quoted-p (token-quoted-p (pcur p)))
           (name (pident p))
           (schema (when (match-punct p #\.)
                     (prog1 name (setf name (pident p))))))
      (when (and schema (match-punct p #\.))
        (multiple-value-setq (name schema quoted-p) (parse-qualified-function-tail p schema name)))
      (if (match-punct p #\()
          (let* ((call (parse-function-call p name schema nil t quoted-p))
                 (ordinality (when (match-kw p "with")
                               (expect-kw p "ordinality")
                               t)))
            (values (make-sql-derived-relation
                     :query (list :type :select :lateral t :from-function t :ordinality ordinality
                                  :targets (list (list :expr (list :from-function call)))))
                    name))
          (if lateral (syntax-error p "LATERAL requires a subquery or function")
              (if schema (make-sql-relation-name :schema schema :name name) name))))))

(defun parse-from-function-columns (p)
  "Read either column aliases or a typed column definition list after the opening parenthesis."
  (with-parens (p :opening-consumed t)
    (let ((first-name (pident p)))
      (if (or (punct-p p #\,) (punct-p p #\)))
          (values (cons first-name (when (match-punct p #\,) (parse-ident-list p))) nil)
          (values nil
                  (loop for name = first-name then (pident p)
                        collect (multiple-value-bind (type typmod) (parse-type p)
                                  (list name type typmod))
                        while (match-punct p #\,)))))))

(defun parse-from-relation (p)
  "Parse a FROM source with its alias and optional column definitions."
  (multiple-value-bind (source default-alias only-p) (parse-from-item p)
    (let* ((query (when (sql-derived-relation-p source) (sql-derived-relation-query source)))
           (function-target (when (getf query :from-function) (first (getf query :targets))))
           (alias default-alias)
           (as-p (match-kw p "as"))
           (bare-definition-p (and as-p function-target (punct-p p #\())))
      (cond ((and as-p (not bare-definition-p)) (setf alias (pident p)))
            ((and (eq (pkind p) :ident)
                  (or (token-quoted-p (pcur p)) (not (clause-keyword-p (pval p)))))
             (setf alias (pident p))))
      (when function-target
        (setf (getf function-target :function-alias) alias
              (first (getf query :targets)) function-target))
      (when (and alias (match-punct p #\())
        (unless query
          (ereport "0A000" "column aliases for base tables are not supported"))
        (if function-target
            (multiple-value-bind (aliases fields) (parse-from-function-columns p)
              (when (and bare-definition-p (not fields))
                (syntax-error p "expected a column definition list"))
              (when (and fields (getf query :ordinality))
                (ereport "42601" "WITH ORDINALITY cannot be used with a column definition list"
                         :hint "Put the column definition list inside ROWS FROM()."))
              (setf (getf function-target :column-definitions) fields
                    (first (getf query :targets)) function-target
                    (getf query :column-aliases) aliases))
            (setf (getf query :column-aliases)
                  (with-parens (p :opening-consumed t) (parse-ident-list p)))))
      (when query (setf (sql-derived-relation-query source) query))
      (values source alias only-p))))

(defun parse-join-clause (p)
  (let ((join-type :inner)
        (join-consumed nil))
    (cond
      ((match-kw p "join")
       (setf join-consumed t))
      ((match-kw p "inner")
       (setf join-type :inner))
      ((match-kw p "left")
       (setf join-type :left))
      ((match-kw p "right")
       (setf join-type :right))
      ((match-kw p "full")
       (setf join-type :full))
      ((match-kw p "cross")
       (setf join-type :cross))
      (t (syntax-error p "expected JOIN")))
    (unless join-consumed
      (when (member join-type '(:left :right :full))
        (match-kw p "outer"))
      (expect-kw p "join"))
    (multiple-value-bind (table alias only-p) (parse-from-relation p)
      (let ((join (list* :type join-type :table table :alias alias (when only-p (list :only t)))))
        (cond
          ((eq join-type :cross)
           (list* :condition :cross join))
          ((match-kw p "on")
           (list* :condition (parse-expr p) join))
          ((match-kw p "using")
           (list* :condition (with-parens (p) (parse-ident-list p))
                  :using t join))
          (t
           (syntax-error p "expected ON or USING after JOIN")))))))

(defun parse-from (p)
  (multiple-value-bind (table alias only-p) (parse-from-relation p)
    (let ((joins nil))
      (loop
        (cond
          ((or (kw-p p "join") (kw-p p "inner") (kw-p p "left")
               (kw-p p "right") (kw-p p "full") (kw-p p "cross"))
           (push (parse-join-clause p) joins))
          ((match-punct p #\,)
           (multiple-value-bind (source source-alias source-only-p) (parse-from-relation p)
             (push (list* :type :cross :table source :alias source-alias :from-item-start t
                          (when source-only-p (list :only t))) joins)))
          (t (return))))
      (values table alias (nreverse joins) only-p))))

(defun parse-order-list (p &optional call-order-p)
  (loop collect (let* ((start (sql-parser-pos p))
                       (expr (parse-expr p))
                       (desc nil)
                       (nulls nil)
                       (using nil))
                  (when (and *statement-structural-tokens* (not call-order-p)
                             (eq (first expr) :const) (integerp (second expr)))
                    (loop for i from start below (sql-parser-pos p) for token = (svref (sql-parser-tokens p) i)
                          when (eq (token-kind token) :integer)
                            do (push token *statement-structural-tokens*)))
                  (cond ((match-kw p "desc") (setf desc t))
                        ((match-kw p "asc") nil)
                        ((and call-order-p (match-kw p "using"))
                         (flet ((operator-name ()
                                  (unless (eq (pkind p) :op) (syntax-error p))
                                  (prog1 (pval p) (pnext p))))
                           (setf using
                                 (if (match-kw p "operator")
                                     (with-parens (p)
                                       (append (loop while (eq (pkind p) :ident)
                                                     collect (pident p)
                                                     do (expect-punct p #\.))
                                               (list (operator-name))))
                                     (list (operator-name)))))))
                  (when (match-kw p "nulls")
                    (setf nulls (cond ((match-kw p "first") :first)
                                      ((match-kw p "last") :last)
                                      (t (syntax-error p)))))
                  (append (list :expr expr :desc desc)
                          (when nulls (list :nulls nulls))
                          (when using (list :using using))))
        while (match-punct p #\,)))

;;; ---- INSERT / UPDATE / DELETE ----

(defun parse-copy (p)
  (let* ((query (when (match-punct p #\()
                  (with-parens (p :opening-consumed t) (parse-select-expression p))))
         (table (unless query (parse-relation-reference p)))
         (columns (when (and table (match-punct p #\())
                    (with-parens (p :opening-consumed t) (parse-ident-list p)))))
    (when (/= (length columns) (length (remove-duplicates columns :test #'string=)))
      (ereport "42701" "COPY column specified more than once"))
    (let ((from-p (and table (match-kw p "from"))))
      (if from-p
          (unless (match-kw p "stdin") (ereport "0A000" "only COPY FROM STDIN is supported"))
          (unless (and (match-kw p "to") (match-kw p "stdout"))
            (ereport "0A000" "only COPY TO STDOUT is supported")))
      (when (match-kw p "with")
        (ereport "0A000" "COPY options are not supported"))
      (if from-p
          (list :type :copy-from :table table :columns columns)
          (list :type :copy-to :columns columns :query
                (or query
                    (list :type :select :from table
                          :targets (if columns
                                       (mapcar (lambda (column) (list :expr (list :column column)))
                                               columns)
                                       (list (list :star t))))))))))

(defun parse-dml-target-column (p &key fields-p plain-name-p)
  "Read a column and the subscripts on its assignment target."
  (let ((column (pident p)) (dimensions nil) (slice-p nil))
    (when (and fields-p (match-punct p #\.))
      (return-from parse-dml-target-column (list :column column :field (pident p))))
    (loop while (match-punct p #\[)
          do (let* ((first (unless (op-p p ":") (parse-expr p)))
                    (colon (match-op p ":"))
                    (upper (if colon (unless (punct-p p #\]) (parse-expr p)) first)))
               (when colon (setf slice-p t))
               (push (list colon (if colon first nil) upper) dimensions)
               (expect-punct p #\])))
    (when (and plain-name-p (null dimensions))
      (return-from parse-dml-target-column column))
    (setf dimensions (nreverse dimensions))
    (list :column column
          :indices (and (not slice-p) (mapcar #'third dimensions))
          :slice (when slice-p
                   (mapcar (lambda (dimension)
                             (if (first dimension) (rest dimension)
                                 (list (list :const 1) (third dimension))))
                           dimensions)))))

(defun parse-insert (p)
  (expect-kw p "into")
  (let* ((table (parse-dml-target p))
         (alias (when (match-kw p "as") (pident p)))
         (targets (when (punct-p p #\()
                    (with-parens (p)
                      (loop collect (parse-dml-target-column p :fields-p t :plain-name-p t)
                            while (match-punct p #\,)))))
         (partial-p (some #'consp targets))
         (columns (if partial-p
                      (mapcar (lambda (item) (if (consp item) (getf item :column) item)) targets)
                      targets)))
    (let ((rows nil) (source nil) (default-values nil))
      (cond ((kw-p p "default")
             (when partial-p (syntax-error p "syntax error at or near \"DEFAULT\""))
             (expect-kw p "default")
             (expect-kw p "values") (setf default-values t))
            ((match-kw p "values")
             (setf rows (loop collect (parse-values-row p) while (match-punct p #\,))))
            ((or (select-start-p p) (punct-p p #\())
             (setf source (parse-select-expression p)))
            (t (syntax-error p "expected VALUES or SELECT")))
      (let ((conflict (parse-on-conflict p)))
        (multiple-value-bind (returning options) (parse-returning-clause p)
          (list :type :insert :table table :alias alias :columns columns :rows rows
                :source source :default-values default-values :on-conflict conflict
                :returning returning :returning-options options
                :column-targets (when partial-p
                                  (mapcar (lambda (item)
                                            (if (consp item) item (list :column item)))
                                          targets))))))))

(defun signed-raw-expression (sign argument)
  "Fold minus before choosing the literal type as in gram.y doNegate.
Unary plus retains its expression node for type resolution."
  (cond
    ((string= sign "+") (list :unary "+" argument))
    ((and (eq (first argument) :const) (integerp (second argument)))
     (list :const (- (second argument))))
    ((eq (first argument) :numeric-literal)
     (let ((text (second argument)))
       (list :numeric-literal
             (if (char= (char text 0) #\-) (subseq text 1)
                 (concatenate 'string "-" text)))))
    (t (list :unary "-" argument))))

(defun parse-constant-token (p)
  "Consume a string or integer and retain the integer node for source tracking."
  (let* ((token (pnext p))
         (node (list :const (token-value token))))
    (when (and (sql-parser-source-fields p) (eq (token-kind token) :integer))
      (push (cons node (token-pos token)) (car (sql-parser-source-fields p))))
    node))

(defun parse-values-item (p)
  "Bypass precedence parsing only when the delimiter proves the item complete.
A cast or subscript can bind more tightly than a leading sign."
  (flet ((ends-item-p (ahead)
           (let ((next (pcur p ahead)))
             (and next (eq (token-kind next) :punct)
                  (member (token-value next) '("," ")") :test #'string=)))))
    (cond
      ((and (member (pkind p) '(:integer :string)) (ends-item-p 1))
       (parse-constant-token p))
      ((and (or (member (pkind p) '(:numeric :bit-string :parameter))
                (kw-p p "null") (kw-p p "true") (kw-p p "false") (kw-p p "default"))
            (ends-item-p 1))
       (parse-primary p))
      ((and (or (op-p p "-") (op-p p "+"))
            (ends-item-p 2)
            (member (token-kind (pcur p 1)) '(:integer :numeric)))
       (signed-raw-expression (token-value (pnext p)) (parse-primary p)))
      (t (parse-expr p)))))

(defun parse-values-row (p)
  (with-parens (p)
    (loop collect (parse-values-item p) while (match-punct p #\,))))

(defun parse-ident-list (p)
  (loop collect (pident p) while (match-punct p #\,)))

(defun parse-expr-list (p)
  (loop collect (parse-expr p) while (match-punct p #\,)))

(defun parse-dml-source (p)
  ;; Reuse SELECT source planning while keeping the mutation target separate;
  ;; name analysis later applies the stricter FROM/USING target visibility.
  (multiple-value-bind (from alias joins only-p) (parse-from p)
    (list* :type :select :from from :from-alias alias :joins joins :targets '((:star t))
           (when only-p (list :only t)))))

(defun parse-dml-set-clauses (p)
  "Read scalar and row assignments in destination order for the shared UPDATE analyzer."
  (flet ((target () (parse-dml-target-column p :fields-p t)))
    (loop append
          (if (punct-p p #\()
              (let ((targets (with-parens (p)
                               (loop collect (target) while (match-punct p #\,)))))
                (expect-op p "=")
                (let ((source (parse-expr p)))
                  (cond ((eq (first source) :row-constructor)
                         (let ((values (second source)))
                           (if (find :whole-row values :key #'first)
                               ;; The source scope determines the width of alias.*.
                               (progn
                                 (setf (getf (first targets) :row-set-fields) values
                                       (getf (first targets) :row-set-width) (length targets))
                                 targets)
                               (progn
                                 (unless (= (length targets) (length values))
                                   (ereport "42601" "number of columns does not match number of values"))
                                 (mapcar (lambda (item value) (append item (list :expr value))) targets values)))))
                        ((and (eq (first source) :sublink) (eq (second source) :scalar))
                         (setf (getf (first targets) :row-set-query) source
                               (getf (first targets) :row-set-width) (length targets))
                         targets)
                        (t
                         (ereport "0A000"
                                  "source for a multiple-column UPDATE item must be a sub-SELECT or ROW() expression")))))
              (let ((item (target)))
                (expect-op p "=")
                (list (append item (list :expr (parse-expr p))))))
          while (match-punct p #\,))))

(defun parse-modification-target (p only-p)
  "Read ONLY's optional parentheses or a trailing descendant marker."
  (let ((table (if (and only-p (punct-p p #\())
                   (with-parens (p) (parse-dml-target p))
                   (parse-dml-target p))))
    (values table (and (not only-p) (match-op p "*")))))

(defun parse-update (p)
  (let* ((only-p (match-kw p "only"))
         (table (parse-modification-target p only-p))
         (alias (cond ((match-kw p "as") (pident p))
                      ((and (eq (pkind p) :ident) (not (kw-p p "set"))) (pident p)))))
    (expect-kw p "set")
    (let ((sets (parse-dml-set-clauses p))
          (source nil) (where nil))
      (when (match-kw p "from") (setf source (parse-dml-source p)))
      (when (match-kw p "where")
        (setf where (parse-expr p)))
      (multiple-value-bind (returning options) (parse-returning-clause p)
        (list :type :update :table table :alias alias :only only-p :sets sets :where where :dml-source source
              :returning returning :returning-options options)))))

(defun parse-delete (p)
  (expect-kw p "from")
  (let* ((only-p (match-kw p "only"))
         (table (parse-modification-target p only-p))
         (alias (cond ((match-kw p "as") (pident p))
                      ((and (eq (pkind p) :ident)
                            (or (token-quoted-p (pcur p))
                                (not (member (pval p) '("where" "returning" "using") :test #'equal))))
                       (pident p))))
         (source nil) (where nil))
    (when (match-kw p "using") (setf source (parse-dml-source p)))
    (when (match-kw p "where")
      (setf where (parse-expr p)))
    (multiple-value-bind (returning options) (parse-returning-clause p)
      (list :type :delete :table table :alias alias :only only-p :where where :dml-source source
            :returning returning :returning-options options))))

(defun parse-merge-insert (p)
  (if (match-kw p "default")
      (progn (expect-kw p "values") (list :action :insert :default-values t))
      (let ((columns (when (punct-p p #\()
                       (with-parens (p)
                         (loop collect (parse-dml-target-column p :fields-p t :plain-name-p t)
                               while (match-punct p #\,)))))
            (override (when (match-kw p "overriding")
                        (prog1 (cond ((match-kw p "user") :user)
                                     ((match-kw p "system") :system)
                                     (t (syntax-error p "expected USER or SYSTEM")))
                          (expect-kw p "value")))))
        (expect-kw p "values")
        (list :action :insert :columns columns :overriding override :values (parse-values-row p)))))

(defun parse-merge-when (p)
  (let* ((kind (cond ((match-kw p "matched") :matched)
                     (t (expect-kw p "not")
                        (expect-kw p "matched")
                        (if (match-kw p "by")
                            (cond ((match-kw p "source") :not-matched-by-source)
                                  (t (expect-kw p "target") :not-matched-by-target))
                            :not-matched-by-target))))
         (condition (when (match-kw p "and") (parse-expr p))))
    (expect-kw p "then")
    (list* :match kind :condition condition
           (cond ((match-kw p "do")
                  (expect-kw p "nothing")
                  (list :action :nothing))
                 ((eq kind :not-matched-by-target)
                  (expect-kw p "insert")
                  (parse-merge-insert p))
                 ((match-kw p "update")
                  (expect-kw p "set")
                  (list :action :update :sets (parse-dml-set-clauses p)))
                 (t (expect-kw p "delete") (list :action :delete))))))

(defun parse-merge (p)
  "Read MERGE after consuming its leading keyword."
  (expect-kw p "into")
  (let ((only-p (match-kw p "only")))
    (multiple-value-bind (table include-descendants-p) (parse-modification-target p only-p)
      (let ((alias (unless (kw-p p "using")
                     (match-kw p "as")
                     (pident p))))
        (expect-kw p "using")
        (let ((source (parse-dml-source p)))
          (when (find-if (lambda (join) (getf join :from-item-start)) (getf source :joins))
            (syntax-error p "MERGE USING requires one source table reference"))
          (expect-kw p "on")
          (let ((on (parse-expr p)))
            (expect-kw p "when")
            (let ((arms (loop collect (parse-merge-when p) while (match-kw p "when"))))
              (multiple-value-bind (returning options) (parse-returning-clause p)
                (list :type :merge :table table :only-p only-p :include-descendants-p include-descendants-p
                      :alias alias :dml-source source :on on :arms arms
                      :returning returning :returning-options options)))))))))

(defun parse-truncate (p)
  (match-kw p "table")
  (let ((only nil))
    (list* :type :truncate
           :tables (loop for only-p = (match-kw p "only")
                         for table = (if (and only-p (punct-p p #\())
                                         (with-parens (p) (parse-public-ddl-relation-name p))
                                         (parse-public-ddl-relation-name p))
                         do (if only-p (push table only) (match-op p "*"))
                         collect table while (match-punct p #\,))
           (when only (list :only-tables only)))))

;;; ---- CREATE / DROP / ALTER ----

(defun parse-role-options (p type)
  "Parse the role attributes used by Patroni. An absent option leaves ALTER unchanged."
  (let* ((position (1+ (token-pos (pcur p))))
         (role-keyword (find-if (lambda (word) (kw-p p word))
                                '("current_user" "current_role" "session_user")))
         (name (pident p))
         (options nil))
    (when (string= name "none")
      (ereport "42939" "role name \"none\" is reserved" :position position))
    (when role-keyword
      (when (eq type :create-role)
        (ereport "42939" "~a cannot be used as a role name here"
                 (string-upcase role-keyword) :position position))
      ;; The supported session model uses the startup role for all three.
      (setf name :session-role))
    (match-kw p "with")
    (loop until (or (at-eof-p p) (punct-p p #\;))
          do (multiple-value-bind (attribute value)
                 (cond
                   ((match-kw p "native_rewind") (values :native-rewind t))
                   ((match-kw p "nonative_rewind") (values :native-rewind nil))
                   ((match-kw p "login") (values :login t))
                   ((match-kw p "nologin") (values :login nil))
                   ((match-kw p "superuser") (values :superuser t))
                   ((match-kw p "nosuperuser") (values :superuser nil))
                   ((match-kw p "inherit") (values :inherit t))
                   ((match-kw p "noinherit") (values :inherit nil))
                   ((match-kw p "replication") (values :replication t))
                   ((match-kw p "noreplication") (values :replication nil))
                   ((match-kw p "password")
                    (values :password
                            (cond ((match-kw p "null") nil)
                                  ((eq (pkind p) :string) (parse-string-literal p))
                                  (t (syntax-error p "expected a role password string or NULL")))))
                   (t (ereport "0A000" "unsupported role option")))
               (when (assoc attribute options)
                 (syntax-error p "conflicting or redundant role options"))
               (push (cons attribute value) options)))
    (list :type type :name name :options (nreverse options))))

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

(defun parse-view-reference-text (name)
  "Read the identifier syntax accepted by the name-based view inspection functions."
  (handler-case
      (let* ((parser (make-sql-parser :tokens (tokenize name)))
             (reference (parse-view-name parser)))
        (unless (at-eof-p parser)
          (syntax-error parser "expected end of relation name"))
        reference)
    (pg-error ()
      (ereport "42602" "invalid relation name ~s" name))))

(defun parse-create-view (p replace-p)
  (let* ((name (parse-view-name p))
         (aliases (when (punct-p p #\()
                    (with-parens (p) (parse-ident-list p)))))
    (expect-kw p "as")
    (let ((start (sql-parser-pos p)))
      (list :type :create-view :name name :replace replace-p :aliases aliases
            :query (parse-select-expression p) :view-query-start start))))

(defun parse-drop-view (p)
  (let* ((if-exists (when (match-kw p "if")
                      (expect-kw p "exists")
                      t))
         (names (loop collect (parse-view-name p)
                      while (match-punct p #\,)))
         (cascade (match-kw p "cascade")))
    (unless cascade (match-kw p "restrict"))
    (list :type :drop-view :names names :if-exists if-exists :cascade cascade)))

(defun parse-array-type-bounds (p)
  "Consume SQL array suffixes. Declared bounds do not change the type identity."
  (cond
    ((match-kw p "array")
     (when (match-punct p #\[)
       (parse-integer-literal p)
       (expect-punct p #\]))
     t)
    ((punct-p p #\[)
     (loop while (match-punct p #\[)
           do (unless (punct-p p #\]) (parse-integer-literal p))
              (expect-punct p #\]))
     t)))

(defun parse-array-type-suffix (p type)
  "Apply array suffixes to a type with an admitted array representation."
  (if (parse-array-type-bounds p)
      (or (sql-array-type type)
          (ereport "0A000" "arrays of this type are not supported"))
      type))

(defstruct drop-argument-type-issue
  "An unresolved DROP signature input whose diagnostic depends on lookup order."
  kind
  name
  sqlstate
  message)

(defun parse-routine-type (p)
  "Read a routine signature's expression type; PostgreSQL discards its typmod."
  (values (parse-cast-type p)))

(defun parse-routine-output-type (p)
  "Read an OUT type, including the catalog tree type used in native record signatures."
  (let* ((position (sql-parser-pos p))
         (name (when (eq (pkind p) :ident) (pident p))))
    (when (and (equal name "pg_catalog") (match-punct p #\.))
      (setf name (pident p)))
    (if (equal name "pg_node_tree")
        :pg-node-tree
        (progn
          (setf (sql-parser-pos p) position)
          (parse-routine-type p)))))

(defun parse-routine-parameter-mode (p)
  (cond ((match-kw p "in") (if (match-kw p "out") :inout :in))
        ((match-kw p "out") :out)
        ((match-kw p "inout") :inout)
        ((match-kw p "variadic") :variadic)))

(defun parse-routine-parameter (p reference-p type-reader &optional missing-ok aggregate-p)
  "Read a parameter type, with an optional name and mode."
  (let* ((mode (parse-routine-parameter-mode p))
         (start (sql-parser-pos p))
         (type-start start)
         (type (handler-case (funcall (cond (reference-p type-reader)
                                            ((eq mode :variadic) #'read-routine-signature-type)
                                            ((eq mode :out) #'parse-routine-output-type)
                                            (t type-reader))
                                      p)
                 (pg-error (condition)
                   (when (and missing-ok
                              (or (punct-p p #\,) (punct-p p #\)))
                              (not (string= (pg-error-sqlstate condition) "42601")))
                     (error condition))
                   nil)))
         (name nil))
    (unless (and type
                 (or (punct-p p #\,) (punct-p p #\))
                     (kw-p p "default") (op-p p "=")
                     (and aggregate-p (kw-p p "order"))))
      (setf (sql-parser-pos p) start
            name (pident p)
            mode (or mode (parse-routine-parameter-mode p))
            type-start (sql-parser-pos p)
            type (funcall (cond (reference-p type-reader)
                                ((eq mode :variadic) #'read-routine-signature-type)
                                ((eq mode :out) #'parse-routine-output-type)
                                (t type-reader))
                          p)))
    (values (list name type (when (and (not reference-p)
                                       (or (match-kw p "default") (match-op p "=")))
                              (parse-expr p)))
            mode type-start)))

(defun routine-reference-type-name (p start type)
  "Render an admitted TypeName as PostgreSQL does in missing routine notices."
  (let* ((tokens (sql-parser-tokens p))
         (name (token-value (svref tokens start)))
         (qualified-p (equal (token-value (svref tokens (1+ start))) "."))
         (element-type (sql-array-element-type type)))
    (with-output-to-string (stream)
      (cond
        ((and (not qualified-p) (not (token-quoted-p (svref tokens start)))
              (member name '("int" "integer" "smallint" "bigint" "boolean"
                             "real" "float" "double" "numeric" "decimal"
                             "time" "timestamp" "interval" "bit" "varchar" "json"
                             "char" "character" "nchar" "national")
                      :test #'string=))
         (format stream "pg_catalog.~a" (sql-type-catalog-name (or element-type type))))
        (t
         (write-string name stream)
         (loop for i from (1+ start) below (sql-parser-pos p) by 2
               while (equal (token-value (svref tokens i)) ".")
               do (format stream ".~a" (token-value (svref tokens (1+ i)))))))
      (when element-type (write-string "[]" stream)))))

(defun parse-routine-parameters (p &key reference-p drop-p notice-type-names-p)
  "Read declarations or reference inputs, optionally retaining notice spellings."
  (let ((type-reader (cond (drop-p #'parse-drop-signature-argument-type)
                           (reference-p #'parse-regprocedure-argument-type)
                           (t #'parse-routine-type))))
    (with-parens (p)
      (unless (punct-p p #\))
        (loop with parameters
              with notice-type-names
              with modes
              with marked-p
              do (multiple-value-bind (parameter mode type-start)
                     (parse-routine-parameter p reference-p type-reader drop-p)
                   (when (and reference-p mode) (setf marked-p t))
                   (unless (and reference-p (eq mode :out))
                     (push parameter parameters)
                     (unless reference-p (push (or mode :in) modes))
                     (when notice-type-names-p
                       (push (unless (drop-argument-type-issue-p (second parameter))
                               (routine-reference-type-name p type-start (second parameter)))
                             notice-type-names))))
              while (match-punct p #\,)
              finally (return (values (nreverse parameters) (nreverse notice-type-names)
                                      (when (find-if (lambda (mode) (not (eq mode :in))) modes)
                                        (nreverse modes))
                                      marked-p)))))))

(defun parse-routine-option (p)
  (cond ((match-kw p "as") (values :source (parse-string-literal p)))
        ((match-kw p "language")
         (values :language (if (eq (pkind p) :string) (parse-string-literal p) (pident p))))
        ((match-kw p "strict") (values :strict t))
        ((match-kw p "returns")
         (expect-kw p "null")
         (expect-kw p "on")
         (expect-kw p "null")
         (expect-kw p "input")
         (values :strict t))
        ((match-kw p "called")
         (expect-kw p "on")
         (expect-kw p "null")
         (expect-kw p "input")
         (values :strict nil))
        ((match-kw p "immutable") (values :volatility :immutable))
        ((match-kw p "stable") (values :volatility :stable))
        ((match-kw p "volatile") (values :volatility :volatile))
        ((match-kw p "leakproof") (values :leakproof t))
        ((match-kw p "not")
         (expect-kw p "leakproof")
         (values :leakproof nil))
        ((match-kw p "parallel")
         (values :parallel (pident p)))
        ((match-kw p "cost") (values :cost (parse-signed-row-count-literal p)))
        ((match-kw p "rows") (values :rows (parse-signed-row-count-literal p)))
        (t (syntax-error p "expected a function option"))))

(defvar *sql-atomic-body-depth* 0
  "Recursion depth of SQL-standard atomic routine bodies in the current parse.")

(defun parse-sql-routine-body (p)
  "Distinguish a RETURN expression from a possibly empty atomic statement list."
  (if (match-kw p "return")
      (list :return (parse-expr p))
      (let ((*sql-atomic-body-depth* (1+ *sql-atomic-body-depth*)))
        (when (> *sql-atomic-body-depth* 64)
          (ereport "54001" "SQL routine body nesting is too deep"))
        (expect-kw p "begin")
        (expect-kw p "atomic")
        (list :atomic
              (loop until (match-kw p "end")
                    unless (match-punct p #\;)
                      collect (prog1 (if (match-kw p "return")
                                         (list :type :return :expr (parse-expr p))
                                         (parse-statement p))
                                (expect-punct p #\;)))))))

(defun parse-create-function (p replace-p &optional procedure-p)
  (let ((name (parse-routine-ddl-name p)))
    (multiple-value-bind (parameters notice-types modes) (parse-routine-parameters p)
      (declare (ignore notice-types))
      (let* ((position (sql-parser-pos p))
             (returns-p (unless procedure-p
                          (when (match-kw p "returns")
                            (if (and modes (kw-p p "null"))
                                (progn (setf (sql-parser-pos p) position) nil)
                                t))))
             (table-p (and returns-p (match-kw p "table")))
             (returns-set-p (and returns-p (or table-p (match-kw p "setof"))))
             (fields (cond ((some (lambda (mode) (member mode '(:out :inout))) modes)
                            (when table-p
                              (ereport "42601" "OUT and INOUT arguments aren't allowed in TABLE functions"))
                            (loop for (name type) in parameters for mode in modes
                                  when (member mode '(:out :inout)) collect (list name type)))
                           (table-p
                            (with-parens (p)
                              (loop collect (list (pident p) (parse-routine-type p))
                                    while (match-punct p #\,))))))
             (inferred (cond (procedure-p (if fields :record :void))
                             ((rest fields) :record)
                             (fields (second (first fields)))))
             (declared (when (and returns-p (not table-p)) (parse-cast-type p t)))
             (options nil))
        (unless (or inferred declared) (expect-kw p "returns"))
        (when (and declared inferred (not (eq inferred declared)))
          (ereport "42P13" "function result type must be ~a because of OUT parameters"
                   (sql-format-type-name inferred -1)))
        (loop until (or (at-eof-p p) (punct-p p #\;)
                        (kw-p p "return") (kw-p p "begin"))
              do (multiple-value-bind (option value) (parse-routine-option p)
                   (push (cons option value) options)))
        (let ((body (when (or (kw-p p "return") (kw-p p "begin"))
                      (parse-sql-routine-body p))))
          (list :type :create-function :name name :parameters parameters :parameter-modes modes
                :result-type (or declared inferred) :result-fields fields :returns-set-p returns-set-p
                :replace replace-p :procedure-p procedure-p :options (nreverse options) :sql-body body))))))

(defun parse-aggregate-reference-parameters (p)
  "Read catalog input parameters from an ordinary or ordered-set aggregate reference."
  (labels ((read-list ()
             (loop
               collect (multiple-value-list
                        (parse-routine-parameter p t #'parse-regprocedure-argument-type nil t))
               while (match-punct p #\,))))
    (with-parens (p)
      (unless (or (punct-p p #\)) (match-op p "*"))
        (let* ((direct (unless (kw-p p "order") (read-list)))
               (ordered (when (match-kw p "order")
                          (expect-kw p "by")
                          (read-list)))
               (last-direct (car (last direct))))
          ;; The C grammar represents the paired VARIADIC parameters as one pg_proc input.
          (when (and ordered (eq (second last-direct) :variadic))
            (let ((first-ordered (first ordered)))
              (unless (and (null (rest ordered)) (eq (second first-ordered) :variadic)
                           (equal (second (first last-direct)) (second (first first-ordered))))
                (ereport "0A000" "an ordered-set aggregate with a VARIADIC direct argument must have one VARIADIC aggregated argument of the same data type")))
            (setf ordered nil))
          (loop for (parameter mode) in (append direct ordered)
                unless (eq mode :out) collect parameter))))))

(defun parse-routine-reference-signature (p &optional drop-p notice-type-names-p all-arguments-p aggregate-p)
  (multiple-value-bind (name name-parts) (parse-routine-ddl-name p)
    (let ((specified-p (punct-p p #\()))
      (multiple-value-bind (parameters notice-type-names modes marked-p)
          (when specified-p
            (if aggregate-p
                (parse-aggregate-reference-parameters p)
                (parse-routine-parameters p :reference-p t :drop-p drop-p
                                            :notice-type-names-p notice-type-names-p)))
        (declare (ignore modes))
        (let ((signature (list name specified-p (mapcar #'second parameters))))
          (when (and all-arguments-p parameters (not marked-p))
            (setf signature (nconc signature (list t))))
          (values signature
                  (when notice-type-names-p
                    (cons (format nil "~{~a~^.~}" name-parts) notice-type-names))))))))

(defun parse-comment-on-routine (p)
  (expect-kw p "on")
  (let* ((kind (cond ((match-kw p "function") :function)
                     ((match-kw p "routine") :routine)
                     ((match-kw p "procedure") :procedure)
                     (t (syntax-error p "expected FUNCTION, PROCEDURE, or ROUTINE"))))
         (signature (parse-routine-reference-signature p nil nil (member kind '(:routine :procedure)))))
    (expect-kw p "is")
    (list :type :comment-function :signature signature
          :routine-p (eq kind :routine) :procedure-p (eq kind :procedure)
          :description (unless (match-kw p "null") (parse-string-literal p)))))

(defun parse-drop-function (p &optional routine-p procedure-p)
  (let* ((if-exists (when (match-kw p "if") (expect-kw p "exists") t))
         (notice-signatures nil)
         (signatures
           (loop collect (multiple-value-bind (signature notice-signature)
                             (parse-routine-reference-signature p t if-exists (or routine-p procedure-p))
                           (when notice-signature (push notice-signature notice-signatures))
                           signature)
                 while (match-punct p #\,)))
         (cascade (match-kw p "cascade")))
    (unless cascade (match-kw p "restrict"))
    (list* :type :drop-function :signatures signatures :if-exists if-exists :cascade cascade
           (append (when routine-p (list :routine-p t))
                   (when procedure-p (list :procedure-p t))
                   (when if-exists (list :notice-signatures (nreverse notice-signatures)))))))

(defun parse-create (p)
  (cond
    ((match-kw p "role") (parse-role-options p :create-role))
    ((match-kw p "sequence") (parse-create-sequence p))
    ((match-kw p "publication") (parse-create-publication p))
    ((match-kw p "table") (parse-create-table p))
    ((match-kw p "view") (parse-create-view p nil))
    ((match-kw p "function") (parse-create-function p nil))
    ((match-kw p "procedure") (parse-create-function p nil t))
    ((match-kw p "or")
     (expect-kw p "replace")
     (cond ((match-kw p "function") (parse-create-function p t))
           ((match-kw p "procedure") (parse-create-function p t t))
           ((match-kw p "view") (parse-create-view p t))
           (t (syntax-error p "expected FUNCTION, PROCEDURE, or VIEW"))))
    ((match-kw p "unique")
     (expect-kw p "index")
     (parse-create-index p t))
    ((match-kw p "index") (parse-create-index p nil))
    (t
     (ereport "0A000" "unsupported CREATE statement"))))

(defun parse-create-sequence (p)
  (let* ((if-not-exists
           (when (match-kw p "if")
             (expect-kw p "not")
             (expect-kw p "exists")
             t))
         (target (multiple-value-list (parse-public-ddl-relation-name p)))
         (name (first target))
         (increment 1)
         (start nil)
         (minimum nil)
         (maximum nil))
    (loop while (and (not (at-eof-p p)) (not (punct-p p #\;)))
          do (cond
               ((match-kw p "increment")
                (match-kw p "by")
                (setf increment (parse-signed-integer-literal p)))
               ((match-kw p "start")
                (match-kw p "with")
                (setf start (parse-signed-integer-literal p)))
               ((match-kw p "minvalue")
                (setf minimum (parse-signed-integer-literal p)))
               ((match-kw p "maxvalue")
                (setf maximum (parse-signed-integer-literal p)))
               (t (ereport "0A000" "unsupported CREATE SEQUENCE option"))))
    (unless (and (/= increment 0)
                 (<= +int8-min+ increment +int8-max+))
      (ereport "22023" "sequence increment must be a nonzero int8"))
    (multiple-value-bind (default-minimum default-maximum)
        (sequence-default-limits increment)
      (setf minimum (or minimum default-minimum)
            maximum (or maximum default-maximum)
            start (or start (if (plusp increment) minimum maximum)))
      (unless (and (sequence-value-range-p minimum)
                   (sequence-value-range-p maximum)
                   (sequence-value-range-p start)
                   (<= minimum start maximum))
        (ereport "22023" "sequence start and bounds must be valid int8 values")))
    (list* :type :create-sequence :name name :if-not-exists if-not-exists
           :start start :increment increment :min minimum :max maximum
           (when (second target) (list :schema (second target))))))

(defun parse-publication-actions (text)
  "Read the publish option's identifier list, as SplitIdentifierString does in C."
  (let* ((parser (make-sql-parser :tokens (tokenize text)))
         (actions nil))
    (unless (at-eof-p parser)
      (loop
        (let* ((name (pident parser))
               (action (cdr (assoc name '(("insert" . :insert) ("update" . :update)
                                          ("delete" . :delete) ("truncate" . :truncate))
                                   :test #'string=))))
          (unless action
            (ereport "42601" "unrecognized value for publication option publish: ~s" name))
          (pushnew action actions))
        (unless (match-punct parser #\,) (return))))
    (unless (at-eof-p parser)
      (syntax-error parser "invalid list syntax in publication option publish"))
    (loop for action in '(:insert :update :delete :truncate)
          when (member action actions) collect action)))

(defun parse-publication-options (p)
  "Parse the supported publication options; refuse unsupported semantics."
  (with-parens (p)
    (let ((actions nil)
          (publish-seen nil))
      (loop
        (let ((name (pident p)))
          (unless (string= name "publish")
            (ereport "0A000" "unsupported publication parameter ~s" name))
          (when publish-seen
            (ereport "42601" "conflicting or redundant publication options"))
          (setf publish-seen t)
          (expect-op p "=")
          (setf actions (parse-publication-actions (parse-string-literal p))))
        (unless (match-punct p #\,) (return)))
      actions)))

(defun parse-create-publication (p)
  (let ((name (pident p))
        (all-tables-p nil)
        (tables '())
        (sequences nil))
    (expect-kw p "for")
    (if (match-kw p "all")
        (cond ((match-kw p "tables") (setf all-tables-p t))
              ((match-kw p "sequences") (setf sequences :all))
              (t (syntax-error p "expected TABLES or SEQUENCES")))
        (progn
          (expect-kw p "table")
          (setf tables (parse-publication-table-list p))))
    (when (match-kw p "sequences")
      (when sequences (syntax-error p "sequences specified more than once"))
      (setf sequences (parse-publication-sequence-list p)))
    (let ((ast (list :type :create-publication :name name :all-tables-p all-tables-p
                     :tables tables :sequences sequences)))
      (when (match-kw p "with")
        (setf (getf ast :publish-actions) (parse-publication-options p)))
      ast)))

(defun parse-publication-table-list (p)
  (loop collect
        (let ((table (parse-mutation-relation-identifier p))
              (filter nil))
          (when (match-kw p "where")
            (setf filter (with-parens (p) (parse-expr p))))
          (list :name table :filter filter))
        while (match-punct p #\,)))

(defun parse-publication-sequence-list (p)
  (if (match-kw p "all")
      :all
      (with-parens (p)
        (loop collect (parse-mutation-relation-identifier p)
              while (match-punct p #\,)))))

(defun normalize-create-table-constraints (constraints)
  "Merge equivalent index keys, taking names in declaration order."
  (let* ((primary (find :primary constraints :key (lambda (c) (getf c :kind))))
         (keys (make-hash-table :test #'equal))
         (result (when primary (list primary))))
    (when primary
      (setf (gethash (list (getf primary :columns) (getf primary :include) nil) keys) primary))
    (dolist (constraint constraints)
      (cond
        ((eq constraint primary))
        ((eq (getf constraint :kind) :unique)
         (let* ((signature (list (getf constraint :columns) (getf constraint :include)
                                 (getf constraint :nulls-not-distinct)))
                (prior (gethash signature keys)))
           (if prior
               (unless (getf prior :name)
                 (setf (getf prior :name) (getf constraint :name)))
               (progn
                 (setf (gethash signature keys) constraint)
                 (push constraint result)))))
        (t (push constraint result))))
    (nreverse result)))

(defun autovacuum-table-option-key (name)
  (or (find name +autovacuum-table-option-keys+
            :key (lambda (key) (string-downcase (symbol-name key))) :test #'string=)
      (ereport "22023" "unrecognized table parameter ~s" name)))

(defun parse-autovacuum-numeric-option-text (p name)
  "Collect signed numeric tokens or a quoted value for reloption conversion."
  (let ((sign (cond ((match-op p "-") "-") ((match-op p "+") "+"))))
    (unless (or (member (pkind p) '(:integer :numeric))
                (and (null sign) (eq (pkind p) :string)))
      (ereport "22023" "invalid numeric value for table parameter ~s" name))
    (let ((text (prog1 (princ-to-string (pval p)) (pnext p))))
      (if sign (concatenate 'string sign text) text))))

(defun parse-autovacuum-integer-option (p name)
  "Use PostgreSQL's base-zero parsing and rounding, with no unit suffix."
  (let ((text (parse-autovacuum-numeric-option-text p name)))
    (handler-case
        (multiple-value-bind (number suffix) (port-numeric-prefix text)
          (when (zerop (length suffix)) (return-from parse-autovacuum-integer-option (round number))))
      (error () nil))
    (ereport "22023" "invalid integer value for table parameter ~s" name)))

(defun parse-autovacuum-table-option-value (p name key)
  (case key
    (:autovacuum_enabled
     (let ((text (if (eq (pkind p) :ident)
                     (prog1 (pval p) (pnext p))
                     (parse-autovacuum-numeric-option-text p name))))
       (handler-case (sql-cast-boolean-input text :trim-whitespace nil)
         (pg-error () (ereport "22023" "invalid Boolean value for table parameter ~s" name)))))
    ((:autovacuum_analyze_scale_factor :autovacuum_vacuum_scale_factor :autovacuum_vacuum_insert_scale_factor)
     (let* ((text (parse-autovacuum-numeric-option-text p name))
            (value (handler-case (sql-float-input text :float8)
                     (pg-error ()
                       (ereport "22023" "invalid scale factor for table parameter ~s" name)))))
       (unless (valid-autovacuum-option-value-p key value)
         (ereport "22023" "table parameter ~s must be between 0 and 100" name))
       value))
    (otherwise
     (let ((value (parse-autovacuum-integer-option p name)))
       (unless (valid-autovacuum-option-value-p key value)
         (ereport "22023" "table parameter ~s is out of range" name))
       value))))

(defun parse-autovacuum-table-options (p &key alter-p reset-p)
  "Return typed options or RESET keys. For ALTER SET also return a heap-only
option addressed to TOAST. ATExecSetRelOptions validates it only when the
table actually has TOAST storage. Never put it in the stored options."
  (with-parens (p)
    (let ((options nil) (keys nil) (invalid-toast nil))
      (loop
        (let* ((first-name (pident p))
               (namespace (when (match-punct p #\.) first-name))
               (name (if namespace (pident p) first-name))
               (value-key (autovacuum-table-option-key name))
               (key (cond ((null namespace) value-key)
                          ((string= namespace "toast") (cdr (assoc value-key +toast-autovacuum-option-keys+)))
                          (t (ereport "22023" "unrecognized table parameter ~a.~a" namespace name)))))
          (cond
            ((null key)
             (unless alter-p (ereport "22023" "unrecognized table parameter toast.~a" name))
             (unless reset-p
               (setf invalid-toast (or invalid-toast name))
               (when (match-op p "=")
                 (if (eq (pkind p) :ident) (pnext p)
                     (parse-autovacuum-numeric-option-text p name)))))
            (reset-p (pushnew key keys))
            (t
             (when (member key keys)
               (ereport "22023" "table parameter ~s specified more than once" name))
             (push key keys)
             (setf (getf options key)
                   (cond ((match-op p "=") (parse-autovacuum-table-option-value p name value-key))
                         ((eq value-key :autovacuum_enabled) t)
                         (t (ereport "22023" "missing value for table parameter ~s" name)))))))
        (unless (match-punct p #\,)
          (return (values (if reset-p keys options) invalid-toast)))))))

(defun merge-not-null-constraint-name (prior name)
  (when (and prior name (not (equal prior name)))
    (ereport "42601" "conflicting not-null constraint names ~s and ~s" prior name))
  (or prior name))

(defun normalize-table-not-null-constraints (table columns constraints)
  "Merge table-level NOT NULL declarations into their column definitions."
  (loop for constraint in constraints
        if (eq (getf constraint :kind) :not-null)
          do (let* ((name (getf constraint :column))
                    (column (find name columns :key (lambda (item) (getf item :name)) :test #'equal))
                    (constraint-name (getf constraint :name)))
               (unless column
                 (ereport "42703" "column ~s of relation ~s does not exist" name table))
               (setf (getf column :notnull) t
                     (getf column :notnull-name)
                     (merge-not-null-constraint-name (getf column :notnull-name) constraint-name)))
        else collect constraint))

(defun parse-range-column (p)
  (expect-kw p "by")
  (unless (match-kw p "range")
    (ereport "0A000" "only RANGE partitioning is supported"))
  (with-parens (p)
    (unless (eq (pkind p) :ident)
      (ereport "0A000" "partition expression keys are not supported"))
    (prog1 (pident p)
      (unless (punct-p p #\))
        (ereport "0A000" "RANGE partitioning requires a single column")))))

(defun parse-range-endpoint (p)
  (with-parens (p)
    (prog1 (cond ((match-kw p "minvalue") :minvalue)
                 ((match-kw p "maxvalue") :maxvalue)
                 (t (parse-expr p)))
      (when (punct-p p #\,)
        (ereport "0A000" "RANGE partition bounds require one value")))))

(defun parse-partition-bound (p)
  (when (kw-p p "default")
    (ereport "0A000" "DEFAULT partitions are not supported"))
  (expect-kw p "for")
  (expect-kw p "values")
  (unless (match-kw p "from")
    (ereport "0A000" "only RANGE partition bounds are supported"))
  (let ((lower (parse-range-endpoint p)))
    (expect-kw p "to")
    (list lower (parse-range-endpoint p))))

(defun parse-create-partition (p target if-not-exists)
  (expect-kw p "of")
  (let* ((parent (parse-public-ddl-relation p))
         (bound (parse-partition-bound p)))
    (when (kw-p p "partition")
      (ereport "0A000" "subpartitioning is not supported"))
    (list :type :create-table :name (first target) :schema (second target)
          :if-not-exists if-not-exists :partition-of parent :partition-bound bound
          :autovacuum-options (when (match-kw p "with") (parse-autovacuum-table-options p)))))

(defun parse-create-table (p)
  (let* ((if-not-exists
           (when (match-kw p "if")
             (expect-kw p "not")
             (expect-kw p "exists")
             t))
         (target (multiple-value-list (parse-public-ddl-relation-name p)))
         (name (first target))
         (columns '())
         (constraints '()))
    (when (match-kw p "partition")
      (return-from parse-create-table (parse-create-partition p target if-not-exists)))
    (expect-punct p #\()
    (loop
      (if (or (kw-p p "primary") (kw-p p "unique") (kw-p p "constraint") (kw-p p "check")
              (kw-p p "foreign") (kw-p p "not"))
          (push (parse-table-constraint p) constraints)
          (multiple-value-bind (column keys) (parse-column-def p)
            (push column columns)
            (dolist (key keys) (push key constraints))))
      (unless (match-punct p #\,)
        (return)))
    (expect-punct p #\))
    (setf columns (nreverse columns))
    (let ((result (list :type :create-table
                        :name name
                        :if-not-exists if-not-exists
                        :columns columns
                        :constraints (normalize-create-table-constraints
                                      (normalize-table-not-null-constraints name columns (nreverse constraints))))))
      (when (second target) (setf (getf result :schema) (second target)))
      (when (match-kw p "partition")
        (setf (getf result :partition-key) (parse-range-column p)))
      (when (match-kw p "with")
        (setf (getf result :autovacuum-options) (parse-autovacuum-table-options p)))
      result)))

(defun parser-expression-sql (p start)
  "Render a consumed token span without retaining the original statement."
  (format nil "~{~a~^ ~}"
          (loop for i from start below (sql-parser-pos p) for token = (svref (sql-parser-tokens p) i)
                collect (case (token-kind token)
                          (:ident (if (token-quoted-p token)
                                      (catalog-sql-quote-ident (token-value token))
                                      (token-value token)))
                          (:string (catalog-sql-literal (token-value token)))
                          (:integer (format nil "~d" (token-value token)))
                          (:bit-string (concatenate 'string (subseq (token-value token) 0 1)
                                                    (catalog-sql-literal (subseq (token-value token) 1))))
                          (otherwise (token-value token))))))

(defvar *column-default-start* nil
  "Token index of the current column DEFAULT, whose outer COLLATE belongs to the column.")

(defun column-default-collation-p (p)
  "Distinguish a column clause from COLLATE inside a nested default expression."
  (when *column-default-start*
    (let ((depth 0)
          (tokens (sql-parser-tokens p)))
      (loop for index from *column-default-start* below (sql-parser-pos p)
            for token = (aref tokens index)
            for value = (token-value token)
            do (cond ((eq (token-kind token) :punct)
                      (cond ((member value '("(" "[") :test #'equal) (incf depth))
                            ((member value '(")" "]") :test #'equal) (decf depth))))
                     ((and (eq (token-kind token) :ident) (not (token-quoted-p token)))
                      (cond ((equal value "case") (incf depth))
                            ((equal value "end") (decf depth))))))
      (zerop depth))))

(defun parse-stored-expression (p &optional column-default-p)
  (let* ((start (sql-parser-pos p))
         (*column-default-start* (and column-default-p start))
         ;; CREATE column DEFAULT uses gram.y's b_expr. A following NOT NULL
         ;; belongs to the column, while parentheses admit a full a_expr.
         (expression (if column-default-p (parse-comparison p t) (parse-expr p))))
    (values expression (parser-expression-sql p start))))

(defun parse-check-body (p &optional name)
  (expect-punct p #\()
  (multiple-value-bind (expression sql) (parse-stored-expression p)
    (expect-punct p #\))
    (list :kind :check :name name :expression expression :sql sql)))

(defun parse-foreign-key-action (p)
  (cond ((match-kw p "cascade") :cascade)
        ((match-kw p "restrict") :restrict)
        ((match-kw p "no") (expect-kw p "action") :no-action)
        ((match-kw p "set")
         (cond ((match-kw p "null") :set-null)
               ((match-kw p "default") :set-default)
               (t (syntax-error p))))
        (t (syntax-error p))))

(defun parse-foreign-key-reference (p name columns)
  "Parse the common clause after REFERENCES in column and table constraints."
  (let* ((table (parse-public-ddl-relation p))
         (target-columns (when (punct-p p #\()
                           (with-parens (p) (parse-ident-list p))))
         (options nil))
    (flet ((record (key value)
             (when (get-properties options (list key))
               (syntax-error p "repeated foreign key option"))
             (setf options (list* key value options))))
      (loop
        (cond
          ((match-kw p "match")
           (record :match-type
                   (cond ((match-kw p "simple") :simple)
                         ((match-kw p "full") :full)
                         ((match-kw p "partial") :partial)
                         (t (syntax-error p)))))
          ((match-kw p "on")
           (let ((key (cond ((match-kw p "update") :update-action)
                            ((match-kw p "delete") :delete-action)
                            (t (syntax-error p)))))
             (record key (parse-foreign-key-action p))))
          ((match-kw p "deferrable") (record :deferrable t))
          ((let ((start (sql-parser-pos p)))
             (when (match-kw p "not")
               (or (match-kw p "deferrable")
                   (progn (setf (sql-parser-pos p) start) nil))))
           (record :deferrable nil))
          ((match-kw p "initially")
           (record :initially-deferred
                   (cond ((match-kw p "deferred") t)
                         ((match-kw p "immediate") nil)
                         (t (syntax-error p)))))
          (t (return)))))
    (when (getf options :initially-deferred)
      (when (and (get-properties options '(:deferrable)) (not (getf options :deferrable)))
        (syntax-error p "INITIALLY DEFERRED constraint must be DEFERRABLE"))
      (setf (getf options :deferrable) t))
    (list* :kind :foreign-key :name name :columns columns
           :referenced-table table :referenced-columns target-columns options)))

(defun parse-column-def (p)
  (let* ((name (pident p)) (type nil) (typmod -1))
    (multiple-value-setq (type typmod) (parse-type p))
    (when (match-punct p #\[)
      (unless (heap-varlena-array-element-type (sql-array-type type))
        (ereport "0A000" "array storage for type ~a is not supported" type))
      (expect-punct p #\])
      (loop while (match-punct p #\[) do (expect-punct p #\]))
      (setf type (sql-array-type type)))
    (let ((notnull nil) (notnull-name nil) (primary nil)
                        (default-expression nil) (default-sql nil) (checks nil) (constraint-name nil)
                        (keys nil) (collation nil))
      (loop
        (cond
          ((match-kw p "collate")
           (when constraint-name (syntax-error p))
           (when collation (ereport "42601" "multiple COLLATE clauses not allowed"))
           (setf collation (multiple-value-list (parse-collation-name p))))
          ((match-kw p "constraint")
           (when constraint-name (syntax-error p))
           (setf constraint-name (pident p)))
          ((match-kw p "not")
           (expect-kw p "null")
           (setf notnull t notnull-name (merge-not-null-constraint-name notnull-name constraint-name) constraint-name nil))
          ((match-kw p "null") (setf constraint-name nil))
          ((match-kw p "primary")
           (expect-kw p "key")
           (when primary (ereport "42P16" "multiple primary keys for one column are not allowed"))
           (push (list :kind :primary :name constraint-name :columns (list name)) keys)
           (setf primary t notnull t constraint-name nil))
          ((match-kw p "unique")
           (push (list :kind :unique :name constraint-name :columns (list name)
                       :nulls-not-distinct (parse-unique-null-treatment p))
                 keys)
           (setf constraint-name nil))
          ((match-kw p "default")
           (when default-expression (ereport "42601" "multiple default values specified"))
           (multiple-value-setq (default-expression default-sql) (parse-stored-expression p t))
           (setf constraint-name nil))
          ((match-kw p "check")
           (push (parse-check-body p constraint-name) checks)
           (setf constraint-name nil))
          ((match-kw p "references")
           (push (parse-foreign-key-reference p constraint-name (list name)) keys)
           (setf constraint-name nil))
          (t (when constraint-name (syntax-error p)) (return))))
      (values
       (list* :name name :type type :typmod typmod :notnull notnull :notnull-name notnull-name
              :default-expression default-expression :default-sql default-sql
              :checks (nreverse checks) (when collation (list :collation collation)))
       (nreverse keys)))))

(defun parse-float-type (p)
  "Resolve SQL FLOAT precision to float4 or float8 as gram.y does."
  (if (match-punct p #\()
      (with-parens (p :opening-consumed t)
        (let ((precision (parse-integer-literal p)))
          (unless (<= 1 precision 53)
            (ereport "22023" "precision for type float must be at least 1 bit and less than 54 bits"))
          (if (<= precision 24) :float4 :float8)))
      :float8))

(defun parse-temporal-type (p with-zone with-zone-type without-zone-type
                            &optional reject-negative-message)
  "Resolve TIME or TIMESTAMP precision and optional WITH/WITHOUT TIME ZONE."
  (let ((typmod (if (match-punct p #\()
                    (with-parens (p :opening-consumed t)
                      (let ((precision (parse-integer-literal p)))
                        (when (and reject-negative-message (minusp precision))
                          (ereport "22023" "~a" reject-negative-message))
                        (min precision 6)))
                    -1)))
    (cond ((match-kw p "with") (expect-kw p "time") (expect-kw p "zone") (setf with-zone t))
          ((match-kw p "without") (expect-kw p "time") (expect-kw p "zone") (setf with-zone nil)))
    (values (if with-zone with-zone-type without-zone-type) typmod)))

(defun parse-time-type (p &optional with-zone)
  "Resolve TIME precision and its explicit time zone clause."
  (parse-temporal-type p with-zone :timetz :time "time precision must not be negative"))

(defun parse-timestamp-type (p &optional with-zone)
  "Resolve TIMESTAMP precision and optional WITH/WITHOUT TIME ZONE."
  (parse-temporal-type p with-zone :timestamptz :timestamp))

(defun parse-interval-typmod (p)
  "Parse SQL interval field ranges and fractional second precision."
  (labels ((precision ()
             (with-parens (p)
               (let ((value (parse-signed-integer-literal p)))
                 (when (minusp value) (ereport "22023" "interval precision must not be negative"))
                 (min value 6))))
           (field ()
             (cond ((match-kw p "year") :year) ((match-kw p "month") :month)
                   ((match-kw p "day") :day) ((match-kw p "hour") :hour)
                   ((match-kw p "minute") :minute) ((match-kw p "second") :second))))
    (when (punct-p p #\()
      (return-from parse-interval-typmod (sql-interval-typmod #x7fff (precision))))
    (let ((start (field)))
      (unless start (return-from parse-interval-typmod -1))
      (let* ((end (and (match-kw p "to")
                       (or (field) (syntax-error p "expected interval field"))))
             (range (sql-interval-range-mask start end))
             (fraction (if (and (eq (or end start) :second) (punct-p p #\())
                           (precision) #xffff)))
        (unless range (syntax-error p "invalid interval field range"))
        (sql-interval-typmod range fraction)))))

(defparameter +sql-simple-storage-type-names+
  '(("bool" . :bool) ("uuid" . :uuid) ("int2" . :int2) ("date" . :date)
    ("int4" . :int4) ("int8" . :int8) ("float4" . :float4) ("float8" . :float8)
    ("text" . :text) ("name" . :name) ("bytea" . :bytea) ("inet" . :inet)
    ("oid" . :oid) ("xid" . :xid) ("xid8" . :xid8) ("oid8" . :oid8)
    ("pg_lsn" . :pg-lsn) ("regcollation" . :regcollation)
    ("json" . :json) ("jsonb" . :jsonb)))

(defparameter +sql-simple-storage-type-aliases+
  '(("boolean" . :bool) ("smallint" . :int2) ("int" . :int4) ("integer" . :int4)
    ("bigint" . :int8) ("real" . :float4)))

(defparameter +sql-simple-expression-only-type-names+
  '(("record" . :record) ("aclitem" . :aclitem) ("cstring" . :cstring)
    ("regtype" . :regtype) ("regclass" . :regclass) ("regnamespace" . :regnamespace)
    ("regproc" . :regproc) ("regprocedure" . :regprocedure) ("regoperator" . :regoperator)
    ("int2vector" . :int2vector) ("oidvector" . :oidvector)))

(defun lookup-sql-simple-type (name &key allow-aliases-p expression-p)
  (or (cdr (assoc name +sql-simple-storage-type-names+ :test #'string=))
      (and allow-aliases-p
           (cdr (assoc name +sql-simple-storage-type-aliases+ :test #'string=)))
      (and expression-p
           (cdr (assoc name +sql-simple-expression-only-type-names+ :test #'string=)))))

(defun parse-type (p)
  "Parse a scalar storage type and its modifier.
Qualified names use catalog cast syntax, with admission checked against the heap layout."
  (let ((next (pcur p 1)))
    (when (and (eq (pkind p) :ident) next (eq (token-kind next) :punct)
               (string= (token-value next) "."))
      (multiple-value-bind (type typmod) (parse-scalar-cast-type p)
        (unless (or (heap-varlena-type-p type)
                    (column-fixed-size (make-pg-column :type type)))
          (ereport "0A000" "unsupported storage type \"~a\"" (sql-type-display-name type)))
        (return-from parse-type (values type typmod)))))
  (when (token-quoted-p (pcur p))
    (let* ((name (pident p))
           (simple (lookup-sql-simple-type name)))
      (return-from parse-type
        (cond (simple (values simple -1))
              ((string= name "interval") (values :interval (parse-interval-generic-typmod p)))
              ((string= name "numeric") (values :numeric (parse-numeric-typmod p)))
              ((string= name "varchar") (values :varchar (parse-varchar-typmod p)))
              ((string= name "varbit") (values :varbit (parse-bit-typmod p -1)))
              ((string= name "bit") (values :bit (parse-bit-typmod p -1)))
              (t (ereport "0A000" "unsupported storage type \"~a\"" name))))))
  (let* ((kw (when (eq (pkind p) :ident) (pval p)))
         (simple (and kw (lookup-sql-simple-type kw :allow-aliases-p t))))
    (cond
      (simple (pnext p) (values simple -1))
      ((match-kw p "interval") (values :interval (parse-interval-typmod p)))
      ((match-kw p "time") (parse-time-type p))
      ((match-kw p "timetz") (parse-time-type p t))
      ((match-kw p "timestamp") (parse-timestamp-type p))
      ((match-kw p "timestamptz") (parse-timestamp-type p t))
      ((match-kw p "float") (values (parse-float-type p) -1))
      ((and (match-kw p "double") (progn (expect-kw p "precision") t))
       (values :float8 -1))
      ((or (match-kw p "numeric") (match-kw p "decimal"))
       (values :numeric (parse-numeric-typmod p)))
      ((match-kw p "varchar") (values :varchar (parse-varchar-typmod p)))
      ((match-kw p "varbit") (values :varbit (parse-bit-typmod p -1)))
      ((match-kw p "bit")
       (if (match-kw p "varying")
           (values :varbit (parse-bit-typmod p -1))
           (values :bit (parse-bit-typmod p 1))))
      ((match-kw p "character")
       (expect-kw p "varying")
       (values :varchar (parse-varchar-typmod p)))
      ((match-kw p "serial")
       (ereport "0A000" "type serial is not supported"))
      (t
       (ereport "0A000" "unsupported type \"~a\"" (pval p))))))

(defun parse-varchar-typmod (p)
  (if (match-punct p #\()
      (sql-varchar-typmod
       (with-parens (p :opening-consumed t)
         (parse-integer-literal p)))
      -1))

(defun parse-unique-null-treatment (p)
  "Parse optional NULLS [NOT] DISTINCT; return value and whether specified."
  (if (match-kw p "nulls")
      (let ((not-distinct (match-kw p "not")))
        (expect-kw p "distinct")
        (values not-distinct t))
      (values nil nil)))

(defun parse-index-include (p ast)
  "Read optional non-key columns after an index or constraint key list."
  (when (match-kw p "include")
    (setf (getf ast :include)
          (with-parens (p)
            (loop do (when (punct-p p #\()
                       (ereport "0A000" "expressions are not supported in included columns"))
                  collect (pident p)
                  while (match-punct p #\,)))))
  ast)

(defun parse-table-constraint (p)
  (let ((cname nil))
    (when (match-kw p "constraint")
      (setf cname (pident p)))
    (cond
      ((match-kw p "check") (parse-check-body p cname))
      ((match-kw p "not")
       (expect-kw p "null")
       (list :kind :not-null :name cname :column (pident p)))
      ((match-kw p "foreign")
       (expect-kw p "key")
       (let ((columns (with-parens (p) (parse-ident-list p))))
         (expect-kw p "references")
         (parse-foreign-key-reference p cname columns)))
      ((match-kw p "primary")
       (expect-kw p "key")
       (parse-index-include p (list :kind :primary :name cname
                                    :columns (with-parens (p) (parse-ident-list p)))))
      ((match-kw p "unique")
       (let ((nulls-not-distinct (parse-unique-null-treatment p)))
         (parse-index-include p (list :kind :unique :name cname
                                      :columns (with-parens (p) (parse-ident-list p))
                                      :nulls-not-distinct nulls-not-distinct))))
      (t
       (ereport "0A000" "unsupported table constraint")))))

(defun parse-index-key (p)
  "Read a column name, a function call, or a parenthesized expression."
  (if (match-punct p #\()
      (prog1 (parse-expr p) (expect-punct p #\)))
      (let* ((quoted-p (token-quoted-p (pcur p)))
             (name (pident p)))
        (cond ((match-punct p #\.)
               (let ((function (pident p)))
                 (expect-punct p #\()
                 (parse-function-call p function name nil t)))
              ((match-punct p #\()
               (parse-function-call p name nil nil t quoted-p))
              (t name)))))

(defun parse-index-method (p)
  (if (match-kw p "using")
      (let* ((name (pident p))
             (method (find-if (lambda (am) (string= name (string-downcase (index-am-name am))))
                              +index-access-methods+)))
        (unless method (ereport "42704" "access method ~s does not exist" name))
        (index-am-name method))
      :btree))

(defun parse-brin-pages-per-range (p)
  "Read the single supported BRIN option, including the quoted pg_get_indexdef form."
  (with-parens (p)
    (let ((name (pident p)))
      (unless (string= name "pages_per_range")
        (ereport "22023" "unrecognized parameter ~s" name))
      (expect-op p "=")
      (let ((value (if (eq (pkind p) :string)
                       (let ((text (parse-string-literal p)))
                         (when (and (plusp (length text)) (every #'digit-char-p text))
                           (parse-integer text)))
                       (parse-signed-integer-literal p))))
        (unless (valid-pages-per-range-p value)
          (ereport "22023" "pages_per_range must be between 1 and 131072"))
        value))))

(defun parse-lossy-index-definition (p ast method)
  (when (or (getf ast :unique) (getf ast :concurrently))
    (ereport "0A000" "only ordinary nonunique indexes are supported for ~a" (string-downcase method)))
  (setf (getf ast :method) method)
  (with-parens (p)
    (let ((key (parse-index-key p)))
      (unless (stringp key)
        (ereport "0A000" "this access method requires a plain column"))
      (setf (getf ast :columns) (list key)))
    (when (and (eq (pkind p) :ident) (not (or (kw-p p "asc") (kw-p p "desc"))))
      (let* ((name (pident p))
             (schema (when (match-punct p #\.) name))
             (class (if schema (pident p) name)))
        (unless (and (or (not schema) (string= schema "pg_catalog"))
                     (named-lossy-index-class method class))
          (ereport "42704" "operator class ~@[~a.~]~s does not exist for access method ~a"
                   schema class (string-downcase method)))
        (setf (getf ast :opclass) class)))
    (when (or (kw-p p "asc") (kw-p p "desc") (punct-p p #\,))
      (ereport "0A000" "only a single unordered column is supported by this access method")))
  (when (kw-p p "include")
    (ereport "0A000" "access method ~s does not support included columns" (string-downcase method)))
  (when (match-kw p "with")
    (unless (eq method :brin) (ereport "0A000" "GIN options are not supported"))
    (setf (getf ast :pages-per-range) (parse-brin-pages-per-range p)))
  (when (kw-p p "where")
    (ereport "0A000" "partial indexes are only supported with btree"))
  ast)

(defun parse-create-index (p unique)
  (let ((concurrently (match-kw p "concurrently"))
        (if-not-exists
          (when (match-kw p "if")
            (expect-kw p "not")
            (expect-kw p "exists")
            t))
        (name (parse-mutation-relation-identifier p)))
    (expect-kw p "on")
    (let* ((table (parse-public-ddl-relation p))
           (method (parse-index-method p))
           (ast (list :type :create-index :name name :concurrently concurrently
                      :table table :columns nil :unique unique :nulls-not-distinct nil
                      :if-not-exists if-not-exists)))
      (unless (eq method :btree)
        (return-from parse-create-index (parse-lossy-index-definition p ast method)))
      (let ((keys (with-parens (p)
                    (loop collect (parse-index-key p)
                          do (match-kw p "asc")
                             (when (match-kw p "desc")
                               (ereport "0A000" "DESC indexes are not supported"))
                          while (match-punct p #\,)))))
        (if (some #'consp keys)
            (setf (getf ast :index-keys) keys)
            (setf (getf ast :columns) keys)))
      (setf ast (parse-index-include p ast))
      (if unique
          (setf (getf ast :nulls-not-distinct) (parse-unique-null-treatment p))
          (when (kw-p p "nulls")
            (ereport "0A000" "NULLS NOT DISTINCT requires a unique index")))
      (when (match-kw p "where")
        (setf (getf ast :predicate) (parse-expr p)))
      ast)))

(defun parse-drop (p)
  (cond
    ((match-kw p "view") (parse-drop-view p))
    ((match-kw p "function") (parse-drop-function p))
    ((match-kw p "procedure") (parse-drop-function p nil t))
    ((match-kw p "routine") (parse-drop-function p t))
    ((match-kw p "publication")
     (let ((if-exists (when (match-kw p "if")
                        (expect-kw p "exists")
                        t)))
       (list :type :drop-publication
             :names (loop collect (pident p)
                          while (match-punct p #\,))
             :if-exists if-exists)))
    ((match-kw p "sequence")
     (let ((if-exists (when (match-kw p "if")
                        (expect-kw p "exists")
                        t)))
       (let* ((names (loop collect (parse-public-ddl-relation-name p)
                           while (match-punct p #\,)))
              (cascade (match-kw p "cascade")))
         (unless cascade (match-kw p "restrict"))
         (list* :type :drop-sequence :names names :if-exists if-exists
                (when cascade (list :cascade t))))))
    ((match-kw p "table")
     (let ((if-exists (when (match-kw p "if")
                        (expect-kw p "exists")
                        t)))
       (let* ((names (loop collect (parse-public-ddl-relation p)
                           while (match-punct p #\,)))
              (cascade (match-kw p "cascade")))
         (unless cascade (match-kw p "restrict"))
         (list* :type :drop-table :names names :if-exists if-exists
                (when cascade (list :cascade t))))))
    ((match-kw p "index")
     (let* ((concurrently (match-kw p "concurrently"))
            (if-exists (when (match-kw p "if")
                         (expect-kw p "exists")
                         t))
            (names (loop collect (parse-public-ddl-relation-name p)
                         while (match-punct p #\,)))
            (cascade (match-kw p "cascade")))
       (unless cascade (match-kw p "restrict"))
       (when concurrently
         (when (rest names)
           (ereport "0A000" "DROP INDEX CONCURRENTLY does not support dropping multiple objects"))
         (when cascade
           (ereport "0A000" "DROP INDEX CONCURRENTLY does not support CASCADE")))
       (list* :type :drop-index :names names :if-exists if-exists
              :concurrently concurrently (when cascade (list :cascade t)))))
    (t
     (ereport "0A000" "unsupported DROP statement"))))

(defun parse-alter-function (p routine-p &optional procedure-p)
  "Parse an identity or execution-attribute change to a stored routine."
  (let ((signature (parse-routine-reference-signature p nil nil (or routine-p procedure-p))))
    (list* :type :alter-function :signature signature :routine-p routine-p :procedure-p procedure-p
           (cond
             ((match-kw p "rename")
              (expect-kw p "to")
              (list :new-name (pident p)))
             ((match-kw p "owner")
              (expect-kw p "to")
              (list :new-owner (parse-sql-role-specifier p)))
             ((and (kw-p p "set") (parser-keyword-at-p p "schema" 1))
              (pnext p)
              (expect-kw p "schema")
              (list :new-schema (pident p)))
             (t
              (let ((options
                      (loop until (or (at-eof-p p) (punct-p p #\;) (kw-p p "restrict"))
                            collect (multiple-value-bind (option value) (parse-routine-option p)
                                      (unless (member option '(:strict :volatility :parallel :leakproof :cost :rows))
                                        (ereport "0A000" "unsupported ALTER FUNCTION option"))
                                      (cons option value)))))
                (unless options (syntax-error p "expected an ALTER FUNCTION option"))
                (match-kw p "restrict")
                (list :options (nreverse options))))))))

(defun parse-alter (p)
  (cond
    ((match-kw p "role") (parse-role-options p :alter-role))
    ((match-kw p "function") (parse-alter-function p nil))
    ((match-kw p "aggregate")
     (let ((signature (parse-routine-reference-signature p nil nil nil t)))
       (unless (second signature) (syntax-error p))
       (list* :type :alter-function :signature signature :routine-p t :aggregate-p t
              (cond ((match-kw p "rename")
                     (expect-kw p "to")
                     (list :new-name (pident p)))
                    (t
                     (expect-kw p "set")
                     (expect-kw p "schema")
                     (list :new-schema (pident p)))))))
    ((match-kw p "routine") (parse-alter-function p t))
    ((match-kw p "procedure") (parse-alter-function p nil t))
    ((match-kw p "publication")
     (parse-alter-publication p))
    ((match-kw p "sequence")
     (let ((name (parse-public-ddl-relation-name p)))
       (cond
         ((match-kw p "increment")
          (match-kw p "by")
          (list :type :alter-sequence :name name
                :increment (parse-signed-integer-literal p)))
         ((match-kw p "restart")
          (match-kw p "with")
          (list :type :alter-sequence :name name
                :restart (parse-signed-integer-literal p)))
         (t (ereport "0A000" "unsupported ALTER SEQUENCE option")))))
    ((match-kw p "index")
     (let ((name (parse-public-ddl-relation-name p)))
       (expect-kw p "rename")
       (expect-kw p "to")
       (list :type :alter-index :name name :new-name (pident p))))
    ((match-kw p "table")
     (parse-alter-table p))
    (t
     (syntax-error p "expected TABLE or INDEX after ALTER"))))

(defun parse-alter-publication (p)
  (let ((name (pident p)))
    (cond
      ((match-kw p "add")
       (cond
         ((match-kw p "table")
          (list :type :alter-publication :name name :action :add-table
                :tables (parse-publication-table-list p)))
         ((match-kw p "sequence")
          (list :type :alter-publication :name name :action :add-sequence
                :sequences (loop collect (parse-mutation-relation-identifier p)
                                 while (match-punct p #\,))))
         (t (ereport "0A000" "ALTER PUBLICATION ADD supports TABLE or SEQUENCE"))))
      ((match-kw p "drop")
       (cond
         ((match-kw p "table")
          (list :type :alter-publication :name name :action :drop-table
                :tables (loop collect (list :name (parse-mutation-relation-identifier p))
                              while (match-punct p #\,))))
         ((match-kw p "sequence")
          (list :type :alter-publication :name name :action :drop-sequence
                :sequences (loop collect (parse-mutation-relation-identifier p)
                                 while (match-punct p #\,))))
         (t (ereport "0A000" "ALTER PUBLICATION DROP supports TABLE or SEQUENCE"))))
      ((match-kw p "set")
       (cond
         ((match-kw p "table")
          (list :type :alter-publication :name name :action :set-table
                :tables (parse-publication-table-list p)))
         ((match-kw p "sequences")
          (list :type :alter-publication :name name :action :set-sequences
                :sequences (parse-publication-sequence-list p)))
         ((punct-p p #\()
          (list :type :alter-publication :name name :action :set-options
                :publish-actions (parse-publication-options p)))
         (t (ereport "0A000" "ALTER PUBLICATION SET supports TABLE, SEQUENCES or options"))))
      (t (ereport "0A000" "unsupported ALTER PUBLICATION action")))))

(defun parse-alter-table (p)
  (let ((if-exists (when (match-kw p "if")
                     (expect-kw p "exists")
                     t))
        (table (parse-public-ddl-relation p)))
    (let ((actions (list (parse-alter-table-action p))))
      (loop while (match-punct p #\,)
            do (push (parse-alter-table-action p) actions))
      (when (and (cdr actions)
                 (some (lambda (item) (member (getf item :action)
                                              '(:attach-partition :detach-partition :rename-table)))
                       actions))
        (syntax-error p))
      (if (cdr actions)
          (list :type :alter-table :table table :if-exists if-exists
                :actions (nreverse actions))
          (append (list :type :alter-table :table table :if-exists if-exists)
                  (first actions))))))

(defun parse-alter-column-type (p column)
  (multiple-value-bind (type typmod) (parse-type p)
    (list :action :alter-column-type :column column :target-type type :target-typmod typmod
          :using (when (match-kw p "using") (parse-expr p)))))

(defun parse-alter-column-action (p)
  (match-kw p "column")
  (let ((column (pident p)))
    (cond ((match-kw p "type") (parse-alter-column-type p column))
          ((match-kw p "set")
           (cond
             ((match-kw p "data")
              (expect-kw p "type")
              (parse-alter-column-type p column))
             ((match-kw p "storage")
              (list :action :set-storage :column column :storage (pident p)))
             ((match-kw p "not")
              (expect-kw p "null")
              (list :action :set-not-null :column column))
             (t
              (expect-kw p "default")
              (multiple-value-bind (expression sql) (parse-stored-expression p)
                (list :action :set-default :column column :expression expression :sql sql)))))
          ((match-kw p "drop")
           (if (match-kw p "not")
               (progn (expect-kw p "null") (list :action :drop-not-null :column column))
               (progn (expect-kw p "default") (list :action :drop-default :column column))))
          (t (syntax-error p)))))

(defun parse-partition-action (p attach-p)
  (expect-kw p "partition")
  (let ((child (parse-public-ddl-relation p)))
    (cond (attach-p
           (list :action :attach-partition :partition child :partition-bound (parse-partition-bound p)))
          ((or (kw-p p "concurrently") (kw-p p "finalize"))
           (ereport "0A000" "only blocking DETACH PARTITION is supported"))
          (t (list :action :detach-partition :partition child)))))

(defun parse-alter-table-action (p)
  (cond
    ((match-kw p "set")
     (multiple-value-bind (options invalid-toast) (parse-autovacuum-table-options p :alter-p t)
       (list* :action :set-autovacuum-options :autovacuum-options options
              (when invalid-toast (list :invalid-toast-option invalid-toast)))))
    ((match-kw p "reset")
     (list :action :reset-autovacuum-options
           :autovacuum-options (parse-autovacuum-table-options p :alter-p t :reset-p t)))
    ((match-kw p "alter") (parse-alter-column-action p))
    ((match-kw p "attach") (parse-partition-action p t))
    ((match-kw p "detach") (parse-partition-action p nil))
    ((match-kw p "validate")
     (expect-kw p "constraint")
     (list :action :validate-constraint :constraint-name (pident p)))
    ((match-kw p "rename")
     (when (match-kw p "to")
       (return-from parse-alter-table-action (list :action :rename-table :new-name (pident p))))
     (let ((constraint-p (match-kw p "constraint")))
       (unless constraint-p (match-kw p "column"))
       (let ((name (pident p)))
         (expect-kw p "to")
         (if constraint-p
             (list :action :rename-constraint :constraint-name name :new-name (pident p))
             (list :action :rename-column :column name :new-name (pident p))))))
    ((match-kw p "drop")
     (let ((constraint-p (match-kw p "constraint")))
       (unless constraint-p (match-kw p "column"))
       (let ((if-exists (when (match-kw p "if")
                          (expect-kw p "exists")
                          t))
             (name (pident p))
             (cascade-p (match-kw p "cascade")))
         (unless cascade-p (match-kw p "restrict"))
         (if constraint-p
             (progn
               (when cascade-p (ereport "0A000" "DROP CONSTRAINT CASCADE is not supported"))
               (list :action :drop-constraint :constraint-name name :constraint-if-exists if-exists))
             (list :action :drop-column :column name :column-if-exists if-exists
                   :cascade cascade-p)))))
    ((match-kw p "add")
     (let ((cname nil))
       (when (match-kw p "constraint")
         (setf cname (pident p)))
       (cond
         ((match-kw p "not")
          (expect-kw p "null")
          (list :action :set-not-null :column (pident p) :constraint-name cname))
         ((match-kw p "foreign")
          (expect-kw p "key")
          (let ((columns (with-parens (p) (parse-ident-list p))))
            (expect-kw p "references")
            (let ((constraint (parse-foreign-key-reference p cname columns)))
              (when (match-kw p "not")
                (expect-kw p "valid")
                (setf (getf constraint :not-valid) t))
              (list :action :add-foreign-key :foreign-key constraint))))
         ((match-kw p "check")
          (let ((check (parse-check-body p cname)))
            (when (match-kw p "not") (expect-kw p "valid") (setf (getf check :not-valid) t))
            (list :action :add-check :check check)))
         ((match-kw p "primary")
          (expect-kw p "key")
          (if (match-kw p "using")
              (progn
                (expect-kw p "index")
                (list :action :add-primary-key
                      :using-index (parse-mutation-relation-identifier p)
                      :constraint-name cname))
              (parse-index-include p (list :action :add-primary-key
                                           :columns (with-parens (p) (parse-ident-list p))
                                           :constraint-name cname))))
         ((match-kw p "unique")
          (multiple-value-bind (nulls-not-distinct null-treatment-specified)
              (parse-unique-null-treatment p)
            (when (and null-treatment-specified (kw-p p "using"))
              (syntax-error p))
            (if (match-kw p "using")
                (progn
                  (expect-kw p "index")
                  (list :action :add-unique
                        :using-index (parse-mutation-relation-identifier p)
                        :constraint-name cname
                        :nulls-not-distinct nulls-not-distinct))
                (parse-index-include p (list :action :add-unique
                                             :columns (with-parens (p) (parse-ident-list p))
                                             :constraint-name cname
                                             :nulls-not-distinct nulls-not-distinct)))))
         (cname
          (ereport "0A000" "unsupported ALTER TABLE constraint"))
         (t
          (match-kw p "column")
          (let ((if-not-exists (when (match-kw p "if")
                                 (expect-kw p "not")
                                 (expect-kw p "exists")
                                 t)))
            (multiple-value-bind (column keys) (parse-column-def p)
              (list :action :add-column :column-definition column
                    :column-keys keys :column-if-not-exists if-not-exists)))))))
    (t
     (ereport "0A000" "unsupported ALTER TABLE action"))))

;;; ---- SET / SHOW / RESET ----

(defun parse-isolation-level (p)
  (expect-kw p "isolation")
  (expect-kw p "level")
  (cond
    ((match-kw p "read")
     (cond
       ((match-kw p "committed") :read-committed)
       ((match-kw p "uncommitted")
        (ereport "0A000" "read uncommitted is not supported"))
       (t (syntax-error p))))
    ((match-kw p "repeatable")
     (expect-kw p "read")
     :repeatable-read)
    ((match-kw p "serializable")
     (ereport "0A000" "serializable is not supported"))
    (t (syntax-error p))))

(defun transaction-characteristic-start-p (p)
  (or (kw-p p "isolation") (kw-p p "read")))

(defun parse-transaction-characteristics (p)
  "Parse the supported per-transaction isolation and access-mode options."
  (let ((isolation-level nil)
        (isolation-seen nil)
        (read-only nil)
        (read-mode-seen nil))
    (loop while (transaction-characteristic-start-p p)
          do (cond
               ((kw-p p "isolation")
                (when isolation-seen
                  (ereport "42601" "transaction isolation level specified more than once"))
                (setf isolation-level (parse-isolation-level p)
                      isolation-seen t))
               ((match-kw p "read")
                (when read-mode-seen
                  (ereport "42601" "transaction access mode specified more than once"))
                (setf read-only
                      (cond ((match-kw p "only") t)
                            ((match-kw p "write") nil)
                            (t (syntax-error p "expected ONLY or WRITE")))
                      read-mode-seen t))
               (t (return)))
             (when (match-punct p #\,)
               (unless (transaction-characteristic-start-p p)
                 (syntax-error p "expected transaction characteristic after comma"))))
    (append (when isolation-seen (list :isolation-level isolation-level))
            (when read-mode-seen (list :read-only read-only)))))

(defun parse-set-value (p)
  "Keep numeric SET values as text for the setting's own input conversion."
  (cond
    ((or (op-p p "-") (op-p p "+"))
     (let ((sign (pval p)))
       (pnext p)
       (unless (member (pkind p) '(:integer :numeric))
         (syntax-error p "expected setting value"))
       (concatenate 'string (if (string= sign "+") "" sign)
                    (princ-to-string (token-value (pnext p))))))
    ((member (pkind p) '(:integer :numeric))
     (princ-to-string (token-value (pnext p))))
    ((eq (pkind p) :string)
     (token-value (pnext p)))
    ((eq (pkind p) :ident)
     (if (kw-p p "default")
         (progn (pnext p) :default)
         (pident p)))
    (t (syntax-error p "expected setting value"))))

(defun parse-search-path-setting (p)
  "Keep SET's list elements distinct from commas within a quoted SQL value."
  (let ((values (loop collect (parse-set-value p) while (match-punct p #\,))))
    (if (equal values '(:default))
        :default
        (progn
          (when (member :default values)
            (syntax-error p "DEFAULT cannot be combined with other search_path values"))
          (format nil "~{~a~^, ~}"
                  (mapcar (lambda (name)
                            (if (member name '("public" "pg_catalog") :test #'string=)
                                name
                                (catalog-sql-quote-ident name)))
                          values))))))

(defun parse-setting-name (p)
  (format nil "~{~a~^.~}"
          (cons (pident p)
                (loop while (match-punct p #\.) collect (pident p)))))

(defun parse-set (p)
  (let ((session-p (match-kw p "session")))
    (when (match-kw p "local")
      (when session-p (syntax-error p "SESSION and LOCAL are alternatives"))
      (when (match-kw p "time")
        (expect-kw p "zone")
        (return-from parse-set
          (list :type :set :name "timezone" :local-p t
                :value (if (match-kw p "local") :default (parse-set-value p)))))
      (let ((name (parse-setting-name p)))
        (unless (member name *session-local-setting-names* :test #'string-equal)
          (ereport "0A000" "SET LOCAL is unsupported for parameter ~s" name))
        (when (eq (pkind p) :op) (pnext p))
        (match-kw p "to")
        (return-from parse-set
          (list :type :set :name name :local-p t
                :value (if (string-equal name "search_path")
                           (parse-search-path-setting p)
                           (parse-set-value p))))))
    (cond
      ((and (not session-p) (match-kw p "constraints"))
       (let ((names (unless (match-kw p "all") (parse-ident-list p))))
         (list :type :set-constraints :names names
               :mode (cond ((match-kw p "immediate") :immediate)
                           ((match-kw p "deferred") :deferred)
                           (t (syntax-error p))))))
      ((match-kw p "transaction")
       (when session-p
         (ereport "0A000" "session transaction characteristics are not supported"))
       (if (match-kw p "snapshot")
           (list :type :set-transaction-snapshot
                 :token (parse-set-value p))
           (let ((characteristics (parse-transaction-characteristics p)))
             (unless characteristics
               (syntax-error p "expected transaction characteristic"))
             (list :type :set :transaction-options-p t
                   :transaction-options characteristics))))
      ((match-kw p "time")
       (expect-kw p "zone")
       (list :type :set :name "timezone"
             :value (if (match-kw p "local") :default (parse-set-value p))))
      ((match-kw p "characteristics")
       (expect-kw p "as")
       (expect-kw p "transaction")
       (let ((isolation-level (parse-isolation-level p)))
         (unless (eq isolation-level :read-committed)
           (ereport "0A000" "session transaction characteristics are not supported")))
       (list :type :set :session-characteristics-p t
             :name "transaction_isolation" :value "read committed"))
      (t
       (let ((name (parse-setting-name p)))
         (when (eq (pkind p) :op)
           (pnext p))
         (match-kw p "to")
         (list :type :set :name name
               :value (if (string-equal name "search_path")
                          (parse-search-path-setting p)
                          (parse-set-value p))))))))

(defun parse-show (p)
  (let ((name (parse-setting-name p)))
    (when (string= name "transaction")
      (expect-kw p "isolation")
      (expect-kw p "level")
      (setf name "transaction_isolation"))
    (list :type :show :name name)))

(defun parse-reset (p)
  (cond
    ((match-kw p "all")
     (list :type :reset :name "all"))
    ((match-kw p "time")
     (expect-kw p "zone")
     (list :type :reset :name "timezone"))
    (t
     (list :type :reset :name (parse-setting-name p)))))

;;; ---- expressions ----

(defun parse-expr (p) (parse-or p))

(defun parse-or (p)
  (let ((left (parse-and p)))
    (loop while (match-kw p "or")
          do (setf left (list :or left (parse-and p))))
    left))

(defun parse-and (p)
  (let ((left (parse-not p)))
    (loop while (match-kw p "and")
          do (setf left (list :and left (parse-not p))))
    left))

(defun parse-not (p)
  (if (match-kw p "not")
      (list :not (parse-not p))
      (parse-comparison p)))

(defun select-start-p (p)
  ;; Look through parentheses only when they form a complete query operand.
  "Recognize a complete subquery operand, preserving scalar expression continuations."
  (when (select-keyword-start-p p)
    (return-from select-start-p t))
  (let ((lookahead (copy-sql-parser p)))
    (loop while (match-punct lookahead #\())
    (unless (select-keyword-start-p lookahead)
      (return-from select-start-p nil)))
  (let ((lookahead (copy-sql-parser p)))
    (handler-case
        (progn (parse-select-expression lookahead) (punct-p lookahead #\)))
      (pg-error (condition)
        (unless (string= (pg-error-sqlstate condition) "42601")
          (error condition))))))

(defun parse-quantified-operand (p kind operator left)
  (with-parens (p)
    (if (select-start-p p)
        (list :sublink kind (parse-select-expression p) left operator)
        (list (if (eq kind :any) :any :all) operator left (parse-expr p)))))

(defun parse-between (p value negated)
  "Expand BETWEEN using the same comparisons and order as transformAExprBetween."
  (let* ((symmetric (match-kw p "symmetric"))
         (lower (progn (unless symmetric (match-kw p "asymmetric"))
                       (parse-concatenation p)))
         (upper (progn (expect-kw p "and") (parse-concatenation p))))
    (flet ((bounds (lo hi)
             (list (if negated :or :and)
                   (list :binop (if negated "<" ">=") value lo)
                   (list :binop (if negated ">" "<=") value hi))))
      (if symmetric
          (list (if negated :and :or) (bounds lower upper) (bounds upper lower))
          (bounds lower upper)))))

(defun parser-keyword-at-p (parser word offset)
  (let ((token (pcur parser offset)))
    (and token (eq (token-kind token) :ident) (not (token-quoted-p token))
         (string= word (token-value token)))))

(defun similar-predicate-start-p (p)
  ;; SUBSTRING also uses SIMILAR, followed directly by a pattern.
  (or (and (kw-p p "similar") (parser-keyword-at-p p "to" 1))
      (and (kw-p p "not") (parser-keyword-at-p p "similar" 1)
           (parser-keyword-at-p p "to" 2))))

(defun parse-similar-tail (p left)
  (if (similar-predicate-start-p p)
      (let ((negated (match-kw p "not")))
        (expect-kw p "similar")
        (expect-kw p "to")
        (let* ((pattern (parse-concatenation p))
               (arguments (if (match-kw p "escape")
                              (list pattern (parse-concatenation p))
                              (list pattern))))
          (list :binop (if negated "!~" "~") left
                (list :func "similar_to_escape" arguments :schema "pg_catalog"))))
      left))

(defun parse-overlaps-right-row (p)
  "Parse the raw row production required after OVERLAPS."
  (cond ((match-kw p "row")
         (unless (punct-p p #\() (syntax-error p))
         (with-parens (p)
           (unless (punct-p p #\)) (parse-expr-list p))))
        ((match-punct p #\()
         (with-parens (p :opening-consumed t)
           (let ((first (parse-expr p)))
             (unless (match-punct p #\,) (syntax-error p))
             (cons first (parse-expr-list p)))))
        (t (syntax-error p))))

(defun parse-membership (p restricted-p)
  "Parse row OVERLAPS and membership predicates above relational comparisons."
  (when (and restricted-p (kw-p p "not"))
    (syntax-error p "unexpected NOT in restricted expression"))
  (let* ((left-start (sql-parser-pos p))
         (left-token (pcur p))
         (left (parse-concatenation p)))
    (cond
      (restricted-p left)
      ((kw-p p "overlaps")
       (unless (and (eq (first left) :row-constructor)
                    (eql left-start (sql-parser-last-row-start p)))
         (let* ((position (token-pos (pcur p)))
                (source (sql-parser-source p)))
           (syntax-error p (format nil "syntax error at or near \"~a\""
                                   (if source (subseq source position (+ position (length "overlaps")))
                                       (pval p))))))
       (pnext p)
       (let* ((right-token (pcur p))
              (right (parse-overlaps-right-row p)))
         (unless (= (length (second left)) 2)
           (ereport "42601" "wrong number of parameters on left side of OVERLAPS expression"
                    :position (1+ (token-pos left-token))))
         (unless (= (length right) 2)
           (ereport "42601" "wrong number of parameters on right side of OVERLAPS expression"
                    :position (1+ (token-pos right-token))))
         (list :func "overlaps" (append (second left) right) :schema "pg_catalog")))
      ((match-kw p "between") (parse-between p left nil))
      ((similar-predicate-start-p p) (parse-similar-tail p left))
      ((or (kw-p p "like") (kw-p p "ilike")
           (and (kw-p p "not")
                (or (parser-keyword-at-p p "like" 1) (parser-keyword-at-p p "ilike" 1))))
       (let* ((negated (match-kw p "not"))
              (insensitive (match-kw p "ilike"))
              (operator (cond (insensitive (if negated "!~~*" "~~*"))
                              (negated "!~~")
                              (t "~~"))))
         (unless insensitive (expect-kw p "like"))
         (cond
           ((or (match-kw p "any") (match-kw p "some"))
            (parse-quantified-operand p :any operator left))
           ((match-kw p "all")
            (parse-quantified-operand p :all operator left))
           (t
            (let ((pattern (parse-concatenation p)))
              (when (match-kw p "escape")
                (setf pattern (list :func "like_escape"
                                    (list pattern (parse-concatenation p))
                                    :schema "pg_catalog")))
              (list :binop operator left pattern))))))
      ((or (kw-p p "in") (kw-p p "not"))
       (let ((negated (match-kw p "not")))
         (when (and negated (match-kw p "between"))
           (return-from parse-membership (parse-between p left t)))
         (expect-kw p "in")
         (let ((membership
                 (with-parens (p)
                   (if (select-start-p p)
                       (let ((query (list :sublink :any (parse-select-expression p) left "=")))
                         (if negated (list :not query) query))
                       (list :in left (parse-expr-list p) negated)))))
           (parse-similar-tail p membership))))
      (t left))))

(defun parse-comparison-right-operand (p restricted-p next)
  "Allow prefix NOT on an a_expr RHS. Its operand includes tighter IS tests."
  (if (and (not restricted-p) (kw-p p "not"))
      (parse-not p)
      (funcall next p restricted-p)))

(defun parse-relational-comparison (p restricted-p)
  (let ((left (parse-membership p restricted-p)))
    (if (and (eq (pkind p) :op)
             (member (pval p) '("=" "<>" "!=" "<" "<=" ">" ">=") :test #'string=))
        (let ((op (if (string= (pval p) "!=") "<>" (pval p))))
          (pnext p)
          (cond
            ((and (not restricted-p) (or (match-kw p "any") (match-kw p "some")))
             (parse-quantified-operand p :any op left))
            ((and (not restricted-p) (match-kw p "all"))
             (parse-quantified-operand p :all op left))
            (t (list :binop op left
                     (parse-comparison-right-operand p restricted-p #'parse-membership)))))
        left)))

(defparameter +sql-unicode-normal-forms+
  '(("NFC" . :nfc) ("NFD" . :nfd) ("NFKC" . :nfkc) ("NFKD" . :nfkd)))

(defun parse-unicode-normal-form (p)
  (loop for (name) in +sql-unicode-normal-forms+
        when (match-kw p (string-downcase name)) return (list :const name)))

(defun parse-unicode-normalization-test (p source negated)
  (let ((form (parse-unicode-normal-form p)))
    (when (if form (expect-kw p "normalized") (match-kw p "normalized"))
      (let ((call (list :func "is_normalized"
                        (if form (list source form) (list source)) :schema "pg_catalog")))
        (if negated (list :not call) call)))))

(defun parse-json-predicate (p operand negated)
  (let* ((kind (cond ((match-kw p "array") :array)
                     ((match-kw p "object") :object)
                     ((match-kw p "scalar") :scalar)
                     (t (match-kw p "value") :any)))
         (uniqueness (cond ((match-kw p "with") :with)
                           ((match-kw p "without") :without)))
         (predicate (list :is-json operand kind (eq uniqueness :with))))
    (when uniqueness
      (expect-kw p "unique")
      (match-kw p "keys"))
    (if negated (list :not predicate) predicate)))

(defun parse-comparison (p &optional restricted-p)
  "Parse IS tests at their gram.y precedence. POSITION uses the b_expr subset."
  (let ((left (parse-relational-comparison p restricted-p)))
    (cond
      ((and (not restricted-p) (match-kw p "isnull")) (list :is-null left nil))
      ((and (not restricted-p) (match-kw p "notnull")) (list :is-null left t))
      ((match-kw p "is")
       (let ((negated (match-kw p "not")))
         (when *statement-structural-tokens*
           (push (pcur p) *statement-structural-tokens*))
         (cond
           ((match-kw p "distinct")
            (expect-kw p "from")
            (list :binop (if negated "IS NOT DISTINCT FROM" "IS DISTINCT FROM")
                  left (parse-comparison-right-operand p restricted-p #'parse-relational-comparison)))
           (restricted-p (syntax-error p "expected DISTINCT FROM"))
           ((match-kw p "null") (list :is-null left negated))
           ((match-kw p "true") (list :is-bool left negated t))
           ((match-kw p "false") (list :is-bool left negated nil))
           ((match-kw p "unknown") (list :is-bool left negated :unknown))
           ((match-kw p "json") (parse-json-predicate p left negated))
           ((parse-unicode-normalization-test p left negated))
           (t (syntax-error p "expected NULL, TRUE, FALSE, UNKNOWN or DISTINCT FROM after IS")))))
      (t left))))

(defun parse-binary-level (p ops next)
  (let ((left (funcall next p)))
    (loop
      (unless (and (eq (pkind p) :op)
                   (member (pval p) ops :test #'string=))
        (return left))
      (let ((op (pval p)))
        (pnext p)
        (setf left (list :binop op left (funcall next p)))))))

(defun qualified-operator-start-p (p)
  (let ((next (pcur p 1)))
    (and (kw-p p "operator") next (eq (token-kind next) :punct)
         (equal (token-value next) "("))))

(defun parse-qualified-operator (p)
  "Read an OPERATOR(...) reference at PostgreSQL's generic operator precedence."
  (expect-kw p "operator")
  (with-parens (p)
    (let ((schema (when (eq (pkind p) :ident)
                    (prog1 (pident p) (expect-punct p #\.)))))
      (unless (eq (pkind p) :op)
        (syntax-error p "expected an operator name"))
      (let ((name (pval p)))
        (pnext p)
        (when (and schema (not (string= schema "pg_catalog")))
          (ereport "42883" "operator ~a.~a does not exist" schema name))
        (if (string= name "!=") "<>" name)))))

(defun like-operator-p (operator)
  (member operator '("~~" "!~~" "~~*" "!~~*") :test #'string=))

(defun pattern-comparison-operator-p (operator)
  (or (like-operator-p operator) (regex-operator-p operator)
      (string= operator "^@")))

(defun parse-concatenation (p)
  "Parse generic operators at gram.y's left-associative Op precedence.
Arithmetic binds more tightly; comparison and boolean operators bind less tightly."
  (let ((left (parse-additive p)))
    (loop for op = (cond ((qualified-operator-start-p p) (parse-qualified-operator p))
                         ((and (eq (pkind p) :op)
                               (not (member (pval p) '("=" "<>" "!=" "<" "<=" ">" ">=" "::" ":=" "=>" ":")
                                            :test #'string=)))
                          (prog1 (pval p) (pnext p))))
          while op
          do (setf left
                   (cond ((and (pattern-comparison-operator-p op)
                               (or (match-kw p "any") (match-kw p "some")))
                          (parse-quantified-operand p :any op left))
                         ((and (pattern-comparison-operator-p op) (match-kw p "all"))
                          (parse-quantified-operand p :all op left))
                         (t (list :binop op left (parse-additive p))))))
    left))

(defun parse-additive (p)
  (parse-binary-level p '("+" "-") #'parse-multiplicative))

(defun parse-multiplicative (p)
  (parse-binary-level p '("*" "/" "%") #'parse-power))

(defun parse-timezone-expression (p)
  "Bind AT operators above power and below unary expressions, as in gram.y."
  (loop with source = (parse-unary p)
        while (and (kw-p p "at")
                   (let ((next (pcur p 1)))
                     (and next (eq (token-kind next) :ident) (not (token-quoted-p next))
                          (member (token-value next) '("time" "local") :test #'string=))))
        do (pnext p)
           (setf source
                 (list :func "timezone"
                       (if (match-kw p "local") (list source)
                           (progn
                             (expect-kw p "time")
                             (expect-kw p "zone")
                             (list (parse-unary p) source)))
                       :schema "pg_catalog"))
        finally (return source)))

(defun parse-power (p)
  "Parse left-associative power between unary and multiplicative precedence."
  (let ((left (parse-timezone-expression p)))
    (loop while (and (eq (pkind p) :op)
                     (string= (pval p) "^"))
          do (let ((operator (pval p)))
               (pnext p)
               (setf left (list :binop operator left (parse-timezone-expression p)))))
    left))

(defun type-modifier-input-string (expression)
  "Match typenameTypeMod's constant/identifier validation before integer input."
  (cond
    ((eq (first expression) :numeric-literal) (second expression))
    ((and (eq (first expression) :const) (integerp (second expression)))
     (format nil "~d" (second expression)))
    ((and (eq (first expression) :const) (stringp (second expression)))
     (second expression))
    ((and (eq (first expression) :column) (= (length expression) 2))
     (second expression))
    (t (ereport "42601" "type modifiers must be simple constants or identifiers"))))

(defun parse-bit-typmod (p default)
  (if (match-punct p #\()
      (let* ((strings (mapcar #'type-modifier-input-string
                              (let ((*parse-type-modifiers-p* t))
                                (with-parens (p :opening-consumed t) (parse-expr-list p)))))
             (lengths (mapcar (lambda (text) (sql-cast-integer-input text :int4)) strings)))
        (unless (= (length lengths) 1) (ereport "22023" "invalid type modifier"))
        (sql-bit-validate-typmod (first lengths)))
      default))

(defun parse-numeric-typmod (p)
  "Parse and pack numeric precision and scale as in numerictypmodin."
  (if (match-punct p #\()
      (let* ((strings (mapcar #'type-modifier-input-string
                              (let ((*parse-type-modifiers-p* t))
                                (with-parens (p :opening-consumed t) (parse-expr-list p)))))
             (numbers (mapcar (lambda (text) (sql-cast-integer-input text :int4)) strings)))
        (unless (<= 1 (length numbers) 2)
          (ereport "22023" "invalid NUMERIC type modifier"))
        (sql-numeric-typmod (first numbers) (or (second numbers) 0)))
      -1))

(defun parse-interval-generic-typmod (p)
  "Parse the raw range and precision arguments of a qualified interval type."
  (unless (match-punct p #\() (return-from parse-interval-generic-typmod -1))
  (let* ((strings (mapcar #'type-modifier-input-string
                          (let ((*parse-type-modifiers-p* t))
                            (with-parens (p :opening-consumed t) (parse-expr-list p)))))
         (numbers (mapcar (lambda (text) (sql-cast-integer-input text :int4)) strings))
         (range (first numbers)) (precision (second numbers)))
    (unless (and (<= 1 (length numbers) 2)
                 (sql-interval-range-fields range))
      (ereport "22023" "invalid INTERVAL type modifier"))
    (when (and precision (minusp precision)) (ereport "22023" "interval precision must not be negative"))
    (if (and (= range 32767) (null precision)) -1
        (sql-interval-typmod range (if precision (min precision 6) #xffff)))))

(defun skip-type-database-qualifier (parser)
  "Validate a database-qualified type and leave its schema at the cursor."
  (flet ((dot-at-p (offset)
           (let ((token (pcur parser offset)))
             (and token (eq (token-kind token) :punct)
                  (string= (token-value token) ".")))))
    (when (and (eq (pkind parser) :ident) (dot-at-p 1) (dot-at-p 3))
      (let ((start (sql-parser-pos parser)))
        (sql-reg-routine-name (parse-reg-routine-name parser))
        (setf (sql-parser-pos parser) (+ start 2))))))

(defun parse-scalar-cast-type (p &optional named-row-p)
  "Resolve supported expression types independently of table storage aliases."
  (skip-type-database-qualifier p)
  (let* ((quoted (token-quoted-p (pcur p)))
         (name (pident p))
         (qualified (match-punct p #\.)))
    (when qualified
      (when (and named-row-p (not (string= name "pg_catalog")))
        (return-from parse-scalar-cast-type (values (list :named-row (pident p) name) -1)))
      (unless (string= name "pg_catalog")
        (unless (find name (sql-namespace-rows) :key (lambda (row) (aref row 1))
                                                :test #'string=)
          (ereport "3F000" "schema ~s does not exist" name))
        (ereport "42704" "type \"~a.~a\" does not exist" name (pval p)))
      (setf quoted (token-quoted-p (pcur p)) name (pident p)))
    (let ((simple (lookup-sql-simple-type name
                                          :allow-aliases-p (and (not quoted) (not qualified))
                                          :expression-p t)))
      (cond
        (simple (values simple -1))
        ((or (string= name "numeric")
             (and (not quoted) (not qualified) (string= name "decimal")))
         (values :numeric (parse-numeric-typmod p)))
        ((and (not quoted) (not qualified) (string= name "float"))
         (values (parse-float-type p) -1))
        ((and (not quoted) (not qualified) (string= name "double") (match-kw p "precision"))
         (values :float8 -1))
        ((string= name "interval")
         (values :interval (if (or quoted qualified)
                               (parse-interval-generic-typmod p)
                               (parse-interval-typmod p))))
        ((string= name "time") (parse-time-type p))
        ((string= name "timetz") (parse-time-type p t))
        ((string= name "timestamp") (parse-timestamp-type p))
        ((string= name "timestamptz") (parse-timestamp-type p t))
        ((or (string= name "varbit")
             (and (string= name "bit") (not quoted) (not qualified) (match-kw p "varying")))
         (values :varbit (parse-bit-typmod p -1)))
        ((string= name "bit")
         (values :bit (parse-bit-typmod p (if (or quoted qualified) -1 1))))
        ((and (string= name "char") (or quoted qualified)) (values :char -1))
        ((string= name "varchar") (values :varchar (parse-varchar-typmod p)))
        ((and (not quoted) (not qualified)
              (or (member name '("char" "character" "nchar") :test #'string=)
                  (and (string= name "national")
                       (or (match-kw p "char") (match-kw p "character")))))
         (let* ((varying (match-kw p "varying"))
                (typmod (parse-varchar-typmod p)))
           (if varying
               (values :varchar typmod)
               (ereport "0A000" "unsupported expression type \"~a\"" name))))
        ((and named-row-p (not qualified)) (values (list :named-row name nil) -1))
        (t (ereport "0A000" "unsupported expression type \"~a\"" name))))))

(defun parse-cast-type (p &optional named-row-p)
  (let ((start (when *statement-structural-tokens* (sql-parser-pos p))))
    (multiple-value-bind (type typmod) (parse-scalar-cast-type p named-row-p)
      (setf type (parse-array-type-suffix p type))
      (when start
        (loop for i from start below (sql-parser-pos p) for token = (svref (sql-parser-tokens p) i)
              when (member (token-kind token) '(:integer :numeric))
                do (push token *statement-structural-tokens*)))
      (values type typmod))))

(defun validate-unresolved-generic-type (parser start terminator-p)
  "Check generic type syntax before reporting an unresolved identity."
  (setf (sql-parser-pos parser) start)
  (match-kw parser "setof")
  (let ((parts (parse-reg-routine-name parser)))
    (when (punct-p parser #\()
      (with-parens (parser)
        (loop do (parse-expr parser)
              while (match-punct parser #\,))))
    (let ((array-p (parse-array-type-bounds parser)))
      (unless (funcall terminator-p parser) (syntax-error parser))
      (values parts array-p))))

(defun sql-regtype-input (text)
  "Resolve a numeric OID or the supported SQL type-name syntax."
  (cond
    ((string= text "-") 0)
    ((and (plusp (length text)) (every (lambda (c) (find c "0123456789")) text))
     (sql-oid-input text))
    (t
     (let* ((tokens (tokenize text))
            (p (make-sql-parser :tokens tokens))
            (start (progn (skip-type-database-qualifier p) (sql-parser-pos p)))
            (quoted (token-quoted-p (pcur p)))
            (name (when (eq (pkind p) :ident) (pident p)))
            (schema (when (and name (match-punct p #\.))
                      (prog1 name (setf name (pident p))))))
       (let* ((array-syntax (and name (parse-array-type-bounds p)))
              (oid (when (and name (at-eof-p p)
                              ;; The standard spellings in C's type grammar select pg_catalog.
                              (or schema quoted
                                  (not (member name '("int" "integer" "smallint" "bigint" "real"
                                                      "float" "double" "numeric" "decimal" "dec" "boolean"
                                                      "character" "char" "nchar" "national" "varchar"
                                                      "bit" "interval" "time" "timestamp")
                                               :test #'equal))))
                     (sql-visible-type-name-oid name schema array-syntax))))
         (if oid
             oid
             (progn
               (setf (sql-parser-pos p) start)
               (handler-case
                   (let ((type (parse-cast-type p)))
                     (unless (at-eof-p p) (syntax-error p "unexpected input after type name"))
                     (type-oid type))
                 (pg-error (condition)
                   (when (member (pg-error-sqlstate condition) '("0A000" "42704") :test #'string=)
                     (unless (at-eof-p p)
                       (validate-unresolved-generic-type p start #'at-eof-p))
                     (ereport "42704" "type ~s does not exist" text))
                   (error condition))))))))))

(defun read-routine-signature-type (parser)
  "Read one identity input after the caller validates database qualification."
  (let* ((start (sql-parser-pos parser))
         (name (when (eq (pkind parser) :ident) (pident parser))))
    (when (and (equal name "pg_catalog") (match-punct parser #\.))
      (setf name (pident parser)))
    (let ((pseudo (find name +sql-catalog-pseudotypes+ :key #'third :test #'equal)))
      (when (and pseudo (or (punct-p parser #\,) (punct-p parser #\))))
        (return-from read-routine-signature-type (first pseudo))))
    (setf (sql-parser-pos parser) start)
    (parse-cast-type parser)))

(defun parse-regprocedure-argument-type (parser)
  "Read a signature type and discard any input typmod."
  ;; Keep qualification errors outside the soft handling for unsupported types.
  (skip-type-database-qualifier parser)
  (let ((start (sql-parser-pos parser)))
    (handler-case (read-routine-signature-type parser)
      (pg-error (condition)
        (when (and (member (pg-error-sqlstate condition) '("0A000" "42704") :test #'string=)
                   (not (or (punct-p parser #\,) (punct-p parser #\)))))
          (validate-unresolved-generic-type
           parser start (lambda (p) (or (punct-p p #\,) (punct-p p #\))))))
        (if (string= (pg-error-sqlstate condition) "0A000")
            (ereport "42704" "~a" (pg-error-message condition))
            (error condition))))))

(defun parse-drop-signature-argument-type (parser)
  "Retain an unresolved DROP input type after validating its syntax."
  (let ((start (sql-parser-pos parser)))
    (handler-case (progn
                    (skip-type-database-qualifier parser)
                    (read-routine-signature-type parser))
      (pg-error (condition)
        (let ((state (pg-error-sqlstate condition)))
          (unless (member state '("42704" "3F000" "0A000" "42601" "22023") :test #'string=)
            (error condition))
          (multiple-value-bind (parts array-p)
              (validate-unresolved-generic-type
               parser start (lambda (p) (or (punct-p p #\,) (punct-p p #\)))))
            ;; Qualifier errors belong to type lookup, after any earlier missing input.
            (when (cddr parts)
              (handler-case (sql-reg-routine-name parts)
                (pg-error (qualification)
                  (return-from parse-drop-signature-argument-type
                    (make-drop-argument-type-issue
                     :kind :error :sqlstate (pg-error-sqlstate qualification)
                     :message (pg-error-message qualification))))))
            (cond ((string= state "3F000")
                   (make-drop-argument-type-issue :kind :schema :name (second (reverse parts))))
                  ((member state '("42704" "0A000") :test #'string=)
                   (make-drop-argument-type-issue
                    :kind :type :name (format nil "~{~a~^.~}~:[~;[]~]" parts array-p)))
                  ;; FLOAT precision is checked by the C grammar itself.
                  ((and (string= state "22023")
                        (not (equal parts '("float"))))
                   (make-drop-argument-type-issue
                    :kind :error :sqlstate state :message (pg-error-message condition)))
                  (t (error condition)))))))))

(defun validate-reg-signature-framing (parser text type)
  "Check signature framing before type parsing can raise a hard error."
  (let ((depth 0)
        (after-comma nil))
    (loop for index from 0
          for token = (pcur parser index)
          for kind = (token-kind token)
          for value = (token-value token)
          do (cond
               ((eq kind :eof) (return))
               ((and (eq kind :punct) (string= value ")")
                     (eq (token-kind (pcur parser (1+ index))) :eof))
                (when (and (zerop depth) (not after-comma))
                  (return-from validate-reg-signature-framing))
                (return))
               ((and (eq kind :punct) (zerop depth) (string= value ","))
                (when (or (zerop index) after-comma) (return))
                (setf after-comma t))
               (t
                (setf after-comma nil)
                (when (eq kind :punct)
                  (cond ((member value '("(" "[") :test #'string=) (incf depth))
                        ((member value '(")" "]") :test #'string=) (decf depth))))))))
  (ereport "22P02" "invalid input syntax for type ~a: ~s" type text))

(defun parse-reg-signature-arguments (parser text type &optional allow-none-p)
  "Parse types after the outer left parenthesis has been consumed."
  (validate-reg-signature-framing parser text type)
  (flet ((at-end () (and (punct-p parser #\)) (eq (token-kind (pcur parser 1)) :eof)))
         (missing-argument-p ()
           (when (and allow-none-p (kw-p parser "none"))
             (let ((next (pcur parser 1)))
               (unless (and (eq (token-kind next) :punct)
                            (member (token-value next) '("," ")") :test #'string=))
                 (syntax-error parser)))
             (pnext parser)
             t)))
    (unless (at-end)
      (loop for index from 0
            for argument = (unless (missing-argument-p)
                             (parse-regprocedure-argument-type parser))
            when (>= index +max-routine-input-arguments+)
              do (ereport "54023" "too many arguments")
            collect argument
            while (match-punct parser #\,)
            finally (unless (at-end) (syntax-error parser))))))

(defun parse-reg-routine-name (parser)
  "Read the dotted identifiers of a routine identity."
  (loop collect (pident parser) while (match-punct parser #\.)))

(defun parse-regproc-reference (text)
  "Read a routine identity with no signature."
  (handler-case
      (let* ((parser (make-sql-parser :tokens (tokenize text)))
             (names (parse-reg-routine-name parser)))
        (unless (at-eof-p parser) (syntax-error parser))
        names)
    (pg-error ()
      (ereport "42602" "invalid name syntax"))))

(defun parse-regprocedure-reference (text)
  "Parse the signature envelope before resolving its argument type names."
  (multiple-value-bind (parser reference)
      (handler-case
          (let* ((parser (make-sql-parser :tokens (tokenize text)))
                 (reference (parse-reg-routine-name parser)))
            (expect-punct parser #\()
            (values parser reference))
        (pg-error (condition)
          (if (string= (pg-error-sqlstate condition) "42601")
              (ereport "22P02" "invalid input syntax for type regprocedure: ~s" text)
              (error condition))))
    (values reference (parse-reg-signature-arguments parser text "regprocedure"))))

(defun parse-regoperator-reference (text)
  "Read an optional schema, operator token, and two signature types."
  (multiple-value-bind (parser operator schema)
      (handler-case
          (let* ((parser (make-sql-parser :tokens (tokenize text)))
                 (schema (when (and (eq (pkind parser) :ident)
                                    (let ((next (pcur parser 1)))
                                      (and next (eq (token-kind next) :punct)
                                           (string= (token-value next) "."))))
                           (prog1 (pident parser) (expect-punct parser #\.))))
                 (operator (if (or (eq (pkind parser) :op)
                                   (and (eq (pkind parser) :ident)
                                        (token-quoted-p (pcur parser))))
                               (prog1 (pval parser) (pnext parser))
                               (syntax-error parser))))
            (expect-punct parser #\()
            (values parser operator schema))
        (pg-error (condition)
          (if (string= (pg-error-sqlstate condition) "42601")
              (ereport "22P02" "invalid input syntax for type regoperator: ~s" text)
              (error condition))))
    (let ((types (parse-reg-signature-arguments parser text "regoperator" t)))
      (case (length types)
        (1 (ereport "42P02" "missing argument"
                    :hint "Use NONE to denote the missing argument of a unary operator."))
        (2 (values operator schema (first types) (second types)))
        (otherwise (ereport "54023" "too many arguments"
                            :hint "Provide two argument types for operator."))))))

(defun parse-postfix-expression (p)
  (let* ((bare-array-p (kw-p p "array"))
         (expression (parse-primary p)))
    (loop
      (cond
        ((and (kw-p p "collate") (not (column-default-collation-p p)))
         (pnext p)
         (multiple-value-bind (name schema) (parse-collation-name p)
           (setf expression (list :collate expression name schema))))
        ((match-op p "::")
         (multiple-value-bind (type typmod) (parse-cast-type p t)
           (setf expression (list :cast expression type typmod))))
        ((punct-p p #\[)
         ;; A bare ARRAY constructor has no indirection in gram.y, including
         ;; when a COLLATE clause precedes the bracket.
         (when bare-array-p (syntax-error p))
         (pnext p)
         (let ((dimensions nil) (slice-p nil))
           (loop
             (let* ((first (unless (op-p p ":") (parse-expr p)))
                    (colon (match-op p ":"))
                    (upper (if colon (unless (punct-p p #\]) (parse-expr p)) first)))
               (when colon (setf slice-p t))
               (push (list colon (if colon first nil) upper) dimensions)
               (expect-punct p #\]))
             (unless (match-punct p #\[) (return)))
           (setf dimensions (nreverse dimensions)
                 expression
                 (if slice-p
                     (list :array-slice expression
                           (mapcar (lambda (dimension)
                                     (if (first dimension)
                                         (rest dimension)
                                         (list (list :const 1) (third dimension))))
                                   dimensions))
                     (list :array-subscript expression (mapcar #'third dimensions))))))
        ((match-punct p #\.)
         (setf expression
               (if (match-op p "*") (list :record-expand expression)
                   (list :record-field expression (pident p)))))
        (t (return expression))))))

(defun parse-unary (p)
  "Parse prefix operators; generic Op takes an additive expression as its operand."
  (cond
    ((qualified-operator-start-p p) (list :unary (parse-qualified-operator p) (parse-additive p)))
    ((and (eq (pkind p) :op) (not (member (pval p) '("-" "+" "*" "/" "%" "^" "=" "<>" "!=" "<" ">" "<=" ">=" "::" ":=" "=>") :test #'string=)))
     (let ((op (pval p)))
       (pnext p)
       (list :unary op (parse-additive p))))
    ((or (op-p p "-") (op-p p "+"))
     (signed-raw-expression (token-value (pnext p)) (parse-unary p)))
    (t (parse-postfix-expression p))))

(defun parse-call-argument (parser)
  "Parse a positional argument or a named argument using => or :=."
  (let ((next (pcur parser 1)))
    (if (and (eq (pkind parser) :ident) next
             (eq (token-kind next) :op)
             (member (token-value next) '("=>" ":=") :test #'string=))
        (let ((name (pident parser)))
          (pnext parser)
          (list :named-arg name (parse-expr parser)))
        (parse-expr parser))))

(defun parse-substring-clause (p source)
  "Read SQL SUBSTRING bounds and return arguments in catalog order."
  (when (match-kw p "similar")
    (let ((pattern (parse-expr p)))
      (expect-kw p "escape")
      (let ((escape (parse-expr p)))
        (expect-punct p #\))
        (return-from parse-substring-clause (list source pattern escape)))))
  (let ((from-p (match-kw p "from")))
    (unless from-p (expect-kw p "for"))
    (let* ((bound (parse-expr p))
           (arguments
             (if from-p
                 (if (match-kw p "for")
                     (list source bound (parse-expr p))
                     (list source bound))
                 (if (match-kw p "from")
                     (list source (parse-expr p) bound)
                     (list source (list :const 1) (list :cast bound :int4 -1))))))
      (expect-punct p #\))
      arguments)))

(defun parse-overlay-clause (p source)
  "Read the replacement and bounds after PLACING in SQL OVERLAY syntax."
  (let ((replacement (parse-expr p)))
    (expect-kw p "from")
    (let* ((start (parse-expr p))
           (arguments (list source replacement start)))
      (when (match-kw p "for")
        (setf arguments (nconc arguments (list (parse-expr p)))))
      (expect-punct p #\))
      arguments)))

(defun parse-call-arguments (p &optional reject-variadic special-syntax)
  "Read arguments after the opening parenthesis; VARIADIC may occur only last."
  (if (match-punct p #\))
      (values nil nil nil)
      (let ((arguments nil) (variadic nil) (order nil))
        (loop
          (when (and reject-variadic (kw-p p "variadic")) (syntax-error p))
          (setf variadic (and (not (token-quoted-p (pcur p))) (match-kw p "variadic")))
          (let ((argument (parse-call-argument p)))
            (when (and special-syntax (not arguments) (not variadic)
                       (not (eq (first argument) :named-arg)))
              (cond
                ((and (string= special-syntax "substring")
                      (or (kw-p p "from") (kw-p p "for") (kw-p p "similar")))
                 (return-from parse-call-arguments
                   (values (parse-substring-clause p argument) nil nil "pg_catalog")))
                ((and (string= special-syntax "overlay") (match-kw p "placing"))
                 (return-from parse-call-arguments
                   (values (parse-overlay-clause p argument) nil nil "pg_catalog")))))
            (push argument arguments))
          (when (or variadic (not (match-punct p #\,))) (return)))
        (when (match-kw p "order")
          (expect-kw p "by")
          (setf order (parse-order-list p t)))
        (expect-punct p #\))
        (values (nreverse arguments) variadic order))))

(defun parse-trim-call (p)
  "Translate SQL TRIM syntax to the corresponding catalog routine."
  (let* ((name (cond ((match-kw p "leading") "ltrim")
                     ((match-kw p "trailing") "rtrim")
                     (t (match-kw p "both") "btrim")))
         (arguments
           (if (match-kw p "from")
               (parse-expr-list p)
               (let ((first (parse-expr p)))
                 (cond ((match-kw p "from")
                        (nconc (parse-expr-list p) (list first)))
                       ((match-punct p #\,) (cons first (parse-expr-list p)))
                       (t (list first)))))))
    (expect-punct p #\))
    (list :func name arguments :schema "pg_catalog")))

(defun parse-function-call (p name &optional schema minmax-syntax-p windowless-p quoted-p)
  "Parse a call or OVER expression, preserving special GREATEST/LEAST syntax.
WINDOWLESS-P excludes OVER where the FROM grammar requires a plain call."
  (when (and (not (or schema quoted-p))
             (member name '("bit" "varchar") :test #'string=))
    (when windowless-p (syntax-error p))
    ;; Bare BIT and VARCHAR introduce type literals. Quoted and qualified
    ;; names remain ordinary calls, including PostgreSQL's type-call syntax.
    (decf (sql-parser-pos p))
    (let* ((bit-p (string= name "bit"))
           (typmod (if bit-p (parse-bit-typmod p 1) (parse-varchar-typmod p))))
      (unless (eq (pkind p) :string) (syntax-error p))
      (return-from parse-function-call
        (list :cast (list :const (token-value (pnext p))) (if bit-p :bit :varchar) typmod))))
  (when (and (not (or schema quoted-p)) (string= name "extract"))
    (let ((field (case (pkind p)
                   ((:ident :string) (token-value (pnext p)))
                   (otherwise (syntax-error p "expected an extraction field")))))
      (expect-kw p "from")
      (let ((source (parse-expr p)))
        (expect-punct p #\))
        (return-from parse-function-call
          (list :func name (list (list :const field) source) :schema "pg_catalog")))))
  (when (and (not (or schema quoted-p)) (string= name "merge_action"))
    (expect-punct p #\))
    (return-from parse-function-call (list :func name nil :merge-action-syntax t)))
  (when (and (not (or schema quoted-p)) (string= name "normalize"))
    (let* ((source (parse-expr p))
           (form (when (match-punct p #\,)
                   (or (parse-unicode-normal-form p)
                       (syntax-error p "expected a Unicode normalization form")))))
      (expect-punct p #\))
      (return-from parse-function-call
        (list :func name (if form (list source form) (list source)) :schema "pg_catalog"))))
  (when (and (not (or schema quoted-p)) (string= name "trim"))
    (return-from parse-function-call (parse-trim-call p)))
  (when (and (not (or schema quoted-p)) (string= name "nullif"))
    (let ((left (parse-expr p)))
      (expect-punct p #\,)
      (let ((right (parse-expr p)))
        (expect-punct p #\))
        (return-from parse-function-call (list :nullif left right)))))
  (when (and (not (or schema quoted-p)) (string= name "position"))
    (let ((needle (parse-comparison p t)))
      (expect-kw p "in")
      (let ((source (parse-comparison p t)))
        (expect-punct p #\))
        (return-from parse-function-call
          (list :func name (list source needle) :schema "pg_catalog")))))
  (when (and minmax-syntax-p (kw-p p "all"))
    (syntax-error p))
  (let* ((distinct (match-kw p "distinct"))
         (all (and (not distinct) (match-kw p "all")))
         (call
           (if (and (not distinct) (not all) (not minmax-syntax-p) (match-op p "*"))
               (progn
                 (expect-punct p #\))
                 (append (list :func name nil :call-star t)
                         (when schema (list :schema schema))))
               (multiple-value-bind (arguments variadic order syntax-schema)
                   (parse-call-arguments p (or distinct all)
                                         (unless (or schema quoted-p distinct all) name))
                 (when (and (or distinct all) (null arguments))
                   (syntax-error p))
                 (append (list :func name arguments)
                         (when minmax-syntax-p (list :minmax-syntax-p t))
                         (when (or syntax-schema schema) (list :schema (or syntax-schema schema)))
                         (when variadic (list :variadic t))
                         (when distinct (list :call-distinct t))
                         (when order (list :call-order order))))))
         (within-group
           (when (and (kw-p p "within")
                      (let ((probe (copy-sql-parser p)))
                        (pnext probe)
                        (kw-p probe "group")))
             (when (or minmax-syntax-p windowless-p) (syntax-error p))
             (let ((position (1+ (token-pos (pnext p)))))
               (expect-kw p "group")
               (cons position
                     (with-parens (p)
                       (expect-kw p "order")
                       (expect-kw p "by")
                       (parse-order-list p t)))))))
    (when (and minmax-syntax-p (or (kw-p p "filter") (kw-p p "over")))
      (syntax-error p))
    (when (and (kw-p p "filter")
               (let ((probe (copy-sql-parser p)))
                 (pnext probe)
                 (punct-p probe #\()))
      (pnext p)
      (setf (getf (cdddr call) :call-filter)
            (with-parens (p)
              (expect-kw p "where")
              (parse-expr p))))
    (when (and (or (kw-p p "respect") (kw-p p "ignore"))
               (let ((probe (copy-sql-parser p)))
                 (pnext probe)
                 (kw-p probe "nulls")))
      (setf (getf (cdddr call) :null-treatment) (if (kw-p p "ignore") :ignore :respect))
      (pnext p)
      (expect-kw p "nulls"))
    (when (and windowless-p (kw-p p "over")) (syntax-error p))
    (let ((window (when (match-kw p "over")
                    (if (punct-p p #\() (parse-window-definition p) (pident p)))))
      (when within-group
        (let* ((options (cdddr call))
               (conflict (cond ((getf options :call-order)
                                "cannot use multiple ORDER BY clauses with WITHIN GROUP")
                               ((getf options :call-distinct)
                                "cannot use DISTINCT with WITHIN GROUP")
                               ((getf options :variadic)
                                "cannot use VARIADIC with WITHIN GROUP"))))
          (when conflict
            (ereport "42601" conflict :position (first within-group))))
        (setf (getf (cdddr call) :call-within-group) (rest within-group)))
      (if window (list :window call window) call))))

(defun parse-case-expression (p)
  (let ((input (unless (kw-p p "when") (parse-expr p)))
        (branches nil))
    (loop while (match-kw p "when")
          do (let ((condition (parse-expr p)))
               (expect-kw p "then")
               (push (list condition (parse-expr p)) branches)))
    (unless branches (ereport "42601" "CASE requires a WHEN clause"))
    (let ((otherwise (if (match-kw p "else") (parse-expr p) (list :const +null+))))
      (expect-kw p "end")
      (if input (list :simple-case (nreverse branches) otherwise input)
          (list :case (nreverse branches) otherwise)))))

(defun parse-array-expression (p)
  (expect-punct p #\[)
  (let ((items nil))
    (labels ((item () (if (punct-p p #\[) (parse-array-expression p) (parse-expr p))))
      (unless (punct-p p #\])
        (push (item) items)
        (loop while (match-punct p #\,) do (push (item) items))))
    (expect-punct p #\])
    (list :array-literal (nreverse items))))

(defun parse-primary (p)
  (cond
    ((eq (pkind p) :parameter)
     (list (if *plpgsql-source* :plpgsql-parameter :parameter)
           (token-value (pnext p))))
    ((eq (pkind p) :numeric)
     (list :numeric-literal (token-value (pnext p))))
    ((eq (pkind p) :bit-string) (list :bit-literal (token-value (pnext p))))
    ((member (pkind p) '(:integer :string))
     (parse-constant-token p))
    ((match-punct p #\()
     (let ((start (1- (sql-parser-pos p))))
       (with-parens (p :opening-consumed t)
         (if (select-keyword-start-p p)
             (list :sublink :scalar (parse-select-expression p) nil nil)
             (let ((expression (parse-expr p)))
               (cond
                 ((match-punct p #\,)
                  (let ((fields (cons expression (parse-expr-list p))))
                    (setf (sql-parser-last-row-start p) start)
                    (list :row-constructor fields)))
                 ((and (eq (first expression) :sublink)
                       (eq (second expression) :scalar) (kw-p p "union"))
                  (list :sublink :scalar (parse-select-tail p (third expression)) nil nil))
                 (t expression)))))))
    ((and (kw-p p "row") (not (token-quoted-p (pcur p)))
          (let ((next (pcur p 1)))
            (and next (eq (token-kind next) :punct) (string= (token-value next) "("))))
     (let ((start (sql-parser-pos p)))
       (pnext p)
       (let ((fields (with-parens (p) (unless (punct-p p #\)) (parse-expr-list p)))))
         (setf (sql-parser-last-row-start p) start)
         (list :row-constructor fields))))
    ((and (not (token-quoted-p (pcur p))) (match-kw p "cast"))
     (with-parens (p)
       (let ((argument (parse-expr p)))
         (expect-kw p "as")
         (multiple-value-bind (type typmod) (parse-cast-type p t)
           (list :cast argument type typmod)))))
    ((and (not (token-quoted-p (pcur p))) (match-kw p "coalesce"))
     (with-parens (p)
       (list :coalesce (parse-expr-list p))))
    ((match-kw p "case") (parse-case-expression p))
    ((match-kw p "exists")
     (list :sublink :exists (with-parens (p) (parse-select-expression p)) nil nil))
    ((match-kw p "array")
     (if (punct-p p #\()
         (list :sublink :array (with-parens (p) (parse-select-expression p)) nil nil)
         (parse-array-expression p)))
    ((match-kw p "null") (list :const +null+))
    ((match-kw p "default") (list :default))
    ((match-kw p "true") (list :bool t))
    ((match-kw p "false") (list :bool nil))
    ((and (kw-p p "interval")
          (let ((next (pcur p 1)))
            (and next (eq (token-kind next) :punct) (string= (token-value next) "("))))
     (pnext p)
     (let ((typmod (parse-interval-typmod p)))
       (unless (eq (pkind p) :string) (syntax-error p "expected interval literal"))
       (list :cast (list :const (token-value (pnext p))) :interval typmod)))
    ((and (not (token-quoted-p (pcur p)))
          (or (kw-p p "date") (kw-p p "time") (kw-p p "timestamp") (kw-p p "timestamptz")
              (kw-p p "interval") (kw-p p "uuid") (kw-p p "inet") (kw-p p "bytea") (kw-p p "aclitem"))
          (eq (token-kind (pcur p 1)) :string))
     (let ((type (cond ((kw-p p "date") :date) ((kw-p p "time") :time)
                       ((kw-p p "timestamp") :timestamp) ((kw-p p "interval") :interval)
                       ((kw-p p "uuid") :uuid) ((kw-p p "inet") :inet)
                       ((kw-p p "bytea") :bytea)
                       ((kw-p p "aclitem") :aclitem)
                       (t :timestamptz))))
       (pnext p)
       (let ((value (token-value (pnext p))))
         (list :cast (list :const value) type (if (eq type :interval) (parse-interval-typmod p) -1)))))
    ((and (kw-p p "collation") (not (token-quoted-p (pcur p)))
          (let ((next (pcur p 1)))
            (and next (eq (token-kind next) :ident)
                 (not (token-quoted-p next)) (string= (token-value next) "for"))))
     (pnext p)
     (expect-kw p "for")
     (with-parens (p)
       (list :func "pg_collation_for" (list (parse-expr p)) :schema "pg_catalog")))
    ((and (kw-p p "system_user") (not (token-quoted-p (pcur p))))
     (pnext p)
     (list :func "system_user" nil :schema "pg_catalog"))
    ((eq (pkind p) :ident)
     (let* ((quoted (token-quoted-p (pcur p)))
            (name (pident p)))
       (cond
         ((match-punct p #\.)
          (if (match-op p "*")
              (list :whole-row name)
              (let ((col (pident p)))
                (cond ((match-punct p #\()
                       (parse-function-call p col name))
                      ((match-punct p #\.)
                       (multiple-value-bind (function schema quoted-p)
                           (parse-qualified-function-tail p name col)
                         (pnext p)
                         (parse-function-call p function schema nil nil quoted-p)))
                      (t (list :column name col))))))
         ((match-punct p #\()
          (parse-function-call p name nil (and (not quoted) (member name '("greatest" "least") :test #'string=))
                               nil quoted))
         ((and (not quoted) (member name '("current_role" "current_user" "session_user" "user"
                                           "current_database" "current_schema" "current_catalog")
                                    :test #'string=))
          (list :func name '()))
         (t (list :column name)))))
    (t (syntax-error p))))
