;;;; Reconcile interrupted journal writes before advancing the activation sequence.

(in-package #:pg)

(defun physical-reseed-follow-activation-prepare-recovery (context candidate check)
  ;; Validate a Building or Staged transition before any recovery fsync.  For Staged,
  ;; reattach the output witness and check it before promoting the temporary.
  (case (getf (getf candidate :activation) :phase)
    (:building (physical-reseed-follow-activation-building-candidate context candidate))
    (:staged
     (physical-reseed-follow-activation-staged-candidate context candidate nil)
     (physical-reseed-follow-activation-sync-output
      context (getf (getf candidate :activation) :entry) check)
     (physical-reseed-follow-activation-staged-candidate context candidate))
    (otherwise (error "unsupported activation recovery transition"))))

(defun physical-reseed-follow-recover-local-activation (owner)
  ;; Hold and preflight the temporary through resynchronization and promotion.
  ;; Progress recovery accepts the exact next record at its moved prefix.
  ;; Building and Staged retain their local recovery checks.
  (call-with-physical-reseed-follow-activation-operation
   owner
   (lambda (root check)
     (let* ((context (physical-reseed-follow-activation-context owner))
            (previous (physical-reseed-follow-activation-context-snapshot context)))
       (multiple-value-bind (temporary row)
           (physical-reseed-follow-entry root "physical-reseed.follow.tmp" t)
         (if temporary
             (let ((fd nil))
               (unwind-protect
                    (progn
                      (sb-sys:without-interrupts
                        (setf fd (physical-image-openat
                                  root "physical-reseed.follow.tmp"
                                  (logior sb-posix:o-rdwr sb-posix:o-nofollow sb-posix:o-nonblock
                                          +postmaster-o-cloexec+) 0)))
                      (when (minusp fd)
                        (setf fd nil)
                        (error "cannot open activation recovery temporary"))
                      (let* ((candidate (physical-reseed-follow-read-at root "physical-reseed.follow.tmp"))
                             (*physical-reseed-follow-activation-candidate*
                               (physical-reseed-follow-copy candidate)))
                        (labels ((preflight ()
                                   (funcall check)
                                   (physical-reseed-follow-activation-require-attempt context)
                                   (unless (and
                                            (equal temporary
                                                   (physical-reseed-follow-file-identity (sb-posix:fstat fd)))
                                            (= (physical-adoption-install-mount-id nil :directory-fd root)
                                               (physical-adoption-install-mount-id nil :directory-fd fd))
                                            (equal row (nth-value 1 (physical-reseed-follow-entry
                                                                     root "physical-reseed.follow.tmp")))
                                            (equal candidate (physical-reseed-follow-read-at
                                                              root "physical-reseed.follow.tmp"))
                                            (equal row (nth-value 1 (physical-reseed-follow-entry
                                                                     root "physical-reseed.follow.tmp")))
                                            (equal temporary
                                                   (physical-reseed-follow-file-identity (sb-posix:fstat fd))))
                                     (error "activation recovery temporary changed during preflight")))
                                 (promote ()
                                   (preflight)
                                   (physical-reseed-follow-configuration-publication-candidate
                                    owner context candidate)
                                   (setf (physical-reseed-follow-owner-uncertain-p owner) t)
                                   (physical-reseed-follow-promote-intent
                                    owner root fd (subseq temporary 0 5) candidate previous
                                    (lambda ()
                                      (funcall check)
                                      (when (equal previous
                                                   (physical-reseed-follow-activation-context-snapshot context))
                                        (preflight))
                                      (physical-reseed-follow-activation-publication-check owner context candidate)))))
                          (preflight)
                          (if (eq :activating
                                  (getf (getf (physical-reseed-follow-activation-context-record context)
                                              :activation) :phase))
                              (progn
                                (unless (equal candidate
                                               (physical-reseed-follow-activation-progress-record
                                                (physical-reseed-follow-activation-context-record context)))
                                  (error "activation recovery temporary is not the exact next progress record"))
                                (call-with-physical-reseed-follow-activation-progress
                                 context #'preflight
                                 (lambda (expected)
                                   (unless (equal candidate expected)
                                     (error "activation recovery candidate changed during synchronization"))
                                   (promote))
                                 :recovery t))
                              (progn
                                (physical-reseed-follow-activation-prepare-recovery context candidate #'preflight)
                                (promote))))))
                 (when fd (sb-posix:close fd))))
             (progn
               ;; Resync a one-ahead move before stabilizing the final journal.
               (let ((activation (getf (physical-reseed-follow-activation-context-record context)
                                       :activation)))
                 (when (and (eq :activating (getf activation :phase))
                            (< (getf activation :step)
                               (physical-reseed-follow-activation-context-prefix context)))
                   (physical-reseed-follow-activation-next-move context check)))
               (setf (physical-reseed-follow-owner-uncertain-p owner) t)
               (physical-reseed-follow-read-at root "physical-reseed.follow" :stabilize t)
               (funcall check)
               (values (physical-reseed-follow-copy
                        (physical-reseed-follow-activation-context-record context))
                       (physical-reseed-follow-activation-context-snapshot context)))))))))

(defun physical-reseed-follow-activation-source-recovery-p (owner)
  ;; Enter the activation image directly so recovery can inspect the journal
  ;; before the first Building final exists.  Staged with a temporary needs
  ;; the source-authorized recovery path.
  (call-with-physical-reseed-follow-activation-observation owner
                                                           (lambda ()
                                                             (call-with-physical-reseed-follow-activation-image
                                                              owner
                                                              (lambda (root check)
                                                                (declare (ignore check))
                                                                (let ((context (physical-reseed-follow-activation-context owner)))
                                                                  (and (eq :staged (getf (getf (physical-reseed-follow-activation-context-record context)
                                                                                               :activation) :phase))
                                                                       (physical-reseed-follow-entry root "physical-reseed.follow.tmp" t)
                                                                       t)))))))

(defun physical-reseed-follow-recover-activation-intent (owner helper)
  ;; Reobserve the source before promoting a complete initial Activating
  ;; temporary.  Bind its checked identity to the promotion.
  (multiple-value-bind (anchor snapshot)
      (physical-reseed-follow-probe-activation-source owner :helper helper :recovery t)
    (call-with-physical-reseed-follow-activation-operation
     owner
     (lambda (root check)
       (let ((context (physical-reseed-follow-activation-context owner)))
         (call-with-physical-reseed-follow-activation-authority
          context anchor snapshot
          (lambda (authority)
            (let* ((candidate (physical-reseed-follow-copy
                               (physical-reseed-follow-activation-authority-candidate authority)))
                   (*physical-reseed-follow-activation-candidate* (physical-reseed-follow-copy candidate))
                   (previous (getf snapshot :follow))
                   (temporary (getf snapshot :temporary))
                   (fd nil))
              (physical-reseed-follow-configuration-publication-candidate owner context candidate)
              (unwind-protect
                   (progn
                     (funcall check)
                     (physical-reseed-follow-activation-authority-check context)
                     (sb-sys:without-interrupts
                       (setf fd (physical-image-openat
                                 root "physical-reseed.follow.tmp"
                                 (logior sb-posix:o-rdwr sb-posix:o-nofollow sb-posix:o-nonblock
                                         +postmaster-o-cloexec+) 0)))
                     (when (minusp fd) (setf fd nil) (error "cannot open initial activation recovery temporary"))
                     (unless (equal (getf temporary :identity)
                                    (physical-reseed-follow-file-identity (sb-posix:fstat fd)))
                       (error "initial activation recovery temporary changed before open"))
                     (setf (physical-reseed-follow-owner-uncertain-p owner) t)
                     (physical-reseed-follow-promote-intent
                      owner root fd (subseq (getf temporary :identity) 0 5) candidate previous
                      (lambda ()
                        (funcall check)
                        (physical-reseed-follow-activation-publication-check owner context candidate))))
                (when fd (sb-posix:close fd)))))))))))

(defun physical-reseed-follow-recover-activation (owner &key helper)
  ;; Fence the owner if recovery fails after its idle check.
  ;; A complete initial Activating/0 temporary needs a fresh source observation.
  ;; Building, Staged and later progress candidates recover locally.
  (physical-reseed-follow-check-idle owner)
  (let ((completed nil))
    (unwind-protect
         (multiple-value-prog1
             (if (physical-reseed-follow-activation-source-recovery-p owner)
                 (physical-reseed-follow-recover-activation-intent owner helper)
                 (physical-reseed-follow-recover-local-activation owner))
           (setf completed t))
      (unless completed (setf (physical-reseed-follow-owner-uncertain-p owner) t)))))

(defun physical-reseed-follow-advance-activation (owner)
  ;; Advance one durable activation transition per call.  A checked Active
  ;; record is returned again on retry.
  (call-with-physical-reseed-follow-activation-operation
   owner
   (lambda (root check)
     (let* ((context (physical-reseed-follow-activation-context owner))
            (record (physical-reseed-follow-activation-context-record context)))
       (physical-reseed-follow-activation-require-attempt context)
       (when (physical-reseed-follow-entry root "physical-reseed.follow.tmp" t)
         (error "activation temporary requires recovery before advancement"))
       (if (eq :active (getf (getf record :activation) :phase))
           (progn
             (funcall check)
             (values (physical-reseed-follow-copy record)
                     (physical-reseed-follow-activation-context-snapshot context)))
           (call-with-physical-reseed-follow-activation-progress
            context check
            (lambda (candidate)
              (physical-reseed-follow-activation-publish context candidate check))))))))

(defun physical-reseed-follow-configure-and-activate (target workspace time &key helper)
  "Resume configuration, settlement, and activation under the configuration owner.
Recover a complete next publication according to settlement, then advance phases
to active. Fail if the phase is unsupported or the bounded loop cannot finish."
  (let ((*pgdata* target))
    (call-with-physical-reseed-follow-configuration-owner
     target
     (lambda (owner)
       (loop repeat 16
             do (multiple-value-bind (record temporary)
                    (call-with-physical-directory-root
                     owner
                     (lambda (fd directory)
                       (declare (ignore directory))
                       (values (physical-reseed-follow-read-at fd "physical-reseed.follow")
                               (physical-reseed-follow-entry fd "physical-reseed.follow.tmp" t))))
                  (let ((configuration (getf (getf record :configuration) :phase))
                        (settlement (getf (getf record :settlement) :phase))
                        (activation (getf (getf record :activation) :phase)))
                    (cond
                      (temporary
                       (if (eq settlement :handed-off)
                           (physical-reseed-follow-recover-activation owner :helper helper)
                           (physical-reseed-follow-recover-configuration owner)))
                      ((eq activation :active) (return record))
                      ((eq activation :activating) (physical-reseed-follow-advance-activation owner))
                      ((eq activation :staged) (physical-reseed-follow-start-activation owner :helper helper))
                      ((eq activation :building) (physical-reseed-follow-stage-activation owner))
                      ((eq settlement :handed-off) (physical-reseed-follow-begin-activation owner))
                      ((eq configuration :inert) (physical-reseed-follow-settle owner :helper helper))
                      ((member configuration '(:staged :installing))
                       (physical-reseed-follow-advance-configuration owner))
                      ((eq configuration :building) (physical-reseed-follow-stage-configuration owner))
                      ((null configuration)
                       (physical-reseed-follow-begin-configuration owner workspace time))
                      (t (error "native follow journal has an unsupported configuration phase")))))
             finally (error "native follow did not reach its active state"))))))
