;;;; logical-spool-tests.lisp -- Logical spool storage, cursors, and encoding.

(in-package #:pg)

(rove:deftest closed-spool-forgets-its-released-private-directory
    (let* ((*query-temp-instance-directory*
             (merge-pathnames (format nil "private-spool-~d-~d/" (sb-posix:getpid) (random 1000000))
                              (uiop:temporary-directory)))
           (*query-temp-directory* nil)
           (*logical-capture-memory-bytes* 0)
           (spool (make-logical-spool))
           (owner (logical-spool-owner spool)))
      (unwind-protect
           (progn
             (logical-spool-append spool (make-array 3 :element-type '(unsigned-byte 8)
                                                       :initial-element 65))
             (let ((scope (query-temp-cleanup-owner-directory owner)))
               (rove:ok (and scope (probe-file scope)))
               (close-logical-spool spool)
               (rove:ok (eq :resolved (query-temp-cleanup-owner-state owner)))
               (rove:ok (not (probe-file scope)))
               (rove:ok (null (query-temp-cleanup-owner-directory owner)))
               (rove:ok (not (query-temp-owner-unresolved-p owner)))))
        (unless (logical-spool-closed-p spool) (close-logical-spool spool))
        (uiop:delete-directory-tree *query-temp-instance-directory*
                                    :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-spool-spills-and-cleans-up
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-spool-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 3)
           (first (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(1 2)))
           (second (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(3 4 5)))
           (spool (make-logical-spool)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (logical-spool-append spool first)
             (rove:ok (null (logical-spool-path spool)))
             (logical-spool-append spool second)
             (rove:ok (probe-file (logical-spool-path spool)))
             (rove:ok (null (logical-spool-events spool)))
             (logical-spool-seal spool)
             (rove:ok (equalp (logical-spool-events-in-order spool) (list first second)))
             (close-logical-spool spool)
             (close-logical-spool spool)
             (rove:ok (null (uiop:directory-files directory))))
        (close-logical-spool spool)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-spool-rejects-quota-and-corruption
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-spool-fault-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (event (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(1 2))))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (let* ((*query-temp-file-limit-bytes* 9)
                    (spool (make-logical-spool)))
               (unwind-protect
                    (progn
                      (rove:ok (signals-sqlstate-p "53400" (logical-spool-append spool event)))
                      (rove:ok (logical-spool-failed-p spool))
                      (rove:ok (handler-case (progn (logical-spool-seal spool) nil)
                                 (error () t)))
                      (rove:ok (handler-case (progn (logical-preflight-spool spool) nil)
                                 (error () t))))
                 (close-logical-spool spool)))
             (let ((*query-temp-file-limit-bytes* nil)
                   (spool (make-logical-spool)))
               (unwind-protect
                    (progn
                      (logical-spool-append spool event)
                      (logical-spool-seal spool)
                      (file-position (logical-spool-stream spool) 8)
                      (write-byte 99 (logical-spool-stream spool))
                      (finish-output (logical-spool-stream spool))
                      (rove:ok (handler-case (progn (logical-spool-events-in-order spool) nil)
                                 (error () t))))
                 (close-logical-spool spool)))
             (rove:ok (null (uiop:directory-files directory))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-spool-quota-after-former-transaction-limit
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-quota-large-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (event (logical-encode-change
                   (logical-test-change :insert 7 701
                                        :new-values (vector 1 2 (make-string 1048576 :initial-element #\x)))))
           (*query-temp-file-limit-bytes* (* 66 (+ 8 (length event))))
           (spool (make-logical-spool)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (dotimes (i 66) (logical-spool-append spool event))
             (rove:ok (> (logical-spool-bytes spool) +max-logical-wal-transaction-bytes+))
             (rove:ok (= 66 (logical-spool-count spool)))
             (rove:ok (signals-sqlstate-p "53400" (logical-spool-append spool event)))
             (rove:ok (logical-spool-failed-p spool))
             (rove:ok (= 66 (logical-spool-count spool)))
             (rove:ok (handler-case (progn (logical-preflight-spool spool) nil) (error () t))))
        (close-logical-spool spool)
        (rove:ok (null (uiop:directory-files directory)))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(cl-spec:defproperty logical-row-encoder-checks-images-before-output
    ((kind (range integer 0 2)) (mask (range integer 0 3)) (identity (range integer 0 5)))
  (:about logical-encode-change)
  (:trials (:normal 216))
  (let* ((old (and (logbitp 0 mask) #(7 11 "old")))
         (new (and (logbitp 1 mask) #(8 12 "new")))
         (keys (nth identity '(nil (1) (3 1) (0) (4) (2 2))))
         (change (logical-test-change (nth kind '(:insert :update :delete)) 11 702
                                      :old-values old :new-values new :key-attnums keys))
         (images-ok (= mask (aref #(2 3 1) kind)))
         (valid (and images-ok (< identity 3)))
         (buffer (make-payload)))
    (handler-case
        (progn
          (logical-encode-change change buffer)
          (and valid
               (let ((decoded (logical-decode-change buffer)))
                 (and (equalp old (logical-change-old-values decoded))
                      (equalp new (logical-change-new-values decoded))
                      (equal keys (logical-change-key-attnums decoded))))))
      (error (c)
        (and (not valid) (zerop (length buffer))
             (equal (princ-to-string c)
                    (if images-ok
                        "logical row change has invalid replica-identity columns"
                        "logical row change has inconsistent old/new images")))))))

(rove:deftest test-row-image-and-identity-validation
    (unit-check-property 'logical-row-encoder-checks-images-before-output :seed 3626))

(rove:deftest test-logical-spool-outlives-query-and-ends-with-transaction
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-xact-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (*backend* (make-backend))
           (change (logical-test-change :insert 7 701 :new-values #(1 2 "owned")))
           (event (logical-encode-change change)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (with-query-temp-files
               (logical-capture-change *backend* change +max-logical-transaction-bytes+))
             (let ((spool (backend-logical-spool *backend*)))
               (rove:ok (= (length event) (backend-logical-change-bytes *backend*)))
               (rove:ok (probe-file (logical-spool-path spool)))
               (logical-spool-seal spool)
               (rove:ok (equalp (logical-spool-events-in-order spool) (list event)))
               (reset-backend-transaction *backend*)
               (rove:ok (zerop (backend-logical-change-bytes *backend*)))
               (rove:ok (null (backend-logical-spool *backend*)))
               (rove:ok (null (probe-file (logical-spool-path spool))))))
        (when (backend-logical-spool *backend*) (reset-backend-transaction *backend*))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-spool-cleanup-failure-retains-owner
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-cleanup-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (*query-temp-pending-cleanups* nil)
           (*backend* (make-backend))
           (change (logical-test-change :insert 7 701 :new-values #(1 2 "owned")))
           (original (symbol-function 'unlink-query-temp-file)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (logical-capture-change *backend* change +max-logical-transaction-bytes+)
             (let ((spool (backend-logical-spool *backend*)))
               (logical-spool-seal spool)
               (call-with-logical-spool-owner
                spool (lambda () (finish-query-temp-stream (logical-spool-stream spool) t))))
             (setf (symbol-function 'unlink-query-temp-file)
                   (lambda (path) (declare (ignore path)) (error "injected unlink failure")))
             (reset-backend-transaction *backend*)
             (rove:ok (null (backend-logical-spool *backend*)))
             (rove:ok (= 1 (getf (query-temp-pending-cleanup-status) :records)))
             (rove:ok (= 1 (length (uiop:directory-files directory))))
             (setf (symbol-function 'unlink-query-temp-file) original)
             (retry-pending-query-temp-cleanup)
             (rove:ok (zerop (getf (query-temp-pending-cleanup-status) :records)))
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'unlink-query-temp-file) original)
        (retry-pending-query-temp-cleanup)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-wal-record-count-bounds
    (rove:ok (= #xffffffff (logical-check-wal-record-count #xffffffff)))
  (rove:ok (handler-case (progn (logical-check-wal-record-count 0) nil) (error () t)))
  (rove:ok (handler-case (progn (logical-check-wal-record-count #x100000000) nil) (error () t))))

(rove:deftest test-logical-spool-wal-plan-boundaries
    (let* ((*logical-capture-memory-bytes* (* 64 1024 1024))
           (chunk-limit (- +wal-segment-size+ +wal-header-size+
                           +logical-change-chunk-header-size+ 4))
           (small (make-array 1 :element-type '(unsigned-byte 8) :initial-element 1))
           (exact (make-array chunk-limit :element-type '(unsigned-byte 8) :initial-element 2))
           (larger (make-array (1+ chunk-limit) :element-type '(unsigned-byte 8) :initial-element 3)))
      (let ((spool (make-logical-spool)))
        (unwind-protect
             (progn
               (logical-spool-append spool exact)
               (let ((plan (logical-preflight-spool spool)))
                 (rove:ok (eq (logical-wal-plan-mode plan) :chunk))
                 (rove:ok (= (logical-wal-plan-count plan) 1))))
          (close-logical-spool spool)))
      (let ((spool (make-logical-spool)))
        (unwind-protect
             (progn
               (logical-spool-append spool small)
               (logical-spool-append spool larger)
               (logical-spool-append spool small)
               (let ((plan (logical-preflight-spool spool)))
                 (rove:ok (eq (logical-wal-plan-mode plan) :fragment))
                 (rove:ok (= (logical-wal-plan-count plan) 4))
                 (let ((lengths nil))
                   (map-logical-wal-records plan
                                            (lambda (record end)
                                              (push (- end +logical-fragment-data-start+) lengths)
                                              (let ((count (wal-u32 record (+ +wal-header-size+ 8))))
                                                (rove:ok (= count 4)))))
                   (let ((piece (- +wal-segment-size+ +logical-fragment-data-start+)))
                     (rove:ok (equal (nreverse lengths) (list 1 piece (- (length larger) piece) 1)))))))
          (close-logical-spool spool)))
      (let ((spool (make-logical-spool)))
        (unwind-protect
             (progn
               (logical-spool-append spool small)
               (logical-spool-append spool exact)
               (let ((plan (logical-preflight-spool spool)))
                 (rove:ok (eq (logical-wal-plan-mode plan) :chunk))
                 (rove:ok (= (logical-wal-plan-count plan) 2))
                 (let ((lengths nil))
                   (map-logical-wal-records plan
                                            (lambda (record end)
                                              (push end lengths)
                                              (let ((events (wal-u32 record (+ +wal-header-size+ 8))))
                                                (rove:ok (= events 1)))))
                   (rove:ok (equal (nreverse lengths)
                                   (list (+ +logical-chunk-data-start+ 5) +wal-segment-size+))))))
          (close-logical-spool spool)))))

(rove:deftest test-logical-encoder-stream-matches-vector
    (let* ((text (concatenate 'string (make-string 4095 :initial-element #\a) "🙂é"))
           (change (logical-test-change :update 7 701 :old-values (vector 1 2 text)
                                                      :new-values (vector 3 4 text)))
           (expected (logical-encode-change change))
           (actual (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
      (logical-encode-change change
                             (lambda (part)
                               (if (integerp part)
                                   (vector-push-extend part actual)
                                   (loop for byte across part do (vector-push-extend byte actual)))))
      (rove:ok (equalp actual expected))
      (rove:ok (equalp (logical-change-new-values (logical-decode-change actual))
                       (vector 3 4 text)))))

(rove:deftest logical-encoding-checksum-composes-across-block-boundaries
    (let* ((bytes (make-array 6150 :element-type '(unsigned-byte 8)))
           (split '(0 1 4 1027 2051 6150)))
      (dotimes (index (length bytes))
        (setf (aref bytes index) (logand (+ index (ash index -4)) #xff)))
      (multiple-value-bind (sink metrics) (logical-encoding-sink (length bytes))
        (funcall sink (aref bytes 0))
        (loop for (start end) on (cdr split) while end
              do (funcall sink (subseq bytes start end)))
        (multiple-value-bind (size crc) (funcall metrics)
          (rove:ok (= size (length bytes)))
          (rove:ok (= crc (wal-crc32 bytes)))))))

(rove:deftest logical-utf8-stream-bulk-writes-preserve-chunk-boundaries
    (let* ((body (make-string 12319 :initial-element #\a))
           (start 7)
           (end (- (length body) 11)))
      (loop for index from start below end by 97
            do (setf (char body index) #\🙂))
      (loop for index in (list (+ start 4094) (+ start 4095) (+ start 8191))
            do (setf (char body index) #\é))
      (labels ((encode (bulk-p)
                 (let* ((blocks nil)
                        (stream (make-instance 'utf8-output-stream
                                               :buffer (lambda (octets) (push octets blocks)))))
                   (write-char #\あ stream)
                   (if bulk-p
                       (rove:ok (eq body (write-string body stream :start start :end end)))
                       (loop for index from start below end
                             do (write-char (char body index) stream)))
                   (write-string "" stream)
                   (write-char #\! stream)
                   (flush-utf8-output stream)
                   (values (nreverse blocks) (utf8-output-size stream)))))
        (multiple-value-bind (bulk bulk-size) (encode t)
          (multiple-value-bind (single single-size) (encode nil)
            (rove:ok (equalp bulk single))
            (rove:ok (= bulk-size single-size (reduce #'+ bulk :key #'length)))
            (rove:ok (> (length bulk) 3)))))))

(rove:deftest logical-utf8-string-writes-retain-subclass-validation
    (let ((query (make-instance 'pg-client-query-output-stream :buffer nil))
          (array (make-instance 'sql-array-jsonb-count-stream :buffer nil :limit 1)))
      (rove:ok (rove:signals (write-string (concatenate 'string "SELECT " (string (code-char 0))) query)
                             'error))
      (rove:ok (signals-sqlstate-p "54000" (write-string (make-string 5000 :initial-element #\x) array)))))

(rove:deftest bytea-text-streaming-preserves-hex-and-escape-frames
    (let ((bytes (make-array 5003 :element-type '(unsigned-byte 8))))
      (dotimes (index (length bytes))
        (setf (aref bytes index) (logand index #xff)))
      (dolist (mode '("hex" "escape"))
        (let* ((expected
                 (with-output-to-string (out)
                   (unless (equal mode "escape") (write-string "\\x" out))
                   (loop for byte across bytes
                         do (cond ((equal mode "hex")
                                   (write-string (string-downcase (format nil "~2,'0X" byte)) out))
                                  ((= byte 92) (write-string "\\\\" out))
                                  ((<= 32 byte 126) (write-char (code-char byte) out))
                                  (t (format out "\\~3,'0O" byte))))))
               (octets (string->bytes expected))
               (received (make-array 0 :element-type '(unsigned-byte 8)
                                       :adjustable t :fill-pointer 0)))
          (rove:ok (string= expected (sql-bytea-output bytes mode)))
          (multiple-value-bind (size crc)
              (select-row-utf8-write
               (lambda (stream) (select-write-bytea-text stream bytes mode))
               (lambda (chunk)
                 (loop for byte across chunk do (vector-push-extend byte received))))
            (rove:ok (= size (length octets)))
            (rove:ok (= crc (wal-crc32 octets)))
            (rove:ok (equalp received octets)))))))

(rove:deftest test-logical-spool-append-change-boundaries
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-encode-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (change (logical-test-change :insert 7 701 :new-values (vector 1 2 "hello🙂")))
           (expected (logical-encode-change change))
           (size (length expected)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (multiple-value-bind (sink metrics) (logical-encoding-sink size)
               (logical-encode-change change sink)
               (multiple-value-bind (actual-size crc) (funcall metrics)
                 (rove:ok (= actual-size size))
                 (rove:ok (= crc (wal-crc32 expected)))))
             (let ((spool (make-logical-spool)))
               (unwind-protect
                    (progn
                      (rove:ok (= (logical-spool-append-change spool change size) size))
                      (rove:ok (probe-file (logical-spool-path spool)))
                      (logical-spool-seal spool)
                      (rove:ok (equalp (logical-spool-events-in-order spool) (list expected))))
                 (close-logical-spool spool)))
             (let ((spool (make-logical-spool)))
               (unwind-protect
                    (progn
                      (rove:ok (signals-sqlstate-p "54000" (logical-spool-append-change spool change (1- size))))
                      (rove:ok (logical-spool-failed-p spool))
                      (rove:ok (zerop (logical-spool-count spool))))
                 (close-logical-spool spool)))
             (rove:ok (null (uiop:directory-files directory))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-one-event-still-has-a-size-limit
    (let* ((spool (make-logical-spool))
           (change (logical-test-change :insert 7 701
                                        :new-values (vector 1 2
                                                            (make-string +max-logical-event-bytes+
                                                                         :initial-element #\x)))))
      (unwind-protect
           (progn
             (rove:ok (signals-sqlstate-p "54000" (logical-spool-append-change spool change +max-logical-event-bytes+)))
             (rove:ok (zerop (logical-spool-count spool)))
             (rove:ok (logical-spool-failed-p spool))
             (rove:ok (handler-case (progn (logical-preflight-spool spool) nil) (error () t))))
        (close-logical-spool spool))))

(rove:deftest test-logical-encoder-stream-bytea-and-jsonb
    (dolist (case (list (list :bytea (make-array 256 :element-type '(unsigned-byte 8)
                                                     :initial-contents (loop for i below 256 collect i)))
                        (list :jsonb (sql-jsonb-input "{\"a\":[null,\"🙂\",1.00]}"))))
      (let* ((event (logical-test-change :insert 7 701 :new-values (vector 1 2 (second case))))
             (actual (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
        (setf (getf (third (logical-change-columns event)) :type) (first case)
              (getf (third (logical-change-columns event)) :typmod) -1)
        (let ((expected (logical-encode-change event)))
          (logical-encode-change event
                                 (lambda (part)
                                   (if (integerp part)
                                       (vector-push-extend part actual)
                                       (loop for byte across part do (vector-push-extend byte actual)))))
          (rove:ok (equalp expected actual))))))

(rove:deftest test-logical-jsonb-bounded-utf8-output
    (let* ((large (concatenate 'string (make-string 4095 :initial-element #\a)
                               "🙂" (make-string 5000 :initial-element #\Newline)))
           (value (sql-jsonb-input
                   (with-output-to-string (out)
                     (write-string "{\"nested\":[1.00," out)
                     (sql-json-write-string large out)
                     (write-string "]}" out))))
           (expected (sb-ext:string-to-octets (sql-jsonb-output value) :external-format :utf-8))
           (actual (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
           (largest 0))
      (flet ((emit (part)
               (if (integerp part)
                   (vector-push-extend part actual)
                   (progn (setf largest (max largest (length part)))
                          (loop for byte across part do (vector-push-extend byte actual))))))
        (logical-write-value #'emit :jsonb value)
        (rove:ok (= (aref actual 0) 17))
        (rove:ok (= (length expected)
                    (loop for i below 4 sum (ash (aref actual (1+ i)) (* 8 i)))))
        (rove:ok (equalp expected (subseq actual 5)))
        (rove:ok (< 0 largest (length expected)))
        (rove:ok (<= largest (* 4096 4)))
        (setf (fill-pointer actual) 0 largest 0)
        (pgoutput-emit-text-value #'emit value :jsonb)
        (rove:ok (= (length expected) (bytes-to-u32 actual 0)))
        (rove:ok (equalp expected (subseq actual 4)))
        (rove:ok (< 0 largest (length expected)))
        (rove:ok (<= largest (* 4096 4))))))

(rove:deftest test-logical-spool-detects-change-between-passes
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-mutation-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (change (logical-test-change :insert 7 701 :new-values (vector 1 2 (copy-seq "hello"))))
           (*logical-spool-test-after-measure*
             (lambda (item) (setf (char (aref (logical-change-new-values item) 2) 0) #\H)))
           (spool (make-logical-spool)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (rove:ok (handler-case (progn (logical-spool-append-change spool change 10000) nil)
                        (error (condition)
                          (search "logical event changed during encoding" (princ-to-string condition)))))
             (rove:ok (probe-file (logical-spool-path spool)))
             (rove:ok (char= (char (aref (logical-change-new-values change) 2) 0) #\H))
             (rove:ok (logical-spool-failed-p spool))
             (rove:ok (zerop (logical-spool-count spool)))
             (rove:ok (zerop (logical-spool-bytes spool)))
             (rove:ok (handler-case (progn (logical-spool-seal spool) nil) (error () t)))
             (close-logical-spool spool)
             (rove:ok (null (uiop:directory-files directory))))
        (close-logical-spool spool)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest spool-sealing-retains-savepoint-order
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 65536)
           (spool (make-logical-spool)))
      (unwind-protect
           (flet ((add (n)
                    (logical-spool-append spool (make-array 1 :element-type '(unsigned-byte 8)
                                                              :initial-element n)))
                  (events ()
                    (mapcar (lambda (event) (aref event 0)) (logical-spool-events-in-order spool))))
             (add 1)
             (add 2)
             (let ((open (capture-logical-spool-checkpoint spool)))
               (add 3)
               (logical-spool-seal spool)
               (let ((sealed (capture-logical-spool-checkpoint spool)))
                 (logical-spool-seal spool)
                 (rove:ok (equal (events) '(1 2 3)))
                 (setf spool (restore-logical-spool-checkpoint spool open))
                 (rove:ok (equal (events) '(1 2)))
                 (setf spool (restore-logical-spool-checkpoint spool sealed))
                 (rove:ok (equal (events) '(1 2 3)))
                 (call-with-logical-spool-owner spool (lambda () (logical-spool-ensure-file spool)))
                 (rove:ok (equal (events) '(1 2 3))))))
        (close-logical-spool spool))))

(rove:deftest spilled-wal-event-withholds-last-fragment-on-late-corruption
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 0)
           (spool (make-logical-spool))
           (pieces 0))
      (unwind-protect
           (progn
             ;; The last byte must still be unread at the first fragment boundary.
             (logical-spool-append spool (make-array (+ +wal-segment-size+ 65537)
                                                     :element-type '(unsigned-byte 8) :initial-element 7))
             (let* ((plan (logical-preflight-spool spool))
                    (stream (logical-spool-stream spool)))
               (flet ((emit (buffer end)
                        (declare (ignore buffer))
                        (incf pieces)
                        (when (= pieces 1)
                          (assert (= end +wal-segment-size+))
                          (let ((resume (file-position stream)))
                            (assert (< resume (1- (file-length stream))))
                            (assert (file-position stream (1- (file-length stream))))
                            (write-byte 8 stream)
                            (finish-output stream)
                            (assert (file-position stream resume))))))
                 (rove:ok (handler-case (progn (map-logical-wal-records plan #'emit) nil)
                            (error (condition) (search "checksum mismatch" (princ-to-string condition))))))
               (rove:ok (= pieces 1))
               (rove:ok (logical-spool-failed-p spool))))
        (close-logical-spool spool))))

(rove:deftest open-event-spool-rejects-readers-without-losing-writes
    (dolist (visit (list (lambda (spool) (logical-spool-map-events spool #'identity))
                         (lambda (spool) (call-with-logical-spool-reader spool 16 #'identity))
                         (lambda (spool) (call-with-logical-spool-frames spool #'identity #'identity))))
      (let ((spool (make-logical-spool))
            (event (make-array 3 :element-type '(unsigned-byte 8) :initial-element 7)))
        (unwind-protect
             (progn
               (logical-spool-append spool event)
               (rove:ok (rove:signals (funcall visit spool) 'simple-error))
               (rove:ok (not (logical-spool-visiting-p spool)))
               (rove:ok (not (logical-spool-failed-p spool)))
               (logical-spool-append spool (subseq event 0 1))
               (logical-spool-seal spool)
               (rove:ok (equalp (logical-spool-events-in-order spool) '(#(7 7 7) #(7)))))
          (close-logical-spool spool)))))

(rove:deftest spool-guard-distinguishes-rejection-and-partial-visits
    (dolist (mode '(:count :extent :exit :encode))
      (let* ((*logical-capture-memory-bytes* 65536)
             (spool (make-logical-spool))
             (seen 0))
        (unwind-protect
             (progn
               (rove:ok (rove:signals (logical-spool-append spool #()) 'simple-error))
               (rove:ok (not (logical-spool-failed-p spool)))
               (logical-spool-append spool (make-array 3 :element-type '(unsigned-byte 8)
                                                         :initial-element 7))
               (case mode
                 (:encode
                  (rove:ok
                   (eq :exited
                       (catch 'stop
                         (logical-spool-append-change
                          spool (logical-test-change :insert 7 701 :new-values #(1 2 "x"))
                          +max-logical-event-bytes+
                          :after-measure (lambda (n) (declare (ignore n)) (throw 'stop :exited))))))
                  (rove:ok (= (logical-spool-count spool) 1)))
                 (t
                  (logical-spool-seal spool)
                  (case mode
                    (:count (incf (logical-spool-count spool)))
                    (:extent (incf (logical-spool-bytes spool))))
                  (flet ((visit ()
                           (logical-spool-map-event-blocks
                            spool (lambda (length) (declare (ignore length)) (incf seen))
                            (lambda (bytes start end)
                              (declare (ignore bytes start end))
                              (throw 'stop :exited))
                            (lambda () (error "unreachable event end")))))
                    (if (eq mode :exit)
                        (rove:ok (eq :exited (catch 'stop (visit))))
                        (rove:ok (rove:signals (catch 'stop (visit)) 'simple-error))))
                  (rove:ok (= seen (if (eq mode :exit) 1 0)))))
               (rove:ok (logical-spool-failed-p spool))
               (rove:ok (not (logical-spool-visiting-p spool)))
               (rove:ok (rove:signals (logical-spool-seal spool) 'simple-error)))
          (close-logical-spool spool)))))

(rove:deftest test-logical-spool-bounded-block-reader
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-blocks-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (event (make-array 1000 :element-type '(unsigned-byte 8)
                                   :initial-contents (loop for i below 1000 collect (mod i 256))))
           (second (make-array 513 :element-type '(unsigned-byte 8) :initial-element 42))
           (spool (make-logical-spool))
           (actual (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
           (starts '()) (ends 0) (maximum 0))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (logical-spool-append spool event)
             (logical-spool-append spool second)
             (logical-spool-seal spool)
             (logical-spool-map-event-blocks
              spool (lambda (size) (push size starts))
              (lambda (bytes start end)
                (setf maximum (max maximum (- end start)))
                (loop for i from start below end do (vector-push-extend (aref bytes i) actual)))
              (lambda () (incf ends)) :block-size 127)
             (rove:ok (equal (nreverse starts) '(1000 513)))
             (rove:ok (= ends 2))
             (rove:ok (<= maximum 127))
             (rove:ok (equalp actual (concatenate '(vector (unsigned-byte 8)) event second)))
             (file-position (logical-spool-stream spool) 18)
             (write-byte 99 (logical-spool-stream spool))
             (finish-output (logical-spool-stream spool))
             (rove:ok (handler-case
                          (progn (logical-spool-map-event-blocks spool (lambda (size) (declare (ignore size)))
                                                                 (lambda (bytes start end) (declare (ignore bytes start end)))
                                                                 (lambda ()) :block-size 127) nil)
                        (error (condition) (search "checksum mismatch" (princ-to-string condition)))))
             (rove:ok (logical-spool-failed-p spool)))
        (close-logical-spool spool)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(cl-spec:defproperty spool-prefix-preserves-order
    ((limit (range integer 0 24)) (size (range integer 1 7)))
  (:about logical-spool-append)
  (:trials (:normal 40))
  (let* ((*query-temp-directory* (uiop:temporary-directory))
         (*logical-capture-memory-bytes* 0)
         (spool (make-logical-spool))
         (lengths (list 3 size 5 1 4 size))
         (expected (loop for n in lengths for marker from 1
                         collect (make-list n :initial-element marker)))
         (kept (loop for n in lengths sum n into bytes
                     while (<= bytes limit) count t)))
    (unwind-protect
         (progn
           (loop for n in lengths for marker from 1
                 for event = (make-array n :element-type '(unsigned-byte 8)
                                           :initial-element marker)
                 do (logical-spool-append spool event :resident-prefix-bytes limit)
                    (when (logical-spool-stream spool) (fill event 0)))
           (logical-spool-seal spool)
           (and (= kept (length (logical-spool-events spool)))
                (if (< kept (length lengths))
                    (= (file-length (logical-spool-stream spool))
                       (loop for n in (nthcdr kept lengths) sum (+ 8 n)))
                    (null (logical-spool-stream spool)))
                (loop for reuse in '(t nil)
                      always (let ((seen nil))
                               (logical-spool-map-events
                                spool (lambda (event) (push (coerce event 'list) seen))
                                :reuse-buffer-p reuse)
                               (equal expected (nreverse seen))))))
      (close-logical-spool spool))))

(rove:deftest spool-prefix-order-and-corruption
    (unit-check-property 'spool-prefix-preserves-order)
  (dolist (corrupt '(:prefix :suffix))
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 0)
           (spool (make-logical-spool)))
      (unwind-protect
           (progn
             (dolist (byte '(7 9))
               (logical-spool-append
                spool (make-array 3 :element-type '(unsigned-byte 8) :initial-element byte)
                :resident-prefix-bytes 3))
             (logical-spool-seal spool)
             (let ((stream (logical-spool-stream spool)) (seen nil))
               (rove:ok (handler-case
                            (logical-spool-map-event-cursors
                             spool (lambda (cursor) (push cursor seen)))
                          (error (condition) (search "requires ordered event visits"
                                                     (princ-to-string condition)))))
               (rove:ok (null seen))
               (logical-spool-map-events spool #'identity)
               (ecase corrupt
                 (:prefix (setf (aref (first (logical-spool-events spool)) 0) 0))
                 (:suffix
                  (file-position stream 8)
                  (write-byte 0 stream)
                  (finish-output stream)))
               (rove:ok (handler-case
                            (logical-spool-map-events
                             spool (lambda (event) (push (aref event 0) seen)))
                          (error (condition) (search "checksum mismatch" (princ-to-string condition)))))
               (rove:ok (equal seen (when (eq corrupt :suffix) '(7))))
               (rove:ok (logical-spool-failed-p spool))))
        (close-logical-spool spool)))))

(rove:deftest test-logical-spool-borrowed-event-buffer
    (let* ((directory (merge-pathnames
                       (format nil "pg-borrowed-spool-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 1)
           (contents '((1 2) (3 4) (5 6) (7)))
           (spool (make-logical-spool))
           (previous nil)
           (reused nil)
           (observed nil)
           (owned nil))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (dolist (bytes contents)
               (logical-spool-append
                spool (make-array (length bytes) :element-type '(unsigned-byte 8)
                                                 :initial-contents bytes)))
             (logical-spool-seal spool)
             (rove:ok (streamp (logical-spool-stream spool)))
             (logical-spool-map-events
              spool
              (lambda (event)
                (push (coerce event 'list) observed)
                (push (eq previous event) reused)
                (setf previous event))
              :reuse-buffer-p t)
             (rove:ok (equal (nreverse observed) contents))
             (rove:ok (equal (nreverse reused) '(nil t t nil)))
             (logical-spool-map-events spool (lambda (event) (push event owned)))
             (rove:ok (equal (mapcar (lambda (event) (coerce event 'list))
                                     (nreverse owned))
                             contents)))
        (close-logical-spool spool)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-spool-cursors-verify-and-expire
    (let* ((directory (merge-pathnames
                       (format nil "pg-cursor-visit-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 1)
           (text-value (make-string 200000 :initial-element #\x))
           (first (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values (vector 1 2 text-value))))
           (second (logical-encode-change
                    (logical-test-change :insert 7 701 :new-values #(3 4 "tail"))))
           (spool (make-logical-spool))
           (values nil) (retained nil) (nested nil))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (logical-spool-append spool first)
             (logical-spool-append spool second)
             (logical-spool-seal spool)
             (logical-spool-map-event-cursors
              spool
              (lambda (cursor)
                (rove:ok (streamp (logical-cursor-stream cursor)))
                (setf retained cursor)
                (push (logical-change-new-values (logical-decode-change-from-cursor cursor)) values)
                (setf nested
                      (handler-case
                          (progn (logical-spool-map-events spool #'identity) nil)
                        (error (condition) (search "already being visited" (princ-to-string condition)))))
                (rove:ok (handler-case (progn (close-logical-spool spool) nil)
                           (error (condition) (search "already being visited" (princ-to-string condition)))))))
             (rove:ok nested)
             (rove:ok (equalp (nreverse values) (list (vector 1 2 text-value) #(3 4 "tail"))))
             (rove:ok (handler-case (progn (logical-read-u8 retained) nil) (error () t)))
             (rove:ok (not (logical-spool-failed-p spool))))
        (close-logical-spool spool)
        (rove:ok (null (uiop:directory-files directory)))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-spool-cursor-corruption-and-bounds
    (let* ((directory (merge-pathnames
                       (format nil "pg-cursor-fault-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 1)
           (event (logical-encode-change
                   (logical-test-change :insert 7 701
                                        :new-values (vector 1 2 (make-string 200000 :initial-element #\x)))))
           (spool (make-logical-spool)) (calls 0))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (logical-spool-append spool event)
             (logical-spool-seal spool)
             (let ((stream (logical-spool-stream spool)))
               (file-position stream (+ 8 100000))
               (write-byte 99 stream)
               (finish-output stream))
             (rove:ok
              (handler-case
                  (progn (logical-spool-map-event-cursors
                          spool (lambda (cursor) (declare (ignore cursor)) (incf calls))) nil)
                (error (condition) (search "checksum mismatch" (princ-to-string condition)))))
             (rove:ok (zerop calls))
             (rove:ok (logical-spool-failed-p spool))
             (close-logical-spool spool)
             (setf spool (make-logical-spool))
             (logical-spool-append spool event)
             (logical-spool-seal spool)
             (rove:ok
              (handler-case
                  (progn (logical-spool-map-event-cursors spool (lambda (cursor) (logical-read-u8 cursor))) nil)
                (error (condition) (search "did not consume" (princ-to-string condition)))))
             (rove:ok (logical-spool-failed-p spool)))
        (close-logical-spool spool)
        (rove:ok (null (uiop:directory-files directory)))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-spool-memory-cursor-bounds
    (let* ((*logical-capture-memory-bytes* 1024)
           (spool (make-logical-spool))
           (events nil) (retained nil))
      (unwind-protect
           (progn
             (logical-spool-append spool (make-array 2 :element-type '(unsigned-byte 8)
                                                       :initial-contents '(1 2)))
             (logical-spool-append spool (make-array 1 :element-type '(unsigned-byte 8)
                                                       :initial-contents '(3)))
             (logical-spool-seal spool)
             (logical-spool-map-event-cursors
              spool
              (lambda (cursor)
                (setf retained cursor)
                (let* ((length (logical-cursor-limit cursor))
                       (bytes (logical-read-octets cursor length)))
                  (rove:ok (handler-case (progn (logical-read-u8 cursor) nil) (error () t)))
                  (push bytes events))))
             (rove:ok (equalp (nreverse events) (list #(1 2) #(3))))
             (rove:ok (handler-case (progn (logical-read-u8 retained) nil) (error () t))))
        (close-logical-spool spool))))

(rove:deftest test-logical-spool-concurrent-visitor-rejected
    (let* ((*logical-capture-memory-bytes* 1024)
           (spool (make-logical-spool))
           (entered (sb-thread:make-semaphore :count 0))
           (release (sb-thread:make-semaphore :count 0))
           (thread nil))
      (unwind-protect
           (progn
             (logical-spool-append spool (make-array 1 :element-type '(unsigned-byte 8)
                                                       :initial-contents '(7)))
             (logical-spool-seal spool)
             (setf thread
                   (sb-thread:make-thread
                    (lambda ()
                      (logical-spool-map-event-cursors
                       spool
                       (lambda (cursor)
                         (sb-thread:signal-semaphore entered)
                         (sb-thread:wait-on-semaphore release)
                         (logical-read-u8 cursor))))))
             (rove:ok (sb-thread:wait-on-semaphore entered :timeout 5))
             (rove:ok (handler-case (progn (logical-spool-map-events spool #'identity) nil)
                        (error (condition) (search "already being visited" (princ-to-string condition)))))
             (sb-thread:signal-semaphore release)
             (sb-thread:join-thread thread)
             (setf thread nil)
             (rove:ok (not (logical-spool-failed-p spool))))
        (when thread
          (sb-thread:signal-semaphore release)
          (sb-thread:join-thread thread))
        (close-logical-spool spool))))

(rove:deftest test-logical-spool-cursor-callback-remains-interruptible
    (let* ((*logical-capture-memory-bytes* 1024)
           (spool (make-logical-spool))
           (entered (sb-thread:make-semaphore :count 0))
           (release (sb-thread:make-semaphore :count 0))
           (thread nil) (retained nil))
      (unwind-protect
           (progn
             (logical-spool-append spool (make-array 1 :element-type '(unsigned-byte 8)
                                                       :initial-contents '(7)))
             (logical-spool-seal spool)
             (setf thread
                   (sb-thread:make-thread
                    (lambda ()
                      (handler-case
                          (progn
                            (logical-spool-map-event-cursors
                             spool
                             (lambda (cursor)
                               (setf retained cursor)
                               (rove:ok sb-sys:*interrupts-enabled*)
                               (sb-thread:signal-semaphore entered)
                               (sb-thread:wait-on-semaphore release)
                               (logical-read-u8 cursor)))
                            :completed)
                        (error (condition)
                          (if (search "injected visitor interrupt" (princ-to-string condition))
                              :interrupted :unexpected))))))
             (rove:ok (sb-thread:wait-on-semaphore entered :timeout 5))
             (sb-thread:interrupt-thread thread (lambda () (error "injected visitor interrupt")))
             (let ((result (sb-thread:join-thread thread :timeout 2 :default :timed-out)))
               (when (eq result :timed-out)
                 (sb-thread:signal-semaphore release)
                 (sb-thread:join-thread thread))
               (setf thread nil)
               (rove:ok (eq :interrupted result)))
             (rove:ok (logical-spool-failed-p spool))
             (rove:ok (handler-case (progn (logical-read-u8 retained) nil) (error () t))))
        (when thread
          (sb-thread:signal-semaphore release)
          (sb-thread:join-thread thread))
        (close-logical-spool spool))))

(rove:deftest test-logical-spool-cursor-respects-outer-interrupt-mask
    (let* ((*logical-capture-memory-bytes* 1024)
           (spool (make-logical-spool))
           (was-masked nil))
      (unwind-protect
           (progn
             (logical-spool-append spool (make-array 1 :element-type '(unsigned-byte 8)
                                                       :initial-contents '(7)))
             (logical-spool-seal spool)
             (sb-sys:without-interrupts
               (logical-spool-map-event-cursors
                spool (lambda (cursor)
                        (setf was-masked (not sb-sys:*interrupts-enabled*))
                        (logical-read-u8 cursor))))
             (rove:ok was-masked))
        (close-logical-spool spool))))

(rove:deftest test-logical-spool-cursor-framing-and-unwind
    (let* ((directory (merge-pathnames
                       (format nil "pg-cursor-frame-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (event (make-array 1024 :element-type '(unsigned-byte 8) :initial-element 7)))
      (ensure-directories-exist directory)
      (unwind-protect
           (dolist (mode '(:header :payload :length :trailing :seek :unwind))
             (let ((spool (make-logical-spool)) (calls 0) (retained nil))
               (unwind-protect
                    (progn
                      (logical-spool-append spool event)
                      (logical-spool-seal spool)
                      (let ((stream (logical-spool-stream spool)))
                        (case mode
                          (:header (sb-posix:ftruncate (sb-sys:fd-stream-fd stream) 4))
                          (:payload (sb-posix:ftruncate (sb-sys:fd-stream-fd stream) (+ 8 1023)))
                          (:length (file-position stream 0)
                           (write-byte 255 stream)
                           (write-byte 255 stream)
                           (write-byte 255 stream)
                           (write-byte 127 stream)
                           (finish-output stream))
                          (:trailing (file-position stream (+ 8 1024))
                           (write-byte 9 stream)
                           (finish-output stream))))
                      (if (eq mode :unwind)
                          (rove:ok
                           (eq :escaped
                               (block escaped
                                 (logical-spool-map-event-cursors
                                  spool (lambda (cursor)
                                          (setf retained cursor)
                                          (return-from escaped :escaped)))
                                 :not-escaped)))
                          (rove:ok
                           (handler-case
                               (progn
                                 (logical-spool-map-event-cursors
                                  spool (lambda (cursor)
                                          (incf calls)
                                          (setf retained cursor)
                                          (logical-read-octets cursor 1024)
                                          (when (eq mode :seek)
                                            (file-position (logical-cursor-stream cursor) 0))))
                                 nil)
                             (error () t))))
                      (rove:ok (logical-spool-failed-p spool))
                      (when (member mode '(:header :payload :length))
                        (rove:ok (zerop calls)))
                      (when retained
                        (rove:ok (handler-case (progn (logical-read-u8 retained) nil) (error () t)))))
                 (close-logical-spool spool))))
        (rove:ok (null (uiop:directory-files directory)))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(cl-spec:defproperty logical-wal-records-match-materialized-events
    ((size (range integer 1 257)) (seed (range integer 0 255)) (flags (range integer 0 3)))
  (:about logical-preflight-spool map-logical-wal-records)
  (:trials (:normal 64))
  (let* ((*query-temp-directory* (uiop:temporary-directory))
         (*logical-capture-memory-bytes* (if (logbitp 0 flags) 0 +wal-segment-size+))
         (fragments (logbitp 1 flags))
         (events (loop for n in (list 3 size 1 (+ 65535 size) 5)
                       for k from seed
                       collect (make-array n :element-type '(unsigned-byte 8)
                                             :initial-element (logand k 255))))
         (expected (if fragments
                       (loop for fragment in (logical-plan-event-fragments
                                              events +wal-segment-size+ +max-logical-event-bytes+)
                             for index from 0
                             collect (logical-encode-fragment index (length events) fragment))
                       (list (logical-encode-chunk 0 1 events))))
         (spool (make-logical-spool))
         (first-buffer nil))
    (unwind-protect
         (progn
           (dolist (event events) (logical-spool-append spool event))
           (map-logical-wal-records
            (logical-preflight-spool spool :force-fragments fragments)
            (lambda (record end)
              (let ((reference (pop expected)))
                (unless first-buffer (setf first-buffer record))
                (assert (and reference (eq record first-buffer)
                             (= (length reference) (- end +wal-header-size+))
                             (null (mismatch record reference :start1 +wal-header-size+ :end1 end))))
                ;; WAL overwrites the reserved header. Poison the rest too, to
                ;; catch unwritten fields when a shorter record reuses it.
                (fill record #xa5))))
           (null expected))
      (close-logical-spool spool))))

(rove:deftest logical-wal-record-framing-and-second-pass-checksum
    (unit-check-property 'logical-wal-records-match-materialized-events)
  (dolist (fragments '(nil t))
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*logical-capture-memory-bytes* 0)
           (spool (make-logical-spool))
           (published 0))
      (unwind-protect
           (progn
             (logical-spool-append spool (make-array 65537 :element-type '(unsigned-byte 8)
                                                           :initial-element 7))
             (let* ((plan (logical-preflight-spool spool :force-fragments fragments))
                    (stream (logical-spool-stream spool)))
               (rove:ok (file-position stream (1- (file-length stream))))
               (write-byte 8 stream)
               (finish-output stream)
               (rove:ok (rove:signals
                         (map-logical-wal-records plan
                                                  (lambda (record end)
                                                    (declare (ignore record end))
                                                    (incf published)))
                         'simple-error))
               (rove:ok (zerop published))
               (rove:ok (logical-spool-failed-p spool))))
        (close-logical-spool spool)))))

(rove:deftest test-logical-change-stream-backed-cursor
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-cursor-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (change (logical-test-change :update 7 701 :old-values #(1 2 "old🙂")
                                                      :new-values #(1 3 "new🙂")))
           (event (logical-encode-change change))
           (spool (make-logical-spool)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (logical-spool-append spool event)
             (logical-spool-seal spool)
             (file-position (logical-spool-stream spool) 8)
             (let* ((cursor (make-logical-cursor :stream (logical-spool-stream spool)
                                                 :size (length event)))
                    (decoded (logical-decode-change-from-cursor cursor)))
               (rove:ok (eq (logical-change-kind decoded) :update))
               (rove:ok (equalp (logical-change-old-values decoded) #(1 2 "old🙂")))
               (rove:ok (equalp (logical-change-new-values decoded) #(1 3 "new🙂")))
               (rove:ok (= (logical-cursor-offset cursor) (length event))))
             (file-position (logical-spool-stream spool) 8)
             (rove:ok (handler-case
                          (progn (logical-decode-change-from-cursor
                                  (make-logical-cursor :stream (logical-spool-stream spool)
                                                       :size (1- (length event)))) nil)
                        (error () t))))
        (close-logical-spool spool)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-stream-cursor-codec-equivalence
    (let* ((directory (merge-pathnames
                       (format nil "pg-logical-cursor-cases-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*logical-capture-memory-bytes* 0)
           (spool (make-logical-spool))
           (octets (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(0 128 255)))
           (binary (logical-test-change :insert 7 701 :new-values (vector -7 -9 octets)))
           (jsonb (logical-test-change :insert 7 702 :new-values (vector 4 5 (sql-jsonb-input "{\"a\":[1,true]}"))))
           (truncate (make-logical-change :kind :truncate :database-oid 7 :event-payload "(:tables (\"x\"))"))
           (events nil))
      (setf (getf (third (logical-change-columns binary)) :type) :bytea
            (getf (third (logical-change-columns binary)) :typmod) -1
            (getf (third (logical-change-columns jsonb)) :type) :jsonb
            (getf (third (logical-change-columns jsonb)) :typmod) -1
            events (mapcar #'logical-encode-change (list binary jsonb truncate)))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (dolist (event events) (logical-spool-append spool event))
             (logical-spool-seal spool)
             (file-position (logical-spool-stream spool) 0)
             (dolist (event events)
               (multiple-value-bind (size checksum)
                   (logical-spool-read-header (logical-spool-stream spool) +max-logical-event-bytes+)
                 (let* ((cursor (make-logical-cursor :stream (logical-spool-stream spool) :size size))
                        (decoded (logical-decode-change-from-cursor cursor)))
                   (rove:ok (= checksum (wal-crc32 event)))
                   (rove:ok (equalp (logical-encode-change decoded) event)))))
             (let ((stream (logical-spool-stream spool)))
               (rove:ok (handler-case
                            (progn (logical-read-u8 (make-logical-cursor :stream stream :size 1)) nil)
                          (error () t)))))
        (close-logical-spool spool)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-logical-validation-utf8-matches-sbcl
    (dolist (bytes '((0) (65 195 169) (240 159 153 130) (192 128) (224 128 128)
                     (237 160 128) (244 144 128 128) (245 128 128 128)
                     (226 130) (128) (255) (239 191 191)))
      (let* ((vector (make-array (length bytes) :element-type '(unsigned-byte 8) :initial-contents bytes))
             (reference (handler-case (stringp (sb-ext:octets-to-string vector :external-format :utf-8))
                          (error () nil)))
             (actual (handler-case (progn (logical-validate-utf8 (make-logical-cursor :bytes vector)
                                                                 (length vector)) t)
                       (error () nil))))
        (rove:ok (eq actual reference)))))

(rove:deftest test-logical-validation-discarded-fields
    (dolist (case (list (list :text (concatenate 'string "ą🙂" (make-string 70000 :initial-element #\x)))
                        (list :bytea (make-array 70000 :element-type '(unsigned-byte 8) :initial-element 255))))
      (let* ((event (logical-test-change :insert 7 701 :new-values (vector 1 2 (second case)))))
        (setf (getf (third (logical-change-columns event)) :type) (first case)
              (getf (third (logical-change-columns event)) :typmod) -1)
        (let* ((bytes (logical-encode-change event))
               (cursor (make-logical-cursor :bytes bytes)))
          (logical-validate-change-from-cursor cursor)
          (rove:ok (= (logical-cursor-offset cursor) (length bytes)))
          (rove:ok (equalp (logical-change-new-values (logical-decode-change bytes))
                           (logical-change-new-values event)))))))

(rove:deftest test-logical-recovery-validates-fragmented-values
    (let* ((change (logical-test-change :insert 7 701 :new-values #(1 2 "abc")))
           (good (logical-encode-change change))
           (bad-utf8 (copy-seq good))
           (bad-tag (copy-seq good))
           (truncated (subseq good 0 (1- (length good))))
           (binary (logical-test-change :insert 7 701
                                        :new-values (vector 1 2 (make-array 3 :element-type '(unsigned-byte 8)
                                                                              :initial-contents '(1 2 3)))))
           (truncated-binary nil))
      (setf (getf (third (logical-change-columns binary)) :type) :bytea
            (getf (third (logical-change-columns binary)) :typmod) -1)
      (let ((encoded (logical-encode-change binary)))
        (setf truncated-binary (subseq encoded 0 (1- (length encoded)))))
      (setf (aref bad-utf8 (1- (length bad-utf8))) #xff
            (aref bad-tag (- (length bad-tag) 8)) 15)
      (flet ((accepts (event)
               (let* ((*wal-recovery-group-active* t)
                      (*wal-recovery-logical-xid* nil)
                      (*wal-recovery-logical-chunk-count* nil)
                      (*wal-recovery-logical-next-chunk* 0)
                      (*wal-recovery-logical-bytes* 0)
                      (fragment (make-logical-fragment :event event :start 0 :end (length event)))
                      (record (make-wal-record :type +wal-record-logical-changes+ :xid 55
                                               :payload (logical-encode-fragment 0 1 fragment))))
                 (handler-case (progn (wal-recovery-accept-logical-change-chunk record)
                                      (wal-recovery-finish-logical-change-batch 55) t)
                   (error () nil)))))
        (rove:ok (accepts good))
        (rove:ok (not (accepts bad-utf8)))
        (rove:ok (not (accepts bad-tag)))
        (rove:ok (not (accepts truncated)))
        (rove:ok (not (accepts truncated-binary))))))

(rove:deftest test-logical-recovery-enforces-per-event-not-total
    (let* ((event (logical-encode-change
                   (logical-test-change :insert 7 701 :new-values #(1 2 "value"))))
           (size (length event))
           (assembler (make-logical-recovery-assembler size))
           (too-small (make-logical-recovery-assembler (1- size))))
      (unwind-protect
           (progn
             (logical-recovery-assembler-append assembler size 0 event)
             (logical-recovery-assembler-append assembler size 0 event)
             (rove:ok (= (* 2 size) (logical-recovery-assembler-bytes assembler)))
             (rove:ok (handler-case
                          (progn (logical-recovery-assembler-append too-small size 0 event) nil)
                        (error () t)))
             (rove:ok (zerop (logical-recovery-assembler-bytes too-small))))
        (logical-close-recovery-assembler assembler)
        (logical-close-recovery-assembler too-small))))
