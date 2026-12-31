;;;; Validate, encode and publish native follow configuration.

(in-package #:pg)

(defun physical-follow-config-path ()
  (merge-pathnames "physical-follow.control" *pgdata*))

(defconstant +physical-follow-config-maximum-bytes+
  (+ (* 4 +physical-store-history-maximum-bytes+) 65536
     (* 2 (+ (* 2 1048576) 32768))
     (* +physical-follow-cleanup-capacity+ 32768))
  "Maximum config envelope size before parsing, including bounded histories.")

(defun physical-follow-check-config (config)
  "Validate follow state, including private source and cleanup ownership."
  (unless (and (listp config) (member (length config) '(4 5 6)) (eql 1 (first config)))
    (error "invalid native physical follow configuration"))
  (unless (physical-follow-no-source-p config)
    (physical-follow-endpoint-check (second config) (third config) (fourth config))
    (when (>= (length config) 5)
      (if (fifth config) (physical-follow-binding-check (fifth config))
          (unless (= 6 (length config)) (error "invalid empty native follow binding")))))
  (when (= 6 (length config))
    (let* ((state (physical-follow-controller-copy (sixth config)))
           (preparing (getf state :preparing)))
      (when (and (getf state :mode)
                 (not (and (physical-follow-unattached-p config)
                           (not (getf state :enabled))
                           (getf state :unowned-bootstrap))))
        (error "invalid unattached standby controller state"))
      (when (and (physical-follow-no-source-p config)
                 (or (getf state :source) (getf state :public-slot)))
        (error "a controller without a source cannot carry accepted receipt settings"))
      (when (getf state :unowned-bootstrap)
        (let ((pin (getf (getf state :unowned-bootstrap) :pin)))
          (when (or (equal pin (fourth config))
                    (equal pin (getf preparing :pin))
                    (find pin (getf state :cleanup) :key (lambda (entry) (getf entry :pin))
                                                    :test #'equal))
            (error "an unowned bootstrap pin cannot be reused or assigned a cleanup route"))))
      (when (and preparing (fifth config)
                 (not (eq :active (getf (fifth config) :phase))))
        (error "preparation must preserve an active current binding"))
      (when (and preparing
                 (or (equal (getf preparing :pin) (fourth config))
                     (find (getf preparing :pin) (getf state :cleanup)
                           :key (lambda (entry) (getf entry :pin)) :test #'equal)))
        (error "preparation must use a fresh pin name"))
      (when (and (not (physical-follow-cleanup-only-p config))
                 (find (fourth config) (getf state :cleanup)
                       :key (lambda (entry) (getf entry :pin)) :test #'equal))
        (error "cleanup cannot target the current source pin"))
      (when (and (physical-follow-cleanup-only-p config)
                 (or (getf state :enabled) (getf state :preparing)))
        (error "cleanup-only control cannot enable receipt or preparation"))))
  config)

(defun physical-follow-config-image (config)
  "Encode a checked config in the existing bounded PGPHYSICALFOLLOW1 envelope."
  (physical-follow-check-config config)
  (metadata-literal-envelope-image "PGPHYSICALFOLLOW1" config +physical-follow-config-maximum-bytes+
                                   "native physical follow configuration"))

(defun physical-follow-save-config (config)
  "Atomically write a checked config image.
Optional test hooks mark fsync, rename and directory-sync cuts."
  (let ((path (physical-follow-config-path)) (bytes (physical-follow-config-image config)))
    (with-atomic-output
        (stream path (make-pathname :type "tmp" :defaults path) *pgdata*
                :element-type '(unsigned-byte 8) :mode #o600
                :fsync-function
                (lambda (fd)
                  (physical-follow-test-point :before-follow-config-fsync)
                  (sb-posix:fsync fd)
                  (physical-follow-test-point :after-follow-config-fsync))
                :before-rename (lambda () (physical-follow-test-point :before-follow-config-rename))
                :after-rename (lambda () (physical-follow-test-point :after-follow-config-rename))
                :fsync-directory-function
                (lambda (directory)
                  (fsync-directory directory)
                  (physical-follow-test-point :after-follow-config-directory-fsync)))
      (write-sequence bytes stream))))

(defun physical-follow-decode-config (bytes)
  "Check the bounded envelope and checksum, then validate its literal payload.
Validation checks coherence, not durable state or source proof."
  (physical-follow-check-config
   (metadata-literal-envelope-read "PGPHYSICALFOLLOW1" bytes +physical-follow-config-maximum-bytes+
                                   "native physical follow")))

(defun physical-follow-read-config ()
  "Read the whole bounded config file before decoding it."
  (physical-follow-decode-config
   (recovery-read-bytes (physical-follow-config-path) :maximum +physical-follow-config-maximum-bytes+)))

(defun physical-follow-require-bootstrap-config (config)
  "Require the legacy four-field bootstrap configuration for this helper."
  (physical-follow-check-config config)
  (unless (= 4 (length config))
    (error "native follow binding requires reconciliation and bound receiver support"))
  config)

(defun physical-follow-check-startup-config ()
  "Check a saved configuration using the legacy bootstrap-only guard."
  (when (probe-file (physical-follow-config-path))
    (physical-follow-require-bootstrap-config (physical-follow-read-config))))
