;;;; Retained value charges and shared planner and executor memory limits.

(in-package #:pg)

(defparameter *query-work-memory-bytes* (* 4 1024 1024)
  "Approximate memory budget shared by one executor spool or sort operation.")

(defun effective-query-work-memory-bytes ()
  "Return the current session workspace budget, in bytes."
  (let ((kilobytes (and *backend* (gethash "work_mem" (backend-settings *backend*)))))
    (if kilobytes (* 1024 kilobytes) *query-work-memory-bytes*)))

(defconstant +query-spill-cons-overhead+ 48)

(defconstant +query-spill-vector-overhead+ 64)

(defun query-spill-value-size (value &optional wire-text-slots)
  "Estimate retained row memory without building its printed representation."
  (cond
    ((integerp value)
     ;; Round the bit length up to a whole byte.
     (+ 16 (ash (+ (integer-length value) 7) -3)))
    ((typep value 'simple-base-string)
     ;; The heap and spill decoders retain ASCII in one byte per character.
     (+ 40 (length value)))
    ((stringp value)
     (+ 40 (* 4 (length value))))
    ((simple-vector-p value)
     (+ +query-spill-vector-overhead+
        (if wire-text-slots
            (loop for element across value
                  for slot across wire-text-slots
                  ;; Text octets use at most the decoded string's storage width.
                  sum (if (and (= slot 1) (typep element '(vector (unsigned-byte 8))))
                          (+ 40 (length element))
                          (query-spill-value-size element)))
            (loop for index below (length value)
                  sum (query-spill-value-size (svref value index))))))
    ((and (vectorp value) (typep value '(vector (unsigned-byte 8))))
     (+ +query-spill-vector-overhead+ (length value)))
    ((vectorp value)
     (+ +query-spill-vector-overhead+
        (loop for element across value
              sum (query-spill-value-size element))))
    ((consp value)
     (let ((tail value) (size 0) (count 0))
       (loop while (consp tail)
             do (when (zerop (mod count 4096)) (check-for-interrupts))
                (incf size (+ +query-spill-cons-overhead+ (query-spill-value-size (car tail))))
                (incf count)
                (setf tail (cdr tail)))
       (+ size (query-spill-value-size tail))))
    ((symbolp value)
     (+ 32 (* 2 (length (symbol-name value)))))
    ((sql-jsonb-p value) (+ 32 (query-spill-value-size (sql-jsonb-value value))))
    ((sql-uuid-p value)
     ;; A UUID always owns a sixteen-octet vector.
     (+ 32 +query-spill-vector-overhead+ +sql-uuid-size+))
    ((pg.sql-types::sql-inet-p value)
     (+ 32 (query-spill-value-size (sql-inet-parts value))))
    ((sql-decimal-p value) (+ 32 (query-spill-value-size (sql-decimal-coefficient value))))
    ((sql-array-p value)
     (+ 64 (query-spill-value-size (sql-array-element-type-id value))
        (query-spill-value-size (sql-array-elements value))
        (query-spill-value-size (sql-array-dimensions value))
        (query-spill-value-size (sql-array-lower-bounds value))))
    ((sql-record-p value)
     (+ 64 (query-spill-value-size (sql-record-fields value))
        (query-spill-value-size (sql-record-values value))))
    ((rationalp value)
     (+ 32 (query-spill-value-size (numerator value))
        (query-spill-value-size (denominator value))))
    ((floatp value) 32)
    ((complexp value)
     (+ 32 (query-spill-value-size (realpart value))
        (query-spill-value-size (imagpart value))))
    ((characterp value) 8)
    (t 64)))

(defun query-spill-record-size (value)
  (+ 64 (query-spill-value-size value)))

(declaim (inline compact-query-row-charge))

(defun compact-query-row-charge (row wire-text-slots)
  "Charge the retained row and the list cell and index slot that coexist during adoption."
  (+ 32 (query-spill-value-size row wire-text-slots)))

(defconstant +query-sort-merge-fan-in+ 32)

(defparameter +hash-aggregate-entry-overhead-bytes+ 128)

(defun hash-aggregate-entry-size (key values origins)
  "Compute the work-memory charge used by the hash aggregate."
  (+ +hash-aggregate-entry-overhead-bytes+
     (query-spill-record-size (list key values (datum-origins-for-spill origins)))))

(defparameter +hash-aggregate-partition-count+ 16)
