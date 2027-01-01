;;;; Exercise index-only eligibility on real heap, VM and B-tree pages.

(in-package #:pg)

(defun call-with-index-only-visibility-test (function)
  (call-with-bitmap-heap
   (lambda (table path)
     (let* ((*wal-ready* t)
            (index (select-scan-path-index path)))
       (with-statement-snapshot (snapshot (lambda (token)
                                            (register-active-snapshot *current-snapshot* token)))
         (call-with-btree-relation-read-lease
          (pg-index-relfilenode index)
          (lambda (lease)
            (funcall function table index snapshot lease))))))
   2))

(rove:deftest index-only-visibility-admission
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (let ((node (pg-class-relfilenode table)))
         (visibilitymap-mark-visible node 0)
         (visibilitymap-mark-visible node 1 t)
         (flet ((open-proof () (open-index-only-visibility table index snapshot lease)))
           (let ((*wal-ready* nil)) (rove:ok (null (open-proof))))
           (let ((*current-snapshot* (copy-snapshot snapshot))) (rove:ok (null (open-proof))))
           (let ((*physical-recovery-state* '(:standby t))) (rove:ok (null (open-proof))))
           (let ((*statement-snapshot-registrations* nil)) (rove:ok (null (open-proof))))
           (let ((ordinary (copy-pg-index index)))
             (setf (pg-index-leaf-format ordinary) nil)
             (rove:ok (null (open-index-only-visibility table ordinary snapshot lease))))
           (rove:ok (null (open-index-only-visibility table index snapshot nil)))
           (rove:ok (null (open-index-only-visibility table index (copy-snapshot snapshot) lease)))
           (call-with-btree-relation-read-lease
            (+ 100 (pg-index-relfilenode index))
            (lambda (other)
              (rove:ok (null (open-index-only-visibility table index snapshot other)))))
           (let ((proof (open-proof)) (stats (make-index-only-stats)))
             (unwind-protect
                  (progn
                    (rove:ok (index-only-page-visible-p proof 0 stats))
                    (rove:ok (index-only-page-visible-p proof 1 stats))
                    (rove:ok (= 1 (index-only-stats-vm-reads stats)))
                    (rove:ok (not (index-only-page-visible-p proof 2 stats)))
                    (rove:ok (not (index-only-page-visible-p proof +vm-heap-blocks-per-page+ stats)))
                    (rove:ok (= 2 (index-only-stats-vm-reads stats)))
                    (let ((*physical-recovery-state* '(:standby t)))
                      (rove:ok (not (index-only-page-visible-p proof 0))))
                    (let ((*current-snapshot* (copy-snapshot snapshot)))
                      (rove:ok (not (index-only-page-visible-p proof 0))))
                    (let ((*wal-storage-incarnation* (list :new)))
                      (rove:ok (not (index-only-page-visible-p proof 0))))
                    (let* ((forks (make-hash-table :test #'equal))
                           (*backend* (make-backend :relation-replacements forks)))
                      (setf (gethash (list -1 :main) forks) t)
                      (rove:ok (index-only-page-visible-p proof 0))
                      (dolist (fork (list (list (pg-class-relfilenode table) :main)
                                          (list (pg-class-relfilenode table) :visibility)
                                          (list (pg-index-relfilenode index) :main)))
                        (setf (gethash fork forks) t)
                        (rove:ok (not (index-only-page-visible-p proof 0)))
                        (rove:ok (null (open-index-only-visibility table index snapshot lease)))
                        (remhash fork forks)))
                    (incf (pg-class-heap-generation table))
                    (rove:ok (not (index-only-page-visible-p proof 0))))
               (close-index-only-visibility proof))
             (rove:ok (null (buf-page-handle-page (index-only-visibility-handle proof))))))))))

(rove:deftest index-only-visibility-lease-boundary
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (let ((node (pg-class-relfilenode table)))
         (flet ((open-proof () (open-index-only-visibility table index snapshot lease)))
           (let ((missing (open-proof)))
             (unwind-protect
                  (rove:ok (not (index-only-page-visible-p missing 0)))
               (close-index-only-visibility missing)))
           (visibilitymap-mark-visible node 0)
           (let ((proof (open-proof)))
             (unwind-protect
                  (progn
                    (rove:ok (index-only-page-visible-p proof 0))
                    (release-btree-read-lease lease)
                    (rove:ok (null (open-proof)))
                    (visibilitymap-clear node 0)
                    (call-with-btree-relation-read-lease
                     (pg-index-relfilenode index)
                     (lambda (next)
                       (let ((fresh (open-index-only-visibility table index snapshot next)))
                         (unwind-protect
                              (progn
                                (rove:ok (not (index-only-page-visible-p fresh 0)))
                                ;; Even if VACUUM has since certified the page, the
                                ;; old TID may refer to a now-recycled line pointer.
                                (visibilitymap-mark-visible node 0 t)
                                (rove:ok (= 3 (visibilitymap-status node 0)))
                                (rove:ok (not (index-only-page-visible-p proof 0))))
                           (close-index-only-visibility fresh))))))
               (close-index-only-visibility proof))
             (rove:ok (not (index-only-page-visible-p proof 0)))))))))

(rove:deftest visibility-repair-keeps-the-current-sibling-and-retries-stale-heap-pages
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (declare (ignore index snapshot lease))
       (let* ((node (pg-class-relfilenode table))
              (source (buf-read node 0))
              (stale (copy-seq source)))
         (setf (aref stale 0) (logxor 1 (aref stale 0)))
         (call-with-heap-vacuum-workspace
          node
          (lambda ()
            ;; Normal clear preserves a missing fork. Even a repair must
            ;; discard the edit if someone has replaced the source page.
            (rove:ok (try-vacuum-page-publication node 0 source))
            (rove:ok (zerop (buf-nblocks node :visibility)))
            (let ((*vacuum-disable-page-skipping* t))
              (rove:ng (try-vacuum-page-publication node 0 stale))
              (rove:ok (zerop (buf-nblocks node :visibility)))
              (rove:ok (try-vacuum-page-publication node 0 source))
              (rove:ok (= 1 (buf-nblocks node :visibility)))
              (rove:ok (zerop (visibilitymap-status node 0)))
              (visibilitymap-mark-visible node 0 t)
              (visibilitymap-mark-visible node 1 t)
              (multiple-value-bind (status end) (vacuum-visibility-run node 0 2 3)
                (rove:ok (= status 3))
                (rove:ng end))
              ;; A writer clears the adjacent slot after our scan. Neither
              ;; a losing retry nor publication may bring back its bits.
              (visibilitymap-clear node 1)
              (rove:ng (try-vacuum-page-publication node 0 stale))
              (rove:ok (= 3 (visibilitymap-status node 0)))
              (rove:ok (try-vacuum-page-publication node 0 source))
              (rove:ok (zerop (visibilitymap-status node 0)))
              (rove:ok (zerop (visibilitymap-status node 1))))))))))

(rove:deftest index-only-visibility-publication
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (let ((node (pg-class-relfilenode table)))
         (visibilitymap-mark-visible node 0 t)
         (rove:ok
          (eq :discard
              (catch 'stop
                (with-wal-page-batch
                  (visibilitymap-clear node 0)
                  (assert (zerop (visibilitymap-status node 0)))
                  (assert (not (open-index-only-visibility table index snapshot lease)))
                  (throw 'stop :discard)))))
         (rove:ok (= 3 (visibilitymap-status node 0)))
         (with-visibilitymap-page-batch (node 0 0) t)
         (rove:ok (zerop (visibilitymap-status node 0)))
         (let ((proof (open-index-only-visibility table index snapshot lease))
               (stats (make-index-only-stats)))
           (unwind-protect
                (progn
                  (rove:ok (not (index-only-page-visible-p proof 0 stats)))
                  (rove:ok (= 1 (index-only-stats-vm-reads stats))))
             (close-index-only-visibility proof)))))))

(rove:deftest index-only-visibility-writer-wait
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (visibilitymap-mark-visible (pg-class-relfilenode table) 0)
       (let* ((proof (open-index-only-visibility table index snapshot lease))
              (state (btree-read-lease-lock-state lease))
              (entered (sb-thread:make-semaphore))
              (release (sb-thread:make-semaphore))
              (writer (btree-admission-test-worker *btree-relation-locks* state :write entered release)))
         (unwind-protect
              (progn
                (rove:ok (sb-ext:wait-for (= 1 (fifth (btree-admission-test-owners state))) :timeout 5))
                (rove:ok (index-only-page-visible-p proof 0))
                (rove:ok (zerop (sb-thread:semaphore-count entered)))
                (release-btree-read-lease lease)
                (rove:ok (sb-thread:wait-on-semaphore entered :timeout 5))
                (rove:ok (not (index-only-page-visible-p proof 0))))
           (close-index-only-visibility proof)
           (release-btree-read-lease lease)
           (sb-thread:signal-semaphore release)
           (rove:ok (eq :done (sb-thread:join-thread writer :timeout 5 :default :timeout))))
         (rove:ok (equal '(0 0 0 nil 0 nil) (btree-admission-test-owners state)))))))

(rove:deftest index-only-visibility-registration-reuse
    (call-with-index-only-visibility-test
     (lambda (table index snapshot lease)
       (visibilitymap-mark-visible (pg-class-relfilenode table) 0)
       (let ((token (first *statement-snapshot-registrations*))
             (proof (open-index-only-visibility table index snapshot lease)))
         (unwind-protect
              (progn
                (rove:ok (index-only-page-visible-p proof 0))
                (release-snapshot-registration token)
                (rove:ok (not (index-only-page-visible-p proof 0)))
                (register-active-snapshot snapshot token)
                (rove:ok (not (index-only-page-visible-p proof 0))))
           (close-index-only-visibility proof))))))

(defun index-only-test-table (&rest types)
  (make-pg-class
   :oid 1902 :name "cover" :relfilenode 1902
   :columns (coerce (loop for type in types for n from 1
                          collect (make-pg-column :attnum n :name (format nil "c~d" n)
                                                  :type type :typmod -1))
                    'vector)))

(defun index-only-leaf-roundtrip (table index row)
  (let* ((key (index-row-storage-key index table (index-values index row) row))
         (page (btree-page-build (list (list key 123 7)) nil))
         (frame (make-btree-scan-frame :level 0 :next 1 :end 1 :page page))
         (cursor (make-btree-scan-cursor :step 1 :stack (list frame)))
         (layout (index-return-layout index table)))
    (assert (equal '(123 . 7) (btree-scan-next-tid cursor)))
    (prog1 (btree-scan-current-values cursor layout)
      (fill page 0)
      (when (btree-return-layout-buffer layout)
        (fill (btree-return-layout-buffer layout) nil)))))

(rove:deftest index-only-build-reader
    (let* ((table (index-only-test-table :int4 :text :int8 :text))
           (index (make-index-object 1930 "payload" table '(1) :include-columns '(3 2)))
           (columns (pg-class-columns table))
           (reader (make-covering-index-build-reader index table 47)))
      (flet ((encode (row &optional (xmax 0))
               (let ((bytes (form-heap-tuple row columns 47 xmax 0 0 1)))
                 (funcall reader bytes 0 (length bytes)))))
        (let* ((row (vector 13 "first" 3 "unused"))
               (key (encode row)))
          (rove:ok (null (encode row 48)))
          (rove:ok (null (encode (vector 14 (toast-compress-datum
                                             (string->bytes (make-string 2048 :initial-element #\x)))
                                         3 "tail"))))
          (rove:ok (loop for i below 512
                         for val = (if (zerop (mod i 3)) +null+
                                       (make-string i :initial-element #\λ))
                         for next = (vector (mod i 7) val (if (oddp i) i +null+) "tail")
                         always (equalp (encode next)
                                        (index-row-storage-key index table (index-values index next) next))))
          ;; The builder retains the key through later calls and external sort.
          (rove:ok (equalp key (index-row-storage-key index table '(13) row)))))))

(rove:deftest index-only-build-prefix
    (let* ((table (index-only-test-table :int8 :int4 :int8 :text))
           (index (make-index-object 1930 "payload" table '(2 1) :include-columns '(3)))
           (columns (pg-class-columns table))
           (reader (make-covering-index-build-reader index table 47)))
      ;; Alternate canonical and nullable rows in one reader. A NULL
      ;; changes both the header and the offsets of later attributes.
      (rove:ok (loop for i below 200
                     for value = (if (oddp i) +null+ i)
                     for row = (vector (- i) value (+ i (ash 1 36)) "tail")
                     for bytes = (form-heap-tuple row columns 47 0 0 0 1)
                     always (equalp (funcall reader bytes 0 (length bytes))
                                    (index-row-storage-key index table (list value (- i)) row))))
      (let ((bytes (form-heap-tuple #(1 2 3 "tail") columns 47 0 0 0 1)))
        (rove:ok (rove:signals (funcall reader bytes 0 (+ 1 (aref bytes +heap-tuple-hoff-off+)))
                               'pg-error)))))

(rove:deftest index-only-range-bitmap-uses-heap
    (let* ((table (index-only-test-table :int4 :int8))
           (index (make-index-object 1931 "payload" table '(1) :include-columns '(2)))
           (qual '(:binop ">" (:col 1 :type :int4) (:const 4 :type :int4)))
           (path (index-path-for-range table index (index-range-comparisons (list qual) 0))))
      (setf (pg-index-valid-p index) t
            (select-scan-path-kind path) :index-only-scan)
      (let* ((bitmap (index-range-bitmap-path path))
             (input (select-scan-path-key bitmap)))
        (rove:ok (eq :index-scan (select-scan-path-kind input)))
        (rove:ok (eq :index-only-scan (select-scan-path-kind path)))
        (rove:ok (eq (select-scan-path-range input) (select-scan-path-range path))))
      (setf (select-index-range-runtime-terms (select-scan-path-range path)) (list qual))
      (rove:ok (null (index-range-bitmap-path path)))))

(defun index-only-value-roundtrip-p (k n mask)
  (let* ((table (index-only-test-table :int4 :text :bytea :int8))
         (index (make-index-object 1903 "idx" table '(1) :include-columns '(4 2 3)))
         (text (make-string n :initial-element #\λ))
         (bytes (make-array n :element-type '(unsigned-byte 8) :initial-element (mod k 256)))
         (row (vector k text bytes (* 65539 k))))
    (dotimes (i 4)
      (when (logbitp i mask) (setf (aref row i) +null+)))
    (let* ((decoded (index-only-leaf-roundtrip table index row))
           (reader (make-covering-index-build-reader index table 47))
           (bytes (form-heap-tuple row (pg-class-columns table) 47 0 0 0 1)))
      (and (equalp row decoded) (equal (svref row 1) (svref decoded 1))
           (equalp (funcall reader bytes 0 (length bytes))
                   (index-row-storage-key index table (index-values index row) row))))))

(cl-spec:defproperty index-return-tuple-preserves-owned-values
    ((k (range integer -2147483648 2147483647)) (n (range integer 0 170)) (mask (range integer 0 15)))
  (:about index-row-storage-key)
  (:trials (:normal 1024))
  (index-only-value-roundtrip-p k n mask))

(rove:deftest index-only-typed-leaf
    (loop for k in '(-2147483648 -1 0 1 2147483647)
          do (rove:ok (loop for n in '(0 1 63 126 127 128 170)
                            always (loop for mask below 16
                                         always (index-only-value-roundtrip-p k n mask))))))

(rove:deftest index-only-duplicate-keys
    (let* ((table (index-only-test-table :numeric :text))
           (index (make-index-object 1903 "idx" table '(1) :include-columns '(2)))
           (a (sql-cast-value "1.20" :text :numeric -1))
           (b (sql-cast-value "1.200" :text :numeric -1))
           (k1 (index-row-storage-key index table (list a) (vector a "first")))
           (k2 (index-row-storage-key index table (list b) (vector b "second")))
           (entries (list (list k1 1 2) (list k2 1 3)))
           (page (btree-page-build entries nil))
           (dead (make-hash-table)))
      (rove:ok (key= k1 k2))
      (rove:ok (not (btree-pack-leaf-entries entries)))
      (rove:ok (equalp (encode-internal-entry k1 5) (encode-internal-entry (btree-logical-key k2) 5)))
      (rove:ok (equalp entries (btree-page-entries page nil)))
      (rove:ok (equal '(1 . 3) (btree-scan-leaf-tid page 2 nil nil k1 -1)))
      (setf (gethash (btree-tid-key 1 2) dead) t)
      (let* ((repacked (btree-vacuum-rebuild-leaf page dead))
             (survivors (btree-page-entries repacked nil))
             (frame (make-btree-scan-frame :level 0 :next 1 :end 1 :page repacked))
             (cursor (make-btree-scan-cursor :step 1 :stack (list frame))))
        (rove:ok (equalp (cdr entries) survivors))
        (rove:ok (equal '(1 . 3) (btree-scan-next-tid cursor)))
        (rove:ok (equalp (vector b "second") (btree-scan-current-values cursor (index-return-layout index table))))
        (rove:ok (not (equalp a b))))))

(rove:deftest index-only-packed-split
    (let* ((table (index-only-test-table :int4 :text :int8))
           (index (make-index-object 1935 "cover" table '(1) :include-columns '(2 3)))
           (page (btree-new-page nil)))
      (flet ((entry (n)
               (let* ((row (vector 42 (if (zerop (mod n 6)) +null+
                                          (make-string 170 :initial-element #\x)) n))
                      (key (index-row-storage-key index table '(42) row)))
                 (list key n 3))))
        (let* ((entries (loop for i from 2 by 2 for item = (entry i)
                              while (btree-append-entry page item nil) collect item))
               (last (second (car (last entries))))
               (before (copy-seq page)))
          (rove:ok (> last 16))
          (let* ((*wal-dirty-page-recycle-pool* (make-array 1 :fill-pointer 0 :initial-element nil))
                 (scratch (make-page)))
            (wal-recycle-retired-dirty-page (fill scratch #xff) t)
            (rove:ok (null (btree-page-build (append entries (list (entry (+ last 2)))) nil)))
            (let ((retry (btree-page-build entries nil)))
              (rove:ok (eq scratch retry))
              (rove:ok (equalp retry before))))
          (dolist (n (list 1 11 (1+ last)))
            (let* ((incoming (entry n))
                   (sorted (sort (cons incoming (copy-list entries)) #'leaf-entry-less-p)))
              (multiple-value-bind (left right low)
                  (btree-packed-leaf-split page (first incoming) n 3 t)
                (multiple-value-bind (a b) (btree-split-entries sorted nil (> n last))
                  (rove:ok (equalp left (btree-page-build a nil)))
                  (rove:ok (equalp right (btree-page-build b nil)))
                  (rove:ok (equalp low (btree-logical-key (caar b))))))))
          (rove:ok (equalp before page))
          ;; Equal comparison keys never authorize reversing the TID order.
          (multiple-value-bind (a af al) (page-get-lp page 1)
            (multiple-value-bind (b bf bl) (page-get-lp page 2)
              (page-set-lp page 1 b bf bl)
              (page-set-lp page 2 a af al)))
          (rove:ok (null (btree-packed-leaf-split page (first (entry 11)) 11 3 t)))))))

(rove:deftest btree-packed-downlink
    (call-with-bitmap-heap
     (lambda (table path)
       (declare (ignore table path))
       (let ((node 1962))
         (btree-init node)
         (flet ((key (n) (encode-index-key (list n) '(:int4))))
           ;; The first separator can be stale. Descend to the last of two
           ;; equal separators and install its sibling immediately after it.
           (let* ((entries (mapcar #'cons (mapcar #'key '(9 4 4 7)) '(21 22 23 24)))
                  (page (btree-page-build entries t)))
             (multiple-value-bind (child last slot) (btree-insert-page-child page 2 (key 4))
               (rove:ok (and (eql child 23) (not last) (eql slot 4)))
               (with-btree-relation-lock (node)
                 (with-wal-page-batch
                   (buf-write node 2 page)
                   (rove:ok (not (btree-insert-downlink node 2 slot 22 (key 4) 25)))
                   (rove:ok (equalp entries (btree-insert-branch-entries node 2)))
                   (rove:ok (btree-insert-downlink node 2 slot child (key 4) 25))))
               (rove:ok (equalp (btree-insert-branch-entries node 2)
                                (mapcar #'cons (mapcar #'key '(9 4 4 4 7)) '(21 22 23 25 24)))))))))
     2))

(rove:deftest index-only-reversible-key
    (let* ((table (index-only-test-table :int8 :text :bytea :int4 :bool :timestamp :int2 :oid :uuid :oid8))
           (fields (btree-return-key-fields (pg-class-columns table)))
           (row (vector -9223372036854775808 "aλ"
                        (make-array 6 :element-type '(unsigned-byte 8) :initial-contents '(0 127 0 0 255 0))
                        2147483647 nil +null+ -32768 4294967295
                        (sql-uuid-from-octets (make-array 16 :element-type '(unsigned-byte 8) :initial-element 65))
                        18446744073709551615))
           (index (make-index-object 1903 "idx" table '(1 2 3 4 5 6 7 8 9 10)))
           (key (index-row-storage-key index table (index-values index row) row))
           (decoded (btree-return-key-values key 0 (length key) fields (make-array (length row)))))
      (rove:ok (eq :key-v1 (pg-index-leaf-format index)))
      (rove:ok (rove:signals (btree-return-key-values key 0 (1- (length key)) fields (make-array (length row))) 'pg-error))
      (fill key 0)
      (rove:ok (equalp row decoded))))

(rove:deftest index-only-normalized-key-image-validation
    (dolist (case (list (list :float4 -2.25f0)
                        (list :float8 -2.25d0)
                        (list :interval (make-sql-interval -1 2 1234567))))
      (destructuring-bind (type value) case
        (let* ((table (index-only-test-table :int4 type))
               (fields (btree-return-key-fields (pg-class-columns table)))
               (image (vector 23 value))
               (key (encode-index-key (list 23 value) (list :int4 type)))
               (bad (copy-seq key)))
          (rove:ok (equalp image
                           (btree-return-key-values key 0 (length key) fields (copy-seq image) image)))
          (setf (aref bad (1- (length bad))) (logxor 1 (aref bad (1- (length bad)))))
          (rove:ok (signals-sqlstate-p
                    "XX001"
                    (btree-return-key-values bad 0 (length bad) fields (copy-seq image) image)))
          (rove:ok (signals-sqlstate-p
                    "XX001"
                    (btree-return-key-values key 0 (1- (length key)) fields (copy-seq image) image)))
          (let* ((null-image (vector 23 +null+))
                 (null-key (encode-index-key (list 23 +null+) (list :int4 type))))
            (rove:ok (equalp null-image
                             (btree-return-key-values null-key 0 (length null-key) fields
                                                      (copy-seq null-image) null-image))))))))

(rove:deftest index-only-equivalent-fixed-key-images
    (let ((nan-a (sb-kernel:make-single-float #x7fc00001))
          (nan-b (sb-kernel:make-single-float #x7fc00002)))
      (dolist (case (list (list :float4 -0.0f0 0.0f0)
                          (list :float8 -0.0d0 0.0d0)
                          (list :float4 nan-a nan-b)
                          (list :interval (make-sql-interval 1 0 0)
                                (make-sql-interval 0 30 0))))
        (destructuring-bind (type indexed imaged) case
          (let* ((table (index-only-test-table :int4 type))
                 (fields (btree-return-key-fields (pg-class-columns table)))
                 (image (vector 23 imaged))
                 (row (copy-seq image))
                 (key (encode-index-key (list 23 indexed) (list :int4 type))))
            (rove:ok (equalp key (encode-index-key (list 23 imaged) (list :int4 type))))
            (rove:ok (eq row (btree-return-key-values key 0 (length key) fields row image))))))))

(rove:deftest index-only-compressed-posting
    (let* ((table (index-only-test-table :text))
           (index (make-index-object 1903 "idx" table '(1)))
           (row (vector (make-string 8000 :initial-element #\x)))
           (key (index-row-storage-key index table (index-values index row) row))
           (entries (btree-pack-leaf-entries (list (list key 1 4) (list key 3 8))))
           (page (btree-page-build entries nil))
           (frame (make-btree-scan-frame :level 0 :next 1 :end 1 :page page))
           (cursor (make-btree-scan-cursor :step -1 :stack (list frame))))
      (rove:ok (btree-storage-key-p key))
      (rove:ok (btree-leaf-posting-p (first entries)))
      (dolist (tid '((3 . 8) (1 . 4)))
        (rove:ok (equal tid (btree-scan-next-tid cursor)))
        (rove:ok (equalp row (btree-scan-current-values cursor (index-return-layout index table)))))
      (rove:ok (null (btree-scan-next-tid cursor)))))

#+x86-64
(rove:deftest index-only-typed-refill
    (let* ((table (index-only-test-table :int4 :text))
           (index (make-index-object 1935 "cover" table '(1) :include-columns '(2)))
           (layout (index-return-layout index table))
           (rows (loop for i from 1 to 67 collect (vector 42 (if (oddp i) (write-to-string i) +null+))))
           (page (btree-page-build
                  (loop for row in rows for i from 1
                        collect (list (index-row-storage-key index table '(42) row) (+ 70000 i) i))
                  nil))
           (buffer (make-array 32 :element-type '(unsigned-byte 64))))
      (dolist (step '(1 -1))
        (let* ((first (if (plusp step) 1 67))
               (last (if (plusp step) 67 1))
               (frame (make-btree-scan-frame :level 0 :next first :end last :page page :bounds-checked-p t))
               (cursor (make-btree-scan-cursor :step step :stack (list frame)))
               (pull (make-btree-plain-leaf-tid-puller))
               (tid (cons nil nil)))
          (rove:ok (= 32 (btree-refill-plain-leaf-tids page buffer first last step)))
          (rove:ok (loop repeat 67 for i = first then (+ i step)
                         always (and (equal (cons (+ 70000 i) i) (funcall pull cursor nil tid))
                                     (equalp (nth (1- i) rows) (btree-scan-current-values cursor layout)))))
          (rove:ok (null (funcall pull cursor nil tid)))))
      ;; Speculative read-ahead must not fail the first row for a corrupt
      ;; second one. The scalar pull must still report the bad marker.
      (with-live-page-item (page 2 start size)
        (let ((tuple (nth-value 3 (btree-leaf-item-shape page start size))))
          (page-set-u16 page tuple 0)))
      (rove:ok (= 1 (btree-refill-plain-leaf-tids page buffer 1 67 1)))
      (rove:ok (rove:signals (btree-scan-leaf-tid page 2 nil nil) 'pg-error))))

(rove:deftest index-only-mixed-key
    (let* ((table (index-only-test-table :int4 :numeric :text :int8))
           (number (sql-cast-value "-1.2300" :text :numeric -1)))
      (dolist (keys '((2 3 1) (3 1 2) (1 2 3)))
        (let ((index (make-index-object 1903 "idx" table keys :include-columns '(4))))
          (rove:ok (equal '(2 4) (map 'list #'pg-column-attnum (index-tuple-columns index table))))
          (dolist (n (list number +null+ :numeric-nan))
            (let ((row (vector -42 n (make-string 8000 :initial-element #\x) 5)))
              (rove:ok (equalp row (index-only-leaf-roundtrip table index row)))))))))

(rove:deftest index-only-numeric-image
    (let* ((table (index-only-test-table :numeric :numeric))
           (index (make-index-object 1952 "wide" table '(1 1) :include-columns '(2)))
           (columns (index-tuple-columns index table))
           (included (make-sql-decimal 1 4)))
      (rove:ok (equal '(:int2 :int2 :numeric) (map 'list #'pg-column-type columns)))
      (dolist (n (list (make-sql-decimal 0 16383) (make-sql-decimal -1 16383)
                       (make-sql-decimal -1234567890123456789000 42)
                       :numeric-positive-infinity :numeric-negative-infinity :numeric-nan +null+))
        (let ((row (vector n included)))
          (rove:ok (equalp row (index-only-leaf-roundtrip table index row)))))
      (let* ((key (encode-index-key (list (make-sql-decimal 12 1)) '(:numeric)))
             (end (length key)))
        (rove:ok (rove:signals (btree-return-numeric key 0 end 0) 'pg-error))
        (rove:ok (rove:signals (btree-return-numeric key 0 (1- end) 1) 'pg-error))
        (rove:ok (rove:signals (btree-return-numeric key 0 end +null+) 'pg-error))
        (fill key 255 :start 2 :end 6)
        (rove:ok (rove:signals (btree-return-numeric key 0 end 1) 'pg-error)))))

(defun index-only-inline-suffix-p (type value payload)
  "Check both admission at the index compression boundary and the
resulting bytes. A two-byte field leaves different alignment gaps in
the heap and the return image."
  (let* ((table (index-only-test-table :int2 :int2 type :text))
         (index (make-index-object 1930 "payload" table '(1) :include-columns '(2 3)))
         (columns (pg-class-columns table))
         (row (vector 13 -7 value (make-heap-external-varlena :raw-size 5004 :external-info 5000
                                                              :value-id 42 :relation-id 7 :id-width 4)))
         (bytes (form-heap-tuple row columns 47 0 0 0 1))
         (suffix (bind-inline-covering-suffix table (index-tuple-columns index table) 2 (make-array 4)))
         (copy (funcall suffix bytes 0 (length bytes) (page-u16 bytes +heap-tuple-infomask-off+)))
         (reader (make-covering-index-build-reader index table 47)))
    (and (logtest +heap-hasexternal+ (page-u16 bytes +heap-tuple-infomask-off+))
         (eq (not (null copy)) (<= (+ (length payload) 4) +toast-index-target+))
         (let ((decoded (index-only-leaf-roundtrip table index row)))
           (and (eql (svref decoded 0) 13) (eql (svref decoded 1) -7)
                (equalp payload (heap-encode-varlena-payload (svref decoded 2) type))))
         (equalp (funcall reader bytes 0 (length bytes))
                 (index-row-storage-key index table '(13) row)))))

(rove:deftest index-only-inline-suffix-fallback
    (let* ((table (index-only-test-table :int4 :text))
           (index (make-index-object 1930 "payload" table '(1) :include-columns '(2)))
           (columns (pg-class-columns table))
           (suffix (bind-inline-covering-suffix table (index-tuple-columns index table) 1 (make-array 2)))
           (row (vector 13 "old"))
           (bytes (form-heap-tuple row columns 47 0 0 0 1)))
      (flet ((try (tuple)
               (funcall suffix tuple 0 (length tuple) (page-u16 tuple +heap-tuple-infomask-off+))))
        (rove:ok (try bytes))
        (rove:ok (null (try (form-heap-tuple (vector 13 +null+) columns 47 0 0 0 1))))
        (rove:ok (null (try (form-heap-tuple (vector 13 (toast-compress-datum
                                                         (string->bytes (make-string 2048 :initial-element #\x))))
                                             columns 47 0 0 0 1))))
        (let ((bad (copy-seq bytes)))
          (setf (aref bad (1- (length bad))) #xff)
          (rove:ok (null (try bad))))
        ;; An old short header cannot be copied after SET STORAGE PLAIN.
        (setf (pg-column-storage (aref columns 1)) #\p)
        (rove:ok (null (try bytes)))
        (rove:ok (try (form-heap-tuple row columns 47 0 0 0 1)))
        (rove:ok (equalp (funcall (make-covering-index-build-reader index table 47)
                                  bytes 0 (length bytes))
                         (index-row-storage-key index table '(13) row))))))

(defun index-only-compression-threshold-p (kind n)
  "Check the cheap size bounds against the bytes from the ordinary
heap encoder, including escaped bytea keys and inherited compression."
  (let* ((type (aref #(:text :text :varchar :bytea :numeric) kind))
         (column (make-pg-column :attnum 1 :name "v" :type type :typmod -1))
         (value (ecase kind
                  (0 (make-string n :element-type 'base-char :initial-element #\x))
                  (1 (make-string n :initial-element #\λ))
                  (2 (make-string n :initial-element (code-char #x1f640)))
                  (3 (make-array n :element-type '(unsigned-byte 8) :initial-element 0))
                  (4 (make-sql-decimal (1- (expt 100 n)) (mod n 27)))))
         (key (encode-index-key (list value) (list type)))
         (bytes (aref (nth-value 2 (heap-tuple-layout (vector value) (vector column))) 0))
         (expected (when (> (+ 4 (length bytes)) +toast-index-target+) bytes)))
    (and (index-only-inline-suffix-p type value bytes)
         (equalp expected (index-compression-payload column value))
         (equalp expected (index-compression-payload column value :key key))
         (equalp bytes (index-compression-payload column value :inherited t)))))

(cl-spec:defproperty index-compression-matches-datum-size
    ((kind (range integer 0 4)) (n (range integer 0 575)))
  (:about index-compression-payload)
  (:trials (:normal 512))
  (index-only-compression-threshold-p kind n))

(rove:deftest index-only-compression-threshold
    (rove:ok (loop for kind below 5
                   always (loop for n in '(0 1 9 10 126 127 253 254 501 502 503 504 505 506 507 508)
                                always (index-only-compression-threshold-p kind n)))))

(rove:deftest index-only-copy-buffer-size
    ;; Charge the expanded value even when an exponent occupies only a few
    ;; bytes on the wire. Publication must see exactly one unmodified row.
    (let ((*backend* nil) (*query-work-memory-bytes* 512)
                          (*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files ()
                             (dolist (test '((:numeric "1e131071" t) (:numeric "1.25" nil) (:jsonb "[1e2048]" t)))
                               (destructuring-bind (type field spill-p) test
                                 (let* ((columns (pg-class-columns (index-only-test-table type)))
                                        (row (copy-input-row columns '(1) (list field)))
                                        (seen 0) (path nil))
                                   (map-copy-groups
                                    (lambda (emit sized)
                                      (rove:ok sized)
                                      (funcall emit row (length field)))
                                    (lambda (record index) (declare (ignore index)) record)
                                    (lambda (spool)
                                      (setf path (query-row-spool-pathname spool))
                                      (rove:ok (eq spill-p (not (null path))))
                                      (map-query-row-spool spool
                                                           (lambda (record index)
                                                             (rove:ok (zerop index))
                                                             (rove:ok (equalp record row))
                                                             (incf seen)))))
                                   (rove:ok (= seen 1))
                                   (when path (rove:ok (not (probe-file path))))))))))

(defun index-only-numeric-prefix-p (prefix zeros scale delta)
  "Keep a nontrivial common prefix. Reverse the trailing column's order
so a missing group or misplaced terminator reverses the comparison."
  (let* ((coefficient (* prefix (expt 10 zeros)))
         (a (make-sql-decimal coefficient scale))
         (b (make-sql-decimal (+ coefficient delta) scale))
         (equivalent (make-sql-decimal (* 100 coefficient) (+ scale 2)))
         (types '(:numeric :int4))
         (ka (encode-index-key (list a 1) types))
         (kb (encode-index-key (list b -1) types)))
    (and (key= ka (encode-index-key (list equivalent 1) types))
         (= (signum (key-compare ka kb)) (if (plusp delta) -1 1))
         (equalp equivalent (btree-return-numeric ka 0 (length ka) (+ scale 2)))
         (equalp b (btree-return-numeric kb 0 (length kb) scale)))))

(cl-spec:defproperty numeric-index-prefix-order
    ((prefix (range integer -999999999 999999999))
     (zeros (range integer 0 56))
     (scale (range integer 0 60))
     (delta (range integer -2 2)))
  (:about append-numeric-index-key)
  (:trials (:normal 1024))
  (index-only-numeric-prefix-p prefix zeros scale delta))

(rove:deftest index-only-numeric-prefix
    (dolist (prefix '(-1000001 -99 -9 0 1 11 9999999 10000000))
      (rove:ok (loop for places from 0 to 40
                     always (loop for delta from -1 to 1
                                  always (index-only-numeric-prefix-p prefix places 17 delta))))))

(rove:deftest index-only-built-tree
    (call-with-bitmap-heap
     (lambda (table path)
       (declare (ignore path))
       (let* ((index (make-index-object 1962 "cover" table '(2) :include-columns '(1)))
              (layout (index-return-layout index table))
              (node (pg-index-relfilenode index))
              (visited (make-array (* 48 32) :element-type 'bit :initial-element 0)))
         (initialize-index-storage index)
         (build-index-entries index table :detached-p t :removal-horizon 3)
         (rove:ok (> (buf-nblocks node) 2))
         (call-with-btree-relation-read-lease
          node
          (lambda (lease)
            (declare (ignore lease))
            (let ((cursor (open-btree-scan-cursor-unlocked node nil nil)))
              (loop for tid = (btree-scan-next-tid cursor) while tid
                    do (let ((i (+ (* 48 (car tid)) (cdr tid)))
                             (row (btree-scan-current-values cursor layout)))
                         (assert (= (aref row 0) i))
                         (assert (eql (aref row 1) (if (zerop (mod i 11)) +null+ (mod i 3))))
                         (assert (zerop (sbit visited (1- i))))
                         (setf (sbit visited (1- i)) 1))))))
         (rove:ok (every #'plusp visited))))
     32))

(rove:deftest index-only-batch-keys-and-values
    (let* ((table (index-only-test-table :int4 :numeric))
           (index (make-index-object 1950 "payload" table '(1) :include-columns '(2) :unique t))
           (columns (pg-class-columns table))
           (layout (cons (make-array 2) (make-array 2)))
           (writer (make-inline-insert-writer columns 101 0 layout))
           (large (make-sql-decimal (expt 7 11000) 4))
           (number (make-sql-decimal -12300 4)))
      (rove:ok (null (funcall writer (vector 42 large) nil)))
      (dolist (value (list 42 number +null+ :numeric-nan :numeric-positive-infinity number))
        (let ((row (vector -11 value)))
          (rove:ok (equalp (form-heap-tuple row columns 101 0 0 0 0) (funcall writer row nil)))))
      (multiple-value-bind (keys checks)
          (prepare-insert-batch-index-keys
           table (list index) (list (list (vector 42 number)) (list (vector 42 +null+))))
        (rove:ok (equal #*11 checks))
        (rove:ok (key= (svref keys 0) (svref keys 1)))
        (rove:ok (not (equalp (btree-return-tuple (svref keys 0))
                              (btree-return-tuple (svref keys 1))))))))

(rove:deftest detached-index-merge-keeps-payloads
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*backend* (make-backend :xid 44))
              (*query-temp-directory* (uiop:temporary-directory))
              (table (index-only-test-table :int4 :text))
              (index (make-index-object 1962 "cover" table '(1) :include-columns '(2)))
              (node (pg-index-relfilenode index))
              (layout (index-return-layout index table))
              (scan (symbol-function 'map-index-build-entries))
              (file nil))
         (setf (gethash "work_mem" (backend-settings *backend*)) 256)
         (flet ((row (i)
                  (vector (mod i 7) (if (zerop (mod i 5)) +null+
                                        (make-string (if (member i '(8 1422)) 8000 (mod i 64)) :initial-element #\x)))))
           (unwind-protect
                (with-query-temp-files
                  (btree-init node)
                  (setf (symbol-function 'map-index-build-entries)
                        (lambda (idx table snapshot horizon emit &key keys-only detached-p)
                          (declare (ignore snapshot horizon))
                          (assert (and keys-only detached-p))
                          ;; Spill twice with equal keys on both sides of the
                          ;; boundary. Payload length varies independently.
                          (dotimes (i 1500)
                            (let* ((data (row i))
                                   (key (index-row-storage-key idx table (index-values idx data) data)))
                              (funcall emit i 1 key nil nil)
                              (when (stringp (svref data 1))
                                (fill (svref data 1) #\y)))
                            (unless file (setf file (first (query-temp-owned-pathnames)))))))
                  (rove:ok (try-private-index-build index table nil 3 t))
                  (rove:ok (and file (not (probe-file file)) (null (query-temp-owned-pathnames))))
                  (call-with-btree-relation-read-lease
                   node
                   (lambda (lease)
                     (declare (ignore lease))
                     ;; A full walk cannot detect a downlink that kept a
                     ;; merge key after its input slot was reused.
                     (rove:ok (loop for group below 7
                                    for key = (encode-index-key (list group) '(:int4))
                                    always (equal (loop for i from group below 1500 by 7 collect (cons i 1))
                                                  (btree-search-unlocked node key))))
                     (let ((cursor (open-btree-scan-cursor-unlocked node nil nil)))
                       (rove:ok (loop for group below 7
                                      always (loop for i from group below 1500 by 7
                                                   always (and (equal (cons i 1) (btree-scan-next-tid cursor))
                                                               (equalp (row i) (btree-scan-current-values cursor layout))))))
                       (rove:ok (null (btree-scan-next-tid cursor)))))))
             (setf (symbol-function 'map-index-build-entries) scan)
             (smgr-close-all)
             (btree-forget node)))))))

(rove:deftest index-only-build-recycles-spilled-leaves
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*wal-dirty-resident-limit-pages* 0)
              (*wal-dirty-page-recycle-pool* (make-array 1 :fill-pointer 0 :initial-element nil))
              (retired (make-page))
              (table (index-only-test-table :int4 :text))
              (index (make-index-object 1962 "cover" table '(1) :include-columns '(2)))
              (expected (loop for i below 640
                              collect (list (index-row-storage-key index table (list i)
                                                                   (vector i (write-to-string i)))
                                            i 1)))
              (entries (loop for (key block off) in expected
                             collect (cons key (btree-tid-key block off)))))
         (wal-recycle-retired-dirty-page (fill retired #xff) t)
         (multiple-value-bind (parents end) (btree-build-private-level 7310 entries 0 1)
           (rove:ok (> (length parents) 2))
           (rove:ok (eq retired (wal-take-recycled-dirty-page)))
           ;; Reusing the last page must not change any earlier spilled version.
           (fill retired #xff)
           (rove:ok (equalp expected
                            (loop for block from 1 below end
                                  append (btree-page-entries (buf-read 7310 block) nil)))))))))

(defun index-only-closed-demand-p (projection filter order included &optional (visible-pages 1))
  (let* ((*wal-ready* t)
         (table (index-only-test-table :int4 :int4 :int4 :int4))
         (index (make-index-object 1903 "idx" table '(1)
                                   :include-columns (loop for i from 2 to 4
                                                          when (logbitp (- i 2) included) collect i))))
    (setf (pg-class-vacuum-page-estimate table) (list 1902 0d0 1 visible-pages 2)
          (pg-index-valid-p index) t)
    (flet ((col (n) (list :col n :type :int4)))
      (let* ((prepared (list :targets (list (list :expr (col projection)))
                             :where (list :binop "=" (col filter) '(:const 2 :type :int4))
                             :order (list (cons (col order) :asc))))
             (eligible (covering-scan-indexes table prepared (list index))))
        (eql (not (null eligible))
             (every (lambda (n) (or (= n 1) (and (<= 2 n 4) (logbitp (- n 2) included))))
                    (list projection filter order)))))))

(cl-spec:defproperty index-only-requires-all-inputs
    ((project (range integer 0 5)) (filter (range integer 0 5))
                                   (order (range integer 0 5)) (included (range integer 0 7)))
  (:about covering-scan-indexes)
  (:trials (:normal 1024))
  (index-only-closed-demand-p project filter order included))

(rove:deftest index-only-demand
    (rove:ok (loop for p from 0 to 5 always
                                     (loop for f from 0 to 5 always
                                                             (loop for o from 0 to 5 always
                                                                                     (loop for mask from 0 to 7 always
                                                                                                                (index-only-closed-demand-p p f o mask))))))
  (let ((table (index-only-test-table :int4 :text)))
    (dolist (expr '((:whole-row 1) (:col -1) (:outer-ref 1) (:unknown)))
      (rove:ok (null (index-only-scan-demand table (list :targets (list (list :expr expr)))))))))

(rove:deftest index-only-zero-visible-pages-remain-eligible
    (rove:ok (index-only-closed-demand-p 2 1 1 1 0))
  (rove:ok (index-only-closed-demand-p 2 1 1 0 0)))

(defun index-only-test-pull (table path callback)
  (let* ((relation (list :table table :path path :columns (pg-class-columns table) :offset 0 :width 2))
         (relations (list relation))
         (node (select-scan-plan-form 0 relation path t))
         (*active-query-plan* (%make-query-plan :physical node))
         (*sql-open-iterators* (make-sql-iterator-registry))
         (*iterator-index-scan-domain-p* t)
         (*query-plan-instrumentation-p* :rows)
         (metadata (make-plan-node-metadata)))
    (setf (gethash node (query-plan-metadata *active-query-plan*)) metadata)
    (call-with-select-index-lease-domain
     (query-plan-index-relfilenodes *active-query-plan* relations)
     (lambda ()
       (let ((iterator (make-select-scan-iterator node relations)))
         (unwind-protect
              (loop for row = (sql-iterator-next iterator) while row
                    when (eq (funcall callback row) :stop) return nil)
           (close-sql-iterator iterator)))))
    (plan-node-metadata-index-only-stats metadata)))

(defun check-index-only-scan (table path snapshot route action)
  (let ((rows nil))
    (flet ((see (row)
             (push (copy-seq row) rows)
             (when (null (rest rows))
               (case action
                 (:park (detach-select-index-scans 4096))
                 (:limit :stop)))))
      (let ((stats (ecase route
                     (:pull (index-only-test-pull table path #'see))
                     (:push (let ((stats (make-index-only-stats)))
                              (scan-select-index table path snapshot
                                                 (lambda (tuple) (see (htup-values tuple))) nil stats)
                              stats)))))
        (let ((expected (loop for i from 1 to 96
                              when (and (not (zerop (mod i 11))) (= (mod i 3) 1))
                                collect (vector i 1))))
          (when (eq action :limit) (setf expected (list (first expected))))
          (rove:ok (equalp expected (nreverse rows)))
          (let ((returns (if action 1 (count-if (lambda (row) (<= (svref row 0) 48)) expected))))
            (rove:ok (= returns (index-only-stats-returns stats)))
            (rove:ok (= (- (length expected) returns) (index-only-stats-heap-fetches stats)))
            (rove:ok (= 1 (index-only-stats-vm-reads stats)))
            (rove:ok (= (cond ((eq action :limit) 0)
                              ((eq action :park) 2)
                              (t 1))
                        (index-only-stats-heap-reads stats)))))))))

(rove:deftest index-only-both-executors
    (call-with-bitmap-heap
     (lambda (table path)
       (let ((index (make-index-object 1962 "idx" table '(2) :include-columns '(1))))
         (initialize-index-storage index)
         (build-index-entries index table :detached-p t :removal-horizon 3)
         (setf (pg-index-valid-p index) t (select-scan-path-index path) index
               (select-scan-path-kind path) :index-only-scan)
         (let ((*wal-ready* t))
           (with-statement-snapshot (snapshot (lambda (token)
                                                (register-active-snapshot *current-snapshot* token)))
             (visibilitymap-mark-visible 1960 0)
             (dolist (route '(:push :pull))
               (dolist (action '(nil :limit :park))
                 (check-index-only-scan table path snapshot route action)
                 (rove:ok (null *btree-read-leases*))
                 (rove:ok (null *select-index-scans*))))))))
     2))

(rove:deftest synchronous-index-cursor-restores-domain-after-key-evaluation
    (call-with-bitmap-heap
     (lambda (table path)
       (let* ((node (pg-index-relfilenode (select-scan-path-index path)))
              (domain (make-select-index-lease-domain :nodes (list node)))
              (*select-index-lease-domain* domain)
              (keys 0) (nodes 0) (restored nil) (scoped nil))
         (call-with-select-index-lease-group
          domain
          (lambda ()
            (let* ((outer (covering-select-index-lease-group domain))
                   (original (cdar (select-index-lease-group-leases outer))))
              (flet ((park ()
                       (incf keys)
                       (release-btree-read-lease original)
                       (select-scan-index-key table path nil)))
                (rove:ok
                 (equal '(0 . 1)
                        (catch 'first-tid
                          (with-select-btree-cursor (cursor lease) ((park) (progn (incf nodes) node))
                            (let ((group (covering-select-index-lease-group domain)))
                              (setf restored (cdar (select-index-lease-group-leases group))
                                    scoped lease)
                              (rove:ok (and (not (eq group outer))
                                            (btree-read-lease-active-p restored)
                                            (btree-read-lease-active-p lease)))
                              (throw 'first-tid (select-index-cursor-next-tid cursor)))))))
                (rove:ok (and (= keys nodes 1) (not (btree-read-lease-active-p original))))
                (rove:ok (and restored scoped
                              (not (btree-read-lease-active-p restored))
                              (not (btree-read-lease-active-p scoped))))
                (rove:ok (null (covering-select-index-lease-group domain)))))))))
     2))

(rove:deftest dml-expressions-release-both-index-lease-generations
    (call-with-bitmap-heap
     (lambda (table path)
       (declare (ignore table))
       (let* ((node (pg-index-relfilenode (select-scan-path-index path)))
              (domain (make-select-index-lease-domain :nodes (list node)))
              (*select-index-lease-domain* domain))
         (dolist (exit '(:normal :throw))
           (call-with-select-index-lease-group
            domain
            (lambda ()
              (let* ((group (covering-select-index-lease-group domain))
                     (outer (cdar (select-index-lease-group-leases group)))
                     (inner (make-btree-read-lease :lock-state (btree-read-lease-lock-state outer)
                                                   :thread sb-thread:*current-thread*))
                     (*btree-read-leases* *btree-read-leases*)
                     (*select-index-lease-groups* *select-index-lease-groups*))
                (unwind-protect
                     (let ((result
                             (multiple-value-list
                              (catch 'stop
                                (with-dml-expression-evaluation
                                  (rove:ok (not (btree-read-lease-active-p outer)))
                                  (acquire-btree-read-lease inner)
                                  (push inner *btree-read-leases*)
                                  (push (make-select-index-lease-group
                                         :domain domain :leases (list (cons node inner)))
                                        *select-index-lease-groups*)
                                  (rove:ok (btree-read-lease-active-p inner))
                                  (when (eq exit :throw) (throw 'stop (values :throw 7)))
                                  (values :normal 9))))))
                       (rove:ok (equal result (if (eq exit :throw) '(:throw 7) '(:normal 9))))
                       (rove:ok (not (btree-read-lease-active-p inner))))
                  (release-btree-read-lease inner))))))))
     2))

(rove:deftest synchronous-index-null-key-skips-domain-and-node
    (let ((calls 0)
          (nodes 0)
          (*select-index-lease-domain* (make-select-index-lease-domain :nodes nil)))
      (rove:ok (equal '(0 :empty)
                      (multiple-value-list
                       (with-select-btree-cursor (cursor lease)
                           ((progn (incf calls) nil) (incf nodes) (values 0 :empty))
                         (list cursor lease)))))
      (rove:ok (and (= calls 1) (zerop nodes)))))

(rove:deftest index-only-push-vm-miss-rechecks-lost-lease
    (call-with-bitmap-heap
     (lambda (table path)
       (let* ((index (make-index-object 1962 "idx" table '(2) :include-columns '(1)))
              (original-open (symbol-function 'open-index-only-visibility))
              (original-acquire (symbol-function 'buf-acquire-read-page))
              (original-leaf (symbol-function 'btree-scan-current-values))
              (proof nil)
              (leaf-reads 0)
              (heap-acquisitions 0)
              (rows nil))
         (initialize-index-storage index)
         (build-index-entries index table :detached-p t :removal-horizon 3)
         (setf (pg-index-valid-p index) t
               (select-scan-path-index path) index
               (select-scan-path-kind path) :index-only-scan)
         (let ((*wal-ready* t))
           (with-statement-snapshot (snapshot (lambda (token)
                                                (register-active-snapshot *current-snapshot* token)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'open-index-only-visibility)
                          (lambda (&rest arguments)
                            (setf proof (apply original-open arguments))))
                    (setf (symbol-function 'buf-acquire-read-page)
                          (lambda (&rest arguments)
                            (let ((page (apply original-acquire arguments)))
                              (when (and page proof
                                         (eql (second arguments) (pg-class-relfilenode table))
                                         (null (fourth arguments)))
                                (incf heap-acquisitions)
                                (release-btree-read-lease (index-only-visibility-lease proof)))
                              page)))
                    (setf (symbol-function 'btree-scan-current-values)
                          (lambda (&rest arguments)
                            (incf leaf-reads)
                            (apply original-leaf arguments)))
                    (let ((stats (make-index-only-stats)))
                      (scan-select-index
                       table path snapshot
                       (lambda (tuple)
                         (push (copy-seq (htup-values tuple)) rows)
                         :stop)
                       nil stats)
                      (rove:ok (= 1 heap-acquisitions))
                      (rove:ok (zerop leaf-reads))
                      (rove:ok (= 1 (index-only-stats-heap-reads stats)))
                      (rove:ok (zerop (index-only-stats-returns stats)))
                      (rove:ok (equalp (list (vector 1 1)) rows))
                      (rove:ok (null *btree-read-leases*))))
               (setf (symbol-function 'open-index-only-visibility) original-open
                     (symbol-function 'buf-acquire-read-page) original-acquire
                     (symbol-function 'btree-scan-current-values) original-leaf))))))
     2))
