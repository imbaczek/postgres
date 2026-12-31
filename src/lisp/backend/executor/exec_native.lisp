;;;; Resolve typed operations shared by scalar binding, projection and expression evaluation.

(in-package #:pg)

(defvar *simple-case-value* nil
  "Evaluation value of the innermost simple CASE test placeholder.")

(declaim (inline scalar-arithmetic-type))

(defun scalar-arithmetic-type (expr)
  "Identify the integer, decimal or IEEE operation shared by both evaluators.
The result type alone cannot distinguish subtraction of two pg_lsn values
from decimal subtraction, or dates from integers."
  (let ((op (second expr)))
    (when (and (= (length op) 1) (find (char op 0) "+-*/%"))
      (let ((type (expr-type expr))
            (left (expr-type (third expr)))
            (right (expr-type (fourth expr))))
        (when (case type
                ((:int2 :int4 :int8)
                 (and (member left '(:int2 :int4 :int8)) (member right '(:int2 :int4 :int8))))
                (:numeric
                 (and (member left '(:int2 :int4 :int8 :numeric)) (member right '(:int2 :int4 :int8 :numeric))))
                ((:float4 :float8) (and (eq left type) (eq right type))))
          type)))))

(defun varchar-text-column-argument (argument &optional (signature nil signature-p))
  "Unwrap a varchar column's byte-preserving cast to text.
If supplied, SIGNATURE must be the exact native text binding for inline length counts."
  (if (and (consp argument) (eq (first argument) :cast)
           (eq (expr-type argument) :text)
           (consp (second argument)) (eq (first (second argument)) :col)
           (eq (expr-type (second argument)) :varchar)
           (or (not signature-p) (equal signature '(:text))))
      (second argument)
      argument))

(defun toast-length-mode (expression)
  "Identify the TOAST length operation shared by projection planning and evaluation."
  (let ((name (second expression))
        (arguments (third expression)))
    (when (and arguments (null (rest arguments)))
      (let ((type (expr-type (first arguments))))
        (cond
          ((string= name "octet_length")
           (when (member type '(:text :varchar :bytea)) :octets))
          ((eq type :bytea)
           (when (string= name "length") :octets))
          ((and (member type '(:text :varchar))
                (member name '("length" "char_length" "character_length") :test #'string=))
           :characters))))))

(defun native-integer-evaluator (call)
  "Resolve exact unary and binary integer bindings with no routine context."
  (when (and (eq (first call) :func) (member (expr-type call) '(:int2 :int4 :int8)))
    (let* ((arguments (third call))
           (options (cdddr call))
           (signature (getf options :builtin-argument-types)))
      (when (and (not (getf options :routine-signature))
                 (consp signature) (member (length signature) '(1 2))
                 (= (length signature) (length arguments))
                 (every (lambda (type argument)
                          (and (member type '(:int2 :int4 :int8)) (eq type (expr-type argument))))
                        signature arguments))
        (let* ((builtin (find-scalar-builtin-signature (second call) signature))
               (evaluate (and builtin (scalar-builtin-evaluator builtin))))
          (when (and evaluate (not (consp evaluate))
                     (scalar-builtin-strict-p builtin)
                     (eq (scalar-builtin-volatility builtin) :immutable)
                     (eq (scalar-builtin-result-type builtin) (expr-type call)))
            evaluate))))))
(defun native-unary-integer-column (call)
  "Return the strict immutable evaluator and zero-based input slot."
  (when (and (eq (first call) :func) (null (rest (third call)))
             (eq (first (first (third call))) :col))
    (let ((evaluate (native-integer-evaluator call)))
      (when evaluate (values evaluate (1- (second (first (third call)))))))))
(defun native-length-input (expression)
  "Return the inline length mode and operand of an exact native binding."
  (let* ((name (second expression))
         (octets-p (string= name "octet_length"))
         (length-p (string= name "length")))
    (when (or octets-p length-p (string= name "char_length") (string= name "character_length"))
      (let ((signature (getf (cdddr expression) :builtin-argument-types))
            (input (first (third expression))))
        (when (and (consp signature) (null (rest signature)))
          (case (first signature)
            (:bytea (when (or octets-p length-p) (values :octets input)))
            (:text (values (if octets-p :octets :characters)
                           (varchar-text-column-argument input signature)))))))))

(defun native-length-inline-value (value mode)
  (cond ((eq value +null+) +null+)
        ((eq mode :octets) (sql-varlena-octet-length value))
        ((heap-inline-character-count-p value) (heap-inline-character-count-size value))
        (t (length value))))
(defun native-concat-length (left right mode type)
  "Measure two non-NULL concatenation operands using the native result limits."
  (ecase type
    (:bytea
     (if (and (typep left '(vector (unsigned-byte 8)))
              (typep right '(vector (unsigned-byte 8))))
         (sql-bytea-concat-size (length left) (length right))
         (native-length-inline-value (sql-bytea-concat left right) mode)))
    (:text
     (let ((characters (and (stringp left) (stringp right)
                            (+ (length left) (length right)))))
       ;; Allow four UTF-8 bytes per character plus the varlena header.
       (if (and characters
                (<= characters (min (floor (- #x3fffffff 4) 4)
                                    (1- array-dimension-limit)
                                    (1- array-total-size-limit))))
           (ecase mode
             (:characters characters)
             (:octets (+ (sql-text-octet-length left) (sql-text-octet-length right))))
           (native-length-inline-value (sql-text-concat left right) mode))))))
