;;;; Heap insertion capacity and lazy free-space inventory.

(in-package #:pg)

(defun heap-page-insert-capacity (page &optional (reuse-start-slot 1))
  "Return free bytes plus one line pointer if an LP_UNUSED slot remains."
  (multiple-value-bind (upper slots lower) (slotted-page-limits page)
    (declare (ignore slots))
    (+ (- upper lower)
       (if (page-first-unused-slot page reuse-start-slot lower) +size-of-item-id+ 0))))

(defun heap-fsm-for-relation (relfilenode)
  (or (sb-thread:with-mutex (*heap-fsm-lock*)
        (gethash relfilenode *heap-fsms*))
      (let* ((fsm (make-heap-fsm))
             (nblocks (buf-nblocks relfilenode))
             (scratch (when (> nblocks 3) (make-page))))
        ;; The initial inventory needs only each page's free-space capacity.
        ;; One private miss buffer avoids an owned 8 KiB copy per page while
        ;; preserving WAL-visible page selection and borrow cleanup.
        (dotimes (block nblocks)
          (with-buf-read-page (page relfilenode block :main scratch)
            (when page
              (heap-fsm-record-page-unlocked
               fsm block (heap-page-insert-capacity page)))))
        (sb-thread:with-mutex (*heap-fsm-lock*)
          (or (gethash relfilenode *heap-fsms*)
              (setf (gethash relfilenode *heap-fsms*) fsm))))))
