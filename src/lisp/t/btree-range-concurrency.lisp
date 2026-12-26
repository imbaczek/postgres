;;;; Probe the simple-query iterator in a disposable SQL server.

(in-package #:pg)

(defstruct range-test-gate
  reader state puller resume pause-at dead-tid
  (entered (sb-thread:make-semaphore))
  (release (sb-thread:make-semaphore))
  (pulls 0) (private 0) (refills 0) (restored 0) (opened 0))

(defvar *range-test-gate* nil)

(defun range-test-stop (gate)
  (sb-thread:signal-semaphore (range-test-gate-entered gate))
  (loop repeat 2000
        do (check-for-interrupts)
        when (sb-thread:wait-on-semaphore (range-test-gate-release gate) :timeout 0.01)
          return t
        finally (error "timed out waiting for the range reader release")))

(defun range-test-pause (gate scan pair)
  "Stop after a real private TID, with no traversable path or reader credit."
  (let* ((cursor (select-index-scan-cursor scan))
         (frames (btree-scan-cursor-stack cursor))
         (state (btree-read-lease-lock-state (cdr pair))))
    (assert (eq state (range-test-gate-state gate)))
    (assert (and frames (null (rest frames)) (zerop (btree-scan-frame-level (first frames)))))
    (assert (null *select-index-scans*))
    (check-select-index-scan-ownership)
    (assert (eq (btree-read-lease-status (cdr pair)) :released))
    (sb-thread:with-mutex ((btree-relation-lock-state-mutex state))
      (assert (zerop (btree-relation-lock-state-reader-count state)))
      (assert (zerop (hash-table-count (btree-relation-lock-state-reader-owners state)))))
    (range-test-stop gate)))

(defun range-test-arm (pid &optional pause-at (index-name "p16_range_ix"))
  "Watch only this backend and index. Other results must still use the real reader."
  (assert (null *range-test-gate*))
  (let* ((*backend* (lookup-backend pid))
         (index (with-catalog-read-lock (lookup-index index-name)))
         (node (pg-index-relfilenode index))
         (puller (symbol-function 'make-restarting-range-puller))
         (resume (symbol-function 'resume-select-index-range))
         (gate (make-range-test-gate :reader *backend* :state (btree-relation-lock node)
                                     :puller puller :resume resume :pause-at pause-at)))
    (flet ((target (pair)
             (and (eq *backend* (range-test-gate-reader gate)) (= (car pair) node))))
      (setf *range-test-gate* gate
            (symbol-function 'make-restarting-range-puller)
            (lambda (pair)
              (let ((next (funcall puller pair)))
                (if (target pair)
                    (progn
                      (incf (range-test-gate-opened gate))
                      (lambda (scan pull scratch)
                        (let ((tid (funcall next scan pull scratch)))
                          (when tid
                            (incf (range-test-gate-pulls gate))
                            (cond
                              ((not (btree-read-lease-active-p (cdr pair)))
                               (when (eql (incf (range-test-gate-private gate)) (range-test-gate-pause-at gate))
                                 (range-test-pause gate scan pair)))
                              ((eq (range-test-gate-pause-at gate) :reacquired)
                               (assert (= 1 (range-test-gate-refills gate)))
                               (assert (eq scan (first *select-index-scans*)))
                               (check-select-index-scan-ownership)
                               (range-test-stop gate))))
                          tid)))
                    next)))
            (symbol-function 'resume-select-index-range)
            (lambda (scan pair bound proof path)
              (when (target pair) (incf (range-test-gate-refills gate)))
              (multiple-value-bind (frame waited) (funcall resume scan pair bound proof path)
                (when (target pair)
                  (when (eq (range-test-gate-pause-at gate) :reacquired) (assert waited))
                  (when frame (incf (range-test-gate-restored gate))))
                (values frame waited))))))
  :armed)

(defun range-test-await ()
  (when (sb-thread:wait-on-semaphore (range-test-gate-entered *range-test-gate*) :timeout 5)
    :paused))

(defun range-test-release ()
  (sb-thread:signal-semaphore (range-test-gate-release *range-test-gate*))
  :released)

(defun range-test-unchanged-writer (&optional pause-after-wait)
  "Make the reader queue without publishing a change to the saved path."
  (let* ((gate *range-test-gate*)
         (reader (range-test-gate-reader gate))
         (node (btree-relation-lock-state-node (range-test-gate-state gate))))
    (sb-ext:with-timeout 5
      (call-with-btree-relation-write-lock
       node
       (lambda ()
         (when pause-after-wait (setf (range-test-gate-pause-at gate) :reacquired))
         (range-test-release)
         (loop until (eq (backend-activity-wait-event reader) :btree)
               do (sleep 0.001))
         :queued)))))

(defun range-test-owners ()
  ;; Concurrent DROP can already have retired the map entry.
  (let ((state (range-test-gate-state *range-test-gate*)))
    (sb-thread:with-mutex ((btree-relation-lock-state-mutex state) :timeout 1)
      (list (btree-relation-lock-state-reader-count state)
            (hash-table-count (btree-relation-lock-state-reader-owners state))
            (btree-relation-lock-state-writer-owner state)
            (btree-relation-lock-state-writer-depth state)
            (btree-relation-lock-state-waiting-writers state)))))

(defun range-test-layout (phase edge)
  "Check the actual dead heap slot and root height before releasing the reader."
  (let* ((gate *range-test-gate*)
         (node (btree-relation-lock-state-node (range-test-gate-state gate))))
    (flet ((tids (id)
             (btree-search node (encode-index-key (list 0 id) '(:int4 :int4)))))
      (ecase phase
        (:postings
         (assert (zerop (btree-read-meta node)))
         (let ((page (buf-read node (nth-value 1 (btree-read-meta node)))))
           (assert (= 2 (page-lp-count page)))
           (loop for slot from 1 to 2
                 do (assert (= 120 (with-live-page-item (page slot start size)
                                     (nth-value 1 (btree-leaf-item-shape page start size))))))))
        (:split
         (assert (plusp (btree-read-meta node)))
         (assert (= 1920 (length (tids edge)))))
        (:gap
         (assert (null (tids edge)))
         (assert (= 1 (length (tids 401)))))
        (:before
         (assert (zerop (btree-read-meta node)))
         (assert (= 1 (length (tids edge))))
         (destructuring-bind (tid) (tids 10)
           (setf (range-test-gate-dead-tid gate) tid)))
        (:vacuum
         (assert (range-test-gate-dead-tid gate))
         (assert (null (tids 10)))
         ;; DELETE and UPDATE after the snapshot must keep their old entries.
         (dolist (id '(270 280 281)) (assert (= 1 (length (tids id))))))
        (:after
         (assert (plusp (btree-read-meta node)))
         (assert (equal (list (range-test-gate-dead-tid gate)) (tids 11)))
         ;; These TIDs alone cannot fit in one 8 KiB page.
         (assert (= 1801 (length (tids edge))))))))
  :verified)

(defun range-test-finish ()
  (let ((gate *range-test-gate*))
    (unwind-protect
         (progn
           (assert (equal '(0 0 nil 0 0) (range-test-owners)))
           (format t "~&RANGE=~d ~d ~d ~d ~d~%"
                   (range-test-gate-opened gate) (range-test-gate-pulls gate)
                   (range-test-gate-private gate) (range-test-gate-refills gate)
                   (range-test-gate-restored gate)))
      (setf (symbol-function 'make-restarting-range-puller) (range-test-gate-puller gate)
            (symbol-function 'resume-select-index-range) (range-test-gate-resume gate)
            *range-test-gate* nil)))
  :verified)
