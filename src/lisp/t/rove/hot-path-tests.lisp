(in-package #:pg)

(defvar *unit-hot-probes* (make-hash-table :test #'equal))

(setf (gethash 'json-escape-letter *unit-hot-probes*)
      (mapcar #'list (list #\x #\λ #\" #\\ #\Backspace #\Page #\Newline #\Return #\Tab
                           (code-char 0) (code-char 31))))

(setf (gethash 'fill-json-string-block *unit-hot-probes*)
      (let* ((special (coerce (append (loop for i below 32 collect (code-char i))
                                      (list #\" #\\ #\a #\🙂)) 'string))
             (window (make-array 4 :element-type 'character :displaced-to special
                                   :displaced-index-offset 31)))
        (list (list "" 0 (make-string 6))
              (list special 0 (make-string 256))
              (list special 31 (make-string 6))
              (list special (length special) (make-string 6))
              (list (coerce "ab" 'simple-base-string) 0 (make-string 6))
              (list window 1 (make-string 20)))))

(rove:deftest json-string-plain-prefix-and-repeated-escapes
    (loop for size in '(0 1 2 3 4 5 255 256 257 4095 4096 4097)
          for text = (make-string size :initial-element #\β)
          do (rove:ok (string= (format nil "\"~a\"" text)
                               (with-output-to-string (s) (sql-json-write-string text s))))
             (let ((value (concatenate 'string text (string #\Newline) text)))
               (rove:ok (string= (format nil "\"~a\\n~a\"" text text)
                                 (with-output-to-string (s) (sql-json-write-string value s)))))))

(rove:deftest json-escape-block-resumes-at-every-capacity
    (let* ((input (coerce (append (loop for i below 32 collect (code-char i))
                                  (list #\Space #\" #\\ #\a #\🙂)) 'string))
           (expected (concatenate 'string
                                  "\\u0000\\u0001\\u0002\\u0003\\u0004\\u0005\\u0006\\u0007"
                                  "\\b\\t\\n\\u000b\\f\\r\\u000e\\u000f"
                                  "\\u0010\\u0011\\u0012\\u0013\\u0014\\u0015\\u0016\\u0017"
                                  "\\u0018\\u0019\\u001a\\u001b\\u001c\\u001d\\u001e\\u001f"
                                  " \\\"\\\\a🙂")))
      (loop for width from 6 to 24
            do (rove:ok
                (string= expected
                         (with-output-to-string (out)
                           (loop with block = (make-string width)
                                 with position = 0 while (< position (length input))
                                 do (multiple-value-bind (next used)
                                        (fill-json-string-block input position block)
                                      (assert (< position next))
                                      (write-string block out :end used)
                                      (setf position next)))))))))

(setf (gethash 'compare-packed-octet-spans *unit-hot-probes*)
      (let ((a (make-array 128 :element-type '(unsigned-byte 8) :initial-element 7))
            (b (make-array 130 :element-type '(unsigned-byte 8) :initial-element 7)))
        (setf (aref b 129) 255)
        (list (list a 128 0 b 130 0)
              (list a 1 127 b 2 127)
              (list a 0 128 b 1 127 127)
              (list a 0 128 b 2 128 120)
              (list b 2 128 a 0 128 127))))

(setf (gethash 'radix-sort-index-byte *unit-hot-probes*)
      (loop for count in '(0 1 4097)
            for offset in '(0 0 23)
            collect
            (list (loop for i below count
                        for key = (make-array (1+ offset) :element-type '(unsigned-byte 8)
                                                          :initial-element (if (zerop i) 0 (logand i 255)))
                        collect (cons (if (oddp i) (make-btree-storage-key :logical key) key) i))
                  offset (make-array 256) (make-array 256))))

(cl-spec:defproperty packed-order-agrees-with-unsigned-lexicographic-order
    ((size (range integer 0 130)) (cut (range integer 0 130))
                                  (offset (range integer 0 15)) (byte (range integer 0 255)))
  (:about compare-packed-octet-spans)
  (:trials (:normal 160))
  (let* ((body (make-array size :element-type '(unsigned-byte 8) :initial-element 127))
         (page (make-array (+ size offset 1) :element-type '(unsigned-byte 8) :initial-element 127))
         (start (min size cut))
         (expected (if (< start size) (signum (- 127 byte)) 0)))
    (setf (aref page (+ offset start)) byte)
    (and (= expected (signum (compare-packed-octet-spans body 0 size page offset size start))
            (compare-octet-vector-to-span body page offset size)
            (compare-octet-vector-to-span (coerce body 'simple-vector) page offset size))
         (= (- expected) (signum (compare-packed-octet-spans page offset size body 0 size)))
         (= (if (zerop size) 0 1)
            (compare-octet-vector-to-span body body 0 (max 0 (1- size)))))))

(rove:deftest packed-order-respects-prefixes-offsets-and-slice-ends
    (unit-check-property 'packed-order-agrees-with-unsigned-lexicographic-order))

(cl-spec:defproperty private-index-sort-preserves-physical-ties
    ((width (range integer 1 25)) (step (range integer 1 255))
                                  (budget (range integer 4158 4161)))
  (:about sort-private-index-entries)
  (:trials (:normal 100))
  (let* ((entries
           (loop for i below 129
                 for key = (make-array width :element-type '(unsigned-byte 8) :initial-element 0)
                 do (setf (aref key (1- width)) (mod (* step i) 17))
                    (when (> width 1) (setf (aref key 0) (mod i 3)))
                 collect (cons (if (evenp i) key (make-btree-storage-key :logical key)) i)))
         (expected (stable-sort (copy-list entries) #'key< :key #'car))
         (sorted (sort-private-index-entries entries budget)))
    (and (eql (list-length sorted) 129) (every #'eq expected sorted))))

(setf (gethash 'compact-window-prefix-end *unit-hot-probes*)
      (let ((indices (make-array 6 :element-type '(unsigned-byte 32) :initial-contents '(5 3 2 0 1 4)))
            (a (make-array 6 :element-type '(signed-byte 32)
                             :initial-contents '(-9 -3 -9 -9 2147483647 -9)))
            (b (make-array 6 :element-type '(signed-byte 32)
                             :initial-contents '(-2147483648 0 4 4 1 4))))
        (list (list indices a nil 0)
              (list indices a b 0)
              (list indices a b 3)
              (list indices a nil 5))))

(rove:deftest private-index-radix-pass-admission
    (let ((original (symbol-function 'radix-sort-index-byte))
          (passes 0))
      (flet ((passes-for (a b budget)
               (setf passes 0)
               (sort-private-index-entries (list (cons a 1) (cons b 2)) budget)
               passes))
        (unwind-protect
             (progn
               (setf (symbol-function 'radix-sort-index-byte)
                     (lambda (entries offset heads tails)
                       (incf passes)
                       (funcall original entries offset heads tails)))
               (let ((a (string->bytes "za")) (b (string->bytes "zb")))
                 (rove:ok (zerop (passes-for b a 4159)))
                 (rove:ok (= 1 (passes-for b a 4160)))
                 (rove:ok (zerop (passes-for b b 4160)))
                 (rove:ok (zerop (passes-for b (string->bytes "z") 4160)))
                 (rove:ok (zerop (passes-for b #(122 97) 4160))))
               (let ((a (make-array 25 :element-type '(unsigned-byte 8) :initial-element 0))
                     (b (make-array 25 :element-type '(unsigned-byte 8) :initial-element 1)))
                 (rove:ok (zerop (passes-for b a 4160)))))
          (setf (symbol-function 'radix-sort-index-byte) original)))))

(rove:deftest private-index-radix-and-comparison-sorts-agree
    (unit-check-property 'private-index-sort-preserves-physical-ties)
  (dolist (keys (list (list #(255) #(0) #(255))
                      (list (string->bytes "zx") (string->bytes "z") (string->bytes "z"))
                      (loop for i below 4100
                            collect (make-array 1 :element-type '(unsigned-byte 8)
                                                  :initial-element (if (oddp i) 0 255)))))
    (let* ((entries (loop for key in keys for i from 0 collect (cons key i)))
           (expected (stable-sort (copy-list entries) #'key< :key #'car))
           (sorted (sort-private-index-entries entries 4160)))
      (rove:ok (eql (list-length sorted) (length keys)))
      (rove:ok (every #'eq expected sorted)))))

(setf (gethash '%string-span-utf8-size *unit-hot-probes*)
      (let ((text (coerce (mapcar #'code-char
                                  '(0 127 128 2047 2048 55295 57344 65535 65536 1114111))
                          'string)))
        (list (list "" 0 0)
              (list text 0 (length text))
              (list text 2 8)
              (list (make-string 4096 :initial-element #\a) 0 4096)
              (list (make-array 3 :element-type 'character :displaced-to text
                                  :displaced-index-offset 2) 0 3)
              (list (make-array 16 :element-type 'character :initial-element #\λ
                                   :fill-pointer 3 :adjustable t) 0 3)
              (list (string (code-char #xd800)) 0 1)
              (list (string (code-char #xdfff)) 0 1))))

(setf (gethash '%logical-sql-quote-into *unit-hot-probes*)
      (loop for value in (list "" "'" "a'b" "a\\b" "🙂λ"
                               (make-string 4096 :initial-element #\')
                               (make-array 8 :element-type 'base-char :initial-element #\'
                                             :fill-pointer 3 :adjustable t)
                               (make-array 2 :element-type 'character
                                             :displaced-to "x'λy" :displaced-index-offset 1))
            collect (list value (make-string (+ 2 (length value) (count #\' value))
                                             :element-type 'character))))

(setf (gethash '%logical-sql-quote-base-into *unit-hot-probes*)
      (let* ((backing (make-array 4100 :element-type 'base-char :initial-element #\'))
             (values (list (make-string 0 :element-type 'base-char)
                           (make-string 1 :element-type 'base-char :initial-element #\a)
                           backing
                           (make-array 3 :element-type 'base-char :displaced-to backing
                                         :displaced-index-offset 1)
                           (make-array 8 :element-type 'base-char :initial-element #\a
                                         :fill-pointer 3 :adjustable t))))
        (loop for value in values
              collect (list value (make-string (+ 2 (length value) (count #\' value))
                                               :element-type 'base-char)))))

#+x86-64
(setf (gethash '%utf8-packed-prefix-end *unit-hot-probes*)
      (append
       (loop for scalar in '(#x41 #x80 #x7ff #x800 #xd7ff #xe000 #x10000 #x10ffff)
             for ascii-prefix = "aaaaa"
             for body = (string->bytes
                         (concatenate 'string ascii-prefix
                                      (make-string 41 :initial-element (code-char scalar))))
             append (list (list body 5 (length body))
                          (list body 5 (+ 5 (if (< scalar #x80) 8 7)))))
       (let ((mixed (string->bytes "λxλxλxλx"))
             (invalid (make-array 8 :element-type '(unsigned-byte 8)
                                    :initial-contents '(#xf4 #x90 #x80 #x80 #xf0 #x90 #x80 #x80))))
         (list (list mixed 0 (length mixed)) (list invalid 0 8)))))

(let* ((ascii (make-string 80 :element-type 'base-char :initial-element #\a))
       (wide (map 'string #'code-char '(#x3bb #x6f22 #x1f642)))
       (wide (concatenate 'string "prefix-" wide))
       (general (make-array 3 :element-type 'character :displaced-to wide
                              :displaced-index-offset 7))
       (ascii-octets (string->bytes ascii))
       (wide-octets (string->bytes wide))
       (scratch (make-array 96 :element-type '(unsigned-byte 8)))
       (decoded (make-string (length wide) :element-type 'character)))
  #+(and x86-64 sb-unicode)
  (setf (gethash '%copy-ascii-byte-span *unit-hot-probes*)
        (list (list ascii 3 scratch 5 64) (list ascii-octets 1 ascii 2 7)))
  (setf (gethash 'try-copy-ascii-string-to-octets *unit-hot-probes*)
        (list (list ascii scratch 1 96) (list ascii scratch 1 2)
              (list wide scratch 2 96) (list general scratch 3 96))
        (gethash 'try-copy-utf8-string-to-octets *unit-hot-probes*)
        (list (list ascii scratch 1 96) (list ascii scratch 1 2)
              (list wide scratch 2 96) (list wide scratch 2 13)
              (list wide scratch 2 12) (list general scratch 3 96))
        (gethash '%utf8-span-scalar-count *unit-hot-probes*)
        (list (list ascii-octets 3 70) (list wide-octets 2 (length wide-octets)))
        (gethash '%walk-short-utf8-octets *unit-hot-probes*)
        (list (list wide-octets 0 (length wide-octets) nil)
              (list wide-octets 0 (length wide-octets) decoded)
              (list wide-octets 0 (1- (length wide-octets)) nil))))

#+pg-utf8-avx2
(setf (gethash '%utf8-avx2-prefix-end *unit-hot-probes*)
      (let ((bytes (string->bytes "λx猫🙂λx猫🙂λx猫🙂λx猫🙂λx猫🙂λx猫🙂λx猫🙂λx猫🙂")))
        (if *terminal-utf8-avx2-p*
            (list (list bytes 0 (length bytes))
                  (list bytes 1 (length bytes))
                  (list bytes 0 31))
            ;; The short-span return precedes all SIMD instructions.
            (list (list bytes 0 31)))))

(defun unit-timeline-lineage-fixture (depth stride finite-head-p)
  (loop for index downfrom (1- depth) to 0
        collect (make-timeline-history-entry
                 :timeline (1+ index) :begin (* index stride)
                 :end (when (or finite-head-p (< index (1- depth)))
                        (* (1+ index) stride)))))

(defun unit-hot-definitions ()
  (loop for path in (directory (merge-pathnames "**/*.hot.lisp"
                                                (asdf:system-source-directory "pg")))
        append
        (let ((*read-eval* nil) (*package* (find-package :pg)) (eof (list nil)))
          (with-open-file (input path)
            (loop for form = (read input nil eof)
                  until (eq form eof)
                  do (unless (and (consp form)
                                  (member (first form) '(in-package declaim defun)))
                       (error "Unsupported top-level hot-file form in ~a: ~s"
                              path (if (consp form) (first form) form)))
                     (when (eq (first form) 'in-package)
                       (setf *package* (or (find-package (second form))
                                           (error "Unknown hot-file package in ~a" path))))
                  when (and (consp form) (eq (first form) 'defun))
                    collect (list path (second form) form))))))

(defun unit-hot-explicit-allocations (body &optional parameters)
  (let ((found nil))
    (labels ((walk (form)
               (when (consp form)
                 (unless (member (first form) '(quote declare))
                   (let ((name (and (symbolp (first form))
                                    (symbol-name (first form)))))
                     (when (and name
                                (or (member name
                                            '("CONS" "ACONS" "LIST" "LIST*" "APPEND" "REVAPPEND"
                                              "COPY-LIST" "COPY-TREE" "COPY-SEQ" "SUBSEQ"
                                              "BUTLAST" "PAIRLIS" "MULTIPLE-VALUE-LIST"
                                              "CONCATENATE" "MAPCAR" "MAPLIST" "MAPCAN" "MAPCON"
                                              "MAKE-ARRAY" "ADJUST-ARRAY" "MAKE-STRING" "MAKE-SEQUENCE"
                                              "MAKE-LIST" "MAKE-HASH-TABLE" "VECTOR" "VECTOR-PUSH-EXTEND"
                                              "COERCE" "REMOVE" "REMOVE-IF" "REMOVE-IF-NOT" "REVERSE"
                                              "REMOVE-DUPLICATES" "SUBSTITUTE" "SUBSTITUTE-IF"
                                              "SUBSTITUTE-IF-NOT" "MAP" "STRING-UPCASE" "STRING-DOWNCASE"
                                              "STRING-CAPITALIZE" "STRING-TRIM" "STRING-LEFT-TRIM"
                                              "STRING-RIGHT-TRIM" "INTERN" "GENSYM" "GENTEMP"
                                              "QUASIQUOTE" "OPEN" "WITH-OPEN-FILE" "WITH-OPEN-STREAM"
                                              "FORMAT" "FORMATTER" "WRITE-TO-STRING" "PRIN1-TO-STRING"
                                              "PRINC-TO-STRING" "READ-FROM-STRING" "WITH-OUTPUT-TO-STRING"
                                              "STRING->BYTES" "BYTES->STRING" "STRING-TO-OCTETS"
                                              "OCTETS-TO-STRING" "ERROR" "SIGNAL" "WARN" "ASSERT" "CHECK-TYPE")
                                            :test #'string=)
                                    (uiop:string-prefix-p "MAKE-" (string-left-trim "%" name))))
                       (pushnew name found :test #'string=))
                     (when (and (equal name "LOOP")
                                (some (lambda (item)
                                        (and (symbolp item)
                                             (member (symbol-name item)
                                                     '("COLLECT" "COLLECTING" "APPEND" "APPENDING"
                                                       "NCONC" "NCONCING")
                                                     :test #'string=)))
                                      (rest form)))
                       (pushnew "LOOP/COLLECTOR" found :test #'string=)))
                   (mapc #'walk form)))))
      (dolist (parameter parameters)
        (when (consp parameter) (walk (second parameter))))
      (mapc #'walk body))
    (sort found #'string<)))

(defun unit-hot-call-allocated-bytes (function arguments)
  (dotimes (iteration 2) (apply function arguments))
  (let ((before (sb-ext:get-bytes-consed)))
    (dotimes (iteration 4096) (apply function arguments))
    (- (sb-ext:get-bytes-consed) before)))

(cl-spec:defproperty integer-scalar-range-matches-signed-bounds
    ((low (range integer -32768 32767)) (high (range integer -32768 32767))
                                        (probe (range integer -32768 32767)))
  (:about make-integer-scalar-reader)
  (:trials (:normal 100))
  (loop for type in '(:int2 :int4 :int8)
        for shift in '(0 16 48)
        for columns = (vector (make-pg-column :name "k" :type type :attnum 1))
        for table = (make-pg-class :columns columns)
        for column = (list :col 1 :type type)
        for qual = (list :and (list :binop "<=" (list :const (ash low shift) :type type) column)
                         (list :binop "<" column (list :const (ash high shift) :type type)))
        always
        (multiple-value-bind (reader fallback) (make-integer-scalar-reader table 0 qual)
          (and reader
               (loop for value in (list (ash low shift) (ash high shift) (ash probe shift) 0 +null+)
                     for tuple = (form-heap-tuple (vector value) columns +frozen-xid+ 0 0 0 1)
                     for mask = (page-u16 tuple +heap-tuple-infomask-off+)
                     always (eql (and (not (eq value +null+))
                                      (<= (ash low shift) value) (< value (ash high shift)) value)
                                 (read-visible-scalar-value reader fallback tuple 0 (length tuple) mask)))))))

(rove:deftest scalar-ranges-handle-null-and-reversed-bounds
    (unit-check-property 'integer-scalar-range-matches-signed-bounds))

(cl-spec:defproperty install-progress-scratch-matches-canonical-writer
    ((crc (range integer 0 4294967295)) (step (range integer 1 200001)))
  (:about %physical-install-write-progress)
  (:trials (:normal 200))
  (let* ((scratch (make-array 32 :element-type '(unsigned-byte 8) :initial-element 255))
         (size (%physical-install-write-progress crc step scratch))
         (expected (physical-install-step-image crc step)))
    (and (= size (length expected))
         (equalp (subseq scratch 0 size) expected))))

(rove:deftest install-progress-generated-scratch-encoding-contract
    (unit-check-property 'install-progress-scratch-matches-canonical-writer))

(rove:deftest install-progress-scratch-covers-decimal-and-hex-boundaries
    (dolist (crc '(0 1 2147483648 4294967295))
      (let ((scratch (make-array 32 :element-type '(unsigned-byte 8) :initial-element 255)))
        (dolist (step '(1 9 10 99 100 999 1000 9999 10000 99999 100000 200001))
          (let ((size (%physical-install-write-progress crc step scratch)))
            (rove:ok (equalp (subseq scratch 0 size)
                             (physical-install-step-image crc step))))))))

(rove:deftest install-progress-scratch-is-allocation-free-with-scalar-crc
    (let* ((*wal-crc32-table* (make-array 256 :element-type t :initial-contents *wal-crc32-table*))
           (scratch (make-array 32 :element-type '(unsigned-byte 8) :initial-element 255))
           (arguments (list 4294967295 200001 scratch)))
      (rove:ok (zerop (unit-hot-call-allocated-bytes #'%physical-install-write-progress arguments)))
      (let ((size (%physical-install-write-progress 4294967295 200001 scratch)))
        (rove:ok (equalp (subseq scratch 0 size)
                         (physical-install-step-image 4294967295 200001))))))

(setf (gethash '%physical-install-write-u32-hex *unit-hot-probes*)
      (let ((scratch (make-array 32 :element-type '(unsigned-byte 8) :initial-element 255)))
        (list (list 0 scratch 0) (list 4294967295 scratch 24) (list 2147483648 scratch 8)))
      (gethash '%physical-install-write-step *unit-hot-probes*)
      (let ((scratch (make-array 32 :element-type '(unsigned-byte 8) :initial-element 255)))
        (loop for step in '(1 9 10 99 100 999 1000 9999 10000 99999 100000 200001)
              collect (list step scratch 26)))
      (gethash '%physical-install-write-progress *unit-hot-probes*)
      (let ((scratch (make-array 32 :element-type '(unsigned-byte 8) :initial-element 255)))
        (loop for step in '(1 9 10 99 100 999 1000 9999 10000 99999 100000 200001)
              append (list (list 0 step scratch) (list 4294967295 step scratch)))))

(setf (gethash '%wal-crc32-octets *unit-hot-probes*)
      (let ((bytes (make-array 257 :element-type '(unsigned-byte 8) :initial-element 127))
            (table *wal-crc32-table*))
        (list (list bytes 0 0 table)
              (list bytes 0 (length bytes) table)
              (list bytes 1 (1- (length bytes)) table)))
      (gethash '%physical-store-fnv1a64-parts *unit-hot-probes*)
      (let ((bytes (make-array 257 :element-type '(unsigned-byte 8) :initial-element 255)))
        (list (list #xcbf29ce484222325 (make-array 0 :element-type '(unsigned-byte 8)))
              (list 0 bytes)
              (list #xffffffffffffffff bytes)
              (list #x8000000000000000 bytes))))

(setf (gethash '%physical-store-fnv1a64-span-parts *unit-hot-probes*)
      (let ((bytes (make-array 257 :element-type '(unsigned-byte 8) :initial-element 255)))
        (list (list #xcbf29ce484222325 bytes 0 0)
              (list 0 bytes 0 (length bytes))
              (list #xffffffffffffffff bytes 1 (1- (length bytes)))
              (list #x8000000000000000 bytes 2 2)
              (list #xffffffffffffffff bytes (length bytes) (length bytes)))))

(setf (gethash '%fdinfo-token= *unit-hot-probes*)
      (list (list "lock:" 0 5 "lock:") (list "lock?" 0 5 "lock:")
            (list "" 0 0 "") (list "x" 0 0 "x"))
      (gethash '%fdinfo-fields *unit-hot-probes*)
      (let ((spans (make-array 18 :element-type '(unsigned-byte 32) :initial-element 0)))
        (list (list "ino: 123" 0 8 spans 2)
              (list (format nil " ~c" #\Tab) 0 2 spans 9)
              (list "a b c" 0 5 spans 2)
              (list "" 0 0 spans 0) (list "a" 0 1 spans 0)))
      (gethash '%fdinfo-unsigned-p *unit-hot-probes*)
      (list (list "0" 0 1 10 nil) (list "0" 0 1 10 t)
            (list "0001" 0 4 10 t) (list "abcdefABCDEF" 0 12 16 nil)
            (list "g" 0 1 16 nil) (list "" 0 0 10 nil)
            (list (make-string 21 :initial-element #\1) 0 21 10 t))
      (gethash '%fdinfo-inode= *unit-hot-probes*)
      (list (list "1" 0 1 1)
            (list "18446744073709551615" 0 20 #xffffffffffffffff)
            (list "18446744073709551616" 0 20 #xffffffffffffffff)
            (list "00000000000000000001" 0 20 1)
            (list "0" 0 1 0) (list "-1" 0 2 1) (list "1x" 0 2 1)
            (list "" 0 0 1) (list "999999999999999999999" 0 21 1)
            (list (string (code-char 1776)) 0 1 0))
      (gethash '%fdinfo-flock-p *unit-hot-probes*)
      (let* ((spans (make-array 18 :element-type '(unsigned-byte 32) :initial-element 0))
             (good (format nil "ino: 1~%lock: 1: FLOCK ADVISORY WRITE 123 08:30:1 0 EOF~%"))
             (large (format nil "ino: 18446744073709551615~%lock: 1: FLOCK ADVISORY WRITE 123 08:30:18446744073709551615 0 EOF~%")))
        (append
         (list (list good 1 spans) (list large #xffffffffffffffff spans)
               (list (format nil "ino: ~c~%lock: 1: FLOCK ADVISORY WRITE 123 08:30:~c 0 EOF~%"
                             (code-char 1776) (code-char 1776)) 0 spans)
               (list (subseq good 0 (1- (length good))) 1 spans)
               (list (concatenate 'string good (make-string (- 4096 (length good)) :initial-element #\x)) 1 spans)
               (list (make-string 4097 :initial-element #\x) 1 spans))
         (loop for text in
                        (list "" (format nil "ino: 1~%ino: 1~%lock: 1: FLOCK ADVISORY WRITE 123 08:30:1 0 EOF~%")
                              (concatenate 'string good "lock: invalid")
                              "lock: 1: FLOCK ADVISORY WRITE 123 08:30:1 0 EOF"
                              (format nil "ino: 2~%lock: 1: FLOCK ADVISORY WRITE 123 08:30:1 0 EOF~%")
                              (format nil "ino: 1~%lock: 1: FLOCK ADVISORY WRITE 123 08:30:1 0~%")
                              (format nil "ino: 1~%lock: 0: FLOCK ADVISORY WRITE 123 08:30:1 0 EOF~%")
                              (format nil "ino: 1~%lock: 1: FLOCK MANDATORY WRITE 123 08:30:1 0 EOF~%")
                              (format nil "ino: 1~%lock: 1: FLOCK ADVISORY READ 123 08:30:1 0 EOF~%")
                              (format nil "ino: 1~%lock: 1: FLOCK ADVISORY WRITE 0 08:30:1 0 EOF~%")
                              (format nil "ino: 1~%lock: 1: FLOCK ADVISORY WRITE 123 08:30:1:1 0 EOF~%")
                              (format nil "ino: 1~%lock: 1: FLOCK ADVISORY WRITE 123 08:1 0 EOF~%")
                              (format nil "ino: 1~%lock: 1: FLOCK ADVISORY WRITE 123 :30:1 0 EOF~%")
                              (format nil "ino: 1~%lock: 1: FLOCK ADVISORY WRITE 123 08:30:2 0 EOF~%"))
               collect (list text 1 spans)))))

(setf (gethash '%timeline-valid-lineage-p *unit-hot-probes*)
      (append
       (list (list nil))
       (loop for depth in '(1 2 8)
             append (loop for stride in '(0 1 2305843009213693951)
                          append (loop for finite-head-p in '(nil t)
                                       collect (list (unit-timeline-lineage-fixture
                                                      depth stride finite-head-p)))))
       (loop for field in '(:timeline :begin :end)
             append (loop for bad in '(-1 18446744073709551616 :invalid)
                          collect (let* ((history (unit-timeline-lineage-fixture 3 10 nil))
                                         (entry (second history)))
                                    (ecase field
                                      (:timeline (setf (timeline-history-entry-timeline entry) bad))
                                      (:begin (setf (timeline-history-entry-begin entry) bad))
                                      (:end (setf (timeline-history-entry-end entry) bad)))
                                    (list history))))
       (loop for field in '(:timeline :begin :end)
             collect (let* ((history (unit-timeline-lineage-fixture 3 10 nil))
                            (entry (second history)))
                       (ecase field
                         (:timeline (setf (timeline-history-entry-timeline entry) 3))
                         (:begin (setf (timeline-history-entry-begin entry) 11))
                         (:end (setf (timeline-history-entry-end entry) nil)))
                       (list history)))))

(rove:deftest hot-files-reject-explicit-allocation
    (rove:ok (equal '("MAKE-ARRAY") (unit-hot-explicit-allocations '((make-array 8)))))
  (rove:ok (equal '("LOOP/COLLECTOR")
                  (unit-hot-explicit-allocations '((loop for index below 8 collect index)))))
  (rove:ok (null (unit-hot-explicit-allocations
                  '((let ((value 0)) (declare (type fixnum value)) (incf value))))))
  (rove:ok (equal '("MAKE-ARRAY")
                  (unit-hot-explicit-allocations nil '(&optional (scratch (make-array 8))))))
  (rove:ok (equal '("MAKE-STRING")
                  (unit-hot-explicit-allocations nil '(&key ((:scratch supplied) (make-string 8))))))
  (rove:ok (equal '("LIST")
                  (unit-hot-explicit-allocations nil '(&aux (scratch (list 1 2))))))
  (rove:ok (equal '("REMOVE-DUPLICATES")
                  (unit-hot-explicit-allocations '((remove-duplicates input)))))
  (let ((definitions (unit-hot-definitions)))
    (rove:ok definitions)
    (dolist (definition definitions)
      (destructuring-bind (path name form) definition
        (let ((offenders (unit-hot-explicit-allocations (cdddr form) (third form))))
          (rove:ok (null offenders) (format nil "~a ~s ~s" path name offenders)))))))

(rove:deftest hot-files-do-not-allocate
    (let ((witness (list nil)))
      (rove:ok (plusp (unit-hot-call-allocated-bytes
                       (lambda () (setf (car witness) (cons nil nil))) nil))))
  (dolist (definition (unit-hot-definitions))
    (destructuring-bind (path name form) definition
      (declare (ignore form))
      (multiple-value-bind (cases present) (gethash name *unit-hot-probes*)
        (rove:ok (and present cases) (format nil "~a ~s has allocation probes" path name))
        (when (and present cases)
          (dolist (arguments cases)
            (let ((allocated (unit-hot-call-allocated-bytes (fdefinition name) arguments)))
              (rove:ok (zerop allocated)
                       (format nil "~a ~s allocated ~d bytes" path name allocated)))))))))

(rove:deftest sql-text-octet-length-counts-without-encoding
    (let* ((backing (make-string 4100 :element-type 'character :initial-element #\λ))
           (samples (list ""
                          (make-string 127 :element-type 'base-char :initial-element #\a)
                          "aé猫𝄞"
                          (make-array 8 :element-type 'character :initial-element #\λ
                                        :fill-pointer 3 :adjustable t)
                          (make-array 4097 :element-type 'character :displaced-to backing
                                           :displaced-index-offset 1)))
           (encoded-sizes (mapcar (lambda (value) (length (string->bytes value))) samples))
           (encoder (symbol-function 'string->bytes)))
      (unwind-protect
           (progn
             (setf (symbol-function 'string->bytes)
                   (lambda (value)
                     (declare (ignore value))
                     (error "Valid text was encoded to count its octets")))
             (rove:ok (equal encoded-sizes (mapcar #'sql-text-octet-length samples))))
        (setf (symbol-function 'string->bytes) encoder))
      (setf (char backing 4096) (code-char #xd800))
      (flet ((encode-error (function)
               (handler-case (progn (funcall function backing) nil)
                 (error (condition) (list (type-of condition) (princ-to-string condition))))))
        (let ((expected (encode-error encoder)))
          (rove:ok (and expected (equal expected (encode-error #'sql-text-octet-length))))))))
