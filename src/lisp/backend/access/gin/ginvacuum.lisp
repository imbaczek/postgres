;;;; ginvacuum.lisp -- Remove obsolete postings before heap slot reuse.

(in-package #:pg)

(defun gin-vacuum-survivors (page start count dead replacement low high)
  "Postings are in heap order. Skip spans outside this VACUUM batch,
then copy surviving runs between deletions. The first deletion on this
page takes a private copy, reusing a retired staging page if available.
Earlier runs are already in place."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (or null (simple-array (unsigned-byte 8) (*))) replacement)
           (type (integer 0 #.+blcksz+) start count)
           (inline page-u16 page-u32)
           (optimize (speed 3)))
  (let ((end (+ start (* count +gin-tid-width+)))
        (from start)
        (to start))
    (declare (type fixnum from to))
    (when (and (plusp count)
               (or (not low)
                   (and (<= (page-u32 page start) high)
                        (>= (page-u32 page (- end +gin-tid-width+)) low))))
      (flet ((keep-until (pos)
               (when (< to from pos)
                 (replace replacement page :start1 to :start2 from :end2 pos))
               (incf to (- pos from))
               (setf from (+ pos +gin-tid-width+))))
        (loop for pos from start below end by +gin-tid-width+
              when (btree-vacuum-dead-tid-p dead (gin-read-tid page pos))
                do (unless replacement (setf replacement (wal-copy-reusable-dirty-page page)))
                   (keep-until pos)
                   (decf count))
        (keep-until end)))
    (values replacement count)))

(defun gin-vacuum-rebuild-page (page dead low high)
  "Preserve branch fences, right links and empty keys. A later insert
can reuse the empty list or leaf without changing its parent downlink."
  (let ((kind (gin-page-kind page)))
    (cond
      ((= kind +gin-posting-leaf+)
       (multiple-value-bind (copy count)
           (gin-vacuum-survivors page +gin-posting-start+ (gin-posting-count page) dead nil low high)
         (when copy
           (gin-set-posting-count copy count)
           (fill copy 0 :start (page-lower copy) :end (page-lower page))
           copy)))
      ((= kind +gin-entry-leaf+)
       (let ((copy nil))
         (loop for slot from 1 to (page-lp-count page)
               do (multiple-value-bind (start count end) (gin-entry-postings page slot)
                    (when count
                      (multiple-value-bind (replacement kept)
                          (gin-vacuum-survivors page start count dead copy low high)
                        (when (< kept count)
                          (let* ((item (page-get-lp page slot))
                                 (limit (+ start (* kept +gin-tid-width+))))
                            (setf copy replacement (aref copy (1- start)) kept)
                            (page-set-lp copy slot item +lp-normal+ (- limit item))
                            (fill copy 0 :start limit :end end)))))))
         copy))
      ((or (= kind +gin-entry-branch+) (= kind +gin-posting-branch+))
       nil)
      (t (ereport "XX001" "invalid page in GIN index")))))

(defun gin-vacuum-delete-from-store (index dead stop-requested-p write-interval)
  "Use the same split retry and WAL boundaries as B-tree cleanup.
The entry and posting trees share one mutation generation. A packed
dead-TID table has block keys. A flat fallback table has no block map."
  (multiple-value-bind (low high)
      (when (btree-vacuum-tid-blocks-p dead)
        (loop for block being the hash-keys of (btree-vacuum-tid-blocks-table dead)
              minimize block into first
              maximize block into last
              finally (return (values first last))))
    (flet ((prune (block page store)
             (if (zerop block)
                 (progn (gin-validate-meta index page) nil)
                 (gin-vacuum-rebuild-page page store low high))))
      (declare (dynamic-extent #'prune))
      (btree-vacuum-delete-from-store (pg-index-relfilenode index) dead
                                      :stop-requested-p stop-requested-p
                                      :maintenance-write-interval write-interval
                                      :rebuild #'prune))))
