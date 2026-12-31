;;;; Discard speculative query outputs after field lookup and ORDER BY matching.

(in-package #:pg)

(defvar *select-aggregate-analysis* nil)

(declaim (inline analysis-owner-mark))

(defun analysis-owner-mark (frame)
  "Save the pending list too. A reused transition can still add a group reference."
  (list* frame (length (getf frame :descriptors)) (getf frame :pending-aggregate-refs)))

(defun save-additional-analysis-owners (scope saved)
  "Include parent and standalone contexts reachable through correlated inputs."
  (flet ((save-chain (frame)
           (loop for owner = frame then (getf owner :parent)
                 while owner do (push (analysis-owner-mark owner) saved))))
    (save-chain (getf *select-analysis-frame* :parent))
    (unless (eq *select-aggregate-analysis* *select-analysis-frame*)
      (save-chain *select-aggregate-analysis*))
    (when (typep scope 'select-scope)
      (let ((frame (select-scope-analysis-frame scope)))
        (unless (eq frame *select-analysis-frame*) (save-chain frame)))))
  saved)

(defun restore-analysis-vector (vector length)
  "Forget new descriptors, releasing references beyond the restored fill pointer."
  (when (and vector (< length (length vector)))
    (fill vector nil :start length)
    (setf (fill-pointer vector) length)))

(defun call-with-expression-probe (scope function &key fields-only)
  "Keep registrations only if FUNCTION returns a true second value.
Type inference and routine bindings still belong to the raw expression. Only
field discovery is an extra analysis absent from parse_target.c. For ORDER BY,
preserve C's reference count even when the transformed expression matches."
  ;; Most probes have one owner. Only additional query levels need a list on the heap.
  (let* ((current (list (analysis-owner-mark *select-analysis-frame*)))
         (owners (save-additional-analysis-owners scope current))
         (functions (length *select-window-functions*))
         (specifications (length *select-window-specifications*))
         (keys *window-key-targets*)
         (sublinks *select-sublinks*)
         (references (when fields-only
                       (loop for (nil . definition) in *select-cte-environment*
                             collect (cons definition (sql-cte-references definition)))))
         (keep nil))
    (declare (dynamic-extent current))
    (unwind-protect
         (multiple-value-bind (result used-p) (funcall function)
           (setf keep used-p)
           result)
      (unless keep
        (loop for (frame length . pending) in owners
              do (restore-analysis-vector (getf frame :descriptors) length)
                 (when (getf frame :group-layout-pending)
                   (setf (getf frame :pending-aggregate-refs) pending)))
        (restore-analysis-vector *select-window-functions* functions)
        (restore-analysis-vector *select-window-specifications* specifications)
        (setf *window-key-targets* keys *select-sublinks* sublinks)
        (loop for (definition . count) in references
              do (setf (sql-cte-references definition) count))))))
