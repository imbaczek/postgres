;;;; Index build insertion, concurrent validation and access method dispatch.

(in-package #:pg)

(defun check-index-build-uniqueness (index table snapshot key name)
  "Reject a conflicting version visible to the build horizon."
  (let ((heap (pg-class-relfilenode table))
        (columns (pg-class-columns table)))
    (btree-scan-equal
     (pg-index-relfilenode index) key
     (lambda (tid)
       (let ((candidate (heapam-get-tuple heap (car tid) (cdr tid) columns)))
         (when (and candidate (htup-visible-p candidate snapshot))
           (ereport "23505" "could not create unique index \"~a\"" name)))))))

(defun call-with-index-build-inserter (index table snapshot unique name scan &key snapshot-filtered-p)
  "Batch physical keys while this build is the only index writer.
Ordinary builds hold the table gate. Concurrent builds finish this scan
before publishing readiness. For a unique index, only an increasing
prefix above the old right edge can omit visibility probes. Flush before
checking the first out-of-order key, then keep checking in scan order.
Only a batch that halves its item count through posting lists earns
a larger next batch. Cap it at 4096 rows to bound the writer lock
and charge the larger vector against work memory. Plain keys need
short batches because splits invalidate their precomputed routes.
The first plain batch after a packed run restores the small capacity.
SNAPSHOT-FILTERED-P means the scan has already checked every candidate against
SNAPSHOT, so even an out-of-order key needs no tuple for that check.
Neither expression evaluation nor heap access runs under the batch lock."
  (let* ((node (pg-index-relfilenode index))
         (keys (make-array 256))
         (count 0) (tids nil)
         (memory (effective-query-work-memory-bytes))
         (limit (min (* 8 +blcksz+) memory))
         ;; 256 bytes per row allows a short key, TID, vector slot and
         ;; the packing workspace. Actual key sizes still limit the run.
         (posting-capacity (min 4096 (floor memory 256)))
         (remaining limit)
         (last nil)
         (batching-p t))
    (labels ((write-run ()
               (with-btree-relation-lock (node)
                 (btree-insert-build-batch node keys count (nreverse tids) unique remaining)))
             (flush-run ()
               (when tids
                 (let* ((posting-p (write-run))
                        (expanded-p (and posting-p (> posting-capacity 256)))
                        (capacity (if expanded-p posting-capacity 256)))
                   (if (= capacity (length keys))
                       (fill keys nil :end count)
                       (setf keys (make-array capacity)))
                   (setf tids nil count 0
                         remaining (if expanded-p (- (* capacity 256) (* capacity 8) 16) limit)))))
             (add-key (block offset key tuple values)
               (when (and batching-p (btree-private-build-key-p key))
                 ;; TID list cell, TID pair, vector header and aligned key data.
                 (let ((size (+ 48 (align-up (length key) 16))))
                   (when (and (<= size limit)
                              (or (not unique)
                                  (if last (key< last key)
                                      (with-btree-relation-lock (node)
                                        (btree-right-edge-below-bound-p
                                         node (make-btree-scan-bound :prefix key))))))
                     (when (or (= count (length keys)) (> size remaining)) (flush-run))
                     (setf (svref keys count) key)
                     (incf count)
                     (decf remaining size)
                     (push (cons block offset) tids)
                     (when unique (setf last key))
                     (return-from add-key nil))))
               (when batching-p
                 (flush-run)
                 (when unique (setf batching-p nil)))
               (when (and (index-key-requires-uniqueness-check-p index values unique)
                          (or snapshot-filtered-p (htup-visible-p tuple snapshot)))
                 (check-index-build-uniqueness index table snapshot key name))
               (btree-insert node key block offset)))
      (funcall scan #'add-key)
      (when tids (write-run)))))

(defun map-concurrent-index-keys (index table snapshot function &optional built-snapshot)
  "Read through the last key or predicate input. During validation, test
the build horizon on the page before decoding any attributes, as only
newly visible versions can need a missing entry."
  (let* ((*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (predicate-columns (index-build-predicate-columns index))
         (inputs (index-build-input-columns index))
         (last-slot (1- (reduce #'max inputs :initial-value 0))))
    (heapam-scan
     (pg-class-relfilenode table) (pg-class-columns table) snapshot
     (lambda (tuple)
       (unless built-snapshot (check-for-interrupts))
       (multiple-value-bind (key values) (index-build-key index table tuple snapshot predicate-columns)
         (when key (funcall function tuple key values))))
     :decode-through last-slot
     :raw-filter (if built-snapshot
                     (lambda (page start limit infomask)
                       (declare (ignore infomask))
                       (check-for-interrupts)
                       (when (< (- limit start) +size-of-heap-tuple-header+)
                         (ereport "XX001" "invalid heap tuple bounds"))
                       (not (heap-page-item-visible-p page start built-snapshot)))
                     (index-build-raw-filter index (pg-class-columns table))))))

(defun try-concurrent-column-scan (index table snapshot insert)
  "Read one fixed-width key and its TID without allocating a heap tuple.
The ordinary column reader handles short tuples and NULLs. A fixed-width
key has no compressed or external representation to preserve. INSERT
consumes the one-element value list before the next row is read."
  (let* ((keys (index-key-specifications index))
         (columns (pg-class-columns table))
         (slot (and (integerp (first keys)) (1- (first keys)))))
    (when (and slot (not (index-stores-tuple-p index)) (null (rest keys)) (null (pg-index-predicate index))
               (notany #'pg-column-dropped-p columns)
               (column-fixed-size (aref columns slot)))
      (multiple-value-bind (reader fallback) (make-scalar-page-reader table slot snapshot)
        (when reader
          (let ((*clog-terminal-status-cache* (make-clog-terminal-status-cache))
                (values (list nil)))
            (heapam-scan
             (pg-class-relfilenode table) columns snapshot
             (lambda (block offnum)
               (funcall insert block offnum (index-storage-key index table values) nil values))
             :tid-only-p t
             :raw-filter (lambda (page start limit infomask)
                           (check-for-interrupts)
                           (setf (car values)
                                 (read-visible-scalar-value reader fallback page start limit infomask))
                           t))
            t))))))

(defun build-concurrent-index (index table snapshot)
  "Build from one MVCC horizon while table writers still ignore this index."
  (with-wal-write-scratch
    (call-with-index-build-inserter
     index table snapshot (pg-index-unique-p index) (pg-index-name index)
     (lambda (insert)
       (unless (try-concurrent-column-scan index table snapshot insert)
         (map-concurrent-index-keys
          index table snapshot
          (lambda (tuple key values)
            (funcall insert (htup-block tuple) (htup-offnum tuple) key tuple values)))))
     :snapshot-filtered-p t)))

(defun concurrent-index-validation-conflict (table tuple cursor)
  "Return the live conflict or XID wait that can still affect TUPLE's key."
  (let ((wait nil))
    (loop for tid = (btree-cursor-next-tid cursor)
          while tid
          finally (return wait)
          do
             (let ((candidate (heapam-get-tuple (pg-class-relfilenode table)
                                                (car tid) (cdr tid) (pg-class-columns table))))
               (when candidate
                 (let ((status (unique-conflict-status candidate nil)))
                   (cond
                     ((eq status :violation)
                      ;; The source tuple might have been replaced since the
                      ;; validation snapshot. Its successor can live under this key.
                      (let* ((source (heapam-get-tuple (pg-class-relfilenode table)
                                                       (htup-block tuple) (htup-offnum tuple)
                                                       (pg-class-columns table)))
                             (source-status (and source (unique-conflict-status source nil))))
                        (return (if (eq source-status :free) nil source-status))))
                     ((consp status) (setf wait status)))))))))

(defun validate-concurrent-index-tuple (index table tuple key unique)
  "Insert a reference-snapshot TID once, serializing with ordinary index writes."
  (let ((node (pg-index-relfilenode index))
        (block (htup-block tuple))
        (offset (htup-offnum tuple)))
    (loop
      (check-for-interrupts)
      (let ((status
              (with-btree-relation-lock (node)
                (let ((cursor (open-btree-equal-cursor-unlocked node key))
                      (matching nil))
                  (loop for tid = (btree-cursor-next-tid cursor)
                        while tid
                        do (setf matching t)
                           (when (and (= block (car tid)) (= offset (cdr tid)))
                             (return-from validate-concurrent-index-tuple nil)))
                  (with-write-lock
                    (let ((conflict
                            (when (and unique matching)
                              (concurrent-index-validation-conflict
                               table tuple (open-btree-equal-cursor-unlocked node key)))))
                      (unless conflict (btree-insert-unlocked node key block offset))
                      conflict))))))
        (cond
          ((null status) (return))
          ((eq status :violation)
           (ereport "23505" "could not create unique index \"~a\"" (pg-index-name index)))
          (t (wait-for-xid (cdr status))))))))

(defun validate-concurrent-index (index table snapshot built-snapshot)
  "Add missing TIDs visible to the reference snapshot.
Every version visible to BUILT-SNAPSHOT was indexed by the completed build.
The heap maintenance gate keeps these versions and their index entries stable
between scans. Checking the original horizon avoids probing the index for
unchanged rows, even when one key has many entries."
  (map-concurrent-index-keys
   index table snapshot
   (lambda (tuple key values)
     (validate-concurrent-index-tuple index table tuple key
                                      (index-key-requires-uniqueness-check-p index values)))
   built-snapshot))

(defun map-lossy-index-build-values (index table snapshot removal-horizon function
                                     &key detached-p (first-block 0) past-block)
  (map-index-build-entries index table snapshot removal-horizon function
                           :detached-p detached-p :value-slot (1- (first (pg-index-columns index)))
                           :first-block first-block :past-block past-block))

(defun build-gin-index (index table snapshot removal-horizon &optional detached-p)
  (call-with-gin-accumulator
   index
   (lambda (add)
     (map-lossy-index-build-values
      index table snapshot removal-horizon
      (lambda (block offset value)
        (funcall add value (btree-tid-key block offset)))
      :detached-p detached-p))
   :building-p t))

(defun build-brin-index (index table snapshot removal-horizon &optional detached-p)
  "Scan in heap order as in brinbuild. Seal each range, including
empty ranges and a partial last one. Only the current map page needs
to be private. The table DDL gate protects the heap extent."
  (let* ((node (pg-index-relfilenode index))
         (width (brin-pages-per-range index))
         (ranges (max 1 (ceiling (buf-nblocks (pg-class-relfilenode table)) width)))
         (range 0)
         (summary (make-brin-summary))
         (page nil))
    (labels ((finish-range ()
               (let ((block (brin-map-block range)))
                 (unless page (setf page (brin-new-page index block)))
                 (brin-store-summary page range summary)
                 (incf range)
                 (when (or (= range ranges) (/= block (brin-map-block range)))
                   (with-btree-relation-lock (node)
                     (with-index-page-update (node)
                       (buf-write node block page :main :take-ownership)))
                   (setf page nil))
                 (setf summary (make-brin-summary))))
             (accept (block offset value)
               (declare (ignore offset))
               (loop while (>= block (* (1+ range) width)) do (finish-range))
               (brin-add-value summary value)))
      (map-lossy-index-build-values index table snapshot removal-horizon #'accept :detached-p detached-p)
      (loop while (< range ranges) do (finish-range)))))

(defun build-index-entries (idx table &key unique name detached-p (removal-horizon (vacuum-data-oldest-xmin)))
  "Populate IDX with heap versions retained by REMOVAL-HORIZON.
DETACHED-P identifies the unpublished, freshly allocated CREATE INDEX target.
The default horizon includes local activity and physical slots.

UNIQUE checks only tuples visible to the fresh statement snapshot. The caller
holds the table DDL gate, which has drained other writers and maintenance
before this removal horizon is captured."
  (with-wal-write-scratch
    (let ((snapshot *current-snapshot*))
      (if (btree-index-p idx)
          (unless (try-private-index-build idx table snapshot removal-horizon detached-p)
            (call-with-index-build-inserter
             idx table snapshot unique name
             (lambda (insert)
               (map-index-build-entries idx table snapshot removal-horizon insert :keys-only (not unique) :detached-p detached-p))))
          (funcall (index-am-build (index-access-method (pg-index-method idx)))
                   idx table snapshot removal-horizon detached-p))
      (setf (pg-index-valid-p idx) t))
    (values)))

(defun build-unique-index (idx table name)
  (build-index-entries idx table :unique t :name name))
