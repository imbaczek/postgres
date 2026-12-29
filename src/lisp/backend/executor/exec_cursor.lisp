;;;; exec_cursor.lisp -- resumable physical plans for demand-driven producers.
(in-package #:pg)

(defmacro with-sql-iterator-row-context ((origins toast-context presence) &body body)
  "Bind row metadata and keep nested subqueries from borrowing the outer TOAST plan."
  `(let ((*query-row-origins* (and *datum-origin-capture* ,origins))
         (*toast-slice-current* ,toast-context)
         (*query-row-presence* ,presence)
         (*select-toast-demand* nil)
         (*select-toast-slice-plan* nil))
     ,@body))

(defun make-mapping-sql-iterator (input function &key preserve-toast-context)
  "Reuse the INPUT iterator and its registration, if any, to map rows.
The caller transfers exclusive ownership. Like the resumable plan root,
replace only the pull function so close and release stay on the producer.
FUNCTION returns the output row, whether to keep it, and its origins."
  (let ((next (sql-iterator-next-function input)))
    (when next
      (setf (sql-iterator-next-function input)
            (lambda ()
              (loop
                (multiple-value-bind (row present origins toast-context presence) (funcall next)
                  (unless present (return (values nil nil nil nil)))
                  (with-sql-iterator-row-context (origins toast-context presence)
                    (multiple-value-bind (result keep result-origins) (funcall function row)
                      (when keep
                        (return (values result t result-origins
                                        (and preserve-toast-context toast-context) presence))))))
                ;; The caller polled for the first pull. A rejecting filter
                ;; can scan arbitrarily many rows or close the input itself.
                (check-for-interrupts)
                (unless (sql-iterator-next-function input)
                  (return (values nil nil nil nil))))))))
  input)

(defun make-buffered-sql-iterator (producer &optional input)
  (let ((store nil) (reader nil) (capture-p *datum-origin-capture*))
    (make-sql-iterator
     (lambda ()
       (let ((*datum-origin-capture* capture-p))
         (unless store
           (setf store (make-query-replay-store nil))
           (funcall producer (lambda (row) (append-query-replay-row store row)))
           (query-row-spool-seal (query-replay-store-spool store))
           (setf (query-replay-store-eof-p store) t
                 reader (make-query-replay-reader store)))
         (sql-iterator-next reader)))
     (lambda ()
       (when reader (close-sql-iterator reader))
       (when store (close-query-replay-store store))
       (when input (close-sql-iterator input))))))

(defvar *lateral-outer-environment* nil)

;; Fixed-width page walkers need the constructor inline for stack allocation.
(defmacro do-visible-fixed-page-key-batches ((page snapshot my-xid cache keys consume)
                                             (start index width alignment words) &body decode)
  "Feed visible non-NULL fixed heap keys into full and partial batches.
DECODE writes WORDS signed 32-bit values beginning at INDEX. The result
counts all visible rows, including NULLs excluded from the batches."
  (let ((visible-count (gensym "VISIBLE-COUNT"))
        (capacity (gensym "CAPACITY"))
        (state (gensym "VISIBILITY"))
        (visible (gensym "VISIBLE"))
        (infomask (gensym "INFOMASK"))
        (offnum (gensym "OFFNUM"))
        (offset (gensym "OFFSET"))
        (length (gensym "LENGTH")))
    `(let ((,index 0) (,visible-count 0) (,capacity (length ,keys))
                      (,state (make-heap-page-visibility ,cache)))
       (declare (type fixnum ,index ,visible-count) (dynamic-extent ,state))
       (assert (and (plusp ,capacity) (zerop (mod ,capacity ,words))))
       (do-live-page-items (,page ,offnum ,offset ,length)
         (multiple-value-bind (,visible ,infomask)
             (heap-page-item-visibility ,page ,offset ,snapshot ,my-xid ,state)
           (when ,visible
             (incf ,visible-count)
             (let ((,start (single-fixed-heap-tuple-offset
                            ,page ,offset (+ ,offset ,length) ,infomask ,width ,alignment)))
               (when ,start
                 ,@decode
                 (incf ,index ,words)
                 (when (= ,index ,capacity)
                   (funcall ,consume ,keys ,index)
                   (setf ,index 0)))))))
       (when (plusp ,index) (funcall ,consume ,keys ,index))
       ,visible-count)))

(defun map-visible-int4-page-key-batches (page snapshot my-xid committed-xid-cache keys consume &optional float-p)
  "Send blocks of visible non-NULL four-byte keys through caller-owned KEYS."
  (declare (type (simple-array (signed-byte 32) (*)) keys)
           (dynamic-extent consume))
  (do-visible-fixed-page-key-batches (page snapshot my-xid committed-xid-cache keys consume)
      (start index 4 4 1)
    (let ((key (heap-read-int4 page start)))
      (setf (aref keys index)
            (if float-p
                (let ((magnitude (logand key #x7fffffff)))
                  (cond ((zerop magnitude) 0)
                        ((> magnitude #x7f800000) #x7fc00000)
                        (t key)))
                key)))))

(defun map-visible-int8-page-key-batches (page snapshot my-xid committed-xid-cache keys consume &optional float-p)
  "Visit eight-byte keys as pairs of signed 32-bit words."
  (declare (type (simple-array (signed-byte 32) (*)) keys)
           (dynamic-extent consume))
  (do-visible-fixed-page-key-batches (page snapshot my-xid committed-xid-cache keys consume)
      (start index 8 8 2)
    (let ((low (heap-read-int4 page start))
          (high (heap-read-int4 page (+ start 4))))
      (when float-p
        (let ((magnitude (logand high #x7fffffff)))
          (cond ((and (zerop magnitude) (zerop low))
                 (setf high 0))
                ((or (> magnitude #x7ff00000)
                     (and (= magnitude #x7ff00000) (not (zerop low))))
                 (setf low 0 high #x7ff80000)))))
      (setf (aref keys index) low
            (aref keys (1+ index)) high))))

(declaim (inline signed-hash-low-word))

(defun signed-hash-low-word (value)
  "Store the low 32 bits of an integer in the signed hash batch format."
  (- (ldb (byte 31 0) value) (ash (ldb (byte 1 31) value) 31)))

(defun read-interval-hash-key (page start)
  "Encode the PostgreSQL comparison span as whole days and subday microseconds.
The 13-bit factor of a day lets us normalize the signed time using fixnums
even when its full 64-bit heap value exceeds the fixnum range."
  (declare (optimize (speed 3) (safety 1))
           (type (simple-array (unsigned-byte 8) (*)) page)
           (type fixnum start))
  (let* ((low (ldb (byte 32 0) (heap-read-int4 page start)))
         (high (heap-read-int4 page (+ start 4)))
         (scaled (+ (ash high 19) (ash low -13))))
    (multiple-value-bind (carry remainder) (floor scaled (ash +sql-microseconds-per-day+ -13))
      (let ((days (+ (* 30 (heap-read-int4 page (+ start 12)))
                     (heap-read-int4 page (+ start 8)) carry))
            (micros (logior (ash remainder 13) (logand low #x1fff))))
        (values (signed-hash-low-word micros)
                (signed-hash-low-word days)
                (logior (ash (ash days -32) 5) (ash micros -32)))))))

(defun map-visible-interval-page-key-batches (page snapshot my-xid committed-xid-cache keys consume &optional float-p)
  "Visit canonical interval keys as three signed 32-bit words."
  (declare (type (simple-array (signed-byte 32) (*)) keys)
           (dynamic-extent consume)
           (ignore float-p))
  (do-visible-fixed-page-key-batches (page snapshot my-xid committed-xid-cache keys consume)
      (start index 16 8 3)
    (multiple-value-bind (low days high) (read-interval-hash-key page start)
      (setf (aref keys index) low
            (aref keys (+ index 1)) days
            (aref keys (+ index 2)) high))))

(defun map-heap-scan-pages (table map-page &optional block-path)
  "Visit pinned heap pages under the caller's snapshot, polling between pages.
Sum the row counts supplied by MAP-PAGE."
  (declare (dynamic-extent map-page))
  (multiple-value-bind (next close window cache) (make-select-heap-block-source table block-path)
    (let* ((relfilenode (pg-class-relfilenode table))
           (my-xid (and *backend* (backend-xid *backend*)))
           (committed-xid-cache (list nil))
           (*clog-terminal-status-cache* cache)
           (handle (make-buf-page-handle))
           ;; Private replacements and spilled dirty pages need reusable storage.
           (*smgr-read-window* window)
           (scratch (cond (window (smgr-read-window-scratch window))
                          ((current-relation-replacement relfilenode :main) (make-page))
                          (t (make-buf-spill-read-cache :spill-only-p t))))
           (visible-count 0))
      (declare (dynamic-extent committed-xid-cache))
      (unwind-protect
           (loop for block = (funcall next) while block
                 do (check-for-interrupts)
                    (with-buf-read-page (page relfilenode block :main scratch handle)
                      (when page
                        (incf visible-count (funcall map-page page my-xid committed-xid-cache))))
                 finally (return visible-count))
        (when close (funcall close))))))

(defun map-visible-fixed-heap-key-batches (table snapshot keys consume map-page &optional float-p)
  "Visit a one-column fixed-width heap within the caller's relation and snapshot domain.
KEYS is writable, nonempty workspace. CONSUME may read but must not retain it."
  (declare (type (simple-array (signed-byte 32) (*)) keys)
           (dynamic-extent consume))
  (assert (plusp (length keys)))
  (map-heap-scan-pages
   table (lambda (page my-xid cache)
           (funcall map-page page snapshot my-xid cache keys consume float-p))))

(defun map-visible-int4-heap-key-batches (table snapshot keys consume)
  (declare (dynamic-extent consume))
  (map-visible-fixed-heap-key-batches table snapshot keys consume #'map-visible-int4-page-key-batches
                                      (eq (pg-column-type (aref (pg-class-columns table) 0)) :float4)))

(defun map-visible-int8-heap-key-batches (table snapshot keys consume)
  (declare (dynamic-extent consume))
  (map-visible-fixed-heap-key-batches table snapshot keys consume #'map-visible-int8-page-key-batches
                                      (eq (pg-column-type (aref (pg-class-columns table) 0)) :float8)))

(defun map-visible-interval-heap-key-batches (table snapshot keys consume)
  (declare (dynamic-extent consume))
  (map-visible-fixed-heap-key-batches table snapshot keys consume #'map-visible-interval-page-key-batches))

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

(defun make-buffered-select-index-tid-iterator (table path environment &optional (key nil key-p))
  ;; Buffer matching TIDs under the index lease, then release the lease before
  ;; fetching heap tuples. The buffer may spill and is owned by the iterator.
  (let ((*datum-origin-capture* nil))
    (make-buffered-sql-iterator
     (lambda (emit)
       (let* ((index (select-scan-path-index path))
              (key (if key-p key (select-scan-index-key table path environment))))
         (when key
           (call-with-current-select-index-domain
            (pg-index-relfilenode index)
            (lambda ()
              (call-with-select-btree-cursor
               (pg-index-relfilenode index) key
               (lambda (cursor lease)
                 (call-with-select-index-cursor
                  cursor lease
                  (lambda (tid)
                    (check-for-interrupts)
                    (funcall emit (vector (car tid) (cdr tid)))))))))))
       (detach-select-index-scans)))))

(defstruct select-index-tid-state
  "Share the cursor and replay state between pull, close and release without
allocating a separate closure cell for each mutable variable."
  environment scan spare-scan buffered store reader chunk-reader key-reader
  (phase :pending :type (member :pending :started :retired))
  (pull-tid #'select-index-cursor-next-tid)
  (tid-row (make-array 2))
  (tid-scratch (cons nil nil)))

(defvar *session-index-leaf-scratch* nil
  "A backend-local cell holding at most one spare leaf image between scans.
A live cursor takes the page out of the cell, so nested scans cannot overwrite
its unread TIDs. Detaching clones keep their own scratch and never donate it.")

(defun unregister-select-index-probe (state)
  "Unlink the private scan on EOF or close. An equality rescan can keep its
cursor. A range scan can return its private copy after discarding the stack.
Detached scans retain their spool and no longer own a leaf."
  (declare (type select-index-tid-state state))
  (with-slots (scan spare-scan) state
    (when scan
      (close-index-only-visibility (select-index-scan-visibility scan))
      (if (eq scan (first *select-index-scans*))
          (pop *select-index-scans*)
          (setf *select-index-scans* (remove scan *select-index-scans* :test #'eq)))
      (let ((cursor (select-index-scan-cursor scan)))
        (cond
          ((and *session-index-leaf-scratch* (btree-scan-cursor-p cursor)
                (car (select-index-scan-leaf-scratch scan)))
           (setf (btree-scan-cursor-stack cursor) nil
                 (car *session-index-leaf-scratch*) (shiftf (car (select-index-scan-leaf-scratch scan)) nil)))
          ((and (btree-equal-cursor-p cursor) (btree-equal-cursor-lease cursor)
                (select-index-scan-borrowed-lease-p scan))
           (clear-btree-equal-cursor cursor)
           (setf (select-index-scan-lease scan) nil
                 spare-scan scan))))
      (setf scan nil))))

(defun start-select-index-tids (state node table path environment snapshot)
  (declare (type select-index-tid-state state))
  (with-slots (phase scan spare-scan buffered pull-tid key-reader) state
    (setf phase :started)
    (let ((key (if key-reader (funcall key-reader environment)
                   (select-scan-index-key table path environment))))
      (when key
        (let ((lease (borrow-select-index-lease node)))
          (if lease
              (let* ((reuse (and (vectorp key) (shiftf spare-scan nil)))
                     (cursor (open-select-index-cursor-unlocked
                              node key lease (and reuse (select-index-scan-cursor reuse)))))
                (when reuse
                  (setf (select-index-scan-cursor reuse) cursor
                        (select-index-scan-lease reuse) lease))
                (setf scan (or reuse (make-select-index-scan :cursor cursor :lease lease :borrowed-lease-p t)))
                (when (btree-scan-cursor-p cursor)
                  (when *session-index-leaf-scratch*
                    (setf (car (select-index-scan-leaf-scratch scan))
                          (shiftf (car *session-index-leaf-scratch*) nil)))
                  (when (eq (select-scan-path-kind path) :index-only-scan)
                    (setf (select-index-scan-visibility scan)
                          (open-index-only-visibility table (select-scan-path-index path) snapshot lease)))
                  ;; The puller advances the frame by one consumed item,
                  ;; so the projected slot still belongs to this TID.
                  #+x86-64 (setf pull-tid (make-btree-plain-leaf-tid-puller)))
                (push scan *select-index-scans*))
              ;; A prior park may have released the surrounding group.
              (setf buffered (make-buffered-select-index-tid-iterator table path environment key))))))))

(defun next-detached-select-index-tid (state spool)
  (declare (type select-index-tid-state state))
  (with-slots (reader store chunk-reader tid-row) state
    (unless reader
      (setf store (adopt-sealed-query-row-spool spool)
            ;; The chunk reader only reads bytes from the sealed store.
            reader (make-query-replay-reader store :borrow-memory-p t)
            chunk-reader (make-select-index-tid-chunk-reader)))
    (loop
      (multiple-value-bind (block offnum) (next-select-index-chunk-tid chunk-reader)
        (when block
          (setf (svref tid-row 0) block (svref tid-row 1) offnum)
          (return (values tid-row t))))
      (multiple-value-bind (row present-p) (sql-iterator-next reader)
        (unless present-p (return (values nil nil)))
        (reset-select-index-tid-chunk-reader chunk-reader row)))))

(defun select-index-probe-has-replay-p (state)
  "Replay resources require a full close before the join can publish a result."
  (declare (type select-index-tid-state state))
  (with-slots (scan buffered store) state
    (or buffered store (and scan (select-index-scan-spool scan)))))

(defun release-select-index-tid-state (state)
  "Drop the outer row and any unread cursor or replay data even on early LIMIT.
A join can keep the reopener alive through many subsequent memo hits."
  (declare (type select-index-tid-state state))
  (with-slots (environment buffered store reader chunk-reader phase) state
    (when (select-index-probe-has-replay-p state)
      (setf phase :retired buffered nil store nil reader nil chunk-reader nil))
    (unregister-select-index-probe state)
    (setf environment nil)))

(defun make-lossy-index-tid-iterator (path)
  "Use the same visible-tuple reader as a B-tree, with the full filter above it."
  (multiple-value-bind (pull retire) (make-lossy-index-puller path)
    (let ((row (vector 0 0)))
      (make-sql-iterator
       (lambda ()
         (let ((tid (funcall pull)))
           (when tid
             (setf (svref row 0) (packed-tid-block tid)
                   (svref row 1) (packed-tid-offset tid))
             (values row t))))
       retire))))

(defun make-select-index-tid-iterator (table path environment &optional restart-pair snapshot)
  "Pull TIDs under the active index group, or read a detached scan's sealed tail.
RESTART-PAIR admits only the portal's isolated prefix reader. A pause
copies an active cursor's tail before releasing the group's lease.
Closing either scan discards its unread cursor without a copy.
The iterator may reuse its TID vector. Read both slots before pulling again.
Return the private TID state as a second value only for a streaming scan."
  (unless (btree-index-p (select-scan-path-index path))
    (return-from make-select-index-tid-iterator (make-lossy-index-tid-iterator path)))
  (unless *iterator-index-scan-domain-p*
    (return-from make-select-index-tid-iterator
      (make-buffered-select-index-tid-iterator table path environment)))
  (let ((node (pg-index-relfilenode (select-scan-path-index path)))
        (state (make-select-index-tid-state :environment environment))
        (restart (when restart-pair (make-restarting-range-puller restart-pair))))
    (with-slots (scan buffered store phase pull-tid tid-row tid-scratch) state
      (values
       (make-sql-iterator
        (lambda ()
          (block next
            (when (eq phase :pending)
              (start-select-index-tids state node table path (select-index-tid-state-environment state) snapshot))
            (when buffered (return-from next (sql-iterator-next buffered)))
            (when scan
              (let ((spool (select-index-scan-spool scan)))
                (if spool
                    (next-detached-select-index-tid state spool)
                    (let ((tid (if restart
                                   (funcall restart scan pull-tid tid-scratch)
                                   (pull-held-index-tid scan pull-tid tid-scratch))))
                      (if tid
                          (progn
                            (setf (svref tid-row 0) (car tid) (svref tid-row 1) (cdr tid))
                            (values tid-row t))
                          (progn
                            (unregister-select-index-probe state)
                            (values nil nil)))))))))
        (lambda ()
          (unwind-protect (close-sql-iterator buffered)
            (when scan
              (if store
                  (close-query-replay-store store)
                  (when (select-index-scan-spool scan)
                    (close-query-row-spool (select-index-scan-spool scan)))))))
        (lambda () (release-select-index-tid-state state)))
       state))))

(defconstant +index-scan-terminal-cache-min-page-acquisitions+ 8)

(defstruct index-rescan-layout
  "Bound key reader and output layout for a parameterized index scan. Each open scan
owns its LIMIT counter, cursor, visibility state and page handle."
  key-reader presence placement reader limit text-sample)

(defun make-index-probe-reopener (iterator state snapshot demand reset-heap)
  "Reset an idle join-owned scan in place, like ExecReScanIndexScan.
After an explicit close, allocate a new handle so stale callers cannot
pull or close the next scan. Detached and buffered probes retire on close."
  (declare (type select-index-tid-state state))
  (let ((idle-p nil)
        (next (sql-iterator-next-function iterator))
        (close (sql-iterator-close-function iterator))
        (release (sql-iterator-release-function iterator)))
    (values
     (lambda (outer)
       (with-slots (environment phase pull-tid) state
         (cond
           ((and *iterator-index-scan-domain-p*
                 (eq snapshot *current-snapshot*) (eq demand *select-toast-demand*)
                 (not (eq phase :retired))
                 (or (null (sql-iterator-release-function iterator))
                     (and idle-p (eq *sql-open-iterators* (sql-iterator-registry iterator)))))
            (unless (sql-iterator-release-function iterator)
              (setf iterator (make-sql-iterator next close release)))
            (setf idle-p nil phase :pending environment outer
                  pull-tid #'select-index-cursor-next-tid)
            (funcall reset-heap iterator)
            iterator)
           (idle-p
            (close-sql-iterator iterator)
            nil))))
     (lambda (current)
       ;; Only a private streaming probe can end with release alone.
       ;; A detached or buffered scan also needs its replay close callback.
       (sb-sys:without-interrupts
         (when (and (eq current iterator) (not idle-p)
                    (sql-iterator-release-function iterator)
                    (not (select-index-probe-has-replay-p state)))
           (funcall release)
           (setf idle-p t)))))))

(defun claim-index-heap-rescan-pins (lease)
  "Extend an active index pin directory once for one heap reader.
Only the claiming closure may look up heap blocks. Another scan sharing
the lease can have a different snapshot or command ID. The lease owns
all handles through detachment or release, even if the reader drops its
directory after a snapshot change."
  (let ((pins (btree-read-lease-pins lease)))
    (when (and pins (= (length pins) +btree-rescan-index-pins+))
      (setf (btree-read-lease-pins lease)
            (replace (make-array (+ +btree-rescan-index-pins+ +btree-rescan-leaf-pins+)
                                 :initial-element nil)
                     pins)))))

(defun acquire-index-heap-rescan-page (directory handle node block)
  "Give HANDLE its own borrow so a suspended scan survives lease release.
A private buffer from a spill or admission failure cannot supply a pin.
As for index leaves, collisions and rejected slots use ordinary reads."
  (let* ((slot (+ +btree-rescan-index-pins+ (mod block +btree-rescan-leaf-pins+)))
         (pin (svref directory slot)))
    (cond
      ((null pin)
       (setf pin (make-btree-rescan-pin) (svref directory slot) pin)
       (let ((page (buf-acquire-read-page handle node block)))
         (when (and page (buf-borrow-retainable-p handle) (buf-borrow-page pin page))
           (setf (btree-rescan-pin-block pin) block))
         page))
      ((and (eql block (btree-rescan-pin-block pin))
            (eq *buf-borrowed-pages* (buf-page-handle-borrow-registry pin)))
       (buf-borrow-page handle (buf-page-handle-page pin)))
      (t (buf-acquire-read-page handle node block)))))

(defun make-index-heap-rescan-reader (state node snapshot)
  "Reuse a private image or bounded pins across probes of a registered
primary snapshot. As in heapam_index_heap_fetch, every TID still goes
through the line pointer and visibility checks. The index lease fixes the
TID stream. MVCC protects visible heap versions from pruning and excludes
later foreign writes. Own writes and private replacements must read afresh."
  (unless (and *backend* (not (backend-xid *backend*))
               (eq snapshot (statement-protection-snapshot nil))
               (not (recovery-in-progress-p)))
    (return-from make-index-heap-rescan-reader nil))
  (let ((owner nil) (previous nil) (candidate nil) (cached nil) (image nil) (directory nil)
                    (backend *backend*) (cid (snapshot-curcid snapshot)))
    (lambda (handle block)
      (let* ((scan (select-index-tid-state-scan state))
             ;; Detachment clears the cursor. Only streaming equality
             ;; rescans under a nonwriter group lease carry a cursor lease.
             (cursor (and scan (select-index-scan-cursor scan)))
             (lease (and (btree-equal-cursor-p cursor)
                         (btree-equal-cursor-lease cursor))))
        (cond
          ((or (not lease) (not (btree-read-lease-active-p lease))
               (btree-read-lease-writer-reentrant-p lease)
               (not (eq snapshot *current-snapshot*))
               (not (eq snapshot (statement-protection-snapshot nil)))
               (not (eql cid (snapshot-curcid snapshot)))
               (not (eq backend *backend*)) (backend-xid backend)
               (transaction-has-relation-replacements-p backend))
           (setf owner nil cached nil candidate nil previous nil directory nil)
           (buf-acquire-read-page handle node block))
          ((and (eq owner lease) (eql cached block))
           (assert (null (buf-page-handle-page handle)))
           (setf (buf-page-handle-page handle) image))
          (t
           (unless (eq owner lease)
             (setf owner lease cached nil candidate nil previous nil directory nil))
           (when (and (null directory) previous (not (eql previous candidate)) (not (eql candidate block)))
             ;; Two block changes without a repeat suggest scattered probes.
             (setf directory (claim-index-heap-rescan-pins lease)))
           (let ((page (if directory
                           (acquire-index-heap-rescan-page directory handle node block)
                           (buf-acquire-read-page handle node block))))
             ;; Three matching misses avoid copying on isolated pairs.
             ;; Publish only a complete image, even on cancellation.
             (when (and page (eql block (shiftf previous candidate block))
                        (eql block previous))
               (setf cached nil
                     image (if image (replace image page) (copy-seq page))
                     cached block))
             page)))))))

(declaim (inline decode-visible-index-row))

(defun decode-visible-index-row (page offset limit infomask table columns snapshot canonical-reader
                                 &key destination only-slot reusable-p demand wire-text-slots text-sample)
  "Decode an already visible index tuple with the scan's projection and TOAST demand."
  (let ((row (and canonical-reader (funcall canonical-reader page offset limit infomask destination))))
    (if row
        (values row nil)
        (multiple-value-bind (values physical-compressed)
            (deform-heap-tuple page columns :start offset :limit limit
              :metadata :compression :text-sample text-sample :wire-text-slots wire-text-slots
              :destination (and (or only-slot reusable-p) destination)
              :demand only-slot :decode-through only-slot)
          (materialize-select-row table values snapshot physical-compressed :demand demand)))))

(defun index-scan-row-reader (columns destination only-slot capture-p wire-text-slots)
  "Choose the decoder lazily on the first TID. Empty probes need no layout."
  (unless capture-p
    (or (and destination (make-fixed-slot-reader columns only-slot))
        (make-canonical-heap-row-reader columns wire-text-slots))))

(defstruct (index-heap-handle (:include buf-page-handle))
  "One heap image and its visibility caches. Only terminal XID states
can cross a page change or a rescan under the same snapshot."
  cached-block visibility (acquisitions 0) terminal-status-cache)

(defun release-index-heap-page (handle forget-p)
  (declare (type (or null index-heap-handle) handle))
  (when handle
    (with-slots (cached-block visibility terminal-status-cache) handle
      (setf cached-block nil)
      (when forget-p (setf visibility nil terminal-status-cache nil))
      (when (buf-page-handle-page handle) (buf-release-page handle)))))

(defun index-scan-heap-page (handle node block rescan-reader stats)
  "Pin the requested block. A repeated TID on the current page needs
another visibility check but no acquisition."
  (declare (type index-heap-handle handle))
  (with-slots (cached-block visibility acquisitions terminal-status-cache) handle
    (unless (eql block cached-block)
      (release-index-heap-page handle nil)
      (when stats (incf (index-only-stats-heap-reads stats)))
      (when (if rescan-reader (funcall rescan-reader handle block)
                (buf-acquire-read-page handle node block))
        (setf visibility (reset-heap-page-visibility visibility))
        (when (and (null terminal-status-cache)
                   (= (incf acquisitions) +index-scan-terminal-cache-min-page-acquisitions+))
          (setf terminal-status-cache (make-clog-terminal-status-cache)))
        (setf cached-block block)))
    (buf-page-handle-page handle)))

(defun make-index-only-recheck-reader (state layout)
  "Use the leaf for projection after the heap proved this TID visible,
as in tableam_index_fill_ios_slot. Check the original lease after the
heap read. A detached tail must deform the heap tuple instead."
  (lambda (page offset limit infomask destination)
    (declare (ignore page offset limit infomask))
    (let* ((scan (select-index-tid-state-scan state))
           (proof (and scan (select-index-scan-visibility scan))))
      (when (and proof (index-only-visibility-current-p proof))
        (btree-scan-current-values (select-index-scan-cursor scan) layout destination)))))

(defun make-select-index-scan-iterator (table path snapshot relation relations environment capture-p demand wire-text-slots
                                        &key row-destination only-slot rescan reusable-p rejector project-visible restart-pair index-only-stats return-layout)
  "Read TIDs against SNAPSHOT, holding at most one shared heap buffer.
ONLY-SLOT limits decoding. REJECTOR can skip proven mismatches.
PROJECT-VISIBLE replaces decoding and filtering for a terminal scan.
It returns a borrowed output vector or NIL to skip the tuple.
Streaming joins must close before reopening unless finish succeeds."
  (declare (inline page-lp-count page-lower page-get-lp page-u16 page-u32))
  (multiple-value-bind (tids state) (make-select-index-tid-iterator table path environment restart-pair snapshot)
    (when (and state rescan)
      (setf (select-index-tid-state-key-reader state) (index-rescan-layout-key-reader rescan)))
    (let* ((reopen-state (and reusable-p rescan state))
           (next-tid (sql-iterator-next-function tids))
           (release-tids (sql-iterator-release-function tids))
           (presence (if rescan (index-rescan-layout-presence rescan)
                         (vector (ensure-select-source-identity relation))))
           (placement (if rescan (index-rescan-layout-placement rescan)
                          (make-select-scan-row-placement relations relation)))
           (node (pg-class-relfilenode table))
           (columns (pg-class-columns table))
           (text-sample (and rescan (index-rescan-layout-text-sample rescan)))
           (canonical-reader (if rescan (index-rescan-layout-reader rescan) :unbound))
           (rescan-reader (and reopen-state snapshot (make-index-heap-rescan-reader state node snapshot)))
           (layout (when (eq (select-scan-path-kind path) :index-only-scan)
                     (or return-layout (index-return-layout (select-scan-path-index path) table))))
           (handle nil)
           (trial-rows 8)
           (remaining (and rescan (index-rescan-layout-limit rescan))))
      (setf (sql-iterator-next-function tids)
            (lambda ()
              ;; The caller polled for the first pull.
              (loop
                (multiple-value-bind (tid present) (funcall next-tid)
                  (unless present
                    (release-index-heap-page handle (not reopen-state))
                    (return (values nil nil nil)))
                  (when layout
                    (let* ((scan (and state (select-index-tid-state-scan state)))
                           (row (index-only-current-row
                                 (and scan (select-index-scan-visibility scan))
                                 (and scan (select-index-scan-cursor scan))
                                 layout (aref tid 0) index-only-stats row-destination)))
                      (when row
                        (return (values (if placement (funcall placement row nil) row) t nil nil presence)))))
                  (unless handle
                    (setf handle (make-index-heap-handle))
                    (when (and (not project-visible) (eq canonical-reader :unbound))
                      (setf canonical-reader
                            (if (and layout state)
                                (make-index-only-recheck-reader state layout)
                                (index-scan-row-reader columns row-destination only-slot capture-p wire-text-slots)))))
                  (let ((block (aref tid 0))
                        (offnum (aref tid 1))
                        (*datum-origin-capture* capture-p))
                    (let ((page (index-scan-heap-page handle node block rescan-reader index-only-stats)))
                      (when page
                        (with-live-page-item (page offnum offset length)
                          (unless (and (>= length +size-of-heap-tuple-header+)
                                       (<= (+ offset length) (length page)))
                            (ereport "XX001" "invalid heap tuple bounds"))
                          (multiple-value-bind (visible-p infomask)
                              (heap-page-item-visibility
                               page offset snapshot (and *backend* (backend-xid *backend*))
                               (index-heap-handle-visibility handle) (index-heap-handle-terminal-status-cache handle))
                            (cond ((and visible-p project-visible)
                                   (let ((row (funcall project-visible page offset (+ offset length) infomask)))
                                     (when row (return (values row t nil nil presence)))))
                                  ((and visible-p (or (not rejector)
                                                      ;; Stop calling a prefilter that saved no decoding
                                                      ;; during its initial sample. Survivors still run WHERE.
                                                      (cond ((nth-value 1 (funcall rejector page offset (+ offset length) infomask))
                                                             (setf trial-rows nil) nil)
                                                            (t (when (and trial-rows (zerop (decf trial-rows))) (setf rejector nil))
                                                               t))))
                                   (multiple-value-bind (row origins)
                                       (decode-visible-index-row page offset (+ offset length) infomask table columns
                                                                 snapshot canonical-reader :destination row-destination
                                                                 :text-sample text-sample
                                                                 :only-slot only-slot :reusable-p reopen-state
                                                                 :demand demand :wire-text-slots wire-text-slots)
                                     (multiple-value-bind (projected-row projected-origins)
                                         (if placement (funcall placement row origins) (values row origins))
                                       (return (values projected-row t projected-origins nil presence))))))))))))
                ;; Rejected or invisible tuples can require an unbounded walk.
                (check-for-interrupts)
                (unless (sql-iterator-next-function tids) (return (values nil nil nil)))))
            (sql-iterator-release-function tids)
            (lambda ()
              (unwind-protect
                   (when release-tids (funcall release-tids))
                (when (and reopen-state row-destination) (fill row-destination nil))
                (release-index-heap-page
                 handle (or (not reopen-state) (eq (select-index-tid-state-phase reopen-state) :retired))))))
      (when remaining
        (let ((pull (sql-iterator-next-function tids)))
          (setf (sql-iterator-next-function tids)
                (lambda ()
                  (when (plusp remaining)
                    (decf remaining)
                    (funcall pull))))))
      (multiple-value-bind (reopen finish)
          (when reopen-state
            (make-index-probe-reopener
             tids state snapshot demand
             (lambda (new)
               (setf tids new
                     remaining (index-rescan-layout-limit rescan)))))
        (values tids reopen finish)))))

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
             (return (values (if placement (funcall placement row nil) row)
                             t nil nil presence))))
         (when page-reader
           (multiple-value-bind (values present physical-compressed may-have-external-values-p) (funcall page-reader)
             (when present
               (when count-only-p (return (values values t)))
               (when (or values-mode (not (or always-materialize-p may-have-external-values-p)))
                 (return (values (if placement (funcall placement values nil) values)
                                 t nil nil presence)))
               (let* ((*datum-origin-capture* capture-p)
                      (toast-context (and slice-plan
                                          (select-row-toast-slice-context slice-plan table values snapshot))))
                 (multiple-value-bind (row origins)
                     (materialize-select-row table values snapshot physical-compressed :demand demand)
                   (multiple-value-bind (projected-row projected-origins)
                       (if placement (funcall placement row origins) (values row origins))
                     (return (values projected-row t projected-origins toast-context presence))))))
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
               (multiple-value-bind (projected placed)
                   (if placement (funcall placement row origins) (values row origins))
                 (values projected t placed nil presence)))))))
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

(defun make-append-sql-iterator (arms relations &optional tagged-p partition-parent
                                                  (open-input #'make-physical-plan-iterator))
  "Stream Append rows. SetOp tags the coerced inputs as 0 and 1. Partition
scans already produce the logical row, including TOAST and presence data."
  (let ((remaining arms) (input nil) (coercions nil) (arm-index nil))
    (make-sql-iterator
     (lambda ()
       (loop
         (unless input
           (unless remaining (return (values nil nil)))
           (let ((arm (pop remaining)))
             (setf coercions (first arm)
                   arm-index (when tagged-p (if remaining 0 1))
                   input (funcall open-input (second arm) relations))))
         (multiple-value-bind (row present origins toast presence) (sql-iterator-next input)
           (when (and present partition-parent)
             (return (values row t origins toast presence)))
           (let ((*query-row-presence* presence))
             (if present
                 (multiple-value-bind (projected result-origins)
                     (project-append-row coercions (car row) origins arm-index)
                   (return (values projected t result-origins nil presence)))
                 (progn (close-sql-iterator input) (setf input nil)))))))
     (lambda () (close-sql-iterator input)))))

(defun make-project-set-iterator (input calls &key attempt-function omit-expanded-row-p window-junk)
  "Keep the current input row until all of its sets are exhausted.
A fused projection can omit the expanded environment once it has evaluated
its targets. Other consumers get an owned copy of the input and set slots."
  (let* ((width (length calls))
         (set-values (make-array width))
         (visited (when attempt-function (make-array width :element-type 'bit)))
         (environment nil) (input-origins nil) (input-presence nil) (sets nil))
    (make-sql-iterator
     (lambda ()
       (loop
         (unless sets
           (multiple-value-bind (row present origins toast presence) (sql-iterator-next input)
             (declare (ignore toast))
             (unless present (return (values nil nil)))
             (setf environment row input-origins origins input-presence presence
                   sets (map 'simple-vector #'identity calls))))
         (let* ((*query-row-origins* input-origins)
                (*query-row-presence* input-presence)
                (values (project-set-next-values environment sets set-values visited attempt-function)))
           ;; Scalar outputs run even on the final, empty expansion attempt.
           (dolist (expression window-junk) (eval-expr expression environment))
           (if values
               (return
                 (if omit-expanded-row-p
                     (values nil t nil nil input-presence)
                     (values (concatenate 'vector environment values) t
                             (project-set-row-origins input-origins (length environment) width)
                             nil input-presence)))
               (setf sets nil)))))
     (lambda ()
       (unwind-protect
            (when sets
              (loop for state across sets
                    when (sql-iterator-p state) do (close-sql-iterator state)))
         (setf sets nil environment nil input-origins nil)
         (close-sql-iterator input))))))

(defun make-project-set-projection-iterator (input set-node targets &key projected-only-p)
  "Project targets in order on each attempt to expand an input row.

Step each bare set target when reached, creating its iterator and evaluating
its arguments lazily.  Scalar targets also run on the final attempt, even when
all sets are empty and no row is emitted.  Closing the result closes INPUT.
A terminal consumer can request just the projected values."
  (let ((calls (second set-node))
        (width (fourth set-node))
        (attempt-values nil)
        (attempt-origins nil)
        (capture-p *datum-origin-capture*))
    (let ((expanded
            (make-project-set-iterator
             input calls
             :omit-expanded-row-p projected-only-p
             :window-junk (fifth set-node)
             :attempt-function
             (lambda (environment set-values step-set)
               (setf attempt-values (make-array (length targets))
                     attempt-origins
                     (and capture-p (make-array (length targets) :initial-element nil)))
               (loop for target in targets for index from 0
                     for expression = (getf target :expr)
                     do (if (and (eq (first expression) :col)
                                 (< width (second expression))
                                 (<= (second expression) (+ width (length calls))))
                            (let ((slot (- (second expression) width 1)))
                              (funcall step-set slot)
                              (setf (aref attempt-values index) (aref set-values slot)))
                            (multiple-value-bind (value origin)
                                (if capture-p
                                    (eval-expr-with-origin expression environment *query-row-origins*)
                                    (values (eval-expr expression environment) nil))
                              (setf (aref attempt-values index) value)
                              (when capture-p
                                (setf (aref attempt-origins index) origin)))))))))
      (make-mapping-sql-iterator
       expanded
       (lambda (environment)
         (values (if projected-only-p attempt-values (cons attempt-values environment))
                 t attempt-origins))))))

(defun resolve-select-row-count (count &optional offset-p)
  "Evaluate a row count once and treat SQL NULL as an omitted count."
  (when (consp count) (setf count (eval-expr count nil)))
  (unless (or (null count) (eq count +null+))
    (check-select-limit count offset-p)))

(defun skip-select-offset (input count)
  "Discard COUNT rows, returning false if the input ends before that many."
  (loop repeat count always (nth-value 1 (sql-iterator-next input))))

(defun fetch-tie-keys-equal-p (left right)
  "Compare ORDER BY peer keys with SQL NULLs-not-distinct equality."
  (loop for index downfrom (1- (length left)) to 0
        for a = (aref left index)
        for b = (aref right index)
        always (sql-grouping-value-equal-p a b)))

(defun make-with-ties-limit-iterator (count offset input-factory current-keys)
  "Pull the requested window and its trailing peers from a keyed ordered input."
  (let ((input nil) (initialized-p nil) (done-p nil) (remaining nil) (boundary nil))
    (make-sql-iterator
     (lambda ()
       (block pull
         (when done-p (return-from pull nil))
         (unless initialized-p
           (let ((skip (resolve-select-row-count offset t)))
             (setf remaining (resolve-select-row-count count)
                   initialized-p t)
             (when (eql remaining 0)
               (setf done-p t)
               (return-from pull nil))
             (setf input (funcall input-factory))
             (when (and skip (not (skip-select-offset input skip)))
               (setf done-p t)
               (return-from pull nil))))
         (multiple-value-bind (row present-p origins projection presence) (sql-iterator-next input)
           (unless (and present-p
                        (or (null boundary)
                            (fetch-tie-keys-equal-p boundary (funcall current-keys))))
             (setf done-p t boundary nil)
             (return-from pull nil))
           (when (and remaining (plusp remaining) (zerop (decf remaining)))
             (setf boundary (map 'simple-vector #'copy-query-sort-value (funcall current-keys))))
           (values row present-p origins projection presence))))
     (lambda ()
       (setf done-p t boundary nil)
       (close-sql-iterator input)))))

(defmacro make-limit-sql-iterator (count input &key lazy offset)
  "Resolve and validate COUNT on first pull, then forward input row metadata.
LAZY defers INPUT until the first allowed pull."
  (let ((remaining (gensym "LIMIT-"))
        (skip (gensym "OFFSET-"))
        (initialized (gensym "INITIALIZED-"))
        (iterator (gensym "INPUT-")))
    `(let ((,remaining ,count)
           (,skip ,offset)
           (,initialized nil)
           (,iterator ,(unless lazy input)))
       (make-sql-iterator
        (lambda ()
          (unless ,initialized
            (setf ,skip (resolve-select-row-count ,skip t)
                  ,remaining (resolve-select-row-count ,remaining)
                  ,initialized t))
          (when (or (null ,remaining) (plusp ,remaining))
            ,@(when lazy `((unless ,iterator (setf ,iterator ,input))))
            (when ,skip
              (unless (skip-select-offset ,iterator ,skip)
                (setf ,remaining 0))
              (setf ,skip nil))
            (when (or (null ,remaining) (plusp ,remaining))
              (when ,remaining (decf ,remaining))
              (sql-iterator-next ,iterator))))
        (lambda () (close-sql-iterator ,iterator))))))

(defun sorted-project-set-keys (order deferred target-count)
  "Return normalized sort keys and their extra source expressions in SQL order."
  (let ((extra nil) (slot target-count))
    (values
     (loop for entry in order
           for expression = (car entry)
           collect (if (eq (first expression) :sort-output)
                       (progn
                         (setf (aref deferred (1- (second expression))) nil)
                         entry)
                       (progn
                         (push expression extra)
                         (cons (annotate-expression-collation
                                (list :sort-output (incf slot)
                                      :type (expr-type expression) :typmod (or (expr-typmod expression) -1))
                                (expr-collation expression) nil)
                               (cdr entry)))))
     (nreverse extra))))

(defun make-sorted-project-set-iterator (node project set-node width calls relations metadata &optional sorted-item-consumer distinct-node)
  "Sort source rows before expansion when no sort key depends on a set result.

Cache ordinary targets and their origins per source row.  Source origins travel
through the sort after the target origins, then accompany each expanded input.
Bare set targets use target-list attempt order; wrapped set results remain a
separate projection. Closing the result closes the sort and its source."
  (let* ((targets (second project))
         (target-count (length targets))
         (capture-p *datum-origin-capture*)
         (deferred
           (map 'vector
                (lambda (target)
                  (or (project-set-expression-dependent-p
                       (getf target :expr) width (length calls) targets)
                      (defer-volatile-sort-target-p target)))
                targets))
         (bare-p (project-set-projection-targets-p targets width (length calls))))
    (multiple-value-bind (order extra) (sorted-project-set-keys (second node) deferred target-count)
      (let* ((cache nil)
             (cache-origins nil)
             (attempt-values nil)
             (attempt-origins nil)
             (transform
               (lambda (environment)
                 (multiple-value-bind (row origins)
                     (make-sort-project-input-row environment targets deferred)
                   (let ((keys (map 'vector
                                    (lambda (expression) (eval-expr expression environment))
                                    extra)))
                     ;; Sort before expansion evaluates these keys once per input.
                     (dolist (expression (or (fourth project) (fifth set-node)))
                       (eval-expr expression environment))
                     (setf (car row) (concatenate 'vector (car row) keys))
                     (values row t origins)))))
             (source (make-mapping-sql-iterator
                      (make-physical-plan-iterator (third set-node) relations) transform))
             (sorted (make-select-sort-iterator source order :metadata metadata
                                                             :sorted-item-consumer sorted-item-consumer
                                                             :distinct-node distinct-node :sort-node node))
             (input
               (make-mapping-sql-iterator
                sorted
                (lambda (row)
                  (unless (= (length (cdr row)) width)
                    (error "ProjectSet input width differs from its plan"))
                  (setf cache (subseq (car row) 0 target-count)
                        cache-origins (and capture-p
                                           (subseq *query-row-origins* 0 target-count)))
                  (values (cdr row) t
                          (and capture-p (subseq *query-row-origins* target-count))))))
             (expanded
               (instrument-physical-plan-iterator
                set-node
                (make-project-set-iterator
                 input calls
                 :attempt-function
                 (when bare-p
                   (lambda (environment set-values step-set)
                     (setf attempt-values (copy-seq cache)
                           attempt-origins (and capture-p (copy-seq cache-origins)))
                     (loop for target in targets for index from 0
                           for expression = (getf target :expr)
                           do (cond
                                ((and (eq (first expression) :col)
                                      (< width (second expression))
                                      (<= (second expression) (+ width (length calls))))
                                 (let ((slot (- (second expression) width 1)))
                                   (funcall step-set slot)
                                   (setf (aref attempt-values index) (aref set-values slot))))
                                ((aref deferred index)
                                 (multiple-value-bind (value origin)
                                     (if capture-p
                                         (eval-expr-with-origin expression environment *query-row-origins*)
                                         (values (eval-expr expression environment) nil))
                                   (setf (aref attempt-values index) value)
                                   (when attempt-origins
                                     (setf (aref attempt-origins index) origin)))))))))))
             (output
               (instrument-physical-plan-iterator
                project
                (make-mapping-sql-iterator
                 expanded
                 (lambda (environment)
                   (if bare-p
                       (values (cons attempt-values environment) t attempt-origins)
                       (let ((*query-row-origins*
                               (and capture-p
                                    (concatenate 'vector cache-origins *query-row-origins*))))
                         (multiple-value-bind (row origins)
                             (finish-sort-project-row (cons cache environment) targets deferred)
                           (values row t origins)))))))))
        (if (eq (first node) :top-n)
            (make-limit-sql-iterator (third node) output)
            output)))))

(defstruct join-memo-entry
  key rows presence bytes replayed-p)

(defun lateral-equality-key (node)
  "Return the only external column of a plain filtered table projection.
Whitelist the whole inner plan so no other parameter, volatile expression
or nested subquery can affect a cached result."
  (let* ((input (fourth node))
         (project (if (and (eq (first input) :limit) (integerp (second input))
                           (null (cdddr input)))
                      (third input) input))
         (filter (and (eq (first project) :project) (third project)))
         (qual (and (eq (first filter) :filter) (second filter)))
         (scan (and qual (third filter))))
    (when (and (eq (first qual) :binop) (equal (second qual) "=")
               (null (cdddr project))
               (every (lambda (target) (eq (first (getf target :expr)) :col))
                      (second project))
               (or (eq (first scan) :seq-scan)
                   (and (eq (first scan) :index-scan) (equal (fifth scan) qual)
                        (null (sixth scan)) (null (physical-index-scan-parameter scan)))))
      (let ((a (third qual)) (b (fourth qual)))
        (when (eq (first a) :outer-ref) (rotatef a b))
        (when (eq (first a) :col)
          (values (immediate-outer-column b) scan))))))

(defun join-probe-binding (join inner relations)
  "Return the optional memo slot, index kind, scan and runtime key.
Reordered joins place outer values in original query slots. They can
reuse a direct index scan without caching rows or assuming a dense
outer prefix. Origins and prefixed environments need the general path."
  (when (or *datum-origin-capture* (getf join :qual-prefix-width))
    (return-from join-probe-binding nil))
  (let ((reordered-p (getf join :reordered)))
    (multiple-value-bind (key scan)
        (case (first inner)
          (:subquery-scan (unless reordered-p (lateral-equality-key inner)))
          (:index-scan
           (let ((parameter (physical-index-scan-parameter inner)))
             (when (and (null (sixth inner)) (eq (first parameter) :col)
                        (equality-column-references (fifth inner)))
               (values parameter inner)))))
      (when (and key (member (expr-type key) '(:int2 :int4 :int8 :uuid :varchar :text)))
        (let ((relation (physical-scan-relation scan relations))
              (slot (1- (second key))))
          (when (or (minusp slot) (getf relation :row-source))
            (return-from join-probe-binding nil))
          (if reordered-p
              ;; The planner restricts parameters to already joined relations.
              ;; Their slots can follow this scan or leave gaps before it.
              (multiple-value-bind (start end) (join-input-slot-bounds join)
                (when (and (< slot (or (getf relation :environment-width) 0))
                           (or (< slot start) (>= slot end)))
                  (values nil :direct scan key)))
              (when (< slot (getf join :left-width))
                (values slot
                        (when (eq (first scan) :index-scan)
                          (if (eq (first inner) :index-scan) :direct :lateral))
                        scan key))))))))

(defun join-memo-scalar-p (value)
  (or (eq value +null+) (integerp value) (stringp value)
      (typep value '(simple-array (unsigned-byte 8) (*)))))

(defstruct (join-memo-text-key (:constructor make-join-memo-text-key (sample prefix middle suffix)))
  "PREFIX and SUFFIX count characters shared with the ends of SAMPLE.
MIDDLE owns the intervening characters of this key."
  sample prefix middle suffix)

(defun join-memo-key-equal (key stored)
  "Compare a probe to an owned key without expanding packed character codes."
  (cond ((sql-uuid-p key)
         (and (sql-uuid-p stored) (zerop (sql-uuid-compare key stored))))
        ((and (stringp key) (typep stored '(simple-array (unsigned-byte 16) (*))))
         (and (= (length key) (length stored))
              (loop for ch across key for code across stored
                    always (= (char-code ch) code))))
        ((and (stringp key) (join-memo-text-key-p stored))
         (let* ((sample (join-memo-text-key-sample stored))
                (prefix (join-memo-text-key-prefix stored))
                (middle (join-memo-text-key-middle stored))
                (suffix (join-memo-text-key-suffix stored))
                (end (+ prefix (length middle))))
           (and (= (length key) (+ end suffix))
                (string= key middle :start1 prefix :end1 end)
                (string= key sample :end1 prefix :end2 prefix)
                (or (zerop suffix)
                    (string= key sample :start1 end :start2 (- (length sample) suffix))))))
        (t (equal key stored))))

(defconstant +join-memo-entry-overhead+ 96)

(defconstant +join-memo-probe-width+ 4)

(defun join-memo-slot-count (budget)
  (min 4093 (floor budget +join-memo-entry-overhead+)))

(defun join-memo-admission-mode (kind offset outer relations)
  "Allow first-probe fills when analyzed keys should recur and fit the directory.
Like cost_memoize_rescan, compare distinct parameters with calls and cache
capacity. Only an unfiltered base scan supplies both estimates directly.
Actual entry charges and completed probes still govern retention and reuse."
  (let* ((relation (and (eq kind :direct) offset (eq (first outer) :seq-scan)
                        (physical-scan-relation outer relations)))
         (table (unless (getf relation :row-source) (getf relation :table)))
         (stats (and table (pg-class-statistics table)))
         (rows (and stats (pg-table-statistics-row-count stats)))
         (groups (and rows (explain-column-groups table (1+ offset) rows))))
    (if (and groups (<= (* 2 groups) rows)
             (<= groups (join-memo-slot-count (effective-query-work-memory-bytes))))
        :repeating
        kind)))

(defun begin-join-memo-entry (key available &optional sample)
  "Own the probe key only if it fits. A wide SBCL string uses four bytes
per scalar. Share equal ends with the probe's already charged sample if
the descriptor and middle cost less than even a two-byte copy. Otherwise
pack BMP keys and keep supplementary characters at full width."
  (let* ((wide (typep key '(simple-array character (*))))
         (packed-bytes (when wide (+ +query-spill-vector-overhead+ (* 2 (length key)))))
         (room (- available +join-memo-entry-overhead+))
         (overhead (* 2 +query-spill-vector-overhead+))
         (limit (when (and wide sample) (min room (1- packed-bytes)))))
    (when (and limit (<= overhead limit))
      (let* ((prefix (or (string/= key sample) (length key)))
             ;; Even when the prefix suffices for admission, keeping a
             ;; common suffix can crowd later keys out of work_mem.
             (end (or (mismatch key sample :from-end t :start1 prefix :start2 prefix)
                      prefix))
             (bytes (+ overhead (* 4 (- end prefix)))))
        (when (<= bytes limit)
          (return-from begin-join-memo-entry
            (make-join-memo-entry
             :key (make-join-memo-text-key sample prefix (subseq key prefix end)
                                           (- (length key) end))
             :bytes (+ +join-memo-entry-overhead+ bytes))))))
    (let* ((pack (and wide (<= packed-bytes room)
                      (loop for ch across key always (< (char-code ch) #x10000))))
           (bytes (if pack packed-bytes (query-spill-value-size key))))
      (when (<= bytes room)
        (make-join-memo-entry
         :key (cond (pack (map '(simple-array (unsigned-byte 16) (*)) #'char-code key))
                    ((sql-uuid-p key) (sql-uuid-from-octets (sql-uuid-bytes key)))
                    (t (copy-query-sort-value key)))
         :bytes (+ +join-memo-entry-overhead+ bytes))))))

(defun join-memo-text-sample (entry allowance)
  "Select an owned prefix source only after a complete result fits.
Keep its charge separate so evicting ENTRY cannot refund shared storage.
Packed keys need a character copy for STRING/=. Full-width keys can
transfer their existing storage to the probe."
  (let* ((key (join-memo-entry-key entry))
         (packed (typep key '(simple-array (unsigned-byte 16) (*)))))
    (when (and (or packed (typep key '(simple-array character (*))))
               (> (* 2 (length key)) +query-spill-vector-overhead+))
      (if packed
          (let ((bytes (+ +query-spill-vector-overhead+ (* 4 (length key)))))
            (when (<= bytes allowance)
              (values (map 'string #'code-char key) bytes)))
          (let ((bytes (query-spill-value-size key)))
            (when (<= bytes allowance)
              (decf (join-memo-entry-bytes entry) bytes)
              (values key 0)))))))

(defun join-memo-admission-bits (slots)
  "Use one byte per slot, leaving one bit unused so the bitmap length
is odd and coprime to the slot count. Otherwise strided hashes can share
both the admission bit and the home slot, triggering needless row copies."
  (1- (* 8 slots)))

(defun join-memo-string-hash (key)
  "Hash ASCII blocks four characters at a time and other blocks one scalar
at a time. SXHASH visits each character
serially on SBCL, and the SQL byte hash would require encoding a new vector.
The hash only selects slots. Every candidate still needs a full key check."
  (declare (type string key) (optimize (speed 3)))
  (let* ((n (length key)) (end (logandc2 n 3))
                          (h (ldb (byte 32 0) n)))
    (declare (type (unsigned-byte 32) h))
    (when (< n 32) (return-from join-memo-string-hash (sxhash key)))
    (flet ((mix (x)
             (setf h (ldb (byte 32 0) (* (logxor h x) 16777619)))))
      (declare (inline mix))
      (cond
        #+(and x86-64 sb-unicode)
        ;; SBCL Unicode base strings contain only ASCII. Read complete
        ;; little-endian words while pinned, leaving the tail to CHAR.
        ((typep key 'simple-base-string)
         (sb-sys:with-pinned-objects (key)
           (let ((sap (sb-sys:vector-sap key)))
             (loop for i fixnum from 0 below end by 4 do
               (mix (sb-sys:sap-ref-32 sap i))))))
        (t
         ;; Wide and displaced ASCII strings must select the same slots.
         (flet ((blocks (s)
                  (loop for i fixnum from 0 below end by 4
                        for a = (char-code (char s i))
                        for b = (char-code (char s (+ i 1)))
                        for c = (char-code (char s (+ i 2)))
                        for d = (char-code (char s (+ i 3)))
                        do (if (<= (logior a b c d) 127)
                               (mix (logior a (ash b 8) (ash c 16) (ash d 24)))
                               (progn (mix a) (mix b) (mix c) (mix d))))))
           (declare (inline blocks))
           (etypecase key
             ((simple-array character (*)) (blocks key))
             (string (blocks key))))))
      (loop for i fixnum from end below n do (mix (char-code (char key i))))
      (logxor h (ash h -16)))))

(defun join-memo-row-size (row stored)
  "Return the retained charge and one column recoverable from a matching
probe. Compare the actual value because a LATERAL projection can change
the column or omit the key entirely."
  (let ((bytes (+ 32 +query-spill-vector-overhead+)) (slot nil))
    (dotimes (i (length row) (values bytes slot))
      (let ((value (svref row i)))
        (cond ((and (null slot)
                    (or (sql-uuid-p value) (typep value '(simple-array character (*))))
                    (join-memo-key-equal value stored))
               ;; Charge the slot index cons and the placeholder word.
               (setf slot i)
               (incf bytes (+ +query-spill-cons-overhead+ 8)))
              ((join-memo-scalar-p value) (incf bytes (query-spill-value-size value)))
              ;; COPY-QUERY-SORT-VALUE borrows UUID objects. Only the
              ;; omitted column can safely refer to a reusable UUID.
              (t (return nil)))))))

(defun copy-join-memo-row (row slot)
  "Omit the matched key at SLOT. Only these rows need a slot index on replay."
  (if slot
      (let ((copy (make-array (length row) :initial-element nil)))
        (dotimes (i (length row) (cons slot copy))
          (unless (= i slot)
            (setf (svref copy i) (copy-query-sort-value (svref row i))))))
      (copy-query-sort-value row)))

(defun copy-join-memo-key (stored)
  "Restore an owned string or UUID from the cache. A previous writable result
may already have exposed the outer key to mutation."
  (etypecase stored
    (sql-uuid (sql-uuid-from-octets (sql-uuid-bytes stored)))
    (string (copy-seq stored))
    ((simple-array (unsigned-byte 16) (*)) (map 'string #'code-char stored))
    (join-memo-text-key
     (let* ((sample (join-memo-text-key-sample stored))
            (prefix (join-memo-text-key-prefix stored))
            (middle (join-memo-text-key-middle stored))
            (suffix (join-memo-text-key-suffix stored))
            (end (+ prefix (length middle)))
            (text (make-string (+ end suffix) :element-type 'character)))
       (replace text sample :end1 prefix)
       (replace text middle :start1 prefix)
       (replace text sample :start1 end :start2 (- (length sample) suffix))))))

(defun replay-join-memo-row (row key entry borrow-p)
  "Fill the omitted column in a private vector. Writable results must also
own the reconstructed key and all other mutable fields."
  (let ((result (if borrow-p (copy-seq (cdr row)) (copy-query-sort-value (cdr row)))))
    (setf (svref result (car row)) (if borrow-p key (copy-join-memo-key (join-memo-entry-key entry))))
    result))

(defun make-join-memo-probe (offset &optional admission)
  "Return a lookup, a row collector and a completion callback for one join.
Bound lookups to four slots and charge retained copies
against work_mem before copying. A full cluster evicts one entry, while a
result too large for the remaining budget bypasses the cache. Unlike the
replay spool we need keyed lookups and never spill speculative results."
  (let* ((budget (effective-query-work-memory-bytes))
         (size (join-memo-slot-count budget)))
    (when (plusp size)
      (let ((slots (make-array size :initial-element nil))
            ;; LATERAL and repeated keys admit first probes until the last
            ;; quarter of work_mem. Other direct lookups wait for a repeat.
            ;; The first replay of each nonempty entry also admits up to
            ;; four new bits. A single hot entry cannot sustain that window.
            ;; Bitmap aliases can trigger a fill but never authorize replay.
            (reserve (floor budget 4))
            ;; Four adjacent slots can evict each other on every cycle
            ;; through a strided key set. For recurring keys use the hash
            ;; quotient as a second hash. Three steps span less than SIZE,
            ;; so the four candidate slots are distinct even after wrap.
            (max-step (when (and (eq admission :repeating) (>= size +join-memo-probe-width+))
                        (floor (1- size) (1- +join-memo-probe-width+))))
            (early-probes (when (eq admission :direct) 0))
            (seen (when admission
                    (make-array (join-memo-admission-bits size) :element-type 'bit :initial-element 0)))
            (available (- budget 128 (* (if admission 9 8) size)))
            (sample-limit (floor budget 32)) (sample nil) (pending nil) (index 0))
        (flet ((lookup (left)
                 (setf pending nil)
                 (let* ((key (aref left offset))
                        (hash (cond ((sql-uuid-p key) (sql-uuid-hash key))
                                    ((stringp key) (join-memo-string-hash key))
                                    ((or (eq key +null+) (integerp key)) (sxhash key))
                                    (t (return-from lookup nil)))))
                   (when seen
                     (let ((bit (mod hash (length seen))))
                       (when (zerop (sbit seen bit))
                         (setf (sbit seen bit) 1)
                         (when (or (<= available reserve) (eql early-probes 0))
                           (return-from lookup nil))
                         (when early-probes (decf early-probes)))))
                   (multiple-value-bind (quotient home) (floor hash size)
                     ;; A short probe handles collisions without an unbounded
                     ;; search. If the cluster is full, evict its home entry.
                     (setf index nil)
                     (loop with step = (if max-step (1+ (mod quotient max-step)) 1)
                           repeat (min size +join-memo-probe-width+)
                           for slot = home then (let ((next (+ slot step)))
                                                  (if (< next size) next (- next size)))
                           for entry = (svref slots slot)
                           ;; An abandoned fill may leave a hole before a hit.
                           if entry
                             do (let ((stored (join-memo-entry-key entry)))
                                  (when (join-memo-key-equal key stored)
                                    (when (and early-probes (join-memo-entry-rows entry)
                                               (not (join-memo-entry-replayed-p entry)))
                                      (setf (join-memo-entry-replayed-p entry) t
                                            early-probes 4))
                                    (return-from lookup entry)))
                           else do (unless index (setf index slot)))
                     (unless index (setf index home))
                     (let ((old (svref slots index)))
                       (when old
                         (incf available (join-memo-entry-bytes old))
                         (setf (svref slots index) nil))))
                   (setf pending (begin-join-memo-entry key available sample))
                   nil))
               (remember (row origins presence)
                 (when pending
                   (multiple-value-bind (bytes slot)
                       (when (and (not origins) (simple-vector-p row))
                         (join-memo-row-size row (join-memo-entry-key pending)))
                     (if (and bytes (<= (+ bytes (join-memo-entry-bytes pending)) available))
                         (progn
                           (incf (join-memo-entry-bytes pending) bytes)
                           ;; Both admitted scans have one stable source identity.
                           (setf (join-memo-entry-presence pending) presence)
                           (push (copy-join-memo-row row slot) (join-memo-entry-rows pending)))
                         (setf pending nil)))))
               (complete ()
                 (when pending
                   (decf available (join-memo-entry-bytes pending))
                   (unless sample
                     (multiple-value-bind (source bytes)
                         (join-memo-text-sample pending (min available sample-limit))
                       (when source
                         (setf sample source)
                         (decf available bytes))))
                   (setf (join-memo-entry-rows pending) (nreverse (join-memo-entry-rows pending))
                         (svref slots index) pending
                         pending nil))))
          (values #'lookup #'remember #'complete))))))

(defun make-lateral-join-iterator (join left right-factory &optional metadata memo-offset admission reuse-row-p)
  ;; A hit replays only the inner rows. The join qual still sees every left row.
  (multiple-value-bind (qualify mode extend) (bind-select-join-pair join reuse-row-p)
    (multiple-value-bind (probe remember complete)
        (when memo-offset (make-join-memo-probe memo-offset admission))
      (let ((left-join-p (eq (getf join :type) :left))
            (borrow-p (eq mode :read-only))
            ;; The factory's optional second value ends a private probe.
            ;; On success RIGHT remains registered across memo hits until
            ;; the next rescan or the parent join's final close.
            (cached nil) (rows nil) (right nil) (finish-probe nil)
            (current-left nil) (left-origins nil) (left-presence nil) (left-present nil) (matched nil)
            (null-right (make-array (getf join :right-width) :initial-element +null+)))
        (make-sql-iterator
         (lambda ()
           (loop
             (unless left-present
               (multiple-value-bind (row present origins toast presence) (sql-iterator-next left)
                 (declare (ignore toast))
                 (setf current-left row left-present present
                       left-origins origins left-presence presence))
               (unless left-present (return (values nil nil)))
               (setf matched nil
                     cached (and probe (funcall probe current-left))
                     rows (and cached (join-memo-entry-rows cached)))
               (unless cached
                 (multiple-value-setq (right finish-probe)
                   (funcall right-factory current-left left-origins left-presence))))
             (multiple-value-bind (row present right-origins toast right-presence)
                 (if cached
                     (progn
                       (check-for-interrupts)
                       (when rows
                         (let ((row (pop rows)))
                           (values (cond ((consp row)
                                          (replay-join-memo-row row (aref current-left memo-offset)
                                                                cached borrow-p))
                                         (borrow-p row)
                                         (t (copy-query-sort-value row)))
                                   t nil nil (join-memo-entry-presence cached)))))
                     (sql-iterator-next right))
               (declare (ignore toast))
               (when (and remember present (not cached))
                 (funcall remember row right-origins right-presence))
               (if present
                   (multiple-value-bind (joined origins presence)
                       (funcall qualify current-left row left-origins right-origins
                                left-presence right-presence)
                     (cond (joined
                            (setf matched t)
                            ;; A completed replay has no inner iterator to drain.
                            (when (and cached (null rows)) (setf left-present nil))
                            (return (values joined t origins nil presence)))
                           (metadata
                            (incf (plan-node-metadata-filtered-row-count metadata)))))
                   (progn
                     (unless cached
                       (unless (and finish-probe (funcall finish-probe right))
                         (close-sql-iterator right)
                         (setf right nil))
                       (when complete (funcall complete)))
                     (setf left-present nil)
                     (when (and (not matched) left-join-p)
                       (return (funcall extend current-left left-origins left-presence null-right nil))))))))
         (lambda ()
           (close-sql-iterator right)
           (close-sql-iterator left)
           (setf current-left nil left-origins nil)))))))

(defun collect-integer-join-key (probe key)
  "Observe keys before rejecting pairs, including when the outer key is NULL."
  (let ((collect (count-join-probe-collect probe)))
    (cond ((eq key +null+))
          ((not (integerp key)) (setf (count-join-probe-collect probe) nil))
          ((eq collect :bounds)
           (setf (count-join-probe-minimum probe) (min key (or (count-join-probe-minimum probe) key))
                 (count-join-probe-maximum probe) (max key (or (count-join-probe-maximum probe) key))))
          (t (incf (aref collect (- key (count-join-probe-minimum probe))))))))

(defun integer-join-candidate-p (left right offsets probe)
  "Reject nonmatches without copying a replayed row or combining environments."
  (let ((a (aref left (car offsets)))
        (b (aref right (cdr offsets))))
    (when (and probe (count-join-probe-collect probe))
      (collect-integer-join-key probe b))
    (cond ((or (eq a +null+) (eq b +null+)) nil)
          ((and (integerp a) (integerp b)) (values (= a b) t))
          (t t))))

(defun integer-join-frequency (probe counts key)
  (cond ((hash-table-p counts) (gethash key counts 0))
        ((or (eq key +null+) (< key (count-join-probe-minimum probe))
             (> key (count-join-probe-maximum probe))) 0)
        (t (aref counts (- key (count-join-probe-minimum probe))))))

(defun count-join-probe-matches (probe row)
  "Use a whole-page count or look up a single ordinary left row."
  (let ((counts (count-join-probe-counts probe)))
    (when counts
      (if (integerp row) row
          (let ((key (aref row (count-join-probe-slot probe))))
            (when (or (integerp key) (eq key +null+))
              (integer-join-frequency probe counts key)))))))

(defun bind-range-join-operand (expression start end width)
  (multiple-value-bind (local side) (local-join-operand expression start end width)
    (when local (values (make-simple-routine-expression-evaluator local :row) side))))

(defun make-integer-range-counter (store rows inner outer operator reversed-p)
  "Index non-NULL inner values for COUNT without retaining joined rows.
The replay stays owned by STORE. Reserve a signed int8 slot per row and
the vector header within its remaining budget. Use one boundary for an ordered
comparison or two to isolate all duplicates for equality and its negator."
  (let* ((spool (query-replay-store-spool store))
         (metadata-p (or (query-replay-store-capture-origins-p store)
                         (query-replay-store-capture-presence-p store))))
    (when (<= (+ (query-row-spool-memory-bytes spool) 128 (* 8 (length rows)))
              (query-row-spool-memory-limit spool))
      (let* ((keys (make-array (length rows) :element-type '(signed-byte 64) :fill-pointer 0))
             (predicate (signed-integer-filter-operator operator reversed-p))
             (exclude-p (equal operator "<>"))
             (two-bounds-p (or exclude-p (equal operator "=")))
             (ascending-p (or two-bounds-p (funcall predicate 1 0)))
             (comparisons 0))
        (loop for item across rows
              do (check-for-interrupts)
                 (let ((key (funcall inner (if metadata-p (first item) item))))
                   (unless (eq key +null+) (vector-push key keys))))
        (setf keys (sort keys (lambda (a b)
                                (when (zerop (mod (incf comparisons) +radix-sort-chunk-positions+))
                                  (check-for-interrupts))
                                (if ascending-p (< a b) (> a b)))))
        (flet ((boundary (value test)
                 (let ((low 0) (high (length keys)))
                   (loop while (< low high)
                         for mid = (ash (+ low high) -1)
                         do (if (funcall test value (aref keys mid))
                                (setf low (1+ mid))
                                (setf high mid)))
                   low)))
          (if two-bounds-p
              (lambda (row)
                (let ((value (funcall outer row)))
                  (if (eq value +null+) 0
                      (let ((matches (- (boundary value #'>=)
                                        (boundary value #'>))))
                        (if exclude-p (- (length keys) matches) matches)))))
              (lambda (row)
                (let ((value (funcall outer row)))
                  (if (eq value +null+) 0 (boundary value predicate))))))))))

(defun bind-range-join-count (join store)
  "Only replace repeated inner scans after the first complete replay.
The first pass evaluates every inner expression in normal execution order.
Keep empty, spilled and correlated inputs on the ordinary path."
  (let ((qual (getf join :qual))
        (rows (query-replay-store-memory-rows store)))
    (when (and (query-replay-store-eof-p store) (plusp (length rows))
               (not (getf join :qual-prefix-width))
               (consp qual) (eq (first qual) :binop)
               (integer-row-comparison-p qual))
      (multiple-value-bind (start end width) (join-input-slot-bounds join)
        (multiple-value-bind (a side-a) (bind-range-join-operand (third qual) start end width)
          (multiple-value-bind (b side-b) (bind-range-join-operand (fourth qual) start end width)
            (when (and a b (not (eq side-a side-b)))
              (let ((reversed-p (eq side-a :inner)))
                (when reversed-p (rotatef a b))
                (make-integer-range-counter store rows b a (second qual) reversed-p)))))))))

(defun cached-integer-join-counts (store right-offset)
  "Index a small, sealed inner replay by non-NULL integer key."
  (let ((rows (query-replay-store-memory-rows store))
        (metadata-p (or (query-replay-store-capture-origins-p store)
                        (query-replay-store-capture-presence-p store))))
    (when (and rows (<= (length rows) 32))
      (let ((counts (make-hash-table :test #'eql)))
        (loop for value across rows
              for right = (if metadata-p (first value) value)
              for key = (aref right right-offset)
              do (cond ((integerp key) (incf (gethash key counts 0)))
                       ((not (eq key +null+))
                        (return-from cached-integer-join-counts nil))))
        counts))))

(defun make-integer-join-frequencies (probe spool)
  "Use the observed key span, independent of signed key width or offset.
Budget the counters alongside retained rows or the sealed spill reader.
Limit the vector to at most one counter per inner row."
  (when (count-join-probe-minimum probe)
    (let* ((span (1+ (- (count-join-probe-maximum probe) (count-join-probe-minimum probe))))
           (rows (query-row-spool-count spool))
           (bits (cond ((< rows (ash 1 16)) 16) ((< rows (ash 1 32)) 32) (t 64)))
           (buffer (if (query-row-spool-pathname spool) (query-row-spool-compact-buffer-size spool) 0)))
      (when (and (<= span rows) (< span array-dimension-limit)
                 (<= (+ (query-row-spool-memory-bytes spool) buffer 128 (* span (/ bits 8)))
                     (query-row-spool-memory-limit spool)))
        (make-array span :element-type (list 'unsigned-byte bits) :initial-element 0)))))

(defun finish-integer-join-pass (probe store right-offset)
  "Keep the immediate lookup for tiny resident inputs. Larger inputs
can fill bounded counters during the next ordinary rewind, avoiding
a second reader and doing no extra work on the inner producer."
  (let ((collect (shiftf (count-join-probe-collect probe) nil)))
    (cond ((eq collect :bounds)
           (unless (setf (count-join-probe-counts probe) (cached-integer-join-counts store right-offset))
             (setf (count-join-probe-collect probe)
                   (make-integer-join-frequencies probe (query-replay-store-spool store)))))
          (collect (setf (count-join-probe-counts probe) collect)))))

(defun make-nested-loop-replay (right memory fixed-presence)
  "Keep a single scan's immutable presence vector in the join, outside its rows.
A compact replay otherwise copies and spills that vector for every tuple.
For varying presence or datum origins, retain the full per-row metadata."
  (if fixed-presence
      (progn
        (assert (not *datum-origin-capture*))
        (%make-query-replay-store
         :producer right
         :spool (make-compact-query-row-spool (max 1 (- memory (query-spill-value-size fixed-presence))))))
      (make-query-replay-store right memory nil t)))

(defun pull-nested-loop-outer (left resident reduce-inner)
  "After the first pass, skip only inner scans reduced in their entirety.
Each new outer row still polls and carries its own iterator context."
  (if (and resident reduce-inner)
      (loop (multiple-value-bind (row present origins toast presence) (sql-iterator-next left)
              (unless (and present (funcall reduce-inner row resident))
                (return (values row present origins toast presence)))))
      (sql-iterator-next left)))

(defun pull-nested-loop-inner (reader polled-p rows index)
  "Use the join's ordinal directly for sealed read-only rows without metadata.
The first pass, spills and candidate filters require the replay reader."
  (unless polled-p (check-for-interrupts))
  (if rows
      (when (< index (length rows)) (values (aref rows index) t))
      (sql-iterator-next-after-poll reader)))

;; The join owns LEFT and a replay store owning RIGHT.  A fresh reader scans
;; RIGHT for each left row; right/full joins make one final pass for unmatched
;; rows.  Closing the join closes the active reader, both inputs and match map.
(defun make-nested-loop-iterator (join left right &optional metadata count-only-p reuse-row-p probe fixed-presence reduce-inner)
  "Join LEFT with RIGHT, retaining the inner rows for successive outer rows.
The iterator owns both inputs and its replay store. A sealed replay reader can
rewind for reuse, and closing the iterator releases the reader and store.
With REUSE-ROW-P the read-only row expires at the next pull. MIN and MAX can
retain a replayed datum since refilling the row overwrites only its slots."
  (let* ((qual (getf join :qual))
         (outer-p (member (getf join :type) '(:right :full)))
         (spool-memory (nested-loop-spool-memory outer-p))
         (match-memory (nested-loop-match-memory spool-memory))
         (store (make-nested-loop-replay right spool-memory fixed-presence))
         (reader nil) (rewind-reader nil) (current-left nil) (left-origins nil) (left-presence nil) (left-present nil)
         (key-offsets (integer-join-key-offsets join qual))
         (probe (when (and count-only-p key-offsets (eq (getf join :type) :inner))
                  (or probe (make-count-join-probe :slot (car key-offsets)))))
         (range-count (and count-only-p (not (or probe metadata *datum-origin-capture*))
                           (eq (getf join :type) :inner) :pending))
         (candidate-proven-p nil)
         (candidate-p (when key-offsets
                        (lambda (row)
                          (multiple-value-bind (candidate proven)
                              (integer-join-candidate-p current-left row key-offsets probe)
                            (setf candidate-proven-p proven)
                            (if (and candidate proven count-only-p) :count-match candidate)))))
         (left-done nil) (left-seen nil) (matched nil) (right-phase nil)
         (right-index 0) (resident nil)
         (matches nil)
         (qualify nil) (join-mode nil) (extend nil)
         (null-left (make-array (getf join :left-width) :initial-element +null+))
         (null-right (make-array (getf join :right-width) :initial-element +null+)))
    (multiple-value-setq (qualify join-mode extend) (bind-select-join-pair join reuse-row-p))
    (make-sql-iterator
     (lambda ()
       ;; Entry already polled. Only forward that check to a resumed inner scan.
       ;; Fetching a new left row or rejecting a pair requires another check.
       (loop for polled-p = left-present then nil do
         (unless (or left-present left-done)
           (multiple-value-bind (row present origins toast presence) (pull-nested-loop-outer left resident reduce-inner)
             (declare (ignore toast))
             (setf current-left row left-present present
                   left-origins origins left-presence presence))
           (unless left-present (setf left-done t))
           (when left-present
             (when (and outer-p (not left-seen))
               (setf matches (make-query-match-map match-memory)))
             (setf left-seen t matched nil right-index 0)
             (when (and reader (eq range-count :pending))
               (setf range-count (bind-range-join-count join store)))
             (let ((count (cond (probe (count-join-probe-matches probe current-left))
                                ((and reader range-count) (funcall range-count current-left)))))
               (when count
                 (setf left-present nil)
                 (return (values count t))))
             (unless reader
               (multiple-value-setq (reader rewind-reader)
                 (make-query-replay-reader store :candidate-p candidate-p :rewind-p t :row-mode join-mode)))))
         (when (and left-done (not outer-p)) (return (values nil nil)))
         (when (and left-done (not right-phase))
           (setf right-phase t right-index 0 resident nil)
           (when left-seen
             (close-sql-iterator reader)
             (setf reader (make-query-replay-reader store)
                   rewind-reader nil)
             (query-match-map-finish matches)))
         ;; With no left rows, nothing will replay the right input or consult the match map.
         (multiple-value-bind (row present right-origins toast right-presence)
             (pull-nested-loop-inner (if left-seen reader right) polled-p resident right-index)
           (declare (ignore toast))
           (when (and fixed-presence present left-seen)
             (setf right-presence fixed-presence))
           (cond
             (right-phase
              (unless present
                (unless left-seen (close-sql-iterator right))
                (return (values nil nil)))
              (let ((index right-index))
                (incf right-index)
                (unless (and left-seen (query-match-map-matched-p matches index))
                  (return (funcall extend row right-origins right-presence null-left t)))))
             (present
              (when (and matches (= (query-match-map-count matches) right-index))
                (query-match-map-append matches))
              (let ((index right-index))
                (incf right-index)
                ;; The reader still counts a rejected candidate as a right row.
                (multiple-value-bind (joined origins presence)
                    (when row
                      (if (and count-only-p candidate-proven-p)
                          #()
                          (funcall qualify current-left row left-origins right-origins
                                   left-presence right-presence candidate-proven-p)))
                  (cond (joined
                         (setf matched t)
                         (when matches (query-match-map-mark matches index))
                         (return (values joined t origins nil presence)))
                        (metadata
                         (incf (plan-node-metadata-filtered-row-count metadata)))))))
             (t
              (if (and rewind-reader (funcall rewind-reader))
                  (cond ((and probe (count-join-probe-collect probe))
                         (finish-integer-join-pass probe store (cdr key-offsets)))
                        ((and fixed-presence (eq join-mode :read-only) (not candidate-p))
                         (setf resident (query-replay-store-memory-rows store))))
                  (progn
                    (close-sql-iterator reader)
                    (setf reader nil rewind-reader nil)))
              (setf left-present nil)
              (when (and (not matched) (member (getf join :type) '(:left :full)))
                (return (funcall extend current-left left-origins left-presence null-right nil))))))))
     (lambda ()
       (close-sql-iterator reader)
       (close-sql-iterator left)
       (when probe (setf (count-join-probe-counts probe) nil (count-join-probe-collect probe) nil))
       (close-query-replay-store store)
       (when matches
         (close-query-match-map matches)
         (when (query-match-map-pathname matches)
           (delete-query-temp-file (query-match-map-pathname matches))))
       (setf resident nil range-count nil current-left nil left-origins nil)))))

(defmacro with-plan-resource-target ((metadata usage) &body body)
  "Keep inclusive counters for this pull, including on nonlocal exit.
The dynamic binding follows nested pulls without allocating per row."
  (let ((node (gensym)) (target (gensym)) (targets (gensym)))
    `(let* ((,node ,metadata)
            (,target (or (plan-node-metadata-resources ,node)
                         (setf (plan-node-metadata-resources ,node)
                               (make-statement-resource-usage))))
            (,targets (list* ,usage ,target *plan-resource-targets*)))
       (declare (dynamic-extent ,targets))
       (let ((*plan-resource-targets* ,targets)) ,@body))))

(declaim (inline record-plan-pull-time))
(defun record-plan-pull-time (metadata started first-p)
  "Charge the first pull to startup even when it finds no rows."
  (let ((elapsed (- (funcall *statement-observation-clock*) started)))
    (incf (plan-node-metadata-actual-total-time-ticks metadata) elapsed)
    (when first-p
      (incf (plan-node-metadata-actual-startup-time-ticks metadata) elapsed))))

(defun bitmap-input-observer (metadata-map)
  "Account synchronous producers like pull nodes, with startup covering
the entire collection and zero rows for Boolean map operations."
  (lambda (node collect)
    (let ((metadata (gethash node metadata-map))
          (started (when (eq *query-plan-instrumentation-p* t)
                     (funcall *statement-observation-clock*))))
      (incf (plan-node-metadata-actual-loops metadata))
      (unwind-protect
           (incf (plan-node-metadata-actual-row-count metadata)
                 (if *statement-resource-usage*
                     (with-plan-resource-target (metadata *statement-resource-usage*) (funcall collect))
                     (funcall collect)))
        (when started (record-plan-pull-time metadata started t))))))

(defun instrument-physical-plan-iterator (node input)
  "Count and time pulls from INPUT when execution instrumentation is enabled."
  (unless *query-plan-instrumentation-p*
    (return-from instrument-physical-plan-iterator input))
  (let ((metadata (and *cte-active-plan* (gethash node (query-plan-metadata *cte-active-plan*))))
        (started-p nil))
    (unless metadata (return-from instrument-physical-plan-iterator input))
    (flet ((pull ()
             ;; The caller has already polled before entering this wrapper.
             (multiple-value-bind (row present origins toast-context presence)
                 (sql-iterator-next-after-poll input)
               (when (and *query-plan-instrumentation-p* present)
                 (incf (plan-node-metadata-actual-row-count metadata)))
               (values row present origins toast-context presence))))
      (declare (inline pull))
      (make-sql-iterator
       (lambda ()
         (let* ((mode *query-plan-instrumentation-p*)
                (started (when (eq mode t) (funcall *statement-observation-clock*)))
                (first-p (not started-p))
                (usage (and mode *statement-resource-usage*)))
           (when (and mode first-p)
             (incf (plan-node-metadata-actual-loops metadata))
             (setf started-p t))
           (flet ((measure ()
                    (if usage (with-plan-resource-target (metadata usage) (pull)) (pull))))
             (declare (inline measure))
             (if started
                 (unwind-protect (measure)
                   (record-plan-pull-time metadata started first-p))
                 (measure)))))
       (lambda () (close-sql-iterator input))))))

(defun make-physical-plan-iterator (node relations &optional sorted-item-consumer)
  (case (first node)
    ((:distinct-on :hash-distinct-on)
     (%make-physical-plan-iterator (third node) relations sorted-item-consumer node))
    ((:sort :top-n)
     (%make-physical-plan-iterator node relations sorted-item-consumer))
    (otherwise
     (instrument-physical-plan-iterator
      node (%make-physical-plan-iterator node relations sorted-item-consumer)))))

(defun terminal-wire-column-slot (node)
  "Recognize a root projection whose wire consumer only needs one column."
  (when (eq (first node) :project)
    (let* ((targets (second node))
           (expression (getf (first targets) :expr)))
      (when (and (eq (first expression) :col)
                 (null (rest targets))
                 (null (project-set-projection-node node)))
        (1- (second expression))))))

(defun portal-wire-column-slot (node)
  "Recognize a single-column portal even under a plain LIMIT or OFFSET.
Keep point-rescan and packed FETCH admission restricted to direct projects.
WITH TIES needs the source environment to compare the boundary keys."
  (if (eq (first node) :limit)
      (let* ((project (third node))
             (slot (terminal-wire-column-slot project)))
        (and slot (not (eq (sixth node) :with-ties))
             (null (fourth project)) (base-scan-through-filters (third project))
             slot))
      (terminal-wire-column-slot node)))

(defvar *terminal-fetch-row* nil
  "Single-column output borrowed by a synchronous wire or FETCH receiver.")

(defun plan-input-below-filters (node)
  "Inspect the producer without changing which filters the iterator runs."
  (loop while (eq (first node) :filter) do (setf node (third node))
        finally (return node)))

(defun make-borrowing-scan-input (input relations &optional only-slot)
  "Borrow scan vectors through filters for consumers that finish each row
before the next pull. Only a terminal wire receiver can borrow a datum too."
  (case (first input)
    ((:index-scan :index-only-scan)
     (let* ((relation (physical-scan-relation input relations))
            (columns (pg-class-columns (getf relation :table)))
            (scratch (list (make-array (length columns)))))
       (instrument-physical-plan-iterator
        input (make-select-scan-iterator input relations nil nil nil nil nil scratch nil nil only-slot))))
    (:filter
     (instrument-physical-plan-iterator
      input (make-physical-filter-iterator input relations nil nil #'make-borrowing-scan-input only-slot t)))
    (otherwise (make-physical-plan-iterator input relations))))

(defun make-terminal-wire-column-iterator (node relations slot)
  "Project a terminal column, borrowing the row vector only for a synchronous receiver.
Filters consume each borrowed scan row before the next pull. Other operators
use the ordinary iterator because they may retain input rows."
  (when (eq (first node) :limit)
    (return-from make-terminal-wire-column-iterator
      (instrument-physical-plan-iterator
       node (make-limit-sql-iterator (second node)
                                     (make-terminal-wire-column-iterator (third node) relations slot)
                                     :lazy t :offset (fifth node)))))
  (instrument-physical-plan-iterator
   node
   (make-mapping-sql-iterator
    (if *datum-origin-capture*
        (make-physical-plan-iterator (third node) relations)
        (make-borrowing-scan-input (third node) relations slot))
    (lambda (row)
      (if (and row (not *datum-origin-capture*))
          (let ((value (aref row slot))
                (output *terminal-fetch-row*))
            (values (if output
                        (progn (setf (svref output 0) value) output)
                        (vector value))
                    t nil))
          (multiple-value-bind (projected origins)
              (project-physical-row row (second node) nil nil)
            (values (car projected) t origins)))))))

(defvar *terminal-routine-wire-demand* nil
  "The exact terminal FROM scan node and its wire-only text slots during iterator construction.")

(defun terminal-routine-wire-demand (root relations)
  "Identify a direct wire projection of an unfiltered materialized record scan."
  (unless (or *datum-origin-capture* *query-plan-instrumentation-p*)
    (let ((scan (identity-projection-input root relations)))
      (when (and (eq (first scan) :subquery-scan)
                 (let ((call (materialized-from-call (fourth scan))))
                   (and call (eq (expr-type call) :record))))
        (let ((slots (map 'simple-bit-vector (lambda (target)
                                               (if (member (getf target :type) '(:text :varchar)) 1 0))
                          (second root))))
          (when (find 1 slots)
            (cons scan slots)))))))

(defun make-resumable-query-plan-iterator (plan relations &key projected-only-p terminal-column-slot borrow-row-values-p
                                                            terminal-wire-p terminal-rescan wire-text-receiver)
  ;; Restore the plan's TOAST demand and instrumentation context for each pull;
  ;; the caller owns the returned iterator and closes it when the plan ends.
  (multiple-value-bind (demand slice-plan)
      (select-plan-toast-access (query-plan-physical plan) relations)
    (let* ((*select-toast-demand* demand)
           (*select-toast-slice-plan* slice-plan)
           (*toast-slice-current* nil)
           (*cte-active-plan* plan)
           (*select-terminal-sort-node* (and projected-only-p (query-plan-physical plan)))
           (node (query-plan-physical plan))
           (*terminal-routine-wire-demand* (when terminal-wire-p
                                             (terminal-routine-wire-demand node relations)))
           (terminal-borrow-p (and borrow-row-values-p
                                   (not terminal-column-slot)
                                   (not *query-plan-instrumentation-p*)
                                   (not *query-sort-project*)))
           (identity-input (and terminal-borrow-p
                                (not *datum-origin-capture*)
                                (identity-projection-input node relations)))
           (set-projection (and terminal-borrow-p (project-set-projection-node node)))
           (unwrap-p (and borrow-row-values-p
                          (not (or identity-input terminal-column-slot set-projection))))
           (input (cond ((and wire-text-receiver (eq (first identity-input) :seq-scan))
                         (make-sequential-select-scan-iterator
                          identity-input relations (physical-scan-relation identity-input relations)
                          :reuse-row-p t :wire-text-receiver wire-text-receiver))
                        (identity-input
                         (make-reusable-identity-scan-iterator
                          identity-input relations (cons (make-array (length (second node))) nil)))
                        ((and terminal-rescan (funcall terminal-rescan relations terminal-column-slot)))
                        ((and terminal-wire-p (make-terminal-window-iterator node relations terminal-column-slot)))
                        (terminal-column-slot
                         (make-terminal-wire-column-iterator node relations terminal-column-slot))
                        (set-projection
                         (make-project-set-projection-iterator
                          (make-physical-plan-iterator (third set-projection) relations)
                          set-projection (second node) :projected-only-p t))
                        ((and terminal-wire-p (make-terminal-slot-project-iterator node relations)))
                        (t (make-physical-plan-iterator node relations)))))
      ;; The caller owns this fresh root. Wrap only its pull function so
      ;; close and release stay on the same registered iterator.
      (let ((next (sql-iterator-next-function input)))
        (setf (sql-iterator-next-function input)
              (lambda ()
                (let ((*select-toast-demand* demand)
                      (*select-toast-slice-plan* slice-plan)
                      (*toast-slice-current* nil)
                      (*cte-active-plan* plan))
                  (multiple-value-bind (row present origins toast-context presence)
                      (funcall next)
                    (declare (ignore toast-context))
                    (values (if (and unwrap-p present) (car row) row)
                            present origins nil presence))))))
      input)))

(defun map-query-plan-rows (plan relations function &key projected-only-p borrow-row-values-p wire-text-receiver)
  "Consume a plan in the current statement domain, closing it even on early stop.
With BORROW-ROW-VALUES-P, FUNCTION receives a read-only projected vector
that can be reused on the next pull. WIRE-TEXT-RECEIVER lets a direct
identity scan deliver borrowed UTF-8 octets in place of text. A consumer
retaining values must copy both the row and any borrowed fields."
  (let* ((root-p (not *subquery-execution-active-p*))
         (*subquery-registered-relations* (if root-p relations *subquery-registered-relations*))
         (*subquery-outer-frames* (if root-p nil *subquery-outer-frames*))
         (*subquery-execution-active-p* t)
         (*subquery-instrumentation-depth* (1+ *subquery-instrumentation-depth*))
         (new-scan-scope-p (not *iterator-index-scan-domain-p*))
         (*iterator-index-scan-domain-p* t))
    (when (and *query-plan-instrumentation-p* (= *subquery-instrumentation-depth* 1))
      (reset-query-plan-tree-instrumentation plan))
    ;; Nested consumers can open a shared CTE producer that outlives their
    ;; reader. Register those cursors in the enclosing execution's scan scope.
    (progv (when new-scan-scope-p '(*select-index-scans*))
        (when new-scan-scope-p (list *select-index-scans*))
      (call-with-query-cte-execution
       root-p
       (lambda ()
         (call-with-select-index-lease-domain
          (query-plan-index-relfilenodes plan relations)
          (lambda ()
            (let ((iterator (make-resumable-query-plan-iterator
                             plan relations :projected-only-p projected-only-p
                             :borrow-row-values-p borrow-row-values-p :wire-text-receiver wire-text-receiver)))
              (unwind-protect
                   (map-sql-iterator
                    iterator
                    (lambda (row)
                      (let ((*select-toast-demand* nil)
                            (*select-toast-slice-plan* nil)
                            (*toast-slice-current* nil))
                        (funcall function row))))
                (close-sql-iterator iterator))))))))))

(defun identity-projection-input (project relations)
  "Return the input node when PROJECT exposes exactly its scan's slots in order."
  (when (eq (first project) :project)
    (let* ((input (third project))
           (scan (plan-input-below-filters input))
           (relation (when (member (first scan) '(:seq-scan :index-scan :subquery-scan))
                       (physical-scan-relation scan relations)))
           (targets (second project)))
      (when (and relation (not (getf relation :join-order-base))
                 (eql (length targets) (getf relation :width))
                 (loop for target in targets for slot from 1
                       for expr = (getf target :expr)
                       always (and (eq (first expr) :col) (eql (second expr) slot))))
        input))))

(defun view-identity-projection-input (node relations)
  "Return the row-vector producer when a view projects every slot unchanged."
  (when (and (not *datum-origin-capture*) (not *query-plan-instrumentation-p*)
             (getf (getf (physical-scan-relation node relations) :subquery-prepared)
                   :stored-view-expansion-p))
    (identity-projection-input (fourth node) relations)))

(defun materialized-from-call (projection)
  "Recognize the identity projection over a single stored set-returning function in FROM."
  (when (and (not *datum-origin-capture*) (not *query-plan-instrumentation-p*)
             (eq (first projection) :project))
    (let* ((targets (second projection))
           (set-node (third projection))
           (calls (when (eq (first set-node) :project-set) (second set-node)))
           (call (first calls))
           (options (cdddr call)))
      (when (and (eq (first set-node) :project-set)
                 (eql (fourth set-node) 0)
                 (eq (first (third set-node)) :result)
                 (= (length calls) 1)
                 (eq (first call) :set-func)
                 (getf options :routine-signature)
                 (getf options :materialize-routine-set-p))
        (flet ((slot-one-p (expression)
                 (and (eq (first expression) :col) (eql (second expression) 1))))
          (when (if (eq (expr-type call) :record)
                    (let ((fields (or (getf options :expected-record-fields) (getf options :fields))))
                      (and fields
                           (= (length targets) (length fields))
                           (loop for target in targets
                                 for position from 0
                                 for expression = (getf target :expr)
                                 always (and (eq (first expression) :record-field)
                                             (slot-one-p (second expression))
                                             (eql (third expression) position)))))
                    (and (= (length targets) 1) (slot-one-p (getf (first targets) :expr))))
            call))))))

(defun make-materialized-routine-scan (call &optional wire-text-slots)
  "Materialize on first pull and expose its scalar slot or fixed record fields."
  (let* ((input nil)
         (vectors-p nil)
         (options (cdddr call))
         (width (when (eq (expr-type call) :record)
                  (length (or (getf options :expected-record-fields) (getf options :fields))))))
    (make-sql-iterator
     (lambda ()
       (unless input
         (let ((*query-row-origins* nil)
               (*query-row-presence* #()))
           (multiple-value-setq (input vectors-p)
             (make-sql-set-function-iterator call #() (not (null width)) wire-text-slots))))
       (multiple-value-bind (value present) (sql-iterator-next-after-poll input)
         (if present
             (values (cond ((null width) (vector value))
                           ((eq value +null+) (make-array width :initial-element +null+))
                           (t (let ((row (if vectors-p value (sql-record-values value))))
                                (if (= (length row) width) row (subseq row 0 width)))))
                     t)
             (progn (close-sql-iterator input) (values nil nil)))))
     (lambda () (close-sql-iterator input)))))

(defun make-subquery-scan-iterator (node relations &optional count-only-p probe scratch)
  (multiple-value-bind (frame presence)
      (make-physical-subquery-scan-frame node relations *lateral-outer-environment*)
    (let* ((frames (cons frame *subquery-outer-frames*))
           (ordinal (when (getf (physical-scan-relation node relations) :ordinality) 0))
           (raw-input (view-identity-projection-input node relations))
           (routine-call (unless raw-input (materialized-from-call (fourth node))))
           (projected-input-p (or raw-input routine-call))
           (input nil)
           (iterator nil))
      (flet ((close-input (owned)
               (unwind-protect (close-sql-iterator owned)
                 (close-cte-frame-cache (cdr frame)))))
        (unwind-protect
             (let ((*subquery-outer-frames* frames))
               (setf input (cond ((and raw-input count-only-p)
                                  (make-count-input-iterator raw-input relations))
                                 ((and raw-input probe (not ordinal))
                                  (make-count-join-probe-iterator raw-input relations probe))
                                 ((and raw-input scratch)
                                  (make-reusable-identity-scan-iterator raw-input relations scratch))
                                 (routine-call
                                  (make-materialized-routine-scan
                                   routine-call
                                   (when (eq node (car *terminal-routine-wire-demand*))
                                     (cdr *terminal-routine-wire-demand*))))
                                 (t (make-physical-plan-iterator
                                     (or raw-input (fourth node)) relations))))
               (let ((owned input))
                 (setf iterator
                       (make-sql-iterator
                        (lambda ()
                          (let ((*subquery-outer-frames* frames))
                            (multiple-value-bind (row present origins)
                                (sql-iterator-next-after-poll owned)
                              (let ((values (if projected-input-p row (car row))))
                                (when (and present ordinal)
                                  (setf values (concatenate 'vector values (vector (incf ordinal))))
                                  (when origins
                                    (setf origins (concatenate 'vector origins #(nil)))))
                                (values values present origins nil (and present presence))))))
                        (lambda () (close-input owned))))))
          (unless iterator (close-input input)))))))

(defun make-reusable-identity-scan-iterator (node relations scratch)
  "Pass SCRATCH through row-preserving scans whose consumer owns any retained rows."
  (case (first node)
    (:seq-scan (make-select-scan-iterator node relations nil nil nil nil nil scratch))
    (:subquery-scan (make-subquery-scan-iterator node relations nil nil scratch))
    (otherwise (make-physical-plan-iterator node relations))))

(defun hash-input-relations (relations)
  "Hash expressions use scan-local slots. A greedy nested-loop base would
pad its row to query width and shift the key by the relation offset."
  (mapcar (lambda (relation)
            (if (getf relation :join-order-base)
                (let ((copy (copy-list relation)))
                  (setf (getf copy :join-order-base) nil)
                  copy)
                relation))
          relations))

(defun make-implied-equality-input (node relations)
  "Leave filter instrumentation to the iterator or COUNT observer."
  (make-physical-filter-iterator node relations nil nil #'make-hash-join-input nil t))

(defun make-hash-join-input (node relations &optional only-slot probe-key)
  "Reuse the scan vector like a TupleTableSlot. Both build tables copy
retained rows, partition writers consume them synchronously and a probe
finishes its bucket before the next pull. Only a non-preserved probe can borrow a UUID until its first candidate."
  (when (implied-equality-filter-p node)
    (return-from make-hash-join-input
      (instrument-physical-plan-iterator
       node (make-implied-equality-input node relations))))
  (if (eq (first node) :seq-scan)
      (instrument-physical-plan-iterator
       node (make-sequential-select-scan-iterator
             node relations (physical-scan-relation node relations) :reuse-row-p t
                                                                    :ephemeral-slot only-slot :probe-key probe-key))
      (make-physical-plan-iterator node relations)))

(defun bind-hash-input-keys (keys)
  "Bind computed keys once per iterator. Do not mutate a shared plan."
  (if (every #'integerp keys) keys
      (map 'vector (lambda (key)
                     (if (integerp key) key (make-simple-routine-expression-evaluator key :row))) keys)))

(defun bind-hash-count-comparison (qual width right-width)
  "Read two integer columns directly from logical hash join inputs.
BIND-INTEGER-ROW-COMPARISON requires a combined row, which COUNT(*) never reads."
  (when (and (consp qual) (eq (first qual) :binop)
             (eq (first (third qual)) :col) (eq (first (fourth qual)) :col)
             (integer-row-comparison-p qual))
    (let ((a (second (third qual))) (b (second (fourth qual)))
                                    (predicate (integer-routine-comparison-predicate (second qual))))
      (when (and predicate (integerp a) (integerp b))
        (let ((reverse-p (> a b)))
          (when reverse-p (rotatef a b))
          (when (and (<= 1 a width) (< width b (1+ (+ width right-width))))
            (let ((i (1- a)) (j (- b width 1)))
              (lambda (left right)
                (let ((x (aref left i)) (y (aref right j)))
                  (and (not (eq x +null+)) (not (eq y +null+))
                       (if reverse-p (funcall predicate y x) (funcall predicate x y))))))))))))

(defun make-physical-hash-join-iterator (node relations &key consume-pair reuse-row-p count-only-p build-length-projector)
  (let* ((join (second node))
         ;; Only an explicit NIL proves that the keys cover the whole ON clause.
         (qual (getf join :hash-residual (getf join :qual)))
         (pair-test (and count-only-p (not *query-plan-instrumentation-p*)
                         (not *datum-origin-capture*) (not *select-toast-slice-plan*)
                         (bind-hash-count-comparison qual (getf join :left-width) (getf join :right-width))))
         (test (unless pair-test (bind-integer-row-comparison qual)))
         (build-left-p (getf join :build-left-p))
         (probe-width (when (member (getf join :type) '(:left :full)) (getf join :right-width)))
         (build-width (when (member (getf join :type) '(:right :full)) (getf join :left-width)))
         (metadata (and *query-plan-instrumentation-p* *cte-active-plan*
                        (gethash node (query-plan-metadata *cte-active-plan*))))
         (relations (hash-input-relations relations))
         (probe-key nil)
         (probe-node (third node))
         (build-node (fourth node))
         (probe nil)
         (build nil)
         (iterator nil))
    (unwind-protect
         (destructuring-bind (probe-slots build-slots types) (getf join :hash-keys)
           (setf probe-slots (bind-hash-input-keys probe-slots)
                 build-slots (bind-hash-input-keys build-slots))
           ;; A pure equality COUNT(*) needs the keys even for unmatched rows,
           ;; but neither side contributes any other data to the result.
           (let ((key-only-p (and count-only-p (null qual) (= 1 (length types))
                                  (integerp (aref probe-slots 0)) (integerp (aref build-slots 0))
                                  (not *datum-origin-capture*) (not *select-toast-slice-plan*))))
             (when build-left-p
               (rotatef probe-node build-node)
               (rotatef probe-slots build-slots)
               (rotatef probe-width build-width))
             (when (and (integerp (aref probe-slots 0)) (null probe-width) (not key-only-p) (eq (first probe-node) :seq-scan)
                        (not *query-plan-instrumentation-p*) (= 1 (length types))
                        (member (aref types 0) '(:uuid :int2 :int4 :int8)))
               (setf probe-key (make-hash-probe-key :slot (aref probe-slots 0))))
             (setf probe (make-hash-join-input probe-node relations (and key-only-p (aref probe-slots 0)) probe-key)
                   build (make-hash-join-input build-node relations (and key-only-p (aref build-slots 0))))
             (when build-length-projector (make-mapping-sql-iterator build build-length-projector))
             (setf iterator
                   (make-hash-join-iterator
                    probe build probe-slots build-slots types
                    :consume-pair consume-pair :probe-key probe-key :preserve-probe-width probe-width :preserve-build-width build-width :build-left-p build-left-p
                    :output-row (if pair-test :count-only
                                    (when (and (or reuse-row-p count-only-p) (or (null qual) test)
                                               (not *datum-origin-capture*))
                                      (make-array (+ (getf join :left-width) (getf join :right-width)))))
                    :estimated-build-bytes (getf join :estimated-build-bytes)
                    :estimated-build-rows (getf join :estimated-build-rows)
                    :stats (when metadata
                             (or (plan-node-metadata-hash-join-stats metadata)
                                 (setf (plan-node-metadata-hash-join-stats metadata) (make-hash-join-stats))))
                    :residual (or pair-test (when qual
                                              (lambda (row)
                                                (let ((matched (if test (funcall test row)
                                                                   (true-p (eval-expr qual row)))))
                                                  (when (and metadata (not matched))
                                                    (incf (plan-node-metadata-filtered-row-count metadata)))
                                                  matched))))))))
      (unless iterator
        (unwind-protect (close-sql-iterator probe)
          (close-sql-iterator build))))))

(defun make-count-join-probe-iterator (node relations probe)
  "Carry a count-only equality join's key demand through transparent view projections."
  (case (first node)
    (:subquery-scan (make-subquery-scan-iterator node relations nil probe))
    (:filter (make-physical-filter-iterator node relations nil probe))
    (otherwise (make-physical-plan-iterator node relations))))

(defvar *from-item-prefix* nil
  "Captured values, origins and presence while constructing a dependent comma item.")

(defun lateral-point-probe-path (scan path key)
  "Reduce a single runtime equality to the parameter probe used by direct joins.
A range over a prefix or expression index may still need a heap filter.
Require the same plain column, type and outer value throughout the plan."
  (let* ((index (select-scan-path-index path))
         (range (select-scan-path-range path))
         (terms (and range (select-index-range-runtime-terms range)))
         (term (first terms))
         (qual (fifth scan))
         (column (if (eq (first (third qual)) :col) (third qual) (fourth qual)))
         (outer (if (eq column (third qual)) (fourth qual) (third qual))))
    (when (and term (null (rest terms)) (= 1 (select-index-range-equality-count range))
               (not (select-index-range-backward-p range))
               (not (index-has-expressions-p index))
               (null (rest (pg-index-columns index)))
               (eql (first (pg-index-columns index)) (second column))
               (eql (first term) (second column)) (equal (second term) "=")
               (equal (fifth term) qual) (equal (sixth term) outer)
               (equal (immediate-outer-column outer) key)
               (eq (expr-type column) (expr-type key))
               (eq (expr-type outer) (expr-type key)))
      (make-select-scan-path :kind :index-scan :index index :qual qual :parameter-expr key))))

(defun bind-slot-projection (targets &key retain-input-p destination scratch)
  "Project bare columns into DESTINATION or a fresh result vector. RETAIN-INPUT-P
requests the (values . environment) pair consumed by a general Project caller.
DESTINATION is borrowed until the next call. A bounded sort instead supplies
SCRATCH because its current destination changes when the heap admits a row."
  (let ((slots (map 'vector (lambda (target) (1- (second (getf target :expr)))) targets)))
    (lambda (row origins)
      (declare (ignore origins))
      (let ((result (or destination (car scratch) (make-array (length slots)))))
        (dotimes (i (length slots))
          (setf (svref result i) (aref row (svref slots i))))
        (values (if retain-input-p (cons result row) result) nil)))))

(defun make-terminal-index-only-input (scan qual relations bind-layout)
  "Use a private row layout only when the admitted scan enforces the
entire filter. No other consumer may see unused or partial values."
  (when (and (eq (first scan) :index-only-scan)
             (not *query-plan-instrumentation-p*) (not *statement-statistics-store*)
             (not *datum-origin-capture*) (not *select-toast-slice-plan*) (null (rest relations))
             (or (not qual) (index-range-enforces-integer-filter-p qual scan relations)
                 (null (index-scan-residual-filter qual scan relations))))
    (let* ((relation (physical-scan-relation scan relations))
           (path (matching-physical-index-path scan relation))
           (table (getf relation :table))
           (layout (and path table (not (getf relation :partition-slots))
                        (funcall bind-layout (select-scan-path-index path) table))))
      (when layout
        (make-physical-index-iterator
         scan relations relation :return-layout layout
         :scratch (list (make-array (length (pg-class-columns table)))))))))

(defun make-included-column-input (child relations targets)
  "Skip decoding the comparison key for a bare projection of INCLUDE columns."
  (let ((filter (eq (first child) :filter)))
    (make-terminal-index-only-input
     (if filter (third child) child) (when filter (second child)) relations
     (lambda (index table)
       (when (every (lambda (target)
                      (member (second (getf target :expr)) (pg-index-include-columns index)))
                    targets)
         (index-return-layout index table :image-only-p t))))))

(defun make-terminal-slot-project-iterator (node relations)
  "Borrow input and projected rows until the wire encoder's next pull.
Only bare columns can bypass expression evaluation. A wire batch consumes
the values immediately and never needs the source environment for ordering."
  (when (and (eq (first node) :project)
             (or (eq (first (third node)) :hash-join)
                 (member (first (plan-input-below-filters (third node))) '(:index-scan :index-only-scan)))
             (not (fourth node)) (not *query-sort-project*)
             (not *query-plan-instrumentation-p*) (not *datum-origin-capture*)
             (every (lambda (target) (eq (first (getf target :expr)) :col)) (second node)))
    (let* ((values (make-array (length (second node))))
           (output (cons values nil))
           (project (bind-slot-projection (second node) :destination values)))
      (make-mapping-sql-iterator
       (if (eq (first (third node)) :hash-join)
           (make-physical-hash-join-iterator (third node) relations :reuse-row-p t)
           (or (make-included-column-input (third node) relations (second node))
               (make-borrowing-scan-input (third node) relations)))
       (lambda (row)
         (funcall project row nil)
         (values output t nil))))))

(defun bind-join-index-key (table path key &optional text-sample)
  "Bind the column admitted by JOIN-PROBE-BINDING, as ExecIndexBuildScanKeys
binds runtime expressions. Read the current row on the first pull of each probe.
The reader owns one page or less of key scratch until its next call."
  (when (and (eq (first key) :col) (equal key (select-scan-path-parameter-expr path)))
    (let* ((scratch nil)
           (slot (1- (second key)))
           (value-type (expr-type key))
           (types (index-types (select-scan-path-index path) table))
           (sample (and (null (rest types)) (member (first types) '(:text :varchar)) text-sample)))
      (lambda (outer)
        (let* ((value (aref outer slot))
               (encoded (or (and sample (stringp value) (eq value (heap-text-sample-value sample))
                                 (encode-index-inline-text-key (heap-text-sample-octets sample) scratch))
                            (encode-select-parameter-key value value-type types scratch))))
          (when (and encoded (<= (length encoded) +blcksz+))
            (setf scratch encoded))
          encoded)))))

(defun bind-join-index-rescan (inner scan key relations text-sample)
  "Bind invariant lookup and projection metadata once, as in ExecReScanIndexScan.
Only use this for admitted single-parameter joins. The parent holds the outer
row until the inner probe ends. Each pull still uses the normal TID,
visibility, parking and cleanup paths. Instrumented plans need every node."
  (when (or *query-plan-instrumentation-p* *query-sort-project*
            (wire-text-slots-for-scan scan))
    (return-from bind-join-index-rescan nil))
  (let* ((relation (physical-scan-relation scan relations))
         (table (getf relation :table))
         (path (physical-scan-path scan relation))
         (lateral (unless (eq scan inner) (physical-scan-relation inner relations)))
         (input (and lateral (fourth inner)))
         (limit (when (eq (first input) :limit) (second input)))
         (project (if limit (third input) input))
         (probe (if lateral (lateral-point-probe-path scan path key) path)))
    (when (and probe (not (getf relation :join-order-base))
               (or (not lateral)
                   (and (getf lateral :lateral-dependent) (not (getf lateral :ordinality))
                        (or (null limit) (<= 0 limit +int8-max+)))))
      (let* ((reopen nil) (finish nil)
                          (columns (pg-class-columns table))
                          (template
                            (make-index-rescan-layout
                             :reader (make-canonical-heap-row-reader columns nil)
                             :presence (vector (ensure-select-source-identity (or lateral relation)))
                             :placement (when lateral (bind-slot-projection (second project)))
                             :text-sample text-sample :limit limit)))
        (lambda (environment origins outer-presence)
          (declare (ignore origins outer-presence))
          (let ((existing (and reopen (funcall reopen environment))))
            (if existing (values existing finish)
                ;; Buffered probes never use a key reader. Each fresh streaming
                ;; scan owns its key until close, even if another scan is open.
                (let ((layout template))
                  (when *iterator-index-scan-domain-p*
                    (setf layout (copy-index-rescan-layout template)
                          (index-rescan-layout-key-reader layout) (bind-join-index-key table probe key text-sample)))
                  (multiple-value-bind (iterator restart end-probe)
                      (make-select-index-scan-iterator
                       table probe *current-snapshot* relation relations environment
                       nil *select-toast-demand* nil
                       ;; Both join assembly and memo admission copy their input.
                       :row-destination (make-array (length columns)) :rescan layout :reusable-p t)
                    (setf reopen restart finish end-probe)
                    (values iterator finish))))))))))

(declaim (inline merge-key-compare))

(defun merge-key-compare (a b)
  "Compare non-NULL keys admitted by CHOOSE-INDEX-JOIN-ALTERNATIVE."
  (cond ((eql a b) 0)
        ((sql-uuid-p a) (sql-uuid-compare a b))
        ((< a b) -1)
        (t 1)))

(defun make-ordered-left-join-iterator (join left right reuse-row-p)
  "Merge ascending inputs, retaining the current preserved key group.
Like ExecMergeJoin, restore the group on repeated index keys. Keep the
first row directly and spool only additional rows of a matching group.
The ordered scan may stop as soon as the preserved input runs out."
  (multiple-value-bind (qualify mode extend) (bind-select-join-pair join reuse-row-p)
    (let ((left-slot (getf join :left-slot))
          (right-slot (getf join :right-slot))
          (nulls (make-array (getf join :right-width) :initial-element +null+))
          (left-row nil) (left-origins nil) (left-presence nil) (right-row nil) (right-origins nil) (right-presence nil)
          (started nil) (key nil) (group-first nil) (origins nil) (presence nil)
          (store nil) (reader nil) (rewind nil))
      (labels ((advance-left ()
                 (multiple-value-bind (row found o context p) (sql-iterator-next left)
                   (declare (ignore context))
                   (setf left-row (and found row) left-origins o left-presence p)))
               (advance-right ()
                 (loop
                   (multiple-value-bind (row found o context p) (sql-iterator-next right)
                     (declare (ignore context))
                     (setf right-row (and found row) right-origins o right-presence p)
                     (unless (and found (eq (aref row right-slot) +null+)) (return)))))
               (same-left ()
                 (and left-row (not (eq (aref left-row left-slot) +null+))
                      (zerop (merge-key-compare (aref left-row left-slot) key))))
               (compare-inputs ()
                 (let ((a (aref left-row left-slot))
                       (b (and right-row (aref right-row right-slot))))
                   (if (or (not right-row) (eq a +null+)) -1 (merge-key-compare a b))))
               (group-next ()
                 (when (same-left)
                   (multiple-value-prog1 (values left-row t left-origins nil left-presence)
                     (advance-left))))
               (mark-group ()
                 (setf key (aref left-row left-slot) group-first left-row origins left-origins presence left-presence)
                 (advance-left)
                 (when (same-left)
                   (setf store (make-query-replay-store (make-sql-iterator #'group-next)
                                                        (effective-query-work-memory-bytes) nil t))
                   (multiple-value-setq (reader rewind) (make-query-replay-reader store :rewind-p t :row-mode mode))))
               (clear-group ()
                 (when store (close-query-replay-store store))
                 (setf store nil reader nil rewind nil group-first nil origins nil presence nil))
               (emit (row o p)
                 (multiple-value-bind (joined combined sources) (funcall qualify row right-row o right-origins p right-presence t)
                   (values joined t combined nil sources)))
               (pull ()
                 (unless started
                   (advance-left)
                   (when left-row (advance-right))
                   (setf started t))
                 (loop
                   (cond
                     (group-first
                      (when reader
                        (multiple-value-bind (row found o context p) (sql-iterator-next reader)
                          (declare (ignore context))
                          (when found (return (emit row o p)))))
                      (advance-right)
                      (if (and right-row (zerop (merge-key-compare (aref right-row right-slot) key)))
                          (progn
                            (when rewind (funcall rewind))
                            (return (emit group-first origins presence)))
                          (clear-group)))
                     ((not left-row) (return))
                     (t (ecase (compare-inputs)
                          (-1 (return (multiple-value-prog1 (funcall extend left-row left-origins left-presence nulls nil)
                                        (advance-left))))
                          (1 (advance-right))
                          (0 (mark-group) (return (emit group-first origins presence)))))))))
        (make-sql-iterator
         #'pull
         (lambda ()
           (unwind-protect (clear-group)
             (unwind-protect (close-sql-iterator right) (close-sql-iterator left)))))))))

(defun make-physical-merge-iterator (node relations &optional reuse-row-p)
  (let ((left (make-physical-plan-iterator (third node) relations))
        (right nil) (ready nil))
    (unwind-protect
         (progn
           (let* ((scan (fourth node))
                  (relation (physical-scan-relation scan relations)))
             (setf right (if (or *query-plan-instrumentation-p* *datum-origin-capture*)
                             (make-physical-plan-iterator scan relations)
                             (make-physical-index-iterator scan relations relation
                                                           :scratch (list (make-array (getf relation :width)))))))
           (prog1 (make-ordered-left-join-iterator (second node) left right reuse-row-p)
             (setf ready t)))
      (unless ready
        (unwind-protect (close-sql-iterator right) (close-sql-iterator left))))))

(defun make-replayed-join-iterator (node relations metadata count-only-p reuse-row-p &optional reduce-inner)
  "Use one inner replay store for pulls, count probes and whole-scan reductions."
  (let* ((join (second node))
         (left-node (third node))
         (right-node (fourth node))
         (offsets (when (and count-only-p (eq (getf join :type) :inner)
                             (not *datum-origin-capture*))
                    (integer-join-key-offsets join (getf join :qual))))
         (probe (when offsets (make-count-join-probe :slot (car offsets)))))
    (make-nested-loop-iterator
     join (if probe
              (make-count-join-probe-iterator left-node relations probe)
              (make-physical-plan-iterator left-node relations))
     (make-physical-plan-iterator right-node relations)
     ;; COUNT consumes each match before the next pull.
     metadata count-only-p (or count-only-p reuse-row-p) probe
     (when (and (not *datum-origin-capture*) (member (first right-node) '(:seq-scan :index-scan)))
       (vector (ensure-select-source-identity (physical-scan-relation right-node relations))))
     reduce-inner)))

(defun make-physical-join-iterator (node relations &optional count-only-p reuse-row-p borrow-text-p)
  ;; Capture fresh outer parameters on a miss (cf. ExecReScanIndexScan).
  (let* ((join (second node))
         (metadata (and *query-plan-instrumentation-p* *cte-active-plan*
                        (gethash node (query-plan-metadata *cte-active-plan*))))
         (prefix (when (getf join :qual-prefix-width) *from-item-prefix*)))
    (if (physical-join-rescans-inner-p (second node) (fourth node))
        (multiple-value-bind (offset index-kind scan key) (join-probe-binding join (fourth node) relations)
          (let* ((admission (join-memo-admission-mode index-kind offset (third node) relations))
                 (reuse-scan-p (and offset reuse-row-p (not *query-plan-instrumentation-p*)
                                    (eq (first (third node)) :seq-scan)))
                 (text-sample (when (and reuse-scan-p borrow-text-p (eq index-kind :direct)
                                         (member (expr-type key) '(:text :varchar)))
                                (make-heap-text-sample))))
            (make-lateral-join-iterator
             join
             ;; The inner scan finishes before the next outer pull and the
             ;; memo owns retained keys. Only scalar consumers borrow rows.
             (if reuse-scan-p
                 (make-sequential-select-scan-iterator
                  (third node) relations (physical-scan-relation (third node) relations)
                  :reuse-row-p t
                  :text-sample text-sample)
                 (make-physical-plan-iterator (third node) relations))
             (or (and index-kind (bind-join-index-rescan (fourth node) scan key relations text-sample))
                 (lambda (environment origins presence)
                   (let* ((prefix-values (first prefix))
                          (*lateral-outer-environment* (if prefix-values
                                                           (concatenate 'vector prefix-values environment)
                                                           environment))
                          (*query-row-origins* (if prefix-values
                                                   (combine-select-join-origins
                                                    prefix-values (second prefix) environment origins nil)
                                                   origins))
                          (*query-row-presence* (if prefix-values
                                                    (combine-query-row-presence (third prefix) presence)
                                                    presence))
                          (*from-item-prefix* (when (getf join :from-item-boundary)
                                                (list environment origins presence))))
                     (values (make-physical-plan-iterator (fourth node) relations)))))
             metadata offset admission reuse-row-p)))
        (make-replayed-join-iterator node relations metadata count-only-p reuse-row-p))))

(defun make-distinct-on-sort-filter (order indices)
  "Keep the first sorted item for each DISTINCT ON key, detaching only its key values."
  (when indices
    (let ((keys (mapcar (lambda (index) (cons index (nth index order))) (reverse indices)))
          (previous nil))
      (lambda (item)
        (unless (and previous
                     (loop for (index . entry) in keys
                           for old in previous
                           always (sql-grouping-value-equal-p old (query-sort-item-key item entry index))))
          (setf previous
                (loop for (index . entry) in keys
                      collect (copy-query-sort-value (query-sort-item-key item entry index))))
          t)))))

(defun make-distinct-on-hash-input (input order node)
  "Hash materialized grouping keys and restore the first input row and its metadata."
  (let* ((width (length order))
         (keys (loop for index in (second node)
                     for expression = (car (nth index order))
                     collect (annotate-expression-collation
                              (list :col (1+ index) :type (expr-type expression))
                              (expr-collation expression) nil)))
         (source (lambda (emit)
                   (map-sql-iterator
                    input
                    (lambda (row)
                      (let ((record (make-array (+ width 3))))
                        (loop for entry in order for index from 0
                              do (setf (aref record index) (select-order-value (car entry) row)))
                        (setf (aref record width) row
                              (aref record (+ width 1)) (datum-origins-for-spill *query-row-origins*)
                              (aref record (+ width 2)) *query-row-presence*)
                        (let ((*query-row-origins* nil))
                          (funcall emit record)))))))
         (winners (instrument-physical-plan-iterator
                   node (make-hash-aggregate-batch-iterator
                         source keys nil (max 1 (effective-query-work-memory-bytes)) 0 :input input))))
    (make-sql-iterator
     (lambda ()
       (multiple-value-bind (record present) (sql-iterator-next winners)
         (when present
           (values (cons (subseq record 0 (fourth node)) (aref record width))
                   t (datum-origins-from-spill (aref record (+ width 1)))
                   nil (aref record (+ width 2))))))
     (lambda () (close-sql-iterator winners)))))

(defun hash-distinct-on-sort-order (input-order distinct-node)
  "Sort the already evaluated DISTINCT ON keys by output position."
  (loop for (expression . options) in input-order
        for position from 1 to (fourth distinct-node)
        collect (cons (annotate-expression-collation
                       (list :sort-output position :type (expr-type expression))
                       (expr-collation expression) nil)
                      options)))

(defun make-unordered-distinct-on-reader (hash-input)
  "Wrap hash winners as sort items when DISTINCT ON needs no further ordering."
  (make-sql-iterator
   (lambda ()
     (multiple-value-bind (row present origins context presence)
         (sql-iterator-next hash-input)
       (declare (ignore context))
       (when present
         (values (make-query-sort-item-with-metadata
                  0 #() row (datum-origins-for-spill origins) presence)
                 t))))))

(defun make-select-sort-iterator (input order &key limit projected-only-p metadata scratch source raw-projection-p
                                                memory-limit sorted-item-consumer resident-run-consumer distinct-node sort-node window-p indexed-window-p)
  "Prepare the sort on the first pull and return one sorted row per call.
SOURCE can replace INPUT for a blocking sort. It calls the sort consumer
synchronously for each row and owns its scan resources.
WINDOW-P set to :BORROW permits reuse of the decorated row until the next pull.
RAW-PROJECTION-P returns projected vectors directly for value-only consumers.
RESIDENT-RUN-CONSUMER receives a full resident sort's list of items or
compact index before the first pull. Keep its keys and list structure
intact. A second cursor can consume rows after the primary reader passes
them or closes. INDEXED-WINDOW-P also permits a list of already ordered
replay entries, leaving the sequential reader empty.
MEMORY-LIMIT overrides the session budget when a caller shares work_mem.
The reader retains its runs until close. If there is no enclosing temporary
owner, the iterator creates one and closes it after the reader and input."
  (let* ((projected-only-p (or projected-only-p raw-projection-p))
         (reader nil)
         (hash-p (eq (first distinct-node) :hash-distinct-on))
         (hash-input nil)
         (input-order order)
         (order (if hash-p (hash-distinct-on-sort-order input-order distinct-node) input-order))
         (owner nil)
         (private-owner-p nil)
         (remaining limit)
         (limit-checked nil)
         (capture-p *datum-origin-capture*)
         (accept-item-p (when (and distinct-node (not hash-p))
                          (make-distinct-on-sort-filter order (second distinct-node))))
         (prepare
           (lambda ()
             (when hash-p
               (setf hash-input (make-distinct-on-hash-input input input-order distinct-node)))
             (if (and hash-p (null order))
                 (setf reader (make-unordered-distinct-on-reader hash-input))
                 (multiple-value-bind (sorted method items index)
                     (call-with-query-sort-arena
                      (lambda (arena)
                        (prepare-select-sort (or hash-input input) order arena limit
                                             projected-only-p scratch memory-limit
                                             (lambda (iterator) (setf reader iterator))
                                             (unless (or distinct-node sorted-item-consumer)
                                               (cond ((eq window-p :borrow) :borrow-window)
                                                     (window-p :window)
                                                     ((and projected-only-p (not resident-run-consumer))
                                                      :projection)
                                                     (t t)))
                                             source (and resident-run-consumer indexed-window-p))))
                   (setf reader sorted)
                   (when (and resident-run-consumer (eq method :in-memory) (or index items))
                     (funcall resident-run-consumer (or index items)))
                   (when metadata
                     (pushnew method (plan-node-metadata-sort-methods metadata)))
                   (close-sql-iterator (or hash-input input))))))
         (counted-reader
           (when (and distinct-node (or (not hash-p) order) *query-plan-instrumentation-p*)
             (instrument-physical-plan-iterator
              sort-node
              (make-sql-iterator
               (lambda ()
                 (unless reader (funcall prepare))
                 (sql-iterator-next reader))
               (lambda () (close-sql-iterator reader))))))
         ;; Reuse the pull closure for each row under the current temporary owner.
         (pull
           (lambda ()
             (let ((*datum-origin-capture* capture-p))
               (unless (or counted-reader reader) (funcall prepare))
               (loop
                 (multiple-value-bind (item present) (sql-iterator-next (or counted-reader reader))
                   (unless present (return))
                   (when (or (null accept-item-p) (funcall accept-item-p item))
                     (when sorted-item-consumer (funcall sorted-item-consumer item order))
                     (when remaining (decf remaining))
                     (return
                       (values (cond (hash-p (cdr (query-sort-item-row item)))
                                     ((and projected-only-p (not raw-projection-p))
                                      (cons (query-sort-item-row item) nil))
                                     (t (query-sort-item-row item)))
                               t (and capture-p (not projected-only-p)
                                      (datum-origins-from-spill (query-sort-item-with-metadata-origins item)))
                               nil (unless projected-only-p
                                     (query-sort-item-with-metadata-presence item)))))))))))
    (let ((output
            (make-sql-iterator
             (lambda ()
               (unless limit-checked
                 (when limit (check-select-limit limit))
                 (setf limit-checked t))
               (unless (eql remaining 0)
                 (unless owner
                   (setf owner *query-temp-cleanup-owner*)
                   (unless owner
                     (setf owner (make-query-temp-scope-owner
                                  (or *query-temp-quota* (backend-query-temp-quota *backend*)))
                           private-owner-p t
                           (query-temp-cleanup-owner-temporary-directory owner) *query-temp-directory*)))
                 (call-with-query-temp-owner owner pull)))
             (lambda ()
               (unwind-protect
                    (if owner
                        (unwind-protect
                             (call-with-query-temp-owner
                              owner (lambda ()
                                      (unwind-protect (close-sql-iterator (or counted-reader reader))
                                        (close-sql-iterator hash-input))) nil)
                          (when private-owner-p (close-query-temp-owner owner)))
                        (close-sql-iterator counted-reader))
                 (close-sql-iterator input))))))
      (cond (hash-p output)
            (distinct-node (instrument-physical-plan-iterator distinct-node output))
            (sort-node (instrument-physical-plan-iterator sort-node output))
            (t output)))))

(defun make-sorted-distinct-iterator (input keys)
  "Yield the first row of each group from a sorted input.
Copy the previous projected values before the input advances again."
  (let ((previous nil))
    (make-mapping-sql-iterator
     input
     (lambda (row)
       (let ((values (car row)))
         (unless (and previous (grouping-rows-equal-p keys previous values))
           (setf previous (copy-query-sort-value values))
           (values (cons values values) t *query-row-origins*)))))))

(defun prepare-sum-routine-column-reader (expression)
  "Bind the column of a prepared scalar routine used as an unordered SUM input.
Stored routines still resolve their descriptor for every invocation."
  (when (eq (first expression) :func)
    (let* ((options (cdddr expression))
           (arguments (third expression))
           (argument (first arguments)))
      (unless (or (not (consp argument))
                  (getf options :index-inline-omitted)
                  (getf options :deferred-routine-defaults))
        ;; Widening a signed small integer leaves the Lisp value unchanged.
        (when (and (eq (first argument) :cast)
                   (eq (expr-type argument) :int8)
                   (member (expr-type (second argument)) '(:int2 :int4)))
          (setf argument (second argument)))
        (when (eq (first argument) :col)
          (let ((slot (1- (second argument)))
                (evaluate (getf options :portal-unary-routine-evaluator))
                (signature (getf options :routine-signature)))
            (cond (evaluate
                   (lambda (row) (funcall evaluate (aref row slot))))
                  ((and signature (null (rest arguments))
                        (not (or (getf options :portal-inline-unused-arguments)
                                 (getf options :portal-inline-routine)
                                 (getf options :bootstrap-inline-evaluator)
                                 (getf options :bootstrap-fixed-p))))
                   (let ((collation (getf options :routine-input-collation))
                         (expected-fields (routine-call-record-fields options)))
                     (lambda (row)
                       (let ((value (aref row slot)))
                         (evaluate-stored-scalar-routine
                          (lookup-stored-routine-for-call expression signature)
                          (list value) collation nil expected-fields))))))))))))

(defun native-length-column-input (expression)
  (when (eq (first expression) :func)
    (multiple-value-bind (mode argument) (native-length-input expression)
      (when (and mode (eq (first argument) :col) (integerp (second argument)))
        (values mode argument)))))

(defun prepare-aggregate-length-column-reader (expression)
  "Bind the inline column and length mode before the aggregate consumes its rows."
  (multiple-value-bind (mode argument) (native-length-column-input expression)
    (when mode
      (let ((slot (1- (second argument))))
        (ecase mode
          (:octets (lambda (row) (native-length-inline-value (aref row slot) :octets)))
          (:characters (lambda (row) (native-length-inline-value (aref row slot) :characters))))))))

(defun prepare-aggregate-integer-expression-reader (expression)
  "Bind the checked scalar evaluator for a typed integer expression over a row."
  (when (and (member (first expression) '(:binop :cast :unary :col :const))
             (member (expr-type expression) '(:int2 :int4 :int8))
             (simple-routine-expression-p expression t t))
    (make-simple-routine-expression-evaluator expression :row)))

(defun make-ungrouped-sum-iterator (input expression type &optional scan-polls-p)
  "Pull, evaluate and step one unordered SUM without an intermediate row.
SCAN-POLLS-P means INPUT checks for interrupts during each pull."
  (let ((done nil)
        (evaluate-input (or (prepare-sum-routine-column-reader expression)
                            (prepare-aggregate-length-column-reader expression)
                            (prepare-aggregate-integer-expression-reader expression))))
    (labels ((read-value (input-polls-p)
               (multiple-value-bind (row present origins toast-context presence)
                   (if input-polls-p
                       (sql-iterator-next-after-poll input)
                       (sql-iterator-next input))
                 (when present
                   (with-sql-iterator-row-context (origins toast-context presence)
                     (values (cond (*datum-origin-capture*
                                    (eval-expr-with-origin expression row *query-row-origins*))
                                   ((and evaluate-input (not toast-context) (not *statement-statistics-store*))
                                    (funcall evaluate-input row))
                                   (t (eval-expr expression row)))
                             t))))))
      (make-sql-iterator
       (lambda ()
         (unless done
           ;; Check before the input initializes.
           (multiple-value-bind (value present) (read-value nil)
             (with-query-temp-files ()
                                    (let ((state (make-sum-transition :type type)))
                                      (loop while present
                                            do (setf (sum-transition-value state)
                                                     (sum-aggregate-transition (sum-transition-value state) value type))
                                               (multiple-value-setq (value present) (read-value scan-polls-p)))
                                      (setf done t)
                                      (values (vector (scalar-aggregate-transition-result state))
                                              t (and *datum-origin-capture* (vector nil))))))))
       (lambda () (close-sql-iterator input))))))

(defun ungrouped-sum-descriptor (groups descriptors)
  "Recognize the single SUM that consumes its input before advancing the scan."
  (when (and (null groups) (null (rest descriptors)))
    (let ((descriptor (first descriptors)))
      (when (and (eq (getf descriptor :kind) :sum)
                 (null (getf descriptor :aggregate-sort))
                 (null (getf descriptor :aggregate-filter))
                 (not (eq (getf descriptor :type) :interval)))
        descriptor))))

(defun plain-scalar-aggregate-p (descriptor)
  (and (member (getf descriptor :kind) '(:count :count-expr :sum :min :max :avg))
       (not (getf descriptor :aggregate-sort))
       (not (getf descriptor :aggregate-filter))))

(defun plain-aggregate-slots (groups descriptors)
  "Bind source positions for group keys and plain transitions.
Return the required prefix width as a second value. COUNT(*) has a
NULL placeholder in the transition row and reads no input column."
  (unless *datum-origin-capture*
    (let ((slots (make-array (+ (length groups) (length descriptors)) :initial-element nil))
          (width 0) (i 0))
      (flet ((include-column (expr)
               (unless (and (eq (first expr) :col) (integerp (second expr)) (plusp (second expr)))
                 (return-from plain-aggregate-slots nil))
               (setf (svref slots i) (1- (second expr))
                     width (max width (second expr)))
               (incf i)))
        (mapc #'include-column groups)
        (dolist (descriptor descriptors (values slots width))
          (unless (plain-scalar-aggregate-p descriptor)
            (return-from plain-aggregate-slots nil))
          (if (and (eq (getf descriptor :kind) :count) (null (getf descriptor :input)))
              (incf i)
              (include-column (getf descriptor :input))))))))

(defun grouped-scan-prefix-layout (columns groups descriptors)
  "Find a fixed prefix covering direct group keys and plain aggregate inputs.
The aggregate copies these values into its own row before advancing the scan."
  (multiple-value-bind (slots width) (plain-aggregate-slots groups descriptors)
    (when (and slots (< width (length columns)) (notany #'pg-column-dropped-p columns))
      (make-fixed-heap-row-layout (subseq columns 0 width)))))

(defun make-sorted-aggregate-input (child relations groups descriptors)
  "Borrow rows for immediate aggregation. Keep per-row instrumentation when
only one input column is needed by a SUM or shared integer transitions."
  (when (and (null groups)
             (member (first (if (eq (first child) :filter) (third child) child))
                     '(:index-scan :index-only-scan))
             (plain-aggregate-slots groups descriptors))
    ;; Only the vector is borrowed. MIN and MAX can retain a datum.
    (return-from make-sorted-aggregate-input (make-borrowing-scan-input child relations)))
  (when (and (null groups)
             (or (member (first child) '(:nested-loop-join :hash-join :merge-join))
                 (and (eq (first child) :filter)
                      (member (first (third child)) '(:nested-loop-join :hash-join :merge-join))
                      (simple-routine-expression-p (second child) t t)))
             (every (lambda (descriptor)
                      (let ((input (getf descriptor :input)))
                        (and (plain-scalar-aggregate-p descriptor)
                             (or (null input) (simple-routine-expression-p input t t)
                                 (and (eq (first input) :func)
                                      (eq (first (nth-value 1 (native-length-input input))) :col))))))
                    descriptors))
    (flet ((join-input (node relations)
             (when (eq (first node) :merge-join)
               (return-from join-input
                 (instrument-physical-plan-iterator node (make-physical-merge-iterator node relations t))))
             (when (eq (first node) :hash-join)
               (return-from join-input
                 (instrument-physical-plan-iterator node (make-physical-hash-join-iterator node relations :reuse-row-p t))))
             ;; MIN and MAX can retain a text value across pulls. Restrict
             ;; string reuse to direct inputs with no intervening filter.
             (let ((borrow-text-p
                     (and (eq child node)
                          (every (lambda (descriptor)
                                   (let ((input (getf descriptor :input)))
                                     (and (member (getf descriptor :kind) '(:count :count-expr :sum :avg))
                                          (or (null input) (eq (first input) :col)))))
                                 descriptors))))
               (instrument-physical-plan-iterator
                node (make-physical-join-iterator node relations nil t borrow-text-p)))))
      (return-from make-sorted-aggregate-input
        (if (eq (first child) :filter)
            (instrument-physical-plan-iterator
             child (make-physical-filter-iterator child relations nil nil #'join-input))
            (join-input child relations)))))
  (when (and groups (eq (first child) :seq-scan) (not *datum-origin-capture*)
             (not *select-toast-slice-plan*))
    (let* ((relation (physical-scan-relation child relations))
           (table (getf relation :table))
           (layout (and table (not (getf relation :row-source))
                        (grouped-scan-prefix-layout (pg-class-columns table) groups descriptors))))
      (when layout
        (return-from make-sorted-aggregate-input
          (instrument-physical-plan-iterator
           child (make-sequential-select-scan-iterator child relations relation
                                                       :reuse-row-p t :prefix-layout layout))))))
  (let* ((expression (and (null groups) (not *datum-origin-capture*) (eq (first child) :seq-scan)
                          (or (getf (ungrouped-sum-descriptor groups descriptors) :input)
                              (shared-aggregate-column descriptors))))
         (column (case (first expression)
                   (:col expression)
                   (:func (nth-value 1 (native-length-input expression))))))
    (when (eq (first column) :col)
      (let* ((relation (physical-scan-relation child relations))
             (table (getf relation :table)))
        (when table
          (let ((scratch (list (make-array (length (pg-class-columns table)))))
                (slot (1- (second column))))
            (return-from make-sorted-aggregate-input
              (instrument-physical-plan-iterator
               child (make-select-scan-iterator child relations nil nil nil nil nil scratch nil nil slot)))))))
    (make-physical-plan-iterator child relations)))

(defun shared-string-aggregate-sort-order (descriptors)
  "Recognize ordinary STRING_AGGs that can consume the same stable row order."
  (when (and (rest descriptors) (not *query-sort-arena-limit-bytes*)
             (every (lambda (descriptor)
                      (let ((input (getf descriptor :input)))
                        (and (eq (getf descriptor :kind) :string-agg)
                             (not (getf descriptor :aggregate-filter))
                             (eq (first input) :array)
                             (every (lambda (argument) (member (first argument) '(:col :const)))
                                    (second input)))))
                    descriptors))
    (let ((order (aggregate-index-order (first descriptors))))
      (when (and order (every (lambda (descriptor) (equal (aggregate-index-order descriptor) order))
                              (rest descriptors)))
        order))))

(defun aggregate-descriptor-without-sort (descriptor)
  (let ((copy (copy-list descriptor)))
    (remf copy :aggregate-sort)
    copy))

(defun make-shared-string-aggregate-input (input order descriptors)
  "Sort one projection of the referenced columns and return remapped transitions.
Only direct column reads and constants may move from scan order to replay."
  (let ((slots (make-hash-table :test #'eql))
        (columns nil))
    (flet ((projected-slot (column)
             (let ((source (second column)))
               (or (gethash source slots)
                   (setf (gethash source slots) (length (push column columns)))))))
      (let* ((sort-order
               (loop for (key . direction) in order
                     collect (cons (list :sort-output (projected-slot key) :type (expr-type key))
                                   direction)))
             (remapped
               (loop for descriptor in descriptors
                     for copy = (aggregate-descriptor-without-sort descriptor)
                     for arguments = (getf copy :input)
                     do (setf (getf copy :input)
                              (list* :array
                                     (loop for expression in (second arguments)
                                           collect (if (eq (first expression) :col)
                                                       (list* :col (projected-slot expression) (cddr expression))
                                                       expression))
                                     (cddr arguments)))
                     collect copy))
             (projection (coerce (nreverse columns) 'vector))
             (rows (make-mapping-sql-iterator
                    input
                    (lambda (row)
                      (values (map 'vector (lambda (column) (eval-expr column row)) projection) t)))))
        (values (make-select-sort-iterator rows sort-order :raw-projection-p t) remapped)))))

(defun direct-string-aggregate-bindings (descriptors)
  "Bind column slots and constant delimiters for already ordered STRING_AGG.
The general aggregate input evaluator handles expressions, FILTER, and sorting."
  (loop for descriptor in descriptors
        for input = (getf descriptor :input)
        for arguments = (second input)
        unless (and (eq (getf descriptor :kind) :string-agg)
                    (not (getf descriptor :aggregate-sort))
                    (not (getf descriptor :aggregate-filter))
                    (eq (first input) :array)
                    (not (getf (cddr input) :multidims))
                    (= (length arguments) 2)
                    (eq (caar arguments) :col)
                    (eq (first (second arguments)) :const))
          do (return-from direct-string-aggregate-bindings nil)
        collect (cons (1- (second (first arguments))) (second (second arguments)))))

(defun make-direct-string-aggregate-iterator (input descriptors bindings)
  "Consume already ordered rows with the existing STRING_AGG transition.
The private argument pairs are reused because stepping copies their contents."
  (let ((done nil)
        (pairs (map 'vector (lambda (binding) (vector +null+ (cdr binding))) bindings))
        (slots (map 'vector #'car bindings)))
    (make-sql-iterator
     (lambda ()
       (unless done
         (setf done t)
         (with-query-temp-files ()
                                (let ((states nil))
                                  (unwind-protect
                                       (progn
                                         (setf states (make-aggregate-transition-states descriptors))
                                         (loop
                                           (multiple-value-bind (row present) (sql-iterator-next input)
                                             (unless present (return))
                                             (dotimes (index (length pairs))
                                               (let ((pair (svref pairs index)))
                                                 (setf (svref pair 0) (aref row (svref slots index)))
                                                 (append-string-aggregate-value (svref states index) pair)))))
                                         (values (aggregate-transition-results states descriptors t #()) t nil))
                                    (close-aggregate-transition-states states))))))
     (lambda () (close-sql-iterator input)))))

(defun bind-ungrouped-scalar-inputs (descriptors scratch)
  "Bind plain scalar arguments in descriptor order as in ExecBuildAggTrans.
Return a second value indicating whether evaluation needs row context."
  (let* ((needs-context nil)
         (readers
           (mapcar (lambda (descriptor)
                     (let ((input (getf descriptor :input)))
                       (when input
                         (or (prepare-aggregate-length-column-reader input)
                             (prepare-aggregate-integer-expression-reader input)
                             (progn
                               (setf needs-context t)
                               (lambda (row) (eval-expr input row)))))))
                   descriptors)))
    (values (lambda (row)
              (loop for reader in readers for slot from 0
                    when reader do (setf (svref scratch slot) (funcall reader row))))
            needs-context)))

(declaim (inline step-scan-aggregate-states))

(defun step-scan-aggregate-states (states kinds input &optional slots (compare #'compare-3way))
  "Use the shared scalar or read each transition's slot from a borrowed row.
COUNT(*) ignores its argument, even when every projected value is NULL."
  (declare (type simple-vector states kinds))
  (dotimes (index (length kinds))
    (let ((value (if slots
                     (let ((slot (svref slots index)))
                       (if slot (svref input slot) +null+))
                     input)))
      (advance-scalar-aggregate states index (svref states index)
                                value (svref kinds index) compare))))

(defun hash-aggregate-build-lengths (node descriptors)
  "Bind native lengths on the build side before retaining or spilling rows.
Like create_hashjoin_plan's small inner target list, keep only the needed
value. Plain aggregate slots cannot represent expressions directly. Reuse
the source position only for non-key columns with one length mode. A bare
COUNT of that column still sees exactly the same NULLs."
  (let* ((join (second node))
         (left-p (getf join :build-left-p))
         (start (if left-p 0 (getf join :left-width)))
         (width (getf join (if left-p :left-width :right-width)))
         (keys (nth (if left-p 0 1) (getf join :hash-keys)))
         (lengths nil))
    (unless (and (eq (first (if left-p (third node) (fourth node))) :seq-scan)
                 (every #'integerp keys)) (return-from hash-aggregate-build-lengths nil))
    (flet ((bind-input (descriptor)
             (let ((input (getf descriptor :input)))
               (if (not (eq (first input) :func))
                   descriptor
                   (multiple-value-bind (mode column) (native-length-column-input input)
                     (unless (and mode
                                  (<= 1 (- (second column) start) width))
                       (return-from hash-aggregate-build-lengths nil))
                     (let* ((slot (- (second column) start 1))
                            (previous (assoc slot lengths)))
                       (when (or (find slot keys) (and previous (not (eq mode (cdr previous)))))
                         (return-from hash-aggregate-build-lengths nil))
                       (unless previous (push (cons slot mode) lengths)))
                     (let ((copy (copy-list descriptor))) (setf (getf copy :input) column) copy))))))
      (let ((bound (mapcar #'bind-input descriptors))
            (output (make-array width)))
        (values bound
                (lambda (row)
                  (replace output row)
                  (loop for (slot . mode) in lengths
                        do (setf (svref output slot) (native-length-inline-value (aref row slot) mode)))
                  (values output t nil)))))))

(defun make-hash-pair-aggregate (child relations descriptors)
  "Like ExecBuildAggTrans, bind plain transition arguments to input slots.
The hash join supplies borrowed rows in logical left-to-right order.
Keep the row-producing path for residuals, row context and EXPLAIN ANALYZE."
  (when (and (eq (first child) :hash-join)
             (null (getf (second child) :hash-residual t))
             (not *query-plan-instrumentation-p*) (not *statement-statistics-store*)
             (not *select-toast-slice-plan*) (not *datum-origin-capture*)
             (integerp (getf (second child) :left-width))
             (integerp (getf (second child) :right-width))
             (every (lambda (descriptor)
                      (or (member (getf descriptor :kind) '(:count :count-expr))
                          (and (member (getf descriptor :kind) '(:min :max :sum :avg))
                               (member (first (getf descriptor :input)) '(:col :func))
                               (member (expr-type (getf descriptor :input)) '(:int2 :int4 :int8)))))
                    descriptors))
    (multiple-value-bind (bound build-length-projector)
        (if (some (lambda (d) (eq (first (getf d :input)) :func)) descriptors)
            (hash-aggregate-build-lengths child descriptors)
            descriptors)
      (unless bound (return-from make-hash-pair-aggregate nil))
      (multiple-value-bind (slots required) (plain-aggregate-slots nil bound)
        (when (and slots (<= required (+ (getf (second child) :left-width) (getf (second child) :right-width))))
          (let* ((join (second child))
                 (width (getf join :left-width))
                 (kinds (map 'simple-vector (lambda (d) (getf d :kind)) descriptors))
                 (states nil) (done nil))
            (flet ((consume (left right)
                     (dotimes (i (length slots))
                       (let* ((slot (svref slots i))
                              (value (cond ((null slot) +null+)
                                           ((< slot width) (aref left slot))
                                           (t (aref right (- slot width))))))
                         (advance-scalar-aggregate states i (svref states i) value (svref kinds i))))))
              (let ((input (make-physical-hash-join-iterator child relations :consume-pair #'consume :build-length-projector build-length-projector)))
                (make-sql-iterator
                 (lambda ()
                   (unless done
                     (setf done t)
                     (with-query-temp-files ()
                                            (setf states (make-aggregate-transition-states descriptors))
                                            (unwind-protect
                                                 (progn (sql-iterator-next input)
                                                        (values (aggregate-transition-results states descriptors) t))
                                              (close-aggregate-transition-states states)))))
                 (lambda () (close-sql-iterator input)))))))))))

(defun make-ungrouped-scalar-iterator (input descriptors &optional scan-polls-p initial-states direct-slots)
  "Consume the current row directly before pulling the next one.
As in ExecBuildAggTrans, bind plain arguments and transitions together.
A shared integer column needs no argument row. Other inputs are evaluated
in descriptor order before stepping any state. After the first pull a
polling heap scan can own the interrupt check. INITIAL-STATES lets a
resident inner scan step the same transitions as the ordinary row path.
DIRECT-SLOTS is a private projection for a terminal scan. The caller
must rule out row context and evaluate every residual before using it."
  (let* ((scratch (make-array (length descriptors) :initial-element +null+))
         (kinds (map 'simple-vector (lambda (descriptor) (getf descriptor :kind)) descriptors))
         (tracks-origins-p (some #'aggregate-transition-retains-origin-p descriptors))
         (column (unless direct-slots (shared-aggregate-column descriptors)))
         (slot (and column (1- (second column))))
         (done nil))
    (multiple-value-bind (read-inputs needs-context)
        (unless (or slot direct-slots) (bind-ungrouped-scalar-inputs descriptors scratch))
      (flet ((consume (states retained)
               (loop for input-polls-p = nil then scan-polls-p
                     do (multiple-value-bind (row present origins toast presence)
                            (if input-polls-p (sql-iterator-next-after-poll input) (sql-iterator-next input))
                          (unless present (return))
                          (let ((general-input-p (or *datum-origin-capture* toast *statement-statistics-store*)))
                            (if (or direct-slots (and slot (not general-input-p)))
                                (step-scan-aggregate-states states kinds (if direct-slots row (aref row slot)) direct-slots)
                                (progn
                                  (cond
                                    (general-input-p
                                     (multiple-value-bind (values input-origins)
                                         (with-sql-iterator-row-context (origins toast presence)
                                           (aggregate-input-row row nil descriptors scratch))
                                       (when (and retained tracks-origins-p)
                                         (step-aggregate-transition-origins states descriptors values input-origins retained 0))))
                                    (needs-context
                                     (with-sql-iterator-row-context (origins toast presence) (funcall read-inputs row)))
                                    (t (funcall read-inputs row)))
                                  (step-scalar-aggregate-states states kinds scratch))))))))
        (declare (inline consume))
        (make-sql-iterator
         (lambda ()
           (unless done
             (with-query-temp-files ()
                                    (let ((states (or initial-states (make-aggregate-transition-states descriptors)))
                                          (retained (when *datum-origin-capture*
                                                      (make-array (length descriptors) :initial-element nil))))
                                      (unwind-protect
                                           (progn
                                             (consume states retained)
                                             (setf done t)
                                             (values (aggregate-transition-results states descriptors) t retained))
                                        (close-aggregate-transition-states states))))))
         (lambda () (close-sql-iterator input)))))))

(defun bind-cross-sum (join input)
  "Summarize one direct integer operand after the inner scan seals.
Bound every product or sum and every intermediate bigint transition
by absolute magnitude. Return NIL as a second value to replay normally
when cancellation could hide overflow. No summary retains a row."
  (when (and (strict-integer-operator input)
             (member (second input) '("+" "-" "*") :test #'equal)
             (eq (first (third input)) :col) (eq (first (fourth input)) :col))
    (multiple-value-bind (slots reverse-p) (join-column-offsets join (third input) (fourth input))
      (when slots
        (let* ((outer (car slots)) (inner (cdr slots))
                                   (op (char (second input) 0))
                                   (limit (ecase (expr-type input) (:int2 32767) (:int4 +int4-max+) (:int8 +int8-max+)))
                                   (ready nil) (n 0) (total 0) (largest 0))
          (lambda (row rows state)
            (unless ready
              (loop for item across rows for x = (aref item inner)
                    do (check-for-interrupts)
                       (unless (eq x +null+)
                         (incf n) (incf total x) (setf largest (max largest (abs x)))))
              (setf ready t))
            (let ((y (aref row outer)))
              (if (or (zerop n) (eq y +null+))
                  (values +null+ t)
                  (let ((bound (if (char= op #\*) (* largest (abs y)) (+ largest (abs y))))
                        (current (sum-transition-value state)))
                    (when (and (<= bound limit)
                               (or (not (eq (sum-transition-type state) :int8))
                                   (<= (+ (if (eq current +null+) 0 (abs current)) (* n bound)) +int8-max+)))
                      (values (ecase op
                                (#\+ (+ total (* n y)))
                                (#\- (if reverse-p (- total (* n y)) (- (* n y) total)))
                                (#\* (* total y)))
                              t)))))))))))

(defun make-cross-aggregate (child relations descriptors)
  "Replace resident Cartesian replays with one transition per outer row.
As in ExecNestLoop, read the first outer tuple before starting the inner.
The first pass, spills and uncertain arithmetic use ordinary row evaluation."
  (when (and (eq (first child) :nested-loop-join) (eq (first (fourth child)) :seq-scan)
             (not *query-plan-instrumentation-p*) (not *statement-statistics-store*)
             (not *select-toast-slice-plan*) (not *datum-origin-capture*))
    (let ((join (second child)))
      (when (and (eq (getf join :type) :inner) (unconditional-join-qual-p (getf join :qual))
                 (not (getf join :qual-prefix-width))
                 (not (physical-join-rescans-inner-p join (fourth child)))
                 (every #'plain-scalar-aggregate-p descriptors))
        (let ((sums (make-array (length descriptors) :initial-element nil))
              (partials (make-array (length descriptors))))
          (loop for d in descriptors for i from 0
                unless (eq (getf d :kind) :count)
                  do (unless (and (eq (getf d :kind) :sum)
                                  (setf (svref sums i) (bind-cross-sum join (getf d :input))))
                       (return-from make-cross-aggregate nil)))
          (let ((states (make-aggregate-transition-states descriptors)))
            (flet ((reduce-inner (row rows)
                     ;; Prove every transition safe before changing any of them.
                     (dotimes (i (length sums))
                       (when (svref sums i)
                         (multiple-value-bind (value safe) (funcall (svref sums i) row rows (svref states i))
                           (unless safe (return-from reduce-inner nil))
                           (setf (svref partials i) value))))
                     (dotimes (i (length sums) t)
                       (if (svref sums i)
                           (advance-scalar-aggregate states i (svref states i) (svref partials i) :sum)
                           (incf (svref states i) (length rows))))))
              (make-ungrouped-scalar-iterator
               (make-replayed-join-iterator child relations nil nil t #'reduce-inner)
               descriptors nil states))))))))

(defun aggregate-group-prefix-equal-p (group row)
  "Compare already evaluated group slots in the order of ExecBuildGroupingEqual.
GROUPING-ROWS-EQUAL-P evaluates expressions against source rows instead."
  (loop for i downfrom (1- (length group)) to 0
        always (sql-grouping-value-equal-p (aref group i) (aref row i))))

(defun make-sorted-aggregate-iterator (input group-keys descriptors &optional scan-polls-p)
  "Finalize one group per pull, preserving the first row of the next group.
The current group's transition states are closed before the row is returned,
including when finalization or input evaluation fails."
  (let ((sum (ungrouped-sum-descriptor group-keys descriptors)))
    (when sum
      (return-from make-sorted-aggregate-iterator
        (make-ungrouped-sum-iterator input (getf sum :input) (getf sum :type) scan-polls-p))))
  (when (and (null group-keys) (every #'plain-scalar-aggregate-p descriptors))
    (return-from make-sorted-aggregate-iterator
      (make-ungrouped-scalar-iterator input descriptors scan-polls-p)))
  (when (and (null group-keys) (not *datum-origin-capture*))
    (let ((order (shared-string-aggregate-sort-order descriptors)))
      (when order
        (multiple-value-bind (sorted remapped)
            (make-shared-string-aggregate-input input order descriptors)
          (return-from make-sorted-aggregate-iterator
            (make-sorted-aggregate-iterator sorted nil remapped))))))
  (when (and (null group-keys) (not *datum-origin-capture*))
    (let ((bindings (direct-string-aggregate-bindings descriptors)))
      (when bindings
        (return-from make-sorted-aggregate-iterator
          (make-direct-string-aggregate-iterator input descriptors bindings)))))
  (let* ((width (length group-keys))
         ;; Evaluated rows already begin with their grouping keys. Keep the
         ;; metadata-bearing sort only when datum origins must survive spill.
         (projected-p (and group-keys (not *datum-origin-capture*)))
         (slots (and group-keys (plain-aggregate-slots group-keys descriptors)))
         (keys (loop for key in group-keys for position from 1
                     collect (annotate-expression-collation
                              (list (if projected-p :sort-output :col) position :type (expr-type key) :typmod (expr-typmod key))
                              (expr-collation key) nil)))
         (missing-collation-p
           (some (lambda (descriptor)
                   (loop for (nil type nil collation) in (getf (getf descriptor :aggregate-sort) :keys)
                           thereis (missing-scalar-sort-collation-p type collation)))
                 descriptors))
         (tracks-transition-origins-p (some #'aggregate-transition-retains-origin-p descriptors))
         ;; Ungrouped transitions consume the row before pulling another.
         (scratch-row (unless keys (cons nil (make-array (length descriptors)
                                                         :initial-element +null+))))
         (order-readers (bind-aggregate-order-readers descriptors))
         (read-string-input (when scratch-row
                              (bind-ungrouped-ordered-string-input descriptors order-readers)))
         (evaluated (make-mapping-sql-iterator
                     input
                     (lambda (row)
                       (when missing-collation-p
                         (report-indeterminate-comparison-collation "<"))
                       (cond
                         (slots
                          (let ((values (make-array (length slots))))
                            (dotimes (i (length slots))
                              (let ((slot (svref slots i)))
                                (setf (svref values i) (if slot (aref row slot) +null+))))
                            (values values t nil)))
                         ((and read-string-input (not *datum-origin-capture*))
                          (setf (svref (cdr scratch-row) 0) (funcall read-string-input row))
                          (values scratch-row t nil))
                         (t
                          (multiple-value-bind (values origins)
                              (aggregate-input-row row group-keys descriptors
                                                   (cdr scratch-row) order-readers)
                            (values (if projected-p values (or scratch-row (cons nil values))) t origins)))))))
         (ordered (if keys
                      (make-select-sort-iterator evaluated (mapcar #'list keys) :raw-projection-p projected-p)
                      evaluated))
         (pending nil)
         (pending-origins nil)
         (pull-pending
           (lambda ()
             (multiple-value-bind (row present origins) (sql-iterator-next ordered)
               (setf pending (and present (if projected-p row (cdr row)))
                     pending-origins origins))))
         (done nil))
    (make-sql-iterator
     (lambda ()
       (unless done
         ;; An ungrouped aggregate has a transition even with no input rows.
         (when (and missing-collation-p (null keys))
           (report-indeterminate-comparison-collation "<"))
         (unless pending (funcall pull-pending))
         (if (and keys (null pending))
             (progn (setf done t) (values nil nil))
             (with-query-temp-files ()
                                    (let ((states nil)
                                          (group (if pending (subseq pending 0 width) #()))
                                          (group-origins (and pending-origins (subseq pending-origins 0 width)))
                                          (transition-origins (make-array (length descriptors) :initial-element nil)))
                                      (unwind-protect
                                           (progn
                                             (setf states (make-aggregate-transition-states descriptors))
                                             (loop while pending
                                                   do (when (and tracks-transition-origins-p *datum-origin-capture*)
                                                        (step-aggregate-transition-origins
                                                         states descriptors pending pending-origins transition-origins width))
                                                      (cond
                                                        ((and read-string-input (not *datum-origin-capture*))
                                                         ;; Sort accepted strings even when the argument is NULL.
                                                         (let ((value (svref pending 0)))
                                                           (unless (eq value :aggregate-filter-rejected)
                                                             (append-ordered-aggregate-row (svref states 0) value))))
                                                        (t (step-aggregate-transition-states states descriptors pending width)))
                                                      (funcall pull-pending)
                                                   until (and pending keys (not (aggregate-group-prefix-equal-p group pending))))
                                             (setf done (null pending))
                                             (values (concatenate 'vector group (aggregate-transition-results states descriptors t group))
                                                     t (and *datum-origin-capture*
                                                            (concatenate 'vector
                                                                         (or group-origins (make-array width :initial-element nil))
                                                                         transition-origins))))
                                        (close-aggregate-transition-states states)))))))
     (lambda () (close-sql-iterator ordered)))))

(defun make-hash-aggregate-sort-fallback-iterator (path keys count)
  "Reduce adjacent canonical keys from one non-shrinking overflow batch.
The parent owns PATH. This iterator closes its sort and input stream on exit."
  (let* ((stream nil)
         (capture-p *datum-origin-capture*)
         (input
           (make-sql-iterator
            (lambda ()
              (unless stream
                (sb-sys:without-interrupts
                  (setf stream (open-query-temp-input path nil t))))
              (let ((record (query-spill-read-record stream)))
                (unless (eq record +query-spill-eof+)
                  (if capture-p
                      (values (cons nil (first record)) t (datum-origins-from-spill (second record)))
                      (values (cons nil record) t)))))
            (lambda () (finish-query-temp-stream stream nil))))
         (sorted (make-select-sort-iterator input (mapcar (lambda (key) (cons key nil)) keys)))
         (pending nil)
         (pending-key nil)
         (pending-origins nil)
         (done nil))
    (labels ((advance ()
               (multiple-value-bind (row present origins) (sql-iterator-next sorted)
                 (if present
                     (let ((*query-row-origins* origins))
                       (multiple-value-setq (pending pending-key pending-origins)
                         (hash-aggregate-group keys (cdr row)))
                       (unless count (setf pending (cdr row) pending-origins origins)))
                     (setf pending nil done t)))))
      (make-sql-iterator
       (lambda ()
         (unless done
           (unless pending (advance))
           (unless done
             (let ((key pending-key)
                   (group pending)
                   (origins pending-origins)
                   (rows 0))
               (loop do (incf rows) (advance)
                     until (or done (not (equal key pending-key))))
               (if count
                   (values (concatenate 'vector group (make-array count :initial-element rows))
                           t (and capture-p
                                  (concatenate 'vector (or origins #())
                                               (make-array count :initial-element nil))))
                   (values group t origins))))))
       (lambda () (close-sql-iterator sorted))))))

(defun make-hash-aggregate-batch-iterator (source keys count memory-limit depth &key input count-slot)
  "Yield in-memory states before processing overflow partitions one at a time.
The iterator owns the overflow and pending partition files. Closing it early
also closes the active child and input, then removes its remaining files."
  (let ((groups nil)
        (origins nil)
        (spill nil)
        (spill-count 0)
        (partitions nil)
        (child-path nil)
        (child nil)
        (started-p nil))
    (labels ((read-batch (batch-source)
               (multiple-value-setq (groups origins spill spill-count)
                 (prepare-hash-aggregate-batch batch-source keys count memory-limit count-slot)))
             (close-child ()
               (unwind-protect (close-sql-iterator child)
                 (setf child nil)
                 (when child-path
                   (delete-query-temp-file child-path)
                   (setf child-path nil))))
             (process-overflow ()
               (multiple-value-bind (batch-paths fallback-p)
                   (partition-hash-aggregate-overflow spill spill-count keys depth)
                 (cond
                   ((and fallback-p
                         (or count-slot
                             (some (lambda (key) (sql-hash-only-type-p (expr-type key))) keys)))
                    ;; Each pass admits at least one group. Peel in this iterator
                    ;; so equality-only keys need neither sorting nor nested passes.
                    (let ((path spill))
                      (setf spill nil)
                      (unwind-protect
                           (read-batch (lambda (emit) (hash-aggregate-spill-file path emit)))
                        (delete-query-temp-file path))))
                   (fallback-p
                    (setf child (make-hash-aggregate-sort-fallback-iterator spill keys count)
                          child-path spill
                          spill nil))
                   (t
                    (setf partitions batch-paths)
                    (delete-query-temp-file spill)
                    (setf spill nil))))))
      (make-sql-iterator
       (lambda ()
         (unless started-p
           (read-batch source)
           (setf started-p t)
           (close-sql-iterator input))
         (loop
           (when groups
             (let* ((state (pop groups))
                    (group-origins (gethash state origins)))
               (remhash state origins)
               (return (values (hash-aggregate-state-row state) t
                               (when *datum-origin-capture*
                                 (if count
                                     (concatenate 'vector (or group-origins #())
                                                  (make-array count :initial-element nil))
                                     group-origins))))))
           (when spill (process-overflow))
           (unless (or child groups spill)
             (unless partitions (return))
             (let ((path (cdr (pop partitions))))
               (setf child-path path
                     child (make-hash-aggregate-batch-iterator
                            (lambda (emit) (hash-aggregate-spill-file path emit))
                            keys count memory-limit (1+ depth) :count-slot count-slot))))
           (when child
             (multiple-value-bind (row present row-origins) (sql-iterator-next child)
               (when present (return (values row t row-origins))))
             (close-child))))
       (lambda ()
         (unwind-protect
              (unwind-protect (close-child)
                (when spill (delete-query-temp-file spill))
                (hash-aggregate-delete-partitions partitions))
           (close-sql-iterator input)))))))

(defun make-sorted-set-operation-groups (input keys width)
  "Reduce each adjacent group in a bounded sort of the two tagged inputs."
  (let ((sorted (make-select-sort-iterator input (mapcar (lambda (key) (cons key nil)) keys)))
        (pending nil)
        (origins nil))
    (labels ((advance ()
               (multiple-value-bind (row present row-origins) (sql-iterator-next sorted)
                 (setf pending (and present (car row)) origins row-origins))))
      (make-sql-iterator
       (lambda ()
         (unless pending (advance))
         (when pending
           (let ((representative (copy-query-sort-value pending))
                 (group-origins (and origins (copy-seq origins)))
                 (counts (make-array 2 :initial-element 0)))
             (loop do (incf (aref counts (aref pending width)))
                      (advance)
                   while (and pending (grouping-rows-equal-p keys representative pending)))
             (values (concatenate 'vector (subseq representative 0 width) counts) t group-origins))))
       (lambda () (close-sql-iterator sorted))))))

(defun set-operation-output-count (kind left right)
  (ecase kind
    (:intersect (if (and (plusp left) (plusp right)) 1 0))
    (:intersect-all (min left right))
    (:except (if (and (plusp left) (zerop right)) 1 0))
    (:except-all (max 0 (- left right)))))

(defun make-set-operation-iterator (spec input)
  "Emit the set operation's result without materializing repeated output rows."
  (destructuring-bind (kind strategy keys) spec
    (let* ((width (length keys))
           (groups (ecase strategy
                     (:sorted (make-sorted-set-operation-groups input keys width))
                     (:hashed
                      (make-hash-aggregate-batch-iterator
                       (lambda (emit) (map-sql-iterator input (lambda (row) (funcall emit (car row)))))
                       keys 2 (max 1 (effective-query-work-memory-bytes)) 0
                       :input input :count-slot width))))
           (remaining 0)
           (result nil)
           (origins nil))
      (make-sql-iterator
       (lambda ()
         (block next-row
           (loop while (zerop remaining)
                 do (multiple-value-bind (row present row-origins) (sql-iterator-next groups)
                      (unless present (return-from next-row nil))
                      (setf remaining (set-operation-output-count kind (aref row width)
                                                                  (aref row (1+ width))))
                      (when (plusp remaining)
                        (let ((values (subseq row 0 width)))
                          (setf result (cons values values)
                                origins (and row-origins (subseq row-origins 0 width)))))))
           (check-for-interrupts)
           (decf remaining)
           (values result t origins)))
       (lambda () (close-sql-iterator groups))))))

(defun make-ungrouped-count-iterator (input aggregate-count)
  "Consume INPUT into one COUNT(*) state, including when the input is empty."
  (let ((done-p nil))
    (make-sql-iterator
     (lambda ()
       (unless done-p
         (setf done-p t)
         (let ((rows 0))
           (unwind-protect
                (loop
                  (multiple-value-bind (row present) (sql-iterator-next input)
                    (unless present (return))
                    ;; Heap pages and inner joins can report multiple matches per pull.
                    (incf rows (if (integerp row) row 1))))
             (close-sql-iterator input))
           (values (make-array aggregate-count :initial-element rows)
                   t (when *datum-origin-capture*
                       (make-array aggregate-count :initial-element nil))))))
     (lambda () (close-sql-iterator input)))))

(defun make-hash-aggregate-iterator (input group-keys aggregate-count &key distinct-p)
  "Consume INPUT into hash batches and return one aggregate group per pull."
  (let* ((keys (loop for key in group-keys for slot from 1
                     collect (list :col slot :type (expr-type key) :typmod (expr-typmod key))))
         (source
           (lambda (emit)
             (map-sql-iterator
              input
              (lambda (row)
                (multiple-value-bind (values key origins)
                    (hash-aggregate-group group-keys (if distinct-p (car row) row))
                  (declare (ignore key))
                  (let ((*query-row-origins* origins))
                    (funcall emit (coerce values 'vector))))))))
         (batch (make-hash-aggregate-batch-iterator
                 source keys aggregate-count (max 1 (effective-query-work-memory-bytes)) 0 :input input)))
    (if distinct-p
        (make-mapping-sql-iterator batch (lambda (row) (values (cons row row) t *query-row-origins*)))
        batch)))

(defun make-hash-distinct-iterator (input keys)
  (make-hash-aggregate-iterator input keys 0 :distinct-p t))

(defun fixed-hash-count-scan-table (node relations type width)
  (when (eq (first node) :seq-scan)
    (let* ((relation (physical-scan-relation node relations))
           (table (getf relation :table))
           (columns (and table (pg-class-columns table))))
      (when (and (direct-single-column-layout-p columns)
                 (eq (pg-column-type (aref columns 0)) type)
                 (= (column-fixed-size (aref columns 0)) width)
                 (= (column-align (aref columns 0)) (min width 8))
                 (not (getf relation :row-source))
                 (not (getf relation :virtual-p)))
        table))))

(defun make-plan-node-cardinality-observer (node)
  "Instrument a fused operator that consumes or produces rows without yielding them."
  (let ((metadata (and *query-plan-instrumentation-p* *cte-active-plan*
                       (gethash node (query-plan-metadata *cte-active-plan*)))))
    (when metadata
      (lambda (operation)
        (let* ((result nil)
               (rows 0)
               (iterator
                 (instrument-physical-plan-iterator
                  node (make-sql-iterator
                        (lambda ()
                          (multiple-value-setq (result rows) (funcall operation))
                          (values nil nil))))))
          (unwind-protect (sql-iterator-next iterator)
            (close-sql-iterator iterator))
          (incf (plan-node-metadata-actual-row-count metadata) rows)
          (values result rows))))))

(defun execute-fixed-hash-count (node build-node probe-node build probe snapshot count-join)
  (let* ((observer (make-plan-node-cardinality-observer node))
         (metadata (when observer (gethash node (query-plan-metadata *cte-active-plan*))))
         (stats (when metadata
                  (or (plan-node-metadata-hash-join-stats metadata)
                      (setf (plan-node-metadata-hash-join-stats metadata) (make-hash-join-stats))))))
    (flet ((run ()
             (let ((count (funcall count-join
                                   build probe snapshot :stats stats
                                   :observe-build (make-plan-node-cardinality-observer build-node)
                                   :observe-probe (make-plan-node-cardinality-observer probe-node))))
               (values count count))))
      (declare (dynamic-extent #'run))
      (if observer (funcall observer #'run) (run)))))

(defun hash-build-row-capacity (blocks datum-bytes)
  "Upper bound by physical tuple capacity, independent of statistics.
A projected key supplied by ADD COLUMN need not occupy any tuple bytes."
  (* blocks (floor (- +blcksz+ +size-of-page-header+)
                   (+ +size-of-item-id+ +size-of-heap-tuple-header+ datum-bytes))))

(defun projected-hash-slot-count (blocks)
  "Keep at least one third of the power-of-two table empty for probing."
  (let ((rows (hash-build-row-capacity blocks 0)))
    (when (<= rows +int4-hash-load-limit+)
      (ash 1 (integer-length (floor (* 3 rows) 2))))))

(defun fixed-hash-counter (blocks width spill-p)
  "Bound visible build keys by physical capacity, even with stale statistics.
Every non-NULL key needs at least a header, its datum and a line pointer.
New rows appended by other transactions cannot enter this statement's snapshot."
  (cond ((<= (hash-build-row-capacity blocks width) +int4-hash-load-limit+)
         (ecase width
           (4 #'count-resident-int4-join)
           (8 #'count-resident-int8-join)
           (16 #'count-resident-interval-join)))
        (spill-p
         (ecase width
           (4 #'count-int4-heap-hash-join)
           (8 #'count-int8-heap-hash-join)
           (16 #'count-interval-heap-hash-join)))))

(defun make-counted-hash-result (node build-node probe-node build probe snapshot counter)
  "Run one cardinality reduction on first pull, observing both input scans."
  (let ((done nil))
    (make-sql-iterator
     (lambda ()
       (unless done
         (setf done t)
         (let ((count (execute-fixed-hash-count node build-node probe-node build probe snapshot counter)))
           (unless (typep count '(signed-byte 64))
             (ereport "22003" "bigint out of range"))
           (values (vector count) t)))))))

(defun make-single-column-hash-count (node relations)
  (let ((join (second node)))
    (multiple-value-bind (left right equality-p) (equality-column-references (getf join :qual))
      (when (and equality-p (eq (expr-type left) (expr-type right))
                 (member (expr-type left) '(:int4 :oid :float4 :date :int8 :float8 :time :timestamp :timestamptz :interval))
                 (or (and (= (second left) 1) (= (second right) 2))
                     (and (= (second left) 2) (= (second right) 1))))
        (let* ((type (expr-type left))
               (width (case type
                        ((:int4 :oid :float4 :date) 4)
                        (:interval 16)
                        (otherwise 8)))
               (left-node (third node))
               (right-node (fourth node))
               (left-table (fixed-hash-count-scan-table left-node relations type width))
               (right-table (fixed-hash-count-scan-table right-node relations type width)))
          (when (and left-table right-table)
            (when (getf join :build-left-p)
              (rotatef left-table right-table)
              (rotatef left-node right-node))
            (let ((count-join (fixed-hash-counter (buf-nblocks (pg-class-relfilenode right-table))
                                                  width (getf join :hash-spill-pages))))
              (when count-join
                (make-counted-hash-result node right-node left-node right-table left-table
                                          *current-snapshot* count-join)))))))))

(defun make-fixed-hash-count-iterator (aggregate relations)
  "Reduce a pure fixed-width scalar equality join directly to COUNT(*)."
  (let* ((node (fourth aggregate))
         (join (second node)))
    (when (and (null (second aggregate))
               ;; The planner only uses HashAggregate for COUNT(*) transitions.
               (eql (third aggregate) 1)
               (eq (first node) :hash-join) (eq (getf join :type) :inner)
               (not *datum-origin-capture*)
               (>= (effective-query-work-memory-bytes) (* 64 1024))
               (not *query-temp-file-limit-bytes*)
               (not (and *query-temp-quota* (query-temp-quota-limit *query-temp-quota*))))
      (or (make-single-column-hash-count node relations)
          (make-projected-integer-hash-count node relations)))))

(defun scalar-scan-comparator (type)
  "Select a comparator for values whose SQL type is established by the scan."
  (case type
    ((:int2 :int4 :int8 :oid :oid8 :date :time :timestamp :timestamptz)
     (lambda (left right)
       (declare (type integer left right))
       (cond ((< left right) -1) ((> left right) 1) (t 0))))
    ((:text :varchar :name) #'sql-string-compare)
    ((:float4 :float8 :numeric :uuid :timetz :interval) #'compare-3way)))

(defun make-octet-span-comparison (literal accept &optional utf8-p)
  "Compare a page span to LITERAL. For text, LITERAL is valid UTF-8.
Validate the unmatched suffix before reporting a handled comparison."
  (declare (type (simple-array (unsigned-byte 8) (*)) literal))
  (let ((length (length literal)))
    (declare (type fixnum length))
    (lambda (page start end)
      (declare (type (simple-array (unsigned-byte 8) (*)) page)
               (type fixnum start end)
               (optimize (speed 3)))
      (let* ((span (the fixnum (- end start)))
             (prefix #+(or x86-64 arm64)
                     (let ((common (min span length)))
                       (if (>= common 32) (equal-packed-word-prefix literal page start common) 0))
                     #-(or x86-64 arm64) 0))
        (declare (type fixnum prefix))
        (when (or (not utf8-p)
                  ;; A matching word can end inside a scalar. Revalidate
                  ;; that scalar from its lead byte, even on a short page.
                  (%utf8-span-valid-p page (+ start (utf8-prefix-boundary literal prefix)) end))
          (values
           (funcall accept
                    (loop for index fixnum from (+ start prefix) below end
                          for position fixnum from prefix below length
                          for difference fixnum = (- (aref page index) (aref literal position))
                          unless (zerop difference) return difference
                            finally (return (- span length))))
           t))))))

(defun make-uuid-span-comparison (literal accept)
  "Compare a validated sixteen-byte heap span with a UUID's owned octets.
Check the first byte before loading words, which skip shared UUID prefixes."
  (declare (type (simple-array (unsigned-byte 8) (16)) literal))
  #+x86-64
  (let ((head (aref literal 0)))
    (sb-sys:with-pinned-objects (literal)
      (let* ((sap (sb-sys:vector-sap literal))
             (key-first (sb-sys:sap-ref-64 sap 0))
             (key-last (sb-sys:sap-ref-64 sap 8)))
        (declare (type (unsigned-byte 64) key-first key-last)
                 (type (unsigned-byte 8) head)
                 (optimize (speed 3) (safety 1)))
        (flet ((compare-word (a b)
                 (declare (type (unsigned-byte 64) a b))
                 (let ((difference (logxor a b)))
                   (if (zerop difference)
                       0
                       ;; XOR with the predecessor marks the first differing bit
                       ;; and every lower bit. Round its position down to a byte.
                       (let* ((bits (logxor difference (1- difference)))
                              (offset (logand (1- (logcount bits)) -8)))
                         (- (ldb (byte 8 offset) a) (ldb (byte 8 offset) b)))))))
          (declare (inline compare-word))
          (lambda (page start end)
            (declare (ignore end)
                     (type (simple-array (unsigned-byte 8) (*)) page)
                     (type fixnum start))
            (let ((lead (- (aref page start) head)))
              (funcall accept
                       (if (zerop lead)
                           (sb-sys:with-pinned-objects (page)
                             (let* ((sap (sb-sys:vector-sap page))
                                    (first (compare-word (sb-sys:sap-ref-64 sap start) key-first)))
                               (if (zerop first)
                                   (compare-word (sb-sys:sap-ref-64 sap (the fixnum (+ start 8))) key-last)
                                   first)))
                           lead))))))))
  #-x86-64
  (make-octet-span-comparison literal accept))

(defun make-text-filter-comparison (constant accept)
  "UTF-8 byte order agrees with SQL-STRING-COMPARE on valid scalar sequences."
  (when (stringp constant)
    (make-text-span-comparison (make-octet-span-comparison (string->bytes constant) accept t))))

(defun signed-integer-filter-operator (operator reversed-p)
  ;; All three SQL widths use Lisp integers. EQL also compares bignums by value.
  (cond ((string= operator "=") #'eql)
        ((string= operator "<>") (lambda (a b) (not (eql a b))))
        ((string= operator "<") (if reversed-p #'> #'<))
        ((string= operator ">") (if reversed-p #'< #'>))
        ((string= operator "<=") (if reversed-p #'>= #'<=))
        ((string= operator ">=") (if reversed-p #'<= #'>=))))

(defun array-span-member-p (probe type page data end)
  "Search a validated span of packed non-NULL array elements.
SQL-ARRAY-READ-FIXED-ELEMENT boxes large int8s and copies UUIDs. Compare
integer words directly, splitting int8 so neither half needs a bignum."
  (declare (type fixnum data end)
           (inline page-u16 page-u32)
           (optimize (speed 3) (safety 1)))
  (ecase type
    (:int2
     (let ((key (ldb (byte 16 0) probe)))
       (loop for i fixnum from data below end by 2 thereis (= key (page-u16 page i)))))
    (:int4
     (let ((key (ldb (byte 32 0) probe)))
       (loop for i fixnum from data below end by 4 thereis (= key (page-u32 page i)))))
    (:int8
     (let ((lo (ldb (byte 32 0) probe))
           (hi (ldb (byte 32 32) probe)))
       (loop for i fixnum from data below end by 8
               thereis (and (= lo (page-u32 page i))
                            (= hi (page-u32 page (+ i 4)))))))
    (:uuid
     (let ((key (sql-uuid-bytes probe)))
       (loop for i fixnum from data below end by +sql-uuid-size+
               thereis (zerop (compare-octet-vector-to-span key page i +sql-uuid-size+)))))))

(defun make-array-span-test (array overlap-p)
  "Apply array_contain_compare's strict NULL semantics to packed elements."
  (let ((type (sql-array-element-type-id array))
        (probes (sql-array-elements array)))
    (lambda (page start end)
      (let ((data (sql-array-payload-layout page start end type nil)))
        (loop for probe across probes for i from 1
              when (zerop (logand i 4095)) do (check-for-interrupts)
                when (eq overlap-p (and (not (eq probe +null+))
                                        (array-span-member-p probe type page data end)))
                  return overlap-p
              finally (return (not overlap-p)))))))

(defun make-array-column-filter (qual heap-filter-p)
  "Use the stored array as the superset and retain ordinary decoding for TOAST."
  (let* ((operator (second qual))
         (reversed (eq (first (fourth qual)) :col))
         (column (if reversed (fourth qual) (third qual)))
         (literal (if reversed (third qual) (fourth qual)))
         (overlap-p (string= operator "&&"))
         (array (and (eq (first literal) :const) (second literal))))
    (when (and (or overlap-p (string= operator (if reversed "<@" "@>")))
               (eq (first column) :col) (sql-array-p array)
               (member (sql-array-element-type-id array) '(:int2 :int4 :int8 :uuid))
               (eq (expr-type column) (expr-type literal)))
      (let ((slot (1- (second column))))
        (flet ((accept (value)
                 (and (not (eq value +null+))
                      (sql-array-predicate (if overlap-p "&&" "@>") value array))))
          (values (lambda (row) (accept (aref row slot))) slot #'accept
                  (when heap-filter-p (make-array-span-test array overlap-p))))))))

(defun make-scalar-column-comparison-filter (expression &optional heap-filter-p)
  "Resolve slots and operators for comparisons against columns, literals and bound values."
  (when (eq (first expression) :binop)
    (when (and (eq (first (third expression)) :col)
               (eq (first (fourth expression)) :col))
      (return-from make-scalar-column-comparison-filter
        (bind-integer-row-comparison expression)))
    (let* ((operator (second expression))
           (left (third expression))
           (right (fourth expression))
           (reversed-p (eq (first right) :col))
           (column (if reversed-p right left))
           (literal (if reversed-p left right))
           ;; Each subquery invocation owns a parameter frame for the
           ;; lifetime of this scan, including lazily opened LIMIT inputs.
           (outer-column (and heap-filter-p (immediate-outer-column literal)))
           (outer (and outer-column (vectorp (caar *subquery-outer-frames*))
                       (<= 1 (second outer-column) (length (caar *subquery-outer-frames*)))
                       (member (expr-type literal) '(:int2 :int4 :int8 :uuid :varchar :text))))
           (parameter (and (bound-scan-parameter-p literal)
                           (signed-scan-datum-type-p (expr-type column))
                           (signed-scan-datum-type-p (expr-type literal))))
           (compare (scalar-scan-comparator (expr-type column)))
           (accept
             (cond ((string= operator "=") #'zerop)
                   ((string= operator "<>") (complement #'zerop))
                   ((string= operator "<") (if reversed-p #'plusp #'minusp))
                   ((string= operator ">") (if reversed-p #'minusp #'plusp))
                   ((string= operator "<=") (complement (if reversed-p #'minusp #'plusp)))
                   ((string= operator ">=") (complement (if reversed-p #'plusp #'minusp))))))
      (when (and compare accept (eq (first column) :col)
                 (or parameter outer (eq (first literal) :const))
                 (or (eq (expr-type column) (expr-type literal))
                     (and (member (expr-type column) '(:int2 :int4 :int8))
                          (member (expr-type literal) '(:int2 :int4 :int8)))))
        (let* ((slot (1- (second column)))
               (constant (cond (outer (eval-outer-reference literal))
                               (parameter (query-parameter-slot (second literal) *query-parameter-values*))
                               (t (second literal))))
               (integer-operator (when (signed-scan-datum-type-p (expr-type column))
                                   (signed-integer-filter-operator operator reversed-p)))
               (accept-value
                 (if integer-operator
                     (lambda (value)
                       (and (not (eq value +null+)) (not (eq constant +null+))
                            (funcall integer-operator value constant)))
                     (lambda (value)
                       (and (not (eq value +null+)) (not (eq constant +null+))
                            (funcall accept (funcall compare value constant)))))))
          (values (lambda (row) (funcall accept-value (aref row slot)))
                  slot accept-value
                  (when heap-filter-p
                    (case (expr-type column)
                      ((:text :varchar) (make-text-filter-comparison constant accept))
                      (:uuid (when (sql-uuid-p constant)
                               (make-uuid-span-comparison
                                (sql-uuid-bytes constant) accept)))))))))))

(defun make-regex-column-test (column literal heap-filter-p fold negated capture-p)
  "Prepare a column match or capture-existence test with scan-owned scratch."
  (let ((pattern (second literal)))
    (when (and (eq (first column) :col) (eq (first literal) :const)
               (stringp pattern))
      (let* ((slot (1- (second column)))
             (fixed (when (and heap-filter-p (simple-string-p pattern))
                      (pg-are::are-compile-fixed-program pattern fold)))
             (regular
               (when (and heap-filter-p (not fixed))
                 (let ((nfa (pg-are::are-compile-nfa pattern fold nil nil capture-p)))
                   (when (and nfa (zerop (pg-are::are-nfa-assertions nfa))) nfa))))
             (reference (when (and heap-filter-p (not (or fixed regular)))
                          (pg-are::are-compile-ascii-repeat-reference pattern fold)))
             ;; A mandatory first capture needs only the Boolean match.
             (span (when (and capture-p (not regular))
                     (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
             (program (or fixed regular))
             (cache-entry nil)
             (resolved (not (null program)))
             (accept
               (lambda (value)
                 (unless (eq value +null+)
                   (let ((matched
                           (block match
                             (when (and program (simple-string-p value))
                               (multiple-value-bind (found handled)
                                   (execute-prepared-sql-regex program value pattern span fold cache-entry)
                                 (when handled (return-from match found))
                                 (return-from match
                                   (execute-sql-regex-fallback value pattern span fold))))
                             (prog1 (execute-sql-regex value pattern span fold)
                               ;; Compile lazily on the first non-NULL input.
                               (unless resolved
                                 (multiple-value-setq (program cache-entry)
                                   (sql-regex-cache-lookup pattern fold capture-p))
                                 (setf resolved t))))))
                     (if negated (not matched) matched))))))
        (values (lambda (row) (funcall accept (aref row slot))) slot accept
                (cond (fixed
                       (lambda (page start end)
                         (let ((matched
                                 (and (not (and capture-p (pg-are::are-fixed-program-captures fixed)
                                                (null (pg-are::are-fixed-program-capture-start fixed))))
                                      (pg-are::are-fixed-match-ascii-p fixed page start end #'check-for-interrupts))))
                           (if negated (not matched) matched))))
                      (regular
                       (lambda (page start end)
                         (let ((matched (pg-are::are-nfa-match-ascii-p regular page start end #'check-for-interrupts)))
                           (if negated (not matched) matched))))
                      (reference
                       (lambda (page start end)
                         (let ((matched (pg-are::are-ascii-repeat-reference-payload-p
                                         reference page start end #'check-for-interrupts)))
                           (if negated (not matched) matched))))))))))

(defun make-regex-column-filter (expression heap-filter-p)
  (let* ((operator (second expression))
         (negated (char= (char operator 0) #\!))
         (fold (char= (char operator (1- (length operator))) #\*)))
    (make-regex-column-test (third expression) (fourth expression)
                            heap-filter-p fold negated nil)))

(defun make-regex-substring-count-iterator (node relations)
  "Count non-NULL regex captures directly on an eligible sequential scan."
  (destructuring-bind (kind groups descriptors child) node
    (declare (ignore kind))
    (when (and (not groups) (null (rest descriptors)) (eq (first child) :seq-scan)
               (not *query-plan-instrumentation-p*)
               (eq (getf (first descriptors) :kind) :count-expr)
               (null (getf (first descriptors) :aggregate-filter)))
      (let* ((expression (getf (first descriptors) :input))
             (arguments (third expression)))
        (when (and (eq (first expression) :func) (string= (second expression) "substring")
                   (null (getf (cdddr expression) :routine-signature))
                   (null (getf (cdddr expression) :indeterminate-collation-p))
                   (null (getf (cdddr expression) :variadic))
                   (= (length arguments) 2)
                   (eq (expr-type (first arguments)) :text)
                   (eq (expr-type (second arguments)) :text))
          (multiple-value-bind (row-test slot accept span-compare)
              (make-regex-column-test (first arguments) (second arguments) t nil nil t)
            (declare (ignore row-test))
            (when accept
              (let ((input (make-select-scan-iterator child relations slot accept t span-compare nil nil t)))
                (when input (make-ungrouped-count-iterator input 1))))))))))

(defun compile-ascii-regex-predicate (pattern fold)
  (let ((fixed (pg-are::are-compile-fixed-program pattern fold)))
    (when fixed
      (return-from compile-ascii-regex-predicate
        (lambda (page start end)
          (pg-are::are-fixed-match-ascii-p fixed page start end #'check-for-interrupts)))))
  (let ((regular (pg-are::are-compile-nfa pattern fold)))
    (when (and regular (zerop (pg-are::are-nfa-assertions regular)))
      (return-from compile-ascii-regex-predicate
        (lambda (page start end)
          (pg-are::are-nfa-match-ascii-p regular page start end #'check-for-interrupts)))))
  (let ((reference (pg-are::are-compile-ascii-repeat-reference pattern fold)))
    (when reference
      (lambda (page start end)
        (pg-are::are-ascii-repeat-reference-payload-p reference page start end #'check-for-interrupts)))))

(defun ascii-regex-cache-key-equal-p (key bytes start end)
  (declare (type (simple-array (unsigned-byte 8) (*)) key bytes)
           (type fixnum start end) (optimize (speed 3)))
  (and (= (length key) (- end start))
       (loop for index of-type fixnum below (length key)
             for position of-type fixnum from start
             always (= (aref key index) (aref bytes position)))))

(defun make-ascii-regex-pair-test (fold negated)
  "Reuse compiled matchers across inline patterns without retaining heap pages."
  (let ((entries (make-array +sql-regex-cache-size+ :initial-element nil))
        (next 0))
    (lambda (page start end pattern-start pattern-end)
      (when (<= (- pattern-end pattern-start) pg-are::+are-pattern-length-limit+)
        (let ((entry (loop for candidate across entries
                           while candidate
                           when (ascii-regex-cache-key-equal-p (car candidate) page pattern-start pattern-end)
                             return candidate)))
          (unless entry
            (setf entry (cons (subseq page pattern-start pattern-end)
                              (compile-ascii-regex-predicate
                               (sb-ext:octets-to-string page :start pattern-start :end pattern-end
                                                             :external-format :ascii)
                               fold))
                  (svref entries next) entry
                  next (mod (1+ next) +sql-regex-cache-size+)))
          (when (cdr entry)
            (let ((matched (funcall (cdr entry) page start end)))
              (values (if negated (not matched) matched) t))))))))

(defun make-count-regex-column-scan (qual child relations)
  "Count matches whose subject and pattern are both read from the same heap row."
  (when (and (eq (first qual) :binop) (regex-operator-p (second qual))
             (eq (first child) :seq-scan) (not *query-plan-instrumentation-p*)
             (eq (first (third qual)) :col) (eq (first (fourth qual)) :col)
             (eq (expr-type (third qual)) :text) (eq (expr-type (fourth qual)) :text))
    (let* ((slot (1- (second (third qual))))
           (pattern-slot (1- (second (fourth qual))))
           (operator (second qual))
           (fold (char= (char operator (1- (length operator))) #\*))
           (negated (char= (char operator 0) #\!)))
      (make-select-scan-iterator
       child relations slot
       (lambda (row)
         (let ((subject (aref row slot))
               (pattern (aref row pattern-slot)))
           (unless (or (eq subject +null+) (eq pattern +null+))
             (let ((matched (sql-regex-match-p subject pattern fold)))
               (if negated (not matched) matched)))))
       t (make-ascii-regex-pair-test fold negated) nil nil nil pattern-slot))))

(defun index-range-enforces-integer-filter-p (qual child relations)
  "Recognize a filter fully enforced by the currently admitted index range.
Check after admission because a prepared index scan can fall back to a
sequential scan. Signed integer bounds preserve SQL ordering and exclude NULL.
Expression and partial indexes keep their heap filters. Return the admitted
path as a second value on success."
  (when (member (first child) '(:index-scan :index-only-scan))
    (let ((path (matching-physical-index-path child (physical-scan-relation child relations))))
      (when (and path (select-scan-path-range path)
                 (not (index-has-expressions-p (select-scan-path-index path)))
                 (null (physical-index-scan-parameter child))
                 (equal (fifth child) (select-scan-path-qual path)))
        (let ((bounds (where-conjuncts (select-scan-path-qual path))))
          (when (every (lambda (term)
                         (and (member term bounds :test #'equal)
                              (eq (first term) :binop)
                              (member (expr-type (third term)) '(:int2 :int4 :int8))
                              (member (expr-type (fourth term)) '(:int2 :int4 :int8))))
                       (where-conjuncts qual))
            (values t path)))))))

(defun restartable-ordered-index-scan (plan relations)
  "Return the exact physical node of a simple ordered integer range.
Recheck ordering on the admitted path, just as for ordered aggregates.
A point cursor, a runtime endpoint or any operation outside a direct
single-column projection, its enforced filter and plain LIMIT stays
on the existing lease path."
  (let* ((node (query-plan-physical plan))
         (prepared (query-plan-prepared plan))
         (order (getf prepared :order))
         (project (if (eq (first node) :limit)
                      (when (and (typep (second node) '(or null (integer 0)))
                                 (typep (fifth node) '(or null (integer 0)))
                                 (null (sixth node)))
                        (third node))
                      node))
         (filter (and (eq (first project) :project) (null (fourth project))
                      (third project)))
         (scan (and (eq (first filter) :filter) (third filter)))
         (path (and (eq (first scan) :index-scan) order (null (rest relations)) (portal-wire-column-slot node)
                    (notany (lambda (key) (getf prepared key)) '(:ctes :sublinks :set-functions :windows))
                    (nth-value 1 (index-range-enforces-integer-filter-p (second filter) scan relations)))))
    (when path
      (let* ((relation (first relations))
             (table (getf relation :table))
             (index (select-scan-path-index path))
             (range (select-scan-path-range path))
             (backward (select-index-range-backward-p range)))
        (when (and (null (getf relation :registered-toast-nodes))
                   (null (getf relation :row-source))
                   (null (select-index-range-runtime-terms range))
                   (select-index-range-ordered-p range)
                   (eq (eighth scan) (if backward :backward :forward))
                   (< (select-index-range-equality-count range) (length (pg-index-columns index)))
                   (every (lambda (type) (member type '(:int2 :int4 :int8))) (index-types index table)))
          (let* ((terms (where-conjuncts (select-scan-path-qual path)))
                 (comparisons (index-range-comparisons terms 0))
                 (proof (copy-path-for-index-order path)))
            (when (and (= (length terms) (length comparisons))
                       (notany #'sixth comparisons)
                       (some (lambda (term) (not (string= "=" (second term)))) comparisons)
                       (satisfy-index-order table proof order (getf prepared :targets) comparisons)
                       (eql backward (select-index-range-backward-p (select-scan-path-range proof))))
              scan)))))))

(defun exact-index-equality-layout (qual child relations)
  "Resolve the invariant part of a single-column equality proof.
The caller must check the actual value against the indexed width."
  (when (and (member (first child) '(:index-scan :index-only-scan)) (null (rest relations))
             (eq qual (fifth child)) (eq (first qual) :binop) (equal (second qual) "="))
    (let* ((relation (physical-scan-relation child relations))
           (path (matching-physical-index-path child relation))
           (index (and path (select-scan-path-index path))))
      (when (and index (btree-index-p index) (eq qual (select-scan-path-qual path))
                 (not (select-scan-path-range path))
                 (not (index-has-expressions-p index)) (not (pg-index-predicate index))
                 (null (rest (pg-index-columns index))))
        (multiple-value-bind (attnum operator value type parameter) (index-comparison-constant qual)
          (declare (ignore operator))
          (and attnum (eql attnum (first (pg-index-columns index)))
               (eq parameter (physical-index-scan-parameter child))
               (eq parameter (select-scan-path-parameter-expr path))
               (eq (sixth child) (select-scan-path-key path))
               (if parameter (eq (first parameter) :parameter) (sixth child))
               (values path parameter value type
                       (pg-column-type (aref (pg-class-columns (getf relation :table))
                                             (1- attnum))))))))))

(defun exact-index-equality-path (qual child relations)
  "Require a representable key before omitting the heap comparison."
  (multiple-value-bind (path parameter value type index-type)
      (exact-index-equality-layout qual child relations)
    (and path
         (index-key-value-fits-p
          (if parameter (query-parameter-slot (second parameter) *query-parameter-values*) value)
          type index-type)
         path)))

(defun read-terminal-index-tid (table layout slot block offnum)
  "Copy a single visible result before releasing the heap page and sending any output."
  (with-buf-read-page (page (pg-class-relfilenode table) block)
    (when page
      (with-live-page-item (page offnum offset length)
        (when (< length +size-of-heap-tuple-header+)
          (ereport "XX001" "invalid heap tuple bounds"))
        (when (heap-page-item-visible-p page offset *current-snapshot*)
          (let ((row (decode-visible-index-row
                      page offset (+ offset length) (page-u16 page (+ offset +heap-tuple-infomask-off+))
                      table (pg-class-columns table) *current-snapshot*
                      (index-rescan-layout-reader layout) :only-slot slot)))
            (vector (svref row slot))))))))

(defun read-terminal-index-versions (table layout slot cursor tid first-block first-offset)
  "TID already holds the second physical match. Keep the first visible
result private until the cursor ends. Two visible rows require streaming
before the probe has sent any DataRow."
  (let ((result (read-terminal-index-tid table layout slot first-block first-offset)))
    (loop
      (check-for-interrupts)
      (let ((row (read-terminal-index-tid table layout slot (car tid) (cdr tid))))
        (when row
          (when result (return nil))
          (setf result row)))
      (unless (btree-cursor-next-tid cursor tid)
        (return (values result t))))))

(defun terminal-index-status-cache (node)
  "Reuse terminal FullXID statuses only for a current session branch and
the same CLOG stream. The ordinary page cache lasts one page visit and
cannot cover repeated point probes. A fresh snapshot still checks XIP,
command IDs and the visibility horizon before consulting these statuses."
  (let ((cache *session-index-branches*)
        (stream *clog-stream*))
    (when (and stream (btree-branch-cache-current-p cache node))
      (let ((entry (btree-branch-cache-terminal-status cache)))
        (unless (eq stream (car entry))
          (setf entry (cons stream (make-clog-terminal-status-cache))
                (btree-branch-cache-terminal-status cache) entry))
        (cdr entry)))))

(defun probe-terminal-index-row (table index layout slot value)
  "Use the normal leased index cursor without building a portal iterator.
Check multiple versions only after the second physical match."
  (let* ((node (pg-index-relfilenode index))
         (lease (borrow-select-index-lease node))
         (key (and lease (funcall (index-rescan-layout-key-reader layout) value))))
    (when key
      (let ((cursor (open-select-index-cursor-unlocked node key lease))
            (tid (cons nil nil)))
        (declare (dynamic-extent tid))
        (unless (btree-cursor-next-tid cursor tid)
          (return-from probe-terminal-index-row (values nil t)))
        (let ((block (car tid))
              (offnum (cdr tid))
              (*clog-terminal-status-cache*
                (or *clog-terminal-status-cache* (terminal-index-status-cache node))))
          (if (btree-cursor-next-tid cursor tid)
              (read-terminal-index-versions table layout slot cursor tid block offnum)
              (values (read-terminal-index-tid table layout slot block offnum) t)))))))

(defun bind-terminal-index-rescan (plan relations)
  "Bind invariant key and projection metadata for a prepared point lookup.
As in ExecReScanIndexScan, fetch the current parameter for every probe.
Require the same admitted path and column layout before using the reader."
  (let* ((root (query-plan-physical plan))
         (slot (terminal-wire-column-slot root))
         (filter (and (eq (first root) :project) (null (cdddr root))
                      (every (lambda (target) (eq (first (getf target :expr)) :col))
                             (second root))
                      (third root)))
         (scan (and (eq (first filter) :filter) (third filter))))
    (multiple-value-bind (path parameter value type index-type)
        (when (eq (first scan) :index-scan)
          (exact-index-equality-layout (second filter) scan relations))
      (declare (ignore value))
      (when (and path parameter)
        (let* ((relation (first relations))
               (table (getf relation :table))
               (columns (pg-class-columns table))
               (index (select-scan-path-index path))
               (singleton (and slot (pg-index-unique-p index)
                               (not (pg-column-dropped-p (aref columns slot)))))
               (number (second parameter))
               (types (list index-type)))
          (when (or (getf relation :join-order-base) (getf relation :row-source))
            (return-from bind-terminal-index-rescan nil))
          (let ((layout (make-index-rescan-layout
                         :key-reader (lambda (key) (encode-select-parameter-key key type types))
                         :reader (make-canonical-heap-row-reader columns nil)
                         :presence (vector (ensure-select-source-identity relation))
                         :placement (bind-slot-projection (second root) :retain-input-p (null slot)))))
            (lambda (registered current-slot &optional probe-p)
              (when (and *iterator-index-scan-domain-p* (eql current-slot slot)
                         (not *query-plan-instrumentation-p*) (not *datum-origin-capture*)
                         (not *query-sort-project*)
                         (not (wire-text-slots-for-scan scan))
                         (null (rest registered))
                         (eq (getf (first registered) :table) table)
                         (eq (pg-class-columns table) columns)
                         (eq (getf (first registered) :path) path))
                ;; Read the current portal's key for both direct and streaming probes.
                (let ((key (query-parameter-slot number *query-parameter-values*)))
                  (when (index-key-value-fits-p key type index-type)
                    (if probe-p
                        (when singleton (probe-terminal-index-row table index layout slot key))
                        (make-select-index-scan-iterator
                         table path *current-snapshot* (first registered) registered
                         key nil *select-toast-demand* nil :row-destination (when slot (make-array (length columns)))
                                                           :only-slot slot :rescan layout))))))))))))

(defun index-scan-residual-filter (qual child relations)
  "Return the filter remaining after exact index equalities are enforced.
Only descend through AND. Preserve the original tree for other portals and
keep clauses that the admitted path or current bound value cannot enforce."
  (cond ((not (member (first child) '(:index-scan :index-only-scan))) qual)
        ((eq (first qual) :and)
         (let ((left (index-scan-residual-filter (second qual) child relations))
               (right (index-scan-residual-filter (third qual) child relations)))
           (cond ((null left) right)
                 ((null right) left)
                 ((and (eq left (second qual)) (eq right (third qual))) qual)
                 (t (list* :and left right (cdddr qual))))))
        ((exact-index-equality-path qual child relations) nil)
        (t qual)))

(defun bind-unary-integer-prefilter (term)
  "TERM compares a :FUNC with a non-NULL integer constant, in either order.
Reject only definite mismatches of the native call and the constant.
The page reader calls the resolved evaluator on visible rows. Survivors
still run the original expression, so the call must be immutable. Even a
strict function could return NULL and require the right side of AND."
  (let* ((reversed-p (eq (first (third term)) :const))
         (call (if reversed-p (fourth term) (third term)))
         (constant (second (if reversed-p (third term) (fourth term))))
         (operator (signed-integer-filter-operator (second term) reversed-p)))
    (multiple-value-bind (evaluate slot) (native-unary-integer-column call)
      (when (and operator evaluate)
        (values slot
                (lambda (value)
                  (let ((result (funcall evaluate value)))
                    (or (eq result +null+) (funcall operator result constant)))))))))

(defun bind-leading-integer-comparison (qual)
  "Bind the leftmost comparison for rejecting heap tuples before decoding.
Only false short-circuits SQL AND. A NULL constant must still allow the
right operand to run, including any errors. The page reader declines
tuples with NULL attributes."
  (let ((term (loop for expression = qual then (second expression)
                    while (eq (first expression) :and)
                    finally (return expression))))
    (when (eq (first term) :binop)
      (let ((left (third term)) (right (fourth term)))
        (when (and (member (expr-type left) '(:int2 :int4 :int8))
                   (member (expr-type right) '(:int2 :int4 :int8))
                   (or (and (eq (first left) :const) (integerp (second left)))
                       (and (eq (first right) :const) (integerp (second right)))))
          (when (or (eq (first left) :func) (eq (first right) :func))
            (return-from bind-leading-integer-comparison (bind-unary-integer-prefilter term)))
          (multiple-value-bind (test slot accept) (make-scalar-column-comparison-filter term)
            (when test
              (values slot accept
                      (when (eq (first qual) :and)
                        (let ((rest (reduce (lambda (a b) (list :and a b :type :bool))
                                            (cdr (where-conjuncts qual)))))
                          (lambda (row)
                            (if (eq +null+ (aref row slot))
                                (true-p (eval-expr qual row))
                                (and (funcall test row) (true-p (eval-expr rest row)))))))))))))))

(defun make-integer-column-page-predicate (columns slot accept &optional adaptive-rejector-p further-checks)
  "Bind the canonical layout check to the caller's page protocol.
Direct consumers get ACCEPT's result, which may be the projected integer. A prefilter can only reject mismatches,
and pauses when most rows would still need full decoding. Check later
fixed fields only if the leading comparison passes."
  (let ((offset (and accept (< -1 slot (length columns)) (fixed-integer-column-offset columns slot)))
        (width (length columns)))
    (when offset
      (let* ((column (aref columns slot))
             (reader (fixed-heap-column-reader column))
             (size (column-fixed-size column)))
        (declare (type fixnum offset size))
        (flet ((test (page start limit infomask)
                 (declare (type (simple-array (unsigned-byte 8) (*)) page)
                          (type fixnum start limit infomask)
                          (inline page-u16 maxalign)
                          (optimize (speed 3)))
                 (when (canonical-inline-heap-row-p page start limit infomask width)
                   (let ((match (funcall accept (read-inline-heap-fixed page (the fixnum (+ start offset)) limit reader size))))
                     (values (if adaptive-rejector-p
                                 (or (not match)
                                     (and further-checks
                                          (nth-value 1 (funcall further-checks page start limit infomask))))
                                 match)
                             t)))))
          (declare (inline test))
          (if adaptive-rejector-p (make-adaptive-page-rejector #'test) #'test))))))

(defun integer-page-checks (columns bindings &optional projected-slot)
  "Group adjacent tests on a fixed-prefix column behind one read.
Return the checks, whether every binding is covered and the reader
whose value can also supply a scalar projection."
  (let ((checks nil) (complete t) (project nil))
    (loop for slot = (caar bindings) while slot
          do (let ((reader (make-inline-integer-reader columns nil slot))
                   (tests (loop while (eql slot (caar bindings)) collect (cdr (pop bindings)))))
               (when (eql projected-slot slot) (setf project reader))
               (if reader (push (cons reader tests) checks) (setf complete nil))))
    (values (nreverse checks) complete project)))

(defun make-integer-conjunction-rejector (columns bindings)
  "Use the leading comparison directly and group adjacent later bounds.
The full row test still checks every term, including slots past a
variable-width field."
  (let* ((first (pop bindings))
         (checks (integer-page-checks columns bindings)))
    ;; A selective leading term can mask useless extra reads. Pause
    ;; those independently when most of its survivors pass them.
    (make-integer-column-page-predicate
     columns (car first) (cdr first) t
     (when checks
       (make-adaptive-page-rejector
        (lambda (page start limit infomask)
          (declare (ignore infomask))
          (values (loop for (read-value . tests) in checks
                        for value = (funcall read-value page start limit)
                          thereis (loop for test in tests thereis (not (funcall test value))))
                  t)))))))

(defun make-prefiltered-scan (node relations qual slot comparison &optional bindings reuse-row-p)
  "Reject mismatches before projection or TOAST materialization.
The ordinary filter checks survivors and tuples with a noncanonical layout."
  (when (and (or (eq (first node) :seq-scan)
                 (and bindings (eq (first node) :index-scan)))
             (not *query-plan-instrumentation-p*)
             (not *datum-origin-capture*) (not *select-toast-slice-plan*))
    (multiple-value-bind (index accept row-test)
        (cond (bindings nil)
              ((text-span-comparison-p comparison) (values slot nil))
              (t (bind-leading-integer-comparison qual)))
      (when (or bindings index)
        (let* ((relation (physical-scan-relation node relations))
               (columns (pg-class-columns (getf relation :table)))
               (rejector
                 (when (and (not (getf relation :row-source))
                            (not (getf relation :join-order-base))
                            (notany #'pg-column-dropped-p columns))
                   (cond (bindings (make-integer-conjunction-rejector columns bindings))
                         (accept (make-integer-column-page-predicate columns index accept t))
                         (t (let ((predicate (make-column-page-predicate columns index nil comparison)))
                              (when predicate
                                (lambda (page start limit infomask)
                                  (multiple-value-bind (match handled) (funcall predicate page start limit infomask)
                                    (values nil (and handled (not match))))))))))))
          (when rejector
            (if (eq (first node) :index-scan)
                (make-physical-index-iterator node relations relation :rejector rejector
                                                                      :scratch (when reuse-row-p (list (make-array (length columns)))))
                (values (make-sequential-select-scan-iterator node relations relation :rejector rejector
                                                                                      :reuse-row-p reuse-row-p)
                        row-test))))))))

(defun bind-integer-scan-conjunction (qual &optional page-tests-p)
  "Prepare a WHERE test for a conjunction of simple integer comparisons.
A NULL can reject the row immediately only when later terms cannot
raise errors or have side effects. Leave mixed expressions to EVAL-EXPR.
Return column/literal tests for early rejection and a third value indicating
whether those bindings cover the whole conjunction."
  (flet ((integer-operand-p (operand)
           (and (or (member (first operand) '(:col :const)) (bound-scan-parameter-p operand))
                (signed-scan-datum-type-p (expr-type operand)))))
    (let ((tests nil) (bindings nil) (complete page-tests-p))
      (dolist (term (where-conjuncts qual))
        (multiple-value-bind (test slot accept)
            (when (and (eq (first term) :binop)
                       (integer-operand-p (third term))
                       (integer-operand-p (fourth term)))
              (make-scalar-column-comparison-filter term))
          (unless test (return-from bind-integer-scan-conjunction nil))
          (push test tests)
          (if (and page-tests-p accept) (push (cons slot accept) bindings) (setf complete nil))))
      (setf tests (nreverse tests))
      (values (lambda (row) (loop for test in tests always (funcall test row)))
              (nreverse bindings) complete))))

(defun make-jsonb-column-filter (qual value heap-p)
  "Match inline spans when possible. Keep the tree predicate for
unsupported patterns, older rows, NULLs and compressed or external data."
  (let ((slot (1- (second (third qual))))
        (operator (second qual)))
    (flet ((accept (left)
             (and (not (eq left +null+)) (sql-jsonb-predicate operator left value))))
      (values (lambda (row) (accept (aref row slot))) slot #'accept
              (when heap-p (make-jsonb-span-test operator value))))))

(defun make-like-infix-span-test (literal fold-p)
  "On validated UTF-8 a literal cannot begin in a continuation byte.
ILIKE under C folds only ASCII, leaving multibyte sequences unchanged."
  (let ((key (string->bytes literal)))
    (declare (type (simple-array (unsigned-byte 8) (*)) key))
    (make-text-span-comparison
     (lambda (page start limit)
       (declare (type (simple-array (unsigned-byte 8) (*)) page) (type fixnum start limit)
                (optimize (speed 3)))
       (when (%utf8-span-valid-p page start limit)
         (values
          (not (null (if fold-p
                         (search key page :start2 start :end2 limit
                                          :test (lambda (a b) (= a (ascii-lower-code b))))
                         (search key page :start2 start :end2 limit))))
          t))))))

(defun make-trigram-column-filter (slot pattern operator similarity-p heap-p)
  "Reuse the constant key within this scan. Read the threshold on each
exact recheck since a volatile expression or a later Execute can change it."
  (let* ((fold-p (string= operator "~~*"))
         (key (if similarity-p (trigram-set pattern) (like-infix-literal pattern fold-p))))
    (flet ((accept (value)
             (unless (eq value +null+)
               (if similarity-p
                   (sql-similarity-op value pattern key)
                   (sql-like-operator operator value pattern key)))))
      (values (lambda (row) (accept (aref row slot))) slot #'accept
              (when (and heap-p key (not similarity-p))
                (make-like-infix-span-test key fold-p))))))

(defun bind-scan-column-filter (qual heap-p)
  "Share the operator dispatch for row scans and reductions."
  (let ((jsonb (jsonb-column-literal qual)))
    (multiple-value-bind (column expression similarity-p) (trigram-qual-operands qual)
      (cond (jsonb (make-jsonb-column-filter qual jsonb heap-p))
            ((and column (eq (first expression) :const) (stringp (second expression)))
             (make-trigram-column-filter (1- (second column)) (second expression)
                                         (second qual) similarity-p heap-p))
            ((and (eq (first qual) :binop) (member (second qual) '("@>" "<@" "&&") :test #'equal))
             (make-array-column-filter qual heap-p))
            (t (make-scalar-column-comparison-filter qual heap-p))))))

(defun bind-implied-hash-equality (qual)
  "A NULL first key stops HASH-JOIN-ROW-HASH before the second operand.
The ordinary comparison evaluates both sides, including checked arithmetic."
  (let ((test (bind-integer-row-comparison qual))
        (first (third qual)))
    (if (eq (first first) :col)
        (let ((slot (1- (second first))))
          (lambda (row) (and (not (eq (aref row slot) +null+)) (funcall test row))))
        test)))

(defun make-physical-filter-iterator (node relations &optional count-only-p probe
                                                       (make-input #'make-physical-plan-iterator) only-slot reuse-row-p)
  (let* ((qual (second node))
         (child (third node))
         (residual (index-scan-residual-filter qual child relations))
         (metadata (and *query-plan-instrumentation-p* *cte-active-plan*
                        (gethash node (query-plan-metadata *cte-active-plan*)))))
    ;; Pass the full predicate to each leaf so it can select the same
    ;; page reader as a direct query. EXPLAIN keeps its original nodes.
    (when (and (eq (first child) :append) (fourth child)
               (not *query-plan-instrumentation-p*) (not probe) (not only-slot)
               (eq make-input #'make-physical-plan-iterator)
               ;; A parent qualification cannot run against leaf slot numbers.
               (notany (lambda (arm) (getf (physical-scan-relation (second arm) relations) :partition-slots))
                       (second child)))
      (return-from make-physical-filter-iterator
        (make-append-sql-iterator
         (second child) relations nil (fourth child)
         (lambda (leaf registered)
           (let ((filter (list :filter qual leaf)))
             (if count-only-p
                 (make-count-input-iterator filter registered)
                 (make-physical-filter-iterator filter registered)))))))
    (when count-only-p
      (let ((scan (make-count-regex-column-scan qual child relations)))
        (when scan (return-from make-physical-filter-iterator scan))))
    (when (or (null residual) (index-range-enforces-integer-filter-p qual child relations))
      (return-from make-physical-filter-iterator
        ;; A surviving filter must see the full row.
        (if only-slot (funcall make-input child relations only-slot)
            (funcall make-input child relations))))
    (multiple-value-bind (fast-filter slot accept-value span-compare bindings)
        (let ((heap-p (and (not *query-plan-instrumentation-p*) (eq (first child) :seq-scan)))
              (operator (and (eq (first qual) :binop) (second qual))))
          (cond ((implied-equality-filter-p node) (bind-implied-hash-equality qual))
                ((eq (first qual) :and)
                 (multiple-value-bind (test checks) (bind-integer-scan-conjunction
                                                     residual (and (not *query-plan-instrumentation-p*)
                                                                   (member (first child) '(:seq-scan :index-scan))))
                   (values test nil nil nil checks)))
                ((and operator (regex-operator-p operator)) (make-regex-column-filter qual heap-p))
                (t (bind-scan-column-filter qual heap-p))))
      (or (and accept-value (not *query-plan-instrumentation-p*)
               (eq (first child) :seq-scan)
               (let ((relation (physical-scan-relation child relations)))
                 (make-sequential-select-scan-iterator
                  child relations relation :filter-slot slot :accept-value accept-value
                  :count-only-p count-only-p :span-compare span-compare
                  :key-slot (and probe (count-join-probe-slot probe))
                  :page-count (when (and probe fast-filter (eq (first qual) :binop)
                                         (member (second qual) '("=" "<>" "<" "<=" ">" ">=") :test #'equal))
                                (make-join-page-counter relation probe fast-filter slot accept-value span-compare)))))
          (multiple-value-bind (scan row-test)
              (make-prefiltered-scan child relations qual slot span-compare bindings reuse-row-p)
            (when (and scan row-test (not fast-filter)) (setf fast-filter row-test))
            (make-mapping-sql-iterator
             (or scan (funcall make-input child relations))
             (lambda (row)
               (let ((accepted-p (if fast-filter (funcall fast-filter row)
                                     (true-p (eval-expr residual row)))))
                 (when (and metadata (not accepted-p))
                   (incf (plan-node-metadata-filtered-row-count metadata)))
                 (values row accepted-p *query-row-origins*)))
             :preserve-toast-context t))))))

(defun make-count-input-iterator (node relations)
  "Request match markers from heap scans, eligible filters, identity views and joins."
  (when (eq (first node) :hash-join)
    (return-from make-count-input-iterator
      (instrument-physical-plan-iterator
       node (make-physical-hash-join-iterator node relations :count-only-p t))))
  (if *query-plan-instrumentation-p*
      (make-physical-plan-iterator node relations)
      (case (first node)
        (:append (if (fourth node)
                     (make-append-sql-iterator (second node) relations nil (fourth node)
                                               #'make-count-input-iterator)
                     (make-physical-plan-iterator node relations)))
        (:seq-scan (make-select-scan-iterator node relations nil nil t))
        (:filter (or (make-scalar-heap-reduction node relations)
                     (make-physical-filter-iterator node relations t)))
        (:subquery-scan (make-subquery-scan-iterator node relations t))
        (:nested-loop-join (make-physical-join-iterator node relations t))
        (otherwise (make-physical-plan-iterator node relations)))))

(defun projected-top-n-scratch (project relations order)
  "Provide exchangeable slots for a terminal scan projection.
Identity scans can lend the source vector itself. A subset or reordered
projection needs its own vector, and every sort key must use that vector."
  (when (and (eq (first project) :project) (not (fourth project))
             (projected-sort-keys-p order)
             (every (lambda (target) (eq (first (getf target :expr)) :col)) (second project)))
    (let* ((scan (plan-input-below-filters (third project)))
           (relation (and (member (first scan) '(:seq-scan :index-scan))
                          (physical-scan-relation scan relations))))
      (when (and relation (not (getf relation :join-order-base)) (not (getf relation :virtual-p)))
        (let* ((targets (second project))
               (columns (pg-class-columns (getf relation :table)))
               (bound (and order (null (cdr order))
                           (top-n-item-size-bound
                            (map 'vector (lambda (target)
                                           (aref columns (1- (second (getf target :expr)))))
                                 targets)
                            (1- (second (caar order)))))))
          (cons (make-array (length targets))
                (when bound (make-top-n-key-cutoff :item-size-bound bound))))))))

(defun make-top-n-input-iterator (project relations order projected-only-p)
  "Return an input iterator, mutable collector state and an optional source.
When the third value is present it replaces the iterator, which is NIL.
The state's CAR holds a reusable row and its CDR holds an optional key cutoff.
The sorter takes ownership of retained vectors before the scanner can overwrite them."
  (let* ((reuse-p (not (or *datum-origin-capture* *query-plan-instrumentation-p* *query-sort-project*)))
         (input (and reuse-p (identity-projection-input project relations)))
         (scratch (and reuse-p projected-only-p (not input)
                       (projected-top-n-scratch project relations order))))
    (when scratch
      (multiple-value-bind (source iterator) (make-scalar-sort-source project relations scratch)
        (when (or source iterator)
          (return-from make-top-n-input-iterator (values iterator scratch source))))
      (let ((project-row (bind-slot-projection (second project) :scratch scratch)))
        (return-from make-top-n-input-iterator
          (values (make-mapping-sql-iterator
                   (make-borrowing-scan-input (third project) relations)
                   (lambda (row) (values (funcall project-row row nil) t nil)))
                  scratch))))
    (if input
        (let* ((key (and (null (cdr order)) (caar order)))
               (cutoff (when (and (member (first key) '(:col :sort-output))
                                  (member (expr-type key) '(:text :varchar :uuid :int2 :int4 :int8)))
                         (make-top-n-key-cutoff :slot (1- (second key))
                                                :descending-p (order-descending-p (cdar order)))))
               (scratch (cons (make-array (length (second project))) cutoff)))
          (values (make-reusable-identity-scan-iterator input relations scratch) scratch))
        (make-physical-plan-iterator project relations))))

(defun aggregate-descriptors-for-admitted-input (descriptors groups child relations)
  "Use the direct transition only when the admitted scan proves aggregate order."
  (let* ((filter-conjuncts nil)
         (scan (loop for node = child then (third node)
                     while (eq (first node) :filter)
                     do (setf filter-conjuncts
                              (append (where-conjuncts (second node)) filter-conjuncts))
                     finally (return node)))
         (order (and (null groups) (shared-aggregate-index-order descriptors))))
    (if (and order (eq (first scan) :index-scan))
        (let* ((relation (physical-scan-relation scan relations))
               (table (getf relation :table))
               (path (getf relation :path))
               (range (and path (select-scan-path-range path))))
          (if (and range (select-index-range-ordered-p range)
                   (eq (eighth scan) (if (select-index-range-backward-p range) :backward :forward)))
              (let ((proof (copy-path-for-index-order path)))
                (if (and (satisfy-index-order
                          table proof order nil
                          (index-range-comparisons
                           (append (where-conjuncts (select-scan-path-qual path)) filter-conjuncts) 0))
                         (eql (select-index-range-backward-p (select-scan-path-range proof))
                              (select-index-range-backward-p range)))
                    (mapcar (lambda (descriptor)
                              (let ((copy (copy-list descriptor)))
                                (remf copy :aggregate-sort)
                                copy))
                            descriptors)
                    descriptors))
              descriptors))
        descriptors)))

(defun make-physical-with-ties-iterator (node relations)
  "Read the explicit order keys from the Sort, through Unique where present."
  (let* ((input (third node))
         (keys (make-array (if (member (first input) '(:distinct-on :hash-distinct-on))
                               (fourth input)
                               (length (second input))))))
    (make-with-ties-limit-iterator
     (second node) (fifth node)
     (lambda ()
       (make-physical-plan-iterator
        input relations
        (lambda (item order)
          (loop for entry in order for position below (length keys)
                do (setf (aref keys position) (query-sort-item-key item entry position))))))
     (lambda () keys))))

(defun shared-aggregate-column (descriptors &optional (types '(:int2 :int4 :int8)))
  "Identify a single shared input column for plain transitions over TYPES."
  (let ((column nil))
    (dolist (descriptor descriptors column)
      (unless (plain-scalar-aggregate-p descriptor) (return nil))
      (unless (eq (getf descriptor :kind) :count)
        (let ((input (getf descriptor :input)))
          (unless (and (eq (first input) :col)
                       (member (expr-type input) types)
                       (or (not column) (eql (second input) (second column))))
            (return nil))
          (setf column input))))))

(defun make-column-page-predicate (columns slot accept span)
  "Return a page predicate with a handled flag for a canonical tuple."
  (when (and slot (< -1 slot (length columns)))
    (let ((type (pg-column-type (aref columns slot))))
      (cond ((inline-filter-type-p type)
             (when span (make-inline-varlena-page-predicate columns slot span)))
            ((eq type :uuid)
             (let ((layout (and span (make-fixed-heap-row-layout columns))))
               (when layout (make-fixed-uuid-page-predicate layout slot span))))
            ((signed-scan-datum-type-p type)
             (or (make-integer-column-page-predicate columns slot accept)
                 (let ((reader (and accept (make-inline-value-reader columns slot))))
                   (when reader
                     (lambda (page start limit infomask)
                       (multiple-value-bind (value handled) (funcall reader page start limit infomask)
                         (values (and handled (funcall accept value)) handled)))))))))))

(defun make-scalar-page-reader (table slot snapshot &optional test filter-slot accept span)
  "Return a canonical reader and a fallback for rows requiring deformation.
The reader returns a value and a handled flag. A handled NIL rejects
the tuple, +NULL+ denotes SQL NULL and T denotes a COUNT(*) match."
  (let* ((columns (pg-class-columns table))
         (width (length columns))
         (scratch nil))
    (let* ((predicate (make-column-page-predicate columns filter-slot accept span))
           (varlena-slot (when (and predicate (inline-filter-type-p (pg-column-type (aref columns filter-slot))))
                           filter-slot))
           (read-key (when slot (make-inline-integer-reader columns varlena-slot slot)))
           (project (when (and slot (not test) (not read-key)) (make-inline-value-reader columns slot)))
           (toast-slot (or varlena-slot (when (and project (heap-varlena-type-p (pg-column-type (aref columns slot)))) slot)))
           (materialize (when toast-slot
                          (make-select-slot-materializer table snapshot toast-slot nil)))
           (last (max (or filter-slot 0) (or slot 0))))
      (when (and (or (not test) predicate) (or (not slot) read-key project))
        (values
         (or project (if slot
                         (lambda (page start limit infomask)
                           (if predicate
                               (multiple-value-bind (accepted handled) (funcall predicate page start limit infomask)
                                 (values (and handled accepted (funcall read-key page start limit)) handled))
                               (when (canonical-inline-heap-row-p page start limit infomask width)
                                 (values (funcall read-key page start limit) t))))
                         predicate))
         (lambda (page start limit)
           (let ((row (deform-heap-tuple page columns :start start :limit limit
                                                      :metadata :none :destination (or scratch (setf scratch (make-array width)))
                                                      :demand (or filter-slot slot) :decode-through last)))
             (when (and materialize (heap-external-varlena-p (aref row toast-slot)))
               (funcall materialize row))
             (and (or (not test) (funcall test row)) (or (not slot) (aref row slot))))))))))

(defun make-aggregate-value-reader (table slot qual snapshot)
  "Decline unsupported filters before opening the scalar scan."
  (when (and (null slot) (eq (first qual) :or))
    (return-from make-aggregate-value-reader (make-integer-union-reader table qual)))
  (when (eq (first qual) :and)
    (return-from make-aggregate-value-reader (make-integer-scalar-reader table slot qual)))
  (if qual
      (multiple-value-bind (test filter-slot accept span) (bind-scan-column-filter qual t)
        (when test (make-scalar-page-reader table slot snapshot test filter-slot accept span)))
      (make-scalar-page-reader table slot snapshot)))

(declaim (inline read-visible-scalar-value))

(defun read-visible-scalar-value (reader fallback page start limit infomask)
  "Use FALLBACK only for unhandled layouts. NIL rejects a row and +NULL+ retains it."
  (multiple-value-bind (value handled) (funcall reader page start limit infomask)
    (if handled value (funcall fallback page start limit))))

(defmacro do-visible-scalar-values ((value page snapshot my-xid cache read-value fallback) &body body)
  "Apply BODY to each accepted scalar on one page, preserving visibility
and fallback decoding without a per-row callback for the consumer."
  (assert (every #'symbolp (list value page snapshot my-xid cache read-value fallback)))
  (let ((state (gensym)) (offnum (gensym)) (offset (gensym)) (length (gensym))
                         (visible (gensym)) (infomask (gensym)))
    `(let ((,state (make-heap-page-visibility ,cache)))
       (declare (dynamic-extent ,state))
       (do-live-page-items (,page ,offnum ,offset ,length t)
         (multiple-value-bind (,visible ,infomask)
             (heap-page-item-visibility ,page ,offset ,snapshot ,my-xid ,state)
           (when ,visible
             (let ((,value (read-visible-scalar-value ,read-value ,fallback ,page ,offset
                                                      (+ ,offset ,length) ,infomask)))
               (when ,value ,@body))))))))

(defun map-filtered-hash-keys (node relations slot emit)
  "Consume borrowed rows before the next filter pull, counting even NULL keys."
  (declare (dynamic-extent emit))
  (let ((input (make-implied-equality-input node (hash-input-relations relations)))
        (rows 0))
    (unwind-protect
         (progn
           (map-sql-iterator input (lambda (row)
                                     (funcall emit (aref row slot))
                                     (incf rows)))
           rows)
      (close-sql-iterator input))))

(defun projected-integer-hash-reader (node relations slot wide-p)
  "Return a batch reader and the physical table bounding its input.
An implied equality needs its source columns until the filter runs. Let
the ordinary filter read them and instrument its child. The hash counter
observes the filter itself. Open either input only when the counter asks
for it, so an empty build still suppresses probe-side arithmetic."
  (let* ((filtered (implied-equality-filter-p node))
         (scan (if filtered (third node) node)))
    (when (and (eq (first scan) :seq-scan) (integerp slot))
      (let* ((relation (physical-scan-relation scan relations))
             (table (getf relation :table))
             (columns (pg-class-columns table))
             (snapshot *current-snapshot*))
        (when (and (not (getf relation :row-source)) (not (getf relation :virtual-p))
                   (notany #'pg-column-dropped-p columns)
                   (scan-integer-column-p columns slot)
                   (or wide-p (not (eq (pg-column-type (aref columns slot)) :int8))))
          (multiple-value-bind (reader fallback) (unless filtered (make-scalar-page-reader table slot snapshot))
            (when (or reader filtered)
              (values
               (lambda (batch consume)
                 (declare (type (simple-array (signed-byte 32) (*)) batch))
                 (let ((used 0))
                   (declare (type fixnum used))
                   (labels ((emit (key)
                              (unless (eq key +null+)
                                (if wide-p
                                    (setf (aref batch used) (signed-hash-low-word key)
                                          (aref batch (1+ used)) (ash key -32))
                                    (setf (aref batch used) key))
                                (when (= (incf used (if wide-p 2 1)) (length batch))
                                  (funcall consume batch used)
                                  (setf used 0))))
                            (scan-page (page my-xid cache)
                              (let ((rows 0))
                                (declare (type fixnum rows))
                                (do-visible-scalar-values (key page snapshot my-xid cache reader fallback)
                                  (incf rows)
                                  (emit key))
                                rows)))
                     (declare (dynamic-extent #'scan-page) (inline emit))
                     (prog1 (if filtered
                                (map-filtered-hash-keys node relations slot #'emit)
                                (map-heap-scan-pages table #'scan-page))
                       (when (plusp used) (funcall consume batch used))))))
               table))))))))

(defun make-projected-integer-hash-count (node relations)
  "Use the resident frequency table for a single integer equality.
Bound all physical build tuples, even when a missing column has a
non-NULL default. Keep planned spills on the ordinary path."
  (let* ((join (second node))
         (keys (getf join :hash-keys))
         (types (third keys)))
    (when (and (= (length types) 1) (member (aref types 0) '(:int2 :int4 :int8))
               (null (getf join :hash-residual t)) (not (getf join :hash-spill-pages))
               (not *select-toast-slice-plan*))
      (let ((build (fourth node)) (probe (third node))
                                  (build-slot (aref (second keys) 0)) (probe-slot (aref (first keys) 0))
                                  (wide-p (eq (aref types 0) :int8)))
        (when (getf join :build-left-p)
          (rotatef build probe)
          (rotatef build-slot probe-slot))
        (multiple-value-bind (build-reader table)
            (projected-integer-hash-reader build relations build-slot wide-p)
          (when build-reader
            (let* ((blocks (buf-nblocks (pg-class-relfilenode table)))
                   (slots (projected-hash-slot-count blocks))
                   (probe-reader (when slots
                                   (projected-integer-hash-reader probe relations probe-slot wide-p))))
              (when probe-reader
                (make-counted-hash-result
                 node build probe build-reader probe-reader *current-snapshot*
                 (lambda (build probe snapshot &rest options)
                   (apply (if wide-p #'count-resident-int8-join #'count-resident-int4-join)
                          build probe snapshot :slots slots options)))))))))))

(defun bind-integer-scalar-page-reader (columns slot bindings)
  "Read the projected field once when all remaining tests use it.
For multiple fields, share a later check's reader with the projection."
  (when (loop for (index) in bindings always (eql index slot))
    (return-from bind-integer-scalar-page-reader
      (make-column-page-predicate
       columns slot (lambda (value)
                      (and (loop for (nil . accept) in bindings always (funcall accept value)) value)) nil)))
  (let* ((first (first bindings))
         (leading (make-integer-column-page-predicate columns (car first) (cdr first))))
    (multiple-value-bind (checks complete shared) (integer-page-checks columns (rest bindings) slot)
      (let ((project (or shared (make-inline-integer-reader columns nil slot))))
        (when (and leading complete project)
          (lambda (page start limit infomask)
            (multiple-value-bind (accepted handled) (funcall leading page start limit infomask)
              (if accepted
                  (loop with result = nil
                        for (reader . tests) in checks
                        for value = (funcall reader page start limit)
                        unless (loop for accept in tests always (funcall accept value))
                          return (values nil t)
                        when (eq reader shared) do (setf result value)
                          finally (return (values (or result (funcall project page start limit)) t)))
                  (values nil handled)))))))))

(defun make-integer-scalar-reader (table slot qual)
  "Read the selected integer directly after proving every WHERE term.
Unlike an early rejector, this reader must decline the entire plan if
any conjunct needs ordinary row evaluation. Noncanonical tuples still
use the same bound tests on a deformed row."
  (multiple-value-bind (test bindings covered) (bind-integer-scan-conjunction qual t)
    (when (and bindings covered)
      ;; COUNT(*) needs a match marker. The first accepted operand
      ;; already supplies one, including when its value is zero.
      (let* ((slot (or slot (caar bindings)))
             (columns (pg-class-columns table))
             (reader (bind-integer-scalar-page-reader columns slot bindings))
             (last (reduce #'max bindings :key #'car :initial-value slot))
             (scratch nil))
        (when reader
          (values reader
                  (lambda (page start limit)
                    (let ((row (deform-heap-tuple page columns :start start :limit limit
                                                               :metadata :none :decode-through last
                                                               :destination (or scratch (setf scratch (make-array (length columns)))))))
                      (and (funcall test row) (aref row slot))))))))))

(defun make-integer-union-reader (table qual)
  "Combine two fully checked integer conditions for WHERE. NULL and
false both reject one arm, so this is valid for a match marker only.
Decline the fast path if either operand might raise an error or has
side effects. Deform noncanonical rows in the existing scalar readers."
  (labels ((arm (term)
             (if (eq (first term) :or)
                 (make-integer-union-reader table term)
                 (make-integer-scalar-reader table nil term))))
    (multiple-value-bind (left left-fallback) (arm (second qual))
      (when left
        (multiple-value-bind (right right-fallback) (arm (third qual))
          (when right
            (values
             (lambda (page start limit infomask)
               (multiple-value-bind (value handled) (funcall left page start limit infomask)
                 (if (and handled (not value))
                     (funcall right page start limit infomask)
                     (values value handled))))
             (lambda (page start limit)
               (or (funcall left-fallback page start limit)
                   (funcall right-fallback page start limit))))))))))

(defun make-scalar-sort-source (project relations scratch)
  "Fuse a terminal integer projection with its filter. Both paths use
the same checked reader. Index scans keep ordinary TID and visibility handling."
  (let* ((input (third project))
         (filtered (eq (first input) :filter))
         (scan (if filtered (third input) input)))
    (when (and (= 1 (length (second project))) (member (first scan) '(:seq-scan :index-scan))
               (not *statement-statistics-store*) (not *select-toast-slice-plan*))
      (let* ((relation (physical-scan-relation scan relations))
             (table (getf relation :table))
             (columns (pg-class-columns table))
             (slot (1- (second (getf (first (second project)) :expr))))
             (snapshot *current-snapshot*)
             (residual (and filtered (index-scan-residual-filter (second input) scan relations))))
        (when (and (not (getf relation :row-source)) (notany #'pg-column-dropped-p columns)
                   (scan-integer-column-p columns slot))
          (multiple-value-bind (reader fallback)
              (if residual
                  (make-integer-scalar-reader table slot residual)
                  (make-scalar-page-reader table slot snapshot))
            (when reader
              (if (eq (first scan) :index-scan)
                  (values nil
                          (make-physical-index-iterator
                           scan relations relation
                           :project-visible
                           (lambda (page start limit infomask)
                             (let ((value (read-visible-scalar-value reader fallback page start limit infomask)))
                               (when value
                                 (setf (svref (car scratch) 0) value)
                                 (car scratch))))))
                  (lambda (consume)
                    (flet ((scan-page (page my-xid cache)
                             (do-visible-scalar-values (value page snapshot my-xid cache reader fallback)
                               ;; The collector exchanges SCRATCH on admission.
                               (setf (svref (car scratch) 0) value)
                               (funcall consume (car scratch)))
                             0))
                      (declare (dynamic-extent #'scan-page))
                      (map-heap-scan-pages table #'scan-page)))))))))))

(defun make-join-page-counter (relation probe test filter-slot accept span)
  "After the first replay, count a complete new page against the sealed
inner frequencies. Return NIL while the caller still needs individual rows."
  (let* ((table (getf relation :table))
         (columns (and table (pg-class-columns table)))
         (slot (count-join-probe-slot probe))
         (snapshot *current-snapshot*)
         (cache (list nil)))
    (when (and table (not *statement-statistics-store*) (not *select-toast-slice-plan*)
               (not (getf relation :row-source)) (not (getf relation :virtual-p))
               (not (getf relation :join-order-base)) (notany #'pg-column-dropped-p columns)
               (< -1 slot (length columns)))
      (multiple-value-bind (reader fallback) (make-scalar-page-reader table slot snapshot test filter-slot accept span)
        (when reader
          (lambda (page)
            (let ((counts (count-join-probe-counts probe))
                  (my-xid (and *backend* (backend-xid *backend*)))
                  (matches 0))
              (when counts
                (do-visible-scalar-values (key page snapshot my-xid cache reader fallback)
                  (incf matches (integer-join-frequency probe counts key)))
                matches))))))))

(defun reduce-scalar-heap (table snapshot read-value fallback descriptors &optional metadata slots column block-path)
  "Apply scalar transitions in physical tuple order. Timed scans
include page acquisition, skipped tuples and EOF, excluding each transition."
  (let ((states (when descriptors (make-aggregate-transition-states descriptors)))
        (kinds (map 'simple-vector (lambda (descriptor) (getf descriptor :kind)) descriptors))
        ;; Unlike a filter literal, both extrema operands come from the
        ;; same physical decoder. Bind its exact representation here.
        (compare (case (and column (expr-type column))
                   ((:float4 :float8) #'sql-float-compare)
                   (:numeric #'sql-numeric-compare)
                   ((:text :varchar) #'sql-string-compare)
                   (otherwise #'compare-3way)))
        (timed (and metadata (eq *query-plan-instrumentation-p* t)))
        (started nil)
        (first-p t))
    (labels ((visit (page my-xid cache measure-p)
               (let ((accepted 0))
                 (declare (type fixnum accepted))
                 (do-visible-scalar-values (value page snapshot my-xid cache read-value fallback)
                   (incf accepted)
                   (when measure-p
                     (incf (plan-node-metadata-actual-row-count metadata))
                     (record-plan-pull-time metadata (shiftf started nil) first-p)
                     (setf first-p nil))
                   (when states
                     (step-scan-aggregate-states states kinds value slots compare))
                   (when measure-p (setf started (funcall *statement-observation-clock*))))
                 accepted))
             (reduce-page (page my-xid cache)
               ;; Keep clock and metadata checks out of the untimed tuple loop.
               (declare (inline visit))
               (if timed (visit page my-xid cache t) (visit page my-xid cache nil))))
      (declare (dynamic-extent #'reduce-page))
      (unwind-protect
           (let ((usage (and metadata *statement-resource-usage*)))
             (when metadata (incf (plan-node-metadata-actual-loops metadata)))
             (when timed (setf started (funcall *statement-observation-clock*)))
             (let ((count (unwind-protect
                               (if usage
                                   (with-plan-resource-target (metadata usage)
                                     (map-heap-scan-pages table #'reduce-page block-path))
                                   (map-heap-scan-pages table #'reduce-page block-path))
                            (when started (record-plan-pull-time metadata started first-p)))))
               (when (and metadata (not timed))
                 (incf (plan-node-metadata-actual-row-count metadata) count))
               (if descriptors (aggregate-transition-results states descriptors) count)))
        (close-aggregate-transition-states states)))))

(defun fixed-aggregate-layout (columns descriptors &optional multiple-p)
  "Check every direct argument against the physical prefix before using
its offsets. Shared-column readers need no prefix for a single argument."
  (multiple-value-bind (slots width) (plain-aggregate-slots nil descriptors)
    (when (and slots (<= width (length columns))
               (or (not multiple-p)
                   (some (lambda (slot) (and slot (< slot (1- width)))) slots))
               (loop for slot across slots for descriptor in descriptors
                     always (or (not slot)
                                (eq (expr-type (getf descriptor :input))
                                    (pg-column-type (aref columns slot))))))
      (values (make-fixed-heap-row-layout (subseq columns 0 width)) slots))))

(defun aggregate-prefix-fallback (columns row layout)
  (let ((last-slot (1- (length (cdr layout)))))
    (lambda (page start limit)
      (deform-heap-tuple page columns :start start :limit limit
        :metadata :none :destination row :decode-through last-slot))))

(defun bind-float-sum (type slot offset)
  "Keep each running total at the input precision, like float4pl and
float8pl. Generic SUM boxes both the fetched double and every addition.
The page loop masks traps. A NIL page requests the result."
  (macrolet ((bind (precision reader slot offset)
               `(let ((total (make-array 1 :element-type ',precision))
                      (seen nil))
                  (lambda (page input)
                    (cond ((null page) (if seen (aref total 0) +null+))
                          ((and (vectorp input) (eq (svref input ,slot) +null+)) nil)
                          (t
                           (let ((value (the ,precision
                                             (if (vectorp input) (svref input ,slot)
                                                 (,reader page (+ input ,offset))))))
                             (if seen
                                 (let* ((old (aref total 0)) (sum (+ old value)))
                                   (when (and (sb-ext:float-infinity-p sum)
                                              (not (sb-ext:float-infinity-p old))
                                              (not (sb-ext:float-infinity-p value)))
                                     (ereport "22003" "value out of range: overflow"))
                                   (setf (aref total 0) sum))
                                 (setf (aref total 0) value seen t)))
                           nil))))))
    (ecase type
      (:float4 (bind single-float heap-read-float4 slot offset))
      (:float8 (bind double-float heap-read-float8 slot offset)))))

(defun bind-integer-sum (slot field)
  "Use the same checked int2_sum/int4_sum transition on both tuple layouts."
  (let ((total +null+) (reader (cdr field)) (offset (car field)))
    (lambda (page input)
      (if page
          (setf total (sum-small-integer-transition
                       total (if (vectorp input) (svref input slot)
                                 (funcall reader page (+ input offset)))))
          total))))

(defun bind-integer-extreme (kind type slot field)
  "Keep extrema in a signed word. Calling the generic field reader for
each MIN and MAX would box the same wide bigint twice per tuple."
  (let ((best (make-array 1 :element-type '(signed-byte 64)))
        (seen nil)
        (offset (car field))
        (reader (cdr field)))
    (lambda (page input)
      (cond ((null page) (if seen (aref best 0) +null+))
            ((and (vectorp input) (eq (svref input slot) +null+)) nil)
            (t
             (let ((value (the (signed-byte 64)
                               (cond ((vectorp input) (svref input slot))
                                     ((eq type :int8) (heap-read-int8 page (+ input offset)))
                                     (t (funcall reader page (+ input offset)))))))
               (when (or (not seen)
                         (if (eq kind :min) (< value (aref best 0)) (> value (aref best 0))))
                 (setf (aref best 0) value seen t)))
             nil)))))

(defun bind-uuid-extreme (kind slot offset)
  "Compare in place like uuid_internal_cmp. The winner must outlive
both pinned pages and deformed rows, so each transition owns one UUID."
  (let ((best nil))
    (lambda (page input)
      (cond ((null page) (or best +null+))
            ((and (vectorp input) (eq (svref input slot) +null+)) nil)
            (t
             (let ((bytes (if (vectorp input) (sql-uuid-bytes (svref input slot)) page))
                   (start (if (vectorp input) 0 (+ input offset))))
               (when (or (not best)
                         (let ((cmp (compare-octet-vector-to-span (sql-uuid-bytes best)
                                                                  bytes start +sql-uuid-size+)))
                           (if (eq kind :min) (plusp cmp) (minusp cmp))))
                 (setf best (sql-uuid-from-octets bytes start best))))
             nil)))))

(defun bind-fixed-scan-step (descriptor slot layout)
  "Bind one transition to a canonical tuple offset or a borrowed fallback row."
  (case (getf descriptor :kind)
    ((:sum :min :max)
     (let ((type (getf descriptor :type))
           (kind (getf descriptor :kind))
           (input (expr-type (getf descriptor :input)))
           (field (svref (cdr layout) slot)))
       (cond ((and (eq kind :sum) (member type '(:float4 :float8)) (eq type input))
              (bind-float-sum type slot (car field)))
             ((and (eq kind :sum) (eq type :int8) (member input '(:int2 :int4)))
              (bind-integer-sum slot field))
             ((and (member kind '(:min :max)) (eq type input))
              (case type
                ((:int2 :int4 :int8) (bind-integer-extreme kind type slot field))
                (:uuid (bind-uuid-extreme kind slot (car field))))))))
    ((:count :count-expr)
     (let ((count 0))
       (lambda (page input)
         (if page
             (unless (and slot (vectorp input) (eq (svref input slot) +null+))
               (incf count))
             count))))))

(defun reduce-fixed-scan-steps (table snapshot columns layout steps)
  "Read canonical fields directly into typed totals. Mask traps once per
page, restoring modes before unpinning the page even on SQL overflow."
  (let* ((natts (length columns))
         (fallback (aggregate-prefix-fallback columns (make-array natts) layout))
         (reader (lambda (page start limit infomask)
                   (when (and (canonical-inline-heap-row-p page start limit infomask natts)
                              (<= (+ start (car layout)) limit))
                     (values start t)))))
    (flet ((visit (page my-xid cache)
             (let ((accepted 0))
               (declare (type fixnum accepted))
               (sb-int:with-float-traps-masked (:overflow :underflow :invalid :divide-by-zero :inexact)
                 (do-visible-scalar-values (input page snapshot my-xid cache reader fallback)
                   (incf accepted)
                   (dotimes (i (length steps))
                     (funcall (svref steps i) page input))))
               accepted)))
      (declare (dynamic-extent #'visit))
      (map-heap-scan-pages table #'visit))
    (map 'vector (lambda (step) (funcall step nil nil)) steps)))

(defun make-bound-aggregate-reduction (table snapshot columns descriptors layout slots)
  "Bind direct fixed-width transitions in descriptor order. Unless all
can consume a field directly, use the shared prefix for the entire row."
  (let ((steps (map 'simple-vector
                    (lambda (descriptor slot)
                      (bind-fixed-scan-step descriptor slot layout))
                    descriptors slots)))
    (when (every #'identity steps)
      (make-sql-iterator
       (lambda ()
         (when steps
           (values (reduce-fixed-scan-steps table snapshot columns layout (shiftf steps nil)) t)))))))

(defun make-fixed-aggregate-reader (columns layout slots)
  "Bind arguments from multiple columns once, as in ExecBuildAggTrans.
Borrow one fixed prefix until the transitions finish. NULL-bearing and older
tuples use the ordinary decoder through the same last required column."
  (let* ((row (make-array (length columns)))
         (read-prefix (make-scan-slot-reader columns row nil nil layout)))
    (values
     (lambda (page start limit infomask)
       (when (funcall read-prefix page start limit infomask)
         (values row t)))
     (aggregate-prefix-fallback columns row layout)
     slots)))

(defun make-bitmap-count-iterator (table path snapshot reader fallback)
  "Apply the full scalar predicate to each visible candidate. As with
the heap reduction, return one count to the plain COUNT(*) consumer."
  (let ((environment (copy-query-sort-value *lateral-outer-environment*)))
    (make-sql-iterator
     (lambda ()
       (when reader
         (let ((count 0))
           (do-visible-bitmap-tuples (page start length infomask block offnum) (table path snapshot environment)
             (when (read-visible-scalar-value reader fallback page start (+ start length) infomask)
               (incf count)))
           (setf reader nil fallback nil environment nil)
           (values count t)))))))

(defun aggregate-index-return-layout (index table descriptors slots)
  "Use the typed image alone if it covers every transition input.
On rows without NULLs, a trailing COUNT argument needs only the header.
The private transition row goes straight to STEP-SCAN-AGGREGATE-STATES.
Neither a filter nor any other consumer may see its non-NULL markers."
  (let* ((image (when (index-stores-tuple-p index) (index-tuple-columns index table)))
         (positions (map 'simple-vector (lambda (column) (1- (pg-column-attnum column))) image))
         (width 0))
    (loop for slot across slots for descriptor in descriptors
          ;; Scatter writes each occurrence. A trailing copy of a value
          ;; argument must never overwrite that value with a COUNT marker.
          when slot do (let ((pos (position slot positions :from-end t)))
                         (when (or (null pos) (index-scale-column-p (aref image pos) table))
                           (return-from aggregate-index-return-layout nil))
                         (unless (eq (getf descriptor :kind) :count-expr)
                           (setf width (max width (1+ pos))))))
    (let* ((layout (index-return-layout index table :image-only-p t))
           (reader (btree-return-layout-image layout))
           (fixed (and (< width (length image)) (make-fixed-heap-row-layout (subseq image 0 width))))
           (prefix (and fixed (make-scan-slot-reader image (btree-return-layout-buffer layout) nil nil fixed))))
      (when prefix
        (setf (btree-return-layout-image layout)
              (lambda (page start limit row buffer)
                (declare (type (simple-array (unsigned-byte 8) (*)) page)
                         (type (unsigned-byte 16) start limit) (inline page-u16))
                (if (funcall prefix page start limit (page-u16 page (+ start +heap-tuple-infomask-off+)))
                    (loop for slot across positions for i from 0
                          do (setf (svref row slot) (if (< i width) (svref buffer i) t)))
                    (funcall reader page start limit row buffer)))))
      layout)))

(defun make-scalar-index-only-reduction (scan qual relations descriptors)
  "Compile a private projection for a terminal, ungrouped aggregate.
Require the same post-admission filter proof as the ordinary iterator.
The index scan still owns its snapshot, checks the VM and fetches each miss."
  (let* ((slots (plain-aggregate-slots nil descriptors))
         (input (and slots
                     (make-terminal-index-only-input
                      scan qual relations
                      (lambda (index table)
                        (aggregate-index-return-layout index table descriptors slots))))))
    (when input (make-ungrouped-scalar-iterator input descriptors nil nil slots))))

(defun make-scalar-heap-reduction (child relations &optional descriptors)
  "Consume an admitted scan directly. Block-range candidates use the
same visible row tests as a full scan. With no descriptors the caller
accepts COUNT(*) markers."
  (let* ((filtered (eq (first child) :filter))
         (scan (if filtered (third child) child))
         (indexed (and filtered (eq (first scan) :index-scan)))
         (bitmap-count (and filtered (null descriptors) (eq (first scan) :bitmap-heap-scan)))
         (relation (when (or bitmap-count indexed (eq (first scan) :seq-scan)) (physical-scan-relation scan relations)))
         (block-path (when indexed
                       (let ((path (physical-scan-path scan relation)))
                         (when (block-range-index-p (select-scan-path-index path)) path))))
         (index-count (and indexed (not block-path) (not descriptors)
                           (or (jsonb-column-literal (second child))
                               (btree-index-p (select-scan-path-index (physical-scan-path scan relation))))))
         ;; Instrumented filters need the row count before rejection.
         (metadata (and *query-plan-instrumentation-p* (not filtered)
                        *cte-active-plan* (gethash scan (query-plan-metadata *cte-active-plan*)))))
    (when (and descriptors (eq (first scan) :index-only-scan))
      (return-from make-scalar-heap-reduction
        (make-scalar-index-only-reduction scan (when filtered (second child)) relations descriptors)))
    (when (and (or filtered descriptors) (or block-path bitmap-count index-count (eq (first scan) :seq-scan))
               (or metadata (not *query-plan-instrumentation-p*)) (not *datum-origin-capture*)
               (not *select-toast-slice-plan*) (not *statement-statistics-store*))
      (let* ((column (if filtered (shared-aggregate-column descriptors)
                         (shared-aggregate-column descriptors '(:int2 :int4 :int8 :uuid :float4 :float8 :numeric :text :varchar))))
             (slot (and column (1- (second column))))
             (table (getf relation :table))
             (columns (and table (pg-class-columns table)))
             (snapshot *current-snapshot*))
        (when (and table (not (getf relation :partition-slots))
                   (not (getf relation :row-source)) (not (getf relation :virtual-p))
                   (not (getf relation :join-order-base)) (notany #'pg-column-dropped-p columns))
          ;; Even a shared column benefits from typed transitions when
          ;; a scalar read would allocate a UUID or box a wide number.
          (let ((typed (and (not metadata)
                            (some (lambda (d)
                                    (case (getf d :kind)
                                      (:sum (member (getf d :type) '(:float4 :float8)))
                                      ((:min :max) (member (getf d :type) '(:uuid :int8)))))
                                  descriptors))))
            (multiple-value-bind (layout arguments)
                (when (and (not filtered) (or (not slot) typed))
                  (fixed-aggregate-layout columns descriptors (not typed)))
              (when (and layout (not metadata))
                (let ((iterator (make-bound-aggregate-reduction table snapshot columns descriptors layout arguments)))
                  (when iterator (return-from make-scalar-heap-reduction iterator))))
              (multiple-value-bind (reader fallback slots)
                  (cond ((or (null descriptors)
                             (and slot (< -1 slot (length columns))
                                  (eq (expr-type column) (pg-column-type (aref columns slot)))))
                         (make-aggregate-value-reader table slot (and filtered (second child)) snapshot))
                        (layout (make-fixed-aggregate-reader columns layout arguments)))
                (when reader
                  (when bitmap-count
                    (return-from make-scalar-heap-reduction
                      (make-bitmap-count-iterator table (physical-scan-path scan relation) snapshot reader fallback)))
                  (when index-count
                    (return-from make-scalar-heap-reduction
                      (make-physical-index-iterator
                       scan relations relation
                       :project-visible
                       (lambda (page start limit infomask)
                         (when (read-visible-scalar-value reader fallback page start limit infomask)
                           1)))))
                  (make-sql-iterator
                   (lambda ()
                     (when reader
                       ;; A suspended portal need not retain the last deformed row.
                       (values (reduce-scalar-heap table snapshot (shiftf reader nil)
                                                   (shiftf fallback nil) descriptors metadata slots column block-path) t)))))))))))))

(defun sort-merge-keys (keys uuid-p)
  "Verify monotonicity on the full input before skipping the general sort.
Equal keys are interchangeable. Reverse a descending run in place and
keep the specialized integer sort for inputs with mixed directions."
  (let ((direction 0))
    (loop for i from 1 below (length keys)
          for order = (merge-key-compare (aref keys i) (aref keys (1- i)))
          unless (zerop order)
            do (cond ((zerop direction) (setf direction order))
                     ((/= direction order)
                      (return-from sort-merge-keys
                        (if uuid-p
                            (sort keys (lambda (a b) (minusp (sql-uuid-compare a b))))
                            (sort keys #'<))))))
    (if (minusp direction) (nreverse keys) keys)))

(defun make-merge-key-sort (child relations relation order rows)
  "Sort one-column scans as signed values or owned UUIDs and a NULL count.
General sort items carry row metadata and an ordinal. Here presence is
constant and all ties are interchangeable. Fall back to the general
sort on overflow without rescanning. Check actual order before skipping
the sort because sampled correlation cannot prove monotonicity."
  (let* ((input (make-sequential-select-scan-iterator child relations relation :reuse-row-p t))
         (memory (effective-query-work-memory-bytes))
         (uuid-p (eq :uuid (pg-column-type (aref (pg-class-columns (getf relation :table)) 0))))
         ;; A UUID retains a vector slot, its wrapper and sixteen octets.
         (key-bytes (if uuid-p 56 8))
         ;; Leave space for the external sorter even at full capacity.
         (capacity (min +radix-sort-chunk-positions+ (floor memory (max 32 (+ key-bytes 8)))
                        (ash 1 (integer-length rows))))
         (keys (make-array capacity :element-type (if uuid-p t '(signed-byte 64)) :fill-pointer 0))
         (nulls 0) (position 0) (presence nil) (started nil) (external nil))
    (labels ((take-key ()
               (cond ((< position (length keys))
                      (values (vector (aref keys (prog1 position (incf position)))) t nil nil presence))
                     ((plusp nulls)
                      (decf nulls)
                      (values (vector +null+) t nil nil presence))))
             (overflow-input ()
               (multiple-value-bind (row found) (take-key)
                 (unless found
                   (multiple-value-setq (row found) (sql-iterator-next input))
                   (when found (setf row (copy-seq row))))
                 (when found (values (cons row row) t nil nil presence))))
             (prepare ()
               (loop while (< (length keys) capacity)
                     do (multiple-value-bind (row found origins toast sources) (sql-iterator-next input)
                          (declare (ignore origins toast))
                          (unless found
                            (setf keys (sort-merge-keys keys uuid-p))
                            (return-from prepare))
                          (setf presence sources)
                          (let ((key (svref row 0)))
                            (if (eq key +null+) (incf nulls) (vector-push key keys)))))
               (setf external (make-select-sort-iterator
                               (make-sql-iterator #'overflow-input) order
                               :memory-limit (- memory (* key-bytes capacity)) :window-p t))))
      (make-sql-iterator
       (lambda ()
         (unless started (prepare) (setf started t))
         (if external
             (multiple-value-bind (pair found origins toast sources) (sql-iterator-next external)
               (declare (ignore origins toast))
               (when found (values (cdr pair) t nil nil sources)))
             (take-key)))
       (lambda ()
         (unwind-protect (close-sql-iterator external) (close-sql-iterator input)))))))

(defun make-slot-sort-input (project relations order)
  "Lend the scan row to a terminal sort until it has extracted its keys.
A normal Project retains the environment alongside every output. Here only
the projected vector and evaluated keys survive the next scan pull."
  (when (and (eq (first project) :project) (not (fourth project))
             (eq (first (third project)) :seq-scan)
             (every (lambda (target) (eq (first (getf target :expr)) :col)) (second project))
             (every (lambda (entry) (member (caar entry) '(:col :sort-output))) order))
    (let* ((scan (third project))
           (relation (physical-scan-relation scan relations))
           (project-row (bind-slot-projection (second project)))
           (pair (cons nil nil)))
      (instrument-physical-plan-iterator
       project
       (make-mapping-sql-iterator
        (instrument-physical-plan-iterator
         scan (make-sequential-select-scan-iterator scan relations relation :reuse-row-p t))
        (lambda (row)
          (setf (car pair) (funcall project-row row nil)
                (cdr pair) row)
          (values pair t nil)))))))

(defun make-physical-sort-iterator (node relations sorted-item-consumer distinct-node)
  "Select the input and projection strategy before building the blocking sort."
  (let ((child (physical-buffered-node-child node))
        (metadata (when (and *query-plan-instrumentation-p* *cte-active-plan*)
                    (gethash node (query-plan-metadata *cte-active-plan*)))))
    (when (eq (fourth node) :merge-input)
      (let ((relation (physical-scan-relation child relations)))
        (when (and (not *query-plan-instrumentation-p*) (not *datum-origin-capture*)
                   (>= (effective-query-work-memory-bytes) 32)
                   (= (length (pg-class-columns (getf relation :table))) 1))
          (return-from make-physical-sort-iterator
            (make-merge-key-sort child relations relation (second node) (fifth node)))))
      ;; Keep the original row, presence and origins through spill.
      (let* ((input (make-physical-plan-iterator child relations))
             (pairs (make-mapping-sql-iterator input (lambda (row)
                                                       (values (cons row row) t *query-row-origins*))))
             (sort (make-select-sort-iterator pairs (second node) :metadata metadata :window-p t :sort-node node)))
        (return-from make-physical-sort-iterator
          (make-mapping-sql-iterator sort (lambda (item) (values (cdr item) t *query-row-origins*))))))
    ;; If a key needs an SRF value, keep expansion below sort instead of
    ;; moving it above the sort and changing the key's evaluation point.
    (multiple-value-bind (set-node width calls)
        (postponable-sort-project-set node child distinct-node)
      (when set-node
        (return-from make-physical-sort-iterator
          (make-sorted-project-set-iterator node child set-node width calls relations metadata
                                            sorted-item-consumer distinct-node))))
    (let* ((deferred (unless (and distinct-node (eql (fourth distinct-node) 0))
                       (sort-projection-deferred-slots node child)))
           (*query-sort-project* (and deferred (cons child deferred)))
           (bounded-p (eq (first node) :top-n))
           (projected-only-p (and (not (eq (first distinct-node) :hash-distinct-on))
                                  (eq (or distinct-node node) *select-terminal-sort-node*)
                                  (null deferred)
                                  (not *datum-origin-capture*))))
      (multiple-value-bind (input scratch source remapped-order)
          (if bounded-p
              (make-top-n-input-iterator child relations (second node) projected-only-p)
              (multiple-value-bind (borrowed order)
                  (when (and projected-only-p (not distinct-node) (not sorted-item-consumer))
                    (or (make-slot-sort-input child relations (second node))
                        (make-sorted-window-input child relations (second node))))
                (if borrowed (values borrowed nil nil order)
                    (make-physical-plan-iterator child relations))))
        (let ((buffer (make-select-sort-iterator
                       input (or remapped-order (second node)) :scratch scratch :source source
                       :limit (and bounded-p (third node))
                       :metadata metadata :sorted-item-consumer sorted-item-consumer
                       :distinct-node distinct-node :sort-node node
                       :projected-only-p projected-only-p)))
          (if deferred
              (make-mapping-sql-iterator
               buffer
               (lambda (row)
                 (multiple-value-bind (projected origins)
                     (finish-sort-project-row row (second child) deferred)
                   (values projected t origins))))
              buffer))))))

(defun make-window-projection-input (child relations)
  "Borrow only the scan vector. WINDOW-INPUT-WITH-ORIGINS copies its
slots into a private padded row before the next pull. Restrict borrowing
to plain columns so no expression can retain the scan environment."
  (let ((input (third child)))
    (if (and (eq (first input) :seq-scan)
             (not (or *query-plan-instrumentation-p* *datum-origin-capture*))
             (every (lambda (expr) (eq (first expr) :col)) (second child)))
        (make-sequential-select-scan-iterator input relations (physical-scan-relation input relations)
                                              :reuse-row-p t)
        (make-physical-plan-iterator input relations))))

(defun %make-physical-plan-iterator (node relations &optional sorted-item-consumer distinct-node)
  (case (first node)
    (:result
     (let ((done nil))
       (make-sql-iterator (lambda () (unless done (setf done t) (values #() t nil nil #()))))))
    ((:seq-scan :index-scan :index-only-scan :bitmap-heap-scan) (make-select-scan-iterator node relations))
    (:cte-scan (make-cte-scan-iterator (physical-scan-relation node relations)))
    (:worktable-scan (make-cte-worktable-iterator (physical-scan-relation node relations)))
    (:recursive-union (make-recursive-union-iterator node relations))
    (:with-ctes (make-with-ctes-iterator (second node) (third node) relations))
    (:append (make-append-sql-iterator (second node) relations (third node) (fourth node)))
    (:set-op (make-set-operation-iterator (second node) (make-physical-plan-iterator (third node) relations)))
    (:subquery-scan (make-subquery-scan-iterator node relations))
    (:filter (make-physical-filter-iterator node relations))
    (:project
     (let* ((targets (second node))
            (window-junk (fourth node))
            (deferred (and *query-sort-project*
                           (eq node (car *query-sort-project*))
                           (cdr *query-sort-project*)))
            (set-node (and (null deferred) (project-set-projection-node node)))
            (project (unless (or deferred set-node *datum-origin-capture*)
                       (bind-scalar-projection targets)))
            (*query-project-set* (and set-node (cons set-node targets))))
       (make-mapping-sql-iterator
        (make-physical-plan-iterator (third node) relations)
        (lambda (row)
          (multiple-value-bind (projected origins)
              (if (and project (not *datum-origin-capture*))
                  (values (funcall project row) nil)
                  (project-physical-row row targets deferred set-node))
            (dolist (expression window-junk) (eval-expr expression row))
            (values projected t origins))))))
    (:window-input
     (make-mapping-sql-iterator
      (make-window-projection-input node relations)
      (lambda (row)
        (multiple-value-bind (values origins)
            (window-input-with-origins row (second node) *query-row-origins* (fourth node))
          (values values t origins)))))
    (:window
     (let ((child (third node)) (stage (second node)))
       ;; Project the shared slots inside the first stage's row mapping.
       ;; Keep a separate child when its execution needs instrumentation.
       (if (and (eq (first child) :window-input) (second child)
                (getf stage :private-input-p) (eql (fourth child) (getf stage :width))
                (not (or *query-plan-instrumentation-p* *datum-origin-capture*)))
           (make-window-plan-iterator (make-window-projection-input child relations)
                                      (list* :input-projection (second child) stage))
           (make-window-plan-iterator (make-physical-plan-iterator child relations) stage))))
    (:project-set
     (let ((input (make-physical-plan-iterator (third node) relations)))
       (if (and *query-project-set* (eq node (car *query-project-set*)))
           (make-project-set-projection-iterator
            input node (cdr *query-project-set*))
           (make-project-set-iterator input (second node) :window-junk (fifth node)))))
    (:limit
     (if (eq (sixth node) :with-ties)
         (make-physical-with-ties-iterator node relations)
         (make-limit-sql-iterator (second node)
                                  (make-physical-plan-iterator (third node) relations)
                                  :lazy t :offset (fifth node))))
    (:merge-join (make-physical-merge-iterator node relations))
    (:nested-loop-join (make-physical-join-iterator node relations))
    (:hash-join (make-physical-hash-join-iterator node relations))
    (:sorted-distinct
     (let* ((keys (second node))
            (input (make-physical-plan-iterator (third node) relations))
            (order (mapcar (lambda (key) (list (cons :sort-output (cdr key)))) keys))
            (sorted (make-select-sort-iterator input order)))
       (make-sorted-distinct-iterator sorted keys)))
    (:sorted-aggregate
     (or (and (null (second node)) (third node)
              (make-scalar-heap-reduction (fourth node) relations (third node)))
         (make-regex-substring-count-iterator node relations)
         (and (null (second node)) (third node)
              (or (make-hash-pair-aggregate (fourth node) relations (third node))
                  (make-cross-aggregate (fourth node) relations (third node))))
         (let* ((groups (second node))
                (child (fourth node))
                (descriptors (aggregate-descriptors-for-admitted-input (third node) groups child relations)))
           (make-sorted-aggregate-iterator
            (make-sorted-aggregate-input child relations groups descriptors)
            groups descriptors
            ;; Heap scans poll on each slot and when advancing pages.
            (and (eq (first child) :seq-scan)
                 (not (getf (physical-scan-relation child relations) :row-source)))))))
    (:hash-distinct
     (make-hash-distinct-iterator (make-physical-plan-iterator (third node) relations) (second node)))
    (:hash-aggregate
     (or (make-fixed-hash-count-iterator node relations)
         (let* ((child (fourth node))
                (groups (second node))
                (input (if groups
                           (make-physical-plan-iterator child relations)
                           (make-count-input-iterator child relations))))
           (if groups
               (make-hash-aggregate-iterator input groups (third node))
               (make-ungrouped-count-iterator input (third node))))))
    ((:sort :top-n)
     (make-physical-sort-iterator node relations sorted-item-consumer distinct-node))
    (otherwise (ereport "0A000" "unsupported resumable producer node ~a" (first node)))))
