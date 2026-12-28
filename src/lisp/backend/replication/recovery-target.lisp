;;;; Recovery decisions use WAL order and the start of each native record.

(in-package #:pg)

(defstruct recovery-target
  (kind nil :read-only t)
  (value nil :read-only t)
  (inclusive-p t :read-only t)
  (action :pause :read-only t)
  (timeline :latest :read-only t))

(defun recovery-target-decision (target start &key outcome xid timestamp name)
  "Classify one validated record, as in recoveryStopsBefore/After.
An inclusive time stops before the first later outcome, so all equal
timestamps in the prefix survive. Never sort WAL by transaction ID or
time. Native LSN targets must identify exact record starts."
  (let* ((value (recovery-target-value target))
         (inclusive (recovery-target-inclusive-p target))
         (side (if inclusive :after :before))
         (transaction (member outcome '(:commit :abort))))
    (or (ecase (recovery-target-kind target)
          (:immediate :before)
          (:lsn (cond ((= start value) side)
                      ((> start value) (error "recovery target LSN is not a native record start"))))
          (:name (when (and (eq outcome :restore-point) (equal value name)) :after))
          (:xid (when (and transaction (= value (ldb (byte 32 0) xid))) side))
          (:time (when (and transaction (if inclusive (> timestamp value) (>= timestamp value)))
                   :before)))
        :continue)))

(defun recovery-target-check-coverage (target checkpoint)
  "Require ordered provenance from the base through a transaction target.
If any outcome in the base already crossed a time target, later clock
regression cannot make that target reachable from this backup."
  (when (member (recovery-target-kind target) '(:time :xid))
    (let ((maximum (getf checkpoint :outcome-max-time)))
      (unless maximum
        (error "backup lacks transaction outcome coverage for targeted recovery"))
      (when (and (eq (recovery-target-kind target) :time)
                 (eq :before (recovery-target-decision target 0 :outcome :commit :timestamp maximum)))
        (error "recovery target precedes backup consistency")))))

(defun recovery-target-value-from-text (kind text)
  "Use the SQL codecs for native LSNs and fixed instants. Startup has
no session time zone, so a timestamp without an offset denotes UTC."
  (or (ecase kind
        (:immediate (and (equal text "immediate") :immediate))
        (:lsn (let ((lsn (parse-wal-lsn text))) (when (and lsn (plusp lsn)) lsn)))
        (:xid (let ((xid (port-parse-unsigned-base-zero text)))
                (when (and (not (find #\- text)) (wal-normal-transaction-xid-p xid))
                  (ldb (byte 32 0) xid))))
        (:name (when (and (<= 1 (length (string->bytes text)) 63)
                          (not (find (code-char 0) text)))
                 text))
        (:time (let* ((input (string-trim (mapcar #'code-char '(9 10 11 12 13 32)) text))
                      (first (subseq input 0 (position-if-not #'alpha-char-p input))))
                 (when (and (some #'digit-char-p input)
                            (not (member first '("now" "today" "tomorrow" "yesterday" "epoch" "infinity")
                                         :test #'string-equal)))
                   (sql-timestamp-input input -1 t)))))
      (error "invalid recovery target ~a: ~s" kind text)))
