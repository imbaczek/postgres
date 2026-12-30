;;;; Inspect a real published heap page without depending on the home file.
(in-package #:pg)

(defun test-last-page-wal (node target)
  "Report the last durable record covering a page in this private server."
  (sb-thread:with-mutex (*wal-lock*)
    (let ((kind nil) (end 0))
      (wal-scan
       (lambda (record)
         (when (and (wal-page-record-p record)
                    (loop for (relation block fork) in (wal-record-page-locations record)
                            thereis (and (= node relation) (= target block) (eq :main fork))))
           (setf end (wal-record-end record)
                 kind (ecase (wal-record-type record)
                        (#.+wal-record-heap-claims+ :claim)
                        (#.+wal-record-vacuum-pages+ :vacuum)
                        (#.+wal-record-pages+ :full)))))
       0 :end-lsn *wal-durable-lsn*)
      (format t "~&PAGE-WAL=~a END=~d~%" kind end))))
