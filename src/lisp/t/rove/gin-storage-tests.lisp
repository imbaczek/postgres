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
         (let* ((path (make-select-scan-path :kind :index-scan :index index :key (jsonb-gin-query "?" "x")))
                (visited 0)
                (hits 0))
           (scan-select-path table 1904 path *current-snapshot*
                             (lambda (tuple)
                               (incf visited)
                               (when (sql-jsonb-exists-p (aref (htup-values tuple) 0) "x")
                                 (incf hits))))
           (rove:ok (= (length expected) visited))
           (rove:ok (zerop hits))
           (rove:ok (eq :stop
                        (scan-select-path table 1904 path *current-snapshot* (constantly :stop)))))
         (rove:ok (equal (nreverse expected)
                         (gin-test-read index (jsonb-gin-query "?" "a"))))
         (rove:ok (equal (loop for block below 55 collect (btree-tid-key block 10))
                         (gin-test-read index (jsonb-gin-query "@>" (sql-jsonb-input "{\"a\":[10.00]}")))))))))

(rove:deftest gin-duplicate-token-across-accumulator-flush
    (call-with-test-gin
     (lambda (index)
       (let* ((node (pg-index-relfilenode index))
              (items (make-array 1602))
              (values (vector (make-sql-jsonb items)))
              (key (jsonb-gin-text-token +gin-jsonb-key+ "repeated")))
         (setf (gethash "work_mem" (backend-settings *backend*)) 64
               (aref items 0) "repeated"
               (aref items 1601) "repeated")
         (loop for i from 1 to 1600 do (setf (aref items i) i))
         (with-btree-relation-lock (node)
           (gin-insert-batch-unlocked index values 0 1 (list (cons 5 1)))
           ;; Inspect the physical list. A TID scan skips equal TIDs.
           (let ((cursor (gin-open-posting node key 0)))
             (rove:ok (= +gin-tid-width+ (- (gin-posting-cursor-end cursor)
                                            (gin-posting-cursor-position cursor))))
             (rove:ok (= (btree-tid-key 5 1) (gin-posting-seek node cursor 1)))))))))

(rove:deftest gin-posting-branch-splits-reopen-at-any-fence
    (call-with-test-gin
     (lambda (index)
       (let* ((node (pg-index-relfilenode index))
              (key (jsonb-gin-text-token 1 "deep"))
              (query (jsonb-gin-query "?" "deep"))
              (limit 720000))
         (with-btree-relation-lock (node)
           (loop for start from 1 to limit by 12000
                 do (gin-insert-groups-unlocked
                     index (list (cons key (loop for i from start below (+ start 12000)
                                                 collect (btree-tid-key i 1)))))))
         (smgr-close-all)
         (call-with-btree-relation-read-lock
          node
          (lambda ()
            (let* ((entry (gin-descend node +gin-entry-root+ key))
                   (root (page-u32 entry (1+ (gin-item entry 1))))
                   (page (buf-read node root))
                   (child (buf-read node (page-u32 page (gin-item page 1)))))
              (rove:ok (= (gin-page-kind page) (gin-page-kind child) +gin-posting-branch+))
              (let ((cursor (gin-open-scan index query)))
                (rove:ok (loop for i from 1 to limit
                               always (eql (gin-next-tid cursor) (btree-tid-key i 1))))
                (rove:ok (null (gin-next-tid cursor)))))))
         (rove:ok (equal (gin-test-read index query (btree-tid-key (- limit 3) 2))
                         (loop for i from (- limit 2) to limit collect (btree-tid-key i 1))))))))

(cl-spec:defproperty gin-compact-posting-span
    ((first (range integer 0 510)) (width (range integer 0 512)) (step (range integer 1 36)))
  (:about gin-vacuum-survivors)
  (:trials (:normal 256))
  (let* ((page (gin-new-page +gin-posting-leaf+))
         (spare (make-page))
         (*wal-dirty-page-recycle-pool* (make-array 1 :fill-pointer 1 :initial-element spare))
         (high (min 511 (+ first width)))
         (deleted (loop for i from first to high by step collect (cons i 1)))
         (dead (make-btree-vacuum-dead-tids deleted))
         (expected (loop for i below 512 unless (assoc i deleted) collect (btree-tid-key i 1))))
    (dotimes (i 512)
      (btree-write-packed-tid page (gin-posting-position i) (btree-tid-key i 1)))
    (flet ((check (store low high reuse-p)
             (multiple-value-bind (copy count)
                 (gin-vacuum-survivors page +gin-posting-start+ 512 store nil low high)
               (and copy (eq reuse-p (eq copy spare)) (= (length expected) count)
                    (loop for i from 0 for key in expected
                          always (= key (gin-read-tid copy (gin-posting-position i))))))))
      (and (check dead first high t)
           (check (make-flat-btree-vacuum-dead-tids deleted) nil nil nil)
           (loop for i below 512
                 always (= (btree-tid-key i 1) (gin-read-tid page (gin-posting-position i))))))))

(rove:deftest gin-vacuum-prunes-inline-and-posting-leaves
    (unit-check-property 'gin-compact-posting-span :seed 1912 :profile :normal :expected-trials 256)
  (call-with-test-gin
   (lambda (index)
     (let* ((node (pg-index-relfilenode index))
            (key (jsonb-gin-text-token 1 "tree"))
            (small (jsonb-gin-text-token 1 "small"))
            (tree (jsonb-gin-query "?" "tree"))
            (inline (jsonb-gin-query "?" "small"))
            (tids (loop for i from 1 to 6000 collect (btree-tid-key i 2)))
            (dead (make-btree-vacuum-dead-tids (loop for i from 2 to 5999 collect (cons i 2)))))
       (with-btree-relation-lock (node)
         (gin-insert-groups-unlocked index (list (cons key tids) (cons small (subseq tids 0 18)))))
       (index-vacuum-delete-from-store index dead nil 2)
       (smgr-close-all)
       (rove:ok (equal (list (first tids) (car (last tids))) (gin-test-read index tree)))
       (rove:ok (equal (list (first tids)) (gin-test-read index inline)))
       ;; Reuse slots on a completely empty interior leaf and inline list.
       (with-btree-relation-lock (node)
         (gin-insert-unlocked index (sql-jsonb-input "[\"tree\",\"small\"]") 3200 2))
       (let ((both (jsonb-gin-query "?&" #("tree" "small"))))
         (rove:ok (equal (list (first tids) (btree-tid-key 3200 2)) (gin-test-read index both)))
         (rove:ok (equal (list (btree-tid-key 3200 2) (car (last tids)))
                         (gin-test-read index tree (first tids)))))))))

(rove:deftest gin-cancel-during-empty-container-extraction
    (with-test-wal-env ()
      (let ((value (make-sql-jsonb (make-array 2048 :initial-element #()))))
        (setf (backend-cancel-pending *backend*) t)
        (rove:ok (signals-sqlstate-p "57014" (jsonb-gin-tokens value)))
        (rove:ok (not (backend-cancel-pending *backend*))))))

(rove:deftest gin-disjoint-postings-honor-cancel-before-first-result
    (call-with-test-gin
     (lambda (index)
       (let* ((node (pg-index-relfilenode index))
              (query (jsonb-gin-query "?&" #("odd" "even"))))
         (with-btree-relation-lock (node)
           (gin-insert-groups-unlocked
            index (loop for token in (gin-query-tokens query)
                        for start from 1
                        collect (cons token (loop for i from start below 1600 by 2
                                                  collect (btree-tid-key i 1))))))
         (call-with-btree-relation-read-lock
          node
          (lambda ()
            (let ((cursor (gin-open-scan index query)))
              (setf (backend-cancel-pending *backend*) t)
              (rove:ok (signals-sqlstate-p "57014" (gin-next-tid cursor)))
              (rove:ok (not (backend-cancel-pending *backend*)))
              (rove:ok (every (lambda (input) (plusp (gin-posting-cursor-current input)))
                              (gin-scan-cursors cursor))))))))))
