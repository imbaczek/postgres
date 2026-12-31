;;;; Build ranking, distribution and value projectors for each output row.

(in-package #:pg)

(defun scan-window-nonnull-values (cache start direction remaining fetch eligible-p evaluate)
  "Cache each row's first nullness result, and re-evaluate a cached nonnull target."
  (loop for index = start then (+ index direction)
        for status = (if (and cache (<= 0 index (1- (query-match-map-count cache))))
                         (query-match-map-byte cache index) 0)
        do (cond ((and (not eligible-p) (= status 1)))
                 ((and (not eligible-p) (= status 2) (> remaining 1)) (decf remaining))
                 (t
                  (multiple-value-bind (row present origins toast presence) (funcall fetch index)
                    (declare (ignore toast))
                    (unless (and present (or (not eligible-p) (funcall eligible-p index row)))
                      (return (values +null+ nil nil)))
                    (case status
                      (0 (multiple-value-bind (value origin) (funcall evaluate row origins presence)
                           (when cache
                             (loop while (<= (query-match-map-count cache) index)
                                   do (query-match-map-append cache))
                             (query-match-map-mark cache index (if (eq value +null+) 1 2)))
                           (when (and (not (eq value +null+)) (zerop (decf remaining)))
                             (return (values value origin t index)))))
                      (2 (when (zerop (decf remaining))
                           (multiple-value-bind (value origin) (funcall evaluate row origins presence)
                             (return (values value origin t index)))))))))))

(defun bind-window-value-argument (expression)
  "Prepare a reader without evaluating defaults or offsets ahead of demand.
Keep the general evaluator for origin tracking and non-integer expressions."
  (when expression
    (let ((bound (bind-integer-aggregate-expression expression t)))
      (lambda (row origins presence)
        (let ((*query-row-origins* origins)
              (*query-row-presence* presence))
          (cond (*datum-origin-capture* (eval-expr-with-origin expression row origins))
                (bound (values (funcall bound row) nil))
                (t (values (eval-expr expression row) nil))))))))

(defun bind-forward-window-search (cache distance scan input)
  "Advance a fixed IGNORE NULLS search one output row at a time.
The preceding search classified every row through its target. Crossing
a NULL keeps that target (evaluate it again as in nodeWindowAgg.c).
Crossing a non-NULL requires just one more match. Once exhausted, no
later row can have enough matches. Retain only the absolute position,
so replay may discard rows and the nullness map can still spill."
  (let ((target 0))
    (lambda (index item origins presence)
      (when target
        (let ((start (cond ((zerop index) 1)
                           ((= 1 (query-match-map-byte cache index)) target)
                           (t (1+ target)))))
          (multiple-value-bind (value origin found position)
              (funcall scan cache start 1 (if (zerop index) distance 1)
                       input index item origins presence nil)
            (setf target position)
            (values value origin found)))))))

(defun make-window-row-value-binder (store frame-head frame-tail in-tail-p &optional result-row)
  "Share one indexed reader across the partition's value functions.
Bind each descriptor once and evaluate its arguments only on demand.
RESULT-ROW holds dense descriptor results for the synchronous receiver
without origin capture. Its input rows can therefore be read-only."
  (multiple-value-bind (reader bookmark)
      (make-window-partition-reader store :bookmark-p t :mode :lookup)
    (let ((position (cons 0 nil)))
      (labels ((target-row (target index item origins presence)
                 (cond ((minusp target) (values nil nil))
                       ((= target index) (values item t origins nil presence))
                       (t
                        (setf (car position) target)
                        (funcall bookmark position)
                        (sql-iterator-next reader))))
               (scan-values (cache start direction remaining input index item origins presence eligible-p)
                 (scan-window-nonnull-values
                  (unless (eq cache :uncached) cache) start direction remaining
                  (lambda (target) (target-row target index item origins presence))
                  eligible-p
                  (lambda (row row-origins row-presence)
                    (funcall input (cdr row) row-origins row-presence))))
               (relative-value (kind input offset default index item origins presence cache forward)
                 (let* ((row (cdr item))
                        (distance (if offset (funcall offset row origins presence) 1)))
                   (if (eq distance +null+)
                       +null+
                       (let* ((delta (if (eq kind :lead) distance (- distance)))
                              (target (+ index delta)))
                         (when (and cache (not (zerop delta)))
                           (let ((direction (signum delta)))
                             (multiple-value-bind (value origin found)
                                 (if forward (funcall forward index item origins presence)
                                     (scan-values cache (+ index direction) direction (abs delta)
                                                  input index item origins presence nil))
                               (return-from relative-value
                                 (cond (found (values value origin))
                                       (default (funcall default row origins presence))
                                       (t +null+))))))
                         (multiple-value-bind (other present other-origins toast other-presence)
                             (target-row target index item origins presence)
                           (declare (ignore toast))
                           (cond (present (funcall input (cdr other) other-origins other-presence))
                                 (default (funcall default row origins presence))
                                 (t +null+)))))))
               (frame-value (kind input offset index item origins presence current-bookmark cache)
                 (let* ((key (car item))
                        (nth (if offset (funcall offset (cdr item) origins presence) 1))
                        (from-end (eq kind :last-value)))
                   (when (eq nth +null+) (return-from frame-value +null+))
                   (unless (plusp nth)
                     (ereport "22016" "argument of nth_value must be greater than zero"))
                   (let ((start (if from-end (1- (funcall frame-tail key))
                                    (car (funcall frame-head key current-bookmark)))))
                     (flet ((in-frame-p (target other)
                              (if from-end
                                  (>= target (car (funcall frame-head key current-bookmark)))
                                  (funcall in-tail-p (car other) target key index))))
                       (if cache
                           (scan-values cache start (if from-end -1 1) nth input index item origins presence
                                        #'in-frame-p)
                           (let ((target (+ start (1- nth))))
                             (multiple-value-bind (other present other-origins toast other-presence)
                                 (target-row target index item origins presence)
                               (declare (ignore toast))
                               (if (and present (in-frame-p target other))
                                   (funcall input (cdr other) other-origins other-presence)
                                   +null+)))))))))
        (lambda (function cache ordinal)
          (let ((kind (getf function :kind))
                (slot (if result-row ordinal (getf function :slot))))
            (destructuring-bind (input &optional offset default)
                (mapcar #'bind-window-value-argument (getf function :input))
              (let* ((back (and (typep cache 'query-match-map) (fixed-window-lookback function)))
                     (forward (and back (minusp back)
                                   (bind-forward-window-search cache (- back) #'scan-values input))))
                (lambda (item origins presence index current-bookmark)
                  (multiple-value-bind (value origin)
                      (if (member kind '(:lead :lag))
                          (relative-value kind input offset default index item origins presence cache forward)
                          (frame-value kind input offset index item origins presence current-bookmark cache))
                    (setf (aref (or result-row (cdr item)) slot) value)
                    (when origins (setf (aref origins slot) origin))))))))))))

(defun window-invalid-null-treatment-p (function)
  (and (getf function :null-treatment) (not (window-row-value-function-p function))))

(defun reject-window-null-treatment (function)
  (ereport "0A000" "function ~a does not allow RESPECT/IGNORE NULLS"
           (aggregate-window-call-name (getf function :kind))))

(defun make-window-ntile-projector (function total)
  "Fill one NTILE slot, fixing its bucket count at the first non-NULL input."
  (let ((input (getf function :input))
        (slot (getf function :slot))
        (bucket 0) (rows-in-bucket 0) (bucket-size 0) (larger-buckets 0))
    (lambda (row)
      (setf (aref row slot)
            (block bucket-value
              (when (zerop bucket)
                (let ((count (eval-expr input row)))
                  (when (eq count +null+) (return-from bucket-value +null+))
                  (unless (plusp count)
                    (ereport "22014" "argument of ntile must be greater than zero"))
                  (multiple-value-bind (size remainder) (floor total count)
                    (setf bucket 1
                          larger-buckets (if (plusp size) remainder 0)
                          bucket-size (max 1 (if (plusp larger-buckets) (1+ size) size))))))
              (when (> (incf rows-in-bucket) bucket-size)
                (when (= bucket larger-buckets) (decf bucket-size))
                (incf bucket)
                (setf rows-in-bucket 1))
              bucket)))))

(defun make-window-peer-end-seeker (store)
  "Return the exclusive peer end row index for each successive output key."
  ;; An unsealed partition can retain mutable row values as it grows.
  ;; Compare only its private keys, without detaching the payload.
  (let ((reader (if (query-row-spool-sealed-p (query-replay-store-spool store))
                    (make-window-partition-reader store)
                    (make-query-replay-reader store :row-mode :read-only :values-only-p t)))
        (position 0) (key nil) (initialized-p nil))
    (labels ((advance ()
               (multiple-value-bind (row present) (sql-iterator-next reader)
                 (setf key (when present (car row))))))
      (lambda (current)
        (unless initialized-p
          (advance)
          (setf initialized-p t))
        (loop while (and key (window-key-equal-p current key))
              do (incf position) (advance))
        position))))

(defun make-window-distribution-projector (store functions order &optional seek-peer-end)
  "Fill the distribution slots on owned output rows from this sealed partition."
  (let* ((total (query-row-spool-count (query-replay-store-spool store)))
         (bucket-projectors (loop for f in functions when (eq (getf f :kind) :ntile)
                                  collect (make-window-ntile-projector f total)))
         (peer-functions (remove :ntile functions :key (lambda (f) (getf f :kind))))
         (seek-peers (or seek-peer-end
                         (when (and order (find :cume-dist peer-functions :key (lambda (f) (getf f :kind))))
                           (make-window-peer-end-seeker store))))
         (position 0) (peer-start 0) (peer-end total) (peer-key nil))
    (lambda (item origins presence)
      (incf position)
      (when (and peer-functions (not (and peer-key (window-key-equal-p peer-key (car item)))))
        (setf peer-key (car item) peer-start position)
        (when seek-peers (setf peer-end (funcall seek-peers peer-key))))
      (let ((row (cdr item)))
        (when bucket-projectors
          (let ((*query-row-origins* origins)
                (*query-row-presence* presence))
            (dolist (projector bucket-projectors) (funcall projector row))))
        (dolist (function peer-functions row)
          (setf (aref row (getf function :slot))
                (ecase (getf function :kind)
                  (:percent-rank
                   (if (= total 1) 0d0
                       (/ (float (1- peer-start) 1d0) (float (1- total) 1d0))))
                  (:cume-dist (/ (float peer-end 1d0) (float total 1d0))))))))))

(defun make-window-row-projectors (store functions order peer-end frame-head frame-tail in-tail-p &optional result-row)
  "Prepare the true window functions in descriptor evaluation order."
  (let* ((value-binder (when (some #'window-row-value-function-p functions)
                         (make-window-row-value-binder store frame-head frame-tail in-tail-p result-row)))
         (ignore-count (count :ignore functions :key (lambda (function) (getf function :null-treatment))))
         (cache-budget (when (plusp ignore-count)
                         (max 1 (floor (effective-query-work-memory-bytes) ignore-count))))
         (caches nil))
    (values
     (if (or value-binder (some #'window-invalid-null-treatment-p functions))
         (loop for function in functions for ordinal from 0
               when (window-invalid-null-treatment-p function)
                 collect (let ((descriptor function))
                           (lambda (item origins presence index bookmark)
                             (declare (ignore item origins presence index bookmark))
                             (reject-window-null-treatment descriptor)))
               when (window-row-value-function-p function)
                 collect (let ((cache (when (eq (getf function :null-treatment) :ignore)
                                        (let ((value (first (getf function :input))))
                                          (if (or (analyzed-expression-volatile-p value)
                                                  (some-local-plan-expression
                                                   (lambda (expr walk)
                                                     (declare (ignore walk))
                                                     (eq (first expr) :subplan))
                                                   value))
                                              :uncached
                                              (make-query-match-map cache-budget))))))
                           (when (typep cache 'query-match-map) (push cache caches))
                           (funcall value-binder function cache ordinal))
               when (and (window-distribution-function-p function)
                         (not (window-invalid-null-treatment-p function)))
                 collect (let ((descriptor function) (project nil))
                           (lambda (item origins presence index bookmark)
                             (declare (ignore index bookmark))
                             (unless project
                               (ensure-query-replay-row store nil)
                               (setf project (make-window-distribution-projector store (list descriptor)
                                                                                 order peer-end)))
                             (funcall project item origins presence))))
         (let ((distribution (remove-if-not #'window-distribution-function-p functions)))
           (when distribution
             (let ((project (make-window-distribution-projector store distribution order peer-end)))
               (list (lambda (item origins presence index bookmark)
                       (declare (ignore index bookmark))
                       (funcall project item origins presence)))))))
     (when caches
       (lambda ()
         (dolist (cache caches)
           (let ((path (query-match-map-pathname cache)))
             (close-query-match-map cache)
             (when path (delete-query-temp-file path)))))))))
