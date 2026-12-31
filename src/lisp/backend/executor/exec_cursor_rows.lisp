;;;; Resumable mapping, append, set-returning projections and row limits.

(in-package #:pg)

(defmacro with-sql-iterator-row-context ((origins toast-context presence) &body body)
  "Bind row metadata and keep nested subqueries from borrowing the outer TOAST plan."
  `(let ((*query-row-origins* (and *datum-origin-capture* ,origins))
         (*toast-slice-current* ,toast-context)
         (*query-row-presence* ,presence)
         (*select-toast-demand* nil)
         (*select-toast-slice-plan* nil))
     ,@body))

(defun make-mapping-sql-iterator (input function &key preserve-toast-context)
  "Reuse the INPUT iterator and its registration, if any, to map rows.
The caller transfers exclusive ownership. Like the resumable plan root,
replace only the pull function so close and release stay on the producer.
FUNCTION returns the output row, whether to keep it, and its origins."
  (let ((next (sql-iterator-next-function input)))
    (when next
      (setf (sql-iterator-next-function input)
            (lambda ()
              (loop
                (multiple-value-bind (row present origins toast-context presence) (funcall next)
                  (unless present (return (values nil nil nil nil)))
                  (with-sql-iterator-row-context (origins toast-context presence)
                    (multiple-value-bind (result keep result-origins) (funcall function row)
                      (when keep
                        (return (values result t result-origins
                                        (and preserve-toast-context toast-context) presence))))))
                ;; The caller polled for the first pull. A rejecting filter
                ;; can scan arbitrarily many rows or close the input itself.
                (check-for-interrupts)
                (unless (sql-iterator-next-function input)
                  (return (values nil nil nil nil))))))))
  input)

(defun make-append-sql-iterator (arms relations &optional tagged-p partition-parent
                                                  (open-input #'make-physical-plan-iterator))
  "Stream Append rows. SetOp tags the coerced inputs as 0 and 1. Partition
scans already produce the logical row, including TOAST and presence data."
  (let ((remaining arms) (input nil) (coercions nil) (arm-index nil))
    (make-sql-iterator
     (lambda ()
       (loop
         (unless input
           (unless remaining (return (values nil nil)))
           (let ((arm (pop remaining)))
             (setf coercions (first arm)
                   arm-index (when tagged-p (if remaining 0 1))
                   input (funcall open-input (second arm) relations))))
         (multiple-value-bind (row present origins toast presence) (sql-iterator-next input)
           (when (and present partition-parent)
             (return (values row t origins toast presence)))
           (let ((*query-row-presence* presence))
             (if present
                 (multiple-value-bind (projected result-origins)
                     (project-append-row coercions (car row) origins arm-index)
                   (return (values projected t result-origins nil presence)))
                 (progn (close-sql-iterator input) (setf input nil)))))))
     (lambda () (close-sql-iterator input)))))

(defun make-project-set-iterator (input calls &key attempt-function omit-expanded-row-p window-junk)
  "Keep the current input row until all of its sets are exhausted.
A fused projection can omit the expanded environment once it has evaluated
its targets. Other consumers get an owned copy of the input and set slots."
  (let* ((width (length calls))
         (set-values (make-array width))
         (visited (when attempt-function (make-array width :element-type 'bit)))
         (environment nil) (input-origins nil) (input-presence nil) (sets nil))
    (make-sql-iterator
     (lambda ()
       (loop
         (unless sets
           (multiple-value-bind (row present origins toast presence) (sql-iterator-next input)
             (declare (ignore toast))
             (unless present (return (values nil nil)))
             (setf environment row input-origins origins input-presence presence
                   sets (map 'simple-vector #'identity calls))))
         (let* ((*query-row-origins* input-origins)
                (*query-row-presence* input-presence)
                (values (project-set-next-values environment sets set-values visited attempt-function)))
           ;; Scalar outputs run even on the final, empty expansion attempt.
           (dolist (expression window-junk) (eval-expr expression environment))
           (if values
               (return
                 (if omit-expanded-row-p
                     (values nil t nil nil input-presence)
                     (values (concatenate 'vector environment values) t
                             (project-set-row-origins input-origins (length environment) width)
                             nil input-presence)))
               (setf sets nil)))))
     (lambda ()
       (unwind-protect
            (when sets
              (loop for state across sets
                    when (sql-iterator-p state) do (close-sql-iterator state)))
         (setf sets nil environment nil input-origins nil)
         (close-sql-iterator input))))))

(defun make-project-set-projection-iterator (input set-node targets &key projected-only-p)
  "Project targets in order on each attempt to expand an input row.

Step each bare set target when reached, creating its iterator and evaluating
its arguments lazily.  Scalar targets also run on the final attempt, even when
all sets are empty and no row is emitted.  Closing the result closes INPUT.
A terminal consumer can request just the projected values."
  (let ((calls (second set-node))
        (width (fourth set-node))
        (attempt-values nil)
        (attempt-origins nil)
        (capture-p *datum-origin-capture*))
    (let ((expanded
            (make-project-set-iterator
             input calls
             :omit-expanded-row-p projected-only-p
             :window-junk (fifth set-node)
             :attempt-function
             (lambda (environment set-values step-set)
               (setf attempt-values (make-array (length targets))
                     attempt-origins
                     (and capture-p (make-array (length targets) :initial-element nil)))
               (loop for target in targets for index from 0
                     for expression = (getf target :expr)
                     do (if (and (eq (first expression) :col)
                                 (< width (second expression))
                                 (<= (second expression) (+ width (length calls))))
                            (let ((slot (- (second expression) width 1)))
                              (funcall step-set slot)
                              (setf (aref attempt-values index) (aref set-values slot)))
                            (multiple-value-bind (value origin)
                                (if capture-p
                                    (eval-expr-with-origin expression environment *query-row-origins*)
                                    (values (eval-expr expression environment) nil))
                              (setf (aref attempt-values index) value)
                              (when capture-p
                                (setf (aref attempt-origins index) origin)))))))))
      (make-mapping-sql-iterator
       expanded
       (lambda (environment)
         (values (if projected-only-p attempt-values (cons attempt-values environment))
                 t attempt-origins))))))

(defun resolve-select-row-count (count &optional offset-p)
  "Evaluate a row count once and treat SQL NULL as an omitted count."
  (when (consp count) (setf count (eval-expr count nil)))
  (unless (or (null count) (eq count +null+))
    (check-select-limit count offset-p)))

(defun skip-select-offset (input count)
  "Discard COUNT rows, returning false if the input ends before that many."
  (loop repeat count always (nth-value 1 (sql-iterator-next input))))

(defun fetch-tie-keys-equal-p (left right)
  "Compare ORDER BY peer keys with SQL NULLs-not-distinct equality."
  (loop for index downfrom (1- (length left)) to 0
        for a = (aref left index)
        for b = (aref right index)
        always (sql-grouping-value-equal-p a b)))

(defun make-with-ties-limit-iterator (count offset input-factory current-keys)
  "Pull the requested window and its trailing peers from a keyed ordered input."
  (let ((input nil) (initialized-p nil) (done-p nil) (remaining nil) (boundary nil))
    (make-sql-iterator
     (lambda ()
       (block pull
         (when done-p (return-from pull nil))
         (unless initialized-p
           (let ((skip (resolve-select-row-count offset t)))
             (setf remaining (resolve-select-row-count count)
                   initialized-p t)
             (when (eql remaining 0)
               (setf done-p t)
               (return-from pull nil))
             (setf input (funcall input-factory))
             (when (and skip (not (skip-select-offset input skip)))
               (setf done-p t)
               (return-from pull nil))))
         (multiple-value-bind (row present-p origins projection presence) (sql-iterator-next input)
           (unless (and present-p
                        (or (null boundary)
                            (fetch-tie-keys-equal-p boundary (funcall current-keys))))
             (setf done-p t boundary nil)
             (return-from pull nil))
           (when (and remaining (plusp remaining) (zerop (decf remaining)))
             (setf boundary (map 'simple-vector #'copy-query-sort-value (funcall current-keys))))
           (values row present-p origins projection presence))))
     (lambda ()
       (setf done-p t boundary nil)
       (close-sql-iterator input)))))

(defmacro make-limit-sql-iterator (count input &key lazy offset)
  "Resolve and validate COUNT on first pull, then forward input row metadata.
LAZY defers INPUT until the first allowed pull."
  (let ((remaining (gensym "LIMIT-"))
        (skip (gensym "OFFSET-"))
        (initialized (gensym "INITIALIZED-"))
        (iterator (gensym "INPUT-")))
    `(let ((,remaining ,count)
           (,skip ,offset)
           (,initialized nil)
           (,iterator ,(unless lazy input)))
       (make-sql-iterator
        (lambda ()
          (unless ,initialized
            (setf ,skip (resolve-select-row-count ,skip t)
                  ,remaining (resolve-select-row-count ,remaining)
                  ,initialized t))
          (when (or (null ,remaining) (plusp ,remaining))
            ,@(when lazy `((unless ,iterator (setf ,iterator ,input))))
            (when ,skip
              (unless (skip-select-offset ,iterator ,skip)
                (setf ,remaining 0))
              (setf ,skip nil))
            (when (or (null ,remaining) (plusp ,remaining))
              (when ,remaining (decf ,remaining))
              (sql-iterator-next ,iterator))))
        (lambda () (close-sql-iterator ,iterator))))))

(defun make-ungrouped-count-iterator (input aggregate-count)
  "Consume INPUT into one COUNT(*) state, including when the input is empty."
  (let ((done-p nil))
    (make-sql-iterator
     (lambda ()
       (unless done-p
         (setf done-p t)
         (let ((rows 0))
           (unwind-protect
                (loop
                  (multiple-value-bind (row present) (sql-iterator-next input)
                    (unless present (return))
                    ;; Heap pages and inner joins can report multiple matches per pull.
                    (incf rows (if (integerp row) row 1))))
             (close-sql-iterator input))
           (values (make-array aggregate-count :initial-element rows)
                   t (when *datum-origin-capture*
                       (make-array aggregate-count :initial-element nil))))))
     (lambda () (close-sql-iterator input)))))

(defun make-physical-with-ties-iterator (node relations)
  "Read the explicit order keys from the Sort, through Unique where present."
  (let* ((input (third node))
         (keys (make-array (if (member (first input) '(:distinct-on :hash-distinct-on))
                               (fourth input)
                               (length (second input))))))
    (make-with-ties-limit-iterator
     (second node) (fifth node)
     (lambda ()
       (make-physical-plan-iterator
        input relations
        (lambda (item order)
          (loop for entry in order for position below (length keys)
                do (setf (aref keys position) (query-sort-item-key item entry position))))))
     (lambda () keys))))
