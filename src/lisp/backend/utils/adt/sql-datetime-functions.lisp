;;;; Time zones, EXTRACT, range comparisons and temporal overlaps.

(in-package #:pg)

(defparameter +sql-extract-units+
  '((:hour "h" "hour" "hours" "hr" "hrs")
    (:minute "m" "min" "mins" "minute" "minutes" "mm")
    (:second "s" "sec" "second" "seconds" "secs")
    (:millisecond "ms" "msec" "msecs" "millisecon" "msecond" "mseconds")
    (:microsecond "us" "usec" "usecs" "microsecon" "usecond" "useconds")
    (:epoch "epoch")
    (:timezone "timezone")
    (:timezone-hour "timezone_h")
    (:timezone-minute "timezone_m")
    (:century "c" "cent" "centuries" "century")
    (:day "d" "day" "days")
    (:decade "dec" "decade" "decades" "decs")
    (:millennium "mil" "millennia" "millennium" "mils")
    (:month "mon" "mons" "month" "months")
    (:quarter "qtr" "quarter")
    (:week "w" "week" "weeks")
    (:year "y" "year" "years" "yr" "yrs")
    (:dow "dow") (:doy "doy") (:isodow "isodow") (:isoyear "isoyear")
    (:julian "j" "jd" "julian")))

(defun sql-extract-unit (name type)
  "Resolve a lowercase date token using PostgreSQL's ten-character unit keys."
  (let ((key (subseq name 0 (min 10 (length name)))))
    (or (first (find-if (lambda (entry) (member key (rest entry) :test #'string=))
                        +sql-extract-units+))
        (ereport "22023" "unit ~s not recognized for type ~a" name type))))

(defun sql-extract-clock-component (unit clock zone)
  "Return a clock or zone component from microseconds and seconds west of UTC."
  (ecase unit
    (:hour (make-sql-decimal (truncate clock 3600000000) 0))
    (:minute (make-sql-decimal (rem (truncate clock 60000000) 60) 0))
    (:second (make-sql-decimal (rem clock 60000000) 6))
    (:millisecond (make-sql-decimal (rem clock 60000000) 3))
    (:microsecond (make-sql-decimal (rem clock 60000000) 0))
    (:epoch (make-sql-decimal (+ clock (* zone 1000000)) 6))
    (:timezone (make-sql-decimal (- zone) 0))
    (:timezone-hour (make-sql-decimal (truncate (- zone) 3600) 0))
    (:timezone-minute (make-sql-decimal (rem (truncate (- zone) 60) 60) 0))))

(defun sql-extract-clock-field (field value)
  "Extract wall-clock or zone components, preserving the requested numeric scale."
  (let* ((name (string-downcase field))
         (zoned-p (sql-timetz-p value))
         (clock (if zoned-p (sql-timetz-microseconds value) value))
         (zone (if zoned-p (sql-timetz-zone-west value) 0))
         (type (if zoned-p "time with time zone" "time without time zone"))
         (unit (sql-extract-unit name type)))
    (unless (or (member unit '(:hour :minute :second :millisecond :microsecond :epoch))
                (and zoned-p (member unit '(:timezone :timezone-hour :timezone-minute))))
      (ereport "0A000" "unit ~s not supported for type ~a" name type))
    (sql-extract-clock-component unit clock zone)))

(defun sql-extract-iso-week (julian)
  "Return the ISO week number and astronomical week-year."
  (let* ((thursday (+ julian (- 3 (mod julian 7))))
         (year (sql-julian-to-date thursday)))
    (values (1+ (floor (- thursday (sql-date-to-julian year 1 1)) 7)) year)))

(defun sql-extract-calendar-component (unit julian)
  "Return a date or timestamp calendar component using PostgreSQL's BC numbering."
  (multiple-value-bind (year month day) (sql-julian-to-date julian)
    (make-sql-decimal
     (ecase unit
       (:day day)
       (:month month)
       (:quarter (1+ (floor (1- month) 3)))
       (:week (sql-extract-iso-week julian))
       (:year (if (plusp year) year (1- year)))
       (:decade (if (minusp year) (- (truncate (- 9 year) 10)) (truncate year 10)))
       (:century (if (plusp year) (ceiling year 100) (- (ceiling (- 1 year) 100))))
       (:millennium (if (plusp year) (ceiling year 1000) (- (ceiling (- 1 year) 1000))))
       (:julian julian)
       (:isoyear (let ((week-year (nth-value 1 (sql-extract-iso-week julian))))
                   (if (plusp week-year) week-year (1- week-year))))
       (:dow (mod (1+ julian) 7))
       (:isodow (1+ (mod julian 7)))
       (:doy (1+ (- julian (sql-date-to-julian year 1 1))))
       (:epoch (* (- julian (sql-date-to-julian 1970 1 1)) 86400)))
     0)))

(defun sql-extract-date-field (field date)
  "Return a calendar field as an exact numeric, using PostgreSQL's BC numbering."
  (let* ((name (string-downcase field))
         (unit (sql-extract-unit name "date"))
         (oscillating-p (member unit '(:day :month :quarter :week :dow :isodow :doy))))
    (unless (or oscillating-p
                (member unit '(:year :decade :century :millennium :julian :isoyear :epoch)))
      (ereport "0A000" "unit ~s not supported for type date" name))
    (when (or (= date +int4-min+) (= date +int4-max+))
      (return-from sql-extract-date-field
        (cond (oscillating-p +null+)
              ((minusp date) :numeric-negative-infinity)
              (t :numeric-positive-infinity))))
    (sql-extract-calendar-component unit (+ date +postgres-epoch-julian-day+))))

(defun sql-extract-interval-field (field interval)
  "Extract signed interval fields without converting months or days into clock time."
  (let* ((name (string-downcase field))
         (unit (sql-extract-unit name "interval"))
         (oscillating-p (member unit '(:second :microsecond :millisecond :minute :week :month :quarter)))
         (infinity (sql-interval-infinity-sign interval)))
    (unless (or oscillating-p
                (member unit '(:hour :day :year :decade :century :millennium :epoch)))
      (ereport "0A000" "unit ~s not supported for type interval" name))
    (when infinity
      (return-from sql-extract-interval-field
        (cond (oscillating-p +null+)
              ((minusp infinity) :numeric-negative-infinity)
              (t :numeric-positive-infinity))))
    (let* ((months (sql-interval-months interval))
           (days (sql-interval-days interval))
           (clock (sql-interval-microseconds interval))
           (seconds (rem clock 60000000)))
      (multiple-value-bind (years remaining-months) (truncate months 12)
        (case unit
          (:second (make-sql-decimal seconds 6))
          (:millisecond (make-sql-decimal seconds 3))
          (:epoch
           ;; PostgreSQL uses 365.25 days for whole years and 30 for remaining months.
           (make-sql-decimal (+ clock (* (+ (* years 1461)
                                            (* remaining-months 120)
                                            (* days 4))
                                         21600000000))
                             6))
          (otherwise
           (make-sql-decimal
            (ecase unit
              (:microsecond seconds)
              (:minute (rem (truncate clock 60000000) 60))
              (:hour (truncate clock 3600000000))
              (:day days)
              (:week (truncate days 7))
              (:month remaining-months)
              (:quarter
               ;; C negates the month field as int32 before taking its remainder.
               (if (= months +int4-min+)
                   (- (1+ (truncate remaining-months 3)))
                   (* (if (minusp months) -1 1)
                      (1+ (truncate (abs remaining-months) 3)))))
              (:year years)
              (:decade (truncate years 10))
              (:century (truncate years 100))
              (:millennium (truncate years 1000)))
            0)))))))

(defun sql-extract-timestamp-field (field timestamp zoned-p)
  "Extract calendar and clock fields in the session zone, and epoch on the UTC timeline."
  (let* ((name (string-downcase field))
         (type (if zoned-p "timestamp with time zone" "timestamp without time zone"))
         (unit (sql-extract-unit name type))
         (clock-p (member unit '(:hour :minute :second :millisecond :microsecond)))
         (zone-p (member unit '(:timezone :timezone-hour :timezone-minute)))
         (calendar-p (member unit '(:day :month :quarter :week :dow :isodow :doy)))
         (monotonic-p (member unit '(:year :decade :century :millennium :julian :isoyear :epoch)))
         (infinite-p (or (= timestamp +int8-min+) (= timestamp +int8-max+))))
    (unless (or clock-p calendar-p monotonic-p (and zone-p (or zoned-p infinite-p)))
      (ereport "0A000" "unit ~s not supported for type ~a" name type))
    (when infinite-p
      (return-from sql-extract-timestamp-field
        (cond ((not monotonic-p) +null+)
              ((minusp timestamp) :numeric-negative-infinity)
              (t :numeric-positive-infinity))))
    (let ((unix-microseconds (+ timestamp +postgres-epoch-unix-microseconds+)))
      (when (eq unit :epoch)
        (return-from sql-extract-timestamp-field
          (if (< unix-microseconds +int8-max+)
              (make-sql-decimal unix-microseconds 6)
              ;; C selects the numeric division scale first, then rounds to six places.
              (sql-numeric-round-or-trunc
               (sql-numeric-division (make-sql-decimal unix-microseconds 0)
                                     (make-sql-decimal 1000000 0))
               6 t))))
      (let ((offset (if zoned-p
                        (sql-timezone-offset-at (sql-session-timezone) (floor unix-microseconds 1000000))
                        0)))
        (multiple-value-bind (days clock)
            (floor (+ timestamp (* offset 1000000)) +sql-microseconds-per-day+)
          (let ((julian (+ days +postgres-epoch-julian-day+)))
            (cond ((or clock-p zone-p) (sql-extract-clock-component unit clock (- offset)))
                  ((eq unit :julian)
                   (sql-numeric-arithmetic "+"
                                           (make-sql-decimal julian 0)
                                           (sql-numeric-division (make-sql-decimal clock 0)
                                                                 (make-sql-decimal +sql-microseconds-per-day+ 0))))
                  (t (sql-extract-calendar-component unit julian)))))))))

(defun sql-timezone-signed-int32 (value)
  "Wrap a time-zone displacement as PostgreSQL's C int."
  (- (ldb (byte 32 0) (+ value (ash 1 31))) (ash 1 31)))

(defun sql-timezone-interval-displacement (interval sign)
  "Read PostgreSQL's whole-second displacement from a finite clock-only interval."
  (cond ((sql-interval-infinity-sign interval)
         (ereport "22023" "interval time zone ~s must be finite" (value->text interval :interval)))
        ((or (not (zerop (sql-interval-months interval))) (not (zerop (sql-interval-days interval))))
         (ereport "22023" "interval time zone ~s must not include months or days"
                  (value->text interval :interval))))
  (sql-timezone-signed-int32 (* sign (truncate (sql-interval-microseconds interval) 1000000))))

(defun sql-timezone-named-offset (name second instant-p)
  "Resolve a zone or abbreviation at a Unix instant or local wall-clock second."
  (let ((session-zone (sql-session-timezone)))
    (or (and name (sql-decode-timezone-abbreviation name session-zone second instant-p))
        (let ((zone (if name
                        (or (ignore-errors (sql-load-timezone name))
                            (let ((rules (ignore-errors (sql-parse-tzif-footer (string-upcase name) t))))
                              (when rules
                                (make-sql-timezone #() #() (vector (first rules)) #() nil rules nil)))
                            (ereport "22023" "time zone ~s not recognized" name))
                        session-zone)))
          (if instant-p (sql-timezone-offset-at zone second)
              (- second (sql-timezone-resolve-local zone second)))))))

(defun check-window-range-offset (offset-value)
  (when (minusp offset-value)
    (ereport "22013" "invalid preceding or following size in window function")))

(defun window-range-comparison-p (comparison less-p)
  (if less-p (<= comparison 0) (>= comparison 0)))

(defun sql-integer-in-range (value base offset subtract-p less-p)
  "Compare against the mathematical frame bound, even outside the integer type."
  (check-window-range-offset offset)
  (let ((bound (if subtract-p (- base offset) (+ base offset))))
    (if less-p (<= value bound) (>= value bound))))

(defun sql-time-in-range (value base offset subtract-p less-p)
  "Use the non-wrapping window bound and ignore interval months and days."
  (sql-integer-in-range value base (sql-interval-microseconds offset) subtract-p less-p))

(defun sql-timetz-in-range (value base offset subtract-p less-p)
  "Compare a non-wrapping local bound with the base's original zone."
  (let ((microseconds (sql-interval-microseconds offset)))
    (check-window-range-offset microseconds)
    (let ((bound (+ (sql-timetz-microseconds base) (if subtract-p (- microseconds) microseconds))))
      (if (> bound +int8-max+)
          less-p
          (window-range-comparison-p
           (sql-timetz-compare-wrapping
            value (make-sql-timetz bound (sql-timetz-zone-west base)))
           less-p)))))

(defun sql-interval-in-range (value base offset subtract-p less-p)
  "Compare an interval against a RANGE bound using the ordinary interval arithmetic."
  (check-window-range-offset (sql-interval-comparison-value offset))
  ;; C includes every value when opposite infinities make the bound indeterminate.
  (or (and (eql (sql-interval-infinity-sign offset) 1)
           (eql (sql-interval-infinity-sign base) (if subtract-p 1 -1)))
      (window-range-comparison-p
       (compare-3way value (sql-interval-add base offset subtract-p))
       less-p)))

(defun sql-timestamp-in-range (value base offset subtract-p less-p &optional zoned-p)
  "Apply a datetime RANGE offset using the ordinary timestamp interval arithmetic."
  (check-window-range-offset (sql-interval-comparison-value offset))
  (or (and (eql (sql-interval-infinity-sign offset) 1)
           (= base (if subtract-p +int8-max+ +int8-min+)))
      (let ((bound (if zoned-p
                       (sql-timestamptz-add-interval base offset subtract-p (sql-session-timezone))
                       (sql-timestamp-add-interval
                        base (if subtract-p
                                 (sql-interval-add (make-sql-interval 0 0 0) offset t)
                                 offset)
                        nil))))
        (if less-p (<= value bound) (>= value bound)))))

(defun sql-date-in-range (value base offset subtract-p less-p)
  "Promote both dates with checked casts before validating the interval offset."
  (sql-timestamp-in-range (sql-date-to-timestamp value) (sql-date-to-timestamp base)
                          offset subtract-p less-p))

(defun sql-overlaps-endpoints (less-p first-start first-end second-start second-end)
  "Compare two SQL periods with PostgreSQL's partial-NULL endpoint semantics."
  (when (eq first-start +null+) (rotatef first-start first-end))
  (when (eq second-start +null+) (rotatef second-start second-end))
  (when (or (eq first-start +null+) (eq second-start +null+))
    (return-from sql-overlaps-endpoints +null+))
  (when (and (not (eq first-end +null+)) (funcall less-p first-end first-start))
    (rotatef first-start first-end))
  (when (and (not (eq second-end +null+)) (funcall less-p second-end second-start))
    (rotatef second-start second-end))
  (when (funcall less-p second-start first-start)
    (rotatef first-start second-start)
    (rotatef first-end second-end))
  (cond ((eq first-end +null+) +null+)
        ((and (funcall less-p first-start second-start)
              (funcall less-p second-start first-end)) t)
        ((eq second-end +null+) +null+)
        (t (not (funcall less-p first-start second-start)))))

(defun sql-overlaps-linear (first-start first-end second-start second-end)
  (sql-overlaps-endpoints #'< first-start first-end second-start second-end))

(defun sql-overlaps-timetz (first-start first-end second-start second-end)
  (sql-overlaps-endpoints (lambda (left right) (minusp (sql-timetz-compare left right)))
                          first-start first-end second-start second-end))
