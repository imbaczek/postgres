;;;; exec_toast.lisp -- TOAST materialization and physical tuple value maintenance.

(in-package #:pg)

(defvar *partition-target-toast* nil
  "TOAST storage of the currently admitted DML leaf. Read its index
independently so a row move never leases every possible destination.")

(defun select-toast-index-reader (relfilenode function)
  "Run a TOAST lookup under the SELECT domain, or a standalone index lease."
  (cond ((null *select-index-lease-domain*)
         (call-with-btree-relation-read-lock relfilenode function))
        ((and *partition-target-toast*
              (eql relfilenode (pg-toast-index-relfilenode *partition-target-toast*)))
         (with-detached-select-index-scope
           (call-with-btree-relation-read-lock relfilenode function)))
        (t (call-with-current-select-index-domain relfilenode function))))

(defvar *select-toast-demand* nil
  "NIL means full materialization; otherwise a cons of table and needed slots.")

(defvar *select-toast-slice-plan* nil
  "Owning table and expression/slot pairs eligible for partial TOAST access.")

(defun select-row-toast-slice-context (plan table values snapshot)
  "Collect external descriptors before ordinary materialization clears their slots."
  (when (eq table (car plan))
    (loop for (expression . slot) in (cdr plan)
          for value = (aref values (1- slot))
          when (heap-external-varlena-p value)
            collect (cons expression (list (pg-class-toast table) value snapshot values)))))

(defun materialize-select-row (table values snapshot physical-compressed
                               &key (index-reader #'select-toast-index-reader)
                                 demand retain-external-p origins rewrite-columns)
  "Resolve TOAST values and return row values and optional datum origins.
For a rewrite, PHYSICAL-COMPRESSED is a writable slot array. Retain
compressed data only where the destination REWRITE-COLUMNS permits it."
  (let ((columns (pg-class-columns table)))
    (when *datum-origin-capture*
      (when physical-compressed
        (setf origins
              (map 'vector (lambda (value) (when value (make-datum-origin :compressed value)))
                   physical-compressed))))
    (loop for i below (length values)
          for value = (aref values i)
          when (pg-column-dropped-p (aref columns i))
            do (setf (aref values i) +null+)
               (when origins
                 (setf (aref origins i) nil))
               (when physical-compressed
                 (setf (aref physical-compressed i) nil))
          else when (heap-external-varlena-p value)
                 do (if (and demand
                             (eq table (car demand))
                             (not (member (1+ i) (cdr demand))))
                        (unless retain-external-p (setf (aref values i) +null+))
                        (let* ((toast (pg-class-toast table))
                               (type (pg-column-type (aref columns i)))
                               (keep-p (and rewrite-columns
                                            (not (char= (pg-column-effective-storage (aref rewrite-columns i)) #\p)))))
                          (unless toast
                            (ereport "XX001" "external value has no owning TOAST relation"))
                          (multiple-value-bind (bytes compressed)
                              (toast-fetch-value toast value snapshot
                                                 :index-reader index-reader
                                                 :retain-compressed-p (or *datum-origin-capture* keep-p))
                            (when keep-p (setf (aref physical-compressed i) compressed))
                            (when *datum-origin-capture*
                              (unless origins
                                (setf origins (make-array (length values) :initial-element nil)))
                              (setf (aref origins i)
                                    (make-datum-origin :compressed compressed :external-p t
                                                       :descriptor (heap-encode-external-varlena value))))
                            (setf (aref values i) (heap-decode-varlena-payload bytes type))))))
    (values values origins)))

(defun materialize-select-tuple (table tuple snapshot &key (index-reader #'select-toast-index-reader)
                                                        demand retain-external-p)
  "Materialize SQL values for callers that retain the heap tuple's identity."
  (multiple-value-bind (row origins)
      (materialize-select-row table (htup-values tuple) snapshot (htup-physical-compressed tuple)
                              :index-reader index-reader :demand demand
                              :retain-external-p retain-external-p :origins (htup-origins tuple))
    (declare (ignore row))
    (setf (htup-origins tuple) origins))
  tuple)

(defun unchanged-tuple-toast-pointers (tuple assignments &optional table new-values snapshot)
  "Return reusable external pointers from the physical version actually claimed.
Assigned pointers are retained only for a direct self Var whose bytes still
match the claimed row, protecting against stale candidate evaluation."
  (let* ((values (htup-values tuple))
         (reuse (make-array (length values) :initial-element nil))
         (actual-values nil))
    (loop for value across values for i from 0
          when (and (heap-external-varlena-p value)
                    (or (null table)
                        (not (pg-column-dropped-p (aref (pg-class-columns table) i)))))
            do (let* ((assignment (find (1+ i) assignments
                                        :key (lambda (item) (pg-column-attnum (car item)))))
                      (column (and assignment (car assignment)))
                      (target (and assignment (cdr assignment)))
                      (expr (if (and (consp target) (eq (first target) :expr))
                                (getf target :expr) target))
                      (input (and (consp expr) (eq (first expr) :assignment) (second expr))))
                 (when (or (null assignment)
                           (and table new-values snapshot
                                (consp input) (eq (first input) :col)
                                (= (second input) (1+ i))
                                (eq (expr-type input) (pg-column-type column))
                                (progn
                                  (unless actual-values
                                    (setf actual-values
                                          (htup-values
                                           (materialize-select-tuple
                                            table (make-htup :values (copy-seq values)) snapshot))))
                                  (equalp (aref (nth-value 2 (heap-tuple-layout
                                                              (vector (aref new-values i)) (vector column))) 0)
                                          (aref (nth-value 2 (heap-tuple-layout
                                                              (vector (aref actual-values i)) (vector column))) 0)))))
                   (setf (aref reuse i) value))))
    reuse))

(defun unchanged-tuple-compressed-values (tuple assignments new-values)
  "Preserve compressed values from TUPLE for omitted and direct self assignments.
Only unchanged-type direct Vars whose value matches the claimed
row can carry a physical datum across a concurrent-update recheck."
  (let ((source (htup-physical-compressed tuple)))
    (when source
      (let ((result (copy-seq source))
            (old-values (htup-values tuple)))
        (loop for value across new-values for i from 0
              when (eq value +null+) do (setf (aref result i) nil))
        (dolist (assignment assignments)
          (let* ((column (car assignment))
                 (i (1- (pg-column-attnum column)))
                 (target (cdr assignment))
                 (expr (if (and (consp target) (eq (first target) :expr))
                           (getf target :expr) target))
                 (input (and (consp expr) (eq (first expr) :assignment) (second expr)))
                 (slot (and (consp input) (eq (first input) :col) (second input))))
            (setf (aref result i)
                  (and slot (= slot (1+ i)) (<= 1 slot (length source))
                       (eq (expr-type input) (pg-column-type column))
                       (aref source (1- slot))
                       (equalp (aref (nth-value 2 (heap-tuple-layout (vector (aref new-values i)) (vector column))) 0)
                               (aref (nth-value 2 (heap-tuple-layout (vector (aref old-values (1- slot))) (vector column))) 0))
                       (aref source (1- slot))))))
        result))))

(defun delete-toast-pointers (table pointers xid cid)
  "Delete external values from versions already claimed by this transaction.
Detach scan leases before acquiring the TOAST index lock."
  (when pointers
    (let* ((toast (pg-class-toast table))
           (nodes (toast-storage-nodes toast))
           (index (second nodes)))
      (unless toast
        (ereport "XX001" "external value has no owning TOAST relation"))
      (detach-select-index-scans)
      (with-btree-relation-locks ((list index))
        (with-catalog-read-lock
          (ensure-current-table table)
          (unless (toast-storage-current-p table toast nodes)
            (ereport "40001" "TOAST relation changed during deletion")))
        ;; The locked group changes heap chunks only.
        (let ((workspace (when (cdr pointers)
                           (make-btree-prefix-scan-workspace index))))
          (dolist (pointer pointers)
            (toast-delete-value-unlocked toast pointer xid cid workspace)))))))

(defconstant +toast-delete-batch-chunks+ 64
  "Estimated chunk budget per TOAST lock acquisition during batched DELETE.")

(defun delete-batched-toast-pointers (table pointers xid cid)
  "Share a TOAST index lock over a bounded chunk budget.
Raw size bounds stored size. Give a value above the budget its own lock
acquisition, as scalar deletion does."
  (let ((pending nil)
        (chunks 0))
    (flet ((flush ()
             (when pending
               (check-for-interrupts)
               (delete-toast-pointers table (nreverse pending) xid cid)
               (setf pending nil chunks 0))))
      (dolist (pointer pointers)
        (let ((estimated-chunks (ceiling (heap-external-varlena-raw-size pointer) +toast-oid-chunk-size+)))
          (when (> (+ estimated-chunks chunks) +toast-delete-batch-chunks+)
            (flush))
          (push pointer pending)
          (incf chunks estimated-chunks)))
      (flush))))

(defun delete-tuple-toast-values (table tuple xid cid &optional reuse)
  "Mark the physical external attributes of a claimed parent tuple deleted.
TUPLE must still contain its physical pointers, since materialization replaces
them with SQL values. The transaction must abort on partial failure."
  (let ((pointers (loop for pointer across (htup-values tuple) for i from 0
                        when (and (heap-external-varlena-p pointer)
                                  (not (and reuse (aref reuse i))))
                          collect pointer)))
    (delete-toast-pointers table pointers xid cid)))
