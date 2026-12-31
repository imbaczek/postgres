;;;; Connection-local SQL random state, seeding and typed range sampling.

(in-package #:pg)

(defvar *sql-prng-state* nil
  "Connection-local xoroshiro128** state, initialized on first use.")

(defun sql-prng-u64 (value)
  (logand value #xffffffffffffffff))

(defun sql-prng-rotl (value bits)
  (sql-prng-u64 (logior (ash value bits) (ash value (- bits 64)))))

(defun sql-prng-seed (seed)
  (let ((value (sql-prng-u64 seed)))
    (flet ((next ()
             (setf value (sql-prng-u64 (+ value #x9e3779b97f4a7c15)))
             (let ((v value))
               (setf v (sql-prng-u64 (* (logxor v (ash v -30)) #xbf58476d1ce4e5b9)))
               (setf v (sql-prng-u64 (* (logxor v (ash v -27)) #x94d049bb133111eb)))
               (logxor v (ash v -31)))))
      (setf *sql-prng-state* (vector (next) (next))))))

(defun sql-prng-next ()
  (unless *sql-prng-state*
    (sql-prng-seed (random (ash 1 64) (make-random-state t))))
  (let* ((s0 (aref *sql-prng-state* 0))
         (sx (logxor (aref *sql-prng-state* 1) s0))
         (value (sql-prng-u64 (* (sql-prng-rotl (sql-prng-u64 (* s0 5)) 7) 9))))
    (setf (aref *sql-prng-state* 0)
          (sql-prng-u64 (logxor (sql-prng-rotl s0 24) sx (ash sx 16)))
          (aref *sql-prng-state* 1) (sql-prng-rotl sx 37))
    value))

(defun sql-prng-range (minimum maximum)
  (if (<= maximum minimum)
      minimum
      (let* ((range (- maximum minimum))
             (shift (- 64 (integer-length range))))
        (+ minimum (loop for value = (ash (sql-prng-next) (- shift))
                         when (<= value range) return value)))))

(defun sql-random-numeric (minimum maximum)
  (when (sql-numeric-special-p minimum)
    (ereport "22023" "lower bound cannot be ~a" (if (eq minimum :numeric-nan) "NaN" "infinity")))
  (when (sql-numeric-special-p maximum)
    (ereport "22023" "upper bound cannot be ~a" (if (eq maximum :numeric-nan) "NaN" "infinity")))
  (let* ((scale (max (sql-numeric-scale minimum) (sql-numeric-scale maximum)))
         (factor (expt 10 scale))
         (low (* factor (sql-numeric-rational minimum)))
         (high (* factor (sql-numeric-rational maximum)))
         (range (- high low)))
    (when (minusp range) (ereport "22023" "lower bound must be less than or equal to upper bound"))
    (when (zerop range) (return-from sql-random-numeric (make-sql-decimal low scale)))
    (let* ((padding (expt 10 (mod (- scale) 4)))
           (limit (* range padding))
           (digits (loop for n = limit then (floor n 10000) count t while (>= n 10000)))
           (prefix-count (min digits 4))
           (suffix-count (- digits prefix-count))
           (prefix (floor limit (expt 10000 suffix-count)))
           (whole (- digits (if (= padding 1) 0 1))))
      (loop
        for result = (if (and (zerop suffix-count) (/= padding 1))
                         (* padding (sql-prng-range 0 (floor prefix padding)))
                         (sql-prng-range 0 prefix))
        do (let ((i prefix-count))
             (loop while (< i (- whole 3))
                   do (let ((v (sql-prng-range 0 (1- (expt 10000 4)))))
                        (dotimes (j 4)
                          (multiple-value-bind (q digit) (floor v 10000)
                            (setf result (+ (* result 10000) digit) v q))))
                      (incf i 4))
             (loop while (< i whole) do
               (setf result (+ (* result 10000) (sql-prng-range 0 9999))) (incf i))
             (when (< i digits)
               (setf result (+ (* result 10000) (* padding (sql-prng-range 0 (1- (/ 10000 padding))))))))
        when (<= result limit) return (make-sql-decimal (+ low (/ result padding)) scale)))))

(defun sql-setseed (seed)
  (unless (and (not (sb-ext:float-nan-p seed)) (<= -1d0 seed) (<= seed 1d0))
    (ereport "22023" "setseed parameter ~a is out of allowed range [-1,1]"
             (sql-float-output seed :float8 -9)))
  (sql-prng-seed (truncate (* (1- (ash 1 52)) seed)))
  nil)

(defun sql-random-float ()
  (scale-float (float (ash (sql-prng-next) -12) 1d0) -52))

(defun sql-random-integer (minimum maximum &optional negative-infinity)
  (when (> minimum maximum)
    (ereport "22023" "lower bound must be less than or equal to upper bound"))
  (when (and negative-infinity
             (or (= minimum negative-infinity)
                 (= maximum (lognot negative-infinity))))
    (ereport "22023" "lower and upper bounds must be finite"))
  (sql-prng-range minimum maximum))

(defun sql-random-date (minimum maximum)
  (sql-random-integer minimum maximum (- #x80000000)))

(defun sql-random-timestamp (minimum maximum)
  (sql-random-integer minimum maximum (- #x8000000000000000)))
