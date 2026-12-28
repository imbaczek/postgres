;;;; brinpage.lisp -- Fixed range map in a BRIN index's main fork.

(in-package #:pg)

(defconstant +brin-format+ #x42524901)
(defconstant +brin-meta+ #x4210)
(defconstant +brin-map+ #x4211)
(defconstant +brin-map-start+ 40)
(defconstant +brin-slot-size+ 24)
(defconstant +brin-slots-per-page+ (floor (- +blcksz+ +brin-map-start+) +brin-slot-size+))

(defconstant +brin-building+ 1)
(defconstant +brin-summarized+ 2)
(defconstant +brin-has-nulls+ 4)
(defconstant +brin-has-values+ 8)

(defun brin-map-block (range)
  (1+ (floor range +brin-slots-per-page+)))

(defun brin-slot-offset (range)
  (+ +brin-map-start+ (* +brin-slot-size+ (mod range +brin-slots-per-page+))))

(defun brin-new-page (index block)
  "Block zero is the metapage. The map contains the summaries themselves
because every supported class fits the same two signed 64-bit bounds.
Each page repeats the class, range width and block number so a misplaced
page or a mismatched catalog entry fails before any range is skipped."
  (let ((page (page-init)))
    (page-set-u16 page +pd-flags-off+ (if (zerop block) +brin-meta+ +brin-map+))
    (page-set-u32 page 24 +brin-format+)
    (page-set-u32 page 28 (pg-index-opclass index))
    (page-set-u32 page 32 (brin-pages-per-range index))
    (page-set-u32 page 36 block)
    (setf (page-lower page) (if (zerop block) +brin-map-start+ +blcksz+))
    page))

(defun brin-check-page (index block page)
  (unless (and page
               (= (page-u16 page +pd-flags-off+) (if (zerop block) +brin-meta+ +brin-map+))
               (= (page-u32 page 24) +brin-format+)
               (= (page-u32 page 28) (pg-index-opclass index))
               (= (page-u32 page 32) (brin-pages-per-range index))
               (= (page-u32 page 36) block)
               (= (page-lower page) (if (zerop block) +brin-map-start+ +blcksz+))
               (= (page-upper page) +blcksz+))
    (ereport "XX001" "invalid BRIN page ~d in relation ~d" block (pg-index-relfilenode index)))
  page)

(defun brin-check-meta (index)
  (let ((node (pg-index-relfilenode index)))
    (with-buf-read-page (page node 0)
      (brin-check-page index 0 page))
    node))

(defun brin-page-summary (page range &optional scratch)
  "Decode a checked map slot into SCRATCH or a fresh summary. Consume
SCRATCH before decoding another slot. A missing summary returns NIL
and cannot exclude any heap block."
  (let* ((offset (brin-slot-offset range))
         (flags (page-u32 page offset)))
    (unless (zerop flags)
      (let* ((low (heap-read-int8 page (+ offset 8)))
             (high (heap-read-int8 page (+ offset 16)))
             (values-p (logtest flags +brin-has-values+))
             (state (logand flags 3)))
        (unless (and (< flags 16) (or (= state +brin-building+) (= state +brin-summarized+))
                     (= (page-u32 page (+ offset 4)) range)
                     (if values-p (<= low high) (= low high 0)))
          (ereport "XX001" "invalid BRIN summary in range ~d" range))
        (let ((summary (or scratch (make-brin-summary))))
          (setf (brin-summary-building-p summary) (= state +brin-building+)
                (brin-summary-has-nulls-p summary) (logtest flags +brin-has-nulls+)
                (brin-summary-minimum summary) (and values-p low)
                (brin-summary-maximum summary) (and values-p high))
          summary)))))

(defun brin-store-summary (page range summary)
  "Replace one slot on a private page. NIL removes the summary."
  (let ((offset (brin-slot-offset range)))
    (if summary
        (let ((low (brin-summary-minimum summary)))
          (page-set-u32 page offset
                        (logior (if (brin-summary-building-p summary) +brin-building+ +brin-summarized+)
                                (if (brin-summary-has-nulls-p summary) +brin-has-nulls+ 0)
                                (if low +brin-has-values+ 0)))
          (page-set-u32 page (+ offset 4) range)
          (page-set-u64 page (+ offset 8) (or low 0))
          (page-set-u64 page (+ offset 16) (or (brin-summary-maximum summary) 0)))
        (fill page 0 :start offset :end (+ offset +brin-slot-size+))))
  page)

(defun brin-init (index)
  "An ordinary empty build and TRUNCATE leave a summarized first range,
as does the final form_and_insert_tuple call in brinbuild."
  (with-new-index-pages (node index)
    (buf-write node 0 (brin-new-page index 0) :main :take-ownership)
    (let ((page (brin-new-page index 1)))
      (brin-store-summary page 0 (make-brin-summary))
      (buf-write node 1 page :main :take-ownership))))

(defun brin-read-summary (index range)
  "Read under an index lease. New heap ranges can lie beyond the map."
  (let ((node (pg-index-relfilenode index))
        (block (brin-map-block range)))
    (when (< block (buf-nblocks node))
      (with-buf-read-page (page node block)
        (brin-page-summary (brin-check-page index block page) range)))))
