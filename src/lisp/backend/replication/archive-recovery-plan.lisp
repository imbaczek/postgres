;;;; Durable target and stop evidence for cold archive recovery.

(in-package #:pg)

(defconstant +archive-recovery-plan-size+ 112)

(defstruct archive-recovery-plan
  target timeline digest start end receipt)

(defun archive-recovery-plan-valid-p (plan phase base checkpoint applied selected)
  "Check target geometry apart from the WAL and selected history proof.
The stop describes a record. RECEIPT excludes that record on a stop
before it. APPLIED can be earlier than either in an unfinished batch."
  (let* ((target (archive-recovery-plan-target plan))
         (kind (recovery-target-kind target))
         (value (recovery-target-value target))
         (goal (recovery-target-timeline target))
         (timeline (archive-recovery-plan-timeline plan))
         (digest (archive-recovery-plan-digest plan))
         (start (archive-recovery-plan-start plan))
         (end (archive-recovery-plan-end plan))
         (receipt (archive-recovery-plan-receipt plan)))
    (and (member phase '(1 2))
         (member (recovery-target-action target) '(:pause :promote :shutdown))
         (member (recovery-target-inclusive-p target) '(t nil))
         (or (member goal '(:latest :current)) (typep goal '(integer 1 4294967295)))
         (case kind
           (:immediate (eq value :immediate))
           (:lsn (and (typep value '(unsigned-byte 64)) (<= checkpoint value)))
           (:time (typep value '(signed-byte 64)))
           (:xid (typep value '(integer 3 4294967295)))
           (:name (and (stringp value) (<= 1 (length (string->bytes value)) 63)
                       (not (find (code-char 0) value)))))
         (if timeline
             (and (typep timeline '(integer 1 4294967295))
                  (<= (or selected base) timeline)
                  (or (eq goal :latest) (= timeline (if (eq goal :current) base goal)))
                  (if (= base timeline) (null digest) (typep digest '(unsigned-byte 64))))
             (not (or digest selected start (> applied checkpoint))))
         (if start
             (and (= phase 2)
                  (every (lambda (item) (typep item '(unsigned-byte 64))) (list start end receipt))
                  (<= applied receipt)
                  (if (eq kind :immediate)
                      (= checkpoint start end receipt)
                      (and (<= checkpoint start (- end +wal-header-size+))
                           (or (not (eq kind :lsn)) (= start value))
                           (if (or (eq kind :time)
                                   (and (member kind '(:lsn :xid))
                                        (not (recovery-target-inclusive-p target))))
                               (<= receipt start)
                               (= receipt end)))))
             (not (or end receipt))))))

(defun archive-recovery-encode-plan (plan)
  "Encode one fixed-width trailer before the ordinary control CRC.
Keep the requested timeline policy separate from the resolved archive tip."
  (let* ((bytes (make-array +archive-recovery-plan-size+ :element-type '(unsigned-byte 8)
                                                         :initial-element 0))
         (target (archive-recovery-plan-target plan))
         (kind (recovery-target-kind target))
         (value (recovery-target-value target))
         (goal (recovery-target-timeline target)))
    (replace bytes #(80 73 84 49))
    (setf (aref bytes 4) (position kind '(:immediate :lsn :time :xid :name))
          (aref bytes 5) (position (recovery-target-action target) '(:pause :promote :shutdown))
          (aref bytes 6) (if (recovery-target-inclusive-p target) 1 0)
          (aref bytes 7) (case goal (:latest 0) (:current 1) (t 2)))
    (when (integerp goal) (wal-set-u32 bytes 8 goal))
    (wal-set-u32 bytes 12 (or (archive-recovery-plan-timeline plan) 0))
    (wal-set-u64 bytes 16 (or (archive-recovery-plan-digest plan) 0))
    (wal-set-u64 bytes 24 (or (archive-recovery-plan-start plan) 0))
    (wal-set-u64 bytes 32 (or (archive-recovery-plan-end plan) 0))
    (wal-set-u64 bytes 40 (or (archive-recovery-plan-receipt plan) 0))
    (ecase kind
      (:immediate)
      ((:lsn :xid) (wal-set-u64 bytes 48 value))
      (:time (wal-set-i64 bytes 48 value))
      (:name (replace bytes (string->bytes value) :start1 48)))
    bytes))

(defun archive-recovery-decode-plan (bytes base)
  "Reject unknown encodings, unused bits and noncanonical string padding."
  (let* ((kind (nth (aref bytes 4) '(:immediate :lsn :time :xid :name)))
         (timeline (wal-u32 bytes 12))
         (start (wal-u64 bytes 24))
         (value (ecase kind
                  (:immediate :immediate)
                  ((:lsn :xid) (wal-u64 bytes 48))
                  (:time (wal-i64 bytes 48))
                  (:name (bytes->string (subseq bytes 48 (position 0 bytes :start 48))))))
         (target (make-recovery-target
                  :kind kind :value value
                  :action (nth (aref bytes 5) '(:pause :promote :shutdown))
                  :inclusive-p (= 1 (aref bytes 6))
                  :timeline (ecase (aref bytes 7) (0 :latest) (1 :current) (2 (wal-u32 bytes 8)))))
         (plan (make-archive-recovery-plan
                :target target :timeline (when (plusp timeline) timeline)
                :digest (when (> timeline base) (wal-u64 bytes 16))
                :start (when (plusp start) start) :end (when (plusp start) (wal-u64 bytes 32))
                :receipt (when (plusp start) (wal-u64 bytes 40)))))
    (unless (and (recovery-target-action target) (equalp bytes (archive-recovery-encode-plan plan)))
      (error "invalid recovery target control extension"))
    plan))
