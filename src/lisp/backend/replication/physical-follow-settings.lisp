;;;; Capture source installation state and check the active desired generation.

(in-package #:pg)

(defvar *physical-follow-desired-applied* nil)
(defvar *physical-follow-manual-generation* nil)
(defvar *physical-follow-desired-worker* nil)
(defvar *physical-follow-desired-stopping-p* nil)
(defvar *physical-follow-desired-last-error* nil)

(defun physical-follow-check-desired-active (desired)
  (unless (and (eq desired *physical-follow-desired*)
               (not *physical-follow-desired-stopping-p*)
               (not (eq desired *physical-follow-manual-generation*))
               (not *physical-follow-manual-reservation*))
    (error 'physical-follow-generation-changed))
  (physical-follow-require-generation desired))

(defun startup-current-source-incarnation ()
  (nth-value 0 (sync-replication-configuration-state)))

(defun startup-capture-installation-basis ()
  "Capture one installation basis under the generation, follow, sender and root
locks in that order. Read source and synchronous generation from current sender
state, not from the previously installed root."
  (call-with-physical-follow-generation-fence
   (lambda ()
     (with-physical-follow-lock
       (sb-thread:with-mutex (*wal-sender-lock*)
         (make-startup-installation-basis
          :root (startup-capture-configuration)
          :desired *physical-follow-desired*
          :source (sync-replication-state-source-id *sync-replication-state*)
          :sync-generation (sync-replication-state-generation *sync-replication-state*)
          :timeline-policy (getf *physical-recovery-state* :timeline-policy)
          :managed-p (getf *physical-recovery-state* :standard-follow-managed-p)))))))

(defun physical-follow-plan-settings-from-basis
    (settings previous timeline-policy managed-p &optional force-claim)
  "Plan desired settings using only the captured follow inputs."
  (let* ((entry (and settings (gethash "primary_conninfo" settings)))
         (slot (and settings (gethash "primary_slot_name" settings)))
         (cluster (and settings (gethash "cluster_name" settings)))
         (name (and cluster (getf cluster :value)))
         (conninfo (if entry (getf entry :value) ""))
         (restore (and settings (startup-setting-value settings "restore_command"))))
    (physical-follow-next-desired
     previous conninfo
     (if slot (getf slot :value) "")
     (if (and (stringp name) (plusp (length name))) name "walreceiver")
     timeline-policy
     (or force-claim managed-p
         (and entry (not (eq :default (getf entry :source)))))
     (and (zerop (length conninfo)) (stringp restore) (plusp (length restore))))))

(defun physical-follow-plan-settings (settings &optional force-claim)
  "Snapshot configured settings and retain an existing management claim."
  (physical-follow-plan-settings-from-basis
   settings *physical-follow-desired*
   (getf *physical-recovery-state* :timeline-policy)
   (getf *physical-recovery-state* :standard-follow-managed-p)
   force-claim))

(defun physical-follow-activate-standard-desired ()
  (let ((desired (physical-follow-plan-settings
                  *startup-server-settings* (getf *physical-recovery-state* :standard-follow-managed-p))))
    (physical-follow-install-desired desired)))

(defun physical-follow-standard-management-p (base signal-mode)
  (let ((marker (physical-follow-managed-marker-p base)))
    (or marker (eq signal-mode :standby)
        (physical-follow-desired-claimed-p *physical-follow-desired*))))
