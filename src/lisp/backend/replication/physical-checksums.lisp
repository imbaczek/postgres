;;;; Catalog file verification for promotion and stopped primary inspection.

(in-package #:pg)

(defun native-control-verified-checksum-fork (relfilenode fork end)
  "Read every page of a relation fork and verify its location-bound checksum.
Require complete pages with nonzero LSNs at or before END.
An absent visibility fork is empty."
  (let ((path (relation-file-path relfilenode fork)))
    (call-with-physical-image-input
     path
     (lambda (stream)
       (unless stream (return-from native-control-verified-checksum-fork 0))
       (multiple-value-bind (blocks extra) (floor (physical-image-stream-length stream) +blcksz+)
         (unless (and (zerop extra) (<= 0 blocks (ash 1 32)))
           (error "invalid relation fork length"))
         (let ((page (make-array +blcksz+ :element-type '(unsigned-byte 8))))
           (dotimes (block blocks)
             (unless (and (= (read-sequence page stream) +blcksz+)
                          (<= 1 (page-u64 page +pd-lsn-off+) end)
                          (wal-verify-page page relfilenode block fork))
               (error "native data page lacks a verified checksum"))))
         blocks))
     :element-type '(unsigned-byte 8)
     :if-does-not-exist (if (eq fork :visibility) nil :error))))

(defun physical-verify-catalog-checksums (end)
  "Return the verified page count up to END, checking both forks of each
distinct catalog file within the caller's physical image scope."
  (loop for node being the hash-keys of (catalog-physical-relfilenode-set *catalog*)
        sum (+ (native-control-verified-checksum-fork node :main end)
               (native-control-verified-checksum-fork node :visibility end))))
