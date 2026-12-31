;;;; Publish VACUUM and ANALYZE fields for the sampled relation incarnations.

(in-package #:pg)

(defvar *maintenance-field-batch* nil
  "Bind for manual VACUUM and ANALYZE to publish all leaf fields together.")

(defvar *maintenance-field-owner* nil
  "Owning heap while a manual batch queues TOAST fields.")

(defvar *maintenance-field-dependencies* nil
  "Sampled leaf incarnations required by inherited parent statistics.")

(defstruct maintenance-field-change
  accessor old new)

(defstruct maintenance-field-batch
  (targets (make-hash-table :test #'eq)))

(defstruct maintenance-owner-token
  table node generation toast toast-nodes)

(defstruct maintenance-field-target
  object owner dependencies (fields (make-hash-table :test #'eq)) reports)

(defun capture-maintenance-owner (table)
  "Freeze the owner and both TOAST files before releasing maintenance gates."
  (let ((toast (pg-class-toast table)))
    (make-maintenance-owner-token
     :table table :node (table-admission-node table)
     :generation (pg-class-heap-generation table)
     :toast toast :toast-nodes (toast-storage-nodes toast))))

(defun maintenance-owner-token-same-p (left right)
  (and (eq (maintenance-owner-token-table left) (maintenance-owner-token-table right))
       (eql (maintenance-owner-token-node left) (maintenance-owner-token-node right))
       (eql (maintenance-owner-token-generation left) (maintenance-owner-token-generation right))
       (eq (maintenance-owner-token-toast left) (maintenance-owner-token-toast right))
       (equal (maintenance-owner-token-toast-nodes left) (maintenance-owner-token-toast-nodes right))))

(defun maintenance-owner-token-current-p (token)
  "Reject a replaced descriptor, in-place heap reset, or changed TOAST storage."
  (let ((table (maintenance-owner-token-table token)))
    (and (eq table (lookup-table-by-name (pg-class-name table)))
         (eql (maintenance-owner-token-node token) (table-admission-node table))
         (eql (maintenance-owner-token-generation token) (pg-class-heap-generation table))
         (toast-storage-current-p table (maintenance-owner-token-toast token)
                                  (maintenance-owner-token-toast-nodes token)))))

(defun maintenance-field-target-same-guard-p (target owner dependencies)
  (and (maintenance-owner-token-same-p (maintenance-field-target-owner target) owner)
       (= (length (maintenance-field-target-dependencies target)) (length dependencies))
       (every #'maintenance-owner-token-same-p
              (maintenance-field-target-dependencies target) dependencies)))

(defun maintenance-field-target-current-p (target)
  (let* ((object (maintenance-field-target-object target))
         (owner (maintenance-field-target-owner target))
         (table (maintenance-owner-token-table owner)))
    (and (maintenance-owner-token-current-p owner)
         (if (pg-class-p object)
             (eq object table)
             (eq object (pg-class-toast table)))
         (every #'maintenance-owner-token-current-p
                (maintenance-field-target-dependencies target))
         (loop for change being the hash-values of (maintenance-field-target-fields target)
               always (eql (maintenance-field-change-old change)
                           (maintenance-field-value change object))))))

(defun ensure-maintenance-field-target (object)
  "Merge by descriptor and owner incarnation; replace stale queued work."
  (let* ((batch *maintenance-field-batch*)
         (owner-table (or *maintenance-field-owner*
                          (and (pg-class-p object) object)
                          (error "TOAST maintenance requires its owning heap")))
         (owner (capture-maintenance-owner owner-table))
         (dependencies *maintenance-field-dependencies*)
         (prior (gethash object (maintenance-field-batch-targets batch))))
    (if (and prior
             (maintenance-field-target-same-guard-p
              prior owner dependencies))
        prior
        (setf (gethash object (maintenance-field-batch-targets batch))
              (make-maintenance-field-target
               :object object :owner owner :dependencies dependencies)))))

(defun queue-maintenance-field-change (target accessor old new)
  (let ((change (gethash accessor (maintenance-field-target-fields target))))
    (if change
        (setf (maintenance-field-change-new change) new)
        (setf (gethash accessor (maintenance-field-target-fields target))
              (make-maintenance-field-change
               :accessor accessor :old old :new new))))
  t)

(defun maintenance-field-value (change object)
  (funcall (symbol-function (maintenance-field-change-accessor change)) object))

(defun set-maintenance-field-value (change object value)
  (funcall (fdefinition (list 'setf (maintenance-field-change-accessor change)))
           value object))

(defun flush-maintenance-field-batch (batch)
  "Publish one catalog image for current owners, then report completed analyses.
Each field and its report share an owner guard. A changed heap generation,
TOAST owner, or sampled leaf invalidates that target before publication."
  (let ((targets (maintenance-field-batch-targets batch)))
    (when (plusp (hash-table-count targets))
      (wal-test-pause :before-manual-maintenance-batch-flush)
      (with-write-catalog-locks
        (let ((accepted nil))
          (maphash (lambda (object target)
                     (declare (ignore object))
                     (when (maintenance-field-target-current-p target)
                       (push target accepted)))
                   targets)
          (flet ((apply-fields (value-fn)
                   (dolist (target accepted)
                     (maphash
                      (lambda (accessor change)
                        (declare (ignore accessor))
                        (set-maintenance-field-value
                         change (maintenance-field-target-object target)
                         (funcall value-fn change)))
                      (maintenance-field-target-fields target)))))
            (when accepted
              (call-with-catalog-durability-rollback-under-lock
               (lambda () (apply-fields #'maintenance-field-change-old))
               (lambda ()
                 (apply-fields #'maintenance-field-change-new)
                 (wal-test-pause :before-manual-maintenance-catalog-save)
                 (save-catalog)))))
          (dolist (target accepted)
            (dolist (report (nreverse (maintenance-field-target-reports target)))
              (destructuring-bind (node automatic-p start completed-at through) report
                (report-analyze node automatic-p start
                                :completed-at completed-at :through through)))))))))

(defmacro with-maintenance-field-batch (&body body)
  "Group manual heap/TOAST and inherited ANALYZE fields; workers save at once."
  `(let ((*maintenance-field-batch* (make-maintenance-field-batch)))
     (multiple-value-prog1 (progn ,@body)
       (flush-maintenance-field-batch *maintenance-field-batch*))))

(defun report-analyze-after-maintenance-save (table node automatic-p start)
  "Bind a completion watermark to this target's queued statistics image."
  (if *maintenance-field-batch*
      (let ((target (gethash table
                             (maintenance-field-batch-targets *maintenance-field-batch*))))
        (unless (and target
                     (gethash 'pg-class-statistics
                              (maintenance-field-target-fields target)))
          (error "ANALYZE report has no queued statistics"))
        (multiple-value-bind (through completed-at)
            (capture-analyze-report-watermark node)
          (push (list node automatic-p start completed-at through)
                (maintenance-field-target-reports target))))
      (report-analyze node automatic-p start)))

(defmacro save-maintenance-fields-under-lock (descriptor &body updates)
  "Save one descriptor normally, or queue its fields for manual batch publication.
The batch keeps new values private until all heap and TOAST scans finish;
automatic and visibility-only paths retain their existing durability boundary."
  (let ((object (gensym "DESCRIPTOR-"))
        (target (gensym "TARGET-"))
        (saved (loop repeat (length updates) collect (gensym "OLD-"))))
    `(let* ((,object ,descriptor)
            ,@(loop for (accessor) in updates for old in saved
                    collect `(,old (,accessor ,object))))
       (if *maintenance-field-batch*
           (let ((,target (ensure-maintenance-field-target ,object)))
             ,@(loop for (accessor value) in updates for old in saved
                     collect `(queue-maintenance-field-change
                               ,target ',accessor ,old ,value))
             t)
           (call-with-catalog-durability-rollback-under-lock
            (lambda ()
              (setf ,@(loop for (accessor) in updates for old in saved
                            append `((,accessor ,object) ,old))))
            (lambda ()
              (setf ,@(loop for (accessor value) in updates
                            append `((,accessor ,object) ,value)))
              (save-catalog)))))))
