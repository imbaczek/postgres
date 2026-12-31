;;;; Versioned native checkpoint facts; the native WAL format is not C WAL.
(in-package #:pg)

(defconstant +wal-checkpoint-snapshot-size+ 88)

(defconstant +wal-checkpoint-resource-snapshot-size+ 136
  "PGCKPT02 payload size with a complete resource tuple and coordinates.")

(defconstant +wal-checkpoint-commit-ts-size+ 8
  "Bytes for the oldest and newest commit timestamp XIDs as two u32 values.")

(defun wal-checkpoint-commit-ts-fields-valid-p (facts)
  "Accept absent fields or one oldest and newest pair with both values zero.
Absent fields preserve unknown history.  Duplicate, partial, NIL and nonzero
fields are invalid.  Callers establish policy before supplying facts."
  (loop for key in facts by #'cddr
        count (eq key :oldest-commit-ts-xid) into oldest-count
        count (eq key :newest-commit-ts-xid) into newest-count
        finally (return
                  (or (zerop (+ oldest-count newest-count))
                      (and (= oldest-count newest-count 1)
                           (eql 0 (getf facts :oldest-commit-ts-xid))
                           (eql 0 (getf facts :newest-commit-ts-xid)))))))

(defun wal-copy-checkpoint-commit-ts-fields (facts)
  "Validate and copy the optional commit timestamp pair from FACTS."
  (unless (wal-checkpoint-commit-ts-fields-valid-p facts)
    (error "invalid checkpoint commit timestamp facts"))
  (when (getf facts :oldest-commit-ts-xid)
    (list :oldest-commit-ts-xid 0 :newest-commit-ts-xid 0)))

(defun wal-checkpoint-boolean-fact-valid-p (facts key)
  "Accept a well-formed property list with KEY absent or present once as NIL or T."
  (let ((length (and (listp facts) (list-length facts))))
    (and length (evenp length)
         (loop for candidate in facts by #'cddr
               count (eq candidate key) into count
               finally (return (or (zerop count)
                                   (and (= count 1)
                                        (member (getf facts key) '(nil t)))))))))

(defun wal-checkpoint-full-page-writes-fields-valid-p (facts)
  "Accept an absent fact or one Boolean full-page-writes fact.
Absence means unknown; present NIL means off and present T means on."
  (wal-checkpoint-boolean-fact-valid-p facts :full-page-writes))

(defun wal-copy-checkpoint-full-page-writes-fields (facts)
  "Validate and copy the optional fact, retaining a known NIL value."
  (unless (wal-checkpoint-full-page-writes-fields-valid-p facts)
    (error "invalid checkpoint full page writes fact"))
  (when (get-properties facts '(:full-page-writes))
    (list :full-page-writes (getf facts :full-page-writes))))

(defconstant +wal-checkpoint-logical-interval-size+ 16)

(defun wal-logical-on-interval-valid-p (enabled lsn timeline end owner)
  "Check the optional ON pair's shape and bounds, not its history or identity."
  (or (and (null lsn) (null timeline))
      (and (eq enabled t)
           (typep lsn '(integer 33 18446744073709551615))
           (typep timeline '(integer 1 4294967295))
           (<= lsn end) (<= timeline owner))))

(defun wal-checkpoint-logical-decoding-fields-valid-p (facts)
  (and (wal-checkpoint-boolean-fact-valid-p facts :logical-decoding-enabled)
       (let ((positions (loop for key in facts by #'cddr
                              count (eq key :logical-on-start-lsn)))
             (timelines (loop for key in facts by #'cddr
                              count (eq key :logical-on-start-timeline))))
         (or (and (zerop positions) (zerop timelines))
             (and (= positions timelines 1)
                  (getf facts :logical-on-start-lsn)
                  (getf facts :logical-on-start-timeline)
                  (wal-logical-on-interval-valid-p
                   (getf facts :logical-decoding-enabled)
                   (getf facts :logical-on-start-lsn)
                   (getf facts :logical-on-start-timeline)
                   #xffffffffffffffff #xffffffff))))))

(defun wal-copy-checkpoint-logical-decoding-fields (facts)
  (unless (wal-checkpoint-logical-decoding-fields-valid-p facts)
    (error "invalid checkpoint logical decoding fact"))
  (when (get-properties facts '(:logical-decoding-enabled))
    (append (list :logical-decoding-enabled (getf facts :logical-decoding-enabled))
            (when (getf facts :logical-on-start-lsn)
              (list :logical-on-start-lsn (getf facts :logical-on-start-lsn)
                    :logical-on-start-timeline (getf facts :logical-on-start-timeline))))))

(defconstant +wal-checkpoint-outcome-size+ 8
  "Version 1 coverage consists of PGCKPT02 bit 8 and a signed maximum.")

(defun wal-outcome-fields-valid-p (facts)
  (loop for key in facts by #'cddr
        count (eq key :outcome-max-time) into count
        finally (return (or (zerop count)
                            (and (= count 1)
                                 (typep (getf facts :outcome-max-time) '(signed-byte 64)))))))

(defun wal-checkpoint-snapshot-length-p (length)
  (member length '(88 96 104 112 120 136 144 152 160 168) :test #'=))

(defun wal-checkpoint-record-size (&optional facts)
  "Plan placement from the same frozen optional facts used by the encoder."
  (unless (and (wal-control-resource-fields-valid-p facts)
               (wal-checkpoint-commit-ts-fields-valid-p facts)
               (wal-outcome-fields-valid-p facts)
               (wal-checkpoint-full-page-writes-fields-valid-p facts)
               (wal-checkpoint-logical-decoding-fields-valid-p facts))
    (error "invalid checkpoint facts"))
  (+ +wal-header-size+
     (if (wal-control-resource-parameters facts)
         +wal-checkpoint-resource-snapshot-size+
         +wal-checkpoint-snapshot-size+)
     (if (getf facts :oldest-commit-ts-xid) +wal-checkpoint-commit-ts-size+ 0)
     (if (getf facts :outcome-max-time) +wal-checkpoint-outcome-size+ 0)
     (if (getf facts :logical-on-start-lsn) +wal-checkpoint-logical-interval-size+ 0)))

(defun wal-checkpoint-record-length-p (length)
  (or (= length +wal-header-size+)
      (wal-checkpoint-snapshot-length-p (- length +wal-header-size+))))

(defun wal-checkpoint-snapshot-valid-p (snapshot)
  "Check checkpoint coordinates and optional resource and status facts.
Full-page-writes and logical-decoding facts may
be absent, NIL or T: absence is unknown, NIL is off and T is on.
The zero commit timestamp pair represents disabled tracking; absence preserves
unknown history. Ancestry requires separate history validation."
  (let ((version (getf snapshot :version))
        (start (getf snapshot :start)) (end (getf snapshot :end))
        (redo (getf snapshot :redo)) (next (getf snapshot :next-xid))
        (reserved (getf snapshot :xid-reserved-through))
        (oid (getf snapshot :next-oid)) (active (getf snapshot :oldest-active-xid)))
    (and (eql version 2)
         (wal-control-resource-fields-valid-p snapshot)
         (wal-checkpoint-commit-ts-fields-valid-p snapshot)
         (wal-outcome-fields-valid-p snapshot)
         (wal-checkpoint-full-page-writes-fields-valid-p snapshot)
         (wal-checkpoint-logical-decoding-fields-valid-p snapshot)
         (every (lambda (value) (typep value '(unsigned-byte 64)))
                (list start end redo reserved))
         (typep next '(integer 3 18446744073709551616))
         (typep active '(integer 0 18446744073709551616))
         (= end (+ start (wal-checkpoint-record-size snapshot)))
         (= (floor start +wal-segment-size+) (floor (1- end) +wal-segment-size+))
         (= redo start) (<= next (1+ reserved)) (<= 2 reserved)
         (or (zerop active) (<= 3 active next))
         (or (null oid) (typep oid '(unsigned-byte 64)))
         (typep (getf snapshot :time) '(signed-byte 64))
         (typep (getf snapshot :timeline) '(integer 1 4294967295))
         (typep (getf snapshot :prev-timeline) '(integer 1 4294967295))
         (or (null (wal-control-resource-parameters snapshot))
             (and (<= (getf snapshot :resource-lsn) start)
                  (<= (getf snapshot :resource-timeline) (getf snapshot :timeline))))
         (wal-logical-on-interval-valid-p
          (getf snapshot :logical-decoding-enabled)
          (getf snapshot :logical-on-start-lsn) (getf snapshot :logical-on-start-timeline)
          start (getf snapshot :timeline))
         (<= (getf snapshot :prev-timeline) (getf snapshot :timeline)))))

(defun wal-encode-checkpoint-snapshot (snapshot)
  "Encode a validated checkpoint snapshot.
PGCKPT02 uses flags for one-past FullXIDs. Bit 3 marks full-page-writes
presence and bit 4 its value; bits 5 and 6 do the same for logical decoding.
These status bits add no payload bytes.
Resource facts add 48 bytes. Bit 7 adds the final 16-byte ON interval.
Bit 8 adds the maximum observed outcome time before the ON interval.
Flag bit 2 adds the eight-byte oldest and newest u32 commit timestamp pair
after the base payload and any resource extension. Currently, both values
must be zero. Absence preserves unknown history."
  (unless (wal-checkpoint-snapshot-valid-p snapshot) (error "invalid native checkpoint snapshot"))
  (let* ((bytes (make-array (- (wal-checkpoint-record-size snapshot) +wal-header-size+)
                            :element-type '(unsigned-byte 8) :initial-element 0))
         (next-exhausted (= (getf snapshot :next-xid) 18446744073709551616))
         (active-exhausted (= (getf snapshot :oldest-active-xid) 18446744073709551616)))
    (replace bytes #(80 71 67 75 80 84 48 50))
    (loop for key in '(:start :end :redo :next-xid :xid-reserved-through :next-oid)
          for offset from 8 by 8 for value = (or (getf snapshot key) 0)
          do (wal-set-u64 bytes offset (if (= value 18446744073709551616) 0 value)))
    (wal-set-i64 bytes 56 (getf snapshot :time))
    (wal-set-u32 bytes 64 (getf snapshot :timeline))
    (wal-set-u32 bytes 68 (getf snapshot :prev-timeline))
    (wal-set-u64 bytes 72 (if active-exhausted 0 (getf snapshot :oldest-active-xid)))
    (when (getf snapshot :next-oid) (wal-set-u32 bytes 80 1))
    (wal-set-u32 bytes 84 (logior (if next-exhausted 1 0) (if active-exhausted 2 0)
                                  (if (getf snapshot :oldest-commit-ts-xid) 4 0)
                                  (if (get-properties snapshot '(:full-page-writes)) 8 0)
                                  (if (getf snapshot :full-page-writes) 16 0)
                                  (if (get-properties snapshot '(:logical-decoding-enabled)) 32 0)
                                  (if (getf snapshot :logical-decoding-enabled) 64 0)
                                  (if (getf snapshot :logical-on-start-lsn) 128 0)
                                  (if (getf snapshot :outcome-max-time) 256 0)))
    (when (getf snapshot :resource-parameters)
      (replace bytes (wal-encode-resource-fact (wal-copy-control-resource-fields snapshot)) :start1 88))
    (let ((offset (if (getf snapshot :resource-parameters)
                      +wal-checkpoint-resource-snapshot-size+
                      +wal-checkpoint-snapshot-size+)))
      (when (getf snapshot :oldest-commit-ts-xid)
        (wal-set-u32 bytes offset (getf snapshot :oldest-commit-ts-xid))
        (wal-set-u32 bytes (+ offset 4) (getf snapshot :newest-commit-ts-xid))
        (incf offset +wal-checkpoint-commit-ts-size+))
      (when (getf snapshot :outcome-max-time)
        (wal-set-i64 bytes offset (getf snapshot :outcome-max-time))))
    (when (getf snapshot :logical-on-start-lsn)
      (let ((offset (- (length bytes) +wal-checkpoint-logical-interval-size+)))
        (wal-set-u64 bytes offset (getf snapshot :logical-on-start-lsn))
        (wal-set-u32 bytes (+ offset 8) (getf snapshot :logical-on-start-timeline))))
    bytes))

(defun wal-decode-checkpoint-snapshot (bytes)
  "Decode a checkpoint payload covered by WAL or control CRC.
PGCKPT02 flag bit 2 marks an eight-byte commit timestamp pair after the base
and any 48-byte resource extension. Bits 3 and 4 mark full-page-writes
presence and value; bits 5 and 6 mark logical decoding presence and value.
These four bits do not change payload length, and a value without presence is
invalid. Bit 8 adds a signed outcome maximum after the optional commit
timestamp pair. Bit 7 adds a final 16-byte ON interval."
  (unless (wal-checkpoint-snapshot-length-p (length bytes))
    (error "invalid checkpoint snapshot length"))
  (let* ((flags (wal-u32 bytes 84))
         (commit-ts-p (logbitp 2 flags))
         (interval-p (logbitp 7 flags))
         (covered (logbitp 8 flags))
         (resource-end (- (length bytes) (if commit-ts-p +wal-checkpoint-commit-ts-size+ 0)
                          (if covered +wal-checkpoint-outcome-size+ 0)
                          (if interval-p +wal-checkpoint-logical-interval-size+ 0))))
    (unless (and (equalp (subseq bytes 0 8) #(80 71 67 75 80 84 48 50))
                 (<= flags 511)
                 (or (not (logbitp 4 flags)) (logbitp 3 flags))
                 (or (not (logbitp 6 flags)) (logbitp 5 flags))
                 (or (not interval-p)
                     (and (logbitp 5 flags) (logbitp 6 flags)
                          (zerop (wal-u32 bytes (- (length bytes) 4)))))
                 (member resource-end
                         (list +wal-checkpoint-snapshot-size+ +wal-checkpoint-resource-snapshot-size+))
                 (member (wal-u32 bytes 80) '(0 1))
                 (or (= 1 (wal-u32 bytes 80)) (zerop (wal-u64 bytes 48)))
                 (or (not (logbitp 0 flags)) (zerop (wal-u64 bytes 32)))
                 (or (not (logbitp 1 flags)) (zerop (wal-u64 bytes 72))))
      (error "corrupt or unsupported native checkpoint snapshot"))
    (let ((snapshot
            (list :version 2 :start (wal-u64 bytes 8) :end (wal-u64 bytes 16)
                  :redo (wal-u64 bytes 24)
                  :next-xid (if (logbitp 0 flags) 18446744073709551616 (wal-u64 bytes 32))
                  :xid-reserved-through (wal-u64 bytes 40)
                  :next-oid (when (= 1 (wal-u32 bytes 80)) (wal-u64 bytes 48))
                  :time (wal-i64 bytes 56) :timeline (wal-u32 bytes 64)
                  :prev-timeline (wal-u32 bytes 68)
                  :oldest-active-xid (if (logbitp 1 flags) 18446744073709551616 (wal-u64 bytes 72)))))
      (when (= resource-end +wal-checkpoint-resource-snapshot-size+)
        (setf snapshot
              (append snapshot
                      (wal-decode-resource-fact
                       (subseq bytes +wal-checkpoint-snapshot-size+
                               +wal-checkpoint-resource-snapshot-size+)))))
      (when commit-ts-p
        (setf snapshot
              (append snapshot
                      (list :oldest-commit-ts-xid (wal-u32 bytes resource-end)
                            :newest-commit-ts-xid (wal-u32 bytes (+ resource-end 4))))))
      (when covered
        (let ((offset (+ resource-end (if commit-ts-p +wal-checkpoint-commit-ts-size+ 0))))
          (setf snapshot (append snapshot (wal-outcome-time-fields (wal-i64 bytes offset))))))
      (when (logbitp 3 flags)
        (setf snapshot (append snapshot (list :full-page-writes (logbitp 4 flags)))))
      (when (logbitp 5 flags)
        (setf snapshot (append snapshot (list :logical-decoding-enabled (logbitp 6 flags)))))
      (when interval-p
        (let ((offset (- (length bytes) +wal-checkpoint-logical-interval-size+)))
          (setf snapshot (append snapshot
                                 (list :logical-on-start-lsn (wal-u64 bytes offset)
                                       :logical-on-start-timeline (wal-u32 bytes (+ offset 8)))))))
      (unless (wal-checkpoint-snapshot-valid-p snapshot)
        (error "invalid native checkpoint snapshot"))
      snapshot)))

(defun wal-checkpoint-record-snapshot (record)
  "Decode the native checkpoint snapshot and bind it to the record coordinates."
  (unless (and (= (wal-record-type record) +wal-record-checkpoint+)
               (= (wal-record-version record) +wal-version+)
               (zerop (wal-record-xid record)))
    (error "invalid native checkpoint record"))
  (let ((snapshot (wal-decode-checkpoint-snapshot (wal-record-payload record))))
    (unless (and (= (wal-record-start record) (getf snapshot :start))
                 (= (wal-record-end record) (getf snapshot :end)))
      (error "checkpoint snapshot differs from its WAL record"))
    snapshot))

(defun wal-next-outcome-time (maximum record)
  "Fold complete terminals in replay order and verify each later checkpoint.
A checkpoint cannot repair an earlier gap. Restore-point creation time
never contributes to a transaction time target."
  (when maximum
    (if (= (wal-record-type record) +wal-record-checkpoint+)
        (progn
          (unless (eql maximum (getf (wal-checkpoint-record-snapshot record) :outcome-max-time))
            (error "checkpoint transaction outcome coverage differs from preceding WAL"))
          maximum)
        (multiple-value-bind (kind xid timestamp) (wal-record-outcome record)
          (declare (ignore xid))
          (if (member kind '(:commit :abort)) (max maximum timestamp) maximum)))))

(defun wal-read-checkpoint-record (start end)
  "Read the exact supported record length and validate the decoded snapshot."
  (unless (and (typep start '(unsigned-byte 64)) (typep end '(unsigned-byte 64))
               (wal-checkpoint-snapshot-length-p (- end start +wal-header-size+))
               (= (floor start +wal-segment-size+) (floor (1- end) +wal-segment-size+)))
    (error "invalid checkpoint record coordinates"))
  (let ((bytes (make-array (- end start) :element-type '(unsigned-byte 8)))
        (path (wal-read-segment-path (floor start +wal-segment-size+))))
    (flet ((read-exact (stream)
             (unless (and (file-position stream (mod start +wal-segment-size+))
                          (= (read-sequence bytes stream) (length bytes)))
               (error "truncated checkpoint record"))))
      (if *physical-image-context*
          (call-with-physical-image-input path #'read-exact :element-type '(unsigned-byte 8))
          (let ((stream (open-bounded-regular-file path +wal-segment-size+)))
            (unwind-protect (read-exact stream) (close stream)))))
    (let ((record (wal-decode-record bytes start)))
      (wal-checkpoint-record-snapshot record)
      record)))

(defun wal-checkpoint-record-start (&optional (end *wal-checkpoint-lsn*)
                                      (snapshot *wal-checkpoint-snapshot*))
  "Return the recorded start of the checkpoint ending at END.
Nonzero END requires its matching snapshot because checkpoint records vary in size."
  (cond ((zerop end) 0)
        ((and snapshot (eql end (getf snapshot :end)))
         (getf snapshot :start))
        (t (error "missing or mismatched WAL checkpoint copy for end ~a" end))))

(defun wal-checkpoint-snapshot-hex (snapshot)
  "Encode a supported native snapshot for the control file."
  (wal-uppercase-hex (wal-encode-checkpoint-snapshot snapshot)))

(defun wal-checkpoint-snapshot-from-hex (text)
  "Decode and validate a supported checkpoint snapshot from control metadata."
  (unless (and (evenp (length text))
               (wal-checkpoint-snapshot-length-p (/ (length text) 2))
               (every (lambda (char) (digit-char-p char 16)) text))
    (error "invalid checkpoint control snapshot encoding"))
  (let ((bytes (make-array (/ (length text) 2) :element-type '(unsigned-byte 8))))
    (loop for index below (length bytes)
          do (setf (aref bytes index)
                   (parse-integer text :start (* index 2) :end (+ (* index 2) 2) :radix 16)))
    (wal-decode-checkpoint-snapshot bytes)))

(declaim (special *xid-lock* *next-xid* *xid-batch-end* *active-xids* *catalog*))

(declaim (notinline catalog-next-oid))

(defun wal-capture-checkpoint-snapshot (start &optional resource-facts)
  "Called with writer and WAL locks, sample counters under XID lock, as C does.
Copy the caller's frozen resource, commit timestamp, full-page-writes and
logical-decoding facts into the snapshot. Omitted facts remain unknown; a
present NIL Boolean is off and T is on. The caller establishes policy and
plans the record size before choosing START."
  (sb-thread:with-mutex (*xid-lock*)
    (let* ((next *next-xid*)
           (active (reduce #'min *active-xids* :initial-value next))
           (snapshot (append (list :version 2 :start start :end (+ start (wal-checkpoint-record-size resource-facts))
                                   ;; Native checkpoints synchronously install every preceding page.
                                   :redo start :next-xid next :xid-reserved-through (1- *xid-batch-end*)
                                   :next-oid (when *catalog* (catalog-next-oid *catalog*))
                                   :time (- (get-universal-time) 2208988800)
                                   :timeline *wal-insert-timeline* :prev-timeline *wal-prev-timeline* :oldest-active-xid active)
                             (wal-copy-control-resource-fields resource-facts)
                             (wal-copy-checkpoint-commit-ts-fields resource-facts)
                             (wal-outcome-time-fields (getf resource-facts :outcome-max-time))
                             (wal-copy-checkpoint-full-page-writes-fields resource-facts)
                             (wal-copy-checkpoint-logical-decoding-fields resource-facts))))
      (unless (wal-checkpoint-snapshot-valid-p snapshot)
        (error "source allocation state cannot be represented in checkpoint"))
      snapshot)))
