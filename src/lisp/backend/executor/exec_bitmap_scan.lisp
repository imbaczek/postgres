;;;; exec_bitmap_scan.lisp -- Collect index candidates before reading heap pages.

(in-package #:pg)

(defun bitmap-collect-btree (map table path environment)
  "Finish a point or range cursor before starting heap output. The
private scratch pair and leaf never escape this synchronous producer.
Only the complete TID set crosses a portal or executor callback."
  (let* ((node (pg-index-relfilenode (select-scan-path-index path)))
         (key (select-scan-index-key table path environment))
         (blocks (tbm-owner-blocks (tid-bitmap-owner map))))
    (if key
        (call-with-current-select-index-domain
         node
         (lambda ()
           (call-with-select-btree-cursor
            node key
            (lambda (cursor lease)
              (declare (ignore lease))
              (loop with pair = (cons nil nil)
                    with scratch = (list nil)
                    with slot = nil
                    for tid = (select-index-cursor-next-tid cursor scratch pair)
                    while tid
                    sum 1 into seen
                    do (when (zerop (logand seen 255)) (check-for-interrupts))
                       ;; A concurrent extension past the captured extent
                       ;; cannot contain a visible row for this snapshot.
                       (when (< (car tid) blocks)
                         (setf slot (tbm-add-tid map (car tid) (cdr tid) nil slot))
                         (when (tbm-all-pages-p map) (return seen)))
                    finally (return seen))))))
        0)))

(defun bitmap-collect-lossy (map path)
  "Drain the access method directly under one ordered lease group. The
ordinary puller buffers a chunk to cross portal suspensions. Bitmap
construction ends before the first row and needs no lookahead buffer."
  (let* ((index (select-scan-path-index path))
         (method (index-access-method (pg-index-method index)))
         (ranges-p (eq (index-am-candidates method) :block-range))
         (key (select-scan-path-key path))
         (blocks (tbm-owner-blocks (tid-bitmap-owner map))))
    (when (or (gin-heap-fallback-required-p path)
              (and (not ranges-p) (null (tid-bitmap-pages map))))
      (tbm-mark-all map)
      (return-from bitmap-collect-lossy 0))
    (call-with-select-index-lease-domain
     (list (pg-index-relfilenode index))
     (lambda ()
       (let ((cursor (funcall (index-am-open method) index key 0 (if ranges-p blocks (gin-query-minimum key))))
             (seen 0))
         (unwind-protect
              (loop
                (multiple-value-bind (item end) (funcall (index-am-next method) cursor)
                  (unless item (return seen))
                  (cond (ranges-p
                         ;; BRIN emits half-open ranges, including any
                         ;; unsummarized range. Every page is lossy.
                         (loop for block from item below (min end blocks)
                               do (when (zerop (logand seen 255)) (check-for-interrupts))
                                  (incf seen)
                                  (tbm-add-page map block)
                                  (when (tbm-all-pages-p map) (return))))
                        (t
                         (when (zerop (logand seen 255)) (check-for-interrupts))
                         (incf seen)
                         (let ((block (packed-tid-block item)))
                           (when (< block blocks) (tbm-add-tid map block (packed-tid-offset item) t)))))
                  (when (tbm-all-pages-p map) (return seen))))
           (funcall (index-am-close method) cursor)))))))

(defun bitmap-collect-index (map table path snapshot &optional environment)
  (check-tbm-owner (tid-bitmap-owner map) table snapshot)
  (let ((index (select-scan-path-index path)))
    (unless (and (eq (select-scan-path-kind path) :index-scan)
                 (eql (pg-index-table-oid index) (pg-class-oid table)))
      (error "bitmap index belongs to a different heap"))
    (check-for-interrupts)
    (ecase (pg-index-method index)
      (:btree (bitmap-collect-btree map table path environment))
      ((:gin :brin) (bitmap-collect-lossy map path)))))

(defstruct bitmap-scan-stats
  (exact 0) (lossy 0) (rechecked 0) (bytes 0) all-pages-p)

(defun bitmap-expected-rows (table fraction)
  "Reserve the estimated TID count when selectivity is below one. This
hint only sizes the exact map; NIL means scratch exhausted the budget.
Overflow may grow or become lossy."
  (when (and fraction (< fraction 1))
    (ceiling (* fraction (table-row-estimate table)))))

(defun bitmap-collect-input (map table input snapshot environment share scratch stats node observer)
  "Collect a complete index or Boolean subtree. Only index leaves may
append to an already populated map. Direct OR leaves share the target.
Close each temporary map on every exit, including a failed key expression
or an interrupted descent."
  (let ((allocated (if (tid-bitmap-pages map) (+ scratch (tid-bitmap-bytes map)) 0)))
    (labels ((visit (target source physical)
               (flet ((collect ()
                        (case (select-scan-path-kind source)
                          (:index-scan (bitmap-collect-index target table source snapshot environment))
                          (otherwise (combine target source physical) 0))))
                 (declare (dynamic-extent #'collect))
                 (if observer (funcall observer physical #'collect) (collect))))
             (combine (target source physical)
               (let ((union-p (eq (select-scan-path-kind source) :bitmap-or)))
                 (destructuring-bind (left right) (select-scan-path-key source)
                   (visit target left (second physical))
                   (unless (if union-p (tbm-all-pages-p target) (zerop (tid-bitmap-count target)))
                     (if (bitmap-direct-union-p source)
                         (visit target right (third physical))
                         (let ((other (tbm-create (tid-bitmap-owner target) share
                                                  (bitmap-expected-rows table
                                                                        (nth-value 2 (bitmap-subtree-workspace right))))))
                           (unwind-protect
                                (progn
                                  (incf allocated (tid-bitmap-bytes other))
                                  (visit other right (third physical))
                                  (tbm-combine target other (if union-p :or :and)))
                             (tbm-close other)))))))))
      (visit map input node)
      (when stats (setf (bitmap-scan-stats-bytes stats) (max allocated (bitmap-scan-stats-bytes stats)))))))

(defstruct (bitmap-heap (:constructor %make-bitmap-heap (map stats)))
  map stats (handle (make-buf-page-handle)) (next-block 0 :type fixnum) (slot nil :type (or null fixnum))
  (from 1 :type (unsigned-byte 16)) (limit 0 :type (unsigned-byte 16)) visibility (terminal-cache (make-clog-terminal-status-cache)))

(defun open-bitmap-heap (table path snapshot environment budget &optional stats node observer)
  "Finish construction before exposing the first TID, including on
ALL_PAGES fallback. The enclosing scan owns heap and snapshot admission."
  (let ((owner (make-tbm-owner table snapshot (buf-nblocks (pg-class-relfilenode table))))
        (input (select-scan-path-key path)))
    (multiple-value-bind (share scratch fraction) (bitmap-workspace input budget)
      (let* ((expected (bitmap-expected-rows table fraction))
             (map (tbm-create owner share expected))
             (ready nil))
        (unwind-protect
             (progn
               (bitmap-collect-input map table input snapshot environment share scratch stats node observer)
               (when (and stats (tbm-all-pages-p map)) (setf (bitmap-scan-stats-all-pages-p stats) t))
               (prog1 (%make-bitmap-heap map stats) (setf ready t)))
          (unless ready (tbm-close map)))))))

(defun close-bitmap-heap (scan)
  (when scan
    (sb-sys:without-interrupts
      (buf-release-page (bitmap-heap-handle scan))
      (tbm-close (bitmap-heap-map scan)))))

(defun bitmap-heap-next-page (scan)
  (declare (type bitmap-heap scan))
  (with-slots (map stats handle next-block slot from limit visibility) scan
    (let ((owner (tid-bitmap-owner map)))
      (when (buf-page-handle-page handle) (buf-release-page handle))
      (loop
        (check-for-interrupts)
        (multiple-value-bind (block exact) (tbm-next-page map next-block)
          (unless block (return nil))
          (setf next-block (1+ block))
          (let ((page (buf-acquire-read-page handle (tbm-owner-node owner) block)))
            (when page
              (when stats
                (if exact (incf (bitmap-scan-stats-exact stats)) (incf (bitmap-scan-stats-lossy stats))))
              (setf slot exact from 1 limit (page-lp-count page)
                    visibility (reset-heap-page-visibility visibility))
              (return page))))))))

(declaim (sb-ext:maybe-inline bitmap-heap-next))

(defun bitmap-heap-next (scan)
  "Return one visible tuple span, valid until the next pull. Even
an exact page can contain a deleted and subsequently recycled TID.
Check the line pointer and MVCC every time, regardless of VM state.
Native UPDATE indexes every successor, even for an unchanged key.
Heap-only updates would require following HOT chains here as in
heapam_handler.c before treating an exact offset as exhausted."
  (declare (type bitmap-heap scan)
           (inline page-get-lp page-u16 page-u32 page-lower page-upper))
  (with-slots (map handle next-block slot from limit visibility terminal-cache) scan
    (let ((owner (tid-bitmap-owner map)))
      (loop
        (when (> from limit)
          (unless (bitmap-heap-next-page scan) (return)))
        (let ((offnum (if slot (the (or null (unsigned-byte 16)) (tbm-next-offset map slot from)) from))
              (page (the (simple-array (unsigned-byte 8) (*)) (buf-page-handle-page handle))))
          (if (or (not offnum) (> offnum limit))
              (setf from (1+ limit))
              (progn
                (setf from (1+ offnum))
                (with-visible-heap-item (page offnum offset length infomask limit)
                    ((tbm-owner-snapshot owner) visibility terminal-cache)
                  (when (bitmap-heap-stats scan)
                    (incf (bitmap-scan-stats-rechecked (bitmap-heap-stats scan))))
                  (return (values page offset length infomask (1- next-block) offnum))))))))))

(defmacro do-visible-bitmap-tuples ((page offset length infomask block offnum) (table path snapshot environment)
                                    &body body)
  "Keep a synchronous consumer's page and candidate arrays inside a single
cleanup boundary. A suspended portal instead owns a resumable bitmap heap."
  (let ((scan (gensym)))
    `(let ((,scan nil))
       (declare (inline bitmap-heap-next))
       (unwind-protect
            (progn
              (setf ,scan (open-bitmap-heap ,table ,path ,snapshot ,environment (effective-query-work-memory-bytes)))
              (loop
                (multiple-value-bind (,page ,offset ,length ,infomask ,block ,offnum) (bitmap-heap-next ,scan)
                  (declare (ignorable ,infomask ,block ,offnum))
                  (unless ,page (return))
                  ,@body)))
         (close-bitmap-heap ,scan)))))
