;;;; Native BRIN min/max, physical range map and candidate checks.

(in-package #:pg)

(cl-spec:defproperty brin-filter-keeps-witnesses
    ((x (range integer -9223372036854775808 9223372036854775807))
     (y (range integer -9223372036854775808 9223372036854775807))
     (probe (range integer -9223372036854775808 9223372036854775807))
     (mask (range integer 0 7)))
  (:about brin-consistent-p)
  (:trials (:normal 1024))
  (let ((built (make-brin-summary))
        (delta (make-brin-summary :building-p t))
        (values nil))
    (loop for i from 0
          for item in (list x y +null+)
          when (logbitp i mask)
            do (push item values)
               (brin-add-value (if (zerop i) built delta) item))
    (let ((all (brin-merge-summary built delta))
          (numbers (remove +null+ values)))
      (and (eql (if numbers (reduce #'min numbers) nil) (brin-summary-minimum all))
           (eql (if numbers (reduce #'max numbers) nil) (brin-summary-maximum all))
           (eq (logbitp 2 mask) (brin-consistent-p all '((:is-null))))
           (eq (not (null numbers)) (brin-consistent-p all '((:not-null))))
           (loop for datum in (list x y probe)
                 always
                 (loop for op in (list #'< #'<= #'= #'>= #'>) for strategy from 1
                       for keys = (list (cons strategy datum))
                       for possible = (brin-consistent-p all keys)
                       for witness = (some (lambda (n) (funcall op n datum)) numbers)
                       always (and (brin-consistent-p nil keys) (brin-consistent-p delta keys)
                                   (if (and (= strategy 3) (not witness))
                                       (eq possible (and numbers
                                                         (<= (reduce #'min numbers) datum (reduce #'max numbers))))
                                       (eq possible witness)))))))))

(rove:deftest brin-minmax-widening-and-nulls
    (unit-check-property 'brin-filter-keeps-witnesses :seed 2401 :profile :normal :expected-trials 1024)
  (dolist (width '(16 32 64))
    (let* ((lo (- (ash 1 (1- width))))
           (hi (lognot lo))
           (summary (make-brin-summary)))
      (rove:ng (brin-consistent-p summary '((:is-null))))
      (rove:ng (brin-consistent-p summary '((:not-null))))
      (rove:ok (brin-add-value summary +null+))
      (rove:ng (brin-add-value summary +null+))
      (rove:ng (brin-consistent-p summary '((3 . 0))))
      (rove:ok (brin-add-value summary hi))
      (rove:ok (brin-add-value summary lo))
      (rove:ng (brin-add-value summary 0))
      (rove:ok (brin-consistent-p summary '((:is-null))))
      (rove:ok (brin-consistent-p summary '((:not-null) (4 . 0) (1 . 2))))
      (rove:ng (brin-consistent-p summary (list (cons 1 lo))))
      (rove:ng (brin-consistent-p summary (list (cons 5 hi))))
      (rove:ok (brin-consistent-p summary (list (cons 2 lo) (cons 4 hi)))))))

(defun call-with-test-brin (function)
  (call-with-wal-scan-test-files
   nil 0
   (lambda ()
     (with-test-wal-env ()
       (let* ((*btree-mutation-generations* (make-hash-table))
              (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 50 :curcid 1))
              (index (make-pg-index :method :brin :columns '(1) :opclass 10099
                                    :pages-per-range 2 :relfilenode 2401))
              (columns (vector (make-pg-column :attnum 1 :name "v" :type :int8 :typmod -1)))
              (table (make-pg-class :relfilenode 2402 :columns columns)))
         (unwind-protect
              (progn
                (initialize-index-storage index)
                (smgr-create 2402)
                (funcall function index table))
           (smgr-close-all)))))))

(defun brin-test-extend (table block values)
  (let ((page (page-init))
        (node (pg-class-relfilenode table)))
    (loop for value in values for slot from 1
          for tuple = (form-heap-tuple (if (vectorp value) value (vector value)) (pg-class-columns table) +frozen-xid+ 0 0 block slot)
          do (unless (page-add-item page tuple) (error "invalid BRIN test fixture")))
    (smgr-extend node (wal-stamp-page page 99 node block))))

(rove:deftest brin-map-page-checks-identity-and-state
    (let* ((index (make-pg-index :method :brin :opclass 10099 :relfilenode 2403))
           (page (brin-new-page index 1))
           (last (1- +brin-slots-per-page+))
           (summary (make-brin-summary :building-p t :has-nulls-p t
                                       :minimum -9223372036854775808 :maximum 9223372036854775807)))
      (rove:ok (= 128 (brin-pages-per-range index)))
      (rove:ok (eq page (brin-check-page index 1 page)))
      (rove:ok (signals-sqlstate-p "XX001" (brin-check-page index 2 page)))
      (setf (pg-index-opclass index) 10102)
      (rove:ok (signals-sqlstate-p "XX001" (brin-check-page index 1 page)))
      (setf (pg-index-opclass index) 10099 (pg-index-pages-per-range index) 8)
      (rove:ok (signals-sqlstate-p "XX001" (brin-check-page index 1 page)))
      (brin-store-summary page last summary)
      (rove:ok (equalp summary (brin-page-summary page last)))
      (let ((scratch (make-brin-summary)))
        (rove:ok (eq scratch (brin-page-summary page last scratch)))
        (rove:ok (equalp summary scratch))
        (brin-store-summary page 1 (make-brin-summary))
        (rove:ok (eq scratch (brin-page-summary page 1 scratch)))
        (rove:ok (equalp scratch (make-brin-summary)))
        (rove:ng (brin-page-summary page 2 scratch)))
      (rove:ok (signals-sqlstate-p "XX001" (brin-page-summary page (+ last +brin-slots-per-page+))))
      (brin-store-summary page last nil)
      (rove:ng (brin-page-summary page last))
      (page-set-u32 page (brin-slot-offset last) 3)
      (rove:ok (signals-sqlstate-p "XX001" (brin-page-summary page last)))))

(rove:deftest brin-build-reopens-ranges-across-map-pages
    (call-with-test-brin
     (lambda (index table)
       (let ((last (* 2 +brin-slots-per-page+)))
         (loop for block from 0 to last
               do (brin-test-extend table block
                                    (case block
                                      ((0 1) nil)
                                      ((2 3) (list +null+))
                                      (4 (list +null+ -455))
                                      (t (list block (- block))))))
         (build-index-entries index table :detached-p t :removal-horizon 3)
         (smgr-close-all)
         (rove:ok (pg-index-valid-p index))
         (call-with-btree-relation-read-lock
          (pg-index-relfilenode index)
          (lambda ()
            (rove:ok (= 3 (buf-nblocks (brin-check-meta index))))
            (rove:ok (equalp (make-brin-summary) (brin-read-summary index 0)))
            (rove:ok (equalp (make-brin-summary :has-nulls-p t) (brin-read-summary index 1)))
            (rove:ok (equalp (make-brin-summary :minimum -455 :maximum 5 :has-nulls-p t)
                             (brin-read-summary index 2)))
            (rove:ok (loop for range from 3 to +brin-slots-per-page+
                           for high = (min last (1+ (* 2 range)))
                           always (equalp (make-brin-summary :minimum (- high) :maximum high)
                                          (brin-read-summary index range))))
            (rove:ng (brin-read-summary index (1+ +brin-slots-per-page+)))
            (rove:ng (brin-read-summary index (* 2 +brin-slots-per-page+)))))))))

(rove:deftest brin-bitmap-caps-stale-range-at-heap-extent
    (call-with-test-brin
     (lambda (index table)
       (dotimes (block 2) (brin-test-extend table block (list block)))
       (let* ((method (index-access-method :brin))
              (original (index-am-next method))
              (owner (make-tbm-owner table *current-snapshot* 2))
              (map (tbm-create owner 4096))
              (path (make-select-scan-path :kind :index-scan :index index))
              (calls 0))
         (unwind-protect
              (progn
                (setf (index-am-next method)
                      (lambda (cursor)
                        (declare (ignore cursor))
                        (when (zerop (prog1 calls (incf calls)))
                          (values 0 4))))
                (rove:ok (= 2 (bitmap-collect-lossy map path)))
                (rove:ok (= 2 (tid-bitmap-count map)))
                (rove:ok (null (nth-value 0 (tbm-next-page map 2)))))
           (setf (index-am-next method) original)
           (tbm-close map))))))

(rove:deftest brin-widens-pending-and-retries-interruptions
    (call-with-test-brin
     (lambda (index table)
       (let* ((node (pg-index-relfilenode index))
              (far (* 2 +brin-slots-per-page+)))
         (dotimes (block 7)
           (brin-test-extend table block (list block (- block))))
         (with-btree-relation-lock (node)
           (brin-insert-unlocked index 10 0 1)
           (brin-insert-unlocked index +null+ 1 1)
           (brin-insert-unlocked index -42 (* 2 far) 1))
         (rove:ok (= 2 (buf-nblocks node)))
         (rove:ok (= 2 (brin-summarize-ranges index table nil 3 :complete-only t)))
         (rove:ng (brin-read-summary index 3))
         (rove:ok (= 1 (brin-summarize-ranges index table 7 3)))
         (brin-desummarize-range index 0)
         (brin-desummarize-range index 2)
         (let ((pending (brin-begin-summaries index 0 4)))
           (rove:ng (svref pending 1))
           (brin-collect-summaries index table 0 pending 3)
           (with-btree-relation-lock (node)
             (brin-insert-batch-unlocked
              index (vector 0 101 0 102 0 -99 0 +null+ 0 -444 0 -98) 1 2
              '((5 . 3) (3 . 3) (0 . 3) (4 . 4) (20 . 1) (5 . 4))))
           (rove:ok (brin-summary-building-p (brin-read-summary index 2)))
           (rove:ng (brin-read-summary index 10))
           (rove:ok (= 2 (brin-finish-summaries index 0 pending)))
           (rove:ok (equalp (make-brin-summary :minimum -99 :maximum 1)
                            (brin-read-summary index 0)))
           (rove:ok (equalp (make-brin-summary :minimum -3 :maximum 102)
                            (brin-read-summary index 1)))
           (rove:ok (equalp (make-brin-summary :minimum -98 :maximum 101 :has-nulls-p t)
                            (brin-read-summary index 2))))
         (brin-desummarize-range index 3)
         (brin-begin-summaries index 3 4)
         (smgr-close-all)
         (rove:ok (brin-consistent-p (brin-read-summary index 3) '((3 . 6))))
         (rove:ok (= 1 (brin-summarize-ranges index table nil 3)))
         (rove:ok (equalp (make-brin-summary :minimum -6 :maximum 6)
                          (brin-read-summary index 3)))
         (rove:ok (brin-begin-summaries index far (1+ far)))
         (smgr-close-all)
         (rove:ng (brin-read-summary index (1- far)))
         (rove:ok (brin-summary-building-p (brin-read-summary index far)))))))

(rove:deftest brin-vacuum-stops-before-map-edits-and-at-writer-admission
    (call-with-test-brin
     (lambda (index table)
       (let* ((node (pg-index-relfilenode index))
              (state (btree-relation-lock node))
              (mutex (btree-relation-lock-state-mutex state))
              (commit (symbol-function 'vacuum-commit-maintenance))
              (publications nil))
         (dotimes (block 2) (brin-test-extend table block (list block)))
         (build-index-entries index table :detached-p t :removal-horizon 3)
         (flet ((cleanup (stop)
                  (let ((*vacuum-stop-requested-p* stop))
                    (catch 'stop-autovacuum (brin-vacuum-cleanup index table 3)))))
           (unwind-protect
                (progn
                  (setf (symbol-function 'vacuum-commit-maintenance)
                        (lambda ()
                          (push (if (or (sb-thread:holding-mutex-p mutex)
                                        (btree-relation-lock-state-writer-owner state))
                                    :locked :released)
                                publications)))
                  ;; No missing ranges, so no heap walk can observe this stop.
                  (rove:ok (eq :stopped (cleanup (lambda () (not (sb-thread:holding-mutex-p mutex))))))
                  (brin-desummarize-range index 0)
                  ;; Stop only once, on admission for the final publication.
                  (let ((calls 0))
                    (rove:ok (eq :stopped
                                 (cleanup (lambda ()
                                            (and (sb-thread:holding-mutex-p mutex)
                                                 (= 2 (incf calls)))))))
                    (rove:ok (= 2 calls)))
                  (rove:ok (equal '(:released :released) publications)))
             (setf (symbol-function 'vacuum-commit-maintenance) commit)))
         (let ((pending (brin-read-summary index 0)))
           (rove:ok (and pending (brin-summary-building-p pending)))
           (rove:ok (brin-consistent-p pending '((3 . 999)))))
         (rove:ok (= 1 (brin-vacuum-cleanup index table 3)))
         (rove:ok (equalp (make-brin-summary :minimum 0 :maximum 1)
                          (brin-read-summary index 0)))))))

(rove:deftest brin-cursor-and-callback-return-candidate-blocks
    (call-with-test-brin
     (lambda (index table)
       (dotimes (block 8) (brin-test-extend table block (list block)))
       (build-index-entries index table :detached-p t :removal-horizon 3)
       (loop for block from 8 to 10 do (brin-test-extend table block (list block)))
       (brin-desummarize-range index 1)
       (brin-begin-summaries index 1 2)
       (let* ((path (make-select-scan-path :kind :index-scan :index index :key '((3 . 5))))
              (visited nil))
         ;; Open in the middle of a range. Block four belongs to a
         ;; different summary, even though the cursor began at three.
         (let ((scan (brin-open-scan index '((3 . 7)) 3 8)))
           (unwind-protect
                (rove:ok (equal '((3 4) (6 8))
                                (loop for (first past) = (multiple-value-list (brin-next-range scan))
                                      while first collect (list first past))))
             (brin-close-scan scan)))
         (let ((window (make-smgr-read-window (make-page) 11 t)))
           (multiple-value-bind (pull retire) (make-index-block-puller path 11 window)
             (unwind-protect
                  (rove:ok (equal '((2 4) (3 4) (4 6) (5 6) (8 10) (9 10) (10 11))
                                  (loop for block = (funcall pull) while block
                                        collect (list block (smgr-read-window-block-limit window)))))
               (funcall retire))))
         (multiple-value-bind (pull retire) (make-lossy-index-puller path 11)
           (unwind-protect
                (rove:ok (equal '((2 4) (4 6) (8 10) (10 11))
                                (loop for (first past) = (multiple-value-list (funcall pull))
                                      while first collect (list first past))))
             (funcall retire)))
         (scan-select-path table 2402 path *current-snapshot*
                           (lambda (tuple) (push (aref (htup-values tuple) 0) visited)))
         (rove:ok (equal '(2 3 4 5 8 9 10) (nreverse visited)))
         (let ((calls 0))
           (scan-select-path table 2402 path *current-snapshot*
                             (lambda (tuple) (declare (ignore tuple)) (incf calls) :stop))
           (rove:ok (= 1 calls)))
         ;; Fill the first chunk, then change a later slot on the same
         ;; map page. A new lease must see the empty summary for 600–601
         ;; and still return the unsummarized tail beyond the map.
         (multiple-value-bind (pull retire) (make-index-block-puller path 1507)
           (unwind-protect
                (progn
                  (rove:ok (= 2 (funcall pull)))
                  (brin-finish-summaries index 300 (brin-begin-summaries index 300 301))
                  (rove:ok (equal (append '(3 4 5)
                                          (loop for i from 8 below 600 collect i)
                                          (loop for i from 602 below 1507 collect i))
                                  (loop for block = (funcall pull) while block collect block))))
             (funcall retire)))))))

(rove:deftest brin-scalar-reduction-rechecks-inline-and-null-layouts
    (call-with-test-brin
     (lambda (index table)
       (let* ((qual '(:and (:binop ">=" (:col 2 :type :int8) (:const -7 :type :int4))
                      (:binop "<" (:col 2 :type :int8) (:const 0 :type :int8))))
              (keys '((4 . -7) (1 . 0)))
              (path (make-select-scan-path :kind :index-scan :qual qual :index index :key keys))
              (scan (list :index-scan 0 2402 2401 qual keys))
              (relations (list (list :table table :path path)))
              (payload (make-string 127 :initial-element #\x)))
         (setf (pg-class-columns table) (vector (make-pg-column :attnum 1 :name "p" :type :varchar :typmod -1)
                                                (make-pg-column :attnum 2 :name "v" :type :int8 :typmod -1))
               (pg-class-oid table) 2402
               (pg-index-oid index) 2401
               (pg-index-table-oid index) 2402
               (pg-index-columns index) '(2))
         (brin-test-extend table 0 (list (vector payload -8) (vector payload -7) (vector "" 0)))
         (brin-test-extend table 1 (list (vector +null+ -2) (vector payload +null+)))
         (brin-test-extend table 2 (list (vector "skip" 1)))
         (build-index-entries index table :detached-p t :removal-horizon 3)
         (let ((iterator (make-scalar-heap-reduction (list :filter qual scan) relations)))
           (unwind-protect
                (progn
                  (rove:ok (= 2 (sql-iterator-next iterator)))
                  (rove:ng (nth-value 1 (sql-iterator-next iterator))))
             (close-sql-iterator iterator)))))))

(rove:deftest brin-keys-respect-sql-order
    (dolist (type '(:date :timestamp :timestamptz))
      (dolist (subtype '(:date :timestamp :timestamptz :int8))
        (let ((key (brin-filter-key type (list 1 ">=" 123 subtype))))
          (rove:ok (equal key (when (eq type subtype) '(4 . 123)))))))
  (rove:ok (equal (brin-filter-key :int2 '(1 "<=" 9223372036854775807 :int8))
                  '(2 . 9223372036854775807)))
  (rove:ng (brin-filter-key :int8 (list 1 "=" +null+ :int8)))
  (rove:ok (eql 4900 (simple-equality-constant '(:cast (:const 4900 :type :int4) :type :int8))))
  (rove:ng (nth-value 1 (simple-equality-constant '(:cast (:const 33000 :type :int4) :type :int2))))
  (rove:ng (planner-constant-filter-term
            '(:binop "=" (:col 1 :type :int8) (:parameter 1 :type :int8)))))
