;;;; Stage RANGE policy revisions and admit bounded batches of partition DDL.

(in-package #:pg)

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
      (let* ((old (pg-class-partition-maintenance-policy parent))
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
          (partition-maintenance-parent-targets parent origin stride horizon origin)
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

(defun run-partition-maintenance (parent-oid as-of max-actions expected-type
                                  &optional admit-automatic)
  "Stage at most MAX-ACTIONS missing leaves inside the caller's transaction.
ADMIT-AUTOMATIC can run repeatedly with the catalog read lock held. It checks
the captured basis before and after the parent gate, even for a missing parent.
Manual calls replan under the same gate. A failure leaves rollback with the caller."
  (when (some (lambda (value) (eq value +null+))
              (list parent-oid as-of max-actions))
    (return-from run-partition-maintenance +null+))
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot run partition maintenance in a read-only transaction"))
  (unless (typep max-actions '(integer 1 129))
    (ereport "22023" "partition maintenance max_actions must be between 1 and 129"))
  (let* ((transaction (begin-catalog-ddl))
         (parent (with-catalog-read-lock
                   (partition-maintenance-parent parent-oid expected-type admit-automatic))))
    (acquire-transaction-relation-locks (partition-ddl-nodes parent))
    (multiple-value-bind (plan revision generation)
        (with-catalog-read-lock
          (setf parent (partition-maintenance-parent parent-oid expected-type admit-automatic))
          (let ((policy (pg-class-partition-maintenance-policy parent)))
            (unless (and policy
                         (= (partition-maintenance-policy-parent-oid policy) parent-oid)
                         (eq (partition-maintenance-policy-key-type policy) expected-type))
              (ereport "55000" "partition maintenance policy is not configured"))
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
                              (partition-maintenance-parent parent-oid expected-type admit-automatic)))
               (unless (and (= generation (partition-descriptor-generation
                                           (pg-class-partitioning parent)))
                            (= revision (partition-maintenance-policy-revision
                                         (pg-class-partition-maintenance-policy parent))))
                 (ereport "40001" "partition maintenance parent changed during execution"))
               (let ((child (stage-create-partition
                             transaction parent (aref row 2)
                             (list (aref row 0) (aref row 1)))))
                 (when admit-automatic
                   (setf (pg-class-partition-autoanalyze-pending-p child) t)))
               (incf generation)
               (incf created)))))))))

(defun run-partition-maintenance-int8 (parent-oid as-of max-actions)
  (run-partition-maintenance parent-oid as-of max-actions :int8))

(defun run-partition-maintenance-timestamp (parent-oid as-of max-actions)
  (run-partition-maintenance parent-oid as-of max-actions :timestamp))

(defun run-partition-maintenance-timestamptz (parent-oid as-of max-actions)
  (run-partition-maintenance parent-oid as-of max-actions :timestamptz))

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

(defun partition-retention-snapshot (parent-oid as-of max-actions expected-type admit-automatic)
  "Capture a bounded policy plan and its child identities under one catalog lock."
  (let* ((parent (partition-maintenance-parent parent-oid expected-type admit-automatic))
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
                                        &optional admit-automatic)
  "Retry stale child identities while granting parent and leaf locks together.
  A concurrent batch can remove a captured child before admission; withdrawing
  this attempt's gates lets the next capture choose the remaining bounds."
  (let ((checkpoint (capture-savepoint-relation-access *backend*)))
    (loop repeat 16
          do (block retry
               (multiple-value-bind (bounds revision generation action children)
                   (with-catalog-read-lock
                     (partition-retention-snapshot
                      parent-oid as-of max-actions expected-type admit-automatic))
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
                             (partition-maintenance-parent parent-oid expected-type admit-automatic)))))
                   (pg-error (condition)
                     (unless (member (pg-error-sqlstate condition)
                                     '("42P01" "40001") :test #'string=)
                       (error condition))
                     (restore-savepoint-relation-access *backend* checkpoint)
                     (check-for-interrupts)
                     (return-from retry nil)))
                 (with-catalog-read-lock
                   (let* ((parent (partition-maintenance-parent parent-oid expected-type admit-automatic))
                          (policy (pg-class-partition-maintenance-policy parent)))
                     (when (and policy
                                (= revision (partition-maintenance-policy-revision policy))
                                (= generation (partition-descriptor-generation
                                               (pg-class-partitioning parent))))
                       (return-from admit-partition-retention-batch
                         (values parent bounds action children)))))
                 (restore-savepoint-relation-access *backend* checkpoint)
                 (check-for-interrupts)))
          finally (ereport "40001" "partition retention plan changed repeatedly during admission"))))

(defun run-partition-retention (parent-oid as-of max-actions expected-type
                                &optional admit-automatic)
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
                                         admit-automatic)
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
        (values (make-sql-record-iterator +partition-retention-result-fields+ rows)
                (length bounds))))))

(defun run-partition-retention-int8 (parent-oid as-of max-actions)
  (run-partition-retention parent-oid as-of max-actions :int8))

(defun run-partition-retention-timestamp (parent-oid as-of max-actions)
  (run-partition-retention parent-oid as-of max-actions :timestamp))

(defun run-partition-retention-timestamptz (parent-oid as-of max-actions)
  (run-partition-retention parent-oid as-of max-actions :timestamptz))
