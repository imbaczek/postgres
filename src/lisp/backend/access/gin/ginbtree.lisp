;;;; ginbtree.lisp -- Shared downlinks and splits for both native GIN trees.

(in-package #:pg)

(defun gin-downlink (key block)
  (let* ((posting (integerp key))
         (width (if posting +gin-tid-width+ (length key)))
         (item (index-key-buffer (+ width 5) nil)))
    (setf (aref item 0) width)
    (if posting
        (btree-write-packed-tid item 1 key)
        (replace item key :start1 1))
    (page-set-u32 item (1+ width) block)
    item))

(defun gin-repack-slots (page slot item replace-p)
  "Repack a growing entry or an overflowing page. Reuse the B-tree split
policy with the exact aligned sizes of GIN entries and line pointers."
  (let* ((count (+ (page-lp-count page) (if replace-p 0 1)))
         (kind (gin-page-kind page))
         (capacity (- +blcksz+ +size-of-page-header+))
         (sizes nil)
         (total 0))
    (flet ((span (i)
             (if (= i slot)
                 (values item 0 (length item))
                 (multiple-value-bind (start flags size)
                     (page-get-lp page (if (or replace-p (< i slot)) i (1- i)))
                   (unless (and (= flags +lp-normal+) (plusp size)
                                (<= (page-upper page) start (+ start size) +blcksz+))
                     (ereport "XX001" "invalid GIN entry on split"))
                   (values page start size)))))
      (loop for i from 1 to count
            for size = (+ +size-of-item-id+ (maxalign (nth-value 2 (span i))))
            do (push size sizes) (incf total size))
      (let* ((cut (if (<= total capacity) count
                      (btree-split-index (nreverse sizes) capacity total (= slot count))))
             (left (gin-new-page kind))
             (right (when (and cut (< cut count)) (gin-new-page kind))))
        (unless cut (ereport "54000" "GIN index entry is too large"))
        (loop for i from 1 to count
              do (multiple-value-bind (source start size) (span i)
                   (unless (page-add-item (if (<= i cut) left right) source :start start :end (+ start size))
                     (error "GIN split size mismatch"))))
        (values left right)))))

(defun gin-splice-item (page slot item &optional replace-p)
  "Keep the writer's private page while the new tuple fits. A growing
inline posting can reuse its slot. Only overflow requires split planning."
  (or (if replace-p
          (page-index-tuple-overwrite page slot item)
          (when (and (>= (page-free-space page) (+ +size-of-item-id+ (maxalign (length item))))
                     (page-add-item page item :offset-number slot))
            page))
      (gin-repack-slots page slot item replace-p)))

(defun gin-finish-split (writer block path left right)
  "Carry a split up the path. Root block numbers never change. With
no parent, move the left page to a new block and put a branch in its
place. The right page inherits any old right link on a posting leaf."
  (loop
    (unless right
      (gin-stage-page writer block left)
      (return))
    (let* ((kind (gin-page-kind right))
           (posting-p (or (= kind +gin-posting-leaf+) (= kind +gin-posting-branch+)))
           (leaf-p (= kind +gin-posting-leaf+))
           (separator (if leaf-p (gin-read-tid right +gin-posting-start+) (gin-item-key right 1)))
           (right-block (gin-append-page writer right))
           (link (gin-downlink separator right-block)))
      (when leaf-p (page-set-u32 left +gin-posting-right-off+ right-block))
      (wal-test-pause (if posting-p :gin-posting-split :gin-entry-split))
      (when (zerop (length path))
        (let ((root (gin-new-page (if posting-p +gin-posting-branch+ +gin-entry-branch+)))
              (left-block (gin-append-page writer left)))
          (page-add-item root (gin-downlink (if posting-p 0 #()) left-block))
          (page-add-item root link)
          (gin-stage-page writer block root))
        (return))
      (gin-stage-page writer block left)
      (let ((parent (vector-pop path)))
        (setf block (packed-tid-block parent))
        (multiple-value-setq (left right)
          (gin-splice-item (gin-read-page writer block) (1+ (packed-tid-offset parent)) link))))))
