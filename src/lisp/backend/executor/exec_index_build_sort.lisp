;;;; Work-memory-bounded private B-tree build, run sorting and replay.

(in-package #:pg)

(defun sort-private-index-entries (entries budget)
  "Preserve physical TID order within each key. Relink the existing conses for
short equal-width keys. The executor's integer-pair radix sort requires two
signed key vectors and a permutation workspace, which this spool lacks."
  (let* ((sample (btree-logical-key (caar entries)))
         (width (length sample))
         (prefix width)
         (comparisons 0))
    (flet ((general-sort ()
             (stable-sort entries (lambda (a b)
                                    (when (zerop (logand (incf comparisons) 4095))
                                      (check-for-interrupts))
                                    (key< (first a) (first b))))))
      (unless (and (<= width 24) (>= budget 4160))
        (return-from sort-private-index-entries (general-sort)))
      (loop for (stored) in entries for key = (btree-logical-key stored) for index from 0
            do (when (zerop (logand index 4095)) (check-for-interrupts))
               (unless (= (length key) width)
                 (return-from sort-private-index-entries (general-sort)))
               (loop for i below prefix
                     unless (= (aref key i) (aref sample i))
                       do (setf prefix i) (return))))
    (let ((heads (make-array 256))
          (tails (make-array 256)))
      (loop for offset downfrom (1- width) to prefix
            do (fill heads nil)
               ;; Each pass preserves the order established by lower bytes.
               (loop for index from 0 while entries
                     for cell = entries
                     for digit = (aref (btree-logical-key (caar cell)) offset)
                     do (when (zerop (logand index 4095)) (check-for-interrupts))
                        (setf entries (cdr cell))
                        (if (aref heads digit)
                            (setf (cdr (aref tails digit)) cell)
                            (setf (aref heads digit) cell))
                        (setf (aref tails digit) cell))
               (loop for digit downfrom 255 to 0
                     when (aref heads digit)
                       do (setf (cdr (aref tails digit)) entries
                                entries (aref heads digit)))))
    entries))

(defun write-index-build-run (entries width register-run)
  "Spill sorted fixed-width keys, ordered TIDs and CRC32C. Use the
leaf item's key-length field for the posting count or typed image
length. Each run has one format and a known comparison width. A SQL
sort envelope would require decoding those ordered bytes."
  (declare (type fixnum width) (optimize (speed 3)))
  (with-query-temp-output (path output t register-run)
    (let ((buffer (make-query-sort-spill-buffer))
          (used 0))
      (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
               (type fixnum used))
      (loop for (key . tid) in entries
            for posting = (vectorp tid)
            for tuple of-type (or null (simple-array (unsigned-byte 8) (*))) = (btree-return-tuple key)
            for size of-type fixnum = (if posting (length tid) (+ width 8 (length tuple)))
            do (when (> (+ used size 4) (length buffer))
                 (check-for-interrupts)
                 (write-compact-sort-spill-frame output path buffer 0 used)
                 (setf used 0))
               (if posting
                   (progn
                     (replace buffer (the (simple-array (unsigned-byte 8) (*)) tid) :start1 used)
                     (page-set-u16 buffer used (truncate (- size width 2) 6)))
                   (let ((offset (+ used width 2)))
                     (page-set-u16 buffer used (if tuple (length tuple) 1))
                     (replace buffer (the (simple-array (unsigned-byte 8) (*)) (btree-logical-key key)) :start1 (+ used 2))
                     (btree-write-packed-tid buffer offset tid)
                     (when tuple (replace buffer tuple :start1 (+ offset 6)))))
               (page-set-u32 buffer (+ used size) (wal-crc32 buffer used (+ used size)))
               (incf used (+ size 4)))
      (when (plusp used)
        (write-compact-sort-spill-frame output path buffer 0 used)))
    path))

(defun load-index-build-runs (node runs width count &optional tuple-p)
  "Merge nonunique keys directly into unpublished B-tree leaves.
Runs cover consecutive stretches of the heap, so the first physical
TID orders a whole posting against the same key from another run."
  (declare (type (integer 0 24) width) (inline page-u16 page-u32) (optimize (speed 3)))
  (let* ((start (+ width 2))
         (minimum (+ start 6 4))
         (limit (btree-posting-span-limit width)))
    (labels ((read-entry (input buffer consumed)
               (declare (type (simple-array (unsigned-byte 8) (*)) buffer))
               (let ((end (read-sequence buffer input :end minimum)))
                 (when (zerop end) (return-from read-entry +query-spill-eof+))
                 (unless (= end minimum) (error "Truncated index build run"))
                 (let* ((field (page-u16 buffer 0))
                        (n (if tuple-p 1 field))
                        (size (+ start (* 6 n) (if tuple-p field 0))))
                   (unless (if tuple-p
                               (and (>= field +btree-return-header-size+)
                                    (<= size +btree-max-return-item-size+))
                               (<= 1 n limit))
                     (error "Invalid index build run count"))
                   (when (and (> (+ size 4) end)
                              (/= (+ size 4) (read-sequence buffer input :start end :end (+ size 4))))
                     (error "Truncated index build run"))
                   (unless (= (page-u32 buffer size) (wal-crc32 buffer 0 size))
                     (error "Index build run checksum mismatch"))
                   (account-compact-spill-read input (+ size 4))
                   (decf count n)
                   (let* ((entry (or consumed (cons (make-array width :element-type '(unsigned-byte 8)) nil)))
                          (old (cdr entry)))
                     (replace (the (simple-array (unsigned-byte 8) (*)) (car entry)) buffer :start2 2 :end2 start)
                     (cond
                       ((and (not tuple-p) (= n 1))
                        (setf (cdr entry) (btree-read-packed-tid buffer start)))
                       (t
                        (when (and tuple-p (not (btree-return-header-p buffer (+ start 6) size)))
                          (error "Invalid return tuple in index build run"))
                        (page-set-u16 buffer 0 (logior width (if tuple-p +btree-return-flag+ +btree-posting-flag+)))
                        (setf (cdr entry) (if (and (vectorp old) (= (length old) size))
                                              (replace (the (simple-array (unsigned-byte 8) (*)) old) buffer :end2 size)
                                              (subseq buffer 0 size)))))
                     entry))))
             (first-tid (entry)
               (let ((tid (cdr entry)))
                 (if (vectorp tid)
                     (locally (declare (type (simple-array (unsigned-byte 8) (*)) tid))
                       (btree-read-packed-tid tid start))
                     tid)))
             (before-p (left right)
               (let ((order (compare-octet-vector-to-span (car left) (car right) 0 width)))
                 (if (zerop order) (< (first-tid left) (first-tid right)) (minusp order)))))
      (let ((iterator (make-query-sort-merge-iterator runs nil :reuse-mode t :read-item #'read-entry
                                                               :item-less-p #'before-p)))
        (flet ((next ()
                 (let ((entry (sql-iterator-next iterator)))
                   (when (or (minusp count) (and (null entry) (plusp count)))
                     (error "Unexpected index build run length"))
                   entry)))
          (unwind-protect
               (btree-build-private node (list (next)) :detached-p t :next-leaf #'next)
            (close-sql-iterator iterator)))))))

(defun replayable-index-build-p (idx postings-p)
  "A private build may exhaust its sort budget and restart in heap order.
Only detached nonunique indexes may repeat native integer evaluations.
Unique builds must keep duplicate checks ordered against expression errors."
  (and (or (null (pg-index-predicate idx))
           (and postings-p (nth-value 1 (bind-index-build-predicate (pg-index-predicate idx)))))
       (every (lambda (key)
                (or (integerp key) (and postings-p (native-unary-integer-column key))))
              (index-key-specifications idx))))

(defun try-private-index-build (idx table snapshot removal-horizon &optional detached-p)
  "Sort replayable keys before writing the first index page.
Restore heap order before stable sorting so each
nonunique posting keeps TIDs in physical order. Unique and replacement
builds retain the distinct-key check before loading resident entries.
Only a detached nonunique index can merge spilled runs. All fallbacks
precede the first page write so the ordinary scan starts on an empty tree."
  (let* ((node (pg-index-relfilenode idx))
         (memory (effective-query-work-memory-bytes))
         (tuple-p (index-stores-tuple-p idx))
         (mergeable-p (and detached-p (not (pg-index-unique-p idx))))
         (postings-p (and mergeable-p (not tuple-p)))
         ;; Reserve 64 KiB for output, radix buckets and run metadata.
         ;; During merge, allow 128 KiB per input for buffering and
         ;; cap the run count so parent downlinks fit as leaves drain.
         ;; A finite temp quota must not displace WAL scratch space.
         (fan-in (if (and mergeable-p (not (effective-query-temp-file-limit *backend*)))
                     (min 32 (floor memory 131072)) 0))
         (limit (if (>= fan-in 2) (- memory 65536) memory))
         (budget limit)
         (ordered t)
         (entries nil)
         (runs nil)
         (count 0)
         (width nil))
    (unless (and (or detached-p (current-relation-replacement node :main))
                 (replayable-index-build-p idx postings-p))
      (return-from try-private-index-build nil))
    (labels ((sorted ()
               (let* ((input (nreverse entries))
                      (result (if ordered input
                                  (sort-private-index-entries input (+ budget (- memory limit))))))
                 (cond (postings-p (btree-pack-private-postings result))
                       ((and tuple-p (not (pg-index-unique-p idx))) result)
                       (ordered result)
                       (t
                        (loop for (left right) on result for position from 0 while right
                              when (zerop (logand position 4095)) do (check-for-interrupts)
                                when (key= (first left) (first right))
                                  do (return-from try-private-index-build nil))
                        result))))
             (spill ()
               ;; Bound open inputs and parent downlinks during the merge.
               ;; Use fixed-width uncompressed comparison keys. Return
               ;; tuples vary in length but never form part of a downlink.
               (unless width (setf width (length (btree-logical-key (caar entries)))))
               (unless (and (<= width 24)
                            (loop for (key) in entries
                                  always (and (= (length (btree-logical-key key)) width)
                                              (not (btree-segmented-payload key)))))
                 (return-from try-private-index-build nil))
               (write-index-build-run (sorted) width (lambda (path) (push path runs)))
               (setf budget limit entries nil ordered t))
             (collect-key (block offnum key tuple values)
               (declare (ignore tuple values))
               (unless (or tuple-p (btree-private-build-key-p key))
                 (return-from try-private-index-build nil))
               (let ((size (if tuple-p
                               (+ 128 (align-up (length (btree-logical-key key)) 16)
                                  (align-up (length (btree-storage-key-payload key)) 16)
                                  (align-up (length (btree-return-tuple key)) 16))
                               (+ 48 (align-up (length key) 16)))))
                 (when (> size budget)
                   (unless (and entries (< (1+ (length runs)) fan-in))
                     (return-from try-private-index-build nil))
                   (spill))
                 (decf budget size))
               (when entries
                 (let ((order (key-compare (caar entries) key)))
                   (when (and (zerop order) (not postings-p)
                              (or (not tuple-p) (pg-index-unique-p idx)))
                     (return-from try-private-index-build nil))
                   (when (plusp order) (setf ordered nil))))
               (incf count)
               (push (cons key (btree-tid-key block offnum)) entries)))
      (with-query-temp-files
        (unwind-protect
             (progn
               (map-index-build-entries idx table snapshot removal-horizon #'collect-key :keys-only t :detached-p detached-p)
               (cond (runs (spill) (load-index-build-runs node runs width count tuple-p))
                     (entries (btree-build-private node (sorted) :detached-p detached-p)))
               t)
          (dolist (path runs) (delete-query-temp-file path)))))))
