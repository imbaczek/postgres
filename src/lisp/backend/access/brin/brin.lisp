;;;; brin.lisp -- Widen and summarize native BRIN ranges.

(in-package #:pg)

(defun brin-insert-batch-unlocked (index keys position stride tids)
  "Widen both finished and building summaries under the heap writer's
index lease. A building slot cannot exclude heap blocks, and its values
are merged with the heap scan before publication. An absent slot always
scans, so inserts need not create map pages. Group consecutive TIDs
by page and range. UPDATE can revisit a range later in the batch."
  (let* ((node (brin-check-meta index))
         (size (buf-nblocks node))
         (width (brin-pages-per-range index))
         (scratch (make-brin-summary)))
    (declare (dynamic-extent scratch))
    (flet ((current-range () (floor (caar tids) width)))
      (loop while tids
            for block = (brin-map-block (current-range))
            for page = (when (< block size)
                         (brin-check-page index block (buf-read node block)))
            for dirty = nil
            do (loop while (and tids (= block (brin-map-block (current-range))))
                     for range = (current-range)
                     for summary = (when page (brin-page-summary page range scratch))
                     for changed = nil
                     do (loop while (and tids (= range (current-range)))
                              do (when (and summary (brin-add-value summary (svref keys position)))
                                   (setf changed t))
                                 (incf position stride)
                                 (pop tids))
                        (when changed
                          (brin-store-summary page range summary)
                          (setf dirty t)))
               (when dirty
                 (wal-test-pause :brin-before-widening)
                 (with-index-page-update (node)
                   (buf-write node block page :main :take-ownership))
                 (wal-test-pause :brin-after-widening))))))

(defun brin-insert-unlocked (index value block offset)
  (let ((keys (vector value))
        (tids (list (cons block offset))))
    (declare (dynamic-extent keys tids))
    (brin-insert-batch-unlocked index keys 0 1 tids)))

(defun brin-edit-map (index block create-p edit)
  "Serialize a private map change with DML. EDIT returns a non-NIL
result if the page should be installed. Fill gaps with stamped pages
so summarizing a far range never creates unreadable holes."
  (let ((node (pg-index-relfilenode index)))
    (with-btree-relation-lock (node :stop-requested-p *vacuum-stop-requested-p*)
      (let* ((size (buf-nblocks (brin-check-meta index)))
             (page (cond ((< block size) (brin-check-page index block (buf-read node block)))
                         (create-p (brin-new-page index block))))
             (result (and page (funcall edit page))))
        (when result
          (with-index-page-update (node)
            (loop for i from size below block
                  do (check-for-interrupts)
                     (buf-write node i (brin-new-page index i) :main :take-ownership))
            (buf-write node block page :main :take-ownership)
            (wal-test-pause :brin-during-map-replacement)))
        (return-from brin-edit-map result))))
  ;; Only a withdrawn writer reaches here. Admission has released its
  ;; mutex, so we can publish earlier work without polling a second time.
  (stop-vacuum))

(defun brin-desummarize-range (index range)
  (brin-edit-map index (brin-map-block range) nil
                 (lambda (page)
                   (when (brin-page-summary page range)
                     (brin-store-summary page range nil)))))

(defun brin-begin-summaries (index start end)
  "Install placeholders for missing summaries in [START, END) on one
map page. The caller holds maintenance admission through publication.
A leftover BUILDING slot therefore belongs to an interrupted scan and
can be restarted. Return fresh accumulators only for ranges to scan."
  (brin-edit-map
   index (brin-map-block start) t
   (lambda (page)
     (let ((pending nil) (scratch (make-brin-summary)))
       (declare (dynamic-extent scratch))
       (loop for range from start below end
             for summary = (brin-page-summary page range scratch)
             when (or (not summary) (brin-summary-building-p summary))
               do (unless pending
                    (setf pending (make-array (- end start) :initial-element nil)))
                  (setf (svref pending (- range start)) (make-brin-summary))
                  (brin-store-summary page range (make-brin-summary :building-p t)))
       pending))))

(defun brin-finish-summaries (index start pending)
  "Reread the live map under the writer lease. Merge values inserted
after the scan passed each page, preserving changes to adjacent slots."
  (or (brin-edit-map
       index (brin-map-block start) nil
       (lambda (page)
         (loop for summary across pending for range from start
               when summary
                 do (let ((delta (brin-page-summary page range)))
                      (unless (and delta (brin-summary-building-p delta))
                        (ereport "XX001" "missing BRIN placeholder in range ~d" range))
                      (brin-store-summary page range (brin-merge-summary summary delta)))
               count summary)))
      (ereport "XX001" "missing BRIN map page for range ~d" start)))

(defstruct (brin-scan (:constructor make-brin-scan (index keys block limit size)))
  "The cursor owns at most one map image. BLOCK is the next heap block
to consider. LIMIT is the heap extent captured at scan start."
  index keys block limit size page page-block)

(defun brin-open-scan (index keys block limit)
  (make-brin-scan index keys block limit (buf-nblocks (brin-check-meta index))))

(defun brin-next-range (scan)
  "Return a half-open interval of candidate heap blocks, as in
bringetbitmap. A missing map tail is a single unfiltered interval.
The registered snapshot and the original predicate apply to every row."
  (let* ((index (brin-scan-index scan))
         (width (brin-pages-per-range index))
         (limit (brin-scan-limit scan))
         (summary (make-brin-summary)))
    (declare (dynamic-extent summary))
    (loop for start = (brin-scan-block scan)
          while (< start limit)
          for range = (floor start width)
          for block = (brin-map-block range)
          do (when (>= block (brin-scan-size scan))
               (setf (brin-scan-block scan) limit)
               (return (values start limit)))
             (unless (eql block (brin-scan-page-block scan))
               (check-for-interrupts)
               (setf (brin-scan-page-block scan) nil
                     (brin-scan-page scan)
                     (brin-check-page
                      index block (buf-read-private-page (pg-index-relfilenode index) block :main
                                                         (brin-scan-page scan)))
                     (brin-scan-page-block scan) block))
             (setf (brin-scan-block scan) (min limit (* (1+ range) width)))
             (when (brin-consistent-p (brin-page-summary (brin-scan-page scan) range summary)
                                      (brin-scan-keys scan))
               (return (values start (brin-scan-block scan)))))))

(defun brin-close-scan (scan)
  (setf (brin-scan-page scan) nil (brin-scan-page-block scan) nil))
