;;;; exec_scan_iterator.lisp -- Build physical sequential, index and bitmap scan iterators.

(in-package #:pg)

(defvar *lateral-outer-environment* nil)

(defun direct-single-column-layout-p (columns)
  "Direct readers treat a missing first attribute as NULL. A non-NULL ADD
COLUMN default needs ordinary deformation to supply the catalog value."
  (and (= (length columns) 1)
       (not (pg-column-dropped-p (aref columns 0)))
       (eq (pg-column-missing-value (aref columns 0)) +null+)))

(defun single-int4-scan-layout-p (columns)
  (and (direct-single-column-layout-p columns)
       (eq (pg-column-type (aref columns 0)) :int4)
       (= (column-align (aref columns 0)) 4)))

(defun inline-filter-type-p (type)
  (member type '(:text :varchar :jsonb :int2-array :int4-array :int8-array :uuid-array)))

(defun make-scan-span-page-predicate (columns filter-slot span-compare values-mode fixed-layout)
  (when (and span-compare (< filter-slot (length columns)))
    (let ((type (pg-column-type (aref columns filter-slot))))
      (cond ((and (inline-filter-type-p type) (member values-mode '(:inline :toast-count)))
             (make-inline-varlena-page-predicate columns filter-slot span-compare))
            ((and (eq type :uuid) fixed-layout)
             (make-fixed-uuid-page-predicate fixed-layout filter-slot span-compare))))))

(defun select-scan-values-mode (table columns demand filter-slot
                                count-only-p toast-count-p key-slot)
  "Choose a decoder for scans that need neither origins nor TOAST slice context."
  (cond ((single-int4-scan-layout-p columns) :int4)
        ((and count-only-p toast-count-p (pg-class-toast table)
              (< filter-slot (length columns))
              (notany #'pg-column-dropped-p columns)
              (inline-filter-type-p (pg-column-type (aref columns filter-slot))))
         :toast-count)
        ((and (not (pg-class-toast table)) (notany #'pg-column-dropped-p columns))
         (if (some (lambda (column) (heap-varlena-type-p (pg-column-type column))) columns)
             (when (or (not demand) count-only-p key-slot) :inline)
             :fixed))))

(defun make-select-scan-page-predicate (columns values-mode fixed-layout filter-slot
                                        pattern-slot span-compare cutoff)
  "Prefer the scan's filter predicate to a Top-N cutoff."
  (or (if pattern-slot
          (when (and span-compare (member values-mode '(:inline :toast-count)))
            (make-inline-text-pair-predicate columns filter-slot pattern-slot span-compare))
          (make-scan-span-page-predicate columns filter-slot span-compare values-mode fixed-layout))
      (let ((reject-row-p (case values-mode
                            (:inline (make-top-n-text-rejector columns cutoff))
                            (:fixed (make-top-n-uuid-rejector columns fixed-layout cutoff)))))
        (when reject-row-p
          (make-adaptive-page-rejector reject-row-p)))))

(defun make-select-slot-materializer (table snapshot slot pattern-slot)
  "Fetch external values only for a projected column or scan filter operands."
  (let ((demand (if pattern-slot
                    (list table (1+ slot) (1+ pattern-slot))
                    (list table (1+ slot)))))
    (lambda (row)
      (materialize-select-row table row snapshot nil :demand demand))))

(defun top-n-reusable-key (columns scratch)
  "Identify a key whose decoded value can follow the scratch row's ownership.
Exclude missing values from ADD COLUMN because they belong to the catalog."
  (let* ((cutoff (cdr scratch))
         (slot (and cutoff (top-n-key-cutoff-slot cutoff))))
    (when (and slot (< -1 slot (length columns))
               (eq (pg-column-missing-value (aref columns slot)) +null+)
               (member (pg-column-type (aref columns slot)) '(:text :varchar :uuid)))
      cutoff)))

(defun make-heap-hash-page-predicate (columns layout probe destination)
  "Check one visible fixed key before decoding the payload. Only absent
buckets reject rows. Every candidate still goes through ordinary join
qualification. A spilled build never publishes a table.
Return a decoded integer hit to avoid loading and boxing its key twice.
UUIDs are hashed in place and still need normal decoding on a hit."
  (when (and layout probe)
    (let* ((slot (hash-probe-key-slot probe))
           (attribute (aref (cdr layout) slot))
           (offset (car attribute))
           (uuid-p (eq (pg-column-type (aref columns slot)) :uuid)))
      (when (or uuid-p (scan-integer-column-p columns slot))
        (lambda (page start limit infomask)
          (let ((table (hash-probe-key-table probe)))
            (when (and table (canonical-fixed-heap-row-p page start limit infomask layout))
              (let* ((at (+ start offset))
                     (key (unless uuid-p (funcall (cdr attribute) page at)))
                     (value-hash (if uuid-p
                                     (analyze-byte-vector-content-hash page at (+ at +sql-uuid-size+))
                                     (sxhash key)))
                     (chain (hash-join-chain table (combine-join-hash 0 value-hash))))
                (setf (hash-probe-key-chain probe) chain)
                (cond ((not chain) (values nil t))
                      (uuid-p (values nil nil))
                      (t (values t t (decode-canonical-fixed-heap-row page start layout slot key destination))))))))))))

(defun make-scan-fixed-layout (columns scratch cutoff &optional probe-key)
  "Install a UUID reader only on this scan's private layout."
  (let ((layout (make-fixed-heap-row-layout columns)))
    (when (and layout cutoff)
      (let ((slot (top-n-key-cutoff-slot cutoff)))
        (when (eq (pg-column-type (aref columns slot)) :uuid)
          (setf (cdr (aref (cdr layout) slot))
                (lambda (page offset)
                  (sql-uuid-from-octets page offset
                                        (when (active-top-n-reuse-slot cutoff)
                                          (aref (car scratch) slot))))))))
    ;; A hash probe relinquishes its scratch datum before a match can escape.
    ;; Keep this independent of the destination row and any missing value
    ;; supplied by deformation of an older tuple.
    (when (and layout probe-key)
      (let ((slot (hash-probe-key-slot probe-key)))
        (when (eq (pg-column-type (aref columns slot)) :uuid)
          (setf (cdr (aref (cdr layout) slot))
                (lambda (page offset)
                  (setf (hash-probe-key-scratch probe-key) (sql-uuid-from-octets page offset (hash-probe-key-scratch probe-key))))))))
    layout))

(defstruct count-join-probe
  "Publish COUNTS to the outer scan only after a complete inner pass.
COLLECT is :BOUNDS on the first pass, a frequency vector on the second
when affordable, and NIL once lookup or ordinary replay is selected."
  slot counts minimum maximum (collect :bounds))

(defun select-scan-row-scratch (columns mode scratch ephemeral-slot reuse-row-p)
  "A borrowing consumer needs only a fresh vector, with no mutable keys.
Caller-supplied storage can also carry a Top-N cutoff, so keep its existing
layout restrictions unless the consumer requested a single ephemeral slot."
  (cond (reuse-row-p (list (make-array (length columns) :initial-element +null+)))
        ((and (or ephemeral-slot (member mode '(:fixed :inline)))
              (eql (length (car scratch)) (length columns)))
         scratch)))

(defun scan-needs-varlena-attribute-p (table demand)
  "Decode a canonical inline value only when the scan needs its column.
NIL requests the full row. Leave demands for other tables to materialization."
  (or (null demand)
      (and (eq (car demand) table)
           (let ((slot (canonical-varlena-slot (pg-class-columns table))))
             (and slot (member (1+ slot) (cdr demand)))))))

(defun make-scan-slot-reader (columns row slot octet-slots prefix-layout)
  "Fill a borrowed slot or fixed prefix. The ordinary fixed-row decoder
requires the physical column count to equal the number of decoded slots."
  (cond ((and slot (member slot octet-slots)) (make-inline-octet-column-reader columns slot row))
        (slot (make-fixed-slot-reader columns slot row))
        (prefix-layout
         (let ((width (length columns))
               (slots (cdr prefix-layout)))
           (declare (type simple-vector slots))
           (lambda (page start limit infomask)
             (declare (inline page-u16))
             (when (and (canonical-inline-heap-row-p page start limit infomask width)
                        (<= (+ start (car prefix-layout)) limit))
               (fill-fixed-heap-row row page start slots 0 (length slots))
               row))))))

(defun prepare-scan-rejector (columns values-mode fixed-layout page-predicate scratch)
  "Set up top-N rejection and its retained-item bound on the same scan layout."
  (let* ((cutoff (cdr scratch))
         (reject (unless page-predicate (make-top-n-integer-rejector columns fixed-layout cutoff))))
    (when (and cutoff (or fixed-layout (eq values-mode :inline)))
      (setf (top-n-key-cutoff-item-size-bound cutoff)
            (top-n-item-size-bound columns (top-n-key-cutoff-slot cutoff))))
    (when reject (make-adaptive-page-rejector reject))))

(defun make-select-heap-block-source (table block-path)
  "Capture the extent once at first pull. A range cursor bounds physical
read-ahead at the end of each selected interval."
  (let* ((size (buf-nblocks (pg-class-relfilenode table)))
         (window (make-sequential-scan-window size))
         (cache (when (> size 1) (make-clog-terminal-status-cache))))
    (if block-path
        (multiple-value-bind (next close) (make-index-block-puller block-path size window)
          (values next close window cache))
        (let ((block 0))
          (values (lambda () (when (< block size) (prog1 block (incf block))))
                  nil window cache)))))

(defun make-sequential-select-scan-iterator (node relations relation
                                             &key block-path filter-slot accept-value count-only-p span-compare
                                               key-slot scratch toast-count-p pattern-slot ephemeral-slot
                                               rejector text-sample page-count reuse-row-p prefix-layout probe-key wire-text-receiver)
  ;; An ephemeral row belongs to a consumer that finishes reading it and
  ;; its TOAST context before advancing.
  (let* ((table (getf relation :table))
         (presence (table-row-presence (ensure-select-source-identity relation) table))
         (source (getf relation :row-source))
         (placement (make-select-scan-row-placement relations relation))
         (next-block nil) (close-blocks nil) (rows nil) (page-reader nil) (move-reader nil) (initialized nil)
         (scan-window nil)
         (terminal-status-cache nil)
         (page-handle (make-buf-page-handle))
         (snapshot *current-snapshot*)
         (capture-p *datum-origin-capture*)
         (demand *select-toast-demand*)
         (slice-plan *select-toast-slice-plan*)
         (count-plan (and (eq table (car slice-plan)) slice-plan))
         (octet-slots (and count-plan (select-toast-inline-count-slots :octets count-plan)))
         (character-slots (and count-plan (not capture-p) (select-toast-inline-count-slots :characters count-plan)))
         (columns (and table (pg-class-columns table)))
         (key-slot (and (scan-integer-column-p columns key-slot) key-slot))
         (values-mode (unless (or capture-p slice-plan)
                        (select-scan-values-mode table columns demand filter-slot count-only-p
                                                 (and accept-value (or span-compare toast-count-p pattern-slot))
                                                 key-slot)))
         (always-materialize-p (and (not values-mode) (or capture-p (some #'pg-column-dropped-p columns))))
         (materialize-filter-row
           (when (eq values-mode :toast-count)
             (make-select-slot-materializer table snapshot filter-slot pattern-slot)))
         (scratch (and (not placement) (not source)
                       (select-scan-row-scratch columns values-mode scratch ephemeral-slot
                                                (and reuse-row-p (not capture-p) (not slice-plan)))))
         (reuse-key (top-n-reusable-key columns scratch))
         (fixed-layout (when (eq values-mode :fixed)
                         (make-scan-fixed-layout columns scratch reuse-key probe-key)))
         (slot-reader (when (and scratch (not (eq values-mode :int4)))
                        (make-scan-slot-reader columns (car scratch) ephemeral-slot octet-slots prefix-layout)))
         (canonical-reader
           (when (and (not count-only-p) (not accept-value)
                      (not capture-p) (not source) (not slice-plan) (scan-needs-varlena-attribute-p table demand))
             (make-canonical-heap-row-reader columns nil :varlena-only-p t :reuse-key reuse-key
                                                         :text-sample text-sample :wire-text-receiver wire-text-receiver)))
         (page-predicate
           (or rejector (and (not placement) (make-heap-hash-page-predicate columns fixed-layout probe-key (car scratch)))
               (make-select-scan-page-predicate columns values-mode fixed-layout filter-slot
                                                pattern-slot span-compare (cdr scratch))))
         (integer-rejector (prepare-scan-rejector columns values-mode fixed-layout page-predicate scratch))
         (key-projection
           (or (when (and page-predicate (eq values-mode :inline))
                 (make-inline-text-key-reader columns filter-slot key-slot))
               key-slot)))
    (when (or (and rejector placement)
              (and accept-value
                   (not (and (or fixed-layout page-predicate (and count-only-p (member values-mode '(:inline :toast-count))))
                             (not placement) (not source)
                             (< filter-slot (length columns))
                             (or (null pattern-slot)
                                 (< pattern-slot (length columns)))))))
      (return-from make-sequential-select-scan-iterator nil))
    (make-sql-iterator
     (lambda ()
       (unless initialized
         (setf initialized t)
         (if source (setf rows (funcall source))
             (multiple-value-setq (next-block close-blocks scan-window terminal-status-cache)
               (make-select-heap-block-source table block-path))))
       (loop
         (when rows
           (check-for-interrupts)
           (let ((row (pop rows)))
             (return (placed-scan-row placement row nil presence))))
         (when page-reader
           (multiple-value-bind (values present physical-compressed may-have-external-values-p) (funcall page-reader)
             (when present
               (when count-only-p (return (values values t)))
               (when (or values-mode (not (or always-materialize-p may-have-external-values-p)))
                 (return (placed-scan-row placement values nil presence)))
               (let* ((*datum-origin-capture* capture-p)
                      (toast-context (and slice-plan
                                          (select-row-toast-slice-context slice-plan table values snapshot))))
                 (multiple-value-bind (row origins)
                     (materialize-select-row table values snapshot physical-compressed :demand demand)
                   (return (placed-scan-row placement row origins presence toast-context)))))
             (setf page-reader nil)
             (buf-release-page page-handle)))
         ;; The page reader checks each line pointer before decoding it.
         ;; Check again only when leaving that reader or fetching another page.
         (check-for-interrupts)
         (let* ((current (or (and next-block (funcall next-block)) (return (values nil nil))))
                (page (buf-acquire-scan-page page-handle (pg-class-relfilenode table) current scan-window)))
           (when page
             (when page-count
               (let ((matches (funcall page-count page)))
                 (when matches
                   (buf-release-page page-handle)
                   (return (values matches t)))))
             (let ((predicate (or page-predicate
                                  (and integer-rejector (top-n-key-cutoff-rejected-p (cdr scratch)) integer-rejector)))
                   (slots (wire-text-slots-for-scan node)))
               (if move-reader
                   (setf page-reader (funcall move-reader page predicate slots))
                   (multiple-value-setq (page-reader move-reader)
                     (make-visible-heap-page-reader page columns snapshot values-mode fixed-layout filter-slot accept-value
                                                    count-only-p predicate key-projection scratch materialize-filter-row pattern-slot octet-slots slots
                                                    (and scratch ephemeral-slot) slot-reader terminal-status-cache canonical-reader reuse-key character-slots))))))))
     nil
     (lambda ()
       (when close-blocks (funcall close-blocks))
       (setf rows nil page-reader nil move-reader nil scan-window nil terminal-status-cache nil)
       (buf-release-page page-handle)))))

(defun make-partition-heap-iterator (node relations relation &key count-only-p block-path)
  "Decode in leaf order before the row placer remaps columns.
Projection and slice demands use parent attribute numbers."
  (let ((*select-toast-demand* nil)
        (*select-toast-slice-plan* nil)
        (*select-wire-text-demand* nil))
    (make-sequential-select-scan-iterator node relations relation
                                          :count-only-p count-only-p :block-path block-path)))

(defun index-only-instrumentation (node)
  "Accumulate work across loops of this physical scan only."
  (when (and *query-plan-instrumentation-p* *cte-active-plan*
             (eq (first node) :index-only-scan))
    (let ((metadata (gethash node (query-plan-metadata *cte-active-plan*))))
      (when metadata
        (or (plan-node-metadata-index-only-stats metadata)
            (setf (plan-node-metadata-index-only-stats metadata) (make-index-only-stats)))))))

(defun make-physical-index-iterator (node relations relation &key scratch ephemeral-slot rejector project-visible return-layout)
  "Capture the outer environment before later rows can change the index key.
Only a complete PROJECT-VISIBLE can bypass row decoding for a residual filter."
  (let* ((table (getf relation :table))
         (path (physical-scan-path node relation))
         (block-path (and (block-range-index-p (select-scan-path-index path)) path))
         (destination (and scratch (not (getf relation :join-order-base))
                           (not (getf relation :row-source))
                           (= (length (car scratch)) (length (pg-class-columns table)))
                           (car scratch))))
    (when (or block-path (gin-heap-fallback-required-p path))
      ;; A fused TID projection cannot run on whole pages. Decline the
      ;; shortcut so its caller keeps the ordinary filter and projection.
      (return-from make-physical-index-iterator
        (unless project-visible
          (if (getf relation :partition-slots)
              (make-partition-heap-iterator node relations relation :block-path block-path)
              (make-sequential-select-scan-iterator node relations relation :block-path block-path
                                                                            :rejector rejector :scratch scratch
                                                                            :ephemeral-slot ephemeral-slot)))))
    (make-select-index-scan-iterator
     table path *current-snapshot* relation relations
     (copy-query-sort-value *lateral-outer-environment*)
     *datum-origin-capture* *select-toast-demand* (wire-text-slots-for-scan node)
     :index-only-stats (index-only-instrumentation node) :return-layout return-layout
     :restart-pair (and (eq (first node) :index-scan)
                        (eq node (car *portal-index-restart*)) (cdr *portal-index-restart*))
     :row-destination destination :rejector rejector :project-visible project-visible
     :only-slot (and destination (null (rest relations)) (not *datum-origin-capture*) ephemeral-slot))))

(defun make-bitmap-heap-iterator (node relations relation &optional scratch)
  "Own one finished bitmap and at most one borrowed heap page. Preserve
the same TOAST provenance, partition slot mapping and presence as IndexScan."
  (let* ((table (getf relation :table))
         (path (physical-scan-path node relation))
         (columns (pg-class-columns table))
         (snapshot *current-snapshot*)
         (environment (copy-query-sort-value *lateral-outer-environment*))
         (capture-p *datum-origin-capture*)
         (demand (unless (getf relation :partition-slots) *select-toast-demand*))
         (presence (vector (ensure-select-source-identity relation)))
         (placement (make-select-scan-row-placement relations relation))
         (destination (and scratch (not placement) (not capture-p)
                           (= (length (car scratch)) (length columns)) (car scratch)))
         (wire (unless (getf relation :partition-slots) (wire-text-slots-for-scan node)))
         (reader (index-scan-row-reader columns destination nil capture-p wire))
         (metadata-map (and *query-plan-instrumentation-p* *cte-active-plan*
                            (query-plan-metadata *cte-active-plan*)))
         (metadata (and metadata-map (gethash node metadata-map)))
         (stats (when metadata
                  (or (plan-node-metadata-bitmap-stats metadata)
                      (setf (plan-node-metadata-bitmap-stats metadata) (make-bitmap-scan-stats)))))
         (scan nil))
    (make-sql-iterator
     (lambda ()
       (unless scan
         (setf scan (open-bitmap-heap table path snapshot environment (effective-query-work-memory-bytes)
                                      stats (fourth node) (when stats (bitmap-input-observer metadata-map)))))
       (multiple-value-bind (page offset length infomask) (bitmap-heap-next scan)
         (when page
           (let ((*datum-origin-capture* capture-p))
             (multiple-value-bind (row origins)
                 (decode-visible-index-row page offset (+ offset length) infomask table columns snapshot reader
                                           :destination destination :demand demand :wire-text-slots wire)
               (placed-scan-row placement row origins presence))))))
     nil (lambda () (close-bitmap-heap scan)))))

(defun make-select-scan-iterator (node relations &optional filter-slot accept-value count-only-p span-compare key-slot scratch toast-count-p pattern-slot ephemeral-slot)
  "Initialize only the chosen scan."
  (let ((relation (physical-scan-relation node relations)))
    (ecase (first node)
      (:bitmap-heap-scan
       (unless accept-value (make-bitmap-heap-iterator node relations relation scratch)))
      ((:index-scan :index-only-scan)
       (unless accept-value
         (make-physical-index-iterator node relations relation :scratch scratch :ephemeral-slot ephemeral-slot)))
      (:seq-scan
       (if (getf relation :partition-slots)
           (unless accept-value
             (make-partition-heap-iterator node relations relation :count-only-p count-only-p))
           (make-sequential-select-scan-iterator
            node relations relation :filter-slot filter-slot :accept-value accept-value
                                    :count-only-p count-only-p :span-compare span-compare :key-slot key-slot
                                    :scratch scratch :toast-count-p toast-count-p :pattern-slot pattern-slot
                                    :ephemeral-slot ephemeral-slot))))))
