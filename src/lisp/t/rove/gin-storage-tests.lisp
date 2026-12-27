;;;; Native entry trees, posting trees, and heap TID stream order.

(in-package #:pg)

(defun call-with-test-gin (function)
  (call-with-wal-scan-test-files
   nil 0
   (lambda ()
     (with-test-wal-env ()
       (let* ((*btree-split-generations* (make-hash-table))
              (index (make-pg-index :method :gin :opclass 10091 :relfilenode 1903)))
         (unwind-protect
              (progn
                (initialize-index-storage index)
                (funcall function index))
           (smgr-close-all)))))))

(defun gin-test-read (index query &optional (after 0))
  (call-with-btree-relation-read-lock
   (pg-index-relfilenode index)
   (lambda ()
     (let ((cursor (gin-open-scan index query after)))
       (loop for tid = (gin-next-tid cursor) while tid collect tid)))))

(defun gin-test-key (i)
  (jsonb-gin-text-token 1 (format nil "~100,'0d" i)))

(rove:deftest gin-posting-promotion-preserves-tid-order
    (call-with-test-gin
     (lambda (index)
       (let* ((node (pg-index-relfilenode index))
              (terms #("hot" "cold" "hot"))
              (hot (jsonb-gin-text-token 1 "hot"))
              (cold (jsonb-gin-text-token 1 "cold"))
              (query (jsonb-gin-query "?" "hot"))
              (all (loop for i from 1 to 6700 collect (btree-tid-key i 1)))
              (thirds (loop for i from 3 to 6700 by 3 collect (btree-tid-key i 1))))
         (flet ((insert (key tids)
                  (with-btree-relation-lock (node)
                    (gin-insert-groups-unlocked index (list (cons key (copy-list tids)))))))
           (insert hot (subseq all 0 3))
           (rove:ok (= 2 (buf-nblocks node)))
           (rove:ok (equal (subseq all 0 3) (gin-test-read index query)))
           (insert hot (loop for tid in (nthcdr 3 all) by #'cddr collect tid))
           (rove:ok (> (buf-nblocks node) 4))
           ;; Recycled blocks can arrive before the first split separator.
           (insert hot (loop for tid in (nthcdr 4 all) by #'cddr collect tid))
           (insert cold thirds)
           (smgr-close-all)
           (rove:ok (equal all (gin-test-read index query)))
           (rove:ok (equal thirds (gin-test-read index (jsonb-gin-query "?&" terms))))
           (rove:ok (equal all (gin-test-read index (jsonb-gin-query "?|" terms))))
           (rove:ok (equal (nthcdr 3000 all) (gin-test-read index query (nth 2999 all))))
           (rove:ok (null (gin-test-read index (jsonb-gin-query "?&" #("hot" "missing")))))
           (rove:ok (equal thirds (gin-test-read index (jsonb-gin-query "?|" #("missing" "cold")))))
           (let ((foreign (copy-pg-index index)))
             (setf (pg-index-opclass foreign) 10105)
             (rove:ok (signals-sqlstate-p "XX001" (gin-test-read foreign query)))))))))

(rove:deftest gin-entry-splits-preserve-every-token
    (call-with-test-gin
     (lambda (index)
       (let ((node (pg-index-relfilenode index)))
         (with-btree-relation-lock (node)
           (loop for start from 0 below 6400 by 64
                 do (gin-insert-groups-unlocked
                     index (loop for j from start below (+ start 64)
                                 for i = (mod (* j 37) 6400)
                                 collect (list (gin-test-key i) (btree-tid-key i 2))))))
         (smgr-close-all)
         (rove:ok (> (buf-nblocks node) 90))
         (rove:ok (loop for i below 6400
                        for query = (make-gin-query :and (list (gin-test-key i)))
                        always (equal (list (btree-tid-key i 2)) (gin-test-read index query))))))))

(rove:deftest gin-build-reopens-bounded-token-runs
    (call-with-test-gin
     (lambda (index)
       (let* ((columns (vector (make-pg-column :attnum 1 :name "v" :type :jsonb :typmod -1)))
              (table (make-pg-class :relfilenode 1904 :columns columns))
              (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 50 :curcid 1))
              (expected nil))
         (setf (pg-index-columns index) '(1)
               (gethash "work_mem" (backend-settings *backend*)) 64)
         (smgr-create 1904)
         (dotimes (block 55)
           (let ((page (page-init)))
             (loop for slot from 1 to 48
                   for value = (cond ((= slot 1) +null+)
                                     ((= slot 2) (sql-jsonb-input "{}"))
                                     (t (sql-jsonb-input (format nil "{\"a\":[\"x\",\"x\",~d]}" slot))))
                   for tuple = (form-heap-tuple (vector value) columns +frozen-xid+ 0 0 block slot)
                   do (unless (page-add-item page tuple) (error "invalid GIN heap fixture"))
                      (when (> slot 2) (push (btree-tid-key block slot) expected)))
             (smgr-extend 1904 (wal-stamp-page page 99 1904 block))))
         (build-index-entries index table :detached-p t :removal-horizon 3)
         (smgr-close-all)
         (rove:ok (pg-index-valid-p index))
         (rove:ok (equal (nreverse expected)
                         (gin-test-read index (jsonb-gin-query "?" "a"))))
         (rove:ok (equal (loop for block below 55 collect (btree-tid-key block 10))
                         (gin-test-read index (jsonb-gin-query "@>" (sql-jsonb-input "{\"a\":[10.00]}")))))))))
