;;;; Bounded memoization and lateral join probes.

(in-package #:pg)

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
