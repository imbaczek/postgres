(in-package #:pg)

;; Copy and classify a source lease observation against the frozen request and
;; installed base.  Return the detached parent and its classification.  NIL is
;; unknown; a lease without a base is unbound.  Neither settles cleanup debt.
;; A bound observation must equal any frozen closed settlement receipt exactly.
;; A closing or closed handoff must name the selected generation and match its
;; anchor digest when that proof is known.  Without the anchor, the matching
;; handoff remains unproved.
;;
;; A closed receipt is structural evidence, not proof that an operation ran.
;; Source-closed records that observation; a cleaned acknowledgment requires a
;; future caller to establish the corresponding typed operation.

(defun physical-reseed-follow-cancellation-source-observation-copy (predecessor observation)
  (let* ((record (physical-reseed-follow-core-copy
                  (physical-reseed-follow-core-projection predecessor)))
         (parent (when observation (physical-backup-lease-copy observation))))
    (unless parent
      (return-from physical-reseed-follow-cancellation-source-observation-copy
        (values nil :unknown)))
    (unless (equal (getf parent :request) (getf (getf record :attempt) :request))
      (error "source cleanup lease differs from the frozen request"))
    (let ((base (getf parent :base)))
      (unless base
        (return-from physical-reseed-follow-cancellation-source-observation-copy
          (values parent :unbound)))
      (unless (equal base (physical-reseed-follow-settlement-base record))
        (error "source cleanup lease differs from the installed base")))
    (let ((receipt (getf (getf predecessor :settlement) :receipt)))
      (when (and receipt (not (equal receipt parent)))
        (error "source cleanup lease differs from its frozen closed receipt")))
    (if (member (getf parent :phase) '(:closing :closed))
        (if (eq :aborted (getf parent :outcome))
            (values parent :aborting)
            (let* ((generation (car (last (getf record :generations))))
                   (successor (getf parent :successor))
                   (anchor (when generation
                             (physical-reseed-follow-generation-anchor generation))))
              (unless (and generation (equal (getf generation :name) (getf successor :name)))
                (error "source cleanup selected an unrecorded allocation"))
              (when (and anchor
                         (/= (physical-follow-anchor-digest anchor) (getf successor :anchor-digest)))
                (error "source cleanup successor differs from its saved proof"))
              (values parent (if anchor :handed-off :unproved))))
        (values parent :open))))
