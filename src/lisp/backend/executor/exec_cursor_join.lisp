;;;; Construct parameterized nested loops, merge and hash joins.

(in-package #:pg)

(defun hash-input-relations (relations)
  "Hash expressions use scan-local slots. A greedy nested-loop base would
pad its row to query width and shift the key by the relation offset."
  (mapcar (lambda (relation)
            (if (getf relation :join-order-base)
                (let ((copy (copy-list relation)))
                  (setf (getf copy :join-order-base) nil)
                  copy)
                relation))
          relations))

(defun make-implied-equality-input (node relations)
  "Leave filter instrumentation to the iterator or COUNT observer."
  (make-physical-filter-iterator node relations nil nil #'make-hash-join-input nil t))

(defun make-hash-join-input (node relations &optional only-slot probe-key)
  "Reuse the scan vector like a TupleTableSlot. Both build tables copy
retained rows, partition writers consume them synchronously and a probe
finishes its bucket before the next pull. Only a non-preserved probe can borrow a UUID until its first candidate."
  (when (implied-equality-filter-p node)
    (return-from make-hash-join-input
      (instrument-physical-plan-iterator
       node (make-implied-equality-input node relations))))
  (if (eq (first node) :seq-scan)
      (instrument-physical-plan-iterator
       node (make-sequential-select-scan-iterator
             node relations (physical-scan-relation node relations) :reuse-row-p t
                                                                    :ephemeral-slot only-slot :probe-key probe-key))
      (make-physical-plan-iterator node relations)))

(defun bind-hash-input-keys (keys)
  "Bind computed keys once per iterator. Do not mutate a shared plan."
  (if (every #'integerp keys) keys
      (map 'vector (lambda (key)
                     (if (integerp key) key (make-simple-routine-expression-evaluator key :row))) keys)))

(defun bind-hash-count-comparison (qual width right-width)
  "Read two integer columns directly from logical hash join inputs.
BIND-INTEGER-ROW-COMPARISON requires a combined row, which COUNT(*) never reads."
  (when (and (consp qual) (eq (first qual) :binop)
             (eq (first (third qual)) :col) (eq (first (fourth qual)) :col)
             (integer-row-comparison-p qual))
    (let ((a (second (third qual))) (b (second (fourth qual)))
                                    (predicate (integer-routine-comparison-predicate (second qual))))
      (when (and predicate (integerp a) (integerp b))
        (let ((reverse-p (> a b)))
          (when reverse-p (rotatef a b))
          (when (and (<= 1 a width) (< width b (1+ (+ width right-width))))
            (let ((i (1- a)) (j (- b width 1)))
              (lambda (left right)
                (let ((x (aref left i)) (y (aref right j)))
                  (and (not (eq x +null+)) (not (eq y +null+))
                       (if reverse-p (funcall predicate y x) (funcall predicate x y))))))))))))

(defun make-physical-hash-join-iterator (node relations &key consume-pair reuse-row-p count-only-p build-length-projector)
  (let* ((join (second node))
         ;; Only an explicit NIL proves that the keys cover the whole ON clause.
         (qual (getf join :hash-residual (getf join :qual)))
         (pair-test (and count-only-p (not *query-plan-instrumentation-p*)
                         (not *datum-origin-capture*) (not *select-toast-slice-plan*)
                         (bind-hash-count-comparison qual (getf join :left-width) (getf join :right-width))))
         (test (unless pair-test (bind-integer-row-comparison qual)))
         (build-left-p (getf join :build-left-p))
         (probe-width (when (member (getf join :type) '(:left :full)) (getf join :right-width)))
         (build-width (when (member (getf join :type) '(:right :full)) (getf join :left-width)))
         (metadata (and *query-plan-instrumentation-p* *cte-active-plan*
                        (gethash node (query-plan-metadata *cte-active-plan*))))
         (relations (hash-input-relations relations))
         (probe-key nil)
         (probe-node (third node))
         (build-node (fourth node))
         (probe nil)
         (build nil)
         (iterator nil))
    (unwind-protect
         (destructuring-bind (probe-slots build-slots types) (getf join :hash-keys)
           (setf probe-slots (bind-hash-input-keys probe-slots)
                 build-slots (bind-hash-input-keys build-slots))
           ;; A pure equality COUNT(*) needs the keys even for unmatched rows,
           ;; but neither side contributes any other data to the result.
           (let ((key-only-p (and count-only-p (null qual) (= 1 (length types))
                                  (integerp (aref probe-slots 0)) (integerp (aref build-slots 0))
                                  (not *datum-origin-capture*) (not *select-toast-slice-plan*))))
             (when build-left-p
               (rotatef probe-node build-node)
               (rotatef probe-slots build-slots)
               (rotatef probe-width build-width))
             (when (and (integerp (aref probe-slots 0)) (null probe-width) (not key-only-p) (eq (first probe-node) :seq-scan)
                        (not *query-plan-instrumentation-p*) (= 1 (length types))
                        (member (aref types 0) '(:uuid :int2 :int4 :int8)))
               (setf probe-key (make-hash-probe-key :slot (aref probe-slots 0))))
             (setf probe (make-hash-join-input probe-node relations (and key-only-p (aref probe-slots 0)) probe-key)
                   build (make-hash-join-input build-node relations (and key-only-p (aref build-slots 0))))
             (when build-length-projector (make-mapping-sql-iterator build build-length-projector))
             (setf iterator
                   (make-hash-join-iterator
                    probe build probe-slots build-slots types
                    :consume-pair consume-pair :probe-key probe-key :preserve-probe-width probe-width :preserve-build-width build-width :build-left-p build-left-p
                    :output-row (if pair-test :count-only
                                    (when (and (or reuse-row-p count-only-p) (or (null qual) test)
                                               (not *datum-origin-capture*))
                                      (make-array (+ (getf join :left-width) (getf join :right-width)))))
                    :estimated-build-bytes (getf join :estimated-build-bytes)
                    :estimated-build-rows (getf join :estimated-build-rows)
                    :stats (when metadata
                             (or (plan-node-metadata-hash-join-stats metadata)
                                 (setf (plan-node-metadata-hash-join-stats metadata) (make-hash-join-stats))))
                    :residual (or pair-test (when qual
                                              (lambda (row)
                                                (let ((matched (if test (funcall test row)
                                                                   (true-p (eval-expr qual row)))))
                                                  (when (and metadata (not matched))
                                                    (incf (plan-node-metadata-filtered-row-count metadata)))
                                                  matched))))))))
      (unless iterator
        (unwind-protect (close-sql-iterator probe)
          (close-sql-iterator build))))))

(defvar *from-item-prefix* nil
  "Captured values, origins and presence while constructing a dependent comma item.")

(defun lateral-point-probe-path (scan path key)
  "Reduce a single runtime equality to the parameter probe used by direct joins.
A range over a prefix or expression index may still need a heap filter.
Require the same plain column, type and outer value throughout the plan."
  (let* ((index (select-scan-path-index path))
         (range (select-scan-path-range path))
         (terms (and range (select-index-range-runtime-terms range)))
         (term (first terms))
         (qual (fifth scan))
         (column (if (eq (first (third qual)) :col) (third qual) (fourth qual)))
         (outer (if (eq column (third qual)) (fourth qual) (third qual))))
    (when (and term (null (rest terms)) (= 1 (select-index-range-equality-count range))
               (not (select-index-range-backward-p range))
               (not (index-has-expressions-p index))
               (null (rest (pg-index-columns index)))
               (eql (first (pg-index-columns index)) (second column))
               (eql (first term) (second column)) (equal (second term) "=")
               (equal (fifth term) qual) (equal (sixth term) outer)
               (equal (immediate-outer-column outer) key)
               (eq (expr-type column) (expr-type key))
               (eq (expr-type outer) (expr-type key)))
      (make-select-scan-path :kind :index-scan :index index :qual qual :parameter-expr key))))

(defun bind-join-index-key (table path key &optional text-sample)
  "Bind the column admitted by JOIN-PROBE-BINDING, as ExecIndexBuildScanKeys
binds runtime expressions. Read the current row on the first pull of each probe.
The reader owns one page or less of key scratch until its next call."
  (when (and (eq (first key) :col) (equal key (select-scan-path-parameter-expr path)))
    (let* ((scratch nil)
           (slot (1- (second key)))
           (value-type (expr-type key))
           (types (index-types (select-scan-path-index path) table))
           (sample (and (null (rest types)) (member (first types) '(:text :varchar)) text-sample)))
      (lambda (outer)
        (let* ((value (aref outer slot))
               (encoded (or (and sample (stringp value) (eq value (heap-text-sample-value sample))
                                 (encode-index-inline-text-key (heap-text-sample-octets sample) scratch))
                            (encode-select-parameter-key value value-type types scratch))))
          (when (and encoded (<= (length encoded) +blcksz+))
            (setf scratch encoded))
          encoded)))))

(defun bind-join-index-rescan (inner scan key relations text-sample)
  "Bind invariant lookup and projection metadata once, as in ExecReScanIndexScan.
Only use this for admitted single-parameter joins. The parent holds the outer
row until the inner probe ends. Each pull still uses the normal TID,
visibility, parking and cleanup paths. Instrumented plans need every node."
  (when (or *query-plan-instrumentation-p* *query-sort-project*
            (wire-text-slots-for-scan scan))
    (return-from bind-join-index-rescan nil))
  (let* ((relation (physical-scan-relation scan relations))
         (table (getf relation :table))
         (path (physical-scan-path scan relation))
         (lateral (unless (eq scan inner) (physical-scan-relation inner relations)))
         (input (and lateral (fourth inner)))
         (limit (when (eq (first input) :limit) (second input)))
         (project (if limit (third input) input))
         (probe (if lateral (lateral-point-probe-path scan path key) path)))
    (when (and probe (not (getf relation :join-order-base))
               (or (not lateral)
                   (and (getf lateral :lateral-dependent) (not (getf lateral :ordinality))
                        (or (null limit) (<= 0 limit +int8-max+)))))
      (let* ((reopen nil) (finish nil)
                          (columns (pg-class-columns table))
                          (template
                            (make-index-rescan-layout
                             :reader (make-canonical-heap-row-reader columns nil)
                             :presence (vector (ensure-select-source-identity (or lateral relation)))
                             :placement (when lateral (bind-slot-projection (second project)))
                             :text-sample text-sample :limit limit)))
        (lambda (environment origins outer-presence)
          (declare (ignore origins outer-presence))
          (let ((existing (and reopen (funcall reopen environment))))
            (if existing (values existing finish)
                ;; Buffered probes never use a key reader. Each fresh streaming
                ;; scan owns its key until close, even if another scan is open.
                (let ((layout template))
                  (when *iterator-index-scan-domain-p*
                    (setf layout (copy-index-rescan-layout template)
                          (index-rescan-layout-key-reader layout) (bind-join-index-key table probe key text-sample)))
                  (multiple-value-bind (iterator restart end-probe)
                      (make-select-index-scan-iterator
                       table probe *current-snapshot* relation relations environment
                       nil *select-toast-demand* nil
                       ;; Both join assembly and memo admission copy their input.
                       :row-destination (make-array (length columns)) :rescan layout :reusable-p t)
                    (setf reopen restart finish end-probe)
                    (values iterator finish))))))))))

(declaim (inline merge-key-compare))

(defun merge-key-compare (a b)
  "Compare non-NULL keys admitted by CHOOSE-INDEX-JOIN-ALTERNATIVE."
  (cond ((eql a b) 0)
        ((sql-uuid-p a) (sql-uuid-compare a b))
        ((< a b) -1)
        (t 1)))

(defun make-ordered-left-join-iterator (join left right reuse-row-p)
  "Merge ascending inputs, retaining the current preserved key group.
Like ExecMergeJoin, restore the group on repeated index keys. Keep the
first row directly and spool only additional rows of a matching group.
The ordered scan may stop as soon as the preserved input runs out."
  (multiple-value-bind (qualify mode extend) (bind-select-join-pair join reuse-row-p)
    (let ((left-slot (getf join :left-slot))
          (right-slot (getf join :right-slot))
          (nulls (make-array (getf join :right-width) :initial-element +null+))
          (left-row nil) (left-origins nil) (left-presence nil) (right-row nil) (right-origins nil) (right-presence nil)
          (started nil) (key nil) (group-first nil) (origins nil) (presence nil)
          (store nil) (reader nil) (rewind nil))
      (labels ((advance-left ()
                 (multiple-value-bind (row found o context p) (sql-iterator-next left)
                   (declare (ignore context))
                   (setf left-row (and found row) left-origins o left-presence p)))
               (advance-right ()
                 (loop
                   (multiple-value-bind (row found o context p) (sql-iterator-next right)
                     (declare (ignore context))
                     (setf right-row (and found row) right-origins o right-presence p)
                     (unless (and found (eq (aref row right-slot) +null+)) (return)))))
               (same-left ()
                 (and left-row (not (eq (aref left-row left-slot) +null+))
                      (zerop (merge-key-compare (aref left-row left-slot) key))))
               (compare-inputs ()
                 (let ((a (aref left-row left-slot))
                       (b (and right-row (aref right-row right-slot))))
                   (if (or (not right-row) (eq a +null+)) -1 (merge-key-compare a b))))
               (group-next ()
                 (when (same-left)
                   (multiple-value-prog1 (values left-row t left-origins nil left-presence)
                     (advance-left))))
               (mark-group ()
                 (setf key (aref left-row left-slot) group-first left-row origins left-origins presence left-presence)
                 (advance-left)
                 (when (same-left)
                   (setf store (make-query-replay-store (make-sql-iterator #'group-next)
                                                        (effective-query-work-memory-bytes) nil t))
                   (multiple-value-setq (reader rewind) (make-query-replay-reader store :rewind-p t :row-mode mode))))
               (clear-group ()
                 (when store (close-query-replay-store store))
                 (setf store nil reader nil rewind nil group-first nil origins nil presence nil))
               (emit (row o p)
                 (multiple-value-bind (joined combined sources) (funcall qualify row right-row o right-origins p right-presence t)
                   (values joined t combined nil sources)))
               (pull ()
                 (unless started
                   (advance-left)
                   (when left-row (advance-right))
                   (setf started t))
                 (loop
                   (cond
                     (group-first
                      (when reader
                        (multiple-value-bind (row found o context p) (sql-iterator-next reader)
                          (declare (ignore context))
                          (when found (return (emit row o p)))))
                      (advance-right)
                      (if (and right-row (zerop (merge-key-compare (aref right-row right-slot) key)))
                          (progn
                            (when rewind (funcall rewind))
                            (return (emit group-first origins presence)))
                          (clear-group)))
                     ((not left-row) (return))
                     (t (ecase (compare-inputs)
                          (-1 (return (multiple-value-prog1 (funcall extend left-row left-origins left-presence nulls nil)
                                        (advance-left))))
                          (1 (advance-right))
                          (0 (mark-group) (return (emit group-first origins presence)))))))))
        (make-sql-iterator
         #'pull
         (lambda ()
           (unwind-protect (clear-group)
             (unwind-protect (close-sql-iterator right) (close-sql-iterator left)))))))))

(defun make-physical-merge-iterator (node relations &optional reuse-row-p)
  (let ((left (make-physical-plan-iterator (third node) relations))
        (right nil) (ready nil))
    (unwind-protect
         (progn
           (let* ((scan (fourth node))
                  (relation (physical-scan-relation scan relations)))
             (setf right (if (or *query-plan-instrumentation-p* *datum-origin-capture*)
                             (make-physical-plan-iterator scan relations)
                             (make-physical-index-iterator scan relations relation
                                                           :scratch (list (make-array (getf relation :width)))))))
           (prog1 (make-ordered-left-join-iterator (second node) left right reuse-row-p)
             (setf ready t)))
      (unless ready
        (unwind-protect (close-sql-iterator right) (close-sql-iterator left))))))

(defun make-replayed-join-iterator (node relations metadata count-only-p reuse-row-p &optional reduce-inner)
  "Use one inner replay store for pulls, count probes and whole-scan reductions."
  (let* ((join (second node))
         (left-node (third node))
         (right-node (fourth node))
         (offsets (when (and count-only-p (eq (getf join :type) :inner)
                             (not *datum-origin-capture*))
                    (integer-join-key-offsets join (getf join :qual))))
         (probe (when offsets (make-count-join-probe :slot (car offsets)))))
    (make-nested-loop-iterator
     join (if probe
              (make-count-join-probe-iterator left-node relations probe)
              (make-physical-plan-iterator left-node relations))
     (make-physical-plan-iterator right-node relations)
     ;; COUNT consumes each match before the next pull.
     metadata count-only-p (or count-only-p reuse-row-p) probe
     (when (and (not *datum-origin-capture*) (member (first right-node) '(:seq-scan :index-scan)))
       (vector (ensure-select-source-identity (physical-scan-relation right-node relations))))
     reduce-inner)))

(defun make-physical-join-iterator (node relations &optional count-only-p reuse-row-p borrow-text-p)
  ;; Capture fresh outer parameters on a miss (cf. ExecReScanIndexScan).
  (let* ((join (second node))
         (metadata (and *query-plan-instrumentation-p* *cte-active-plan*
                        (gethash node (query-plan-metadata *cte-active-plan*))))
         (prefix (when (getf join :qual-prefix-width) *from-item-prefix*)))
    (if (physical-join-rescans-inner-p (second node) (fourth node))
        (multiple-value-bind (offset index-kind scan key) (join-probe-binding join (fourth node) relations)
          (let* ((admission (join-memo-admission-mode index-kind offset (third node) relations))
                 (reuse-scan-p (and offset reuse-row-p (not *query-plan-instrumentation-p*)
                                    (eq (first (third node)) :seq-scan)))
                 (text-sample (when (and reuse-scan-p borrow-text-p (eq index-kind :direct)
                                         (member (expr-type key) '(:text :varchar)))
                                (make-heap-text-sample))))
            (make-lateral-join-iterator
             join
             ;; The inner scan finishes before the next outer pull and the
             ;; memo owns retained keys. Only scalar consumers borrow rows.
             (if reuse-scan-p
                 (make-sequential-select-scan-iterator
                  (third node) relations (physical-scan-relation (third node) relations)
                  :reuse-row-p t
                  :text-sample text-sample)
                 (make-physical-plan-iterator (third node) relations))
             (or (and index-kind (bind-join-index-rescan (fourth node) scan key relations text-sample))
                 (lambda (environment origins presence)
                   (let* ((prefix-values (first prefix))
                          (*lateral-outer-environment* (if prefix-values
                                                           (concatenate 'vector prefix-values environment)
                                                           environment))
                          (*query-row-origins* (if prefix-values
                                                   (combine-select-join-origins
                                                    prefix-values (second prefix) environment origins nil)
                                                   origins))
                          (*query-row-presence* (if prefix-values
                                                    (combine-query-row-presence (third prefix) presence)
                                                    presence))
                          (*from-item-prefix* (when (getf join :from-item-boundary)
                                                (list environment origins presence))))
                     (values (make-physical-plan-iterator (fourth node) relations)))))
             metadata offset admission reuse-row-p)))
        (make-replayed-join-iterator node relations metadata count-only-p reuse-row-p))))
