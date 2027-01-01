;;;; logical-wire-tests.lisp -- Replication wire decoding, streamed queries, and row codecs.

(in-package #:pg)

(rove:deftest test-pgoutput-vector-row-operation-boundaries
    (let ((runtime (make-logical-subscription-runtime :transaction-open-p t)))
      (rove:ok (equalp (logical-pgoutput-read-operation runtime #(73 0 0 0 7 78 0 0))
                       (list #\I 7 #())))
      (rove:ok (equalp (logical-pgoutput-read-operation runtime #(85 0 0 0 7 78 0 0))
                       (list #\U 7 nil #() #\N)))
      (rove:ok (equalp (logical-pgoutput-read-operation runtime #(68 0 0 0 7 75 0 0))
                       (list #\D 7 #() #\K)))
      (rove:ok (equalp (logical-pgoutput-read-operation runtime #(68 0 0 0 7 79 0 0))
                       (list #\D 7 #() #\O)))
      ;; Validate the tag even when the runtime has no mapping for the relation.
      (rove:ok (rove:signals
                (logical-pgoutput-read-operation runtime #(68 0 0 0 7 78 0 0))
                'error))
      (dolist (payload '(#(73 0 0 0 7 78 0 0 1)
                         #(85 0 0 0 7 78 0 0 1)
                         #(68 0 0 0 7 75 0 0 1)
                         #(73 0 0 0 7 78 0)
                         #(85 0 0 0 7 78 0)
                         #(85 0 0 0 7 75 0 0 78 0)
                         #(85 0 0 0 7 75 0 0 78 0 0 1)
                         #(68 0 0 0 7 75 0)))
        (rove:ok (rove:signals (logical-pgoutput-read-operation runtime payload) 'error)))))

(rove:deftest test-pgoutput-operation-owns-vector-fields
    ;; logicalrep_write_insert and logicalrep_write_tuple field order.
    (let* ((payload (make-array 24 :element-type '(unsigned-byte 8)
                                   :initial-contents '(73 0 0 0 7 78 0 4
                                                       110 117 116 0 0 0 2 206 187
                                                       98 0 0 0 2 0 255)))
           (runtime (make-logical-subscription-runtime :transaction-open-p t)))
      (destructuring-bind (kind oid tuple) (logical-pgoutput-read-operation runtime payload)
        (fill payload 0)
        (rove:ok (char= kind #\I))
        (rove:ok (= oid 7))
        (rove:ok (= (length tuple) 4))
        (rove:ok (null (aref tuple 0)))
        (rove:ok (eq :unchanged-toast (aref tuple 1)))
        (rove:ok (string= "λ" (aref tuple 2)))
        (rove:ok (equalp #(0 255) (logical-binary-bytea-data (aref tuple 3)))))))

(rove:deftest test-logical-wire-cursor-applies-only-complete-frame
    (let* ((path (merge-pathnames (format nil "pg-wire-cursor-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (runtime (make-logical-subscription-runtime
                     :options (make-logical-subscription-options) :transaction-open-p t))
           (original (symbol-function 'logical-pgoutput-apply-operation))
           (seen nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-pgoutput-apply-operation)
                   (lambda (receiver operation) (declare (ignore receiver)) (push operation seen)))
             (dolist (extra '(nil t))
               (let* ((payload (make-payload))
                      (row #(73 0 0 0 7 78 0 0)))
                 (payload-push-byte payload (char-code #\w))
                 (dotimes (i 24) (payload-push-byte payload 0))
                 (payload-push payload row)
                 (when extra (payload-push-byte payload 1))
                 (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                              :if-exists :supersede :if-does-not-exist :create)
                   (write-byte (char-code #\d) stream)
                   (write-sequence (u32-to-bytes (+ 4 (length payload))) stream)
                   (write-sequence payload stream))
                 (let* ((stream (open path :element-type '(unsigned-byte 8)))
                        (client (make-pg-client :stream stream)))
                   (unwind-protect
                        (if extra
                            (rove:ok (handler-case (progn (logical-read-stream-operation runtime client) nil)
                                       (error () t)))
                            (logical-read-stream-operation runtime client))
                     (when (open-stream-p stream) (close stream))))))
             (rove:ok (equalp seen (list (list #\I 7 #())))))
        (setf (symbol-function 'logical-pgoutput-apply-operation) original)
        (when (probe-file path) (delete-file path)))))

(rove:deftest client-completed-frame-survives-apply-error
    (uiop:with-temporary-file (:stream stream :direction :io :element-type '(unsigned-byte 8))
      (let ((client (make-pg-client :stream stream))
            (payload (make-payload))
            (runtime (make-logical-subscription-runtime
                      :options (make-logical-subscription-options) :current-lsn 4)))
        (payload-push-byte payload (char-code #\w))
        (dotimes (i 3) (payload-push-u64 payload 0))
        (payload-push-byte payload (char-code #\B))
        (payload-push-u64 payload 3)
        (payload-push-u64 payload 0)
        (payload-push-u32 payload 1)
        (write-message stream #\d payload)
        (write-message stream #\Z #(73))
        (file-position stream 0)
        (rove:ok (handler-case (progn (logical-read-stream-operation runtime client) nil)
                   (simple-error (condition) (search "must advance" (princ-to-string condition)))))
        (rove:ok (open-stream-p stream))
        (rove:ok (equalp (list #\Z #(73) nil)
                         (multiple-value-list (pg-client-streamed-query-frame client nil)))))))

(rove:deftest test-logical-wire-error-response-preserves-sqlstate
    (let* ((path (merge-pathnames (format nil "pg-wire-error-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (payload (make-payload)))
      (unwind-protect
           (progn
             (payload-push-byte payload (char-code #\C))
             (payload-push-cstring payload "22011")
             (payload-push-byte payload (char-code #\M))
             (payload-push-cstring payload "failed")
             (payload-push-byte payload 0)
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (write-byte (char-code #\E) stream)
               (write-sequence (u32-to-bytes (+ 4 (length payload))) stream)
               (write-sequence payload stream))
             (let ((stream (open path :element-type '(unsigned-byte 8))))
               (rove:ok (handler-case
                            (progn (logical-read-stream-operation nil (make-pg-client :stream stream)) nil)
                          (pg-client-error (error) (string= "22011" (pg-client-error-sqlstate error)))))
               (rove:ok (not (open-stream-p stream)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-truncation-never-applies
    (let* ((path (merge-pathnames (format nil "pg-wire-short-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (runtime (make-logical-subscription-runtime
                     :options (make-logical-subscription-options) :transaction-open-p t))
           (frame (make-payload))
           (original (symbol-function 'logical-pgoutput-apply-operation))
           (calls 0))
      (unwind-protect
           (progn
             (payload-push-byte frame (char-code #\d))
             (payload-push frame (u32-to-bytes 37))
             (payload-push-byte frame (char-code #\w))
             (dotimes (i 24) (payload-push-byte frame 0))
             (payload-push frame #(73 0 0 0 7 78 0 0))
             (setf (symbol-function 'logical-pgoutput-apply-operation)
                   (lambda (&rest args) (declare (ignore args)) (incf calls)))
             (loop for end from 0 below (length frame) do
               (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                            :if-exists :supersede :if-does-not-exist :create)
                 (write-sequence frame stream :end end))
               (let ((stream (open path :element-type '(unsigned-byte 8))))
                 (rove:ok (handler-case
                              (progn (logical-read-stream-operation runtime (make-pg-client :stream stream)) nil)
                            (error () t)))
                 (rove:ok (not (open-stream-p stream)))))
             (rove:ok (zerop calls)))
        (setf (symbol-function 'logical-pgoutput-apply-operation) original)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-streamed-datarow-boundaries-and-values
    (let* ((path (merge-pathnames (format nil "pg-copy-row-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (columns (list (make-pg-client-column :name "a") (make-pg-client-column :name "b")
                          (make-pg-client-column :name "c")))
           (payload (make-payload)))
      (payload-push-u16 payload 3)
      (payload-push-u32 payload 4)
      (payload-push payload #(240 159 153 130))
      (payload-push-u32 payload #xffffffff)
      (payload-push-u32 payload 0)
      (unwind-protect
           (dolist (extra '(nil t))
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (write-byte (char-code #\D) stream)
               (write-sequence (u32-to-bytes (+ 4 (length payload) (if extra 1 0))) stream)
               (write-sequence payload stream)
               (when extra (write-byte 42 stream)))
             (let ((stream (open path :element-type '(unsigned-byte 8))))
               (unwind-protect
                    (if extra
                        (rove:ok (handler-case
                                     (progn (pg-client-streamed-query-frame
                                             (make-pg-client :stream stream) columns) nil)
                                   (error () t)))
                        (multiple-value-bind (kind row decoded)
                            (pg-client-streamed-query-frame (make-pg-client :stream stream) columns)
                          (rove:ok (and (char= kind #\D) decoded (equalp row #("🙂" nil ""))))))
                 (if extra (rove:ok (not (open-stream-p stream))) (close stream)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-streamed-datarow-rejects-corrupt-input
    (let ((path (merge-pathnames (format nil "pg-copy-bad-~d-~d" (sb-posix:getpid) (random 1000000))
                                 (uiop:temporary-directory)))
          (columns (list (make-pg-client-column :name "a"))))
      (unwind-protect
           (dolist (payload (list #(0 2) #(0 1 255 255 255 254)
                                  #(0 1 0 0 0 1 255) #(0 1 0 0 0 2 97)))
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (write-byte (char-code #\D) stream)
               (write-sequence (u32-to-bytes (+ 4 (length payload))) stream)
               (write-sequence payload stream))
             (let ((stream (open path :element-type '(unsigned-byte 8))))
               (rove:ok (handler-case
                            (progn (pg-client-streamed-query-frame (make-pg-client :stream stream) columns) nil)
                          (error () t)))
               (rove:ok (not (open-stream-p stream)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-streamed-query-rejects-row-before-callback
    (let* ((path (merge-pathnames (format nil "pg-copy-callback-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original (symbol-function 'pg-client-send-query))
           (description (make-payload)) (calls 0))
      (payload-push-u16 description 1)
      (payload-push-cstring description "a")
      (dotimes (i 6) (payload-push-byte description 0))
      (payload-push-u32 description 25)
      (payload-push-u16 description #xffff)
      (payload-push-u32 description #xffffffff)
      (payload-push-u16 description 0)
      (unwind-protect
           (progn
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (write-message stream #\T description)
               (write-message stream #\D #(0 1 0 0 0 1 97 42)))
             (setf (symbol-function 'pg-client-send-query) (lambda (&rest args) (declare (ignore args))))
             (let ((stream (open path :element-type '(unsigned-byte 8))))
               (rove:ok (handler-case
                            (progn (pg-client-query (make-pg-client :stream stream) "SELECT"
                                                    :on-row (lambda (&rest args) (declare (ignore args)) (incf calls)))
                                   nil)
                          (error () t)))
               (rove:ok (not (open-stream-p stream)))
               (rove:ok (zerop calls))))
        (setf (symbol-function 'pg-client-send-query) original)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-initial-copy-owned-field-chunks
    (let* ((path (merge-pathnames (format nil "pg-copy-owned-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original-send (symbol-function 'pg-client-send-query))
           (original-chunk (symbol-function 'logical-copy-target-chunk))
           (original-limit (symbol-function 'logical-copy-chunk-limit-bytes))
           (original-capture (symbol-function 'logical-wire-field-capture))
           (*logical-wire-field-spill-threshold* 1)
           (owners nil) (seen nil) (fail-chunk nil) (chunk-limit 55)
           (description (make-payload)))
      (payload-push-u16 description 1)
      (payload-push-cstring description "a")
      (dotimes (i 6) (payload-push-byte description 0))
      (payload-push-u32 description 25)
      (payload-push-u16 description #xffff)
      (payload-push-u32 description #xffffffff)
      (payload-push-u16 description 0)
      (unwind-protect
           (progn
             (setf (symbol-function 'pg-client-send-query)
                   (lambda (&rest args) (declare (ignore args)))
                   (symbol-function 'logical-copy-chunk-limit-bytes) (lambda () chunk-limit)
                   (symbol-function 'logical-wire-field-capture)
                   (lambda (owner cursor size)
                     (push owner owners)
                     (funcall original-capture owner cursor size))
                   (symbol-function 'logical-copy-target-chunk)
                   (lambda (target table columns rows)
                     (declare (ignore target table columns))
                     (when fail-chunk (error "injected copy chunk failure"))
                     (dolist (row (reverse rows))
                       (let ((field (aref row 0)))
                         (rove:ok (logical-wire-field-p field))
                         (push (with-output-to-string (out)
                                 (logical-wire-field-visit field out)) seen)))))
             (dolist (failure '(nil target source singleton))
               (setf owners nil seen nil fail-chunk (eq failure 'target)
                     chunk-limit (if (eq failure 'singleton) 53 55))
               (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                         :if-exists :supersede :if-does-not-exist :create)
                 (write-message out #\T description)
                 (dolist (value '("ż'abc" "🙂abc"))
                   (let ((row (make-payload)) (bytes (string->bytes value)))
                     (payload-push-u16 row 1)
                     (payload-push-u32 row (length bytes))
                     (payload-push row bytes)
                     (write-message out #\D row)))
                 (if (eq failure 'source)
                     (let ((err (make-payload)))
                       (payload-push-byte err (char-code #\M))
                       (payload-push-cstring err "failed")
                       (payload-push-byte err 0)
                       (write-message out #\E err))
                     (write-message out #\C #(83 69 76 69 67 84 0)))
                 (write-message out #\Z #(73)))
               (with-open-file (in path :element-type '(unsigned-byte 8))
                 (let ((source (make-pg-client :stream in)))
                   (if (member failure '(target source))
                       (rove:ok (handler-case
                                    (progn
                                      (logical-copy-source-table
                                       source nil "copy_rows"
                                       (lambda (&rest args) (declare (ignore args)) (list (make-pg-client-column :name "a" :type-oid 25))))
                                      nil)
                                  (error () t)))
                       (logical-copy-source-table
                        source nil "copy_rows" (lambda (&rest args) (declare (ignore args)) (list (make-pg-client-column :name "a" :type-oid 25)))))))
               (rove:ok (= (length owners) 2))
               (rove:ok (every (lambda (owner)
                                 (and (not (logical-wire-field-owner-active-p owner))
                                      (not (open-stream-p (logical-wire-field-owner-stream owner))))) owners))
               (when (member failure '(nil singleton))
                 (rove:ok (equal (nreverse seen) '("ż'abc" "🙂abc"))))))
        (setf (symbol-function 'pg-client-send-query) original-send
              (symbol-function 'logical-copy-target-chunk) original-chunk
              (symbol-function 'logical-copy-chunk-limit-bytes) original-limit
              (symbol-function 'logical-wire-field-capture) original-capture)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-initial-copy-attempts-all-owner-closes
    (let* ((original-query (symbol-function 'pg-client-query))
           (original-chunk (symbol-function 'logical-copy-target-chunk))
           (original-close (symbol-function 'close-logical-wire-field-owner))
           (owners (list (make-logical-wire-field-owner) (make-logical-wire-field-owner)))
           (closed nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'pg-client-query)
                   (lambda (client query &key on-row-with-owner field-budget)
                     (declare (ignore field-budget))
                     (declare (ignore client query))
                     (dolist (owner owners)
                       (funcall on-row-with-owner #("value") nil owner)))
                   (symbol-function 'logical-copy-target-chunk)
                   (lambda (&rest args) (declare (ignore args)))
                   (symbol-function 'close-logical-wire-field-owner)
                   (lambda (owner)
                     (funcall original-close owner)
                     (push owner closed)
                     (when (eq owner (second owners))
                       (error "injected close failure"))))
             (rove:ok (handler-case
                          (progn (logical-copy-source-table
                                  nil nil "copy_rows" (lambda (&rest args) (declare (ignore args)) nil))
                                 nil)
                        (error () t)))
             (rove:ok (= (length closed) 2))
             (rove:ok (every (lambda (owner) (not (logical-wire-field-owner-active-p owner))) owners)))
        (setf (symbol-function 'pg-client-query) original-query
              (symbol-function 'logical-copy-target-chunk) original-chunk
              (symbol-function 'close-logical-wire-field-owner) original-close))))

(rove:deftest test-streamed-datarow-short-header-and-adjacent-frame
    (let ((path (merge-pathnames (format nil "pg-copy-adjacent-~d-~d" (sb-posix:getpid) (random 1000000))
                                 (uiop:temporary-directory)))
          (columns (list (make-pg-client-column :name "a"))))
      (unwind-protect
           (progn
             (loop for prefix from 0 below 5 do
               (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                         :if-exists :supersede :if-does-not-exist :create)
                 (write-sequence #(68 0 0 0 10) out :end prefix))
               (let ((in (open path :element-type '(unsigned-byte 8))))
                 (rove:ok (handler-case
                              (progn (pg-client-streamed-query-frame (make-pg-client :stream in) columns) nil)
                            (error () t)))
                 (rove:ok (not (open-stream-p in)))))
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                       :if-exists :supersede :if-does-not-exist :create)
               (write-message out #\D #(0 1 0 0 0 1 97))
               (write-message out #\Z #(73)))
             (with-open-file (in path :element-type '(unsigned-byte 8))
               (let ((client (make-pg-client :stream in)))
                 (multiple-value-bind (kind row decoded) (pg-client-streamed-query-frame client columns)
                   (rove:ok (and (char= kind #\D) decoded (equalp row #("a")))))
                 (multiple-value-bind (kind payload decoded) (pg-client-streamed-query-frame client columns)
                   (rove:ok (and (char= kind #\Z) (not decoded) (equalp payload #(73))))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-streamed-query-drains-error-to-ready
    (let* ((path (merge-pathnames (format nil "pg-copy-error-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original (symbol-function 'pg-client-send-query))
           (payload (make-payload)))
      (payload-push-byte payload (char-code #\C))
      (payload-push-cstring payload "22011")
      (payload-push-byte payload (char-code #\M))
      (payload-push-cstring payload "failed")
      (payload-push-byte payload 0)
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                       :if-exists :supersede :if-does-not-exist :create)
               (write-message out #\E payload)
               (write-message out #\Z #(73)))
             (setf (symbol-function 'pg-client-send-query) (lambda (&rest args) (declare (ignore args))))
             (with-open-file (in path :element-type '(unsigned-byte 8))
               (rove:ok (handler-case
                            (progn (pg-client-query (make-pg-client :stream in) "SELECT"
                                                    :on-row (lambda (&rest args) (declare (ignore args)))) nil)
                          (pg-client-error (error) (string= "22011" (pg-client-error-sqlstate error)))))
               (rove:ok (and (open-stream-p in) (= (file-position in) (file-length in))))))
        (setf (symbol-function 'pg-client-send-query) original)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-rejects-invalid-utf8-and-oversize
    (let* ((path (merge-pathnames (format nil "pg-wire-invalid-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (runtime (make-logical-subscription-runtime
                     :options (make-logical-subscription-options) :transaction-open-p t))
           (original (symbol-function 'logical-pgoutput-apply-operation))
           (calls 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-pgoutput-apply-operation)
                   (lambda (&rest args) (declare (ignore args)) (incf calls)))
             (dolist (invalid '(nil t))
               (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                            :if-exists :supersede :if-does-not-exist :create)
                 (write-byte (char-code #\d) stream)
                 (if invalid
                     (write-sequence (u32-to-bytes (1+ +max-query-message-size+)) stream)
                     (progn
                       (write-sequence (u32-to-bytes 43) stream)
                       (write-byte (char-code #\w) stream)
                       (dotimes (i 24) (write-byte 0 stream))
                       (write-sequence #(73 0 0 0 7 78 0 1 116 0 0 0 1 255) stream))))
               (let ((stream (open path :element-type '(unsigned-byte 8))))
                 (rove:ok (handler-case
                              (progn (logical-read-stream-operation runtime (make-pg-client :stream stream)) nil)
                            (error () t)))
                 (rove:ok (not (open-stream-p stream)))))
             (rove:ok (zerop calls)))
        (setf (symbol-function 'logical-pgoutput-apply-operation) original)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-text-chunk-boundaries-and-invalid-utf8
    (let* ((path (merge-pathnames (format nil "pg-wire-utf8-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (value (concatenate 'string (make-string 65535 :initial-element #\a) "🙂ż"))
           (encoded (string->bytes value)))
      (unwind-protect
           (progn
             (dolist (bytes (list encoded #(192 128) #(237 160 128) #(244 144 128 128)
                                  #(226 130) #(226 40 161)))
               (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                            :if-exists :supersede :if-does-not-exist :create)
                 (write-sequence bytes stream))
               (with-open-file (stream path :element-type '(unsigned-byte 8))
                 (let ((cursor (make-logical-wire-cursor :stream stream :remaining (length bytes))))
                   (if (eq bytes encoded)
                       (rove:ok (string= value (logical-wire-text cursor (length bytes))))
                       (rove:ok (handler-case
                                    (progn (logical-wire-text cursor (length bytes)) nil)
                                  (error () t))))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-text-bounded-visitor
    (let* ((path (merge-pathnames (format nil "pg-wire-visitor-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (value (concatenate 'string (make-string 65535 :initial-element #\a) "🙂'ż"))
           (bytes (string->bytes value))
           (blocks nil))
      (unwind-protect
           (progn
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (write-sequence bytes stream))
             (with-open-file (stream path :element-type '(unsigned-byte 8))
               (let ((cursor (make-logical-wire-cursor :stream stream :remaining (length bytes))))
                 (rove:ok
                  (string= value
                           (with-output-to-string (out)
                             (logical-wire-write-text cursor (length bytes) out
                                                      (lambda (block) (push block blocks))))))
                 (rove:ok (= 2 (length blocks)))
                 (rove:ok (equalp bytes (apply #'concatenate '(vector (unsigned-byte 8))
                                               (reverse blocks)))))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-field-spool-quoting-and-lifetime
    (let* ((path (merge-pathnames (format nil "pg-wire-field-input-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (value (concatenate 'string (make-string 65535 :initial-element #\a) "🙂'ż"))
           (bytes (string->bytes value))
           (owner (make-logical-wire-field-owner))
           (field nil))
      (unwind-protect
           (progn
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (write-sequence bytes stream))
             (with-open-file (stream path :element-type '(unsigned-byte 8))
               (setf field (logical-wire-field-capture
                            owner (make-logical-wire-cursor :stream stream :remaining (length bytes))
                            (length bytes))))
             (rove:ok (string= (logical-sql-literal value)
                               (with-output-to-string (out)
                                 (logical-write-value-literal out 25 field))))
             (let ((stream (logical-wire-field-owner-stream owner)))
               (file-position stream 0)
               (write-byte (char-code #\b) stream)
               (finish-output stream))
             (rove:ok (handler-case (progn (logical-wire-field-visit field nil) nil)
                        (error () t)))
             (setf (logical-wire-field-owner-active-p owner) nil)
             (rove:ok (handler-case (progn (logical-wire-field-visit field nil) nil)
                        (error () t))))
        (when (logical-wire-field-owner-stream owner)
          (close (logical-wire-field-owner-stream owner) :abort t))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-field-corruption-at-query-boundaries
    (let* ((input (merge-pathnames (format nil "pg-wire-source-~d-~d" (sb-posix:getpid) (random 1000000))
                                   (uiop:temporary-directory)))
           (target (merge-pathnames (format nil "pg-wire-target-~d-~d" (sb-posix:getpid) (random 1000000))
                                    (uiop:temporary-directory)))
           (owner (make-logical-wire-field-owner))
           (value (make-string 5000 :initial-element #\a))
           (field nil))
      (unwind-protect
           (progn
             (with-open-file (stream input :direction :output :element-type '(unsigned-byte 8)
                                           :if-exists :supersede :if-does-not-exist :create)
               (write-sequence (string->bytes value) stream))
             (with-open-file (stream input :element-type '(unsigned-byte 8))
               (setf field (logical-wire-field-capture owner
                                                       (make-logical-wire-cursor :stream stream :remaining (length value)) (length value))))
             (flet ((corrupt ()
                      (let ((scratch (logical-wire-field-owner-stream owner)))
                        (file-position scratch 0)
                        (write-byte (char-code #\z) scratch)
                        (finish-output scratch))))
               (corrupt)
               (with-open-file (stream target :direction :output :element-type '(unsigned-byte 8)
                                              :if-exists :supersede :if-does-not-exist :create)
                 (let ((client (make-pg-client :stream stream)))
                   (rove:ok (handler-case
                                (progn (pg-client-send-query-plan
                                        client (make-pg-client-query-plan
                                                :writer (lambda (out)
                                                          (logical-write-value-literal out 25 field))))
                                       nil)
                              (error () t)))
                   (rove:ok (and (open-stream-p stream) (zerop (file-position stream))))))
               (let ((scratch (logical-wire-field-owner-stream owner)))
                 (file-position scratch 0)
                 (write-byte (char-code #\a) scratch)
                 (finish-output scratch))
               (let ((calls 0))
                 (let* ((stream (open target :direction :output :element-type '(unsigned-byte 8)
                                             :if-exists :supersede :if-does-not-exist :create))
                        (client (make-pg-client :stream stream)))
                   (unwind-protect
                        (progn
                          (rove:ok (handler-case
                                       (progn
                                         (pg-client-send-query-plan
                                          client (make-pg-client-query-plan
                                                  :writer (lambda (out)
                                                            (incf calls)
                                                            (when (= calls 2) (corrupt))
                                                            (logical-write-value-literal out 25 field))))
                                         nil)
                                     (error () t)))
                          (rove:ok (= calls 2))
                          (rove:ok (not (open-stream-p stream))))
                     (when (open-stream-p stream) (close stream))))
                 (rove:ok (or (not (probe-file target))
                              (with-open-file (stream target :element-type '(unsigned-byte 8))
                                (< (file-length stream) (+ (length value) 8))))))))
        (setf (logical-wire-field-owner-active-p owner) nil)
        (when (logical-wire-field-owner-stream owner)
          (close (logical-wire-field-owner-stream owner) :abort t))
        (when (probe-file input) (delete-file input))
        (when (probe-file target) (delete-file target)))))

(rove:deftest test-logical-wire-frame-scopes-field-slices
    (let* ((path (merge-pathnames (format nil "pg-wire-slice-frame-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (runtime (make-logical-subscription-runtime
                     :options (make-logical-subscription-options) :transaction-open-p t))
           (original (symbol-function 'logical-pgoutput-apply-operation))
           (*logical-wire-field-spill-threshold* 1)
           (value "ż'🙂") (retained nil) (calls 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-pgoutput-apply-operation)
                   (lambda (receiver operation)
                     (declare (ignore receiver))
                     (incf calls)
                     (setf retained (aref (third operation) 0))
                     (rove:ok (logical-wire-field-p retained))
                     (rove:ok (string= (logical-sql-literal value)
                                       (with-output-to-string (out)
                                         (logical-write-value-literal out 25 retained))))))
             (dolist (extra '(nil trailing invalid))
               (let ((payload (make-payload)) (bytes (string->bytes value)))
                 (payload-push-byte payload (char-code #\w))
                 (dotimes (index 24) (payload-push-byte payload 0))
                 (payload-push-byte payload (char-code #\I))
                 (payload-push-u32 payload 7)
                 (payload-push-byte payload (char-code #\N))
                 (payload-push-u16 payload (if (eq extra 'invalid) 2 1))
                 (payload-push-byte payload (char-code #\t))
                 (payload-push-u32 payload (length bytes))
                 (payload-push payload bytes)
                 (when (eq extra 'invalid)
                   (payload-push-byte payload (char-code #\t))
                   (payload-push-u32 payload 2)
                   (payload-push payload #(192 128)))
                 (when (eq extra 'trailing) (payload-push-byte payload 0))
                 (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                              :if-exists :supersede :if-does-not-exist :create)
                   (write-byte (char-code #\d) stream)
                   (write-sequence (u32-to-bytes (+ 4 (length payload))) stream)
                   (write-sequence payload stream))
                 (let* ((stream (open path :element-type '(unsigned-byte 8)))
                        (client (make-pg-client :stream stream)))
                   (unwind-protect
                        (if extra
                            (rove:ok (handler-case (progn (logical-read-stream-operation runtime client) nil)
                                       (error () t)))
                            (logical-read-stream-operation runtime client))
                     (when (open-stream-p stream) (close stream))))))
             (rove:ok (= calls 1))
             (rove:ok (handler-case (progn (logical-wire-field-visit retained nil) nil)
                        (error () t))))
        (setf (symbol-function 'logical-pgoutput-apply-operation) original)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-field-spill-threshold
    (let* ((path (merge-pathnames (format nil "pg-wire-threshold-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (*logical-wire-field-spill-threshold* 3)
           (*logical-wire-field-owner* (make-logical-wire-field-owner))
           (payload (make-payload)))
      (unwind-protect
           (progn
             (payload-push-u16 payload 3)
             (dolist (value '("abc" "abcd" "0000"))
               (payload-push-byte payload (char-code #\t))
               (payload-push-u32 payload (length value))
               (payload-push payload (string->bytes value)))
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (write-sequence payload stream))
             (with-open-file (stream path :element-type '(unsigned-byte 8))
               (let ((row (logical-wire-tuple
                           (make-logical-wire-cursor :stream stream :remaining (length payload)))))
                 (rove:ok (string= "abc" (aref row 0)))
                 (rove:ok (logical-wire-field-p (aref row 1)))
                 (rove:ok (logical-wire-field-p (aref row 2)))
                 (rove:ok (string= "0000"
                                   (with-output-to-string (out)
                                     (logical-write-value-literal out 23 (aref row 2))))))))
        (setf (logical-wire-field-owner-active-p *logical-wire-field-owner*) nil)
        (when (logical-wire-field-owner-stream *logical-wire-field-owner*)
          (close (logical-wire-field-owner-stream *logical-wire-field-owner*) :abort t))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-shared-resident-budget
    (let* ((path (merge-pathnames (format nil "pg-wire-budget-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (budget (make-logical-wire-field-budget 80))
           (one (make-logical-wire-field-owner :budget budget))
           (two (make-logical-wire-field-owner :budget budget))
           (three (make-logical-wire-field-owner :budget budget))
           (slice nil))
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                       :if-exists :supersede :if-does-not-exist :create)
               (write-sequence (string->bytes "abcdbcdexxxx") out)
               (write-sequence #(192 128) out))
             (with-open-file (in path :element-type '(unsigned-byte 8))
               (let ((cursor (make-logical-wire-cursor :stream in :remaining 14)))
                 (rove:ok (string= "abcd" (logical-wire-received-field cursor 4 one)))
                 (rove:ok (= 80 (logical-wire-field-budget-used budget)))
                 (setf slice (logical-wire-received-field cursor 4 two))
                 (rove:ok (logical-wire-field-p slice))
                 (rove:ok (= 80 (logical-wire-field-budget-used budget)))
                 (close-logical-wire-field-owner one)
                 (rove:ok (= 0 (logical-wire-field-budget-used budget)))
                 (rove:ok (string= "xxxx" (logical-wire-received-field cursor 4 two)))
                 (rove:ok (= 80 (logical-wire-field-budget-used budget)))
                 (close-logical-wire-field-owner two)
                 (rove:ok (= 0 (logical-wire-field-budget-used budget)))
                 (rove:ok (handler-case
                              (progn (logical-wire-received-field cursor 2 three) nil)
                            (error () t)))
                 (rove:ok (= 72 (logical-wire-field-budget-used budget)))
                 (close-logical-wire-field-owner three)
                 (rove:ok (= 0 (logical-wire-field-budget-used budget)))
                 (close-logical-wire-field-owner three)
                 (rove:ok (= 0 (logical-wire-field-budget-used budget))))))
        (dolist (owner (list one two three)) (close-logical-wire-field-owner owner))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-spilled-integer-spelling-matches-parse-integer
    (let ((path (merge-pathnames (format nil "pg-integer-field-~d-~d"
                                         (sb-posix:getpid) (random 1000000))
                                 (uiop:temporary-directory))))
      (unwind-protect
           (dolist (value (list "0" "+001" "-00" "  5  " (format nil "~c-7~c" #\Tab #\Newline)
                                "" "+" "   " "1 2" "++1" "12x" "１２"
                                (concatenate 'string (make-string 70000 :initial-element #\0) "1")))
             (let ((owner (make-logical-wire-field-owner)) (bytes (string->bytes value)))
               (unwind-protect
                    (progn
                      (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                                :if-exists :supersede :if-does-not-exist :create)
                        (write-sequence bytes out))
                      (with-open-file (in path :element-type '(unsigned-byte 8))
                        (let* ((field (logical-wire-field-capture
                                       owner (make-logical-wire-cursor :stream in :remaining (length bytes))
                                       (length bytes)))
                               (expected (not (null (ignore-errors
                                                     (parse-integer value :junk-allowed nil)))))
                               (actual (handler-case
                                           (let ((rendered (with-output-to-string (out)
                                                             (logical-write-value-literal out 23 field))))
                                             (and (string= rendered value) t))
                                         (error () nil))))
                          (rove:ok (eql expected actual)))))
                 (close-logical-wire-field-owner owner))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-streamed-integer-syntax-matches-parse-integer
    (labels ((accepted-p (text)
               (handler-case
                   (let* ((out (make-string-output-stream))
                          (stream (make-instance 'logical-field-integer-stream
                                                 :output out :context :pgoutput)))
                     (write-string text stream)
                     (and (member (logical-field-integer-state stream) '(:digits :trailing))
                          (string= text (get-output-stream-string out))))
                 (error () nil)))
             (same-p (text)
               (eql (not (null (ignore-errors (parse-integer text :junk-allowed nil))))
                    (not (null (accepted-p text))))))
      (rove:ok
       (loop for code below 256
             for char = (code-char code)
             always (and (same-p (concatenate 'string (string char) "1"))
                         (same-p (concatenate 'string "1" (string char)))
                         (same-p (concatenate 'string "+" (string char) "1")))))
      (rove:ok (every #'same-p (mapcar (lambda (code) (string (code-char code)))
                                       '(1632 1776 2406 65296 160 8192 8232 12288))))))

(rove:deftest test-copy-query-shares-budget-across-rows
    (let* ((path (merge-pathnames (format nil "pg-copy-budget-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original (symbol-function 'pg-client-send-query))
           (budget (make-logical-wire-field-budget 80))
           (owners nil) (rows nil)
           (description (make-payload)))
      (payload-push-u16 description 1)
      (payload-push-cstring description "a")
      (dotimes (i 6) (payload-push-byte description 0))
      (payload-push-u32 description 25)
      (payload-push-u16 description #xffff)
      (payload-push-u32 description #xffffffff)
      (payload-push-u16 description 0)
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                       :if-exists :supersede :if-does-not-exist :create)
               (write-message out #\T description)
               (dolist (value '("abcd" "wxyz"))
                 (let ((row (make-payload)))
                   (payload-push-u16 row 1)
                   (payload-push-u32 row 4)
                   (payload-push row (string->bytes value))
                   (write-message out #\D row)))
               (write-message out #\Z #(73)))
             (setf (symbol-function 'pg-client-send-query) (lambda (&rest args) (declare (ignore args))))
             (with-open-file (in path :element-type '(unsigned-byte 8))
               (pg-client-query
                (make-pg-client :stream in) "SELECT" :field-budget budget
                :on-row-with-owner
                (lambda (row columns owner)
                  (declare (ignore columns))
                  (push row rows)
                  (push owner owners)
                  :retain)))
             (setf rows (nreverse rows))
             (rove:ok (string= (aref (first rows) 0) "abcd"))
             (rove:ok (logical-wire-field-p (aref (second rows) 0)))
             (rove:ok (= (logical-wire-field-budget-used budget) 80))
             (dolist (owner owners) (close-logical-wire-field-owner owner))
             (rove:ok (zerop (logical-wire-field-budget-used budget))))
        (setf (symbol-function 'pg-client-send-query) original)
        (dolist (owner owners) (close-logical-wire-field-owner owner))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-copy-bounds-spilled-row-descriptors
    (let* ((path (merge-pathnames (format nil "pg-copy-fds-~d-~d"
                                          (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original-send (symbol-function 'pg-client-send-query))
           (original-chunk (symbol-function 'logical-copy-target-chunk))
           (*logical-wire-resident-field-budget* 80)
           (description (make-payload)) (chunk-sizes nil) (field-count 0))
      (payload-push-u16 description 1)
      (payload-push-cstring description "a")
      (dotimes (i 6) (payload-push-byte description 0))
      (payload-push-u32 description 25)
      (payload-push-u16 description #xffff)
      (payload-push-u32 description #xffffffff)
      (payload-push-u16 description 0)
      (unwind-protect
           (progn
             (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                                       :if-exists :supersede :if-does-not-exist :create)
               (write-message out #\T description)
               (dotimes (i 100)
                 (let ((row (make-payload)))
                   (payload-push-u16 row 1)
                   (payload-push-u32 row 4)
                   (payload-push row (string->bytes "abcd"))
                   (write-message out #\D row)))
               (write-message out #\Z #(73)))
             (setf (symbol-function 'pg-client-send-query)
                   (lambda (&rest args) (declare (ignore args)))
                   (symbol-function 'logical-copy-target-chunk)
                   (lambda (target table columns rows)
                     (declare (ignore target table columns))
                     (let ((spilled (count-if (lambda (row) (logical-wire-field-p (aref row 0))) rows)))
                       (push spilled chunk-sizes)
                       (incf field-count (length rows))
                       (rove:ok (<= spilled 32)))))
             (with-open-file (in path :element-type '(unsigned-byte 8))
               (logical-copy-source-table (make-pg-client :stream in) nil "copy_rows"
                                          (lambda (&rest args) (declare (ignore args)) (list (make-pg-client-column :name "a" :type-oid 25)))))
             (rove:ok (= field-count 100))
             (rove:ok (> (length chunk-sizes) 1))
             (rove:ok (find 32 chunk-sizes)))
        (setf (symbol-function 'pg-client-send-query) original-send
              (symbol-function 'logical-copy-target-chunk) original-chunk)
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-operations-match-vector-decoder
    (let* ((path (merge-pathnames (format nil "pg-wire-diff-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (runtime (make-logical-subscription-runtime
                     :options (make-logical-subscription-options :mode :private)))
           (transaction (make-logical-transaction :xid 5 :commit-lsn 100))
           (relation (make-payload))
           (fixtures nil))
      (payload-push-byte relation (char-code #\R))
      (payload-push-u32 relation 7)
      (payload-push-cstring relation "public")
      (payload-push-cstring relation "ż")
      (payload-push-byte relation (char-code #\d))
      (payload-push-u16 relation 0)
      (setf fixtures (list (pgoutput-build-begin transaction :native) (pgoutput-build-commit transaction :native)
                           relation #(73 0 0 0 7 78 0 0) #(85 0 0 0 7 75 0 2 110 110 78 0 2 110 117)
                           #(68 0 0 0 7 75 0 0) (pgoutput-build-truncate '(7))
                           (pgoutput-build-safe-progress-message 100)))
      (unwind-protect
           (dolist (payload fixtures)
             (setf (logical-subscription-runtime-transaction-open-p runtime)
                   (not (member (code-char (aref payload 0)) '(#\B #\M))))
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (write-sequence payload stream))
             (with-open-file (stream path :element-type '(unsigned-byte 8))
               (let* ((cursor (make-logical-wire-cursor :stream stream :remaining (length payload)))
                      (actual (logical-wire-operation runtime cursor))
                      (expected (logical-pgoutput-read-operation runtime payload)))
                 (rove:ok (zerop (logical-wire-cursor-remaining cursor)))
                 (rove:ok (equalp actual expected)))))
        (when (probe-file path) (delete-file path)))))

(rove:deftest test-logical-wire-adjacent-keepalive-frames
    (let* ((path (merge-pathnames (format nil "pg-wire-adjacent-~d-~d" (sb-posix:getpid) (random 1000000))
                                  (uiop:temporary-directory)))
           (original (symbol-function 'logical-progress-keepalive))
           (received nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'logical-progress-keepalive)
                   (lambda (runtime lsn) (declare (ignore runtime)) (push lsn received)))
             (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8)
                                          :if-exists :supersede :if-does-not-exist :create)
               (dolist (lsn '(1 2))
                 (write-byte (char-code #\d) stream)
                 (write-sequence (u32-to-bytes 22) stream)
                 (write-byte (char-code #\k) stream)
                 (dotimes (i 7) (write-byte 0 stream))
                 (write-byte lsn stream)
                 (dotimes (i 9) (write-byte 0 stream)))
               (write-byte (char-code #\d) stream)
               (write-sequence (u32-to-bytes 5) stream)
               (write-byte (char-code #\k) stream))
             (with-open-file (stream path :element-type '(unsigned-byte 8))
               (let ((client (make-pg-client :stream stream))
                     (runtime (make-logical-subscription-runtime)))
                 (logical-read-stream-operation runtime client)
                 (logical-read-stream-operation runtime client)
                 (rove:ok (rove:signals (logical-read-stream-operation runtime client) 'error))
                 (rove:ok (not (open-stream-p stream)))))
             (rove:ok (equal (nreverse received) '(1 2))))
        (setf (symbol-function 'logical-progress-keepalive) original)
        (when (probe-file path) (delete-file path)))))
