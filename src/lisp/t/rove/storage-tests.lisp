;;;; storage-tests.lisp -- migrated unit regressions; run with pg-unit-tests.
(in-package #:pg)

(rove:deftest one-toast-read-supplies-the-value-and-its-origin
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*heap-fsms* (make-hash-table :test #'eql))
              (*backend* (make-backend))
              (*toast-next-value-id* 1)
              (column (make-pg-column :attnum 1 :type :bytea :storage #\x))
              (toast (make-pg-toast :oid 7320 :relfilenode 7320 :index-oid 7321 :index-relfilenode 7321))
              (table (make-pg-class :relfilenode 7310 :columns (vector column) :toast toast))
              (source (make-array (* 160 22) :element-type '(unsigned-byte 8) :initial-element 42))
              (payload (make-array (+ 4 (* 160 16)) :element-type '(unsigned-byte 8)))
              (reuse (vector (make-heap-compressed-varlena :payload payload)))
              (snapshot (make-snapshot-struct :xmin 43 :xmax 43 :curcid 0))
              (registration (make-snapshot-registration))
              (pointer nil)
              (leases 0))
         ;; Each control byte names one literal and seven three-byte matches.
         ;; A fresh compression makes this inline. Preserve this valid, larger
         ;; stream across the store and the two-chunk read.
         (page-set-u32 payload 0 (length source))
         (loop for i from 4 below (length payload) by 16
               do (replace payload #(254 42 0 1 0 1 0 1 0 1 0 1 0 1 0 1) :start1 i))
         (rove:ok (equalp source (toast-decompress-payload payload (length source))))
         (rove:ok (< (length (toast-compressed-payload source)) +toast-tuple-target+))
         (smgr-create 7320)
         (btree-init 7321)
         (with-btree-relation-locks ('(7321))
           (with-write-lock
             (setf pointer (aref (toast-externalize-tuple-unlocked toast (vector source) (vector column) 41 1 nil reuse) 0))))
         (wal-commit-maintenance)
         (rove:ok (< +toast-oid-chunk-size+ (heap-external-varlena-external-info pointer) (length source)))
         (register-active-snapshot snapshot registration)
         (unwind-protect
              (flet ((read-index (node fn)
                       (incf leases)
                       (select-toast-index-reader node fn)))
                (let ((*datum-origin-capture* t))
                  (multiple-value-bind (row origins)
                      (materialize-select-row table (vector pointer) snapshot nil :index-reader #'read-index)
                    (rove:ok (= leases 1))
                    (rove:ok (equalp (aref row 0) source))
                    (let ((origin (aref origins 0)))
                      (rove:ok (datum-origin-external-p origin))
                      (rove:ok (equalp (datum-origin-descriptor origin) (heap-encode-external-varlena pointer)))
                      (rove:ok (equalp (heap-compressed-varlena-payload (datum-origin-compressed origin))
                                       payload)))))
                (loop for storage in '(#\p #\x)
                      for pass from 2
                      for reuse = (vector nil)
                      for target = (vector (make-pg-column :attnum 1 :type :bytea :storage storage))
                      do (multiple-value-bind (row origins)
                             (materialize-select-row table (vector pointer) snapshot reuse
                                                     :index-reader #'read-index :rewrite-columns target)
                           (rove:ok (= leases pass))
                           (rove:ok (null origins))
                           (rove:ok (equalp (aref row 0) source))
                           (rove:ok (eq (heap-compressed-varlena-p (aref reuse 0)) (char= storage #\x))))))
           (release-snapshot-registration registration))))))

(rove:deftest heap-fsm-moves-and-reuses-bucket-entries
    (let ((fsm (make-heap-fsm)))
      (dolist (block '(1 2 3))
        (heap-fsm-record-page fsm block 100))
      (heap-fsm-record-page fsm 2 110)
      (heap-fsm-record-page fsm 1 0)
      (heap-fsm-record-page fsm 4 100)
      (rove:ok (equal '(4 3 2 nil)
                      (loop repeat 4 collect (heap-fsm-take-page fsm 100)))
               "moving a middle page and dropping a tail preserve bucket order and exact capacity")
      (heap-fsm-record-page fsm 5 110)
      (rove:ok (null (heap-fsm-take-page fsm 111)))
      (rove:ok (eql 5 (heap-fsm-take-page fsm 110)))
      (rove:ok (null (heap-fsm-take-page fsm 0)))))

(rove:deftest heap-bulk-target-preserves-small-gaps-and-revalidates-space
    (let ((fsm (make-heap-fsm)))
      (heap-fsm-record-page fsm 1 44)
      (heap-fsm-record-page fsm 2 72 t)
      (heap-fsm-record-page fsm 3 400)
      (rove:ok (equal '(2 72) (multiple-value-list (heap-fsm-take-page fsm 36 t))))
      ;; The pointer is a block number. Losing the page or changing its
      ;; capacity cannot make it eligible or remove an unrelated entry.
      (heap-fsm-record-page fsm 2 35)
      (rove:ok (eql 3 (heap-fsm-take-page fsm 36 t)))
      (rove:ng (heap-fsm-take-page fsm 36 t))
      (rove:ok (eql 1 (heap-fsm-take-page fsm 36)))
      (rove:ok (eql 2 (heap-fsm-take-page fsm 35)))
      (heap-fsm-record-page fsm 0 300)
      (rove:ng (heap-fsm-take-page fsm 301 t))
      (rove:ok (eql 0 (heap-fsm-take-page fsm 300 t)))))

(cl-spec:defproperty private-index-order-agrees-with-comparison
    ((size (range integer 1 200)) (width (range integer 1 27))
                                  (seed (range integer 0 65535)) (prefix (range integer 0 18)))
  (:about sort-private-index-entries)
  (:trials (:normal 200))
  (let* ((state (sb-ext:seed-random-state seed))
         (entries
           (loop for i below size
                 for key = (make-array width :element-type '(unsigned-byte 8) :initial-element 0)
                 do (loop for j from prefix below width do (setf (aref key j) (random 256 state)))
                 collect (cons key i)))
         (expected (sort (mapcar #'car entries) #'key<))
         (actual (sort-private-index-entries entries 8192)))
    (and (equalp expected (mapcar #'car actual))
         (equal (loop for i below size collect i) (sort (mapcar #'cdr actual) #'<)))))

(rove:deftest test-private-index-order
    (unit-check-property 'private-index-order-agrees-with-comparison :seed 99 :expected-trials 200)
  (let* ((keys (mapcar #'string->bytes '("abb" "ab" "b" "aa")))
         (entries (mapcar #'list keys)))
    (rove:ok (equalp (sort (copy-list keys) #'key<)
                     (mapcar #'car (sort-private-index-entries entries 8192))))))

(rove:deftest test-decimal-integer-casts
    (dolist (type '(:int2 :int4 :int8))
      (let* ((bits (ecase type (:int2 16) (:int4 32) (:int8 64)))
             (limit (ash 1 (1- bits))))
        (dolist (source '(:text :varchar :name))
          (dolist (n (list (- limit) -1 0 1 (1- limit)))
            (rove:ok (= n (sql-cast-value (write-to-string n) source type -1))))
          (rove:ok (= 255 (sql-cast-value " +0xf_f " source type -1)))
          (dolist (case (list (list (write-to-string limit) "22003")
                              (list (write-to-string (lognot limit)) "22003")
                              (list (format nil "~dx" limit) "22P02")
                              '("-" "22P02") '("" "22P02")))
            (rove:ok (signals-sqlstate-p (second case) (sql-cast-value (first case) source type -1))))))))

(rove:deftest replacement-read-reuses-private-scratch
    (dolist (limit '(0 8))
      (call-with-page-publication-test
       (lambda ()
         (let ((scratch (make-page))
               (page (page-init)))
           (unwind-protect
                (progn
                  (transaction-replace-relation 7310)
                  (setf (aref page 100) 99)
                  (buf-write 7310 0 page)
                  (let* ((replacement (current-relation-replacement 7310 :main))
                         (ref (gethash 0 (relation-replacement-pages replacement))))
                    (rove:ok (eq (zerop limit) (null (wal-dirty-reference-page ref)))))
                  (with-buf-read-page (read 7310 0 :main scratch)
                    (rove:ok (eq read scratch))
                    (rove:ok (= (aref read 100) 99)))
                  (fill scratch 0)
                  (rove:ok (= (aref (buf-read 7310 0) 100) 99)
                           "reusing the scratch cannot change the replacement")
                  (with-buf-read-page (missing 7310 1 :main scratch)
                    (rove:ok (null missing))))
             (discard-transaction-replacements *backend*))))
       :resident-limit limit)))

(rove:deftest replacement-discard-retries-failed-spool-cleanup
    (call-with-page-publication-test
     (lambda ()
       (transaction-replace-relation 7310)
       (buf-write 7310 0 (page-init))
       (let* ((store *wal-dirty-store*)
              (spool (wal-dirty-store-spool store))
              (path (logical-spool-path spool))
              (unlink (symbol-function 'unlink-query-temp-file)))
         ;; A stream abort can remove the file before explicit unlink.
         (sb-thread:with-mutex (*wal-lock*)
           (call-with-wal-spool-owner
            spool (lambda () (finish-query-temp-stream (logical-spool-stream spool) t))))
         (unwind-protect
              (progn
                (setf (symbol-function 'unlink-query-temp-file)
                      (lambda (candidate)
                        (if (equal path candidate)
                            (error "injected replacement cleanup failure")
                            (funcall unlink candidate))))
                ;; Exercise the lock owner's cleanup path. An ordinary page
                ;; operation would fail-stop the server on this I/O error.
                (sb-thread:with-mutex (*wal-lock*)
                  (rove:ok (handler-case
                               (progn (discard-transaction-replacements *backend* 7310) nil)
                             (wal-dirty-store-error () t))))
                (rove:ok (eq store *wal-dirty-store*))
                (rove:ok (probe-file path))
                (rove:ok (not (transaction-has-relation-replacements-p *backend*))))
           (setf (symbol-function 'unlink-query-temp-file) unlink)
           (discard-transaction-replacements *backend*))
         (rove:ok (null (backend-relation-replacements *backend*)))
         (rove:ok (null *wal-dirty-store*))
         (rove:ok (not (probe-file path)))))))

(rove:deftest replacement-publication-owns-each-page
    (loop for (limit prefill expected-resident) in '((0 0 0) (2 0 0) (3 3 3) (4 0 1) (8 0 3)) do
      (call-with-page-publication-test
       (lambda ()
         (let ((page (page-init)))
           (unwind-protect
                (progn
                  ;; Old pages can force private spills. Publication discards them
                  ;; before copying the scratch contents into resident WAL pages.
                  (dotimes (block prefill) (buf-write 7310 block page))
                  (transaction-replace-relation 7310)
                  (dotimes (block 3)
                    (setf (aref page 100) (+ 10 block))
                    (page-set-u64 page +pd-lsn-off+ 99)
                    (page-set-u16 page +pd-checksum-off+ 42)
                    (buf-write 7310 block page))
                  (with-wal-page-state-lock
                    (publish-transaction-replacements-under-wal-lock *backend*)
                    (let ((private (relation-replacement-pages
                                    (current-relation-replacement 7310 :main)))
                          (resident 0))
                      (dotimes (block 3)
                        (let* ((key (wal-page-key 7310 block :main))
                               (ref (wal-visible-page-reference-under-lock key))
                               (shared (wal-dirty-reference-page ref))
                               (source (wal-dirty-reference-page (gethash block private))))
                          (when (plusp prefill) (rove:ok (null source)))
                          (when shared
                            (incf resident)
                            (rove:ok (not (eq shared source))))))
                      (rove:ok (= resident expected-resident)))))
             (discard-transaction-replacements *backend*))
           (dotimes (block 3)
             (let ((read (buf-read 7310 block)))
               (rove:ok (= (aref read 100) (+ 10 block)))
               (rove:ok (zerop (page-u64 read +pd-lsn-off+)))
               (rove:ok (zerop (page-u16 read +pd-checksum-off+)))))))
       :resident-limit limit)))

(cl-spec:defproperty heap-batch-writer-resets-row-storage
    ((null-mask (range integer 0 1023)) (name-length (range integer 1 62)))
  (:about make-heap-batch-writer form-heap-tuple deform-heap-tuple)
  (:trials (:normal 64))
  (let* ((columns (map 'vector (lambda (type) (make-pg-column :type type))
                       '(:name :int2 :int8 :int4 :bool :int2 :bool :int4 :int8 :int2)))
         (writer (make-heap-batch-writer columns 15 2 (cons (make-array 10) (make-array 10))))
         (full (vector (make-string 63 :initial-element #\x) 1 2 3 t 4 nil 5 6 7))
         (short (copy-seq full))
         (nullable (copy-seq full))
         (buffer nil))
    (setf (aref short 0) (make-string name-length :initial-element #\y))
    (dotimes (i 10)
      (when (logbitp i null-mask) (setf (aref nullable i) +null+)))
    (loop for row in (list full short nullable full)
          for prior = buffer
          for saved = (copy-seq prior)
          do (setf buffer (funcall writer row prior))
          always (and (if (= (length prior) (length buffer))
                          (eq prior buffer)
                          (equalp prior saved))
                      (equalp buffer (form-heap-tuple row columns 15 0 2 0 0))
                      (equalp row (deform-heap-tuple buffer columns))))))

(rove:deftest rewrite-fixed-layout-preserves-tuple-bytes
    (unit-check-property 'heap-batch-writer-resets-row-storage)
  (let* ((columns (map 'vector (lambda (type) (make-pg-column :type type))
                       '(:int2 :int4 :int8 :uuid :bool)))
         (uuid (sql-uuid-input "e1f4bd12-1509-4c08-930c-c90a62deea0d"))
         (row (vector -2 17 -4294967296 uuid nil))
         (scratch (cons (make-array 5) (make-array 5)))
         (write-row (make-heap-batch-writer columns 15 2 scratch))
         (buffer nil))
    (dolist (values (list row (vector 42 -7 0 uuid t)
                          (vector +null+ -1 4 uuid +null+) row))
      (setf buffer (funcall write-row values buffer))
      (rove:ok (equalp buffer (form-heap-tuple values columns 15 0 2 0 0))))))

(rove:deftest heap-batch-writer-reuses-text-scratch
    (let* ((columns (vector (make-pg-column :type :text) (make-pg-column :type :int4)))
           (scratch (cons (make-array 2) (make-array 2)))
           (text (make-array 2 :initial-element nil))
           (writer (make-heap-batch-writer columns 15 2 scratch text))
           (span nil)
           (buffer nil))
      (dolist (value (list (make-string 128 :initial-element #\x) "café" +null+ "" "end"))
        (let ((row (vector value 37)))
          (setf buffer (funcall writer row buffer))
          (unless span (setf span (aref text 0)))
          (rove:ok (and span (eq span (aref text 0))))
          (rove:ok (equalp buffer (form-heap-tuple row columns 15 0 2 0 0)))
          (rove:ok (equalp row (deform-heap-tuple buffer columns)))))))

(defun heap-batch-tail-matches-p (kind storage size code)
  "Poison each destination before reuse. A change to a long header can
introduce alignment padding after the two-byte prefix."
  (let* ((columns (vector (make-pg-column :attnum 1 :type :int2)
                          (make-pg-column :attnum 2 :type kind :storage storage)))
         (writer (make-heap-batch-writer columns #x100000005 2
                                         (cons (make-array 2) (make-array 2))
                                         (make-array 2 :initial-element nil)))
         (payload (make-string size :initial-element (code-char code)))
         (buffer nil))
    (loop for row in (list (vector 15 payload) (vector 16 payload)
                           (vector +null+ payload) (vector -3 +null+)
                           (vector 5 (make-string 127 :initial-element #\x))
                           (vector 6 (make-heap-external-varlena :raw-size 5000 :external-info 4996
                                                                 :value-id 42 :relation-id 100 :id-width 4))
                           (vector 7 (make-heap-compressed-varlena
                                      :payload (toast-compressed-payload (string->bytes
                                                                          (make-string 512 :initial-element #\A)))))
                           (vector 8 "") (vector -12 payload))
          for old = buffer
          when old do (fill old 255)
            do (setf buffer (funcall writer row old))
          always (and (or (not old) (/= (length old) (length buffer)) (eq old buffer))
                      (equalp buffer (form-heap-tuple row columns #x100000005 0 2 0 0))))))

(cl-spec:defproperty heap-batch-tail-matches-tuple-formation
    ((kind (member :text :varchar)) (storage (member #\p #\x))
                                    (size (range integer 0 255)) (code (member 65 233 29483 128578)))
  (:about make-heap-batch-writer form-heap-tuple)
  (:trials (:normal 120))
  (heap-batch-tail-matches-p kind storage size code))

(rove:deftest heap-batch-tail-alignment-and-reuse
    (unit-check-property 'heap-batch-tail-matches-tuple-formation :seed 2802 :profile :normal)
  (dolist (kind '(:text :varchar))
    (dolist (storage '(#\p #\x))
      (dolist (n '(0 1 125 126 127 128))
        (rove:ok (heap-batch-tail-matches-p kind storage n 65))))))

(cl-spec:defproperty heap-append-matches-individual-inserts
    ((seed (range integer 0 65535)) (prefix (range integer 0 8)) (count (range integer 1 80)))
  (:about append-formed-heap-tuples heap-page-add-tuple)
  (:trials (:normal 100))
  (let* ((state (sb-ext:seed-random-state seed))
         (page (page-init (make-page)))
         (tuples (loop repeat (+ prefix count)
                       collect (make-array (+ +size-of-heap-tuple-header+ (random 512 state))
                                           :element-type '(unsigned-byte 8)
                                           :initial-element (random 256 state)))))
    (dotimes (i prefix)
      (heap-page-add-tuple page (pop tuples) seed nil))
    (let ((expected (copy-seq page)))
      (multiple-value-bind (remaining start end) (append-formed-heap-tuples page seed tuples)
        (loop while (and tuples (<= (heap-insert-space (first tuples)) (page-free-space expected)))
              do (heap-page-add-tuple expected (pop tuples) seed nil))
        (and (eq remaining tuples)
             (= start (1+ prefix))
             (= end (1+ (page-lp-count expected)))
             (equalp expected page))))))

(rove:deftest heap-batch-keeps-tuple-bytes-and-slot-order
    (unit-check-property 'heap-append-matches-individual-inserts))

(cl-spec:defproperty rewrite-page-layout-matches-individual-inserts
    ((seed (range integer 0 65535)) (count (range integer 0 100)))
  (:about call-with-heap-rewrite-writer)
  (:trials (:normal 24))
  (call-with-queued-clog-test
   (lambda ()
     (let* ((*heap-fsms* (make-hash-table :test #'eql))
            (node 7311)
            (width (+ +size-of-heap-tuple-header+ (mod seed 768)))
            (block 0)
            (expected (page-init))
            (pages nil))
       (call-with-heap-rewrite-writer
        node 44
        (lambda (emit)
          (dotimes (i count)
            (let ((bytes (make-array width
                                     :element-type '(unsigned-byte 8) :initial-element i)))
              (unless (heap-page-add-tuple expected bytes block nil)
                (push expected pages)
                (incf block)
                (setf expected (page-init))
                (heap-page-add-tuple expected bytes block nil))
              (funcall emit bytes)
              (fill bytes 0)))))
       (when (plusp count) (push expected pages))
       (and (= (buf-nblocks node) (length pages))
            (loop for want in (nreverse pages) for index from 0
                  for actual = (buf-read node index)
                  for entry = (gethash index (heap-fsm-pages (heap-fsm-for-relation node)))
                  always (and (= (page-free-space want) (if entry (heap-fsm-page-capacity entry) 0))
                              (= (page-upper want) (page-upper actual))
                              (= (page-lower want) (page-lower actual))
                              (equalp (subseq want +size-of-page-header+)
                                      (subseq actual +size-of-page-header+)))))))))

(rove:deftest rewrite-pages-preserve-layout-and-tuple-ownership
    (unit-check-property 'rewrite-page-layout-matches-individual-inserts))

(rove:deftest rewrite-revisits-free-space-without-rejournaling-old-slots
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*heap-fsms* (make-hash-table :test #'eql))
              (node 7311)
              (small (make-array 2000 :element-type '(unsigned-byte 8) :initial-element 7))
              (large (make-array 6200 :element-type '(unsigned-byte 8) :initial-element 9)))
         (setf (backend-savepoints *backend*) (list (make-backend-savepoint)))
         (call-with-heap-rewrite-writer
          node 44
          (lambda (emit)
            (funcall emit small)
            (funcall emit large)
            (funcall emit small)))
         (rove:ok (= (buf-nblocks node) 2))
         (rove:ok (equal (backend-heap-undo-log *backend*)
                         '((:insert 7311 0 2 44) (:insert 7311 1 1 44) (:insert 7311 0 1 44))))
         (let* ((page (buf-read node 0))
                (offset (page-get-lp page 2)))
           (rove:ok (= (page-lp-count page) 2))
           (rove:ok (= (page-u32 page (+ offset +heap-tuple-ctid-block-off+)) 0))
           (rove:ok (= (page-u16 page (+ offset +heap-tuple-ctid-offnum-off+)) 2)))))))

(rove:deftest historical-rewrite-rejects-savepoint-journaling
    (call-with-queued-clog-test
     (lambda ()
       (let ((started nil))
         (setf (backend-savepoints *backend*) (list (make-backend-savepoint)))
         (rove:ok (rove:signals
                   (call-with-heap-rewrite-writer 7311 nil
                                                  (lambda (emit)
                                                    (declare (ignore emit))
                                                    (setf started t)))
                   'error))
         (rove:ok (not started))
         (rove:ok (null (backend-heap-undo-log *backend*)))))))

(rove:deftest rewrite-batch-maintenance-and-savepoint-accounting
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*heap-fsms* (make-hash-table :test #'eql))
              (*maintenance-statement-writes* (list t))
              (node 7311)
              (xid 44)
              (tuple (form-heap-tuple #() #() xid 0 0 0 0)))
         (setf (backend-savepoints *backend*) (list (make-backend-savepoint)))
         (call-with-heap-rewrite-writer node xid
                                        (lambda (emit)
                                          (funcall emit tuple)
                                          (funcall emit tuple)))
         (rove:ok (null (maintenance-statement-write-entry node nil))
                  "replacement rows do not inflate foreground insert counts")
         (rove:ok (equal (backend-heap-undo-log *backend*)
                         (list (list :insert node 0 2 xid) (list :insert node 0 1 xid))))
         (let* ((page (buf-read node 0))
                (start (page-get-lp page 1)))
           (flet ((read-entry ()
                    (heapam-deform-page-item page 0 1 #() nil nil xid)))
             (rove:ok (= xid (htup-xmin (read-entry))))
             (page-set-u16 page (+ start +heap-tuple-infomask-off+) +heap-xmin-invalid+)
             (rove:ok (null (read-entry)) "a rolled-back own insert stays invisible")))))))

(rove:deftest unique-probes-respect-heap-header-and-transaction-state
    (call-with-queued-clog-test
     (lambda ()
       (let ((page (page-init (make-page)))
             (*active-xids* '(43 44)))
         (clog-set 41 +clog-committed+)
         (clog-set 42 +clog-aborted+)
         (loop for (xmin xmax) in '((41 0) (41 41) (42 0) (43 0) (41 43) (41 42)
                                    (44 0) (44 44) (44 0) (41 0))
               do (heap-page-add-tuple page (form-heap-tuple #() #() xmin xmax 0 0 0) 0 nil))
         (page-set-u16 page (+ (page-get-lp page 9) +heap-tuple-infomask-off+) +heap-xmin-invalid+)
         (page-mark-dead page 10)
         (wal-buffer-write 7310 0 page)
         (wal-commit-maintenance)
         (flet ((probe (slot)
                  (multiple-value-bind (xmin xmax) (heapam-get-tuple-xids 7310 0 slot)
                    (when xmin (unique-xid-conflict-status xmin xmax 44)))))
           (rove:ok (equal (loop for slot from 1 to 11 collect (probe slot))
                           '(:violation :free :free (:wait . 43) (:wait . 43) :violation
                             :violation :free nil nil nil)))
           (clog-set 43 +clog-committed+)
           (rove:ok (eq :violation (probe 4)))
           (rove:ok (eq :free (probe 5))))))))

(rove:deftest unique-probe-observes-delete-commit-between-status-reads
    (dolist (*clog-terminal-status-cache* (list nil (make-clog-terminal-status-cache)))
      (let ((reader (symbol-function 'clog-get))
            (first t))
        (unwind-protect
             (progn
               (setf (symbol-function 'clog-get)
                     (lambda (xid)
                       (cond ((/= xid 43) (funcall reader xid))
                             (first (setf first nil) +clog-in-progress+)
                             (t +clog-committed+))))
               (rove:ok (eq :free (unique-xid-conflict-status +frozen-xid+ 43 44))))
          (setf (symbol-function 'clog-get) reader)))))

(cl-spec:defproperty conflict-probes-observe-completion-within-one-statement
    ((n (range integer 1 32)) (mode (range integer 0 3)))
  (:about execute-admitted-dml unique-xid-conflict-status)
  (:trials (:normal 12))
  (call-with-queued-clog-test
   (lambda ()
     (let ((*active-xids* '(43 44))
           (*clog-terminal-status-cache* nil)
           (committed (logbitp 0 mode)))
       (clog-set 41 +clog-committed+)
       (and (execute-admitted-dml
             (list :dml-type :insert :conflict (list :action (if (logbitp 1 mode) :nothing :update)))
             (lambda (table rel xid)
               (declare (ignore table rel))
               (flet ((probe (insert delete) (unique-xid-conflict-status insert delete xid)))
                 (let ((waiting (loop repeat n always (and (equal (probe 41 43) '(:wait . 43))
                                                           (equal (probe 43 0) '(:wait . 43)))))
                       ;; Only the completed creator can be remembered so far.
                       (cache *clog-terminal-status-cache*))
                   (when (and waiting cache (find 41 cache) (not (find 43 cache)))
                     (clog-set 43 (if committed +clog-committed+ +clog-aborted+))
                     (loop repeat n always
                                    (and (eq (probe 41 43) (if committed :free :violation))
                                         (eq (probe 43 0) (if committed :violation :free))))))))
             (make-pg-class :oid 7788) nil 44 nil nil)
            (null *clog-terminal-status-cache*))))))

(rove:deftest conflict-probes-retry-active-versions
    (unit-check-property 'conflict-probes-observe-completion-within-one-statement :seed 3657))

(rove:deftest heap-refill-advances-through-reusable-line-pointers
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*heap-fsms* (make-hash-table :test #'eql))
              (*maintenance-statement-writes* (list t))
              (node 7310)
              (fsm (heap-fsm-for-relation node))
              (page (page-init (make-page)))
              (tuple (make-array +size-of-heap-tuple-header+ :element-type '(unsigned-byte 8)
                                                             :initial-element 0)))
         (page-set-u32 tuple +heap-tuple-ctid-block-off+ 99)
         (dotimes (index 6)
           (heap-page-add-tuple page tuple 0 nil))
         (page-mark-unused page 2)
         (page-mark-dead page 3)
         (page-mark-unused page 5)
         (rove:ok (= (page-first-unused-slot page 3) 5))
         (rove:ok (null (page-first-unused-slot page 6)))
         (rove:ok (null (page-first-unused-slot page most-positive-fixnum)))
         (let ((original (copy-seq page)))
           (rove:ok (handler-case
                        (progn (page-add-item page tuple :allow-reuse t :reuse-start-slot 0) nil)
                      (type-error () t)))
           (rove:ok (equalp original page)))
         (wal-buffer-write node 0 page)
         (wal-commit-maintenance)
         (heap-fsm-record-page fsm 0 (heap-page-insert-capacity page))
         (rove:ok (equal (with-write-lock (heapam-insert-formed-tuples node (list tuple) 44))
                         '((0 . 2))))
         (rove:ok (= (heap-fsm-page-capacity (gethash 0 (heap-fsm-pages fsm)))
                     (+ (page-free-space (buf-read node 0)) +size-of-item-id+)))
         (rove:ok (null (backend-heap-undo-log *backend*)))
         (rove:ok (eql (third (maintenance-statement-write-entry node nil)) 1))
         (setf (backend-savepoints *backend*) (list (make-backend-savepoint)))
         (rove:ok (equal (with-write-lock (heapam-insert-formed-tuples node (list tuple tuple) 44))
                         '((0 . 5) (0 . 7))))
         (rove:ok (equal (backend-heap-undo-log *backend*)
                         (list (list :insert node 0 7 44) (list :insert node 0 5 44))))
         (rove:ok (eql (third (maintenance-statement-write-entry node nil)) 3))
         (wal-commit-maintenance)
         (let ((stored (smgr-read node 0)))
           (rove:ok (= (page-lp-count stored) 7))
           (rove:ok (= (nth-value 1 (page-get-lp stored 3)) +lp-dead+))
           (rove:ok (= (heap-fsm-page-capacity (gethash 0 (heap-fsm-pages fsm)))
                       (page-free-space stored)))
           (let ((offset (page-get-lp stored 5)))
             (rove:ok (= (page-u32 stored (+ offset +heap-tuple-ctid-block-off+)) 0))
             (rove:ok (= (page-u16 stored (+ offset +heap-tuple-ctid-offnum-off+)) 5))))))))

(rove:deftest test-boolean-heap-and-index-values
    (let* ((column (make-pg-column :type :bool))
           (columns (vector column (make-pg-column :type :int4) column column))
           (values (vector nil -42 t +null+))
           (tuple (form-heap-tuple values columns 1 0 0 0 1)))
      (rove:ok (equalp values (deform-heap-tuple tuple columns))
               "FALSE, TRUE and NULL survive heap formation with an aligned neighbor")
      (flet ((key (value) (encode-index-key (list value -42) '(:bool :int4))))
        (rove:ok (key< (key +null+) (key nil)) "the NULL marker precedes FALSE")
        (rove:ok (key< (key nil) (key t)) "FALSE precedes TRUE in composite keys"))))

(rove:deftest test-uuid-scalar-and-heap
    (let* ((canonical "00112233-4455-6677-8899-aabbccddeeff")
           (a (sql-uuid-input canonical))
           (b (sql-uuid-input "{0011-2233-4455-66778899AABBCCDDEEFF}"))
           (higher (sql-uuid-input "00112233445566778899AABBCCDDEF00"))
           (columns (vector (make-pg-column :type :bool)
                            (make-pg-column :type :uuid)
                            (make-pg-column :type :int4)))
           (tuple (form-heap-tuple (vector nil a 45) columns 1 0 0 0 1))
           (decoded (aref (deform-heap-tuple tuple columns) 1)))
      (let* ((spilled (with-output-to-string (stream)
                        (query-spill-write-value stream (vector a +null+))))
             (row (query-spill-decode (read-from-string spilled))))
        (rove:ok (string= canonical (sql-uuid-output (aref row 0))))
        (rove:ok (eq +null+ (aref row 1))))
      (fill tuple 0)
      (rove:ok (string= canonical (sql-uuid-output decoded))
               "a decoded UUID owns its bytes")
      (rove:ok (zerop (sql-uuid-compare a b)) "different accepted spellings compare equal")
      (rove:ok (minusp (sql-uuid-compare b higher)) "UUIDs compare by unsigned octet")
      (rove:ok (equal (sql-group-value-key a :uuid) (sql-group-value-key b :uuid)))
      (rove:ok (= (analyze-statistics-value-hash a) (analyze-statistics-value-hash b)))
      (rove:ok (key< (encode-index-key (list b) '(:uuid))
                     (encode-index-key (list higher) '(:uuid)))))
  (let ((left (make-array 16 :element-type '(unsigned-byte 8) :initial-element #x7f))
        (right (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0)))
    (dotimes (position 16)
      (replace right left)
      (setf (aref right position) #x80)
      (when (< position 15)
        (setf (aref right (1+ position)) 0))
      (let ((a (sql-uuid-from-octets left))
            (b (sql-uuid-from-octets right)))
        (rove:ok (= -1 (sql-uuid-compare a b))
                 (format nil "First difference at byte ~D determines UUID order" position))
        (rove:ok (= 1 (sql-uuid-compare b a)))))))

(rove:deftest uuid-bounded-data-row
    (let* ((canonical "00112233-4455-6677-8899-aabbccddeeff")
           (value (sql-uuid-input "{0011-2233-4455-66778899AABBCCDDEEFF}"))
           (targets (list (list :type :uuid)))
           (buffer (make-array 51 :element-type '(unsigned-byte 8) :initial-element 7)))
      (flet ((encode (format start)
               (let ((*select-result-formats* (vector format)))
                 (encode-small-select-data-row (vector value) targets buffer start))))
        ;; Four bytes are already in use. A text row needs exactly 47 more.
        (rove:ok (null (encode 0 5)))
        (rove:ok (= 51 (encode 0 4)))
        (rove:ok (equalp (subseq buffer 0 15) #(7 7 7 7 68 0 0 0 46 0 1 0 0 0 36)))
        (rove:ok (string= canonical (bytes->string buffer :start 15)))
        (rove:ok (= 31 (encode 1 4)))
        (rove:ok (equalp (subseq buffer 15 31) (sql-uuid-to-bytea value))))))

(rove:deftest heap-layout-scratch-preserves-owned-encoded-tuples
    (let* ((columns (vector (make-pg-column :type :int4)
                            (make-pg-column :type :varchar)
                            (make-pg-column :type :int8)))
           (scratch (cons (make-array 3) (make-array 3)))
           (first-values (vector 1 "first" +int8-max+))
           (second-values (vector +null+ "second" -2))
           (first (form-heap-tuple first-values columns 1 0 0 0 1 nil scratch))
           (second (form-heap-tuple second-values columns 1 0 0 0 2 nil scratch)))
      (rove:ok (equalp first (form-heap-tuple first-values columns 1 0 0 0 1)))
      (rove:ok (equalp second (form-heap-tuple second-values columns 1 0 0 0 2)))
      (rove:ok (equalp first-values (deform-heap-tuple first columns)))
      (rove:ok (equalp second-values (deform-heap-tuple second columns)))))

(cl-spec:defproperty composite-build-key-matches-storage
    ((seed (range integer 0 65535)) (start (range integer 0 31)))
  (:about make-index-build-key-reader)
  (:trials (:normal 100))
  (let* ((state (sb-ext:seed-random-state seed))
         (columns (map 'vector (lambda (type) (make-pg-column :type type))
                       '(:bool :int2 :int4 :int8 :float8 :oid :interval :date)))
         (table (make-pg-class :columns columns))
         (index (make-pg-index :columns '(4 2 6 8 3 1 5 7)))
         (reader (make-index-build-key-reader index columns 44))
         (row (vector (oddp seed) (- seed 32768) (- (random (ash 1 32) state) (ash 1 31))
                      (- (random (ash 1 64) state) (ash 1 63))
                      (if (oddp seed) -0.0d0 -1.25d0) (random (ash 1 32) state)
                      (make-sql-interval -3 2 seed) (- seed 32768)))
         (tuple (form-heap-tuple row columns 44 0 0 0 1))
         (page (make-page))
         (expected (index-storage-key index table (evaluate-index-key index row))))
    (replace page tuple :start1 start)
    (let ((key (funcall reader page start (length tuple))))
      (fill page 0)
      (equalp key expected))))

(cl-spec:defproperty partial-expression-build-key-matches-storage
    ((n (range integer -32767 32767)) (bucket (range integer -4 5)))
  (:about make-index-build-key-reader replayable-index-build-p)
  (:trials (:normal 48))
  (loop for type in '(:int2 :int4 :int8)
        for columns = (vector (make-pg-column :name "k" :attnum 1 :type type)
                              (make-pg-column :name "b" :attnum 2 :type :int4))
        for table = (make-pg-class :oid 101 :name "events" :columns columns)
        for index = (make-analyzed-index-object
                     102 "idx" table (first (parse-statements
                                             "CREATE INDEX idx ON events (abs(k)) WHERE 0 < b")))
        for reader = (make-index-build-key-reader index columns 44)
        for row = (vector n bucket)
        for tuple = (form-heap-tuple row columns 44 0 0 0 1)
        always (and (replayable-index-build-p index t)
                    (not (replayable-index-build-p index nil))
                    reader
                    (equalp (funcall reader tuple 0 (length tuple))
                            (or (index-build-key index table (make-htup :values row) nil) :excluded)))))

(rove:deftest private-expression-build-eligibility
    (unit-check-property 'partial-expression-build-key-matches-storage)
  (let* ((column '(:col 1 :type :int4))
         (call (list :func "abs" (list column) :type :int4 :builtin-argument-types '(:int4)))
         (filter (list :binop "<" column '(:const 0 :type :int4) :type :bool)))
    (flet ((eligible (key predicate)
             (replayable-index-build-p (make-pg-index :expression-keys (list key) :predicate predicate) t)))
      (rove:ok (eligible call nil))
      (rove:ok (eligible 1 filter))
      (rove:ng (eligible (append call '(:routine-signature ("abs" :int4))) nil))
      (rove:ng (eligible call (list :and filter filter :type :bool)))
      (rove:ng (eligible (list :binop "+" column column :type :int4) nil)))))

(rove:deftest composite-build-reader-fallbacks
    (unit-check-property 'composite-build-key-matches-storage)
  (let* ((columns (vector (make-pg-column :type :int4) (make-pg-column :type :int8)))
         (index (make-pg-index :columns '(2 1)))
         (reader (make-index-build-key-reader index columns 44)))
    (dolist (tuple (list (form-heap-tuple (vector +null+ 5) columns 44 0 0 0 1)
                         (form-heap-tuple (vector 3 5) columns 44 45 0 0 1)))
      (rove:ok (null (funcall reader tuple 0 (length tuple)))))
    (let* ((partial (make-pg-index :columns '(2 1)
                                   :predicate '(:binop "<" (:col 1 :type :int4)
                                                (:const 4 :type :int4) :type :bool)))
           (filtered (make-index-build-key-reader partial columns 44))
           (included (form-heap-tuple (vector 3 5) columns 44 0 0 0 1))
           (excluded (form-heap-tuple (vector 4 5) columns 44 0 0 0 1)))
      (rove:ok (equalp (funcall filtered included 0 (length included))
                       (encode-index-key '(5 3) '(:int8 :int4))))
      (rove:ok (eq :excluded (funcall filtered excluded 0 (length excluded)))))
    (let ((other (vector (aref columns 0) (make-pg-column :type :uuid))))
      (rove:ok (null (make-index-build-key-reader index other 44))))
    (setf (pg-index-expression-keys index) '(2 (:col 1 :int4)))
    (rove:ok (null (make-index-build-key-reader index columns 44)))))

(rove:deftest index-key-storage-keeps-compression-boundaries
    (let* ((column (make-pg-column :name "payload" :type :text :storage #\x))
           (table (make-pg-class :columns (vector column)))
           (index (make-pg-index :columns '(1)))
           (at-target (list (make-string (- +toast-index-target+ 4) :initial-element #\x)))
           (over-target (list (make-string (- +toast-index-target+ 3) :initial-element #\x)))
           (short (list (make-string 128 :initial-element #\x)))
           (inherited (vector (make-heap-compressed-varlena))))
      (let ((key (index-storage-key index table at-target)))
        (rove:ok (equalp key (encode-index-key at-target '(:text)))))
      (let ((key (index-storage-key index table over-target)))
        (rove:ok (btree-storage-key-p key))
        (rove:ok (equalp (btree-logical-key key) (encode-index-key over-target '(:text)))))
      (let ((key (index-storage-key index table short inherited)))
        (rove:ok (btree-storage-key-p key))
        (rove:ok (equalp (btree-logical-key key) (encode-index-key short '(:text)))))
      (setf (pg-column-type column) :bytea)
      (let* ((bytes (make-array (floor +toast-index-target+ 2)
                                :element-type '(unsigned-byte 8) :initial-element 0))
             (key (index-storage-key index table (list bytes))))
        (rove:ok (equalp key (encode-index-key (list bytes) '(:bytea)))))))

(rove:deftest rightmost-and-checked-batches-match-scalar-insertion
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*btree-mutation-generations* (make-hash-table))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (scalar 8813)
             (batched 8814)
             (checked 8815)
             (payload (make-string 120 :initial-element #\x))
             (record (symbol-function 'btree-record-mutation))
             (largest 0)
             (first-checked nil))
         (unwind-protect
              (progn
                (btree-init scalar)
                (btree-init batched)
                (btree-init checked)
                (setf (symbol-function 'btree-record-mutation)
                      (lambda (node &optional (count 1))
                        (when (= node batched) (setf largest (max largest count)))
                        (when (and (= node checked) (null first-checked))
                          (setf first-checked count))
                        (funcall record node count)))
                (with-btree-relation-locks ((list scalar batched checked))
                  ;; Begin below an existing maximum, then cross it, split,
                  ;; repeat a key across batch boundaries and reverse order.
                  (loop for base from 0 below 1280 by 64
                        for keys = (make-array 128 :initial-element nil)
                        for tids = (loop for tid from base below (+ base 64)
                                         for i from 1 by 2
                                         for n = (cond ((zerop tid) 12)
                                                       ((< tid 1000) tid)
                                                       ((< tid 1100) 999)
                                                       (t (- 2000 tid)))
                                         for key = (encode-index-key (list n payload) '(:int4 :text))
                                         do (setf (svref keys i) key)
                                            (btree-insert-unlocked scalar key tid 1)
                                         collect (cons tid 1))
                        do (btree-insert-batch-unlocked batched (make-btree-insert-route)
                                                        keys 1 2 tids nil)
                           (let ((leaves (make-array 64)))
                             (call-with-btree-equal-tid-probe-unlocked
                              checked
                              (lambda (probe)
                                (dotimes (i 64)
                                  (setf (svref leaves i)
                                        (nth-value 1 (funcall probe (svref keys (1+ (* 2 i)))
                                                              (constantly nil)))))))
                             (btree-insert-batch-unlocked checked (make-btree-insert-route :checked-leaves leaves)
                                                          keys 1 2 tids nil)))
                  (rove:ok (> largest 2))
                  ;; The first two keys descend. Only checked probes can group them.
                  (rove:ok (> first-checked 1))
                  (dolist (node (list batched checked))
                    (rove:ok (= (btree-mutation-generation scalar) (btree-mutation-generation node)))
                    (rove:ok (= (buf-nblocks scalar) (buf-nblocks node)))
                    (let ((start (+ +pd-checksum-off+ 2)))
                      (rove:ok (loop for block below (buf-nblocks scalar)
                                     always (null (mismatch (buf-read scalar block)
                                                            (buf-read node block)
                                                            :start1 start :start2 start))))))))
           (setf (symbol-function 'btree-record-mutation) record)
           (smgr-close-all))))))

(cl-spec:defproperty ordered-probes-find-only-empty-gaps
    ((start (range integer -8 136)) (step (range integer 1 72)))
  (:about btree-absent-key-slot)
  (:trials (:normal 64))
  ;; The previous odd key is absent. Try its own gap, physical matches,
  ;; both page ends and jumps beyond the bounded neighbor search.
  (let* ((values (loop for i from 0 below 256 by 4 collect i))
         (page (btree-page-build
                (loop for i in values collect (list (encode-index-key (list i) '(:int4)) i 1)) nil))
         (count (page-lp-count page))
         (from (1+ (* 2 start)))
         (gap (1+ (count-if (lambda (k) (< k from)) values))))
    (dolist (direction '(1 -1) t)
      (dolist (distance (list 1 2 3 12 step 300))
        (let* ((to (+ from (* direction distance)))
               (target (encode-index-key (list to) '(:int4)))
               (expected (unless (member to values) (1+ (count-if (lambda (k) (< k to)) values)))))
          (assert (eql expected (btree-absent-key-slot page count target gap direction))))))))

(rove:deftest test-ordered-unique-probes
    (unit-check-property 'ordered-probes-find-only-empty-gaps)
  (flet ((key (i) (encode-index-key (list i) '(:int4))))
    (let ((page (btree-page-build (loop for i in '(0 8 16) collect (list (key i) i 1)) nil)))
      (page-mark-unused page 2)
      (rove:ok (null (btree-absent-key-slot page 3 (key 6) 2 1)))
      (rove:ok (null (btree-absent-key-slot page 3 (key 10) 3 -1))))))

(cl-spec:defproperty checked-groups-match-scalar-splits
    ((seed (range integer 0 65535)))
  (:about btree-insert-checked-groups)
  (:trials (:normal 8))
  (call-with-wal-scan-test-files
   nil 0
   (lambda ()
     (let ((*relation-streams* (make-hash-table :test #'equal))
           (*wal-ready* nil)
           (*backend* (make-backend :xid 44))
           (scalar 8821)
           (grouped 8822)
           (payload (make-string 120 :initial-element #\x))
           (state (sb-ext:seed-random-state seed)))
       (unwind-protect
            (progn
              (btree-init scalar)
              (btree-init grouped)
              (with-btree-relation-locks ((list scalar grouped))
                ;; A physical match in a single leaf has no ambiguous separator.
                (let ((key (encode-index-key (list -1 payload) '(:int4 :text))))
                  (btree-insert-unlocked scalar key 5 1)
                  (btree-insert-unlocked grouped key 5 1)
                  (assert (null (btree-probe-insert-groups grouped (vector key))))
                  ;; A previous gap must never hide a tuple in either direction.
                  (dolist (i '(-4 2))
                    (let ((other (encode-index-key (list i payload) '(:int4 :text))))
                      (assert (null (btree-probe-insert-groups grouped (vector other key)))))))
                ;; Interleave disjoint key sets. Wide entries force multiple
                ;; old leaves to split while retrying the pending suffixes.
                (dotimes (batch 4)
                  (let* ((size 257)
                         (keys (make-array size))
                         (step (+ 2 (random (- size 2) state)))
                         (tids (loop for i below size
                                     for rank = (case batch
                                                  (0 i)
                                                  (1 (- size 1 i))
                                                  (t (mod (* step i) size)))
                                     for k = (+ batch (* 4 rank))
                                     for tid = (cons batch (1+ i))
                                     do (setf (svref keys i) (encode-index-key (list k payload) '(:int4 :text)))
                                        (btree-insert-unlocked scalar (svref keys i) (car tid) (cdr tid))
                                     collect tid)))
                    (let ((groups (btree-probe-insert-groups grouped keys)))
                      (assert groups)
                      (assert (eql (case batch (0 1) (1 -1))
                                   (btree-insert-groups-direction groups)))
                      (when (plusp batch)
                        (assert (> (hash-table-count (btree-insert-groups-heads groups)) 1)))
                      (let ((key (svref keys 0)))
                        (assert (null (btree-probe-insert-groups grouped (vector key (copy-seq key)))))
                        (assert (null (btree-probe-insert-groups
                                       grouped (vector key (svref keys 1) (copy-seq key)))))
                        (btree-insert-checked-groups grouped groups keys tids nil)
                        (assert (null (btree-probe-insert-groups grouped (vector key))))))))
                (let ((start (+ +pd-checksum-off+ 2)))
                  (and (plusp (btree-read-meta grouped))
                       (= (buf-nblocks scalar) (buf-nblocks grouped))
                       (loop for block below (buf-nblocks scalar)
                             always (null (mismatch (buf-read scalar block) (buf-read grouped block)
                                                    :start1 start :start2 start)))))))
         (smgr-close-all)
         (btree-forget scalar)
         (btree-forget grouped))))))

(cl-spec:defproperty checked-group-insertion-gaps
    ((turn (range integer 1 63)) (stride (range integer 1 16)) (limit (range integer 0 64)))
  (:about btree-offer-checked-group)
  (:trials (:normal 64))
  ;; Odd incoming keys occupy gaps between the existing even keys.
  ;; Test a direction change, including keys in the same original gap.
  (dolist (descending '(nil t) t)
    (let* ((keys (make-array 64))
           (pending (make-array 64))
           (links (make-array 64 :initial-element nil))
           (slots (make-array 64))
           (present (loop for i from 1 to 64 by stride collect (* 2 i)))
           (offered 0))
      (dotimes (i 64)
        (let* ((rank (if (< i turn) i (+ turn (- 63 i))))
               (value (1+ (* 2 (if descending (- 63 rank) rank)))))
          (setf (svref keys i) (encode-index-key (list value) '(:int4))
                (svref pending i) value
                (svref slots i) (1+ (count-if (lambda (k) (< k value)) present)))
          (when (< i 63) (setf (svref links i) (1+ i)))))
      (btree-offer-checked-group
       keys (make-btree-insert-groups :links links :slots slots) 0 pending
       (lambda (key value slot)
         (assert (eq key (svref keys offered)))
         (when (<= offered turn) (assert slot))
         (when slot (assert (= slot (1+ (count-if (lambda (k) (< k value)) present)))))
         (prog1 (< offered limit)
           (push value present)
           (incf offered))))
      (assert (= offered (min 64 (1+ limit))))
      (assert (loop for i below 64 always (eq (< i limit) (null (svref pending i))))))))

(rove:deftest test-checked-group-gaps
    (unit-check-property 'checked-group-insertion-gaps))

(rove:deftest test-checked-groups
    (unit-check-property 'checked-groups-match-scalar-splits))

(cl-spec:defproperty grouped-build-retains-physical-order
    ((seed (range integer 0 65535)) (groups (range integer 3 97)))
  (:about btree-insert-build-batch)
  (:trials (:normal 12))
  (call-with-wal-scan-test-files
   nil 0
   (lambda ()
     (let ((*relation-streams* (make-hash-table :test #'equal))
           (*wal-ready* nil)
           (*backend* (make-backend :xid 44))
           (node 8818)
           (state (sb-ext:seed-random-state seed))
           (expected nil))
       (unwind-protect
            (progn
              (btree-init node)
              (with-btree-relation-lock (node)
                ;; Include equal keys, splits, a short final batch and changes
                ;; between grouped and low-budget insertion on the same tree.
                (loop for base from 0 below 2055 by 256
                      for count = (min 256 (- 2055 base))
                      for keys = (make-array 256)
                      for tids = (loop for i below count
                                       for tid = (cons (+ base i) 1)
                                       for key = (encode-index-key
                                                  (list (random groups state) (random 31 state))
                                                  '(:int2 :int8))
                                       do (setf (svref keys i) key)
                                          (push (cons key tid) expected)
                                       collect tid)
                      do (if (= base 1024)
                             (btree-insert-grouped-build-batch node keys count tids)
                             (btree-insert-build-batch node keys count tids nil
                                                       (if (= base 768) 0 49152))))
                (let ((cursor (open-btree-scan-cursor-unlocked node nil nil)))
                  (and (plusp (btree-read-meta node))
                       (loop for (key . tid) in (stable-sort (nreverse expected) #'key< :key #'car)
                             always (equal tid (btree-scan-next-tid cursor)))
                       (null (btree-scan-next-tid cursor))))))
         (smgr-close-all)
         (btree-forget node))))))

(rove:deftest test-grouped-build-order
    (unit-check-property 'grouped-build-retains-physical-order))

(defun check-btree-batch-refresh (node mode)
  "Check the rerouting budget for builds and a descending unique batch."
  (call-with-wal-scan-test-files
   nil 0
   (lambda ()
     (let* ((*relation-streams* (make-hash-table :test #'equal))
            (*wal-ready* nil)
            (*backend* (make-backend :xid 44))
            (scattered-p (eq mode :scattered))
            (count 256)
            (keys (make-array count))
            (payload (make-string 200 :initial-element #\x))
            (tids (loop for i downfrom (1- count) to 0
                        do (setf (svref keys (- count 1 i))
                                 (encode-index-key (list (1+ (* 2 i)) payload) '(:int4 :text)))
                        collect (cons (1+ (* 2 i)) 1)))
            (route (symbol-function 'btree-route-batch-leaves))
            (starts nil))
       (unwind-protect
            (progn
              (btree-init node)
              ;; Seeding even keys forces a build to scatter across old leaves.
              ;; Otherwise both writers see only one old leaf. The sorted build
              ;; can append to the right edge, the descending batch cannot.
              (when scattered-p
                (with-btree-relation-lock (node)
                  (loop for i below (* 2 count) by 2
                        do (btree-insert-unlocked node
                                                  (encode-index-key (list i payload) '(:int4 :text))
                                                  i 1))))
              (setf (symbol-function 'btree-route-batch-leaves)
                    (lambda (target keys leaves start scratch)
                      (prog1 (funcall route target keys leaves start scratch)
                        (when (= node target)
                          (push (cons start (length keys)) starts)))))
              (with-btree-relation-lock (node)
                (let ((before (buf-nblocks node)))
                  (if (eq mode :checked)
                      (let ((groups (btree-probe-insert-groups node keys)))
                        (assert groups)
                        (btree-insert-checked-groups node groups keys tids nil))
                      (btree-insert-build-batch node keys count tids nil 49152))
                  (rove:ok (> (buf-nblocks node) before)))
                (let ((initial (car (last starts))))
                  (rove:ok (zerop (car initial)))
                  (if (eq mode :rightmost)
                      (rove:ok (= 1 (length starts)))
                      (rove:ok (some (lambda (entry) (plusp (car entry))) starts)))
                  (rove:ok (<= (loop for (start . n) in starts sum (- n start))
                               (* 2 (cdr initial)))))
                (let ((cursor (open-btree-scan-cursor-unlocked node nil nil)))
                  (rove:ok (loop for i from (if scattered-p 0 1) below (* 2 count) by (if scattered-p 1 2)
                                 always (equal (cons i 1) (btree-scan-next-tid cursor))))
                  (rove:ok (null (btree-scan-next-tid cursor))))))
         (setf (symbol-function 'btree-route-batch-leaves) route)
         (smgr-close-all)
         (btree-forget node))))))

(rove:deftest grouped-build-refreshes-after-split
    (check-btree-batch-refresh 8819 :scattered)
  (check-btree-batch-refresh 8824 :rightmost))

(rove:deftest checked-group-refreshes-after-split
    (check-btree-batch-refresh 8823 :checked))

(cl-spec:defproperty private-postings-match-ordinary-packing
    ((seed (range integer 0 65535)) (groups (range integer 1 32)))
  (:about btree-pack-private-postings)
  (:trials (:normal 12))
  (let* ((state (sb-ext:seed-random-state seed))
         (keys (loop for i below groups
                     collect (encode-index-key (list (make-string (1+ i) :initial-element #\a)) '(:text))))
         (rows (loop for i below 513
                     collect (list (nth (random groups state) keys) (floor i 37) (1+ (mod i 37)))))
         (cells (loop for (key block off) in rows collect (cons key (btree-tid-key block off))))
         (expected (btree-pack-leaf-entries (sort rows #'leaf-entry-less-p)))
         (actual (btree-pack-private-postings (sort-private-index-entries cells 8192))))
    (and (= (length actual) (length expected))
         (loop for (key . value) in actual
               for item in expected
               always (if (btree-leaf-posting-p item)
                          (and (key= key (btree-leaf-posting-key item))
                               (equalp value (encode-leaf-posting item)))
                          (and (key= key (first item))
                               (= value (btree-tid-key (second item) (third item)))))))))

(rove:deftest test-private-posting-packing
    (unit-check-property 'private-postings-match-ordinary-packing))

(rove:deftest detached-index-merge-keeps-ties-and-cleans-up-runs
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*backend* (make-backend :xid 44))
              (*query-temp-directory* (uiop:temporary-directory))
              (node 8822)
              (index (make-pg-index :relfilenode node :columns '(1)))
              (scan (symbol-function 'map-index-build-entries))
              (tail :width)
              (spilled nil))
         ;; At 256 KiB a run holds 3072 short keys. Each run mixes
         ;; a key spanning multiple postings with descending singletons.
         (setf (gethash "work_mem" (backend-settings *backend*)) 256)
         (unwind-protect
              (with-query-temp-files
                (btree-init node)
                (setf (symbol-function 'map-index-build-entries)
                      (lambda (idx table snapshot horizon emit &key keys-only detached-p)
                        (declare (ignore idx table snapshot horizon))
                        (rove:ok (and keys-only detached-p))
                        (dotimes (i 6144)
                          (when (= i 3073)
                            (setf spilled (first (query-temp-owned-pathnames)))
                            (case tail
                              (:cancel (error "cancel test build"))
                              (:corrupt
                               (with-open-file (file spilled :direction :io :if-exists :overwrite
                                                             :element-type '(unsigned-byte 8))
                                 (file-position file 2)
                                 (let ((byte (read-byte file)))
                                   (file-position file 2)
                                   (write-byte (logxor 1 byte) file))))))
                          (let ((k (if (evenp i) 0 (- 3072 (mod i 3072))))
                                (types (if (and (eq tail :width) (= i 3073)) '(:int8) '(:int4))))
                            (funcall emit i 1 (encode-index-key (list k) types) nil nil)))))
                (flet ((build () (try-private-index-build index nil nil nil t)))
                  (rove:ok (null (build)))
                  (rove:ok (and spilled (not (probe-file spilled)) (null (query-temp-owned-pathnames))))
                  (setf tail :cancel spilled nil)
                  (rove:ok (handler-case (progn (build) nil)
                             (simple-error (e) (string= "cancel test build" (princ-to-string e)))))
                  (rove:ok (and spilled (not (probe-file spilled)) (null (query-temp-owned-pathnames))))
                  (setf tail :corrupt spilled nil)
                  (rove:ok (handler-case (progn (build) nil)
                             (simple-error (e) (string= "Index build run checksum mismatch" (princ-to-string e)))))
                  (rove:ok (and spilled (not (probe-file spilled)) (null (query-temp-owned-pathnames))))
                  (rove:ok (= (buf-nblocks node) 2))
                  (setf tail :merge spilled nil)
                  (rove:ok (build))
                  (rove:ok (and spilled (not (probe-file spilled)) (null (query-temp-owned-pathnames)))))
                (rove:ok (equal (btree-search node (encode-index-key '(0) '(:int4)))
                                (loop for i below 6144 by 2 collect (cons i 1))))
                (with-btree-relation-lock (node)
                  (let ((cursor (open-btree-scan-cursor-unlocked node nil nil)))
                    (rove:ok (loop for i below 6144 by 2
                                   always (equal (cons i 1) (btree-scan-next-tid cursor))))
                    (rove:ok (loop for i downfrom 3071 to 1 by 2
                                   always (and (equal (cons i 1) (btree-scan-next-tid cursor))
                                               (equal (cons (+ i 3072) 1) (btree-scan-next-tid cursor)))))
                    (rove:ok (null (btree-scan-next-tid cursor))))))
           (setf (symbol-function 'map-index-build-entries) scan)
           (smgr-close-all)
           (btree-forget node))))))

(rove:deftest concurrent-column-scan-keeps-visible-false-and-null-keys
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*backend* (make-backend :xid 44))
              (columns (vector (make-pg-column :attnum 1 :type :text)
                               (make-pg-column :attnum 2 :type :bool)))
              (table (make-pg-class :relfilenode 8822 :columns columns))
              (index (make-pg-index :columns '(2)))
              (snapshot (make-snapshot-struct :xmin 3 :xmax 50 :xip nil :curcid 1))
              (page (page-init (make-page)))
              (seen nil))
         (unwind-protect
              (progn
                (smgr-create 8822)
                (loop for value in (list nil t +null+ t)
                      for slot from 1
                      for xid = (if (= slot 2) 100 +frozen-xid+)
                      do (page-add-item page (form-heap-tuple (vector "prefix" value) columns xid 0 0 0 slot)))
                (smgr-extend 8822 (wal-stamp-page page 99 8822 0))
                (rove:ok (try-concurrent-column-scan
                          index table snapshot
                          (lambda (block slot key tuple values)
                            (declare (ignore tuple))
                            (push (list block slot key (first values)) seen))))
                (rove:ok (equalp (reverse seen)
                                 (loop for slot in '(1 3 4)
                                       for value in (list nil +null+ t)
                                       collect (list 0 slot (encode-index-key (list value) '(:bool)) value)))))
           (smgr-close-all))))))

(rove:deftest posting-build-adapts-to-budget-and-key-distribution
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*backend* (make-backend :xid 44))
              (write-batch (symbol-function 'btree-insert-build-batch))
              (batches nil))
         (unwind-protect
              (progn
                (setf (symbol-function 'btree-insert-build-batch)
                      (lambda (node keys count tids unique remaining)
                        (push count batches)
                        (funcall write-batch node keys count tids unique remaining)))
                (loop for node in '(8820 8821)
                      for kib in '(64 128)
                      for expected in '((256 256 256 256 256 256 44) (256 512 512 256 44))
                      do (btree-init node)
                         (setf batches nil (gethash "work_mem" (backend-settings *backend*)) kib)
                         (call-with-index-build-inserter
                          (make-pg-index :relfilenode node) nil nil nil nil
                          (lambda (insert)
                            ;; Pack 768 TIDs before distinct keys
                            ;; restore the short batch before the final tail.
                            (dotimes (i 1580)
                              (let ((key (encode-index-key (list (if (< i 768) 0 i)) '(:int4))))
                                (funcall insert i 1 key nil nil)))))
                         (rove:ok (equal expected (reverse batches)))
                         (with-btree-relation-lock (node)
                           (let ((cursor (open-btree-scan-cursor-unlocked node nil nil)))
                             (rove:ok (loop for i below 1580
                                            always (equal (cons i 1) (btree-scan-next-tid cursor))))
                             (rove:ok (null (btree-scan-next-tid cursor)))))))
           (setf (symbol-function 'btree-insert-build-batch) write-batch)
           (smgr-close-all)
           (btree-forget 8820)
           (btree-forget 8821))))))

(rove:deftest dense-build-postings-preserve-every-tid-across-splits
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (node 8816))
         (unwind-protect
              (progn
                (btree-init node)
                (btree-init 8817)
                (with-btree-relation-locks ((list node 8817))
                  ;; Both samples repeat, but two pairs do not justify losing
                  ;; routed insertion for the rest of the batch.
                  (let* ((keys (make-array 64))
                         (tids (loop for i below 64
                                     for k = (if (= (mod i 32) 1) (1- i) i)
                                     do (setf (svref keys i) (encode-index-key (list k) '(:int4)))
                                     collect (cons i 1))))
                    (btree-insert-build-batch 8817 keys 64 tids nil 49152)
                    (rove:ok (= 64 (page-lp-count (buf-read 8817 1)))))
                  (loop for base from 0 below 4096 by 256
                        for keys = (make-array 256)
                        for tids = (loop for i below 256
                                         do (setf (svref keys i) (encode-index-key (list (mod i 4)) '(:int4)))
                                         collect (cons (+ base i) 1))
                        do (btree-insert-build-batch node keys 256 tids nil 49152)
                           (when (zerop base)
                             (rove:ok (= 4 (page-lp-count (buf-read node 1))))))
                  (rove:ok (plusp (btree-read-meta node)))
                  (let ((cursor (open-btree-scan-cursor-unlocked node nil nil)))
                    (rove:ok (loop for k below 4
                                   always (loop for i from k below 4096 by 4
                                                always (equal (cons i 1) (btree-scan-next-tid cursor)))))
                    (rove:ok (null (btree-scan-next-tid cursor))))))
           (smgr-close-all)
           (btree-forget 8817)
           (btree-forget node))))))

(rove:deftest dense-build-posting-fills-the-leaf-with-an-ordered-prefix
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (node 8818)
             (key (encode-index-key '(42) '(:int4))))
         (unwind-protect
              (progn
                (btree-init node)
                (with-btree-relation-lock (node)
                  (let ((before (btree-mutation-generation node)))
                    ;; Ten groups leave room for part of the eleventh.
                    (loop for base from 0 to 1280 by 128
                          for entries = (loop for i from base repeat 128 collect (list key i 1))
                          for posting = (make-btree-leaf-posting :key key :entries entries :count 128)
                          for added = (btree-try-build-posting node posting)
                          do (if (< base 1280)
                                 (rove:ok (eql added 128))
                                 (rove:ok (and added (< 1 added 128)))))
                    (let* ((page (buf-read node 1))
                           (entries (btree-page-entries page nil)))
                      (rove:ok (< (btree-posting-span-limit (length key) (page-free-space page)) 2))
                      (rove:ok (= (length entries) (- (btree-mutation-generation node) before)))
                      (rove:ok (loop for (nil block off) in entries for i from 0
                                     always (and (= block i) (= off 1))))))))
           (smgr-close-all)
           (btree-forget node))))))

(rove:deftest rightmost-insert-route-preserves-btree-pages
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (original 8811)
             (routed 8812)
             (route (make-btree-insert-route))
             (payload (make-string 220 :initial-element #\x))
             (read-meta (symbol-function 'btree-read-meta))
             (original-reads 0)
             (routed-reads 0))
         (unwind-protect
              (progn
                (btree-init original)
                (btree-init routed)
                (setf (symbol-function 'btree-read-meta)
                      (lambda (node)
                        (cond ((= node original) (incf original-reads))
                              ((= node routed) (incf routed-reads)))
                        (funcall read-meta node)))
                (with-btree-relation-locks ((list original routed))
                  (loop for tid from 0 below 1800
                        for number = (cond ((< tid 1500) (* 2 tid))
                                           ((< tid 1600) 2998)
                                           (t (- 3600 tid)))
                        for key = (encode-index-key (list number payload) '(:int4 :text))
                        do (btree-insert-unlocked original key tid 1)
                           (btree-insert-unlocked routed key tid 1 nil nil route))
                  (rove:ok (> original-reads 1))
                  (rove:ok (= routed-reads 1)
                           "the writer route reads metadata once even as the root splits")
                  (rove:ok (>= (btree-read-meta routed) 2))
                  (rove:ok (= (btree-mutation-generation original) (btree-mutation-generation routed)))
                  (rove:ok (= (buf-nblocks original) (buf-nblocks routed)))
                  ;; WAL position and checksum are specific to the relation.
                  (let ((start (+ +pd-checksum-off+ 2)))
                    (rove:ok (loop for block below (buf-nblocks original)
                                   always (null (mismatch (buf-read original block)
                                                          (buf-read routed block)
                                                          :start1 start :start2 start)))))))
           (setf (symbol-function 'btree-read-meta) read-meta)
           (smgr-close-all))))))

#+x86-64
(rove:deftest plain-leaf-refill-preserves-cursor-position
    (let ((page (page-init))
          (item (make-array 12 :element-type '(unsigned-byte 8) :initial-element 0))
          (posting (make-array 18 :element-type '(unsigned-byte 8) :initial-element 0)))
      (page-set-u16 item 0 4)
      (dotimes (index 40)
        (page-set-u32 item 6 (+ 70000 index))
        (page-set-u16 item 10 (1+ index))
        (assert (page-add-item page item)))
      (page-set-u16 posting 0 (logior +btree-posting-flag+ 4))
      (page-set-u32 posting 6 81000)
      (page-set-u16 posting 10 101)
      (page-set-u32 posting 12 81001)
      (page-set-u16 posting 16 102)
      (assert (page-add-item page posting :offset-number 7))
      (page-mark-dead page 8)
      (labels ((open-cursor (step)
                 (let ((slots (page-lp-count page)))
                   (make-btree-scan-cursor
                    :step step
                    :stack (list (make-btree-scan-frame :level 0 :page page :bounds-checked-p t
                                                        :next (if (plusp step) 1 slots)
                                                        :end (if (plusp step) slots 1))))))
               (read-scalar (cursor)
                 (loop for tid = (btree-scan-next-tid cursor) while tid collect tid)))
        (dolist (step '(1 -1))
          (let ((scalar (open-cursor step))
                (trial (open-cursor step))
                (pull (make-btree-plain-leaf-tid-puller))
                (scratch (cons nil nil))
                (packed (make-array 32 :element-type '(unsigned-byte 64))))
            (let* ((frame (car (btree-scan-cursor-stack trial)))
                   (first (btree-scan-frame-next frame))
                   (last (btree-scan-frame-end frame)))
              (rove:ok (= (btree-refill-plain-leaf-tids page packed first last step)
                          (if (plusp step) 6 32)))
              (rove:ok (= (ldb (byte 32 0) (aref packed 0))
                          (if (plusp step) 70000 70039))))
            (dotimes (index 4)
              (rove:ok (equal (btree-scan-next-tid scalar) (funcall pull trial nil scratch))))
            (let ((expected (read-scalar scalar)))
              (rove:ok (= (length expected) 37))
              (rove:ok (equal expected (read-scalar (clone-select-index-cursor trial))))
              (rove:ok (equal expected
                              (loop for tid = (funcall pull trial nil scratch)
                                    while tid collect (cons (car tid) (cdr tid))))))))
        (page-set-lp page 3 (1- (length page)) +lp-normal+ 12)
        (let ((cursor (open-cursor 1))
              (pull (make-btree-plain-leaf-tid-puller))
              (scratch (cons nil nil)))
          (rove:ok (equal (funcall pull cursor nil scratch) '(70000 . 1)))
          (rove:ok (equal (funcall pull cursor nil scratch) '(70001 . 2)))
          (rove:ok (signals-sqlstate-p "XX001" (funcall pull cursor nil scratch)))))))

(rove:deftest right-edge-proof-respects-inclusive-prefix-bounds
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*btree-mutation-generations* (make-hash-table))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (node 8813)
             (payload (make-string 220 :initial-element #\x)))
         (unwind-protect
              (progn
                (btree-init node)
                (with-btree-relation-locks ((list node))
                  (rove:ok (btree-right-edge-below-bound-p
                            node (make-btree-scan-bound :prefix (encode-index-key '(0) '(:int4)))))
                  (loop for i below 1800
                        for key = (encode-index-key (list (* 2 i) payload) '(:int4 :text))
                        do (btree-insert-unlocked node key i 1))
                  (rove:ok (>= (btree-read-meta node) 2))
                  (dolist (number '(-1 0 257 3597 3598 3599 4400))
                    (let* ((lower (make-btree-scan-bound
                                   :prefix (encode-index-key (list number) '(:int4))))
                           (proved (btree-right-edge-below-bound-p node lower)))
                      (rove:ok (eq proved
                                   (not (btree-scan-next-tid
                                         (open-btree-scan-cursor-unlocked node lower nil)))))
                      (rove:ok (eq proved (> number 3598)))))))
           (smgr-close-all)
           (btree-forget node))))))

(cl-spec:defproperty integer-expression-probes-fit-the-encoded-key
    ((value (range integer -100000 100000)))
  (:about expression-index-probe-value)
  (:trials (:normal 150))
  (let ((operand (list :const value :type :int4)))
    (and (eql value (expression-index-probe-value operand :int8))
         (eql (when (<= -32768 value 32767) value)
              (expression-index-probe-value operand :int2)))))

(rove:deftest expression-index-probes-respect-integer-widths
    (unit-check-property 'integer-expression-probes-fit-the-encoded-key)
  (dolist (input '(:int2 :int4 :int8))
    (dolist (target '(:int2 :int4 :int8))
      (let* ((parameter (list :parameter 1 :type input))
             (term (list :binop "=" (list :col 1 :type target) parameter :type :bool))
             (fits (<= (sql-integer-byte-width input) (sql-integer-byte-width target))))
        (multiple-value-bind (value qual runtime)
            (expression-index-key-equality 1 target (list term))
          (rove:ok (null value))
          (rove:ok (eq qual (and fits term)))
          (rove:ok (eq runtime (and fits parameter)))))))
  (dolist (n '(-32769 -32768 32767 32768))
    (let ((cast (list :cast (list :const n :type :int4) :type :int2)))
      (rove:ok (eql (when (<= -32768 n 32767) n)
                    (expression-index-probe-value cast :int8))))))

(cl-spec:defproperty leaf-prefix-interval-agrees-with-scalar-scan
    ((low (range integer 0 17)) (high (range integer 0 17)) (hole (range integer 0 64)))
  (:about btree-scan-leaf-range btree-scan-next-tid)
  (:trials (:normal 64))
  (let* ((entries (loop for i below 64 collect (list (vector (floor i 4) (mod i 4)) 5 (1+ i))))
         (page (btree-page-build entries nil)))
    (when (plusp hole) (page-mark-dead page hole))
    (loop for lower in (list nil (make-btree-scan-bound :prefix (vector low))
                             (make-btree-scan-bound :prefix (vector low) :inclusive-p nil))
          always
          (loop for upper in (list nil (make-btree-scan-bound :prefix (vector high))
                                   (make-btree-scan-bound :prefix (vector high) :inclusive-p nil))
                always
                (multiple-value-bind (first last checked) (btree-scan-leaf-range page lower upper)
                  (loop for step in '(1 -1)
                        for frame = (make-btree-scan-frame :level 0 :page page :bounds-checked-p checked
                                                           :next (if (plusp step) first last)
                                                           :end (if (plusp step) last first))
                        for cursor = (make-btree-scan-cursor :step step :stack (list frame)
                                                             :lower lower :upper upper)
                        for pull = #+x86-64 (make-btree-plain-leaf-tid-puller)
                        #-x86-64 #'btree-scan-next-tid
                        for scratch = (cons nil nil)
                        always
                        (equal (loop for slot from 1 to 64
                                     for pos = (if (plusp step) slot (- 65 slot))
                                     for tid = (btree-scan-leaf-tid page pos lower upper)
                                     when tid collect (cdr tid))
                               (loop for tid = (funcall pull cursor nil scratch)
                                     while tid collect (cdr tid)))))))))

(rove:deftest range-probes-handle-postings-and-defer-corruption
    (let* ((key #(2 0))
           (posting (make-btree-leaf-posting :key key :count 2
                                             :entries (list (list key 5 2) (list key 5 3))))
           (page (btree-page-build (list (list #(1) 5 1) posting
                                         (list #(2 1) 5 4) (list #(3) 5 5)) nil))
           (bound (make-btree-scan-bound :prefix #(2))))
      (rove:ok (equal '(2 3 t) (multiple-value-list (btree-scan-leaf-range page bound bound))))
      (dolist (step '(1 -1))
        (let* ((frame (make-btree-scan-frame :level 0 :page page :bounds-checked-p t
                                             :next (if (plusp step) 2 3) :end (if (plusp step) 3 2)))
               (cursor (make-btree-scan-cursor :step step :stack (list frame)
                                               :lower bound :upper bound)))
          (rove:ok (equal (if (plusp step) '(2 3 4) '(4 3 2))
                          (loop for tid = (btree-scan-next-tid cursor) while tid collect (cdr tid))))))
      (let ((bad (copy-seq page)))
        (setf (page-lower bad) (+ +blcksz+ +size-of-item-id+))
        (rove:ok (equal (list 1 (page-lp-count bad) nil)
                        (multiple-value-list (btree-scan-leaf-range bad nil bound)))))
      (page-set-lp page 4 (1- (length page)) +lp-normal+ 12)
      (rove:ok (equal '(1 4 nil) (multiple-value-list (btree-scan-leaf-range page nil bound))))
      (rove:ok (equal '(5 . 1) (btree-scan-leaf-tid page 1 nil bound)))
      (rove:ok (signals-sqlstate-p "XX001" (btree-scan-leaf-tid page 4 nil bound)))))

(rove:deftest range-cut-keeps-a-partly-consumed-posting-and-owns-its-bound
    (let* ((a #(1 3))
           (b #(1 9))
           (items (list (make-btree-leaf-posting :key a :count 3 :entries
                                                 (list (list a 5 1) (list a 5 4) (list a 5 3)))
                        (make-btree-leaf-posting :key b :count 2 :entries
                                                 (list (list b 5 2) (list b 5 5))))))
      (dolist (step '(1 -1))
        (let* ((page (btree-page-build items nil))
               (frame (make-btree-scan-frame :level 0 :page page :bounds-checked-p t
                                             :next (if (plusp step) 1 2) :end (if (plusp step) 2 1)))
               (parent (make-btree-scan-frame :level 1 :next 0 :end 0))
               (cursor (make-btree-scan-cursor :step step :stack (list frame parent)))
               (first (btree-scan-next-tid cursor))
               (bound (isolate-btree-scan-prefix cursor)))
          (rove:ok (btree-scan-bound-p bound))
          (rove:ok (btree-scan-bound-inclusive-p bound))
          (rove:ok (equal (list frame) (btree-scan-cursor-stack cursor)))
          (rove:ok (equal (if (plusp step) '(1 4 3) '(5 2))
                          (cons (cdr first)
                                (loop for tid = (btree-scan-next-tid cursor) while tid collect (cdr tid)))))
          (fill page 0)
          (rove:ok (equalp (if (plusp step) b a) (btree-scan-bound-prefix bound)))))))

(cl-spec:defproperty range-cuts-partition-one-leaf-in-scan-order
    ((n (range integer 2 80)) (run (range integer 1 7)) (shift (range integer 0 7)))
  (:about isolate-btree-scan-prefix btree-scan-leaf-range)
  (:trials (:normal 96))
  (let* ((entries (loop for i from 1 to n
                        collect (list (vector 9 (floor (+ shift i) run)) 5 i)))
         (page (btree-page-build entries nil)))
    (loop for step in '(1 -1)
          for first = (if (plusp step) 1 n)
          for last = (if (plusp step) n 1)
          for frame = (make-btree-scan-frame :level 0 :page page :bounds-checked-p t :next first :end last)
          for cursor = (make-btree-scan-cursor :step step :stack (list frame))
          for head = (btree-scan-next-tid cursor)
          for cut = (isolate-btree-scan-prefix cursor)
          for expected = (loop for i from 0 below n collect (+ first (* step i)))
          for actual = (cons (cdr head) (loop for tid = (btree-scan-next-tid cursor)
                                              while tid collect (cdr tid)))
          always
          (and (eq (not (null cut))
                   (/= (floor (+ shift last) run) (floor (+ shift (- last step)) run)))
               (equal expected
                      (if cut
                          (multiple-value-bind (lo hi)
                              (btree-scan-leaf-range page (when (plusp step) cut) (when (minusp step) cut))
                            (append actual (loop for slot from lo to hi
                                                 collect (cdr (btree-scan-leaf-tid page slot nil nil)))))
                          actual))))))

(rove:deftest range-cut-declines-ambiguous-and-damaged-edges
    (unit-check-property 'range-cuts-partition-one-leaf-in-scan-order :seed 161505 :expected-trials 96)
  (dolist (issue '(:unchecked :empty :equal :hole :short :bad-predecessor :segmented))
    (let* ((page (btree-page-build (list (list #(1) 3 1) (list #(2) 3 2)
                                         (list (case issue
                                                 (:equal #(2))
                                                 (:segmented
                                                  (make-btree-storage-key :logical #(3)
                                                                          :payload #(0 1 0 0 0 1 0 0 0 3)))
                                                 (t #(3))) 3 3)) nil))
           (frame (make-btree-scan-frame :level 0 :page page :bounds-checked-p (not (eq issue :unchecked))
                                         :next (if (eq issue :empty) 4 2) :end 3))
           (stack (list frame (make-btree-scan-frame :level 1)))
           (cursor (make-btree-scan-cursor :stack stack)))
      (case issue
        (:hole (page-mark-dead page 3))
        (:short (page-set-lp page 3 (1- (length page)) +lp-normal+ 1))
        (:bad-predecessor (page-set-lp page 2 (1- (length page)) +lp-normal+ 1)))
      (rove:ok (not (isolate-btree-scan-prefix cursor)))
      (rove:ok (and (eq stack (btree-scan-cursor-stack cursor)) (= 3 (btree-scan-frame-end frame)))))))

(cl-spec:defproperty branch-prefix-cuts-match-decoded-children
    ((lo (range integer 0 17)) (hi (range integer 0 17)) (n (range integer 1 64)))
  (:about btree-scan-page-children btree-scan-child-range)
  (:trials (:normal 64))
  (let* ((items (loop for i below n
                      collect (cons (if (zerop i) #(99) (vector (floor i 4) (mod i 4)))
                                    (+ #xffff0000 i))))
         (entries (coerce items 'simple-vector))
         (page (btree-page-build items t)))
    (flet ((bounds (value)
             (list nil (make-btree-scan-bound :prefix (vector value))
                   (make-btree-scan-bound :prefix (vector value) :inclusive-p nil))))
      (loop for lower in (bounds lo)
            always (loop for upper in (bounds hi)
                         always (multiple-value-bind (first last)
                                    (btree-scan-child-range entries lower upper)
                                  (equalp (btree-scan-page-children page lower upper)
                                          (coerce (loop for i from first to last
                                                        collect (cdr (aref entries i)))
                                                  'vector))))))))

(rove:deftest branch-range-fallback-retains-live-predecessor
    (unit-check-property 'branch-prefix-cuts-match-decoded-children)
  (let* ((packed (make-btree-storage-key :logical #(2)
                                         :payload #(0 1 0 0 0 1 0 0 0 2)))
         (items (list (cons #(9) 11) (cons #(1) 12) (cons packed 13)
                      (cons #(2 1) 14) (cons #(3) 15)))
         (page (btree-page-build items t))
         (bound (make-btree-scan-bound :prefix #(2))))
    (rove:ok (equalp #(12 13 14) (btree-scan-page-children page bound bound)))
    (page-mark-dead page 2)
    (rove:ok (equalp #(11 13 14) (btree-scan-page-children page bound bound)))
    (page-mark-dead page 3)
    (rove:ok (equalp #(11 14) (btree-scan-page-children page bound bound)))
    (rove:ok (equalp #() (btree-scan-page-children (btree-new-page t) nil nil)))))

(rove:deftest test-btree-scan-boundaries
    (unit-check-property 'leaf-prefix-interval-agrees-with-scalar-scan)
  (let* ((lower (make-btree-scan-bound :prefix #(2) :inclusive-p nil))
         (upper (make-btree-scan-bound :prefix #(4)))
         (entries #((#(9) . 11) (#(2 0) . 12) (#(2 1) . 13)
                    (#(3) . 14) (#(4 0) . 15) (#(5) . 16)))
         (leaf (btree-page-build
                '((#(2 0) 0 1) (#(3 0) 0 2) (#(4 0) 0 3)
                  (#(4 1) 0 4) (#(4 2) 0 5) (#(5 0) 0 6)) nil)))
    (rove:ok (equal '(2 4) (multiple-value-list (btree-scan-child-range entries lower upper)))
             "an exclusive lower bound skips duplicate-only children")
    (rove:ok (equal '(0 4) (multiple-value-list
                            (btree-scan-child-range entries (make-btree-scan-bound :prefix #(2)) upper)))
             "an inclusive lower bound keeps the preceding child despite its stale separator")
    (rove:ok (btree-scan-empty-p lower (make-btree-scan-bound :prefix #(2 1)))
             "an exclusive lower prefix rejects every suffix up to an upper bound inside it")
    (rove:ok (not (btree-scan-empty-p (make-btree-scan-bound :prefix #(4 1)) upper))
             "an inclusive upper prefix can contain a longer lower bound")
    (page-mark-dead leaf 5)
    (dolist (step '(1 -1))
      (let* ((last (page-lp-count leaf))
             (frame (make-btree-scan-frame :level 0 :page leaf
                                           :next (if (plusp step) 1 last)
                                           :end (if (plusp step) last 1)))
             (cursor (make-btree-scan-cursor :lower lower :upper upper
                                             :step step :stack (list frame))))
        (rove:ok (equal (if (plusp step) '(2 3 4) '(4 3 2))
                        (loop for tid = (btree-scan-next-tid cursor)
                              while tid collect (cdr tid)))
                 "apply prefix inclusivity in both directions and skip dead slots")))))

(rove:deftest page-u16-preserves-unaligned-and-boundary-loads
    (let ((bytes (make-array 4 :element-type '(unsigned-byte 8)
                               :initial-contents '(255 0 128 4))))
      (rove:ok (= (page-u16 bytes 0) #x00ff))
      (rove:ok (= (page-u16 bytes 1) #x8000))
      (rove:ok (= (page-u16 bytes 2) #x0480))
      (dolist (offset '(-1 3))
        (rove:ok (handler-case (progn (page-u16 bytes offset) nil)
                   (error () t))))))

(rove:deftest page-u32-preserves-unaligned-and-boundary-loads
    (let ((bytes (make-array 12 :element-type '(unsigned-byte 8)
                                :initial-contents '(255 0 128 4 90 166 1 222 51 123 9 240))))
      (loop for offset from 0 to (- (length bytes) 4)
            do (rove:ok (= (page-u32 bytes offset)
                           (loop for byte below 4
                                 sum (ash (aref bytes (+ offset byte)) (* 8 byte))))))
      (dolist (offset '(-1 9))
        (rove:ok (handler-case (progn (page-u32 bytes offset) nil)
                   (error () t))))))

(rove:deftest page-u64-preserves-unaligned-and-boundary-loads
    (let ((bytes (make-array 12 :element-type '(unsigned-byte 8)
                                :initial-contents '(255 0 128 4 90 166 1 222 51 123 9 240))))
      (loop for offset from 0 to (- (length bytes) 8)
            do (rove:ok (= (page-u64 bytes offset)
                           (loop for byte below 8
                                 sum (ash (aref bytes (+ offset byte)) (* 8 byte))))))
      (dolist (offset '(-1 5))
        (rove:ok (handler-case (progn (page-u64 bytes offset) nil)
                   (error () t))))))

(rove:deftest line-pointer-length-preserves-all-fifteen-bits
    (let ((page (make-page)))
      (page-set-lp page 1 #x1abc +lp-normal+ #x4001)
      (rove:ok (= (page-u32 page +size-of-page-header+) #x80029abc))
      (rove:ok (equal (multiple-value-list (page-get-lp page 1))
                      (list #x1abc +lp-normal+ #x4001)))))

(rove:deftest test-live-page-items-stop
    (let ((page (page-init (make-page)))
          (page-evaluations 0)
          (seen '()))
      (dotimes (i 3)
        (page-add-item page (make-array 8 :element-type '(unsigned-byte 8)
                                          :initial-element i)))
      (page-mark-dead page 2)
      (do-live-page-items ((progn (incf page-evaluations) page) offnum off len)
        (rove:ok (and (plusp off) (plusp len)) "live page item has storage")
        (push offnum seen))
      (rove:ok (equal (nreverse seen) '(1 3))
               "live page iteration skips dead slots")
      (rove:ok (= page-evaluations 1) "live page iterator evaluates PAGE once")
      (flet ((first-live-item ()
               (do-live-page-items (page offnum off len)
                 (when (and (plusp off) (plusp len))
                   (return-from first-live-item offnum)))
               nil))
        (rove:ok (equal (first-live-item) 1)
                 "live page iteration preserves nonlocal early return"))))

(rove:deftest test-live-page-item-guard
    (let ((page (page-init (make-page)))
          (page-evaluations 0)
          (offnum-evaluations 0))
      (page-add-item page #(1 2 3))
      (multiple-value-bind (off len)
          (with-live-page-item ((progn (incf page-evaluations) page)
                                (progn (incf offnum-evaluations) 1)
                                item-off item-len)
            (values item-off item-len))
        (rove:ok (and (plusp off) (plusp len))
                 "single live page item binds its tuple location")
        (rove:ok (= page-evaluations 1)
                 "single live page item evaluates PAGE once")
        (rove:ok (= offnum-evaluations 1)
                 "single live page item evaluates OFFNUM once"))
      (page-mark-dead page 1)
      (let ((body-ran nil)
            (line-pointer-reads 0))
        ;; Observe one real directory read before checking both boundaries.
        (flet ((page-get-lp (source offnum)
                 (incf line-pointer-reads)
                 (page-get-lp source offnum)))
          (dolist (slot '(1 0 2))
            (with-live-page-item (page slot item-off item-len)
              (setf body-ran (list item-off item-len)))
            (rove:ok (not body-ran) "dead and out-of-range slots skip the body")
            (rove:ok (= line-pointer-reads 1)
                     "only the in-range dead slot reads the directory"))))))

(rove:deftest invalid-page-item-span-preserves-destination
    (let* ((page (page-init (make-page)))
           (before (copy-seq page))
           (data (make-page)))
      (rove:ok (rove:signals (page-add-item page data :start 5 :end 4) 'error))
      (rove:ok (equalp before page))
      (rove:ok (rove:signals (page-add-item page data :end (1+ (length data))) 'error))
      (rove:ok (equalp before page))))

(rove:deftest page-init-clears-recycled-pages-and-builds-fresh-pages
    (let* ((fresh (page-init))
           (recycled (make-array +blcksz+ :element-type '(unsigned-byte 8)
                                          :initial-element 255))
           (backing (make-array (+ 2 +blcksz+) :element-type '(unsigned-byte 8)
                                               :initial-element 255))
           (displaced (make-array +blcksz+ :element-type '(unsigned-byte 8)
                                           :displaced-to backing :displaced-index-offset 1)))
      (rove:ok (= (page-lower fresh) +size-of-page-header+))
      (rove:ok (= (page-upper fresh) +blcksz+))
      (rove:ok (= (page-u16 fresh +pd-special-off+) +blcksz+))
      (rove:ok (= (page-u16 fresh +pd-pagesize-version-off+)
                  (logior +blcksz+ +pg-page-layout-version+)))
      (rove:ok (loop for index from +size-of-page-header+ below +blcksz+
                     always (zerop (aref fresh index))))
      (dolist (page (list recycled displaced))
        (rove:ok (eq (page-init page) page))
        (rove:ok (equalp page fresh)))
      (rove:ok (= (aref backing 0) (aref backing (1+ +blcksz+)) 255))))

(rove:deftest page-u32-writes-preserve-surrounding-bytes
    (let* ((backing (make-array 10 :element-type '(unsigned-byte 8) :initial-element 99))
           (displaced (make-array 8 :element-type '(unsigned-byte 8)
                                    :displaced-to backing :displaced-index-offset 1)))
      (dolist (bytes (list (make-array 8 :element-type '(unsigned-byte 8) :initial-element 99)
                           displaced))
        (rove:ok (= (page-set-u32 bytes 1 #x01020304) #x01020304))
        (rove:ok (equalp bytes #(99 4 3 2 1 99 99 99)))
        (rove:ok (= (page-set-u32 bytes 4 #x89abcdef) #x89abcdef))
        (rove:ok (equalp bytes #(99 4 3 2 #xef #xcd #xab #x89)))
        (rove:ok (= (page-set-u32 bytes 4 #xabcdef0123) #xabcdef0123))
        (rove:ok (equalp bytes #(99 4 3 2 #x23 #x01 #xef #xcd))))
      (rove:ok (= (aref backing 0) (aref backing 9) 99))))

(rove:deftest test-page-compaction
    (let ((p (page-init (make-page))))
      (dotimes (i 64)
        (page-add-item p (make-array 32 :element-type '(unsigned-byte 8)
                                        :initial-element i)))
      (page-mark-dead p 10)
      (page-mark-dead p 20)
      (page-compact p)
      (rove:ok (= (page-lp-count p) 64) "compaction preserves LP count")
      (loop for i from 1 to 64
            unless (member i '(10 20))
              do (multiple-value-bind (off flags len) (page-get-lp p i)
                   (declare (ignore off len))
                   (rove:ok (= flags +lp-normal+) "compaction keeps live LPs")))))

(rove:deftest test-scan-checks-visibility-before-deformation
    (let* ((columns (vector (make-pg-column :name "s" :type :varchar :typmod -1 :attnum 1)))
           (invisible (form-heap-tuple (vector "hidden") columns 100 0 0 0 0))
           (visible (form-heap-tuple (vector "visible") columns +frozen-xid+ 0 0 0 0))
           (page (page-init (make-page)))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
           (seen nil))
      ;; An external-looking header simulates an unreachable payload of a dead row.
      (setf (aref invisible (aref invisible +heap-tuple-hoff-off+)) 1)
      (page-add-item page invisible)
      (page-add-item page visible)
      (heapam-scan-page page 0 columns snapshot
                        (lambda (tuple) (push (aref (htup-values tuple) 0) seen)))
      (rove:ok (equal seen '("visible")) "invisible tuple attributes are not read")))

(cl-spec:defproperty live-heap-item-extent
    ((k (range integer 0 128)) (size (range integer 0 128)))
  (:about with-live-heap-item check-heap-item-bounds)
  (:trials (:normal 150))
  (let* ((page (page-init (make-page)))
         (slot (page-add-item page (make-array 96 :element-type '(unsigned-byte 8)
                                                  :initial-element 0)))
         (offset (- (length page) k))
         (valid (and (>= k size +size-of-heap-tuple-header+)
                     (>= offset (page-upper page)))))
    (page-set-lp page slot offset +lp-normal+ size)
    (if valid
        (with-live-heap-item (page slot start width)
          (and (= start offset) (= size width)))
        (signals-sqlstate-p "XX001" (with-live-heap-item (page slot start size) t)))))

(rove:deftest page-writers-validate-geometry-before-using-free-space
    (let ((item (make-array 32 :element-type '(unsigned-byte 8) :initial-element 7)))
      (dolist (field (list +pd-lower-off+ +pd-upper-off+ +pd-special-off+))
        (let ((page (page-init)))
          (assert (= 1 (page-add-item page item)))
          ;; No insert would need compaction on this nearly empty page.
          (page-set-u16 page field (case field
                                     (#.+pd-lower-off+ (1+ (page-lower page)))
                                     (#.+pd-upper-off+ (1+ +blcksz+))
                                     (t (- +blcksz+ +maxalign+))))
          (let ((before (copy-seq page)))
            (rove:ok (signals-sqlstate-p "XX001" (page-add-item page item :allow-reuse t)))
            (rove:ok (signals-sqlstate-p "XX001" (append-formed-heap-tuples page 0 (list item))))
            (rove:ok (signals-sqlstate-p "XX001" (page-index-tuple-overwrite page 1 item)))
            (rove:ok (signals-sqlstate-p "XX001" (heap-page-insert-capacity page)))
            (rove:ok (equalp before page)))))))

(rove:deftest page-walk-rejects-overlong-directory-before-first-slot
    (let ((page (page-init)) (visited 0))
      (setf (page-lower page) (+ +blcksz+ +size-of-item-id+))
      (dolist (image (list page (coerce page 'simple-vector)))
        (rove:ok (signals-sqlstate-p "XX001"
                                     (do-page-items (image slot off flags len) (incf visited))))
        (rove:ok (zerop visited)))))

(rove:deftest heap-readers-check-normal-slots-before-visibility
    (unit-check-property 'live-heap-item-extent)
  (let* ((columns (vector (make-pg-column :attnum 1 :type :int4)))
         (page (page-init (make-page)))
         (bytes (form-heap-tuple #(1) columns +frozen-xid+ 0 0 0 0))
         (slot (page-add-item page bytes))
         (start (page-get-lp page slot))
         (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
         (keys (make-array 1 :element-type '(signed-byte 32))))
    ;; These extents must fail even if the invalid xmin would hide the row.
    (page-set-u16 page (+ start +heap-tuple-infomask-off+) +heap-xmin-invalid+)
    (loop for (off len) in (list (list start (1- +size-of-heap-tuple-header+))
                                 (list (1- start) (length bytes))
                                 (list start (1+ (- (length page) start)))
                                 (list (length page) (length bytes)))
          do (page-set-lp page slot off +lp-normal+ len)
             (rove:ok (signals-sqlstate-p "XX001"
                                          (heapam-deform-page-item page 0 slot columns)))
             (rove:ok (signals-sqlstate-p "XX001"
                                          (funcall (make-visible-heap-page-reader page columns snapshot :int4))))
             (rove:ok (signals-sqlstate-p "XX001"
                                          (heapam-scan-page page 0 columns snapshot #'identity)))
             (rove:ok (signals-sqlstate-p "XX001"
                                          (map-visible-int4-page-key-batches page snapshot nil (list nil) keys #'values))))
    (page-mark-dead page slot)
    (rove:ok (null (with-live-heap-item (page slot off len) t)))
    ;; No candidate, even a dead one, may read a line pointer before
    ;; the page's directory has been bounded.
    (dolist (bad (list (1+ +size-of-page-header+) (1+ +blcksz+) #xffff))
      (setf (page-lower page) bad)
      (rove:ok (signals-sqlstate-p "XX001"
                                   (heapam-deform-page-item page 0 3000 columns)))
      (rove:ok (signals-sqlstate-p "XX001"
                                   (make-visible-heap-page-reader page columns snapshot :int4)))
      (rove:ok (signals-sqlstate-p "XX001"
                                   (heapam-scan-page page 0 columns snapshot #'identity))))))

(rove:deftest heap-scan-refreshes-bounds-and-proof-on-each-pin
    (let* ((a (page-init))
           (b (page-init))
           (columns (vector (make-pg-column :attnum 1 :type :int4)))
           (tuple (form-heap-tuple #(1) columns +frozen-xid+ 0 0 0 0))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1)))
      (page-add-item a tuple)
      (page-add-item b tuple)
      (page-add-item b tuple)
      (let ((state (prepare-heap-page-scan a)))
        (rove:ok (with-visible-heap-item (a 1 off len mask) (snapshot state nil) t))
        (rove:ok (eql +frozen-xid+ (heap-page-visibility-cached-xmin state)))
        (rove:ok (eq state (prepare-heap-page-scan b state)))
        (rove:ng (heap-page-visibility-cached-xmin state))
        (rove:ok (with-visible-heap-item (b 2 off len mask) (snapshot state nil) t))
        (page-set-lp a 1 (page-upper b) +lp-normal+ (length tuple))
        (prepare-heap-page-scan a state)
        (rove:ok (= 1 (heap-page-scan-count state)))
        (rove:ng (with-visible-heap-item (a 2 off len mask) (snapshot state nil) t))
        (rove:ok (signals-sqlstate-p "XX001"
                                     (with-visible-heap-item (a 1 off len mask) (snapshot state nil) t))))))

(rove:deftest int4-page-scan-preserves-null-and-visibility
    (let* ((columns (vector (make-pg-column :name "k" :type :int4 :attnum 1)))
           (page (page-init (make-page)))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
           (hidden (form-heap-tuple #(5) columns 100 0 0 0 0)))
      (setf (aref hidden +heap-tuple-hoff-off+) 0)
      (page-add-item page hidden)
      (dolist (key (list -2147483648 +null+ 2147483647))
        (page-add-item page (form-heap-tuple (vector key) columns +frozen-xid+ 0 0 0 0)))
      ;; A matching insertion XID alone cannot override an invalid tuple.
      (let ((invalid (form-heap-tuple #(6) columns +frozen-xid+ 0 0 0 0)))
        (page-set-u16 invalid +heap-tuple-infomask-off+
                      (logior +heap-xmin-invalid+ (page-u16 invalid +heap-tuple-infomask-off+)))
        (page-add-item page invalid))
      (let ((keys (make-array 1 :element-type '(signed-byte 32)))
            (seen nil))
        (map-visible-int4-page-key-batches page snapshot nil (list nil) keys
                                           (lambda (batch count)
                                             (rove:ok (= count 1))
                                             (push (aref batch 0) seen)))
        (rove:ok (equal (nreverse seen) '(-2147483648 2147483647))))
      (let ((reader (make-visible-heap-page-reader page columns snapshot :int4)))
        (dolist (key (list -2147483648 +null+ 2147483647))
          (multiple-value-bind (row present) (funcall reader)
            (rove:ok present)
            (rove:ok (equalp row (vector key)))))
        (rove:ok (not (nth-value 1 (funcall reader)))))))

(rove:deftest heap-scan-writer-checks-each-command-and-keeps-visibility-epoch
    (dolist (base (list 0 +xid-cycle+))
      (let* ((writer (+ base 105))
             (*backend* (make-backend :xid writer))
             (*next-xid* (+ base 110))
             (columns (vector (make-pg-column :name "k" :type :int4 :attnum 1)))
             (snapshot (make-snapshot-struct :xmin (+ base 100) :xmax *next-xid* :curcid 2))
             (page (page-init (make-page)))
             (seen nil))
        (flet ((add (xmin xmax cid)
                 (page-add-item page (form-heap-tuple #(1) columns xmin xmax cid 0 1))))
          (add +frozen-xid+ 0 0)
          (add +frozen-xid+ writer 1)
          (add writer 0 1)
          (add writer 0 2)
          (add writer 0 0))
        (heapam-scan-page page 0 columns snapshot
                          (lambda (tuple)
                            (push (list (htup-offnum tuple) (htup-xmin tuple)
                                        (htup-xmax tuple) (htup-cid tuple)) seen))
                          nil nil
                          (lambda (row)
                            (declare (ignore row))
                            ;; Force reconstruction with a different epoch if the
                            ;; scan rereads the global reference after filtering.
                            (when (= (length seen) 2) (incf *next-xid* +xid-cycle+))
                            t))
        (rove:ok (equal (nreverse seen)
                        (list (list 1 +frozen-xid+ 0 0) (list 3 writer 0 1) (list 5 writer 0 0)))))))

(cl-spec:defproperty visible-tid-filter-agrees-with-heap-scan
    ((invalid (range integer 0 65535)) (stride (range integer 1 6)) (stop (range integer 1 16)))
  (:about scan-heap-page-tids heapam-scan-page)
  (:trials (:normal 64))
  (let* ((columns (vector (make-pg-column :attnum 1 :type :int4)))
         (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
         (page (page-init))
         (checked 0)
         (seen nil))
    (dotimes (i 16)
      (let ((tuple (form-heap-tuple (vector i) columns +frozen-xid+ 0 0 0 (1+ i))))
        (when (logbitp i invalid)
          (page-set-u16 tuple +heap-tuple-infomask-off+
                        (logior +heap-xmin-invalid+ (page-u16 tuple +heap-tuple-infomask-off+))))
        (page-add-item page tuple)))
    (flet ((visit (block slot)
             (push (cons block slot) seen)
             (when (= (length seen) stop) :stop))
           (accept (bytes start limit infomask)
             (declare (ignore bytes start limit infomask))
             (zerop (mod (incf checked) stride))))
      (let ((result (heapam-scan-page page 7 columns snapshot
                                      (lambda (tuple) (visit (htup-block tuple) (htup-offnum tuple)))
                                      nil nil nil #'accept))
            (expected seen)
            (calls checked))
        (loop for all-visible-p in '(nil t)
              do (setf checked 0 seen nil)
              always (and (eq result (scan-heap-page-tids page 7 #'visit #'accept snapshot all-visible-p))
                          (= checked calls) (equal expected seen)))))))

(rove:deftest visible-tid-scan-preserves-filter-and-stop-order
    (unit-check-property 'visible-tid-filter-agrees-with-heap-scan))

(rove:deftest heap-scan-tid-only-filters-after-visibility-and-stops
    (let* ((columns (vector (make-pg-column :attnum 1 :type :int4)))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
           (page (page-init))
           (checked 0)
           (seen nil))
      (dolist (xmin (list 100 +frozen-xid+ +frozen-xid+ +frozen-xid+))
        (page-add-item page (form-heap-tuple #(1) columns xmin 0 0 0 0)))
      (rove:ok (eq :stop
                   (scan-heap-page-tids page 7
                                        (lambda (block slot) (push (list block slot) seen) :stop)
                                        (lambda (bytes start limit infomask)
                                          (declare (ignore bytes start limit infomask))
                                          (> (incf checked) 1))
                                        snapshot nil)))
      (rove:ok (= checked 2))
      (rove:ok (equal seen '((7 3))))))

(rove:deftest test-scan-prefilters-before-full-deformation
    (let* ((columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)
                            (make-pg-column :name "payload" :type :text :attnum 2)))
           (page (page-init (make-page)))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
           (screened nil)
           (seen nil))
      (loop for (key visibility) in (list (list 2 100) (list +null+ +frozen-xid+)
                                          (list 3 +frozen-xid+) (list 2 +frozen-xid+))
            do (page-add-item page (form-heap-tuple (vector key "payload") columns visibility 0 0 0 0)))
      (heapam-scan-page page 0 columns snapshot
                        (lambda (tuple)
                          (push (list (htup-offnum tuple) (coerce (htup-values tuple) 'list)) seen))
                        (lambda (values)
                          (push (coerce values 'list) screened)
                          (eql (aref values 0) 2))
                        0)
      (rove:ok (equal (nreverse screened)
                      (list (list +null+ +null+) (list 3 +null+) (list 2 +null+))))
      (rove:ok (equal seen '((4 (2 "payload")))))))

(rove:deftest test-visible-heap-page-iterator-decodes-only-when-pulled
    (let* ((columns (vector (make-pg-column :name "s" :type :varchar :typmod -1 :attnum 1)))
           (hidden (form-heap-tuple (vector "hidden") columns 100 0 0 0 0))
           (first (form-heap-tuple (vector "first") columns +frozen-xid+ 0 0 0 0))
           (broken (form-heap-tuple (vector "bad") columns +frozen-xid+ 0 0 0 0))
           (page (page-init (make-page)))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1)))
      ;; A malformed hidden row is skipped; a malformed later visible row is not
      ;; touched until the second pull.
      (setf (aref hidden (aref hidden +heap-tuple-hoff-off+)) 1
            (aref broken (aref broken +heap-tuple-hoff-off+)) 1)
      (page-add-item page hidden)
      (page-add-item page first)
      (page-add-item page broken)
      (let ((reader (make-visible-heap-page-reader page columns snapshot)))
        (multiple-value-bind (row present) (funcall reader)
          (rove:ok present)
          (rove:ok (equal "first" (aref row 0))))
        (rove:ok (handler-case (progn (funcall reader) nil)
                   (simple-error (condition) (search "Unsupported external varlena tag"
                                                     (princ-to-string condition))))
                 "the later malformed tuple is decoded on its own pull")))
  (let* ((columns (vector (make-pg-column :name "s" :type :varchar :typmod -1 :attnum 1)))
         (page (page-init (make-page)))
         (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1)))
    (page-add-item page (form-heap-tuple (vector "one") columns +frozen-xid+ 0 0 0 0))
    (page-add-item page (form-heap-tuple (vector "two") columns +frozen-xid+ 0 0 0 0))
    (let ((reader (make-visible-heap-page-reader page columns snapshot)))
      (rove:ok (equal "one" (aref (funcall reader) 0)))
      (rove:ok (equal "two" (aref (funcall reader) 0)))
      (rove:ok (not (nth-value 1 (funcall reader))))
      (rove:ok (not (nth-value 1 (funcall reader)))))))

(rove:deftest test-select-scan-iterator-defers-visible-tuple-decoding
    (let* ((columns (vector (make-pg-column :name "s" :type :varchar :typmod -1 :attnum 1)))
           (table (make-pg-class :oid 42 :name "lazy-test" :relfilenode 100 :columns columns))
           (relation (list :table table))
           (node '(:seq-scan 0 42))
           (page (page-init (make-page)))
           (broken (form-heap-tuple (vector "bad") columns +frozen-xid+ 0 0 0 0))
           (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
           (old-read (symbol-function 'buf-acquire-read-page))
           (old-count (symbol-function 'buf-nblocks)))
      (setf (aref broken (aref broken +heap-tuple-hoff-off+)) 1)
      (page-add-item page (form-heap-tuple (vector "first") columns +frozen-xid+ 0 0 0 0))
      (page-add-item page broken)
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-acquire-read-page)
                   (lambda (handle relfilenode block &optional (fork :main) scratch)
                     (declare (ignore relfilenode block fork scratch))
                     (setf (buf-page-handle-page handle) (copy-seq page)))
                   (symbol-function 'buf-nblocks)
                   (lambda (relfilenode &optional (fork :main))
                     (declare (ignore relfilenode fork))
                     1))
             (let ((iterator (make-select-scan-iterator node (list relation))))
               (unwind-protect
                    (progn
                      (multiple-value-bind (row present) (sql-iterator-next iterator)
                        (rove:ok present)
                        (rove:ok (equal "first" (aref row 0))))
                      (rove:ok (handler-case (progn (sql-iterator-next iterator) nil)
                                 (error () t))
                               "the second tuple is not decoded during the first pull"))
                 (close-sql-iterator iterator)))
             (let ((iterator (make-select-scan-iterator node (list relation))))
               (unwind-protect
                    (rove:ok (nth-value 1 (sql-iterator-next iterator)))
                 (close-sql-iterator iterator))))
        (setf (symbol-function 'buf-acquire-read-page) old-read
              (symbol-function 'buf-nblocks) old-count))))

(rove:deftest test-visible-heap-page-iterator-reuses-page-and-commit-status
    (let* ((columns (vector (make-pg-column :name "s" :type :varchar :typmod -1 :attnum 1)))
           (page (page-init (make-page)))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
           (*backend* nil)
           (*next-xid* 10)
           (old-status (symbol-function 'xid-committed-p))
           (old-deform (symbol-function 'deform-heap-tuple))
           (lookups nil)
           (tuple-spans nil))
      (page-add-item page (form-heap-tuple (vector "one") columns 5 0 0 0 0))
      (page-add-item page (form-heap-tuple (vector "two") columns 5 0 0 0 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'xid-committed-p)
                   (lambda (xid)
                     (push xid lookups)
                     t)
                   (symbol-function 'deform-heap-tuple)
                   (lambda (bytes columns &rest bounds)
                     (push (list (eq page bytes) (getf bounds :start) (getf bounds :limit))
                           tuple-spans)
                     (apply old-deform bytes columns bounds)))
             (let ((reader (make-visible-heap-page-reader page columns snapshot)))
               (loop for expected in '("one" "two")
                     for offnum from 1
                     do (multiple-value-bind (row present) (funcall reader)
                          (rove:ok (and present (equal expected (aref row 0)))))
                        (multiple-value-bind (offset flags length) (page-get-lp page offnum)
                          (declare (ignore flags))
                          (rove:ok (equal (first tuple-spans) (list t offset (+ offset length)))
                                   "deformation uses the original page and the line pointer bounds"))))
             (rove:ok (equal lookups '(5))
                      "separate pulls reuse the committed status of the same XID"))
        (setf (symbol-function 'xid-committed-p) old-status
              (symbol-function 'deform-heap-tuple) old-deform))))

(rove:deftest test-btree-equal-child-range-with-duplicate-separators
    (flet ((index-key (value) (encode-index-key (list value) '(:int4))))
      (dolist (scenario '(((10 20 20 30) (5 0 0) (10 0 0) (15 0 0) (20 0 2)
                           (25 2 2) (30 2 3) (35 3 3))
                          ((30 10 10 20) (5 0 0) (10 0 2) (15 2 2) (20 2 3))))
        (let ((entries (loop for value in (first scenario)
                             for child from 1
                             collect (cons (index-key value) child))))
          (dolist (bounds (rest scenario))
            (destructuring-bind (value first last) bounds
              (rove:ok (equal (list first last)
                              (multiple-value-list
                               (btree-equal-child-range entries (index-key value)))))))))))

(rove:deftest test-select-index-iterator-defers-heap-fetch
    (let* ((columns (vector (make-pg-column :name "s" :type :text :attnum 1)
                            (make-pg-column :name "unused" :type :bytea :attnum 2)))
           (table (make-pg-class :oid 42 :name "index-lazy-test"
                                 :relfilenode 100 :columns columns))
           (relation (list :table table))
           (path (make-select-scan-path :kind :index-scan))
           (pointer (make-heap-external-varlena :raw-size 5004 :external-info 5000
                                                :value-id 42 :relation-id 7 :id-width 4))
           (old-tids (symbol-function 'make-select-index-tid-iterator))
           (old-acquire (symbol-function 'buf-acquire-read-page))
           (old-fetch (symbol-function 'deform-heap-tuple))
           (*buf-borrowed-pages* (make-hash-table :test #'eq))
           (page (page-init (make-page)))
           (page-acquisitions 0)
           (old-visible (symbol-function 'heap-tuple-visible-p))
           (fetches 0)
           (pulls 0)
           (cancel-p nil)
           (malformed-p t)
           (*sql-open-iterators* (make-sql-iterator-registry))
           (released 0)
           (closed nil))
      (dotimes (index 2)
        (page-add-item page (make-array +size-of-heap-tuple-header+ :element-type '(unsigned-byte 8))))
      (unwind-protect
           (progn
             (setf (symbol-function 'make-select-index-tid-iterator)
                   (lambda (table path environment &optional restart-pair scan-snapshot)
                     (declare (ignore table path environment restart-pair))
                     (rove:ok (null scan-snapshot))
                     (let ((rows (list #(1 1) #(1 2))))
                       (make-sql-iterator
                        (lambda () (incf pulls) (when rows (values (pop rows) t)))
                        (lambda () (setf closed t))
                        (lambda ()
                          (incf released)
                          (when malformed-p (error "TID release failed"))))))
                   (symbol-function 'buf-acquire-read-page)
                   (lambda (handle node block &optional fork scratch)
                     (declare (ignore node block fork scratch))
                     (incf page-acquisitions)
                     (buf-borrow-page handle page))
                   (symbol-function 'deform-heap-tuple)
                   (lambda (page columns &key start limit metadata wire-text-slots destination demand decode-through text-sample)
                     (declare (ignore columns limit metadata wire-text-slots destination demand decode-through))
                     (rove:ok (null text-sample))
                     (incf fetches)
                     (if (and malformed-p (= start (page-get-lp page 2)))
                         (error "later tuple is malformed")
                         (values (vector "first" pointer) nil)))
                   (symbol-function 'heap-tuple-visible-p)
                   (lambda (xmin xmax cid snapshot xid &optional infomask cache)
                     (declare (ignore xmin xmax cid snapshot xid infomask cache))
                     (if cancel-p
                         (progn (setf (backend-cancel-pending *backend*) t) nil)
                         t)))
             (let ((iterator (make-select-index-scan-iterator
                              table path nil relation (list relation) nil nil (cons table '(1)) nil)))
               (unwind-protect
                    (progn
                      (rove:ok (equal (open-sql-iterators *sql-open-iterators*) (list iterator)))
                      (multiple-value-bind (row present) (sql-iterator-next iterator)
                        (rove:ok present)
                        (rove:ok (equal "first" (aref row 0)))
                        (rove:ok (eq (aref row 1) +null+))
                        (rove:ok (= 1 fetches)))
                      (rove:ok (handler-case (progn (sql-iterator-next iterator) nil)
                                 (error () t)))
                      (rove:ok (= 2 fetches))
                      (rove:ok (= 1 page-acquisitions)))
                 (rove:ok (rove:signals (close-sql-iterator iterator) 'simple-error)))
               (close-sql-iterator iterator))
             (rove:ok (= released 1))
             (rove:ok (null (open-sql-iterators *sql-open-iterators*)))
             (rove:ok closed)
             (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))
             (setf malformed-p nil)
             (let ((iterator (make-select-index-scan-iterator
                              table path nil relation (list relation) nil nil (cons table '(1)) nil)))
               (unwind-protect
                    (progn
                      (rove:ok (nth-value 1 (sql-iterator-next iterator)))
                      (rove:ok (nth-value 1 (sql-iterator-next iterator)))
                      (rove:ok (= 1 (hash-table-count *buf-borrowed-pages*)))
                      (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                      (rove:ok (zerop (hash-table-count *buf-borrowed-pages*))))
                 (close-sql-iterator iterator)))
             ;; A rejected TID must never reach the decoder. The next row
             ;; still uses the ordinary decoding path on the same heap page.
             (let* ((fetches-before fetches)
                    (reject-first (lambda (image start end mask)
                                    (declare (ignore end mask))
                                    (values nil (= start (page-get-lp image 1)))))
                    (iterator (make-select-index-scan-iterator
                               table path nil relation (list relation) nil nil (cons table '(1)) nil
                               :rejector reject-first)))
               (unwind-protect
                    (progn
                      (rove:ok (nth-value 1 (sql-iterator-next iterator)))
                      (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                      (rove:ok (= (1+ fetches-before) fetches)))
                 (close-sql-iterator iterator)))
             ;; Cancellation during visibility testing must stop before
             ;; another TID is fetched, even if no row has been returned.
             (setf cancel-p t pulls 0)
             (let* ((*backend* (make-backend))
                    (iterator (make-select-index-scan-iterator
                               table path nil relation (list relation) nil nil (cons table '(1)) nil)))
               (unwind-protect
                    (rove:ok (signals-sqlstate-p "57014" (sql-iterator-next iterator)))
                 (close-sql-iterator iterator)))
             (rove:ok (= pulls 1))
             (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))
             (rove:ok (= released 4))
             (rove:ok (null (open-sql-iterators *sql-open-iterators*))))
        (setf (symbol-function 'make-select-index-tid-iterator) old-tids
              (symbol-function 'buf-acquire-read-page) old-acquire
              (symbol-function 'deform-heap-tuple) old-fetch
              (symbol-function 'heap-tuple-visible-p) old-visible))))

(rove:deftest test-select-index-scan-reuses-terminal-status-across-pulls
    (let* ((*backend* nil)
           (*next-xid* 10)
           (*clog-terminal-status-cache* nil)
           (*buf-borrowed-pages* (make-hash-table :test #'eq))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
           (columns (vector (make-pg-column :name "n" :type :int4 :attnum 1)))
           (table (make-pg-class :oid 42 :name "index-cache-test" :relfilenode 123 :columns columns))
           (relation (list :table table))
           (path (make-select-scan-path :kind :index-scan))
           (pages (make-array (1+ +index-scan-terminal-cache-min-page-acquisitions+)))
           (read-tids (symbol-function 'make-select-index-tid-iterator))
           (acquire-page (symbol-function 'buf-acquire-read-page))
           (read-status (symbol-function 'clog-get))
           (clog-reads nil))
      (dotimes (block (length pages))
        (let ((page (page-init (make-page))))
          ;; A repeated XID must reuse the first lookup but still honor
          ;; the invalid insertion between the two visible tuples.
          (when (zerop block)
            (page-add-item page (form-heap-tuple #(-1) columns 6 0 0 0 0))
            (let ((invalid (form-heap-tuple #(-2) columns 6 0 0 0 0)))
              (page-set-u16 invalid +heap-tuple-infomask-off+
                            (logior +heap-xmin-invalid+ (page-u16 invalid +heap-tuple-infomask-off+)))
              (page-add-item page invalid)))
          (page-add-item page (form-heap-tuple (vector block) columns 6 0 0 0 0))
          (setf (aref pages block) page)))
      (unwind-protect
           (progn
             (setf (symbol-function 'make-select-index-tid-iterator)
                   (lambda (table path environment &optional restart-pair scan-snapshot)
                     (declare (ignore table path environment restart-pair))
                     (rove:ok (eq scan-snapshot snapshot))
                     (let ((tids (loop for block below (length pages)
                                       append (loop for slot from 1 to (if (zerop block) 3 1)
                                                    collect (vector block slot)))))
                       (make-sql-iterator
                        (lambda () (when tids (values (pop tids) t))))))
                   (symbol-function 'buf-acquire-read-page)
                   (lambda (handle node block &optional fork scratch)
                     (declare (ignore node fork scratch))
                     (buf-borrow-page handle (aref pages block)))
                   (symbol-function 'clog-get)
                   (lambda (xid)
                     (push xid clog-reads)
                     +clog-committed+))
             (let ((scan (make-select-index-scan-iterator
                          table path snapshot relation (list relation) nil nil nil nil)))
               (unwind-protect
                    (progn
                      (rove:ok (equalp #(-1) (sql-iterator-next scan)))
                      (dotimes (block (length pages))
                        (multiple-value-bind (row present-p) (sql-iterator-next scan)
                          (rove:ok (and present-p (eql (aref row 0) block)))))
                      (rove:ok (not (nth-value 1 (sql-iterator-next scan))))
                      (rove:ok (equal clog-reads
                                      (make-list +index-scan-terminal-cache-min-page-acquisitions+
                                                 :initial-element 6)))
                      (rove:ok (zerop (hash-table-count *buf-borrowed-pages*))))
                 (close-sql-iterator scan))))
        (setf (symbol-function 'make-select-index-tid-iterator) read-tids
              (symbol-function 'buf-acquire-read-page) acquire-page
              (symbol-function 'clog-get) read-status))))

(rove:deftest test-index-probe-reopen-requires-closed-owner
    (let* ((*backend* nil)
           (*next-xid* 10)
           (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
           (*select-toast-demand* nil)
           (*iterator-index-scan-domain-p* t)
           (*select-index-scans* nil)
           (*sql-open-iterators* (make-sql-iterator-registry))
           (*buf-borrowed-pages* (make-hash-table :test #'eq))
           (columns (vector (make-pg-column :name "n" :type :int4 :attnum 1)))
           (table (make-pg-class :oid 42 :name "rescan" :relfilenode 123 :columns columns))
           (path (make-select-scan-path
                  :kind :index-scan
                  :index (make-pg-index :oid 51 :table-oid 42 :relfilenode 51 :columns '(1))))
           (layout (make-index-rescan-layout
                    :reader (make-canonical-heap-row-reader columns nil) :limit 1))
           (scratch (make-array 1))
           (page (page-init (make-page)))
           (lease (make-btree-read-lease :status :held))
           (start (symbol-function 'start-select-index-tids))
           (acquire (symbol-function 'buf-acquire-read-page))
           (captured nil))
      (dolist (n (list 11 22 +null+))
        (page-add-item page (form-heap-tuple (vector n) columns +frozen-xid+ 0 0 0 0)))
      (unwind-protect
           (progn
             (setf (symbol-function 'start-select-index-tids)
                   (lambda (state node table path environment snapshot)
                     (declare (ignore node table path snapshot))
                     (let* ((key (encode-index-key '(1) '(:int4)))
                            (cursor (make-btree-equal-cursor :key key))
                            (scan (make-select-index-scan :cursor cursor :lease lease
                                                          :borrowed-lease-p t)))
                       (btree-load-equal-leaf
                        cursor (btree-page-build (list (list key 0 (aref environment 0)) (list key 0 1)) nil))
                       (setf captured state
                             (select-index-tid-state-phase state) :started
                             (select-index-tid-state-scan state) scan)
                       (push scan *select-index-scans*)))
                   (symbol-function 'buf-acquire-read-page)
                   (lambda (handle node block &optional fork scratch)
                     (declare (ignore node block fork scratch))
                     (buf-borrow-page handle page)))
             (multiple-value-bind (first reopen finish)
                 (make-select-index-scan-iterator
                  table path *current-snapshot* nil nil #(1) nil nil nil :row-destination scratch :rescan layout :reusable-p t)
               (rove:ok (eq scratch (sql-iterator-next first)))
               (rove:ok (equalp #(11) scratch))
               (rove:ok (not (nth-value 1 (sql-iterator-next first))))
               (rove:ok (null (funcall reopen #(2))))
               ;; LIMIT left an unread TID. End only this probe, retaining
               ;; the registered iterator while the join handles other keys.
               (rove:ok (funcall finish first))
               (rove:ok (null *select-index-scans*))
               (rove:ok (null (select-index-tid-state-environment captured)))
               (rove:ok (null (svref scratch 0)))
               (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))
               (rove:ok (equal (list first) (open-sql-iterators *sql-open-iterators*)))
               (rove:ok (eq first (funcall reopen #(2))))
               (rove:ok (equalp #(22) (sql-iterator-next first)))
               (rove:ok (null (sql-iterator-next first)))
               (rove:ok (funcall finish first))
               (let ((*sql-open-iterators* (make-sql-iterator-registry)))
                 (rove:ok (null (funcall reopen #(1)))))
               (rove:ok (null (open-sql-iterators *sql-open-iterators*)))
               (close-sql-iterator first)
               (rove:ok (null (svref scratch 0)))
               (rove:ok (null (select-index-tid-state-environment captured)))
               (rove:ok (null (select-index-tid-state-scan captured)))
               (rove:ok (null *select-index-scans*))
               (rove:ok (zerop (hash-table-count *buf-borrowed-pages*)))
               (let ((*current-snapshot* nil))
                 (rove:ok (null (funcall reopen #(2)))))
               (let ((second (funcall reopen #(2))))
                 (close-sql-iterator first)
                 (rove:ok (null (sql-iterator-next first)))
                 (rove:ok (equal (list second) (open-sql-iterators *sql-open-iterators*)))
                 (rove:ok (eq scratch (sql-iterator-next second)))
                 (rove:ok (equalp #(22) scratch))
                 (rove:ok (not (nth-value 1 (sql-iterator-next second))))
                 (close-sql-iterator second)
                 (rove:ok (null (svref scratch 0))))
               ;; A NULL forces the general decoder to initialize the same vector.
               (let ((third (funcall reopen #(3))))
                 (rove:ok (eq scratch (sql-iterator-next third)))
                 (rove:ok (eq +null+ (svref scratch 0)))
                 (setf (select-index-tid-state-buffered captured)
                       (make-sql-iterator (constantly nil)))
                 (rove:ok (not (funcall finish third)))
                 (close-sql-iterator third)
                 (rove:ok (null (svref scratch 0)))
                 (rove:ok (null (select-index-tid-state-buffered captured)))
                 (rove:ok (null (funcall reopen #(1))))
                 (rove:ok (null (open-sql-iterators *sql-open-iterators*))))))
        (setf (symbol-function 'start-select-index-tids) start
              (symbol-function 'buf-acquire-read-page) acquire)
        (mapc #'close-sql-iterator (open-sql-iterators *sql-open-iterators*)))))

(rove:deftest index-heap-image-requires-live-snapshot-and-lease
    (let* ((*backend* (make-backend))
           (*physical-recovery-state* nil)
           (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
           (registration (make-snapshot-registration))
           (*statement-snapshot-registrations* (list registration))
           (*buf-borrowed-pages* (make-hash-table :test #'eq))
           (lease (make-btree-read-lease :status :held))
           (cursor (make-btree-equal-cursor :lease lease))
           (scan (make-select-index-scan :cursor cursor :lease lease :borrowed-lease-p t))
           (state (make-select-index-tid-state :scan scan))
           (source (make-page))
           (acquire (symbol-function 'buf-acquire-read-page))
           (reads 0))
      (rove:ok (null (make-index-heap-rescan-reader state 42 *current-snapshot*)))
      (setf (snapshot-registration-snapshot registration) *current-snapshot*
            (snapshot-registration-active-p registration) t)
      (let ((*physical-recovery-state* '(:standby t)))
        (rove:ok (null (make-index-heap-rescan-reader state 42 *current-snapshot*))))
      (let ((reader (make-index-heap-rescan-reader state 42 *current-snapshot*)))
        (labels ((fetch (block expected)
                   (with-buf-page-handle (handle)
                     (let ((page (funcall reader handle block)))
                       (rove:ok (eq page (buf-page-handle-page handle)))
                       (rove:ok (= expected (aref page 0)))))
                   (rove:ok (zerop (hash-table-count *buf-borrowed-pages*))))
                 (miss () (fetch 0 (1+ reads)))
                 (warm () (miss) (miss) (miss) (fetch 0 reads)))
          (unwind-protect
               (progn
                 (setf (symbol-function 'buf-acquire-read-page)
                       (lambda (handle node block &optional fork scratch)
                         (declare (ignore node block fork scratch))
                         (setf (aref source 0) (incf reads))
                         (buf-borrow-page handle source)))
                 ;; An isolated pair must not admit a page.
                 (miss)
                 (miss)
                 (fetch 1 3)
                 (warm)
                 ;; Recycle the original source. Only the private copy is stable.
                 (fetch 1 7)
                 (fetch 0 6)
                 (setf (select-index-scan-cursor scan) nil)
                 (miss)
                 (setf (select-index-scan-cursor scan) cursor)
                 (warm)
                 (let ((next (make-btree-read-lease :status :held)))
                   (setf (btree-equal-cursor-lease cursor) next
                         (select-index-scan-lease scan) next))
                 (warm)
                 (incf (snapshot-curcid *current-snapshot*))
                 (miss)
                 (decf (snapshot-curcid *current-snapshot*))
                 (warm)
                 (setf (snapshot-registration-active-p registration) nil)
                 (miss)
                 (setf (snapshot-registration-active-p registration) t)
                 (warm)
                 (let ((files (make-hash-table :test #'equal)))
                   (setf (gethash '(42 :main) files) t
                         (backend-relation-replacements *backend*) files))
                 (miss)
                 (setf (backend-relation-replacements *backend*) nil)
                 (warm)
                 (setf (backend-xid *backend*) 10)
                 (miss)
                 (miss))
            (setf (symbol-function 'buf-acquire-read-page) acquire))))))

(rove:deftest index-rescan-caches-only-terminal-statuses
    (let* ((*backend* nil)
           (*next-xid* 10)
           (*clog-terminal-status-cache* nil)
           (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
           (*select-toast-demand* nil)
           (*iterator-index-scan-domain-p* t)
           (*select-index-scans* nil)
           (*sql-open-iterators* (make-sql-iterator-registry))
           (*buf-borrowed-pages* (make-hash-table :test #'eq))
           (columns (vector (make-pg-column :name "n" :type :int4 :attnum 1)))
           (table (make-pg-class :oid 42 :name "rescan" :relfilenode 123 :columns columns))
           (key '(:col 1 :type :int4))
           (path (make-select-scan-path
                  :kind :index-scan :parameter-expr key
                  :index (make-pg-index :oid 51 :table-oid 42 :relfilenode 51 :columns '(1))))
           (layout (make-index-rescan-layout :key-reader (bind-join-index-key table path key)))
           (page (page-init (make-page)))
           (lease (make-btree-read-lease :status :held))
           (borrow (symbol-function 'borrow-select-index-lease))
           (open (symbol-function 'open-select-index-cursor-unlocked))
           (acquire (symbol-function 'buf-acquire-read-page))
           (status (symbol-function 'clog-get))
           (fail-after-pin nil)
           (reads nil))
      (dolist (n '(6 7))
        (page-add-item page (form-heap-tuple (vector n) columns n 0 0 0 0)))
      (unwind-protect
           (progn
             (setf (symbol-function 'borrow-select-index-lease) (constantly lease)
                   (symbol-function 'open-select-index-cursor-unlocked)
                   (lambda (node encoded &optional owner spare)
                     (declare (ignore node owner spare))
                     (let ((slot (cond ((equalp encoded (encode-index-key '(6) '(:int4))) 1)
                                       ((equalp encoded (encode-index-key '(7) '(:int4))) 2)
                                       (t (error "Unexpected probe key")))))
                       (make-btree-equal-cursor :tids (btree-tid-key 0 slot))))
                   (symbol-function 'buf-acquire-read-page)
                   (lambda (handle node block &optional fork scratch)
                     (declare (ignore node block fork scratch))
                     (prog1 (buf-borrow-page handle page)
                       (when fail-after-pin (error "Injected failure after pin"))))
                   (symbol-function 'clog-get)
                   (lambda (xid)
                     (push xid reads)
                     (if (= xid 6) +clog-committed+ +clog-in-progress+)))
             (multiple-value-bind (first reopen)
                 (make-select-index-scan-iterator
                  table path *current-snapshot* nil nil #(6) nil nil nil :rescan layout :reusable-p t)
               (flet ((probe (iterator expected)
                        (unwind-protect
                             (progn
                               (rove:ok (equalp expected (sql-iterator-next iterator)))
                               (rove:ok (not (nth-value 1 (sql-iterator-next iterator)))))
                          (close-sql-iterator iterator))))
                 (probe first #(6))
                 (loop repeat +index-scan-terminal-cache-min-page-acquisitions+
                       do (probe (funcall reopen #(6)) #(6)))
                 (dotimes (i 2)
                   (probe (funcall reopen #(7)) nil)
                   (probe (funcall reopen #(6)) #(6)))
                 (rove:ok (= (count 6 reads) +index-scan-terminal-cache-min-page-acquisitions+))
                 (rove:ok (= (count 7 reads) 2))
                 ;; Validation may fail after acquiring the page, before recording its block.
                 (let ((failed (funcall reopen #(6))))
                   (unwind-protect
                        (progn
                          (setf fail-after-pin t)
                          (rove:ok (rove:signals (sql-iterator-next failed) 'simple-error))
                          (rove:ok (= 1 (hash-table-count *buf-borrowed-pages*)))
                          (rove:ok (not (nth-value 1 (sql-iterator-next failed))))
                          (rove:ok (zerop (hash-table-count *buf-borrowed-pages*))))
                     (close-sql-iterator failed))))))
        (setf (symbol-function 'borrow-select-index-lease) borrow
              (symbol-function 'open-select-index-cursor-unlocked) open
              (symbol-function 'buf-acquire-read-page) acquire
              (symbol-function 'clog-get) status))))

(rove:deftest test-resumable-select-toast-slice-context
    (let* ((columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)
                            (make-pg-column :name "data" :type :bytea :attnum 2)))
           (table (make-pg-class :oid 42 :name "slice-test" :relfilenode 100
                                 :columns columns :toast :test-toast))
           (relations (list (list :table table)))
           (page (page-init (make-page)))
           (slice '(:func "substr" ((:col 2 :type :bytea) (:const 2 :type :int4)
                                    (:const 2 :type :int4)) :type :bytea))
           (id '(:col 1 :type :int4))
           (scan '(:seq-scan 0 42))
           (filter (list :filter '(:binop ">" (:col 1 :type :int4) (:const 1 :type :int4)) scan))
           (projection (list :project (list (list :expr slice) (list :expr id)) filter))
           (plan (%make-query-plan :physical (list :limit 2 projection)))
           (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
           (old-read (symbol-function 'buf-acquire-read-page))
           (old-count (symbol-function 'buf-nblocks))
           (old-slice (symbol-function 'toast-fetch-value-slice))
           (old-fetch (symbol-function 'toast-fetch-value))
           (slice-ids nil)
           (full-fetches 0)
           (full-ids nil))
      (loop for id from 1 to 2
            for pointer = (make-heap-external-varlena
                           :raw-size 5004 :external-info 5000
                           :value-id (+ 100 id) :relation-id 7 :id-width 4)
            do (page-add-item page (form-heap-tuple (vector id pointer) columns
                                                    +frozen-xid+ 0 0 0 0)))
      (page-add-item page (form-heap-tuple (vector 3 +null+) columns +frozen-xid+ 0 0 0 0))
      ;; Instrumentation wraps each node and must carry the row's slice context.
      (dolist (node (list scan filter projection (query-plan-physical plan)))
        (setf (gethash node (query-plan-metadata plan)) (make-plan-node-metadata)))
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-acquire-read-page)
                   (lambda (handle relfilenode block &optional (fork :main) scratch)
                     (declare (ignore relfilenode block fork scratch))
                     (setf (buf-page-handle-page handle) (copy-seq page)))
                   (symbol-function 'buf-nblocks)
                   (lambda (relfilenode &optional (fork :main))
                     (declare (ignore relfilenode fork)) 1)
                   (symbol-function 'toast-fetch-value-slice)
                   (lambda (toast pointer snapshot start length &key index-reader)
                     (declare (ignore toast snapshot index-reader))
                     (push (heap-external-varlena-value-id pointer) slice-ids)
                     (rove:ok (and (= start 1) (= length 2)))
                     (make-array 2 :element-type '(unsigned-byte 8)
                                   :initial-contents (list (heap-external-varlena-value-id pointer) 7)))
                   (symbol-function 'toast-fetch-value)
                   (lambda (toast pointer snapshot &key index-reader retain-compressed-p)
                     (declare (ignore toast snapshot index-reader))
                     (rove:ng retain-compressed-p)
                     (push (heap-external-varlena-value-id pointer) full-ids)
                     (incf full-fetches)
                     (make-array 4 :element-type '(unsigned-byte 8)
                                   :initial-contents '(1 2 3 4))))
             (let ((iterator (make-resumable-query-plan-iterator plan relations))
                   (other (make-resumable-query-plan-iterator plan relations)))
               (unwind-protect
                    (progn
                      (multiple-value-bind (row present) (sql-iterator-next iterator)
                        (rove:ok present)
                        (rove:ok (equalp (car row) (vector #(102 7) 2)))
                        (rove:ok (equal slice-ids '(102)))
                        (rove:ok (zerop full-fetches)))
                      (multiple-value-bind (row present) (sql-iterator-next other)
                        (rove:ok present)
                        (rove:ok (equalp (car row) (vector #(102 7) 2))))
                      (multiple-value-bind (row present) (sql-iterator-next iterator)
                        (rove:ok present)
                        (rove:ok (eq (aref (car row) 0) +null+))
                        (rove:ok (= (aref (car row) 1) 3)))
                      (rove:ok (not (nth-value 1 (sql-iterator-next iterator)))))
                 (close-sql-iterator iterator)
                 (close-sql-iterator other)))
             ;; A second target needs the whole column, so the slice hint cannot
             ;; suppress its full materialization.
             (let* ((full-projection (list :project
                                           (list (list :expr slice)
                                                 (list :expr '(:col 2 :type :bytea)))
                                           scan))
                    (full-plan (%make-query-plan :physical full-projection))
                    (iterator (make-resumable-query-plan-iterator full-plan relations)))
               (unwind-protect
                    (multiple-value-bind (row present) (sql-iterator-next iterator)
                      (rove:ok present)
                      (rove:ok (equalp (car row) (vector #(2 3) #(1 2 3 4))))
                      (rove:ok (= full-fetches 1))
                      (rove:ok (equal slice-ids '(102 102))))
                 (close-sql-iterator iterator)))
             ;; A blocking sort cannot retain the row-scoped context. Its input
             ;; must fetch full values before it spills and evaluates projection.
             (let* ((*query-work-memory-bytes* 1)
                    (*query-temp-directory* (uiop:temporary-directory))
                    (sort-plan (%make-query-plan :physical (list :sort nil projection)))
                    (before full-fetches))
               (with-query-temp-files
                 (let ((iterator (make-resumable-query-plan-iterator sort-plan relations)))
                   (unwind-protect
                        (multiple-value-bind (row present) (sql-iterator-next iterator)
                          (rove:ok present)
                          (rove:ok (equalp (car row) (vector #(2 3) 2)))
                          ;; Reject id 1 before decoding. The sort needs all of id 2's data.
                          (rove:ok (= full-fetches (1+ before)))
                          (rove:ok (= (first full-ids) 102))
                          (rove:ok (equal slice-ids '(102 102))))
                     (close-sql-iterator iterator)))))
             ;; Demand for a deferred expression includes its TOAST argument
             ;; even though the volatile call itself happens after the sort.
             (let* ((*query-work-memory-bytes* 1)
                    (*query-temp-directory* (uiop:temporary-directory))
                    (volatile '(:func "nextval" ((:col 2 :type :bytea)) :type :int8))
                    (old-eval (symbol-function 'eval-expr))
                    (calls 0)
                    (before full-fetches)
                    (project (list :project (list (list :expr volatile)) scan))
                    (physical (list :sort (list (cons '(:col 1 :type :int4) nil)) project)))
               (unwind-protect
                    (progn
                      (setf (symbol-function 'eval-expr)
                            (lambda (expression environment)
                              (if (eq expression volatile)
                                  (progn (incf calls) (length (aref environment 1)))
                                  (funcall old-eval expression environment))))
                      (with-query-temp-files
                        (let ((iterator (make-resumable-query-plan-iterator
                                         (%make-query-plan :physical physical) relations)))
                          (unwind-protect
                               (multiple-value-bind (row present) (sql-iterator-next iterator)
                                 (rove:ok present)
                                 (rove:ok (equalp (car row) #(4)))
                                 (rove:ok (= calls 1))
                                 (rove:ok (= full-fetches (+ before 2))))
                            (close-sql-iterator iterator)))))
                 (setf (symbol-function 'eval-expr) old-eval))))
        (setf (symbol-function 'buf-acquire-read-page) old-read
              (symbol-function 'buf-nblocks) old-count
              (symbol-function 'toast-fetch-value-slice) old-slice
              (symbol-function 'toast-fetch-value) old-fetch))))

(cl-spec:defgenerator project-set-dependency-arguments ()
  (let* ((width (1+ (random 20)))
         (count (1+ (random 5)))
         (set-slot (+ width 1))
         (targets (list (list :expr (list :col set-slot)) (list :expr '(:col 1)))))
    (list (nth (random 4) (list (list :col set-slot) '(:col 1)
                                '(:sort-output 1) '(:sort-output 2)))
          width count targets)))

(cl-spec:defspec-function project-set-expression-dependent-p
  "Resolve sort output references while distinguishing base and appended SRF slots."
  (:args (expression (type list)) (width (type integer)) (count (type integer))
         (targets (type list)))
  (:args-generator project-set-dependency-arguments)
  (:returns (type boolean))
  (:post (eql result
              (or (equal expression (list :col (1+ width)))
                  (equal expression '(:sort-output 1))))))

(cl-spec:defproperty project-set-dependency-survives-scalar-wrappers
    ((width (range integer 1 20)) (count (range integer 1 5))
                                  (depth (range integer 0 12)))
  (:about project-set-expression-dependent-p)
  (:trials (:normal 100))
  (let ((set (list :col (1+ width))) (base '(:col 1)))
    (dotimes (i depth)
      (setf set (list :cast set :type :text)
            base (list :cast base :type :text)))
    (and (project-set-expression-dependent-p set width count nil)
         (not (project-set-expression-dependent-p base width count nil))
         (not (project-set-expression-dependent-p (list :subplan set) width count nil)))))

(cl-spec:defproperty project-set-output-slot-matches-dependency
    ((width (range integer 0 16)) (count (range integer 1 8)))
  (:about project-set-expression-dependent-p)
  (:trials (:normal 64))
  (let ((columns (loop for n from 1 to count collect (+ width n))))
    (loop for column from (max 1 width) to (+ width count 1)
          for expression = (list :col column)
          for slot = (project-set-output-slot expression width count)
          always (and (eql slot (position column columns))
                      (eql (not (null slot))
                           (project-set-expression-dependent-p expression width count nil))))))

(rove:deftest project-set-attempt-keeps-cached-targets-and-steps-in-order
    (unit-check-property 'project-set-output-slot-matches-dependency :seed 33033 :expected-trials 64)
  (let* ((*query-row-origins* #(:source))
         (steps nil)
         (calls (vector (lambda () (push :left steps) (values 10 t))
                        (lambda () (push :right steps) (values nil nil))))
         (targets '((:expr (:col 1)) (:expr (:col 3)) (:expr (:col 2))
                    (:expr (:col 1)) (:expr (:col 2))))
         (out (vector :cached nil nil nil nil))
         (origins (vector :stored nil nil nil nil)))
    (project-set-next-values
     #(71) calls (make-array 2) (make-array 2 :element-type 'bit)
     (lambda (environment values step-set)
       (fill-project-set-attempt targets 1 environment values step-set out origins #(nil t t t t))))
    (rove:ok (equal (reverse steps) '(:right :left)))
    (rove:ok (equalp out (vector :cached +null+ 10 71 10)))
    (rove:ok (equalp origins #(:stored nil nil :source nil)))))

(cl-spec:defgenerator sort-projection-expression-arguments ()
  (list (nth (random 7)
             '((:func "nextval" ((:const "s")))
               (:func "random" nil)
               (:binop "+" (:col 1) (:func "nextval" ((:const "s"))))
               (:func "current_setting" ((:const "application_name")))
               (:binop "/" (:const 1) (:col 1))
               (:subplan (:func "nextval" ((:const "s"))))
               (:func "unknown_function" nil)))))

(cl-spec:defspec-function sort-projection-volatile-p
  "Known volatile calls and SubPlan tests may move; nested plans remain opaque."
  (:args (expression (type list)))
  (:args-generator sort-projection-expression-arguments)
  (:returns (type boolean))
  (:post (eql result
              (not (null (member expression
                                 '((:func "nextval" ((:const "s")))
                                   (:func "random" nil)
                                   (:binop "+" (:col 1) (:func "nextval" ((:const "s")))))
                                 :test #'equal))))))

(cl-spec:defproperty sort-projection-nested-volatile-call
    ((depth (range integer 0 20)))
  (:about sort-projection-volatile-p)
  (:trials (:normal 100))
  (let ((expression '(:func "nextval" ((:const "s")))))
    (dotimes (i depth) (setf expression (list :cast expression :type :text)))
    (and (sort-projection-volatile-p expression)
         (not (sort-projection-volatile-p (list :subplan expression))))))

(rove:deftest test-sort-projection-subplan-volatility
    (let* ((volatile '(:func "nextval" ((:const "s"))))
           (quantified (make-sql-subplan :kind :any :test
                                         (list :binop "=" volatile '(:subquery-output))))
           (nested (make-sql-subplan :kind :scalar :prepared
                                     (list :targets (list (list :expr volatile))))))
      (rove:ok (sort-projection-volatile-p (list :subplan quantified)))
      (rove:ok (not (sort-projection-volatile-p (list :subplan nested))))))

(rove:deftest test-local-plan-walk-respects-opaque-payloads
    (let* ((generated '(:col 3))
           (volatile '(:func "nextval" ((:const "s"))))
           (local (list :func "coalesce" (list generated volatile)))
           (test (make-sql-subplan :kind :any :test local))
           (nested (make-sql-subplan :kind :scalar :prepared (list :targets (list (list :expr local))))))
      (rove:ok (sort-projection-volatile-p (list :subplan test)))
      (rove:ok (project-set-expression-dependent-p (list :subplan test) 2 1 nil))
      (dolist (expression (list (list :whole-row 1 (list local)) (list :outer-ref 1 local)))
        (rove:ok (sort-projection-volatile-p expression))
        (rove:ok (project-set-expression-dependent-p expression 2 1 nil)))
      (dolist (opaque (list (list :const local) (list :subplan nested)
                            (list :whole-row 1 nil :fields local)
                            (list :func "lower" nil :type local)))
        (rove:ok (not (sort-projection-volatile-p opaque)))
        (rove:ok (not (project-set-expression-dependent-p opaque 2 1 nil))))
      (rove:ok (project-set-expression-dependent-p
                '(:sort-output 1) 2 1 (list (list :expr local))))))

(rove:deftest test-analyzed-walk-finds-executable-inputs-only
    (let* ((call '(:func "nextval" ((:const "s"))))
           (column '(:col 1))
           (payload (list column call))
           (test (list :subplan (make-sql-subplan :kind :any :test column)))
           (nested (list :subplan (make-sql-subplan :kind :scalar
                                                    :prepared (list :targets (list (list :expr column)))))))
      (rove:ok (expression-contains-column-p (list :in '(:const 0) payload nil)))
      (rove:ok (analyzed-expression-volatile-p (list :in '(:const 0) payload nil)))
      (rove:ok (expression-contains-column-p test))
      (rove:ok (not (expression-contains-column-p nested)))
      (rove:ok (analyzed-expression-volatile-p nested))
      (dolist (opaque (list (list :const payload) (list :func "json_typeof" nil :type payload)))
        (rove:ok (not (expression-contains-column-p opaque)))
        (rove:ok (not (analyzed-expression-volatile-p opaque))))))

(rove:deftest test-sort-retains-slot-projections-and-hidden-keys
    (call-with-page-publication-test
     (lambda ()
       (let* ((*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
              (*datum-origin-capture* nil)
              (*query-temp-file-limit-bytes* 1048576)
              (columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)
                               (make-pg-column :name "val" :type :text :attnum 2)))
              (table (make-pg-class :oid 42 :name "sorted" :relfilenode 7310 :columns columns))
              (relations (list (list :table table)))
              (project '(:project ((:expr (:col 2 :type :text)) (:expr (:col 2 :type :text)))
                         (:seq-scan 0 42)))
              (order '(((:col 1 :type :int4)) ((:sort-output 1 :type :text))))
              (page (page-init)))
         (dolist (row '(#(2 "b") #(1 "c") #(1 "a")))
           (page-add-item page (form-heap-tuple row columns +frozen-xid+ 0 0 0 0)))
         (smgr-write 7310 0 page)
         (let ((input (make-slot-sort-input project relations order)))
           (unwind-protect
                (let* ((first (sql-iterator-next input))
                       (source (cdr first))
                       (output (car first))
                       (second (sql-iterator-next input)))
                  (rove:ok (eq source (cdr second)))
                  (rove:ok (equalp output #("b" "b")))
                  (rove:ok (equalp (car second) #("c" "c"))))
             (close-sql-iterator input)))
         (with-query-temp-files
           (dolist (budget '(1 1048576))
             (let* ((input (make-slot-sort-input project relations order))
                    (iterator (make-select-sort-iterator input order :projected-only-p t
                                                                     :memory-limit budget)))
               (unwind-protect
                    (rove:ok (equalp (loop for row = (sql-iterator-next iterator)
                                           while row collect (car row))
                                     '(#("a" "a") #("c" "c") #("b" "b"))))
                 (close-sql-iterator iterator)))))))))

(rove:deftest test-resumable-sort-defers-volatile-projection
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*query-work-memory-bytes* 1)
           (*datum-origin-capture* nil)
           (table (make-pg-class :oid 42 :name "sorted" :columns
                                 (vector (make-pg-column :name "id" :type :int4 :attnum 1))))
           (relations (list (list :table table :row-source
                                  (lambda () (list #(3) #(1) #(2))))))
           (scan '(:seq-scan 0 42))
           (volatile '(:func "nextval" ((:const "s")) :type :int8))
           (stable '(:func "current_setting" ((:const "application_name")) :type :text))
           (stable-value "before")
           (stable-calls 0)
           (targets (list (list :expr volatile) (list :expr '(:col 1 :type :int4))
                          (list :expr stable)))
           (projection (list :project targets scan))
           (old-eval (symbol-function 'eval-expr))
           (calls 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'eval-expr)
                   (lambda (expression environment)
                     (cond ((eq expression volatile) (incf calls))
                           ((eq expression stable) (incf stable-calls) stable-value)
                           (t (funcall old-eval expression environment)))))
             (with-query-temp-files
               (dolist (kind '(:sort :top-n))
                 (setf calls 0 stable-calls 0 stable-value "before")
                 (let* ((order (list (cons '(:col 1 :type :int4) nil)))
                        (physical (if (eq kind :sort) (list :sort order projection)
                                      (list :top-n order 2 projection)))
                        (plan (%make-query-plan :physical physical))
                        (iterator (make-resumable-query-plan-iterator plan relations)))
                   (unwind-protect
                        (progn
                          (multiple-value-bind (row present) (sql-iterator-next iterator)
                            (rove:ok present)
                            (rove:ok (equalp (car row) #(1 1 "before")))
                            (rove:ok (= calls 1))
                            (rove:ok (= stable-calls 3))
                            (setf stable-value "after"))
                          (multiple-value-bind (row present) (sql-iterator-next iterator)
                            (rove:ok present)
                            (rove:ok (equalp (car row) #(2 2 "before")))
                            (rove:ok (= calls 2)))
                          (if (eq kind :sort)
                              (multiple-value-bind (row present) (sql-iterator-next iterator)
                                (rove:ok present)
                                (rove:ok (equalp (car row) #(3 3 "before")))
                                (rove:ok (= calls 3)))
                              (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))))
                     (close-sql-iterator iterator))))
               ;; A nonvolatile division error still occurs while sorting,
               ;; before any postponed nextval is evaluated.
               (setf calls 0)
               (let* ((danger '(:binop "/" (:const 1 :type :int4)
                                (:binop "-" (:col 1 :type :int4) (:const 2 :type :int4)
                                 :type :int4) :type :int4))
                      (project (list :project (list (list :expr danger) (list :expr volatile)) scan))
                      (physical (list :sort (list (cons '(:col 1 :type :int4) nil)) project))
                      (iterator (make-resumable-query-plan-iterator (%make-query-plan :physical physical) relations)))
                 (unwind-protect
                      (progn
                        (rove:ok (signals-sqlstate-p "22012" (sql-iterator-next iterator)))
                        (rove:ok (zerop calls)))
                   (close-sql-iterator iterator)))
               ;; A volatile target used as a sort key is computed once per input.
               (setf calls 0)
               (let* ((physical (list :sort (list (cons '(:sort-output 1) nil)) projection))
                      (iterator (make-resumable-query-plan-iterator (%make-query-plan :physical physical) relations)))
                 (unwind-protect
                      (progn
                        (multiple-value-bind (row present) (sql-iterator-next iterator)
                          (rove:ok present)
                          (rove:ok (= 1 (aref (car row) 0)))
                          (rove:ok (= calls 3)))
                        (sql-iterator-next iterator)
                        (rove:ok (= calls 3)))
                   (close-sql-iterator iterator)))))
        (setf (symbol-function 'eval-expr) old-eval))))

(defun call-with-sorted-project-set-fixture (function)
  (let* ((*query-temp-directory* (uiop:temporary-directory))
         (*query-work-memory-bytes* 1)
         (*datum-origin-capture* nil)
         (table (make-pg-class :oid 42 :name "sets" :columns
                               (vector (make-pg-column :name "id" :type :int4 :attnum 1))))
         (relations (list (list :table table :row-source (lambda () (list #(4) #(2) #(3) #(1))))))
         (volatile '(:func "nextval" ((:const "s")) :type :int8))
         (stable '(:func "current_setting" ((:const "application_name")) :type :text))
         (argument '(:func "nextval" ((:const "arg")) :type :int8))
         (state (vector 0 0 "before"))
         (rows (list (cons "set" (lambda (id) (list id)))))
         (old-eval (symbol-function 'eval-expr))
         (old-set (symbol-function 'make-sql-set-function-iterator)))
    (unwind-protect
         (progn
           (setf (symbol-function 'eval-expr)
                 (lambda (expression environment)
                   (cond ((or (eq expression volatile) (eq expression argument)) (incf (aref state 0)))
                         ((eq expression stable) (incf (aref state 1)) (aref state 2))
                         (t (funcall old-eval expression environment))))
                 (symbol-function 'make-sql-set-function-iterator)
                 (lambda (call environment)
                   (dolist (expression (third call)) (eval-expr expression environment))
                   (let ((values (funcall (cdr (assoc (second call) rows :test #'string=))
                                          (aref environment 0))))
                     (lambda ()
                       (when values (values (pop values) t))))))
           (with-query-temp-files
             (funcall function relations volatile stable argument state
                      (lambda (new-rows) (setf rows new-rows)))))
      (setf (symbol-function 'eval-expr) old-eval
            (symbol-function 'make-sql-set-function-iterator) old-set))))

(rove:deftest test-sorted-project-set-postpones-whole-group
    (call-with-sorted-project-set-fixture
     (lambda (relations volatile stable argument state set-rows)
       (declare (ignore argument))
       (funcall set-rows
                (list (cons "set" (lambda (id) (when (> id 1) (list (* id 10) (1+ (* id 10))))))
                      (cons "other" (lambda (id) (when (> id 1) (list (- id)))))))
       (let* ((calls '((:set-func "set" nil) (:set-func "other" nil)))
              (wrapped '(:binop "+" (:col 2 :type :int4) (:const 0 :type :int4) :type :int4))
              (targets (list (list :expr volatile) (list :expr '(:col 1 :type :int4))
                             (list :expr wrapped) (list :expr '(:col 3 :type :int4))
                             (list :expr stable)))
              (node (list :top-n (list (cons '(:col 1 :type :int4) nil)) 2
                          (list :project targets (list :project-set calls '(:seq-scan 0 42) 1))))
              (iterator (make-resumable-query-plan-iterator (%make-query-plan :physical node) relations)))
         (unwind-protect
              (progn
                (multiple-value-bind (row present) (sql-iterator-next iterator)
                  (rove:ok present)
                  (rove:ok (equalp (car row) #(1 2 20 -2 "before")))
                  (rove:ok (= 4 (aref state 1)))
                  (setf (aref state 2) "after"))
                (multiple-value-bind (row present) (sql-iterator-next iterator)
                  (rove:ok present)
                  (rove:ok (equalp (car row) (vector 2 2 21 +null+ "before"))))
                (rove:ok (= 2 (aref state 0)))
                (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                (rove:ok (= 2 (aref state 0))))
           (close-sql-iterator iterator))))))

(rove:deftest test-sorted-project-set-bare-attempt-order
    (dolist (before '(t nil))
      (call-with-sorted-project-set-fixture
       (lambda (relations volatile stable argument state set-rows)
         (declare (ignore stable set-rows))
         (let* ((set-output '(:col 2 :type :int4))
                (targets (mapcar (lambda (expression) (list :expr expression))
                                 (if before (list volatile set-output) (list set-output volatile))))
                (node (list :top-n (list (cons '(:col 1 :type :int4) nil)) 2
                            (list :project targets
                                  (list :project-set (list (list :set-func "set" (list argument)))
                                        '(:seq-scan 0 42) 1))))
                (iterator (make-resumable-query-plan-iterator (%make-query-plan :physical node) relations)))
           (unwind-protect
                (progn
                  (multiple-value-bind (row present) (sql-iterator-next iterator)
                    (rove:ok present)
                    (rove:ok (= (aref (car row) (if before 0 1)) (if before 1 2)))
                    (rove:ok (= 2 (aref state 0))))
                  (multiple-value-bind (row present) (sql-iterator-next iterator)
                    (rove:ok present)
                    (rove:ok (= (aref (car row) (if before 0 1)) (if before 4 5)))
                    (rove:ok (= 5 (aref state 0))))
                  (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                  (rove:ok (= 5 (aref state 0))))
             (close-sql-iterator iterator)))))))

(rove:deftest test-sorted-project-set-keeps-key-srfs-below-sort
    (call-with-sorted-project-set-fixture
     (lambda (relations volatile stable argument state set-rows)
       (declare (ignore stable argument set-rows))
       (let* ((targets (list (list :expr volatile) (list :expr '(:col 2 :type :int4))))
              (node (list :sort (list (cons '(:sort-output 2 :type :int4) nil))
                          (list :project targets (list :project-set '((:set-func "set" nil))
                                                       '(:seq-scan 0 42) 1))))
              (iterator (make-resumable-query-plan-iterator (%make-query-plan :physical node) relations)))
         (unwind-protect
              (progn
                (dotimes (i 4)
                  (multiple-value-bind (row present) (sql-iterator-next iterator)
                    (rove:ok present)
                    (rove:ok (equalp (car row) (vector (1+ i) (1+ i))))))
                (rove:ok (= 4 (aref state 0)))
                (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                (rove:ok (= 4 (aref state 0))))
           (close-sql-iterator iterator))))))

(rove:deftest test-sorted-project-set-empty-and-limit-zero
    (dolist (limit '(nil 0))
      (call-with-sorted-project-set-fixture
       (lambda (relations volatile stable argument state set-rows)
         (declare (ignore stable argument))
         (funcall set-rows (list (cons "set" (lambda (id) (declare (ignore id)) nil))))
         (let* ((targets (list (list :expr volatile) (list :expr '(:col 2 :type :int4))))
                (project (list :project targets (list :project-set '((:set-func "set" nil))
                                                      '(:seq-scan 0 42) 1)))
                (order (list (cons '(:col 1 :type :int4) nil)))
                (node (if limit (list :top-n order limit project) (list :sort order project)))
                (iterator (make-resumable-query-plan-iterator (%make-query-plan :physical node) relations)))
           (unwind-protect
                (progn
                  (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                  (rove:ok (= (if limit 0 4) (aref state 0))))
             (close-sql-iterator iterator)))))))

(rove:deftest test-sorted-project-set-caches-raw-order-expressions
    (call-with-sorted-project-set-fixture
     (lambda (relations volatile stable argument state set-rows)
       (declare (ignore set-rows))
       (let* ((wrapped '(:binop "+" (:col 2 :type :int4) (:const 0 :type :int4) :type :int4))
              (targets (list (list :expr volatile) (list :expr wrapped) (list :expr stable)))
              (node (list :sort (list (cons argument nil))
                          (list :project targets (list :project-set '((:set-func "set" nil))
                                                       '(:seq-scan 0 42) 1))))
              (iterator (make-resumable-query-plan-iterator (%make-query-plan :physical node) relations)))
         (unwind-protect
              (progn
                (multiple-value-bind (row present) (sql-iterator-next iterator)
                  (rove:ok present)
                  (rove:ok (equalp (car row) #(5 4 "before")))
                  (rove:ok (= 5 (aref state 0)))
                  (rove:ok (= 4 (aref state 1))))
                (multiple-value-bind (row present) (sql-iterator-next iterator)
                  (rove:ok present)
                  (rove:ok (equalp (car row) #(6 2 "before")))
                  (rove:ok (= 6 (aref state 0)))))
           (close-sql-iterator iterator))))))

(rove:deftest test-sorted-project-set-key-slots-follow-original-order
    (let* ((first-key '(:col 2 :type :int4))
           (second-key (annotate-expression-collation
                        (list :col 3 :type :text :typmod 24) +sql-c-collation-oid+ t))
           (projected (cons '(:sort-output 1 :type :int4) :desc))
           (deferred (vector t t))
           (order (list (cons first-key :asc) projected (cons second-key :desc))))
      (multiple-value-bind (normalized extra) (sorted-project-set-keys order deferred 2)
        (rove:ok (equal extra (list first-key second-key)))
        (rove:ok (equal normalized
                        (list (cons '(:sort-output 3 :type :int4 :typmod -1) :asc)
                              projected
                              (cons (annotate-expression-collation
                                     (list :sort-output 4 :type :text :typmod 24)
                                     +sql-c-collation-oid+ nil)
                                    :desc))))
        (rove:ok (equalp deferred #(nil t))))))

(rove:deftest toast-chunk-key-requires-the-complete-heap-identity
    (let* ((id #xffffffff)
           (row (vector id 7 #(10 11 12)))
           (key (toast-chunk-key id 7)))
      (rove:ok (= 7 (toast-check-chunk-key row key id)))
      (rove:ok (signals-sqlstate-p "XX001" (toast-check-chunk-key row key (1- id))))
      (dolist (bad (list (toast-chunk-key (1- id) 7)
                         (toast-chunk-key id 8)
                         (subseq key 0 (1- (length key)))
                         (concatenate '(vector (unsigned-byte 8)) key #(0))))
        (rove:ok (signals-sqlstate-p "XX001" (toast-check-chunk-key row bad id))))))

(rove:deftest toast-chunk-validation-uses-only-uncompressed-inline-lengths
    (flet ((scan-data (tuple)
             (aref (deform-heap-tuple tuple *toast-chunk-columns*
                     :metadata :none :inline-octet-slots '(2))
                   2))
           (form-chunk (datum &optional (columns *toast-chunk-columns*))
             (form-heap-tuple (vector 31 0 datum) columns 3 0 0 0 1))
           (sqlstate (function)
             (handler-case (funcall function)
               (pg-error (condition) (pg-error-sqlstate condition)))))
      (let* ((chunk-size +toast-oid-chunk-size+)
             (columns (copy-seq *toast-chunk-columns*))
             (data-column (copy-pg-column (aref columns 2))))
        (setf (pg-column-storage data-column) #\x
              (aref columns 2) data-column)
        (dolist (size (list 1 126 127 chunk-size))
          (let* ((data (make-array size :element-type '(unsigned-byte 8) :initial-element 65))
                 (count (scan-data (form-chunk data columns))))
            (rove:ok (= size (heap-inline-octet-count-size count))
                     "short and four-byte headers report the inline payload size")
            (rove:ok (toast-chunk-valid-p 0 count 0 size t))
            (rove:ok (not (toast-chunk-valid-p 0 count 0 size))
                     "materialization still requires the payload")
            (rove:ok (not (toast-chunk-valid-p 0 count 0 (1- size) t))
                     "validation still checks the exact payload size"))))
      (let* ((size +toast-oid-chunk-size+)
             (data (make-array size :element-type '(unsigned-byte 8) :initial-element 65))
             (payload (toast-compressed-payload data))
             (tuple (form-chunk (make-heap-compressed-varlena :payload payload)))
             (info (- (length tuple) (length payload))))
        (rove:ok (equalp data (scan-data tuple)))
        ;; A match in the first PGLZ token cannot refer to any decoded bytes.
        (setf (aref tuple (+ info 4)) 1)
        (rove:ok (equal "XX001" (sqlstate (lambda () (scan-data tuple))))))))

(rove:deftest spill-only-buffer-keeps-clean-cache-admission
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (with-test-wal-env (:wal-ready t)
         (let* ((*query-temp-directory* *pgdata*)
                (*wal-temp-cleanup-domain* nil)
                (*query-temp-file-limit-bytes* 0)
                (*wal-dirty-resident-limit-pages* 0)
                (*wal-control-metadata* nil)
                (*wal-poisoned* nil)
                (*wal-insert-spill-buffer* nil)
                (dirty-node 8311)
                (clean-node 8313)
                (cache (make-buf-spill-read-cache :spill-only-p t)))
           (flet ((test-page (value)
                    (let ((page (page-init)))
                      (setf (aref page 100) value)
                      page))
                  (verify-clean (block expected)
                    (with-buf-read-page (page clean-node block :main cache)
                      (rove:ok (= (aref page 100) expected))
                      (rove:ok (not (eq page (buf-spill-read-cache-page cache)))))
                    (rove:ok (nth-value 1 (gethash (smgr-clean-tag clean-node :main block) *smgr-clean-pages*)))))
             (unwind-protect
                  (progn
                    (smgr-create clean-node)
                    (smgr-write clean-node 0 (test-page 53))
                    (smgr-write clean-node 1 (test-page 61))
                    (verify-clean 0 53)
                    (rove:ok (null (buf-spill-read-cache-page cache)))
                    (wal-buffer-write dirty-node 0 (test-page 29) :main :recycle)
                    (with-buf-read-page (page dirty-node 0 :main cache)
                      (rove:ok (= (aref page 100) 29))
                      (rove:ok (eq page (buf-spill-read-cache-page cache))))
                    (rove:ok (eq (buf-spill-read-cache-reference cache)
                                 (gethash (wal-page-key dirty-node 0) *wal-page-cache*)))
                    (verify-clean 1 61)
                    (rove:ok (null (buf-spill-read-cache-reference cache))))
               (clear-wal-test-page-cache)
               (smgr-close-all))))))))

(rove:deftest toast-chunk-length-and-slice-boundaries
    (let* ((size +toast-oid-chunk-size+)
           (first (make-array size :element-type '(unsigned-byte 8) :initial-element 7))
           (tail (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(8 9)))
           (result (make-array 3 :element-type '(unsigned-byte 8))))
      (rove:ok (toast-chunk-valid-p 1 first 1 (* 2 size)))
      (rove:ok (not (toast-chunk-valid-p 1 tail 1 (* 2 size))))
      (rove:ok (not (toast-chunk-valid-p 2 #() 2 (* 2 size))))
      (rove:ok (toast-chunk-valid-p 1 tail 1 (+ size 2)))
      (rove:ok (not (toast-chunk-valid-p 0 tail 1 (+ size 2))))
      (toast-copy-slice-chunk result (1- size) (+ size 2) first 0)
      (toast-copy-slice-chunk result (1- size) (+ size 2) tail 1)
      (rove:ok (equalp result #(7 8 9)))))

(rove:deftest toast-delete-batches-count-stored-chunks
    (flet ((pointer (size)
             (make-heap-external-varlena :raw-size 300000 :external-info size)))
      (let* ((many (pointer (* +toast-oid-chunk-size+ 63)))
             (small (pointer 5))
             (over (pointer (1+ (* +toast-oid-chunk-size+ 64))))
             (groups nil))
        (map-toast-delete-batches (list many small small over small)
                                  (lambda (group) (push group groups)))
        (rove:ok (equal (nreverse groups)
                        (list (list many small) (list small) (list over) (list small)))))))

(rove:deftest test-toast-oid-storage-and-index-order
    (let* ((columns (vector (make-pg-column :name "id" :type :oid :typmod -1 :attnum 1)))
           (values (vector #xffffffff)))
      (rove:ok (equalp values
                       (deform-heap-tuple (form-heap-tuple values columns 3 0 0 0 0)
                         columns))
               "TOAST OID preserves all 32 unsigned bits")
      (rove:ok (key< (encode-index-key (list #x7fffffff 0) '(:oid :int4))
                     (encode-index-key (list #x80000000 0) '(:oid :int4)))
               "TOAST OID index order is unsigned")))

(rove:deftest test-sql-bytea-input-output
    (let ((octets (make-array 256 :element-type '(unsigned-byte 8)
                                  :initial-contents (loop for i below 256 collect i))))
      (rove:ok (equalp octets (sql-bytea-input (sql-bytea-output octets)))
               "hex bytea round-trips all octets"))
  (rove:ok (equalp #(0 255 92 65) (sql-bytea-input "\\000\\377\\\\A"))
           "traditional octal and escaped backslashes decode")
  (rove:ok (equalp #(0 255) (sql-bytea-input "\\x00 ff"))
           "hex whitespace between bytes is accepted")
  (rove:ok (string= (format nil "~cx0" (code-char 92))
                    (sql-cast-value (make-array 2 :element-type '(unsigned-byte 8)
                                                  :initial-contents '(0 1))
                                    :bytea :varchar 7))
           "bytea to varchar applies destination typmod")
  (dolist (input '("\\x0" "\\x0 0" "\\400" "\\q"))
    (rove:ok (handler-case (progn (sql-bytea-input input) nil) (error () t))
             "malformed bytea input signals an error")))

(rove:deftest test-sql-bytea-escape-output
    (let* ((bytes (make-array 256 :element-type '(unsigned-byte 8)
                                  :initial-contents (loop for i below 256 collect i)))
           (escaped (sql-bytea-output bytes "escape")))
      (rove:ok (equalp bytes (sql-bytea-input escaped)))
      (rove:ok (string= (sql-bytea-output (make-array 7 :element-type '(unsigned-byte 8) :initial-contents '(0 92 127 128 255 32 65)) "escape")
                        (concatenate 'string (string #\\) "000" (string #\\) (string #\\)
                                     (string #\\) "177" (string #\\) "200"
                                     (string #\\) "377 A")))
      (rove:ok (string= (sql-bytea-output (subseq bytes 0 0) "escape") ""))
      (rove:ok (string= (session-normalize-extra-setting "bytea_output" "ESCAPE") "escape"))))

(rove:deftest test-sql-bytea-integer-casts
    (dolist (case '((:int2 -32768) (:int2 32767) (:int4 -2147483648)
                    (:int4 2147483647) (:int8 -9223372036854775808)
                    (:int8 9223372036854775807)))
      (let* ((type (first case))
             (value (second case))
             (bytes (sql-cast-value value type :bytea -1)))
        (rove:ok (= value (sql-cast-value bytes :bytea type -1))
                 "integer casts round-trip in network byte order")))
  (let ((empty (make-array 0 :element-type '(unsigned-byte 8)))
        (octet (make-array 1 :element-type '(unsigned-byte 8) :initial-element 255)))
    (rove:ok (= 0 (sql-cast-value empty :bytea :int2 -1)) "empty input casts to zero")
    (rove:ok (= 255 (sql-cast-value octet :bytea :int2 -1)) "short input is zero extended")
    (rove:ok (handler-case
                 (progn (sql-cast-value (make-array 3 :element-type '(unsigned-byte 8)
                                                      :initial-element 0)
                                        :bytea :int2 -1)
                        nil)
               (error () t))
             "oversized bytea fails integer conversion")))

(rove:deftest test-bytea-index-key-order
    (let ((values (mapcar (lambda (items)
                            (make-array (length items) :element-type '(unsigned-byte 8)
                                                       :initial-contents items))
                          '(() (0) (0 0) (0 1) (1) (1 0) (255)))))
      (loop for (left right) on values while right
            do (rove:ok (key< (encode-index-key (list left) '(:bytea))
                              (encode-index-key (list right) '(:bytea)))
                        "bytea index keys preserve lexicographic octet order"))
      (let ((left (encode-index-key (list (first values) 100) '(:bytea :int4)))
            (right (encode-index-key (list (second values) 0) '(:bytea :int4))))
        (rove:ok (key< left right) "bytea index terminator preserves composite boundaries"))))

(rove:deftest test-bytea-tuple-storage
    (let ((columns (vector (make-pg-column :name "a" :type :int2 :typmod -1 :attnum 1)
                           (make-pg-column :name "bytes" :type :bytea :typmod -1 :attnum 2)
                           (make-pg-column :name "z" :type :int4 :typmod -1 :attnum 3))))
      (dolist (length '(0 1 126 127 256 1024))
        (let* ((payload (make-array length :element-type '(unsigned-byte 8)
                                           :initial-contents
                                           (loop for i below length collect (mod i 256))))
               (values (vector 7 payload 42))
               (bytes (form-heap-tuple values columns 3 0 0 0 0)))
          (multiple-value-bind (decoded xmin xmax cid infomask)
              (deform-heap-tuple bytes columns)
            (declare (ignore xmin xmax cid))
            (rove:ok (equalp values decoded) "arbitrary bytea octets survive heap round trip")
            (rove:ok (logtest infomask +heap-hasvarwidth+) "bytea sets variable-width flag"))))
      (let* ((pointer (make-heap-external-varlena :raw-size 5000 :external-info 4996
                                                  :value-id 42 :relation-id 100 :id-width 4))
             (values (vector 7 pointer 42)))
        (rove:ok (equalp values (deform-heap-tuple
                                    (form-heap-tuple values columns 3 0 0 0 0) columns))
                 "bytea preserves external pointers"))))

(rove:deftest test-bytea-tuple-ownership
    (let* ((columns (vector (make-pg-column :name "bytes" :type :bytea :typmod -1 :attnum 1)))
           (input (make-array 3 :element-type '(unsigned-byte 8)
                                :initial-contents '(0 128 255)))
           (tuple (form-heap-tuple (vector input) columns 3 0 0 0 0))
           (decoded (aref (deform-heap-tuple tuple columns) 0)))
      (setf (aref input 0) 55 (aref decoded 1) 55)
      (rove:ok (equalp #(0 128 255) (aref (deform-heap-tuple tuple columns) 0))
               "formed and decoded payloads own their storage")
      (rove:ok (eq +null+ (aref (deform-heap-tuple
                                    (form-heap-tuple (vector +null+) columns 3 0 0 0 0)
                                  columns) 0))
               "NULL bytea survives the tuple codec")))

(rove:deftest heap-inline-octet-count-preserves-following-attribute
    (let ((columns (vector (make-pg-column :name "payload" :type :bytea)
                           (make-pg-column :name "id" :type :int4))))
      (dolist (size '(0 2 126 127 255 256 5000))
        (let* ((payload (make-array size :element-type '(unsigned-byte 8)
                                         :initial-element 65))
               (physical (if (= size 5000)
                             (make-heap-compressed-varlena :payload (toast-compressed-payload payload))
                             payload))
               (tuple (form-heap-tuple (vector physical 42) columns 3 0 0 0 0))
               (decoded (deform-heap-tuple tuple columns :metadata :none :octet-slots '(0))))
          (rove:ok (eql size (heap-inline-octet-count-size (aref decoded 0))))
          (rove:ok (eql 42 (aref decoded 1)))))))

(cl-spec:defproperty inline-text-count-matches-deformation
    ((size (range integer 0 300)) (type (member :text :varchar))
                                  (code (member 65 233 29483 128578)) (compressed (member nil t)))
  (:about deform-heap-tuple heap-text-character-count)
  (:trials (:normal 100))
  (let* ((columns (vector (make-pg-column :type type) (make-pg-column :type :int4)))
         (text (make-string (if compressed (+ 4096 size) size) :initial-element (code-char code)))
         (physical (if compressed
                       (make-heap-compressed-varlena :payload (toast-compressed-payload (string->bytes text)))
                       text))
         (tuple (form-heap-tuple (vector physical 42) columns 3 0 0 0 0))
         (ordinary (deform-heap-tuple tuple columns))
         (counts (deform-heap-tuple tuple columns :metadata :none :character-slots '(0))))
    (and (string= text (aref ordinary 0))
         (heap-inline-character-count-p (aref counts 0))
         (= (length text) (native-length-inline-value (aref counts 0) :characters))
         (= 42 (aref counts 1)))))

(rove:deftest inline-text-count-checks-utf8-and-nulls
    (unit-check-property 'inline-text-count-matches-deformation)
  (let* ((columns (vector (make-pg-column :type :text)))
         (tuple (form-heap-tuple (vector +null+) columns 3 0 0 0 0)))
    (rove:ok (eq +null+ (aref (deform-heap-tuple tuple columns :character-slots '(0)) 0))))
  (let ((bytes (string->bytes "λ🙂")))
    (rove:ok (rove:signals (heap-text-character-count bytes 0 (1- (length bytes)))
                           'sb-int:character-decoding-error))))

(rove:deftest heap-column-layout-preserves-physical-type-widths
    (dolist (fixture '((:int2 2 2) (:int4 4 4) (:int8 8 8) (:oid 4 4)
                       (:float4 4 4) (:float8 8 8) (:date 4 4) (:time 8 8)
                       (:timetz 12 8) (:timestamp 8 8) (:timestamptz 8 8) (:interval 16 8)
                       (:bytea nil 4) (:jsonb-array nil 4) (:numeric nil 4)
                       (:bool 1 1) (:uuid 16 1) (:oid8 8 8) (:int4-array nil 4) (:int8-array nil 8)))
      (destructuring-bind (type width alignment) fixture
        (let ((column (make-pg-column :type type)))
          (rove:ok (eql width (column-fixed-size column)))
          (rove:ok (= alignment (column-align column)))))))

(rove:deftest heap-deformation-advances-by-fixed-column-width
    (let* ((columns (map 'vector (lambda (type) (make-pg-column :type type))
                         '(:int2 :timetz :oid :interval :int4)))
           (values (vector -7 (make-sql-timetz 91234 -3600) #xffffffff
                           (make-sql-interval -2 -7 -100000) -42))
           (tuple (form-heap-tuple values columns 1 0 0 0 1)))
      (rove:ok (equalp #(24 32 44 48 64) (nth-value 1 (heap-tuple-layout values columns))))
      (rove:ok (= 68 (length tuple)))
      (rove:ok (equalp values (deform-heap-tuple tuple columns)))
      (rove:ok (equalp values (deform-heap-tuple tuple columns :demand 4)))))

(rove:deftest heap-varlena-header-boundary-matches-layout-and-disk
    (dolist (fixture '((126 nil 26 1) (127 nil 28 4) (126 #\p 28 4)))
      (destructuring-bind (payload-size storage offset header-size) fixture
        (let* ((columns (vector (make-pg-column :name "prefix" :type :int2 :attnum 1)
                                (make-pg-column :name "payload" :type :bytea :attnum 2 :storage storage)))
               (payload (make-array payload-size :element-type '(unsigned-byte 8) :initial-element 197))
               (values (vector 7 payload))
               (tuple (form-heap-tuple values columns 1 0 0 0 1)))
          (multiple-value-bind (size offsets) (heap-tuple-layout values columns)
            (rove:ok (= (aref offsets 1) offset))
            (rove:ok (= size (length tuple) (+ offset header-size payload-size))))
          (rove:ok (= (if (= header-size 1) (aref tuple offset) (page-u32 tuple offset))
                      (if (= header-size 1) 255 (ash (+ payload-size 4) 2))))
          (rove:ok (equalp values (deform-heap-tuple tuple columns)))))))

(rove:deftest test-tuple-external-varlena
    (dolist (width '(4 8))
      (let* ((columns (vector (make-pg-column :name "a" :type :int2 :typmod -1 :attnum 1)
                              (make-pg-column :name "b" :type :varchar :typmod -1 :attnum 2)
                              (make-pg-column :name "c" :type :int4 :typmod -1 :attnum 3)))
             (pointer (make-heap-external-varlena :raw-size 5000 :external-info 4996
                                                  :value-id 42 :relation-id 100
                                                  :id-width width))
             (values (vector 17 pointer 91))
             (bytes (form-heap-tuple values columns 3 0 0 0 0))
             (offset (+ 2 (aref bytes +heap-tuple-hoff-off+))))
        (rove:ok (= 1 (aref bytes offset)) "external pointer is stored unaligned")
        (multiple-value-bind (decoded xmin xmax cid infomask)
            (deform-heap-tuple bytes columns)
          (declare (ignore xmin xmax cid))
          (rove:ok (equalp values decoded) "physical tuple preserves external pointer")
          (rove:ok (logtest infomask +heap-hasexternal+) "external infomask is set")))))

(cl-spec:defproperty heap-varlena-projection-retains-next-offset
    ((size (range integer 200 5000)) (oid8-p boolean) (suffix (range integer -50000 50000)))
  (:about deform-heap-tuple decode-heap-varlena)
  (:trials (:normal 100))
  (let* ((columns (vector (make-pg-column :type :int2) (make-pg-column :type :text)
                          (make-pg-column :type :int4)))
         (external (make-heap-external-varlena :raw-size (+ 4 size) :external-info size
                                               :value-id (if oid8-p (ash 1 32) 7)
                                               :relation-id 12 :id-width (if oid8-p 8 4)))
         (text (make-string size :initial-element #\x))
         (compressed (toast-compress-datum (string->bytes text)))
         (destination (make-array 3)))
    (loop for physical in (list external compressed text)
          for tuple = (form-heap-tuple (vector 17 physical suffix) columns 3 0 0 0 1)
          for expected = (if (eq physical external) external text)
          always
          (flet ((check (wanted limit value)
                   (multiple-value-bind (row saved external-p)
                       (deform-heap-tuple tuple columns :metadata :compression :demand wanted
                         :destination destination :max-varlena-size limit :wide-value :wide)
                     (and (eq row destination)
                          (equalp row (vector 17 value suffix))
                          (eq external-p (eq value external))
                          (if (and (eq value text) (eq physical compressed))
                              (and saved (equalp (aref saved 1) compressed))
                              (null saved))))))
            (and (check 1 (+ 4 size) expected)
                 (check 2 nil +null+)
                 (check nil (+ 3 size) :wide))))))

(rove:deftest heap-skipped-varlena-still-validates-framing
    (unit-check-property 'heap-varlena-projection-retains-next-offset)
  (let* ((columns (vector (make-pg-column :type :text) (make-pg-column :type :int4)))
         (pointer (make-heap-external-varlena :raw-size 4096 :external-info 4092
                                              :value-id 7 :relation-id 9 :id-width 4))
         (tuple (form-heap-tuple (vector pointer 42) columns 3 0 0 0 1))
         (start (aref tuple +heap-tuple-hoff-off+)))
    (rove:ok (rove:signals (deform-heap-tuple tuple columns :demand 1 :limit (+ start 3)) 'simple-error))
    (setf (aref tuple (1+ start)) 0)
    (rove:ok (rove:signals (deform-heap-tuple tuple columns :demand 1) 'simple-error))
    (let* ((compressed (toast-compress-datum (string->bytes (make-string 500 :initial-element #\x))))
           (inline (form-heap-tuple (vector compressed 42) columns 3 0 0 0 1)))
      (page-set-u32 inline (+ 4 (aref inline +heap-tuple-hoff-off+)) 0)
      (rove:ok (signals-sqlstate-p "XX001" (deform-heap-tuple inline columns :demand 1))))))

(rove:deftest heap-layout-retains-varwidth-for-null-attributes
    (let* ((fixed (make-pg-column :type :int4))
           (varying (make-pg-column :type :varchar))
           (columns (vector fixed varying varying))
           (scratch (cons (make-array 3) (make-array 3))))
      (dolist (values (list (vector 42 +null+ +null+)
                            (vector 42 +null+ "tail")
                            (vector 42 "head" +null+)))
        (multiple-value-bind (size offsets encoded flags header)
            (heap-tuple-layout values columns nil scratch)
          (declare (ignore size encoded header))
          (rove:ok (= flags (logior +heap-hasnull+ +heap-hasvarwidth+)))
          (loop for index from 0 below (length values)
                do (rove:ok (eq (null (aref offsets index))
                                (eq +null+ (aref values index)))))))
      (rove:ok (= +heap-hasnull+
                  (nth-value 3 (heap-tuple-layout (vector 42 +null+ 5)
                                                  (vector fixed fixed fixed) nil scratch))))))

(rove:deftest test-toast-externalization-plan
    (let* ((columns (vector (make-pg-column :type :bytea)
                            (make-pg-column :type :bytea)))
           (data (make-array 1100 :element-type '(unsigned-byte 8)))
           (state 1))
      (dotimes (i (length data))
        (setf state (logand #xffffffff (+ (* state 1664525) 1013904223))
              (aref data i) (ldb (byte 8 24) state)))
      (let* ((values (vector data (copy-seq data)))
             (size (heap-tuple-layout values columns)))
        (rove:ok (= size (length (form-heap-tuple values columns 3 0 0 0 0))))
        (multiple-value-bind (physical indexes) (toast-plan-tuple values columns)
          (rove:ok (equal indexes '(0)) "largest equal candidates choose the first")
          (rove:ok (heap-external-varlena-p (aref physical 0)))
          (rove:ok (eq data (aref values 0)) "planning leaves input unchanged"))))
  ;; Force the tuple above target with fixed attributes; short datums must beat
  ;; the aligned pointer size strictly to qualify for external storage.
  (dolist (length '(22 23 24))
    (let* ((columns (make-array 551 :initial-element (make-pg-column :type :int4)))
           (values (make-array 551 :initial-element 1)))
      (setf (aref columns 0) (make-pg-column :type :bytea)
            (aref values 0) (make-array length :element-type '(unsigned-byte 8)
                                               :initial-element 0))
      (multiple-value-bind (physical indexes) (toast-plan-tuple values columns)
        (declare (ignore physical))
        (rove:ok (equal indexes (if (= length 24) '(0) nil)))))))

(rove:deftest test-text-storage-and-metadata
    (let* ((column (make-pg-column :name "t" :type :text :typmod -1 :attnum 1))
           (columns (vector column))
           (value (format nil "Zażółć ~a" (make-string 300 :initial-element #\x)))
           (values (vector value))
           (tuple (form-heap-tuple values columns 3 0 0 0 0)))
      (rove:ok (equalp values (deform-heap-tuple tuple columns))
               "inline text uses UTF-8 varlena storage")
      (rove:ok (= 25 (type-oid :text)) "text has PostgreSQL OID 25")
      (rove:ok (string= "\"t\" text" (catalog-column-definition-sql column))
               "bootstrap schema retains the text type")))

(rove:deftest test-json-input-validation
    (dolist (text '("null" " true " "1" "-0.5e+10" "[]" "{}"
                    "{\"a\": [1, null, {\"b\": true}], \"a\": 2}"
                    "\"\\uD800\\u0000\""))
      (rove:ok (string= text (sql-json-input text))
               "valid JSON retains its exact source text"))
  (dolist (text '("" "NULL" "01" "1." "1e" "[1,]" "{\"a\":}" "{\"a\":1,}"
                  "{a:1}" "\"\\q\"" "\"\\u12x4\"" "true false" "\"\\u１234\""))
    (rove:ok (handler-case (progn (sql-json-input text) nil) (error () t))
             "invalid JSON signals an error"))
  (let ((deep (concatenate 'string (make-string 20000 :initial-element #\[)
                           "0" (make-string 20000 :initial-element #\]))))
    (rove:ok (string= deep (sql-json-input deep)) "deep JSON uses an explicit stack")))

(rove:deftest test-jsonb-scalar-error-order
    (dolist (case '(("[1e1000000, invalid]" "22003")
                    ("[\"\\u0000\", invalid]" "22P05")
                    ("[1e1000000 invalid]" "22P02")
                    ("[1e1000000 \"\\u0000\"]" "22P05")
                    ("[1e1000000, \"\\u0000\"]" "22003")
                    ("[1e1000000 true]" "22003")
                    ("{\"a\":1e1000000,\"a\":0}" "22003")
                    ("[1e1000000x]" "22P02")
                    ("[\"\\u0000\\q\"]" "22P05")
                    ("[true \"\\u0000\"]" "22P05")
                    ("[\"ok\" \"\\u0000\"]" "22P05")
                    ("[1e1000000\"\\u0000\"]" "22P05")
                    ("{\"a\" \"\\u0000\"}" "22P05")
                    ("[1e1000000 true\"ok\"]" "22003")))
      (let ((condition (handler-case (progn (sql-jsonb-input (first case)) nil)
                         (pg-error (error) error))))
        (rove:ok (and condition (string= (pg-error-sqlstate condition) (second case)))
                 (first case))))
  (dolist (text '("[1e1000000, invalid]" "[\"\\u0000\", invalid]"))
    (let ((condition (handler-case (progn (sql-json-input text) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) "22P02")) text)))
  (rove:ok (string= "\"\\u0000\"" (sql-json-input "\"\\u0000\"")))
  (flet ((nested (depth)
           (concatenate 'string (make-string depth :initial-element #\[)
                        "0" (make-string depth :initial-element #\]))))
    (rove:ok (sql-jsonb-p (sql-jsonb-input (nested 512))))
    (let ((condition (handler-case (progn (sql-jsonb-input (nested 513)) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) "54001")))))
  (let ((original (symbol-function 'sql-numeric-input)) (calls 0))
    (unwind-protect
         (progn
           (setf (symbol-function 'sql-numeric-input)
                 (lambda (&rest args) (incf calls) (apply original args)))
           (rove:ok (string= "[1, 2]" (sql-jsonb-output (sql-jsonb-input "[1,2]"))))
           (rove:ok (= calls 2)))
      (setf (symbol-function 'sql-numeric-input) original))))

(rove:deftest test-jsonb-normalization
    (dolist (pair '(("{}" "{}")
                    ("[1,{\"x\":2},[]]" "[1, {\"x\": 2}, []]")
                    ("{\"long\":1,\"a\":2,\"a\":3}" "{\"a\": 3, \"long\": 1}")
                    ("\"\\u001b\\u000f\"" "\"\\u001b\\u000f\"")
                    ("{\"é\":1,\"aa\":2,\"z\":3}" "{\"z\": 3, \"aa\": 2, \"é\": 1}")
                    ("{\"a\":1,\"\\u0061\":2}" "{\"a\": 2}")
                    ("1e2" "100")
                    ("[true,false,null]" "[true, false, null]")))
      (rove:ok (string= (second pair) (sql-jsonb-output (sql-jsonb-input (first pair))))
               "JSONB canonicalizes values and retains the last duplicate key"))
  (let ((smile (format nil "~c" (code-char #x1f600))))
    (rove:ok (string= (format nil "\"~a\"" smile)
                      (sql-jsonb-output (sql-jsonb-input "\"\\uD83D\\uDE00\"")))
             "surrogate pairs decode to a scalar"))
  (let ((deep (concatenate 'string (make-string 514 :initial-element #\[)
                           "0" (make-string 514 :initial-element #\]))))
    (rove:ok (handler-case (progn (sql-jsonb-input deep) nil) (error () t))
             "JSONB rejects nesting beyond its guarded recursion depth"))
  (dolist (text '("\"\\u0000\"" "\"\\uD800\"" "\"\\uDC00\""))
    (rove:ok (handler-case (progn (sql-jsonb-input text) nil) (error () t))
             "JSONB rejects invalid Unicode escapes")))

(rove:deftest test-jsonb-concatenation
    (dolist (case '(("SELECT ('{\"a\":{\"x\":1},\"b\":1}'::jsonb || '{\"a\":{\"y\":2},\"c\":3}')::text"
                     "{\"a\": {\"y\": 2}, \"b\": 1, \"c\": 3}")
                    ("SELECT ('[1,2]'::jsonb || '[3,4]')::text" "[1, 2, 3, 4]")
                    ("SELECT ('null'::jsonb || '[1]')::text" "[null, 1]")
                    ("SELECT ('{}'::jsonb || '[]')::text" "[{}]")
                    ("SELECT ('[]'::jsonb || '1')::text" "[1]")
                    ("SELECT ('1'::jsonb || '2'::jsonb)::text" "[1, 2]")
                    ("SELECT ('1'::jsonb || '2'::text)" "12")
                    ("SELECT ('1' || '2')" "12")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case)))
               (first case)))
  (rove:ok (equal (list (list +null+)) (subquery-test-rows "SELECT NULL || '{}'::jsonb")))
  (dolist (sql '("SELECT '{}'::jsonb || ARRAY[1]" "SELECT ARRAY[1] || '{}'::jsonb"))
    (let ((condition (handler-case (progn (subquery-test-rows sql) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) "42883")) sql)))
  (let* ((left (sql-jsonb-input "{\"a\":1}")) (right (sql-jsonb-input "{\"a\":2}"))
                                              (result (sql-jsonb-concat left right)))
    (rove:ok (string= "{\"a\": 2}" (sql-jsonb-output result)))
    (rove:ok (string= "{\"a\": 1}" (sql-jsonb-output left)))
    (rove:ok (string= "{\"a\": 2}" (sql-jsonb-output right))))
  (flet ((nested-object (depth)
           (with-output-to-string (out)
             (dotimes (i depth) (write-string "{\"a\":" out))
             (write-string "0" out)
             (dotimes (i depth) (write-char #\} out)))))
    (let* ((deep (sql-jsonb-input (nested-object 511)))
           (wrapped (sql-jsonb-concat deep (sql-jsonb-input "[]"))))
      (rove:ok (sql-jsonb-p (sql-jsonb-input (sql-jsonb-output wrapped)))))
    (let* ((deep (sql-jsonb-input (nested-object 512)))
           (merged (sql-jsonb-concat deep (sql-jsonb-input "{}"))))
      (rove:ok (sql-jsonb-p (sql-jsonb-input (sql-jsonb-output merged))))
      (let ((condition (handler-case (progn (sql-jsonb-concat deep (sql-jsonb-input "[]")) nil)
                         (pg-error (error) error))))
        (rove:ok (and condition (string= (pg-error-sqlstate condition) "54001")))))))

(rove:deftest test-jsonb-comparison
    (let ((ordered (mapcar #'sql-jsonb-input
                           '("[]" "null" "\"a\"" "1" "false" "true" "[1]" "{}"))))
      (loop for (left right) on ordered while right
            do (rove:ok (minusp (sql-jsonb-compare left right))
                        "JSONB values follow type and scalar order")))
  (rove:ok (zerop (sql-jsonb-compare (sql-jsonb-input "{\"x\":1.0,\"x\":2}")
                                     (sql-jsonb-input "{\"x\":2.00}")))
           "duplicate keys and numeric scale normalize for equality")
  (rove:ok (minusp (sql-jsonb-compare (sql-jsonb-input "[2]")
                                      (sql-jsonb-input "[1,0]")))
           "array length precedes element comparison"))

(rove:deftest test-jsonb-index-comparison
    (let ((values (mapcar #'sql-jsonb-input
                          '("[]" "null" "\"a\"" "\"\"" "-10" "-1.00" "0" "0.0" "1"
                            "10" "false" "true" "[null]" "[1]" "[1,2]"
                            "{}" "{\"a\":1}" "{\"b\":0}" "{\"a\":1,\"c\":2}"))))
      (dolist (a values)
        (dolist (b values)
          (let ((expected (signum (sql-jsonb-compare a b)))
                (actual (signum (key-compare (encode-index-key (list a) '(:jsonb))
                                             (encode-index-key (list b) '(:jsonb))))))
            (rove:ok (= expected actual) "JSONB index byte order matches value comparison"))))))

(rove:deftest test-jsonb-query-spill-roundtrip
    (let* ((original (sql-jsonb-input "{\"a\":[1.00,{\"v\":false}],\"long\":\"text\"}"))
           (encoded (with-output-to-string (out) (query-spill-write-value out original)))
           (decoded (let ((*read-eval* nil))
                      (query-spill-decode (read-from-string encoded)))))
      (rove:ok (sql-jsonb-p decoded) "spill restores JSONB type")
      (rove:ok (zerop (sql-jsonb-compare original decoded)) "spill preserves JSONB values")
      (rove:ok (string= (sql-jsonb-output original) (sql-jsonb-output decoded))
               "spill preserves numeric display scale")
      (rove:ok (> (query-spill-value-size original) 64)
               "spill accounting includes parsed JSONB contents")))

(rove:deftest test-query-spill-large-array-group-key-size
    (let* ((array (make-sql-array :element-type-id :bytea
                                  :elements (make-array 100000 :initial-element +null+)
                                  :dimensions '(100000) :lower-bounds '(1)))
           (key (sql-group-value-key array :bytea-array))
           (size (query-spill-value-size key)))
      (rove:ok (> size 100000))
      (rove:ok (= (query-spill-value-size '(a b . c))
                  (+ 48 (query-spill-value-size 'a) 48
                     (query-spill-value-size 'b) (query-spill-value-size 'c))))))

(rove:deftest test-query-spill-large-list-decode
    (let* ((array (make-sql-array :element-type-id :bytea
                                  :elements (make-array 100000 :initial-element +null+)
                                  :dimensions '(100000) :lower-bounds '(1)))
           (key (sql-group-value-key array :bytea-array))
           (encoded (with-output-to-string (out) (query-spill-write-value out key)))
           (decoded (let ((*read-eval* nil))
                      (query-spill-decode (read-from-string encoded)))))
      (rove:ok (equal key decoded) "large array group keys survive spill decoding")
      (rove:ok (not (eq key decoded)) "decoding copies the list spine"))
  (flet ((encoded (value)
           (let ((*read-eval* nil) (*readtable* *query-spill-readtable*))
             (read-from-string
              (with-output-to-string (out) (query-spill-write-value out value))))))
    (dolist (value (list (sql-jsonb-input "{\"a\":1.00}")
                         (make-sql-timetz 123 0)
                         (make-sql-interval 1 2 3)
                         1.25d0
                         (make-sql-decimal 123 2)
                         (make-sql-array :element-type-id :bytea :elements (vector +null+)
                                         :dimensions '(1) :lower-bounds '(-2))
                         (make-sql-record :fields '(("n" :numeric))
                                          :values (vector (make-sql-decimal 123 2)))
                         (vector (make-sql-decimal 123 2))))
      (let ((decoded (query-spill-decode (cons :prefix (encoded value)))))
        (rove:ok (eq :prefix (car decoded)))
        (rove:ok (equalp value (cdr decoded))
                 "a tagged cdr remains one decoded value"))))
  (rove:ok (equal '(a (b . c) . d) (query-spill-decode '(a (b . c) . d)))
           "nested dotted tails survive decoding")
  (let ((original (symbol-function 'check-for-interrupts))
        (polls 0)
        (input (make-list 10000 :initial-element 1))
        (caught nil))
    (unwind-protect
         (progn
           (setf (symbol-function 'check-for-interrupts)
                 (lambda ()
                   (when (= (incf polls) 2)
                     (ereport "57014" "injected spill decode cancellation"))))
           (setf caught
                 (signals-sqlstate-p "57014" (query-spill-decode input))))
      (setf (symbol-function 'check-for-interrupts) original))
    (rove:ok caught "long list decoding polls after 4096 elements")
    (rove:ok (= polls 2))))

(rove:deftest test-jsonb-storage-and-catalog-roundtrip
    (let* ((original (sql-jsonb-input "{\"a\":[1.00,{\"v\":false}]}"))
           (column (make-pg-column :name "j" :type :jsonb :typmod -1 :attnum 1))
           (columns (vector column))
           (tuple (form-heap-tuple (vector original) columns 3 0 0 0 0))
           (decoded (aref (deform-heap-tuple tuple columns) 0))
           (catalog-value (catalog-expression-from-sexp (catalog-expression-to-sexp original))))
      (rove:ok (string= (sql-jsonb-output original) (sql-jsonb-output decoded))
               "heap JSONB serialization preserves canonical data")
      (rove:ok (string= (sql-jsonb-output original) (sql-jsonb-output catalog-value))
               "catalog constants preserve JSONB and numeric scale")
      (rove:ok (= (analyze-statistics-value-hash (sql-jsonb-input "1.0"))
                  (analyze-statistics-value-hash (sql-jsonb-input "1.00")))
               "statistics hash equal JSONB numbers identically")
      (rove:ok (analyze-statistics-value-equal-p (sql-jsonb-input "1.0")
                                                 (sql-jsonb-input "1.00"))
               "statistics compare JSONB numerics by value")))

(rove:deftest test-unchanged-toast-pointer-planning
    (let* ((pointer (make-heap-external-varlena :raw-size 5004 :external-info 5000
                                                :value-id 42 :relation-id 7 :id-width 4))
           (columns (vector (make-pg-column :name "v" :type :text :attnum 1 :typmod -1)
                            (make-pg-column :name "n" :type :int4 :attnum 2 :typmod -1)))
           (tuple (make-htup :values (vector pointer 1)))
           (reuse (unchanged-tuple-toast-pointers tuple (list (cons (aref columns 1) nil))))
           (changed (unchanged-tuple-toast-pointers tuple (list (cons (aref columns 0) nil))))
           (logical (vector (make-string 5000 :initial-element #\x) 2)))
      (rove:ok (eq pointer (aref reuse 0)))
      (rove:ok (null (aref changed 0)))
      (let ((physical (toast-externalize-tuple-unlocked nil logical columns 10 0 reuse)))
        (rove:ok (eq pointer (aref physical 0)))
        (rove:ok (stringp (aref logical 0))))))

(rove:deftest hash-distinct-retains-hidden-key-and-terminal-text-demand
    (let* ((table (make-pg-class
                   :oid 42 :columns (vector (make-pg-column :attnum 1 :name "id" :type :int4)
                                            (make-pg-column :attnum 2 :name "label" :type :text)
                                            (make-pg-column :attnum 3 :name "x" :type :xid)
                                            (make-pg-column :attnum 4 :name "unused" :type :bytea))))
           (relations (list (list :table table)))
           (scan '(:seq-scan 0 42))
           (targets '((:expr (:col 1 :type :int4) :type :int4)
                      (:expr (:col 2 :type :text) :type :text)))
           (projection (list :project targets scan))
           (order (list (cons '(:sort-output 1 :type :int4) nil)
                        (cons '(:col 3 :type :xid) nil)))
           (node (list :hash-distinct-on '(0 1) (list :sort order projection) 1)))
      (let ((demand (simple-select-toast-demand node relations)))
        (rove:ok (eq (car demand) table))
        (rove:ok (equal (sort (copy-list (cdr demand)) #'<) '(1 2 3))))
      (let ((demand (simple-select-wire-text-demand node relations)))
        (rove:ok (eq (car demand) scan))
        (rove:ok (equal (cdr demand) '(1))))))

(rove:deftest bound-point-lookup-skips-unrelated-toast
    (let* ((columns (vector (make-pg-column :attnum 1 :type :int4)
                            (make-pg-column :attnum 2 :type :text)
                            (make-pg-column :attnum 3 :type :int4)))
           (table (make-pg-class :oid 42 :columns columns))
           (index (make-pg-index :oid 99 :table-oid 42))
           (param '(:parameter 1 :type :int4))
           (qual (list :binop "=" '(:col 1 :type :int4) param :type :bool))
           (path (make-select-scan-path :kind :index-scan :index index :qual qual :parameter-expr param))
           (relations (list (list :table table :path path)))
           (targets '((:expr (:col 1 :type :int4)) (:expr (:col 3 :type :int4))))
           (pointer (make-heap-external-varlena :raw-size 5004 :external-info 5000
                                                :value-id 42 :relation-id 7 :id-width 4))
           (row (vector 3 pointer 9)))
      (dolist (scan (list (list :index-scan 0 42 99 qual nil param) '(:seq-scan 0 42)))
        (let* ((node (list :project targets (list :filter qual scan)))
               (*query-parameter-values* nil))
          (rove:ng (simple-select-toast-demand node relations))
          (let* ((*query-parameter-values* #(3))
                 (*select-toast-demand* (simple-select-toast-demand node relations)))
            (rove:ok (equal (sort (copy-list (cdr *select-toast-demand*)) #'<) '(1 3)))
            ;; Fetching the unused pointer would fail because no TOAST relation exists.
            (let ((tuple (make-htup :values (copy-seq row))))
              (materialize-select-tuple table tuple nil :demand *select-toast-demand*)
              (rove:ok (equalp (htup-values tuple) (vector 3 +null+ 9)))))))))

(rove:deftest test-simple-select-toast-demand
    (let* ((columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)
                            (make-pg-column :name "payload" :type :text :attnum 2)))
           (table (make-pg-class :oid 42 :columns columns))
           (relations (list (list :table table)))
           (scan '(:seq-scan 0 42))
           (targets (list (list :expr (list :col 1 :type :int4 :typmod -1))))
           (node (list :project targets scan))
           (demand (simple-select-toast-demand node relations))
           (pointer (make-heap-external-varlena :raw-size 5004 :external-info 5000
                                                :value-id 42 :relation-id 7 :id-width 4))
           (tuple (make-htup :values (vector 3 pointer))))
      (rove:ok (equal (cdr demand) '(1)))
      (rove:ng (scan-needs-varlena-attribute-p table demand))
      ;; A hidden ORDER BY key still requires the final attribute.
      (let* ((order '(((:col 2 :type :text))))
             (sorted (simple-select-toast-demand (list :sort order node) relations)))
        (rove:ok sorted)
        (rove:ok (scan-needs-varlena-attribute-p table sorted)))
      (let ((*select-toast-demand* demand))
        ;; No TOAST relation exists: this succeeds only if the unused pointer is skipped.
        (materialize-select-tuple table tuple nil :demand *select-toast-demand*)
        (rove:ok (equalp (htup-values tuple) (vector 3 +null+))))
      ;; An unrelated caller must fetch even while an outer scan has a demand hint.
      (rove:ok (handler-case
                   (let ((*select-toast-demand* demand))
                     (materialize-select-tuple table (make-htup :values (vector 3 pointer)) nil)
                     nil)
                 (pg-error () t)))
      (let* ((index (make-pg-index :oid 99 :table-oid 42))
             (path (make-select-scan-path :kind :index-scan :index index))
             (index-relations (list (list :table table :path path)))
             (qual '(:binop "=" (:col 1) (:const 3)))
             (index-scan (list :index-scan 0 42 99 qual #() nil))
             (index-node (list :project targets (list :filter qual index-scan))))
        (rove:ok (equal '(1) (cdr (simple-select-toast-demand index-node index-relations))))
        ;; The index qualification can require a slot absent from the filter and targets.
        (setf (fifth index-scan) '(:binop "=" (:col 2) (:const "x")))
        (let ((needed (cdr (simple-select-toast-demand index-node index-relations))))
          (rove:ok (and (member 1 needed) (member 2 needed))))
        (setf (fifth index-scan) '(:subplan opaque))
        (rove:ok (null (simple-select-toast-demand index-node index-relations)))
        (setf (fifth index-scan) qual
              (seventh index-scan) '(:outer-ref 1 (:col 1)))
        (rove:ok (null (simple-select-toast-demand index-node index-relations))))
      (let ((ordered (simple-select-toast-demand
                      (list :sort (list (cons '(:col 2) nil)) node) relations)))
        (rove:ok (and ordered (member 1 (cdr ordered)) (member 2 (cdr ordered)))))
      (rove:ok (equal '(1) (cdr (simple-select-toast-demand
                                 (list :top-n (list (cons '(:sort-output 1) nil)) 1 node)
                                 relations))))
      (rove:ok (null (simple-select-toast-demand
                      (list :sort (list (cons '(:sort-output 2) nil)) node) relations)))
      (rove:ok (null (simple-select-toast-demand
                      (list :sort (list (cons '(:subplan opaque) nil)) node) relations)))
      (rove:ok (null (simple-select-toast-demand (list :window nil node) relations)))
      (let ((filtered (simple-select-toast-demand
                       (list :project
                             (list (list :expr '(:binop "+" (:col 1) (:const 1))))
                             (list :filter '(:is-null (:col 2) nil) scan))
                       relations)))
        (rove:ok (and filtered (member 1 (cdr filtered)) (member 2 (cdr filtered)))))
      (rove:ok (equal '(1)
                      (cdr (simple-select-toast-demand
                            (list :project (list (list :expr '(:func "abs" ((:col 1)))))
                                  (list :filter '(:binop "=" (:col 1) (:const 3)) scan))
                            relations))))
      (rove:ok (null (simple-select-toast-demand
                      (list :project targets (list :filter '(:subplan opaque) scan)) relations)))
      (rove:ok (null (simple-select-toast-demand
                      (list :project (list (list :expr '(:func "f" ((:subplan opaque))))) scan)
                      relations)))
      (let ((selected (make-htup :values (vector 3 pointer))))
        (rove:ok (handler-case
                     (let ((*select-toast-demand* (cons table '(2))))
                       (materialize-select-tuple table selected nil :demand *select-toast-demand*) nil)
                   (pg-error () t))))))

(rove:deftest test-simple-select-toast-slice-plan
    (let* ((columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)
                            (make-pg-column :name "data" :type :bytea :attnum 2)
                            (make-pg-column :name "other" :type :bytea :attnum 3)))
           (table (make-pg-class :oid 42 :columns columns))
           (relations (list (list :table table)))
           (scan '(:seq-scan 0 42))
           (expr '(:func "substr" ((:col 2 :type :bytea) (:const 2 :type :int4)
                                   (:const 3 :type :int4)) :type :bytea))
           (target (list :expr expr))
           (filter (list :filter '(:binop "=" (:col 1) (:const 1)) scan))
           (node (list :project (list target) filter))
           (result (simple-select-toast-slice node relations)))
      (rove:ok (and (eq (first result) table) (eq (caar (cdr result)) expr) (= (cdar (cdr result)) 2)))
      (rove:ok (null (simple-select-toast-slice
                      (list :project (list target) (list :filter '(:is-null (:col 2) nil) scan))
                      relations)))
      (rove:ok (null (simple-select-toast-slice (list :sort nil node) relations)))
      (rove:ok (= 2 (length (cdr (simple-select-toast-slice
                                  (list :project (list target target) scan) relations)))))
      (rove:ok (null (simple-select-toast-slice
                      (list :project (list target (list :expr '(:col 2 :type :bytea))) scan) relations)))
      (rove:ok (simple-select-toast-slice
                (list :project (list target (list :expr '(:col 1 :type :int4))) scan) relations))
      (let* ((other-expr '(:func "substr" ((:col 3 :type :bytea) (:const 1 :type :int4))
                           :type :bytea))
             (mixed (simple-select-toast-slice
                     (list :project (list target (list :expr '(:col 2 :type :bytea))
                                          (list :expr other-expr)) scan)
                     relations)))
        (rove:ok (and mixed (= (length (cdr mixed)) 1)
                      (eq (caar (cdr mixed)) other-expr)
                      (= (cdar (cdr mixed)) 3))))
      (rove:ok (null (simple-select-toast-slice
                      (list :project (list (list :expr '(:func "substr" ((:col 2 :type :bytea)
                                                                         (:func "random" nil)) :type :bytea)))
                            scan)
                      relations)))
      ;; An expression evaluated against another row must never use the saved pointer.
      (let* ((saved-row (vector 1 +null+))
             (other-row (vector 1 (make-array 4 :element-type '(unsigned-byte 8)
                                                :initial-contents '(1 2 3 4))))
             (*toast-slice-current* (list (cons expr (list nil nil nil saved-row)))))
        (rove:ok (equalp (eval-expr expr other-row)
                         (make-array 3 :element-type '(unsigned-byte 8)
                                       :initial-contents '(2 3 4)))))))

(rove:deftest test-simple-select-toast-text-slice-plan
    (let* ((columns (vector (make-pg-column :name "v" :type :varchar :attnum 1)
                            (make-pg-column :name "t" :type :text :attnum 2)))
           (table (make-pg-class :oid 42 :columns columns))
           (relations (list (list :table table)))
           (scan '(:seq-scan 0 42))
           (varchar '(:func "substring" ((:cast (:col 1 :type :varchar) :type :text)
                                         (:const 2 :type :int4)) :type :text))
           (text '(:func "substr" ((:col 2 :type :text) (:const 1 :type :int4)
                                   (:const 3 :type :int4)) :type :text))
           (plan (simple-select-toast-slice
                  (list :project (list (list :expr varchar) (list :expr text)) scan) relations)))
      (rove:ok (and plan (equal (mapcar #'cdr (cdr plan)) '(1 2))))
      (rove:ok (null (simple-select-toast-slice
                      (list :project (list (list :expr varchar)
                                           (list :expr '(:col 1 :type :varchar))) scan)
                      relations)))
      (rove:ok (null (simple-select-toast-slice
                      (list :project (list (list :expr
                                                 '(:func "substr" ((:col 2 :type :text)
                                                                   (:col 1 :type :int4)) :type :text))) scan)
                      relations)))))

(rove:deftest test-simple-select-toast-length-plan
    (let* ((columns (vector (make-pg-column :name "t" :type :text :attnum 1)
                            (make-pg-column :name "v" :type :varchar :attnum 2)
                            (make-pg-column :name "b" :type :bytea :attnum 3)))
           (table (make-pg-class :oid 42 :columns columns))
           (relations (list (list :table table)))
           (scan '(:seq-scan 0 42))
           (text '(:func "length" ((:col 1 :type :text)) :type :int4))
           (varchar '(:func "octet_length" ((:col 2 :type :varchar)) :type :int4))
           (bytea '(:func "length" ((:col 3 :type :bytea)) :type :int4))
           (targets (mapcar (lambda (expr) (list :expr expr)) (list text varchar bytea)))
           (plan (simple-select-toast-slice (list :project targets scan) relations)))
      (rove:ok (and plan (equal (mapcar #'cdr (cdr plan)) '(1 2 3))))
      (let ((fallback (simple-select-toast-slice
                       (list :project (append targets (list (list :expr '(:col 1 :type :text)))) scan)
                       relations)))
        (rove:ok (and fallback (equal (mapcar #'cdr (cdr fallback)) '(2 3)))))
      ;; A saved pointer never replaces a value from a different row.
      (let* ((saved (vector +null+ +null+ +null+))
             (other (vector "é🙂" "abc" (make-array 3 :element-type '(unsigned-byte 8))))
             (*toast-slice-current* (list (cons text (list nil nil nil saved)))))
        (rove:ok (= 2 (eval-expr text other))))))

(rove:deftest relation-size-estimates-belong-to-one-plan
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)))
           (table (make-pg-class :oid 41 :name "tbl" :relfilenode 42 :columns columns :indexes '(51)))
           (index (make-pg-index :oid 51 :name "idx" :table-oid 41 :relfilenode 52
                                 :columns '(1) :valid-p t))
           (original (symbol-function 'buf-nblocks))
           (pages 0) (reads nil))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "tbl" (database-tables database)) table
            (gethash "idx" (database-indexes database)) index)
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-nblocks)
                   (lambda (node &optional (fork :main))
                     (push (list node fork) reads)
                     (ecase node (42 pages) (52 2))))
             (dolist (size '(0 400))
               (setf pages size reads nil)
               (plan-prepared-select
                (prepare-select (first (parse-statements
                                        "SELECT id FROM tbl WHERE id >= 3 ORDER BY id LIMIT 10"))))
               (rove:ok (equal (sort reads #'< :key #'first) '((42 :main) (52 :main))))
               (incf pages)
               (rove:ok (= (table-row-estimate table) (* 100 pages)))))
        (setf (symbol-function 'buf-nblocks) original))))

(rove:deftest invalid-index-is-rejected-at-scan-admission
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (table (make-pg-class :oid 41 :name "tbl" :indexes (list 51)))
           (index (make-pg-index :oid 51 :name "idx" :table-oid 41 :valid-p t))
           (path (make-select-scan-path :kind :index-scan :index index))
           (spec (list :table table :columns (pg-class-columns table) :path path)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "tbl" (database-tables database)) table
            (gethash "idx" (database-indexes database)) index)
      (revalidate-select-relations (list spec))
      (rove:ok (eq path (getf spec :path)) "a valid index can be scanned")
      (setf (pg-class-indexes table) nil)
      (rove:ok (not (revalidate-select-relation spec nil nil)) "the table must still own the index")
      (setf (pg-class-indexes table) '(51)
            (gethash "idx" (database-indexes database)) (copy-pg-index index))
      (rove:ok (not (revalidate-select-relation spec nil nil)) "a replacement descriptor invalidates reuse")
      (setf (gethash "idx" (database-indexes database)) index
            (pg-index-valid-p index) nil)
      (rove:ok (not (revalidate-select-relation spec nil nil)))
      (rove:ok (eq path (getf spec :path)) "a stale shared path remains intact for older portals")
      (revalidate-select-relations (list spec))
      (rove:ok (eq :seq-scan (select-scan-path-kind (getf spec :path)))
               "a planned index scan falls back if invalidated before admission")))

(rove:deftest insert-uses-one-index-set-for-locks-checks-and-insertion
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres" :xid 43))
           (*relation-writers* (make-hash-table :test #'eql))
           (*btree-relation-locks* (make-hash-table :test #'eql))
           (*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (database (make-database :name "postgres" :oid 1))
           (columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)))
           (table (make-pg-class :oid 41 :name "tbl" :relfilenode 41
                                 :columns columns :indexes (list 51)))
           (old-index (make-pg-index :oid 51 :name "first" :relfilenode 51
                                     :columns (list 1) :unique-p t :valid-p t))
           (new-index (make-pg-index :oid 52 :name "later" :relfilenode 52
                                     :columns (list 1) :unique-p t :valid-p t))
           (search (symbol-function 'call-with-btree-equal-tid-probe-unlocked))
           (insert (symbol-function 'btree-insert-unlocked))
           (heap-insert (symbol-function 'heapam-insert))
           (searched nil)
           (written nil))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "tbl" (database-tables database)) table
            (gethash "first" (database-indexes database)) old-index)
      (unwind-protect
           (progn
             (setf (symbol-function 'call-with-btree-equal-tid-probe-unlocked)
                   (lambda (node function)
                     (rove:ok (eq (btree-relation-lock-state-writer-owner
                                   (gethash node *btree-relation-locks*))
                                  sb-thread:*current-thread*))
                     (rove:ok (= (hash-table-count *btree-relation-locks*) 1))
                     (push node searched)
                     (funcall function
                              (lambda (key callback)
                                (declare (ignore key callback))
                                (values nil 2))))
                   (symbol-function 'btree-insert-unlocked)
                   (lambda (node key block offset &optional checked-leaf)
                     (declare (ignore key block offset))
                     (rove:ok (eq (btree-relation-lock-state-writer-owner
                                   (gethash node *btree-relation-locks*))
                                  sb-thread:*current-thread*))
                     (rove:ok (= (hash-table-count *btree-relation-locks*) 1))
                     (push (cons node checked-leaf) written))
                   (symbol-function 'heapam-insert)
                   (lambda (&rest args)
                     (declare (ignore args))
                     (values 0 1)))
             (insert-tuple-with-unique
              table #(7) :resolve-arbiters #'identity :before-check
              (lambda (indexes expression-keys resolved)
                (declare (ignore expression-keys))
                (rove:ok (eq indexes resolved))
                (rove:ok (equal indexes (list old-index)))
                ;; Model a catalog publication after the write captured its locks.
                (setf (gethash "later" (database-indexes database)) new-index
                      (pg-class-indexes table) (list 51 52))
                (values nil nil)))
             (rove:ok (equal '((51 . 2)) written))
             (rove:ok (equal searched (mapcar #'car written))
                      "unique probes and inserts use the same admitted indexes"))
        (setf (symbol-function 'call-with-btree-equal-tid-probe-unlocked) search
              (symbol-function 'btree-insert-unlocked) insert
              (symbol-function 'heapam-insert) heap-insert))))

(rove:deftest on-conflict-inference-needs-a-valid-index
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)))
           (table (make-pg-class :oid 41 :name "tbl" :columns columns
                                 :indexes (list 51)))
           (building (index-from-sexp
                      '(:oid 51 :table-oid 41 :columns (1) :unique t :valid nil
                        :ready t :live t :logical-visible nil)))
           (valid (index-from-sexp
                   '(:oid 52 :table-oid 41 :columns (1) :unique t :valid t)))
           (unready (index-from-sexp
                     '(:oid 53 :table-oid 41 :columns (1) :unique t
                       :ready nil :valid nil)))
           (raw (getf (first (parse-statements
                              "INSERT INTO tbl VALUES (1) ON CONFLICT (id) DO NOTHING"))
                      :on-conflict)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "building" (database-indexes database)) building
            (gethash "valid" (database-indexes database)) valid
            (gethash "unready" (database-indexes database)) unready)
      (rove:ok (signals-sqlstate-p "42P10" (prepare-on-conflict table raw nil))
               "a ready-invalid index alone cannot support inference")
      (setf (pg-class-indexes table) (list 51 52 53))
      (let ((prepared (prepare-on-conflict table raw nil)))
        (rove:ok (equal '(51 52) (getf prepared :arbiters))
                 "include a matching ready-invalid index when a matching valid index exists")
        (setf (pg-class-indexes table) (list 51 53))
        (rove:ok (signals-sqlstate-p "42P10" (refresh-on-conflict-arbiters table prepared))
                 "revalidation also requires a valid index"))))

(rove:deftest test-simple-update-toast-demand
    (let* ((columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)
                            (make-pg-column :name "counter" :type :int4 :attnum 2)
                            (make-pg-column :name "payload" :type :text :attnum 3 :notnull t)))
           (table (make-pg-class :name "t" :oid 42 :columns columns))
           (prepared (list :sets (list (cons (aref columns 1)
                                             '(:assignment (:binop "+" (:col 2 :type :int4)
                                                            (:const 1 :type :int4)) :type :int4)))
                           :where '(:binop "=" (:col 1 :type :int4) (:const 1 :type :int4))))
           (*logical-capture-xid-modes* (make-hash-table :test #'eql))
           (*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (old-identity (symbol-function 'logical-capture-key-attnums)))
      (unwind-protect
           (progn
             (setf (gethash 43 *logical-capture-xid-modes*) :skip-written
                   (gethash "postgres" (catalog-databases *catalog*)) database)
             (let ((demand (simple-update-toast-demand prepared table 43)))
               (rove:ok (and (eq (car demand) table) (member 1 (cdr demand))
                             (member 2 (cdr demand)) (not (member 3 (cdr demand))))))
             (setf (getf prepared :where)
                   '(:binop "=" (:col 3 :type :text) (:const "x" :type :text)))
             (let ((demand (simple-update-toast-demand prepared table 43)))
               (rove:ok (and demand (member 3 (cdr demand)))))
             (setf (getf prepared :where) '(:binop "=" (:col 1 :type :int4) (:const 1 :type :int4)))
             (let ((key (make-index-object 51 "key" table '(3)))
                   (cover (make-index-object 52 "cover" table '(1) :include-columns '(3))))
               (setf (gethash "key" (database-indexes database)) key
                     (gethash "cover" (database-indexes database)) cover
                     (pg-index-ready-p cover) nil
                     (pg-class-indexes table) '(51))
               (rove:ok (null (simple-update-toast-demand prepared table 43)))
               (setf (pg-class-indexes table) '(52))
               (rove:ok (null (simple-update-toast-demand prepared table 43))
                        "a live unready build can become ready before insertion")
               (setf (pg-index-live-p cover) nil)
               (let ((demand (simple-update-toast-demand prepared table 43)))
                 (rove:ok (and demand (not (member 3 (cdr demand))))))
               (setf (pg-class-indexes table) nil))
             (setf (pg-class-checks table) (list t))
             (rove:ok (null (simple-update-toast-demand prepared table 43)))
             (setf (pg-class-checks table)
                   (list (list :name "positive" :expression '(:binop ">" (:col 2 :type :int4) (:const 0 :type :int4)))))
             (let ((demand (simple-update-toast-demand prepared table 43)))
               (rove:ok (and demand (not (member 3 (cdr demand))))))
             (setf (pg-class-checks table)
                   (list (list :name "payload" :expression '(:is-null (:col 3 :type :text)))))
             (rove:ok (null (simple-update-toast-demand prepared table 43)))
             (setf (pg-class-checks table) nil
                   (getf prepared :returning) (list (list :expr '(:col 5 :type :int4))))
             (let ((demand (simple-update-toast-demand prepared table 43)))
               (rove:ok (and demand (not (member 3 (cdr demand))))))
             (setf (getf prepared :returning) (list (list :expr '(:col 9 :type :text))))
             (rove:ok (null (simple-update-toast-demand prepared table 43)))
             (setf (getf prepared :returning) (list (list :expr '(:col 10 :type :text))))
             (rove:ok (null (simple-update-toast-demand prepared table 43)))
             (setf (getf prepared :returning) (list (list :expr '(:func "length" ((:col 3 :type :text))))))
             (rove:ok (null (simple-update-toast-demand prepared table 43)))
             (setf (getf prepared :returning) (list t))
             (rove:ok (null (simple-update-toast-demand prepared table 43)))
             (setf (getf prepared :returning) nil
                   (gethash 43 *logical-capture-xid-modes*) :capture-written)
             (setf (symbol-function 'logical-capture-key-attnums)
                   (lambda (table) (declare (ignore table)) nil))
             (rove:ok (null (simple-update-toast-demand prepared table 43)))
             (setf (symbol-function 'logical-capture-key-attnums)
                   (lambda (table) (declare (ignore table)) '(1)))
             (let ((demand (simple-update-toast-demand prepared table 43)))
               (rove:ok (and demand (member 1 (cdr demand))
                             (not (member 3 (cdr demand)))))))
        (setf (symbol-function 'logical-capture-key-attnums) old-identity))))

(rove:deftest test-varlena-array-index-keys
    (flet ((array (type elements dimensions bounds)
             (make-sql-array :element-type-id type :elements elements :dimensions dimensions :lower-bounds bounds)))
      (let* ((a (array :jsonb (vector (sql-jsonb-input "1.0") +null+) '(2) '(1)))
             (b (array :jsonb (vector (sql-jsonb-input "1.00") +null+) '(2) '(1)))
             (different-bounds (array :jsonb (sql-array-elements a) '(2) '(0))))
        (rove:ok (zerop (compare-3way a b)))
        (rove:ok (equalp (encode-index-key (list a) '(:jsonb-array))
                         (encode-index-key (list b) '(:jsonb-array))))
        (rove:ok (not (equalp (encode-index-key (list a) '(:jsonb-array))
                              (encode-index-key (list different-bounds) '(:jsonb-array))))))
      (let* ((low (array :bytea (vector (make-array 1 :element-type '(unsigned-byte 8) :initial-contents '(0)))
                         '(1) '(1)))
             (high (array :bytea (vector (make-array 1 :element-type '(unsigned-byte 8) :initial-contents '(1)))
                          '(1) '(1))))
        (rove:ok (minusp (compare-3way low high)))
        (rove:ok (minusp (compare-integer-vectors (encode-index-key (list low) '(:bytea-array))
                                                  (encode-index-key (list high) '(:bytea-array))))))
      (dolist (type '(:bytea-array :jsonb-array :inet-array :pg-lsn-array :xid8-array :oid8-array))
        (let* ((element (sql-array-element-type type))
               (item (ecase element
                       (:bytea (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(0 1)))
                       (:jsonb (sql-jsonb-input "{\"a\":[1,2]}"))
                       (:inet (sql-cast-value "2001:db8::1/63" :text :inet -1))
                       ((:pg-lsn :xid8 :oid8) #x8000000000000000)))
               (items (list (array element #() nil nil)
                            (array element (vector item) '(1) '(1))
                            (array element (vector item +null+) '(2) '(1))
                            (array element (vector item +null+) '(1 2) '(1 1))
                            (array element (vector item +null+) '(2) '(0)))))
          (dolist (item items)
            (rove:ok (equalp (encode-index-key (list 42 item -1) (list :int4 type :int4))
                             (concatenate '(vector (unsigned-byte 8))
                                          (encode-index-key '(42) '(:int4))
                                          (encode-index-key (list item) (list type))
                                          (encode-index-key '(-1) '(:int4))))))
          (dolist (left items)
            (dolist (right items)
              (rove:ok (= (signum (compare-3way left right))
                          (signum (compare-integer-vectors
                                   (encode-index-key (list left) (list type))
                                   (encode-index-key (list right) (list type))))))))))))

(rove:deftest test-varlena-array-output-size-preflight
    (let* ((*sql-array-output-max-bytes* 64)
           (array (make-sql-array :element-type-id :jsonb
                                  :elements (vector (sql-jsonb-input "1e1000"))
                                  :dimensions '(1) :lower-bounds '(1)))
           (old (symbol-function 'sql-jsonb-output))
           (rendered nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'sql-jsonb-output)
                   (lambda (&rest args) (declare (ignore args))
                     (setf rendered t) (error "unexpected full rendering")))
             (rove:ok (signals-sqlstate-p "54000" (sql-array-output array)))
             (rove:ok (not rendered)))
        (setf (symbol-function 'sql-jsonb-output) old))))

(rove:deftest test-varlena-array-output-interrupts
    (let* ((array (make-sql-array :element-type-id :json :elements (make-array 5000 :initial-element +null+)
                                  :dimensions '(5000) :lower-bounds '(1)))
           (old (symbol-function 'check-for-interrupts))
           (polls 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'check-for-interrupts)
                   (lambda () (when (= (incf polls) 2) (error "injected cancellation"))))
             (rove:ok (handler-case (progn (sql-array-output array) nil)
                        (error (condition) (search "injected cancellation" (princ-to-string condition))))))
        (setf (symbol-function 'check-for-interrupts) old))))

(rove:deftest test-varlena-array-analysis-budget-and-equality
    (let* ((large (make-array 10000 :element-type '(unsigned-byte 8) :initial-element 42))
           (bytes-array (make-sql-array :element-type-id :bytea :elements (vector large)
                                        :dimensions '(1) :lower-bounds '(1)))
           (a (make-sql-array :element-type-id :jsonb :elements (vector (sql-jsonb-input "1.0"))
                              :dimensions '(1) :lower-bounds '(1)))
           (b (make-sql-array :element-type-id :jsonb :elements (vector (sql-jsonb-input "1.00"))
                              :dimensions '(1) :lower-bounds '(1))))
      (rove:ok (>= (analyze-value-memory-estimate bytes-array) 10000))
      (rove:ok (analyze-statistics-value-equal-p a b))
      (rove:ok (= (analyze-statistics-value-hash a) (analyze-statistics-value-hash b)))
      (let* ((sample (vector (vector a) (vector b)))
             (stats (analyze-column-statistics sample 0 2)))
        (rove:ok (= 1 (pg-column-statistics-distinct-count stats)))
        (rove:ok (= 1 (length (pg-column-statistics-most-common-values stats)))))))

(rove:deftest test-varlena-array-storage-codec
    (dolist (case (list (list :bytea (vector (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(0 128 255))
                                             +null+ (make-array 0 :element-type '(unsigned-byte 8))))
                        (list :json (vector "{ \"a\": 1 }" +null+ "null"))
                        (list :jsonb (vector (sql-jsonb-input "{\"b\":1,\"a\":2}") +null+ (sql-jsonb-input "null")))))
      (let* ((type (first case))
             (items (second case))
             (array (make-sql-array :element-type-id type :elements items :dimensions '(1 3) :lower-bounds '(-2 5)))
             (encoded (sql-varlena-array-encode array type))
             (decoded (sql-varlena-array-decode encoded type)))
        (rove:ok (equal '(1 3) (sql-array-dimensions decoded)))
        (rove:ok (equal '(-2 5) (sql-array-lower-bounds decoded)))
        (rove:ok (eq +null+ (aref (sql-array-elements decoded) 1)))
        (loop for original across items for actual across (sql-array-elements decoded)
              unless (eq original +null+) do
                (rove:ok (if (eq type :jsonb)
                             (string= (sql-jsonb-output original) (sql-jsonb-output actual))
                             (equalp original actual))))
        (let ((bad (copy-seq encoded)))
          (page-set-u32 bad 8 0)
          (rove:ok (signals-sqlstate-p "XX001" (sql-varlena-array-decode bad type))))
        (rove:ok (signals-sqlstate-p "XX001" (sql-varlena-array-decode (subseq encoded 0 (1- (length encoded))) type)))))
  (let* ((empty (make-sql-array :element-type-id :bytea :elements #() :dimensions nil :lower-bounds nil))
         (encoded (sql-varlena-array-encode empty :bytea)))
    (rove:ok (= (length encoded) 12))
    (rove:ok (equalp #() (sql-array-elements (sql-varlena-array-decode encoded :bytea))))))

(rove:deftest test-empty-heap-array-has-no-data-offset
    (let* ((empty (sql-array-input "{}" :varbit))
           (payload (sql-varlena-array-encode empty :varbit)))
      (rove:ok (equalp #() (sql-array-elements (sql-varlena-array-decode payload :varbit))))
      (page-set-u32 payload 4 16)
      (rove:ok (signals-sqlstate-p "XX001" (sql-varlena-array-decode payload :varbit)))))

(rove:deftest test-stored-common-array-codecs
    (dolist (case '((:bool "[0:1][-1:0]={{f,NULL},{t,f}}")
                    (:int2 "{-32768,NULL,32767}")
                    (:int4 "{-2147483648,NULL,2147483647}")
                    (:int8 "{-9223372036854775808,NULL,9223372036854775807}")
                    (:text "{abc,NULL,\"NULL\"}")
                    (:varchar "{abc,NULL}")
                    (:name "{é,NULL,\"\"}")
                    (:uuid "{00000000-0000-0000-0000-0000000000ff,NULL}")))
      (destructuring-bind (element text) case
        (let* ((type (sql-array-type element))
               (array (sql-array-input text element))
               (payload (sql-varlena-array-encode array element))
               (decoded (sql-varlena-array-decode payload element))
               (buffer (make-array 0 :element-type '(unsigned-byte 8)
                                     :adjustable t :fill-pointer 0)))
          (rove:ok (string= text (sql-array-output decoded)))
          (rove:ok (zerop (compare-3way array decoded)))
          (rove:ok (equal (sql-group-value-key array type) (sql-group-value-key decoded type)))
          (rove:ok (string= "{}" (sql-array-output
                                  (sql-varlena-array-decode
                                   (sql-varlena-array-encode (sql-array-input "{}" element) element)
                                   element))))
          (logical-write-value buffer type array)
          (rove:ok (string= text (sql-array-output
                                  (logical-read-value (make-logical-cursor :bytes buffer) type))))))))

(cl-spec:defproperty inline-array-qualification-agrees-with-decoding
    ((size (range integer 0 20)) (seed (range integer 0 99)) (padding (range integer 0 7)))
  (:about make-array-span-test)
  (:trials (:normal 200))
  (loop for element in '(:int2 :int4 :int8 :uuid)
        always
        (flet ((sample (n)
                 (cond ((zerop (mod n 5)) +null+)
                       ((eq element :uuid)
                        (sql-uuid-input (format nil "abcdabcd-1234-5678-0000-~12,'0x" (mod n 7))))
                       ((eq element :int8)
                        ;; Exercise both signs and collisions in either 32-bit half.
                        (+ (ash (if (evenp n) -1 1) 62) (- (mod n 7) 3)))
                       (t (- (mod n 7) 4)))))
          (let* ((values (map 'vector #'sample (loop for i below size collect (+ seed i))))
                 (array (make-sql-array :element-type-id element :elements values
                                        :dimensions (when (plusp size) (list size))
                                        :lower-bounds (when (plusp size) '(-2))))
                 (payload (sql-varlena-array-encode array element))
                 (end (+ padding (length payload)))
                 (page (make-array (+ end 3) :element-type '(unsigned-byte 8) :initial-element 255)))
            (replace page payload :start1 padding)
            (loop for n below 5
                  for probes = (make-sql-array
                                :element-type-id element
                                :elements (coerce (loop for i below n collect (sample (+ seed (if (= n 4) 7 0) (* 3 i)))) 'vector)
                                :dimensions (when (plusp n) (list n))
                                :lower-bounds (when (plusp n) '(1)))
                  always (loop for overlap in '(nil t)
                               always (eq (sql-array-predicate (if overlap "&&" "@>") array probes)
                                          (funcall (make-array-span-test probes overlap) page padding end))))))))

(rove:deftest test-inline-array-qualification
    (unit-check-property 'inline-array-qualification-agrees-with-decoding :seed 76 :expected-trials 200))

(cl-spec:defproperty array-filtered-integer-matches-deformation
    ((size (range integer 1 128)) (key (range integer -50000 50000)))
  (:about make-aggregate-value-reader)
  (:trials (:normal 200))
  (let* ((columns (map 'vector (lambda (type) (make-pg-column :type type))
                       '(:int2 :int2-array :int4 :int8)))
         (array (make-sql-array :element-type-id :int2 :dimensions (list size)
                                :lower-bounds '(1) :elements (make-array size :initial-element 7)))
         (tuple (form-heap-tuple (vector 42 array -1 key) columns +frozen-xid+ 0 0 0 1))
         (qual (list :binop "@>" '(:col 2 :type :int2-array)
                     (list :const (sql-array-input "{7}" :int2) :type :int2-array))))
    (multiple-value-bind (reader fallback)
        (make-aggregate-value-reader (make-pg-class :columns columns) 3 qual nil)
      (multiple-value-bind (value handled)
          (funcall reader tuple 0 (length tuple) (page-u16 tuple +heap-tuple-infomask-off+))
        (and handled (= key value (funcall fallback tuple 0 (length tuple))))))))

(rove:deftest test-array-filtered-integer
    (unit-check-property 'array-filtered-integer-matches-deformation :seed 77 :expected-trials 200))

(rove:deftest test-stored-name-array-padding
    (let* ((array (sql-array-input "{é,NULL,\"\"}" :name))
           (payload (sql-varlena-array-encode array :name))
           (first (- (page-u32 payload 4) 4))
           (width (sql-expression-type-length :name)))
      (rove:ok (= (length payload) (+ first (* 2 width))))
      (rove:ok (equalp (string->bytes "é") (subseq payload first (+ first 2))))
      (rove:ok (every #'zerop (subseq payload (+ first 2))))
      (fill payload 65 :start first :end (+ first width))
      (rove:ok (signals-sqlstate-p "XX001" (sql-varlena-array-decode payload :name)))))

(rove:deftest test-int8-array-heap-alignment
    (let* ((columns (vector (make-pg-column :type :int4)
                            (make-pg-column :type :int8-array)))
           (array (make-sql-array :element-type-id :int8
                                  :elements (make-array 14 :initial-element 1)
                                  :dimensions '(14) :lower-bounds '(1)))
           (row (vector 1 array))
           (tuple (form-heap-tuple row columns 1 0 0 0 1)))
      (rove:ok (zerop (page-u32 tuple 28)) "padding before the double-aligned payload")
      (rove:ok (= (ash 136 2) (page-u32 tuple 32)) "four-byte ArrayType header")
      (rove:ok (zerop (compare-3way array (aref (deform-heap-tuple tuple columns) 1))))))

(rove:deftest test-varlena-array-c-arraytype-fixtures
    ;; PostgreSQL 20devel on little-endian x86-64 (MAXALIGN 8): a C helper
    ;; copies VARSIZE(PG_GETARG_ARRAYTYPE_P(0)) minus the outer four-byte
    ;; header. Inputs match the element values, dimensions and bounds below.
    ;; These physical bytes are not the array_send format.
    (flet ((octets (hex) (sql-bytea-input (concatenate 'string "\\x" hex))))
      (dolist (fixture
               (list
                (list :bytea '(3) '(1)
                      (vector (octets "00ff") +null+ (octets "01"))
                      "010000002000000011000000030000000100000005000000000000001800000000ff00001400000001000000")
                (list :json '(2) '(0) (vector " {\"a\":1} " +null+)
                      "0100000020000000720000000200000000000000010000000000000034000000207b2261223a317d20000000")
                (list :jsonb '(2) '(1) (vector (sql-jsonb-input "{\"a\":1}") +null+)
                      "0100000020000000da0e0000020000000100000001000000000000007000000001000020010000800b000010610000002000000000800100")
                (list :bytea nil nil #() "000000000000000011000000")
                (list :bytea '(3 3) '(1 1)
                      (vector (octets "01") +null+ (octets "0203")
                              (octets "04") (octets "05") +null+
                              (octets "06") +null+ (octets "07"))
                      "020000002800000011000000030000000300000001000000010000005d01000000000000140000000100000018000000020300001400000004000000140000000500000014000000060000001400000007000000")))
        (destructuring-bind (type dimensions bounds elements hex) fixture
          (let* ((array (make-sql-array :element-type-id type :elements elements
                                        :dimensions dimensions :lower-bounds bounds))
                 (expected (octets hex))
                 (decoded (sql-varlena-array-decode expected type)))
            (rove:ok (equalp expected (sql-varlena-array-encode array type)))
            (rove:ok (equalp expected (sql-varlena-array-encode decoded type))))))))

(rove:deftest test-varlena-array-catalog-expression-roundtrip
    (dolist (case (list (list :bytea (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(0 255)))
                        (list :json "{ \"a\": 1 }")
                        (list :jsonb (sql-jsonb-input "{\"a\":1}"))))
      (let* ((type (first case))
             (array (make-sql-array :element-type-id type :elements (vector (second case) +null+)
                                    :dimensions '(2) :lower-bounds '(-2)))
             (roundtrip (catalog-expression-from-sexp (catalog-expression-to-sexp array))))
        (rove:ok (equalp (sql-varlena-array-encode array type)
                         (sql-varlena-array-encode roundtrip type))))))

(rove:deftest test-oidvector-catalog-expression-ordering
    (let* ((constant (list :const (make-sql-oidvector #(90)) :type :oidvector :typmod -1))
           (encoded (catalog-expression-to-sexp constant))
           (roundtrip (second (catalog-expression-from-sexp encoded)))
           (array (catalog-expression-from-sexp '(:pg-catalog-array :oid (1) (0) (90))))
           (longer (make-sql-oidvector #(1 2))))
      (rove:ok (sixth (second encoded)))
      (rove:ok (sql-oidvector-p roundtrip))
      (rove:ok (minusp (compare-3way roundtrip longer)))
      (rove:ok (not (sql-oidvector-p array)))
      (rove:ok (plusp (compare-3way array (sql-cast-value longer :oidvector :oid-array -1))))))

(rove:deftest test-sort-value-copy-detaches-packed-vectors
    (let* ((bytes (make-array 5 :element-type '(unsigned-byte 8)
                                :initial-contents '(9 1 2 3 8)))
           (span (make-array 4 :element-type '(unsigned-byte 8)
                               :displaced-to bytes :displaced-index-offset 1 :fill-pointer 3))
           (bits (copy-seq #*0101))
           (copy (copy-query-datum (vector span bits))))
      (setf (aref bytes 1) 7 (aref bits 1) 0)
      (rove:ok (typep (aref copy 0) '(vector (unsigned-byte 8))))
      (rove:ok (equalp (aref copy 0) #(1 2 3)))
      (rove:ok (equal (aref copy 1) #*0101))))

(rove:deftest test-oidvector-query-replay-ordering
    (let* ((original (make-sql-oidvector #(90)))
           (longer (make-sql-oidvector #(1 2)))
           (copied (copy-query-datum original))
           (encoded (with-output-to-string (stream) (query-spill-write-value stream original)))
           (decoded (let ((*read-eval* nil))
                      (query-spill-decode (read-from-string encoded)))))
      (rove:ok (sql-oidvector-p copied))
      (rove:ok (sql-oidvector-p decoded))
      (rove:ok (not (eq (sql-array-elements original) (sql-array-elements copied))))
      (rove:ok (minusp (compare-3way copied longer)))
      (rove:ok (minusp (compare-3way decoded longer)))))

(rove:deftest test-varlena-array-storage-boundaries
    ;; C's ArrayType for a one-element bytea[]: header, dimensions and
    ;; lower bounds, followed by an aligned four-byte element header.
    (let* ((array (make-sql-array :element-type-id :bytea
                                  :elements (vector (make-array 1 :element-type '(unsigned-byte 8)
                                                                  :initial-contents '(255)))
                                  :dimensions '(1) :lower-bounds '(1)))
           (encoded (sql-varlena-array-encode array :bytea)))
      (rove:ok (equalp encoded #(1 0 0 0 0 0 0 0 17 0 0 0 1 0 0 0 1 0 0 0
                                 20 0 0 0 255 0 0 0))))
  (let* ((items (make-array 9 :initial-element +null+))
         (array (make-sql-array :element-type-id :bytea :elements items
                                :dimensions '(9) :lower-bounds '(1))))
    (setf (aref items 0) (make-array 0 :element-type '(unsigned-byte 8))
          (aref items 8) (make-array 0 :element-type '(unsigned-byte 8)))
    (let ((encoded (sql-varlena-array-encode array :bytea)))
      (rove:ok (= 32 (page-u32 encoded 4)))
      (rove:ok (= 1 (aref encoded 20)))
      (rove:ok (= 1 (aref encoded 21)))
      (rove:ok (= 9 (length (sql-array-elements (sql-varlena-array-decode encoded :bytea)))))))
  (let ((bad (make-array 20 :element-type '(unsigned-byte 8) :initial-element 0)))
    (page-set-u32 bad 0 1) (page-set-u32 bad 8 17)
    (page-set-u32 bad 12 100000000) (page-set-u32 bad 16 1)
    (let ((before (sb-ext:get-bytes-consed)))
      (rove:ok (signals-sqlstate-p "XX001" (sql-varlena-array-decode bad :bytea)))
      (rove:ok (< (- (sb-ext:get-bytes-consed) before) (* 16 1024 1024)))))
  (let* ((count (1+ +max-varlena-array-elements+))
         (start (maxalign (+ 24 (ceiling count 8))))
         (bad (make-array (- start 4) :element-type '(unsigned-byte 8) :initial-element 0)))
    (page-set-u32 bad 0 1) (page-set-u32 bad 4 start) (page-set-u32 bad 8 17)
    (page-set-u32 bad 12 count) (page-set-u32 bad 16 1)
    (let ((before (sb-ext:get-bytes-consed)))
      (rove:ok (signals-sqlstate-p "54000" (sql-varlena-array-decode bad :bytea)))
      (rove:ok (< (- (sb-ext:get-bytes-consed) before) (* 16 1024 1024)))))
  (let* ((array (make-sql-array :element-type-id :json :elements (vector "{}")
                                :dimensions '(1) :lower-bounds '(1)))
         (encoded (sql-varlena-array-encode array :json)))
    (dolist (octet '(255 120))
      (let ((bad (copy-seq encoded)))
        (setf (aref bad 24) octet)
        (rove:ok (signals-sqlstate-p "XX001" (sql-varlena-array-decode bad :json)))))))

(rove:deftest test-varlena-array-codec-interrupts
    (let* ((items (make-array 5000 :initial-element +null+))
           (array (make-sql-array :element-type-id :bytea :elements items
                                  :dimensions '(5000) :lower-bounds '(1)))
           (encoded (sql-varlena-array-encode array :bytea))
           (old (symbol-function 'check-for-interrupts))
           (polls 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'check-for-interrupts)
                   (lambda () (when (= (incf polls) 3) (error "injected cancellation"))))
             (dolist (operation (list (lambda () (sql-varlena-array-encode array :bytea))
                                      (lambda () (sql-varlena-array-decode encoded :bytea))))
               (setf polls 0)
               (rove:ok (handler-case (progn (funcall operation) nil)
                          (error (condition) (search "injected cancellation" (princ-to-string condition)))))))
        (setf (symbol-function 'check-for-interrupts) old))))

(rove:deftest test-varlena-arrays-in-heap-tuples
    (let* ((types '(:bytea-array :json-array :jsonb-array))
           (elements '(:bytea :json :jsonb))
           (columns (coerce (loop for type in types for i from 1
                                  collect (make-pg-column :name (format nil "c~d" i) :type type
                                                          :typmod -1 :attnum i)) 'vector))
           (values (vector (make-sql-array :element-type-id :bytea :elements (vector (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(0 128 255)))
                                           :dimensions '(1) :lower-bounds '(1))
                           (make-sql-array :element-type-id :json :elements (vector "{ \"a\": 1 }")
                                           :dimensions '(1) :lower-bounds '(1))
                           (make-sql-array :element-type-id :jsonb :elements (vector (sql-jsonb-input "{\"b\":2}"))
                                           :dimensions '(1) :lower-bounds '(1))))
           (tuple (form-heap-tuple values columns 42 0 1 0 0)))
      (multiple-value-bind (decoded) (deform-heap-tuple tuple columns)
        (loop for expected across values for actual across decoded for element in elements
              do (rove:ok (eq element (sql-array-element-type-id actual)))
                 (rove:ok (equalp (sql-varlena-array-encode expected element)
                                  (sql-varlena-array-encode actual element)))))
      (rove:ok (toast-table-needed-p columns))
      (multiple-value-bind (physical indexes)
          (toast-plan-tuple values columns :external-p t)
        (declare (ignore physical))
        (rove:ok (null indexes))))
  (let* ((bytes (make-array 10000 :element-type '(unsigned-byte 8)))
         (array (make-sql-array :element-type-id :bytea :elements (vector bytes)
                                :dimensions '(1) :lower-bounds '(1)))
         (columns (vector (make-pg-column :name "payload" :type :bytea-array :typmod -1 :attnum 1)))
         (state 12345))
    (dotimes (i (length bytes))
      (setf state (logand #xffffffff (+ (* state 1664525) 1013904223))
            (aref bytes i) (ldb (byte 8 24) state)))
    (multiple-value-bind (physical indexes)
        (toast-plan-tuple (vector array) columns :external-p t)
      (rove:ok (equal '(0) indexes))
      (rove:ok (heap-external-varlena-p (aref physical 0))))))

(rove:deftest test-tuple-roundtrip
    (let* ((cols (coerce
                  (list (make-pg-column :name "a" :type :int4 :typmod -1
                                        :attnum 1 :notnull nil)
                        (make-pg-column :name "b" :type :varchar :typmod 8
                                        :attnum 2 :notnull nil)
                        (make-pg-column :name "c" :type :int8 :typmod -1
                                        :attnum 3 :notnull nil))
                  'vector))
           (vals (vector 42 "hello" 1234567890123))
           (bytes (form-heap-tuple vals cols 7 0 1 0 0)))
      (multiple-value-bind (got xmin xmax cid infomask)
          (deform-heap-tuple bytes cols)
        (declare (ignore infomask))
        (rove:ok (= xmin 7) "xmin round-trips")
        (rove:ok (= xmax 0) "xmax round-trips")
        (rove:ok (= cid 1) "cid round-trips")
        (rove:ok (= (aref got 0) 42) "int4 round-trips")
        (rove:ok (string= (aref got 1) "hello") "varchar round-trips")
        (rove:ok (= (aref got 2) 1234567890123) "int8 round-trips")))
  ;; NULLs must survive the round trip too.
  (let* ((cols (coerce
                (list (make-pg-column :name "a" :type :int4 :typmod -1
                                      :attnum 1 :notnull nil)
                      (make-pg-column :name "b" :type :varchar :typmod 8
                                      :attnum 2 :notnull nil))
                'vector))
         (vals (vector +null+ "x"))
         (bytes (form-heap-tuple vals cols 7 0 1 0 0)))
    (multiple-value-bind (got xmin xmax cid infomask)
        (deform-heap-tuple bytes cols)
      (declare (ignore xmin xmax cid infomask))
      (rove:ok (eq (aref got 0) +null+) "null int4 round-trips")
      (rove:ok (string= (aref got 1) "x") "varchar after null"))))

(rove:deftest test-full-xid-tuple-format
    (let* ((columns (vector (make-pg-column :name "value" :type :int4
                                            :typmod -1 :attnum 1
                                            :notnull nil)))
           (full-xmin (+ +xid-cycle+ 41))
           (full-xmax (+ +xid-cycle+ 42))
           (bytes (form-heap-tuple (vector 7) columns full-xmin full-xmax 0 0 0)))
      (rove:ok (= +size-of-heap-tuple-header+ 23)
               "heap tuple header has PostgreSQL's 23-byte size")
      (rove:ok (equal (list +heap-tuple-xmin-off+ +heap-tuple-xmax-off+
                            +heap-tuple-cid-off+ +heap-tuple-ctid-block-off+
                            +heap-tuple-ctid-offnum-off+ +heap-tuple-natts-off+
                            +heap-tuple-infomask-off+ +heap-tuple-hoff-off+)
                      '(0 4 8 12 16 18 20 22))
               "heap tuple header offsets match HeapTupleHeaderData")
      (rove:ok (= (page-u32 bytes +heap-tuple-xmin-off+) 41)
               "tuple xmin stores the low 32-bit TransactionId")
      (rove:ok (= (page-u32 bytes +heap-tuple-xmax-off+) 42)
               "tuple xmax stores the low 32-bit TransactionId")
      (multiple-value-bind (values xmin xmax)
          (deform-heap-tuple bytes columns)
        (rove:ok (= (aref values 0) 7) "wide-XID tuple keeps its attributes")
        (rove:ok (= (full-xid-from-32 xmin (+ +xid-cycle+ 100)) full-xmin)
                 "tuple xmin reconstructs in the current epoch")
        (rove:ok (= (full-xid-from-32 xmax (+ +xid-cycle+ 100)) full-xmax)
                 "tuple xmax reconstructs in the current epoch")))
  (rove:ok (= (advance-full-xid (1- +xid-cycle+))
              (+ +xid-cycle+ +first-normal-xid+))
           "FullXID advance skips special low XIDs at wrap")
  (rove:ok (= (full-xid-from-32 #xFFFFFFFE (+ +xid-cycle+ 3))
              #xFFFFFFFE)
           "tuple XIDs below the new epoch resolve to the prior epoch"))


(rove:deftest test-sorted-distinct-iterator-pulls-only-through-next-distinct-row
    (let* ((remaining (list 1 1 2 3))
           (pulls 0)
           (closed nil)
           (input (make-sql-iterator
                   (lambda ()
                     (incf pulls)
                     (when remaining
                       (let ((row (vector (pop remaining))))
                         (values (cons row row) t))))
                   (lambda () (setf closed t))))
           (distinct (make-sorted-distinct-iterator input '((:col 1 :type :int4)))))
      (unwind-protect
           (progn
             (rove:ok (equalp (car (sql-iterator-next distinct)) #(1)))
             (rove:ok (= pulls 1))
             (rove:ok (equalp (car (sql-iterator-next distinct)) #(2)))
             (rove:ok (= pulls 3)))
        (close-sql-iterator distinct))
      (rove:ok closed)
      (rove:ok (equal remaining '(3)))))


(rove:deftest test-hash-distinct-limit-defers-overflow
    (let ((*query-work-memory-bytes* 1)
          (*query-temp-directory* (uiop:temporary-directory))
          (rows (list 1 2 3)))
      (with-query-temp-files ()
                             (let* ((input (make-sql-iterator
                                            (lambda ()
                                              (when rows
                                                (let ((values (vector (pop rows))))
                                                  (values (cons values values) t))))))
                                    (distinct (make-hash-distinct-iterator input '((:col 1 :type :int4))))
                                    (output nil))
                               (unwind-protect
                                    (progn
                                      (map-sql-iterator distinct (lambda (row) (setf output (car row)) :stop))
                                      (rove:ok (equalp output #(1)))
                                      (rove:ok (null rows) "Hash aggregation reads its initial input before emitting")
                                      (rove:ok (= 1 (length (query-temp-owned-pathnames))) "Only the input overflow file is written"))
                                 (close-sql-iterator distinct))
                               (rove:ok (null (query-temp-owned-pathnames)))))))
