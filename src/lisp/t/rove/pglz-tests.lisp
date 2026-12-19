;;;; PGLZ stream compatibility and corruption regressions.
(in-package #:pg)

(rove:deftest test-pglz-streams
    (flet ((octets (&rest values)
             (make-array (length values) :element-type '(unsigned-byte 8)
                                         :initial-contents values)))
      ;; Literal followed by an offset-one back reference; the decoder must copy
      ;; overlapping references forward rather than as a detached substring.
      (rove:ok (equalp (pglz-decompress (octets 2 97 2 1) 6)
                       (octets 97 97 97 97 97 97)))
      ;; A match length of 18 uses the extra length byte.
      (rove:ok (equalp (pglz-decompress (octets 2 97 15 1 0) 19)
                       (make-array 19 :element-type '(unsigned-byte 8)
                                      :initial-element 97)))
      (dolist (stream (list (octets 1) (octets 1 0)
                            (octets 1 0 0) (octets 0 97 0)))
        (rove:ok (handler-case (progn (pglz-decompress stream 1) nil)
                   (error () t))))))

(rove:deftest test-pglz-bounded-source
    (let ((buffer (make-array 8 :element-type '(unsigned-byte 8)
                                :initial-contents '(255 255 2 97 2 1 255 255))))
      (rove:ok (equalp (pglz-decompress buffer 6 :start 2 :end 6)
                       #(97 97 97 97 97 97)))
      (rove:ok (equalp (pglz-decompress buffer 0 :start 2 :end 2) #()))
      ;; The maximum extended match overlaps its own output and must not read
      ;; its length byte from outside the selected range.
      (let ((extended (make-array 7 :element-type '(unsigned-byte 8)
                                    :initial-contents '(255 2 97 15 1 255 255))))
        (rove:ok (equalp (pglz-decompress extended 274 :start 1 :end 6)
                         (make-array 274 :element-type '(unsigned-byte 8) :initial-element 97)))
        (rove:ok (equal "XX001"
                        (handler-case (progn (pglz-decompress extended 274 :start 1 :end 5) nil)
                          (pg-error (condition) (pg-error-sqlstate condition))))))
      ;; Prefix/suffix cannot complete a truncated tag or hide trailing bytes.
      (dolist (end '(2 3 4 5 7))
        (rove:ok (equal "XX001"
                        (handler-case (progn (pglz-decompress buffer 6 :start 2 :end end) nil)
                          (pg-error (condition) (pg-error-sqlstate condition))))))
      (dolist (bounds '((-1 2) (3 2) (0 9)))
        (rove:ok (handler-case
                     (progn (pglz-decompress buffer 0 :start (first bounds) :end (second bounds)) nil)
                   (error () t))))
      ;; An empty range cannot satisfy a nonempty output, regardless of padding.
      (rove:ok (equal "XX001"
                      (handler-case (progn (pglz-decompress buffer 1 :start 4 :end 4) nil)
                        (pg-error (condition) (pg-error-sqlstate condition)))))))

(rove:deftest test-pglz-validation-without-output
    (let ((buffer (make-array 7 :element-type '(unsigned-byte 8)
                                :initial-contents '(255 2 97 15 1 255 255))))
      ;; The overlap expands a single literal through a maximum-length match.
      (rove:ok (pglz-validate buffer 274 :start 1 :end 6))
      (rove:ok (pglz-validate buffer 0 :start 1 :end 1))
      (flet ((state (function raw end)
               (handler-case (progn (funcall function buffer raw :start 1 :end end) :valid)
                 (pg-error (condition) (pg-error-sqlstate condition)))))
        (loop for raw in '(0 1 2 273 274 275)
              do (loop for end from 1 to 7
                       do (rove:ok (equal (state #'pglz-validate raw end)
                                          (state #'pglz-decompress raw end)))))
        (dolist (bad-offset '(0 2))
          (setf (aref buffer 4) bad-offset)
          (rove:ok (equal "XX001" (state #'pglz-validate 274 6)))))))

(rove:deftest test-pglz-displaced-validation-and-decode
    (let* ((backing (make-array 8 :element-type '(unsigned-byte 8)
                                  :initial-contents '(255 255 2 97 2 1 255 255)))
           (span (make-array 5 :element-type '(unsigned-byte 8)
                               :displaced-to backing :displaced-index-offset 1)))
      (rove:ok (pglz-validate span 6 :start 1 :end 5))
      (rove:ok (equalp (pglz-decompress span 6 :start 1 :end 5) #(97 97 97 97 97 97)))
      (dolist (function (list #'pglz-validate #'pglz-decompress))
        (rove:ok (equal "XX001"
                        (handler-case (progn (funcall function span 6 :start 1 :end 4) nil)
                          (pg-error (condition) (pg-error-sqlstate condition))))))))

(rove:deftest test-pglz-match-expansion-at-copy-boundaries
    (dolist (offset '(1 4 5 31 32 63 128 255 256 4095))
      (dolist (match-length '(3 17 18 31 32 33 273))
        (let* ((raw-size (+ offset match-length))
               (stream (make-array 0 :element-type '(unsigned-byte 8)
                                     :adjustable t :fill-pointer 0))
               (expected (make-array raw-size :element-type '(unsigned-byte 8))))
          (dotimes (index raw-size)
            (setf (aref expected index) (logand 255 (* 37 (mod index offset)))))
          (dotimes (index offset)
            (when (zerop (mod index 8)) (vector-push-extend 0 stream))
            (vector-push-extend (aref expected index) stream))
          (let ((literals (mod offset 8)))
            (if (zerop literals)
                (vector-push-extend 1 stream)
                (setf (aref stream (- (length stream) literals 1)) (ash 1 literals))))
          (vector-push-extend (logior (ash (ash offset -8) 4) (min 15 (- match-length 3))) stream)
          (vector-push-extend (logand offset 255) stream)
          (when (>= match-length 18)
            (vector-push-extend (- match-length 18) stream))
          (dolist (input (list stream (coerce stream '(simple-array (unsigned-byte 8) (*)))))
            (rove:ok (equalp expected (pglz-decompress input raw-size)))
            (rove:ok (pglz-validate input raw-size)))))))

(rove:deftest test-pglz-callers-use-original-buffer
    (let* ((raw (make-array 5000 :element-type '(unsigned-byte 8) :initial-element 7))
           (payload (toast-compressed-payload raw))
           (columns (vector (make-pg-column :type :bytea)))
           (physical (toast-plan-tuple (vector raw) columns))
           (tuple (form-heap-tuple physical columns 42 0 0 0 1))
           (offset (aref (nth-value 1 (heap-tuple-layout physical columns)) 0))
           (old (symbol-function 'pglz-decompress))
           (calls nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pglz-decompress)
                   (lambda (source size &rest keys)
                     (push (list source keys) calls)
                     (apply old source size keys)))
             (rove:ok (equalp raw (toast-decompress-payload payload (length raw))))
             (multiple-value-bind (decoded end) (heap-decode-inline-compressed tuple offset)
               (rove:ok (equalp raw decoded))
               (rove:ok (= end (+ offset (ash (page-u32 tuple offset) -2)))))
             (let ((inline (first calls)) (external (second calls)))
               (rove:ok (and (eq (first inline) tuple)
                             (= (getf (second inline) :start) (+ offset 8))
                             (integerp (getf (second inline) :end))))
               (rove:ok (and (eq (first external) payload)
                             (= (getf (second external) :start) 4)))))
        (setf (symbol-function 'pglz-decompress) old))))

(rove:deftest test-pglz-bounded-maximum-backreference
    (let ((stream (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
      (vector-push-extend 255 stream)
      (dotimes (group 511)
        (declare (ignorable group))
        (vector-push-extend 0 stream)
        (dotimes (i 8) (vector-push-extend (mod i 256) stream)))
      (vector-push-extend 128 stream)
      (dotimes (i 7) (vector-push-extend i stream))
      (vector-push-extend #xf0 stream)
      (vector-push-extend #xff stream)
      (let ((end (length stream)))
        (vector-push-extend 255 stream)
        (let ((decoded (pglz-decompress stream 4098 :start 1 :end end)))
          (rove:ok (= 4098 (length decoded)))
          (rove:ok (equalp (subseq decoded 4095) (subseq decoded 0 3))))
        (rove:ok (equalp #(0 1 2)
                         (pglz-decompress-slice
                          4098 4095 3 (1- end)
                          (lambda (consume)
                            (loop for i from 1 below end do (funcall consume (aref stream i)))))))
        (rove:ok (equal "XX001"
                        (handler-case (progn (pglz-decompress stream 4098 :start 1 :end (1- end)) nil)
                          (pg-error (condition) (pg-error-sqlstate condition))))))))

(rove:deftest test-pglz-c-codec-golden-streams
    ;; PostgreSQL src/common/pg_lzcompress.c, PGLZ_strategy_default.
    (let* ((run (make-array 32 :element-type '(unsigned-byte 8) :initial-element 97))
           (binary (make-array 2048 :element-type '(unsigned-byte 8)
                                    :initial-contents (loop for i below 2048 collect (mod i 16))))
           (run-c (sql-bytea-input "\\x02610f010d"))
           (binary-c (sql-bytea-input "\\x0000010203040506070008090a0b0c0d0e0fff0f10ff0f10ff0f10ff0f10ff0f10ff0f10ff0f10ff0f1067")))
      (dolist (pair (list (cons run run-c) (cons binary binary-c)))
        (rove:ok (equalp (car pair) (pglz-decompress (cdr pair) (length (car pair)))))
        (rove:ok (equalp (cdr pair) (pglz-compress (car pair)))))))

(cl-spec:defproperty pglz-displaced-input-respects-fill-pointer
    ((offset (range integer 0 64)) (size (range integer 32 8192))
                                   (byte (range integer 0 255)))
  (:about pglz-compress)
  (:trials (:normal 64))
  (let* ((backing (make-array (+ offset size 19) :element-type '(unsigned-byte 8)
                                                 :initial-element (logxor byte 255)))
         (view (make-array (+ size 19) :element-type '(unsigned-byte 8)
                                       :displaced-to backing :displaced-index-offset offset :fill-pointer size)))
    (fill view byte)
    (let ((stream (pglz-compress view)))
      (and stream (equalp view (pglz-decompress stream size))
           (equalp stream (pglz-compress (subseq view 0 size)))))))

(rove:deftest pglz-private-history-and-buffer-growth
    (unit-check-property 'pglz-displaced-input-respects-fill-pointer)
  ;; Alternate literal-heavy stretches with runs so the stream remains
  ;; compressible while growing past multiple output buffer boundaries.
  (let* ((*pglz-history-cache* (list nil))
         (data (make-array 65536 :element-type '(unsigned-byte 8) :initial-element 7))
         (seed 11))
    (dotimes (i (length data))
      (when (logbitp 7 i)
        (setf seed (logand #xffffffff (+ 1013904223 (* 1664525 seed)))
              (aref data i) (ash seed -24))))
    (let* ((stream (pglz-compress data))
           (history (car *pglz-history-cache*)))
      (rove:ok (and stream (> (length stream) 32768)))
      (rove:ok (equalp data (pglz-decompress stream (length data))))
      ;; Stale positions point beyond this shorter input unless cleared.
      (let ((run (make-array 32 :element-type '(unsigned-byte 8) :initial-element 7)))
        (rove:ok (equalp run (pglz-decompress (pglz-compress run) 32))))
      (rove:ok (and history (eq history (car *pglz-history-cache*))))
      (rove:ok (equalp stream (pglz-compress data))))))

(rove:deftest test-pglz-roundtrip
    (dolist (size '(32 126 127 273 1024 4096 10000))
      (let ((data (make-array size :element-type '(unsigned-byte 8))))
        (dotimes (i size)
          (setf (aref data i) (mod (+ (* (mod i 137) 7) (floor i 137)) 256)))
        (let ((compressed (pglz-compress data)))
          (rove:ok (or (null compressed)
                       (equalp data (pglz-decompress compressed size)))))))
  (let* ((data (make-array 10000 :element-type '(unsigned-byte 8)
                                 :initial-element 42))
         (compressed (pglz-compress data)))
    (rove:ok compressed)
    (rove:ok (equalp data (pglz-decompress compressed (length data)))))
  (rove:ok (null (pglz-compress (make-array 31 :element-type '(unsigned-byte 8)
                                               :initial-element 0)))))

(rove:deftest test-pglz-streamed-slices-and-corruption
    (flet ((decode (stream raw-size start length)
             (pglz-decompress-slice raw-size start length (length stream)
                                    (lambda (consume)
                                      (loop for byte across stream do (funcall consume byte))))))
      (let* ((data (make-array 20000 :element-type '(unsigned-byte 8)))
             (state 5))
        (dotimes (i 2000)
          (setf state (logand #xffffffff (+ (* state 1664525) 1013904223))
                (aref data i) (ldb (byte 8 24) state)))
        (loop for i from 2000 below (length data)
              do (setf (aref data i) (aref data (mod i 2000))))
        (let ((stream (pglz-compress data)))
          (rove:ok stream)
          (dolist (bounds '((0 1) (4094 10) (9990 40) (19999 1) (20000 0) (0 20000)))
            (rove:ok (equalp (subseq data (first bounds) (+ (first bounds) (second bounds)))
                             (decode stream (length data) (first bounds) (second bounds)))))
          ;; Corruption after the requested first byte must still fail.
          (let ((truncated (subseq stream 0 (1- (length stream))))
                (trailing (concatenate '(vector (unsigned-byte 8)) stream #(0))))
            (dolist (bad (list truncated trailing))
              (rove:ok (equal "XX001"
                              (handler-case (progn (decode bad (length data) 0 1) nil)
                                (pg-error (condition) (pg-error-sqlstate condition)))))))))
      (let ((overlap #(2 97 15 1 255)))
        (rove:ok (equalp (make-array 10 :element-type '(unsigned-byte 8) :initial-element 97)
                         (decode overlap 274 260 10)))
        (rove:ok (equal "XX001"
                        (handler-case
                            (progn (decode #(2 97 15 1) 274 0 1) nil)
                          (pg-error (condition) (pg-error-sqlstate condition))))))))

(rove:deftest test-pglz-default-threshold
    ;; The stream is exactly floor(33 * 0.75) bytes, which is rejected.
    (let ((data (make-array 33 :element-type '(unsigned-byte 8))))
      (dotimes (i 19) (setf (aref data i) i))
      (loop for i from 19 below 33 do (setf (aref data i) 18))
      (rove:ok (null (pglz-compress data)))))

(rove:deftest test-toast-compressed-payload
    (let* ((raw (make-array 6300 :element-type '(unsigned-byte 8)))
           (state 1))
      ;; Repeat a pseudorandom block while keeping the stored stream multichunk.
      (dotimes (i 2100)
        (setf state (logand #xffffffff (+ (* state 1664525) 1013904223))
              (aref raw i) (if (< i 200) 42 (ldb (byte 8 24) state))
              (aref raw (+ i 2100)) (aref raw i)
              (aref raw (+ i 4200)) (aref raw i)))
      (let ((payload (toast-compressed-payload raw)))
        (rove:ok payload)
        (when payload
          (rove:ok (> (length payload) +toast-oid-chunk-size+))
          (rove:ok (equalp raw (toast-decompress-payload payload (length raw))))
          (rove:ok (handler-case
                       (progn (toast-decompress-payload payload (1- (length raw))) nil)
                     (error () t)))))))

(rove:deftest test-toast-compressed-pointer-validation
    (let* ((toast (make-pg-toast :oid 99))
           (pointer (make-heap-external-varlena :id-width 4 :relation-id 99
                                                :value-id 1 :raw-size 1004
                                                :external-info 50)))
      (multiple-value-bind (stored raw compressed-p)
          (toast-pointer-storage-size toast pointer)
        (rove:ok (and (= stored 50) (= raw 1000) compressed-p)))
      (setf (heap-external-varlena-external-info pointer) (logior (ash 1 30) 50))
      (rove:ok (handler-case (progn (toast-pointer-storage-size toast pointer) nil)
                 (error () t)))
      (setf (heap-external-varlena-external-info pointer) 1001)
      (rove:ok (handler-case (progn (toast-pointer-storage-size toast pointer) nil)
                 (error () t)))))

(rove:deftest test-toast-compressed-header-corruption
    (let* ((raw (make-array 3000 :element-type '(unsigned-byte 8) :initial-element 42))
           (payload (toast-compressed-payload raw))
           (bad (copy-seq payload)))
      (setf (aref bad 3) (logior (aref bad 3) #x40))
      (rove:ok (handler-case
                   (progn (toast-decompress-payload bad (length raw)) nil)
                 (error () t)))
      (rove:ok (handler-case
                   (progn (toast-decompress-payload (subseq payload 0 4) (length raw)) nil)
                 (error () t)))))

(rove:deftest test-inline-compressed-tuple
    (let* ((columns (vector (make-pg-column :type :int2)
                            (make-pg-column :type :text)
                            (make-pg-column :type :int4)))
           (text (make-string 5000 :initial-element #\x))
           (logical (vector 7 text 13))
           (physical (toast-plan-tuple logical columns))
           (tuple (form-heap-tuple physical columns 42 0 0 0 1)))
      (rove:ok (heap-compressed-varlena-p (aref physical 1)))
      (rove:ok (< (length tuple) +toast-tuple-target+))
      (rove:ok (= (length tuple) (heap-tuple-layout physical columns)))
      (multiple-value-bind (values xmin) (deform-heap-tuple tuple columns)
        (rove:ok (= xmin 42))
        (rove:ok (equalp values logical))
        (rove:ok (equalp logical (deform-heap-tuple tuple columns :metadata :none))
                 "values-only deformation still decompresses inline datums")
        (multiple-value-bind (row compressed)
            (deform-heap-tuple tuple columns :metadata :compression)
          (rove:ok (equalp logical row))
          (rove:ok (heap-compressed-varlena-p (aref compressed 1)))
          (rove:ok (equalp compressed (nth-value 7 (deform-heap-tuple tuple columns))))))))

(rove:deftest test-inline-compression-externalization-choice
    (let* ((columns (vector (make-pg-column :type :bytea)
                            (make-pg-column :type :bytea)))
           (repeated (make-array 5000 :element-type '(unsigned-byte 8) :initial-element 7))
           (random (make-array 3000 :element-type '(unsigned-byte 8)))
           (state 1))
      (dotimes (i (length random))
        (setf state (logand #xffffffff (+ (* state 1664525) 1013904223))
              (aref random i) (ldb (byte 8 24) state)))
      (multiple-value-bind (physical plan) (toast-plan-tuple (vector repeated random) columns)
        (rove:ok (heap-compressed-varlena-p (aref physical 0)))
        (rove:ok (equal plan '(1))))))

(rove:deftest test-external-compression-follows-planner
    (let ((block (make-array 2100 :element-type '(unsigned-byte 8))) (state 1))
      (dotimes (i (length block))
        (setf state (logand #xffffffff (+ (* state 1664525) 1013904223))
              (aref block i) (if (< i 200) 42 (ldb (byte 8 24) state))))
      (let ((value (concatenate '(vector (unsigned-byte 8)) block block block)))
        (dolist (case '((#\x (0)) (#\e nil)))
          (let ((columns (vector (make-pg-column :type :bytea :storage (first case)))))
            (multiple-value-bind (physical selected compressed)
                (toast-plan-tuple (vector value) columns)
              (rove:ok (heap-external-varlena-p (aref physical 0)))
              (rove:ok (equal selected '(0)))
              (rove:ok (equal compressed (second case)))))))))

(rove:deftest test-inline-compressed-corruption
    (let* ((column (make-pg-column :type :bytea))
           (columns (vector column))
           (value (make-array 5000 :element-type '(unsigned-byte 8) :initial-element 5))
           (physical (toast-plan-tuple (vector value) columns))
           (tuple (form-heap-tuple physical columns 42 0 0 0 1))
           (offset (aref (nth-value 1 (heap-tuple-layout physical columns)) 0))
           (bad (copy-seq tuple)))
      (setf (aref bad (+ offset 7)) (logior #x40 (aref bad (+ offset 7))))
      (rove:ok (handler-case (progn (deform-heap-tuple bad columns) nil)
                 (error () t)))
      (setf bad (subseq tuple 0 (1- (length tuple))))
      (rove:ok (handler-case (progn (deform-heap-tuple bad columns) nil)
                 (error () t)))))

(rove:deftest test-toast-snapshot-text-is-external
    (let* ((state 1)
           (text (make-string 3000))
           (columns (vector (make-pg-column :type :text))))
      (dotimes (i (length text))
        (setf state (logand #xffffffff (+ (* state 1664525) 1013904223))
              (char text i) (code-char (+ 97 (mod (ldb (byte 8 24) state) 26)))))
      (multiple-value-bind (physical indexes) (toast-plan-tuple (vector text) columns)
        (rove:ok (equal indexes '(0)))
        (rove:ok (heap-external-varlena-p (aref physical 0))))))
