;;;; Bind row readers and dispatch analyzed JSON and JSONB constructors.

(in-package #:pg)

(defun bind-jsonb-member (expression)
  "Recognize a datum which can enter a JSONB constructor without text
I/O. Keep conversions with type-specific output or potential errors in
SQL-JSON-BUILD. The returned function borrows only immutable values."
  (let ((type (expr-type expression)))
    (case (first expression)
      ((:bool :const)
       (let* ((value (second expression))
              (item (cond ((eq value +null+) :json-null)
                          ((member type '(:int2 :int4 :int8)) value)
                          ((eq type :bool) (if value :json-true :json-false))
                          ((eq type :jsonb) (sql-jsonb-value value))
                          ((and (member type '(:text :varchar)) (not (find (code-char 0) value)))
                           (copy-seq value))
                          (t (return-from bind-jsonb-member nil)))))
         (lambda (row) (declare (ignore row)) item)))
      (:col
       (when (member type '(:int2 :int4 :int8 :bool :jsonb))
         (let ((slot (1- (second expression))))
           (lambda (row)
             (let ((value (aref row slot)))
               (cond ((eq value +null+) :json-null)
                     ((eq type :bool) (if value :json-true :json-false))
                     ((eq type :jsonb) (sql-jsonb-value value))
                     (t value))))))))))

(defun bind-jsonb-constructor (call)
  "Bind built-in constructors over constants and row slots. As in
jsonb_build_object_worker, build the tree directly. Sort unique literal
keys once. Leave duplicate keys, variadic expansion and general value
conversion to SQL-JSON-BUILD. Delay depth errors until the branch runs."
  (when (and (eq (first call) :func) (eq (expr-type call) :jsonb)
             (member (second call) '("jsonb_build_object" "jsonb_build_array") :test #'equal)
             (equal (getf (cdddr call) :builtin-argument-types) '(:variadic-any))
             (not (getf (cdddr call) :routine-signature))
             (not (getf (cdddr call) :variadic)))
    (let* ((object-p (equal (second call) "jsonb_build_object"))
           (args (third call))
           (readers nil))
      (when (and object-p (oddp (length args))) (return-from bind-jsonb-constructor nil))
      (loop while args
            for key = (when object-p (pop args))
            for reader = (bind-jsonb-member (pop args))
            unless (and reader
                        (or (not object-p)
                            (and (eq (first key) :const) (eq (expr-type key) :text)
                                 (stringp (second key)) (not (find (code-char 0) (second key))))))
              do (return-from bind-jsonb-constructor nil)
            do (push (if object-p (cons (copy-seq (second key)) reader) reader) readers))
      (if object-p
          (progn
            (setf readers (sort readers #'sql-jsonb-key-less-p :key #'car))
            (loop for (first second) on readers
                  when (and second (string= (car first) (car second)))
                    do (return-from bind-jsonb-constructor nil)))
          (setf readers (nreverse readers)))
      (lambda (row)
        (let ((root (if object-p
                        (cons :object
                              (loop for (key . read) in readers collect (cons key (funcall read row))))
                        (map 'vector (lambda (read) (funcall read row)) readers))))
          (check-jsonb-depth root)
          (make-sql-jsonb root))))))

(defun eval-json-constructor (call values)
  (sql-json-build (second call) values (mapcar #'expr-type (third call))
                  (getf (cdddr call) :variadic)))
