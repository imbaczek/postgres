;;;; Insert publication, wire integrity and replay against full WAL images.
(in-package #:pg)

(defun call-with-insert-test-pages (prior added writer function &key leaf-p)
  "Keep a real stamped base image in the primary directory and grow it in memory."
  (let* ((*wal-lock* (sb-thread:make-mutex))
         (*wal-transaction-buffers* (make-wal-transaction-buffers))
         (*wal-page-cache* (make-wal-page-map 2))
         (*wal-page-cache-xids* (make-wal-page-map 2))
         (*wal-insert-timeline* 1)
         (*wal-segment-namespace* nil)
         (*wal-storage-incarnation* (gensym))
         (*wal-checkpoint-lsn* 10000)
         (*wal-durable-lsn* 29400)
         (key (wal-page-key 5511 17))
         (keys (list key))
         (old (if leaf-p
                  (wal-stamp-page
                   (btree-page-build
                    (loop for i from 1 to prior collect (list (encode-index-key (list (+ i 100)) '(:int4)) 17 i))
                    nil)
                   29344 5511 17)
                  (nth-value 1 (test-heap-claim-record prior 42 nil))))
         (columns (vector (make-pg-column :attnum 1 :name "key" :type :int8)))
         (image (make-wal-page-image :relfilenode 5511 :block 17 :page old))
         (event (wal-encode-page-images (list image) 29344 :prefix-length +wal-header-size+))
         (page (wal-copy-dirty-page old)))
    (sb-thread:with-mutex (*wal-lock*)
      (let ((write (wal-begin-claim-write 42 20000 keys)))
        (setf (gethash key *wal-page-cache*) (make-wal-dirty-reference :key key :backing page)
              (gethash key *wal-page-cache-xids*) '(42 1))
        (wal-note-claim-anchor write keys 20710 29344 event)
        (wal-publish-claim-anchors write 29400)
        (wal-publish-insert-bases write (cons 29344 (wal-new-insert-bases keys 29344)) 29400))
      (loop for i from (1+ prior) repeat added
            do (if leaf-p
                   (assert (btree-insert-plain-leaf page (encode-index-key (list (- 100 i)) '(:int4)) 17 i))
                   (let ((tuple (form-heap-tuple (vector i) columns writer 0 0 17 i)))
                     (assert (= i (page-add-item page tuple))))))
      (setf (gethash key *wal-page-cache*) (make-wal-dirty-reference :key key :backing page :redo-source 29344)
            (gethash key *wal-page-cache-xids*) (list 1 writer))
      (funcall function keys old page))))

(defun insert-test-record (keys writer)
  "Seal exactly the payload produced by the transaction planner."
  (multiple-value-bind (bytes bases length)
      (wal-plan-insert-record (wal-begin-claim-write writer 29968 keys) keys)
    (assert bytes)
    (wal-seal-record bytes +wal-record-page-inserts+ 0 30000 length)
    (values (wal-decode-record (subseq bytes 0 length) 30000) bases)))

(rove:deftest wal-insert-references-the-full-base-after-a-compact-commit
    (call-with-insert-test-pages
     4 3 55
     (lambda (keys old page)
       (let* ((key (car keys)) (first (wal-begin-claim-write 55 29968 keys))
                               (columns (vector (make-pg-column :attnum 1 :name "key" :type :int8))))
         (multiple-value-bind (record bases) (insert-test-record keys 55)
           (let* ((end (wal-record-end record)) (terminal (+ end 40))
                                                (after (wal-begin-claim-write 56 terminal keys)))
             (wal-publish-insert-bases first (cons end bases) terminal)
             (setf (gethash key *wal-page-cache-xids*) '(56 1))
             (rove:ok (= 8 (page-add-item page (form-heap-tuple #(8) columns 56 0 0 17 8))))
             (setf (gethash key *wal-page-cache*)
                   (make-wal-dirty-reference :key key :backing page :redo-source end))
             (rove:ok (null (wal-plan-insert-record after keys)) "latest edit is not yet durable")
             (let ((*wal-durable-lsn* terminal))
               (multiple-value-bind (bytes sources size) (wal-plan-insert-record after keys)
                 (rove:ok (eq (car sources) (car bases)))
                 (let* ((next (+ terminal +wal-header-size+))
                        (wire (wal-seal-record bytes +wal-record-page-inserts+ 0 next size))
                        (edit (wal-decode-record (subseq wire 0 size) next))
                        (images (wal-read-row-edits edit (test-heap-claim-reader old))))
                   (rove:ok (equalp (wal-page-image-page (first images))
                                    (wal-stamp-page (copy-seq page) (wal-record-end edit) 5511 17)))
                   (rove:ok (= 29344 (wal-u64 (wal-record-payload edit) (+ +wal-claim-record-header+ 24))))))
               (setf (gethash key *wal-page-cache*)
                     (make-wal-dirty-reference :key key :backing page :redo-source 29344))
               (rove:ok (null (wal-plan-insert-record after keys)) "the old full stamp is no longer current"))))))))

(rove:deftest wal-insert-bounds-repeated-edits-and-discards-a-mixed-plan
    (call-with-insert-test-pages
     4 64 55
     (lambda (keys old page)
       (let ((growth (+ (- (page-lower page) (page-lower old)) (- (page-upper old) (page-upper page)))))
         (rove:ok (> growth +wal-insert-growth-limit+))
         (rove:ok (eq :full (nth-value 1 (wal-plan-insert-record (wal-begin-claim-write 55 29968 keys) keys)))))))
  (call-with-insert-test-pages
   4 1 55
   (lambda (keys old page)
     (declare (ignore old))
     (let* ((other (wal-page-key 5511 18))
            (both (append keys (list other)))
            (write (wal-begin-claim-write 55 29968 both))
            (before (copy-seq (wal-record-payload (insert-test-record keys 55)))))
       (setf (gethash other *wal-page-cache-xids*) '(55 1)
             (gethash other *wal-page-cache*) (make-wal-dirty-reference :key other :backing page))
       (rove:ok (equal '(nil) (multiple-value-list (wal-plan-insert-record write both)))
                "unmarked page in the same record")
       (setf (gethash other *wal-page-cache*)
             (make-wal-dirty-reference :key other :backing page :redo-source 0))
       (rove:ok (equal '(nil :full) (multiple-value-list (wal-plan-insert-record write both)))
                "new insert page has no previous full image")
       (fill (wal-claim-directory-insert-buffer (wal-claim-write-directory write)) 203)
       (rove:ok (equalp before (wal-record-payload (insert-test-record keys 55)))
                "the next record ignores the abandoned scratch suffix")))))

(rove:deftest wal-insert-requires-the-current-storage-and-lineage
    (call-with-insert-test-pages
     4 2 55
     (lambda (keys old page)
       (declare (ignore old page))
       (let ((owner (wal-transaction-buffers-under-lock))
             (directory (wal-current-claim-directory)))
         (flet ((check-new-directory ()
                  (unwind-protect
                       (let ((write (wal-begin-claim-write 55 29968 keys)))
                         (rove:ok (not (eq directory (wal-claim-write-directory write))))
                         (rove:ok (eq :full (nth-value 1 (wal-plan-insert-record write keys)))))
                    (setf (wal-transaction-buffers-anchor-directory owner) directory))))
           (let ((write (wal-begin-claim-write 55 29968 keys)))
             (rove:ok (eq directory (wal-claim-write-directory write)))
             (rove:ok (wal-plan-insert-record write keys)))
           (let ((*wal-checkpoint-lsn* 11000)) (check-new-directory))
           (let ((*wal-storage-incarnation* (gensym))) (check-new-directory))
           (let ((*wal-segment-namespace* :timeline)) (check-new-directory))
           (let ((*wal-insert-timeline* 2)) (check-new-directory)))))))

(cl-spec:defproperty wal-insert-rebases-preserve-every-page
    ((pages (range integer 1 16)) (mask (range integer 0 65535)) (epoch (range integer 0 3)))
  (:about wal-pack-insert-images)
  (:trials (:normal 64))
  (let* ((writer (+ 42 (ash epoch 32)))
         (images
           (loop for i below pages
                 for page = (page-init)
                 do (assert (page-add-item page (encode-leaf-entry (encode-index-key (list i) '(:int4)) 17 (1+ i))))
                    (when (logbitp i mask) (setf (aref page (page-lower page)) 1))
                 collect (make-wal-page-image :relfilenode 5511 :block i :page page
                                              :xids (list writer) :provenance :row)))
         (prefix +wal-primary-page-spool-prefix-size+)
         (event (wal-encode-page-images images 137000 :prefix-length prefix))
         (original (copy-seq event))
         (buffer (make-array (+ (length event) 12) :element-type '(unsigned-byte 8) :initial-element 201))
         (gaps (loop for image in images collect (wal-insert-image-gap (wal-page-image-page image))))
         (end (wal-pack-insert-images buffer event gaps))
         (decoded (wal-decode-page-images (subseq buffer 0 end) 137000 +wal-header-size+)))
    (and (equalp original event)
         (= (length event)
            (+ end (loop for image in images for i from 0
                         for page = (wal-page-image-page image)
                         unless (logbitp i mask) sum (- (page-upper page) (page-lower page) 4))))
         (= (length decoded) pages)
         (every (lambda (image copy)
                  (and (= (wal-page-image-relfilenode copy) 5511)
                       (= (wal-page-image-block image) (wal-page-image-block copy))
                       (eq :row (wal-page-image-provenance copy))
                       (equal (wal-page-image-xids copy) (list writer))
                       (equalp (wal-page-image-page image) (wal-page-image-page copy))))
                images decoded)
         (= 201 (aref buffer end)))))

(rove:deftest wal-insert-rebase-round-trip
    (unit-check-property 'wal-insert-rebases-preserve-every-page :seed 3202 :profile :normal :expected-trials 64))

(rove:deftest wal-insert-replaces-reordered-leaf-pointers
    (call-with-insert-test-pages
     8 3 55
     (lambda (keys old page)
       (let* ((record (insert-test-record keys 55))
              (bytes (wal-record-payload record))
              (reader (test-heap-claim-reader old))
              (image (first (wal-read-row-edits record reader))))
         (rove:ok (= (wal-u16 bytes (+ +wal-claim-record-header+ 40)) +size-of-page-header+))
         (rove:ok (/= (page-get-lp old 1) (page-get-lp page 1)))
         (rove:ok (equalp (wal-page-image-page image)
                          (wal-stamp-page (copy-seq page) (wal-record-end record) 5511 17)))
         ;; A partial cut cannot borrow pointers from a different ordering.
         (wal-set-u16 bytes (+ +wal-claim-record-header+ 40) (+ +size-of-page-header+ 4))
         (rove:ok (rove:signals (wal-read-row-edits record reader) 'error))))
     :leaf-p t))

(cl-spec:defproperty wal-insert-replay-matches-full-image
    ((prior (range integer 1 32)) (added (range integer 1 16)) (epoch (range integer 0 3)))
  (:about wal-read-row-edits)
  (:trials (:normal 64))
  (let ((writer (+ 55 (ash epoch 32))))
    (call-with-insert-test-pages
     prior added writer
     (lambda (keys old page)
       (let* ((record (insert-test-record keys writer))
              (before (copy-seq old))
              (expected (wal-stamp-page (copy-seq page) (wal-record-end record) 5511 17))
              (images (wal-read-row-edits record (test-heap-claim-reader old)))
              (locations (wal-record-page-locations record)))
         (and (equalp old before)
              (= 1 (length images))
              (equalp expected (wal-page-image-page (first images)))
              (eq :row (wal-page-image-provenance (first images)))
              (equal (list writer) (wal-page-image-xids (first images)))
              (equal locations (list (list 5511 17 :main (wal-dirty-checksum (car keys) page))))
              (= writer (wal-map-page-contributor-xids record #'identity))))))))

(rove:deftest wal-insert-round-trip
    (unit-check-property 'wal-insert-replay-matches-full-image :seed 3201 :profile :normal :expected-trials 64))

(rove:deftest wal-insert-requires-continuity-and-a-durable-anchor
    (call-with-insert-test-pages
     4 2 55
     (lambda (keys old page)
       (declare (ignore old))
       (let* ((key (car keys)) (reference (gethash key *wal-page-cache*))
                               (write (wal-begin-claim-write 55 29968 keys))
                               (directory (wal-claim-write-directory write)))
         (flet ((encode () (wal-plan-insert-record write keys)))
           (rove:ok (encode))
           (let ((*wal-durable-lsn* 29399))
             (rove:ok (null (encode)) "unflushed commit"))
           (let ((*wal-checkpoint-lsn* 29400))
             (rove:ok (null (encode)) "checkpoint passed the base"))
           (dolist (writers '((56 1) (55 1 43) (55 1 0) (55)))
             (setf (gethash key *wal-page-cache-xids*) writers)
             (rove:ok (null (encode))))
           (setf (gethash key *wal-page-cache-xids*) '(55 1))
           (dolist (stamp '(0 29343 29345))
             (setf (gethash key *wal-page-cache*)
                   (make-wal-dirty-reference :key key :backing page :redo-source stamp))
             (rove:ok (null (encode))))
           (setf (gethash key *wal-page-cache*) (make-wal-dirty-reference :key key :backing 0 :redo-source 29344))
           (rove:ok (null (encode)) "spilled page"))
         (setf (gethash key *wal-page-cache*) reference)
         (rove:ok (wal-plan-insert-record write keys))
         (remhash 29344 (wal-claim-directory-records directory))
         (rove:ok (null (wal-plan-insert-record write keys)) "anchor evicted while hint survived")))))

(rove:deftest wal-insert-requires-exact-retained-spans
    (call-with-insert-test-pages
     4 2 55
     (lambda (keys old page)
       (let ((write (wal-begin-claim-write 55 29968 keys)))
         (dolist (offset (list +size-of-page-header+ (page-lower page) (page-upper old) (1- +blcksz+)))
           (let ((prior (aref page offset)))
             (setf (aref page offset) (logxor prior 1))
             (rove:ok (null (wal-plan-insert-record write keys)))
             (setf (aref page offset) prior)))
         (rove:ok (wal-plan-insert-record write keys))
         (setf (page-lower page) (page-lower old))
         (rove:ok (null (wal-plan-insert-record write keys)) "no new line pointer")))))

(rove:deftest wal-insert-checks-both-images-and-the-writers-terminal
    (call-with-insert-test-pages
     3 2 #x100000005
     (lambda (keys old page)
       (declare (ignore page))
       (let* ((record (insert-test-record keys #x100000005))
              (reader (test-heap-claim-reader old))
              (bytes (wal-record-payload record)))
         (rove:ok (rove:signals (wal-read-row-edits record (constantly nil)) 'error))
         ;; Header and payload CRCs on disk are independent of these redo checks.
         (dolist (offset (list 12 16 20 28 36 44 48 52 54 58 60
                               (+ +wal-claim-record-header+ +wal-insert-page-prefix+) (1- (length bytes))))
           (let ((copy (copy-seq bytes)))
             (setf (aref copy offset) (logxor 1 (aref copy offset))
                   (wal-record-payload record) copy)
             (rove:ok (rove:signals (wal-read-row-edits record reader) 'error))))
         (dolist (size (list 0 11 12 (1- (+ +wal-claim-record-header+ +wal-insert-page-prefix+))
                             (1- (length bytes)) (1+ (length bytes))))
           (setf (wal-record-payload record) (adjust-array (copy-seq bytes) size :initial-element 0))
           (let ((reported nil))
             (rove:ok (rove:signals (wal-map-page-contributor-xids record (lambda (xid) (push xid reported))) 'error))
             (rove:ok (null reported))))
         (setf (wal-record-payload record) bytes)
         (with-wal-replay-staging ()
           (wal-recovery-reset-batch t)
           (rove:ok (rove:signals (wal-recovery-decode-compact-pages record nil) 'error))
           (wal-recovery-stage-compact-page-record record reader)
           (let ((commit (make-wal-record :type +wal-record-commit+ :xid 5
                                          :payload (wal-encode-commit-timestamp 0))))
             (rove:ok (rove:signals (wal-recovery-decode-terminal commit) 'error))
             (setf (wal-record-xid commit) #x100000005)
             (wal-recovery-decode-terminal commit)
             (wal-recovery-reset-batch t)
             (rove:ok (null *wal-recovery-row-edit-xid*))))))))
