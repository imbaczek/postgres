;;;; Recovery control, exclusion markers and signal files.
(in-package #:pg)

(defun recovery-read-bytes (path &key (maximum (* 16 1024 1024)))
  "Read bounded control metadata without creating or changing any file."
  (read-bounded-regular-file path maximum :minimum 1))

(defun physical-recovery-marker-bytes ()
  "Canonical recovery exclusion marker shared by creation and both startup paths."
  (string->bytes (format nil "PGPHYSICAL-RECOVERY-REQUIRED-1~%")))

(defun physical-recovery-check-required-marker ()
  "Validate the exact bounded guard before ordinary or pending reconstruction."
  (let* ((path (merge-pathnames "recovery.required" *pgdata*))
         (stat (sb-posix:lstat (namestring path))))
    (unless (= (logand (sb-posix:stat-mode stat) sb-posix:s-ifmt) sb-posix:s-ifreg)
      (error "physical recovery marker is not a regular file"))
    (unless (equalp (recovery-read-bytes path :maximum 128) (physical-recovery-marker-bytes))
      (error "corrupt physical recovery marker"))))

(defun physical-recovery-control-path (&optional (directory *pgdata*))
  (merge-pathnames "physical-recovery.control" directory))

(defun physical-recovery-selection-fields-valid-p (phase version base applied target digest)
  "Check selected-history fields without conflating base, applied and target timelines.
An absent selection requires the applied timeline to remain the base timeline."
  (if (or target digest)
      (and (member phase '(2 3)) (member version '(3 4))
           (typep target '(integer 1 4294967295)) (> target base)
           (typep digest '(unsigned-byte 64))
           (typep applied '(integer 1 4294967295)) (<= base applied target))
      (eql applied base)))

(defun physical-recovery-control-valid-p (control)
  "Validate recovery progress and a pending child's local identity.

A retained reference is allowed only in pending control and must match its base
timeline, checkpoint, manifest digest and applied end. This checks fields, not
the referenced archive. FPW and logical fact shapes and their exact applied
boundaries are checked here; selected-history geometry, source identity and the
verified WAL prefix require separate proof.
Promotion FPW and logical intents are allowed only in pending control. A present
NIL means OFF; an absent key preserves the old image. Logical status and WAL
level must be supplied together as a valid pair, distinct from the source fact."
  (destructuring-bind (&key phase system-id timeline manifest-digest checkpoint
                         applied next-xid db-state state-time (control-version 3)
                         (applied-timeline timeline) history-target history-digest
                         promotion-child promotion-generation promotion-source-namespace retained-reference resource-fact fpw-fact logical-fact
                         (promotion-full-page-writes nil promotion-fpw-intent-p)
                         (promotion-logical-decoding-enabled nil promotion-logical-intent-p)
                         (promotion-wal-level nil promotion-wal-level-p) logical-slot-evidence-digest archive-plan
                       &allow-other-keys)
      control
    (and (member phase '(0 1 2 3))
         (eql control-version (if (= phase 3) 4 3))
         (typep timeline '(integer 1 4294967295))
         (every (lambda (value) (typep value '(unsigned-byte 64)))
                (list system-id manifest-digest checkpoint applied))
         (or (not promotion-fpw-intent-p)
             (and (= phase 3) (member promotion-full-page-writes '(nil t))))
         (eql promotion-logical-intent-p promotion-wal-level-p)
         (or (not promotion-logical-intent-p)
             (and (= phase 3)
                  (physical-logical-promotion-intent-valid-p
                   promotion-logical-decoding-enabled promotion-wal-level)))
         (or (null resource-fact)
             (and (typep applied-timeline '(integer 1 4294967295))
                  (wal-resource-fact-valid-p resource-fact)
                  (<= (getf resource-fact :resource-lsn) applied)
                  (<= (getf resource-fact :resource-timeline) applied-timeline)))
         (or (null fpw-fact)
             (physical-fpw-fact-at-p fpw-fact applied applied-timeline))
         (or (null logical-fact)
             (physical-logical-fact-at-p logical-fact applied applied-timeline))
         (or (null archive-plan)
             (archive-recovery-plan-valid-p archive-plan phase timeline checkpoint applied history-target))
         (or (null logical-slot-evidence-digest)
             (and (= phase 3) retained-reference
                  (typep logical-slot-evidence-digest '(unsigned-byte 64))))
         (or (null retained-reference)
             (and (= phase 3)
                  (wal-retained-reference-valid-p retained-reference)
                  (eql timeline (getf retained-reference :base-timeline))
                  (eql checkpoint (getf retained-reference :base))
                  (eql manifest-digest (getf retained-reference :manifest-digest))
                  (eql applied (getf retained-reference :end))))
         (physical-recovery-selection-fields-valid-p
          phase control-version timeline applied-timeline history-target history-digest)
         (integerp next-xid)
         (<= 3 next-xid 18446744073709551616)
         (<= 32 checkpoint applied)
         (or (member phase '(2 3)) (= checkpoint applied))
         (or (plusp phase) (zerop manifest-digest))
         (if (= phase 3)
             (and (typep promotion-child '(integer 2 4294967295))
                  (> promotion-child applied-timeline)
                  (typep promotion-generation '(unsigned-byte 64))
                  (eq promotion-source-namespace :timeline)
                  (eql db-state +db-in-archive-recovery+))
             (and (null promotion-child)
                  (null promotion-generation) (null promotion-source-namespace)))
         (typep state-time '(signed-byte 64))
         (if (zerop phase)
             (eql db-state +db-startup+)
             (member db-state (list +db-in-archive-recovery+
                                    +db-shutdowned-in-recovery+))))))

(defun physical-recovery-write-retained-reference (bytes offset reference)
  "Write the 44-byte retained reference at OFFSET in BYTES."
  (wal-set-u64 bytes offset (getf reference :root-id))
  (wal-set-u32 bytes (+ offset 8) (getf reference :base-timeline))
  (loop for key in '(:base :manifest-digest :end :end-digest)
        for position from (+ offset 12) by 8
        do (wal-set-u64 bytes position (getf reference key))))

(defun physical-recovery-read-retained-reference (bytes offset)
  "Read a 44-byte retained reference from BYTES at OFFSET."
  (list :root-id (wal-u64 bytes offset) :base-timeline (wal-u32 bytes (+ offset 8))
        :base (wal-u64 bytes (+ offset 12)) :manifest-digest (wal-u64 bytes (+ offset 20))
        :end (wal-u64 bytes (+ offset 28)) :end-digest (wal-u64 bytes (+ offset 36))))

(defun physical-recovery-control-image (phase system-id timeline manifest-digest checkpoint applied next-xid
                                        &key (db-state (if (zerop phase) +db-startup+ +db-in-archive-recovery+))
                                          (state-time (- (get-universal-time) 2208988800))
                                          (applied-timeline timeline) history-target history-digest
                                          promotion-child promotion-generation promotion-source-namespace retained-reference resource-fact fpw-fact logical-fact
                                          (promotion-full-page-writes nil promotion-fpw-intent-p)
                                          (promotion-logical-decoding-enabled nil promotion-logical-intent-p)
                                          (promotion-wal-level nil promotion-wal-level-p)
                                          logical-slot-evidence-digest archive-plan)
  "Encode recovery progress and optional extensions under one CRC.
Ordinary and pending images may append resource and source FPW facts. Pending
images may then append a 17-byte FPW intent and an 18-byte logical intent, in
that order. An optional 88- or 104-byte source logical fact follows; phase bit 30 marks
its presence and bit 31 marks next-XID exhaustion. The intents record policies
independently of source facts: a supplied NIL means OFF, while an absent argument
omits that extension. Logical status and configured WAL level must be supplied
together as a valid pair. Bit 28 marks an ordinary archive
target and optional reached position after the logical fact. All extensions
precede the single outer CRC; these
extensions do not change the format version."
  (let* ((pending (= phase 3)) (version (if pending 4 3))
                               (extension-start (if pending 84 68))
                               (selected (not (null history-target)))
                               (reference-offset (+ extension-start (if selected 16 0)))
                               (resource-offset (+ reference-offset (if retained-reference 44 0)))
                               (fpw-offset (+ resource-offset (if resource-fact +wal-resource-fact-size+ 0)))
                               (intent-offset (+ fpw-offset (if fpw-fact +physical-fpw-fact-size+ 0)))
                               (logical-intent-offset (+ intent-offset (if promotion-fpw-intent-p +physical-promotion-fpw-intent-size+ 0)))
                               (logical-offset (+ logical-intent-offset
                                                  (if promotion-logical-intent-p +physical-promotion-logical-intent-size+ 0)))
                               (evidence-offset (+ logical-offset (if logical-fact (physical-logical-fact-image-size logical-fact) 0)))
                               (crc-offset (+ evidence-offset (if logical-slot-evidence-digest 8 0)
                                              (if archive-plan +archive-recovery-plan-size+ 0))))
    (unless (physical-recovery-control-valid-p
             (append (list :control-version version :phase phase :system-id system-id :timeline timeline
                           :manifest-digest manifest-digest :checkpoint checkpoint :applied applied
                           :next-xid next-xid :db-state db-state :state-time state-time
                           :applied-timeline applied-timeline :history-target history-target :history-digest history-digest
                           :promotion-child promotion-child :promotion-generation promotion-generation
                           :promotion-source-namespace promotion-source-namespace :retained-reference retained-reference
                           :resource-fact resource-fact :fpw-fact fpw-fact :logical-fact logical-fact
                           :logical-slot-evidence-digest logical-slot-evidence-digest :archive-plan archive-plan)
                     (when promotion-fpw-intent-p
                       (list :promotion-full-page-writes promotion-full-page-writes))
                     (when promotion-logical-intent-p
                       (list :promotion-logical-decoding-enabled promotion-logical-decoding-enabled))
                     (when promotion-wal-level-p (list :promotion-wal-level promotion-wal-level))))
      (error "unrepresentable physical recovery control state"))
    (let ((bytes (make-array (+ crc-offset 4) :element-type '(unsigned-byte 8) :initial-element 0)))
      (replace bytes (if pending #(80 71 82 83 84 65 84 52) #(80 71 82 83 84 65 84 51)))
      (wal-set-u32 bytes 8 (logior phase (if archive-plan #x10000000 0)
                                   (if logical-slot-evidence-digest #x20000000 0)
                                   (if logical-fact #x40000000 0)
                                   (if (= next-xid 18446744073709551616) #x80000000 0)))
      (wal-set-u32 bytes 12 timeline)
      (wal-set-u64 bytes 16 system-id)
      (wal-set-u64 bytes 24 manifest-digest)
      (wal-set-u64 bytes 32 checkpoint)
      (wal-set-u64 bytes 40 applied)
      (wal-set-u64 bytes 48 (if (= next-xid 18446744073709551616) 0 next-xid))
      (wal-set-u32 bytes 56 db-state)
      (wal-set-i64 bytes 60 state-time)
      (when pending
        (wal-set-u32 bytes 68 promotion-child)
        (wal-set-u32 bytes 72 1)
        (wal-set-u64 bytes 76 promotion-generation))
      (when selected
        (wal-set-u32 bytes extension-start applied-timeline)
        (wal-set-u32 bytes (+ extension-start 4) history-target)
        (wal-set-u64 bytes (+ extension-start 8) history-digest))
      (when retained-reference
        (physical-recovery-write-retained-reference bytes reference-offset retained-reference))
      (when resource-fact
        (replace bytes (wal-encode-resource-fact resource-fact) :start1 resource-offset))
      (when fpw-fact
        (replace bytes (physical-fpw-encode-fact fpw-fact) :start1 fpw-offset))
      (when promotion-fpw-intent-p
        (replace bytes (physical-fpw-encode-promotion-intent promotion-full-page-writes) :start1 intent-offset))
      (when promotion-logical-intent-p
        (replace bytes (physical-logical-encode-promotion-intent promotion-logical-decoding-enabled promotion-wal-level)
                 :start1 logical-intent-offset))
      (when logical-fact
        (replace bytes (physical-logical-encode-fact logical-fact) :start1 logical-offset))
      (when logical-slot-evidence-digest
        (wal-set-u64 bytes evidence-offset logical-slot-evidence-digest))
      (when archive-plan
        (replace bytes (archive-recovery-encode-plan archive-plan) :start1 evidence-offset))
      (wal-set-u32 bytes crc-offset (wal-crc32 bytes))
      bytes)))

(defun physical-recovery-decode-control (bytes)
  "Decode an exact native control layout and verify its CRC before accepting facts.
The optional source FPW fact, pending-only FPW and logical intents, and source
logical fact precede the CRC in that order. Bit 28 marks the ordinary archive target trailer.
Bit 29 marks the pending slot evidence
digest immediately before the CRC. Bit 30 marks the logical fact and bit 31 marks
next-XID exhaustion. After stripping evidence and the logical fact, length modulo
four identifies no intent, FPW, logical or both.
The decoder checks intent magic, value and reserved bytes. An absent intent
leaves that policy unspecified; a present NIL means OFF independently of source facts.
A logical intent yields both its status and configured WAL level."
  (multiple-value-bind (logical-size logical-p evidence-offset archive-offset) (physical-logical-control-core-size bytes)
    (multiple-value-bind (size promotion-fpw-intent-p promotion-logical-intent-p)
        (physical-promotion-intents-core-size logical-size)
      (unless (member size '(72 88 104 120 132 136 144 148 152 160 176 180
                             192 196 204 208 220 224 252 268))
        (error "invalid physical recovery control length"))
      (let* ((magic (subseq bytes 0 8))
             (ordinary (equalp magic #(80 71 82 83 84 65 84 51)))
             (child (equalp magic #(80 71 82 83 84 65 84 52)))
             (fpw (or (and ordinary (member size '(144 160 192 208)))
                      (and child (member size '(160 176 204 208 220 224 252 268)))))
             (resource-size (- size (if fpw +physical-fpw-fact-size+ 0)))
             (resources (or (and ordinary (member resource-size '(120 136)))
                            (and child (member resource-size '(136 152 180 196)))))
             (layout-size (- resource-size (if resources +wal-resource-fact-size+ 0)))
             (version (cond
                        ((and ordinary (member layout-size '(72 88))) 3)
                        ((and child (member layout-size '(88 104 132 148))) 4)))
             (pending (eql version 4))
             (extension-start (if pending 84 68))
             (retained (and pending (member layout-size '(132 148))))
             (selected (= layout-size (+ extension-start 20 (if retained 44 0))))
             (logical-offset (- logical-size 4))
             (crc-offset (- (length bytes) 4))
             (copy (copy-seq bytes)) (crc (wal-u32 copy crc-offset))
             (raw-phase (wal-u32 bytes 8))
             (exhausted (logbitp 31 raw-phase)))
        (wal-set-u32 copy crc-offset 0)
        (unless (and version
                     (= crc (wal-crc32 copy))
                     (or (not exhausted) (zerop (wal-u64 bytes 48))))
          (error "corrupt or unsupported physical recovery control"))
        (when (and pending (zerop (wal-u32 bytes 72)))
          (error "legacy WAL namespace in pending promotion control"))
        (when (and (or promotion-fpw-intent-p promotion-logical-intent-p) (not pending))
          (error "promotion policy intent requires pending recovery control"))
        (let ((control
                (list :control-version version
                      :phase (logand raw-phase #x0fffffff)
                      :timeline (wal-u32 bytes 12)
                      :system-id (wal-u64 bytes 16) :manifest-digest (wal-u64 bytes 24)
                      :checkpoint (wal-u64 bytes 32) :applied (wal-u64 bytes 40)
                      :next-xid (if exhausted 18446744073709551616 (wal-u64 bytes 48))
                      :db-state (wal-u32 bytes 56)
                      :state-time (wal-i64 bytes 60))))
          (when pending
            (setf (getf control :promotion-child) (wal-u32 bytes 68)
                  (getf control :promotion-source-namespace)
                  (when (= (wal-u32 bytes 72) 1) :timeline)
                  (getf control :promotion-generation) (wal-u64 bytes 76)))
          (when selected
            (setf (getf control :applied-timeline) (wal-u32 bytes extension-start)
                  (getf control :history-target) (wal-u32 bytes (+ extension-start 4))
                  (getf control :history-digest) (wal-u64 bytes (+ extension-start 8))))
          (when retained
            (setf (getf control :retained-reference)
                  (physical-recovery-read-retained-reference bytes (- layout-size 48))))
          (when resources
            (setf (getf control :resource-fact)
                  (wal-decode-resource-fact
                   (subseq bytes (- resource-size 52) (- resource-size 4)))))
          (when fpw
            (setf (getf control :fpw-fact)
                  (physical-fpw-decode-fact (subseq bytes (- size 76) (- size 4)))))
          (when promotion-fpw-intent-p
            (setf (getf control :promotion-full-page-writes)
                  (physical-fpw-decode-promotion-intent
                   (subseq bytes (- size 4) (+ (- size 4) +physical-promotion-fpw-intent-size+)))))
          (when promotion-logical-intent-p
            (multiple-value-bind (enabled level)
                (physical-logical-decode-promotion-intent
                 (subseq bytes (- logical-offset +physical-promotion-logical-intent-size+) logical-offset))
              (setf (getf control :promotion-logical-decoding-enabled) enabled
                    (getf control :promotion-wal-level) level)))
          (when logical-p
            (setf (getf control :logical-fact)
                  (physical-logical-decode-fact (subseq bytes logical-offset (or archive-offset evidence-offset crc-offset)))))
          (when archive-offset
            (setf (getf control :archive-plan)
                  (archive-recovery-decode-plan (subseq bytes archive-offset crc-offset) (getf control :timeline))))
          (when evidence-offset
            (setf (getf control :logical-slot-evidence-digest) (wal-u64 bytes evidence-offset)))
          (unless (physical-recovery-control-valid-p control)
            (error "corrupt or unsupported physical recovery control"))
          control)))))

(defun physical-recovery-read-control (directory &key missing-ok)
  "Read and validate recovery control. With MISSING-OK, allow an absent file."
  (let ((path (physical-recovery-control-path directory)))
    (when (or (not missing-ok) (wal-namespace-file-stat path t))
      (physical-recovery-decode-control
       (recovery-read-bytes path :maximum +physical-recovery-control-maximum-bytes+)))))

(defvar *physical-recovery-control-test-hook* nil
  "Optional deterministic hook for recovery control publication failures.")

(defun physical-recovery-control-test-point (point state)
  (when *physical-recovery-control-test-hook*
    (funcall *physical-recovery-control-test-hook* point state)))

(defun physical-recovery-persist-control-bytes (bytes db-state)
  "Sync and atomically publish encoded bytes; the caller installs runtime state."
  (let ((path (physical-recovery-control-path)))
    (physical-recovery-control-test-point :before-write db-state)
    (with-atomic-output
        (stream path (make-pathname :type "tmp" :defaults path) *pgdata*
                :element-type '(unsigned-byte 8)
                :fsync-function
                (lambda (fd)
                  (physical-recovery-control-test-point :before-fsync db-state)
                  (sb-posix:fsync fd)
                  (physical-recovery-control-test-point :after-fsync db-state))
                :before-rename (lambda () (physical-recovery-control-test-point :before-rename db-state))
                :after-rename (lambda () (physical-recovery-control-test-point :after-rename db-state))
                :fsync-directory-function
                (lambda (directory)
                  (physical-recovery-control-test-point :before-directory-fsync db-state)
                  (fsync-directory directory)
                  (physical-recovery-control-test-point :after-directory-fsync db-state)))
      (write-sequence bytes stream))))

(defun physical-recovery-control-frontier (state applied)
  "Return the required or current position, timeline, resource, FPW and logical facts.
Check current and required facts at their respective replay positions. Before
required replay is reached, preserve its durable facts and position. A known
required fact must match at the boundary; later resource values may decrease,
but their reporting position cannot move backward. FPW and logical evidence are
reconciled against the required boundary and checked for later extension."
  (let* ((base (getf state :timeline))
         (runtime (getf state :replay-timeline base))
         (required (getf state :required-applied))
         (required-timeline (getf state :required-timeline base))
         (source (getf state :source-resource-fact))
         (minimum (getf state :required-resource-fact))
         (fpw-fact (physical-fpw-required-fact
                    (getf state :source-fpw-fact) (getf state :required-fpw-fact)
                    applied runtime required required-timeline))
         (logical-fact (physical-logical-required-fact
                        (getf state :source-logical-fact) (getf state :required-logical-fact)
                        applied runtime required required-timeline)))
    (unless (or (null source)
                (and (wal-resource-fact-valid-p source)
                     (<= (getf source :resource-lsn) applied)
                     (<= (getf source :resource-timeline) runtime)))
      (error "resource fact is outside the current replay frontier"))
    (unless (or (null minimum)
                (and required (wal-resource-fact-valid-p minimum)
                     (<= (getf minimum :resource-lsn) required)
                     (<= (getf minimum :resource-timeline) required-timeline)))
      (error "resource fact is outside the required recovery frontier"))
    (when (and required (= applied required) (/= runtime required-timeline))
      (error "replay timeline differs at the required applied boundary"))
    (when (and required (>= applied required) minimum)
      (unless (and source
                   (>= (getf source :resource-lsn) (getf minimum :resource-lsn))
                   (or (> (getf source :resource-lsn) (getf minimum :resource-lsn))
                       (equal source minimum))
                   (or (> applied required) (equal source minimum)))
        (error "reconstructed resources differ at the required recovery frontier")))
    (if (and required (< applied required))
        (values required required-timeline (wal-copy-control-resource-fields minimum) fpw-fact logical-fact)
        (values applied runtime (wal-copy-control-resource-fields source) fpw-fact logical-fact))))

(defun physical-recovery-write-control (state phase applied next-xid
                                        &key (db-state +db-in-archive-recovery+))
  "Publish ordinary progress and return a plist copy for the caller to install.
Copy current and required facts before I/O, and encode the selected logical fact
under the control CRC. Pending child state needs its dedicated publisher. An
ambiguous failure can leave disk advanced while the input remains unchanged;
the outer caller must fence it."
  (when *physical-recovery-failed-p*
    (error "failed recovery cannot publish ordinary progress"))
  (when (or (eql phase 3) (eql (getf state :phase) 3) (getf state :promotion-child)
            (eql 3 (getf *physical-recovery-state* :phase)))
    (error "pending native promotion requires a dedicated control publisher"))
  (when (and (= db-state +db-shutdowned-in-recovery+)
             (< applied (or (getf state :required-applied) applied)))
    (error "clean recovery has not reached its previously applied boundary"))
  (multiple-value-bind (required required-timeline resource-fact fpw-fact logical-fact) (physical-recovery-control-frontier state applied)
    (let* ((state (copy-list state))
           (next-xid (max next-xid (or (getf state :observed-next-xid) next-xid)))
           (time (- (get-universal-time) 2208988800))
           (bytes (physical-recovery-control-image
                   phase (getf state :system-id) (getf state :timeline)
                   (getf state :manifest-digest) (getf state :checkpoint) required next-xid
                   :applied-timeline required-timeline :resource-fact resource-fact :fpw-fact fpw-fact
                   :logical-fact logical-fact :archive-plan (getf state :archive-plan)
                   :history-target (getf state :history-target) :history-digest (getf state :history-digest)
                   :db-state db-state :state-time time)))
      (when (getf state :source-resource-fact)
        (setf (getf state :source-resource-fact)
              (wal-copy-control-resource-fields (getf state :source-resource-fact))))
      (if resource-fact
          (setf (getf state :required-resource-fact) (wal-copy-control-resource-fields resource-fact))
          (remf state :required-resource-fact))
      (when (getf state :source-fpw-fact)
        (setf (getf state :source-fpw-fact) (physical-fpw-copy-fact (getf state :source-fpw-fact))))
      (if fpw-fact
          (setf (getf state :required-fpw-fact) (physical-fpw-copy-fact fpw-fact))
          (remf state :required-fpw-fact))
      (when (getf state :source-logical-fact)
        (setf (getf state :source-logical-fact)
              (physical-logical-copy-fact (getf state :source-logical-fact))))
      (if logical-fact
          (setf (getf state :required-logical-fact) (physical-logical-copy-fact logical-fact))
          (remf state :required-logical-fact))
      (physical-recovery-persist-control-bytes bytes db-state)
      (setf (getf state :phase) phase
            (getf state :db-state) db-state
            (getf state :state-time) time
            (getf state :control-version) 3
            (getf state :required-applied) required
            (getf state :required-timeline) required-timeline
            (getf state :observed-next-xid) next-xid)
      (physical-recovery-control-test-point :after-write db-state)
      state)))

(defun physical-recovery-mark-target (directory)
  "Persist incomplete recovery role before any copied database files are created."
  (when (probe-file (physical-recovery-control-path directory))
    (error "physical recovery control already exists"))
  (wal-atomic-write-bytes
   (physical-recovery-control-path directory)
   (physical-recovery-control-image 0 (catalog-system-identifier) *wal-insert-timeline* 0
                                    *wal-checkpoint-lsn* *wal-durable-lsn* *next-xid*
                                    :resource-fact (wal-copy-control-resource-fields *wal-checkpoint-snapshot*))))

(defun physical-recovery-signal-found-p (name)
  "Check NAME for a recovery request, following symlinks as stat does.
Contents and size do not matter. Once stat succeeds, an open or fsync failure
does not cancel the request. Open nonblocking and fsync only regular files."
  (let ((path (namestring (merge-pathnames name *pgdata*))))
    (handler-case (sb-posix:stat path)
      (sb-posix:syscall-error () (return-from physical-recovery-signal-found-p nil)))
    (handler-case
        (let ((fd (port-open-file path
                                  (logior sb-posix:o-rdwr sb-posix:o-nonblock))))
          (unwind-protect
               (when (sb-posix:s-isreg (sb-posix:stat-mode (sb-posix:fstat fd)))
                 (sb-posix:fsync fd))
            (sb-posix:close fd)))
      (sb-posix:syscall-error () nil))
    t))

(defun physical-recovery-read-signal-mode ()
  "Read both signal names once at cold startup; standby takes precedence."
  (let ((standby (physical-recovery-signal-found-p "standby.signal"))
        (archive (physical-recovery-signal-found-p "recovery.signal")))
    (cond (standby :standby) (archive :archive))))

(defun physical-recovery-signal-retirement-stat (name)
  "Inspect the signal name itself before retirement, rejecting directories.
A missing name is harmless; other lstat failures stop cleanup."
  (handler-case
      (let ((stat (sb-posix:lstat (namestring (merge-pathnames name *pgdata*)))))
        (when (sb-posix:s-isdir (sb-posix:stat-mode stat))
          (error "recovery signal cannot be retired as a file: ~a" name))
        stat)
    (sb-posix:syscall-error (condition)
      (unless (= sb-posix:enoent (sb-posix:syscall-errno condition))
        (error condition)))))

(defun physical-recovery-unlink-signal (name)
  "Unlink the signal name if present, leaving any symlink target untouched."
  (when (physical-recovery-signal-retirement-stat name)
    (sb-posix:unlink (namestring (merge-pathnames name *pgdata*)))))
