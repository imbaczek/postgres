;;;; Check complete follow transitions and derive retirement and cancellation records.

(in-package #:pg)

;; The original attempt, install reference and base remain immutable.  Append
;; only a preparing generation after canceled history, or advance the last
;; generation without changing older entries.

(defun physical-reseed-follow-check-transition (previous candidate)
  (let* ((before (physical-reseed-follow-copy previous))
         (after (physical-reseed-follow-copy candidate))
         (old (getf before :generations)) (new (getf after :generations))
         (count (length old)) (request (getf (getf before :attempt) :request)))
    (unless (every (lambda (key) (equal (getf before key) (getf after key)))
                   '(:version :attempt :install :base))
      (error "target follow journal cannot rebind its predecessors"))
    (when (or (getf before :cancellation) (getf after :cancellation))
      (physical-reseed-follow-cancellation-check-transition before after))
    (when (or (getf before :retirement) (getf after :retirement))
      (physical-reseed-follow-retirement-check-transition before after))
    (when (or (getf before :activation) (getf after :activation))
      (physical-reseed-follow-activation-check-transition before after))
    (when (or (getf before :settlement) (getf after :settlement))
      (physical-reseed-follow-settlement-check-transition before after))
    (when (or (getf before :configuration) (getf after :configuration))
      (unless (equal old new) (error "configuration intent freezes its generation history"))
      (%physical-reseed-follow-configuration-check-transition
       (getf before :configuration) (getf after :configuration)))
    (cond
      ((= (length new) (1+ count))
       (unless (and (equal old (butlast new))
                    (or (null old) (eq :canceled (getf (car (last old)) :phase)))
                    (eq :preparing (getf (car (last new)) :phase)))
         (error "target follow append requires canceled history and durable preparation")))
      ((= count (length new))
       (unless (equal (butlast old) (butlast new)) (error "target follow history is immutable"))
       (when old
         (physical-reseed-follow-generation-check-transition
          (car (last old)) (car (last new)) request)))
      (t (error "target follow generation history cannot be shortened or skipped")))
    t))

(defun physical-reseed-follow-retirement-next-record (value attempt-file)
  ;; Advance one retirement step, using the observed attempt reference for
  ;; the initial record and the frozen reference thereafter.  Canonical copy
  ;; and transition checks preserve the other groups.  File and layout proof
  ;; and publication authority belong to the caller.
  (let* ((record (physical-reseed-follow-copy value))
         (activation (getf record :activation))
         (retirement (getf record :retirement)))
    (unless (and (eq :active (getf activation :phase))
                 (= 2 (getf activation :step))
                 (not (eq :retired (getf retirement :phase))))
      (error "retirement progress requires Active/2 before Retired/2"))
    (setf (getf record :retirement)
          (list :phase (if (and retirement (= 2 (getf retirement :step))) :retired :retiring)
                :step (if retirement (min 2 (1+ (getf retirement :step))) 0)
                :attempt-file attempt-file))
    (let ((candidate (physical-reseed-follow-copy record)))
      (physical-reseed-follow-check-transition value candidate)
      candidate)))

(defun physical-reseed-follow-cancellation-record (value &optional group)
  (let* ((before (physical-reseed-follow-copy value))
         (candidate (copy-list before)))
    (setf (getf candidate :cancellation)
          (or group (getf before :cancellation) (list :phase :pending)))
    (setf candidate (physical-reseed-follow-copy candidate))
    (physical-reseed-follow-check-transition before candidate)
    candidate))

(defun physical-reseed-follow-cancellation-begin-record (value)
  (physical-reseed-follow-cancellation-record value))

(defun physical-reseed-follow-cancellation-source-closed-record (value receipt)
  (physical-reseed-follow-cancellation-record value (list :phase :source-closed :receipt receipt)))

(defun physical-reseed-follow-cancellation-cleaned-record (value receipt acknowledgment)
  (physical-reseed-follow-cancellation-record
   value (list :phase :cleaned :receipt receipt :ack acknowledgment)))
