;;;; Out-of-band measurement on one disposable server, outside timed SQL.

(in-package #:pg)

(defun inspect-brin-range (node opclass width range)
  "Read the actual slot after a publication race, independently of
whether the planner chose this index. The test owns a stable relation."
  (let ((index (make-pg-index :relfilenode node :opclass opclass :pages-per-range width)))
    (call-with-btree-relation-read-lock
     node
     (lambda ()
       (let ((summary (brin-read-summary index range)))
         (if summary
             (format t "~&BOUNDS=~d,~d,~a,~a~%"
                     (brin-summary-minimum summary) (brin-summary-maximum summary)
                     (brin-summary-has-nulls-p summary) (brin-summary-building-p summary))
             (format t "~&UNSUMMARIZED~%")))))))

(defun gin-posting-payload-bytes (node)
  "Count live physical posting slots, including inline lists. Page
headers, token bytes and branch separators belong only to index size."
  (call-with-btree-relation-read-lock
   node
   (lambda ()
     (let ((count 0))
       (loop for block from 1 below (buf-nblocks node)
             do (with-buf-read-page (page node block)
                  (case (gin-page-kind page)
                    (#.+gin-posting-leaf+ (incf count (gin-posting-count page)))
                    (#.+gin-entry-leaf+
                     (loop for i from 1 to (page-lp-count page)
                           for n = (aref page (gin-item page i))
                           unless (= n +gin-tree-tag+) do (incf count n))))))
       (* count +gin-tid-width+)))))

(defvar *candidate-puller-factory* nil)
(defvar *candidate-page-count* 0)
(defvar *candidate-row-count* 0)

(defun begin-candidate-measurement ()
  "Observe the stream for one EXPLAIN ANALYZE. There is only one foreground
query in this fixture. The timed workload always uses the original factory."
  (when *candidate-puller-factory* (error "measurement already active"))
  (setf *candidate-page-count* 0
        *candidate-row-count* 0
        *candidate-puller-factory* (symbol-function 'make-lossy-index-puller)
        (symbol-function 'make-lossy-index-puller)
        (lambda (path &optional heap-blocks)
          (multiple-value-bind (next close) (funcall *candidate-puller-factory* path heap-blocks)
            (let ((last nil))
              (values (lambda ()
                        (multiple-value-bind (item end) (funcall next)
                          (when item
                            (cond (end (incf *candidate-page-count* (- end item)))
                                  (t
                                   (incf *candidate-row-count*)
                                   (unless (eql last (packed-tid-block item))
                                     (incf *candidate-page-count*)
                                     (setf last (packed-tid-block item))))))
                          (values item end)))
                      close)))))
  t)

(defun end-candidate-measurement ()
  (unless *candidate-puller-factory* (error "no active measurement"))
  (setf (symbol-function 'make-lossy-index-puller) *candidate-puller-factory*
        *candidate-puller-factory* nil)
  (format t "~&CANDIDATES=~d:~d~%" *candidate-row-count* *candidate-page-count*))

(defvar *trigram-measurement-functions* nil)
(defvar *trigram-posting-seeks* 0)
(defvar *trigram-recheck-count* 0)
(defvar *trigram-recheck-cpu* 0)

(defun begin-trigram-measurement ()
  "Count posting seeks and time scalar calls in a separate diagnostic
execution. The timed trials use the original functions. Process CPU
includes the timer overhead and any concurrent server work."
  (when *trigram-measurement-functions* (error "trigram measurement already active"))
  (setf *trigram-posting-seeks* 0 *trigram-recheck-count* 0 *trigram-recheck-cpu* 0)
  (flet ((wrap (name factory)
           (let ((original (symbol-function name)))
             (push (cons name original) *trigram-measurement-functions*)
             (setf (symbol-function name) (funcall factory original))))
         (measure (start)
           (incf *trigram-recheck-cpu* (- (get-internal-run-time) start))
           (incf *trigram-recheck-count*)))
    (wrap 'gin-posting-seek
          (lambda (original)
            (lambda (node cursor target)
              (incf *trigram-posting-seeks*)
              (funcall original node cursor target))))
    (wrap 'sql-similarity-op
          (lambda (original)
            (lambda (left right &optional right-set)
              (let ((start (get-internal-run-time)))
                (prog1 (funcall original left right right-set) (measure start))))))
    (wrap 'sql-like-operator
          (lambda (original)
            (lambda (operator value pattern &optional literal)
              (let ((start (get-internal-run-time)))
                (prog1 (funcall original operator value pattern literal) (measure start)))))))
  t)

(defun end-trigram-measurement ()
  (unless *trigram-measurement-functions* (error "no active trigram measurement"))
  (loop while *trigram-measurement-functions*
        for (name . original) = (pop *trigram-measurement-functions*)
        do (setf (symbol-function name) original))
  (format t "~&TRIGRAM=~d:~d:~d~%" *trigram-posting-seeks* *trigram-recheck-count*
          (round (* *trigram-recheck-cpu* 1000000000) internal-time-units-per-second)))
