;;;; spill-tests.lisp -- migrated unit regressions; run with pg-unit-tests.
(in-package #:pg)

(rove:deftest subquery-and-replay-origins-own-their-octets
    (let* ((*datum-origin-capture* t)
           (payload (string->bytes "compressed"))
           (descriptor (string->bytes "external"))
           (origin (make-datum-origin :external-p t :descriptor descriptor
                                      :compressed (make-heap-compressed-varlena :payload payload)))
           (*query-row-origins* (vector nil origin (make-datum-origin)))
           (frame (make-subquery-parameter-frame #()))
           (resident (gethash +subquery-frame-origins-key+ (cdr frame)))
           (replay (datum-origins-from-spill (datum-origins-for-spill *query-row-origins*))))
      (rove:ok (equalp resident *query-row-origins*))
      (rove:ok (equalp replay *query-row-origins*))
      (setf (aref payload 0) 0 (aref descriptor 0) 0
            (aref *query-row-origins* 1) nil)
      (dolist (result (list resident replay))
        (let ((saved (aref result 1)))
          (rove:ok (datum-origin-external-p saved))
          (rove:ok (equalp (string->bytes "external") (datum-origin-descriptor saved)))
          (rove:ok (equalp (string->bytes "compressed")
                           (heap-compressed-varlena-payload (datum-origin-compressed saved))))))
      (let ((*query-row-origins* nil))
        (rove:ok (null (gethash +subquery-frame-origins-key+
                                (cdr (make-subquery-parameter-frame #()))))))))

(cl-spec:defproperty ordered-projection-stable-prefix
    ((size (range integer 16 41)) (pivot (range integer 1 40)))
  (:about collect-ordered-projections)
  (:trials (:normal 16))
  (let ((*backend* nil)
        (*datum-origin-capture* nil)
        (*query-temp-directory* (uiop:temporary-directory)))
    (flet ((check-mode (descending mode)
             (with-query-temp-files ()
                                    (let* ((*statement-resource-usage* (make-statement-resource-usage))
                                           (size (if (eq mode :reverse-spill) (+ 48 size) size))
                                           (position 0)
                                           (stop (1+ (mod pivot (1- size))))
                                           (source (vector nil))
                                           (order (list (cons '(:col 1 :type :int4) descending)))
                                           (keys (loop for i below size
                                                       for value = (cond ((and (member mode '(:inversion :reverse-inversion)) (= i stop)) -1)
                                                                         ((= i (1- size)) +null+)
                                                                         (t (floor i 2)))
                                                       collect value))
                                           (backward (member mode '(:reverse :reverse-inversion :reverse-spill)))
                                           (keys (if descending (reverse keys) keys))
                                           (keys (if backward (reverse keys) keys))
                                           (input (make-sql-iterator
                                                   (lambda ()
                                                     (when (< position size)
                                                       (setf (svref source 0) (nth position keys))
                                                       (let ((projection (vector position)))
                                                         (incf position)
                                                         (values (cons projection source) t))))))
                                           (reader (make-select-sort-iterator input order :projected-only-p t
                                                                                          :memory-limit (case mode (:budget 512) (:reverse-spill 4096) (t 65536))))
                                           (rows (unwind-protect
                                                      (loop for row = (sql-iterator-next reader) while row collect (car row))
                                                   (close-sql-iterator reader))))
                                      (and (eq (not (null (member mode '(:budget :reverse-spill)))) (plusp (statement-resource-usage-spill-written-bytes *statement-resource-usage*)))
                                           (equal (mapcar (lambda (row) (svref row 0)) rows)
                                                  (stable-sort (loop for i below size collect i)
                                                               (lambda (a b) (minusp (order-key-compare a b descending)))
                                                               :key (lambda (i) (nth i keys)))))))))
      (loop for descending in '(nil t)
            always (loop for mode in '(:ordered :inversion :budget :reverse :reverse-inversion :reverse-spill)
                         always (check-mode descending mode))))))

(rove:deftest ordered-projection-handles-reused-source
    (unit-check-property 'ordered-projection-stable-prefix))

(rove:deftest reverse-projection-restores-tie-ordinals
    (let* ((*datum-origin-capture* nil)
           (rows (list (vector +null+ 0) (vector +null+ 1) #(9 2) #(4 3) #(4 4) #(4 5) #(1 6)))
           (input (make-sql-iterator (lambda () (when rows (values (pop rows) t)))))
           (order '(((:sort-output 1 :type :int8))))
           (reader (prepare-select-sort input order nil nil t nil 65536 nil :projection))
           (borrowed nil))
      (unwind-protect
           (progn
             (dolist (ordinal '(6 3 4 5 2 0 1))
               (let ((item (sql-iterator-next reader)))
                 (if borrowed (rove:ok (eq item borrowed)) (setf borrowed item))
                 (rove:ok (= ordinal (query-sort-item-sequence item)
                             (svref (query-sort-item-row item) 1)))))
             (rove:ok (not (nth-value 1 (sql-iterator-next reader)))))
        (close-sql-iterator reader)
        (close-sql-iterator input))))

(rove:deftest metadata-sort-reuses-projected-keys-across-runs
    (let ((*backend* nil)
          (*query-temp-directory* (uiop:temporary-directory))
          (order '(((:sort-output 2 :type :int4)) ((:sort-output 1 :type :int4) . t)
                   ((:sort-output 2 :type :int4)))))
      ;; Five metadata items with fixnum slots fit in 1 KiB.
      ;; The smaller budget must still spill and preserve source identity.
      (dolist (budget '(65536 1024 512 1))
        (with-query-temp-files ()
                               (let* ((position 0)
                                      (rows (list #(1 2) #(2 1) #(3 1) #(2 1) #(9 3)))
                                      (input (make-sql-iterator
                                              (lambda ()
                                                (when rows
                                                  (let ((id (incf position)))
                                                    (values (cons (pop rows) (vector id)) t nil nil (vector id)))))))
                                      (reader nil)
                                      (method nil))
                                 (unwind-protect
                                      (progn
                                        (multiple-value-setq (reader method)
                                          (prepare-select-sort input order nil nil nil nil budget))
                                        (rove:ok (if (< budget 1024) (member method '(:external-runs :external-merge))
                                                     (eq method :in-memory)))
                                        (dolist (id '(3 2 4 1 5))
                                          (let ((item (sql-iterator-next reader)))
                                            (rove:ok (null (query-sort-item-keys item)))
                                            (rove:ok (= id (svref (cdr (query-sort-item-row item)) 0)))
                                            (rove:ok (equalp (vector id) (query-sort-item-with-metadata-presence item)))))
                                        (rove:ok (not (nth-value 1 (sql-iterator-next reader)))))
                                   (close-sql-iterator reader)
                                   (close-sql-iterator input)))))))

(cl-spec:defproperty retained-spill-sort-rows
    ((width (range integer 1 32)))
  (:about make-select-sort-iterator)
  (:trials (:normal 5))
  (let ((*backend* nil)
        (*query-temp-directory* (uiop:temporary-directory)))
    ;; Consecutive keys give disjoint runs. The permutation forces a merge.
    (loop for stride in '(1 37)
          always
          (loop for projected-p in '(t nil)
                always
                (with-query-temp-files ()
                                       (let* ((*statement-resource-usage* (make-statement-resource-usage))
                                              (position 0)
                                              (input (make-sql-iterator
                                                      (lambda ()
                                                        (when (< position 96)
                                                          (let* ((id (mod (* stride position) 96))
                                                                 (text (make-string width :initial-element (code-char (+ 65 (mod id 26)))))
                                                                 (row (vector id text)))
                                                            (incf position)
                                                            (values (cons row (vector id)) t nil nil (vector id)))))))
                                              (reader (make-select-sort-iterator input '(((:sort-output 1 :type :int4)))
                                                                                 :memory-limit 1024 :projected-only-p projected-p))
                                              (saved (unwind-protect
                                                          (loop for (row present origins context presence) = (multiple-value-list (sql-iterator-next reader))
                                                                while present collect (cons row presence))
                                                       (close-sql-iterator reader))))
                                         (and (plusp (statement-resource-usage-spill-written-bytes *statement-resource-usage*))
                                              (= (length saved) 96)
                                              (loop for ((row . source) . presence) in saved for id from 0
                                                    always (and (= id (svref row 0))
                                                                (string= (svref row 1) (make-string width :initial-element (code-char (+ 65 (mod id 26)))))
                                                                (if projected-p
                                                                    (and (null source) (null presence))
                                                                    (and (equalp source (vector id)) (equalp presence (vector id)))))))))))))

(rove:deftest retained-spill-sort-rows-check
    (unit-check-property 'retained-spill-sort-rows))

(cl-spec:defproperty metadata-sort-retained-storage
    ((width (range integer 1 32)) (size (range integer 1 255)))
  (:about projected-sort-item-charge)
  (:trials (:normal 80))
  (let* ((text (make-string size :element-type 'base-char :initial-element #\x))
         (row (make-array width :initial-element +null+))
         (projection (vector 42 text))
         (pair (cons projection row))
         (presence (vector 1))
         (item (make-query-sort-item-with-metadata 1 nil pair nil presence))
         (retained (loop for object in (list (list item) item pair projection row text presence)
                         sum (sb-ext:primitive-object-size object)))
         (charge (projected-sort-item-charge item)))
    ;; Four vectors can each have eight bytes of padding slack and a
    ;; base string can have up to fifteen. No payload belongs to SQL NULL.
    (<= retained charge (+ retained 47))))

(rove:deftest metadata-sort-retained-storage-check
    (unit-check-property 'metadata-sort-retained-storage))

(cl-spec:defproperty narrow-nullable-runs-keep-sql-order
    ((width (range integer 1 256)) (stride (range integer 1 23)) (every (range integer 1 13)))
  (:about sort-query-items query-sort-partition-bounds)
  (:trials (:normal 48))
  (let ((items (loop for i downfrom 511 to 0
                     for key = (if (zerop (mod i every)) +null+ (- (mod (* stride i) width) 127))
                     collect (make-query-sort-item i nil (vector key (mod i 3))))))
    (loop for direction in '(nil t :asc-nulls-first :desc-nulls-last)
          always (loop for secondary in '(nil (((:sort-output 2) . t)))
                       for order = (cons (cons '(:sort-output 1) direction) secondary)
                       always
                       (and (query-sort-partition-bounds items (first order))
                            (equal (sort-query-items (copy-list items) order)
                                   (stable-sort (copy-list items)
                                                (lambda (a b) (select-sort-item-less-p a b order)))))))))

(rove:deftest sort-leading-integer-partitions
    (let ((key '(:sort-output 1)) (tie '(:sort-output 2)))
      (flet ((check (items order eligible)
               (rove:ok (eq eligible (not (null (query-sort-partition-bounds items (first order))))))
               (let* ((expected (stable-sort (copy-list items)
                                             (lambda (a b) (select-sort-item-less-p a b order))))
                      (actual (sort-query-items items order)))
                 (rove:ok (equal actual expected)))))
        (dolist (direction '(nil t :asc-nulls-first :desc-nulls-last))
          (let ((order (list (cons key direction) (cons tie t))))
            (dolist (size '(255 256))
              (check (loop for i below size collect (make-query-sort-item i nil (vector 0 i)))
                     order (= size 256)))
            ;; Reverse sequence order and repeat key pairs, so a stable sort
            ;; on only the visible SQL keys would give the wrong tie order.
            (dolist (origin (list most-negative-fixnum -120 (- most-positive-fixnum 255)))
              (check (loop for i downfrom 1023 to 0
                           collect (make-query-sort-item
                                    i nil (vector (+ origin (mod i 256)) (mod i 3))))
                     order t))
            (dolist (exception (list +null+ most-positive-fixnum (1+ most-positive-fixnum) 256))
              (check (loop for i below 512
                           collect (make-query-sort-item i (vector (if (= i 511) exception (mod i 7)) i) nil))
                     order (eq exception +null+)))
            (check (loop for i below 1024
                         collect (make-query-sort-item i (vector -3 (mod (* i 13) 37)) nil))
                   order t)
            (check (loop for i below 512 collect (make-query-sort-item i t (mod i 11)))
                   (list (cons key direction)) t))))))

(rove:deftest nullable-sort-buckets-merge-across-runs
    (unit-check-property 'narrow-nullable-runs-keep-sql-order :seed 3655)
  (let ((*query-temp-directory* (uiop:temporary-directory))
        (*query-temp-file-limit-bytes* nil))
    (dolist (direction '(nil t :asc-nulls-first :desc-nulls-last))
      (with-query-temp-files ()
                             (let* ((order (list (cons '(:sort-output 1 :type :int4) direction)))
                                    (buffer (make-query-sort-run-buffer :memory-limit 65536 :order order))
                                    (items (loop for i below 1024
                                                 for key = (if (zerop (mod i 11)) +null+ (mod (* i 13) 37))
                                                 collect (make-query-sort-item i nil (vector key))))
                                    (reader nil))
                               (unwind-protect
                                    (progn
                                      ;; Spill two eligible runs. Leave the last for the merge.
                                      (loop for item in items for i from 1
                                            do (offer-query-sort-run-item buffer item (projected-sort-item-charge item))
                                               (when (member i '(384 768)) (flush-query-sort-run buffer nil)))
                                      (rove:ok (= 2 (length (query-sort-run-buffer-runs buffer))))
                                      (setf reader (finish-query-sort-run-buffer buffer))
                                      (rove:ok (loop for expected in (stable-sort items
                                                                                  (lambda (a b) (select-sort-item-less-p a b order)))
                                                     for actual = (sql-iterator-next reader)
                                                     always (equalp expected actual)))
                                      (rove:ng (nth-value 1 (sql-iterator-next reader))))
                                 (when reader (close-sql-iterator reader))
                                 (close-query-sort-run-buffer buffer)))))))

(rove:deftest ordered-sort-bucket-preserves-cells-and-checks-cancel
    (let* ((result (list 10))
           (tail (list 9 8 7))
           (head (last tail)))
      (rove:ok (eq head (prepend-ordered-sort-bucket tail result)))
      (rove:ok (equal head '(7 8 9 10)))
      (rove:ok (eq (cdr tail) result)))
  (let* ((backend (make-backend))
         (*backend* backend)
         (bucket (make-list (1+ +radix-sort-chunk-positions+)))
         (boundary (nthcdr (1- +radix-sort-chunk-positions+) bucket))
         (pending (cdr boundary))
         (polls 0)
         (check (symbol-function 'check-for-interrupts)))
    (unwind-protect
         (progn
           (setf (symbol-function 'check-for-interrupts)
                 (lambda ()
                   (when (and (eq *backend* backend) (= 2 (incf polls)))
                     (setf (backend-cancel-pending backend) t))
                   (funcall check)))
           (rove:ok (signals-sqlstate-p "57014" (prepend-ordered-sort-bucket bucket nil)))
           ;; Exactly one chunk has been relinked. The old head is now its tail.
           (rove:ok (eq (nthcdr (1- +radix-sort-chunk-positions+) boundary) bucket))
           (rove:ng (cdr bucket))
           (rove:ng (cdr pending)))
      (setf (symbol-function 'check-for-interrupts) check))))

(rove:deftest hash-spill-utf8-buffer-boundary
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (multiple-value-bind (path output) (open-query-temp-output nil t)
          (let* ((prefix (make-string (1- +hash-spill-buffer-bytes+) :initial-element #\a))
                 (character (code-char #x1f642))
                 (value (vector "café" "東京" (string character) "quote: \" end")))
            (write-string prefix output)
            (write-char character output)
            (query-spill-write-record output value)
            (finish-query-temp-stream output t)
            (let ((input (open-query-temp-input path nil t)))
              (dotimes (index (length prefix)) (read-char input))
              (rove:ok (char= character (read-char input)))
              (unread-char character input)
              (rove:ok (= (length prefix) (file-position input)))
              (rove:ok (char= character (read-char input)))
              (rove:ok (= (+ (length prefix) 4) (file-position input)))
              (rove:ok (equalp value (query-spill-read-record input)))
              (rove:ok (eq +query-spill-eof+ (query-spill-read-record input)))
              (finish-query-temp-stream input t)))))))

(rove:deftest compact-hash-spill-crosses-buffer-boundaries
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (value (vector "abcé"
                         (make-string (+ +hash-spill-buffer-bytes+ 32) :initial-element #\x)
                         (vector 42 -7))))
      (dolist (room '(1 2 3 7))
        (with-query-temp-files
          (multiple-value-bind (path output) (open-query-temp-output nil t)
            (let* ((prefix (- +hash-spill-buffer-bytes+ room))
                   (scratch (make-query-sort-spill-buffer))
                   (size (encode-query-sort-spill-item value scratch)))
              (write-string (make-string prefix :initial-element #\a) output)
              (query-spill-write-record output value)
              (let ((state (hash-spill-state output)))
                (hash-spill-write-octet output state +hash-spill-compact-tag+)
                (hash-spill-write-bytes output state scratch 0 (1- size)))
              (finish-query-temp-stream output t)
              (let ((input (open-query-temp-input path nil t)))
                (dotimes (index prefix) (read-char input))
                (rove:ok (equalp value (query-spill-read-record input)))
                (rove:ok (= (+ prefix 1 size) (file-position input)))
                (file-position input prefix)
                (rove:ok (equalp value (query-spill-read-record input)))
                (rove:ok (rove:signals (query-spill-read-record input) 'error))
                (finish-query-temp-stream input t))))))))

(rove:deftest compact-fetch-text-slots-own-validated-octets
    (let* ((buffer (make-query-sort-spill-buffer))
           (row (vector "a猫🙂" "é" (vector "nested") "" +null+))
           (end (encode-query-sort-spill-item row buffer))
           (decoded (decode-query-sort-spill-item buffer end #*10111)))
      (rove:ok (equalp row (decode-query-sort-spill-item buffer end)))
      (fill buffer 0)
      (rove:ok (equalp (aref decoded 0) (string->bytes "a猫🙂")))
      (rove:ok (string= (aref decoded 1) "é"))
      (rove:ok (string= (aref (aref decoded 2) 0) "nested"))
      (rove:ok (and (typep (aref decoded 3) '(simple-array (unsigned-byte 8) (0)))
                    (eq (aref decoded 4) +null+)))
      (let ((end (encode-query-sort-spill-item #("é") buffer)))
        ;; Compact vector tag and length, then string tag and length.
        (setf (aref buffer 8) #xff)
        (rove:ok (rove:signals (decode-query-sort-spill-item buffer end #*1) 'error)))))

(rove:deftest sort-spill-compact-bytea-and-bigint
    (let* ((buffer (make-query-sort-spill-buffer))
           (bytes (make-array 4 :element-type '(unsigned-byte 8) :fill-pointer 3
                                :initial-contents '(0 255 128 17)))
           (row (vector +null+ bytes #x7fffffffffffffff (- #x8000000000000000)))
           (end (encode-query-sort-spill-item row buffer)))
      (rove:ok end)
      (let ((decoded (decode-query-sort-spill-item buffer end)))
        (rove:ok (equalp row decoded))
        (rove:ok (typep (aref decoded 1) '(simple-array (unsigned-byte 8) (3))))
        (setf (aref bytes 0) 42)
        (rove:ok (zerop (aref (aref decoded 1) 0))))
      (rove:ok (rove:signals (decode-query-sort-spill-item buffer (1- end)) 'error))
      (let ((short-header (make-array 4 :element-type '(unsigned-byte 8)
                                        :initial-contents '(0 4 8 0))))
        (rove:ok (handler-case (progn (decode-query-sort-spill-item short-header 4) nil)
                   (simple-error (condition)
                     (string= "Truncated sort spill item" (princ-to-string condition))))))
      (let ((corrupt (make-array 5 :element-type '(unsigned-byte 8)
                                   :initial-contents '(0 5 6 255 255))))
        (rove:ok (handler-case (progn (decode-query-sort-spill-item corrupt 5) nil)
                   (simple-error (condition)
                     (string= "Truncated spill vector" (princ-to-string condition))))))
      (let* ((capacity (- +query-sort-spill-buffer-size+ 5))
             (maximal (make-array capacity :element-type '(unsigned-byte 8) :initial-element 255))
             (large (make-array (1+ capacity) :element-type '(unsigned-byte 8))))
        (rove:ok (= +query-sort-spill-buffer-size+ (encode-query-sort-spill-item maximal buffer)))
        (rove:ok (equalp maximal (decode-query-sort-spill-item buffer +query-sort-spill-buffer-size+)))
        (rove:ok (null (encode-query-sort-spill-item large buffer))))))

(rove:deftest sort-spill-compact-string-encoding
    (let ((buffer (make-query-sort-spill-buffer))
          (ascii (make-array 5 :element-type 'base-char :initial-contents "abcde"
                               :fill-pointer 3)))
      (dolist (entry (list (cons ascii #(0 8 5 0 3 97 98 99))
                           (cons "abcé" #(0 10 5 0 5 97 98 99 195 169))))
        (let* ((value (car entry))
               (expected (cdr entry))
               (end (encode-query-sort-spill-item value buffer)))
          (rove:ok (= (length expected) end))
          (rove:ok (equalp expected (subseq buffer 0 end)))
          (rove:ok (string= value (decode-query-sort-spill-item buffer end)))))))

(rove:deftest compact-sort-reuses-only-the-envelope
    (let* ((buffer (make-query-sort-spill-buffer))
           (row (vector (copy-seq "one")))
           (item (make-query-sort-item 1 nil row))
           (end (encode-query-sort-spill-item (make-query-sort-item 2 nil #("two")) buffer 0))
           (decoded (decode-query-sort-spill-item buffer end nil 0 nil nil item 0)))
      (rove:ok (eq decoded item))
      (rove:ok (not (eq row (query-sort-item-row decoded))))
      (rove:ok (equalp (query-sort-item-row decoded) #("two")))
      (rove:ok (equalp row #("one")))))

(rove:deftest compact-sort-reuses-only-consumed-payloads
    (let ((buffer (make-array 512 :element-type '(unsigned-byte 8))))
      (flet ((read-item (text octet &optional reuse corrupt-p)
               (let* ((bytes (make-array 2 :element-type '(unsigned-byte 8)
                                           :initial-element octet))
                      (value (vector 1 nil (vector text bytes)))
                      (end (+ 7 (encode-query-sort-spill-item value buffer 7))))
                 (when corrupt-p
                   (setf (aref buffer (position #xc3 buffer :start 7 :end end)) #xc0))
                 (decode-query-sort-spill-item buffer end nil 7 nil nil reuse)))
             (field (item index)
               (aref (aref item 2) index)))
        (let* ((retained (read-item "ab" 13))
               (consumed (read-item "ab" 13))
               (text (field consumed 0))
               (bytes (field consumed 1)))
          (rove:ok (eq consumed (read-item "cd" 29 consumed)))
          (rove:ok (eq text (field consumed 0)))
          (rove:ok (eq bytes (field consumed 1)))
          (rove:ok (equalp (aref consumed 2) #("cd" #(29 29))))
          (rove:ok (equalp (aref retained 2) #("ab" #(13 13))))
          (read-item "é猫" 31 consumed)
          (let ((wide (field consumed 0)))
            (rove:ok (not (eq wide text)))
            (read-item "月界" 37 consumed)
            (rove:ok (eq wide (field consumed 0)))
            (rove:ok (equal wide "月界"))
            (rove:ok (rove:signals (read-item "é猫" 31 consumed t) 'error)
                     "reusing a wide string still rejects malformed UTF-8")
            (read-item "ef" 41 consumed)
            (rove:ok (typep (field consumed 0) 'simple-base-string))
            (rove:ok (eq bytes (field consumed 1)))
            (rove:ok (equalp bytes #(41 41))))))))

(rove:deftest sort-run-blocks-preserve-records-and-quota
    (let* ((*query-temp-file-limit-bytes* nil)
           (*query-temp-directory* (uiop:temporary-directory))
           (*statement-resource-usage* (make-statement-resource-usage))
           (buffer (make-query-sort-spill-buffer 128))
           (items (loop for index below 20
                        for value = (case index
                                      (5 (make-string 90 :initial-element #\x))
                                      (9 1.5d0)
                                      (13 (make-string 200 :initial-element #\y))
                                      (otherwise "é"))
                        collect (make-query-sort-item index nil (vector index value)))))
      (with-query-temp-files
        (flet ((write-run () (write-query-sort-run (reverse items) nil buffer)))
          ;; Compare with the ordinary record writer across short tails,
          ;; a text fallback, an oversized row and the final partial block.
          (let* ((file (with-query-temp-output (path stream t nil)
                         (dolist (item items)
                           (write-query-sort-spill-item stream path buffer item))
                         path))
                 (reference (read-bounded-regular-file file 4096))
                 (bytes (length reference)))
            (setf (query-temp-quota-limit *query-temp-quota*) (* 2 bytes))
            (let ((run (write-run)))
              (rove:ok (equalp reference (read-bounded-regular-file run 4096)))
              (rove:ok (= (* 2 bytes) (query-temp-quota-used-bytes *query-temp-quota*)
                          (statement-resource-usage-spill-written-bytes *statement-resource-usage*)))
              (delete-query-temp-file run))
            (decf (query-temp-quota-limit *query-temp-quota*))
            (rove:ok (signals-sqlstate-p "53400" (write-run)))
            (rove:ok (= bytes (query-temp-quota-used-bytes *query-temp-quota*))))))))

(rove:deftest sort-spill-compact-frame-at-offset
    (let* ((item (make-query-sort-item 12 nil #("é" ":" -2147483648 2147483647)))
           (reference (make-query-sort-spill-buffer))
           (length (encode-query-sort-spill-item item reference))
           (start 7)
           (end (+ start length))
           (arena (make-array (+ end 5) :element-type '(unsigned-byte 8)
                                        :initial-element 201)))
      (rove:ok (null (encode-query-sort-spill-item item arena start (1- end))))
      (rove:ok (= length (encode-query-sort-spill-item item arena start end)))
      (rove:ok (equalp (subseq reference 0 length) (subseq arena start end)))
      (rove:ok (equalp item (decode-query-sort-spill-item arena end nil start)))
      (rove:ok (every (lambda (octet) (= octet 201)) (subseq arena 0 start)))
      (rove:ok (every (lambda (octet) (= octet 201)) (subseq arena end)))
      (rove:ok (rove:signals (decode-query-sort-spill-item arena (1- end) nil start) 'error))))

(rove:deftest compact-frame-reserves-the-text-marker
    (let* ((limit +query-compact-spill-max-frame-size+)
           (buffer (make-query-sort-spill-buffer (+ limit 2)))
           ;; Two header bytes, a string tag and a two-byte field length.
           (value (make-string (- limit 5) :initial-element #\a)))
      (rove:ok (= limit (encode-query-sort-spill-item value buffer 1)))
      (rove:ok (= #xfe (aref buffer 1)))
      (rove:ok (= #xff (aref buffer 2)))
      (rove:ok (string= value (decode-query-sort-spill-item buffer (1+ limit) nil 1)))
      (rove:ok (null (encode-query-sort-spill-item (concatenate 'string value "b") buffer 1)))))

(rove:deftest compact-sort-growth-reuses-the-run-builder-workspace
    (let* ((budget (* 8 +query-sort-spill-buffer-size+))
           (buffer (make-query-sort-run-buffer :memory-limit budget))
           (run (make-compact-sort-run))
           (first (make-query-sort-item 1 nil (vector (make-string 3000 :initial-element #\x))))
           (second (make-query-sort-item 2 nil (vector (make-string 2500 :initial-element #\y)))))
      (unwind-protect
           (progn
             (rove:ok (eq :accepted (stage-compact-sort-run-item buffer run first 1 1 budget)))
             (let ((scratch (query-sort-run-buffer-spill-buffer buffer))
                   (frames (compact-sort-run-frames run)))
               (rove:ok scratch)
               (rove:ok (eq :accepted (stage-compact-sort-run-item buffer run second 2 2 budget)))
               (rove:ok (not (eq frames (compact-sort-run-frames run))))
               (rove:ok (eq scratch (query-sort-run-buffer-spill-buffer buffer)))
               (rove:ok (equalp first (read-compact-sort-run-item run 0)))
               (rove:ok (equalp second (read-compact-sort-run-item run 1))))
             (setf (query-sort-run-buffer-compact-run buffer) run)
             (multiple-value-bind (reader method) (finish-query-sort-run-buffer buffer)
               (unwind-protect
                    (progn
                      (rove:ok (eq :in-memory method))
                      (rove:ok (null (query-sort-run-buffer-spill-buffer buffer))))
                 (close-sql-iterator reader))))
        (close-query-sort-run-buffer buffer))))

(rove:deftest sort-spill-compact-array-and-inet
    (let* ((buffer (make-query-sort-spill-buffer))
           (array (make-sql-array :element-type-id :inet :dimensions '(1 3) :lower-bounds '(-2 0)
                                  :elements (vector (sql-cast-value "10.0.0.1/8" :text :inet -1) +null+
                                                    (sql-cast-value "2001:db8::1/64" :text :inet -1))))
           (end (encode-query-sort-spill-item array buffer)))
      (rove:ok end)
      (let ((decoded (decode-query-sort-spill-item buffer end)))
        (fill buffer 0)
        (rove:ok (equalp array decoded))
        (rove:ok (equal '(-2 0) (sql-array-lower-bounds decoded))))
      (let ((end (encode-query-sort-spill-item array buffer)))
        (rove:ok (rove:signals (decode-query-sort-spill-item buffer (1- end)) 'error)))))

(rove:deftest address-hash-keys-survive-compact-and-general-replay
    (let* ((buffer (make-query-sort-spill-buffer))
           (uuid (sql-uuid-input "00112233-4455-6677-8899-aabbccddeeff"))
           (inet (sql-cast-value "::ffff:192.0.2.129/120" :text :inet -1))
           (end (encode-query-sort-spill-item (vector inet uuid) buffer)))
      (rove:ok end)
      (rove:ok (rove:signals (decode-query-sort-spill-item buffer (1- end)) 'error))
      (rove:ok (rove:signals (make-query-spill-inet (sql-inet-parts inet) 129) 'error))
      (let ((decoded (decode-query-sort-spill-item buffer end)))
        (fill buffer 0)
        (rove:ok (hash-join-keys-equal-p (vector inet uuid) decoded #(0 1) #(0 1) #(:inet :uuid)))
        (rove:ok (= (hash-join-row-hash (vector inet uuid) #(0 1) #(:inet :uuid))
                    (hash-join-row-hash decoded #(0 1) #(:inet :uuid)))))
      (let* ((encoded (with-output-to-string (stream)
                        (query-spill-write-value stream (cons uuid inet))))
             (*read-eval* nil)
             (*readtable* *query-spill-readtable*)
             (decoded (query-spill-decode (read-from-string encoded))))
        (rove:ok (zerop (sql-uuid-compare uuid (car decoded))))
        (rove:ok (zerop (compare-sql-inet inet (cdr decoded))))
        (rove:ok (= (analyze-statistics-value-hash inet)
                    (analyze-statistics-value-hash (cdr decoded)))))))

(rove:deftest singleton-address-hash-spill-records
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (padding (- +hash-spill-buffer-bytes+ 4))
          (cases (list (list (sql-cast-value "192.0.2.129/0" :text :inet -1) +hash-spill-inet4-tag+ 10)
                       (list (sql-cast-value "::ffff:192.0.2.129/120" :text :inet -1) +hash-spill-inet6-tag+ 22)
                       (list (sql-uuid-input "00112233-4455-6677-8899-aabbccddeeff") +hash-spill-uuid-tag+ 21))))
      (with-query-temp-files
        (multiple-value-bind (path output) (open-query-temp-output nil t)
          (write-string (make-string padding :initial-element #\a) output)
          (dolist (entry cases)
            (query-spill-write-record output (list (vector (first entry)) nil (vector #x89abcdef))))
          ;; Supply the complete UUID and omit its source identity.
          (let ((state (hash-spill-state output)))
            (hash-spill-write-octet output state +hash-spill-uuid-tag+)
            (hash-spill-write-bytes output state (sql-uuid-bytes (first (third cases))) 0 +sql-uuid-size+))
          (finish-query-temp-stream output t)
          (let ((input (open-query-temp-input path nil t)))
            (file-position input padding)
            (dolist (entry cases)
              (destructuring-bind (key tag bytes) entry
                (let ((start (file-position input)))
                  (rove:ok (= (char-code (read-char input)) tag))
                  (file-position input start)
                  (destructuring-bind (row origins source) (query-spill-read-record input)
                    (rove:ok (zerop (compare-3way key (aref row 0))))
                    (rove:ok (null origins))
                    (rove:ok (equalp source #(#x89abcdef))))
                  (rove:ok (= (- (file-position input) start) bytes)))))
            (rove:ok (rove:signals (query-spill-read-record input) 'error))
            (finish-query-temp-stream input t))))))

(rove:deftest singleton-inet-hash-spill-accepts-adjustable-addresses
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (address (make-array 4 :element-type '(unsigned-byte 8) :adjustable t
                                  :initial-contents '(192 0 2 129)))
           (key (pg.sql-types::make-sql-inet :address address :prefix 24)))
      (with-query-temp-files
        (multiple-value-bind (path output) (open-query-temp-output nil t)
          (query-spill-write-record output (list (vector key) nil (vector #x89abcdef)))
          (finish-query-temp-stream output t)
          (let ((input (open-query-temp-input path nil t)))
            (rove:ok (= (char-code (read-char input)) +hash-spill-compact-tag+))
            (file-position input 0)
            (destructuring-bind (row origins source) (query-spill-read-record input)
              (rove:ok (zerop (compare-sql-inet key (aref row 0))))
              (rove:ok (null origins))
              (rove:ok (equalp source #(#x89abcdef))))
            (rove:ok (eq (query-spill-read-record input) +query-spill-eof+))
            (finish-query-temp-stream input t))))))

(rove:deftest detached-index-tid-stream-reads-compact-chunks-and-stops
    (let* ((directory (merge-pathnames
                       (format nil "pg-tid-spool-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (first (make-array 12 :element-type '(unsigned-byte 8)))
           (last (make-array 6 :element-type '(unsigned-byte 8)))
           (seen nil))
      (ensure-directories-exist directory)
      (unwind-protect
           (with-query-temp-files
             (let ((spool (make-compact-query-row-spool 1)))
               (unwind-protect
                    (progn
                      (page-set-u32 first 0 42)
                      (page-set-u16 first 4 5)
                      (page-set-u32 first 6 65536)
                      (page-set-u16 first 10 7)
                      (page-set-u32 last 0 65536)
                      (page-set-u16 last 4 8)
                      (query-row-spool-append spool first)
                      (query-row-spool-append spool last)
                      (query-row-spool-seal spool)
                      (rove:ok (probe-file (query-row-spool-pathname spool)))
                      (let ((scan (make-select-index-scan :spool spool)))
                        (rove:ok (eq :stop
                                     (stream-select-index-cursor
                                      scan (lambda (tid)
                                             (push tid seen)
                                             (when (= (length seen) 2) :stop)))))
                        (rove:ok (equal (nreverse seen) '((42 . 5) (65536 . 7))))
                        (setf seen nil)
                        (stream-select-index-cursor scan (lambda (tid) (push tid seen)))
                        (rove:ok (equal (nreverse seen) '((42 . 5) (65536 . 7) (65536 . 8))))))
                 (close-query-row-spool spool))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest detached-index-tid-runs-preserve-order-across-raw-fallback
    (dolist (placement '(:ordered :shuffle-first :shuffle-last))
      (dolist (step '(1 -1))
        (let* ((expected
                 (loop for index below 380
                       for shuffled-p = (case placement
                                          (:shuffle-first (< index 256))
                                          (:shuffle-last (>= index 124)))
                       collect (cons (if shuffled-p (+ 3 (mod index 3)) 2)
                                     (1+ index))))
               (entries (loop for tid in expected
                              for index from 0
                              collect (list (encode-index-key (list index) '(:int4))
                                            (car tid) (cdr tid))))
               (page (btree-page-build entries nil))
               (n (length entries))
               (frame (make-btree-scan-frame :level 0 :page page
                                             :next (if (plusp step) 1 n)
                                             :end (if (plusp step) n 1)))
               (cursor (make-btree-scan-cursor :step step :stack (list frame)))
               (scan (make-select-index-scan))
               (ordered (if (plusp step) expected (reverse expected)))
               (replayed nil)
               (formats nil))
          (with-query-temp-files
            (let ((spool (make-compact-query-row-spool (* 64 1024))))
              (unwind-protect
                   (progn
                     (spool-select-index-tids cursor spool)
                     (query-row-spool-seal spool)
                     (setf (select-index-scan-spool scan) spool)
                     (map-query-row-spool
                      spool (lambda (chunk index)
                              (declare (ignore index))
                              (push (if (oddp (length chunk)) :runs :raw) formats)
                              nil))
                     (rove:ok (equal (nreverse formats)
                                     (cond ((minusp step) '(:raw :raw))
                                           ((eq placement :ordered) '(:runs :runs))
                                           ((eq placement :shuffle-last) '(:runs :raw))
                                           (t '(:raw :raw)))))
                     (stream-select-index-cursor
                      scan (lambda (tid) (push tid replayed) nil))
                     (rove:ok (equal ordered (nreverse replayed)))
                     (let ((visited 0))
                       (rove:ok
                        (eq :stop
                            (stream-select-index-cursor
                             scan (lambda (tid)
                                    (declare (ignore tid))
                                    (when (= (incf visited) 257) :stop)))))
                       (rove:ok (= visited 257))))
                (close-query-row-spool spool))))))))

(rove:deftest detached-index-tid-run-reader-rejects-invalid-extents
    (let ((reader (make-select-index-tid-chunk-reader))
          (chunk (make-array 9 :element-type '(unsigned-byte 8) :initial-element 0)))
      (flet ((invalid-p (thunk)
               (signals-sqlstate-p "XX001" (funcall thunk))))
        (rove:ok (invalid-p (lambda () (reset-select-index-tid-chunk-reader reader chunk))))
        (setf (aref chunk 0) +select-index-tid-run-marker+)
        (dolist (extent '((0 1) (1 0) (65535 2) (1 257)))
          (page-set-u16 chunk 5 (first extent))
          (page-set-u16 chunk 7 (second extent))
          (reset-select-index-tid-chunk-reader reader chunk)
          (rove:ok (invalid-p (lambda () (next-select-index-chunk-tid reader)))))
        (let ((oversized (make-array 17 :element-type '(unsigned-byte 8) :initial-element 0)))
          (setf (aref oversized 0) +select-index-tid-run-marker+)
          (page-set-u16 oversized 5 1)
          (page-set-u16 oversized 7 +select-index-tid-chunk-size+)
          (page-set-u16 oversized 13 1)
          (page-set-u16 oversized 15 1)
          (reset-select-index-tid-chunk-reader reader oversized)
          (dotimes (index +select-index-tid-chunk-size+)
            (multiple-value-bind (block offset) (next-select-index-chunk-tid reader)
              (rove:ok (and (eql block 0) (eql offset (1+ index))))))
          (rove:ok (invalid-p (lambda () (next-select-index-chunk-tid reader)))))
        (page-set-u16 chunk 5 #xffff)
        (page-set-u16 chunk 7 1)
        (page-set-u32 chunk 1 #xffffffff)
        (reset-select-index-tid-chunk-reader reader chunk)
        (rove:ok (equal '(#xffffffff #xffff)
                        (multiple-value-list (next-select-index-chunk-tid reader))))
        (rove:ok (null (next-select-index-chunk-tid reader))))))

(rove:deftest materialized-routine-set-transfers-owned-memory-rows
    (let* ((first (copy-seq "first"))
           (second (copy-seq "second"))
           (reader (materialize-routine-set
                    (lambda (receive)
                      (funcall receive first)
                      (funcall receive +null+)
                      (funcall receive second)))))
      (unwind-protect
           (progn
             (rove:ok (equal (multiple-value-list (sql-iterator-next reader)) (list first t)))
             (rove:ok (equal (multiple-value-list (sql-iterator-next reader)) (list +null+ t)))
             (multiple-value-bind (value present) (sql-iterator-next reader)
               (rove:ok (and present (eq value second))))
             (rove:ok (not (nth-value 1 (sql-iterator-next reader)))))
        (close-sql-iterator reader))))

(rove:deftest singleton-routine-result-uses-the-same-memory-budget-as-the-spool
    (let* ((*backend* nil)
           (*query-temp-directory* (uiop:temporary-directory))
           (fields '(("payload" :varchar)))
           (charge (compact-query-row-charge (vector "東京") nil)))
      (dolist (budget (list (1- charge) charge))
        (let ((*query-work-memory-bytes* budget)
              (*statement-resource-usage* (make-statement-resource-usage)))
          (with-query-temp-files
            (let* ((borrowed (vector (copy-seq "東京")))
                   (reader (materialize-routine-set
                            (lambda (emit)
                              (funcall emit borrowed t)
                              (setf (char (aref borrowed 0) 0) #\x))
                            :record-fields fields)))
              (unwind-protect
                   (multiple-value-bind (row present-p) (sql-iterator-next reader)
                     (rove:ok present-p)
                     (rove:ok (eq fields (sql-record-fields row)))
                     (rove:ok (equalp #("東京") (sql-record-values row)))
                     (rove:ok (not (nth-value 1 (sql-iterator-next reader))))
                     (rove:ok (eql (< budget charge)
                                   (plusp (statement-resource-usage-spill-read-bytes
                                           *statement-resource-usage*)))))
                (close-sql-iterator reader))))))
      (let ((reader (materialize-routine-set (lambda (emit) (funcall emit nil)))))
        (unwind-protect
             (progn
               (rove:ok (equal '(nil t) (multiple-value-list (sql-iterator-next reader))))
               (rove:ok (not (nth-value 1 (sql-iterator-next reader)))))
          (close-sql-iterator reader)))
      (rove:ok (rove:signals
                (materialize-routine-set
                 (lambda (emit)
                   (funcall emit 1)
                   (ereport "22012" "division by zero")))
                'pg-error))))

(rove:deftest materialized-routine-set-replays-fixed-record-fields
    (let ((*backend* nil)
          (*query-temp-directory* (uiop:temporary-directory))
          (fields '(("id" :int4) ("payload" :varchar 131))))
      (dolist (budget '(1 4096))
        (let ((*query-work-memory-bytes* budget)
              (*statement-resource-usage* (make-statement-resource-usage)))
          (with-query-temp-files
            (let ((reader (materialize-routine-set
                           (lambda (receive)
                             (dotimes (id 2)
                               (funcall receive
                                        (make-sql-record :fields fields
                                                         :values (vector id (copy-seq "東京"))))))
                           :record-fields fields)))
              (unwind-protect
                   (progn
                     (let ((rows (loop repeat 2 collect
                                                (multiple-value-bind (row present-p) (sql-iterator-next reader)
                                                  (rove:ok present-p)
                                                  row))))
                       (loop for row in rows for id from 0
                             do (rove:ok (eq fields (sql-record-fields row)))
                                (rove:ok (equalp (sql-record-values row) (vector id "東京"))))
                       (setf (char (aref (sql-record-values (first rows)) 1) 0) #\x)
                       (rove:ok (string= "東京" (aref (sql-record-values (second rows)) 1))))
                     (rove:ok (not (nth-value 1 (sql-iterator-next reader))))
                     (rove:ok (eql (= budget 1)
                                   (plusp (statement-resource-usage-spill-read-bytes
                                           *statement-resource-usage*)))))
                (close-sql-iterator reader))))))))

(rove:deftest materialized-routine-set-detaches-borrowed-fixed-rows
    (let* ((*backend* nil)
           (*query-temp-directory* (uiop:temporary-directory))
           (fields '(("id" :int4) ("payload" :varchar 2)))
           (payload (copy-seq "東京"))
           (scratch (vector 0 payload))
           (one-row-budget (compact-query-row-charge scratch nil)))
      (dolist (budget (list 1 one-row-budget 4096))
        (let ((*query-work-memory-bytes* budget)
              (*statement-resource-usage* (make-statement-resource-usage)))
          (with-query-temp-files
            (let ((reader (materialize-routine-set
                           (lambda (receive)
                             (dotimes (id 3)
                               (setf (svref scratch 0) id
                                     (char payload 0) (char "東京市" id))
                               (funcall receive scratch t))
                             (setf (svref scratch 0) -1 (char payload 0) #\x))
                           :record-fields fields)))
              (unwind-protect
                   (progn
                     (loop for id from 0
                           for expected in '("東京" "京京" "市京")
                           do (multiple-value-bind (row present-p) (sql-iterator-next reader)
                                (rove:ok present-p)
                                (rove:ok (eq fields (sql-record-fields row)))
                                (rove:ok (equalp (sql-record-values row) (vector id expected)))))
                     (rove:ok (not (nth-value 1 (sql-iterator-next reader))))
                     (rove:ok (eql (< budget (* 3 one-row-budget))
                                   (plusp (statement-resource-usage-spill-read-bytes
                                           *statement-resource-usage*)))))
                (close-sql-iterator reader))))))))

(rove:deftest materialized-routine-set-can-replay-owned-record-vectors
    (let ((*backend* nil)
          (*query-temp-directory* (uiop:temporary-directory))
          (fields '(("name" :text))))
      (dolist (budget '(1 4096))
        (let ((*query-work-memory-bytes* budget))
          (with-query-temp-files
            (let* ((payload (copy-seq "row1"))
                   (scratch (vector payload))
                   (reader (materialize-routine-set
                            (lambda (receive)
                              (funcall receive scratch t)
                              (setf (char payload 3) #\2)
                              (funcall receive scratch t)
                              (setf (char payload 3) #\3))
                            :record-fields fields :record-values-only-p t)))
              (unwind-protect
                   (let ((first (sql-iterator-next reader))
                         (second (sql-iterator-next reader)))
                     (rove:ok (equalp first #("row1")))
                     (rove:ok (equalp second #("row2")))
                     (setf (char (svref first 0) 0) #\x)
                     (rove:ok (equalp second #("row2")))
                     (rove:ok (not (nth-value 1 (sql-iterator-next reader)))))
                (close-sql-iterator reader))))))))

(rove:deftest compact-query-row-spool-mixes-frame-formats
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*statement-resource-usage* (make-statement-resource-usage)))
      (with-query-temp-files
        (let* ((spool (make-compact-query-row-spool 1))
               (bytes (make-array 3 :element-type '(unsigned-byte 8)
                                    :initial-contents '(0 128 255)))
               (rows (append (list (vector (make-string 127 :initial-element #\x))
                                   (vector bytes #x7fffffffffffffff))
                             ;; Split a header and a payload before the textual fallback.
                             (loop for index below 850 collect (vector index))
                             (list (vector (make-string +query-sort-spill-buffer-size+
                                                        :initial-element #\東))
                                   (vector "東京" +null+))))
               (store nil))
          (unwind-protect
               (progn
                 (dolist (row rows) (query-row-spool-append spool row))
                 (rove:ok (query-row-spool-pathname spool))
                 (query-row-spool-seal spool)
                 (setf store (adopt-sealed-query-row-spool spool))
                 (let ((reader (make-query-replay-reader store)))
                   (dolist (row rows)
                     (multiple-value-bind (decoded present) (sql-iterator-next reader)
                       (rove:ok (and present (equalp row decoded)))
                       (when (eq row (first rows))
                         (rove:ok (typep (svref decoded 0) 'simple-base-string)))))
                   (rove:ok (not (nth-value 1 (sql-iterator-next reader))))
                   (with-open-file (stream (query-row-spool-pathname spool)
                                           :element-type '(unsigned-byte 8))
                     (rove:ok (= (file-length stream)
                                 (statement-resource-usage-spill-read-bytes *statement-resource-usage*))))))
            (if store (close-query-replay-store store) (close-query-row-spool spool)))
          (rove:ok (not (probe-file (query-row-spool-pathname spool))))))))

(rove:deftest compact-replay-rejects-truncation-between-frames
    (let ((*backend* nil)
          (*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (let ((spool (make-compact-query-row-spool 1))
              (first #(17))
              (store nil))
          (unwind-protect
               (progn
                 (query-row-spool-append spool first)
                 (query-row-spool-append spool #(18))
                 (query-row-spool-seal spool)
                 (setf store (adopt-sealed-query-row-spool spool))
                 (sb-posix:truncate
                  (namestring (query-row-spool-pathname spool))
                  (encode-query-sort-spill-item first (make-query-sort-spill-buffer)))
                 (dolist (bookmark-p '(nil t))
                   (let ((reader (make-query-replay-reader store :bookmark-p bookmark-p)))
                     (unwind-protect
                          (progn
                            (rove:ok (equalp (sql-iterator-next reader) first))
                            (handler-case
                                (progn (sql-iterator-next reader) (rove:ok nil))
                              (pg-error (error)
                                (rove:ok (string= "XX001" (pg-error-sqlstate error))))))
                       (close-sql-iterator reader)))))
            (if store (close-query-replay-store store) (close-query-row-spool spool)))
          (rove:ok (not (probe-file (query-row-spool-pathname spool))))))))

(rove:deftest sealed-replay-borrow-keeps-default-ownership
    (let* ((spool (make-compact-query-row-spool 4096))
           (row (vector (copy-seq "mutable")))
           (store nil))
      (unwind-protect
           (progn
             (query-row-spool-append spool row)
             (query-row-spool-seal spool)
             (setf store (adopt-sealed-query-row-spool spool))
             (let* ((borrowed (sql-iterator-next (make-query-replay-reader store :borrow-memory-p t)))
                    (owned (sql-iterator-next (make-query-replay-reader store))))
               (rove:ok (eq borrowed row))
               (rove:ok (and (equalp owned row) (not (eq owned row))))
               (setf (char (aref owned 0) 0) #\M)
               (rove:ok (string= (aref borrowed 0) "mutable"))))
        (when store (close-query-replay-store store))))
  (let ((store (make-query-replay-store nil)))
    (unwind-protect
         (rove:ok (rove:signals (make-query-replay-reader store :borrow-memory-p t) 'error))
      (close-query-replay-store store))))

(rove:deftest compact-spill-preserves-wire-text-and-bytea-types
    (let* ((*backend* nil)
           (*query-temp-directory* (uiop:temporary-directory))
           (text (make-string 65 :initial-element #\月))
           (bytes (sb-ext:string-to-octets text :external-format :utf-8))
           (row (vector bytes bytes)))
      (let* ((ascii (sb-ext:string-to-octets "a" :external-format :utf-8))
             (decoded (bytes->string ascii :compact-ascii-p t)))
        (rove:ok (= (query-spill-value-size (vector ascii) #*1)
                    (query-spill-value-size (vector decoded)))))
      (dolist (buffer-size '(16 1024))
        (with-query-temp-files
          (let ((spool (make-compact-query-row-spool 1))
                (store nil))
            (unwind-protect
                 (progn
                   (setf (query-row-spool-wire-text-slots spool) #*10
                         (query-row-spool-compact-output-buffer spool)
                         (make-array buffer-size :element-type '(unsigned-byte 8)))
                   (query-row-spool-append spool row)
                   (query-row-spool-seal spool)
                   (setf store (adopt-sealed-query-row-spool spool))
                   (let ((sql-reader (make-query-replay-reader store))
                         (wire-reader (make-query-replay-reader store :wire-text-slots #*10)))
                     (rove:ok (equalp (sql-iterator-next sql-reader) (vector text bytes)))
                     (let ((wire-row (sql-iterator-next wire-reader)))
                       (if (= buffer-size 16)
                           (rove:ok (equalp wire-row (vector text bytes)))
                           (progn
                             (rove:ok (equalp wire-row row))
                             (rove:ok (array-displacement (svref wire-row 0))))))))
              (if store
                  (close-query-replay-store store)
                  (close-query-row-spool spool))))))))

(rove:deftest compact-row-spool-charges-base-strings-by-storage-width
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (let ((ascii (make-compact-query-row-spool (* 192 1024)))
              (unicode (make-compact-query-row-spool (* 192 1024))))
          (unwind-protect
               (progn
                 (dotimes (index 512)
                   (query-row-spool-append ascii
                                           (vector (make-string 127 :element-type 'base-char :initial-element #\x) index))
                   (query-row-spool-append unicode
                                           (vector (make-string 127 :element-type 'character :initial-element #\猫) index)))
                 (rove:ok (null (query-row-spool-pathname ascii)))
                 (rove:ok (query-row-spool-pathname unicode))
                 (let ((expected (loop for index below 512 collect index)))
                   (dolist (spool (list ascii unicode))
                     (query-row-spool-seal spool)
                     (let ((indices nil))
                       (map-query-row-spool spool
                                            (lambda (row index)
                                              (declare (ignore index))
                                              (push (aref row 1) indices)))
                       (rove:ok (equal expected (nreverse indices)))))))
            (close-query-row-spool ascii)
            (close-query-row-spool unicode))))))

(rove:deftest scalar-fetch-reserves-space-for-concurrent-vectors
    (let ((*backend* nil)
          (*query-work-memory-bytes* (* 64 1024))
          (one '(:direction :forward :count 1)))
      (rove:ok (eql 512 (in-memory-scalar-fetch-count '(:direction :forward :count 512)
                                                      '((:type :int8)))))
      (rove:ok (eql 1 (in-memory-scalar-fetch-count
                       one (list (list :type :varchar :typmod (sql-varchar-typmod 16310))))))
      (rove:ok (null (in-memory-scalar-fetch-count
                      one (list (list :type :varchar :typmod (sql-varchar-typmod 16320))))))))

(rove:deftest wire-text-span-encodes-complete-data-rows
    (let ((targets (list (list :type :varchar)))
          (*select-result-formats* #(1))
          (offset 5))
      (dolist (text '("" "ASCII" "éñ" "猫雨" "🙂🙃" "aé猫🙂"))
        (let* ((value (string->bytes text))
               (source (string->bytes (concatenate 'string "prefix" text "suffix")))
               (expected (make-array (+ offset 11 (length value))
                                     :element-type '(unsigned-byte 8)))
               (frame (copy-seq expected))
               (short (make-array (1- (length frame)) :element-type '(unsigned-byte 8)
                                                      :initial-element 67)))
          (rove:ok (= (length frame)
                      (encode-small-select-data-row (vector value) targets expected offset)
                      (copy-validated-utf8-span
                       source 6 (+ 6 (length value))
                       (lambda (octets begin end)
                         (encode-select-data-row-span octets begin end frame offset)))))
          (rove:ok (equalp expected frame))
          (rove:ok (null (encode-select-data-row-span source 6 (+ 6 (length value))
                                                      short offset)))
          (rove:ok (every (lambda (octet) (= octet 67)) short))))
      (let ((bad (make-array 3 :element-type '(unsigned-byte 8)
                               :initial-contents '(#xed #xa0 #x80))))
        (rove:ok (null (copy-validated-utf8-span
                        bad 0 3 (lambda (&rest ignored)
                                  (declare (ignore ignored))
                                  (error "Malformed UTF-8 reached the wire writer"))))))))

(rove:deftest compact-spool-retains-narrow-fetch-at-64-kib
    (with-query-temp-files
      (let ((spool (make-compact-query-row-spool (* 64 1024)))
            (store nil))
        (unwind-protect
             (progn
               (dotimes (i 512) (query-row-spool-append spool (vector i)))
               (rove:ok (null (query-row-spool-pathname spool)))
               (query-row-spool-seal spool)
               (setf store (adopt-sealed-query-row-spool spool))
               (let ((reader (make-query-replay-reader store :borrow-memory-p t)))
                 (rove:ok (loop for i below 512
                                always (multiple-value-bind (row present) (sql-iterator-next reader)
                                         (and present (= i (aref row 0))))))
                 (rove:ok (not (nth-value 1 (sql-iterator-next reader))))))
          (if store (close-query-replay-store store) (close-query-row-spool spool))))))

(rove:deftest spool-enters-destination-scope-when-it-spills
    (let ((*query-temp-file-limit-bytes* nil)
          (*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (let ((producer *query-temp-cleanup-owner*)
              (destination (make-private-query-temp-scope-owner nil))
              (spool (make-compact-query-row-spool 150))
              (path nil))
          (unwind-protect
               (progn
                 (query-row-spool-append spool #(1) #'query-row-spool-spill destination)
                 (rove:ok (null (query-row-spool-pathname spool)))
                 (rove:ok (query-temp-cleanup-owner-unused-private-p destination))
                 (query-row-spool-append spool #(2) #'query-row-spool-spill destination)
                 (setf path (query-row-spool-pathname spool))
                 (rove:ok (and path (probe-file path)))
                 (rove:ok (null (query-temp-cleanup-owner-entries producer)))
                 (rove:ok (not (null (query-temp-cleanup-owner-entries destination))))
                 (query-row-spool-append spool #(3) #'query-row-spool-spill destination)
                 (call-with-query-temp-owner destination (lambda () (query-row-spool-seal spool)) nil)
                 (rove:ok (= (query-row-spool-count spool) 3)))
            (close-query-temp-owner destination))
          (rove:ok (and path (not (probe-file path))))))))

(rove:deftest hash-spill-compact-frame-boundary
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           ;; Two length bytes and a three-byte header each for vector and string.
           (payload (- +blcksz+ 8))
           (exact (vector (make-string payload :initial-element #\x)))
           (over (vector (make-string (1+ payload) :initial-element #\y))))
      (with-query-temp-files
        (multiple-value-bind (path output) (open-query-temp-output nil t)
          (dolist (row (list exact over exact)) (query-spill-write-record output row))
          (finish-query-temp-stream output t)
          (with-query-temp-input (input path nil t)
            (rove:ok (= (char-code (read-char input)) +hash-spill-compact-tag+))
            (file-position input 0)
            (rove:ok (equalp exact (query-spill-read-record input)))
            (rove:ok (= (file-position input) (1+ +blcksz+)))
            (rove:ok (= (char-code (read-char input)) +hash-spill-text-tag+))
            (file-position input (1+ +blcksz+))
            (rove:ok (equalp over (query-spill-read-record input)))
            (rove:ok (equalp exact (query-spill-read-record input)))
            (rove:ok (eq +query-spill-eof+ (query-spill-read-record input))))))))

(rove:deftest hash-spill-mixed-records
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (multiple-value-bind (path output) (open-query-temp-output nil t)
          (let ((records (list (list #(-2147483648) nil #(4294967295))
                               (list #(-9223372036854775808) nil #(4294967295))
                               (list #("東京") nil #(17))
                               ;; This binary frame crosses the 512-byte I/O buffer boundary.
                               (list (vector (make-string 180 :initial-element (code-char #x1f642)))
                                     nil #(30))
                               ;; The large record uses the general reader between binary frames.
                               (list (vector (make-string (ceiling +hash-spill-frame-limit+ 2) :initial-element #\λ)) nil #(31))
                               (list #("γειά") nil #(32))
                               (list #(9223372036854775807) nil #(0))
                               (list #(2147483647) nil #(0)))))
            (dolist (record records) (query-spill-write-record output record))
            (finish-query-temp-stream output t)
            (with-query-temp-input (input path nil t)
              (rove:ok (equalp (first records) (query-spill-read-record input)))
              (rove:ok (= 9 (file-position input)))
              (rove:ok (equalp (second records) (query-spill-read-record input)))
              (rove:ok (= 22 (file-position input)))
              (rove:ok (equalp (third records) (query-spill-read-record input)))
              (rove:ok (= 50 (file-position input)))
              (rove:ok (equalp (fourth records) (query-spill-read-record input)))
              (rove:ok (= 792 (file-position input)))
              (dolist (record (cddddr records))
                (rove:ok (equalp record (query-spill-read-record input))))
              (rove:ok (eq +query-spill-eof+ (query-spill-read-record input)))))))))

(rove:deftest interval-hash-key-signed-boundaries
    (let ((page (make-page)))
      (rove:ok
       (loop for time in '(-9223372036854775808 -86400000001 -1 0 1 86400000001 9223372036854775807)
             always
             (loop for day in '(-2147483648 -1 0 2147483647)
                   always
                   (loop for month in '(-2147483648 -1 0 2147483647)
                         always
                         (progn
                           (page-set-u64 page 0 (ldb (byte 64 0) time))
                           (page-set-u32 page 8 (ldb (byte 32 0) day))
                           (page-set-u32 page 12 (ldb (byte 32 0) month))
                           (multiple-value-bind (low days high) (read-interval-hash-key page 0)
                             (let ((subday (+ (ldb (byte 32 0) low) (ash (ldb (byte 5 0) high) 32)))
                                   (whole-days (+ (ldb (byte 32 0) days) (ash (ash high -5) 32))))
                               (and (typep high '(signed-byte 16))
                                    (<= 0 subday (1- +sql-microseconds-per-day+))
                                    (= (sql-interval-comparison-value (make-sql-interval month day time))
                                       (+ subday (* whole-days +sql-microseconds-per-day+)))))))))))))

(rove:deftest hash-spill-disk-match-map
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (let ((map (make-query-match-map 3 t 10)))
          (unwind-protect
               (progn
                 (rove:ok (= 3 (array-total-size (query-match-map-bytes map))))
                 (dotimes (index 3) (query-match-map-append map))
                 (rove:ok (null (query-match-map-io-stream map)))
                 (query-match-map-mark map 0)
                 (query-match-map-append map)
                 (rove:ok (typep (query-match-map-io-stream map) 'hash-spill-match-stream))
                 (query-match-map-mark map 3)
                 (query-match-map-finish map)
                 (rove:ok (query-match-map-matched-p map 0))
                 (rove:ok (not (query-match-map-matched-p map 1)))
                 (rove:ok (not (query-match-map-matched-p map 2)))
                 (rove:ok (query-match-map-matched-p map 3)))
            (close-query-match-map map))))))

(defun make-rove-row-iterator (rows)
  (make-sql-iterator (lambda () (when rows (values (pop rows) t)))))

(cl-spec:defproperty integer-loop-counts-match-replay
    ((offset (range integer -5000 5000)) (width (range integer 1 50))
                                         (shape (range integer 0 3)))
  (:about make-nested-loop-iterator)
  (:trials (:normal 24))
  (let* ((*backend* nil)
         (*datum-origin-capture* nil)
         (*query-temp-directory* (uiop:temporary-directory))
         (*query-work-memory-bytes* (case shape (0 1048576) (1 1) (t 8192)))
         (base (+ offset (if (oddp shape) (ash 1 62) 0)))
         (stride (if (= shape 2) 100000 1))
         (inner (loop for i below 400
                      collect (vector (if (zerop (mod i 11)) +null+ (+ base (* stride (mod i width)))))))
         (outer (mapcar #'vector (list +null+ base (1- base) base (+ base (* stride (1- width))) +null+)))
         (expected (loop for row in outer for key = (svref row 0)
                         when (integerp key) sum (count key inner :key (lambda (item) (svref item 0)))))
         (probe (make-count-join-probe :slot 0))
         (join '(:type :inner :left-width 1 :right-width 1
                 :qual (:binop "=" (:col 1 :type :int8) (:col 2 :type :int8) :type :bool))))
    (with-query-temp-files ()
                           (let ((iterator (make-nested-loop-iterator join (make-rove-row-iterator outer)
                                                                      (make-rove-row-iterator inner) nil t nil probe)))
                             (unwind-protect
                                  (let ((actual (loop sum (multiple-value-bind (row present) (sql-iterator-next iterator)
                                                            (unless present (loop-finish))
                                                            (if (integerp row) row 1)))))
                                    (and (= expected actual)
                                         (eq (vectorp (count-join-probe-counts probe))
                                             (and (/= shape 1) (or (/= shape 2) (= width 1))))))
                               (close-sql-iterator iterator))))))

(rove:deftest bounded-integer-loop-frequencies
    (unit-check-property 'integer-loop-counts-match-replay)
  (let* ((probe (make-count-join-probe :minimum -1 :maximum 1))
         (spool (make-compact-query-row-spool 8192)))
    (dolist (rows '(65535 65536))
      (setf (query-row-spool-count spool) rows)
      (let ((counts (make-integer-join-frequencies probe spool)))
        (setf (aref counts 1) rows)
        (rove:ok (= (aref counts 1) rows))))
    (setf (query-row-spool-memory-bytes spool) 8188)
    (rove:ok (null (make-integer-join-frequencies probe spool)))
    (setf (query-row-spool-memory-bytes spool) 0
          (count-join-probe-minimum probe) (- (ash 1 63))
          (count-join-probe-maximum probe) (1- (ash 1 63)))
    (rove:ok (null (make-integer-join-frequencies probe spool)))))

(defun map-rove-sorted-aggregate (rows keys descriptors function)
  (with-query-temp-files ()
                         (let ((iterator (make-sorted-aggregate-iterator (make-rove-row-iterator rows) keys descriptors)))
                           (unwind-protect (map-sql-iterator iterator function)
                             (close-sql-iterator iterator)))))

(rove:deftest test-hash-aggregate-skew-does-not-spill-unnecessarily
    (let ((actual nil))
      (let ((*query-work-memory-bytes* 1))
        (let ((iterator (make-hash-aggregate-iterator
                         (make-rove-row-iterator (make-list 100 :initial-element #(7)))
                         '((:col 1 :type :int4)) 1)))
          (unwind-protect
               (map-sql-iterator iterator (lambda (row) (push (coerce row 'list) actual)))
            (close-sql-iterator iterator))))
      (rove:ok (equal actual '((7 100)))
               "a single heavily skewed group stays in one bounded hash state")))

(rove:deftest hash-aggregate-partitions-use-the-grouping-datum
    (dolist (type '(:int4 :int8 :xid :varchar))
      (let ((partitions
              (loop for index below 128
                    for value = (if (eq type :varchar)
                                    (format nil "~127,'0d" index)
                                    (* index 65536))
                    collect (hash-aggregate-partition-index
                             (list (sql-group-value-key value type)) 1))))
        (rove:ok (> (length (remove-duplicates partitions)) 1)
                 (format nil "Grouping values of type ~s reach multiple partitions" type)))))

(rove:deftest set-operation-hash-counts-survive-overflow
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (dolist (configuration (list (list (* 64 1024) 0)
                                     (list 1 0)
                                     (list 1 +hash-aggregate-max-partition-depth+)))
          (destructuring-bind (budget depth) configuration
            (let* ((row (vector 0 0))
                   (source (lambda (emit)
                             (dotimes (arm 2)
                               (dotimes (key 12)
                                 (setf (aref row 0) key (aref row 1) arm)
                                 (dotimes (i (+ arm (mod key 3) 1))
                                   (funcall emit row))))))
                   (groups (make-hash-aggregate-batch-iterator
                            source '((:col 1 :type :xid)) 2 budget depth :count-slot 1))
                   (results nil))
              (unwind-protect
                   (map-sql-iterator groups (lambda (group) (push group results)))
                (close-sql-iterator groups))
              (rove:ok (equalp (sort results #'< :key (lambda (group) (aref group 0)))
                               (loop for key below 12
                                     collect (vector key (+ (mod key 3) 1) (+ (mod key 3) 2))))
                       configuration)))))))

(rove:deftest hash-batches-retain-first-representative-through-spill
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (dolist (configuration (list (list (* 64 1024) 0)
                                     (list 1 0)
                                     (list 1 +hash-aggregate-max-partition-depth+)))
          (destructuring-bind (budget depth) configuration
            (let* ((row (vector 0 (vector 0 0)))
                   (source (lambda (emit)
                             (dotimes (pass 2)
                               (dotimes (key 12)
                                 (setf (aref row 0) key
                                       (aref (aref row 1) 0) key
                                       (aref (aref row 1) 1) pass)
                                 (funcall emit row)))))
                   (input (make-hash-aggregate-batch-iterator
                           source '((:col 1 :type :int4)) nil budget depth))
                   (winners nil))
              (unwind-protect
                   (map-sql-iterator input (lambda (winner) (push winner winners)))
                (close-sql-iterator input))
              (rove:ok (equalp (sort winners #'< :key (lambda (item) (aref item 0)))
                               (loop for key below 12 collect (vector key (vector key 0)))))
              configuration))))))

(rove:deftest compact-replay-bookmarks-cross-multibyte-fallback
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (let* ((store (make-query-replay-store nil 1 nil t))
               (spool (query-replay-store-spool store))
               (wide (vector (make-string 2100 :initial-element (code-char #x6f22)))))
          (unwind-protect
               (progn
                 (dolist (row (list #(1) wide #(3)))
                   (append-query-replay-row store row nil nil))
                 (query-row-spool-seal spool)
                 (setf (query-replay-store-eof-p store) t)
                 (multiple-value-bind (reader position) (make-query-replay-reader store :bookmark-p t)
                   (rove:ok (equalp (sql-iterator-next reader) #(1)))
                   (let ((before-wide (funcall position)))
                     (rove:ok (equalp (sql-iterator-next reader) wide))
                     (let ((after-wide (funcall position)))
                       (multiple-value-bind (replay restore) (make-query-replay-reader store :bookmark-p t)
                         (funcall restore after-wide)
                         (rove:ok (equalp (sql-iterator-next replay) #(3)))
                         (funcall restore before-wide)
                         (rove:ok (equalp (sql-iterator-next replay) wide))
                         (rove:ok (equalp (sql-iterator-next replay) #(3)))
                         (rove:ok (not (nth-value 1 (sql-iterator-next replay)))))))))
            (close-query-replay-store store))
          (rove:ok (not (probe-file (query-row-spool-pathname spool))))))))

(rove:deftest indexed-replay-bookmarks-survive-spill-and-further-appends
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (let* ((store (make-query-replay-store nil 1024 nil t t))
               (spool (query-replay-store-spool store))
               (wide (vector (make-string 2100 :initial-element (code-char #x6f22))))
               (pathname nil))
          (unwind-protect
               (multiple-value-bind (reader position) (make-query-replay-reader store :bookmark-p t)
                 (append-query-replay-row store #(1) nil nil)
                 (append-query-replay-row store #(2) nil nil)
                 (rove:ok (null (query-row-spool-index-pathname spool)))
                 (let ((first-row (funcall position)))
                   (rove:ok (equalp (sql-iterator-next reader) #(1)))
                   (let ((second-row (funcall position)))
                     (append-query-replay-row store wide nil nil)
                     (setf pathname (query-row-spool-index-pathname spool))
                     (rove:ok (probe-file pathname))
                     (rove:ok (equalp (sql-iterator-next reader) #(2)))
                     (let ((third-row (funcall position)))
                       (multiple-value-bind (other restore) (make-query-replay-reader store :bookmark-p t)
                         (funcall restore third-row)
                         (rove:ok (equalp (sql-iterator-next other) wide))
                         (funcall restore first-row)
                         (rove:ok (equalp (sql-iterator-next other) #(1))))
                       (append-query-replay-row store #(4) nil nil)
                       (query-row-spool-seal spool)
                       (setf (query-replay-store-eof-p store) t)
                       (funcall position (cons 3 nil))
                       (rove:ok (equalp (sql-iterator-next reader) #(4)))
                       (funcall position second-row)
                       (rove:ok (equalp (sql-iterator-next reader) #(2)))
                       (rove:ok (equalp (sql-iterator-next reader) wide))
                       (rove:ok (equalp (sql-iterator-next reader) #(4)))))))
            (close-query-replay-store store))
          (rove:ok (not (probe-file pathname)))
          (rove:ok (not (probe-file (query-row-spool-pathname spool))))))))

(rove:deftest indexed-replay-forward-seek-pulls-only-through-target
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (pulls 0))
      (with-query-temp-files
        (let ((store (make-query-replay-store
                      (make-sql-iterator
                       (lambda ()
                         (incf pulls)
                         (when (<= pulls 8) (values (vector pulls) t))))
                      1 nil t t)))
          (unwind-protect
               ;; Wire readers require private storage even for recent appends.
               (multiple-value-bind (reader position)
                   (make-query-replay-reader store :bookmark-p t :wire-text-slots #*0)
                 (funcall position (cons 4 nil))
                 (rove:ok (equalp (sql-iterator-next reader) #(5)))
                 (rove:ok (= pulls 5))
                 ;; The next ordinal still pulls and reads the new append,
                 ;; but seeking back to that same row also reads its index entry.
                 (flet ((read-six ()
                          (let ((*statement-resource-usage* (make-statement-resource-usage)))
                            (funcall position (cons 5 nil))
                            (rove:ok (equalp (sql-iterator-next reader) #(6)))
                            (rove:ok (= pulls 6))
                            (statement-resource-usage-spill-read-bytes *statement-resource-usage*))))
                   (let ((forward (read-six)))
                     (rove:ok (< 0 forward (read-six)))))
                 (funcall position (cons 1 nil))
                 (rove:ok (equalp (sql-iterator-next reader) #(2)))
                 (rove:ok (= pulls 6))
                 (funcall position (cons 12 nil))
                 (rove:ok (not (nth-value 1 (sql-iterator-next reader))))
                 (rove:ok (= pulls 9))
                 (funcall position (cons 7 nil))
                 (rove:ok (equalp (sql-iterator-next reader) #(8)))
                 (rove:ok (= pulls 9)))
            (close-query-replay-store store))))))

(rove:deftest indexed-replay-recent-frames-survive-reader-mutation
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (let* ((store (make-query-replay-store nil 1 nil t t))
               (spool (query-replay-store-spool store)))
          (unwind-protect
               (multiple-value-bind (reader position) (make-query-replay-reader store :bookmark-p t)
                 (flet ((fetch (index expected disk-p)
                          (let ((*statement-resource-usage* (make-statement-resource-usage)))
                            (funcall position (cons index nil))
                            (let ((row (sql-iterator-next reader)))
                              (rove:ok (equalp row (vector expected)))
                              (rove:ok (eql disk-p (plusp (statement-resource-usage-spill-read-bytes
                                                           *statement-resource-usage*))))
                              row))))
                   (append-query-replay-row store #("one"))
                   (append-query-replay-row store #("two"))
                   (setf (char (svref (fetch 0 "one" nil) 0) 0) #\X)
                   (fetch 0 "one" nil)
                   (let ((wide (make-string 5000 :initial-element #\x)))
                     (append-query-replay-row store (vector wide))
                     (fetch 1 "two" t)
                     (append-query-replay-row store #("four"))
                     (fetch 3 "four" nil)
                     (fetch 2 wide t)
                     (query-row-spool-seal spool)
                     (fetch 3 "four" t))))
            (close-query-replay-store store))))))

(rove:deftest indexed-replay-offset-quota-failure-releases-both-files
    (let ((*query-temp-file-limit-bytes* nil)
          (*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (let* ((unindexed (make-query-replay-store nil 1 nil t))
               (row #(42))
               (record-bytes
                 (unwind-protect
                      (progn
                        (append-query-replay-row unindexed row nil nil)
                        (query-temp-quota-used-bytes *query-temp-quota*))
                   (close-query-replay-store unindexed)))
               (indexed (make-query-replay-store nil 1 nil t t))
               (spool (query-replay-store-spool indexed))
               (data-path nil)
               (index-path nil))
          (rove:ok (zerop (query-temp-quota-used-bytes *query-temp-quota*)))
          (setf (query-temp-quota-limit *query-temp-quota*) record-bytes)
          (unwind-protect
               (progn
                 (rove:ok (signals-sqlstate-p "53400" (append-query-replay-row indexed row nil nil)))
                 (setf data-path (query-row-spool-pathname spool)
                       index-path (query-row-spool-index-pathname spool))
                 (rove:ok (and (probe-file data-path) (probe-file index-path)))
                 (rove:ok (= (query-temp-quota-used-bytes *query-temp-quota*) record-bytes))
                 (rove:ok (zerop (query-row-spool-count spool))))
            (close-query-replay-store indexed))
          (rove:ok (not (probe-file data-path)))
          (rove:ok (not (probe-file index-path)))
          (rove:ok (zerop (query-temp-quota-used-bytes *query-temp-quota*)))))))

(rove:deftest indexed-replay-offset-failure-preserves-earlier-rows
    (let ((*query-temp-file-limit-bytes* nil)
          (*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (let* ((store (make-query-replay-store nil 1 nil t t))
               (spool (query-replay-store-spool store)))
          (unwind-protect
               (progn
                 (append-query-replay-row store #(42) nil nil)
                 ;; The next frame fits, but its offset is one byte over quota.
                 (setf (query-temp-quota-limit *query-temp-quota*)
                       (1- (* 2 (query-temp-quota-used-bytes *query-temp-quota*))))
                 (rove:ok (signals-sqlstate-p "53400" (append-query-replay-row store #(43) nil nil)))
                 (rove:ok (= 1 (query-row-spool-count spool)))
                 (rove:ok (equalp #(42) (sql-iterator-next (make-query-replay-reader store)))))
            (close-query-replay-store store))))))

(rove:deftest indexed-replay-partial-spill-does-not-alias-bookmarks
    (let ((*query-temp-file-limit-bytes* nil)
          (*query-temp-directory* (uiop:temporary-directory))
          (*datum-origin-capture* nil))
      (with-query-temp-files
        (let ((store (make-query-replay-store nil 1024 nil t t)))
          (unwind-protect
               (multiple-value-bind (reader position) (make-query-replay-reader store :bookmark-p t)
                 (dotimes (index 3)
                   (append-query-replay-row store (vector index) nil nil))
                 ;; Admit just the first retained frame and its index entry.
                 (setf (query-temp-quota-limit *query-temp-quota*)
                       (+ 8 (encode-query-sort-spill-item (cons #(0) nil) (make-query-sort-spill-buffer))))
                 (rove:ok (signals-sqlstate-p "53400" (append-query-replay-row store (vector (make-string 2100 :initial-element #\x)))))
                 (rove:ok (equalp #(0) (sql-iterator-next reader)))
                 (funcall position (cons 2 nil))
                 (rove:ok (rove:signals (sql-iterator-next reader) 'error)))
            (close-query-replay-store store))))))

(rove:deftest replay-append-owns-buffered-and-spilled-inputs
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (dolist (compact-p '(nil t))
          (dolist (limit '(1 100000))
            (let* ((store (make-query-replay-store nil limit nil compact-p))
                   (spool (query-replay-store-spool store))
                   (payload (make-string 5000 :initial-element #\x))
                   (row (vector payload))
                   (presence (vector 1)))
              (unwind-protect
                   (progn
                     (append-query-replay-row store row nil presence)
                     (setf (char payload 0) #\y (aref presence 0) 2)
                     (append-query-replay-row store row nil presence)
                     (setf (char payload 0) #\z (aref presence 0) 3)
                     (rove:ok (eq (= limit 1) (not (null (query-row-spool-pathname spool)))))
                     (query-row-spool-seal spool)
                     (setf (query-replay-store-eof-p store) t)
                     (let ((reader (make-query-replay-reader store)))
                       (loop for character in '(#\x #\y) for ordinal from 1
                             do (multiple-value-bind (decoded present origins toast decoded-presence)
                                    (sql-iterator-next reader)
                                  (declare (ignore origins toast))
                                  (rove:ok (and present (= (length (aref decoded 0)) 5000)
                                                (char= (char (aref decoded 0) 0) character)
                                                (equalp decoded-presence (vector ordinal))))))
                       (rove:ok (not (nth-value 1 (sql-iterator-next reader))))))
                (close-query-replay-store store))))))))

(rove:deftest replay-readers-preserve-independent-row-presence
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (dolist (limit '(1 100000))
          (let* ((count 0)
                 (source-presence (vector 11 12))
                 (producer (make-sql-iterator
                            (lambda ()
                              (when (< count 2)
                                (incf count)
                                (values (vector +null+) t nil nil
                                        (if (= count 1) source-presence #()))))))
                 (store (make-query-replay-store producer limit))
                 (first-reader (make-query-replay-reader store))
                 (second-reader (make-query-replay-reader store)))
            (unwind-protect
                 (progn
                   (multiple-value-bind (row present origins toast-context presence)
                       (sql-iterator-next first-reader)
                     (declare (ignore toast-context))
                     (rove:ok present)
                     (rove:ok (eq +null+ (aref row 0)))
                     (rove:ok (null origins))
                     (rove:ok (equalp #(11 12) presence))
                     (when (plusp (length presence)) (setf (aref presence 0) 99)))
                   (multiple-value-bind (row present origins toast-context presence)
                       (sql-iterator-next second-reader)
                     (declare (ignore row origins toast-context))
                     (rove:ok present)
                     (rove:ok (equalp #(11 12) presence))
                     (rove:ok (equalp #(11 12) source-presence)))
                   (multiple-value-bind (row present origins toast-context presence)
                       (sql-iterator-next first-reader)
                     (declare (ignore origins toast-context))
                     (rove:ok present)
                     (rove:ok (eq +null+ (aref row 0)))
                     (rove:ok (equalp #() presence))))
              (close-query-replay-store store)))))))

(cl-spec:defproperty mapping-chain-owns-one-iterator
    ((size (range integer 0 64)) (stop (range integer 0 33)))
  (:about make-mapping-sql-iterator sql-iterator-next close-sql-iterator)
  (:trials (:normal 64))
  (let* ((*sql-open-iterators* (make-sql-iterator-registry))
         (position 0) (closed 0) (released 0)
         (source (make-sql-iterator
                  (lambda () (when (< position size) (values (incf position) t)))
                  (lambda () (incf closed))
                  (lambda () (incf released))))
         (filtered (make-mapping-sql-iterator source (lambda (x) (values x (oddp x)))))
         (mapped (make-mapping-sql-iterator filtered (lambda (x) (values (* 2 x) t))))
         (expected (loop for i from 1 to size by 2 collect (* 2 i))))
    (and (unwind-protect
              (and (eq source filtered) (eq filtered mapped)
                   (equal (list mapped) (open-sql-iterators *sql-open-iterators*))
                   (equal (subseq expected 0 (min stop (length expected)))
                          (loop repeat stop
                                for (row present) = (multiple-value-list (sql-iterator-next mapped))
                                while present collect row)))
           (close-sql-iterator mapped)
           (close-sql-iterator mapped))
         (= 1 closed released)
         (null (open-sql-iterators *sql-open-iterators*)))))

(rove:deftest mapped-iterator-ownership-and-cancellation
    (unit-check-property 'mapping-chain-owns-one-iterator)
  (let* ((*backend* (make-backend))
         (pulls 0)
         (source (make-sql-iterator
                  (lambda () (when (< pulls 2) (values (incf pulls) t)))))
         (mapped (make-mapping-sql-iterator
                  source (lambda (x)
                           (setf (backend-cancel-pending *backend*) t)
                           (values x nil)))))
    (unwind-protect
         (progn
           (rove:ok (signals-sqlstate-p "57014" (sql-iterator-next mapped)))
           (rove:ok (= 1 pulls)))
      (close-sql-iterator mapped))))

(rove:deftest rejecting-mapper-stops-after-close
    (let* ((pulls 0)
           (source (make-sql-iterator
                    (lambda () (when (< pulls 2) (values (incf pulls) t)))))
           (mapped (make-mapping-sql-iterator
                    source (lambda (x)
                             (close-sql-iterator source)
                             (values x nil)))))
      (unwind-protect
           (progn
             (rove:ok (not (nth-value 1 (sql-iterator-next mapped))))
             (rove:ok (= 1 pulls)))
        (close-sql-iterator mapped))))

(rove:deftest iterator-mapping-preserves-toast-and-row-presence-separately
    (let* ((done nil)
           (context (list :toast-context))
           (presence (vector 21))
           (producer (make-sql-iterator
                      (lambda ()
                        (unless done
                          (setf done t)
                          (values #(1) t nil context presence)))))
           (mapped (make-mapping-sql-iterator
                    producer
                    (lambda (row)
                      (rove:ok (eq context *toast-slice-current*))
                      (rove:ok (equalp presence *query-row-presence*))
                      (values row t nil))
                    :preserve-toast-context t)))
      (unwind-protect
           (multiple-value-bind (row present origins toast output-presence)
               (sql-iterator-next mapped)
             (declare (ignore row origins))
             (rove:ok present)
             (rove:ok (eq context toast))
             (rove:ok (equalp presence output-presence)))
        (close-sql-iterator mapped))))

(rove:deftest query-source-identities-survive-namespace-copies
    (let* ((table (make-pg-class :oid 0 :name "empty" :columns #()))
           (source (list :name "r" :alias "r" :table table :offset 0 :width 0))
           (other (list :name "r" :alias "r" :table table :offset 0 :width 0))
           (first (select-source-scope-relation source))
           (second (select-source-scope-relation source))
           (third (select-source-scope-relation other)))
      (rove:ok (integerp (select-relation-identity first)))
      (rove:ok (eql (getf source :identity) (select-relation-identity first)))
      (rove:ok (eql (select-relation-identity first) (select-relation-identity second)))
      (rove:ok (eql (select-relation-identity first)
                    (select-relation-identity (copy-select-relation first))))
      (rove:ok (not (eql (select-relation-identity first) (select-relation-identity third))))))

(rove:deftest whole-row-resolution-retains-source-and-lexical-depth
    (let* ((table (make-pg-class :oid 0 :name "empty" :columns #()))
           (source (list :name "r" :alias "r" :table table :offset 0 :width 0))
           (relation (select-source-scope-relation source))
           (scope (make-select-scope :parent nil :relations (list relation)))
           (expression (analyze-expr '(:whole-row "r") scope))
           (outer (analyze-expr '(:whole-row "r")
                                (make-select-scope :parent scope))))
      (rove:ok (eq (first expression) :whole-row))
      (rove:ok (eql (second expression) (getf source :identity)))
      (rove:ok (null (third expression)))
      (rove:ok (eq (expr-type expression) :record))
      (rove:ok (equal outer (list :outer-ref 1 expression :type :record :typmod -1)))
      (flet ((state (relations)
               (handler-case
                   (progn (analyze-expr '(:whole-row "r")
                                        (make-select-scope :parent nil :relations relations))
                          nil)
                 (pg-error (condition) (pg-error-sqlstate condition)))))
        (rove:ok (equal (state nil) "42P01"))
        (rove:ok (equal (state (list relation (copy-select-relation relation))) "42P09"))
        (let ((forbidden (copy-select-relation relation)))
          (setf (select-relation-lateral-forbidden-p forbidden) t)
          (rove:ok (equal (state (list forbidden relation)) "42P10"))))))

(rove:deftest whole-row-evaluation-distinguishes-absence-from-null-fields
    (let ((expression '(:whole-row 37 ((:col 1 :type :int4 :typmod -1))
                        :type :record :typmod -1 :fields (("id" :int4)))))
      (let* ((*query-row-presence* #(37))
             (record (eval-expr expression (vector +null+))))
        (rove:ok (sql-record-p record))
        (rove:ok (equal (sql-record-fields record) '(("id" :int4))))
        (rove:ok (equalp (sql-record-values record) (vector +null+))))
      (let ((*query-row-presence* #()))
        (rove:ok (eq (eval-expr expression (vector +null+)) +null+)))
      (let ((*query-row-presence* nil))
        (rove:ok
         (signals-sqlstate-p "XX000" (eval-expr expression (vector +null+))))))
  (let ((*query-row-presence* #(38)))
    (rove:ok (sql-record-p
              (eval-expr '(:whole-row 38 nil :type :record :typmod -1 :fields nil)
                         #())))))

(rove:deftest scan-presence-retains-zero-column-source-identity
    (let* ((table (make-pg-class :oid 42 :name "empty" :columns #()))
           (source (list :name "r" :table table
                         :row-source (lambda () (list #()))))
           (identity (ensure-select-source-identity source))
           (iterator (make-select-scan-iterator '(:seq-scan 0 42) (list source))))
      (unwind-protect
           (multiple-value-bind (row present origins toast presence)
               (sql-iterator-next iterator)
             (rove:ok present)
             (rove:ok (equalp row #()))
             (rove:ok (null origins))
             (rove:ok (null toast))
             (rove:ok (equalp presence (vector identity)))
             (let ((*query-row-presence* presence))
               (rove:ok (sql-record-p
                         (eval-expr (list :whole-row identity nil :type :record
                                                                  :typmod -1 :fields nil) row))))
             (rove:ok (not (nth-value 1 (sql-iterator-next iterator)))))
        (close-sql-iterator iterator))))

(rove:deftest portal-column-limit-stays-lazy
    (let* ((project '(:project ((:expr (:col 1 :type :int4) :type :int4)) (:index-scan 0 42)))
           (node (list :limit 0 project))
           (slot (portal-wire-column-slot node)))
      (rove:ok (eql slot 0))
      (rove:ok (null (terminal-wire-column-slot node)))
      (rove:ok (null (portal-wire-column-slot (list :limit 1 project nil nil :with-ties))))
      (rove:ok (null (portal-wire-column-slot (list :limit 1 (append project (list '((:col 2))))))))
      ;; Opening the child would require a registered relation.
      (let ((iterator (make-terminal-wire-column-iterator node nil slot)))
        (unwind-protect (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
          (close-sql-iterator iterator)))))

(rove:deftest terminal-column-projection-retains-owned-values-across-pulls
    (let* ((column (make-pg-column :type :int4))
           (table (make-pg-class :oid 42 :name "wire" :columns (vector column column)))
           (source (list :name "r" :table table
                         :row-source (lambda () (list (vector 1 +null+) #(2 17)))))
           (relations (list source))
           (node '(:project ((:expr (:col 2 :type :int4) :type :int4))
                   (:seq-scan 0 42)))
           (slot (terminal-wire-column-slot node))
           (*datum-origin-capture* nil)
           (iterator (make-terminal-wire-column-iterator node relations slot)))
      (unwind-protect
           (progn
             (rove:ok (eql slot 1))
             (multiple-value-bind (first found) (sql-iterator-next iterator)
               (rove:ok found)
               (multiple-value-bind (second found) (sql-iterator-next iterator)
                 (rove:ok found)
                 (rove:ok (and (simple-vector-p first) (= (length first) 1)
                               (eq (aref first 0) +null+)))
                 (rove:ok (equalp second #(17)))))
             (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
             (rove:ok (null (terminal-wire-column-slot
                             '(:project ((:expr (:col 1)) (:expr (:col 2)))
                               (:seq-scan 0 42)))))
             (rove:ok (null (terminal-wire-column-slot
                             '(:project ((:expr (:const 7 :type :int4)))
                               (:seq-scan 0 42))))))
        (close-sql-iterator iterator))))

(rove:deftest outer-whole-row-evaluation-restores-frame-presence
    (let* ((*query-row-presence* #(41))
           (environment (vector +null+))
           (frame (make-subquery-parameter-frame environment :copy-p t))
           (reference '(:outer-ref 1
                        (:whole-row 41 ((:col 1 :type :int4))
                         :type :record :fields (("id" :int4)))))
           (*subquery-outer-frames* (list frame))
           (*query-row-presence* #(99)))
      (setf (aref environment 0) 7)
      (let ((record (eval-expr reference #())))
        (rove:ok (sql-record-p record))
        (rove:ok (eq (aref (sql-record-values record) 0) +null+)))
      (rove:ok (equalp *query-row-presence* #(99)))
      (rove:ok (equalp (gethash +subquery-frame-presence-key+ (cdr frame)) #(41)))
      (let* ((*query-row-presence* #())
             (absent (make-subquery-parameter-frame environment))
             (*subquery-outer-frames* (list absent))
             (*query-row-presence* #(41)))
        (rove:ok (eq (eval-expr reference #()) +null+)))
      (let* ((*query-row-presence* #(42))
             (inner (make-subquery-parameter-frame #()))
             (*subquery-outer-frames* (list inner frame)))
        (rove:ok
         (sql-record-p
          (eval-expr (list :outer-ref 2 (third reference)) #()))))))

(rove:deftest composite-json-preserves-fields-and-normalizes-jsonb
    (let* ((child (make-sql-record :fields '(("x" :int4))
                                   :values (vector +null+)))
           (record (make-sql-record
                    :fields '(("z" :int4) ("a" :json) ("z" :text) ("child" :record))
                    :values (vector 1 "{\"raw\" : 2}" "last" child))))
      (rove:ok
       (equal (sql-to-json record :record)
              "{\"z\":1,\"a\":{\"raw\" : 2},\"z\":\"last\",\"child\":{\"x\":null}}"))
      (rove:ok
       (equal (sql-jsonb-output (sql-to-jsonb record :record))
              "{\"a\": {\"raw\": 2}, \"z\": \"last\", \"child\": {\"x\": null}}"))
      (rove:ok (equal (sql-to-json (make-sql-record :fields nil :values #()) :record) "{}"))
      (rove:ok (equal (sql-to-json +null+ :record) "null"))
      (rove:ok (eq (sql-to-jsonb +null+ :record) +null+))))

(cl-spec:defgenerator json-text-writer-arguments ()
  (let ((alphabet #(#\a #\" #\\ #\Newline #\Tab #\ą #\€ #\😀)))
    (list (coerce (loop repeat (random 5000)
                        collect (aref alphabet (random (length alphabet)))) 'string)
          :text)))

(cl-spec:defspec-function sql-to-json
  "Typed text becomes a JSON string with the same Unicode characters."
  (:args (value (type string)) (type (member :text)))
  (:args-generator json-text-writer-arguments)
  (:returns (type string))
  (:post (equal value (sql-jsonb-value (sql-jsonb-input result)))))

(cl-spec:defproperty json-text-rendering-retains-unicode
    ((size (range integer 0 5000)) (choice (range integer 0 7)))
  (:about sql-to-json)
  (:trials (:normal 100))
  (let* ((alphabet #(#\a #\" #\\ #\Newline #\Tab #\ą #\€ #\😀))
         (text (make-string size :initial-element (aref alphabet choice))))
    (equal text (sql-jsonb-value (sql-jsonb-input (sql-to-json text :text))))))

(rove:deftest json-text-rendering-contracts
    (let ((data (cl-spec:result-data
                 (cl-spec:check-function 'sql-to-json :trials 100 :seed 42))))
      (rove:ok (eq :passed (getf data :status)) (format nil "~s" data)))
  (unit-check-property 'json-text-rendering-retains-unicode))

(rove:deftest scroll-spool-visits-rows-in-both-directions
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (dolist (memory '(96 100000))
        (with-query-temp-files ()
                               (let ((spool (make-query-row-spool memory nil t))
                                     (long-row (vector (make-string 200 :initial-element #\é)))
                                     (escaped-row (vector (format nil "first~%\"\\last") "")))
                                 (unwind-protect
                                      (flet ((range (start end)
                                               (let ((rows nil))
                                                 (map-query-scroll-spool-range spool start end
                                                                               (lambda (row) (push row rows)))
                                                 (nreverse rows))))
                                        (query-row-spool-append spool #(1))
                                        (query-row-spool-append spool long-row)
                                        (rove:ok (equalp (range 1 0) (list long-row #(1))))
                                        (query-row-spool-append spool escaped-row)
                                        (rove:ok (equalp (range 0 2) (list #(1) long-row escaped-row)))
                                        (query-row-spool-seal spool)
                                        (rove:ok (equalp (range 2 1) (list escaped-row long-row)))
                                        (when (= memory 96)
                                          (rove:ok (= (query-row-spool-scroll-anchor-index spool) 1))
                                          (rove:ok (plusp (query-row-spool-scroll-anchor-offset spool))))
                                        (rove:ok (equalp (range 1 1) (list long-row)))
                                        (rove:ok (eql (not (null (query-row-spool-pathname spool))) (= memory 96))))
                                   (close-query-row-spool spool)))))))

(rove:deftest spool-prefix-reading-keeps-transition-appendable
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (dolist (memory '(1 100000))
        (with-query-temp-files ()
                               (with-query-row-spool (spool memory)
                                 (query-row-spool-append spool #(1))
                                 (let ((first nil))
                                   (map-query-row-spool-prefix spool (lambda (row index)
                                                                       (declare (ignore index))
                                                                       (push row first)))
                                   (rove:ok (equalp first '(#(1))))
                                   (rove:ok (not (query-row-spool-sealed-p spool))))
                                 (query-row-spool-append spool #(2))
                                 (let ((second nil))
                                   (map-query-row-spool-prefix spool (lambda (row index)
                                                                       (declare (ignore index))
                                                                       (push row second)))
                                   (rove:ok (equalp (nreverse second) '(#(1) #(2))))
                                   (rove:ok (not (query-row-spool-sealed-p spool)))))))))

(cl-spec:defproperty json-aggregate-byte-limit-counts-utf8-and-escaping
    ((size (range integer 0 128)) (choice (range integer 0 5))
                                  (delta (range integer -1 1)))
  (:about json-aggregate-result)
  (:trials (:normal 75))
  (let* ((alphabet #(#\a #\€ #\😀 #\" #\Newline #\\))
         (text (make-string size :initial-element (aref alphabet choice)))
         (expected (concatenate 'string "[" (sql-to-json text :text) "]"))
         (limit (+ (length (string->bytes expected)) delta))
         (*query-work-memory-bytes* 1)
         (*query-temp-directory* (uiop:temporary-directory)))
    (with-query-temp-files ()
                           (progv '(*json-aggregate-output-max-bytes*) (list limit)
                             (handler-case
                                 (let ((rows (subquery-test-rows (format nil "SELECT json_agg('~a'::text)" text))))
                                   (and (not (minusp delta)) (equal rows (list (list expected)))))
                               (pg-error (condition)
                                 (and (minusp delta) (equal (pg-error-sqlstate condition) "54000"))))))))

(rove:deftest json-aggregate-byte-limit-property
    (unit-check-property 'json-aggregate-byte-limit-counts-utf8-and-escaping))

(rove:deftest json-aggregate-coalesces-small-utf8-transitions
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*query-work-memory-bytes* 256))
      (with-query-temp-files ()
                             (let* ((descriptors '((:kind :json-agg :input (:col 1 :type :text) :type :json)))
                                    (states (make-aggregate-transition-states descriptors))
                                    (token (sql-to-json "€" :text)))
                               (unwind-protect
                                    (progn
                                      (dotimes (index 300)
                                        (step-aggregate-transition-states states descriptors (vector "€") 0))
                                      (rove:ok (< (query-row-spool-count
                                                   (json-aggregate-transition-spool (aref states 0))) 50))
                                      (rove:ok (equal (aref (aggregate-transition-results states descriptors nil) 0)
                                                      (format nil "[~{~a~^, ~}]" (make-list 300 :initial-element token)))))
                                 (close-aggregate-transition-states states))))))

(rove:deftest json-aggregate-batches-around-large-utf8-fragments
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*query-work-memory-bytes* 256))
      (with-query-temp-files ()
                             (let* ((descriptors '((:kind :json-agg :input (:col 1 :type :text) :type :json)))
                                    (states (make-aggregate-transition-states descriptors))
                                    (large (make-string 5000 :initial-element #\😀))
                                    (values (list "start" large "end")))
                               (unwind-protect
                                    (progn
                                      (dolist (value values)
                                        (step-aggregate-transition-states states descriptors (vector value) 0))
                                      (rove:ok
                                       (equal (aref (aggregate-transition-results states descriptors nil) 0)
                                              (format nil "[~{~a~^, ~}]"
                                                      (mapcar (lambda (value) (sql-to-json value :text)) values))))
                                      (let* ((state (aref states 0))
                                             (spool (json-aggregate-transition-spool state))
                                             (pending (json-aggregate-transition-pending state)))
                                        (rove:ok (query-row-spool-pathname spool))
                                        (rove:ok (<= (+ (query-row-spool-memory-limit spool)
                                                        (array-total-size pending))
                                                     *query-work-memory-bytes*))))
                                 (close-aggregate-transition-states states))))))

(rove:deftest json-aggregate-limit-stops-before-later-input
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*query-work-memory-bytes* 1)
          (*json-aggregate-output-max-bytes* 4)
          (visited 0))
      (rove:ok
       (signals-sqlstate-p "54000" (let* ((input (make-sql-iterator
                                                  (lambda ()
                                                    (unless (= 1 (incf visited))
                                                      (error "later input must not be evaluated"))
                                                    (values #("oversized") t))))
                                          (iterator (make-sorted-aggregate-iterator
                                                     input nil '((:kind :json-agg :input (:col 1 :type :text) :type :json)))))
                                     (unwind-protect (sql-iterator-next iterator)
                                       (close-sql-iterator iterator)))))
      (rove:ok (= visited 1))))

(rove:deftest json-aggregate-freezes-session-formatting-at-transition
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*backend* (make-backend)))
      (dolist (memory '(1 100000))
        (setf (gethash "timezone" (backend-settings *backend*)) "UTC")
        (with-query-temp-files ()
                               (let* ((*query-work-memory-bytes* memory)
                                      (descriptors '((:kind :json-agg :input (:col 1 :type :timestamptz) :type :json)))
                                      (states (make-aggregate-transition-states descriptors))
                                      (value (sql-cast-value "2020-01-01 00:00:00+00" :text :timestamptz -1))
                                      (first (sql-to-json value :timestamptz)))
                                 (unwind-protect
                                      (progn
                                        (step-aggregate-transition-states states descriptors (vector value) 0)
                                        (setf (gethash "timezone" (backend-settings *backend*)) "Europe/Warsaw")
                                        (let ((second (sql-to-json value :timestamptz)))
                                          (rove:ok (not (equal first second)))
                                          (rove:ok (equal (aref (aggregate-transition-results states descriptors nil) 0)
                                                          (concatenate 'string "[" first "]")))
                                          (step-aggregate-transition-states states descriptors (vector value) 0)
                                          (rove:ok (equal (aref (aggregate-transition-results states descriptors nil) 0)
                                                          (concatenate 'string "[" first ", " second "]")))))
                                   (close-aggregate-transition-states states)))))))

(rove:deftest json-aggregate-owns-inputs-and-window-results
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (dolist (memory '(1 100000))
        (with-query-temp-files ()
                               (let* ((*query-work-memory-bytes* memory)
                                      (descriptors '((:kind :json-agg :input (:col 1 :type :record) :type :json)))
                                      (states (make-aggregate-transition-states descriptors))
                                      (input (make-sql-record :fields '(("label" :text))
                                                              :values (vector (copy-seq "before")))))
                                 (unwind-protect
                                      (progn
                                        (step-aggregate-transition-states states descriptors (vector input) 0)
                                        (setf (char (aref (sql-record-values input) 0) 0) #\X)
                                        (let ((first (aref (aggregate-transition-results states descriptors nil) 0)))
                                          (rove:ok (equal first "[{\"label\":\"before\"}]"))
                                          (setf (char first 1) #\X))
                                        (rove:ok (not (query-row-spool-sealed-p
                                                       (json-aggregate-transition-spool (aref states 0)))))
                                        (step-aggregate-transition-states
                                         states descriptors
                                         (vector (make-sql-record :fields '(("label" :text)) :values (vector "after"))) 0)
                                        (let ((expected (format nil "[{\"label\":\"before\"}, ~% {\"label\":\"after\"}]")))
                                          (rove:ok (equal (aref (aggregate-transition-results states descriptors nil) 0) expected))
                                          (rove:ok (equal (aref (aggregate-transition-results states descriptors) 0) expected))))
                                   (close-aggregate-transition-states states)))))))

(rove:deftest json-array-aggregate-preserves-element-type-in-window-snapshots
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*query-work-memory-bytes* 1)
          (descriptors '((:kind :array-agg :input (:col 1 :type :json) :type :json-array))))
      (with-query-temp-files ()
                             (let ((states (make-aggregate-transition-states descriptors)))
                               (unwind-protect
                                    (progn
                                      (step-aggregate-transition-states states descriptors (vector "{\"a\":1}") 0)
                                      (let ((value (aref (aggregate-transition-results states descriptors nil) 0)))
                                        (rove:ok (eq :json (sql-array-element-type-id value)))
                                        (rove:ok (equalp #("{\"a\":1}") (sql-array-elements value))))
                                      (step-aggregate-transition-states states descriptors (vector +null+) 0)
                                      (let ((value (aref (aggregate-transition-results states descriptors) 0)))
                                        (rove:ok (eq :json (sql-array-element-type-id value)))
                                        (rove:ok (equalp (vector "{\"a\":1}" +null+) (sql-array-elements value)))))
                                 (close-aggregate-transition-states states))))))

(rove:deftest json-aggregate-cleans-spills-on-stop-consumer-error-and-limit
    (let* ((directory (merge-pathnames (format nil "pg-json-aggregate-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*query-work-memory-bytes* 1)
           (descriptors '((:kind :json-agg :input (:col 2 :type :text) :type :json)))
           (input '(#(1 "a") #(2 "b") #(1 "c") #(2 "d"))))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (let ((count 0))
               (map-rove-sorted-aggregate input '((:col 1 :type :int4)) descriptors
                                          (lambda (row) (declare (ignore row)) (incf count) :stop))
               (rove:ok (= count 1)))
             (rove:ok (null (uiop:directory-files directory)))
             (rove:ok
              (signals-sqlstate-p "57014" (map-rove-sorted-aggregate input '((:col 1 :type :int4)) descriptors
                                                                     (lambda (row) (declare (ignore row)) (ereport "57014" "cancelled")))))
             (rove:ok (null (uiop:directory-files directory)))
             (let ((*json-aggregate-output-max-bytes* 8))
               (rove:ok
                (signals-sqlstate-p "54000" (map-rove-sorted-aggregate input '((:col 1 :type :int4)) descriptors
                                                                       (lambda (row) (declare (ignore row)) nil)))))
             (rove:ok (null (uiop:directory-files directory))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest whole-row-semantic-keys-ignore-runtime-source-identities
    (labels ((expressions ()
               (let* ((table (make-pg-class :oid 0 :name "empty" :columns #()))
                      (left (select-source-scope-relation
                             (list :name "a" :table table :offset 0 :width 0)))
                      (right (select-source-scope-relation
                              (list :name "b" :table table :offset 0 :width 0)))
                      (scope (make-select-scope :parent nil :relations (list left right))))
                 (list (resolve-select-whole-row scope "a")
                       (resolve-select-whole-row scope "b")))))
      (let* ((first (expressions))
             (second (expressions))
             (a (first first))
             (b (second first)))
        (rove:ok (not (eql (second a) (second (first second)))))
        (rove:ok (equal (subquery-semantic-key a) (subquery-semantic-key (first second))))
        (rove:ok (not (equal (subquery-semantic-key a) (subquery-semantic-key b))))
        (rove:ok (expression-contains-column-p a))
        (rove:ok (not (dml-one-time-qualification-p a)))
        (rove:ok (not (cte-reference-filter-p a '(:offset 0 :width 0)))))))

(rove:deftest joined-dml-gates-use-local-operands-and-builtin-volatility
    (rove:ok (dml-one-time-qualification-p
              '(:binop "=" (:func "txid_current" nil :type :int8)
                (:const 0 :type :int8) :type :bool)))
  (rove:ok (dml-one-time-qualification-p
            '(:func "length" ((:const "abc" :type :text)) :type :int4
              :metadata (:col 0 :type :text))))
  (rove:ok (dml-one-time-qualification-p
            '(:is-null (:const (:col 0 :type :text) :type :record) nil :type :bool)))
  (rove:ok (not (dml-one-time-qualification-p
                 '(:func "length" ((:col 0 :type :text)) :type :int4))))
  (rove:ok (not (dml-one-time-qualification-p
                 '(:is-null (:func "set_config" ((:const "application_name" :type :text)
                                                 (:const "new name" :type :text) (:bool nil))
                             :type :text)
                   nil :type :bool))))
  (rove:ok (dml-one-time-qualification-p
            (list :subplan (make-sql-subplan :kind :scalar :prepared '(:col 0)))))
  (rove:ok (not (dml-one-time-qualification-p
                 (list :subplan (make-sql-subplan :kind :scalar :depths '(1)))))))

(rove:deftest top-n-retains-source-presence
    (let* ((collector (make-select-top-n-collector 1 '(((:col 1 :type :int4)))))
           (*query-row-presence* (vector 71)))
      (offer-select-top-n-row collector (cons #(2) #(2)))
      (setf (aref *query-row-presence* 0) 99)
      (let* ((stored (first (select-top-n-collector-rows collector nil t)))
             (*query-row-presence* (third stored)))
        (rove:ok (equalp *query-row-presence* #(71)))
        (rove:ok (equalp (car (first stored)) #(2))))))

(rove:deftest project-set-preserves-whole-row-source-presence
    (let* ((table (make-pg-class :oid 42 :name "r"
                                 :columns (vector (make-pg-column :name "id" :type :int4 :attnum 1))))
           (source (list :name "r" :table table :offset 0 :width 1
                         :row-source (lambda () (list (vector +null+)))))
           (identity (ensure-select-source-identity source))
           (expression (list :whole-row identity '((:col 1 :type :int4))
                             :type :record :typmod -1 :fields '(("id" :int4))))
           (targets (list (list :expr (list :func "to_json" (list expression) :type :json :typmod -1))
                          (list :expr '(:col 2 :type :int4 :typmod -1))))
           (node (list :project targets
                       (list :project-set '((:set-func "presence-test" nil)) '(:seq-scan 0 42) 1)))
           (original (symbol-function 'make-sql-set-function-iterator)))
      (unwind-protect
           (progn
             (setf (symbol-function 'make-sql-set-function-iterator)
                   (lambda (call environment)
                     (declare (ignore call environment))
                     (rove:ok (equalp *query-row-presence* (vector identity)))
                     (let ((index 0))
                       (lambda () (when (< index 2) (values (incf index) t))))))
             (dolist (mode '(:mapped :borrowed :physical))
               (let ((rows nil))
                 (flet ((emit (row)
                          (rove:ok (equalp *query-row-presence* (vector identity)))
                          (push (copy-seq (if (eq mode :borrowed) row (car row))) rows)
                          nil))
                   (if (eq mode :physical)
                       (let ((input (make-physical-plan-iterator node (list source))))
                         (unwind-protect (map-sql-iterator input #'emit)
                           (close-sql-iterator input)))
                       (map-query-plan-rows (%make-query-plan :physical node)
                                            (list source) #'emit
                                            :borrow-row-values-p (eq mode :borrowed))))
                 (rove:ok (equalp (nreverse rows)
                                  '(#("{\"id\":null}" 1) #("{\"id\":null}" 2)))))))
        (setf (symbol-function 'make-sql-set-function-iterator) original))))

(cl-spec:defproperty resident-sort-run-order
    ((middle (range integer 0 8)) (take (range integer 0 6)))
  (:about finish-query-sort-run-buffer)
  (:trials (:normal 24))
  (let ((*query-temp-directory* (uiop:temporary-directory))
        (*query-temp-file-limit-bytes* nil))
    (loop for descending in '(nil t)
          always
          (with-query-temp-files ()
                                 (let* ((order (list (cons '(:sort-output 1 :type :int4) descending)))
                                        (buffer (make-query-sort-run-buffer :memory-limit 8192 :order order))
                                        (keys (vector 2 1 7 6 middle middle))
                                        (expected (stable-sort (loop for i below 6 collect i)
                                                               (if descending #'> #'<) :key (lambda (i) (aref keys i))))
                                        (reader nil))
                                   (and
                                    (unwind-protect
                                         (progn
                                           (loop for key across keys for i from 0
                                                 for item = (make-query-sort-item i nil (vector key))
                                                 do (offer-query-sort-run-item buffer item (projected-sort-item-charge item))
                                                    (when (member i '(1 3)) (flush-query-sort-run buffer nil)))
                                           ;; Only the first two runs can use temp space.
                                           (setf (query-temp-quota-limit *query-temp-quota*)
                                                 (query-temp-quota-used-bytes *query-temp-quota*))
                                           (setf reader (finish-query-sort-run-buffer buffer))
                                           (and (loop repeat take for index in expected
                                                      for item = (sql-iterator-next reader)
                                                      always (and item (= index (query-sort-item-sequence item))
                                                                  (= (aref keys index) (aref (query-sort-item-row item) 0))))
                                                (or (< take 6) (not (nth-value 1 (sql-iterator-next reader))))))
                                      (close-sql-iterator reader)
                                      (close-query-sort-run-buffer buffer))
                                    (zerop (query-temp-quota-used-bytes *query-temp-quota*))))))))

(rove:deftest resident-sort-run-order-check
    (unit-check-property 'resident-sort-run-order))

(rove:deftest resident-sort-run-budget
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*query-temp-file-limit-bytes* nil)
           (order '(((:sort-output 1 :type :int4))))
           (charge (projected-sort-item-charge (make-query-sort-item 0 nil #(1)))))
      (dolist (key '(1 2))
        (dolist (shortfall '(0 1))
          (with-query-temp-files ()
                                 ;; One decoded disk item, one resident item and the shared buffer.
                                 (let* ((limit (- (+ +query-sort-spill-buffer-size+ (* 2 charge)) shortfall))
                                        (buffer (make-query-sort-run-buffer :memory-limit limit :order order))
                                        (reader nil))
                                   (unwind-protect
                                        (progn
                                          (offer-query-sort-run-item buffer (make-query-sort-item 0 nil #(1)) charge)
                                          (flush-query-sort-run buffer nil)
                                          (let ((bytes (query-temp-quota-used-bytes *query-temp-quota*)))
                                            (offer-query-sort-run-item buffer (make-query-sort-item 1 nil (vector key)) charge)
                                            (multiple-value-bind (iterator method) (finish-query-sort-run-buffer buffer)
                                              (setf reader iterator)
                                              (rove:ok (eq method (if (= key 1) :external-merge :external-runs)))
                                              (rove:ok (= (query-temp-quota-used-bytes *query-temp-quota*)
                                                          (* bytes (1+ shortfall))))
                                              (rove:ok (equal '(0 1)
                                                              (loop for item = (sql-iterator-next reader)
                                                                    while item collect (query-sort-item-sequence item)))))))
                                     (close-sql-iterator reader)
                                     (close-query-sort-run-buffer buffer))))))))

(rove:deftest external-sort-publishes-reader-before-enabling-interrupts
    (let* ((directory (merge-pathnames (format nil "pg-sort-handoff-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (order '(((:col 1 :type :int4) . nil))))
      (ensure-directories-exist directory)
      (unwind-protect
           (loop for (expected-method . keys) in '((:external-runs 1 2) (:external-merge 1 1))
                 do
                    (with-query-temp-files ()
                                           (let ((buffer (make-query-sort-run-buffer :order order :memory-limit 1))
                                                 (published nil)
                                                 (interrupts-enabled nil))
                                             (unwind-protect
                                                  (progn
                                                    (loop for key in keys for sequence from 0
                                                          do (offer-query-sort-run-item
                                                              buffer (make-query-sort-item sequence (vector key) (vector key)) 32))
                                                    (rove:ok (= 2 (length (uiop:directory-files directory))))
                                                    (multiple-value-bind (reader method)
                                                        (finish-query-sort-run-buffer
                                                         buffer nil nil
                                                         (lambda (reader)
                                                           (setf published reader interrupts-enabled sb-sys:*interrupts-enabled*)))
                                                      (rove:ok (eq published reader))
                                                      (rove:ok (not interrupts-enabled))
                                                      (rove:ok (eq method expected-method)))
                                                    (rove:ok (null (query-sort-run-buffer-runs buffer))))
                                               (when published (close-sql-iterator published))
                                               (close-query-sort-run-buffer buffer))
                                             (rove:ok (null (uiop:directory-files directory))))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-query-temp-fd-scope-macro-expansion-protects-cleanup
    (let* ((expansion (macroexpand-1 '(with-query-temp-fd (fd nil) :body)))
           (scope-form (and (consp expansion) (third expansion)))
           (unwind-form
             (and (consp scope-form)
                  (eq (first scope-form) 'sb-sys:without-interrupts)
                  (second scope-form)))
           (protected-form
             (and (consp unwind-form)
                  (eq (first unwind-form) 'unwind-protect)
                  (second unwind-form)))
           (cleanup-form (and (consp unwind-form) (third unwind-form))))
      (rove:ok (and (consp expansion)
                    (eq (first expansion) 'let)
                    unwind-form)
               "spill fd scope installs the interrupt mask around unwind-protect")
      (rove:ok (and (consp protected-form)
                    (eq (first protected-form) 'progn)
                    (eq (first (second protected-form)) 'setf)
                    (eq (first (third protected-form)) 'sb-sys:with-local-interrupts))
               "spill fd scope binds acquisition before enabling body interrupts")
      (rove:ok (and (consp cleanup-form)
                    (eq (first cleanup-form) 'when)
                    (eq (first (third cleanup-form)) 'query-temp-close-fd))
               "spill fd cleanup stays inside the interrupt-masked unwind-protect")))

(rove:deftest test-query-spill-macros-use-default-memory-limit
    (let ((*query-work-memory-bytes* 37)
          (row-limit-evaluations 0)
          (match-limit-evaluations 0))
      (with-query-row-spool (spool)
        (rove:ok (= (query-row-spool-memory-limit spool) 37)
                 "row-spool macro defaults to the configured work-memory limit"))
      (with-query-match-map (match-map)
        (rove:ok (= (query-match-map-memory-limit match-map) 37)
                 "match-map macro defaults to the configured work-memory limit"))
      (with-query-row-spool (spool (incf row-limit-evaluations))
        (rove:ok (= (query-row-spool-memory-limit spool) 1)
                 "row-spool macro passes an explicit memory limit"))
      (with-query-match-map (match-map (incf match-limit-evaluations))
        (rove:ok (= (query-match-map-memory-limit match-map) 1)
                 "match-map macro passes an explicit memory limit"))
      (rove:ok (= row-limit-evaluations 1)
               "row-spool macro evaluates its memory limit once")
      (rove:ok (= match-limit-evaluations 1)
               "match-map macro evaluates its memory limit once")))

(rove:deftest test-query-temp-file-limit-option-parsing
    (multiple-value-bind (host port pgdata control-port control-socket
                          swank-port swank-address limit)
        (parse-args '("--temp-file-limit-bytes" "4096"))
      (declare (ignore host port pgdata control-port control-socket
                       swank-port swank-address))
      (rove:ok (= limit 4096)
               "server option parses a finite temporary file limit"))
  (multiple-value-bind (host port pgdata control-port control-socket
                        swank-port swank-address limit)
      (parse-args '("--temp-file-limit-bytes=-1"))
    (declare (ignore host port pgdata control-port control-socket
                     swank-port swank-address))
    (rove:ok (null limit)
             "server option accepts -1 for unlimited temporary disk space")))
