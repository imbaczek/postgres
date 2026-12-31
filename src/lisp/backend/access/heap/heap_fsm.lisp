;;;; In-memory heap free-space hints and candidate selection.

(in-package #:pg)

;;; The PostgreSQL FSM is persisted in a separate relation fork. Keep the MVP's
;;; page-space candidates in memory and rebuild them once per relation after a
;;; restart. Buckets are lower bounds, so a candidate is never reported as
;;; having more space than it actually does.
(defconstant +heap-fsm-category-count+ 256)
(defconstant +heap-fsm-category-size+ (/ +blcksz+ +heap-fsm-category-count+))

(defstruct heap-fsm-page
  block capacity previous next)

(defstruct heap-fsm
  (buckets (make-hash-table :test #'eql))
  (pages (make-hash-table :test #'eql))
  spare-page bulk-target
  (nonempty-categories (make-array +heap-fsm-category-count+
                                   :initial-element 0)))

(defvar *heap-fsms* (make-hash-table :test #'eql))
(defvar *heap-fsm-lock*
  (sb-thread:make-mutex :name "pg heap FSM"))

(defun heap-fsm-category (space)
  (min (1- +heap-fsm-category-count+)
       (floor (max 0 space) +heap-fsm-category-size+)))

(defun heap-page-insert-capacity (page &optional (reuse-start-slot 1))
  "Return free bytes plus one line pointer if an LP_UNUSED slot remains."
  (multiple-value-bind (upper slots lower) (slotted-page-limits page)
    (declare (ignore slots))
    (+ (- upper lower)
       (if (page-first-unused-slot page reuse-start-slot lower) +size-of-item-id+ 0))))

(defun heap-fsm-forget (relfilenode)
  (sb-thread:with-mutex (*heap-fsm-lock*)
    (remhash relfilenode *heap-fsms*))
  (values))

(defun heap-fsm-unlink-page (fsm page)
  "Detach PAGE from its exact-space bucket, keeping the block lookup intact.
The in-memory FSM keeps candidates in most-recent order within each bucket.
Back-links avoid a linear search on removal. PostgreSQL's on-disk FSM uses
a max tree over approximate categories instead of these exact-space buckets."
  (let ((space (heap-fsm-page-capacity page))
        (previous (heap-fsm-page-previous page))
        (next (heap-fsm-page-next page))
        (buckets (heap-fsm-buckets fsm)))
    (cond (previous (setf (heap-fsm-page-next previous) next))
          (next (setf (gethash space buckets) next))
          (t (remhash space buckets)
             (decf (aref (heap-fsm-nonempty-categories fsm) (heap-fsm-category space)))))
    (when next
      (setf (heap-fsm-page-previous next) previous))
    (setf (heap-fsm-page-previous page) nil
          (heap-fsm-page-next page) nil)))

(defun heap-fsm-drop-page (fsm page)
  "Remove the block lookup and keep one detached page entry for reuse."
  (remhash (heap-fsm-page-block page) (heap-fsm-pages fsm))
  (setf (heap-fsm-spare-page fsm) page))

(defun heap-fsm-record-page-unlocked (fsm block space)
  (let* ((pages (heap-fsm-pages fsm))
         (buckets (heap-fsm-buckets fsm))
         (page (gethash block pages)))
    (when page
      (heap-fsm-unlink-page fsm page))
    (cond ((plusp space)
           (unless page
             (setf page (or (heap-fsm-spare-page fsm) (make-heap-fsm-page))
                   (heap-fsm-spare-page fsm) nil
                   (gethash block pages) page
                   (heap-fsm-page-block page) block))
           (let ((head (gethash space buckets)))
             (if head
                 (setf (heap-fsm-page-previous head) page)
                 (incf (aref (heap-fsm-nonempty-categories fsm) (heap-fsm-category space))))
             (setf (heap-fsm-page-capacity page) space
                   (heap-fsm-page-next page) head
                   (gethash space buckets) page)))
          (page (heap-fsm-drop-page fsm page))))
  (values))

(defun heap-fsm-record-page (fsm block space &optional bulk-p)
  "Record BLOCK's current free space, removing its previous category first."
  (sb-thread:with-mutex (*heap-fsm-lock*)
    (heap-fsm-record-page-unlocked fsm block space)
    (when bulk-p (setf (heap-fsm-bulk-target fsm) block))))

(defun heap-fsm-take-page (fsm space-needed &optional bulk-p)
  "Remove a candidate and return its block and estimated capacity.
As in RelationGetBufferForTuple, try the last bulk target first. When
switching pages for a batch, look for room for four similar tuples to
avoid dirtying a whole page for each tiny hole. Cap that preference
at 1/32 page. Smaller writes can still use every recorded gap."
  (sb-thread:with-mutex (*heap-fsm-lock*)
    (flet ((take (page)
             (heap-fsm-unlink-page fsm page)
             (heap-fsm-drop-page fsm page)
             (return-from heap-fsm-take-page
               (values (heap-fsm-page-block page) (heap-fsm-page-capacity page)))))
      (when bulk-p
        (let ((target (gethash (heap-fsm-bulk-target fsm) (heap-fsm-pages fsm))))
          (when (and target (>= (heap-fsm-page-capacity target) space-needed))
            (take target))))
      (let* ((minimum-space (max 0 space-needed (if bulk-p (min (* 4 space-needed) (/ +blcksz+ 32)) 0)))
             (minimum-category (floor minimum-space +heap-fsm-category-size+)))
        (loop for category from minimum-category below +heap-fsm-category-count+
              when (plusp (aref (heap-fsm-nonempty-categories fsm) category))
                do (loop for space from (max minimum-space (* category +heap-fsm-category-size+))
                           below (* (1+ category) +heap-fsm-category-size+)
                         for page = (gethash space (heap-fsm-buckets fsm))
                         when page do (take page)))))))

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
