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
          ;; The next grid boundary is in a later calendar month. Only a
          ;; clamped boundary in the current month can require correction.
          (if (< as-of (partition-maintenance-boundary type origin kind stride guess))
              (1- guess)
              guess)))))

(defun partition-maintenance-name (parent-oid lower)
  "Name a missing interval from immutable identities, independent of parent rename."
  (format nil "p~d_~a~d" parent-oid (if (minusp lower) "n" "p") (abs lower)))

(defun partition-maintenance-targets (descriptor origin stride horizon as-of &optional (typmod -1))
  "Return the current half-open grid cell and HORIZON following cells.
  The source descriptor is immutable; no catalog access or wall clock is used."
  (let ((type (partition-descriptor-type descriptor)))
    (unless (and (typep horizon '(integer 0 128))
                 (typep origin '(signed-byte 64))
                 (typep as-of '(signed-byte 64))
                 (or (eq type :int8)
                     (and (<= -211813488000000000 origin 9223371331199999999)
                          (<= -211813488000000000 as-of 9223371331199999999))))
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

(defun partition-maintenance-name-occupant (name database)
  "Use the same occupancy rule as staged partition DDL, including a committed
  sequence whose DROP has not committed. Return its OID for the preview."
  (let* ((transaction (and *backend* (backend-catalog-transaction *backend*)))
         (relation (if transaction
                       (staged-relation-name-in-use-p transaction name)
                       (relation-name-in-use-p database name))))
    (etypecase relation
      (null nil)
      (pg-class (pg-class-oid relation))
      (pg-index (pg-index-oid relation))
      (pg-sequence (pg-sequence-oid relation)))))

(defun make-partition-maintenance-plan-iterator (parent-oid origin stride horizon as-of expected-type)
  "Preview actions from one catalog snapshot; execution must replan after DDL admission."
  (when (some (lambda (value) (eq value +null+))
              (list parent-oid origin stride horizon as-of))
    (return-from make-partition-maintenance-plan-iterator (lambda () (values nil nil))))
  (multiple-value-bind (fields rows)
      (with-catalog-read-lock
        (let* ((parent (find-table-by-oid parent-oid))
               (descriptor (and parent (pg-class-partitioning parent))))
          (unless descriptor
            (ereport "42P17" "relation is not a RANGE partitioned table"))
          (let* ((type (partition-descriptor-type descriptor))
                 (expected (if (eq type :int8) 'integer 'sql-interval))
                 (typmod (pg-column-typmod
                          (aref (pg-class-columns parent)
                                (1- (partition-descriptor-attnum descriptor)))))
                 (fields (ecase type
                           (:int8 +partition-maintenance-int8-fields+)
                           (:timestamp +partition-maintenance-timestamp-fields+)
                           (:timestamptz +partition-maintenance-timestamptz-fields+))))
            (unless (and (eq type expected-type) (typep stride expected))
              (ereport "42804" "partition preview arguments do not match the key type"))
            (let* ((targets (partition-maintenance-targets
                             descriptor origin stride horizon as-of typmod))
                   (occupants (make-hash-table :test #'equal))
                   (database (current-database)))
              (dolist (target targets)
                (setf (gethash (aref target 2) occupants)
                      (partition-maintenance-name-occupant
                       (aref target 2) database)))
              (values fields (partition-maintenance-diff descriptor targets occupants))))))
    (make-status-record-iterator fields rows)))

(defun make-partition-maintenance-int8-plan-iterator (parent-oid origin stride horizon as-of)
  (make-partition-maintenance-plan-iterator parent-oid origin stride horizon as-of :int8))

(defun make-partition-maintenance-timestamp-plan-iterator (parent-oid origin stride horizon as-of)
  (make-partition-maintenance-plan-iterator parent-oid origin stride horizon as-of :timestamp))

(defun make-partition-maintenance-timestamptz-plan-iterator (parent-oid origin stride horizon as-of)
  (make-partition-maintenance-plan-iterator parent-oid origin stride horizon as-of :timestamptz))
