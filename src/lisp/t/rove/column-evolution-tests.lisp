;;;; column-evolution-tests.lisp -- heap and descriptor compatibility.

(in-package #:pg)

(rove:deftest heap-deforms-the-physical-attribute-prefix
    (let* ((old-columns (map 'vector (lambda (attnum)
                                       (make-pg-column :type :int4 :attnum attnum))
                             '(1 2 3 4 5 6 7 8)))
           (added (vector (make-pg-column :type :bool :attnum 9 :missing-value nil)
                          (make-pg-column :type :text :attnum 10 :missing-value "original")
                          (make-pg-column :type :int4 :attnum 11)))
           (new-columns (concatenate 'vector old-columns added))
           (old-row (make-array 8 :initial-element +null+))
           (new-row (make-array 11 :initial-element +null+)))
      (setf (aref old-row 7) 42
            (aref new-row 7) 43
            (aref new-row 10) 44)
      (let ((old-tuple (form-heap-tuple old-row old-columns 1 0 0 0 1))
            (new-tuple (form-heap-tuple new-row new-columns 1 0 0 0 1)))
        (rove:ok (equalp (concatenate 'vector old-row (vector nil "original" +null+))
                         (deform-heap-tuple old-tuple new-columns))
                 "an older tuple has one bitmap byte and three missing attributes")
        (rove:ok (equalp (deform-heap-tuple old-tuple new-columns)
                         (deform-heap-tuple old-tuple new-columns :metadata :none))
                 "values-only deformation preserves defaults from the current descriptor")
        (rove:ok (equalp new-row (deform-heap-tuple new-tuple new-columns))
                 "physically present NULLs take precedence over missing values")
        (rove:ok (equalp (subseq new-row 0 8) (deform-heap-tuple new-tuple old-columns))
                 "a narrower descriptor reads only its prefix but checks the physical bitmap"))))

(rove:deftest heap-deformation-aligns-mixed-fields-relative-to-tuple-start
  (let* ((columns (map 'vector (lambda (type) (make-pg-column :type type))
                       '(:bool :int2 :text :int4 :varchar :int8 :bytea)))
         (row (vector t -7 "short" -42 (make-string 127 :initial-element #\x)
                      9000000000 (make-array 3 :element-type '(unsigned-byte 8)
                                            :initial-contents '(1 0 2)))))
    (loop for omitted from -1 below (length row)
          for values = (copy-seq row)
          do (when (>= omitted 0) (setf (aref values omitted) +null+))
             (let* ((tuple (form-heap-tuple values columns 1 0 0 0 1))
                    (start 3)
                    (bytes (make-array (+ start (length tuple)) :element-type '(unsigned-byte 8))))
               (replace bytes tuple :start1 start)
               (rove:ok (equalp values (deform-heap-tuple bytes columns :start start :metadata :none))
                        omitted)
               (when (= omitted (1- (length row)))
                 (rove:ok (equal "XX001"
                                 (handler-case
                                     (deform-heap-tuple bytes columns :start start
                                                       :limit (1- (length bytes)) :metadata :none)
                                   (pg-error (condition) (pg-error-sqlstate condition))))))))))

(rove:deftest heap-deformation-reports-possible-external-values
    (let* ((columns (vector (make-pg-column :type :text)
                            (make-pg-column :type :int4 :missing-value 3)))
           (inline (form-heap-tuple (vector "abc" 4) columns 1 0 0 0 1))
           (older (form-heap-tuple (vector "abc") (subseq columns 0 1) 1 0 0 0 1))
           (pointer (make-heap-external-varlena :raw-size 1100004 :external-info 1100000
                                                :value-id 1 :relation-id 1 :id-width 4))
           (external (form-heap-tuple (vector pointer 4) columns 1 0 0 0 1)))
      (multiple-value-bind (row compressed external-values-p)
          (deform-heap-tuple inline columns :metadata :compression)
        (rove:ok (equalp #("abc" 4) row))
        (rove:ok (null compressed))
        (rove:ok (not external-values-p)))
      (multiple-value-bind (row compressed external-values-p)
          (deform-heap-tuple older columns :metadata :compression)
        (declare (ignore compressed))
        (rove:ok (equalp #("abc" 3) row))
        (rove:ok external-values-p))
      (multiple-value-bind (row compressed external-values-p)
          (deform-heap-tuple external columns :metadata :compression)
        (declare (ignore compressed))
        (rove:ok (heap-external-varlena-p (aref row 0)))
        (rove:ok external-values-p))))

(rove:deftest canonical-index-rows-own-payload-and-defer-noncanonical-tuples
  (let* ((id (make-pg-column :type :int8))
         (columns (vector id (make-pg-column :type :bytea)))
         (reader (make-canonical-index-row-reader columns nil))
         (bytes (make-array 127 :element-type '(unsigned-byte 8) :initial-element 65))
         (wide (make-array 5000 :element-type '(unsigned-byte 8) :initial-element 66))
         (compressed (make-heap-compressed-varlena :payload (toast-compressed-payload wide)))
         (external (make-heap-external-varlena :raw-size 1100004 :external-info 1100000
                                               :value-id 1 :relation-id 1 :id-width 4)))
    (flet ((read-row (tuple &optional (start 0))
             (funcall reader tuple start (length tuple)
                      (page-u16 tuple (+ start +heap-tuple-infomask-off+)))))
      (let* ((tuple (form-heap-tuple (vector 42 bytes) columns 1 0 0 0 1))
             (start 3)
             (page (make-array (+ start (length tuple)) :element-type '(unsigned-byte 8))))
        (replace page tuple :start1 start)
        (let ((row (read-row page start)))
          (fill page 0)
          (rove:ok (equalp row (vector 42 bytes)))))
      (dolist (physical (list +null+ compressed external))
        (rove:ok (null (read-row (form-heap-tuple (vector 42 physical) columns 1 0 0 0 1)))))
      (rove:ok (null (read-row (form-heap-tuple #(42) (vector id) 1 0 0 0 1)))))
    (rove:ok (null (make-canonical-index-row-reader
                    (vector id (make-pg-column :type :bytea :dropped-p t)) nil)))))

(rove:deftest fixed-heap-row-layout-respects-tuple-boundaries
    (let* ((columns (map 'vector (lambda (type) (make-pg-column :type type))
                         '(:int4 :int8 :uuid)))
           (layout (make-fixed-heap-row-layout columns))
           (row (vector -5 4294967298 (sql-uuid-input "01234567-89ab-cdef-0123-456789abcdef")))
           (tuple (form-heap-tuple row columns 1 0 0 0 1))
           (start 13)
           (limit (+ start (length tuple)))
           (page (make-array limit :element-type '(unsigned-byte 8)))
           (nullable (form-heap-tuple (vector +null+ (aref row 1) (aref row 2))
                                      columns 1 0 0 0 1))
           (older (form-heap-tuple (subseq row 0 2) (subseq columns 0 2) 1 0 0 0 1)))
      (replace page tuple :start1 start)
      (rove:ok (equalp row (decode-fixed-heap-row page start limit 0 layout)))
      (rove:ok (null (decode-fixed-heap-row nullable 0 (length nullable) +heap-hasnull+ layout)))
      (rove:ok (null (decode-fixed-heap-row older 0 (length older) 0 layout)))
      (rove:ok (equal "invalid heap tuple header length"
                      (handler-case
                          (decode-fixed-heap-row page start (+ start +size-of-heap-tuple-header+) 0 layout)
                        (pg-error (condition) (pg-error-message condition)))))
      (rove:ok (equal "XX001"
                      (handler-case
                          (progn (decode-fixed-heap-row page start (1- limit) 0 layout) nil)
                        (pg-error (condition) (pg-error-sqlstate condition)))))))

(rove:deftest catalog-preserves-typed-missing-column-values
    (let* ((column (make-pg-column :name "flag" :type :bool :attnum 9
                                   :missing-value nil))
           (encoded (column-to-sexp column))
           (defaultless (make-pg-column :name "extra" :type :int4 :attnum 10)))
      (rove:ok (member :missing-value encoded)
               "a missing FALSE must be encoded even though its Lisp value is NIL")
      (rove:ok (null (pg-column-missing-value (column-from-sexp encoded))))
      (rove:ok (not (member :missing-value (column-to-sexp defaultless))))
      (rove:ok (eq +null+ (pg-column-missing-value
                           (column-from-sexp (column-to-sexp defaultless)))))))

(rove:deftest dropped-column-slots-are-hidden-from-sql-scope
    (let* ((columns (vector (make-pg-column :name "a" :type :int4 :attnum 1)
                            (make-pg-column :name "gone" :type :text :attnum 2 :dropped-p t)
                            (make-pg-column :name "b" :type :int4 :attnum 3)))
           (table (make-pg-class :name "example" :oid 100 :columns columns))
           (scope (make-base-select-scope "example" nil table))
           (visible (select-scope-columns scope)))
      (rove:ok (equal '("a" "b") (mapcar #'select-column-name visible)))
      (rove:ok (= 3 (select-scope-width scope)))
      (rove:ok (= 3 (second (select-column-expr (second visible)))))
      (rove:ok (null (find-column table "gone")))
      (rove:ok (null (search "gone" (catalog-table-definition-sql table))))))
