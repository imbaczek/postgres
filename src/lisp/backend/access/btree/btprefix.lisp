;;;; B-tree prefix enumeration and validated page workspaces.

(in-package #:pg)

(defstruct (btree-prefix-scan-workspace
            (:constructor make-btree-prefix-scan-workspace (relfilenode)))
  "Validated search state for repeated probes under one unchanged index lease."
  (relfilenode nil :read-only t)
  (pages (make-array 8 :fill-pointer 0) :read-only t)
  root level)

(defun btree-prefix-page-children (page prefix &optional ordered-p)
  "Collect downlinks whose separator ranges intersect the prefix range."
  (let* ((count (page-lp-count page))
         (first (when ordered-p
                  (btree-page-key-lower-bound page count prefix 1 (1+ count) 4)))
         (children nil) (previous nil) (previous-in-range nil))
    ;; A successful lower bound above slot 1 already probed its predecessor.
    (loop for slot from (if first (max 1 (1- first)) 1) to count
          do (with-live-page-item (page slot start length count)
               (multiple-value-bind (field position) (btree-internal-item-shape page start length 4)
                 (let ((order (btree-compare-prefix-to-page-key prefix page start field position)))
                   (when (and previous-in-range (not (plusp order)))
                     (push previous children))
                   (setf previous (page-u32 page position)
                         previous-in-range (not (minusp order)))
                   (when (and first (minusp order)) (return))))))
    (when previous-in-range (push previous children))
    (nreverse children)))

(defun btree-prefix-page-entries (page prefix &optional ordered-p)
  "Return detached leaf entries whose keys start with PREFIX."
  (let* ((count (page-lp-count page))
         (first (when ordered-p
                  (btree-page-key-lower-bound page count prefix 1 (1+ count) 6)))
         (entries nil))
    (loop for slot from (or first 1) to count
          do (with-live-page-item (page slot start length count)
               (multiple-value-bind (field count key-end) (btree-leaf-item-shape page start length)
                 (multiple-value-bind (order decoded)
                     (btree-compare-prefix-to-page-key prefix page start field key-end)
                   (when (and first (minusp order)) (return))
                   (when (zerop order)
                     (let ((key (or decoded (subseq page (+ start 2) key-end))))
                       (loop repeat count for offset from key-end by 6
                             do (push (list key (page-u32 page offset)
                                            (page-u16 page (+ offset 4))) entries))))))))
    (nreverse entries)))

(defun btree-plain-prefix-page-ordered-p (page leaf-p)
  "Check logical order without decoding key vectors. Segmented keys use the linear walker."
  (when (typep page '(simple-array (unsigned-byte 8) (*)))
    (let ((previous-start nil) (previous-length 0))
      (do-live-page-items (page slot start size)
        (multiple-value-bind (field key-end)
            (if leaf-p
                (multiple-value-bind (field count key-end) (btree-leaf-item-shape page start size)
                  (declare (ignore count))
                  (values field key-end))
                (btree-internal-item-shape page start size 4))
          (let* ((key-start (+ start 2))
                 (key-length (- key-end key-start)))
            (when (or (logbitp 15 field)
                      (and previous-start
                           (plusp (btree-compare-packed-key-spans
                                   page previous-start previous-length page key-start key-length))))
              (return-from btree-plain-prefix-page-ordered-p nil))
            (setf previous-start key-start previous-length key-length))))
      t)))

(defun btree-prefix-page-items (page prefix block leaf-p checked-pages)
  "Collect matching entries or children with an order check for this page version."
  (let* ((check (and checked-pages (find block checked-pages :key #'car)))
         (ordered-p (cdr check))
         (items (if leaf-p
                    (btree-prefix-page-entries page prefix ordered-p)
                    (btree-prefix-page-children page prefix ordered-p))))
    (when (and checked-pages (null check))
      (let ((entry (cons block (btree-plain-prefix-page-ordered-p page leaf-p))))
        (unless (vector-push entry checked-pages)
          (setf (fill-pointer checked-pages) 0)
          (vector-push entry checked-pages))))
    items))

(defun btree-map-prefix-entries-unlocked (relfilenode prefix function &optional workspace)
  "Visit matches in index order under the caller's relation lease.
Reuse WORKSPACE only for one uninterrupted lease that excludes index changes."
  (let* ((workspace (and workspace
                         (eql relfilenode (btree-prefix-scan-workspace-relfilenode workspace))
                         workspace))
         (checked-pages (and workspace (btree-prefix-scan-workspace-pages workspace)))
         (root (and workspace (btree-prefix-scan-workspace-root workspace)))
         (level (when root (btree-prefix-scan-workspace-level workspace))))
    (unless root
      (multiple-value-setq (level root) (btree-read-meta relfilenode))
      (when workspace
        (setf (btree-prefix-scan-workspace-level workspace) level
              (btree-prefix-scan-workspace-root workspace) root)))
    (labels ((walk (depth block)
               (let* ((leaf-p (zerop depth))
                      (items (with-buf-read-page (page relfilenode block)
                               (unless page (ereport "XX001" "index page ~a is missing" block))
                               (btree-prefix-page-items page prefix block leaf-p checked-pages))))
                 (if leaf-p
                     (dolist (entry items) (funcall function entry))
                     (dolist (child items) (walk (1- depth) child))))))
      (walk level root)))
  (values))

(defun btree-prefix-entries-unlocked (relfilenode prefix &optional workspace)
  "Return matching leaf entries in index order under the caller's relation lease."
  (let ((matches nil))
    (btree-map-prefix-entries-unlocked relfilenode prefix
                                       (lambda (entry) (push entry matches)) workspace)
    (nreverse matches)))
