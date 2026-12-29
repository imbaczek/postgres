;;;; ginget.lisp -- Merge sorted GIN posting cursors in physical TID order.

(in-package #:pg)

(defstruct gin-posting-cursor
  "One owned leaf or inline list per search token. CURRENT is the last
TID decoded and POSITION points to the following packed TID."
  root page (position 0) (end 0) (right 0) (current 0))

(defun gin-posting-load (cursor page)
  (setf (gin-posting-cursor-end cursor) (gin-posting-position (gin-posting-count page))
        (gin-posting-cursor-page cursor) page
        (gin-posting-cursor-position cursor) +gin-posting-start+
        (gin-posting-cursor-right cursor) (page-u32 page +gin-posting-right-off+))
  cursor)

(defun gin-open-posting (node token target)
  "Open a cursor for TOKEN, using TARGET to choose a posting tree leaf.
Return NIL when the token is absent or its inline list is empty. The
cursor owns its page copy."
  (let ((page (gin-descend node +gin-entry-root+ token)))
    (multiple-value-bind (slot found) (gin-search-page page token)
      (when found
        (multiple-value-bind (start count end root) (gin-entry-postings page slot)
          (cond (root
                 (gin-posting-load (make-gin-posting-cursor :root root) (gin-descend node root target page)))
                ((plusp count)
                 (make-gin-posting-cursor :page page :position start :end end))))))))

(defun gin-posting-lower-bound (page start end target)
  "Seek in packed TIDs. The usual next member needs no binary search."
  (when (and (< start end) (< (gin-read-tid page start) target))
    (incf start +gin-tid-width+)
    (loop while (< start end)
          for mid = (+ start (* +gin-tid-width+ (floor (- end start) (* 2 +gin-tid-width+))))
          do (if (< (gin-read-tid page mid) target)
                 (setf start (+ mid +gin-tid-width+))
                 (setf end mid))))
  start)

(defun gin-posting-seek (node cursor target)
  "Advance to at least TARGET. A rare token can move the intersection
far ahead of a frequent token. Descend once for such a jump and follow
right links past pages emptied by VACUUM."
  (let ((current (gin-posting-cursor-current cursor))
        (may-jump t))
    (when (>= current target) (return-from gin-posting-seek current))
    (loop for page = (gin-posting-cursor-page cursor)
          for start = (gin-posting-cursor-position cursor)
          for end = (gin-posting-cursor-end cursor)
          for pos = (gin-posting-lower-bound page start end target)
          for right = (gin-posting-cursor-right cursor)
          do (when (< pos end)
               (setf (gin-posting-cursor-position cursor) (+ pos +gin-tid-width+))
               (return (setf (gin-posting-cursor-current cursor) (gin-read-tid page pos))))
             (unless (plusp right)
               (setf (gin-posting-cursor-position cursor) end)
               (return nil))
             (check-for-interrupts)
             (gin-posting-load cursor
                               (if (and may-jump (< start end))
                                   (gin-descend node (gin-posting-cursor-root cursor) target page)
                                   (gin-read-page node right page)))
             (setf may-jump nil))))

(defstruct gin-scan node minimum cursors after heads)

(defun gin-query-minimum (query)
  "Resolve the number of matching postings once per logical scan. Count
all query keys, including those absent from the index."
  (let ((count (length (gin-query-tokens query))))
    (ecase (gin-query-mode query)
      (:and count)
      (:or 1)
      (:similarity (trigram-minimum-matches count (session-trigram-threshold))))))

(defun gin-open-scan (index query &optional (after 0) (minimum (gin-query-minimum query)))
  "Open under an index read lease. AFTER is the last candidate handed
to the heap layer, whether or not its tuple passed the recheck."
  (assert (plusp minimum))
  (let* ((node (gin-check-meta index))
         (all-p (= minimum (length (gin-query-tokens query))))
         (cursors
           (loop for token in (gin-query-tokens query)
                 for cursor = (gin-open-posting node token (1+ after))
                 when cursor collect cursor
                   else when all-p do (return nil))))
    (make-gin-scan :node node :minimum minimum :after after
                   :cursors (when (>= (length cursors) minimum) cursors))))

(defun gin-posting-pivot (scan target)
  "Seek directly to the Kth smallest live posting head. Below that TID
fewer than K cursors could possibly match. Only a failed partial match
needs this ordering. An exhausted cursor has no TID at or above TARGET."
  (let* ((cursors (gin-scan-cursors scan))
         (heads (or (gin-scan-heads scan)
                    (setf (gin-scan-heads scan) (make-array (length cursors) :element-type 'fixnum)))))
    (declare (type (simple-array fixnum (*)) heads))
    (loop for cursor in cursors
          for i from 0
          for tid = (gin-posting-cursor-current cursor)
          do (setf (aref heads i) (if (< tid target) most-positive-fixnum tid)))
    (sort heads #'<)
    (aref heads (1- (gin-scan-minimum scan)))))

(defun gin-next-tid (scan)
  "Emit the least remaining TID in at least MINIMUM postings. If every
cursor must agree, jump directly to the greatest lower bound. Otherwise
advance the union or jump past heads that cannot meet the cutoff."
  (let* ((node (gin-scan-node scan))
         (cursors (gin-scan-cursors scan))
         (minimum (gin-scan-minimum scan))
         (all-p (= minimum (length cursors)))
         (target (1+ (gin-scan-after scan))))
    (when cursors
      (loop for attempt from 1
            do (when (zerop (logand attempt 127)) (check-for-interrupts))
               (if all-p
                   (let ((start target))
                     (dolist (cursor cursors)
                       (let ((tid (gin-posting-seek node cursor target)))
                         (unless tid (return-from gin-next-tid nil))
                         (setf target tid)))
                     (when (= start target) (return (setf (gin-scan-after scan) target))))
                   (let ((best nil) (matches 0) (live 0))
                     (dolist (cursor cursors)
                       (let ((tid (gin-posting-seek node cursor target)))
                         (when tid
                           (incf live)
                           (cond ((or (null best) (< tid best)) (setf best tid matches 1))
                                 ((= tid best) (incf matches))))))
                     (when (< live minimum) (return nil))
                     (when (>= matches minimum) (return (setf (gin-scan-after scan) best)))
                     (setf target (gin-posting-pivot scan target))))))))

(defun gin-close-scan (scan)
  "Release the scan's references to its owned posting pages."
  (setf (gin-scan-cursors scan) nil (gin-scan-heads scan) nil))
