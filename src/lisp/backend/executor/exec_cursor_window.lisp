;;;; Select and drive terminal, streaming and history window iterators.
(in-package #:pg)

(defun terminal-window-result-indices (node &optional sorted-p)
  "Map bare targets to results. Negative indices identify one-based scan
columns copied into a final sort before the RANGE reader advances.
Without ORDER BY all rows are peers in RANGE mode. ROWS prefixes still
depend on the current position. Only a terminal receiver can discard
the original rows and their presence metadata."
  (when (and (eq (first node) :project) (eq (first (third node)) :window)
             (not (fourth node)) (not *query-sort-project*)
             (not *query-plan-instrumentation-p*) (not *datum-origin-capture*))
    (let* ((stage (second (third node)))
           (functions (getf stage :functions))
           (width (when (and sorted-p functions)
                    (reduce #'min functions :key (lambda (fn) (getf fn :slot)))))
           (frame (getf stage :frame))
           (mode (cond ((and (not sorted-p) (getf stage :order) (equal frame '(:range :current))
                             (every #'window-aggregate-descriptor-p functions))
                        :peer-aggregate)
                       ((eq (first frame) :range-offset)
                        (when (every #'window-aggregate-descriptor-p functions) :range))
                       ((and (getf stage :order)
                             (every (lambda (fn) (member (getf fn :kind) '(:lead :lag))) functions)
                             ;; Preserve bounded history for fixed backward offsets.
                             (some (lambda (fn) (not (plusp (or (fixed-window-lookback fn) 0)))) functions))
                        :relative)
                       ;; The result vector has no moving-head bookmark.
                       ((and sorted-p (getf stage :order) (equal frame '(:range :current))
                             (some #'window-row-value-function-p functions)
                             (notany #'window-distribution-function-p functions)
                             (some (lambda (fn) (not (member (getf fn :kind) '(:lead :lag)))) functions))
                        :range-prefix))))
      (when (and (or mode
                     (and (null (getf stage :partition)) (null (getf stage :order))
                          (null (third frame))
                          (or (eq (second frame) :unbounded-following)
                              (and (eq (first frame) :range) (eq (second frame) :current)))))
                 (notany #'window-invalid-null-treatment-p functions))
        (values (loop for target in (second node)
                      for expr = (getf target :expr)
                      for index = (and (eq (first expr) :col)
                                       (position (1- (second expr)) functions
                                                 :key (lambda (descriptor) (getf descriptor :slot))))
                      for source = (and width (eq mode :range) (not index)
                                        (eq (first expr) :col) (<= 1 (second expr) width)
                                        (member (expr-type expr) '(:int2 :int4 :int8))
                                        (window-input-expression expr))
                      if index collect index
                        else if (eq (first source) :col) collect (- (second source))
                               else return nil) mode width)))))

(defun reduce-terminal-window (input aggregates indices)
  "Return the common target values and the number of rows sharing them.
Without partition or order keys, transition arguments consume the input
directly. The ordinary group iterator also needs padded rows for replay."
  (let ((transition (make-window-transition :read-inputs (bind-window-aggregate-inputs aggregates)))
        (count 0))
    (unwind-protect
         (progn
           (map-sql-iterator
            input (lambda (row)
                    (when (zerop count)
                      (setf (window-transition-states transition)
                            (make-aggregate-transition-states aggregates)))
                    (step-window-aggregates transition aggregates row)
                    (incf count)))
           (values (when (plusp count)
                     (let ((results (aggregate-transition-results (window-transition-states transition) aggregates nil)))
                       (map 'vector (lambda (index) (aref results index)) indices)))
                   count))
      (close-aggregate-transition-states (window-transition-states transition)))))

(defun make-buffered-window-stage (input stage aggregates &optional terminal-project)
  "Route resident sorts to partition readers unless datum origins need replay."
  (let* ((index (unless *datum-origin-capture* (cons nil 0)))
         (source (make-window-stage-source input stage nil index nil
                                           (and terminal-project aggregates
                                                (eq (first (getf stage :frame)) :range-offset)))))
    (make-window-buffered-frame-iterator source stage aggregates index terminal-project)))

(defun terminal-window-input (input stage &optional final-order)
  "Keep owned scan rows when a terminal window can discard its extra slots.
Under a final sort the stage decorator may also compute keys,
provided it evaluates each exactly once in analysis order. Arguments and
the final sort may reuse plain columns but never recompute a key."
  (labels ((fallback () (return-from terminal-window-input (values input stage final-order)))
           (column-p (key) (eq (first key) :col))
           (restore (expr)
             (cond ((atom expr) expr)
                   ((column-p expr)
                    (let ((key (window-input-expression expr)))
                      (unless (column-p key) (fallback))
                      key))
                   ((member (first expr) '(:subplan :outer-ref :sort-output)) expr)
                   (t (map-local-expression-operands #'restore expr))))
           (restore-order (order function)
             (mapcar (lambda (item) (cons (funcall function (car item)) (cdr item))) order))
           (restore-function (descriptor)
             (let ((copy (copy-list descriptor)))
               ;; With a final sort the stage decorator owns key evaluation.
               (map-window-row-expressions #'restore copy :keys-p (null final-order))
               copy)))
    (unless (and (eq (first input) :window-input)
                 (getf stage :private-input-p)
                 (eq (first (third input)) :seq-scan))
      (fallback))
    (let ((copy (copy-list stage))
          (computed (remove-if #'column-p (second input))))
      (when (and computed (null final-order)) (fallback))
      (setf (getf copy :partition) (mapcar #'window-input-expression (getf stage :partition))
            (getf copy :order) (restore-order (getf stage :order) #'window-input-expression)
            (getf copy :functions) (mapcar #'restore-function (getf stage :functions)))
      (unless (equal computed (remove-if #'column-p (mapcar #'car (window-stage-order copy))))
        (fallback))
      (values (third input) copy (restore-order final-order #'restore)))))

(defun make-sorted-window-input (node relations order)
  "Feed a projected-only sort from buffered results and borrowed source columns.
The ordinary projector copies the entire window row to fill its output slots.
Here the sort keeps only a fresh target vector and extracts keys before
the next pull. Return the corresponding sort order as a second value
when column positions change. The first zero-based result slot bounds
the one-based input column numbers. Reject keys needing unwritten slots."
  (multiple-value-bind (indices mode width) (terminal-window-result-indices node t)
    (when (and indices (member mode '(:relative :range :range-prefix)))
      (let* ((window (third node))
             (stage (second window))
             (pair (cons nil nil)))
        (when (loop for (key) in order
                    always (case (first key)
                             (:sort-output t)
                             (:col (and (not (eq mode :range)) (<= 1 (second key) width)))))
          (multiple-value-bind (input stage keys) (terminal-window-input (third window) stage order)
            (when (or (eq mode :relative) (not (eq input (third window))))
              ;; The restored descriptors are private. Value readers write
              ;; by ordinal, so give ranking and aggregate targets the same layout.
              (when (eq mode :range-prefix)
                (loop for fn in (getf stage :functions) for ordinal from 0
                      do (setf (getf fn :slot) ordinal)))
              (values
               (make-buffered-window-stage
                (make-physical-plan-iterator input relations) stage
                (case mode
                  (:range (getf stage :functions))
                  (:range-prefix (remove-if-not #'window-aggregate-descriptor-p (getf stage :functions))))
                (if (some #'minusp indices)
                    (lambda (results row)
                      (flet ((target (index)
                               (if (minusp index) (aref row (1- (- index))) (svref results index))))
                        (setf (car pair) (map 'vector #'target indices)
                              (cdr pair) row)
                        (values pair t)))
                    (lambda (results row)
                      (setf (car pair) (map 'vector (lambda (index) (svref results index)) indices)
                            (cdr pair) row)
                      (values pair t))))
               keys))))))))

(defun bind-forward-window-value (expression)
  "Repeated IGNORE NULLS targets must give the same result on each visit.
The integer binder admits only replayable expressions. NULLIF has no
bound evaluator, so use its ordinary semantics with the same operand guard."
  (or (bind-integer-aggregate-expression expression t)
      (when (and (eq (first expression) :nullif)
                 (bind-integer-aggregate-expression (second expression) t)
                 (bind-integer-aggregate-expression (third expression) t))
        (lambda (row) (eval-expr expression row)))))

(defun make-forward-window-iterator (source key-count distance read-value default results output)
  "Emit the Dth following non-NULL value until its oldest contributing
position becomes current. A ring of D positions replaces row replay,
including across arbitrarily long NULL gaps. The first partition row
is never a target. Its expression must not run."
  (let ((positions (make-array distance :initial-element nil))
        (next 0) (filled 0) (rows-seen 0) (output-end 0) (remaining 0)
        (partition nil) (done nil))
    (labels ((finish-partition ()
               (when (plusp rows-seen)
                 (setf remaining (- rows-seen output-end))
                 (fill results default)))
             (accept (value)
               (setf (svref positions next) rows-seen)
               (when (= (incf next) distance) (setf next 0))
               (when (< filled distance) (incf filled))
               (when (= filled distance)
                 (let ((end (svref positions next)))
                   (setf remaining (- end output-end) output-end end)
                   (fill results value))))
             (advance ()
               (multiple-value-bind (item present) (sql-iterator-next source)
                 (cond ((not present)
                        (finish-partition)
                        (setf done t))
                       ((or (zerop rows-seen)
                            (and (plusp key-count)
                                 (not (window-key-prefix-equal-p partition (car item) key-count))))
                        (finish-partition)
                        (when (plusp key-count) (setf partition (subseq (car item) 0 key-count)))
                        (setf rows-seen 1 output-end 0 next 0 filled 0))
                       (t
                        (let ((value (funcall read-value (cdr item))))
                          (unless (eq value +null+) (accept value)))
                        (incf rows-seen))))))
      (make-sql-iterator
       (lambda ()
         (loop while (and (zerop remaining) (not done)) do (advance))
         (when (plusp remaining)
           (decf remaining)
           (values output t)))
       (lambda () (close-sql-iterator source))))))

(defun try-forward-window-iterator (input stage results output)
  "Stream one terminal integer IGNORE NULLS lookup after a required sort.
Defaults needing a source row and dynamic offsets require ordinary replay."
  (let* ((functions (getf stage :functions))
         (fn (first functions))
         (back (fixed-window-lookback fn))
         (args (getf fn :input))
         (default (third args)))
    (when (and (null (rest functions)) (getf stage :sort-required)
               (eq (getf fn :null-treatment) :ignore)
               (or (null default) (eq (first default) :const))
               back (< (- array-dimension-limit) back 0)
               (<= (+ 128 (* -8 back)) (effective-query-work-memory-bytes)))
      (let ((read-value (bind-forward-window-value (first args))))
        (when read-value
          (make-forward-window-iterator
           (make-window-stage-source input stage nil nil t) (length (getf stage :partition))
           (- back) read-value (if default (second default) +null+) results output))))))

(defun make-terminal-window-iterator (node relations values-only-p)
  "Project bare window results for the synchronous wire encoder.
The receiver borrows the result and never needs the source environment."
  (multiple-value-bind (indices mode) (terminal-window-result-indices node)
    (unless indices (return-from make-terminal-window-iterator nil))
    (let* ((window (third node))
           (stage (second window))
           (functions (getf stage :functions))
           (reducer (unless mode
                      (if (every #'window-aggregate-descriptor-p functions)
                          (lambda (input) (reduce-terminal-window input functions indices))
                          (bind-terminal-window-values functions indices)))))
      (when mode
        (let* ((values (make-array (length indices)))
               (output (if values-only-p values (cons values nil)))
               (project (lambda (results row)
                          (declare (ignore row))
                          (loop for index in indices for slot from 0
                                do (setf (svref values slot) (aref results index)))
                          (values output t))))
          ;; Every peer has the same targets. Keep the count in place of
          ;; replaying padded input rows for the synchronous receiver.
          (when (eq mode :peer-aggregate)
            (return-from make-terminal-window-iterator
              (make-window-group-iterator (make-physical-plan-iterator (third window) relations)
                                          stage functions functions nil project)))
          (multiple-value-bind (input stage) (terminal-window-input (third window) stage)
            (let ((source (make-physical-plan-iterator input relations)))
              (return-from make-terminal-window-iterator
                (or (and (eq mode :relative) (try-forward-window-iterator source stage values output))
                    (make-buffered-window-stage source stage (when (eq mode :range) (getf stage :functions)) project)))))))
      (when reducer
        (let* ((input (make-physical-plan-iterator (third window) relations))
               (remaining nil)
               (output nil))
          (make-sql-iterator
           (lambda ()
             (unless remaining
               (multiple-value-bind (row count) (funcall reducer input)
                 (close-sql-iterator input)
                 (setf remaining count output (if values-only-p row (cons row nil)))))
             (when (plusp remaining)
               (decf remaining)
               (values output t)))
           (lambda () (close-sql-iterator input))))))))

(defun window-history-value-bytes (column)
  "Bound a saved column including its vector slot and any detached value.
The generic spill estimate needs an actual value. Here the decision
must precede the first pull, so use the declared character limit."
  (case (expr-type column)
    ((:bool :int2 :int4) 8)
    ((:int8 :float4 :float8 :uuid) 64)
    (:varchar
     (let ((limit (sql-varchar-typmod-length (or (expr-typmod column) -1))))
       (when limit (+ 40 (* 4 limit)))))))

(defun bind-terminal-window-endpoint (function results index budget)
  "Retain only a selected column value. A general expression could have
effects or fail on rows the frame lookup would never visit."
  (let* ((kind (getf function :kind))
         (inputs (getf function :input))
         (column (first inputs))
         (offset (second inputs))
         (remaining (case kind
                      (:first-value 1)
                      (:nth-value (when (eq (first offset) :const) (second offset)))
                      (:last-value nil)))
         (bytes (and (eq (first column) :col) (window-history-value-bytes column)))
         ;; LAST_VALUE may hold both copies while replacing a string.
         (charge (when bytes (+ 128 (if (eq kind :last-value) (* 2 bytes) bytes)))))
    (when (and charge (<= charge budget)
               (or (eq kind :last-value) (and (integerp remaining) (plusp remaining))))
      (let ((source (1- (second column)))
            (ignore-nulls (eq (getf function :null-treatment) :ignore)))
        (values
         (lambda (row)
           (when (or (null remaining) (plusp remaining))
             (let ((value (aref row source)))
               (unless (and ignore-nulls (eq value +null+))
                 (when (or (null remaining) (zerop (decf remaining)))
                   (setf (svref results index) (copy-query-datum value)))))))
         charge)))))

(defun bind-terminal-window-values (functions indices)
  "Reduce fixed frame lookups and COUNT(*) in one pass. Require a tail
lookup or count so the first output already needs the entire input.
Leave filtered counts and other transitions on the ordinary path to
preserve evaluation order relative to reading the partition."
  (unless (some (lambda (fn) (member (getf fn :kind) '(:last-value :count))) functions)
    (return-from bind-terminal-window-values nil))
  (let ((results (make-array (length functions) :initial-element +null+))
        (budget (effective-query-work-memory-bytes))
        (readers nil)
        (counts nil))
    (loop for fn in functions for index from 0
          do (case (getf fn :kind)
               (:count
                (when (or (getf fn :input) (getf fn :aggregate-filter))
                  (return-from bind-terminal-window-values nil))
                (push index counts))
               ((:first-value :last-value :nth-value)
                (multiple-value-bind (reader bytes)
                    (bind-terminal-window-endpoint fn results index budget)
                  (unless reader (return-from bind-terminal-window-values nil))
                  (decf budget bytes)
                  (push reader readers)))
               (otherwise (return-from bind-terminal-window-values nil))))
    (lambda (input)
      (let ((count 0))
        (map-sql-iterator input (lambda (row)
                                  (incf count)
                                  (dolist (reader readers) (funcall reader row))))
        (dolist (index counts) (setf (svref results index) count))
        (values (when (plusp count)
                  (map 'vector (lambda (index) (svref results index)) indices))
                count)))))

(defun bind-window-history (function budget)
  "For a backward reference to a bare column, save just the preceding
values that can still be requested. Skipping NULLs advances the ring
only on non-NULL input. An ignored NULL can expose the same result
again, so detach that output before handing it to the caller."
  (let ((back (fixed-window-lookback function)))
    (unless (and back (< 0 back array-dimension-limit)) (return-from bind-window-history nil))
    (let* ((inputs (getf function :input))
           (column (first inputs))
           (bytes (and (eq (first column) :col) (window-history-value-bytes column)))
           (charge (when bytes (+ 128 (* bytes back)))))
      (when (and charge (<= charge budget))
        (let ((history nil) (count 0) (next 0)
                            (skip (eq (getf function :null-treatment) :ignore))
                            (fallback (bind-window-value-argument (third inputs)))
                            (source (1- (second column))) (target (getf function :slot)))
          (values
           (lambda (row reset)
             (unless history (setf history (make-array back)))
             (when reset (setf count 0 next 0))
             (let* ((value (aref row source))
                    (keep (not (and skip (eq value +null+))))
                    (result (cond ((= count back)
                                   (if keep (svref history next)
                                       (copy-query-datum (svref history next))))
                                  (fallback (funcall fallback row nil *query-row-presence*))
                                  (t +null+))))
               (when keep
                 (setf (svref history next) (copy-query-datum value))
                 (when (< count back) (incf count))
                 (when (= (incf next) back) (setf next 0)))
               (setf (aref row target) result)))
           charge))))))

(defun make-window-history-iterator (input stage functions)
  "Use bounded column histories for sorted input, including order inherited
from a previous stage. Unordered sources retain normal peer lookahead.
Range offsets require separate frame validation."
  (when (and (not *datum-origin-capture*) (getf stage :sort-required)
             (not (eq (first (getf stage :frame)) :range-offset)))
    (let ((budget (effective-query-work-memory-bytes))
          (key-count (length (getf stage :partition)))
          (partition nil)
          (projectors nil))
      (dolist (function functions)
        (multiple-value-bind (project bytes) (bind-window-history function budget)
          (unless project (return-from make-window-history-iterator nil))
          (decf budget bytes)
          (push project projectors)))
      (setf projectors (nreverse projectors))
      (make-mapping-sql-iterator
       (make-window-stage-source input stage)
       (lambda (item)
         (let* ((key (car item)) (row (cdr item))
                                 (reset (and (plusp key-count)
                                             (or (null partition) (not (window-key-prefix-equal-p partition key key-count))))))
           (when reset (setf partition (subseq key 0 key-count)))
           (dolist (project projectors) (funcall project row reset))
           (values row t)))))))

(defun make-window-plan-iterator (input stage)
  (let* ((functions (getf stage :functions))
         (invalid (find-if #'window-invalid-null-treatment-p functions))
         (aggregates (remove-if-not #'window-aggregate-descriptor-p functions)))
    (cond ((and (not invalid) (every #'window-distribution-function-p functions))
           (make-window-distribution-iterator (make-window-stage-source input stage) stage))
          ;; Ranking-only stages can skip the offset expression, as in C.
          ((or (some #'window-distribution-function-p functions)
               (some #'window-row-value-function-p functions)
               (and aggregates (eq (first (getf stage :frame)) :range-offset)))
           (or (and (not aggregates) (make-window-history-iterator input stage functions))
               (make-buffered-window-stage input stage aggregates)))
          (t (make-window-group-iterator input stage functions aggregates invalid)))))
