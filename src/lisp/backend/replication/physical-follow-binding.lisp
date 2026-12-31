;;;; Resolve follow policy and validate timeline transitions and replay witnesses.

(in-package #:pg)

(defparameter *physical-follow-binding-keys*
  '(:version :phase :anchor :child-history :before :after :applied :required :recovery)
  "Exact keys of the optional version 1 binding.")

(defun physical-follow-policy-selection (policy local-history &optional source-history)
  "Choose a follow action from resolved policy and checked history intervals.
Return :DISCOVER when source history is needed. Equal source and receive
timelines use same-timeline proof. A source toward the target uses descendant
proof. At the target, a later source uses retained-timeline proof.
A locally cached child past the target permits
replay only. A different local branch returns :REPLAY-ONLY with an unavailable
reason; an incompatible source returns :UNAVAILABLE.  Only a source whose
history is an ancestor of the target requests automatic source retry."
  (timeline-check-lineage local-history)
  (let* ((target (getf policy :target))
         (target-history (getf policy :history))
         (parent (timeline-history-entry-timeline (first local-history))))
    (when target
      (timeline-check-lineage target-history)
      (unless (= target (timeline-history-entry-timeline (first target-history)))
        (error "follow policy target differs from its resolved history"))
      (unless (physical-store-history-extends-p local-history target-history)
        (return-from physical-follow-policy-selection
          (list :action :replay-only
                :reason (if (physical-store-history-extends-p target-history local-history)
                            :timeline-target-reached :timeline-history-unavailable)))))
    (unless source-history
      (return-from physical-follow-policy-selection (list :action :discover)))
    (timeline-check-lineage source-history)
    (when (and target (not (physical-store-history-extends-p target-history source-history)))
      (return-from physical-follow-policy-selection
        (list :action :unavailable :reason :timeline-history-unavailable
              :retry-source (physical-store-history-extends-p source-history target-history))))
    (unless (physical-store-history-extends-p local-history source-history)
      (error "source follow history rewrites local ancestry"))
    (let* ((source (timeline-history-entry-timeline (first source-history)))
           (position (position parent source-history :key #'timeline-history-entry-timeline))
           (entry (and position (nth position source-history)))
           (next (when (and position (plusp position))
                   (timeline-history-entry-timeline (nth (1- position) source-history))))
           (kind (cond ((= source parent) :same-timeline)
                       ((and target (= target parent)) :retained-timeline)
                       (t :descendant))))
      (unless entry (error "follow target does not contain receive ancestry"))
      (list :action :attach :proof-kind kind :source source :parent parent
            :history source-history :fork (timeline-history-entry-end entry)
            :child (when (eq kind :descendant) next)))))

(defun physical-follow-binding-pair-p (pair)
  "Recognize a bounded (LSN timeline) pair."
  (and (listp pair) (= 2 (length pair))
       (typep (first pair) '(unsigned-byte 64))
       (typep (second pair) '(integer 1 4294967295))))

(defun physical-follow-binding-reference-p (timeline digest)
  "Recognize an absent or complete selected-history reference."
  (or (and (null timeline) (null digest))
      (and (typep timeline '(integer 2 4294967295))
           (typep digest '(unsigned-byte 64)))))

(defun physical-follow-binding-control-check (tuple)
  "Check the representation and internal bounds of a receive-control tuple.
Use PHYSICAL-STORE-CONTROL-TUPLE's field order; no durable file is read here."
  (unless (and (listp tuple) (= 11 (length tuple))
               (every (lambda (index) (typep (nth index tuple) '(unsigned-byte 64)))
                      '(0 2 3 4 5 6 9))
               (typep (second tuple) '(integer 1 4294967295))
               (<= (third tuple) (sixth tuple) (fourth tuple))
               (or (/= (third tuple) (sixth tuple)) (= (seventh tuple) #xCBF29CE484222325))
               (physical-follow-binding-reference-p (eighth tuple) (ninth tuple))
               (or (null (nth 10 tuple)) (typep (nth 10 tuple) '(unsigned-byte 64))))
    (error "invalid follow receive-control witness"))
  tuple)

(defun physical-follow-recovery-witness (witness control)
  "Copy the recovery witness and its durable resource, FPW and logical facts."
  (let ((copy (copy-tree witness)) (fact (getf control :resource-fact))
                                   (fpw (physical-fpw-copy-fact (getf control :fpw-fact))))
    (when fact
      (unless (wal-resource-fact-valid-p fact) (error "invalid follow resource witness"))
      (setf (getf copy :resource-fact) (copy-tree fact)))
    (remf copy :logical-fact)
    (when (getf control :logical-fact)
      (setf (getf copy :logical-fact) (physical-logical-copy-fact (getf control :logical-fact))))
    (remf copy :fpw-fact)
    (when fpw (setf (getf copy :fpw-fact) fpw))
    copy))

(defun physical-follow-binding-recovery-check (witness before applied &optional (required applied))
  "Check the named phase-2 recovery witness against the saved tuple and applied pair.
Identity, checkpoint, observed XID, old history reference and restartpoint token
still require comparison with durable recovery state.
Optional resource, FPW and logical facts are part of the durable recovery witness."
  (physical-follow-check-plist
   witness (append '(:phase :cluster-identity :checkpoint :observed-next-xid
                     :history-target :history-digest :restartpoint)
                   (when (member :resource-fact witness) '(:resource-fact))
                   (when (get-properties witness '(:fpw-fact)) '(:fpw-fact))
                   (when (get-properties witness '(:logical-fact)) '(:logical-fact))))
  (when (member :resource-fact witness)
    (unless (wal-resource-fact-valid-p (getf witness :resource-fact))
      (error "invalid follow resource witness")))
  (when (get-properties witness '(:fpw-fact))
    (unless (physical-fpw-fact-at-p (getf witness :fpw-fact) (first required) (second required))
      (error "invalid follow FPW witness")))
  (when (get-properties witness '(:logical-fact))
    (unless (physical-logical-fact-at-p (getf witness :logical-fact) (first required) (second required))
      (error "invalid follow logical witness")))
  (let ((identity (getf witness :cluster-identity))
        (checkpoint (getf witness :checkpoint))
        (observed (getf witness :observed-next-xid))
        (point (getf witness :restartpoint)))
    (unless (and (eql 2 (getf witness :phase))
                 (stringp identity) (<= 1 (length identity) 4096)
                 (typep checkpoint '(unsigned-byte 64)) (<= checkpoint (third before))
                 (typep observed '(integer 3 18446744073709551616))
                 (physical-follow-binding-reference-p (getf witness :history-target)
                                                      (getf witness :history-digest))
                 (if point
                     (and (listp point) (= 2 (length point))
                          (every (lambda (value) (typep value '(unsigned-byte 64))) point)
                          (<= (sixth before) (first point) (first applied)))
                     (= (sixth before) (third before))))
      (error "invalid follow recovery witness"))))

(defun physical-follow-binding-selection-digest (anchor child history before digest)
  "Derive the candidate selection digest from the anchor and immediate child history."
  (physical-store-update-digest
   #xCBF29CE484222325
   (physical-store-history-image
    (list :version 1 :system-id (getf anchor :system-id)
          :base-timeline (getf anchor :base-timeline) :base (getf anchor :base)
          :target child :history-text history :fork-digest digest
          :previous-digest (ninth before) :eor-octets (getf anchor :eor-octets)))))

(defun physical-follow-descendant-binding-transition-check (anchor text before after)
  "Check the catch-up or rewind plan and its immediate child history.
The source history can extend beyond that child. Preserve the base, floor,
manifest and root fields, and validate the proposed selection digest."
  (multiple-value-bind (history fork eor) (physical-follow-anchor-check anchor)
    (let* ((child (timeline-check-end-of-recovery eor (getf anchor :receive-timeline) history))
           (child-history (timeline-check-lineage (timeline-parse-history child text))))
      (unless (and (physical-store-history-extends-p child-history history)
                   (= (or (eighth before) (second before)) (getf anchor :receive-timeline))
                   (= (min (fourth before) fork) (getf anchor :receive-lsn))
                   (every (lambda (index) (eql (nth index before) (nth index after))) '(0 1 2 5 6 9 10)))
        (error "follow binding changes immutable provenance or source ancestry"))
      (if (equal before after)
          (unless (and (<= (fourth before) fork)
                       (= (fifth before) (getf anchor :receive-digest)))
            (error "follow binding retained an unapplied divergent tail"))
          (unless (and (<= fork (fourth before)) (= (fourth after) fork)
                       (= (fifth after) (getf anchor :receive-digest))
                       (eql (eighth after) child)
                       (eql (ninth after)
                            (physical-follow-binding-selection-digest anchor child text before (fifth after))))
            (error "follow binding has a foreign post-transition selection")))
      child-history)))

(defun physical-follow-binding-transition-check (anchor text before after)
  "Check the transition implied by the anchor kind.
Same-timeline and retained bindings keep all eleven control fields and have no
child history.  Retained receipt is bounded by the anchor's fork."
  (ecase (physical-follow-anchor-kind anchor)
    (:descendant (physical-follow-descendant-binding-transition-check anchor text before after))
    ((:same-timeline :retained-timeline)
     (let ((history (physical-follow-anchor-check anchor)))
       (unless (and (null text) (equal before after)
                    (= (or (eighth before) (second before)) (getf anchor :receive-timeline))
                    (= (fourth before) (getf anchor :receive-lsn))
                    (= (fifth before) (getf anchor :receive-digest)))
         (error "same-timeline follow binding changes receive state or its proven cursor"))
       history))))

(defun physical-follow-binding-check (binding)
  "Validate the shape and internal coherence of a version 1 follow binding.
The anchor, optional child history, control tuples, applied and required pairs
and recovery witness describe a plan, not durable proof. Pending bindings need
reconciliation; active bindings require durable-state checks before admission."
  (physical-follow-check-plist binding *physical-follow-binding-keys*)
  (let* ((anchor (getf binding :anchor)) (text (getf binding :child-history))
                                         (before (physical-follow-binding-control-check (getf binding :before)))
                                         (after (physical-follow-binding-control-check (getf binding :after)))
                                         (applied (getf binding :applied)) (required (getf binding :required))
                                         (witness (getf binding :recovery)))
    (unless (and (eql 1 (getf binding :version)) (member (getf binding :phase) '(:pending :active))
                 (if (member (physical-follow-anchor-kind anchor) '(:same-timeline :retained-timeline))
                     (null text)
                     (and (stringp text)
                          (<= (length (string->bytes text)) +physical-store-history-maximum-bytes+)))
                 (stringp (getf anchor :history-text))
                 (<= (length (string->bytes (getf anchor :history-text))) +physical-store-history-maximum-bytes+)
                 (physical-follow-binding-pair-p applied) (physical-follow-binding-pair-p required)
                 (= (first before) (getf anchor :system-id))
                 (= (second before) (getf anchor :base-timeline))
                 (= (third before) (getf anchor :base))
                 (= (nth 9 before) (getf anchor :manifest-digest))
                 (<= (third before) (first required) (first applied) (getf anchor :receive-lsn))
                 (<= (sixth before) (first applied))
                 (<= (sixth before) (getf anchor :receive-lsn)))
      (error "invalid native physical follow binding"))
    (let ((history (physical-follow-binding-transition-check anchor text before after)))
      (dolist (pair (list applied required))
        (unless (and (timeline-prefix-boundary-p (second pair) (first pair) history)
                     (= (second pair) (if (= (first pair) (getf anchor :base))
                                          (getf anchor :base-timeline)
                                          (timeline-at-point (1- (first pair)) history))))
          (error "follow recovery frontier has a foreign timeline")))
      (when (getf witness :fpw-fact)
        (physical-fpw-check-fact (getf witness :fpw-fact) history (first required) (second required)))
      (when (getf witness :logical-fact)
        (physical-logical-check-fact (getf witness :logical-fact) history (first required) (second required))))
    (physical-follow-binding-recovery-check witness before applied required)
    (when (getf witness :history-target)
      (unless (<= (getf witness :history-target) (getf anchor :receive-timeline))
        (error "follow recovery history witness is ahead of the old receive selection"))))
  binding)

(defun physical-follow-check-history-files (store binding)
  "Preflight published history files before mutation."
  (labels ((check-file (target text)
             (let ((path (timeline-history-path target *pgdata*)))
               (when (wal-namespace-file-stat path t)
                 (unless (equalp (string->bytes text) (recovery-read-bytes path))
                   (error "pending follow conflicts with a published history file"))))))
    (let ((selection (physical-store-selection store)))
      (when selection
        (unless (physical-store-history-extends-p
                 (timeline-read-history (physical-store-timeline store)) (getf selection :history))
          (error "pending follow changes immutable base ancestry"))
        (loop for item = selection then (getf item :previous) while item
              do (check-file (getf item :target) (getf item :history-text)))))
    (let ((anchor (getf binding :anchor)))
      (multiple-value-bind (history fork eor) (physical-follow-anchor-check anchor)
        (declare (ignore fork))
        (case (physical-follow-anchor-kind anchor)
          (:same-timeline
           (when (> (getf anchor :source-timeline) 1)
             (check-file (getf anchor :source-timeline) (getf anchor :history-text))))
          (:descendant
           (check-file (timeline-check-end-of-recovery eor (getf anchor :receive-timeline) history)
                       (getf binding :child-history)))
          (:retained-timeline nil))))))
