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
       (let* ((*btree-split-generations* (make-hash-table))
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
          for tuple = (form-heap-tuple (vector value) (pg-class-columns table) +frozen-xid+ 0 0 block slot)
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
