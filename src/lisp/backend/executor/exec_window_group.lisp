;;;; Prepare sorted input and stream partition and peer groups.

(in-package #:pg)

(defun make-window-incremental-sort (input order prefix)
  "Sort one equal prefix at a time, retaining one lookahead from the next group.
An earlier window stage owns private rows. Keep their full decorated keys
so the ordinary compact window sort and peer comparisons can use them."
  (let (pending origins presence exhausted reader)
    (labels ((advance ()
               (multiple-value-bind (row present row-origins toast row-presence) (sql-iterator-next input)
                 (declare (ignore toast))
                 (setf pending row origins row-origins presence row-presence exhausted (not present))))
             (same-group-p (key)
               (and pending (window-key-prefix-equal-p key (car pending) prefix)))
             (next-group ()
               (let* ((first pending) (key (car first)) (first-origins origins)
                                      (first-presence (copy-query-datum presence)))
                 (advance)
                 (unless (same-group-p key)
                   (return-from next-group (values first t first-origins nil first-presence)))
                 (setf reader
                       (make-select-sort-iterator
                        (make-sql-iterator
                         (lambda ()
                           (cond (first (values (shiftf first nil) t first-origins nil first-presence))
                                 ((same-group-p key)
                                  (multiple-value-prog1
                                      (values pending t origins nil (copy-query-datum presence))
                                    (advance))))))
                        order :window-p t))
                 (values nil nil)))
             (pull ()
               (loop
                 (when reader
                   (multiple-value-bind (row present row-origins toast row-presence) (sql-iterator-next reader)
                     (when present (return (values row t row-origins toast row-presence))))
                   (close-sql-iterator (shiftf reader nil)))
                 (unless (or pending exhausted) (advance))
                 (unless pending (return (values nil nil)))
                 (multiple-value-bind (row present row-origins toast row-presence) (next-group)
                   (when present (return (values row t row-origins toast row-presence)))))))
      (make-sql-iterator #'pull
                         (lambda ()
                           (unwind-protect (close-sql-iterator reader)
                             (close-sql-iterator input)))))))

(defun make-window-stage-source (input stage &optional resident-run-consumer sorted-index borrow-p scalar-range-p)
  "Decorate input rows with private output slots before sorting the stage."
  (let* ((order (window-stage-order stage))
         (keys (mapcar #'car order))
         (private-p (getf stage :private-input-p))
         ;; A terminal RANGE reader only borrows its key until the next pull.
         (scalar-key (and scalar-range-p sorted-index private-p (null (getf stage :partition))
                          (window-stage-needs-sort-p stage t) (null (getf stage :presorted-prefix))
                          (= (length keys) 1) (eq (caar keys) :col)
                          (member (expr-type (car keys)) '(:int2 :int4 :int8))
                          (car keys)))
         (width (getf stage :width))
         (projection (getf stage :input-projection))
         ;; Most stages sort by one or two precomputed column slots.
         (slot1 (and keys (eq (caar keys) :col) (1- (second (car keys)))))
         (slot2 (and (cdr keys) (eq (caadr keys) :col) (1- (second (cadr keys)))))
         (decorated (make-mapping-sql-iterator
                     input
                     (lambda (row)
                       (let ((origins *query-row-origins*))
                         (cond (projection
                                (multiple-value-setq (row origins)
                                  (window-input-with-origins row projection origins width)))
                               ((not private-p)
                                (setf origins (window-pad-origins origins width))))
                         (let ((padded (if private-p row
                                           (replace (make-array width :initial-element +null+) row))))
                           (values (cons (cond (scalar-key (eval-expr scalar-key row))
                                               ((and slot1 (null (cdr keys))) (vector (aref row slot1)))
                                               ((and slot1 slot2 (null (cddr keys))) (vector (aref row slot1) (aref row slot2)))
                                               (keys (map 'vector (lambda (key) (eval-expr key row)) keys))
                                               (t #())) padded) t origins)))))))
    (if (and keys (window-stage-needs-sort-p stage t))
        (let ((sort-order (loop for entry in order for position from 1
                                collect (cons (list :sort-output position) (cdr entry))))
              (prefix (getf stage :presorted-prefix)))
          ;; Input spills must outlive each group's temporary file owner.
          ;; Resident indexes cover a whole stage. Group readers only stream.
          (if (and prefix *query-temp-cleanup-owner*)
              (make-window-incremental-sort decorated sort-order prefix)
              (make-select-sort-iterator
               decorated sort-order
               :indexed-window-p (not (null sorted-index))
               :resident-run-consumer (or resident-run-consumer
                                          (when sorted-index
                                            (lambda (run) (setf (car sorted-index) run))))
               :window-p (if borrow-p :borrow t))))
        decorated)))

(defun make-window-group-reader (store)
  "Seal a peer or partition buffer and consume it exactly once.
The ordinary replay reader copies resident rows for independent scans.
Here the sole reader takes the private rows so projection can fill their
aggregate slots. Keep the general reader for spill and origin decoding."
  (let ((spool (query-replay-store-spool store)))
    (query-row-spool-seal spool)
    (setf (query-replay-store-eof-p store) t)
    (unless (and (null (query-replay-store-readers store))
                 (null (query-row-spool-pathname spool))
                 (replay-presence-pair-p store))
      (return-from make-window-group-reader (make-query-replay-reader store)))
    (let ((rows (query-replay-store-memory-rows store))
          (index 0))
      (when (query-replay-store-closed-p store)
        (error "Cannot consume a closed window group"))
      (close-query-replay-store store)
      (make-sql-iterator
       (lambda ()
         (when (< index (length rows))
           (let ((item (shiftf (aref rows index) nil)))
             (incf index)
             (values (car item) t nil nil (cdr item)))))
       (lambda () (setf rows nil))))))

(defun take-window-sort-row (item)
  "Consume a decorated row once the group transition has passed it.
The padded vector is private, but mutable slots and presence can still
belong to the stage input and must be detached for the consumer."
  (let ((row (cdr (query-sort-item-row item))))
    (values (if (scalar-replay-row-p row) row (copy-query-datum row))
            t nil nil (copy-query-datum (query-sort-item-with-metadata-presence item)))))

(defun window-singleton-row (row presence)
  "Keep a private scalar row until lookahead finds another peer.
Charge the same compact entry as a replay store, including the index
allowance. Presence can change on the next pull."
  (when (and (not *datum-origin-capture*) (scalar-replay-row-p row))
    (let ((item (cons row presence)))
      (when (<= (+ +replay-index-entry-bytes+ (compact-query-row-charge item nil))
                (effective-query-work-memory-bytes))
        (setf (cdr item) (copy-query-datum presence))
        item))))

(defun make-window-group-source (input stage invalid-null-treatment consume-run)
  "Delay unsupported NULL treatment errors until the stage produces a row."
  (let ((source (make-window-stage-source input stage consume-run)))
    (if invalid-null-treatment
        (make-mapping-sql-iterator
         source (lambda (item)
                  (declare (ignore item))
                  (reject-window-null-treatment invalid-null-treatment)))
        source)))

(defun window-resident-singleton-p (items key prefix)
  "At group start the resident cursor still points at the current item.
Only its immediate successor can extend the group. A whole partition
compares the partition prefix, including the empty prefix."
  (let ((next (second items)))
    (or (null next)
        (not (window-key-prefix-equal-p key (car (query-sort-item-row next))
                                        (or prefix (length key)))))))

(defun window-group-needs-peers-p (restart-frame rankings)
  "ROW_NUMBER needs only position. The group reader already identifies
RANGE peers unless a frame restart or ranking also needs the peer key."
  (or (eq restart-frame :range)
      (some (lambda (f) (member (getf f :kind) '(:rank :dense-rank))) rankings)))

(defun close-window-group-transition (transition)
  (close-aggregate-transition-states (window-transition-states transition))
  (setf (window-transition-states transition) nil
        (window-transition-scalar-results transition) nil
        (window-transition-partition-key transition) nil
        (window-transition-peer-key transition) nil
        (window-transition-origins transition) nil
        (window-transition-read-inputs transition) nil))

(defun make-window-group-iterator (input stage functions aggregates invalid-null-treatment &optional terminal-project)
  ;; ROWS prefixes can be returned immediately. RANGE peers and whole
  ;; partitions must be accumulated before their rows can share a result;
  ;; PENDING holds the first row of the next group across iterator calls.
  (let* ((partition (getf stage :partition))
         (resident nil) (remaining 0)
         (rankings (remove-if #'window-aggregate-descriptor-p functions))
         (whole-p (and aggregates (eq (second (getf stage :frame)) :unbounded-following)))
         (prefix (when whole-p (length partition)))
         (buffered-p (or whole-p (and aggregates (eq (first (getf stage :frame)) :range))))
         (restart-frame (when (and aggregates (eq (third (getf stage :frame)) :current))
                          (first (getf stage :frame))))
         (track-peers (window-group-needs-peers-p restart-frame rankings))
         (transition (make-window-transition)) (results-origins nil) (pending nil)
         (single nil) (buffer nil) (reader nil) (results nil)
         (source (make-window-group-source
                  input stage invalid-null-treatment
                  (when (and buffered-p (not terminal-project) (not *datum-origin-capture*))
                    (lambda (run)
                      (if (compact-sort-index-p run)
                          (when (compact-window-singletons-p run prefix)
                            (setf buffered-p nil))
                          (setf resident run)))))))
    (setf (window-transition-read-inputs transition) (bind-window-aggregate-inputs aggregates))
    (bind-scalar-window-group transition aggregates)
    (labels
        ((close-buffer ()
           (when reader (close-sql-iterator reader) (setf reader nil))
           (when buffer (close-query-replay-store buffer) (setf buffer nil))
           (when (and results (window-transition-scalar-results transition))
             (fill results nil))
           (setf results nil results-origins nil single nil))
         (take-item ()
           (if pending
               (let ((saved (prog1 pending (setf pending nil))))
                 (values (first saved) t (second saved) nil (third saved)))
               (sql-iterator-next source)))
         (row-partition (item) (if partition (subseq (car item) 0 (length partition)) #()))
         (row-peer (item)
           (when track-peers
             (if partition (subseq (car item) (length partition)) (car item))))
         (advance (item origins presence &optional same-group-p)
           (let ((*query-row-origins* origins)
                 (*query-row-presence* presence))
             ;; Only the first row can reset a buffered group. Without
             ;; ranking functions later rows need just the aggregate step.
             (if (and same-group-p (null rankings))
                 (step-window-aggregates transition aggregates (cdr item))
                 (advance-window-transition transition aggregates (cdr item)
                                            (row-partition item) (row-peer item) restart-frame))))
         (advance-group-row (item origins presence same-group-p)
           (multiple-value-bind (position rank dense) (advance item origins presence same-group-p)
             ;; Retain only the padded row, with ranks already in place.
             (let ((row (cdr item)))
               (when rankings (window-project-row row rankings nil position rank dense))
               (cond
                 ((or resident terminal-project) (incf remaining))
                 ((and (not same-group-p) (setf single (window-singleton-row row presence))))
                 (t
                  (unless buffer
                    (setf buffer (make-query-replay-store nil (effective-query-work-memory-bytes) nil t))
                    (when single
                      (append-query-replay-row buffer (car single) nil (cdr single) t)
                      (setf single nil)))
                  (append-query-replay-row buffer row origins presence (scalar-replay-row-p row)))))))
         (next-output ()
           ;; The sort cursor can be one item ahead in PENDING. Consume exactly
           ;; the rows advanced for this group, leaving that item for the next.
           (cond (single (let ((item (shiftf single nil))) (values (car item) t nil nil (cdr item))))
                 (reader (sql-iterator-next reader))
                 ((plusp remaining) (decf remaining) (take-window-sort-row (pop resident))))))
      (make-sql-iterator
       (lambda ()
         (loop
           (when results
             (when (and terminal-project (plusp remaining))
               (decf remaining)
               (return (funcall terminal-project results nil)))
             (multiple-value-bind (row present origins toast presence) (next-output)
               (declare (ignore toast))
               (when present (return (values (window-project-row row aggregates results nil nil nil) t
                                             (window-output-origins origins (getf stage :width) functions results-origins)
                                             nil presence))))
             (close-buffer))
           (multiple-value-bind (first present origins toast presence) (take-item)
             (declare (ignore toast))
             (unless present (return (values nil nil)))
             (when (or (not buffered-p)
                       (and resident (window-resident-singleton-p resident (car first) prefix)))
               (multiple-value-bind (position rank dense) (advance first origins presence)
                 (multiple-value-bind (row ok metadata saved mask)
                     (if resident (take-window-sort-row (pop resident)) (values (cdr first) t nil nil presence))
                   (declare (ignore ok metadata saved))
                   (return (values (window-project-row row functions (window-group-results transition aggregates)
                                                       position rank dense) t
                                   (window-output-origins origins (getf stage :width) functions (window-transition-origins transition))
                                   nil mask)))))
             (let* ((group-key (car first))
                    (key-count (or prefix (length group-key))))
               (advance-group-row first origins presence nil)
               (loop
                 (multiple-value-bind (item present item-origins toast item-presence) (sql-iterator-next source)
                   (declare (ignore toast))
                   (unless present (return))
                   (unless (window-key-prefix-equal-p group-key (car item) key-count)
                     (setf pending (list item item-origins item-presence))
                     (return))
                   (advance-group-row item item-origins item-presence t))))
             (when buffer (setf reader (make-window-group-reader buffer)))
             (setf results (window-group-results transition aggregates)
                   results-origins (let ((origins (window-transition-origins transition)))
                                     (and origins (copy-seq origins)))))))
       (lambda ()
         (close-buffer)
         (close-window-group-transition transition)
         (close-sql-iterator source)
         (setf resident nil pending nil))))))
