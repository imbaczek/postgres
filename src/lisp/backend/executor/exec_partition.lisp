;;;; exec_partition.lisp -- RANGE scans in the ordinary SELECT plan domain.

(in-package #:pg)

(defun partition-scan-qual (child qual)
  "Translate just the index operand into leaf attribute numbers. The
filter above Append still evaluates the original parent expression."
  (when (member (first qual) '(:and :or))
    (let ((left (partition-scan-qual child (second qual)))
          (right (partition-scan-qual child (third qual))))
      (return-from partition-scan-qual
        (cond ((and left right) (list (first qual) left right))
              ((eq (first qual) :and) (or left right))))))
  (let ((column (trigram-qual-operands qual)))
    (when column
      (let ((attnum (partition-child-attnum (pg-class-partition-bound child) (second column))))
        (return-from partition-scan-qual (subst (list* :col attnum (cddr column)) column qual)))))
  (when (or (jsonb-column-literal qual) (planner-constant-filter-term qual))
    (let* ((position (cond ((eq (first qual) :is-null) 1)
                           ((eq (first (third qual)) :col) 2)
                           (t 3)))
           (column (nth position qual))
           (attnum (partition-child-attnum (pg-class-partition-bound child) (second column)))
           (local (copy-list qual)))
      (setf (nth position local) (list* :col attnum (cddr column)))
      local)))

(defun partition-member-path (child conjuncts)
  "Choose candidate paths per leaf as in set_append_rel_pathlist. A parent
index has no storage. Register and revalidate the selected leaf index
exactly like an ordinary heap scan. Never infer order across Append."
  (or (when (and conjuncts (pg-class-indexes child))
        (let ((terms (loop for qual in conjuncts
                           for local = (partition-scan-qual child qual)
                           when local collect local)))
          (when terms
            (with-write-lock
              (let ((indexes (table-indexes child nil
                                            (unless (or (rest terms) (eq :or (caar terms)))
                                              (complement #'btree-index-p)))))
                (when indexes (choose-filtered-scan-path child indexes terms nil)))))))
      (make-select-scan-path :kind :seq-scan)))

(defun partition-scan-member (source child conjuncts)
  "Keep the logical source identity and offsets of the parent. Each leaf
gets its own reader registration, physical row descriptor and TOAST files."
  (let ((spec (make-select-relation-spec (pg-class-name child) (getf source :alias)
                                         child (getf source :offset))))
    (setf (getf spec :identity) (ensure-select-source-identity source)
          (getf spec :path) (partition-member-path child conjuncts)
          (getf spec :partition-slots) (partition-leaf-slots child)
          (getf spec :environment-width) (getf source :environment-width)
          (getf spec :join-order-base) (getf source :join-order-base))
    spec))

(defun enabled-partition-mask (descriptor offset filter)
  "Use the same pruning setting and full-set default for scans and writes."
  (if (and filter (not (equal "off" (session-extra-setting-value "enable_partition_pruning"))))
      (partition-qual-mask descriptor offset filter)
      -1))

(defun partition-scan-members (parent offset filter)
  "Resolve only possibly matching leaves under one catalog read lock.
The caller registers the entire set, including the parent, before I/O.
Admission revalidates the captured identities so a changed parent requires
planning the leaf set again."
  (let* ((descriptor (pg-class-partitioning parent))
         (matches (enabled-partition-mask descriptor offset filter)))
    (with-catalog-read-lock
      ;; A changed parent invalidates this entire provisional plan at
      ;; admission. Avoid looking up names that could already be gone.
      (when (eq parent (lookup-table-by-name (pg-class-name parent)))
        (loop for bound across (partition-descriptor-ranges descriptor)
              for i from 0
              when (logbitp i matches)
                collect (partition-member-table bound))))))

(defun expand-partition-scans (prepared)
  "Keep all logical sources first, then append leaf scans for registration.
Rebasing a subquery adjusts their indexes like ordinary SeqScans. Only
prune on a single source. Null extension can make a WHERE clause true
after the join when no scanned row could have satisfied it."
  (let* ((relations (getf prepared :relations))
         (next (length relations))
         (leaves nil)
         (filter (unless (getf prepared :joins) (getf prepared :where)))
         (conjuncts (when (and (not *cte-pull-planning-p*) (null (rest relations)))
                      (where-conjuncts filter))))
    (loop for owner on relations
          for source = (car owner)
          for parent = (getf source :table)
          when (and parent (pg-class-partitioning parent))
            do (let* ((only (getf source :only))
                      (children (unless only (partition-scan-members parent (getf source :offset) filter)))
                      (arms (loop for child in children
                                  for leaf = (partition-scan-member source child conjuncts)
                                  do (push leaf leaves)
                                  collect (list nil (select-scan-plan-form next leaf (getf leaf :path) t))
                                  do (incf next))))
                 (setf (getf (car owner) :partition-append) (list :append arms nil parent only))))
    (append relations (nreverse leaves))))

(defun partition-subplans-removed (node)
  "ONLY excludes descendants by syntax. Report no pruning count for it."
  (when (and (eq (first node) :append) (fourth node) (not (fifth node)))
    (- (length (partition-descriptor-ranges (pg-class-partitioning (fourth node))))
       (length (second node)))))

(defvar *dml-partition-check* nil
  "Pre-grant generation check for parent writes and their input scans.
A non-NIL value means that admission can still restart the statement.")

(defmacro with-dml-plan-retry (&body body)
  "Limit a partition retry to the current mutation's initial admission.
A bound portal has already acquired its relations. Clear the check
before evaluating expressions, applying cascades or emitting output."
  (let ((check (gensym "CHECK-")))
    `(with-partition-plan-retry (,check)
       (let ((*dml-partition-check* #',check))
         ,@body))))

(defstruct partition-target
  "One physical leaf for a single statement. The counters record heap
changes, so a move contributes one delete here and one insert elsewhere."
  table slots toast toast-nodes conflict-presence
  (inserted 0) (updated 0) (deleted 0))

(defstruct partition-routing
  "SOURCES holds the leaves to visit, in scan order. TARGETS includes
possible destinations outside that set. Key by OID because the parent's
and child's copies of a bound can be distinct after recovery."
  parent sources targets
  (by-oid (make-hash-table :test #'eql)))

(defun known-insert-partitions (prepared descriptor)
  "Return the exact bounds for simple VALUES, or :ALL for dynamic inputs.
Only inspect assigned literals and already bound parameters whose stored
value cannot change during coercion. Defaults, volatile calls and errors
belong to the ordinary row loop after admission."
  (declare (special *query-parameter-values*))
  (let* ((key (partition-descriptor-attnum descriptor))
         (slot (position key (getf prepared :attnums)))
         (type (partition-descriptor-type descriptor))
         (rows (getf prepared :rows))
         (bounds nil)
         (seen nil))
    (unless (and slot rows (not (getf prepared :indirect-input-rows))
                 (or (eq type :int8)
                     (member (pg-column-typmod (aref (getf prepared :columns) (1- key))) '(-1 6))))
      (return-from known-insert-partitions :all))
    (when (rest rows) (setf seen (make-hash-table :test #'eq)))
    (dolist (row rows bounds)
      (let* ((assignment (nth slot row))
             (item (and (consp assignment)
                        (if (eq (first assignment) :assignment) (second assignment) assignment)))
             (value (cond ((eq (first item) :const) (second item))
                          ((bound-scan-parameter-p item)
                           (query-parameter-slot (second item) *query-parameter-values*))
                          (t (return-from known-insert-partitions :all)))))
        (unless (eq value +null+)
          (unless (index-key-value-fits-p value (expr-type item) type)
            (return-from known-insert-partitions :all))
          (let ((bound (find-range-partition descriptor value)))
            (when (and bound (not (and seen (gethash bound seen))))
              (when seen (setf (gethash bound seen) t))
              (push bound bounds))))))))

(defun update-sets-partition-key-p (descriptor prepared)
  (find (partition-descriptor-attnum descriptor) (getf prepared :sets)
        :key (lambda (item) (pg-column-attnum (car item)))))

(defun partition-leaf-assignments (slots sets)
  "Keep the parent's default and the analyzed expression. Only the
destination attribute number changes. Heap and TOAST updates inspect
these same numbers to decide which physical values can be reused."
  (if slots
      (loop for (column . expression) in sets
            for copy = (copy-pg-column column)
            do (setf (pg-column-attnum copy) (1+ (svref slots (1- (pg-column-attnum column)))))
            collect (cons copy expression))
      sets))

(defun reparented-update-p (routing prepared)
  "An UPDATE bound before DETACH can still visit a leaf since attached
to another parent. That parent's partition key can be any column. Use
the scalar check and allow moves through the original parent."
  (and (getf prepared :bound-dml-sources)
       (eq :update (getf prepared :dml-type))
       (loop with oid = (pg-class-oid (partition-routing-parent routing))
             for source in (partition-routing-sources routing)
             for bound = (pg-class-partition-bound (partition-target-table source))
               thereis (and bound (not (eql oid (partition-bound-parent-oid bound)))))))

(defun partition-update-mode (routing prepared)
  "Classify the target set once. Speculative projection must not run a
destination CHECK or referential action. Simple moves may claim one
page at a time, and key-preserving batches can span several pages."
  (when (reparented-update-p routing prepared) (return-from partition-update-mode :scalar))
  (when (update-sets-partition-key-p (pg-class-partitioning (partition-routing-parent routing)) prepared)
    (if (loop for target in (partition-routing-targets routing)
              for table = (partition-target-table target)
                thereis (or (partition-target-slots target) (pg-class-checks table) (pg-class-foreign-keys table)))
        :scalar
        :move)))

(defun partition-write-bounds (prepared descriptor)
  "Return the possible write destinations and a mask of scanned leaves.
UPDATE can read one leaf and insert into any other. DELETE and updates
that preserve the key need only their possible sources."
  (when (eq (getf prepared :dml-type) :insert)
    (return-from partition-write-bounds (values (known-insert-partitions prepared descriptor) 0)))
  (let* ((bound (getf prepared :bound-dml-sources))
         (scan (if (or bound (getf prepared :only)) 0
                   (enabled-partition-mask descriptor 0 (getf prepared :where))))
         (move (and (if bound (plusp (length bound)) (not (zerop scan)))
                    (update-sets-partition-key-p descriptor prepared))))
    (values (if move :all :scanned) scan)))

(defvar *active-dml-target-oids* nil
  "Tables being modified by this command or an enclosing SQL command.")

(defun check-dml-target-idle (table)
  "A dormant scan can survive additive DDL. Writes already underway
in this backend must retain the same destination set through completion."
  (when (member (pg-class-oid table) *active-dml-target-oids*)
    (ereport "55006" "relation ~s is in use by a write" (pg-class-name table))))

(defun bound-partition-table (table)
  "Resolve a bound portal's logical parent after same-session partition DDL.
The name or membership may differ. The plan retains its exact leaf scans."
  (let ((before (pg-class-partitioning table)))
    (if before
        (with-catalog-read-lock
          (let* ((current (require-range-parent (admitted-partition-table table)))
                 (after (pg-class-partitioning current)))
            (unless (and (eq (pg-class-columns table) (pg-class-columns current))
                         (eql (pg-class-row-type-oid table) (pg-class-row-type-oid current))
                         (eql (partition-descriptor-attnum before) (partition-descriptor-attnum after))
                         (eq (partition-descriptor-type before) (partition-descriptor-type after)))
              (ereport "0A000" "partitioned table ~s changed after Bind" (pg-class-name table)))
            current))
        table)))

(defun prepare-partition-routing (prepared parent)
  "Capture the target set before attempting one grant for the entire DML.
A saved scan list can include a leaf since detached in this session.
Keep physical TIDs and row counts local to each target."
  (let ((descriptor (pg-class-partitioning parent)))
    (when descriptor
      (multiple-value-bind (destinations scan) (partition-write-bounds prepared descriptor)
        (let ((routing (make-partition-routing :parent parent)))
          (flet ((include (table source-p &optional (slots (partition-leaf-slots table)))
                   (let* ((toast (pg-class-toast table))
                          (target (make-partition-target :table table :slots slots :toast toast
                                                         :toast-nodes (toast-storage-nodes toast))))
                     (setf (gethash (pg-class-oid table) (partition-routing-by-oid routing)) target)
                     (push target (partition-routing-targets routing))
                     (when source-p (push target (partition-routing-sources routing))))))
            (with-catalog-read-lock
              (when *dml-partition-check* (funcall *dml-partition-check*))
              (ensure-current-table parent)
              (cond
                ((listp destinations)
                 (dolist (bound destinations) (include (partition-member-table bound) nil)))
                ((getf prepared :bound-dml-sources)
                 (loop for source across (getf prepared :bound-dml-sources)
                       do (include (admitted-partition-table source) t (partition-leaf-slots source)))
                 (when (or (eq destinations :all) (reparented-update-p routing prepared))
                   (loop for bound across (partition-descriptor-ranges descriptor)
                         unless (gethash (partition-bound-oid bound) (partition-routing-by-oid routing))
                           do (include (partition-member-table bound) nil))))
                (t
                 (loop for bound across (partition-descriptor-ranges descriptor)
                       for i from 0
                       for source-p = (logbitp i scan)
                       when (or source-p (eq destinations :all))
                         do (include (partition-member-table bound) source-p))))))
          (setf (partition-routing-sources routing) (nreverse (partition-routing-sources routing)))
          routing)))))

(defun route-partition-row (routing row)
  "Route a fully assigned row. Report a gap or NULL before checking
destination constraints, as ExecFindPartition does."
  (let* ((parent (partition-routing-parent routing))
         (descriptor (pg-class-partitioning parent))
         (key (aref row (1- (partition-descriptor-attnum descriptor))))
         (bound (find-range-partition descriptor key)))
    (unless bound
      (ereport "23514" "no partition of relation ~s found for row" (pg-class-name parent)))
    (or (gethash (partition-bound-oid bound) (partition-routing-by-oid routing))
        (error "partition routing selected an unregistered leaf"))))

(defvar *partition-routing* nil
  "Target set of the current DML command, NIL for an ordinary heap.")

(defun routine-partition-readers (prepared)
  "Register logical parents opened during SQL function analysis. The
function body admits its own leaves with its actual parameter values."
  (loop for parent in (getf prepared :routine-partition-reads)
        collect (list* :path (make-select-scan-path :kind :seq-scan)
                       (make-select-relation-spec (pg-class-name parent) nil parent 0))))

(defun partition-write-readers (targets)
  "Register leaf TOAST files as readers. Acquire the individual index
leases on demand so unrelated destinations never enlarge a scan's domain."
  (loop for target in targets append (partition-target-toast-nodes target)))

(defun validate-partition-targets (targets)
  (dolist (target targets)
    (let ((table (ensure-current-table (partition-target-table target))))
      (unless (toast-storage-current-p table (partition-target-toast target)
                                       (partition-target-toast-nodes target))
        (ereport "0A000" "partition TOAST storage changed during query planning")))))

(defun bind-dml-portal-relations (prepared xid)
  "Retain the scan set, including an empty one, for Execute. Resolve
destination-only leaves again there. A savepoint may have discarded
storage created after Bind."
  (declare (special *query-executor-tables*))
  (multiple-value-bind (table node reader relations domain routing)
      (register-dml-subquery-relations prepared xid)
    (declare (ignore node reader domain))
    (cond
      ((or routing (some #'partition-scan-spec-p relations))
       (let ((sources (map 'vector #'partition-target-table
                           (when routing (partition-routing-sources routing)))))
         (push table *query-executor-tables*)
         (loop for source across sources do (push source *query-executor-tables*))
         (dolist (spec relations)
           (when (select-relation-needs-gate-p spec)
             (push (getf spec :table) *query-executor-tables*)))
         (list* :bound-dml-sources sources prepared)))
      (t prepared))))

(defun checked-insert-target (table values &optional compressed)
  "Route after coercion and defaults. Convert to physical order before
checking the destination's constraints, including any local restrictions."
  (let* ((target (when (pg-class-partitioning table) (route-partition-row *partition-routing* values)))
         (destination (if target (partition-target-table target) table))
         (columns (pg-class-columns destination))
         (slots (and target (partition-target-slots target)))
         (physical (partition-child-row slots (length columns) values)))
    (check-not-null physical columns)
    (check-table-constraints destination physical)
    (values destination target physical (partition-child-row slots (length columns) compressed nil))))

(defun note-partition-changes (routing)
  (dolist (target (partition-routing-targets routing))
    (note-maintenance-changes (pg-class-relfilenode (partition-target-table target))
                              (partition-target-inserted target)
                              (partition-target-updated target)
                              (partition-target-deleted target))))
