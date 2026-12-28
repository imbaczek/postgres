;;;; ginvacuum.lisp -- Remove obsolete postings before heap slot reuse.

(in-package #:pg)

(defun gin-vacuum-survivors (page start count dead replacement)
  "Compact a packed TID span. Copy only on the first deletion on this
page. All offsets are from the immutable source until the borrow ends."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (or null (simple-array (unsigned-byte 8) (*))) replacement)
           (type (integer 0 #.+blcksz+) start count)
           (inline page-u16 page-u32 btree-write-packed-tid page-set-u32)
           (optimize (speed 3)))
  (let ((kept 0))
    (declare (type fixnum kept))
    (loop for i below count
          for pos from start by +gin-tid-width+
          for tid = (gin-read-tid page pos)
          do (cond ((btree-vacuum-dead-tid-p dead tid)
                    (unless replacement (setf replacement (copy-seq page))))
                   (t
                    (when (< kept i)
                      (btree-write-packed-tid replacement (+ start (* kept +gin-tid-width+)) tid))
                    (incf kept))))
    (values replacement kept)))

(defun gin-vacuum-rebuild-page (page dead)
  "Preserve branch fences, right links and empty keys. A later insert
can reuse the empty list or leaf without changing its parent downlink."
  (let ((kind (gin-page-kind page)))
    (cond
      ((= kind +gin-posting-leaf+)
       (multiple-value-bind (copy count)
           (gin-vacuum-survivors page +gin-posting-start+ (gin-posting-count page) dead nil)
         (when copy
           (gin-set-posting-count copy count)
           (fill copy 0 :start (page-lower copy) :end (page-lower page))
           copy)))
      ((= kind +gin-entry-leaf+)
       (let ((copy nil))
         (loop for slot from 1 to (page-lp-count page)
               for payload = (gin-item page slot)
               for count = (aref page payload)
               unless (= count +gin-tree-tag+)
                 do (multiple-value-bind (replacement kept)
                        (gin-vacuum-survivors page (1+ payload) count dead copy)
                      (when (< kept count)
                        (let* ((start (page-get-lp page slot))
                               (end (+ payload 1 (* kept +gin-tid-width+))))
                          (setf copy replacement (aref copy payload) kept)
                          (page-set-lp copy slot start +lp-normal+ (- end start))
                          (fill copy 0 :start end :end (+ payload 1 (* count +gin-tid-width+)))))))
         copy))
      ((or (= kind +gin-entry-branch+) (= kind +gin-posting-branch+))
       nil)
      (t (ereport "XX001" "invalid page in GIN index")))))

(defun gin-vacuum-delete-from-store (index dead stop-requested-p write-interval)
  "Use the same split retry and WAL boundaries as B-tree cleanup.
The entry and posting trees share one mutation generation."
  (flet ((prune (block page store)
           (if (zerop block)
               (progn (gin-validate-meta index page) nil)
               (gin-vacuum-rebuild-page page store))))
    (declare (dynamic-extent #'prune))
    (btree-vacuum-delete-from-store (pg-index-relfilenode index) dead
                                    :stop-requested-p stop-requested-p
                                    :maintenance-write-interval write-interval
                                    :rebuild #'prune)))
