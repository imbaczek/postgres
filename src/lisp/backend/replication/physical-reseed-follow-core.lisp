;;;; Validate the immutable reseed attempt, predecessor and generation history.

(in-package #:pg)

(defconstant +physical-reseed-follow-maximum-bytes+ (* 64 1024 1024))
(defconstant +physical-reseed-follow-proof-reserve+ 8192)

(defconstant +physical-reseed-follow-configuration-reserve+ 8192)

;; The target image is bounded separately from the larger install predecessor.
;; This reference describes the predecessor; an owner must verify the actual
;; install journal and its terminal state before relying on it.

(defun physical-reseed-follow-install-copy (value local stage)
  (physical-follow-check-plist value '(:identity :digest :body-crc :step))
  (let ((identity (getf value :identity)))
    (unless (and (listp identity) (= 8 (length identity))
                 (every (lambda (item) (typep item '(unsigned-byte 64))) (subseq identity 0 6))
                 (every (lambda (item) (typep item '(signed-byte 64))) (subseq identity 6))
                 (= (first identity) (getf local :device))
                 (plusp (second identity)) (= (third identity) #o100600) (= (fourth identity) 1)
                 (<= 1 (sixth identity) +physical-reseed-install-maximum-bytes+)
                 (not (member (second identity)
                              (list (getf local :inode) (getf local :lock-inode) (getf stage :inode))))
                 (typep (getf value :digest) '(unsigned-byte 64))
                 (typep (getf value :body-crc) '(unsigned-byte 32))
                 (typep (getf value :step) '(integer 1 100012)))
      (error "invalid target follow predecessor reference"))
    (list :identity (copy-list identity) :digest (getf value :digest)
          :body-crc (getf value :body-crc) :step (getf value :step))))

;; Keep bounded exact control and authentication evidence tied to the request.
;; These structural checks do not prove current disk contents or authentication
;; policy.  The phase-zero control's manifest digest is intentionally zero;
;; its exhausted next XID is the actual value, not an allocation reservation.

(defun physical-reseed-follow-base-copy (value request)
  (physical-follow-check-plist
   value (append '(:manifest-digest :checkpoint-start :recovery-control :wal-control :auth-files)
                 (when (get-properties value '(:logical-base-anchor)) '(:logical-base-anchor))))
  (let* ((recovery (physical-libpq-datum-octets (getf value :recovery-control) +physical-recovery-control-maximum-bytes+))
         (wal (physical-libpq-datum-octets (getf value :wal-control) (1+ +wal-control-maximum-bytes+)))
         (control (physical-recovery-decode-control recovery))
         (auth (physical-adoption-attempt-auth-copy (getf value :auth-files)))
         (anchor (when (get-properties value '(:logical-base-anchor))
                   (physical-logical-decode-base-anchor (getf value :logical-base-anchor)))))
    (unless (and (typep (getf value :manifest-digest) '(unsigned-byte 64))
                 (typep (getf value :checkpoint-start) '(unsigned-byte 64))
                 (zerop (getf control :phase))
                 (= (getf control :system-id) (getf request :system-id))
                 (= (getf control :timeline) (getf request :timeline)))
      (error "invalid target follow base identity"))
    (multiple-value-bind (checkpoint durable snapshot timeline checkpoint-timeline namespace metadata)
        (wal-decode-control-line (bytes->string wal))
      (declare (ignore namespace))
      (unless (and (= checkpoint durable (getf control :checkpoint) (getf control :applied))
                   (= timeline checkpoint-timeline (getf request :timeline))
                   (= (getf value :checkpoint-start)
                      (wal-checkpoint-record-start checkpoint snapshot))
                   (or (null metadata) (= (getf metadata :system-id) (getf request :system-id))))
        (error "target follow control images disagree")))
    (when (and anchor
               (not (physical-logical-fact-at-p anchor (getf control :checkpoint)
                                                (getf control :timeline))))
      (error "target follow logical base anchor disagrees with its frontier"))
    (dolist (entry auth)
      (unless (<= (second entry) (second (assoc (first entry) (physical-backup-metadata-bounds) :test #'equal)))
        (error "target follow authentication commitment exceeds its file bound")))
    (values
     (append
      (list :manifest-digest (getf value :manifest-digest) :checkpoint-start (getf value :checkpoint-start)
            :recovery-control (physical-libpq-octets-datum recovery)
            :wal-control (physical-libpq-octets-datum wal) :auth-files auth)
      (when anchor (list :logical-base-anchor (copy-seq (getf value :logical-base-anchor)))))
     control)))

;; Generations are contiguous from 1, names are unique, and every older entry
;; is canceled.  Coordinates bind each entry to the same base and receive point.

(defun physical-reseed-follow-generations-copy (entries request base control)
  (unless (and (listp entries) (<= (length entries) +physical-backup-lease-allocation-maximum-generation+))
    (error "target follow history exceeds its generation bound"))
  (let ((names nil))
    (loop for value in entries for generation from 1
          for row = (physical-reseed-follow-generation-copy value request)
          for coordinates = (getf row :coordinates)
          unless (and (= generation (getf row :generation))
                      (not (member (getf row :name) names :test #'equal))
                      (or (= generation (length entries)) (eq :canceled (getf row :phase)))
                      (= (getf coordinates :base) (getf coordinates :receive-lsn) (getf control :applied))
                      (= (getf coordinates :receive-timeline) (getf request :timeline))
                      (= (getf coordinates :manifest-digest) (getf base :manifest-digest))
                      (= (getf coordinates :receive-digest) #xCBF29CE484222325))
            do (error "target follow generation differs from its immutable base or history")
          do (push (getf row :name) names)
          collect row)))

(defun %physical-reseed-follow-core-copy (record)
  "Normalize the mandatory groups after literal bounds and the complete
field set have been checked. Optional groups must not affect this result."
  (let* ((attempt (physical-reseed-attempt-copy (getf record :attempt)))
         (stage (getf attempt :stage)) (request (getf attempt :request)))
    (unless (and (eql 1 (getf record :version)) (eq :premanifest (getf attempt :phase)) stage)
      (error "target follow journal requires its original installed attempt"))
    (let ((installation (physical-reseed-follow-install-copy
                         (getf record :install) (getf attempt :local) stage)))
      (multiple-value-bind (base control) (physical-reseed-follow-base-copy (getf record :base) request)
        (list :version 1 :attempt attempt :install installation :base base
              :generations (physical-reseed-follow-generations-copy
                            (getf record :generations) request base control))))))

;; Validate and copy the immutable attempt, install and phase-zero base evidence
;; with its generation history.  Structural validity does not prove disk state.
(defun physical-reseed-follow-core-copy (record)
  (physical-reseed-install-check-literal record)
  (physical-follow-check-plist record '(:version :attempt :install :base :generations))
  (%physical-reseed-follow-core-copy record))

;; Extract the core keys for validation without the optional configuration group.
(defun physical-reseed-follow-core-projection (record)
  (loop for key in '(:version :attempt :install :base :generations)
        append (list key (getf record key))))
