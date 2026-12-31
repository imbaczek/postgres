;;;; Check the original attempt and compare local and upstream evidence before publishing intent.

(in-package #:pg)

(defun physical-reseed-follow-activation-require-attempt (context)
  ;; Effects require the exact active original attempt.  Read-only scope
  ;; checks can still inspect an attempt that has advanced to abort.
  (unless (and (physical-reseed-follow-activation-context-active-p context)
               (eq sb-thread:*current-thread* (physical-reseed-follow-activation-context-thread context)))
    (error "activation attempt check requires its active thread-bound scope"))
  (let* ((owner (physical-reseed-follow-activation-context-owner context))
         (descriptors (physical-reseed-follow-activation-context-descriptors context))
         (root (physical-reseed-follow-configuration-role-fd descriptors :root))
         (snapshot (physical-reseed-follow-activation-context-attempt context))
         (record (getf snapshot :record)))
    (funcall (physical-reseed-follow-activation-context-check context))
    (physical-reseed-check-owner owner)
    (physical-reseed-follow-check-attempt-snapshot-at root snapshot)
    (unless (and (eq :premanifest (getf record :phase))
                 (equal record (getf (physical-reseed-follow-activation-context-record context) :attempt)))
      (error "activation requires the exact active original attempt")))
  t)

(defstruct (physical-reseed-follow-activation-authority
            (:constructor %make-physical-reseed-follow-activation-authority)
            (:print-function physical-libpq-print-private-object))
  ;; This thread-bound private witness retains the original snapshot, anchor
  ;; and candidate.  PUBLISHED starts NIL and records one adopted snapshot.
  ;; The opaque printer protects private values.
  owner context thread active-p snapshot anchor candidate published)

(defun physical-reseed-follow-activation-authority (context)
  ;; Require the live authority belonging to this context, owner and thread.
  (let ((authority *physical-reseed-follow-activation-authority*))
    (unless (and (physical-reseed-follow-activation-authority-p authority)
                 (physical-reseed-follow-activation-authority-active-p authority)
                 (eq sb-thread:*current-thread* (physical-reseed-follow-activation-authority-thread authority))
                 (eq context (physical-reseed-follow-activation-authority-context authority))
                 (eq (physical-reseed-follow-activation-context-owner context)
                     (physical-reseed-follow-activation-authority-owner authority))
                 (eq context (physical-reseed-follow-activation-context
                              (physical-reseed-follow-activation-authority-owner authority))))
      (error "activation intent requires its live thread-bound source authority"))
    authority))

(defun physical-reseed-follow-activation-local-facts (context)
  ;; Capture detached local facts from the live context for comparison across
  ;; source observation and publication.
  (let* ((owner (physical-reseed-follow-activation-context-owner context))
         (record (physical-reseed-follow-activation-context-record context))
         (activation (getf record :activation))
         (generations (getf record :generations)))
    (physical-reseed-follow-check-forward-record record)
    (unless (and (eq context (physical-reseed-follow-activation-context owner))
                 (member (getf activation :phase) '(:staged :activating))
                 (zerop (getf activation :step))
                 (zerop (physical-reseed-follow-activation-context-prefix context))
                 (eq :inert (getf (getf record :configuration) :phase))
                 (eq :handed-off (getf (getf record :settlement) :phase))
                 (= 1 (length generations))
                 (eq :proved (getf (first generations) :phase))
                 (null (getf record :retirement)))
      (error "activation source facts require settled prefix zero"))
    (physical-reseed-follow-activation-require-attempt context)
    (let* ((layout (physical-reseed-follow-activation-layout
                    context (lambda () (physical-reseed-follow-activation-guard context))))
           (active (getf layout :active)))
      (unless (and (equal "follow.active" (first active))
                   (equal "follow.active" (third active))
                   (= (second active)
                      (physical-reseed-follow-configuration-role-fd
                       (physical-reseed-follow-activation-context-descriptors context) :staged)))
        (error "activation source observation lost its staged active file"))
      (copy-metadata-literal
       (list :follow (physical-reseed-follow-activation-context-snapshot context)
             :attempt (physical-reseed-follow-activation-context-attempt context)
             :install (physical-reseed-follow-activation-context-install-state context)
             :plan (physical-reseed-follow-activation-context-plan context)
             :active-entry (getf activation :entry)
             :active-row (fourth active))))))

(defun physical-reseed-follow-activation-local-snapshot (context &optional expected)
  ;; Run the full image proof between captures and compare both with any
  ;; expected detached facts.
  (let ((current (physical-reseed-follow-activation-local-facts context)))
    (physical-reseed-follow-activation-verify context)
    (unless (and (equal current (physical-reseed-follow-activation-local-facts context))
                 (or (null expected) (equal expected current)))
      (error "activation predecessors changed during source observation"))
    current))

(defun physical-reseed-follow-activation-staged-record (value entry)
  ;; Construct and check the Staged successor without changing disk state.
  (let* ((record (physical-reseed-follow-copy value))
         (activation (getf record :activation)))
    (unless (and (eq :building (getf activation :phase)) (zerop (getf activation :step)))
      (error "staged activation requires Building at step zero"))
    (setf (getf activation :phase) :staged
          (getf activation :entry) (copy-metadata-literal entry))
    (let ((candidate (physical-reseed-follow-copy record)))
      (physical-reseed-follow-check-transition value candidate)
      candidate)))

(defun physical-reseed-follow-activation-intent-record (value)
  ;; Construct the initial transition as a checked value.  Publication
  ;; requires the separate source authority held by the operation.
  (let* ((record (physical-reseed-follow-copy value))
         (activation (getf record :activation)))
    (unless (and (eq :staged (getf activation :phase))
                 (zerop (getf activation :step))
                 (null (getf record :retirement)))
      (error "activation intent requires its exact Staged predecessor"))
    (setf (getf activation :phase) :activating)
    (let ((candidate (physical-reseed-follow-copy record)))
      (physical-reseed-follow-check-transition value candidate)
      candidate)))

(defun physical-reseed-follow-activation-progress-record (value)
  ;; Copy and check the next Activating step, then the Active state at step 2.
  ;; Retirement must be absent.  Callers must prove the required filesystem
  ;; state is durable and hold publication authority before writing this value.
  (let* ((record (physical-reseed-follow-copy value))
         (activation (getf record :activation)))
    (unless (and (eq :activating (getf activation :phase))
                 (null (getf record :retirement)))
      (error "activation progress requires an Activating predecessor"))
    (if (< (getf activation :step) 2)
        (incf (getf activation :step))
        (setf (getf activation :phase) :active))
    (let ((candidate (physical-reseed-follow-copy record)))
      (physical-reseed-follow-check-transition value candidate)
      candidate)))

(defun physical-reseed-follow-activation-network-snapshot (owner &optional expected)
  ;; Capture detached journal, attempt, install, plan and active-file facts
  ;; under the mapped proof.  Repeat the capture around the check so the caller
  ;; can compare it after network work.  Return copied values after releasing
  ;; the held descriptors.  Keep this tuple private because the original
  ;; attempt contains frozen source credentials.
  (unless (physical-reseed-follow-owner-busy-p owner)
    (error "activation source observation requires an active owner operation"))
  (call-with-physical-reseed-follow-image
   owner
   (lambda (root check)
     (declare (ignore check))
     (let ((context (physical-reseed-follow-activation-context owner)))
       (unless (eq :staged (getf (getf (physical-reseed-follow-activation-context-record context) :activation) :phase))
         (error "activation source observation requires one settled Staged generation"))
       (flet ((temporary-absent ()
                (physical-adoption-require-absent
                 (merge-pathnames "physical-reseed.follow.tmp" (physical-image-fd-path root))
                 "activation temporary requires local recovery before source observation")))
         (temporary-absent)
         (multiple-value-prog1
             (physical-reseed-follow-activation-local-snapshot context expected)
           (temporary-absent)))))))

(defun physical-reseed-follow-activation-initial-temporary (context)
  ;; Check the complete temporary and its stable named identity before it can
  ;; be used in source-authorized recovery.
  (physical-reseed-follow-activation-guard context)
  (physical-reseed-follow-activation-require-attempt context)
  (let* ((root (physical-reseed-follow-configuration-role-fd
                (physical-reseed-follow-activation-context-descriptors context) :root))
         (name "physical-reseed.follow.tmp")
         (before (nth-value 1 (physical-reseed-follow-entry root name t))))
    (unless before (error "initial activation recovery requires its complete temporary"))
    (multiple-value-bind (record identity) (physical-reseed-follow-read-at root name)
      (physical-reseed-follow-check-forward-record record)
      (unless (and (equal record (physical-reseed-follow-activation-intent-record
                                  (physical-reseed-follow-activation-context-record context)))
                   (equal before (nth-value 1 (physical-reseed-follow-entry root name t))))
        (error "initial activation temporary differs from its exact next intent"))
      (physical-reseed-follow-activation-guard context)
      (copy-metadata-literal
       (list :record record :identity identity :row before)))))

(defun physical-reseed-follow-activation-recovery-network-snapshot (owner &optional expected)
  ;; Pair detached local facts with the exact decoded next intent and stable
  ;; temporary metadata.  Recheck the temporary around the image proof.
  (unless (physical-reseed-follow-owner-busy-p owner)
    (error "activation source observation requires an active owner operation"))
  (call-with-physical-reseed-follow-image
   owner
   (lambda (root check)
     (declare (ignore root))
     (let* ((context (physical-reseed-follow-activation-context owner))
            (temporary (physical-reseed-follow-activation-initial-temporary context))
            (current (physical-reseed-follow-activation-local-snapshot context))
            (snapshot (append current (list :temporary temporary))))
       (funcall check)
       (unless (and (equal temporary (physical-reseed-follow-activation-initial-temporary context))
                    (or (null expected) (equal expected snapshot)))
         (error "initial activation recovery predecessors changed during source observation"))
       snapshot))))

(defun call-with-physical-reseed-follow-activation-observation (owner function)
  ;; Keep the owner busy through client close and the final snapshot check.
  ;; This observation scope preserves the uncertainty state.
  (physical-reseed-follow-check-idle owner)
  (setf (physical-reseed-follow-owner-busy-p owner) t)
  (unwind-protect (funcall function)
    (setf (physical-reseed-follow-owner-busy-p owner) nil)))

(defun physical-reseed-follow-probe-activation-source (owner &key helper recovery)
  ;; Retry the exact selected allocation through the original frozen route
  ;; and credentials.  Recheck local facts around the exchange and after client
  ;; close, keeping the owner busy until cleanup finishes.  Local validation is
  ;; read-only, so failures preserve owner certainty.  The source observation
  ;; can become stale as the source changes.  A fresh observation is needed
  ;; before publishing the initial Activating step zero intent.
  (call-with-physical-reseed-follow-activation-observation owner
                                                           (lambda ()
                                                             (let* ((observe (if recovery #'physical-reseed-follow-activation-recovery-network-snapshot
                                                                                 #'physical-reseed-follow-activation-network-snapshot))
                                                                    (snapshot (funcall observe owner))
                                                                    (record (getf (getf snapshot :follow) :record))
                                                                    (attempt (getf record :attempt))
                                                                    (source (physical-follow-source-copy (getf attempt :source)))
                                                                    (request (physical-backup-lease-request-copy (getf attempt :request)))
                                                                    (generation (first (getf record :generations)))
                                                                    (expected (physical-reseed-follow-generation-anchor generation))
                                                                    (client nil) (anchor nil))
                                                               (flet ((check () (funcall observe owner snapshot)))
                                                                 (unwind-protect
                                                                      (let ((frozen (nth-value 1 (physical-follow-source-profile source))))
                                                                        (setf client
                                                                              (physical-libpq-connect-frozen
                                                                               (or helper (physical-libpq-helper-path :on-spawn (lambda (actor) (setf client actor))))
                                                                               frozen :on-spawn (lambda (actor) (setf client actor))))
                                                                        (physical-adoption-attempt-check-client client source)
                                                                        (check)
                                                                        (let ((position (physical-reseed-follow-observe-source client source generation)))
                                                                          (check)
                                                                          (setf anchor
                                                                                (physical-follow-anchor-copy
                                                                                 (pg-client-native-backup-lease-follow-prepare
                                                                                  client (physical-backup-lease-request-copy request)
                                                                                  (getf generation :generation) (copy-seq (getf generation :name))
                                                                                  (physical-follow-request-copy (getf generation :coordinates)))))
                                                                          (check)
                                                                          (physical-adoption-attempt-check-client client source)
                                                                          (unless (equal expected anchor)
                                                                            (error "selected source allocation differs from its exact recorded anchor"))
                                                                          (physical-reseed-follow-observe-source client source generation :minimum position)
                                                                          (check)))
                                                                   (when client (physical-client-close client)))
                                                                 (check)
                                                                 (values anchor snapshot))))))
