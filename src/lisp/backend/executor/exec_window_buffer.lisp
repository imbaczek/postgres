;;;; Read buffered window frames and distributions on demand.

(in-package #:pg)

(defun make-window-frame-tail-test (rows-p whole-tail-p offset-tail)
  "Check simple frame ends from a fetched row without pulling through the whole peer group."
  (lambda (target-key target current-key current)
    (cond (offset-tail (< target (funcall offset-tail current-key)))
          (whole-tail-p t)
          ((<= target current) t)
          (rows-p nil)
          (t (window-key-equal-p target-key current-key)))))

(defun window-relative-lookback (functions)
  "Return the maximum history needed by fixed LAG and LEAD calls.
Skipping nulls can extend a backward search to the partition head.
Forward searches may read arbitrarily far ahead, but the next search
starts from the next output row. Nullness cache indexes stay absolute."
  (loop for function in functions
        for back = (fixed-window-lookback function)
        unless (and back (not (and (plusp back) (eq (getf function :null-treatment) :ignore))))
          return nil
        maximize (max 0 back)))

(defun window-can-seal-before-lookup-p (functions frame order)
  "Can the partition be read before evaluating the first window row?
A whole-tail aggregate demands every row before its first transition.
Only move the read ahead of lookups that cannot fail or have effects."
  (and (null (third frame))
       (or (eq (second frame) :unbounded-following)
           (and (null order) (eq (first frame) :range) (eq (second frame) :current)))
       (some #'window-aggregate-descriptor-p functions)
       (every (lambda (fn)
                (and (not (window-invalid-null-treatment-p fn))
                     (or (window-frame-function-p fn)
                         (and (member (getf fn :kind) '(:lead :lag :first-value :last-value))
                              (every (lambda (arg) (member (first arg) '(:col :const)))
                                     (getf fn :input))))))
              functions)))

(defun make-window-frame-partition-reader (source stage row-value-p sorted-index)
  "Keep random access for row lookups even when sealing a partition up front."
  (let ((lazy (and row-value-p
                   (not (window-can-seal-before-lookup-p
                         (getf stage :functions) (getf stage :frame) (getf stage :order))))))
    (make-window-partition-store-reader source (length (getf stage :partition))
                                        :indexed-p row-value-p :lazy-p lazy :sorted-index sorted-index
                                        :moving-functions (when (window-frame-head-moves-p (getf stage :frame))
                                                            (remove-if-not #'window-aggregate-descriptor-p (getf stage :functions))))))

(defun window-needs-peer-reader-p (store functions)
  "Relative lookups ignore the frame. Skip the peer scan when the sort
has already materialized all rows. Streaming sources retain lookahead
and its error timing."
  (or (not (query-replay-store-eof-p store))
      (some (lambda (function) (not (member (getf function :kind) '(:lead :lag)))) functions)))

(defun make-window-frame-output (store advance functions offset-p moving-head-p terminal-project)
  "Reuse the output and lookup readers only for stateless relative calls.
Every nonlocal lookup seeks explicitly. Rewind output when sliding the
sealed view. IGNORE NULLS caches, frame seekers and aggregate transitions
depend on the previous partition and require fresh readers."
  (when (and terminal-project offset-p)
    ;; Aggregate RANGE offset stages need only the keys. No output
    ;; slot is written. Both range seekers consume keys before the next pull.
    (return-from make-window-frame-output (make-window-partition-reader store)))
  (let ((mode (if terminal-project :lookup :output)))
    (if (and advance (not offset-p)
             (every (lambda (function)
                      (and (member (getf function :kind) '(:lead :lag))
                           (not (eq (getf function :null-treatment) :ignore))))
                    functions))
        (multiple-value-bind (reader seek)
            (make-window-partition-reader store :mode mode :bookmark-p t)
          (let ((start (funcall seek)))
            (values reader nil (lambda ()
                                 (when (funcall advance)
                                   (funcall seek start)
                                   t)))))
        (make-window-partition-reader store :mode mode :bookmark-p (and moving-head-p (not offset-p))))))

(defun make-window-range-seekers (store start end frame key-slot order moving-head-p)
  "Use independent cursors for moving RANGE bounds within one partition."
  (let ((direction (cdar order)))
    (values (when moving-head-p (make-window-range-bound-seeker store start key-slot direction t))
            (when (consp (second frame)) (make-window-range-bound-seeker store end key-slot direction nil)))))

(defun make-window-buffered-frame-iterator (source stage aggregates sorted-index terminal-project)
  "Evaluate a buffered frame, with ordinary window functions preceding aggregate transitions."
  (let* ((functions (getf stage :functions))
         (row-value-p (some #'window-row-value-function-p functions))
         (frame-functions (remove-if-not #'window-frame-function-p functions))
         (width (getf stage :width))
         (result-row (when (and terminal-project row-value-p) (make-array (length functions))))
         (key-slot (length (getf stage :partition)))
         (order (getf stage :order))
         (frame (getf stage :frame))
         (offset-p (and (or aggregates row-value-p) (eq (first frame) :range-offset)))
         (rows-p (eq (first frame) :rows))
         (moving-head-p (and (not result-row) (window-frame-head-moves-p frame)))
         (whole-tail-p (eq (second frame) :unbounded-following))
         (rank (when (some #'window-ranking-function-p frame-functions)
                 (make-window-transition)))
         (lookback (and row-value-p (not offset-p) (not (and aggregates moving-head-p))
                        (window-relative-lookback (remove-if #'window-frame-function-p functions))))
         (next-partition (make-window-frame-partition-reader source stage row-value-p sorted-index))
         (first-position (cons 0 nil))
         (advance nil) (initialized-p nil) (start nil) (end nil)
         (store nil) (output nil) (output-bookmark nil) (partition-key nil)
         (position 0) (peer-key nil) (peer-head nil)
         (head nil) (tail nil) (peer-end nil) (projectors nil) (close-projectors nil)
         (aggregate nil) (close-aggregate nil)
         (prior-head nil) (prior-tail nil) (cached-results nil) (cached-origins nil))
    (labels ((close-partition ()
               (let ((old-store store) (close-frame close-aggregate) (close-values close-projectors))
                 (setf advance nil store nil output nil output-bookmark nil head nil tail nil peer-end nil
                       projectors nil close-projectors nil aggregate nil close-aggregate nil
                       peer-key nil peer-head nil prior-head nil prior-tail nil
                       cached-results nil cached-origins nil)
                 (close-window-partition-resources old-store close-frame close-values)))
             (open-partition ()
               (let (slide)
                 (sb-sys:without-interrupts
                   (multiple-value-setq (store partition-key slide)
                     (sb-sys:allow-with-interrupts (funcall next-partition))))
                 (when store
                   (multiple-value-setq (output output-bookmark advance)
                     (make-window-frame-output store slide functions offset-p moving-head-p terminal-project))
                   (setf position 0
                         peer-end (when (and (or aggregates row-value-p) (not rows-p) (eq (second frame) :current) order
                                             (window-needs-peer-reader-p store functions))
                                    (make-window-peer-end-seeker store)))
                   (when offset-p
                     (multiple-value-setq (head tail)
                       (make-window-range-seekers store start end frame key-slot order moving-head-p)))
                   (multiple-value-setq (projectors close-projectors)
                     (make-window-row-projectors store functions order peer-end #'frame-head #'frame-tail
                                                 (make-window-frame-tail-test rows-p whole-tail-p
                                                                              (when tail #'frame-tail)) result-row))
                   (when aggregates
                     (multiple-value-setq (aggregate close-aggregate)
                       (make-window-frame-aggregator store aggregates moving-head-p)))
                   t)))
             (frame-head (key bookmark)
               (cond (head (funcall head (aref key key-slot)))
                     ((not moving-head-p) first-position)
                     (rows-p bookmark)
                     (t
                      (unless (and peer-key (window-key-equal-p key peer-key))
                        (setf peer-key key peer-head bookmark))
                      peer-head)))
             (frame-tail (key)
               (cond (tail (car (funcall tail (aref key key-slot))))
                     (whole-tail-p (window-partition-size store row-value-p))
                     (rows-p position)
                     (peer-end (funcall peer-end key))
                     (t (window-partition-size store row-value-p))))
             (aggregate-frame (start end)
               (unless (and (eql prior-head (car start)) (eql prior-tail end))
                 (multiple-value-setq (cached-results cached-origins) (funcall aggregate start end))
                 (setf prior-head (car start) prior-tail end))
               (values cached-results cached-origins))
             (project (item origins presence bookmark)
               (incf position)
               (dolist (projector projectors)
                 (funcall projector item origins presence (1- position) bookmark))
               (let ((key (car item)))
                 (multiple-value-bind (row-position row-rank dense)
                     (when rank (advance-window-transition rank nil (cdr item) partition-key key))
                   (multiple-value-bind (results aggregate-origins)
                       (if aggregate
                           (aggregate-frame (frame-head key bookmark) (frame-tail key))
                           (progn
                             (when (or head (and moving-head-p (not rows-p)))
                               (frame-head key bookmark))
                             (when (or tail peer-end) (frame-tail key))
                             (values nil nil)))
                     ;; Peer and prefix readers have consumed the current row.
                     (when lookback
                       (trim-indexed-replay-prefix store (- position lookback)))
                     (when (and result-row frame-functions)
                       (window-project-row result-row frame-functions results row-position row-rank dense))
                     (if terminal-project
                         (funcall terminal-project (or result-row results) (cdr item))
                         (values (window-project-row (cdr item) frame-functions results row-position row-rank dense)
                                 t (window-output-origins origins width frame-functions aggregate-origins)
                                 nil presence)))))))
      (make-sql-iterator
       (lambda ()
         (unless initialized-p
           (when offset-p
             (let ((type (expr-type (caar order))))
               (setf start (prepare-window-range-bound (third frame) type "starting")
                     end (prepare-window-range-bound (second frame) type "ending"))))
           (setf initialized-p t))
         (loop
           (unless (or output (open-partition)) (return (values nil nil)))
           (let ((bookmark (when output-bookmark (funcall output-bookmark))))
             (multiple-value-bind (item present origins toast presence) (sql-iterator-next output)
               (declare (ignore toast))
               (when present (return (project item origins presence bookmark)))))
           (if (and advance (funcall advance)) (setf position 0) (close-partition))))
       (lambda ()
         (unwind-protect (close-partition) (close-sql-iterator source)))))))

(defun make-window-distribution-iterator (source stage)
  "Read one spillable partition at a time for windows that require its row count."
  (let ((next-partition (make-window-partition-store-reader source (length (getf stage :partition))))
        (store nil) (output nil) (project nil))
    (labels ((close-partition ()
               (when store (close-query-replay-store store))
               (setf store nil output nil project nil))
             (open-partition ()
               (sb-sys:without-interrupts
                 (setf store (sb-sys:allow-with-interrupts (funcall next-partition))))
               (when store
                 (setf output (make-query-replay-reader store)
                       project (make-window-distribution-projector store (getf stage :functions)
                                                                   (getf stage :order)))
                 t)))
      (make-sql-iterator
       (lambda ()
         (loop
           (unless (or output (open-partition)) (return (values nil nil)))
           (multiple-value-bind (item present origins toast presence) (sql-iterator-next output)
             (declare (ignore toast))
             (when present
               (return (values (funcall project item origins presence) t origins nil presence))))
           (close-partition)))
       (lambda ()
         (unwind-protect (close-partition) (close-sql-iterator source)))))))
