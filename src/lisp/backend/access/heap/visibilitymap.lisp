;;;; visibilitymap.lisp -- persistent per-heap-page visibility flags.

(in-package #:pg)

(defconstant +vm-bits-per-heap-block+ 2)
(defconstant +vm-heap-blocks-per-byte+ 4)
(defconstant +vm-heap-blocks-per-page+
  (* +vm-heap-blocks-per-byte+
     (- +blcksz+ +size-of-page-header+)))
(defconstant +vm-all-visible-bit+ #b01)
(defconstant +vm-all-frozen-bit+ #b10)

(defun visibilitymap-location (heap-block)
  (multiple-value-bind (vm-block index)
      (floor heap-block +vm-heap-blocks-per-page+)
    (multiple-value-bind (byte-index slot)
        (floor index +vm-heap-blocks-per-byte+)
      (values vm-block (+ +size-of-page-header+ byte-index)
              (* +vm-bits-per-heap-block+ slot)))))

(defun visibilitymap-status (relfilenode heap-block)
  "Return the two-bit visibility status for HEAP-BLOCK, or zero if unset."
  (multiple-value-bind (vm-block byte-offset bit-shift)
      (visibilitymap-location heap-block)
    (with-buf-read-page (page relfilenode vm-block :visibility)
      (if page
          (logand (ash (aref page byte-offset) (- bit-shift)) #b11)
          0))))

(defun map-visibilitymap-range (relfilenode start end function)
  "Visit [START, END) with one borrowed visibility page per map block."
  (loop while (< start end)
        do (multiple-value-bind (vm-block index)
               (floor start +vm-heap-blocks-per-page+)
             (let ((finish (min end (+ start (- +vm-heap-blocks-per-page+ index)))))
               (with-buf-read-page (page relfilenode vm-block :visibility)
                 (loop for block from start below finish
                       for slot of-type fixnum from index
                       do (funcall function block
                                   (if page
                                       (multiple-value-bind (byte-index byte-slot)
                                           (floor slot +vm-heap-blocks-per-byte+)
                                         (ldb (byte +vm-bits-per-heap-block+
                                                    (* +vm-bits-per-heap-block+ byte-slot))
                                              (aref page (+ +size-of-page-header+ byte-index))))
                                       0))))
               (setf start finish)))))

(defun visibilitymap-page-range-all-frozen-p (page start end)
  "Check the nonempty page-local range [START, END), excluding adjacent slots."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type fixnum start end))
  (multiple-value-bind (first-byte first-slot) (floor start +vm-heap-blocks-per-byte+)
    (multiple-value-bind (last-byte last-slot) (floor (1- end) +vm-heap-blocks-per-byte+)
      (let* ((first (+ +size-of-page-header+ first-byte))
             (last (+ +size-of-page-header+ last-byte))
             (first-mask (logand #xff (ash #xff (* +vm-bits-per-heap-block+ first-slot))))
             (last-mask (1- (ash 1 (* +vm-bits-per-heap-block+ (1+ last-slot))))))
        (flet ((complete-p (offset mask)
                 (= (logand (aref page offset) mask) mask)))
          (if (= first last)
              (complete-p first (logand first-mask last-mask))
              (and (complete-p first first-mask)
                   (complete-p last last-mask)
                   (loop for offset of-type fixnum from (1+ first) below last
                         always (= (aref page offset) #xff)))))))))

(defun visibilitymap-range-all-frozen-p (relfilenode start end)
  "Check both visibility bits for [START, END), borrowing each map page once.
Concurrent writes can clear the bits. A vacuum can still skip the sampled
all-frozen range because new XIDs cannot precede its removal horizon."
  (loop while (< start end)
        do (multiple-value-bind (vm-block index)
               (floor start +vm-heap-blocks-per-page+)
             (let* ((count (min (- end start) (- +vm-heap-blocks-per-page+ index)))
                    (finish (+ index count)))
               (with-buf-read-page (page relfilenode vm-block :visibility)
                 (unless (and page (visibilitymap-page-range-all-frozen-p page index finish))
                   (return-from visibilitymap-range-all-frozen-p nil)))
               (incf start count))))
  t)

(defun visibilitymap-count (relfilenode heap-pages)
  "Count visible and frozen pages, masking bits beyond the sampled heap."
  (let ((visible 0)
        (frozen 0)
        (end (min heap-pages (* +vm-heap-blocks-per-page+
                                (buf-nblocks relfilenode :visibility)))))
    (flet ((count-byte (bits)
             (incf visible (logcount (logand bits #x55)))
             (incf frozen (logcount (logand bits #xaa)))))
      (loop for start from 0 below end by +vm-heap-blocks-per-page+
            for vm-block from 0
            for blocks = (min (- end start) +vm-heap-blocks-per-page+)
            do (with-buf-read-page (page relfilenode vm-block :visibility)
                 (when page
                   (multiple-value-bind (bytes remainder)
                       (floor blocks +vm-heap-blocks-per-byte+)
                     (let ((last (+ +size-of-page-header+ bytes)))
                       (loop for offset from +size-of-page-header+ below last
                             do (count-byte (aref page offset)))
                       (when (plusp remainder)
                         (count-byte (ldb (byte (* +vm-bits-per-heap-block+ remainder) 0)
                                          (aref page last))))))))))
    (values visible frozen)))

(defun visibilitymap-clear (relfilenode heap-block &optional (ownership :take-ownership))
  "Clear set visibility bits without replacing absent or already clear pages.
:RECYCLE allows later batch edits to reuse the private map copy."
  (with-wal-page-batch
    (multiple-value-bind (vm-block byte-offset bit-shift)
        (visibilitymap-location heap-block)
      (let* ((mask (ash #b11 bit-shift))
             (replacement
               (with-buf-read-page (page relfilenode vm-block :visibility)
                 (when (and page (logtest mask (aref page byte-offset)))
                   (copy-seq page)))))
        (when replacement
          (setf (aref replacement byte-offset)
                (logandc2 (aref replacement byte-offset) mask))
          (buf-write relfilenode vm-block replacement :visibility ownership)))))
  (values))

(defun visibilitymap-check-status (status)
  (unless (and (<= 0 status #b11)
               (or (zerop (logand status +vm-all-frozen-bit+))
                   (not (zerop (logand status +vm-all-visible-bit+)))))
    (error "invalid visibility map status ~a" status)))

(defun visibilitymap-prepare-dirty-byte-update (node block status)
  "Prepare a byte edit only for an unborrowed resident dirty map with unchanged contributors.
Caller holds the WAL lock from this check through outer batch publication. Any
earlier exit leaves the map untouched. A spill, pending version or reader needs
the ordinary copy-on-write path."
  (visibilitymap-check-status status)
  (when (and *wal-ready* (not *wal-test-pause-at*)
             (null (current-relation-replacement node :visibility)))
    (multiple-value-bind (vm-block offset shift) (visibilitymap-location block)
      (let* ((key (wal-page-key node vm-block :visibility))
             (reference (gethash key *wal-page-cache*))
             (page (and (wal-dirty-reference-p reference) (wal-dirty-reference-page reference)))
             (xids (gethash key *wal-page-cache-xids*)))
        (when (and page (wal-dirty-reference-recyclable-p reference)
                   (not (gethash key *wal-page-batch*))
                   (eq xids (wal-page-write-contributors xids t))
                   (not (buf-page-borrowed-p page)))
          (note-wal-page-change key)
          (values page offset (dpb status (byte 2 shift) (aref page offset))))))))

(defun visibilitymap-set-status (relfilenode heap-block status &optional workspace)
  "Set the visibility bits after checking the heap page.
WORKSPACE is a private page buffer whose contents WAL copies before retaining them."
  (visibilitymap-check-status status)
  (with-wal-page-batch
    (multiple-value-bind (vm-block byte-offset bit-shift)
        (visibilitymap-location heap-block)
      (let ((page (if workspace
                      (with-buf-read-page (source relfilenode vm-block :visibility workspace)
                        (when source
                          (unless (eq source workspace)
                            (replace workspace source))
                          workspace))
                      (buf-read relfilenode vm-block :visibility))))
        (if page
            (progn
              (setf (aref page byte-offset)
                    (dpb status (byte 2 bit-shift) (aref page byte-offset)))
              (buf-write relfilenode vm-block page :visibility
                         (unless workspace :take-ownership) (not (null workspace))))
            (let ((nblocks (buf-nblocks relfilenode :visibility)))
              (when (< vm-block nblocks)
                (error "visibility map page ~a is missing" vm-block))
              ;; Earlier map pages can be absent when no heap page in their range was visible.
              ;; The WAL batch serializes extension. Explicit block numbers avoid
              ;; rescanning the growing batch to find the fork size for each page.
              (loop for map-block from nblocks to vm-block
                    do (check-for-interrupts)
                       (let ((new-page (page-init)))
                         (when (= map-block vm-block)
                           (setf (aref new-page byte-offset) (ash status bit-shift)))
                         (buf-write relfilenode map-block new-page :visibility :take-ownership))))))))
  (values))

(defun visibilitymap-stage-update (node block status workspace outer)
  "Stage a replacement or return one deferred edit for the outer publication."
  (when status
    (when outer
      (multiple-value-bind (page offset byte) (visibilitymap-prepare-dirty-byte-update node block status)
        (when page (return-from visibilitymap-stage-update (values page offset byte)))))
    (if (zerop status)
        (visibilitymap-clear node block :recycle)
        (visibilitymap-set-status node block status workspace)))
  (values))

(defmacro with-visibilitymap-page-batch ((node block status &optional workspace) &body body)
  "Publish BODY's heap writes and finish with one visibility map edit.
A false body result or NIL status skips the map edit. Nested batches
stage a full map version for subsequent reads and rollback. Only the
outer batch can defer the byte store until publication succeeds."
  (let ((outer (gensym "OUTER-")) (page (gensym "VM-PAGE-"))
                                  (offset (gensym "OFFSET-")) (byte (gensym "BYTE-")))
    `(let ((,outer (null *wal-page-batch*)) ,page ,offset ,byte)
       (with-wal-page-batch
         :on-publish (when ,page (setf (aref ,page ,offset) ,byte))
         (when (progn ,@body)
           (multiple-value-setq (,page ,offset ,byte)
             (visibilitymap-stage-update ,node ,block ,status ,workspace ,outer))
           t)))))

(defun visibilitymap-mark-visible (relfilenode heap-block &optional all-frozen)
  (visibilitymap-set-status
   relfilenode heap-block
   (if all-frozen
       (logior +vm-all-visible-bit+ +vm-all-frozen-bit+)
       +vm-all-visible-bit+)))
