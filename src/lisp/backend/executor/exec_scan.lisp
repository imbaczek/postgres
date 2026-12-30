;;;; exec_scan.lisp -- Visible tuple scans and scan and join row assembly.

(in-package #:pg)

(defmacro do-table-tuples ((tuple table &key relfilenode prefilter demand values-filter raw-filter decode-through claim-pages-p) &body body)
  "Run BODY for visible tuples in TABLE, checking interrupts per tuple.

An already-bound RELFILENODE may be supplied when relation registration must
precede scanning. Registration and locking remain the caller's responsibility."
  (let ((table-value (gensym "TABLE-"))
        (rel (gensym "RELFILENODE-"))
        (columns (gensym "COLUMNS-"))
        (snapshot (gensym "SNAPSHOT-")))
    `(let* ((,table-value ,table)
            (,rel ,(or relfilenode `(pg-class-relfilenode ,table-value)))
            (,columns (pg-class-columns ,table-value))
            (,snapshot *current-snapshot*))
       (heapam-scan ,rel ,columns ,snapshot
                    (lambda (,tuple)
                      (check-for-interrupts)
                      ,@body)
                    ,@(when prefilter `(:prefilter ,prefilter :demand ,demand))
                    ,@(when values-filter `(:values-filter ,values-filter))
                    ,@(when raw-filter `(:raw-filter ,raw-filter))
                    ,@(when claim-pages-p `(:claim-pages-p ,claim-pages-p))
                    ,@(when decode-through `(:decode-through ,decode-through))))))

(defun deliver-select-tuple (table tuple snapshot callback)
  "Keep any TOAST slice bound to its source row. The next producer in
a joined scan installs its own demand and slice context."
  (let* ((*toast-slice-current*
           (and *select-toast-slice-plan*
                (select-row-toast-slice-context *select-toast-slice-plan* table (htup-values tuple) snapshot)))
         (row (materialize-select-tuple table tuple snapshot :demand *select-toast-demand*))
         (*select-toast-demand* nil)
         (*select-toast-slice-plan* nil))
    (funcall callback row)))

(defun scan-select-heap (table relfilenode snapshot callback &optional (blocks :all))
  (heapam-scan relfilenode (pg-class-columns table) snapshot
               (lambda (tuple) (deliver-select-tuple table tuple snapshot callback))
               :blocks blocks))

(defun scan-select-index (table path snapshot callback &optional environment stats)
  "Fetch candidates under the registered snapshot. Evaluate a B-tree
parameter before restoring domain coverage because evaluation can park.
Only the caller evaluates the full predicate on each visible tuple."
  (let ((index (select-scan-path-index path))
        (node (pg-class-relfilenode table)))
    (when (gin-heap-fallback-required-p path)
      (return-from scan-select-index (scan-select-heap table node snapshot callback)))
    (when (block-range-index-p index)
      (return-from scan-select-index
        (multiple-value-bind (pull retire) (make-index-block-puller path (buf-nblocks node))
          (unwind-protect (scan-select-heap table node snapshot callback pull)
            (funcall retire)))))
    (let ((handle nil))
      (unwind-protect
           (labels ((deliver (block offset row)
                      (let ((*toast-slice-current* nil) (*select-toast-demand* nil)
                                                        (*select-toast-slice-plan* nil) (*query-row-origins* nil))
                        (funcall callback (make-htup :block block :offnum offset :values row))))
                    (visit (block offset &optional proof cursor layout)
                      (check-for-interrupts)
                      (with-visible-index-heap-item (page offset tuple-start tuple-length infomask)
                          ((or handle (setf handle (make-index-heap-handle)))
                           node block nil stats snapshot)
                        (let ((row (index-only-recheck-current-values proof cursor layout)))
                          (if row
                              (deliver block offset row)
                              (let ((tuple (heapam-deform-page-item
                                            page block offset tuple-start tuple-length
                                            (pg-class-columns table) nil nil
                                            (and *backend* (backend-xid *backend*)))))
                                (deliver-select-tuple table tuple snapshot callback)))))))
             (if (btree-index-p index)
                 (let ((key (select-scan-index-key table path environment)))
                   (when key
                     (call-with-current-select-index-domain
                      (pg-index-relfilenode index)
                      (lambda ()
                        (call-with-select-btree-cursor
                         (pg-index-relfilenode index) key
                         (lambda (cursor lease)
                           (let* ((layout (when (eq (select-scan-path-kind path) :index-only-scan)
                                            (index-return-layout index table)))
                                  (proof (when layout (open-index-only-visibility table index snapshot lease))))
                             (call-with-select-index-cursor
                              cursor lease
                              (lambda (tid)
                                (check-for-interrupts)
                                (let ((row (and layout
                                                (index-only-current-row proof cursor layout (car tid) stats))))
                                  (if row
                                      (deliver (car tid) (cdr tid) row)
                                      (visit (car tid) (cdr tid) proof cursor layout))))
                              proof))))))))
                 (multiple-value-bind (pull retire) (make-lossy-index-puller path)
                   (unwind-protect
                        (loop for tid = (funcall pull)
                              while tid
                              when (eq :stop (visit (packed-tid-block tid) (packed-tid-offset tid)))
                                return :stop)
                     (funcall retire)))))
        (release-index-heap-page handle t)))))

(defun scan-select-bitmap (table path snapshot callback environment)
  "The push executor expects a heap tuple with its original physical identity."
  (do-visible-bitmap-tuples (page offset length infomask block offnum) (table path snapshot environment)
    (let ((tuple (heapam-deform-page-item page block offnum offset length (pg-class-columns table)
                                          nil nil (and *backend* (backend-xid *backend*)))))
      (when (eq :stop (deliver-select-tuple table tuple snapshot callback)) (return :stop)))))

(defun scan-select-path (table relfilenode path snapshot callback
                         &optional environment)
  (ecase (select-scan-path-kind path)
    (:seq-scan
     (scan-select-heap table relfilenode snapshot callback))
    (:bitmap-heap-scan
     (scan-select-bitmap table path snapshot callback environment))
    ((:index-scan :index-only-scan)
     (scan-select-index table path snapshot callback environment))))

(defun scan-select-relation (relation path snapshot callback
                             &optional environment)
  "Scan a registered relation, including executor-backed virtual catalogs."
  (let ((row-source (getf relation :row-source))
        (table (getf relation :table)))
    (if row-source
        (dolist (row (funcall row-source))
          (check-for-interrupts)
          (when (eq (funcall callback row) :stop)
            (return-from scan-select-relation :stop)))
        (scan-select-path table (pg-class-relfilenode table) path snapshot
                          callback environment))))

(defun make-select-scan-row-placement (relations relation)
  "Convert a leaf to parent order before placing it in a reordered join.
Keep TOAST origins in the same positions as the values they describe."
  (let ((slots (getf relation :partition-slots)))
    (cond
      ((getf relation :join-order-base)
       (let ((width (or (getf relation :environment-width)
                        (reduce #'+ relations :key (lambda (spec) (getf spec :width))
                                              :initial-value 0)))
             (offset (getf relation :offset)))
         (lambda (row origins)
           (let ((environment (make-array width :initial-element +null+))
                 (placed-origins (when origins (make-array width :initial-element nil))))
             (replace environment (partition-parent-row slots row) :start1 offset)
             (when placed-origins
               (replace placed-origins (partition-parent-row slots origins nil) :start1 offset))
             (values environment placed-origins)))))
      (slots
       (lambda (row origins)
         (values (partition-parent-row slots row) (partition-parent-row slots origins nil)))))))

(declaim (inline placed-scan-row))

(defun placed-scan-row (placement row origins presence &optional toast-context)
  "Return one iterator result. Keep column origins aligned with the row
when a partition or join changes the column order."
  (multiple-value-bind (values placed-origins)
      (if placement (funcall placement row origins) (values row origins))
    (values values t placed-origins toast-context presence)))

(defun make-select-result-row (environment where targets)
  "Apply WHERE before projecting ENVIRONMENT, retaining it for ORDER BY."
  (when (or (null where) (true-p (eval-expr where environment)))
    (cons (if (and (consp targets) (null (rest targets)))
              (vector (eval-expr (getf (first targets) :expr) environment))
              (map 'vector
                   (lambda (target)
                     (eval-expr (getf target :expr) environment))
                   targets))
          environment)))

(defun combine-select-join-environment (left right offset &optional scratch)
  "Fill a reordered row at OFFSET or append the two inputs in plan order."
  (if (and (simple-vector-p left) (simple-vector-p right))
      (let* ((split (or offset (length left)))
             (width (if offset (length left) (+ split (length right))))
             (row (if (and (simple-vector-p scratch) (= (length scratch) width))
                      scratch (make-array width))))
        (replace row left)
        (replace row right :start1 split))
      (if offset
          (replace (copy-seq left) right :start1 offset)
          (concatenate 'vector left right))))

(defun combine-select-join-origins (left left-origins right right-origins offset)
  "Combine origin slots using the same layout as the corresponding join values."
  (when (or left-origins right-origins)
    (combine-select-join-environment
     (or left-origins (make-array (length left) :initial-element nil))
     (or right-origins (make-array (length right) :initial-element nil))
     offset)))

(defun bind-row-boolean-operation (operator left right)
  "Compose two row predicates, preserving SQL UNKNOWN and evaluation order.
A missing evaluator on either side declines the entire optimization."
  (when (and left right)
    (ecase operator
      (:and (lambda (row)
              (let ((value (funcall left row)))
                (when value (sql-3val-and value (funcall right row))))))
      (:or (lambda (row)
             (let ((value (funcall left row)))
               (if (eq value t) t (sql-3val-or value (funcall right row)))))))))

(defun integer-row-comparison-p (expression)
  "Recognize integer comparison trees safe to evaluate on a borrowed join row."
  (case (and (consp expression) (first expression))
    ((:and :or) (and (integer-row-comparison-p (second expression))
                     (integer-row-comparison-p (third expression))))
    (:binop (and (eq (expr-type expression) :bool)
                 (simple-routine-expression-p expression t :native-integer-calls)))))

(defun bind-integer-row-comparison (expression)
  "Bind the checked comparisons once. Preserve SQL UNKNOWN until the final test."
  (when (integer-row-comparison-p expression)
    (labels ((bind-term (term)
               (if (eq (first term) :binop)
                   (make-simple-routine-expression-evaluator term :row)
                   (bind-row-boolean-operation (first term)
                                               (bind-term (second term))
                                               (bind-term (third term))))))
      (let ((evaluate (bind-term expression)))
        (when evaluate (lambda (row) (true-p (funcall evaluate row))))))))

(defun unconditional-join-qual-p (qual)
  (and (consp qual) (eq (first qual) :bool) (eq (second qual) t)))

(defun bind-select-join-pair (join &optional reuse-row-p)
  "Bind the row layout and qualification once per nested or lateral join.
REUSE-ROW-P permits a scalar consumer to borrow the current row until its next pull.
Only simple predicates may inspect a reused row. Return the replay mode and
a null-extension function that shares the same output slot without testing ON."
  (let* ((qual (getf join :qual))
         (offset (and (getf join :reordered) (getf join :right-offset)))
         (prefix (getf join :qual-prefix-width))
         (unconditional-p (unconditional-join-qual-p qual))
         (test (and (not prefix)
                    (or (bind-integer-row-comparison qual)
                        (and reuse-row-p (bind-joined-column-equality qual)))))
         (reuse (and reuse-row-p (or unconditional-p test)))
         (scratch nil)
         (presence-cache (list nil)))
    (values
     (lambda (left right left-origins right-origins left-presence right-presence &optional proven-p)
       (let* ((joined (combine-select-join-environment left right offset scratch))
              (origins (and *datum-origin-capture*
                            (combine-select-join-origins left left-origins right right-origins offset)))
              (presence (cached-query-row-presence left-presence right-presence presence-cache)))
         (when reuse (setf scratch joined))
         (when (or unconditional-p proven-p
                   (if test
                       (funcall test joined)
                       (let ((*query-row-origins* origins)
                             (*query-row-presence* presence))
                         (if prefix
                             (let ((*query-row-origins*
                                     (and origins (concatenate 'vector (make-array prefix :initial-element nil) origins))))
                               (true-p (eval-expr qual (concatenate 'vector (make-array prefix :initial-element +null+)
                                                                    joined))))
                             (true-p (eval-expr qual joined))))))
           (values joined origins presence))))
     (if reuse :read-only :copy-slots)
     (lambda (row origins presence null-row null-first-p)
       (let* ((joined (if null-first-p
                          (combine-select-join-environment null-row row nil scratch)
                          (combine-select-join-environment row null-row nil scratch)))
              (padded (when (and *datum-origin-capture* origins)
                        (make-array (length joined) :initial-element nil))))
         (when reuse (setf scratch joined))
         (when padded
           (replace padded origins :start1 (if null-first-p (length null-row) 0)))
         (values joined t padded nil presence))))))

(defun nested-loop-spool-memory (track-right-p)
  "Reserve half the work memory for right-row matches when the join needs them."
  (max 1 (if track-right-p
             (floor (effective-query-work-memory-bytes) 2)
             (effective-query-work-memory-bytes))))

(defun nested-loop-match-memory (spool-memory)
  "Use the remaining work memory for the match map, with a one-byte minimum."
  (max 1 (- (effective-query-work-memory-bytes) spool-memory)))
