;;;; eval-scalar.lisp -- Scalar comparison, arithmetic, and SQL builtin implementations.

(in-package #:pg)

(defun true-p (v)
  (and v (not (eq v +null+))))

(defun compare-integer-vectors (left right)
  "Compare integer vector contents lexically, then length (as C byteacmp)."
  (loop for a across left
        for b across right
        when (< a b) do (return-from compare-integer-vectors -1)
          when (> a b) do (return-from compare-integer-vectors 1))
  (cond ((< (length left) (length right)) -1)
        ((> (length left) (length right)) 1)
        (t 0)))

(defun compare-sql-array-values (left right)
  (loop for a across left for b across right
        for comparison = (cond ((and (eq a +null+) (eq b +null+)) 0)
                               ((eq a +null+) 1) ((eq b +null+) -1)
                               (t (compare-3way a b)))
        unless (zerop comparison) do (return-from compare-sql-array-values comparison))
  (cond ((< (length left) (length right)) -1)
        ((> (length left) (length right)) 1) (t 0)))

(defun check-record-field-comparison (type ordering-p)
  "Check the reached field's support before handling NULL values.
Equality and ordering require separate support. As in typcache, array support
depends on its element type. Nested record fields are checked only when their
non-NULL record value is reached."
  (when (member type '(:json :json-array))
    (if ordering-p
        (ereport "42883" "could not identify a comparison function for type ~a"
                 (if (eq type :json-array) "json[]" "json"))
        (json-equality-or-order-error type nil))))

(defun compare-sql-records (left right ordering-p)
  "Compare record fields in order, with NULL equal to NULL and greater than non-NULL.
Check each reached pair's declared types and support before inspecting its values.
Equality uses field equality operators, since equality need not imply ordering.
Stop at the first difference, leaving later field types and counts unchecked."
  (loop for left-field in (sql-record-fields left)
        for right-field in (sql-record-fields right)
        for a across (sql-record-values left)
        for b across (sql-record-values right)
        for comparison =
                       (progn
                         (unless (eq (second left-field) (second right-field))
                           (ereport "42804" "cannot compare dissimilar record types"))
                         (check-record-field-comparison (second left-field) ordering-p)
                         (cond ((and (eq a +null+) (eq b +null+)) 0)
                               ((eq a +null+) 1)
                               ((eq b +null+) -1)
                               (ordering-p (compare-3way a b))
                               ((sql-compare "=" a b) 0)
                               (t 1)))
        unless (zerop comparison) do (return-from compare-sql-records comparison))
  (unless (= (length (sql-record-fields left)) (length (sql-record-fields right)))
    (ereport "42804" "cannot compare record types with different numbers of columns"))
  0)

(declaim (inline sql-string-compare))

(defun sql-string-compare (left right)
  "Return a three-way result using the first differing character or length."
  (let ((difference (string/= left right)))
    (cond ((null difference) 0)
          ((= difference (length left)) -1)
          ((= difference (length right)) 1)
          ((char< (char left difference) (char right difference)) -1)
          (t 1))))

(defun compare-3way (a b)
  (cond
    ((and (sql-jsonb-p a) (sql-jsonb-p b)) (sql-jsonb-compare a b))
    ((and (member a '(t nil)) (member b '(t nil)))
     (cond ((eq a b) 0) (a 1) (t -1)))
    ((and (sql-numeric-p a) (sql-numeric-p b))
     (sql-numeric-compare a b))
    ((and (sql-timetz-p a) (sql-timetz-p b)) (sql-timetz-compare a b))
    ((and (sql-uuid-p a) (sql-uuid-p b)) (sql-uuid-compare a b))
    ((and (sql-interval-p a) (sql-interval-p b))
     (let ((left (sql-interval-comparison-value a)) (right (sql-interval-comparison-value b)))
       (cond ((< left right) -1) ((> left right) 1) (t 0))))
    ((and (floatp a) (floatp b)) (sql-float-compare a b))
    ((and (numberp a) (numberp b))
     (cond ((< a b) -1) ((> a b) 1) (t 0)))
    ((and (stringp a) (stringp b))
     (sql-string-compare a b))
    ((and (vectorp a) (vectorp b)
          (every #'integerp a) (every #'integerp b))
     (compare-integer-vectors a b))
    ((and (sql-record-p a) (sql-record-p b))
     (compare-sql-records a b t))
    ((and (sql-array-p a) (vectorp b) (not (stringp b)))
     (compare-3way a (make-sql-array :element-type-id :int2 :elements b
                                     :dimensions (list (length b)) :lower-bounds '(0))))
    ((and (vectorp a) (not (stringp a)) (sql-array-p b))
     (compare-3way (make-sql-array :element-type-id :int2 :elements a
                                   :dimensions (list (length a)) :lower-bounds '(0)) b))
    ((and (sql-array-p a) (sql-array-p b))
     (when (or (eq (sql-array-element-type-id a) :json) (eq (sql-array-element-type-id b) :json))
       (ereport "42883" "could not identify a comparison function for type json"))
     (let ((comparison (compare-sql-array-values (sql-array-elements a) (sql-array-elements b))))
       (if (zerop comparison)
           (let ((rank-comparison (- (length (sql-array-dimensions a)) (length (sql-array-dimensions b)))))
             (if (zerop rank-comparison)
                 (let ((dimensions (compare-integer-vectors (coerce (sql-array-dimensions a) 'vector)
                                                            (coerce (sql-array-dimensions b) 'vector))))
                   (if (zerop dimensions)
                       (compare-integer-vectors (coerce (sql-array-lower-bounds a) 'vector)
                                                (coerce (sql-array-lower-bounds b) 'vector))
                       dimensions))
                 rank-comparison))
           comparison)))
    ((and (vectorp a) (vectorp b)) (compare-sql-array-values a b))
    (t
     (ereport "42883" "operator does not exist: ~a and ~a"
              (type-of a) (type-of b)))))

(defun sql-compare (op a b)
  (sql-strict-let ((left a) (right b))
    (when (and (member op '("=" "<>") :test #'string=)
               (sql-array-p left) (sql-array-p right)
               (or (eq (sql-array-element-type-id left) :json)
                   (eq (sql-array-element-type-id right) :json))
               (or (not (equal (sql-array-dimensions left) (sql-array-dimensions right)))
                   (not (equal (sql-array-lower-bounds left) (sql-array-lower-bounds right)))))
      (return-from sql-compare (string= op "<>")))
    (when (and (member op '("=" "<>") :test #'string=)
               (sql-array-p left) (sql-array-p right)
               (or (eq (sql-array-element-type-id left) :json)
                   (eq (sql-array-element-type-id right) :json)))
      (ereport "42883" "could not identify an equality operator for type json"))
    (let ((c (if (and (member op '("=" "<>") :test #'string=)
                      (sql-record-p left) (sql-record-p right))
                 (compare-sql-records left right nil)
                 (compare-3way left right))))
      (cond
        ((string= op "=") (zerop c))
        ((string= op "<>") (not (zerop c)))
        ((string= op "<") (minusp c))
        ((string= op "<=") (not (plusp c)))
        ((string= op ">") (plusp c))
        ((string= op ">=") (not (minusp c)))
        (t (ereport "XX000" "bad comparison operator ~a" op))))))

(defun sql-arith (op a b)
  (sql-strict-let ((left a) (right b))
    (unless (and (integerp left) (integerp right))
      (ereport "42883" "operator does not exist: ~a ~a ~a"
               (type-of left) op (type-of right)))
    (cond
      ((string= op "+") (+ left right))
      ((string= op "-") (- left right))
      ((string= op "*") (* left right))
      ((string= op "/")
       (when (zerop right)
         (ereport "22012" "division by zero"))
       (truncate left right))
      ((string= op "%")
       (when (zerop right)
         (ereport "22012" "division by zero"))
       (rem left right))
      (t (ereport "XX000" "bad arithmetic operator ~a" op)))))

(defun sql-3val-and (a b)
  (cond ((or (eq a nil) (eq b nil)) nil)
        ((and (eq a t) (eq b t)) t)
        (t +null+)))

(defun sql-3val-or (a b)
  (cond ((or (eq a t) (eq b t)) t)
        ((and (eq a nil) (eq b nil)) nil)
        (t +null+)))

(defun sql-3val-not (a)
  (cond ((eq a +null+) +null+)
        (a nil)
        (t t)))

(defun sql-in-value (value candidates negated-p &optional projection)
  "Evaluate membership with SQL NULL semantics and a single left-hand value."
  (let ((result
          (loop with null-seen-p = nil
                for candidate in candidates
                for match = (sql-compare "=" value (if projection (funcall projection candidate) candidate))
                when (eq match t) return t
                  when (eq match +null+) do (setf null-seen-p t)
                    finally (return (if null-seen-p +null+ nil)))))
    (if negated-p (sql-3val-not result) result)))

;;; Admin-function argument coercion.  PostgreSQL resolves the calls against
;;; pg_proc (PID integer, timeout bigint) and the functions are not strict, so
;;; a NULL argument is 0 and a string literal is parsed as the target type.

(defun admin-pid-arg (value)
  (let ((n (cond
             ((eq value +null+) 0)
             ((integerp value) value)
             ((stringp value)
              (handler-case-nonfatal
               (parse-integer value :junk-allowed nil)
               (e
                (ereport "22P02"
                         "invalid input syntax for type integer: \"~a\""
                         value))))
             (t (ereport "22P02"
                         "invalid input syntax for type integer: \"~a\""
                         value)))))
    (unless (<= +int4-min+ n +int4-max+)
      (ereport "22003" "integer out of range"))
    n))

(defun sql-cancel-backend (pid)
  (admin-cancel-backend (admin-pid-arg pid)))

(defun admin-timeout-arg (value)
  (let ((n (cond
             ((eq value +null+) 0)
             ((integerp value) value)
             ((stringp value)
              (handler-case-nonfatal
               (parse-integer value :junk-allowed nil)
               (e
                (ereport "22P02"
                         "invalid input syntax for type bigint: \"~a\""
                         value))))
             (t (ereport "22P02"
                         "invalid input syntax for type bigint: \"~a\""
                         value)))))
    (unless (<= +int8-min+ n +int8-max+)
      (ereport "22003" "bigint out of range"))
    n))

(defun sql-last-wal-receive-lsn ()
  (or (getf *physical-recovery-state* :receive-lsn) +null+))

(defun sql-last-wal-replay-lsn ()
  (or *last-replay-lsn* +null+))

(defun sql-current-wal-lsn ()
  (prevent-recovery-primary-operation "pg_current_wal_lsn")
  *wal-end-lsn*)

(defun sql-current-wal-flush-lsn ()
  (prevent-recovery-primary-operation "pg_current_wal_flush_lsn")
  *wal-durable-lsn*)

(defun sql-last-xact-replay-timestamp ()
  (let ((timestamp (or *last-replay-xact-timestamp* 0)))
    (if (zerop timestamp) +null+ timestamp)))

(defun sql-logical-replica-identity-columns (table-name)
  (with-write-lock
    (let ((table (and (stringp table-name) (lookup-table table-name))))
      (unless table
        (ereport "42P01" "relation \"~a\" does not exist" table-name))
      (format nil "~{~d~^,~}"
              (sort (copy-list (logical-project-identity
                                (logical-live-column-slots table)
                                (logical-table-replica-identity table)))
                    #'<)))))

(defun sql-logical-publication-definition (name)
  (with-write-lock
    (let ((publication (lookup-publication name))
          (db (current-database)))
      (unless publication
        (ereport "42704" "publication \"~a\" does not exist" name))
      (catalog-readable-data-string (publication-definition-data publication db)))))

(defun sql-logical-table-definition (name)
  (with-write-lock
    (let ((table (lookup-table name)))
      (unless table
        (ereport "42P01" "table \"~a\" does not exist" name))
      (when (pg-class-view-definition table)
        (ereport "42809" "relation \"~a\" is a view" name))
      (catalog-table-definition-sql table))))

(defun sql-logical-sequence-state (name)
  (with-write-lock
    (let ((sequence (lookup-sequence name)))
      (unless sequence
        (ereport "42P01" "sequence \"~a\" does not exist" name))
      (catalog-readable-data-string
       (list :name (pg-sequence-name sequence)
             :oid (pg-sequence-oid sequence)
             :start (pg-sequence-start-value sequence)
             :increment (pg-sequence-increment sequence)
             :min (pg-sequence-min-value sequence)
             :max (pg-sequence-max-value sequence)
             :last (pg-sequence-last-value sequence)
             :called (pg-sequence-called-p sequence))))))

(defun sql-logical-replication-bootstrap ()
  (with-write-lock
    (catalog-readable-data-string
     (catalog-replication-bootstrap-data (current-database) *current-snapshot*))))

(defun sql-integer-gcd-lcm (left right type lcm-p)
  "Compute integer GCD or LCM, checking the result against TYPE's range."
  (let* ((divisor (gcd left right))
         (result (if lcm-p
                     (if (zerop divisor) 0 (abs (* (truncate left divisor) right)))
                     divisor))
         (maximum (if (eq type :int4) +int4-max+ +int8-max+)))
    (when (> result maximum)
      (ereport "22003" "~a out of range" (if (eq type :int4) "integer" "bigint")))
    result))

(defun sql-factorial (number)
  "Compute PostgreSQL's numeric factorial, checking for interrupts."
  (when (minusp number) (ereport "22003" "factorial of a negative number is undefined"))
  (when (> number 32177) (ereport "22003" "value overflows numeric format"))
  (let ((result (if (zerop number) 1 number)))
    ;; Like numeric_fac, check before each multiplication; 0, 1 and 2
    ;; have no loop iterations and therefore no loop interrupt check.
    (loop for factor downfrom (1- number) above 1
          do (check-for-interrupts)
             (setf result (* result factor)))
    (sql-numeric-result result 0)))

(defun sql-integer-mod (left right)
  (sql-arith "%" left right))

(defun sql-backend-pid ()
  (if *backend* (backend-pid *backend*) 0))

(defun sql-txid-current ()
  "Return the backend's top-level transaction ID, assigning it at execution.
Reject recovery before assignment. The deprecated SQL int8 result interprets
the full 64-bit ID as a signed value."
  (prevent-recovery-primary-operation "pg_current_xact_id()")
  (let ((xid (get-current-xid)))
    (if (logbitp 63 xid) (- xid (ash 1 64)) xid)))

(defun sql-version ()
  (format nil "PostgreSQL ~a (pg-lisp 0.1)" *server-version*))

(defun sql-lisp-runtime ()
  (format nil "~a ~a" (lisp-implementation-type) (lisp-implementation-version)))

(defun sql-cluster-identity ()
  (catalog-cluster-identity *catalog*))

(defun sql-logical-transactional-ddl-supported ()
  "Advertise support for applying native mixed logical transactions."
  t)

(defun sql-current-database ()
  (backend-database *backend*))

(defun scalar-builtin-for-evaluation (candidates arity first-argument)
  "Resolve by arity, then by the first analyzed input for same-arity overloads."
  (let ((first-type (expr-type first-argument))
        (match nil)
        (implicit-match nil)
        (ambiguous-p nil))
    (dolist (candidate candidates (if ambiguous-p implicit-match match))
      (let ((types (scalar-builtin-argument-types candidate)))
        (when (if (equal types '(:variadic-any)) (plusp arity) (= arity (length types)))
          (when (eq first-type (first types)) (return candidate))
          ;; Stored unary text calls can still carry their original varchar or name input.
          (when (and (= arity 1) (member first-type '(:varchar :name))
                     (eq (first types) :text) (scalar-builtin-implicit-arguments-p candidate))
            (setf implicit-match candidate))
          (when match (setf ambiguous-p t))
          (setf match candidate))))))

(defun sql-terminate-backend (pid &optional (timeout 0))
  (admin-terminate-backend (admin-pid-arg pid) (admin-timeout-arg timeout)))

(defun sql-nextval (name &optional expected-oid)
  (unless (stringp name) (ereport "42883" "nextval expects one sequence name string"))
  (if expected-oid
      (sequence-nextval name expected-oid)
      (sequence-nextval (check-sequence-function-relation name t))))

(defun sql-currval (name &optional expected-oid)
  (unless (stringp name) (ereport "42883" "currval expects one sequence name string"))
  (if expected-oid
      (if (sb-thread:holding-mutex-p *write-lock*)
          (sequence-currval name expected-oid)
          (with-write-lock (sequence-currval name expected-oid)))
      (sequence-currval (check-sequence-function-relation name t))))

(defun sql-setval (name value &optional (is-called t) expected-oid)
  (unless (and (stringp name) (integerp value) (member is-called '(t nil)))
    (ereport "42883" "setval expects a sequence name, int8 value, and optional boolean"))
  (if expected-oid
      (sequence-setval name value is-called expected-oid)
      (sequence-setval (check-sequence-function-relation name t) value is-called)))

(defun view-call-sequence-oid (call)
  (let ((name (first (third call))))
    (when (eq (first name) :const)
      (when (getf (cddr name) :view-missing-regclass-oid)
        (ereport "XX000" "could not open relation with OID ~d"
                 (getf (cddr name) :view-missing-regclass-oid)))
      (when (getf (cddr name) :view-nonsequence-oid)
        (ereport "42809" "\"~a\" is not a sequence" (second name)))
      (getf (cddr name) :view-sequence-oid))))

(defun eval-sql-nextval (call arguments)
  (sql-nextval (first arguments) (view-call-sequence-oid call)))

(defun eval-sql-currval (call arguments)
  (sql-currval (first arguments) (view-call-sequence-oid call)))

(defun eval-sql-setval (call arguments)
  (destructuring-bind (name value &optional (is-called t)) arguments
    (sql-setval name value is-called (view-call-sequence-oid call))))

(defun scalar-builtin-for-call (name arguments first-argument)
  (let ((candidates (gethash name *scalar-builtin-descriptors*)))
    (if (rest candidates)
        (scalar-builtin-for-evaluation candidates (length arguments) first-argument)
        (first candidates))))

(declaim (ftype function evaluate-stored-scalar-routine))

(defun lookup-stored-routine-for-call (call)
  "Resolve the admitted signature without accepting a drop/recreate under the same name."
  (let* ((signature (getf (cdddr call) :routine-signature))
         (oid (getf (cdddr call) :routine-oid))
         (transaction (backend-catalog-transaction *backend*))
         (routine (if transaction
                      (catalog-transaction-lookup transaction :routine signature)
                      (gethash signature (database-routines (current-database))))))
    (unless (and routine (= oid (pg-routine-oid routine)))
      (ereport "42883" "function ~a no longer exists with the admitted signature" (second call)))
    routine))

(defun eval-stored-routine-call (call arguments)
  (evaluate-stored-scalar-routine (lookup-stored-routine-for-call call) arguments))

(defun eval-func (name args &optional first-argument call)
  (when (and call (getf (cdddr call) :routine-signature))
    (return-from eval-func (eval-stored-routine-call call args)))
  (let ((builtin (if (and call (string= name "substring"))
                     (resolve-scalar-builtin name (gethash name *scalar-builtin-descriptors*)
                                             (third call))
                     (scalar-builtin-for-call name args first-argument))))
    (if builtin
        (eval-scalar-builtin builtin args first-argument call)
        (ereport "42883" "function ~a(...) does not exist" name))))
