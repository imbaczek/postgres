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
           (rove:ok (null (open-index-only-visibility table index snapshot nil)))
           (rove:ok (null (open-index-only-visibility table index (copy-snapshot snapshot) lease)))
           (call-with-btree-relation-read-lease
            (+ 100 (pg-index-relfilenode index))
            (lambda (other)
              (rove:ok (null (open-index-only-visibility table index snapshot other)))))
           (let ((proof (open-proof)))
             (unwind-protect
                  (progn
                    (rove:ok (index-only-page-visible-p proof 0))
                    (rove:ok (index-only-page-visible-p proof 1))
                    (rove:ok (= 1 (index-only-visibility-reads proof)))
                    (rove:ok (not (index-only-page-visible-p proof 2)))
                    (rove:ok (not (index-only-page-visible-p proof +vm-heap-blocks-per-page+)))
                    (rove:ok (= 2 (index-only-visibility-reads proof)))
                    (let ((*physical-recovery-state* '(:standby t)))
                      (rove:ok (not (index-only-page-visible-p proof 0))))
                    (let ((*current-snapshot* (copy-snapshot snapshot)))
                      (rove:ok (not (index-only-page-visible-p proof 0))))
                    (let ((*wal-storage-incarnation* (list :new)))
                      (rove:ok (not (index-only-page-visible-p proof 0))))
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
         (let ((proof (open-index-only-visibility table index snapshot lease)))
           (unwind-protect
                (progn
                  (rove:ok (not (index-only-page-visible-p proof 0)))
                  (rove:ok (= 1 (index-only-visibility-reads proof))))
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

(defun index-only-value-roundtrip-p (k n mask)
  (let* ((table (index-only-test-table :int4 :text :bytea :int8))
         (index (make-index-object 1903 "idx" table '(1) :include-columns '(4 2 3)))
         (text (make-string n :initial-element #\λ))
         (bytes (make-array n :element-type '(unsigned-byte 8) :initial-element (mod k 256)))
         (row (vector k text bytes (* 65539 k))))
    (dotimes (i 4)
      (when (logbitp i mask) (setf (aref row i) +null+)))
    (let ((decoded (index-only-leaf-roundtrip table index row)))
      (and (equalp row decoded) (equal (svref row 1) (svref decoded 1))))))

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
           (columns (index-tuple-columns index table))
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
             (tuple (btree-return-tuple (caar survivors)))
             (values (deform-index-return-tuple tuple 0 (length tuple) columns)))
        (rove:ok (equalp (cdr entries) survivors))
        (rove:ok (equalp values (vector b "second")))
        (rove:ok (not (equalp a b))))))

(rove:deftest index-only-reversible-key
    (let* ((table (index-only-test-table :int8 :text :bytea :int4 :bool :timestamp :int2 :oid :uuid :oid8))
           (columns (pg-class-columns table))
           (row (vector -9223372036854775808 "aλ"
                        (make-array 6 :element-type '(unsigned-byte 8) :initial-contents '(0 127 0 0 255 0))
                        2147483647 nil +null+ -32768 4294967295
                        (sql-uuid-from-octets (make-array 16 :element-type '(unsigned-byte 8) :initial-element 65))
                        18446744073709551615))
           (index (make-index-object 1903 "idx" table '(1 2 3 4 5 6 7 8 9 10)))
           (key (index-row-storage-key index table (index-values index row) row))
           (decoded (btree-return-key-values key 0 (length key) columns)))
      (rove:ok (eq :key-v1 (pg-index-leaf-format index)))
      (rove:ok (rove:signals (btree-return-key-values key 0 (1- (length key)) columns) 'pg-error))
      (fill key 0)
      (rove:ok (equalp row decoded))))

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

(rove:deftest index-only-mixed-key
    (let* ((table (index-only-test-table :int4 :numeric :text :int8))
           (number (sql-cast-value "-1.2300" :text :numeric -1)))
      (dolist (keys '((2 3 1) (3 1 2) (1 2 3)))
        (let ((index (make-index-object 1903 "idx" table keys :include-columns '(4))))
          (rove:ok (equal '(2 4) (map 'list #'pg-column-attnum (index-tuple-columns index table))))
          (dolist (n (list number +null+ :numeric-nan))
            (let ((row (vector -42 n (make-string 8000 :initial-element #\x) 5)))
              (rove:ok (equalp row (index-only-leaf-roundtrip table index row)))))))))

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
         (= (signum (key-compare ka kb)) (if (plusp delta) -1 1)))))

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

(defun index-only-closed-demand-p (projection filter order included)
  (let* ((*wal-ready* t)
         (table (index-only-test-table :int4 :int4 :int4 :int4))
         (index (make-index-object 1903 "idx" table '(1)
                                   :include-columns (loop for i from 2 to 4
                                                          when (logbitp (- i 2) included) collect i))))
    (setf (pg-class-vacuum-page-estimate table) '(1902 0d0 1 1 2)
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

(defun index-only-test-pull (table path callback)
  (let* ((relation (list :table table :path path :columns (pg-class-columns table) :offset 0 :width 2))
         (relations (list relation))
         (node (select-scan-plan-form 0 relation path t))
         (*cte-active-plan* (%make-query-plan :physical node))
         (*sql-open-iterators* (make-sql-iterator-registry))
         (*iterator-index-scan-domain-p* t)
         (*query-plan-instrumentation-p* :rows)
         (metadata (make-plan-node-metadata)))
    (setf (gethash node (query-plan-metadata *cte-active-plan*)) metadata)
    (call-with-select-index-lease-domain
     (query-plan-index-relfilenodes *cte-active-plan* relations)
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
                              ((eq route :push) (- (length expected) returns))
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
