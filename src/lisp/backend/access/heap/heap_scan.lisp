;;;; Heap page and relation scans with snapshot and delete callbacks.

(in-package #:pg)

(defun heap-single-inline-varlena-matches-p (matches page start limit infomask)
  "Call MATCHES on an inline varlena payload without decoding the row.
Return true for external or compressed values so ordinary deformation qualifies them."
  (let ((cursor (single-heap-attribute-cursor page start limit infomask)))
    (when cursor
      (let ((offset (if (and (< cursor limit) (not (zerop (aref page cursor))))
                        cursor
                        (+ start (align-up (- cursor start) 4)))))
        (when (>= offset limit) (ereport "XX001" "truncated heap attribute"))
        (multiple-value-bind (begin end) (heap-inline-varlena-range page offset limit t)
          (or (not begin) (funcall matches page begin end)))))))

(declaim (inline heap-raw-match-p))

(defun heap-raw-match-p (predicate page offset length infomask)
  "Expose only the validated extent of a visible item to a scan predicate."
  (or (null predicate) (funcall predicate page offset (+ offset length) infomask)))

(defun heapam-scan-page (page block columns snapshot callback &optional prefilter demand values-filter raw-filter decode-through row-buffer fixed-layout inline-text-reader)
  (declare (type (simple-array (unsigned-byte 8) (*)) page))
  ;; Keep visibility state private to this page and snapshot, as in the
  ;; fixed-width scans. Only accepted tuples need expanded HTUP metadata.
  (let ((committed-xid-cache (list nil)))
    (declare (dynamic-extent committed-xid-cache))
    (do-visible-heap-items (page offnum off len infomask reference)
        (snapshot (and *backend* (backend-xid *backend*)) committed-xid-cache)
      (when (and (heap-raw-match-p raw-filter page off len infomask)
                 (or (null prefilter)
                     (funcall prefilter (deform-heap-tuple page columns :demand demand
                                                                        :start off :limit (+ off len)))))
        ;; Deform within this line pointer's bounds while the page is held.
        ;; Decoded values do not borrow the page. A caller-supplied row buffer
        ;; is reused for the next tuple and must not escape the callback.
        (multiple-value-bind (values raw-xmin raw-xmax raw-cid raw-infomask
                              ctid-block ctid-offnum physical-compressed)
            (cond (row-buffer
                   (or (and fixed-layout
                            (decode-fixed-heap-row page off (+ off len) infomask fixed-layout row-buffer))
                       (deform-heap-tuple page columns :start off :limit (+ off len)
                                                       :metadata :none :destination row-buffer :inline-text-reader inline-text-reader :decode-through decode-through)))
                  (decode-through
                   (deform-heap-tuple page columns :start off :limit (+ off len)
                                                   :decode-through decode-through))
                  (t (deform-heap-tuple page columns :start off :limit (+ off len))))
          (declare (ignore raw-infomask))
          (when (or (null values-filter) (funcall values-filter values))
            (let ((tuple (or row-buffer
                             (make-htup :block block :offnum offnum
                                        :ctid-block ctid-block :ctid-offnum ctid-offnum
                                        :xmin (full-xid-from-32 raw-xmin reference)
                                        :xmax (full-xid-from-32 raw-xmax reference)
                                        :cid raw-cid :infomask infomask
                                        :values values :physical-compressed physical-compressed))))
              (when (eq (funcall callback tuple) :stop)
                (return-from heapam-scan-page :stop)))))))))

(defun acquire-delete-scan-page (handle relfilenode block &optional window)
  "Pin the heap version and check its visibility map bit under one WAL lock.
Use the same batch boundary as heap writers. The map borrow ends here,
but the heap handle protects this version through subsequent callbacks."
  (with-wal-page-batch
    (values (buf-acquire-scan-page handle relfilenode block window)
            (logtest +vm-all-visible-bit+ (visibilitymap-status relfilenode block)))))

(defun scan-heap-page-tids (page block callback raw-filter snapshot all-visible-p)
  "Deliver matching TIDs in slot order, stopping immediately on :STOP.
ALL-VISIBLE-P requires a visibility map check for the pinned heap version.
Even a certified page can contain invalidated subtransaction inserts."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (inline page-u16) (optimize (speed 3)))
  (flet ((visit (slot offset length infomask)
           (when (and (heap-raw-match-p raw-filter page offset length infomask)
                      (eq (funcall callback block slot) :stop))
             (return-from scan-heap-page-tids :stop))))
    (declare (inline visit))
    (if all-visible-p
        (do-live-heap-items (page slot offset length)
          (let ((infomask (page-u16 page (+ offset +heap-tuple-infomask-off+))))
            (unless (logtest +heap-xmin-invalid+ infomask)
              (visit slot offset length infomask))))
        (let ((cache (list nil)))
          (declare (dynamic-extent cache))
          (do-visible-heap-items (page slot offset length infomask)
              (snapshot (and *backend* (backend-xid *backend*)) cache)
            (visit slot offset length infomask))))))

(defun heapam-scan (relfilenode columns snapshot callback &key prefilter demand values-filter raw-filter decode-through row-buffer inline-text-reader tid-only-p claim-pages-p (blocks :all))
  "Call CALLBACK with each visible HTUP. CALLBACK may return :stop.
PREFILTER receives values from a narrow deformation using zero-based DEMAND.
Only tuples passing PREFILTER reach the main deformation. DECODE-THROUGH is the
last required zero-based slot, -1 for header only, or NIL for all slots.
Later slots remain SQL NULL. VALUES-FILTER tests the resulting vector before
constructing an HTUP. RAW-FILTER can reject a tuple before deformation using
its page, bounds, and infomask. With ROW-BUFFER, CALLBACK receives that reused
values vector instead of an HTUP and must consume it before returning.
Only this private buffer path accepts an INLINE-TEXT-READER for DEFORM-HEAP-TUPLE.
With TID-ONLY-P, pass the block and line-pointer number of each visible raw match as two
arguments. The caller must retain its snapshot while using these locations.
CLAIM-PAGES-P lets batched writers consult private read-ahead again
when taking an owned copy of a page to edit.
BLOCKS may restrict a scan to a sorted list of distinct heap blocks after
a bounded index probe. An empty list means no matches. A function
supplies distinct blocks in order and returns NIL at end of scan."
  (when tid-only-p
    (assert (not (or row-buffer prefilter demand values-filter decode-through inline-text-reader))))
  (let* ((nblocks (when (eq blocks :all) (buf-nblocks relfilenode)))
         (handle (make-buf-page-handle))
         (window (when nblocks (make-sequential-scan-window nblocks)))
         (*smgr-claim-window* (and claim-pages-p window))
         ;; Only the current writer's retained snapshot can use this shortcut.
         ;; Newly created map pages can be ignored for the rest of the scan.
         (mapped (if (and tid-only-p *backend* (>= (or (backend-xid *backend*) 0) +first-normal-xid+)
                          *wal-ready* (null *wal-page-batch*) (not (recovery-in-progress-p))
                          snapshot (eq snapshot *current-snapshot*)
                          (eq snapshot (statement-protection-snapshot nil))
                          (not (current-relation-replacement relfilenode :main))
                          (not (current-relation-replacement relfilenode :visibility)))
                     (* +vm-heap-blocks-per-page+ (buf-nblocks relfilenode :visibility))
                     0))
         ;; Per-tuple visibility checks cost less on sparse pages than
         ;; pinning the heap and map together. Predict that cost from
         ;; the average density so far. The paths cross at about 40 line
         ;; pointers per page. Density never certifies visibility.
         (density 0)
         (fixed-layout (and row-buffer (null decode-through) (make-fixed-heap-row-layout columns))))
    (flet ((scan-block (block)
             ;; A full page of dead rows or raw-filter misses never calls
             ;; the executor. Poll here as in heap_fetch_next_buffer.
             (check-for-interrupts)
             (unwind-protect
                  (multiple-value-bind (page visible)
                      (if (and (< block mapped) (>= density 0))
                          (acquire-delete-scan-page handle relfilenode block window)
                          (buf-acquire-scan-page handle relfilenode block window))
                    (when (and window (plusp mapped) page)
                      (incf density (- (page-lp-count page) 40)))
                    (when (and page
                               (eq :stop
                                   (if tid-only-p
                                       (scan-heap-page-tids page block callback raw-filter snapshot visible)
                                       (heapam-scan-page page block columns snapshot callback prefilter demand
                                                         values-filter raw-filter decode-through row-buffer
                                                         fixed-layout inline-text-reader))))
                      (return-from heapam-scan (values))))
               (sb-sys:without-interrupts (buf-release-page handle)))))
      (cond (nblocks (dotimes (block nblocks) (scan-block block)))
            ((functionp blocks) (loop for block = (funcall blocks) while block do (scan-block block)))
            (t (dolist (block blocks) (scan-block block))))))
  ;; The final page may also have been all misses. The handle is free now.
  (check-for-interrupts)
  (values))
