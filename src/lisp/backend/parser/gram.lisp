;;;; Parser cursor, token matchers, shared clause syntax and source positions.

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

;; Type modifiers can contain expressions, expressions can nest queries,
;; and SQL and procedural bodies recurse through the statement dispatcher.
(declaim (ftype (function (t) *) parse-expr parse-expr-list parse-select-expression)
         (ftype (function (t t) *) parse-select-tail)
         (ftype (function (t &optional t) *) parse-statement))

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

(defun parse-col-id (p)
  "Parse gram.y's ColId where unquoted reserved words must not name objects.
PIDENT alone also consumes these words in more permissive grammar positions."
  (when (and (eq (pkind p) :ident) (zerop (length (pval p))))
    (syntax-error p "zero-length delimited identifier"))
  (when (and (eq (pkind p) :ident) (not (token-quoted-p (pcur p)))
             (member (gethash (pval p) +sql-keywords-needing-identifier-quotes+) '(:reserved :type-function)))
    (syntax-error p))
  (sql-name-input (pident p)))

(defun parse-integer-literal (p)
  (when (eq (pkind p) :numeric) (ereport "0A000" "decimal numeric literals are not supported"))
  (if (eq (pkind p) :integer)
      (token-value (pnext p))
      (syntax-error p "expected integer literal")))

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

(defun match-if-exists (p)
  (and (match-kw p "if") (expect-kw p "exists")))

(defun match-if-not-exists (p)
  (and (match-kw p "if") (expect-kw p "not") (expect-kw p "exists")))

(defun parse-cascade-or-restrict (p)
  "Consume the optional dependency clause, returning true only for CASCADE."
  (or (match-kw p "cascade") (progn (match-kw p "restrict") nil)))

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
