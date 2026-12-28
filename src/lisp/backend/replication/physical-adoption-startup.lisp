;; Preflight and reconcile physical adoption fences at postmaster startup.
;;
;; Preflight checks the terminal journal's structure and identity without writes.
;; Reconciliation checks preserved data under published postmaster ownership
;; before removing the fences.  Storage, listeners, and workers start afterward.
;; Nonterminal follow progress and invalid adoption fences still prevent startup.
(in-package #:pg)

(defun physical-adoption-startup-follow-state (&key (terminal t))
  "Read a stable follow journal; ordinary startup additionally requires its terminal phase."
  (let* ((path (physical-adoption-follow-path))
         (before (physical-adoption-handoff-file-fact path +physical-adoption-follow-maximum-bytes+))
         (state (physical-adoption-follow-decode
                 (read-bounded-regular-file path +physical-adoption-follow-maximum-bytes+)))
         (plan (getf state :plan))
         (identity (getf plan :journal)))
    (unless (and (or (not terminal)
                     (and (= (getf state :step) (length (physical-adoption-follow-moves plan)))
                          (not (getf state :partial))))
                 (= (getf identity :device) (getf before :device))
                 (= (getf identity :inode) (getf before :inode))
                 (= (getf state :file-size) (getf before :size))
                 (equal before (physical-adoption-handoff-file-fact
                                path +physical-adoption-follow-maximum-bytes+)))
      (error "adoption startup requires an unchanged terminal follow journal"))
    state))

;; Recheck after the earlier pre-PID guard; an entry can appear between checks.

(defun physical-adoption-startup-preflight ()
  "Allow a terminal follow journal through read-only preflight; fence other cases."
  (physical-directory-check-reseed-intent *pgdata*)
  (if (physical-adoption-path-present-p (physical-adoption-follow-path))
      (physical-adoption-startup-follow-state)
      (physical-adoption-check-startup)))

;; Check again before reconciliation, including changes since preflight.

(defun physical-adoption-reconcile-startup ()
  "Retire terminal follow authority under real postmaster startup ownership."
  (physical-directory-check-reseed-intent *pgdata*)
  (if (physical-adoption-path-present-p (physical-adoption-follow-path))
      (call-with-physical-adoption-startup-owner #'physical-adoption-retire-resume)
      (physical-adoption-check-startup)))
