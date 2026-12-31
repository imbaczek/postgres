;;;; Enforce row claims, preserve datum origins and publish tuple replacements.

(in-package #:pg)

(defun check-heapam-write-status (status tuple xid cid)
  ;; nodeModifyTable.c reports TM_Updated and TM_Deleted as serialization
  ;; failures when IsolationUsesXactSnapshot() is true.
  (case status
    (:self-modified
     ;; Duplicate joins within one command are harmless. A volatile
     ;; function may have used a different command ID to change this
     ;; row while evaluating the outer command's expressions.
     (let ((cmax (if (logtest +heap-combo-cid+ (htup-infomask tuple))
                     (nth-value 1 (combo-command-id-values xid (htup-cid tuple)))
                     (htup-cid tuple))))
       (unless (= cmax cid)
         (ereport "27000" "tuple to be updated or deleted was already modified by an operation triggered by the current command"))))
    (:partition-move-conflict
     (ereport "40001" "tuple to be locked was already moved to another partition due to concurrent update"))
    (:serialization-update-conflict
     (ereport "40001" "could not serialize access due to concurrent update"))
    (:serialization-delete-conflict
     (ereport "40001" "could not serialize access due to concurrent delete")))
  (values))

(defun checked-insert-target (table values &optional compressed)
  "Route after coercion and defaults. Convert to physical order before
checking the destination's constraints, including any local restrictions."
  (let* ((target (when (pg-class-partitioning table) (route-partition-row *partition-routing* values)))
         (destination (if target (partition-target-table target) table))
         (columns (pg-class-columns destination))
         (slots (and target (partition-target-slots target)))
         (physical (partition-child-row slots (length columns) values)))
    (check-not-null physical columns)
    (check-table-constraints destination physical)
    (values destination target physical (partition-child-row slots (length columns) compressed nil))))

(defvar *correlated-set-subplans* nil)

(defun coerce-dml-column-default (column)
  (cond ((and *dml-column-defaults* (gethash column *dml-column-defaults*))
         (eval-expr (gethash column *dml-column-defaults*) #()))
        ((pg-column-default-expression column) (insert-column-default column))
        (t (let ((value (insert-column-default column)))
             (if (eq value +null+) value
                 (eval-subquery-assignment
                  (analyze-subquery-assignment (list :const value :type :int8 :typmod -1) column) #()))))))

(defun subquery-update-values (table sets old &optional (environment old) inline-destination on-conflict-p)
  "Evaluate typed assignments against one old row, preserving compatible datum origins.
Assignment evaluation already coerces to the destination typmod and checks origin bytes.
INLINE-DESTINATION is a private row for origin-free inline batch assignments."
  (let* ((*multi-assignment-row-results* nil)
         (columns (pg-class-columns table))
         (new (if inline-destination (replace inline-destination old) (copy-seq old)))
         (compressed (unless inline-destination (make-array (length columns) :initial-element nil)))
         (descriptors (unless inline-destination (make-array (length columns) :initial-element nil))))
    ;; Correlated multi-output producers run in projection setup. Initplans
    ;; remain lazy so an uncorrelated source uses the statement cache.
    (dolist (subplan *correlated-set-subplans*)
      (push (cons subplan (eval-subquery-expression subplan environment))
            *multi-assignment-row-results*))
    (dolist (assignment sets)
      (let* ((column (car assignment))
             (expression (cdr assignment))
             (i (1- (pg-column-attnum column))))
        (multiple-value-bind (value origin descriptor)
            (if (eq expression :default)
                (values (coerce-dml-column-default column) nil nil)
                (eval-dml-assignment-with-origin expression environment column))
          (setf (aref new i) value)
          (unless inline-destination
            (setf (aref compressed i) origin
                  (aref descriptors i) descriptor)))))
    ;; ExecCrossPartitionUpdate does not look for a destination until
    ;; ExecDelete has claimed the row. A waiter may skip it or reproject
    ;; a different result, even if NEW falls in a gap.
    (let ((moving-p (and *partition-routing* (not on-conflict-p)
                         (partition-row-outside-bound-p table new))))
      (unless moving-p
        (when (or (null *partition-routing*) on-conflict-p)
          (check-partition-constraint table new on-conflict-p))
        (check-not-null new columns)
        (check-row-checks table new (pg-class-checks table)))
      (values new compressed descriptors moving-p))))

(defun datum-origin-assignment-compatible-p (source column)
  "Whether assignment coercion can pass SOURCE's datum without detoasting."
  (datum-origin-coercion-compatible-p
   (expr-type source) (expr-typmod source)
   (pg-column-type column) (pg-column-typmod column)))

(defun eval-dml-assignment-with-origin (expression environment column)
  "Evaluate once and return compatible compression and external descriptor bytes."
  (if (and (consp expression) (eq (first expression) :assignment))
      (let ((input (second expression)))
        (multiple-value-bind (raw origin)
            (eval-expr-with-origin input environment *query-row-origins*)
          (let* ((value (coerce-subquery-assignment-value expression raw))
                 (compatible
                   (and origin (datum-origin-assignment-compatible-p input column)
                        (equalp (aref (nth-value 2 (heap-tuple-layout (vector raw) (vector column))) 0)
                                (aref (nth-value 2 (heap-tuple-layout (vector value) (vector column))) 0)))))
            (values value
                    (and compatible
                         (or (not (datum-origin-external-p origin))
                             (not (char= (pg-column-effective-storage column) #\p)))
                         (datum-origin-compressed origin))
                    (and compatible (datum-origin-descriptor origin))
                    (and compatible origin)))))
      (values (eval-expr expression environment) nil nil)))

(defun insert-dml-row (table values compressed &optional command-id)
  "Insert a checked row and record its logical change using the selected publications."
  (multiple-value-bind (block off publications)
      (insert-tuple-with-unique table values :publication-kind :insert :compressed-reuse compressed
                                             :command-id command-id)
    (logical-note-row-change :insert table :new-values values :publication-selection publications)
    (values block off)))

(defun check-foreign-key-action-snapshot (tuple crosscheck)
  "Require the actual target version to be visible to the transaction snapshot."
  (when (and crosscheck (not (htup-visible-p tuple crosscheck)))
    (ereport "40001" "could not serialize access due to concurrent update")))

(defun move-claimed-dml-tuple (table tuple xid cid new slots)
  "The source deletion already carries the move marker. Retire its TOAST
values and insert fully materialized data into the destination. Never
reuse a source TOAST pointer or exclude its TID from a destination index."
  (delete-tuple-toast-values table tuple xid cid)
  (materialize-select-tuple table tuple *current-snapshot*)
  (multiple-value-bind (destination target physical)
      (checked-insert-target (partition-routing-parent *partition-routing*)
                             (partition-parent-row slots new))
    (multiple-value-bind (block off) (insert-dml-row destination physical nil cid)
      (incf (partition-target-inserted target))
      (values block off destination))))

(defun dml-target-row-origins (tuple environment &optional slots)
  "Replace target origins while retaining the matched source row's origins."
  (let* ((target-width (length (or slots (htup-values tuple))))
         (source-origins (and *query-row-origins*
                              (subseq *query-row-origins* target-width))))
    (dml-row-origins tuple source-origins environment slots)))

(defun dml-reuse-matching-external-descriptors (table tuple new descriptors reuse snapshot)
  "Reuse only descriptors identical to the attribute of the claimed old tuple."
  (let ((old-values (htup-values tuple)) (materialized nil)
                                         (columns (pg-class-columns table)))
    (loop for descriptor across descriptors for i from 0
          for pointer = (aref old-values i)
          when (and descriptor (not (pg-column-dropped-p (aref columns i)))
                    (heap-external-varlena-p pointer)
                    (equalp descriptor (heap-encode-external-varlena pointer)))
            do (unless materialized
                 (let ((*datum-origin-capture* nil))
                   (setf materialized
                         (htup-values
                          (materialize-select-tuple table (make-htup :values (copy-seq old-values)) snapshot)))))
               (let ((column (aref columns i)))
                 (when (equalp (aref (nth-value 2 (heap-tuple-layout (vector (aref new i)) (vector column))) 0)
                               (aref (nth-value 2 (heap-tuple-layout (vector (aref materialized i)) (vector column))) 0))
                   (setf (aref reuse i) pointer)))))
  reuse)

(defun replace-claimed-dml-tuple (table tuple old-block old-offnum xid new assignments
                                  compressed descriptors snapshot &key toast-demand command-id)
  "Replace a deleted, claimed tuple, keeping reused TOAST and publishing one logical update."
  (let ((reuse (unchanged-tuple-toast-pointers tuple assignments table new snapshot))
        (rel (pg-class-relfilenode table)))
    (dml-reuse-matching-external-descriptors table tuple new descriptors reuse snapshot)
    (delete-tuple-toast-values table tuple xid (or command-id (backend-command-id *backend*)) reuse)
    (materialize-select-tuple table tuple snapshot
                              :demand toast-demand :retain-external-p (not (null toast-demand)))
    (let ((old-compressed (unchanged-tuple-compressed-values tuple assignments new)))
      (dotimes (i (length compressed))
        (cond ((aref reuse i) (setf (aref compressed i) nil))
              ((and old-compressed (null (aref compressed i)))
               (setf (aref compressed i) (aref old-compressed i))))))
    (multiple-value-bind (block off publications)
        (insert-tuple-with-unique
         table new :exclude-tid (cons old-block old-offnum)
         :toast-reuse reuse :compressed-reuse compressed :publication-kind :update :command-id command-id
         :on-success
         (lambda (next-block next-offnum)
           (unless (heapam-set-ctid rel old-block old-offnum next-block next-offnum)
             (ereport "XX000" "could not link updated heap tuple"))))
      (logical-note-row-change
       :update table :old-values (htup-values tuple) :new-values new
       :toast-reuse reuse :publication-selection publications
       :full-new-values
       (when toast-demand
         (lambda ()
           (let ((values (copy-seq new)))
             (loop for pointer across reuse for i from 0
                   when (heap-external-varlena-p (aref values i))
                     do (unless pointer (error "missing claimed TOAST reuse pointer"))
                        (setf (aref values i) pointer))
             (htup-values (materialize-select-tuple table (make-htup :values values) snapshot))))))
      (values block off))))
