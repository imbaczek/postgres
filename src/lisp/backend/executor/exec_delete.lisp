;;;; exec_delete.lisp -- DELETE and UPDATE (MVCC: old tuple gets xmax,
;;;; new version is inserted with the current xid).

(in-package #:pg)

(defun collect-matching-tids (table where)
  (let ((tids '()))
    (do-table-tuples (tuple table)
      (when (or (null where)
                (true-p (eval-expr where (htup-values tuple))))
        (push (cons (htup-block tuple) (htup-offnum tuple)) tids)))
    (nreverse tids)))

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

(defun exec-delete (stream ast)
  (call-with-observed-dml ast (lambda () (exec-delete-subqueries stream ast))))

(defun exec-update (stream ast)
  (call-with-observed-dml ast (lambda () (exec-update-subqueries stream ast))))
