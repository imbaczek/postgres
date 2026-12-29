;;;; Observe a single disposable test server outside timed queries.

(in-package #:pg)

(defvar *bitmap-test-functions* nil)
(defvar *bitmap-test-maps* nil)
(defvar *bitmap-test-scans* nil)
(defvar *bitmap-test-cursors* nil)

(defvar *bitmap-test-leases* nil)
(defvar *bitmap-test-all-pages* nil)
(defvar *bitmap-test-gin-opens* 0)
(defvar *bitmap-test-fallback* nil)

(defun bitmap-test-hook (name factory)
  (let ((original (symbol-function name)))
    (push (cons name original) *bitmap-test-functions*)
    (setf (symbol-function name) (funcall factory original))))

(defun bitmap-test-reset ()
  (loop while *bitmap-test-functions*
        for (name . original) = (pop *bitmap-test-functions*)
        do (setf (symbol-function name) original))
  (setf *bitmap-test-maps* nil *bitmap-test-scans* nil *bitmap-test-cursors* nil
        *bitmap-test-leases* nil *bitmap-test-all-pages* nil *bitmap-test-gin-opens* 0
        *bitmap-test-fallback* nil))

(defun bitmap-test-arm (&optional stop budget)
  "Observe one foreground query. Pause after a candidate or after
pinning a heap page. The memory override takes effect after planning."
  (assert (null *bitmap-test-functions*))
  (labels ((pause (point)
             (when (eq stop point)
               (setf stop nil)
               (let ((*wal-test-pause-at* (string-downcase (symbol-name point))))
                 (wal-test-pause point))
               (check-for-interrupts)))
           (capture (original)
             (lambda (&rest args)
               (let ((result (apply original args)))
                 (push result *bitmap-test-cursors*)
                 result)))
           (release (original)
             (lambda (cursor)
               (prog1 (funcall original cursor)
                 (assert (member cursor *bitmap-test-cursors*))
                 (setf *bitmap-test-cursors* (delete cursor *bitmap-test-cursors*)))))
           (candidate (original)
             (lambda (&rest args)
               (prog1 (apply original args) (pause :bitmap-candidate)))))
    (bitmap-test-hook 'acquire-btree-read-lease
                      (lambda (original)
                        (lambda (lease)
                          (multiple-value-prog1 (funcall original lease)
                            (push lease *bitmap-test-leases*)))))
    (bitmap-test-hook 'gin-heap-fallback-required-p
                      (lambda (original)
                        (lambda (path)
                          (let ((fallback (funcall original path)))
                            (when fallback (setf *bitmap-test-fallback* t))
                            fallback))))
    (bitmap-test-hook 'tbm-create
                      (lambda (original)
                        (lambda (&rest args)
                          (let ((map (apply original args)))
                            (push map *bitmap-test-maps*)
                            map))))
    (bitmap-test-hook 'open-bitmap-heap
                      (lambda (original)
                        (lambda (table path snapshot environment bytes &rest args)
                          (let ((scan (apply original table path snapshot environment (or budget bytes) args)))
                            (when (tbm-all-pages-p (bitmap-heap-map scan))
                              (setf *bitmap-test-all-pages* t))
                            (push scan *bitmap-test-scans*)
                            scan))))
    (bitmap-test-hook 'bitmap-heap-next-page
                      (lambda (original)
                        (lambda (scan)
                          (let ((page (funcall original scan)))
                            (when page (pause :bitmap-page))
                            page))))
    (dolist (name '(tbm-add-tid tbm-add-page)) (bitmap-test-hook name #'candidate))
    (bitmap-test-hook 'brin-open-scan #'capture)
    (bitmap-test-hook 'gin-open-scan
                      (lambda (original)
                        (let ((open (capture original)))
                          (lambda (&rest args)
                            (incf *bitmap-test-gin-opens*)
                            (apply open args)))))
    (dolist (name '(gin-close-scan brin-close-scan)) (bitmap-test-hook name #'release)))
  t)

(defun bitmap-test-check (&optional standalone)
  "Verify the closed objects, including on cancellation and early close."
  (unwind-protect
       (progn
         (assert (if standalone (null *bitmap-test-maps*) *bitmap-test-maps*))
         (dolist (lease *bitmap-test-leases*)
           (assert (eq :released (btree-read-lease-status lease)))
           (let ((state (btree-read-lease-lock-state lease)))
             (sb-thread:with-mutex ((btree-relation-lock-state-mutex state))
               (assert (zerop (btree-relation-lock-state-reader-count state)))
               (assert (zerop (hash-table-count (btree-relation-lock-state-reader-owners state)))))))
         (assert (null *bitmap-test-cursors*))
         (dolist (map *bitmap-test-maps*)
           (assert (not (or (tid-bitmap-owner map) (tid-bitmap-pages map) (tid-bitmap-singles map)
                            (tid-bitmap-slots map) (tid-bitmap-entries map)))))
         (dolist (scan *bitmap-test-scans*)
           (assert (null (buf-page-handle-page (bitmap-heap-handle scan)))))
         (format t "~&CLOSED=~d/~d ALL=~a FALLBACK=~a GIN=~d LEASES=~d~%"
                 (length *bitmap-test-maps*) (length *bitmap-test-scans*) *bitmap-test-all-pages*
                 *bitmap-test-fallback* *bitmap-test-gin-opens* (length *bitmap-test-leases*)))
    (bitmap-test-reset)))

(defun bitmap-benchmark-choice (kind)
  "Apply the range benchmark's cost penalty only to the fixture table.
The benchmark verifies the resulting physical node before timing it."
  (bitmap-test-reset)
  ;; A benchmark changes the cost function between identical SQL strings.
  ;; Change the planner identity too, so no earlier simple-query plan
  ;; can survive a forced change of scan method.
  (bitmap-test-hook 'plan-prepared-select
                    (lambda (original)
                      (lambda (&rest args) (apply original args))))
  (when kind
    (bitmap-test-hook
     'select-scan-filter-cost
     (lambda (original)
       (lambda (table path conjuncts)
         (multiple-value-bind (total rows startup) (funcall original table path conjuncts)
           (when (and (string= (pg-class-name table) "events")
                      (not (eq kind (select-scan-path-kind path))))
             (incf total 1.0d20))
           (values total rows startup))))))
  t)

(defvar *bitmap-benchmark-blocks* nil)

(defun bitmap-benchmark-pages (node)
  "Count distinct heap blocks for a single-index scan outside timed SQL.
The index reader can revisit blocks when the key order is uncorrelated."
  (setf *bitmap-benchmark-blocks* (make-hash-table))
  (bitmap-test-hook
   'buf-acquire-read-page
   (lambda (original)
     (lambda (handle relation block &optional (fork :main) scratch)
       (when (and (eql node relation) (eq fork :main))
         (setf (gethash block *bitmap-benchmark-blocks*) t))
       (funcall original handle relation block fork scratch))))
  t)

(defun bitmap-benchmark-finish-pages ()
  (destructuring-bind (name . original) (pop *bitmap-test-functions*)
    (assert (eq name 'buf-acquire-read-page))
    (setf (symbol-function name) original))
  (format t "~&DISTINCT=~d~%" (hash-table-count *bitmap-benchmark-blocks*))
  (setf *bitmap-benchmark-blocks* nil))

(defvar *bitmap-benchmark-observed* nil)

(defun bitmap-benchmark-check-plan ()
  "Observe the plain COUNT(*) path separately from EXPLAIN. Check that
the index and bitmap counts actually use the scalar recheck."
  (setf *bitmap-benchmark-observed* nil)
  (bitmap-test-hook
   'make-scalar-heap-reduction
   (lambda (original)
     (lambda (child relations &optional descriptors)
       (let ((iterator (funcall original child relations descriptors)))
         (when (and (null descriptors) (eq (first child) :filter))
           (let ((kind (first (third child))))
             (when (member kind '(:bitmap-heap-scan :index-scan)) (assert iterator))
             (setf *bitmap-benchmark-observed* kind)))
         iterator))))
  t)

(defun bitmap-benchmark-check-finished (expected)
  (destructuring-bind (name . original) (pop *bitmap-test-functions*)
    (assert (eq name 'make-scalar-heap-reduction))
    (setf (symbol-function name) original))
  (assert (eq expected *bitmap-benchmark-observed*))
  t)
