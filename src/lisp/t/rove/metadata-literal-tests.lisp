(in-package #:pg)

(defun unit-metadata-reference-text (value)
  (labels ((literal (value)
             (typecase value
               (string (map 'string #'identity value))
               (cons (mapcar #'literal value))
               (t value))))
    (with-standard-io-syntax (prin1-to-string (literal value)))))

(defun unit-metadata-string (size seed shape)
  (let ((text (make-string size :element-type (if (eq shape :base) 'base-char 'character))))
    (dotimes (index size)
      (setf (char text index)
            (code-char (if (and (not (eq shape :base)) (zerop (mod index 7)))
                           (+ 256 (mod seed 1024))
                           (mod (+ seed index) 128)))))
    (ecase shape
      ((:base :character) text)
      (:adjustable
       (let ((result (make-array (+ size 4) :element-type 'character :adjustable t
                                            :fill-pointer size :initial-element #\X)))
         (replace result text)
         result))
      (:displaced
       (let ((backing (concatenate 'string "xx" text "yy")))
         (make-array size :element-type 'character :displaced-to backing
                          :displaced-index-offset 2))))))

(cl-spec:defproperty metadata-literal-printing-keeps-canonical-text
    ((size (range integer 0 128)) (seed (range integer 0 10000))
                                  (shape (member :base :character :adjustable :displaced)))
  (:about physical-bootstrap-manifest-text)
  (:trials (:normal 400))
  (let* ((text (unit-metadata-string size seed shape))
         (value (list :version seed :flag (oddp seed) :empty nil
                      :keyword (if (oddp seed) :|MiXeD| :|two words|)
                      :files (loop for index below (mod size 9)
                                   collect (list text index (+ (ash 1 80) seed index))))))
    (string= (unit-metadata-reference-text value)
             (physical-bootstrap-manifest-text value))))

(rove:deftest metadata-literal-generated-canonical-text-contract
    (unit-check-property 'metadata-literal-printing-keeps-canonical-text :seed 714 :profile :normal))

(cl-spec:defproperty metadata-manifest-image-keeps-canonical-bytes
    ((size (range integer 0 256)) (seed (range integer 0 10000))
                                  (shape (member :base :character :adjustable :displaced)))
  (:about physical-bootstrap-manifest-image)
  (:trials (:normal 400))
  (let* ((text (unit-metadata-string size seed shape))
         (value (list :version seed :files (list (list text size (+ (ash 1 80) seed)))))
         (body (physical-bootstrap-manifest-text value))
         (expected (string->bytes
                    (format nil "PGPHYSICALBACKUP1 ~8,'0X~%~a~%"
                            (wal-crc32 (string->bytes body)) body))))
    (equalp expected (physical-bootstrap-manifest-image value))))

(rove:deftest metadata-manifest-image-generated-canonical-contract
    (unit-check-property 'metadata-manifest-image-keeps-canonical-bytes :seed 7528 :profile :normal))

(rove:deftest metadata-manifest-envelope-boundaries
    (dolist (size '(0 1 255 256 65536))
      (dolist (crc '(0 1 15 16 #x80000000 #xffffffff))
        (let* ((payload (make-array size :element-type '(unsigned-byte 8) :initial-element 255))
               (output (make-array (+ size 28) :element-type '(unsigned-byte 8) :initial-element 0)))
          (%physical-bootstrap-write-manifest-envelope payload crc output)
          (rove:ok (equalp (subseq output 0 27)
                           (string->bytes (format nil "PGPHYSICALBACKUP1 ~8,'0X~%" crc))))
          (rove:ok (= 10 (aref output (1- (length output)))))
          (rove:ok (equalp payload (subseq output 27 (1- (length output))))))))
  (dolist (value '(nil (:version 3 :files (("base/1/1" 0 0))) (:text "λ漢字")))
    (let* ((image (physical-bootstrap-manifest-image value))
           (saved (copy-seq image)))
      (rove:ok (equalp value (recovery-decode-manifest image)))
      (setf (aref image 0) 0)
      (rove:ok (= 80 (aref (physical-bootstrap-manifest-image value) 0)))
      (rove:ok (= 80 (aref saved 0))))))

(setf (gethash '%physical-bootstrap-write-manifest-envelope *unit-hot-probes*)
      (loop for size in '(0 1 256 65536)
            append (loop for crc in '(0 1 15 16 #x80000000 #xffffffff)
                         collect (list (make-array size :element-type '(unsigned-byte 8)
                                                        :initial-element 255)
                                       crc
                                       (make-array (+ 28 size) :element-type '(unsigned-byte 8))))))

(rove:deftest metadata-literal-preserves-fallback-values-and-errors
    (dolist (value (list 3/7 1.25d0 #P"relative/file" #\A #(1 "base") #*1010
                         'car (make-hash-table) #'car *standard-output* (cons :bad :tail)))
      (dolist (input (list value (list :nested value)))
        (flet ((outcome (function)
                 (handler-case (list :value (funcall function input))
                   (error (condition) (list :error (type-of condition))))))
          (rove:ok (equal (outcome #'unit-metadata-reference-text)
                          (outcome #'physical-bootstrap-manifest-text)))))))

(rove:deftest metadata-literal-printing-preserves-input-and-output-ownership
    (dolist (shape '(:base :character :adjustable :displaced))
      (let* ((text (unit-metadata-string 128 0 shape))
             (original (copy-seq text))
             (value (list :text text :again text))
             (expected (unit-metadata-reference-text value))
             (result (physical-bootstrap-manifest-text value)))
        (rove:ok (string= original text))
        (rove:ok (string= expected result))
        (fill text #\Z)
        (rove:ok (string= expected result))))
  (let* ((value (list :reader "(#.(error) and literal text)" :key :|MiXeD|))
         (expected (unit-metadata-reference-text value)))
    (let ((*package* (find-package :keyword)) (*print-base* 16) (*print-case* :downcase)
                                              (*print-length* 1) (*print-level* 1) (*print-circle* t) (*print-escape* nil))
      (rove:ok (string= expected (physical-bootstrap-manifest-text value)))))
  (let ((deep (loop repeat 70 for value = (list :value) then (list value) finally (return value))))
    (rove:ok (string= (unit-metadata-reference-text deep)
                      (physical-bootstrap-manifest-text deep)))))

(cl-spec:defproperty reseed-literal-walk-tracks-only-active-ancestors
    ((depth (range integer 1 257)) (mode (member :left :right)))
  (:about physical-reseed-install-check-literal)
  (:trials (:normal 200))
  (let* ((tail (list :shared "café" 19))
         (tree (loop repeat depth for value = (list tail) then (list value) finally (return value)))
         (shared (cons tree tree)))
    (and (physical-reseed-install-check-literal shared)
         (progn
           (if (eq mode :left)
               (setf (car tail) shared)
               (setf (cdr (last tail)) shared))
           (handler-case (progn (physical-reseed-install-check-literal shared) nil)
             (error (condition)
               (not (null (search "cyclic reseed install plan" (princ-to-string condition))))))))))

(rove:deftest reseed-literal-walk-handles-sharing-depth-and-atom-policy
    (unit-check-property 'reseed-literal-walk-tracks-only-active-ancestors :seed 863 :profile :normal)
  (dolist (n '(1 31 32 33 63 64 65 8192))
    (let ((spine (make-list n :initial-element :item)))
      (rove:ok (physical-reseed-install-check-literal spine))
      (setf (cdr (last spine)) spine)
      (rove:ok (rove:signals (physical-reseed-install-check-literal spine)))))
  (rove:ok (physical-reseed-install-check-literal (cons :entry -3)))
  (rove:ok (physical-reseed-install-check-literal '(:active t) :allow-true t))
  (rove:ok (rove:signals (physical-reseed-install-check-literal '(:active t))))
  (rove:ok (rove:signals (physical-reseed-install-check-literal '(1/3))))
  (rove:ok (= 20 (reseed-literal-atom-weight "aλ漢字" nil))))

(rove:deftest metadata-repeated-literals-own-their-trees-and-check-each-frame
    (let* ((body '(:id 37 :path ("tête" :flag nil)))
           (encoded (metadata-literal-envelope-image "TEST1" body 4096 "test"))
           (bad (copy-seq encoded))
           (calls 0))
      (flet ((decode (bytes)
               (metadata-literal-envelope-decode
                "TEST1" bytes 4096 (lambda (value) (incf calls) value) "test")))
        (pg.metadata-literal:with-literal-parse-cache
          (let ((first (decode bad)))
            (setf (getf first :id) 81)
            (fill (car (getf first :path)) #\Z))
          (setf (aref bad (- (length bad) 3)) 0)
          (rove:ok (rove:signals (decode bad)))
          (let ((second (decode encoded)))
            (rove:ok (equal body second))
            (setf (cdr (getf second :path)) nil))
          (rove:ok (equal body (decode (copy-seq encoded))))
          (rove:ok (= calls 3))
          (let ((other (metadata-literal-envelope-image "TEST1" '(:id 38 :path ("tête" :flag nil))
                                                        4096 "test")))
            (rove:ok (= (length encoded) (length other)))
            (rove:ok (= 38 (getf (decode other) :id))))))))

(rove:deftest metadata-literal-copy-detaches-long-and-dotted-evidence
    (let* ((name (copy-seq "original"))
           (pairs (list* (list name) name))
           (source (make-list 40000 :initial-element pairs))
           (copy (copy-metadata-literal source)))
      (rove:ok (= (length source) (length copy)))
      (rove:ok (equalp (car (last copy)) pairs))
      (fill name #\x)
      (rove:ok (string= "original" (cdar copy)))
      (setf (char (cdar copy) 0) #\A)
      (rove:ok (string= "original" (caaar copy)))
      (rove:ok (string= "original" (cdr (second copy))))
      (rove:ok (string= "xxxxxxxx" name))))

(rove:deftest metadata-literal-fast-guard-rejects-unsafe-shapes
    (dolist (value (list nil t :ok 0 (ash 1 100) "" (list :ok "text" (list 1 nil))))
      (rove:ok (%metadata-literal-tree-p value 0)))
  (dolist (value (list 'car #(1 2) 1/3 #\A (cons :bad :tail)))
    (rove:ok (not (%metadata-literal-tree-p value 0))))
  (let ((spine (list :ok)) (nested (list nil)))
    (setf (cdr spine) spine (car nested) nested)
    (rove:ok (not (%metadata-literal-tree-p spine 0)))
    (rove:ok (not (%metadata-literal-tree-p nested 0))))
  (let ((value :ok))
    (dotimes (level 63) (setf value (list value)))
    (rove:ok (%metadata-literal-tree-p value 0))
    (rove:ok (not (%metadata-literal-tree-p (list value) 0))))
  (rove:ok (not (%metadata-literal-tree-p :ok 64))))

(setf (gethash '%metadata-literal-tree-p *unit-hot-probes*)
      (let ((cycle (list :ok)) (deep :ok))
        (dotimes (level 63) (setf deep (list deep)))
        (setf (cdr cycle) cycle)
        (list (list nil 0) (list :ok 0) (list "text" 0) (list (ash 1 100) 0)
              (list (list :nested (list 1 nil "text")) 0)
              (list #(1 2) 0) (list (cons 1 2) 0) (list cycle 0) (list :ok 63) (list :ok 64)
              (list deep 0) (list (list deep) 0)))
      (gethash '%metadata-literal-list-p *unit-hot-probes*)
      (let ((spine (list :ok)) (nested (list nil)))
        (setf (cdr spine) spine (car nested) nested)
        (list (list nil 0) (list (list :ok 1 "text") 1)
              (list (list 1 2 3) 1) (list (cons 1 2) 1)
              (list (list 'car) 1) (list spine 1) (list nested 1)
              (list (list :ok) 63) (list (list :ok) 64))))
