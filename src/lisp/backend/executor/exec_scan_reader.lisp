;;;; exec_scan_reader.lisp -- Read and reject visible heap tuples in place.

(in-package #:pg)

(defun signed-scan-datum-type-p (type)
  "These fixed-width SQL types use signed integer storage and comparison.
This is a representation check only. Temporal comparisons still require
matching SQL types before binding the predicate."
  (member type '(:int2 :int4 :int8 :date :time :timestamp :timestamptz)))

(defun scan-integer-column-p (columns slot)
  (and slot (< -1 slot (length columns))
       (member (pg-column-type (aref columns slot)) '(:int2 :int4 :int8))))

(defun fixed-integer-column-offset (columns slot)
  "Locate a signed integer key in a canonical fixed prefix."
  (let ((prefix (and slot (< -1 slot (length columns))
                     (signed-scan-datum-type-p (pg-column-type (aref columns slot)))
                     (heap-fixed-prefix-end columns slot))))
    (when prefix (align-up prefix (column-align (aref columns slot))))))

(defun make-inline-integer-reader (columns varlena-slot key-slot)
  "Read an integer in a canonical fixed prefix or after one tested inline varlena field."
  (when (and key-slot (< -1 key-slot (length columns))
             (signed-scan-datum-type-p (pg-column-type (aref columns key-slot))))
    (let* ((column (aref columns key-slot))
           (reader (fixed-heap-column-reader column))
           (width (column-fixed-size column))
           (varlena-prefix (when varlena-slot (heap-fixed-prefix-end columns varlena-slot))))
      (when (or (null varlena-slot) varlena-prefix)
        (cond
          ((or (null varlena-slot) (< key-slot varlena-slot))
           (let ((offset (fixed-integer-column-offset columns key-slot)))
             (when offset
               (lambda (page start limit)
                 (read-inline-heap-fixed page (+ start offset) limit reader width)))))
          ((> key-slot varlena-slot)
           (let* ((aligned (align-up varlena-prefix (column-align (aref columns varlena-slot))))
                  (max-alignment (maxalign 1))
                  (offsets
                    (coerce
                     (loop for remainder below max-alignment
                           for prefix = (heap-fixed-prefix-end columns key-slot (1+ varlena-slot) remainder)
                           unless prefix return nil
                             collect (- (align-up prefix (column-align column)) remainder))
                     'simple-vector)))
             (when (plusp (length offsets))
               (lambda (page start limit)
                 (let* ((cursor (inline-varlena-field-cursor page start limit varlena-prefix aligned))
                        (end (nth-value 1 (heap-inline-varlena-range page cursor limit)))
                        (offset (+ end (svref offsets (mod (- end start) max-alignment)))))
                   (read-inline-heap-fixed page offset limit reader width)))))))))))

(defun make-inline-text-key-reader (columns text-slot key-slot)
  "Project a sparse join row for an accepted inline text predicate."
  (let ((read-key (make-inline-integer-reader columns text-slot key-slot)))
    (when read-key
      (lambda (page start limit)
        (let ((row (make-array (length columns) :initial-element +null+)))
          (setf (aref row key-slot) (funcall read-key page start limit))
          row)))))

(defvar *canonical-fetch-span-writer* nil
  "Optional synchronous consumer for an inline wire-only FETCH field.")

(declaim (inline active-top-n-reuse-slot))

(defun active-top-n-reuse-slot (cutoff)
  "An eligible scan can reuse the scratch key only while its heap is full.
A spill clears the cutoff before run buffering can retain shallow copies."
  (when (and cutoff (top-n-key-cutoff-value cutoff))
    (top-n-key-cutoff-slot cutoff)))

(defun utf8-prefix-boundary (literal prefix)
  "Round a byte prefix of valid UTF-8 down to a whole scalar."
  (loop while (and (< 0 prefix (length literal))
                   (<= #x80 (aref literal prefix) #xbf))
        do (decf prefix))
  prefix)

#+(or x86-64 arm64)
(defun make-scan-text-reader (&optional borrow-p)
  "Keep one private sample of a multibyte column for the life of a scan.
Unlike BYTES->STRING alone this can copy a shared decoded prefix. With
BORROW-P the caller must finish reading the string before the next pull
and never modify it. Never retain a page. Report malformed input through
the ordinary decoder against the complete value."
  (let ((sample nil) (decoded nil) (scratch nil)
                     (last-match 0) (prefix 0) (count 0))
    (declare (type fixnum last-match prefix count))
    (lambda (page begin end)
      (declare (type (simple-array (unsigned-byte 8) (*)) page)
               (type fixnum begin end)
               (optimize (speed 3) (safety 1)))
      (let ((size (- end begin)))
        (block read-field
          (when (and sample (<= 0 begin end (length page)) (<= 64 size #xffff))
            (let ((matched (equal-packed-word-prefix sample page begin (min size (length sample)))))
              (when (>= matched 64)
                ;; On consecutive matches of the same words, scratch already
                ;; contains the validated prefix up to a whole scalar.
                (unless (= matched last-match)
                  (setf prefix (utf8-prefix-boundary sample matched)
                        count (%utf8-span-scalar-count sample 0 prefix)))
                (let* ((suffix (+ begin prefix))
                       (chars (+ count (%utf8-span-scalar-count page suffix end)))
                       (output (if (and (typep scratch '(simple-array character (*)))
                                        (= (length scratch) chars))
                                   scratch (make-string chars :element-type 'character))))
                  (unless (and (eq output scratch) (= matched last-match))
                    (replace output decoded :end2 count))
                  (when (%walk-short-utf8-octets page suffix end output count)
                    (when borrow-p (setf scratch output last-match matched))
                    (return-from read-field output))))))
          (setf last-match 0)
          ;; Only a fully validated sample can justify skipping bytes.
          (let ((value
                  (or (when (and (null sample) (<= 0 begin end (length page))
                                 (<= 64 size 1024) (not (%octet-span-ascii-p page begin (+ begin 64))))
                        (let ((text (%decode-utf8-span page begin end)))
                          (when text
                            (setf decoded (copy-seq text) sample (subseq page begin end))
                            text)))
                      (bytes->string page :start begin :end end :compact-ascii-p t :reuse scratch))))
            (when borrow-p (setf scratch value))
            value))))))

#+(or x86-64 arm64)
(defun make-probe-text-reader (sample)
  "Keep the validated octets alongside the borrowed string for index
encoding and heap comparison. Copy before releasing the outer page."
  (let ((read-field (make-scan-text-reader t)))
    (lambda (page begin end)
      (setf (heap-text-sample-value sample) nil)
      (let* ((value (funcall read-field page begin end))
             (octets (index-key-buffer (- end begin) (heap-text-sample-octets sample))))
        (replace octets page :start2 begin :end2 end)
        (setf (heap-text-sample-octets sample) octets
              (heap-text-sample-value sample) value)))))

(defun make-fixed-heap-suffix-reader (columns first)
  "Bind readers after a plain varlena. Fixed row layouts assume constant
offsets, but these fields align relative to the actual inline datum end."
  (let* ((count (length columns))
         (readers (map 'vector #'fixed-heap-column-reader (subseq columns first))))
    (when (every #'identity readers)
      (lambda (page start end limit row)
        (declare (type fixnum start end limit))
        (loop with cursor = (- end start)
              for slot from first below count
              for column = (aref columns slot)
              for reader across readers
              for offset = (align-up cursor (column-align column))
              do (setf cursor (+ offset (column-fixed-size column)))
                 (when (> (+ start cursor) limit)
                   (ereport "XX001" "truncated heap attribute"))
                 (setf (aref row slot) (funcall reader page (+ start offset))))))))

(defun canonical-varlena-slot (columns)
  "Find the candidate inline field. Layout construction checks that every
other field has a fixed reader."
  (position-if (lambda (column)
                 (member (pg-column-type column) '(:bytea :text :varchar)))
               columns))

(defun make-canonical-heap-row-reader (columns wire-text-slots &key varlena-only-p reuse-key text-sample
                                                                 wire-text-receiver)
  "Prepare a reader for canonical fixed rows or one plain varlena among fixed fields.
Return NIL on other layouts. The varlena path expects a simple octet vector.
No payload references the source page. TEXT-SAMPLE permits overwriting
plain text after its immediate consumer advances. WIRE-TEXT-RECEIVER
consumes validated inline text for a terminal scan.
The caller supplies the current destination on each read to allow row ownership
to transfer to a consumer between reads. A NIL destination allocates the row."
  (let* ((count (length columns))
         (slot (canonical-varlena-slot columns))
         (varlena-type (and slot (pg-column-type (aref columns slot))))
         (suffix-p (and slot (< (1+ slot) count)))
         ;; Index probes with a middle text field use the generic decoder's
         ;; matching-heap-text to borrow an equal outer key.
         (suffix (and suffix-p varlena-only-p (make-fixed-heap-suffix-reader columns (1+ slot))))
         (layout (and (or (not suffix-p) suffix) (or varlena-type (not varlena-only-p))
                      (notany #'pg-column-dropped-p columns)
                      (make-fixed-heap-row-layout (if varlena-type (subseq columns 0 slot) columns)))))
    (when layout
      (if (not varlena-type)
          (lambda (page start limit infomask destination)
            (decode-fixed-heap-row page start limit infomask layout destination))
          (let ((alignment (heap-varlena-alignment varlena-type))
                (wire-text-p (or wire-text-receiver (member slot wire-text-slots)))
                (scan-reader #+(or x86-64 arm64)
                             (and varlena-only-p (not reuse-key) (not wire-text-slots) (not wire-text-receiver)
                                  (not (eq varlena-type :bytea)) (if text-sample (make-probe-text-reader text-sample) (make-scan-text-reader)))
                             #-(or x86-64 arm64) nil)
                (reuse (and reuse-key (eql slot (top-n-key-cutoff-slot reuse-key)) reuse-key)))
            (lambda (page start limit infomask destination)
              (declare (optimize (speed 3))
                       #+sbcl (inline heap-inline-varlena-range))
              (when (and (typep page '(simple-array (unsigned-byte 8) (*)))
                         (typep start 'fixnum) (typep limit 'fixnum)
                         (canonical-inline-heap-row-p page start limit infomask count))
                (let ((cursor (+ start (car layout))))
                  (unless (and (< cursor limit) (not (zerop (aref page cursor))))
                    (setf cursor (+ start (align-up (car layout) alignment))))
                  (when (and (< cursor limit)
                             (/= 1 (aref page cursor))
                             (/= 2 (logand 3 (aref page cursor))))
                    (multiple-value-bind (begin end) (heap-inline-varlena-range page cursor limit)
                      (let ((row (or destination (make-array count))))
                        (fill-fixed-heap-row row page start (cdr layout) 0 slot)
                        (when suffix (funcall suffix page start end limit row))
                        (setf (aref row slot)
                              (if (eq varlena-type :bytea)
                                  (subseq page begin end)
                                  (or (and wire-text-p
                                           (copy-validated-utf8-span
                                            page begin end (or wire-text-receiver *canonical-fetch-span-writer*)))
                                      (and scan-reader (funcall scan-reader page begin end))
                                      (bytes->string page :start begin :end end :compact-ascii-p t
                                                          :reuse (when (active-top-n-reuse-slot reuse)
                                                                   (aref row slot))))))
                        row)))))))))))

(defun make-inline-octet-column-reader (columns slot row)
  "Read the raw length of one inline value after a fixed prefix, or fall back."
  (let* ((prefix (heap-fixed-prefix-end columns slot))
         (natts (length columns))
         (aligned (when prefix (align-up prefix (column-align (aref columns slot))))))
    (when prefix
      (lambda (page start limit infomask)
        (declare (type (vector (unsigned-byte 8)) page)
                 (type fixnum start limit infomask)
                 #+sbcl (inline heap-varlena-physical-end-and-raw-size heap-inline-varlena-range))
        (when (canonical-inline-heap-row-p page start limit infomask natts)
          (let ((cursor (inline-varlena-field-cursor page start limit prefix aligned)))
            (when (and (< cursor limit) (/= (aref page cursor) 1))
              (multiple-value-bind (end raw-size)
                  (heap-varlena-physical-end-and-raw-size page cursor limit)
                (declare (ignore end))
                (setf (aref row slot) (heap-inline-octet-count-for-size (- raw-size 4)))
                row))))))))

(defun make-fixed-slot-reader (columns slot &optional row)
  "Read one demanded fixed field without decoding its neighbors or an unused
varlena tail. Sequential scans bind ROW here. Index scans supply their
destination on each pull. Defer NULLs and older layouts to tuple deformation."
  (when (and slot (< -1 slot (length columns)) (notany #'pg-column-dropped-p columns))
    (let* ((column (aref columns slot))
           (reader (fixed-heap-column-reader column))
           (prefix (and reader (heap-fixed-prefix-end columns slot))))
      (when prefix
        (let* ((width (length columns))
               (offset (align-up prefix (column-align column)))
               (end (+ offset (column-fixed-size column))))
          (lambda (page start limit infomask &optional (destination row))
            (when (canonical-inline-heap-row-p page start limit infomask width)
              (unless (<= (+ start end) limit)
                (ereport "XX001" "truncated heap attribute"))
              (setf (aref destination slot) (funcall reader page (+ start offset)))
              destination)))))))

(defstruct (text-span-comparison (:constructor make-text-span-comparison (compare)))
  "A scalar comparison that accepts validated UTF-8. Other text predicates
such as regex programs and Top-N cutoffs require ASCII."
  (compare nil :type function :read-only t))

(defun make-inline-varlena-page-predicate (columns slot constant-compare)
  "Locate an inline varlena predicate after a fixed-width prefix in canonical rows."
  (let* ((utf8-p (text-span-comparison-p constant-compare))
         (compare (if utf8-p (text-span-comparison-compare constant-compare) constant-compare))
         (prefix (heap-fixed-prefix-end columns slot))
         (natts (length columns))
         (alignment (column-align (aref columns slot)))
         (text-p (member (pg-column-type (aref columns slot)) '(:text :varchar))))
    (when (and (not prefix) (eq (pg-column-type (aref columns slot)) :jsonb))
      (return-from make-inline-varlena-page-predicate (make-inline-value-reader columns slot compare)))
    (when prefix
      (let ((aligned (align-up prefix alignment)))
        (declare (type fixnum prefix aligned natts))
        (lambda (page start limit infomask)
          (declare (type (simple-array (unsigned-byte 8) (*)) page)
                   (type fixnum start limit infomask)
                   (inline page-u16 page-u32 heap-inline-varlena-range)
                   (optimize (speed 3)))
          (when (canonical-inline-heap-row-p page start limit infomask natts)
            (multiple-value-bind (first end)
                (heap-inline-varlena-range
                 page (inline-varlena-field-cursor page start limit prefix aligned)
                 limit t)
              (when first
                (cond (utf8-p (funcall compare page first end))
                      ((or (not text-p) (%octet-span-ascii-p page first end))
                       (values (funcall compare page first end) t)))))))))))

(defun make-inline-text-pair-predicate (columns subject-slot pattern-slot compare)
  "Locate adjacent inline text operands after a fixed-width tuple prefix."
  (let* ((slot (min subject-slot pattern-slot))
         (next-slot (max subject-slot pattern-slot))
         (natts (length columns)))
    (when (and (= next-slot (1+ slot)) (< next-slot natts)
               (member (pg-column-type (aref columns slot)) '(:text :varchar))
               (member (pg-column-type (aref columns next-slot)) '(:text :varchar)))
      (let* ((prefix (heap-fixed-prefix-end columns slot))
             (aligned (when prefix (align-up prefix (column-align (aref columns slot)))))
             (next-alignment (column-align (aref columns next-slot)))
             (subject-first (< subject-slot pattern-slot)))
        (when prefix
          (lambda (page start limit infomask)
            (when (canonical-inline-heap-row-p page start limit infomask natts)
              (multiple-value-bind (first end)
                  (heap-inline-varlena-range
                   page (inline-varlena-field-cursor page start limit prefix aligned) limit t)
                (when first
                  (multiple-value-bind (second finish)
                      (heap-inline-varlena-range
                       page (let ((offset (- end start)))
                              (inline-varlena-field-cursor page start limit offset (align-up offset next-alignment)))
                       limit t)
                    (when (and second (%octet-span-ascii-p page first end)
                               (%octet-span-ascii-p page second finish))
                      (if subject-first
                          (funcall compare page first end second finish)
                          (funcall compare page second finish first end)))))))))))))

(defmacro define-top-n-byte-rejector
    (name lambda-list doc
     &key guard-form column-type-check predicate-builder
       cutoff-value-predicate key-expr compare-form)
  "Define a specialized (OPTIMIZE (SPEED 3)) Top-N byte-span rejector.
Anaphoric bindings visible inside the options: COLUMNS and CUTOFF (from LAMBDA-LIST),
SLOT (in COLUMN-TYPE-CHECK), PAGE/START/END and KEY (in COMPARE-FORM)."
  `(defun ,name ,lambda-list
     ,doc
     (when ,guard-form
       (let ((slot (top-n-key-cutoff-slot cutoff))
             (descending-p (top-n-key-cutoff-descending-p cutoff)))
         (when (and (< slot (length columns))
                    ,column-type-check)
           (let ((predicate
                   (,predicate-builder
                    slot
                    (lambda (page start end)
                      (declare (type (simple-array (unsigned-byte 8) (*)) page)
                               (type fixnum start end)
                               (ignorable end)
                               (optimize (speed 3)))
                      (let* ((key ,key-expr)
                             (comparison ,compare-form))
                        (if descending-p (<= comparison 0) (>= comparison 0)))))))
             (when predicate
               (lambda (page start limit infomask)
                 (and (,cutoff-value-predicate (top-n-key-cutoff-value cutoff))
                      (funcall predicate page start limit infomask))))))))))

(define-top-n-byte-rejector make-top-n-text-rejector (columns cutoff)
  "Reject canonical ASCII rows whose single sort key cannot enter the full heap."
  :guard-form cutoff
  :column-type-check (member (pg-column-type (aref columns slot)) '(:text :varchar))
  :predicate-builder (lambda (s cmp) (make-inline-varlena-page-predicate columns s cmp))
  :cutoff-value-predicate (lambda (v) (typep v 'simple-base-string))
  :key-expr (the simple-base-string (top-n-key-cutoff-value cutoff))
  :compare-form (let ((width (the fixnum (- end start)))
                      (key-width (length key)))
                  (loop for i of-type fixnum below (min width key-width)
                        for difference = (- (aref page (the fixnum (+ start i)))
                                            (char-code (schar key i)))
                        unless (zerop difference) return difference
                          finally (return (- width key-width)))))

(defun decode-inline-select-row (page columns start limit)
  (let ((row (deform-heap-tuple page columns :start start :limit limit :metadata :none)))
    (when (some #'heap-external-varlena-p row)
      (ereport "XX001" "external value has no owning TOAST relation"))
    row))

(defun make-fixed-uuid-page-predicate (layout slot span-compare)
  "Compare an already bounded UUID field without allocating a SQL UUID."
  (let ((offset (car (aref (cdr layout) slot))))
    (lambda (page start limit infomask)
      (when (canonical-fixed-heap-row-p page start limit infomask layout)
        (let ((first (+ start offset)))
          (values (funcall span-compare page first (+ first +sql-uuid-size+)) t))))))

(defun make-top-n-integer-rejector (columns layout cutoff)
  "Compare just the signed key of a canonical fixed row against the full heap.
Equal later keys lose the arrival-order tie. A missing or NULL cutoff leaves
the decision to the collector, including after a switch to external sort."
  (when (and layout cutoff (scan-integer-column-p columns (top-n-key-cutoff-slot cutoff)))
    (let* ((attribute (aref (cdr layout) (top-n-key-cutoff-slot cutoff)))
           (offset (car attribute))
           (reader (cdr attribute))
           (descending-p (top-n-key-cutoff-descending-p cutoff)))
      (lambda (page start limit infomask)
        (let ((key (top-n-key-cutoff-value cutoff)))
          (when (and (integerp key) (canonical-fixed-heap-row-p page start limit infomask layout))
            (let ((value (funcall reader page (+ start offset))))
              (values (if descending-p (<= value key) (>= value key)) t))))))))

(define-top-n-byte-rejector make-top-n-uuid-rejector (columns fixed-layout cutoff)
  "Reject canonical UUID rows whose key cannot enter the full heap.
A later row with an equal key loses the arrival-order tie breaker."
  :guard-form (and cutoff fixed-layout)
  :column-type-check (eq (pg-column-type (aref columns slot)) :uuid)
  :predicate-builder (lambda (s cmp) (make-fixed-uuid-page-predicate fixed-layout s cmp))
  :cutoff-value-predicate sql-uuid-p
  :key-expr (sql-uuid-bytes (top-n-key-cutoff-value cutoff))
  :compare-form (loop for i of-type fixnum below +sql-uuid-size+
                      for difference = (- (aref page (the fixnum (+ start i)))
                                          (aref key i))
                      unless (zerop difference) return difference
                        finally (return 0)))

(declaim (inline make-adaptive-page-rejector))

(defun make-adaptive-page-rejector (reject-row-p)
  "Pause early rejection when consecutive comparable rows survive.
The ordinary filter or Top-N collector still evaluates skipped rows."
  (let ((misses 0)
        (skip 0))
    (declare (type fixnum misses skip))
    (lambda (page start limit infomask)
      (if (plusp skip)
          (progn (decf skip) (values nil nil))
          (multiple-value-bind (reject comparable)
              (funcall reject-row-p page start limit infomask)
            (cond (reject (setf misses 0))
                  ((and comparable (= (incf misses) 8))
                   (setf misses 0 skip 64)))
            (values nil reject))))))

(defun decode-page-filter-match (page columns start limit fixed-layout key-slot)
  "Decode an accepted tuple, skipping unused payload values for a count join.
KEY-SLOT may be a decoder specialized for the accepted inline tuple."
  (cond ((functionp key-slot) (funcall key-slot page start limit))
        ((and fixed-layout key-slot)
         (let ((row (make-array (length columns) :initial-element +null+)))
           (fill-fixed-heap-row row page start (cdr fixed-layout) key-slot (1+ key-slot))
           row))
        (fixed-layout
         (let ((row (make-array (length columns))))
           ;; The page predicate already validated the fixed layout.
           (fill-fixed-heap-row row page start (cdr fixed-layout) 0 (length row))
           row))
        (key-slot
         ;; The span comparison already tested the predicate. A demand for an
         ;; integer slot lets the general decoder step over all varlena data.
         (deform-heap-tuple page columns :start start :limit limit
                                         :metadata :none :demand key-slot))
        (t (decode-inline-select-row page columns start limit))))

(defun wire-text-slots-for-scan (scan)
  (when (eq scan (car *select-wire-text-demand*))
    (cdr *select-wire-text-demand*)))

(defun make-visible-heap-page-reader (page columns snapshot
                                      &optional values-mode fixed-layout filter-slot accept-value
                                        count-only-p page-predicate key-slot scratch materialize-filter-row
                                        pattern-slot octet-slots wire-text-slots only-slot slot-reader
                                        terminal-status-cache canonical-reader reuse-key character-slots)
  "Return a visible-row reader and a function to move it to the next pinned page.
The scan owns the page handle and snapshot. Only the terminal CLOG cache spans pages.
PAGE-PREDICATE returns match, handled and optionally a complete scan row.
If ACCEPT-VALUE is supplied, read FILTER-SLOT before decoding a canonical row.
COUNT-ONLY-P yields one positive count per matching page.
MATERIALIZE-FILTER-ROW fetches external operands for a count filter.
With PATTERN-SLOT, ACCEPT-VALUE receives the decoded row containing both operands.
When KEY-SLOT or a specialized decoder is supplied, a match may yield only its key.
Return the row, presence, compression provenance, and possible external values."
  (declare (inline page-get-lp))
  (let ((offnum 0)
        (count (page-lp-count page))
        (visibility (make-heap-page-visibility))
        (count-row (when (and count-only-p accept-value (member values-mode '(:inline :toast-count)))
                     (make-array (length columns)))))
    (declare (type fixnum offnum count))
    (let ((pull (lambda ()
                  (loop with matches of-type fixnum = 0
                        while (< offnum count)
                        do (check-for-interrupts)
                           (incf offnum)
                           (with-live-page-item (page offnum offset length count)
                             (multiple-value-bind (visible infomask)
                                 (heap-page-item-visibility page offset snapshot (and *backend* (backend-xid *backend*)) visibility terminal-status-cache)
                               (when (and visible
                                          (or (not page-predicate)
                                              (multiple-value-bind (matched handled decoded)
                                                  (funcall page-predicate page offset (+ offset length) infomask)
                                                (when (and handled matched)
                                                  (if count-only-p
                                                      (incf matches)
                                                      (return
                                                        (values (or decoded
                                                                    (decode-page-filter-match page columns offset (+ offset length)
                                                                                              fixed-layout key-slot))
                                                                t))))
                                                (not handled))))
                                 (cond
                                   ((and count-only-p (not accept-value)) (incf matches))
                                   (accept-value
                                    (let* ((limit (+ offset length))
                                           (canonical (and fixed-layout
                                                           (canonical-fixed-heap-row-p
                                                            page offset limit infomask fixed-layout)))
                                           (attribute (when canonical (aref (cdr fixed-layout) filter-slot)))
                                           (row (unless canonical
                                                  (deform-heap-tuple page columns :start offset
                                                    :limit limit :metadata :none :destination count-row
                                                    :wire-text-slots wire-text-slots)))
                                           (value (if canonical
                                                      (funcall (cdr attribute) page (+ offset (car attribute)))
                                                      (aref row filter-slot))))
                                      (when (and materialize-filter-row
                                                 (or (heap-external-varlena-p value)
                                                     (and pattern-slot
                                                          (heap-external-varlena-p (aref row pattern-slot)))))
                                        (funcall materialize-filter-row row)
                                        (setf value (aref row filter-slot)))
                                      (when (and (eq values-mode :inline)
                                                 (some #'heap-external-varlena-p row))
                                        (ereport "XX001" "external value has no owning TOAST relation"))
                                      (when (funcall accept-value (if pattern-slot row value))
                                        (if count-only-p
                                            (incf matches)
                                            (return
                                              (values (or row
                                                          (if key-slot
                                                              (decode-page-filter-match
                                                               page columns offset limit fixed-layout key-slot)
                                                              (decode-canonical-fixed-heap-row
                                                               page offset fixed-layout filter-slot value)))
                                                      t))))))
                                   (t
                                    (let ((row (cond (slot-reader (funcall slot-reader page offset (+ offset length) infomask))
                                                     ((and canonical-reader (not wire-text-slots) (not only-slot))
                                                      (funcall canonical-reader page offset (+ offset length)
                                                               infomask (car scratch))))))
                                      (when row (return (values row t))))
                                    (case values-mode
                                      (:int4
                                       (let ((value (single-int4-heap-tuple-value
                                                     page offset (+ offset length) infomask))
                                             (row (car scratch)))
                                         (when row (setf (aref row 0) value))
                                         (return (values (or row (vector value)) t))))
                                      ((:fixed :inline)
                                       (let* ((limit (+ offset length))
                                              (decoded
                                                (and fixed-layout
                                                     (decode-fixed-heap-row page offset limit infomask fixed-layout (car scratch)))))
                                         (when decoded (return (values decoded t)))
                                         (let* ((slot (active-top-n-reuse-slot reuse-key))
                                                (row (deform-heap-tuple page columns :start offset :limit limit
                                                                                     :metadata :none :destination (car scratch)
                                                                                     :reuse-slot slot :wire-text-slots wire-text-slots
                                                                                     :demand only-slot :decode-through only-slot)))
                                           (when (and (eq values-mode :inline)
                                                      (some #'heap-external-varlena-p row))
                                             (ereport "XX001" "external value has no owning TOAST relation"))
                                           (return (values row t))))))
                                    (multiple-value-bind (values physical-compressed may-have-external-values-p)
                                        (deform-heap-tuple page columns :start offset :limit (+ offset length)
                                          :metadata :compression :destination (car scratch)
                                          :octet-slots octet-slots :character-slots character-slots :wire-text-slots wire-text-slots
                                          :demand only-slot :decode-through only-slot)
                                      (return (values values t physical-compressed may-have-external-values-p))))))))
                        finally (setf page nil)
                                (return (if (plusp matches) (values matches t) (values nil nil)))))))
      (values pull
              (lambda (next predicate slots)
                (reset-heap-page-visibility visibility)
                (setf page next offnum 0 count (page-lp-count next)
                      page-predicate predicate wire-text-slots slots)
                pull)))))
