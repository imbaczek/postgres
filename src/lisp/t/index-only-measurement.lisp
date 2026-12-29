;;;; index-only-measurement.lisp -- Test one disposable server, outside timed SQL.

(in-package #:pg)

(defun index-only-test-vm-p (page block)
  (multiple-value-bind (number byte shift) (visibilitymap-location block)
    (assert (zerop number))
    (logbitp shift (aref page byte))))

(defun index-only-test-crash (point heap index)
  "Stop after staging a specific fork, before the page batch commits.
The first row of the fixture occupies block zero throughout these cuts."
  (assert (null *bitmap-test-functions*))
  (bitmap-test-hook
   'wal-buffer-write
   (lambda (original)
     (lambda (node block page &rest args)
       (multiple-value-prog1 (apply original node block page args)
         (let ((fork (or (first args) :main)))
           (when (if (eq point :after-cover-leaf)
                     (and (eql index node) (eq :main fork))
                     (and (eql heap node) (eq :visibility fork) (zerop block)
                          (eq (eq point :after-visibility-set) (index-only-test-vm-p page 0))))
             (assert *wal-page-batch*)
             (when (eq point :after-cover-leaf)
               (assert (some (lambda (item)
                               (let ((tuple (btree-return-tuple (car item))))
                                 (and tuple (search (sb-ext:string-to-octets "changed") tuple))))
                             (btree-page-entries page nil))))
             (wal-test-pause point)))))))
  t)

(defvar *index-only-test-proof* nil)
(defvar *index-only-test-lease* nil)

(defun index-only-test-arm ()
  "Stop the first successful leaf return with both the lease and VM pin held."
  (assert (null *bitmap-test-functions*))
  (bitmap-test-hook
   'index-only-current-row
   (lambda (original)
     (lambda (proof cursor layout block stats &optional destination)
       (let ((row (funcall original proof cursor layout block stats destination)))
         (when (and row (null *index-only-test-proof*))
           (assert (index-only-visibility-current-p proof))
           (setf *index-only-test-proof* proof
                 *index-only-test-lease* (index-only-visibility-lease proof))
           (let ((*wal-test-pause-at* "index-only-return"))
             (wal-test-pause :index-only-return))
           (check-for-interrupts))
         row))))
  t)

(defun index-only-test-inspect (block)
  "A concurrent DELETE may publish a new image while our statement
still holds a reference to the old one."
  (let* ((proof *index-only-test-proof*)
         (state (btree-read-lease-lock-state *index-only-test-lease*))
         (page (buf-page-handle-page (index-only-visibility-handle proof)))
         (node (index-only-visibility-heap-node proof)))
    (assert (snapshot-registration-active-p (index-only-visibility-registration proof)))
    (assert (btree-read-lease-active-p *index-only-test-lease*))
    (assert (index-only-test-vm-p page block))
    (format t "~&VM=~d~%" (logand 1 (visibilitymap-status node block)))
    (sb-thread:with-mutex ((btree-relation-lock-state-mutex state))
      (format t "~&WAITING=~d~%" (btree-relation-lock-state-waiting-writers state)))))

(defun index-only-test-check ()
  (unwind-protect
       (let ((proof *index-only-test-proof*))
         (assert (null (index-only-visibility-lease proof)))
         (let ((token (index-only-visibility-registration proof)))
           (assert (not (and (snapshot-registration-active-p token)
                             (eql (snapshot-registration-lifecycle-generation token)
                                  (index-only-visibility-generation proof))))))
         (assert (null (buf-page-handle-page (index-only-visibility-handle proof))))
         (assert (eq :released (btree-read-lease-status *index-only-test-lease*)))
         (format t "~&CLOSED~%"))
    (setf *index-only-test-proof* nil *index-only-test-lease* nil)
    (bitmap-test-reset)))

(defvar *index-only-test-merged* nil)

(defun index-only-test-watch-merge ()
  "Record a completed typed merge. A failed private build can retry
row by row and would otherwise give the same query results."
  (assert (null *bitmap-test-functions*))
  (setf *index-only-test-merged* nil)
  (bitmap-test-hook
   'load-index-build-runs
   (lambda (original)
     (lambda (node runs width count &optional tuple-p)
       (multiple-value-prog1 (funcall original node runs width count tuple-p)
         (when (and tuple-p (> (length runs) 1))
           (setf *index-only-test-merged* (list node count)))))))
  t)

(defun index-only-benchmark-inventory (heap index)
  "Count live VM bits and reachable leaves outside timed queries.
The total relation size also includes branch pages and the metapage."
  (labels ((leaves (level block)
             (if (zerop level)
                 1
                 (loop for child in (btree-insert-branch-entries index block)
                       sum (leaves (1- level) (cdr child))))))
    (call-with-btree-relation-read-lease
     index
     (lambda (lease)
       (declare (ignore lease))
       (let ((pages (buf-nblocks heap)))
         (multiple-value-bind (level root) (btree-read-meta index)
           (format t "~&PAGES=~d VISIBLE=~d LEAVES=~d HEIGHT=~d~%"
                   pages (visibilitymap-count heap pages) (leaves level root) level)))))))

(defvar *index-only-benchmark-stats* nil)

(defvar *index-only-benchmark-values* 0)

(defvar *index-only-benchmark-reductions* 0)

(defun index-only-benchmark-start (heap)
  "Count actual leaf returns during an uninstrumented SQL statement
outside the timed run. EXPLAIN uses its own counters."
  (setf *index-only-benchmark-stats* (make-index-only-stats)
        *index-only-benchmark-values* 0
        *index-only-benchmark-reductions* 0)
  (bitmap-test-hook
   'make-scalar-index-only-reduction
   (lambda (original)
     (lambda (scan qual relations descriptors)
       (let ((iterator (funcall original scan qual relations descriptors)))
         (when iterator (incf *index-only-benchmark-reductions*))
         iterator))))
  (bitmap-test-hook
   'btree-scan-current-values
   (lambda (original)
     (lambda (cursor layout &optional destination)
       (let ((row (funcall original cursor layout destination)))
         ;; Both benchmark projections consume only INCLUDE columns.
         ;; A surviving filter would require the original key as well.
         (assert (null (btree-return-layout-keys layout)))
         (when row (incf *index-only-benchmark-values*))
         row))))
  (bitmap-test-hook
   'index-only-current-row
   (lambda (original)
     (lambda (proof cursor layout block stats &optional destination)
       (assert (null stats))
       (funcall original proof cursor layout block *index-only-benchmark-stats* destination))))
  (bitmap-benchmark-pages heap))

(defun index-only-benchmark-finish ()
  (bitmap-benchmark-finish-pages)
  (dolist (expected '(index-only-current-row btree-scan-current-values make-scalar-index-only-reduction))
    (destructuring-bind (name . original) (pop *bitmap-test-functions*)
      (assert (eq name expected))
      (setf (symbol-function name) original)))
  (format t "~&DECODED=~d REDUCTIONS=~d~%" *index-only-benchmark-values* *index-only-benchmark-reductions*)
  (with-slots (heap-fetches returns vm-reads) *index-only-benchmark-stats*
    (format t "~&FETCHES=~d RETURNS=~d VM=~d~%" heap-fetches returns vm-reads))
  (setf *index-only-benchmark-stats* nil))
