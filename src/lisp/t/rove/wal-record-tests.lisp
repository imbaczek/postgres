;;;; wal-record-tests.lisp -- WAL segment and record validation and page encoding.

(in-package #:pg)

(rove:deftest test-wal-scan-rejects-impossible-rotation-gap
    (let* ((size +wal-segment-size+)
           (end (+ size 64))
           (segments
             (list (list 0 (wal-encode-record +wal-record-batch-start+ 0 0 #())
                         (wal-encode-record +wal-record-maintenance+ 0 32 #()))
                   (list 1 (wal-encode-record +wal-record-batch-start+ 0 size #())
                         (wal-encode-record +wal-record-maintenance+ 0 (+ size 32) #())))))
      (call-with-wal-scan-test-files
       segments end
       (lambda ()
         (let ((seen nil))
           (rove:ok
            (handler-case
                (progn
                  (wal-scan (lambda (record) (push (wal-record-start record) seen)))
                  nil)
              (error (condition)
                (search "rotation gap" (princ-to-string condition))))
            "CRC-valid short segments cannot hide a missing durable suffix")
           (rove:ok (equal (reverse seen) '(0 32))
                    "the impossible successor never reaches the recovery callback"))
         (rove:ok
          (handler-case
              (progn
                (wal-scan-lineage
                 (lambda (&rest arguments) (declare (ignore arguments)))
                 (list (make-timeline-history-entry :timeline 1 :begin 0))
                 0 end :namespace :timeline)
                nil)
            (error (condition)
              (search "rotation gap" (princ-to-string condition))))
          "the primary and lineage readers reject the same impossible gap")
         (dolist (entry segments)
           (with-open-file (stream (wal-segment-path (first entry))
                                   :element-type '(unsigned-byte 8))
             (let ((expected (apply #'concatenate '(vector (unsigned-byte 8)) (rest entry)))
                   (actual (make-array (file-length stream) :element-type '(unsigned-byte 8))))
               (read-sequence actual stream)
               (rove:ok (equalp actual expected) "gap rejection leaves segment bytes intact"))))
         (rove:ok
          (handler-case
              (progn (wal-scan (constantly nil) 0 :end-lsn end) nil)
            (error (condition)
              (search "rotation gap" (princ-to-string condition))))
          "a bounded scan must reject an impossible gap before its requested end")
         (let ((*wal-durable-lsn* 64))
           (rove:ok
            (handler-case
                (progn (wal-scan (constantly nil)) nil)
              (error (condition)
                (search "rotation gap" (princ-to-string condition))))
            "a complete unflushed tail cannot be adopted across an impossible gap"))
         (rove:ok (= 64 (wal-scan (constantly nil) 0 :end-lsn 64))
                  "a bounded scan may stop before the damaged suffix")
         (rove:ok (= 64 (wal-scan (lambda (record)
                                    (when (= 64 (wal-record-end record)) :stop))))
                  "a callback may stop before the damaged suffix")
         (rove:ok (= end (wal-scan (constantly nil) size :end-lsn end))
                  "an exact retained scan does not inspect the preceding prefix")))))

(rove:deftest test-wal-scan-accepts-legal-rotation
    (let* ((size +wal-segment-size+)
           (prefix-end (- size 16))
           (end (+ size 64))
           (prefix (wal-encode-record
                    +wal-record-maintenance+ 0 0
                    (make-array (- prefix-end +wal-header-size+)
                                :element-type '(unsigned-byte 8) :initial-element 0))))
      (call-with-wal-scan-test-files
       (list (list 0 prefix)
             (list 1 (wal-encode-record +wal-record-batch-start+ 0 size #())
                   (wal-encode-record +wal-record-maintenance+ 0 (+ size 32) #())))
       end
       (lambda ()
         (let ((seen nil))
           (rove:ok (= end (wal-scan
                            (lambda (record) (push (wal-record-start record) seen)))))
           (rove:ok (equal (nreverse seen) (list 0 size (+ size 32)))
                    "a 32-byte successor may rotate past 16 bytes of unused capacity"))
         (rove:ok (= end (wal-scan (constantly nil) prefix-end :end-lsn end))
                  "an exact retained cursor may precede a legal rotation")
         (rove:ok
          (handler-case
              (progn (wal-scan (constantly nil) 0 :end-lsn (1- size)) nil)
            (error () t))
          "a bounded scan cannot end inside unused rotation capacity")))))

(rove:deftest test-wal-scan-exact-fit-and-full-segment-boundary
    (let* ((size +wal-segment-size+)
           (prefix-end (- size 32))
           (end (+ size 32))
           (prefix (wal-encode-record
                    +wal-record-maintenance+ 0 0
                    (make-array (- prefix-end +wal-header-size+)
                                :element-type '(unsigned-byte 8) :initial-element 0)))
           (fitting (wal-encode-record +wal-record-batch-start+ 0 prefix-end #()))
           (successor (wal-encode-record +wal-record-maintenance+ 0 size #())))
      (call-with-wal-scan-test-files
       (list (list 0 prefix fitting) (list 1 successor)) end
       (lambda ()
         (let ((seen nil))
           (rove:ok (= end (wal-scan
                            (lambda (record) (push (wal-record-start record) seen)))))
           (rove:ok (equal (nreverse seen) (list 0 prefix-end size))
                    "a fitting record fills its segment before the next record rotates"))
         (rove:ok (= end (wal-scan (constantly nil) prefix-end :end-lsn end)))
         (rove:ok (= end (wal-scan (constantly nil) size :end-lsn end)))
         (rove:ok (= size (wal-scan (constantly nil) 0 :end-lsn size)))))
      (call-with-wal-scan-test-files
       (list (list 0 prefix) (list 1 successor)) end
       (lambda ()
         (rove:ok
          (handler-case
              (progn (wal-scan (constantly nil)) nil)
            (error (condition)
              (search "rotation gap" (princ-to-string condition))))
          "a successor that exactly fits the remaining capacity cannot rotate")))))

(rove:deftest test-wal-scan-rejects-empty-intermediate-segment
    (let* ((size +wal-segment-size+)
           (prefix-end (- size 16))
           (prefix (wal-encode-record
                    +wal-record-maintenance+ 0 0
                    (make-array (- prefix-end +wal-header-size+)
                                :element-type '(unsigned-byte 8) :initial-element 0))))
      (call-with-wal-scan-test-files
       (list (list 0 prefix) (list 1)
             (list 2 (wal-encode-record +wal-record-maintenance+ 0 (* 2 size) #())))
       (+ (* 2 size) 32)
       (lambda ()
         (let ((seen nil))
           (rove:ok
            (handler-case
                (progn
                  (wal-scan (lambda (record) (push (wal-record-start record) seen)))
                  nil)
              (error (condition)
                (search "rotation gap" (princ-to-string condition))))
            "consecutive filenames cannot hide an empty intermediate segment")
           (rove:ok (equal seen '(0)) "records after the empty segment are not visited"))))))

(rove:deftest test-wal-scan-preserves-durable-tail-repair-boundary
    (let* ((start (wal-encode-record +wal-record-batch-start+ 0 0 #()))
           (terminal (wal-encode-record +wal-record-maintenance+ 0 32 #()))
           (tail (wal-encode-record
                  +wal-record-maintenance+ 0 64
                  (make-array 8 :element-type '(unsigned-byte 8) :initial-element 0)))
           (bad-crc (copy-seq tail)))
      (setf (aref bad-crc 28) (logxor 1 (aref bad-crc 28)))
      (dolist (damaged (list (subseq tail 0 7) (subseq tail 0 35) bad-crc))
        (call-with-wal-scan-test-files
         (list (list 0 start terminal damaged)) 64
         (lambda ()
           (rove:ok (= 64 (wal-scan (constantly nil)))
                    "an incomplete or corrupt unflushed tail is discarded")
           (with-open-file (stream (wal-segment-path 0) :element-type '(unsigned-byte 8))
             (rove:ok (= 64 (file-length stream))))))
        (call-with-wal-scan-test-files
         (list (list 0 start terminal damaged)) 104
         (lambda ()
           (rove:ok
            (handler-case
                (progn (wal-scan (constantly nil)) nil)
              (error () t))
            "the same damage before the durable boundary stops the scan")
           (with-open-file (stream (wal-segment-path 0) :element-type '(unsigned-byte 8))
             (rove:ok (= (+ 64 (length damaged)) (file-length stream))
                      "durable corruption is never truncated")))))))

(rove:deftest test-wal-catalog-codec-and-page-checksums
    (let* ((catalog (make-array 17 :element-type '(unsigned-byte 8)
                                   :initial-element 65))
           (payload (wal-encode-catalog-payload catalog '(123 456))))
      (multiple-value-bind (deletes decoded)
          (wal-decode-catalog-payload payload)
        (rove:ok (equal deletes '(123 456)) "WAL catalog delete list round-trips")
        (rove:ok (equalp decoded catalog) "WAL catalog image round-trips")
        (multiple-value-bind (borrowed-deletes borrowed)
            (wal-decode-catalog-payload payload :borrow-image-p t)
          (rove:ok (equal borrowed-deletes deletes))
          (rove:ok (equalp borrowed decoded))
          (rove:ok (eq payload (array-displacement borrowed)))
          (rove:ok (null (array-displacement decoded)))))
      (let ((corrupt (copy-seq payload)))
        (decf (aref corrupt 12))
        (rove:ok (handler-case
                     (progn (wal-decode-catalog-payload corrupt) nil)
                   (error () t))
                 "WAL catalog image length mismatch is rejected")))
  (let ((page (page-init (make-page))))
    (rove:ok (wal-verify-page page 123 4) "unstamped page is accepted for staging")
    (wal-stamp-page page 99 123 4)
    (rove:ok (wal-verify-page page 123 4) "WAL page checksum verifies at its location")
    (rove:ok (not (wal-verify-page page 123 5))
             "WAL page checksum binds the block number")
    (setf (aref page 100) (logxor (aref page 100) #xFF))
    (rove:ok (not (wal-verify-page page 123 4))
             "WAL page checksum detects page damage")))

(rove:deftest seeded-page-checksums-match-buffered-format
    (let ((page (make-array +blcksz+ :element-type '(unsigned-byte 8)))
          (relation #xf123abcd)
          (block #xcd987654))
      (dotimes (i (length page)) (setf (aref page i) (mod (+ (* i 13) 7) 251)))
      (let ((original (copy-seq page)))
        (dolist (fork '(:main :visibility))
          (let* ((prefix (if (eq fork :main) 8 12))
                 (legacy (make-array (+ prefix +blcksz+) :element-type '(unsigned-byte 8))))
            (page-set-u32 legacy 0 relation)
            (unless (eq fork :main) (page-set-u32 legacy 4 (wal-page-fork-id fork)))
            (page-set-u32 legacy (- prefix 4) block)
            (replace legacy page :start1 prefix)
            (page-set-u16 legacy (+ prefix +pd-checksum-off+) 0)
            (let ((checksum (logand (wal-crc32 legacy) #xffff)))
              (rove:ok (= (wal-page-checksum page relation block fork)
                          (if (<= checksum 3) (+ checksum 4) checksum)))))
          (let ((legacy (make-array (+ 12 +blcksz+) :element-type '(unsigned-byte 8))))
            (page-set-u32 legacy 0 relation)
            (page-set-u32 legacy 4 (wal-page-fork-id fork))
            (page-set-u32 legacy 8 block)
            (replace legacy page :start1 12)
            (rove:ok (= (wal-dirty-checksum (list relation fork block) page)
                        (wal-crc32 legacy)))))
        (rove:ok (equalp page original)))))

(rove:deftest test-qualified-page-checksum-control-format
    (let* ((legacy (make-wal-control-metadata 811 +db-shutdowned+ 22))
           (qualified (append legacy (list :page-checksum-version 1)))
           (prefix "PGWAL6 0 0 1 1 timeline - 811 1 22 C9")
           (unsupported (format nil "~a ~8,'0X~%" prefix (wal-crc32 (string->bytes prefix)))))
      (flet ((round-trip (metadata)
               (nth-value 6 (wal-decode-control-line
                             (bytes->string (wal-encode-control-image 0 0 nil :metadata metadata))))))
        (rove:ok (equal legacy (round-trip legacy)))
        (rove:ok (equal qualified (round-trip qualified))))
      (rove:ok (eql 1 (getf (wal-refresh-control-metadata qualified +db-in-production+)
                            :page-checksum-version)))
      (multiple-value-bind (copied changed) (wal-control-base-metadata qualified)
        (rove:ok (and changed (equal copied legacy)))
        (rove:ok (eql 1 (getf qualified :page-checksum-version))))
      (rove:ok (handler-case (progn (wal-decode-control-line unsupported) nil)
                 (error () t))
               "an unsupported format is rejected even with a valid control CRC")))

(rove:deftest test-primary-control-requires-qualified-wal-namespace
    (rove:ok (rove:signals (wal-encode-control-image 0 0 nil :namespace :legacy) 'error))
  (rove:ok (rove:signals (wal-decode-control-line "PGWAL6 0 0 1 1 legacy - 748566CF") 'error))
  (rove:ok (eq :timeline
               (nth-value 5
                          (wal-decode-control-line
                           (bytes->string (wal-encode-control-image 0 0 nil)))))))

(rove:deftest test-wal-atomic-write-refuses-temporary-destination
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((path (merge-pathnames "control.tmp" *pgdata*))
             (original (string->bytes "original"))
             (replacement (string->bytes "replacement")))
         (with-open-file (stream path :direction :output :element-type '(unsigned-byte 8))
           (write-sequence original stream))
         (rove:ok (rove:signals (wal-atomic-write-bytes path replacement) 'error))
         (rove:ok (and (probe-file path)
                       (equalp original (read-bounded-regular-file path 32))))
         (delete-file path)
         (rove:ok (rove:signals (wal-atomic-write-bytes path replacement) 'error))
         (rove:ok (null (probe-file path)))))))

(rove:deftest test-qualified-page-checksum-base-copy
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((metadata (append (make-wal-control-metadata 811 +db-shutdowned+ 22)
                                (list :page-checksum-version 1)))
              (source (wal-encode-control-image 0 0 nil :metadata metadata))
              (target (merge-pathnames "copy/" *pgdata*))
              (control (merge-pathnames "global/pg_wal_control" target)))
         (ensure-directories-exist (wal-control-path))
         (ensure-directories-exist control)
         (wal-atomic-write-bytes (wal-control-path) source)
         (physical-bootstrap-copy-file "global/pg_wal_control" target)
         (let ((copied (read-bounded-regular-file control +wal-control-maximum-bytes+)))
           (rove:ok (equal (wal-control-base-metadata metadata)
                           (nth-value 6 (wal-decode-control-line (bytes->string copied)))))
           (rove:ok (equalp source (read-bounded-regular-file (wal-control-path)
                                                              +wal-control-maximum-bytes+))))))))

(rove:deftest test-qualified-relation-page-writes
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let ((*wal-control-metadata* '(:page-checksum-version 1))
             (*relation-streams* (make-hash-table :test #'equal))
             (page (page-init (make-page))))
         (smgr-create 123)
         (unwind-protect
              (progn
                (rove:ok (handler-case (progn (smgr-write 123 0 page) nil)
                           (error () t))
                         "a legacy unstamped page cannot reach qualified storage")
                (rove:ok (= 0 (smgr-extend 123 (wal-stamp-page page 99 123 0))))
                (rove:ok (handler-case (progn (smgr-write 123 2 (wal-stamp-page page 99 123 2)) nil)
                           (error () t))
                         "a correctly stamped sparse write still creates an invalid gap")
                (rove:ok (handler-case (progn (smgr-write 123 1 page) nil)
                           (error () t))
                         "a stamped page cannot be reused at another block")
                (smgr-write 123 1 (wal-stamp-page page 99 123 1))
                (rove:ok (= 2 (smgr-nblocks 123)))
                (let ((*wal-control-metadata* nil))
                  (smgr-write 123 0 (page-init (make-page)))
                  (rove:ok (smgr-read 123 0)))
                (rove:ok (handler-case (progn (smgr-read 123 0) nil)
                           (error () t))
                         "qualified reads reject unstamped disk pages"))
           (smgr-close-all))))))

(rove:deftest test-wal-record-codec
    (let* ((payload (make-array 0 :element-type '(unsigned-byte 8)))
           (record (wal-encode-record +wal-record-commit+ 42 64 payload))
           (decoded (wal-decode-record record 64)))
      (rove:ok (= (wal-record-type decoded) +wal-record-commit+)
               "WAL record type round-trips")
      (rove:ok (= (wal-record-xid decoded) 42) "WAL record XID round-trips")
      (rove:ok (= (wal-record-start decoded) 64) "WAL record LSN round-trips")
      (rove:ok (= (wal-record-end decoded) (+ 64 +wal-header-size+))
               "WAL record end LSN is computed")
      (rove:ok (equalp (wal-record-payload decoded) payload)
               "WAL record payload round-trips")
      (dolist (case
                  (list
                   (cons "bad WAL record magic is rejected"
                         (lambda (bytes) (setf (aref bytes 0) 0)))
                   (cons "unsupported WAL record version is rejected"
                         (lambda (bytes) (wal-set-u16 bytes 4 1)))
                   (cons "unknown WAL record type is rejected"
                         (lambda (bytes) (wal-set-u16 bytes 6 #xFFFF)))
                   (cons "bad WAL record length is rejected"
                         (lambda (bytes) (wal-set-u32 bytes 8 31)))
                   (cons "WAL record at the wrong LSN is rejected"
                         (lambda (bytes) (wal-set-u64 bytes 12 65)))
                   (cons "bad WAL record checksum is rejected"
                         (lambda (bytes)
                           (setf (aref bytes 20) (logxor (aref bytes 20) #xFF))))))
        (let ((corrupt (copy-seq record)))
          (funcall (cdr case) corrupt)
          (rove:ok (handler-case
                       (progn (wal-decode-record corrupt 64) nil)
                     (error () t))
                   (car case))))))

(rove:deftest test-wal-page-image-xid-codec
    (let* ((lsn 4096)
           (page (page-init (make-page)))
           (image (make-wal-page-image :relfilenode 7310 :block 3 :page page
                                       :xids '(7201 7202)))
           (payload (wal-encode-page-images (list image) lsn))
           (decoded (first (wal-decode-page-images payload lsn)))
           (no-xid-image (make-wal-page-image
                          :relfilenode 7311 :block 4 :page (page-init (make-page))))
           (one-xid-image (make-wal-page-image
                           :relfilenode 7312 :block 5 :page (page-init (make-page))
                           :xids '(7203)))
           (multi-payload
             (wal-encode-page-images (list image no-xid-image one-xid-image) lsn))
           (multi-decoded
             (wal-decode-page-images multi-payload lsn)))
      (rove:ok (equal (wal-page-image-xids decoded) '(7201 7202))
               "WAL8 page images retain transaction contributors")
      (rove:ok (= (length payload) (+ 4 12 +blcksz+ 4 (* 8 2)))
               "WAL8 page-image length includes variable contributor data")
      (rove:ok (equal (mapcar #'wal-page-image-xids multi-decoded)
                      '((7201 7202) nil (7203)))
               "WAL8 multi-page records retain each image's contributor list")))

(rove:deftest test-wal-primary-chunked-pages-match-legacy
    (let* ((directory (merge-pathnames
                       (format nil "pg-primary-pages-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*wal-temp-cleanup-domain* nil)
           (*query-temp-file-limit-bytes* 0)
           (*logical-capture-memory-bytes* 1)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (old-start (symbol-function 'wal-next-record-start))
           (old-append (symbol-function 'wal-append-record))
           (position 100) (records nil))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (loop for block from 512 downto 0
                   for key = (wal-page-key 7310 block)
                   do (setf (gethash key *wal-page-cache*) (page-init (make-page))
                            (gethash key *wal-page-cache-xids*)
                            (if (evenp block) '(1 44 45) '(0 1 55))))
             (let ((excluded (wal-page-key 7311 0)))
               (setf (gethash excluded *wal-page-cache*) (page-init (make-page))))
             (setf (symbol-function 'wal-next-record-start)
                   (lambda (length) (declare (ignore length)) position)
                   (symbol-function 'wal-append-record)
                   (lambda (type xid payload)
                     (declare (ignore xid))
                     (incf position (+ +wal-header-size+ (length payload)))
                     (push (list type position payload) records)
                     position))
             (let* ((legacy (wal-page-images '(7311)))
                    (keys (wal-primary-page-keys '(7311))))
               (wal-append-page-images legacy)
               (let ((expected (nreverse records)))
                 (setf records nil position 100)
                 (sb-thread:with-mutex (*wal-lock*)
                   (with-wal-primary-page-spool (spool)
                     (wal-primary-preflight-page-keys keys)
                     (wal-primary-append-pages keys spool)
                     (wal-primary-seal-page-spool spool)
                     (rove:ok (= 2 (length records)))
                     (rove:ok (equalp expected (nreverse records)))
                     (let ((count 0) (last-block -1))
                       (wal-primary-map-page-spool
                        spool
                        (lambda (images)
                          (dolist (image images)
                            (incf count)
                            (rove:ok (> (wal-page-image-block image) last-block))
                            (setf last-block (wal-page-image-block image)))))
                       (rove:ok (= 513 count))))))
               (rove:ok (null (uiop:directory-files directory)))))
        (setf (symbol-function 'wal-next-record-start) old-start
              (symbol-function 'wal-append-record) old-append)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-primary-split-pause-once-across-chunks
    (let* ((directory (merge-pathnames
                       (format nil "pg-primary-split-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*wal-temp-cleanup-domain* nil)
           (*logical-capture-memory-bytes* 1)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-test-pause-relfilenode* 7311)
           (old-start (symbol-function 'wal-next-record-start))
           (old-append (symbol-function 'wal-append-record))
           (old-write (symbol-function 'smgr-write))
           (old-pause (symbol-function 'wal-test-pause))
           (position 100) (writes 0) (pauses 0))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (loop for block below 512
                   do (setf (gethash (wal-page-key 7310 block) *wal-page-cache*)
                            (page-init (make-page))))
             (loop for block from 1 to 514
                   do (setf (gethash (wal-page-key 7311 block) *wal-page-cache*)
                            (page-init (make-page))))
             (setf (symbol-function 'wal-next-record-start)
                   (lambda (length) (declare (ignore length)) position)
                   (symbol-function 'wal-append-record)
                   (lambda (type xid payload)
                     (declare (ignore type xid))
                     (incf position (+ +wal-header-size+ (length payload))))
                   (symbol-function 'smgr-write)
                   (lambda (node block page &optional fork)
                     (declare (ignore node block page fork))
                     (incf writes))
                   (symbol-function 'wal-test-pause)
                   (lambda (point)
                     (when (eq point :after-btree-split-page-write) (incf pauses))))
             (sb-thread:with-mutex (*wal-lock*)
               (let ((keys (wal-primary-page-keys)))
                 (with-wal-primary-page-spool (spool)
                   (wal-primary-preflight-page-keys keys)
                   (wal-primary-append-pages keys spool)
                   (wal-primary-seal-page-spool spool)
                   (wal-primary-apply-page-spool spool :split-p t :fault-on-first-write t))))
             (rove:ok (= 1026 writes))
             (rove:ok (= 1 pauses))
             (rove:ok (null (uiop:directory-files directory))))
        (setf (symbol-function 'wal-next-record-start) old-start
              (symbol-function 'wal-append-record) old-append
              (symbol-function 'smgr-write) old-write
              (symbol-function 'wal-test-pause) old-pause)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest test-wal-primary-page-contributor-retention
    (let* ((*wal-page-cache* (make-hash-table :test #'equal))
           (*wal-page-cache-xids* (make-hash-table :test #'equal))
           (*wal-xid-first-lsn* (make-hash-table :test #'eql))
           (*wal-replication-slots* (make-hash-table :test #'equal))
           (*active-xids* '(44 55 66))
           (slot (make-wal-replication-slot :name "retained"))
           (one (wal-page-key 7310 0))
           (two (wal-page-key 7310 1)))
      (setf (gethash "retained" *wal-replication-slots*) slot
            (gethash one *wal-page-cache*) (page-init (make-page))
            (gethash two *wal-page-cache*) (page-init (make-page))
            (gethash one *wal-page-cache-xids*) '(1 44 55)
            (gethash two *wal-page-cache-xids*) '(0 1 55 77)
            (gethash 44 *wal-xid-first-lsn*) 10)
      (wal-primary-record-page-xids (wal-primary-page-keys) 100)
      (rove:ok (= 10 (gethash 44 *wal-xid-first-lsn*)))
      (rove:ok (= 100 (gethash 55 *wal-xid-first-lsn*)))
      (rove:ok (null (gethash 77 *wal-xid-first-lsn*)))
      (rove:ok (equal '(10) (gethash 44 (wal-replication-slot-pending-xids slot))))
      (rove:ok (equal '(100) (gethash 55 (wal-replication-slot-pending-xids slot))))
      (rove:ok (null (gethash 66 (wal-replication-slot-pending-xids slot))))))

(rove:deftest test-wal-primary-empty-page-spool
    (let* ((directory (merge-pathnames
                       (format nil "pg-primary-empty-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*wal-temp-cleanup-domain* nil)
           (*wal-page-cache* (make-hash-table :test #'equal))
           (visits 0))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (sb-thread:with-mutex (*wal-lock*)
               (with-wal-primary-page-spool (spool)
                 (let ((keys (wal-primary-page-keys)))
                   (wal-primary-preflight-page-keys keys)
                   (wal-primary-append-pages keys spool)
                   (wal-primary-seal-page-spool spool)
                   (wal-primary-map-page-spool spool
                                               (lambda (images) (declare (ignore images)) (incf visits))))))
             (rove:ok (zerop visits))
             (rove:ok (null (uiop:directory-files directory))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))
