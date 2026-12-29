;;;; Inspect a real published heap page without depending on the home file.
(in-package #:pg)

(defun test-heap-first-block-wal (node)
  "Report the last durable record covering block zero in this private server."
  (sb-thread:with-mutex (*wal-lock*)
    (let ((kind nil))
      (wal-scan
       (lambda (record)
         (when (wal-page-contributor-record-p record)
           (when (loop for (relation block fork) in (wal-page-contributor-locations record)
                         thereis (and (= node relation) (zerop block) (eq :main fork)))
             (setf kind (if (= (wal-record-type record) +wal-record-heap-claims+) :claim :full)))))
       0 :end-lsn *wal-durable-lsn*)
      (format t "~&HEAP-FIRST-BLOCK=~a~%" kind))))
