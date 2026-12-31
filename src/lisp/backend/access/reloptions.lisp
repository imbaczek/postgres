;;;; Heap and TOAST autovacuum options shared by SQL, maintenance and catalog output.

(in-package #:pg)

(defparameter +toast-autovacuum-option-keys+
  '((:autovacuum_enabled . :toast.autovacuum_enabled)
    (:autovacuum_freeze_max_age . :toast.autovacuum_freeze_max_age)
    (:autovacuum_vacuum_threshold . :toast.autovacuum_vacuum_threshold)
    (:autovacuum_vacuum_max_threshold . :toast.autovacuum_vacuum_max_threshold)
    (:autovacuum_vacuum_insert_threshold . :toast.autovacuum_vacuum_insert_threshold)
    (:autovacuum_vacuum_scale_factor . :toast.autovacuum_vacuum_scale_factor)
    (:autovacuum_vacuum_insert_scale_factor . :toast.autovacuum_vacuum_insert_scale_factor))
  "Map heap option names to their explicit TOAST overrides.")

(defparameter +autovacuum-table-option-keys+
  (append (mapcar #'car +toast-autovacuum-option-keys+)
          '(:autovacuum_analyze_threshold :autovacuum_analyze_scale_factor))
  "Only heap relations have columns to analyze.")

(defun valid-autovacuum-option-value-p (key value)
  "Check a typed reloption from SQL or logical replay. KEY is the heap spelling."
  (case key
    (:autovacuum_enabled (typep value 'boolean))
    (:autovacuum_freeze_max_age (typep value '(integer 100000 2000000000)))
    ((:autovacuum_analyze_threshold :autovacuum_vacuum_threshold)
     (typep value '(integer 0 2147483647)))
    ((:autovacuum_vacuum_max_threshold :autovacuum_vacuum_insert_threshold)
     (typep value '(integer -1 2147483647)))
    ((:autovacuum_analyze_scale_factor :autovacuum_vacuum_scale_factor :autovacuum_vacuum_insert_scale_factor)
     (and (floatp value) (not (sb-ext:float-nan-p value)) (<= 0 value 100)))))

(defun catalog-effective-autovacuum-option (options key toast-p default)
  "Read KEY, preferring explicit TOAST and heap values over DEFAULT.
An explicitly disabled autovacuum option is represented by NIL."
  (let ((heap-value (getf options key default))
        (toast-key (and toast-p (cdr (assoc key +toast-autovacuum-option-keys+)))))
    (if toast-key (getf options toast-key heap-value) heap-value)))

(defun catalog-autovacuum-option-text (key value)
  "Render a stored policy value in SQL reloption syntax."
  (cond ((member key '(:autovacuum_enabled :toast.autovacuum_enabled)) (if value "true" "false"))
        ((floatp value) (format nil "~f" value))
        (t (princ-to-string value))))
