;;;; logical-tests.lisp -- Timeline lineage, archive EOF, and text encoding tests.

(in-package #:pg)

(defun unit-timeline-lineage-reference-p (history)
  (and history
       (let ((previous-end 0) (previous-timeline 0))
         (dolist (entry (reverse history) t)
           (let ((timeline (timeline-history-entry-timeline entry))
                 (begin (timeline-history-entry-begin entry))
                 (end (timeline-history-entry-end entry)))
             (unless (and (typep timeline '(integer 1 4294967295))
                          (> timeline previous-timeline)
                          (typep begin '(unsigned-byte 64)) (= begin previous-end)
                          (if end (and (typep end '(unsigned-byte 64)) (<= begin end))
                              (eq entry (first history))))
               (return nil))
             (setf previous-timeline timeline previous-end end))))))

(cl-spec:defproperty timeline-lineage-validation-matches-reverse-reference
    ((depth (range integer 1 8)) (stride (range integer 0 2305843009213693951))
                                 (finite-head-p (member nil t)) (index (range integer 0 7))
                                 (mutation (member :none :timeline-zero :timeline-overflow :begin-negative
                                                   :begin-overflow :begin-gap :end-negative :end-overflow :end-nil)))
  (:about timeline-check-lineage)
  (:trials (:normal 400))
  (let* ((history (unit-timeline-lineage-fixture depth stride finite-head-p))
         (entry (nth (mod index depth) history)))
    (ecase mutation
      (:none)
      (:timeline-zero (setf (timeline-history-entry-timeline entry) 0))
      (:timeline-overflow (setf (timeline-history-entry-timeline entry) 4294967296))
      (:begin-negative (setf (timeline-history-entry-begin entry) -1))
      (:begin-overflow (setf (timeline-history-entry-begin entry) (ash 1 64)))
      (:begin-gap (incf (timeline-history-entry-begin entry)))
      (:end-negative (setf (timeline-history-entry-end entry) -1))
      (:end-overflow (setf (timeline-history-entry-end entry) (ash 1 64)))
      (:end-nil (setf (timeline-history-entry-end entry) nil)))
    (eq (not (null (unit-timeline-lineage-reference-p history)))
        (handler-case (eq history (timeline-check-lineage history))
          (error () nil)))))

(rove:deftest timeline-lineage-validation-generated-contract
    (unit-check-property 'timeline-lineage-validation-matches-reverse-reference :seed 7513 :profile :normal))

(rove:deftest timeline-lineage-validation-preserves-input-and-finite-tip
    (dolist (finite-head-p '(nil t))
      (let* ((history (unit-timeline-lineage-fixture 8 0 finite-head-p))
             (entries (copy-list history))
             (before (mapcar #'copy-timeline-history-entry history)))
        (rove:ok (eq history (timeline-check-lineage history)))
        (rove:ok (every #'eq entries history))
        (rove:ok (equalp before history))))
  (rove:ok (rove:signals (timeline-check-lineage nil) 'error)))

(defun unit-archive-eof-fixture (segment size versions &optional cached-p)
  (let* ((origin (* segment +wal-segment-size+))
         (end (+ origin size))
         (entries (loop for version below versions
                        collect (list nil nil
                                      (list :segment segment :file-timeline 1
                                            :end (- end (- versions version 1)))))))
    (%make-logical-wal-archive
     :reference (list :base origin :end (+ origin +wal-segment-size+))
     :history (timeline-parse-history 1 "")
     :guard (lambda () t) :index (list :entries entries)
     :cache-segment (when cached-p segment)
     :cache-bytes (when cached-p (make-array size :element-type '(unsigned-byte 8)
                                                  :initial-element 0))
     :cache-start origin :cache-end end)))

(cl-spec:defproperty archive-cached-eof-matches-index
    ((segment (range integer 0 31)) (size (range integer 8 256))
                                    (versions (range integer 1 4)) (delta (member -1 0 1)))
  (:about logical-wal-archive-compare-live)
  (:trials (:normal 200))
  (flet ((outcome (cached-p)
           (handler-case
               (sb-thread:with-mutex (*wal-lock*)
                 (logical-wal-archive-compare-live
                  (unit-archive-eof-fixture segment size versions cached-p)
                  (* segment +wal-segment-size+) 1 (+ size delta) nil)
                 :accepted)
             (error (condition) (princ-to-string condition)))))
    (equal (outcome nil) (outcome t))))

(rove:deftest archive-cached-eof-generated-contract
    (unit-check-property 'archive-cached-eof-matches-index :seed 7512 :profile :normal))

(rove:deftest archive-cached-eof-does-not-rescan-index
    (let ((original (symbol-function 'logical-wal-archive-certified-end))
          (calls 0)
          (archive (unit-archive-eof-fixture 2 64 3 t)))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-wal-archive-certified-end)
                   (lambda (&rest arguments)
                     (incf calls)
                     (apply original arguments)))
             (sb-thread:with-mutex (*wal-lock*)
               (rove:ok (logical-wal-archive-compare-live
                         archive (* 2 +wal-segment-size+) 1 64 nil))
               (rove:ok (rove:signals
                         (logical-wal-archive-compare-live
                          archive (* 2 +wal-segment-size+) 2 64 nil) 'error))
               (rove:ok (rove:signals
                         (logical-wal-archive-compare-live
                          archive (* 2 +wal-segment-size+) 1 63 nil) 'error))
               (rove:ok (rove:signals
                         (logical-wal-archive-compare-live
                          archive (* 2 +wal-segment-size+) 1 64
                          (make-array 1 :element-type '(unsigned-byte 8)
                                        :initial-element 1)) 'error)))
             (rove:ok (zerop calls))
             (logical-wal-archive-clear-cache archive)
             (sb-thread:with-mutex (*wal-lock*)
               (rove:ok (not (logical-wal-archive-compare-live
                              archive (* 2 +wal-segment-size+) 1 64 nil))))
             (rove:ok (= 1 calls)))
        (setf (symbol-function 'logical-wal-archive-certified-end) original))))

(rove:deftest archive-cached-eof-retains-fork-geometry-and-source-checks
    (let* ((archive (unit-archive-eof-fixture 0 64 2 t))
           (compare (lambda (&optional (size 64))
                      (sb-thread:with-mutex (*wal-lock*)
                        (logical-wal-archive-compare-live archive 0 1 size nil)))))
      (rove:ok (funcall compare))
      (rove:ok (rove:signals (funcall compare 65) 'error))
      (dolist (end (list 0 (1+ +wal-segment-size+) :invalid))
        (setf (logical-wal-archive-cache-end archive) end)
        (rove:ok (rove:signals (funcall compare) 'error)))
      (setf (logical-wal-archive-cache-end archive) 64)
      (setf (cadr (member :end (logical-wal-archive-reference archive))) 64)
      (rove:ok (rove:signals (funcall compare) 'error))
      (setf (cadr (member :end (logical-wal-archive-reference archive))) +wal-segment-size+)
      (setf (logical-wal-archive-cache-bytes archive)
            (make-array 63 :element-type '(unsigned-byte 8)))
      (rove:ok (rove:signals (funcall compare) 'error)))
  (let ((archive (%make-logical-wal-archive
                  :reference (list :end +wal-segment-size+)
                  :guard (lambda () nil) :cache-segment 0)))
    (sb-thread:with-mutex (*wal-lock*)
      (rove:ok (rove:signals
                (logical-wal-archive-compare-live archive 0 1 0 nil) 'error)))))

(rove:deftest archive-cached-base-gap-eof-matches-uncached-witness
    (let ((archive (%make-logical-wal-archive
                    :reference (list :base 64 :end (* 2 +wal-segment-size+))
                    :history (timeline-parse-history 1 "")
                    :guard (lambda () t)
                    :index (list :base-overlap (list nil nil (list :base-timeline 1 :namespace :timeline))
                                 :entries (list (list nil nil (list :segment 1 :start 64))))
                    :cache-segment 0 :cache-start 64 :cache-end 64
                    :cache-bytes (make-array 64 :element-type '(unsigned-byte 8)))))
      (sb-thread:with-mutex (*wal-lock*)
        (rove:ok (= 64 (logical-wal-archive-certified-end archive 0 1)))
        (rove:ok (logical-wal-archive-compare-live archive 64 1 64 nil)))
      (logical-wal-archive-clear-cache archive)
      (sb-thread:with-mutex (*wal-lock*)
        (rove:ok (not (logical-wal-archive-compare-live archive 64 1 64 nil)))
        (rove:ok (rove:signals
                  (logical-wal-archive-compare-live archive 64 1 63 nil) 'error)))))

(defun unit-utf8-size-string (shape size offset)
  (let* ((codes #(0 39 127 128 2047 2048 55295 57344 65535 65536 128578 1114111))
         (text (make-string size :element-type 'character)))
    (dotimes (index size)
      (setf (char text index) (code-char (aref codes (mod (+ index offset) (length codes))))))
    (ecase shape
      (:simple text)
      (:fill-pointer
       (let ((result (make-array (+ size 7) :element-type 'character
                                            :initial-element #\x :fill-pointer size :adjustable t)))
         (replace result text)
         result))
      (:displaced
       (let ((backing (make-array (+ size 6) :element-type 'character
                                             :initial-element (code-char #xd800))))
         (replace backing text :start1 3)
         (make-array size :element-type 'character :displaced-to backing
                          :displaced-index-offset 3))))))

(defun unit-sql-literal-reference (value)
  (if (null value)
      "NULL"
      (with-output-to-string (stream)
        (write-char #\' stream)
        (loop for character across value
              do (when (char= character #\') (write-char #\' stream))
                 (write-char character stream))
        (write-char #\' stream))))

(defun unit-sql-literal-representation (shape size base-p)
  (let* ((element-type (if base-p 'base-char 'character))
         (alphabet (if base-p (map 'string #'code-char '(0 39 92 65 127))
                       (coerce (list #\λ #\' #\\ #\🙂) 'string)))
         (backing (make-string (+ size 4) :element-type element-type
                                          :initial-element #\a)))
    (dotimes (index size)
      (setf (char backing (+ index 2)) (char alphabet (mod index (length alphabet)))))
    (ecase shape
      (:simple (subseq backing 2 (+ size 2)))
      (:displaced (make-array size :element-type element-type :displaced-to backing
                                   :displaced-index-offset 2))
      (:fill-pointer
       (let ((value (make-array (+ size 4) :element-type element-type
                                           :fill-pointer size :adjustable t)))
         (replace value backing :start2 2 :end2 (+ size 2))
         value)))))

(cl-spec:defproperty sql-literal-preserves-compact-representation
    ((shape (member :simple :displaced :fill-pointer))
     (size (range integer 0 4096)) (base-p (member nil t)))
  (:about logical-sql-literal %logical-sql-quote-into %logical-sql-quote-base-into)
  (:trials (:normal 200))
  (let* ((input (unit-sql-literal-representation shape size base-p))
         (before (copy-seq input))
         (output (logical-sql-literal input)))
    (and (string= output (unit-sql-literal-reference input))
         (string= input before)
         (not (eq input output))
         (if base-p (typep output 'simple-base-string)
             (typep output '(simple-array character (*)))))))

(rove:deftest sql-literal-compact-representation-contract
    (unit-check-property 'sql-literal-preserves-compact-representation :seed 7524 :profile :normal))

(cl-spec:defproperty sql-literal-direct-fill-matches-stream
    ((shape (member :simple :fill-pointer :displaced))
     (size (range integer 0 8195)) (offset (range integer 0 12)))
  (:about logical-sql-literal %logical-sql-quote-into)
  (:trials (:normal 200))
  (let* ((text (unit-utf8-size-string shape size offset))
         (before (copy-seq text))
         (expected (unit-sql-literal-reference text))
         (actual (logical-sql-literal text)))
    (and (string= expected actual) (string= before text)
         (not (eq text actual)))))

(rove:deftest sql-literal-direct-fill-generated-contract
    (unit-check-property 'sql-literal-direct-fill-matches-stream :seed 7521 :profile :normal))

(rove:deftest sql-literal-direct-fill-boundaries
    (rove:ok (string= "NULL" (logical-sql-literal nil)))
  (dolist (text (list #() (vector #\a #\' #\λ) "" "'" "''" "a'b" "a\\b" (string (code-char 0))
                      (make-string 65536 :initial-element #\')
                      (make-array 8 :element-type 'base-char :initial-element #\'
                                    :fill-pointer 3 :adjustable t)
                      (string (code-char #xd800))))
    (rove:ok (string= (unit-sql-literal-reference text) (logical-sql-literal text))))
  (rove:ok (handler-case (progn (logical-sql-literal #(1 2)) nil) (type-error () t))))

(cl-spec:defproperty utf8-size-counters-match-encoder
    ((shape (member :simple :fill-pointer :displaced))
     (size (range integer 0 8195)) (offset (range integer 0 12)))
  (:about bounded-utf8-size interruptible-utf8-size)
  (:trials (:normal 200))
  (let* ((text (unit-utf8-size-string shape size offset))
         (expected (length (sb-ext:string-to-octets text :external-format :utf-8))))
    (and (= expected (bounded-utf8-size text))
         (= expected (interruptible-utf8-size text)))))

(cl-spec:defproperty streaming-utf8-character-positions
    ((cut (range integer 0 4096))
     (tail (range integer 0 7))
     (split (range integer 1 11))
     (bytes-first (member t nil)))
  (:about call-with-utf8-input)
  (:trials (:normal 160))
  (let* ((expected (concatenate 'string (make-string cut :initial-element #\x)
                                "λ🙂ह" (make-string tail :initial-element #\ż)))
         (encoded (string->bytes expected))
         (result (make-string (length expected)))
         (next 0))
    (flet ((feed (consume block-input)
             (loop for i from 0 below (length encoded) by split
                   for end = (min (length encoded) (+ i split))
                   for bytes-p = bytes-first then (not bytes-p)
                   do (if bytes-p
                          (loop for j from i below end do (funcall consume (aref encoded j)))
                          (funcall block-input encoded i end))))
           (visit (character index)
             (unless (= index next) (error "UTF-8 position skipped"))
             (setf (schar result index) character)
             (incf next)))
      (and (= (length expected)
              (call-with-utf8-input "test" nil #'feed)
              (call-with-utf8-input "test" #'visit #'feed))
           (string= result expected)))))

(rove:deftest streaming-utf8-split-and-coalesced-input
    (unit-check-property 'streaming-utf8-character-positions :seed 33072 :profile :normal))

(rove:deftest streaming-utf8-boundaries-fail-before-next-field
    (dolist (tail '((#xc2) (#xe2 #x82) (#xf0 #x9f #x99) (#xc2 65)
                    (#xe0 #x80 #x80) (#xed #xa0 #x80) (#xf4 #x90 #x80 #x80)))
      (let* ((size (+ 4095 (length tail)))
             (encoded (make-array (1+ size) :element-type '(unsigned-byte 8)
                                            :initial-element 65)))
        (replace encoded tail :start1 4095)
        (let ((cursor (make-logical-cursor :bytes encoded)))
          (rove:ok (rove:signals (logical-validate-utf8 cursor size) 'simple-error)))
        (uiop:with-temporary-file (:stream out :direction :io :element-type '(unsigned-byte 8))
          (write-sequence encoded out)
          (file-position out 0)
          (let ((cursor (make-logical-cursor :stream out :size (length encoded))))
            (rove:ok (rove:signals (logical-validate-utf8 cursor size) 'simple-error))
            (rove:ok (<= (file-position out) size)))))))

(rove:deftest utf8-size-counters-generated-contract
    (unit-check-property 'utf8-size-counters-match-encoder :seed 7515 :profile :normal))

(rove:deftest utf8-size-counters-preserve-encoding-errors
    (dolist (position '(0 4095 4096 8192))
      (let ((text (make-string 8193 :initial-element #\a :element-type 'character)))
        (setf (char text position) (code-char #xd800))
        (dolist (function (list #'bounded-utf8-size #'interruptible-utf8-size))
          (rove:ok
           (equal (handler-case (funcall function text)
                    (error (condition) (type-of condition)))
                  (handler-case (length (sb-ext:string-to-octets text :external-format :utf-8))
                    (error (condition) (type-of condition)))))))))

(rove:deftest utf8-size-counters-cover-chunk-boundaries-and-active-length
    (dolist (size '(0 1 4095 4096 4097 8192 8193))
      (dolist (element-type '(base-char character))
        (let ((text (make-string size :element-type element-type :initial-element #\a)))
          (rove:ok (= size (bounded-utf8-size text)))
          (rove:ok (= size (interruptible-utf8-size text))))))
  (let ((text (make-array 4097 :element-type 'character :initial-element #\λ
                               :fill-pointer 4096 :adjustable t)))
    (setf (aref text 4096) (code-char #xd800))
    (rove:ok (= 8192 (bounded-utf8-size text)))
    (rove:ok (= 8192 (interruptible-utf8-size text))))
  (dolist (input (list nil "" #() #(1) '(#\a)))
    (flet ((outcome (function)
             (handler-case (funcall function input)
               (error (condition) (type-of condition)))))
      (rove:ok
       (equal (outcome #'bounded-utf8-size)
              (outcome (lambda (value)
                         (loop for start from 0 below (length value) by 4096
                               sum (length (string->bytes
                                            (subseq value start (min (length value)
                                                                     (+ start 4096))))))))))
      (rove:ok
       (equal (outcome #'interruptible-utf8-size)
              (outcome (lambda (value)
                         (loop for start from 0 below (length value) by 4096
                               sum (length (sb-ext:string-to-octets
                                            value :external-format :utf-8
                                            :start start :end (min (length value)
                                                                   (+ start 4096))))))))))))

(defun unit-byte-span-vector (shape)
  (let* ((bytes (concatenate '(vector (unsigned-byte 8))
                             (make-array 1 :element-type '(unsigned-byte 8) :initial-element 255)
                             (string->bytes "prefix-λ-🦉-中-suffix")
                             (make-array 1 :element-type '(unsigned-byte 8) :initial-element 255)))
         (size (length bytes)))
    (ecase shape
      (:simple bytes)
      (:adjustable
       (make-array size :element-type '(unsigned-byte 8) :initial-contents bytes :adjustable t))
      (:fill-pointer
       (let ((result (make-array (+ size 7) :element-type '(unsigned-byte 8)
                                            :initial-element 255 :adjustable t :fill-pointer size)))
         (replace result bytes)
         result))
      (:displaced
       (let ((backing (make-array (+ size 6) :element-type '(unsigned-byte 8) :initial-element 255)))
         (replace backing bytes :start1 3)
         (make-array size :element-type '(unsigned-byte 8)
                          :displaced-to backing :displaced-index-offset 3))))))

(defun unit-byte-span-outcome (function bytes start end)
  (handler-case (list :value (funcall function bytes :start start :end end))
    (error (condition) (list :error (type-of condition)))))

(defun unit-byte-span-reference (bytes &key (start 0) (end (length bytes)))
  (sb-ext:octets-to-string (subseq bytes start end) :external-format :utf-8))

(cl-spec:defproperty utf8-span-decoding-matches-owned-copy
    ((shape (member :simple :adjustable :fill-pointer :displaced))
     (first (range integer 0 64)) (count (range integer 0 64)))
  (:about bytes->string)
  (:trials (:normal 200))
  (let* ((bytes (unit-byte-span-vector shape))
         (start (mod first (1+ (length bytes))))
         (end (+ start (mod count (1+ (- (length bytes) start))))))
    (equal (unit-byte-span-outcome #'unit-byte-span-reference bytes start end)
           (unit-byte-span-outcome #'bytes->string bytes start end))))

(rove:deftest utf8-span-decoding-generated-boundary-contract
    (unit-check-property 'utf8-span-decoding-matches-owned-copy :seed 313 :profile :normal))

(cl-spec:defproperty compact-utf8-span-matches-native-decoder
    ((shape (member :simple :adjustable :fill-pointer :displaced))
     (first (range integer 0 64)) (count (range integer 0 64)))
  (:about bytes->string)
  (:trials (:normal 200))
  (let* ((bytes (unit-byte-span-vector shape))
         (start (mod first (1+ (length bytes))))
         (end (+ start (mod count (1+ (- (length bytes) start))))))
    (equal (unit-byte-span-outcome #'bytes->string bytes start end)
           (unit-byte-span-outcome
            (lambda (octets &key start end)
              (bytes->string octets :start start :end end :compact-ascii-p t))
            bytes start end))))

(rove:deftest compact-utf8-span-generated-boundary-contract
    (unit-check-property 'compact-utf8-span-matches-native-decoder :seed 317 :profile :normal))

(rove:deftest utf8-span-decoding-owns-result-and-obeys-active-vector-length
    (dolist (shape '(:simple :adjustable :fill-pointer :displaced))
      (let* ((bytes (unit-byte-span-vector shape))
             (end (1- (length bytes)))
             (decoded (bytes->string bytes :start 1 :end end)))
        (rove:ok (string= "prefix-λ-🦉-中-suffix" decoded))
        (fill bytes 0)
        (rove:ok (string= "prefix-λ-🦉-中-suffix" decoded))))
  (let ((bytes (make-array 8 :element-type '(unsigned-byte 8) :initial-element 65
                             :adjustable t :fill-pointer 2)))
    (rove:ok (string= "AA" (bytes->string bytes)))
    (rove:ok (string= "AA" (bytes->string bytes :end nil)))
    (rove:ok (rove:signals (bytes->string bytes :end 3) 'error))))

(rove:deftest utf8-span-decoding-preserves-invalid-input-precedence
    (dolist (shape '(:simple :adjustable :fill-pointer :displaced))
      (let ((bytes (unit-byte-span-vector shape)))
        (dolist (bounds (list (list -1 1) (list 0 -1) (list 2 1)
                              (list 0 (1+ (length bytes))) (list :bad 1)
                              (list 0 :bad) (list 0 1) (list 1 1) (list 1 nil)))
          (destructuring-bind (start end) bounds
            (rove:ok
             (equal (unit-byte-span-outcome #'unit-byte-span-reference bytes start end)
                    (unit-byte-span-outcome #'bytes->string bytes start end))))))))
