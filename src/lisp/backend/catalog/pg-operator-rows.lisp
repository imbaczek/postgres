;;;; Access methods, operators, operator classes and support procedure links.

(in-package #:pg)

(defconstant +sql-heap-access-method-oid+ 2)
(defparameter +sql-supported-access-methods+
  `((,+sql-heap-access-method-oid+ "heap" #\t 3 "heap_tableam_handler" :table-am-handler
                                   "heap table access method" "row-oriented heap table access method handler")
    (,+sql-btree-access-method-oid+ "btree" #\i 330 "bthandler" :index-am-handler
                                    "b-tree index access method" "btree index access method handler")
    (,+sql-gin-access-method-oid+ "gin" #\i 333 "ginhandler" :index-am-handler
                                  "GIN index access method" "gin index access method handler")
    (,+sql-brin-access-method-oid+ "brin" #\i 335 "brinhandler" :index-am-handler
                                   "block range index (BRIN) access method" "brin index access method handler"))
  "Bootstrap access methods for native tables and indexes.
Each entry records the method OID, name, kind, handler OID, handler name,
handler result type, method description, and handler description.")

(defun sql-access-method-rows ()
  (loop for (oid name kind handler) in +sql-supported-access-methods+
        collect (vector oid name handler (char-code kind))))

(defun sql-opclass-is-visible (oid)
  "All supported operator classes are in the implicitly visible pg_catalog."
  (if (or (assoc oid +sql-btree-operator-classes+) (assoc oid +lossy-index-classes+)) t +null+))

(defun sql-opfamily-is-visible (oid)
  "All supported operator families are in the implicitly visible pg_catalog."
  (if (or (find oid +sql-btree-operator-classes+ :key #'third)
          (find oid +lossy-index-classes+ :key #'third)) t +null+))

(defun sql-catalog-binary-operator (operator left right)
  "Find a built-in binary operator by its exact operand types."
  (find-if (lambda (entry)
             (and (eq (first entry) left)
                  (eq (or (nth 14 entry) left) right)
                  (string= (second entry) operator)))
           +sql-catalog-binary-operators+))

(defun sql-regoperator-input (text)
  "Resolve an exact catalogued operator signature or a numeric OID."
  (if (and (plusp (length text)) (every (lambda (char) (find char "0123456789")) text))
      (sql-oid-input text)
      (multiple-value-bind (operator schema left right) (parse-regoperator-reference text)
        (or (and (or (null schema) (string= schema "pg_catalog"))
                 (if (null left)
                     (second (sql-catalog-prefix-operator operator right))
                     (third (sql-catalog-binary-operator operator left right))))
            (ereport "42883" "operator does not exist: ~a" text)))))

(defun sql-catalog-operator-by-oid (oid)
  (find oid +sql-catalog-binary-operators+ :key #'third))

(defun sql-catalog-binary-negator (operator left right)
  "Return the name of the exact signature's pg_operator.oprnegate, if any."
  (let ((oid (fifth (sql-catalog-binary-operator operator left right))))
    (when (and oid (plusp oid))
      (second (sql-catalog-operator-by-oid oid)))))

(defun sql-catalog-prefix-operator-by-oid (oid)
  (find oid +sql-catalog-prefix-operators+ :key #'second))

(defun sql-operator-is-visible (oid)
  "All admitted operators are in the implicitly visible pg_catalog."
  (if (or (sql-catalog-operator-by-oid oid) (sql-catalog-prefix-operator-by-oid oid)) t +null+))

(defun sql-operator-description (oid)
  "Return the C bootstrap description for an admitted operator."
  (let ((prefix (sql-catalog-prefix-operator-by-oid oid)))
    (when prefix
      (return-from sql-operator-description
        (cdr (assoc (fifth prefix)
                    '(("-" . "negate") ("@" . "absolute value")
                      ("|/" . "square root") ("||/" . "cube root")
                      ("+" . "unary plus") ("~" . "bitwise not"))
                    :test #'string=)))))
  (case oid
    (966 (return-from sql-operator-description "add/update ACL item"))
    (967 (return-from sql-operator-description "remove ACL item"))
    ((968 2751) (return-from sql-operator-description "contains"))
    (2750 (return-from sql-operator-description "overlaps"))
    (2752 (return-from sql-operator-description "is contained by")))
  (let* ((entry (sql-catalog-operator-by-oid oid))
         (operator (second entry)))
    (when entry
      (when (eq (first entry) :bit)
        (cond ((string= operator "<<") (return-from sql-operator-description "bitwise shift left"))
              ((string= operator ">>") (return-from sql-operator-description "bitwise shift right"))))
      (cdr (assoc operator
                  '(("^@" . "starts with") ("=" . "equal") ("<>" . "not equal")
                    ("<" . "less than") ("<=" . "less than or equal")
                    (">" . "greater than") (">=" . "greater than or equal")
                    ("<<" . "is subnet") ("<<=" . "is subnet or equal")
                    (">>" . "is supernet") (">>=" . "is supernet or equal")
                    ("&&" . "overlaps (is subnet or supernet)")
                    ("&" . "bitwise and") ("|" . "bitwise or") ("#" . "bitwise exclusive or")
                    ("-" . "subtract") ("+" . "add") ("||" . "concatenate"))
                  :test #'string=)))))

(defun sql-regoperator-output (oid)
  "Render the signature for an admitted built-in operator."
  (let ((prefix (sql-catalog-prefix-operator-by-oid oid)))
    (when prefix
      (return-from sql-regoperator-output
        (format nil "~a(NONE,~a)" (fifth prefix)
                (sql-format-type-name (first prefix) +null+)))))
  (let ((entry (sql-catalog-operator-by-oid oid)))
    (if entry
        (destructuring-bind (left operator &optional oid commutator negator function restriction
                                             join name source member family strategy hash-p right result)
            entry
          (declare (ignore oid commutator negator function restriction join name source member family strategy hash-p result))
          (format nil "~a(~a,~a)" operator
                  (sql-format-type-name left +null+)
                  (sql-format-type-name (or right left) +null+)))
        (format nil "~d" oid))))

(defun sql-operator-rows ()
  (nconc
   (loop for (type operator oid commutator negator function restriction join
                   nil nil nil nil nil hash-p right result)
           in +sql-catalog-binary-operators+
         for type-oid = (sql-native-signature-type-oid type)
         collect (vector oid operator 11 +bootstrap-role-oid+ (char-code #\b)
                         (and (string= operator "=") (not (eq type :aclitem)))
                         hash-p type-oid (sql-native-signature-type-oid (or right type)) (type-oid (or result :bool))
                         commutator negator function restriction join))
   (loop for (type oid function nil operator) in +sql-catalog-prefix-operators+
         for type-oid = (type-oid type)
         collect (vector oid operator 11 +bootstrap-role-oid+ (char-code #\l)
                         nil nil 0 type-oid type-oid 0 0 function 0 0))))

(defun sql-access-method-operator-rows ()
  (nconc
   (loop for (type nil operator nil nil nil nil nil nil nil oid family strategy nil right)
           in +sql-catalog-binary-operators+
         when strategy
           collect (vector oid family (sql-native-signature-type-oid type)
                           (sql-native-signature-type-oid (or right type)) strategy (char-code #\s)
                           operator (if (find family +lossy-index-classes+ :key #'third)
                                        +sql-gin-access-method-oid+ +sql-btree-access-method-oid+) 0))
   (loop for (left nil operator nil nil nil nil nil nil nil nil nil strategy nil right)
           in +sql-catalog-comparison-operators+
         for (nil family nil base . types) = (assoc left +brin-minmax-members+)
         for position = (position (or right left) types)
         when (and position strategy)
           collect (vector (+ base (* position 5) (1- strategy)) family
                           (type-oid left) (type-oid (or right left)) strategy (char-code #\s)
                           operator +sql-brin-access-method-oid+ 0))))

(defun sql-access-method-procedure-rows ()
  "Project support numbers and procedure identities from pg_amproc.dat."
  (nconc
   (loop for (oid left right support-number procedure-oid nil family) in +sql-btree-support+
         collect (vector oid (or family 1976) (sql-native-signature-type-oid left)
                         (sql-native-signature-type-oid right) support-number procedure-oid))
   (loop for (number procedure) in +gin-jsonb-support+
         for oid from 10289
         collect (vector oid 4036 (type-oid :jsonb) (type-oid :jsonb) number procedure))
   (loop for (number procedure) in +gin-trigram-support+
         for oid from 16026
         collect (vector oid 16018 (type-oid :text) (type-oid :text) number procedure))
   (loop for (type family first) in +brin-minmax-members+
         for input = (type-oid type)
         append (loop for (number procedure) in +brin-minmax-support+
                      for oid from first
                      collect (vector oid family input input number procedure)))))

(defun sql-btree-key-storage-description (input-oid)
  "Return the storage OID and length override for an operator class, when present."
  ;; C's name_ops stores a cstring rather than the padded name datum.
  (when (= input-oid (type-oid :name))
    (values (type-oid :cstring) (sql-expression-type-length :cstring))))

(defun sql-operator-class-rows ()
  (nconc
   (loop for (oid name family nil type) in +sql-btree-operator-classes+
         collect (vector oid +sql-btree-access-method-oid+ name 11
                         +bootstrap-role-oid+ family type t (or (sql-btree-key-storage-description type) 0)))
   (loop for (oid name family nil type method storage explicit) in +lossy-index-classes+
         collect (vector oid (index-am-oid (index-access-method method)) name 11
                         +bootstrap-role-oid+ family (type-oid type) (not explicit) (type-oid storage)))))

(defun sql-operator-family-rows ()
  (let ((seen (make-hash-table)))
    (flet ((families (classes method)
             (loop for (nil nil oid name nil am) in classes
                   unless (gethash oid seen)
                     collect (vector oid (or method (index-am-oid (index-access-method am)))
                                     name 11 +bootstrap-role-oid+)
                     and do (setf (gethash oid seen) t))))
      (nconc (families +sql-btree-operator-classes+ +sql-btree-access-method-oid+)
             (families +lossy-index-classes+ nil)))))

(defun sql-index-operator-class-vector (types)
  (make-sql-oidvector (map 'vector #'sql-btree-operator-class-oid types)))
