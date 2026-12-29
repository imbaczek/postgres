;;;; exec_bitmap_scan.lisp -- Collect index candidates before reading heap pages.

(in-package #:pg)

(defun bitmap-collect-btree (map table path environment)
  "Finish a point or range cursor before starting heap output. The
private scratch pair and leaf never escape this synchronous producer.
Only the complete TID set crosses a portal or executor callback."
  (let* ((node (pg-index-relfilenode (select-scan-path-index path)))
         (key (select-scan-index-key table path environment))
         (blocks (tbm-owner-blocks (tid-bitmap-owner map))))
    (if key
        (call-with-current-select-index-domain
         node
         (lambda ()
           (call-with-select-btree-cursor
            node key
            (lambda (cursor lease)
              (declare (ignore lease))
              (loop with pair = (cons nil nil)
                    with scratch = (list nil)
                    for tid = (select-index-cursor-next-tid cursor scratch pair)
                    while tid
                    sum 1 into seen
                    do (when (zerop (logand seen 255)) (check-for-interrupts))
                       ;; A concurrent extension past the captured extent
                       ;; cannot contain a visible row for this snapshot.
                       (when (< (car tid) blocks)
                         (tbm-add-tid map (car tid) (cdr tid))
                         (when (tbm-all-pages-p map) (return seen)))
                    finally (return seen))))))
        0)))

(defun bitmap-collect-index (map table path snapshot &optional environment)
  (check-tbm-owner (tid-bitmap-owner map) table snapshot)
  (let ((index (select-scan-path-index path)))
    (unless (and (eq (select-scan-path-kind path) :index-scan)
                 (eql (pg-index-table-oid index) (pg-class-oid table)))
      (error "bitmap index belongs to a different heap"))
    (check-for-interrupts)
    (ecase (pg-index-method index)
      (:btree (bitmap-collect-btree map table path environment)))))
