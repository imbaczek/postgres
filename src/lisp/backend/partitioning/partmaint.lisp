;;;; Preview RANGE maintenance and retention against a captured catalog.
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
         (targets (partition-maintenance-parent-targets parent origin stride horizon as-of))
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
    (make-sql-record-iterator fields rows)))

(defun make-partition-maintenance-int8-plan-iterator (parent-oid origin stride horizon as-of)
  (make-partition-maintenance-plan-iterator parent-oid origin stride horizon as-of :int8))

(defun make-partition-maintenance-timestamp-plan-iterator (parent-oid origin stride horizon as-of)
  (make-partition-maintenance-plan-iterator parent-oid origin stride horizon as-of :timestamp))

(defun make-partition-maintenance-timestamptz-plan-iterator (parent-oid origin stride horizon as-of)
  (make-partition-maintenance-plan-iterator parent-oid origin stride horizon as-of :timestamptz))

(defun partition-maintenance-parent (oid expected-type &optional admit-automatic)
  "Resolve a transaction-visible RANGE parent by OID before or after its DDL gate.
Let an automatic delivery discard a missing or changed parent before validation."
  (let* ((parent (find-table-by-oid oid))
         (descriptor (and parent (pg-class-partitioning parent))))
    (when admit-automatic (funcall admit-automatic parent))
    (unless descriptor
      (ereport "42P17" "relation is not a RANGE partitioned table"))
    (when (and expected-type
               (not (eq (partition-descriptor-type descriptor) expected-type)))
      (ereport "42804" "partition maintenance arguments do not match the key type"))
    parent))

(defun partition-maintenance-policy-plan (parent policy as-of
                                          &optional (database (current-database)) committed-p)
  "Classify a durable policy using the shared preview planner."
  (partition-maintenance-captured-plan
   parent (partition-maintenance-policy-origin policy)
   (partition-maintenance-policy-interval policy)
   (partition-maintenance-policy-horizon policy) as-of database committed-p))

(defparameter +partition-retention-result-fields+
  '(("child_oid" :oid) ("bound" :text) ("action" :text)))

(defun partition-retention-cutoff (type origin kind stride index)
  "Return NIL when a historical cutoff precedes the key type's domain."
  (if (eq kind :fixed)
      (let ((value (+ origin (* index stride))))
        (when (partition-maintenance-finite-datum-p type value) value))
      ;; Avoid calendar arithmetic before the first representable month.
      (when (>= (+ (partition-month-number origin) (* index stride))
                (partition-month-number +partition-min-timestamp+))
        (handler-case
            (partition-maintenance-boundary type origin kind stride index)
          (pg-error (condition)
            (if (string= (pg-error-sqlstate condition) "22008")
                nil
                (error condition)))))))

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
