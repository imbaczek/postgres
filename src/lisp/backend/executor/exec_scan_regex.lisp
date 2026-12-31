;;;; Column regex predicates and aggregate fast paths over inline text.

(in-package #:pg)

(defun make-regex-column-test (column literal heap-filter-p fold negated capture-p)
  "Prepare a column match or capture-existence test with scan-owned scratch."
  (let ((pattern (second literal)))
    (when (and (eq (first column) :col) (eq (first literal) :const)
               (stringp pattern))
      (let* ((slot (1- (second column)))
             (fixed (when (and heap-filter-p (simple-string-p pattern))
                      (pg-are::are-compile-fixed-program pattern fold)))
             (regular
               (when (and heap-filter-p (not fixed))
                 (let ((nfa (pg-are::are-compile-nfa pattern fold nil nil capture-p)))
                   (when (and nfa (zerop (pg-are::are-nfa-assertions nfa))) nfa))))
             (reference (when (and heap-filter-p (not (or fixed regular)))
                          (pg-are::are-compile-ascii-repeat-reference pattern fold)))
             ;; A mandatory first capture needs only the Boolean match.
             (span (when (and capture-p (not regular))
                     (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
             (program (or fixed regular))
             (cache-entry nil)
             (resolved (not (null program)))
             (accept
               (lambda (value)
                 (unless (eq value +null+)
                   (let ((matched
                           (block match
                             (when (and program (simple-string-p value))
                               (multiple-value-bind (found handled)
                                   (execute-prepared-sql-regex program value pattern span fold cache-entry)
                                 (when handled (return-from match found))
                                 (return-from match
                                   (execute-sql-regex-fallback value pattern span fold))))
                             (prog1 (execute-sql-regex value pattern span fold)
                               ;; Compile lazily on the first non-NULL input.
                               (unless resolved
                                 (multiple-value-setq (program cache-entry)
                                   (sql-regex-cache-lookup pattern fold capture-p))
                                 (setf resolved t))))))
                     (if negated (not matched) matched))))))
        (values (lambda (row) (funcall accept (aref row slot))) slot accept
                (cond (fixed
                       (lambda (page start end)
                         (let ((matched
                                 (and (not (and capture-p (pg-are::are-fixed-program-captures fixed)
                                                (null (pg-are::are-fixed-program-capture-start fixed))))
                                      (pg-are::are-fixed-match-ascii-p fixed page start end #'check-for-interrupts))))
                           (if negated (not matched) matched))))
                      (regular
                       (lambda (page start end)
                         (let ((matched (pg-are::are-nfa-match-ascii-p regular page start end #'check-for-interrupts)))
                           (if negated (not matched) matched))))
                      (reference
                       (lambda (page start end)
                         (let ((matched (pg-are::are-ascii-repeat-reference-payload-p
                                         reference page start end #'check-for-interrupts)))
                           (if negated (not matched) matched))))))))))

(defun make-regex-column-filter (expression heap-filter-p)
  (let* ((operator (second expression))
         (negated (char= (char operator 0) #\!))
         (fold (char= (char operator (1- (length operator))) #\*)))
    (make-regex-column-test (third expression) (fourth expression)
                            heap-filter-p fold negated nil)))

(defun make-regex-substring-count-iterator (node relations)
  "Count non-NULL regex captures directly on an eligible sequential scan."
  (destructuring-bind (kind groups descriptors child) node
    (declare (ignore kind))
    (when (and (not groups) (null (rest descriptors)) (eq (first child) :seq-scan)
               (not *query-plan-instrumentation-p*)
               (eq (getf (first descriptors) :kind) :count-expr)
               (null (getf (first descriptors) :aggregate-filter)))
      (let* ((expression (getf (first descriptors) :input))
             (arguments (third expression)))
        (when (and (eq (first expression) :func) (string= (second expression) "substring")
                   (null (getf (cdddr expression) :routine-signature))
                   (null (getf (cdddr expression) :indeterminate-collation-p))
                   (null (getf (cdddr expression) :variadic))
                   (= (length arguments) 2)
                   (eq (expr-type (first arguments)) :text)
                   (eq (expr-type (second arguments)) :text))
          (multiple-value-bind (row-test slot accept span-compare)
              (make-regex-column-test (first arguments) (second arguments) t nil nil t)
            (declare (ignore row-test))
            (when accept
              (let ((input (make-select-scan-iterator child relations slot accept t span-compare nil nil t)))
                (when input (make-ungrouped-count-iterator input 1))))))))))

(defun compile-ascii-regex-predicate (pattern fold)
  (let ((fixed (pg-are::are-compile-fixed-program pattern fold)))
    (when fixed
      (return-from compile-ascii-regex-predicate
        (lambda (page start end)
          (pg-are::are-fixed-match-ascii-p fixed page start end #'check-for-interrupts)))))
  (let ((regular (pg-are::are-compile-nfa pattern fold)))
    (when (and regular (zerop (pg-are::are-nfa-assertions regular)))
      (return-from compile-ascii-regex-predicate
        (lambda (page start end)
          (pg-are::are-nfa-match-ascii-p regular page start end #'check-for-interrupts)))))
  (let ((reference (pg-are::are-compile-ascii-repeat-reference pattern fold)))
    (when reference
      (lambda (page start end)
        (pg-are::are-ascii-repeat-reference-payload-p reference page start end #'check-for-interrupts)))))

(defun ascii-regex-cache-key-equal-p (key bytes start end)
  (declare (type (simple-array (unsigned-byte 8) (*)) key bytes)
           (type fixnum start end) (optimize (speed 3)))
  (and (= (length key) (- end start))
       (loop for index of-type fixnum below (length key)
             for position of-type fixnum from start
             always (= (aref key index) (aref bytes position)))))

(defun make-ascii-regex-pair-test (fold negated)
  "Reuse compiled matchers across inline patterns without retaining heap pages."
  (let ((entries (make-array +sql-regex-cache-size+ :initial-element nil))
        (next 0))
    (lambda (page start end pattern-start pattern-end)
      (when (<= (- pattern-end pattern-start) pg-are::+are-pattern-length-limit+)
        (let ((entry (loop for candidate across entries
                           while candidate
                           when (ascii-regex-cache-key-equal-p (car candidate) page pattern-start pattern-end)
                             return candidate)))
          (unless entry
            (setf entry (cons (subseq page pattern-start pattern-end)
                              (compile-ascii-regex-predicate
                               (sb-ext:octets-to-string page :start pattern-start :end pattern-end
                                                             :external-format :ascii)
                               fold))
                  (svref entries next) entry
                  next (mod (1+ next) +sql-regex-cache-size+)))
          (when (cdr entry)
            (let ((matched (funcall (cdr entry) page start end)))
              (values (if negated (not matched) matched) t))))))))

(defun make-count-regex-column-scan (qual child relations)
  "Count matches whose subject and pattern are both read from the same heap row."
  (when (and (eq (first qual) :binop) (regex-operator-p (second qual))
             (eq (first child) :seq-scan) (not *query-plan-instrumentation-p*)
             (eq (first (third qual)) :col) (eq (first (fourth qual)) :col)
             (eq (expr-type (third qual)) :text) (eq (expr-type (fourth qual)) :text))
    (let* ((slot (1- (second (third qual))))
           (pattern-slot (1- (second (fourth qual))))
           (operator (second qual))
           (fold (char= (char operator (1- (length operator))) #\*))
           (negated (char= (char operator 0) #\!)))
      (make-select-scan-iterator
       child relations slot
       (lambda (row)
         (let ((subject (aref row slot))
               (pattern (aref row pattern-slot)))
           (unless (or (eq subject +null+) (eq pattern +null+))
             (let ((matched (sql-regex-match-p subject pattern fold)))
               (if negated (not matched) matched)))))
       t (make-ascii-regex-pair-test fold negated) nil nil nil pattern-slot))))
