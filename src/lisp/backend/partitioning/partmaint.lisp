;;;; partmaint.lisp -- Pure RANGE maintenance planning and SQL preview.
(in-package #:pg)

(defparameter +partition-maintenance-int8-fields+
  '(("lower_bound" :int8) ("upper_bound" :int8) ("partition_name" :name)
    ("action" :text) ("related_relation" :regclass)))
(defparameter +partition-maintenance-timestamp-fields+
  '(("lower_bound" :timestamp) ("upper_bound" :timestamp) ("partition_name" :name)
    ("action" :text) ("related_relation" :regclass)))
(defparameter +partition-maintenance-timestamptz-fields+
  '(("lower_bound" :timestamptz) ("upper_bound" :timestamptz) ("partition_name" :name)
    ("action" :text) ("related_relation" :regclass)))

(defun partition-maintenance-stride (type stride)
  "Normalize the positive policy stride without conflating months with days."
  (if (eq type :int8)
      (progn
        (unless (and (typep stride '(signed-byte 64)) (plusp stride))
          (ereport "22023" "bigint partition stride must be positive"))
        (values :fixed stride))
      (progn
        (unless (and (typep stride 'sql-interval)
                     (not (sql-interval-infinity-sign stride)))
          (ereport "22023" "partition interval must be finite"))
        (let ((months (sql-interval-months stride))
              (fixed (+ (* (sql-interval-days stride) +sql-microseconds-per-day+)
                        (sql-interval-microseconds stride))))
          (cond ((and (plusp months)
                      (zerop (sql-interval-days stride))
                      (zerop (sql-interval-microseconds stride)))
                 (values :months months))
                ((and (zerop months) (plusp fixed)) (values :fixed fixed))
                (t (ereport "22023" "partition interval must be positive and use either whole months or fixed time")))))))

(defun partition-maintenance-boundary (type origin kind stride index)
  "Compute every boundary from the origin; repeated month addition drifts at month end."
  (let ((value (if (eq kind :months)
                   (sql-timestamp-add-interval
                    origin (make-sql-interval (* index stride) 0 0) nil)
                   (+ origin (* index stride)))))
    (unless (and (typep value '(signed-byte 64))
                 (or (eq type :int8)
                     (<= -211813488000000000 value 9223371331199999999)))
      (ereport "22008" "partition boundary out of range"))
    value))

(defun partition-maintenance-index (type origin kind stride as-of)
  "Find AS-OF's cell with floor division or anchored calendar months.
  C timestamp_bin defines fixed-span rounding but rejects month strides."
  (if (eq kind :fixed)
      (floor (- as-of origin) stride)
      (flet ((month-number (timestamp)
               (multiple-value-bind (year month)
                   (sql-julian-to-date
                    (+ (sql-timestamp-to-date timestamp)
                       +postgres-epoch-julian-day+))
                 (+ (* year 12) month))))
        (let ((guess (floor (- (month-number as-of) (month-number origin)) stride)))
          ;; A month boundary outside the finite domain is still ordered
          ;; relative to every finite AS-OF value.
          (if (handler-case
                  (< as-of (partition-maintenance-boundary
                            type origin kind stride guess))
                (pg-error (condition)
                  (if (string= (pg-error-sqlstate condition) "22008")
                      (plusp guess)
                      (error condition))))
              (1- guess)
              guess)))))

(defun partition-maintenance-name (parent-oid lower)
  "Name a missing interval from immutable identities, independent of parent rename."
  (format nil "p~d_~a~d" parent-oid (if (minusp lower) "n" "p") (abs lower)))

(defun partition-maintenance-finite-datum-p (type datum)
  "Recognize a RANGE key value, excluding SQL timestamp infinities."
  (and (typep datum '(signed-byte 64))
       (or (eq type :int8)
           (<= -211813488000000000 datum 9223371331199999999))))

(defun partition-maintenance-targets (descriptor origin stride horizon as-of &optional (typmod -1))
  "Return the current half-open grid cell and HORIZON following cells.
  The source descriptor is immutable; no catalog access or wall clock is used."
  (let ((type (partition-descriptor-type descriptor)))
    (unless (and (typep horizon '(integer 0 128))
                 (partition-maintenance-finite-datum-p type origin)
                 (partition-maintenance-finite-datum-p type as-of))
      (ereport "22023" "invalid partition maintenance origin, clock or horizon"))
    (multiple-value-bind (kind amount) (partition-maintenance-stride type stride)
      (let* ((first (partition-maintenance-index type origin kind amount as-of))
             (lower (partition-maintenance-boundary type origin kind amount first)))
        (unless (or (eq type :int8)
                    (= lower (sql-time-adjust-typmod lower typmod)))
          (ereport "22008" "partition grid is not representable by key precision"))
        (loop for index from first to (+ first horizon)
              for upper = (partition-maintenance-boundary type origin kind amount (1+ index))
              do (unless (and (< lower upper)
                              (or (eq type :int8)
                                  (= upper (sql-time-adjust-typmod upper typmod))))
                   (ereport "22008" "partition grid is not representable by key precision"))
              collect (vector lower upper
                              (partition-maintenance-name
                               (partition-descriptor-parent-oid descriptor) lower))
              do (setf lower upper))))))

(defun partition-maintenance-diff (descriptor targets occupants)
  "Classify desired cells against one captured descriptor and name occupancy map."
  (let ((ranges (partition-descriptor-ranges descriptor)))
    (loop for target in targets
          for lower = (aref target 0)
          for upper = (aref target 1)
          for name = (aref target 2)
          for start = (max 0 (1- (range-lower-bounds-through ranges lower)))
          for overlap = (loop for position from start below (length ranges)
                              for bound = (aref ranges position)
                              while (partition-datum< (partition-bound-lower bound) upper)
                              when (partition-datum< lower (partition-bound-upper bound))
                                return bound)
          for exact = (and overlap
                           (eql lower (partition-bound-lower overlap))
                           (eql upper (partition-bound-upper overlap)))
          for occupant = (gethash name occupants)
          collect (vector lower upper
                          (if exact (partition-bound-name overlap) name)
                          (cond (exact "present")
                                (overlap "overlap")
                                (occupant "name_conflict")
                                (t "create"))
                          (cond (overlap (partition-bound-oid overlap))
                                (occupant occupant)
                                (t +null+))))))

(defun partition-maintenance-name-occupant (name database &optional committed-p)
  "Use the same occupancy rule as staged partition DDL, including a committed
  sequence whose DROP has not committed. Return its OID for the preview."
  (let* ((transaction (and (not committed-p) *backend*
                           (backend-catalog-transaction *backend*)))
         (relation (if transaction
                       (staged-relation-name-in-use-p transaction name)
                       (relation-name-in-use-p database name))))
    (etypecase relation
      (null nil)
      (pg-class (pg-class-oid relation))
      (pg-index (pg-index-oid relation))
      (pg-sequence (pg-sequence-oid relation)))))

(defun partition-maintenance-captured-plan (parent origin stride horizon as-of
                                            &optional (database (current-database)) committed-p)
  "Classify a grid using the parent descriptor and namespace from one catalog snapshot."
  (let* ((descriptor (pg-class-partitioning parent))
         (typmod (pg-column-typmod
                  (aref (pg-class-columns parent)
                        (1- (partition-descriptor-attnum descriptor)))))
         (targets (partition-maintenance-targets descriptor origin stride horizon as-of typmod))
         (occupants (make-hash-table :test #'equal)))
    (dolist (target targets)
      (setf (gethash (aref target 2) occupants)
            (partition-maintenance-name-occupant (aref target 2) database committed-p)))
    (partition-maintenance-diff descriptor targets occupants)))

(defun make-partition-maintenance-plan-iterator (parent-oid origin stride horizon as-of expected-type)
  "Preview actions from one catalog snapshot; execution replans after DDL admission."
  (when (some (lambda (value) (eq value +null+))
              (list parent-oid origin stride horizon as-of))
    (return-from make-partition-maintenance-plan-iterator (lambda () (values nil nil))))
  (multiple-value-bind (fields rows)
      (with-catalog-read-lock
        (let* ((parent (find-table-by-oid parent-oid))
               (descriptor (and parent (pg-class-partitioning parent))))
          (unless descriptor
            (ereport "42P17" "relation is not a RANGE partitioned table"))
          (let ((type (partition-descriptor-type descriptor)))
            (unless (and (eq type expected-type)
                         (typep stride (if (eq type :int8) 'integer 'sql-interval)))
              (ereport "42804" "partition preview arguments do not match the key type"))
            (values (ecase type
                      (:int8 +partition-maintenance-int8-fields+)
                      (:timestamp +partition-maintenance-timestamp-fields+)
                      (:timestamptz +partition-maintenance-timestamptz-fields+))
                    (partition-maintenance-captured-plan
                     parent origin stride horizon as-of)))))
    (make-status-record-iterator fields rows)))

(defun make-partition-maintenance-int8-plan-iterator (parent-oid origin stride horizon as-of)
  (make-partition-maintenance-plan-iterator parent-oid origin stride horizon as-of :int8))

(defun make-partition-maintenance-timestamp-plan-iterator (parent-oid origin stride horizon as-of)
  (make-partition-maintenance-plan-iterator parent-oid origin stride horizon as-of :timestamp))

(defun make-partition-maintenance-timestamptz-plan-iterator (parent-oid origin stride horizon as-of)
  (make-partition-maintenance-plan-iterator parent-oid origin stride horizon as-of :timestamptz))

(defun partition-maintenance-parent (oid expected-type)
  "Resolve a transaction-visible RANGE parent by OID before or after its DDL gate."
  (let* ((parent (find-table-by-oid oid))
         (descriptor (and parent (pg-class-partitioning parent))))
    (unless descriptor
      (ereport "42P17" "relation is not a RANGE partitioned table"))
    (when (and expected-type
               (not (eq (partition-descriptor-type descriptor) expected-type)))
      (ereport "42804" "partition maintenance arguments do not match the key type"))
    parent))

(defun partition-maintenance-policy-interval (policy)
  "Rebuild the SQL interval accepted by the shared anchored grid planner."
  (if (eq (partition-maintenance-policy-key-type policy) :int8)
      (partition-maintenance-policy-stride policy)
      (if (eq (partition-maintenance-policy-stride-kind policy) :months)
          (make-sql-interval (partition-maintenance-policy-stride policy) 0 0)
          (make-sql-interval 0 0 (partition-maintenance-policy-stride policy)))))

(defun stage-partition-maintenance-policy (transaction parent policy)
  "Publish one immutable policy revision in the caller's catalog transaction.
  The caller holds the parent relation gate and catalog write lock, so the class
  definition revision and policy revision enter one replacement descriptor."
  (admit-staged-catalog-change transaction)
  (admit-partition-ddl transaction)
  (let ((replacement (copy-pg-class parent)))
    (setf (pg-class-definition-revision replacement)
          (1+ (pg-class-definition-revision parent))
          (pg-class-partition-maintenance-policy replacement) policy)
    (catalog-transaction-stage transaction :table (pg-class-name parent) replacement))
  (partition-maintenance-policy-revision policy))

(defun revise-partition-maintenance-policy
    (old &key
           (retention-count (partition-maintenance-policy-retention-count old))
           (retention-action (partition-maintenance-policy-retention-action old))
           (automatic-p (partition-maintenance-policy-automatic-p old)))
  "Build a new immutable policy revision. COPY cannot update read-only slots."
  (make-partition-maintenance-policy
   :parent-oid (partition-maintenance-policy-parent-oid old)
   :key-type (partition-maintenance-policy-key-type old)
   :origin (partition-maintenance-policy-origin old)
   :stride-kind (partition-maintenance-policy-stride-kind old)
   :stride (partition-maintenance-policy-stride old)
   :horizon (partition-maintenance-policy-horizon old)
   :retention-count retention-count
   :retention-action retention-action
   :automatic-p automatic-p
   :enabled-p (partition-maintenance-policy-enabled-p old)
   :revision (1+ (partition-maintenance-policy-revision old))))

(defun configure-partition-maintenance (parent-oid origin stride horizon expected-type)
  "Stage one policy revision on the parent. Caller owns commit and rollback."
  (when (some (lambda (value) (eq value +null+))
              (list parent-oid origin stride horizon))
    (return-from configure-partition-maintenance +null+))
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot configure partition maintenance in a read-only transaction"))
  (let* ((transaction (begin-catalog-ddl))
         (parent (with-catalog-read-lock
                   (partition-maintenance-parent parent-oid expected-type))))
    (acquire-transaction-relation-locks (partition-ddl-nodes parent))
    (with-write-catalog-locks
      (setf parent (partition-maintenance-parent parent-oid expected-type))
      (let* ((descriptor (pg-class-partitioning parent))
             (old (pg-class-partition-maintenance-policy parent))
             (revision (1+ (if old (partition-maintenance-policy-revision old) 0))))
        (unless (or (and (eq expected-type :int8) (integerp stride))
                    (and (member expected-type '(:timestamp :timestamptz))
                         (typep stride 'sql-interval)))
          (ereport "42804" "partition maintenance stride has the wrong type"))
        (multiple-value-bind (kind amount)
            (partition-maintenance-stride expected-type stride)
          (when (and old (partition-maintenance-policy-automatic-p old)
                     (not (automatic-partition-stride-supported-p
                           expected-type kind amount)))
            (ereport "22023" "automatic partition stride must be at least one minute"))
          (let ((typmod (pg-column-typmod
                         (aref (pg-class-columns parent)
                               (1- (partition-descriptor-attnum descriptor))))))
            (partition-maintenance-targets descriptor origin stride horizon origin typmod))
          (stage-partition-maintenance-policy
           transaction parent
           (make-partition-maintenance-policy
            :parent-oid parent-oid :key-type expected-type :origin origin
            :stride-kind kind :stride amount :horizon horizon
            :retention-count (and old (partition-maintenance-policy-retention-count old))
            :retention-action (and old (partition-maintenance-policy-retention-action old))
            :automatic-p (and old (partition-maintenance-policy-automatic-p old))
            :enabled-p (if old (partition-maintenance-policy-enabled-p old) t)
            :revision revision)))))))

(defun configure-partition-maintenance-int8 (parent-oid origin stride horizon)
  (configure-partition-maintenance parent-oid origin stride horizon :int8))

(defun configure-partition-maintenance-timestamp (parent-oid origin stride horizon)
  (configure-partition-maintenance parent-oid origin stride horizon :timestamp))

(defun configure-partition-maintenance-timestamptz (parent-oid origin stride horizon)
  (configure-partition-maintenance parent-oid origin stride horizon :timestamptz))

(defun partition-maintenance-policy-plan (parent policy as-of
                                          &optional (database (current-database)) committed-p)
  "Classify a durable policy using the shared preview planner."
  (partition-maintenance-captured-plan
   parent (partition-maintenance-policy-origin policy)
   (partition-maintenance-policy-interval policy)
   (partition-maintenance-policy-horizon policy) as-of database committed-p))

(defun run-partition-maintenance (parent-oid as-of max-actions expected-type
                                  &optional expected-auto-revision)
  "Stage at most MAX-ACTIONS missing leaves inside the caller's transaction.
The parent gate replans descriptor drift after admission, then covers each action.
The DDL stager rechecks names and bounds; a failure leaves rollback with the caller."
  (when (some (lambda (value) (eq value +null+))
              (list parent-oid as-of max-actions))
    (return-from run-partition-maintenance +null+))
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot run partition maintenance in a read-only transaction"))
  (unless (typep max-actions '(integer 1 129))
    (ereport "22023" "partition maintenance max_actions must be between 1 and 129"))
  (let* ((transaction (begin-catalog-ddl))
         (parent (with-catalog-read-lock
                   (partition-maintenance-parent parent-oid expected-type))))
    (acquire-transaction-relation-locks (partition-ddl-nodes parent))
    (multiple-value-bind (plan revision generation)
        (with-catalog-read-lock
          (setf parent (partition-maintenance-parent parent-oid expected-type))
          (let ((policy (pg-class-partition-maintenance-policy parent)))
            (unless (and policy
                         (= (partition-maintenance-policy-parent-oid policy) parent-oid)
                         (eq (partition-maintenance-policy-key-type policy) expected-type))
              (ereport "55000" "partition maintenance policy is not configured"))
            (when (and expected-auto-revision
                       (not (and (partition-maintenance-policy-automatic-p policy)
                                 (= expected-auto-revision
                                    (partition-maintenance-policy-revision policy)))))
              (ereport "40001" "automatic partition maintenance policy changed"))
            (unless (partition-maintenance-policy-enabled-p policy)
              (return-from run-partition-maintenance 0))
            (values (partition-maintenance-policy-plan parent policy as-of)
                    (partition-maintenance-policy-revision policy)
                    (partition-descriptor-generation (pg-class-partitioning parent)))))
      (let ((created 0))
        (dolist (row plan created)
          (when (= created max-actions)
            (return created))
          (let ((action (aref row 3)))
            (cond
              ((string= action "present"))
              ((string= action "overlap")
               (ereport "42P17" "planned partition range overlaps an existing leaf"))
              ((string= action "name_conflict")
               (ereport "42P07" "planned partition name ~s is already in use" (aref row 2)))
              ((string= action "create")
               (setf parent (with-catalog-read-lock
                              (partition-maintenance-parent parent-oid expected-type)))
               (unless (and (= generation (partition-descriptor-generation
                                           (pg-class-partitioning parent)))
                            (= revision (partition-maintenance-policy-revision
                                         (pg-class-partition-maintenance-policy parent))))
                 (ereport "40001" "partition maintenance parent changed during execution"))
               (let ((child (stage-create-partition
                             transaction parent (aref row 2)
                             (list (aref row 0) (aref row 1)) :cooked-p t)))
                 (when expected-auto-revision
                   (setf (pg-class-partition-autoanalyze-pending-p child) t)))
               (incf generation)
               (incf created)))))))))

(defun run-partition-maintenance-int8 (parent-oid as-of max-actions)
  (run-partition-maintenance parent-oid as-of max-actions :int8))

(defun run-partition-maintenance-timestamp (parent-oid as-of max-actions)
  (run-partition-maintenance parent-oid as-of max-actions :timestamp))

(defun run-partition-maintenance-timestamptz (parent-oid as-of max-actions)
  (run-partition-maintenance parent-oid as-of max-actions :timestamptz))

(defparameter +partition-retention-result-fields+
  '(("child_oid" :oid) ("bound" :text) ("action" :text)))

(defun configure-partition-retention (parent-oid keep-previous action)
  "Stage a retention revision; NONE clears retention without changing the grid."
  (when (some (lambda (value) (eq value +null+))
              (list parent-oid keep-previous action))
    (return-from configure-partition-retention +null+))
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot configure partition retention in a read-only transaction"))
  (unless (and (typep keep-previous '(integer 0 2147483647))
               (stringp action)
               (member (string-downcase action) '("detach" "drop" "none") :test #'string=))
    (ereport "22023" "retention requires nonnegative keep_previous and detach, drop or none"))
  (let* ((transaction (begin-catalog-ddl))
         (parent (with-catalog-read-lock
                   (partition-maintenance-parent parent-oid nil)))
         (mode (string-downcase action)))
    (acquire-transaction-relation-locks (partition-ddl-nodes parent))
    (with-write-catalog-locks
      (setf parent (partition-maintenance-parent parent-oid nil))
      (let ((old (pg-class-partition-maintenance-policy parent)))
        (unless old
          (ereport "55000" "partition maintenance policy is not configured"))
        (stage-partition-maintenance-policy
         transaction parent
         (revise-partition-maintenance-policy
          old
          :retention-count (unless (string= mode "none") keep-previous)
          :retention-action (cond ((string= mode "detach") :detach)
                                  ((string= mode "drop") :drop))))))))

(defun configure-partition-automation (parent-oid automatic-p)
  "Stage one automatic-dispatch revision without changing the grid or retention."
  (when (or (eq parent-oid +null+) (eq automatic-p +null+))
    (return-from configure-partition-automation +null+))
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot configure partition automation in a read-only transaction"))
  (unless (member automatic-p '(nil t))
    (ereport "22023" "partition automation requires a boolean"))
  (let* ((transaction (begin-catalog-ddl))
         (parent (with-catalog-read-lock
                   (partition-maintenance-parent parent-oid nil))))
    (acquire-transaction-relation-locks (partition-ddl-nodes parent))
    (with-write-catalog-locks
      (setf parent (partition-maintenance-parent parent-oid nil))
      (let ((old (pg-class-partition-maintenance-policy parent)))
        (unless old
          (ereport "55000" "partition maintenance policy is not configured"))
        (when (and automatic-p
                   (not (automatic-partition-stride-supported-p
                         (partition-maintenance-policy-key-type old)
                         (partition-maintenance-policy-stride-kind old)
                         (partition-maintenance-policy-stride old))))
          (ereport "22023" "automatic partition stride must be at least one minute"))
        (stage-partition-maintenance-policy
         transaction parent
         (revise-partition-maintenance-policy
          old :automatic-p automatic-p))))))

(defun partition-retention-cutoff (type origin kind stride index)
  "Return NIL when a historical cutoff precedes the key type's domain."
  (if (eq kind :fixed)
      (let ((value (+ origin (* index stride))))
        (when (<= (if (eq type :int8) +int8-min+ -211813488000000000)
                  value
                  (if (eq type :int8) +int8-max+ 9223371331199999999))
          value))
      (flet ((month-number (timestamp)
               (multiple-value-bind (year month)
                   (sql-julian-to-date
                    (+ (sql-timestamp-to-date timestamp)
                       +postgres-epoch-julian-day+))
                 (+ (* year 12) month))))
        ;; A calendar month before the finite domain cannot own a child
        ;; upper bound, so no timestamp arithmetic is needed for it.
        (when (>= (+ (month-number origin) (* index stride))
                  (month-number -211813488000000000))
          (handler-case
              (partition-maintenance-boundary type origin kind stride index)
            (pg-error (condition)
              (if (string= (pg-error-sqlstate condition) "22008")
                  nil
                  (error condition))))))))

(defun partition-retention-targets (descriptor policy as-of max-actions)
  "Select complete historical bounds by anchored grid cutoff, oldest first."
  (let* ((type (partition-descriptor-type descriptor))
         (origin (partition-maintenance-policy-origin policy))
         (kind (partition-maintenance-policy-stride-kind policy))
         (stride (partition-maintenance-policy-stride policy)))
    (unless (partition-maintenance-finite-datum-p type as-of)
      (ereport "22023" "partition retention clock must be finite"))
    (let* ((index (partition-maintenance-index type origin kind stride as-of))
           (cutoff (partition-retention-cutoff
                    type origin kind stride
                    (- index (partition-maintenance-policy-retention-count policy)))))
      (when cutoff
        (loop for bound across (partition-descriptor-ranges descriptor)
              for upper = (partition-bound-upper bound)
              while (and (integerp upper) (<= upper cutoff))
              repeat max-actions
              collect bound)))))

(defun partition-retention-snapshot (parent-oid as-of max-actions expected-type)
  "Capture a bounded policy plan and its child identities under one catalog lock."
  (let* ((parent (partition-maintenance-parent parent-oid expected-type))
         (policy (pg-class-partition-maintenance-policy parent))
         (descriptor (pg-class-partitioning parent)))
    (unless (partition-maintenance-finite-datum-p expected-type as-of)
      (ereport "22023" "partition retention clock must be finite"))
    (unless (and policy
                 (= (partition-maintenance-policy-parent-oid policy) parent-oid))
      (ereport "55000" "partition maintenance policy is not configured"))
    (let ((bounds (when (and (partition-maintenance-policy-enabled-p policy)
                             (partition-maintenance-policy-retention-count policy))
                    (partition-retention-targets descriptor policy as-of max-actions))))
      (values bounds
              (partition-maintenance-policy-revision policy)
              (partition-descriptor-generation descriptor)
              (partition-maintenance-policy-retention-action policy)
              (mapcar #'partition-member-table bounds)))))

(defun admit-partition-retention-batch (parent-oid as-of max-actions expected-type
                                        &optional expected-auto-revision)
  "Retry stale child identities while granting parent and leaf locks together.
  A concurrent batch can remove a captured child before admission; withdrawing
  this attempt's gates lets the next capture choose the remaining bounds."
  (let ((checkpoint (capture-savepoint-relation-access *backend*)))
    (loop repeat 16
          do (block retry
               (multiple-value-bind (bounds revision generation action children)
                   (with-catalog-read-lock
                     (partition-retention-snapshot
                      parent-oid as-of max-actions expected-type))
                 (handler-case
                     (if children
                         (let ((tables (lock-table-families children :include-parents t)))
                           (setf children
                                 (mapcar (lambda (child)
                                           (or (find (pg-class-oid child) tables
                                                     :key #'pg-class-oid)
                                               (ereport "40001" "partition child changed during admission")))
                                         children)))
                         (acquire-transaction-relation-locks
                          (with-catalog-read-lock
                            (partition-ddl-nodes
                             (partition-maintenance-parent parent-oid expected-type)))))
                   (pg-error (condition)
                     (unless (member (pg-error-sqlstate condition)
                                     '("42P01" "40001") :test #'string=)
                       (error condition))
                     (restore-savepoint-relation-access *backend* checkpoint)
                     (check-for-interrupts)
                     (return-from retry nil)))
                 (multiple-value-bind (parent current-p)
                     (with-catalog-read-lock
                       (let* ((parent (partition-maintenance-parent parent-oid expected-type))
                              (policy (pg-class-partition-maintenance-policy parent)))
                         (values parent
                                 (and policy
                                      (= revision (partition-maintenance-policy-revision policy))
                                      (= generation (partition-descriptor-generation
                                                     (pg-class-partitioning parent)))))))
                   (when (and current-p expected-auto-revision
                              (not (with-catalog-read-lock
                                     (let ((policy (pg-class-partition-maintenance-policy parent)))
                                       (and (partition-maintenance-policy-automatic-p policy)
                                            (= expected-auto-revision
                                               (partition-maintenance-policy-revision policy)))))))
                     (ereport "40001" "automatic partition retention policy changed"))
                   (when current-p
                     (return-from admit-partition-retention-batch
                       (values parent bounds action children))))
                 (restore-savepoint-relation-access *backend* checkpoint)
                 (check-for-interrupts)))
          finally (ereport "40001" "partition retention plan changed repeatedly during admission"))))

(defun run-partition-retention (parent-oid as-of max-actions expected-type
                                &optional expected-auto-revision)
  "Stage a bounded retention batch. Replan changed bounds after lock admission.
Return SQL rows and the staged count;
  the scheduler uses the count without consuming the SQL record iterator."
  (when (some (lambda (value) (eq value +null+))
              (list parent-oid as-of max-actions))
    (return-from run-partition-retention (lambda () (values nil nil))))
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot run partition retention in a read-only transaction"))
  (unless (typep max-actions '(integer 1 129))
    (ereport "22023" "partition retention max_actions must be between 1 and 129"))
  (let ((transaction (begin-catalog-ddl)))
    (multiple-value-bind (parent bounds action children)
        (admit-partition-retention-batch parent-oid as-of max-actions expected-type
                                         expected-auto-revision)
      (let ((rows (loop for bound in bounds
                        collect (vector
                                 (partition-bound-oid bound)
                                 (sql-partition-bound-output
                                  (make-sql-partition-bound
                                   :lower (partition-bound-lower bound)
                                   :upper (partition-bound-upper bound)
                                   :type expected-type))
                                 (string-downcase (symbol-name action))))))
        (when children
          (ecase action
            (:detach
             (loop for child in children
                   do (change-partition-membership transaction parent child nil)))
            (:drop (stage-table-drops transaction children nil))))
        (values (make-status-record-iterator +partition-retention-result-fields+ rows)
                (length bounds))))))

(defun run-partition-retention-int8 (parent-oid as-of max-actions)
  (run-partition-retention parent-oid as-of max-actions :int8))

(defun run-partition-retention-timestamp (parent-oid as-of max-actions)
  (run-partition-retention parent-oid as-of max-actions :timestamp))

(defun run-partition-retention-timestamptz (parent-oid as-of max-actions)
  (run-partition-retention parent-oid as-of max-actions :timestamptz))
