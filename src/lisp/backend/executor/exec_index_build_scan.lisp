;;;; Heap visibility, TOAST, predicates and key readers for index builds.

(in-package #:pg)

(defun index-build-toast-reader (relfilenode function)
  "Read TOAST under the parent build gate and, when needed, an index lease.
The gate has drained writers, so a build already holding the write lock can read
without acquiring the TOAST index lock in the wrong order. Otherwise acquire a
read lease to protect the index lookup."
  (if (sb-thread:holding-mutex-p *write-lock*)
      (funcall function)
      (call-with-btree-relation-read-lock relfilenode function)))

(defun index-build-predicate-columns (index)
  "Collect the predicate's attribute dependencies once per heap scan."
  (let ((predicate (pg-index-predicate index))
        (columns nil))
    (when predicate
      (flet ((visit (node walk)
               (declare (ignore walk))
               (when (eq (first node) :col)
                 (pushnew (second node) columns :test #'eql))
               nil))
        (declare (dynamic-extent #'visit))
        (some-local-plan-expression #'visit predicate)))
    columns))

(defun index-build-external-attributes-p (values columns)
  (some (lambda (attnum) (heap-external-varlena-p (aref values (1- attnum)))) columns))

(defun index-build-physical-values (index tuple)
  "Save compression and external metadata for plain keys and INCLUDE."
  (let ((values (htup-values tuple))
        (compressed (htup-physical-compressed tuple))
        (keys (index-attribute-specifications index)))
    (when (some (lambda (key)
                  (and (integerp key)
                       (let ((slot (1- key)))
                         (or (and compressed (aref compressed slot))
                             (heap-external-varlena-p (aref values slot))))))
                keys)
      (let ((physical (copy-seq values)))
        (when compressed
          (dolist (key keys)
            (when (integerp key)
              (let ((slot (1- key)))
                (when (aref compressed slot)
                  (setf (aref physical slot) (aref compressed slot)))))))
        physical))))

(defun materialize-index-build-attributes (table tuple snapshot columns)
  (materialize-select-tuple table tuple (statement-protection-snapshot snapshot)
                            :index-reader #'index-build-toast-reader
                            :demand (cons table columns) :retain-external-p t))

(defun index-build-key (index table tuple snapshot &optional (predicate-columns (index-build-predicate-columns index)))
  "Evaluate the predicate before fetching external attributes needed only by the key."
  (let* ((values (htup-values tuple))
         (predicate-external (index-build-external-attributes-p values predicate-columns))
         ;; A predicate can materialize a plain key column in place.
         (physical (when predicate-external (index-build-physical-values index tuple))))
    (when predicate-external
      (materialize-index-build-attributes table tuple snapshot predicate-columns))
    (when (index-tuple-qualifies-p index values)
      (let* ((columns (index-build-input-columns index))
             (external (index-build-external-attributes-p values columns)))
        (when (and (not predicate-external) (or external (htup-physical-compressed tuple)))
          (setf physical (index-build-physical-values index tuple)))
        (when external
          (materialize-index-build-attributes table tuple snapshot columns))
        (let ((keys (evaluate-index-key index values)))
          (values (index-row-storage-key index table keys values physical) keys))))))

(defun bind-fixed-index-writer (column)
  "Bind the component width and tag once for a plain index build.
Inlining the signed conversion here avoids allocating a positive bignum
for each int8 and timestamp value in FIXED-INDEX-KEY-COMPONENT."
  (let ((type (pg-column-type column))
        (width (column-fixed-size column)))
    (if (signed-scan-datum-type-p type)
        (let ((tag (fixed-index-key-component 0 type)))
          (declare (type (unsigned-byte 8) tag) (type (integer 2 8) width))
          (lambda (key at value)
            (declare (type (simple-array (unsigned-byte 8) (*)) key)
                     (type fixnum at) (type (signed-byte 64) value) (optimize (speed 3)))
            (write-fixed-index-key-component key at tag
                                             (the (unsigned-byte 64) (signed-index-bits value width))
                                             width)))
        (lambda (key at value)
          (multiple-value-bind (tag bits length) (fixed-index-key-component value type)
            (when (and tag (= width length))
              (write-fixed-index-key-component key at tag bits width)))))))

(defun bind-composite-build-key (keys columns layout)
  "Bind the key writers for fixed-size components. LAYOUT supplies
offsets into a canonical heap page. Without it, read the slots of
a row already decoded for a covering tuple. Defer NULLs, varying
widths and encodings with a different width to INDEX-STORAGE-KEY."
  (let ((size 0)
        (parts nil))
    (dolist (key keys)
      (unless (integerp key) (return-from bind-composite-build-key nil))
      (let* ((slot (1- key))
             (column (aref columns slot))
             (type (pg-column-type column))
             (width (column-fixed-size column)))
        ;; Exclude fixed heap types without a scalar B-tree component.
        (when (or (not width) (member type '(:name :uuid :timetz :xid)))
          (return-from bind-composite-build-key nil))
        (push (list (if layout (aref (cdr layout) slot) slot) (bind-fixed-index-writer column) size) parts)
        (incf size (1+ width))))
    (setf parts (nreverse parts))
    (lambda (source off)
      (let ((key (index-key-buffer size nil)))
        (loop for (field write position) in parts
              for value = (if layout (funcall (cdr field) source (+ off (car field)))
                              (svref source field))
              unless (and (not (eq value +null+)) (funcall write key position value)) return nil
                finally (return key))))))

(defun index-build-insert-mask (page off len my-xid)
  "Recognize a retained insert before bypassing full tuple deformation.
Any update, delete or uncertain status still needs the pruning check."
  (when (>= len +size-of-heap-tuple-header+)
    (let ((mask (page-u16 page (+ off +heap-tuple-infomask-off+)))
          (xmin (full-xid-from-32 (page-u32 page (+ off +heap-tuple-xmin-off+)))))
      (when (and (not (logtest +heap-xmin-invalid+ mask))
                 (zerop (page-u32 page (+ off +heap-tuple-xmax-off+)))
                 (or (eql my-xid xmin) (xid-committed-p xmin)))
        mask))))

(defun inline-index-build-reader (keys columns my-xid)
  "Build a plain key in one allocation from fixed fields and at most
one inline text attribute. The fixed layout cannot locate fields after
that attribute. Use the canonical scan decoder to visit an owned row
buffer and a validated UTF-8 span. Defer compression, escaping and all
noncanonical rows to INDEX-STORAGE-KEY."
  (let ((slot (canonical-varlena-slot columns))
        (row (make-array (length columns)))
        (fixed 0) (texts 0) (parts nil))
    (unless (and slot (member (pg-column-type (aref columns slot)) '(:text :varchar)))
      (return-from inline-index-build-reader nil))
    (dolist (key keys)
      (unless (integerp key) (return-from inline-index-build-reader nil))
      (let* ((position (1- key))
             (column (aref columns position))
             (width (column-fixed-size column)))
        (cond ((= position slot) (incf texts) (push nil parts))
              (width
               (incf fixed (1+ width))
               (push (list position (bind-fixed-index-writer column) width) parts))
              (t (return-from inline-index-build-reader nil)))))
    (setf parts (nreverse parts))
    (flet ((encode (page start end)
             (declare (type (simple-array (unsigned-byte 8) (*)) page)
                      (type fixnum start end)
                      (optimize (speed 3)))
             ;; The receiver may only borrow PAGE until it returns.
             (when (and (plusp texts)
                        (or (> (+ (- end start) 4) +toast-index-target+)
                            (position 0 page :start start :end end)))
               (return-from encode :defer))
             (let* ((size (- end start))
                    (key (index-key-buffer (+ fixed (* texts (+ size 3))) nil))
                    (at 0))
               (declare (type (simple-array (unsigned-byte 8) (*)) key))
               (dolist (part parts key)
                 (cond (part
                        (destructuring-bind (position write width) part
                          (unless (funcall write key at (svref row position)) (return :defer))
                          (incf at (1+ width))))
                       (t
                        (setf (aref key at) +btree-text-key-tag+)
                        (replace key page :start1 (1+ at) :start2 start :end2 end)
                        (incf at (+ size 3))
                        (setf (aref key (- at 2)) 0 (aref key (1- at)) 0)))))))
      (let ((decode (make-canonical-heap-row-reader columns nil :varlena-only-p t :wire-text-receiver #'encode)))
        (when decode
          (lambda (page off len)
            (let ((mask (index-build-insert-mask page off len my-xid)))
              (when (and mask (funcall decode page off (+ off len) mask row))
                (let ((key (svref row slot)))
                  (when (typep key '(simple-array (unsigned-byte 8) (*))) key))))))))))

(defun fixed-index-build-reader (layout my-xid filter accept &key composite attribute type evaluate)
  "Bind the precomputed field readers to the retained-version checks."
  (lambda (page off len)
    (block read-key
      (let ((mask (index-build-insert-mask page off len my-xid)))
        (unless (and mask (canonical-fixed-heap-row-p page off (+ off len) mask layout))
          (return-from read-key nil)))
      (flet ((read-value (field)
               (funcall (cdr field) page (+ off (car field)))))
        (when (and filter (not (funcall accept (read-value filter))))
          (return-from read-key :excluded))
        (when composite (return-from read-key (funcall composite page off)))
        (let ((value (read-value attribute)))
          (encode-single-index-component
           (if evaluate (funcall evaluate value) value) type))))))

(defun bind-index-build-predicate (predicate)
  "Require an entire bare-column comparison. The leading-term binder alone
can return a prefilter that still needs a residual expression."
  (when (and (eq (first predicate) :binop)
             (or (eq (first (third predicate)) :col)
                 (eq (first (fourth predicate)) :col)))
    (bind-leading-integer-comparison predicate)))

(defun bind-inline-covering-suffix (table image last row)
  "Prepare a covering image ending in one short, inline datum.
The ordinary tuple writer re-encodes the logical value. A build may
copy the validated datum, including its length word, when both layouts
use the same representation. Decline altered storage, compressed or
external datums, and anything that might require index compression."
  (let* ((columns (pg-class-columns table))
         (column (aref columns last))
         (type (pg-column-type column))
         (n (length image))
         (fixed (and (plusp n) (subseq image 0 (1- n))))
         (prefix (and fixed (eq column (aref image (1- n)))
                      (member type '(:bytea :text :varchar :numeric))
                      (every #'column-fixed-size fixed)
                      (notany #'pg-column-dropped-p columns)
                      (make-fixed-heap-row-layout (subseq columns 0 last))))
         (read (and prefix (make-scan-slot-reader columns row nil nil prefix))))
    (when read
      (let ((values (make-array (length fixed) :initial-element 0))
            (scratch nil))
        (multiple-value-bind (size offsets data image-mask hoff) (heap-tuple-layout values fixed)
          (lambda (page off limit infomask)
            (when (and (typep page '(simple-array (unsigned-byte 8) (*)))
                       (funcall read page off limit infomask))
              (let ((pos (inline-varlena-field-cursor page off limit (car prefix)
                                                      (align-up (car prefix) (column-align column)))))
                (multiple-value-bind (begin end) (heap-inline-varlena-range page pos limit t)
                  (when (and begin (<= (+ 4 (- end begin)) +toast-index-target+)
                             (= (- begin pos) (plain-varlena-header-size column (- end begin)))
                             (case type
                               (:bytea t)
                               (:numeric (sql-numeric-from-varlena-payload page :start begin :end end))
                               (otherwise (%utf8-span-valid-p page begin end))))
                    (let* ((start (if (= 1 (- begin pos)) size (align-up size (column-align column))))
                           (length (+ start (- end pos))))
                      (setf scratch (zeroed-heap-tuple-buffer length scratch))
                      (write-heap-tuple-header scratch 0 0 0 0 0 n (logior image-mask +heap-hasvarwidth+) hoff)
                      (fill-heap-tuple scratch (index-tuple-values table fixed row nil values) fixed offsets data)
                      (replace scratch page :start1 start :start2 pos :end2 end))))))))))))

(defun make-covering-index-build-reader (idx table my-xid)
  "Bind the image writer once for plain covering keys. The raw fixed
key reader cannot preserve typed values. Decode only through the last
input and leave pruning, compression provenance and external access
to the full heap path."
  (unless (or (pg-index-predicate idx) (pg-index-expression-keys idx))
    (let* ((columns (pg-class-columns table))
           (last (1- (reduce #'max (index-build-input-columns idx))))
           (row (make-array (length columns)))
           (prefix (unless (some #'pg-column-dropped-p columns)
                     (make-fixed-heap-row-layout (subseq columns 0 (1+ last)))))
           (read-prefix (make-scan-slot-reader columns row nil nil prefix))
           (encode (bind-composite-build-key (pg-index-columns idx) columns nil))
           (image (index-tuple-columns idx table))
           (suffix (and encode (bind-inline-covering-suffix table image last row)))
           (n (length image))
           (values (make-array n))
           (scratch nil)
           (writer (make-heap-batch-writer image 0 0
                                           (cons (make-array n) (make-array n))
                                           (make-array n :initial-element nil))))
      (lambda (page off len)
        (let ((mask (index-build-insert-mask page off len my-xid)))
          (when mask
            (or (when suffix
                  (let* ((tuple (funcall suffix page off (+ off len) mask))
                         (key (and tuple (funcall encode row nil))))
                    (when key (index-key-with-return-tuple idx table row key tuple))))
                (multiple-value-bind (input compressed external)
                    (if (and read-prefix (funcall read-prefix page off (+ off len) mask))
                        row
                        (deform-heap-tuple page columns :start off :limit (+ off len)
                          :destination row :metadata :compression :decode-through last))
                  (unless (or compressed external)
                    (index-key-with-return-tuple idx table input
                                                 (or (and encode (funcall encode input nil))
                                                     (index-storage-key idx table (index-values idx input)))
                                                 (setf scratch (funcall writer (index-tuple-values table image input nil values) scratch))))))))))))

(defun make-index-build-key-reader (idx columns my-xid)
  "Read plain columns or one native integer call on canonical fixed rows.
A valid insert by this transaction or a committed transaction with no
xmax cannot be pruned. Other headers and layouts need the full heap path.
Return :EXCLUDED only for an exact false predicate and NIL to defer."
  (let* ((keys (index-key-specifications idx))
         (key (first keys))
         (predicate (pg-index-predicate idx)))
    (unless (and key (not (index-stores-tuple-p idx)) (notany #'pg-column-dropped-p columns))
      (return-from make-index-build-key-reader nil))
    (multiple-value-bind (evaluate slot)
        (if (integerp key) (values nil (1- key)) (native-unary-integer-column key))
      (unless slot (return-from make-index-build-key-reader nil))
      (multiple-value-bind (filter-slot accept) (bind-index-build-predicate predicate)
        (when (and predicate (not accept)) (return-from make-index-build-key-reader nil))
        (let ((layout (make-fixed-heap-row-layout columns)))
          (unless layout
            (return-from make-index-build-key-reader
              (and (not predicate) (inline-index-build-reader keys columns my-xid))))
          (let ((filter (and accept (aref (cdr layout) filter-slot))))
            (if (or (rest keys)
                    (and (integerp key) (signed-scan-datum-type-p (pg-column-type (aref columns slot)))))
                (let ((encode (bind-composite-build-key keys columns layout)))
                  (when encode
                    (fixed-index-build-reader layout my-xid filter accept :composite encode)))
                (let ((attribute (aref (cdr layout) slot))
                      (type (if evaluate (expr-type key) (pg-column-type (aref columns slot)))))
                  (fixed-index-build-reader layout my-xid filter accept
                                            :attribute attribute :type type :evaluate evaluate)))))))))

(defun index-build-raw-filter (index columns)
  "Skip decoding rows rejected by an exact partial index comparison.
The complete key reader needs a fixed layout. Even with a variable tail
or a unique build, the scan predicate can test a fixed integer prefix.
Keep survivors and uncertain layouts for normal predicate evaluation."
  (when (and (pg-index-predicate index) (notany #'pg-column-dropped-p columns))
    (multiple-value-bind (slot accept) (bind-index-build-predicate (pg-index-predicate index))
      (let ((reject (and accept (make-integer-column-page-predicate columns slot accept t))))
        (when reject
          (lambda (page start limit infomask)
            (if (nth-value 1 (funcall reject page start limit infomask))
                (progn (check-for-interrupts) nil)
                t)))))))

(defun index-build-column-value (index table tuple snapshot slot)
  (let ((row (htup-values tuple)))
    (when (heap-external-varlena-p (aref row slot))
      (materialize-index-build-attributes table tuple snapshot (pg-index-columns index)))
    (aref row slot)))

(defun make-index-build-column-reader (table slot snapshot my-xid)
  "Reuse the scalar scan decoder for retained plain fixed-width keys.
A SELECT's visibility test alone could discard an old or concurrent
version. Defer those headers to the ordinary index build horizon check."
  (let ((columns (pg-class-columns table)))
    (when (and (column-fixed-size (aref columns slot)) (notany #'pg-column-dropped-p columns))
      (multiple-value-bind (reader fallback) (make-scalar-page-reader table slot snapshot)
        (when reader
          (lambda (page off len)
            (let ((mask (index-build-insert-mask page off len my-xid)))
              (when mask
                (read-visible-scalar-value reader fallback page off (+ off len) mask)))))))))

(defun index-build-visible-page-p (page horizon)
  "Certify an insert-only page without pruning or freezing it. An index
build visits only retained versions. Setting ALL_VISIBLE requires a
separate check of every slot, including any pending LP_DEAD cleanup.
Leave mixed inserters and uncertain headers to VACUUM."
  (declare (inline heap-page-xid-fields page-u16) (optimize (speed 3)))
  (let ((upper (heap-tuple-area-start page))
        (inserter nil)
        (reference *next-xid*))
    (do-page-items (page slot offset flags len)
      (unless (= flags +lp-unused+)
        (unless (= flags +lp-normal+) (return-from index-build-visible-page-p nil))
        (check-heap-item-bounds upper offset len)
        (when (logtest (logior +heap-xmin-invalid+ +heap-xmax-committed+
                               +heap-xmax-locked-only+ +heap-xmax-is-multi+)
                       (page-u16 page (+ offset +heap-tuple-infomask-off+)))
          (return-from index-build-visible-page-p nil))
        (multiple-value-bind (xmin xmax) (heap-page-xid-fields page (+ offset +heap-tuple-xmin-off+))
          (unless (and (zerop xmax) (or (not inserter) (eql xmin inserter)))
            (return-from index-build-visible-page-p nil))
          (setf inserter xmin))))
    (and inserter
         (vacuum-visible-inserter-p inserter (full-xid-from-32 inserter reference)
                                    horizon +first-normal-xid+))))

(defun make-index-build-visibility-writer (node horizon)
  "Accumulate visibility hints while the ordinary build gate excludes
writers and VACUUM. As in on-access pruning, only old committed rows
can justify a bit. Preserve existing bits and write each changed VM
page once. Its proof remains valid even if index publication fails."
  (let ((current nil) (map nil) (new-p nil) (changed nil))
    (labels ((flush ()
               (when changed
                 (with-wal-page-batch
                   (if new-p (visibilitymap-extend-page node current map)
                       (buf-write node current map :visibility :take-ownership)))
                 (setf changed nil)))
             (observe (block page)
               (multiple-value-bind (vm-block offset shift) (visibilitymap-location block)
                 (unless (eql current vm-block)
                   (flush)
                   (setf current vm-block map (buf-read node current :visibility) new-p (not map))
                   (when new-p (setf map (page-init))))
                 (let ((mask (ash +vm-all-visible-bit+ shift)))
                   (when (and (not (logtest mask (aref map offset)))
                              (index-build-visible-page-p page horizon))
                     (setf (aref map offset) (logior (aref map offset) mask)
                           changed t))))))
      (values #'observe #'flush))))

(defun map-index-build-entries (idx table snapshot removal-horizon function
                                &key keys-only value-slot detached-p (first-block 0) past-block)
  "Visit retained TIDs and keys. KEYS-ONLY callers need no tuple or SQL values.
VALUE-SLOT passes one logical datum, including NULL, without encoding a key."
  (let* ((*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (my-xid (and *backend* (backend-xid *backend*)))
         (heap (pg-class-relfilenode table))
         (columns (pg-class-columns table))
         (handle (make-buf-page-handle))
         (end (or past-block (buf-nblocks heap)))
         (*smgr-read-window* (when (or value-slot keys-only)
                               (make-sequential-scan-window end first-block)))
         (replacement (current-relation-replacement heap :main))
         (scratch (cond (*smgr-read-window* (smgr-read-window-scratch *smgr-read-window*))
                        (replacement (make-page))))
         (reader (cond (value-slot (make-index-build-column-reader table value-slot snapshot my-xid))
                       ((and keys-only (index-stores-tuple-p idx))
                        (make-covering-index-build-reader idx table my-xid))
                       (keys-only (make-index-build-key-reader idx columns my-xid))))
         (filter (unless reader (index-build-raw-filter idx columns)))
         (predicate-columns (index-build-predicate-columns idx)))
    (multiple-value-bind (observe finish)
        (when (and detached-p *wal-ready* (not replacement)
                   (not (or (pg-index-predicate idx) (pg-index-expression-keys idx)
                            (current-relation-replacement heap :visibility))))
          (make-index-build-visibility-writer heap removal-horizon))
      (loop for block from first-block below end
            do (check-for-interrupts)
               (when *vacuum-stop-requested-p* (check-vacuum-stop block))
               (with-buf-read-page (page heap block :main scratch handle)
                 (when page
                   (when observe (funcall observe block page))
                   (do-live-heap-items (page offnum off len)
                     (let ((key (and reader (funcall reader page off len))))
                       (if key
                           (cond (value-slot (funcall function block offnum key))
                                 ((not (eq key :excluded)) (funcall function block offnum key nil nil)))
                           (let ((tuple (deform-live-heap-item page block offnum off len columns nil nil my-xid filter)))
                             (when (and tuple
                                        (or (and (eql my-xid (htup-xmin tuple)) (zerop (htup-xmax tuple)))
                                            (not (tuple-prunable-p (htup-xmin tuple)
                                                                   (htup-xmax tuple)
                                                                   removal-horizon))))
                               (if value-slot
                                   (funcall function block offnum
                                            (index-build-column-value idx table tuple snapshot value-slot))
                                   (multiple-value-bind (key vals)
                                       (index-build-key idx table tuple snapshot predicate-columns)
                                     (when key (funcall function block offnum key tuple vals))))))))))))
      (when finish (funcall finish)))))
