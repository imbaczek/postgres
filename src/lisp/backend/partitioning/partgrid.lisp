;;;; Compute and validate RANGE maintenance grids without resolving a live relation.

(in-package #:pg)

(defconstant +partition-min-timestamp+ -211813488000000000
  "First finite timestamp allowed by MIN_TIMESTAMP in datatype/timestamp.h.")

(defun partition-maintenance-finite-datum-p (type datum)
  "Recognize a maintenance grid value. SQL timestamp infinities cannot anchor a grid."
  (and (typep datum '(signed-byte 64))
       (or (eq type :int8)
           (and (<= +partition-min-timestamp+ datum)
                (< datum 9223371331200000000)))))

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
    (unless (partition-maintenance-finite-datum-p type value)
      (ereport "22008" "partition boundary out of range"))
    value))

(defun partition-month-number (timestamp)
  "Count UTC calendar months so a clamped day never shifts the origin."
  (multiple-value-bind (year month)
      (sql-julian-to-date (+ (sql-timestamp-to-date timestamp) +postgres-epoch-julian-day+))
    (+ (* year 12) month)))

(defun partition-maintenance-index (type origin kind stride as-of)
  "Find AS-OF's cell with floor division or anchored calendar months.
  C timestamp_bin defines fixed-span rounding but rejects month strides."
  (if (eq kind :fixed)
      (floor (- as-of origin) stride)
      (let ((guess (floor (- (partition-month-number as-of) (partition-month-number origin))
                          stride)))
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
            guess))))

(defun partition-maintenance-name (parent-oid lower)
  "Name a missing interval from immutable identities, independent of parent rename."
  (format nil "p~d_~a~d" parent-oid (if (minusp lower) "n" "p") (abs lower)))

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

(defun partition-maintenance-parent-targets (parent origin stride horizon as-of)
  "Plan against the precision of the actual partition key, including on catalog reload."
  (let* ((descriptor (pg-class-partitioning parent))
         (position (1- (partition-descriptor-attnum descriptor)))
         (typmod (pg-column-typmod (aref (pg-class-columns parent) position))))
    (partition-maintenance-targets descriptor origin stride horizon as-of typmod)))

(defun partition-maintenance-policy-interval (policy)
  "Rebuild the SQL interval accepted by the shared anchored grid planner."
  (if (eq (partition-maintenance-policy-key-type policy) :int8)
      (partition-maintenance-policy-stride policy)
      (if (eq (partition-maintenance-policy-stride-kind policy) :months)
          (make-sql-interval (partition-maintenance-policy-stride policy) 0 0)
          (make-sql-interval 0 0 (partition-maintenance-policy-stride policy)))))

(defun validate-restored-partition-grid (parent policy)
  "Repeat configuration's grid check on decoded data, independent of the current clock.
A valid stride and origin can still overflow at the last requested bound."
  (let ((origin (partition-maintenance-policy-origin policy)))
    (handler-case
        (partition-maintenance-parent-targets parent origin (partition-maintenance-policy-interval policy)
                                              (partition-maintenance-policy-horizon policy) origin)
      (pg-error (condition)
        (ereport "XX001" "invalid partition maintenance grid for ~s: ~a"
                 (pg-class-name parent) (pg-error-message condition))))))
