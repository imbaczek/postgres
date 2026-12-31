;;;; Snapshot visibility for page walks, row versions and index probes.

(in-package #:pg)

(declaim (inline heap-page-item-visibility))

(declaim (sb-ext:maybe-inline heap-page-xid-fields))

(defun heap-page-xid-fields (page offset)
  "Read the adjacent raw xmin and xmax fields without boxing a combined XID word."
  #+x86-64
  (return-x86-page-word heap-page-xid-fields page offset 8
                        (lambda (sap start)
                          (let ((word (sb-sys:sap-ref-64 sap start)))
                            (values (ldb (byte 32 0) word) (ldb (byte 32 32) word)))))
  (values (page-u32 page offset) (page-u32 page (+ offset 4))))

;; Fixed-width page walkers need the constructor inline for stack allocation.
(declaim (inline make-heap-page-visibility))

(defstruct (heap-page-visibility
            (:constructor make-heap-page-visibility (&optional (committed-xid-cache (list nil)))))
  "One page's last reusable visibility result and the transaction status cell for MVCC checks.
Fixed-width batches supply their existing status cell. Index scans allocate
state on the first successful heap-page acquisition and reset it before
reading tuples from each replacement page."
  committed-xid-cache cached-xmin cached-xmax cached-reference)

(defun reset-heap-page-visibility (visibility)
  "Keep visibility scratch but discard its proofs when a scan changes heap pages."
  (if visibility
      (progn
        (setf (heap-page-visibility-cached-xmin visibility) nil
              (heap-page-visibility-cached-xmax visibility) nil
              (heap-page-visibility-cached-reference visibility) nil
              (car (heap-page-visibility-committed-xid-cache visibility)) nil)
        visibility)
      (make-heap-page-visibility)))

(defun heap-page-item-visibility (page offset snapshot my-xid state &optional terminal-status-cache)
  "Return visibility, the tuple's infomask and the XID reference used for this check.
Within a page and snapshot, remember visible insertions with no deleter
and versions already hidden by a committed deletion. Our own operations
always need command ID checks, even when both XIDs repeat."
  (declare (type heap-page-visibility state)
           (type (unsigned-byte 15) offset)
           (inline heap-page-xid-fields page-u16))
  (with-slots (committed-xid-cache cached-xmin cached-xmax cached-reference) state
    (multiple-value-bind (raw-xmin raw-xmax)
        (heap-page-xid-fields page (+ offset +heap-tuple-xmin-off+))
      (let ((infomask (page-u16 page (+ offset +heap-tuple-infomask-off+)))
            (reference *next-xid*))
        (cond ((logtest +heap-xmin-invalid+ infomask)
               (values nil infomask reference))
              ((and (eql raw-xmin cached-xmin) (eql raw-xmax cached-xmax)
                    (eql reference cached-reference)
                    (or (null my-xid) (and (/= raw-xmin (xid32-of my-xid)) (/= raw-xmax (xid32-of my-xid)))))
               (values (zerop raw-xmax) infomask reference))
              (t
               (let* ((xmin (full-xid-from-32 raw-xmin reference))
                      (xmax (full-xid-from-32 raw-xmax reference))
                      (cid (page-u32 page (+ offset +heap-tuple-cid-off+)))
                      (visible
                        (flet ((check-visibility ()
                                 (heap-tuple-visible-p xmin xmax cid snapshot my-xid
                                                       infomask committed-xid-cache)))
                          (declare (inline check-visibility))
                          (if terminal-status-cache
                              (let ((*clog-terminal-status-cache* terminal-status-cache))
                                (check-visibility))
                              (check-visibility)))))
                 (when (and (not (eql xmin my-xid))
                            (if (zerop raw-xmax)
                                visible
                                (and (not visible) (not (eql xmax my-xid))
                                     (eql xmax (car committed-xid-cache))
                                     (< xmax (snapshot-xmax snapshot))
                                     (not (member xmax (snapshot-xip snapshot) :test #'=)))))
                   (setf cached-xmin raw-xmin cached-xmax raw-xmax cached-reference reference))
                 (values visible infomask reference))))))))

(defmacro with-visible-heap-item ((page offnum offset length infomask &optional count)
                                  (snapshot state terminal-cache) &body body)
  "Check a candidate TID against the pinned page and the current snapshot.
Only a normal line pointer with a valid tuple extent can reach the MVCC
check. COUNT may cache the line pointer count of this page version."
  (let ((image (gensym "PAGE-"))
        (visible (gensym "VISIBLE-")))
    `(let ((,image ,page))
       (with-live-page-item (,image ,offnum ,offset ,length ,count)
         (check-heap-item-bounds ,image ,offset ,length)
         (multiple-value-bind (,visible ,infomask)
             (heap-page-item-visibility ,image ,offset ,snapshot (and *backend* (backend-xid *backend*))
                                        ,state ,terminal-cache)
           (declare (ignorable ,infomask))
           (when ,visible ,@body))))))

(defun heap-page-item-visible-p (page offset snapshot &optional committed-xid-cache)
  (heap-tuple-visible-p
   (full-xid-from-32 (page-u32 page (+ offset +heap-tuple-xmin-off+)))
   (full-xid-from-32 (page-u32 page (+ offset +heap-tuple-xmax-off+)))
   (page-u32 page (+ offset +heap-tuple-cid-off+))
   snapshot (and *backend* (backend-xid *backend*))
   (page-u16 page (+ offset +heap-tuple-infomask-off+)) committed-xid-cache))

(defun htup-visible-p (tuple snapshot)
  (heap-tuple-visible-p (htup-xmin tuple)
                        (htup-xmax tuple)
                        (htup-cid tuple)
                        snapshot
                        (and *backend* (backend-xid *backend*)) (htup-infomask tuple)))

(defun heapam-page-tid-visible-p (page offnum snapshot)
  "Check a line pointer's MVCC visibility without deforming its key."
  (when page
    (with-live-page-item (page offnum offset length)
      (check-heap-item-bounds page offset length)
      (heap-page-item-visible-p page offset snapshot))))

(defun heapam-tid-visible-p (relfilenode block offnum snapshot)
  "Check MVCC visibility when the index key is sufficient to identify the row."
  (with-buf-read-page (page relfilenode block)
    (heapam-page-tid-visible-p page offnum snapshot)))
