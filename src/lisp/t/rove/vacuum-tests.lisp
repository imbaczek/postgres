;;;; vacuum-tests.lisp -- migrated unit regressions; run with pg-unit-tests.
(in-package #:pg)

(rove:deftest btree-vacuum-retries-a-leaf-insert-without-a-split
    (dolist (insert-p '(nil t))
      (call-with-queued-clog-test
       (lambda ()
         (let* ((*btree-mutation-generations* (make-hash-table))
                (rel 7321)
                (dead (encode-index-key '(10) '(:int4)))
                (live (encode-index-key '(20) '(:int4)))
                (passes 0))
           (btree-init rel)
           (with-write-lock
             (btree-insert rel dead 1 1))
           (let ((pages (buf-nblocks rel)))
             (btree-vacuum-delete-tids
              rel '((1 . 1))
              :after-page-function
              (lambda (node block)
                (when (and (= block (1- pages)) (= 1 (incf passes)) insert-p)
                  (with-write-lock
                    (btree-insert node live 2 1)))))
             (rove:ok (= pages (buf-nblocks rel)))
             (rove:ok (= (if insert-p 2 1) passes))
             (rove:ok (null (btree-search rel dead)))
             (rove:ok (equal (when insert-p '((2 . 1))) (btree-search rel live)))))))))

(rove:deftest visibilitymap-count-clips-bytes-and-map-pages
    (let* ((first (make-page))
           (second (make-page))
           (pages (vector first second))
           (names '(buf-nblocks buf-acquire-read-page))
           (saved (mapcar #'symbol-function names)))
      (setf (aref first +size-of-page-header+) #xe7
            (aref first (1+ +size-of-page-header+)) #x01
            (aref first (1- (length first))) #xc0
            (aref second +size-of-page-header+) #xff)
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-nblocks)
                   (lambda (node &optional fork)
                     (declare (ignore node fork))
                     (length pages))
                   (symbol-function 'buf-acquire-read-page)
                   (lambda (handle node block &optional fork scratch)
                     (declare (ignore handle node fork scratch))
                     (aref pages block)))
             (dolist (case (list (list 0 0 0) (list 2 2 1) (list 4 3 3) (list 5 4 3)
                                 (list +vm-heap-blocks-per-page+ 5 4)
                                 (list (1+ +vm-heap-blocks-per-page+) 6 5)
                                 (list (1+ (* 2 +vm-heap-blocks-per-page+)) 9 8)))
               (destructuring-bind (blocks visible frozen) case
                 (rove:ok (equal (list visible frozen)
                                 (multiple-value-list (visibilitymap-count 1 blocks))))))
             (let ((boundary +vm-heap-blocks-per-page+)
                   (seen nil))
               (map-visibilitymap-range
                1 (- boundary 2) (+ boundary 2)
                (lambda (block status) (push (list block status) seen)))
               (rove:ok (equal (nreverse seen)
                               (list (list (- boundary 2) 0) (list (1- boundary) 3)
                                     (list boundary 3) (list (1+ boundary) 3)))))
             (let ((boundary +vm-heap-blocks-per-page+))
               (rove:ok (visibilitymap-range-all-frozen-p 1 (1- boundary) (+ boundary 2)))
               (rove:ok (not (visibilitymap-range-all-frozen-p 1 (- boundary 2) (+ boundary 2))))
               (setf (aref pages 1) nil)
               (rove:ok (not (visibilitymap-range-all-frozen-p 1 (1- boundary) (+ boundary 2)))))
             (rove:ok (equal '(5 4)
                             (multiple-value-list
                              (visibilitymap-count 1 (1+ +vm-heap-blocks-per-page+))))))
        (mapc (lambda (name function) (setf (symbol-function name) function)) names saved))))

(rove:deftest visibilitymap-packed-frozen-range-excludes-adjacent-slots
    (let ((page (make-page))
          (slots 17))
      (let ((mismatch
              (block check-ranges
                (dotimes (hole slots)
                  (dotimes (status 3)
                    (fill page #xff :start +size-of-page-header+)
                    (multiple-value-bind (vm-block byte-offset bit-shift)
                        (visibilitymap-location hole)
                      (declare (ignore vm-block))
                      (setf (ldb (byte +vm-bits-per-heap-block+ bit-shift)
                                 (aref page byte-offset))
                            status))
                    (dotimes (start slots)
                      (loop for end from (1+ start) to slots
                            for expected = (not (<= start hole (1- end)))
                            for actual = (visibilitymap-page-range-all-frozen-p page start end)
                            unless (eq actual expected)
                              do (return-from check-ranges
                                   (list hole status start end expected actual)))))))))
        (rove:ok (null mismatch)))))

(rove:deftest maintenance-source-propagates-latched-wal-failure
    (let* ((*backend* (make-backend))
           (*error-output* (make-broadcast-stream))
           (source :test)
           (failure (make-condition 'simple-error :format-control "injected maintenance error")))
      (flet ((callback () (error failure)))
        (rove:ok (eq :failed (invoke-maintenance-source source #'callback)))
        (note-backend-wal-failure failure)
        (rove:ok (eq failure (handler-case (invoke-maintenance-source source #'callback)
                               (error (condition) condition)))))))

(rove:deftest catalog-save-publishes-freeze-horizons-on-durable-error
    (let* ((*backend* nil)
           (*catalog-oldest-relfrozenxid* 20)
           (*catalog-earliest-table-freeze-deadline* 200020)
           (*catalog-save-error-after-durable-p* nil)
           (*wal-catalog-flush-generation* 7)
           (*catalog-durable-generation* 11)
           (failure (make-condition 'simple-error :format-control "injected catalog failure"))
           (names '(catalog-compute-oldest-relfrozenxid catalog-image-bytes wal-commit-catalog))
           (saved (mapcar #'symbol-function names)))
      (unwind-protect
           (progn
             (setf (symbol-function 'catalog-compute-oldest-relfrozenxid)
                   (lambda () (values 25 100025))
                   (symbol-function 'catalog-image-bytes) (constantly (string->bytes "")))
             (dolist (durable-p '(nil t))
               (setf (symbol-function 'wal-commit-catalog)
                     (lambda (&rest args)
                       (declare (ignore args))
                       (when durable-p (incf *wal-catalog-flush-generation*))
                       (error failure)))
               (rove:ok (eq failure (handler-case (save-catalog) (error (condition) condition))))
               (rove:ok (eql *catalog-save-error-after-durable-p* durable-p))
               (rove:ok (= *catalog-durable-generation* (if durable-p 12 11)))
               (rove:ok (= *catalog-oldest-relfrozenxid* (if durable-p 25 20)))
               (rove:ok (= *catalog-earliest-table-freeze-deadline* (if durable-p 100025 200020)))))
        (mapc (lambda (name function) (setf (symbol-function name) function)) names saved))))

(rove:deftest heap-vacuum-catalog-restores-estimates-before-durability
    (let* ((*backend* nil)
           (*next-xid* 1000)
           (old-estimate (list 6201 1 0 0 2))
           (table (make-pg-class :oid 62 :name "freeze_probe" :relfilenode 6201
                                 :relfrozenxid 100 :vacuum-page-estimate old-estimate))
           (failure (make-condition 'simple-error :format-control "injected catalog failure"))
           (names '(call-with-table-maintenance-locks vacuum-heap-with-counter-feedback save-catalog))
           (saved (mapcar #'symbol-function names)))
      (unwind-protect
           (progn
             (setf (symbol-function 'call-with-table-maintenance-locks)
                   (lambda (table indexes verify function &key skip-busy-p)
                     (declare (ignore table indexes verify skip-busy-p))
                     (funcall function nil))
                   (symbol-function 'vacuum-heap-with-counter-feedback)
                   (lambda (&rest arguments)
                     (declare (ignore arguments))
                     (values 2 2 2 2 37 0)))
             (dolist (durable-p '(nil t))
               (setf (symbol-function 'save-catalog)
                     (lambda ()
                       (setf *catalog-save-error-after-durable-p* durable-p)
                       (error failure)))
               (rove:ok (eq failure
                            (handler-case
                                (vacuum-catalog-relation table nil nil
                                                         :forced-oldest-xmin 200 :forced-freeze-cutoff 150)
                              (error (condition) condition))))
               (rove:ok (= (pg-class-relfrozenxid table) (if durable-p 150 100)))
               (rove:ok (equal (pg-class-vacuum-page-estimate table)
                               (if durable-p '(6201 0 2 2 2 37) old-estimate)))))
        (mapc (lambda (name function) (setf (symbol-function name) function)) names saved))))

(rove:deftest created-heap-counters-start-with-a-complete-survey
    (let* ((*maintenance-counters* (make-hash-table :test #'eql))
           (heap (make-maintenance-counters :inserted 4 :dead 1)))
      (setf (gethash 20001 *maintenance-counters*) heap)
      (note-maintenance-created-heaps 20001 20002)
      (rove:ok (eq heap (gethash 20001 *maintenance-counters*)))
      (rove:ok (= (maintenance-counters-inserted heap) 4))
      (rove:ok (= (maintenance-counters-dead heap) 1))
      (rove:ok (eq (maintenance-counters-survey-next-block heap) :complete))
      (rove:ok (eq (maintenance-counters-survey-next-block
                    (gethash 20002 *maintenance-counters*)) :complete))
      (note-maintenance-created-heaps 20003)
      (rove:ok (eq (maintenance-counters-survey-next-block
                    (gethash 20003 *maintenance-counters*)) :complete))
      (rove:ok (not (nth-value 1 (gethash nil *maintenance-counters*))))))

(rove:deftest vacuum-accounting-retains-deaths-published-after-freeze-horizon
    (let* ((*backend* nil)
           (*next-xid* 1000)
           (*maintenance-counters* (make-hash-table))
           (node 6202)
           (table (make-pg-class :oid 63 :name "accounting_probe" :relfilenode node
                                 :relfrozenxid 100))
           (entry (make-maintenance-counters :survey-next-block :complete))
           (delete-xid nil)
           (names '(call-with-table-maintenance-locks vacuum-compute-freeze-cutoff
                    heap-vacuum-relation-locked save-catalog))
           (saved (mapcar #'symbol-function names)))
      (setf (gethash node *maintenance-counters*) entry)
      (unwind-protect
           (progn
             (setf (symbol-function 'call-with-table-maintenance-locks)
                   (lambda (table indexes verify function &key skip-busy-p)
                     (declare (ignore table indexes verify skip-busy-p))
                     (funcall function nil))
                   (symbol-function 'vacuum-compute-freeze-cutoff)
                   (lambda (old horizon next &rest options)
                     (declare (ignore old horizon options))
                     ;; Simulate an assigned XID and its committed delete becoming
                     ;; visible to VACUUM before it snapshots the counters.
                     (setf delete-xid next
                           *next-xid* (1+ next)
                           (maintenance-counters-dead entry) 1)
                     150)
                   (symbol-function 'heap-vacuum-relation-locked)
                   (lambda (node indexes oldest cutoff &key accounting-xmin &allow-other-keys)
                     (declare (ignore node indexes cutoff))
                     (values (if (and (>= delete-xid oldest)
                                      accounting-xmin
                                      (< delete-xid accounting-xmin))
                                 1
                                 0)
                             0 1 0 0 1 0 0))
                   (symbol-function 'save-catalog) (constantly nil))
             (vacuum-catalog-relation table nil nil :forced-oldest-xmin 200)
             (rove:ok (= (maintenance-counters-dead entry) 1)
                      "VACUUM retains a committed death outside its removal horizon"))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names saved))))

(rove:deftest vacuum-workspace-releases-its-recycle-owner-on-unwind
    (let* ((*pgdata* nil)
           (*wal-dirty-resident-limit-pages* 8)
           (*vacuum-dirty-page-recycle-owner* nil)
           (*smgr-visibility-probe* :outside)
           (outer-pool (make-array 2 :fill-pointer 0))
           (*wal-dirty-page-recycle-pool* outer-pool))
      (rove:ok
       (eq :stopped
           (catch 'stop-vacuum
             (call-with-heap-vacuum-workspace
              123
              (lambda ()
                (rove:ok (null *smgr-visibility-probe*))
                (rove:ok (and *wal-dirty-page-recycle-pool*
                              (not (eq outer-pool *wal-dirty-page-recycle-pool*))))
                (setf *vacuum-dirty-page-recycle-owner* *wal-dirty-page-recycle-pool*)
                (throw 'stop-vacuum :stopped))))))
      (rove:ok (null *vacuum-dirty-page-recycle-owner*))
      (rove:ok (eq outer-pool *wal-dirty-page-recycle-pool*))
      (rove:ok (eq :outside *smgr-visibility-probe*))))

(rove:deftest vacuum-normal-terminal-can-reuse-retired-pages
    (let* ((*pgdata* nil)
           (*vacuum-dirty-page-recycle-owner* nil)
           (*wal-dirty-resident-limit-pages* 8)
           (names '(wal-commit-maintenance btree-vacuum-delete-from-store
                    heap-vacuum-remove-dead-tids))
           (originals (mapcar #'symbol-function names))
           (page (make-page))
           (watermarks nil)
           (pool nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'wal-commit-maintenance)
                   (lambda (&key dirty-page-watermark)
                     (unless watermarks (wal-recycle-retired-dirty-page page t))
                     (push dirty-page-watermark watermarks)
                     t)
                   (symbol-function 'btree-vacuum-delete-from-store)
                   (lambda (index dead &key stop-requested-p maintenance-write-interval)
                     (declare (ignore index dead stop-requested-p))
                     (rove:ok (= maintenance-write-interval 6))
                     (setf pool *wal-dirty-page-recycle-pool*)
                     (rove:ok (eq pool *vacuum-dirty-page-recycle-owner*))
                     (rove:ok (= (array-total-size pool) 6))
                     (rove:ok (eq (wal-take-recycled-dirty-page) page)))
                   (symbol-function 'heap-vacuum-remove-dead-tids)
                   (lambda (&rest args) (declare (ignore args)) (values 3 4)))
             (call-with-heap-vacuum-workspace
              123
              (lambda ()
                (rove:ok (= (array-total-size *wal-dirty-page-recycle-pool*) 2))
                (rove:ok (equal '(3 4)
                                (multiple-value-list
                                 (heap-vacuum-finish-batch 123 '(124) (list 1)
                                                           nil nil 200 150 nil))))
                (vacuum-commit-maintenance :dirty-page-watermark *vacuum-dirty-page-watermark*)
                (rove:ok (eq *wal-dirty-page-recycle-pool* pool))))
             (rove:ok (equal watermarks '(6 nil nil)))
             (rove:ok (null *vacuum-dirty-page-recycle-owner*)))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names originals))))

(rove:deftest index-vacuum-publishes-accepted-edits-between-page-locks
    (let* ((names '(buf-nblocks call-with-btree-relation-write-lock
                    btree-vacuum-delete-page-tids
                    wal-commit-maintenance))
           (originals (mapcar #'symbol-function names))
           (lock-held nil)
           (visited nil)
           (commits nil)
           (stop nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-nblocks) (constantly 7)
                   (symbol-function 'call-with-btree-relation-write-lock)
                   (lambda (node thunk &key stop-requested-p)
                     (declare (ignore node stop-requested-p))
                     (unwind-protect (progn (setf lock-held t) (funcall thunk))
                       (setf lock-held nil)))
                   (symbol-function 'btree-vacuum-delete-page-tids)
                   (lambda (node block dead handle scratch rebuild)
                     (declare (ignore node dead handle scratch rebuild))
                     (rove:ok lock-held)
                     (push block visited)
                     (evenp block))
                   (symbol-function 'wal-commit-maintenance)
                   (lambda (&key dirty-page-watermark)
                     (declare (ignore dirty-page-watermark))
                     (rove:ok (not lock-held))
                     (push (car visited) commits)))
             (rove:ok (= (btree-vacuum-scan-tids 123 t 7 :maintenance-write-interval 2) 4))
             (rove:ok (equal commits '(6 2)))
             (setf visited nil commits nil)
             (rove:ok (eq :stopped
                          (btree-vacuum-delete-from-store
                           123 t :maintenance-write-interval 2
                           :stop-requested-p (lambda () stop)
                           :after-page-function (lambda (node block)
                                                  (declare (ignore node))
                                                  (when (= block 4) (setf stop t))))))
             (rove:ok (equal commits '(4 2)))
             (rove:ok (equal visited '(4 3 2 1 0))))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names originals))))

(cl-spec:defproperty wal-visibility-batch-requires-an-isolated-relation
    ((node (range integer 1 10000)) (pages (range integer 1 24)) (pivot (range integer 0 23)))
  (:about wal-visibility-batch-p)
  (:trials (:normal 64))
  (let ((*wal-ready* t)
        (*wal-page-cache* (make-hash-table :test #'equal))
        (*wal-pending-page-publication* nil)
        (*wal-pending-btree-split* nil)
        (*wal-pending-deletes* nil))
    (and (not (wal-visibility-batch-p node))
         (progn
           (dotimes (block pages)
             (setf (gethash (wal-page-key node block :visibility) *wal-page-cache*) t))
           (wal-visibility-batch-p node))
         (not (wal-visibility-batch-p (1+ node)))
         (let ((*wal-ready* nil)) (not (wal-visibility-batch-p node)))
         (let ((*wal-pending-page-publication* t)) (not (wal-visibility-batch-p node)))
         (let ((*wal-pending-btree-split* t)) (not (wal-visibility-batch-p node)))
         (let ((*wal-pending-deletes* (list node))) (not (wal-visibility-batch-p node)))
         (loop for key in (list (wal-page-key node pivot)
                                (wal-page-key (1+ node) pivot :visibility))
               always (progn
                        (setf (gethash key *wal-page-cache*) t)
                        (prog1 (not (wal-visibility-batch-p node))
                          (remhash key *wal-page-cache*)))))))

(rove:deftest vacuum-only-combines-the-final-map-batch
    (let* ((names '(buf-nblocks visibilitymap-status heap-fsm-for-relation
                    heap-vacuum-scan-page vacuum-commit-maintenance))
           (saved (mapcar #'symbol-function names))
           (limit +vacuum-max-pages-per-batch+)
           (*backend* nil))
      (unwind-protect
           (flet ((scan (pages mode)
                    (let* ((events nil)
                           (visited 0)
                           (*wal-poisoned* nil)
                           (*vacuum-stop-requested-p*
                             (lambda () (and (eq mode :stop) (= visited pages)))))
                      (setf (symbol-function 'buf-nblocks)
                            (lambda (node &optional fork)
                              (declare (ignore node))
                              (if (eq fork :visibility) 0 pages))
                            (symbol-function 'visibilitymap-status) (constantly 0)
                            (symbol-function 'heap-fsm-for-relation) (constantly nil)
                            (symbol-function 'heap-vacuum-scan-page)
                            (lambda (&rest ignored)
                              (declare (ignore ignored))
                              (incf visited)
                              (values nil t 0 0 1 4 0 (and (eq mode :heap) (= visited 1))))
                            (symbol-function 'vacuum-commit-maintenance)
                            (lambda (&key recycle-page-capacity)
                              (declare (ignore recycle-page-capacity))
                              (push :maintenance events)))
                      (let ((outcome
                              (catch 'stop-autovacuum
                                (heap-vacuum-relation-locked
                                 6203 nil 200 150 :count-live-p t
                                 :try-publish-visibility
                                 (lambda (&rest stats)
                                   (push stats events)
                                   (case mode
                                     (:decline nil)
                                     (:preflight (throw 'stop-autovacuum :preflight))
                                     (:poison (setf *wal-poisoned* t) (throw 'stop-autovacuum :poison))
                                     (otherwise t)))
                                 :after-batch-function (lambda () (push :batch events)))
                                :complete)))
                        (cons outcome (nreverse events))))))
             (flet ((stats (pages) (list pages 0 pages pages (* 4 pages))))
               (rove:ok (equal (scan limit :accept) (list :complete (stats limit) :batch)))
               (rove:ok (equal (scan (1+ limit) :accept)
                               (list :complete :maintenance :batch (stats (1+ limit)) :batch)))
               (rove:ok (equal (scan (1+ limit) :heap)
                               '(:complete :maintenance :batch :maintenance :batch)))
               (rove:ok (equal (scan 4 :decline) (list :complete (stats 4) :maintenance :batch)))
               (rove:ok (equal (scan 4 :stop) '(:stopped :maintenance)))
               (rove:ok (equal (scan 4 :preflight) (list :preflight (stats 4) :maintenance)))
               (rove:ok (equal (scan 4 :poison) (list :poison (stats 4))))))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names saved))))

(rove:deftest vacuum-notifies-only-completed-nonempty-batches
    (let* ((*backend* nil)
           (map-page (make-array +blcksz+ :element-type '(unsigned-byte 8)
                                          :initial-element #xff))
           (names '(buf-nblocks buf-acquire-read-page visibilitymap-status heap-fsm-for-relation))
           (saved (mapcar #'symbol-function names)))
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-acquire-read-page) (constantly map-page)
                   (symbol-function 'visibilitymap-status) (constantly #b11)
                   (symbol-function 'heap-fsm-for-relation) (constantly nil))
             (loop for (pages expected) in
                                        (list (list 0 0)
                                              (list +vacuum-max-pages-per-batch+ 1)
                                              (list (1+ +vacuum-max-pages-per-batch+) 2))
                   do (let ((calls 0))
                        (setf (symbol-function 'buf-nblocks) (constantly pages))
                        (multiple-value-bind (retained reclaimed total frozen visible)
                            (heap-vacuum-relation-locked
                             6203 nil 200 150 :after-batch-function (lambda () (incf calls)))
                          (rove:ok (= calls expected))
                          (rove:ok (= 0 retained reclaimed))
                          (rove:ok (= pages total frozen visible))))))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names saved))))

(rove:deftest vacuum-skips-visible-pages-only-with-a-sufficient-freeze-horizon
    (let* ((names '(buf-nblocks buf-acquire-read-page heap-fsm-for-relation heap-vacuum-scan-page))
           (saved (mapcar #'symbol-function names))
           (map-page (make-page))
           (scanned nil)
           (skipped nil))
      ;; One all-visible, one dirty, and one all-frozen page.
      (setf (aref map-page +size-of-page-header+) #b110001)
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-nblocks)
                   (lambda (node &optional fork)
                     (declare (ignore node))
                     (if (eq fork :visibility) 1 3))
                   (symbol-function 'buf-acquire-read-page)
                   (lambda (&rest ignored) (declare (ignore ignored)) map-page)
                   (symbol-function 'heap-fsm-for-relation) (constantly t)
                   (symbol-function 'heap-vacuum-scan-page)
                   (lambda (node block oldest cutoff accounting fsm status &rest ignored)
                     (declare (ignore node oldest cutoff accounting fsm ignored))
                     (push block scanned)
                     (values nil nil 0 0 status 0 0)))
             (loop for (horizon count-live-p expected prior-density-p)
                     in '((150 nil (1)) (151 nil (1)) (149 nil (0 1))
                          (nil nil (0 1)) (150 t (0 1))
                          (150 t (1) t) (149 t (0 1) t))
                   do (setf scanned nil skipped nil)
                      (multiple-value-bind (retained reclaimed pages frozen visible)
                          (heap-vacuum-relation-locked
                           6203 nil 200 150 :relfrozenxid horizon :count-live-p count-live-p
                           :prior-density-p prior-density-p
                           :survey-range-function
                           (lambda (start end status source)
                             (when (zerop start)
                               (setf skipped (list end status source)))))
                        (rove:ok (equal expected (reverse scanned)))
                        (rove:ok (equal skipped
                                        (unless (member 0 expected)
                                          (list 1 +vm-all-visible-bit+ nil))))
                        (rove:ok (= 0 retained reclaimed))
                        (rove:ok (= pages 3))
                        (rove:ok (= frozen 1))
                        (rove:ok (= visible 2))))
             ;; All three visible, none frozen. The fourth slot is outside the heap.
             (setf (aref map-page +size-of-page-header+) #b010101
                   skipped nil scanned nil)
             (multiple-value-bind (retained reclaimed pages frozen visible)
                 (heap-vacuum-relation-locked
                  6203 nil 200 150 :relfrozenxid 150
                  :survey-range-function
                  (lambda (&rest args) (push args skipped)))
               (rove:ok (null scanned))
               (rove:ok (equal skipped (list (list 0 3 +vm-all-visible-bit+ nil))))
               (rove:ok (= 0 retained reclaimed frozen))
               (rove:ok (= 3 pages visible)))
             ;; An early hole and a frozen island must not change the
             ;; survey boundaries or slide the next batch past its limit.
             (let* ((limit +vacuum-max-pages-per-batch+)
                    (count (+ limit 3))
                    (runs nil)
                    (batches 0))
               (fill map-page #x55 :start +size-of-page-header+)
               (setf (aref map-page (+ +size-of-page-header+ 16)) 0
                     (aref map-page (+ +size-of-page-header+ 48)) #xff
                     (symbol-function 'buf-nblocks)
                     (lambda (node &optional fork)
                       (declare (ignore node))
                       (if (eq fork :visibility) 1 count)))
               (multiple-value-bind (retained reclaimed pages frozen visible)
                   (heap-vacuum-relation-locked
                    6203 nil 200 150 :relfrozenxid 150
                    :after-batch-function (lambda () (incf batches))
                    :survey-range-function
                    (lambda (start end status source)
                      (declare (ignore source))
                      (when (> (- end start) 1)
                        (push (list start end status) runs))))
                 (rove:ok (equal (reverse scanned) '(64 65 66 67)))
                 (rove:ok (member '(0 64 1) runs :test #'equal))
                 (rove:ok (member '(192 196 3) runs :test #'equal))
                 (rove:ok (equal (first runs) (list limit count 1)))
                 (rove:ok (= 2 batches))
                 (rove:ok (= 0 retained reclaimed))
                 (rove:ok (= 4 frozen (- pages visible))))))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names saved))))

(rove:deftest vacuum-refreshes-known-clear-boundary-after-batch-callback
    (let* ((names '(buf-nblocks visibilitymap-status visibilitymap-range-all-frozen-p
                    heap-fsm-for-relation heap-vacuum-scan-page heap-vacuum-finish-batch))
           (saved (mapcar #'symbol-function names))
           (vm-pages 0)
           (status-queries nil)
           (scanned nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-nblocks)
                   (lambda (node &optional fork)
                     (declare (ignore node))
                     (if (eq fork :visibility) vm-pages 5))
                   (symbol-function 'visibilitymap-status)
                   (lambda (node block)
                     (declare (ignore node))
                     (push block status-queries)
                     (if (= block 1) #b11 0))
                   (symbol-function 'visibilitymap-range-all-frozen-p) (constantly nil)
                   (symbol-function 'heap-fsm-for-relation) (constantly t)
                   (symbol-function 'heap-vacuum-scan-page)
                   (lambda (node block oldest cutoff accounting fsm status
                            &optional count-live-p survey vm-known-clear-p try-pack-p)
                     (declare (ignore node oldest cutoff accounting fsm count-live-p survey try-pack-p))
                     (push (list block status vm-known-clear-p) scanned)
                     (values nil (zerop block) 0 (if (zerop block) +vacuum-max-dead-tids+ 0) 0))
                   (symbol-function 'heap-vacuum-finish-batch)
                   (lambda (&rest ignored)
                     (declare (ignore ignored))
                     (values 0 0)))
             (heap-vacuum-relation-locked
              6203 nil 200 150 :after-batch-function (lambda () (setf vm-pages 1)))
             (rove:ok (equal (reverse status-queries) '(1 2 3 4)))
             (rove:ok (equal (reverse scanned) '((0 0 t) (2 0 nil) (3 0 nil) (4 0 nil)))))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names saved))))

(rove:deftest vacuum-batches-dead-tuples-at-indexed-and-unindexed-limits
    (let* ((names '(buf-nblocks visibilitymap-status visibilitymap-range-all-frozen-p heap-fsm-for-relation
                    heap-vacuum-scan-page heap-vacuum-finish-batch))
           (saved (mapcar #'symbol-function names)))
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-nblocks) (constantly 136)
                   (symbol-function 'visibilitymap-status) (constantly 0)
                   (symbol-function 'visibilitymap-range-all-frozen-p) (constantly nil)
                   (symbol-function 'heap-fsm-for-relation) (constantly t)
                   (symbol-function 'heap-vacuum-scan-page)
                   (lambda (node block oldest cutoff accounting unindexed &rest options)
                     (declare (ignore node block oldest cutoff accounting options))
                     (values (unless unindexed
                               (let ((bits (make-array 1025 :element-type 'bit :initial-element 1)))
                                 (setf (sbit bits 0) 0)
                                 bits))
                             t 0 (if unindexed 1024 0) 0 0 (if unindexed 0 1024)))
                   (symbol-function 'heap-vacuum-finish-batch)
                   (lambda (&rest ignored)
                     (declare (ignore ignored))
                     (values 0 0)))
             (loop for (indexes expected)
                     in (list (list nil (make-list 17 :initial-element 8192))
                              '((6204) (131072 8192)))
                   do (let* ((batches nil)
                             (*vacuum-progress-function*
                               (lambda (phase node scanned total horizon cutoff reclaimed)
                                 (declare (ignore node scanned total horizon cutoff))
                                 (when (and (eq phase :scan-heap) (plusp reclaimed))
                                   (push reclaimed batches)))))
                        (multiple-value-bind (retained reclaimed)
                            (heap-vacuum-relation-locked 6203 indexes 200 150)
                          (rove:ok (zerop retained))
                          (rove:ok (= reclaimed 139264))
                          (rove:ok (equal (reverse batches) expected))))))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names saved))))

(rove:deftest vacuum-publishes-accepted-edits-before-a-mid-batch-stop
    (let* ((names '(buf-nblocks buf-acquire-read-page visibilitymap-status
                    visibilitymap-range-all-frozen-p heap-fsm-for-relation
                    heap-vacuum-scan-page vacuum-reap-page-proposal
                    try-vacuum-page-publication vacuum-commit-maintenance))
           (saved (mapcar #'symbol-function names))
           (visited 0)
           (publications nil)
           (*vacuum-stop-requested-p* (lambda () (>= visited 5))))
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-nblocks) (constantly 300)
                   (symbol-function 'buf-acquire-read-page) (constantly (make-page))
                   (symbol-function 'visibilitymap-status) (constantly 0)
                   (symbol-function 'visibilitymap-range-all-frozen-p) (constantly nil)
                   (symbol-function 'heap-fsm-for-relation) (constantly t)
                   (symbol-function 'heap-vacuum-scan-page)
                   (lambda (&rest ignored)
                     (declare (ignore ignored))
                     (incf visited)
                     (values nil t 0 1 0 0 0))
                   (symbol-function 'vacuum-reap-page-proposal)
                   (lambda (&rest ignored)
                     (declare (ignore ignored))
                     (incf visited)
                     (values 0 t nil nil))
                   (symbol-function 'try-vacuum-page-publication) (constantly t)
                   (symbol-function 'vacuum-commit-maintenance)
                   (lambda (&rest ignored)
                     (declare (ignore ignored))
                     (push visited publications)))
             (rove:ok (eq :stopped
                          (catch 'stop-autovacuum
                            (heap-vacuum-relation-locked 6203 nil 200 150))))
             (rove:ok (equal publications '(64)))
             (setf visited 0 publications nil)
             (rove:ok (eq :stopped
                          (catch 'stop-autovacuum
                            (heap-vacuum-remove-dead-tids
                             6203 (loop for i below 300 collect i)
                             (make-btree-vacuum-tid-blocks) nil 200 150))))
             (rove:ok (equal publications '(64))))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names saved))))

(rove:deftest vacuum-polls-for-stop-across-skipped-heap-blocks
    (let* ((names '(buf-nblocks visibilitymap-range-all-frozen-p heap-fsm-for-relation
                    vacuum-commit-maintenance))
           (saved (mapcar #'symbol-function names)))
      (unwind-protect
           (progn
             (setf (symbol-function 'visibilitymap-range-all-frozen-p) (constantly t)
                   (symbol-function 'heap-fsm-for-relation) (constantly nil))
             (loop for (pages target) in '((513 64) (137 137))
                   do (let* ((surveyed 0)
                             (published nil)
                             (*vacuum-stop-requested-p* (lambda () (>= surveyed target))))
                        (setf (symbol-function 'buf-nblocks) (constantly pages)
                              (symbol-function 'vacuum-commit-maintenance)
                              (lambda () (push surveyed published)))
                        (rove:ok (eq :stopped
                                     (catch 'stop-autovacuum
                                       (heap-vacuum-relation-locked
                                        6203 nil 200 150
                                        :survey-range-function
                                        (lambda (start end status source)
                                          (declare (ignore start status source))
                                          (setf surveyed end))))))
                        (rove:ok (equal published (list target))))))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names saved))))

(rove:deftest vacuum-survey-advances-across-frozen-batches
    (let* ((*backend* nil)
           (*next-xid* 1000)
           (*maintenance-counters* (make-hash-table))
           (node 6204)
           (boundary +vacuum-max-pages-per-batch+)
           (entry (make-maintenance-counters :survey-next-block 7))
           (map-page (make-array +blcksz+ :element-type '(unsigned-byte 8)
                                          :initial-element #xff))
           (source-page (make-page))
           (sampled nil)
           (estimated nil)
           (names '(buf-nblocks buf-acquire-read-page visibilitymap-status heap-fsm-for-relation
                    heap-page-dead-tuple-estimate heap-vacuum-scan-page))
           (saved (mapcar #'symbol-function names)))
      (setf (gethash node *maintenance-counters*) entry)
      (multiple-value-bind (block offset shift) (visibilitymap-location boundary)
        (declare (ignore block))
        (setf (ldb (byte +vm-bits-per-heap-block+ shift) (aref map-page offset)) 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-nblocks) (constantly (1+ boundary))
                   (symbol-function 'buf-acquire-read-page) (constantly map-page)
                   (symbol-function 'heap-fsm-for-relation) (constantly nil)
                   (symbol-function 'visibilitymap-status)
                   (lambda (node block)
                     (declare (ignore node))
                     (push block sampled)
                     (if (= block boundary) 0 #b11))
                   (symbol-function 'heap-page-dead-tuple-estimate)
                   (lambda (page horizon)
                     (declare (ignore horizon))
                     (push page estimated)
                     1)
                   (symbol-function 'heap-vacuum-scan-page)
                   (lambda (node block oldest cutoff accounting fsm status
                            &optional live-p survey vm-known-clear-p try-pack-p)
                     (declare (ignore node oldest cutoff accounting fsm live-p vm-known-clear-p try-pack-p))
                     (when survey (funcall survey block (1+ block) status source-page))
                     (values nil nil 1 0 0 0 0)))
             (rove:ok (eq :paused
                          (catch 'pause-survey
                            (vacuum-heap-with-counter-feedback
                             node nil 200 150 nil (lambda () (throw 'pause-survey :paused))))))
             (rove:ok (= (maintenance-counters-survey-next-block entry) boundary))
             (rove:ok (= (maintenance-counters-dead entry) 0))
             (rove:ok (null sampled))
             (rove:ok (null estimated))
             (let ((batches 0))
               (rove:ok (eq :paused
                            (catch 'pause-survey
                              (vacuum-heap-with-counter-feedback
                               node nil 200 150 nil
                               (lambda () (when (= 2 (incf batches)) (throw 'pause-survey :paused))))))))
             (rove:ok (= (maintenance-counters-survey-next-block entry) (1+ boundary)))
             (rove:ok (= (maintenance-counters-dead entry) 1))
             (vacuum-heap-with-counter-feedback node nil 200 150 nil nil)
             (rove:ok (eq (maintenance-counters-survey-next-block entry) :complete))
             (rove:ok (= (maintenance-counters-dead entry) 1))
             (rove:ok (equal sampled (list boundary boundary)))
             (rove:ok (equal estimated (list source-page))))
        (mapc (lambda (name function) (setf (symbol-function name) function))
              names saved))))

(rove:deftest vacuum-surveys-the-borrowed-page-once-across-retry
    (let* ((sources (vector (page-init (make-page)) (page-init (make-page))))
           (tuple (make-array 1 :element-type '(unsigned-byte 8) :initial-element 1))
           (reads 0)
           (attempts 0)
           (surveys nil)
           (read-page (symbol-function 'buf-acquire-read-page))
           (publish (symbol-function 'try-vacuum-page-publication)))
      (unwind-protect
           (progn
             (page-add-item (aref sources 0) tuple)
             (page-mark-dead (aref sources 0) 1)
             (page-add-item (aref sources 1) tuple)
             (page-add-item (aref sources 1) tuple)
             (page-mark-unused (aref sources 1) 1)
             (page-mark-dead (aref sources 1) 2)
             (setf (symbol-function 'buf-acquire-read-page)
                   (lambda (&rest ignored)
                     (declare (ignore ignored))
                     (aref sources (prog1 reads (incf reads))))
                   (symbol-function 'try-vacuum-page-publication)
                   (lambda (&rest ignored)
                     (declare (ignore ignored))
                     (= 2 (incf attempts))))
             (multiple-value-bind (offsets modified retained reclaimed status live dead-count)
                 (heap-vacuum-scan-page
                  19 5 200 150 nil nil +vm-all-visible-bit+ nil
                  (lambda (start end status page)
                    (push (list start end status (eq page (aref sources 0)) reads) surveys)))
               (declare (ignore modified retained reclaimed status live))
               (let ((seen nil))
                 (map-btree-vacuum-block-offsets (lambda (offset) (push offset seen)) offsets)
                 (rove:ok (equal seen '(2)))
                 (rove:ok (= dead-count 1))))
             (rove:ok (= reads attempts 2))
             (rove:ok (equal surveys (list (list 5 6 +vm-all-visible-bit+ t 1))))
             ;; A repair may compare with the observed map, but the survey
             ;; must still count dead tuples in a falsely all-visible page.
             (let ((*vacuum-disable-page-skipping* t))
               (setf attempts 0 reads 0 surveys nil)
               (heap-vacuum-scan-page
                19 5 200 150 nil nil 3 nil
                (lambda (start end status page)
                  (push (list start end status (eq page (aref sources 0)) reads) surveys)))
               (rove:ok (= reads attempts 2))
               (rove:ok (equal surveys '((5 6 0 t 1))))))
        (setf (symbol-function 'buf-acquire-read-page) read-page
              (symbol-function 'try-vacuum-page-publication) publish))))

(cl-spec:defproperty vacuum-visible-pack-matches-general-pruning
    ((width (range integer 1 144)) (stride (range integer 1 6))
                                   (indexed (member nil t)) (cutoff (member 9 15))
                                   (previously-pruned (member nil t)) (wrapped (member nil t)))
  (:about vacuum-pack-visible-survivors)
  (:trials (:normal 64))
  (let* ((base (if wrapped +xid-cycle+ 0))
         (*next-xid* (+ base 100))
         (creator (if wrapped (- base 4) 10))
         (deleter (+ base 20))
         (oldest (+ base 30))
         (*vacuum-redo-actions* nil)
         (*vacuum-compaction-page* (make-page))
         (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (columns (vector (make-pg-column :type :varchar)))
         (source (page-init (make-page)))
         (proposal (fill (make-page) 165)))
    (setf (svref *clog-terminal-status-cache* 0) creator
          (svref *clog-terminal-status-cache* 1) +clog-committed+
          (svref *clog-terminal-status-cache* 2) deleter
          (svref *clog-terminal-status-cache* 3) +clog-committed+)
    (loop for slot from 1 to 16
          for row = (vector (make-string (+ width slot) :initial-element #\x))
          for xmax = (if (zerop (mod slot stride)) deleter 0)
          for xmin = (if (and previously-pruned (oddp slot)) +frozen-xid+ creator)
          do (page-add-item source (form-heap-tuple row columns xmin xmax 0 1 slot)))
    ;; Leave a hole between surviving slots, as after an earlier index pass.
    (when previously-pruned (page-mark-unused source 7))
    (let ((expected (copy-seq source))
          (original (copy-seq source)))
      (multiple-value-bind (removed offsets live)
          (vacuum-pack-visible-survivors source proposal oldest indexed)
        (multiple-value-bind (pending retained reclaimed status survivors dead-count write-p compacted-p)
            (vacuum-scan-page-proposal expected oldest (+ base cutoff) nil (not indexed) t)
          (and write-p compacted-p (= status 3) (zerop retained)
               (= removed (+ reclaimed dead-count)
                  (- (floor 16 stride) (if (and previously-pruned (zerop (mod 7 stride))) 1 0)))
               (equalp offsets pending) (= live survivors)
               (equalp original source) (equalp proposal expected)))))))

(cl-spec:defproperty vacuum-reap-freezes-only-complete-visible-images
    ((width (range integer 1 128)) (recent (member nil t))
                                   (compact-redo-enabled (member nil t)) (pending (member nil t)))
  (:about vacuum-reap-page-proposal)
  (:trials (:normal 64))
  (let* ((*next-xid* 100)
         (*vacuum-redo-actions* (and compact-redo-enabled (make-page)))
         (*vacuum-compaction-page* (make-page))
         (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (columns (vector (make-pg-column :type :varchar)))
         (row (vector (make-string width :initial-element #\x)))
         (source (page-init (make-page)))
         (proposal (make-page))
         (offsets (btree-vacuum-add-block-offset nil 2)))
    (setf (svref *clog-terminal-status-cache* 0) 10
          (svref *clog-terminal-status-cache* 1) +clog-committed+)
    (loop for xid in (list 10 10 (if recent 20 +bootstrap-xid+) 10)
          for slot from 1
          do (page-add-item source (form-heap-tuple row columns xid 0 0 1 slot)))
    (page-mark-dead source 2)
    (when pending (page-mark-dead source 4))
    (let ((expected (copy-seq source))
          (saved (copy-seq source))
          (freeze (not (or recent pending compact-redo-enabled))))
      (page-mark-unused expected 2)
      (page-compact expected *vacuum-compaction-page*)
      ;; Compare to an ordinary freeze at the visibility horizon only
      ;; when no survivor or redo constraint prevents the optimization.
      (let ((bits (vacuum-freeze-page-visibility expected 20 (if freeze 20 9))))
        (multiple-value-bind (status normalized derived reaped)
            (vacuum-reap-page-proposal source proposal 1 offsets 20 9)
          (and reaped (null derived) (eq normalized freeze)
               (= bits status (cond ((or recent pending) 0) (freeze 3) (t 1)))
               (equalp saved source) (equalp expected proposal)))))))

(rove:deftest vacuum-packs-only-when-all-survivors-can-freeze
    (unit-check-property 'vacuum-visible-pack-matches-general-pruning)
  (let* ((*next-xid* 100)
         (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (columns (vector (make-pg-column :type :int4)))
         (source (page-init (make-page)))
         (page (make-page)))
    (setf (svref *clog-terminal-status-cache* 0) 10
          (svref *clog-terminal-status-cache* 1) +clog-committed+
          (svref *clog-terminal-status-cache* 2) 20
          (svref *clog-terminal-status-cache* 3) +clog-committed+)
    (page-add-item source (form-heap-tuple #(1) columns 10 0 0 1 1))
    (rove:ok (null (vacuum-pack-visible-survivors source page 30 t)))
    (page-add-item source (form-heap-tuple #(2) columns 10 20 0 1 2))
    (rove:ok (null (vacuum-pack-visible-survivors source page 20 t)))
    (rove:ok (= 1 (vacuum-pack-visible-survivors source page 30 t)))
    (page-add-item source (form-heap-tuple #(3) columns 30 0 0 1 3))
    (rove:ok (null (vacuum-pack-visible-survivors source page 30 t)))
    (page-mark-dead source 3)
    (rove:ok (null (vacuum-pack-visible-survivors source page 30 t)))))

(rove:deftest vacuum-retries-a-packed-proposal-against-newer-survivors
    (let* ((*next-xid* 100)
           (*vacuum-redo-actions* nil)
           (*vacuum-proposal-page* (make-page))
           (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
           (columns (vector (make-pg-column :type :int4)))
           (source (page-init (make-page)))
           (read-page (symbol-function 'buf-acquire-read-page))
           (publish (symbol-function 'try-vacuum-page-publication))
           (general (symbol-function 'vacuum-scan-page-proposal))
           (fallbacks 0)
           (attempts nil))
      (setf (svref *clog-terminal-status-cache* 0) 10
            (svref *clog-terminal-status-cache* 1) +clog-committed+
            (svref *clog-terminal-status-cache* 2) 20
            (svref *clog-terminal-status-cache* 3) +clog-committed+)
      (page-add-item source (form-heap-tuple #(1) columns 10 10 0 1 1))
      (page-add-item source (form-heap-tuple #(2) columns 10 0 0 1 2))
      (unwind-protect
           (progn
             (setf (symbol-function 'buf-acquire-read-page)
                   (lambda (&rest ignored) (declare (ignore ignored)) source)
                   (symbol-function 'vacuum-scan-page-proposal)
                   (lambda (&rest args) (incf fallbacks) (apply general args))
                   (symbol-function 'try-vacuum-page-publication)
                   (lambda (node block original &key page visibility-status &allow-other-keys)
                     (declare (ignore node block original))
                     (push (list fallbacks visibility-status (page-lp-count page)
                                 (page-u32 page (+ (page-get-lp page 2) +heap-tuple-xmin-off+)))
                           attempts)
                     (if (cdr attempts)
                         t
                         (progn
                           (setf source (copy-seq source))
                           (page-add-item source (form-heap-tuple #(3) columns 20 0 0 1 3))
                           nil))))
             (heap-vacuum-scan-page 19 5 20 9 nil (make-heap-fsm) 0 nil nil nil t)
             (rove:ok (equal (nreverse attempts) (list (list 0 3 2 +frozen-xid+) '(1 0 3 10)))))
        (setf (symbol-function 'buf-acquire-read-page) read-page
              (symbol-function 'try-vacuum-page-publication) publish
              (symbol-function 'vacuum-scan-page-proposal) general))))

(rove:deftest vacuum-freezes-survivors-before-releasing-index-slots
    (unit-check-property 'vacuum-reap-freezes-only-complete-visible-images)
  (let* ((*next-xid* 100)
         (*vacuum-redo-actions* nil)
         (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (columns (vector (make-pg-column :type :int4)))
         (source (page-init (make-page)))
         (read-page (symbol-function 'buf-acquire-read-page))
         (publish (symbol-function 'try-vacuum-page-publication))
         (observed nil))
    (setf (svref *clog-terminal-status-cache* 0) 10
          (svref *clog-terminal-status-cache* 1) +clog-committed+
          (svref *clog-terminal-status-cache* 2) 20
          (svref *clog-terminal-status-cache* 3) +clog-committed+)
    (page-add-item source (form-heap-tuple #(1) columns 10 10 0 1 1))
    (page-add-item source (form-heap-tuple #(2) columns 10 0 0 1 2))
    (page-add-item source (form-heap-tuple #(3) columns 20 0 0 1 3))
    (unwind-protect
         (progn
           (setf (symbol-function 'buf-acquire-read-page)
                 (lambda (&rest ignored) (declare (ignore ignored)) source)
                 (symbol-function 'try-vacuum-page-publication)
                 (lambda (node block original &key page visibility-status &allow-other-keys)
                   (declare (ignore node block original))
                   (push (list visibility-status (nth-value 1 (page-get-lp page 1))
                               (page-u32 page (+ (page-get-lp page 2) +heap-tuple-xmin-off+))
                               (page-u32 page (+ (page-get-lp page 3) +heap-tuple-xmin-off+)))
                         observed)
                   t))
           (dolist (horizon '(20 21))
             (dolist (fsm (list nil (make-heap-fsm)))
               (heap-vacuum-scan-page 19 5 horizon 9 nil fsm 0)))
           (rove:ok (equal (nreverse observed)
                           (list (list 0 +lp-dead+ 10 20)
                                 (list 0 +lp-unused+ 10 20)
                                 (list 0 +lp-dead+ +frozen-xid+ +frozen-xid+)
                                 (list 3 +lp-unused+ +frozen-xid+ +frozen-xid+)))))
      (setf (symbol-function 'buf-acquire-read-page) read-page
            (symbol-function 'try-vacuum-page-publication) publish))))

(rove:deftest indexed-reap-builds-exact-compacted-and-normalized-page
    (let ((*next-xid* 100)
          (*vacuum-redo-actions* nil)
          (*vacuum-compaction-page* (make-page))
          (*clog-terminal-status-cache* (make-clog-terminal-status-cache)))
      (setf (svref *clog-terminal-status-cache* 0) 10
            (svref *clog-terminal-status-cache* 1) +clog-committed+
            (svref *clog-terminal-status-cache* 2) 12
            (svref *clog-terminal-status-cache* 3) +clog-aborted+)
      (dolist (width '(8 127 900))
        (dolist (requested '((2 5) (2 5 6 80) (1 80)))
          (let* ((columns (vector (make-pg-column :type :int4) (make-pg-column :type :varchar)))
                 (payload (make-string width :initial-element #\x))
                 (source (page-init (make-page)))
                 (proposal (fill (make-page) #xbb))
                 (offsets (reduce #'btree-vacuum-add-block-offset requested :initial-value nil)))
            (dotimes (index 7)
              (page-add-item source (form-heap-tuple (vector index payload) columns 10 12 0 1 (1+ index))))
            (dolist (slot '(2 5 6)) (page-mark-dead source slot))
            (page-mark-unused source 3)
            (let ((baseline (copy-seq source))
                  (saved (copy-seq source))
                  (actual-dead (intersection requested '(2 5 6))))
              (dolist (slot actual-dead)
                (page-mark-unused baseline slot))
              (when actual-dead (page-compact baseline *vacuum-compaction-page*))
              (multiple-value-bind (status normalized derived reaped)
                  (vacuum-reap-page-proposal source proposal 1 offsets 20 18)
                (rove:ok normalized)
                (rove:ok (null derived))
                (rove:ok (eq reaped (not (null actual-dead))))
                (rove:ok (= status (if (member 6 requested) 3 0)))
                (rove:ok (= status (vacuum-freeze-page-visibility baseline 20 18)))
                (when reaped
                  (rove:ok (= (page-lp-count proposal) 7))
                  (multiple-value-bind (offset flags length) (page-get-lp proposal 1)
                    (rove:ok (= flags +lp-normal+))
                    (rove:ok (= offset (- +blcksz+ (maxalign length))))))
                (rove:ok (equalp proposal baseline))
                (rove:ok (equalp source saved)))))))))

(rove:deftest vacuum-only-certifies-compacted-heap-proposals
    (let* ((*next-xid* 1000)
           (source (page-init (make-page)))
           (tuple (make-array +size-of-heap-tuple-header+ :element-type '(unsigned-byte 8)
                                                          :initial-element 0))
           (committed (symbol-function 'xid-committed-p))
           (read-page (symbol-function 'buf-acquire-read-page))
           (publish (symbol-function 'try-vacuum-page-publication))
           (*vacuum-redo-actions* nil)
           (observed nil))
      (page-set-u32 tuple +heap-tuple-xmin-off+ 100)
      (page-set-u32 tuple +heap-tuple-xmax-off+ 110)
      (page-add-item source tuple)
      (setf (aref source 128) 17)
      (unwind-protect
           (progn
             (setf (symbol-function 'xid-committed-p) (lambda (xid) (= xid 110))
                   (symbol-function 'buf-acquire-read-page)
                   (lambda (&rest ignored)
                     (declare (ignore ignored))
                     source)
                   (symbol-function 'try-vacuum-page-publication)
                   (lambda (node block original &key page write-page-p compacted-p &allow-other-keys)
                     (declare (ignore node block original))
                     (push (list write-page-p compacted-p (aref page 128)
                                 (nth-value 1 (page-get-lp page 1)))
                           observed)
                     t))
             (let ((result (multiple-value-list
                            (heap-vacuum-scan-page 19 5 200 150 nil nil +vm-all-visible-bit+))))
               (rove:ok (= (seventh result) 1))
               (rove:ok (zerop (fifth result))))
             (heap-vacuum-scan-page 19 5 200 150 nil (make-heap-fsm) +vm-all-visible-bit+)
             (let ((*vacuum-redo-actions* (make-array +vacuum-redo-action-buffer-size+
                                                      :element-type '(unsigned-byte 8))))
               (heap-vacuum-scan-page 19 5 200 150 nil nil +vm-all-visible-bit+))
             (rove:ok (equal (nreverse observed)
                             (list (list t t 0 +lp-dead+) (list t t 0 +lp-unused+)
                                   (list t nil 17 +lp-dead+)))))
        (setf (symbol-function 'xid-committed-p) committed
              (symbol-function 'buf-acquire-read-page) read-page
              (symbol-function 'try-vacuum-page-publication) publish))))

(rove:deftest ordinary-index-build-proves-every-visible-slot
    (let* ((*next-xid* 1000)
           (columns (vector (make-pg-column :type :int4)))
           (committed (symbol-function 'xid-committed-p)))
      (flet ((rows (xmin &optional (xmax 0))
               (let ((page (page-init)))
                 (loop for slot from 1 to 3
                       do (page-add-item page (form-heap-tuple (vector slot) columns xmin xmax 0 0 slot)))
                 page)))
        (unwind-protect
             (progn
               (setf (symbol-function 'xid-committed-p) (lambda (xid) (member xid '(100 101))))
               (rove:ok (index-build-visible-page-p (rows 100) 101))
               (rove:ng (index-build-visible-page-p (rows 100) 100))
               (rove:ng (index-build-visible-page-p (rows 102) 150))
               (rove:ng (index-build-visible-page-p (rows 100 101) 150))
               (let* ((page (rows 100)) (offset (page-get-lp page 2)))
                 (page-set-u32 page (+ offset +heap-tuple-xmin-off+) 101)
                 (rove:ng (index-build-visible-page-p page 150))
                 (page-set-u32 page (+ offset +heap-tuple-xmin-off+) 100)
                 (page-set-u16 page (+ offset +heap-tuple-infomask-off+) +heap-xmin-invalid+)
                 (rove:ng (index-build-visible-page-p page 150))
                 (page-mark-dead page 2)
                 (rove:ng (index-build-visible-page-p page 150))
                 (page-mark-unused page 2)
                 (rove:ok (index-build-visible-page-p page 150)))
               (call-with-wal-scan-test-files
                nil 0
                (lambda ()
                  (with-test-wal-env ()
                    (unwind-protect
                         (let ((boundary +vm-heap-blocks-per-page+))
                           (smgr-create 2711)
                           (visibilitymap-mark-visible 2711 1 t)
                           (multiple-value-bind (observe finish) (make-index-build-visibility-writer 2711 150)
                             (funcall observe 0 (rows 100))
                             (funcall observe 1 (rows 100))
                             (funcall observe 2 (rows 102))
                             (funcall observe boundary (rows 100 101))
                             (funcall observe (* 2 boundary) (rows 100))
                             (funcall finish))
                           (smgr-close-all)
                           (rove:ok (equal '(1 3 0 0 1)
                                           (loop for block in (list 0 1 2 boundary (* 2 boundary))
                                                 collect (visibilitymap-status 2711 block)))))
                      (smgr-close-all))))))
          (setf (symbol-function 'xid-committed-p) committed)))))

(rove:deftest vacuum-reuses-visible-inserter-only-for-undeleted-siblings
    (let* ((*next-xid* 1000)
           (*vacuum-redo-actions* nil)
           (source (page-init (make-page)))
           (columns (vector (make-pg-column :type :int4)))
           (names '(buf-acquire-read-page try-vacuum-page-publication
                    xid-committed-p xid-aborted-p vacuum-tuple-visibility-status))
           (saved (mapcar #'symbol-function names))
           (checked nil)
           (commits nil))
      (flet ((add-row (xmin xmax)
               (let ((slot (1+ (page-lp-count source))))
                 (page-add-item source (form-heap-tuple (vector slot) columns xmin xmax 0 1 slot))))
             (scan ()
               (multiple-value-list (heap-vacuum-scan-page 19 5 150 50 nil nil 0 t))))
        (unwind-protect
             (progn
               (setf (symbol-function 'buf-acquire-read-page)
                     (lambda (&rest ignored) (declare (ignore ignored)) source)
                     (symbol-function 'try-vacuum-page-publication)
                     (lambda (&rest ignored) (declare (ignore ignored)) t)
                     (symbol-function 'xid-committed-p) (lambda (xid)
                                                          (push xid commits)
                                                          (not (null (member xid '(100 110 190)))))
                     (symbol-function 'xid-aborted-p) (constantly nil)
                     (symbol-function 'vacuum-tuple-visibility-status)
                     (lambda (raw-xmin xmin raw-xmax xmax oldest)
                       (push xmin checked)
                       (funcall (fifth saved) raw-xmin xmin raw-xmax xmax oldest)))
               (loop repeat 3 do (add-row 100 0))
               (let ((result (scan)))
                 (rove:ok (= (fifth result) +vm-all-visible-bit+))
                 (rove:ok (= (sixth result) 3))
                 (rove:ok (null checked))
                 (rove:ok (equal commits '(100))))
               (add-row 190 0)
               (add-row 100 110)
               (add-row 100 0)
               (let ((result (scan)))
                 (rove:ok (zerop (fifth result)))
                 (rove:ok (= (sixth result) 5))
                 (rove:ok (= (seventh result) 1))
                 (rove:ok (equal checked '(190)))
                 (rove:ok (equal commits '(110 190 100 100)))))
          (mapc (lambda (name function) (setf (symbol-function name) function))
                names saved)))))

(rove:deftest shared-relation-freeze-horizon-includes-toast
    (let* ((toast (make-pg-toast :relfrozenxid 20))
           (table (make-pg-class :relfilenode 1000 :relfrozenxid 30 :toast toast)))
      (rove:ok (= (catalog-relation-freeze-horizon table) 20))
      (setf (pg-toast-relfrozenxid toast) nil)
      (rove:ok (= (catalog-relation-freeze-horizon table) 30)
               "Catalog rollup skips a missing recorded horizon")
      (rove:ok (= (catalog-relation-freeze-horizon table +first-normal-xid+)
                  +first-normal-xid+)
               "Mandatory admission conservatively treats a missing TOAST horizon as old")
      (setf (pg-class-relfilenode table) nil)
      (rove:ok (null (catalog-relation-freeze-horizon table)))))

(rove:deftest owned-toast-freeze-deadlines-use-independent-ages
    (let* ((toast (make-pg-toast :relfrozenxid 20))
           (table (make-pg-class :relfilenode 1000 :relfrozenxid 40 :toast toast
                                 :autovacuum-options
                                 (list :autovacuum_freeze_max_age 100000
                                       :toast.autovacuum_freeze_max_age 200000))))
      (rove:ok (= (catalog-relation-freeze-deadline table) 100040)
               "A higher TOAST age does not accelerate the parent's deadline")
      (rove:ok (= (catalog-relation-freeze-deadline table 100000) 100020)
               "The server age still caps the higher TOAST override")
      (remf (pg-class-autovacuum-options table) :toast.autovacuum_freeze_max_age)
      (rove:ok (= (catalog-relation-freeze-deadline table) 100020)
               "With no TOAST override the older TOAST horizon uses the parent age")
      (setf (pg-class-toast table) nil)
      (rove:ok (= (catalog-relation-freeze-deadline table) 100040)
               "A heap without owned TOAST has only the parent deadline")))

(rove:deftest autovacuum-threshold-uses-c-single-precision-at-equality
    (let* ((table (make-pg-class
                   :relfilenode 6201
                   :statistics (make-pg-table-statistics :row-count 90)
                   :autovacuum-options (list :autovacuum_vacuum_threshold 0
                                             :autovacuum_vacuum_scale_factor 0.7d0
                                             :autovacuum_vacuum_insert_threshold 0
                                             :autovacuum_vacuum_insert_scale_factor 0.7d0)))
           (counters (make-maintenance-counters :dead 63 :inserted 63)))
      (rove:ok (null (ordinary-vacuum-score table counters)))
      (incf (maintenance-counters-dead counters))
      (rove:ok (> (ordinary-vacuum-score table counters) 1))
      (setf (maintenance-counters-dead counters) 0)
      (incf (maintenance-counters-inserted counters))
      (rove:ok (> (ordinary-vacuum-score table counters) 1))))

(rove:deftest startup-survey-retains-a-heap-across-catalog-replacements
    (let* ((*catalog* (make-catalog))
           (database (make-database :oid 5 :name "postgres"))
           (table (make-pg-class :oid 62 :name "survey_probe" :relfilenode 6201 :heap-generation 2
                                 :autovacuum-options (list :autovacuum_enabled nil)))
           (tables (database-tables database)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "survey_probe" tables) table)
      (let ((target (first (maintenance-survey-inventory)))
            (updated (copy-pg-class table)))
        (rove:ok target)
        (setf (pg-class-autovacuum-options updated) nil
              (gethash "survey_probe" tables) updated)
        (rove:ok (maintenance-survey-target-current-p target))
        (remhash "survey_probe" tables)
        (setf (pg-class-name updated) "renamed_probe"
              (gethash "renamed_probe" tables) updated)
        (rove:ok (maintenance-survey-target-current-p target))
        (incf (pg-class-heap-generation updated))
        (rove:ok (null (maintenance-survey-target-current-p target))))))

(rove:deftest mandatory-freeze-precedes-transaction-id-stop
    (let* ((*catalog* (make-catalog))
           (*wal-ready* nil)
           (oldest 1000)
           (table (make-pg-class :oid 62 :name "freeze_probe" :relfilenode 6201
                                 :relfrozenxid oldest
                                 :autovacuum-options (list :autovacuum_enabled nil)))
           (database (make-database :oid 5 :name "postgres"))
           (retry (make-hash-table :test #'equal)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "freeze_probe" (database-tables database)) table)
      (dolist (age (list +autovacuum-freeze-max-age+ 2000000000))
        (let ((*next-xid* (+ oldest age 1)))
          (rove:ok (eq table (second (mandatory-vacuum-candidate *next-xid* retry 0 age))))
          (sb-thread:with-mutex (*xid-lock*)
            (rove:ok (null (xid-check-allocation-under-lock oldest))))))
      (let ((*next-xid* (+ oldest (- #x7fffffff 3000000))))
        (sb-thread:with-mutex (*xid-lock*)
          (rove:ok
           (signals-sqlstate-p "55000" (xid-check-allocation-under-lock oldest)))))))

(rove:deftest mandatory-toast-freeze-selection-crosses-the-xid-epoch
    (let* ((*catalog* (make-catalog))
           (epoch (ash 1 32))
           (age 100000)
           (toast (make-pg-toast :relfrozenxid (- (+ epoch 5) age)))
           (table (make-pg-class :oid 62 :name "epoch_probe" :relfilenode 6201
                                 :relfrozenxid (1- epoch) :toast toast
                                 :autovacuum-options (list :autovacuum_enabled nil)))
           (database (make-database :oid 5 :name "postgres"))
           (retry (make-hash-table :test #'equal))
           (key (autovacuum-job-key database table 6201 :toast))
           (heap-key (autovacuum-job-key database table 6201 :heap)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "epoch_probe" (database-tables database)) table)
      (rove:ok (null (mandatory-vacuum-candidate (+ epoch 5) retry 0 age)))
      (rove:ok (equal (mandatory-vacuum-candidate (+ epoch 6) retry 0 age)
                      (list database table 6201 key)))
      (setf (gethash key retry) 5)
      (rove:ok (null (mandatory-vacuum-candidate (+ epoch 6) retry 4 age)))
      (rove:ok (equal (mandatory-vacuum-candidate (+ epoch age) retry 4 age)
                      (list database table 6201 heap-key)))
      (rove:ok (equal (mandatory-vacuum-candidate (+ epoch 6) retry 5 age)
                      (list database table 6201 key)))))

(rove:deftest configured-freeze-age-preserves-the-removal-horizon
    (let ((*startup-server-settings* (make-hash-table :test #'equal)))
      (setf (gethash "autovacuum_freeze_max_age" *startup-server-settings*)
            (list :value 100000))
      (rove:ok (= (vacuum-compute-freeze-cutoff 3 100020 100020) 50020)
               "The default minimum age is capped at half the configured maximum")
      (rove:ok (= (vacuum-compute-freeze-cutoff 3 20000 100020) 20000)
               "An older snapshot further limits the cutoff")
      (rove:ok (= (vacuum-compute-freeze-cutoff 3 30000 100020 :forced-freeze-cutoff 70000) 30000)
               "An explicitly forced cutoff still respects the snapshot")
      (rove:ok (= (vacuum-compute-freeze-cutoff 3 1000 1000) +first-normal-xid+)
               "The normal cutoff cannot precede the first normal XID")))

(rove:deftest maintenance-survey-drops-superseded-heap-cursors
    (let ((*maintenance-counters* (make-hash-table :test #'eql))
          (node 1000))
      (let* ((target (make-maintenance-survey-target :node node))
             (counters (maintenance-survey-counter-entry target)))
        (incf (maintenance-counters-dead counters))
        (rove:ok (eq counters (maintenance-survey-counter-entry target))
                 "DML can add pressure without invalidating a scan")
        (incf (maintenance-counters-vacuum-revision counters))
        (rove:ok (null (maintenance-survey-counter-entry target))
                 "successful VACUUM replaces the partial estimate"))
      (let ((target (make-maintenance-survey-target :node node)))
        (maintenance-survey-counter-entry target)
        (remhash node *maintenance-counters*)
        (setf (gethash node *maintenance-counters*) (make-maintenance-counters))
        (rove:ok (null (maintenance-survey-counter-entry target))
                 "TRUNCATE invalidates the old cursor even with the same node"))))

(rove:deftest test-revalidated-relation-locks-retry-and-release
    (let ((state-count 0)
          (acquisitions '())
          (releases '())
          (callback-count 0)
          (result nil))
      (setf result
            (call-with-revalidated-relation-locks
             (lambda ()
               (incf state-count)
               (if (= state-count 1) 10 20))
             #'list
             (lambda (requested publish)
               (let ((locked (copy-list requested))
                     (token (gensym "TEST-LOCK-")))
                 (push (list locked token) acquisitions)
                 (funcall publish locked token)
                 (values locked token)))
             (lambda (locked token)
               (push (list locked token) releases))
             (lambda (captured current locked)
               (and (= captured current)
                    (member current locked :test #'=)))
             (lambda (current)
               (incf callback-count)
               current)))
      (rove:ok (and (= result 20)
                    (= callback-count 1)
                    (= state-count 4))
               "relation-lock revalidation retries stale state and runs once")
      (rove:ok (and (equal (mapcar #'first (reverse acquisitions)) '((10) (20)))
                    (equal (reverse acquisitions) (reverse releases)))
               "relation-lock retry releases each acquired gate before retry/return")))

(rove:deftest test-revalidated-relation-locks-release-after-revalidation-error
    (let ((released nil)
          (provider-calls 0)
          (propagated nil))
      (setf propagated
            (handler-case
                (progn
                  (call-with-revalidated-relation-locks
                   (lambda ()
                     (incf provider-calls)
                     (if (= provider-calls 1)
                         10
                         (error "injected relation-state failure")))
                   #'list
                   (lambda (requested publish)
                     (funcall publish requested :test-token)
                     (values requested :test-token))
                   (lambda (locked token)
                     (setf released
                           (and (equal locked '(10)) (eq token :test-token))))
                   (lambda (&rest arguments)
                     (declare (ignore arguments))
                     t)
                   (lambda (current)
                     (declare (ignore current))
                     :unexpected))
                  nil)
              (error (condition)
                (search "injected relation-state failure"
                        (princ-to-string condition)))))
      (rove:ok propagated
               "relation-state errors propagate from lock revalidation")
      (rove:ok released
               "relation-lock gates release when state revalidation signals")))

(rove:deftest vacuum-tid-key-keeps-block-and-offset-distinct
    (rove:ok (not (= (btree-tid-key 0 #x8001)
                     (btree-tid-key 1 1))))
  (rove:ok (not (= (btree-tid-key #xffffffff #xffff)
                   (btree-tid-key #xffff #xffff)))))

(rove:deftest vacuum-rebuilds-postings-on-displaced-pages
    (let* ((key (encode-index-key '(42) '(:int4)))
           (entries (list (list key 1 1) (list key 2 1) (list key 4 1)))
           (posting (make-btree-leaf-posting :key key :entries entries :count 3))
           (page (btree-page-build (list posting) nil))
           (original (copy-seq page))
           (size (length page))
           (backing (make-array (+ size 5) :element-type '(unsigned-byte 8)))
           (displaced (make-array size :element-type '(unsigned-byte 8)
                                       :displaced-to backing :displaced-index-offset 5))
           (dead (make-btree-vacuum-dead-tids '((2 . 1)))))
      (replace displaced page)
      (let ((expected (btree-vacuum-rebuild-leaf page dead))
            (actual (btree-vacuum-rebuild-leaf displaced dead)))
        (rove:ok (equal '((1 . 1) (4 . 1)) (collect-test-leaf-tids expected key)))
        (rove:ok (equalp expected actual)))
      (rove:ok (equalp page original))
      (rove:ok (equalp displaced original))))

(rove:deftest toast-live-tuple-estimates-retain-density-across-frozen-pages
    (let ((previous '(10 1/2 5 5 10 30)))
      (dolist (sample `((10 10 5 nil 5)
                        (0 0 0 nil 0)
                        (1 1 2 nil 2)
                        (10 5 10 ,previous 25)
                        (10 1 1 ,previous 30)
                        (20 1 1 ,previous 58)
                        (7 2 4 nil 14)
                        (6 1 2 nil nil)
                        (100 2 3 nil 150)
                        (101 2 3 nil nil)))
        (destructuring-bind (pages scanned live prior expected) sample
          (rove:ok (eql expected (vacuum-estimate-reltuples
                                  pages scanned live (sixth prior) (fifth prior))))))))

(rove:deftest vacuum-block-keyed-dead-tids-match-flat-membership
    (let* ((tids '((3 . 1) (3 . 14) (7 . 4) (3 . 14) (3 . 10) (3 . 11)
                   (4294967295 . 10) (4294967295 . 2048)))
           (flat (make-flat-btree-vacuum-dead-tids tids))
           (blocks (make-btree-vacuum-dead-tids tids))
           (table (btree-vacuum-tid-blocks-table blocks)))
      (rove:ok (typep (gethash 3 table) 'simple-bit-vector))
      (rove:ok (integerp (gethash 7 table)))
      (dolist (block '(3 4 7 3 4294967295 7))
        (dolist (offset '(0 1 4 10 11 14 2048 65535))
          (let ((key (btree-tid-key block offset)))
            (rove:ok (eq (not (null (btree-vacuum-dead-tid-p flat key)))
                         (not (null (btree-vacuum-dead-tid-p blocks key))))))))
      (dolist (offset '(0 65535))
        (let* ((tids (list (cons 3 2) (cons 3 offset) (cons 4 1)))
               (fallback (make-btree-vacuum-dead-tids tids)))
          (rove:ok (hash-table-p fallback))
          (loop for (block . member) in tids
                do (rove:ok (btree-vacuum-dead-tid-p fallback
                                                     (btree-tid-key block member))))))))

(rove:deftest vacuum-block-bitmap-grows-without-losing-offsets
    (let* ((store (make-btree-vacuum-dead-tids
                   '((1 . 2) (1 . 3) (1 . 7) (1 . 9) (1 . 64) (1 . 2048)
                     (2 . 1) (2 . 2) (2 . 3) (2 . 4)
                     (3 . 128) (3 . 1) (3 . 2) (3 . 3))))
           (table (btree-vacuum-tid-blocks-table store)))
      (rove:ok (= (length (gethash 1 table)) +btree-vacuum-offset-limit+))
      (rove:ok (= (length (gethash 2 table)) 64))
      (rove:ok (= (length (gethash 3 table)) 256))
      (dolist (offset '(2 3 7 9 64 2048))
        (rove:ok (btree-vacuum-dead-tid-p store (btree-tid-key 1 offset))))
      (rove:ok (btree-vacuum-dead-tid-p store (btree-tid-key 3 128)))
      (rove:ok (not (btree-vacuum-dead-tid-p store (btree-tid-key 2 64))))))

(rove:deftest vacuum-enumerates-inline-and-bitmap-offsets
    (dolist (offsets '(nil (1) (11 5 41) (3 11 5 41 2048)))
      (let ((entry (reduce #'btree-vacuum-add-block-offset offsets :initial-value nil))
            (seen nil))
        (map-btree-vacuum-block-offsets (lambda (offset) (push offset seen)) entry)
        (rove:ok (equal (if (typep entry 'simple-bit-vector) (nreverse seen) (sort seen #'<))
                        (sort (copy-list offsets) #'<))))))

(rove:deftest vacuum-leaf-probes-plain-tids-in-place
    (let* ((key (make-array 1 :element-type '(unsigned-byte 8) :initial-element 42))
           (page (btree-page-build (list (list key 3 1) (list key 4 2)) nil))
           (dead (make-hash-table :test #'eql)))
      (setf (gethash (btree-tid-key 4 1) dead) t)
      (rove:ok (null (btree-vacuum-rebuild-leaf page dead)))
      (setf (gethash (btree-tid-key 4 2) dead) t)
      (rove:ok (eq :copy (btree-vacuum-leaf-action page dead)))
      (rove:ok (equalp (btree-vacuum-rebuild-leaf page dead)
                       (btree-page-build (list (list key 3 1)) nil)))
      (setf (gethash (btree-tid-key 3 1) dead) t)
      (rove:ok (equalp (btree-vacuum-rebuild-leaf page dead)
                       (btree-page-build nil nil)))
      (page-set-u16 page (page-get-lp page 2) 0)
      (rove:ok (rove:signals (btree-vacuum-rebuild-leaf page dead) 'pg-error))))

(rove:deftest vacuum-leaf-packs-unequal-survivors
    (flet ((entry (byte length block)
             (list (make-array length :element-type '(unsigned-byte 8) :initial-element byte)
                   block 1)))
      (dolist (width '(39 248 249 1023))
        (let* ((first (entry 1 1 3))
               (removed (entry 2 17 4))
               (last (entry 3 width 5))
               (page (btree-page-build (list first removed last) nil))
               (expected (btree-page-build (list first last) nil))
               (adjustable (make-array (length page) :element-type '(unsigned-byte 8)
                                                     :initial-contents page :adjustable t))
               (dead (make-hash-table :test #'eql)))
          (setf (gethash (btree-tid-key 4 1) dead) t)
          (rove:ok (equalp (btree-vacuum-rebuild-leaf page dead) expected))
          (rove:ok (equalp (btree-vacuum-rebuild-leaf adjustable dead) expected))))))

(rove:deftest delete-batch-collects-claimed-physical-external-attributes
    (dolist (offsets-p '(nil t))
      (call-with-wal-scan-test-files
       nil 0
       (lambda ()
         (let* ((*relation-streams* (make-hash-table :test #'equal))
                (*wal-ready* nil)
                (*backend* (make-backend :xid 44))
                (*current-snapshot* (make-snapshot-struct :xmin 44 :xmax 45 :curcid 0))
                (node 7374)
                (columns (vector (make-pg-column :attnum 1 :type :text)))
                (pointer (make-heap-external-varlena :raw-size 5004 :external-info 5000
                                                     :id-width 4 :value-id 1 :relation-id 2))
                (page (page-init))
                (inline (make-htup :block 0 :offnum 1 :infomask 0))
                (external (make-htup :block 0 :offnum 2 :infomask 0))
                (absent (make-htup :block 0 :offnum 3)))
           (unwind-protect
                (progn
                  (smgr-create node)
                  (heap-page-add-tuple page (form-heap-tuple #("inline") columns +frozen-xid+ 0 0 0 0)
                                       0 nil)
                  (heap-page-add-tuple page (form-heap-tuple (vector pointer) columns +frozen-xid+ 0 0 0 0)
                                       0 nil)
                  (buf-write node 0 page)
                  (let ((original (buf-read node 0)))
                    (multiple-value-bind (accepted pointers)
                        (heapam-delete-page-candidates node 0 (if offsets-p '(1 2 3) (list inline external absent)) 44 0
                                                       :toast-columns columns)
                      (rove:ok (null accepted))
                      (rove:ok (null pointers)))
                    (rove:ok (equalp original (buf-read node 0))))
                  ;; The scan candidate has no values and no external flag.
                  (multiple-value-bind (accepted pointers)
                      (heapam-delete-page-candidates node 0 (if offsets-p '(1 2) (list inline external)) 44 0
                                                     :toast-columns columns)
                    (rove:ok accepted)
                    (rove:ok (equalp pointers (list pointer)))))
             (smgr-close-all)))))))

(rove:deftest update-batch-relinks-same-page-and-restores-savepoint
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*heap-fsms* (make-hash-table :test #'eql))
              (*combo-command-ids* (make-hash-table :test #'eql))
              (*wal-ready* nil)
              (*backend* (make-backend :xid 44 :savepoints (list t)))
              (*current-snapshot* (make-snapshot-struct :xmin 44 :xmax 45 :curcid 0))
              (node 7374)
              (columns (vector (make-pg-column :attnum 1 :type :int4)))
              (page (page-init))
              (candidates (loop for i from 1 to 2 collect (make-htup :block 0 :offnum i)))
              (tuples (loop for i from 11 to 12 collect (form-heap-tuple (vector i) columns 44 0 0 0 0))))
         (unwind-protect
              (progn
                (smgr-create node)
                (loop for i from 1 to 2
                      do (heap-page-add-tuple page (form-heap-tuple (vector i) columns +frozen-xid+ 0 0 0 0)
                                              0 nil))
                (buf-write node 0 page)
                (with-write-lock
                  (rove:ok (null (heapam-update-page-candidates
                                  node (list (first candidates) (make-htup :block 0 :offnum 3))
                                  tuples 44 0)))
                  (rove:ok (null (backend-heap-undo-log *backend*)))
                  (rove:ok (equal '((0 . 3) (0 . 4)) (heapam-update-page-candidates node candidates tuples 44 0))))
                (loop for i from 1 to 2
                      for old = (heapam-get-tuple node 0 i columns)
                      do (rove:ok (= 44 (htup-xmax old)))
                         (rove:ok (= (+ i 2) (htup-ctid-offnum old)))
                         (rove:ok (= (+ i 10) (aref (htup-values (heapam-get-tuple node 0 (+ i 2) columns)) 0))))
                (undo-heap-to-savepoint nil)
                (loop for i from 1 to 2
                      for old = (heapam-get-tuple node 0 i columns)
                      do (rove:ok (zerop (htup-xmax old)))
                         (rove:ok (= i (htup-ctid-offnum old)))
                         (rove:ok (null (heapam-get-tuple node 0 (+ i 2) columns)))))
           (smgr-close-all))))))

(rove:deftest literal-insert-unique-range-requires-empty-physical-span
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*backend* (make-backend :xid 44))
              (node 7374)
              (index (make-pg-index :relfilenode node :unique-p t)))
         (labels ((key (value) (encode-index-key (list value) '(:int8)))
                  (check (predicate values)
                    ;; The preceding index's keys would make this check fail.
                    (let ((index-values (loop for value in values append (list 10 value))))
                      (funcall predicate index 1 2
                               (map 'simple-vector #'key index-values)
                               (map 'simple-bit-vector
                                    (lambda (value)
                                      (if (index-key-requires-uniqueness-check-p index (list value)) 1 0))
                                    index-values))))
                  (empty-p (&rest values)
                    (check #'literal-insert-unique-range-empty-p values))
                  (free-p (&rest values)
                    (check #'insert-batch-unique-keys-free-p values)))
           (unwind-protect
                (progn
                  (btree-init node)
                  (call-with-btree-relation-write-lock
                   node
                   (lambda ()
                     (with-write-lock
                       (btree-insert-unlocked node (key 10) 7 1)
                       (let ((keys (vector (key +null+) (key 10)))
                             (owner (make-htup :block 7 :offnum 1))
                             (other (make-htup :block 7 :offnum 2)))
                         ;; A skipped NULL still consumes its own row position.
                         (rove:ok (insert-batch-unique-keys-free-p index 0 1 keys #*01 (list other owner)))
                         (rove:ok (not (insert-batch-unique-keys-free-p index 0 1 keys #*01 (list owner other)))))
                       (rove:ok (empty-p 11 12))
                       (let ((candidates (list (make-htup :block 7 :offnum 1)
                                               (make-htup :block 7 :offnum 2))))
                         (multiple-value-bind (free leaves)
                             (insert-batch-unique-keys-free-p index 0 1 (vector (key 11) (key 12))
                                                              #*11 candidates)
                           (rove:ok free)
                           (rove:ok (equalp leaves #(1 1))))
                         (rove:ok (equal '(t) (multiple-value-list
                                               (insert-batch-unique-keys-free-p
                                                index 0 1 #(nil nil) #*00 candidates)))))
                       (rove:ok (not (empty-p 9 11)))
                       (rove:ok (not (empty-p 10 11)))
                       (rove:ok (not (empty-p 12 12)))
                       (rove:ok (not (empty-p 13 12)))
                       (rove:ok (empty-p 11 +null+ +null+ 12))
                       (rove:ok (free-p 13 12 9))
                       (rove:ok (free-p 9 11))
                       (rove:ok (not (free-p 13 9 10)))
                       (rove:ok (not (free-p 13 9 13)))
                       ;; Probe independently encoded wide keys with a common prefix.
                       ;; The first pair descends, ruling out the empty-range shortcut.
                       (let ((prefix (make-string 126 :initial-element #\x)))
                         (flet ((wide (suffix)
                                  (encode-index-key (list (concatenate 'string prefix suffix)) '(:text))))
                           (rove:ok (insert-batch-unique-keys-free-p
                                     index 0 1 (vector (wide "z") (wide "a") (wide "m")) #*111))
                           (rove:ng (insert-batch-unique-keys-free-p
                                     index 0 1 (vector (wide "z") (wide "a") (wide "z")) #*111))))
                       (multiple-value-bind (free leaves) (free-p 13 +null+ 9 +null+)
                         (rove:ok free)
                         (rove:ok (equalp leaves #(1 nil 1 nil))))
                       (setf (pg-index-nulls-not-distinct-p index) t)
                       (rove:ok (not (empty-p +null+ +null+)))
                       (rove:ok (not (free-p 13 +null+ 9 +null+)))
                       ;; Cross clean leaves before this statement dirties a page.
                       (loop for i from 20 to 1220 by 2
                             do (btree-insert-unlocked node (key i) i 1))
                       (let ((*btree-equality-probe-pages* (make-btree-equality-probe-workspace))
                             (*wal-dirty-store* nil))
                         (rove:ok (plusp (btree-read-meta node)))
                         (rove:ok (free-p 1219 21 601))
                         (let ((leaf (btree-probe-leaf *btree-equality-probe-pages*)))
                           (rove:ok (not (free-p 601 21 1220)))
                           (rove:ok (and leaf (eq leaf (btree-probe-leaf *btree-equality-probe-pages*))))))))))
             (smgr-close-all)
             (btree-forget node)))))))

(rove:deftest batch-leaf-hints-survive-posting-rebuild
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*backend* (make-backend :xid 44))
              (node 7377)
              (key (encode-index-key (list (make-string 220 :initial-element #\x)) '(:text)))
              (count 0)
              (seen nil))
         (unwind-protect
              (progn
                (btree-init node)
                (with-btree-relation-lock (node)
                  (with-write-lock
                    (let* ((root (nth-value 1 (btree-read-meta node)))
                           (hints (vector root root))
                           (route (make-btree-insert-route :checked-leaves hints))
                           (page (buf-read node root)))
                      (setf count (floor (page-free-space page)
                                         (+ +size-of-item-id+ (maxalign (length (encode-leaf-entry key 0 1))))))
                      (dotimes (i count) (btree-insert-unlocked node key i 1))
                      (rove:ng (btree-plain-leaf-room-p (buf-read node root) key))
                      (btree-insert-batch-unlocked node route (vector key key) 0 1
                                                   (list (cons count 1) (cons (1+ count) 1)) nil)
                      (rove:ok (eq hints (btree-insert-route-checked-leaves route)))
                      (rove:ok (zerop (btree-read-meta node))))))
                (btree-some-equal-tid node key
                                      (lambda (block off)
                                        (push (cons block off) seen)
                                        nil))
                (rove:ok (equal (nreverse seen)
                                (loop for i below (+ count 2) collect (cons i 1)))))
           (smgr-close-all)
           (btree-forget node))))))

(rove:deftest batch-unique-leaf-hints-expire-on-split
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*relation-streams* (make-hash-table :test #'equal))
             (*wal-ready* nil)
             (*backend* (make-backend :xid 44))
             (suffix (make-string 220 :initial-element #\x)))
         (flet ((key (n) (encode-index-key (list n suffix) '(:int4 :text))))
           (loop for node in '(7375 7376) for initial in '(0 80)
                 for index = (make-pg-index :relfilenode node :unique-p t)
                 for keys = (map 'simple-vector #'key (loop for i below 64 collect (mod (* 19 i) 64)))
                 do (unwind-protect
                         (progn
                           (btree-init node)
                           (with-btree-relation-lock (node)
                             (with-write-lock
                               ;; Force a root split, then a leaf split under an existing root.
                               (dotimes (i initial)
                                 (btree-insert-unlocked node (key (+ i 1000)) (+ i 1000) 1))
                               (let ((before (buf-nblocks node))
                                     (root (nth-value 1 (btree-read-meta node))))
                                 (multiple-value-bind (free hints)
                                     (insert-batch-unique-keys-free-p
                                      index 0 1 keys (make-array 64 :element-type 'bit :initial-element 1))
                                   (rove:ok free)
                                   (rove:ok (and hints (every (lambda (block) (eql block 1)) hints)))
                                   (let ((route (make-btree-insert-route :checked-leaves hints)))
                                     (loop for row below 64
                                           for leaves = (btree-insert-route-checked-leaves route)
                                           do (btree-insert-unlocked node (svref keys row) row 1
                                                                     (and leaves (svref leaves row)) nil route)
                                              (when (zerop row)
                                                (rove:ok (btree-insert-route-checked-leaves route))))
                                     (rove:ok (null (btree-insert-route-checked-leaves route)))))
                                 (rove:ok (> (buf-nblocks node) before))
                                 (rove:ok (eq (plusp initial) (= root (nth-value 1 (btree-read-meta node))))))))
                           (rove:ok (loop for k across keys for row from 0
                                          always (btree-some-equal-tid
                                                  node k (lambda (block offset)
                                                           (and (= block row) (= offset 1)))))))
                      (smgr-close-all)
                      (btree-forget node))))))))

(rove:deftest btree-packed-rebuild-preserves-posting-boundaries
    (dolist (width '(4 8 16 127))
      (let* ((*btree-posting-scratch-cell* (list nil))
             (key (make-array width :element-type '(unsigned-byte 8) :initial-element 71))
             (posting (make-btree-leaf-posting
                       :key key :count 80
                       :entries (loop for block from 10 below 90
                                      collect (list key block 1))))
             (page (btree-page-build (list posting) nil))
             (fragmented (copy-seq page)))
        (page-set-u16 fragmented +pd-upper-off+ (page-lower fragmented))
        (rove:ok (equalp (btree-rebuild-packed-leaf fragmented key 90 1)
                         (btree-page-build (list posting (list key 90 1)) nil)))
        (rove:ok (null (car *btree-posting-scratch-cell*)))
        (let ((next-block
                (loop for block from 90
                      while (page-add-item page (encode-leaf-entry key block 1) :allow-reuse nil)
                      finally (return block)))
              (original (copy-seq page)))
          (multiple-value-bind (entries postings-p) (btree-page-entries page nil t)
            (rove:ok postings-p)
            (let* ((inserted (btree-insert-packed-leaf-entry entries (list key next-block 1)))
                   (expected (btree-page-build (btree-pack-leaf-entries inserted) nil))
                   (rebuilt (btree-rebuild-packed-leaf page key next-block 1)))
              (rove:ok (and expected rebuilt (equalp rebuilt expected)))
              (let* ((scratch (car *btree-posting-scratch-cell*))
                     (source (copy-seq page)))
                (rove:ok (typep scratch '(simple-array (unsigned-byte 8) (#.+blcksz+))))
                (fill scratch #xff)
                (let ((reused (btree-rebuild-packed-leaf source key next-block 1)))
                  (rove:ok (eq scratch (car *btree-posting-scratch-cell*)))
                  (rove:ok (and reused (equalp reused expected)))
                  (rove:ok (equalp source page))
                  (fill scratch 0)
                  (fill source #xff)
                  (rove:ok (equalp reused expected))))))
          (rove:ok (null (btree-rebuild-packed-leaf page key 12 2)))
          (rove:ok (equalp page original))))))

(rove:deftest packed-leaf-rebuild-respects-line-pointer-boundary
    ;; 408 eight-byte keys leave eight free bytes. One posting saves
    ;; twelve bytes, enough for one more singleton of the same width.
    (let* ((entries (loop for i below 408
                          for key = (make-array 8 :element-type '(unsigned-byte 8) :initial-element 0)
                          do (setf (aref key 6) (ash i -8)
                                   (aref key 7) (ldb (byte 8 0) i))
                          collect (list key i 1)))
           (page (btree-page-build entries nil))
           (original (copy-seq page))
           (key (caar entries))
           (rebuilt (btree-rebuild-packed-leaf page key 0 2)))
      (rove:ok (zerop (page-free-space rebuilt)))
      (rove:ok (equalp rebuilt (btree-page-build
                                (btree-pack-leaf-entries
                                 (list* (first entries) (list key 0 2) (rest entries))) nil)))
      (rove:ok (equalp original page))
      (let ((wide (make-array 9 :element-type '(unsigned-byte 8) :initial-element 255)))
        (setf (aref (first (second entries)) 7) 0)
        (let* ((full (btree-page-build entries nil))
               (before (copy-seq full)))
          (rove:ok (null (btree-rebuild-packed-leaf full wide 408 1)))
          (rove:ok (equalp full before))))))

(rove:deftest btree-plain-leaf-slot-checks-posting-bounds
    (let* ((key (make-array 8 :element-type '(unsigned-byte 8) :initial-element 71))
           (posting (make-btree-leaf-posting
                     :key key :count 80
                     :entries (loop for block from 10 below 90 collect (list key block 1))))
           (page (btree-page-build (list posting) nil))
           (portable (make-array (length page) :element-type '(unsigned-byte 8)
                                               :initial-contents page :adjustable t)))
      (dolist (buffer (list page portable))
        (rove:ok (= 1 (btree-plain-leaf-insert-slot buffer key 9 2)))
        (rove:ok (null (btree-plain-leaf-insert-slot buffer key 12 2)))
        (rove:ok (= 2 (btree-plain-leaf-insert-slot buffer key 90 2)))
        (multiple-value-bind (start flag length) (page-get-lp buffer 1)
          (page-set-lp buffer 1 start flag (1- length)))
        (rove:ok (signals-sqlstate-p "XX001" (btree-plain-leaf-insert-slot buffer key 12 2))))))

(rove:deftest btree-packed-prefix-pages-handle-segmented-postings-and-holes
    (flet ((octets (&rest bytes)
             (make-array (length bytes) :element-type '(unsigned-byte 8)
                                        :initial-contents bytes)))
      (let* ((prefix (octets 42))
             (logical (octets 42 43))
             (payload (octets 1 2 0 0 0 1 0 0 0 0 42 0 1 0 0 0 1 0 0 0 43))
             (key (make-btree-storage-key :logical logical :payload payload))
             (posting (make-btree-leaf-posting
                       :key key :count 3 :entries (list (list key 3 1)
                                                        (list key 4 2)
                                                        (list key 5 3))))
             (branch (btree-page-build
                      (list (cons (octets 40) 10) (cons prefix 11)
                            (cons logical 12) (cons (octets 43) 13)) t))
             (leaf (btree-page-build
                    (list (list prefix 2 1) posting
                          (list logical 6 4) (list (octets 43) 7 5)) nil)))
        (rove:ok (equal (btree-prefix-page-children branch prefix) '(10 11 12)))
        (let ((checked (make-array 8 :fill-pointer 0))
              (unordered (btree-page-build
                          (list (list (octets 44) 21 1) (list (octets 42) 22 1)) nil)))
          (rove:ok (equal (btree-prefix-page-items branch prefix 1 nil checked) '(10 11 12)))
          (rove:ok (equal (aref checked 0) '(1 . t)))
          (rove:ok (equal (btree-prefix-page-items branch logical 1 nil checked) '(11 12)))
          (rove:ok (equal (mapcar #'rest (btree-prefix-page-items unordered prefix 2 t checked))
                          '((22 1))))
          (rove:ok (equal (aref checked 1) '(2)))
          (rove:ok (equal (mapcar #'rest (btree-prefix-page-items unordered prefix 2 t checked))
                          '((22 1)))))
        (page-set-lp branch 2 0 +lp-unused+ 0)
        (page-set-lp leaf 3 0 +lp-unused+ 0)
        (rove:ok (null (btree-prefix-page-entries leaf (octets 255 255))))
        (let ((end-leaf (btree-page-build
                         (list (list (octets 254 255) 98 1)
                               (list (octets 255) 99 1)
                               (list (octets 255 255) 100 1)) nil)))
          (let ((checked (make-array 8 :fill-pointer 0)))
            (rove:ok (equal (mapcar #'rest (btree-prefix-page-items end-leaf (octets 254) 3 t checked))
                            '((98 1))))
            (rove:ok (equal (aref checked 0) '(3 . t)))
            (rove:ok (equal (mapcar #'rest (btree-prefix-page-items end-leaf (octets 255) 3 t checked))
                            '((99 1) (100 1))))))
        (let ((corrupt-leaf (copy-seq leaf)))
          (page-set-lp corrupt-leaf 4 0 +lp-normal+ 8)
          (rove:ok (rove:signals (btree-prefix-page-entries corrupt-leaf prefix) 'pg-error)))
        (rove:ok (= (length (btree-prefix-page-entries leaf (octets))) 5))
        (rove:ok (equal (mapcar #'rest (btree-prefix-page-entries leaf prefix))
                        '((2 1) (3 1) (4 2) (5 3))))
        (rove:ok (equal (btree-prefix-page-children branch prefix) '(10 12)))
        (let ((entries (btree-prefix-page-entries leaf logical)))
          (rove:ok (equal (mapcar #'rest entries) '((3 1) (4 2) (5 3))))
          (rove:ok (every (lambda (entry)
                            (equalp (btree-logical-key (first entry)) logical))
                          entries))
          (fill leaf 0)
          (rove:ok (equalp (btree-storage-key-payload (caar entries)) payload))))))

(rove:deftest btree-prefix-workspace-reuses-only-its-own-index-metadata
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*wal-ready* nil)
              (*backend* (make-backend :xid 44))
              (first-node 990731)
              (other-node 990732)
              (read-meta (symbol-function 'btree-read-meta))
              (reads nil)
              (workspace (make-btree-prefix-scan-workspace first-node)))
         (unwind-protect
              (progn
                (btree-init first-node)
                (btree-init other-node)
                (dotimes (i 80)
                  (btree-insert first-node (encode-index-key (list i) '(:int4)) i 1))
                (btree-insert other-node (encode-index-key (list 97) '(:int4)) 97 1)
                (setf (symbol-function 'btree-read-meta)
                      (lambda (node)
                        (push node reads)
                        (funcall read-meta node)))
                (with-btree-relation-lock (first-node)
                  (let ((entries (btree-prefix-entries-unlocked first-node #() workspace)))
                    (rove:ok (= (length entries) 80))
                    (rove:ok (equalp entries (btree-prefix-entries-unlocked first-node #() workspace)))))
                (with-btree-relation-lock (other-node)
                  (let ((entries (btree-prefix-entries-unlocked other-node #() workspace)))
                    (rove:ok (equal (mapcar #'second entries) '(97)))))
                (rove:ok (equal reads (list other-node first-node))))
           (setf (symbol-function 'btree-read-meta) read-meta)
           (smgr-close-all)
           (btree-forget first-node)
           (btree-forget other-node))))))

(rove:deftest toast-chunk-key-matches-the-composite-index-encoding
    (let ((ids (list +null+ 0 1 255 256 #xffff #x80000000 #xffffffff))
          (sequences (list +null+ (- (ash 1 31)) -65536 -1 0 1 256 (1- (ash 1 31)))))
      (rove:ok (loop for id in ids
                     always (loop for sequence in sequences
                                  always (equalp (toast-chunk-key id sequence)
                                                 (encode-index-key (list id sequence)
                                                                   '(:oid :int4))))))))

(rove:deftest vacuum-leaf-probes-validate-segmented-keys-on-miss
    (let* ((logical (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(42 43)))
           (payload (make-array 21 :element-type '(unsigned-byte 8) :initial-element 0))
           (dead (make-hash-table :test #'eql)))
      ;; One literal PGLZ token followed by an uncompressed segment.
      (setf (aref payload 0) 1)
      (page-set-u32 payload 1 2)
      (page-set-u32 payload 5 1)
      (setf (aref payload 10) (aref logical 0))
      (page-set-u32 payload 12 1)
      (page-set-u32 payload 16 1)
      (setf (aref payload 20) (aref logical 1))
      (let* ((key (make-btree-storage-key :logical logical :payload payload))
             (page (btree-page-build (list (list key 3 1) (list logical 4 1) (list key 5 1)) nil)))
        (rove:ok (null (btree-vacuum-leaf-action page dead)))
        (rove:ok (null (btree-vacuum-rebuild-leaf page dead)))
        (let* ((entry (first (btree-page-entries page nil)))
               (decoded (first entry)))
          (rove:ok (equal (rest entry) '(3 1)))
          (rove:ok (equalp (btree-storage-key-logical decoded) logical))
          (rove:ok (equalp (btree-storage-key-payload decoded) payload))
          (setf (aref (btree-storage-key-logical decoded) 0) 0
                (aref (btree-storage-key-payload decoded) 0) 0)
          (let ((reread (first (first (btree-page-entries page nil)))))
            (rove:ok (equalp (btree-storage-key-logical reread) logical))
            (rove:ok (equalp (btree-storage-key-payload reread) payload))))
        (let ((bad-span (copy-seq page)))
          (page-set-lp bad-span 2 0 +lp-normal+ 8)
          (rove:ok (rove:signals (btree-vacuum-rebuild-leaf bad-span dead) 'pg-error)))
        (let ((bad-length (copy-seq page))
              (pointer (+ +size-of-page-header+ +size-of-item-id+)))
          (page-set-u32 bad-length pointer
                        (logior #x80000000 (page-u32 bad-length pointer)))
          (rove:ok (rove:signals (btree-vacuum-rebuild-leaf bad-length dead) 'pg-error)))
        (setf (gethash (btree-tid-key 3 1) dead) t)
        (let* ((bad-token (copy-seq page))
               (offset (page-get-lp bad-token 1)))
          (setf (aref bad-token (+ offset 11)) 1)
          (rove:ok (rove:signals (btree-vacuum-rebuild-leaf bad-token dead) 'pg-error)))
        (rove:ok (eq :copy (btree-vacuum-leaf-action page dead)))
        (rove:ok (equalp (btree-vacuum-rebuild-leaf page dead)
                         (btree-page-build (list (list logical 4 1) (list key 5 1)) nil)))
        (let* ((other-dead (make-hash-table :test #'eql))
               (adjustable (make-array (length page) :element-type '(unsigned-byte 8)
                                                     :adjustable t :initial-contents page))
               (bad-later (copy-seq page)))
          (setf (gethash (btree-tid-key 4 1) other-dead) t)
          (rove:ok (equalp (btree-vacuum-rebuild-leaf page other-dead)
                           (btree-vacuum-rebuild-leaf adjustable other-dead)))
          ;; Finding a plain deletion must not skip the following segmented key.
          (setf (aref bad-later (+ (page-get-lp bad-later 3) 2)) 2)
          (rove:ok (rove:signals (btree-vacuum-rebuild-leaf bad-later other-dead) 'pg-error)))
        ;; A malformed key still fails validation when its TID is targeted.
        (let ((offset (page-get-lp page 1)))
          (setf (aref page (+ offset 2)) 2))
        (rove:ok (rove:signals (btree-vacuum-rebuild-leaf page dead) 'pg-error)))))

(rove:deftest test-vacuum-index-object-set-invariant
    (let ((first (make-pg-index :oid 987650 :name "first"))
          (second (make-pg-index :oid 987651 :name "second"))
          (replacement (make-pg-index :oid 987650 :name "first")))
      (rove:ok (same-index-object-set-p (list first second) (list second first))
               "VACUUM FULL accepts the same index objects in another order")
      (rove:ok (not (same-index-object-set-p (list first) (list replacement)))
               "VACUUM FULL rejects replacement metadata with the same OID")
      (rove:ok (not (same-index-object-set-p (list first first) (list first second)))
               "VACUUM FULL rejects duplicate entries in an index set")))

(rove:deftest vacuum-tuple-xid-expansion-across-wrap
    (let ((page (make-page))
          (offset +size-of-page-header+))
      (dolist (example (list (list 42 13 0 13 0)
                             (list (1- +xid-cycle+) 13 27 13 27)
                             (list (+ +xid-cycle+ 8) (- +xid-cycle+ 3) 4
                                   (- +xid-cycle+ 3) (+ +xid-cycle+ 4))
                             (list (+ +xid-cycle+ 8) +frozen-xid+ +invalid-xid+
                                   +frozen-xid+ +invalid-xid+)))
        (destructuring-bind (*next-xid* raw-xmin raw-xmax xmin xmax) example
          (page-set-u32 page (+ offset +heap-tuple-xmin-off+) raw-xmin)
          (page-set-u32 page (+ offset +heap-tuple-xmax-off+) raw-xmax)
          (rove:ok (equal (list raw-xmin xmin raw-xmax xmax)
                          (multiple-value-list
                           (vacuum-tuple-xids page offset))))))))

(rove:deftest full-rewrite-retains-parent-and-toast-versions
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*heap-fsms* (make-hash-table :test #'eql))
              (*toast-next-value-id* 1)
              (*backend* (make-backend))
              (columns (vector (make-pg-column :attnum 1 :type :bytea :storage #\e)))
              (old-toast (make-pg-toast :oid 7320 :relfilenode 7320 :index-oid 7321 :index-relfilenode 7321))
              (new-toast (make-pg-toast :oid 7330 :relfilenode 7330 :index-oid 7331 :index-relfilenode 7331))
              (source (make-pg-class :relfilenode 7310 :columns columns :toast old-toast))
              (target (make-pg-class :relfilenode 7311 :columns columns :toast new-toast))
              (page (page-init))
              (snapshot (make-snapshot-struct :xmin 43 :xmax 43 :curcid 0))
              (*current-snapshot* snapshot)
              (registration (make-snapshot-registration)))
         (clog-set 41 +clog-committed+)
         (clog-set 42 +clog-aborted+)
         (clog-set 43 +clog-committed+)
         (dolist (node '(7320 7330))
           (smgr-create node)
           (btree-init (1+ node)))
         (with-btree-relation-locks ('(7321))
           (with-write-lock
             ;; A dead first row forces both surviving versions to change slots.
             (loop for xmax in '(41 43 42) for id from 1
                   for value = (make-array 3000 :element-type '(unsigned-byte 8) :initial-element id)
                   for pointer = (toast-store-value-unlocked old-toast value id 41 id)
                   do (toast-delete-values-unlocked old-toast (list pointer) xmax id)
                      (heap-page-add-tuple page (form-heap-tuple (vector pointer) columns 41 xmax id 0 0) 0 nil))))
         (wal-buffer-write 7310 0 page)
         (wal-commit-maintenance)
         (register-active-snapshot snapshot registration)
         (unwind-protect
              (progn
                (vacuum-full-copy-heap source target 7311 43 42)
                (wal-commit-maintenance)
                (rove:ok (= (page-lp-count (buf-read 7311 0)) 2))
                (loop for slot from 1 for xmax in '(43 0) for id from 2
                      for tuple = (heapam-get-tuple 7311 0 slot columns)
                      for pointer = (aref (htup-values tuple) 0)
                      do (rove:ok (= (htup-xmin tuple) +frozen-xid+))
                         (rove:ok (= (htup-xmax tuple) xmax))
                         (rove:ok (= (htup-cid tuple) id))
                         (rove:ok (zerop (htup-ctid-block tuple)))
                         (rove:ok (= (htup-ctid-offnum tuple) slot))
                         (rove:ok (= (heap-external-varlena-relation-id pointer) 7330))
                         (rove:ok (equalp (toast-fetch-value new-toast pointer snapshot)
                                          (make-array 3000 :element-type '(unsigned-byte 8) :initial-element id)))
                         (with-btree-relation-locks ('(7331))
                           (let ((entries (btree-prefix-entries-unlocked
                                           7331 (encode-index-key (list (heap-external-varlena-value-id pointer)) '(:oid)))))
                             (rove:ok (> (length entries) 1))
                             (dolist (entry entries)
                               (let ((chunk (heapam-get-tuple 7330 (second entry) (third entry) *toast-chunk-columns*)))
                                 (rove:ok (= (htup-xmin chunk) +frozen-xid+))
                                 (rove:ok (= (htup-xmax chunk) xmax)))))))
                (flet ((visible-slots (snap)
                         (let ((slots nil))
                           (heapam-scan 7311 columns snap (lambda (tuple) (push (htup-offnum tuple) slots)))
                           (nreverse slots))))
                  (rove:ok (equal (visible-slots snapshot) '(1 2)))
                  (rove:ok (equal (visible-slots (make-snapshot-struct :xmin 44 :xmax 44 :curcid 0)) '(2)))))
           (release-snapshot-registration registration))))))

(rove:deftest full-rewrite-checks-cancel-at-page-boundaries
    (call-with-queued-clog-test
     (lambda ()
       (let* ((*heap-fsms* (make-hash-table :test #'eql))
              (*backend* (make-backend))
              (columns (vector (make-pg-column :attnum 1 :type :bytea :storage #\p)))
              (source (make-pg-class :relfilenode 7310 :columns columns))
              (publish (symbol-function 'publish-heap-insert-page)))
         (dotimes (block 2)
           (let* ((page (page-init))
                  (item (make-array 5000 :element-type '(unsigned-byte 8) :initial-element block)))
             (assert (heap-page-add-tuple page (form-heap-tuple (vector item) columns +frozen-xid+ 0 0 0 0) block nil))
             (wal-buffer-write 7310 block page)))
         (wal-commit-maintenance)
         (smgr-create 7312)
         (dotimes (cancel-after 2)
           (let* ((node (+ 7311 cancel-after))
                  (target (make-pg-class :relfilenode node :columns columns))
                  (published nil))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'publish-heap-insert-page)
                          (lambda (file block &rest args)
                            (multiple-value-prog1 (apply publish file block args)
                              (when (= file node)
                                (push block published)
                                (when (= block cancel-after)
                                  (setf (backend-cancel-pending *backend*) t))))))
                    (rove:ok (signals-sqlstate-p "57014" (vacuum-full-copy-heap source target node 10 5))))
               (setf (symbol-function 'publish-heap-insert-page) publish))
             (rove:ok (equal published (if (zerop cancel-after) '(0) '(1 0))))
             (rove:ok (null (pg-class-vacuum-page-estimate target)))
             (wal-discard-relation-pages (list node))
             (rove:ok (zerop (buf-nblocks node)))))
         (rove:ok (= (buf-nblocks 7310) 2))))))

(rove:deftest vacuum-reap-freezes-moved-survivors-across-wrap
    (let* ((*next-xid* (+ +xid-cycle+ 50))
           (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
           (source (page-init)) (target (make-page))
           (columns (vector (make-pg-column :attnum 1 :type :int4))))
      (setf (svref *clog-terminal-status-cache* 0) (+ +xid-cycle+ 17)
            (svref *clog-terminal-status-cache* 1) +clog-committed+
            (svref *clog-terminal-status-cache* 2) (+ +xid-cycle+ 23)
            (svref *clog-terminal-status-cache* 3) +clog-aborted+)
      (loop for slot from 1
            for xmin in (list 17 +frozen-xid+ 17 +frozen-xid+)
            for xmax in '(0 0 23 23)
            do (assert (= slot (page-add-item source (form-heap-tuple (vector slot) columns xmin xmax 0 0 slot)))))
      (page-mark-dead source 1)
      (let ((original (copy-seq source)))
        (multiple-value-bind (status changed)
            (vacuum-build-reaped-page source target #*01000 (+ +xid-cycle+ 30) (+ +xid-cycle+ 20))
          (rove:ok changed)
          (rove:ok (= status (logior +vm-all-visible-bit+ +vm-all-frozen-bit+))))
        (rove:ok (equalp source original))
        (rove:ok (= (nth-value 1 (page-get-lp target 1)) +lp-unused+))
        (loop for slot from 2 to 4
              do (multiple-value-bind (offset flags size) (page-get-lp target slot)
                   (rove:ok (= flags +lp-normal+))
                   (rove:ok (> offset (page-get-lp source slot)))
                   (rove:ok (equal (list +frozen-xid+ +invalid-xid+)
                                   (multiple-value-list (heap-page-xid-fields target offset))))
                   (rove:ok (= slot (aref (deform-heap-tuple target columns :start offset :limit (+ offset size)
                                                                            :metadata :none) 0))))))))

(rove:deftest vacuum-validates-slots-before-xid-reads-and-copies
    (let* ((columns (vector (make-pg-column :attnum 1 :type :int4)))
           (tuple (form-heap-tuple #(1) columns +frozen-xid+ 0 0 0 0))
           (source (page-init))
           (target (make-page))
           (slot (page-add-item source tuple))
           (start (page-get-lp source slot)))
      (flet ((reject (page)
               (rove:ok (signals-sqlstate-p "XX001" (heap-page-dead-tuple-estimate page 10)))
               (rove:ok (signals-sqlstate-p "XX001" (vacuum-freeze-page-visibility page 10 5)))
               (rove:ok (signals-sqlstate-p "XX001" (vacuum-scan-page-proposal page 10 5 10 t t)))
               (rove:ok (signals-sqlstate-p "XX001" (vacuum-pack-visible-survivors page target 10 nil)))
               (rove:ok (signals-sqlstate-p "XX001" (vacuum-build-reaped-page page target nil 10 5)))))
        (let ((page (copy-seq source)))
          (setf (page-lower page) #xffff)
          (reject page))
        (loop for (off len) in (list (list (1- start) (length tuple))
                                     (list start (1- +size-of-heap-tuple-header+))
                                     (list start (1+ (- +blcksz+ start))))
              do (let ((page (copy-seq source)))
                   (page-set-lp page slot off +lp-normal+ len)
                   (reject page)))))
  (let* ((page (page-init)) (item (make-array 4200 :element-type '(unsigned-byte 8) :initial-element 0)))
    (page-set-u32 item +heap-tuple-xmin-off+ +frozen-xid+)
    (assert (page-add-item page item))
    (assert (page-add-item page item :end 32))
    ;; Both extents fit individually but together would overwrite the slot directory.
    (page-set-lp page 2 (page-get-lp page 1) +lp-normal+ (length item))
    (rove:ok (signals-sqlstate-p "XX001" (page-compact page)))
    (rove:ok (signals-sqlstate-p "XX001" (vacuum-pack-visible-survivors page (make-page) 10 nil)))
    (rove:ok (signals-sqlstate-p "XX001" (vacuum-build-reaped-page page (make-page) nil 10 5)))))

(rove:deftest vacuum-cutoff-keeps-the-previous-xid-epoch
    (let* ((epoch (ash 1 32))
           (next (+ epoch 30000))
           (relation-horizon (- epoch 100000))
           (snapshot (- epoch 25000))
           (raw-snapshot (ldb (byte 32 0) snapshot)))
      (rove:ok (= (full-xid-from-32 raw-snapshot next) snapshot))
      (rove:ok (= (vacuum-compute-freeze-cutoff relation-horizon next next :max-age 100000)
                  (- epoch 20000)))
      (rove:ok (= (vacuum-compute-freeze-cutoff relation-horizon snapshot next :max-age 100000)
                  snapshot))
      (rove:ok (= (vacuum-compute-freeze-cutoff relation-horizon snapshot next :forced-freeze-cutoff next)
                  snapshot))))

(rove:deftest test-vacuum-freeze-cutoff-invariant
    (let* ((next-xid 300000000)
           (oldest-xmin (- next-xid 10000000))
           (normal-old-xid
             (- next-xid (1- +vacuum-aggressive-freeze-age+)))
           (aggressive-old-xid
             (- next-xid +vacuum-aggressive-freeze-age+))
           (table (make-pg-class :oid 992021 :name "freeze_cutoff")))
      (setf (pg-class-relfrozenxid table) aggressive-old-xid)
      (rove:ok (= (vacuum-compute-freeze-cutoff
                   normal-old-xid next-xid next-xid)
                  (- next-xid +vacuum-freeze-min-age+))
               "VACUUM uses the normal minimum-age target below aggressive age")
      (rove:ok (= (vacuum-compute-freeze-cutoff
                   aggressive-old-xid oldest-xmin next-xid)
                  (- next-xid +vacuum-freeze-min-age+))
               "aggressive age does not change the minimum-age freeze target")
      (rove:ok (= (vacuum-full-freeze-cutoff table oldest-xmin next-xid)
                  (vacuum-compute-freeze-cutoff
                   aggressive-old-xid oldest-xmin next-xid))
               "plain and FULL VACUUM share freeze-target arithmetic")
      (rove:ok (= (vacuum-compute-freeze-cutoff
                   normal-old-xid oldest-xmin next-xid
                   :forced-freeze-cutoff (- oldest-xmin 500))
                  (- oldest-xmin 500))
               "forced wraparound cutoff remains below the snapshot horizon")
      (rove:ok (= (vacuum-compute-freeze-cutoff
                   normal-old-xid oldest-xmin next-xid
                   :forced-freeze-cutoff (+ oldest-xmin 500))
                  oldest-xmin)
               "forced wraparound cutoff is clamped by oldest xmin")))
