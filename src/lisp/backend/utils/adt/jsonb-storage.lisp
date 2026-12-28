;;;; PostgreSQL JSONB container storage; see jsonb.h and jsonb_util.c.
(in-package #:pg)

(defun sql-jsonb-to-octets (jsonb &optional limit)
  "Encode a little-endian PostgreSQL JsonbContainer. A speculative inline
write supplies LIMIT and retries through TOAST if the result is NIL.
Reserve each JEntry array before emitting children, as in jsonb_util.c."
  (let ((buffer (make-array 128 :element-type '(unsigned-byte 8) :initial-element 0))
        (used 0))
    (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
             (type fixnum used))
    (labels ((reserve (n)
               (let ((start used)
                     (end (+ used n)))
                 (when (and limit (> end limit)) (return-from sql-jsonb-to-octets nil))
                 (when (> end #x0fffffff)
                   (ereport "54000" "JSONB container exceeds maximum size"))
                 (when (> end (length buffer))
                   (let ((size (max end (* 2 (length buffer)))))
                     (setf buffer (replace (make-array size :element-type '(unsigned-byte 8) :initial-element 0)
                                           buffer :end2 used))))
                 (setf used end)
                 start))
             (emit-string (text)
               (when (and limit (> (+ used (length text)) limit)) (return-from sql-jsonb-to-octets nil))
               (let ((start (reserve (sql-text-octet-length text))))
                 (unless (eql used (try-copy-utf8-string-to-octets text buffer start used))
                   (replace buffer (string->bytes text) :start1 start))))
             (pad ()
               (reserve (mod (- used) 4)))
             (emit-value (value)
               (cond
                 ((stringp value) (emit-string value) 0)
                 ((eq value :json-null) #x40000000)
                 ((eq value :json-true) #x30000000)
                 ((eq value :json-false) #x20000000)
                 ((or (integerp value) (sql-decimal-p value))
                  (pad)
                  (let* ((bytes (or (sql-numeric-to-packed-octets value :limit (and limit (- limit used)))
                                    (return-from sql-jsonb-to-octets nil)))
                         (start (reserve (length bytes))))
                    (replace buffer bytes :start1 start))
                  #x10000000)
                 ((or (jsonb-object-value-p value) (jsonb-array-value-p value))
                  (emit-container value nil)
                  #x50000000)
                 (t (error "Invalid JSONB value"))))
             (emit-container (value scalar-p)
               (let* ((object-p (jsonb-object-value-p value))
                      (pairs (and object-p (cdr value)))
                      (count (cond (scalar-p 1) (object-p (length pairs)) (t (length value)))))
                 (pad)
                 (let* ((header (reserve 4))
                        (entry (reserve (* (if object-p 8 4) count)))
                        (base used)
                        (index 0))
                   (page-set-u32 buffer header
                                 (logior count (cond (object-p #x20000000) (scalar-p #x50000000) (t #x40000000))))
                   (flet ((emit (item)
                            (let* ((start used)
                                   (tag (emit-value item))
                                   (size (if (zerop (mod index 32)) (logior #x80000000 (- used base)) (- used start))))
                              (page-set-u32 buffer entry (logior tag size))
                              (incf entry 4)
                              (incf index))))
                     (cond (object-p
                            (dolist (pair pairs) (emit (car pair)))
                            (dolist (pair pairs) (emit (cdr pair))))
                           (scalar-p (emit value))
                           (t (loop for item across value do (emit item)))))))))
      (let ((value (sql-jsonb-value jsonb)))
        (emit-container value (not (or (jsonb-object-value-p value) (jsonb-array-value-p value)))))
      (if (= used (length buffer)) buffer (subseq buffer 0 used)))))

(defun invalid-jsonb-container ()
  (ereport "XX001" "invalid JSONB container"))

(declaim (inline jsonb-container-layout jsonb-ordered-keys-p))

(defun jsonb-container-layout (bytes start limit depth)
  "Check the header and directory extent before inspecting any children.
Only the root can be a raw scalar, stored as a one-element array."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start limit depth)
           (inline page-u32))
  (unless (and (<= depth 512) (<= (+ start 4) limit)) (invalid-jsonb-container))
  (let* ((header (page-u32 bytes start))
         (flags (ash header -28))
         (count (logand header #x0fffffff))
         (entries (if (= flags 2) (* 2 count) count))
         (data (+ start 4 (* entries 4))))
    (unless (and (or (= flags 2) (= flags 4) (and (= flags 5) (zerop depth) (= count 1)))
                 (or (< depth 512) (zerop entries))
                 (<= data limit))
      (invalid-jsonb-container))
    (values flags count entries data)))

(defun jsonb-ordered-keys-p (bytes previous start end)
  "Compare adjacent keys in their stored UTF-8 order without re-encoding."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum previous start end))
  (let ((a (- start previous)) (b (- end start)))
    (if (/= a b)
        (< a b)
        (loop for i fixnum from previous below start
              for j fixnum from start
              for x = (aref bytes i) for y = (aref bytes j)
              unless (= x y) return (< x y)))))

(defmacro do-jsonb-entries ((index tag first end bytes start limit flags count entries data) &body body)
  "Walk one checked directory as in JsonbIteratorNext. Validate each
JEntry and key ordering before exposing the span. The consumer must
check string encoding, numeric payloads and nested containers. Alignment
is relative to the container, even inside a short unaligned varlena."
  (assert (every #'symbolp (list index tag first end bytes start limit flags count entries data)))
  (let ((previous (gensym)) (cursor (gensym)) (entry (gensym)) (field (gensym)))
    `(let ((,cursor ,data) (,previous ,data))
       (declare (type fixnum ,cursor ,previous) (inline page-u32))
       (dotimes (,index ,entries)
         (let* ((,entry (page-u32 ,bytes (the fixnum (+ ,start 4 (* ,index 4)))))
                (,field (logand ,entry #x0fffffff))
                (,tag (ldb (byte 3 28) ,entry))
                (,first (if (or (= ,tag 1) (= ,tag 5))
                            (+ ,cursor (mod (- ,data ,cursor) 4))
                            ,cursor))
                (,end (+ (if (logbitp 31 ,entry) ,data ,cursor) ,field)))
           (unless (and (<= ,first ,end ,limit)
                        (case ,tag
                          (0 t)
                          (1 (and (<= (+ ,first 6) ,end)
                                  (= (page-u32 ,bytes (the fixnum ,first)) (ash (- ,end ,first) 2))))
                          ((2 3 4) (= ,first ,end))
                          (5 (/= ,flags 5))))
             (invalid-jsonb-container))
           (when (and (= ,flags 2) (< ,index ,count))
             (unless (and (zerop ,tag)
                          (or (zerop ,index) (jsonb-ordered-keys-p ,bytes ,previous ,first ,end)))
               (invalid-jsonb-container))
             (setf ,previous ,first))
           ,@body
           (setf ,cursor ,end)))
       (unless (= ,cursor ,limit) (invalid-jsonb-container)))))

(declaim (sb-ext:maybe-inline jsonb-check-packed-string jsonb-packed-number))

(defun jsonb-packed-number (bytes first end)
  "Read short, unscaled integers directly for JSONB comparisons and
extraction. The JEntry already bounds the datum. Four base-10000 digits
fit a fixnum, including low zero groups omitted by make_result_safe.
Keep scale and malformed-input handling in the regular Numeric decoder."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum first end) (inline page-u16))
  (let* ((header (page-u16 bytes (the fixnum (+ first 4))))
         (groups (1+ (logand header 3)))
         (start (+ first 6)))
    (if (and (= (logand header #xdffc) #x8000)
             (evenp (- end start))
             (<= (- end start) (* 2 groups)))
        (let ((number 0))
          (declare (type fixnum number))
          (dotimes (i groups)
            (let* ((pos (+ start (* 2 i)))
                   (digit (if (< pos end) (page-u16 bytes (the fixnum pos)) 0)))
              (unless (< digit 10000) (invalid-jsonb-container))
              (setf number (+ (* 10000 number) digit))))
          (if (logbitp 13 header) (- number) number))
        (sql-numeric-from-packed-payload bytes (+ first 4) end))))

(defun sql-jsonb-from-octets (bytes &optional (start 0) (end (length bytes)))
  "Decode one checked JsonbContainer span. No part of BYTES is retained."
  (check-type bytes (vector (unsigned-byte 8)))
  (unless (<= 0 start end (length bytes)) (invalid-jsonb-container))
  (let ((bytes (coerce bytes '(simple-array (unsigned-byte 8) (*)))))
    (declare (type (simple-array (unsigned-byte 8) (*)) bytes))
    (labels ((decode (start limit depth)
               (declare (type fixnum start limit depth))
               (multiple-value-bind (flags count entries data)
                   (jsonb-container-layout bytes start limit depth)
                 (let ((children (make-array entries)))
                   (do-jsonb-entries (i tag first end bytes start limit flags count entries data)
                     (setf (svref children i)
                           (case tag
                             (0 (when (position 0 bytes :start first :end end) (invalid-jsonb-container))
                              (handler-case (bytes->string bytes :start first :end end)
                                (error () (invalid-jsonb-container))))
                             (1 (jsonb-packed-number bytes first end))
                             (2 :json-false)
                             (3 :json-true)
                             (4 :json-null)
                             (5 (decode first end (1+ depth))))))
                   (case flags
                     (2 (cons :object
                              (loop for i below count collect (cons (svref children i) (svref children (+ count i))))))
                     (5 (svref children 0))
                     (t children))))))
      (make-sql-jsonb (decode start end 0)))))

(defstruct (jsonb-probe (:constructor make-jsonb-probe (kind &optional value child)))
  "A literal top-level existence test or a single containment path.
Strings are stored as octets. No field refers into a borrowed page."
  (kind nil :read-only t)
  (value nil :read-only t)
  (child nil :read-only t))

(defun jsonb-containment-probe (value)
  "Recognize paths with at most one required member per level. Keep the
ordinary JsonbDeepContains equivalent for branching patterns, where one
array element can witness more than one requirement."
  (cond ((jsonb-object-value-p value)
         (let ((pairs (cdr value)))
           (cond ((null pairs) (make-jsonb-probe :object))
                 ((null (cdr pairs))
                  (let ((child (jsonb-containment-probe (cdar pairs))))
                    (when child (make-jsonb-probe :object (string->bytes (caar pairs)) child)))))))
        ((jsonb-array-value-p value)
         (case (length value)
           (0 (make-jsonb-probe :array))
           (1 (let ((child (jsonb-containment-probe (aref value 0))))
                (when child (make-jsonb-probe :array nil child))))))
        ((stringp value) (make-jsonb-probe :string (string->bytes value)))
        (t (make-jsonb-probe :scalar value))))

(defun jsonb-predicate-probe (operator value)
  "Keep the match mask for ?| and ?& in one fixnum. NULL array elements
place no requirement on the document, including for the empty mask."
  (cond ((string= operator "@>")
         (let* ((right (sql-jsonb-value value))
                (probe (jsonb-containment-probe right)))
           (if (or (jsonb-object-value-p right) (jsonb-array-value-p right))
               probe
               (make-jsonb-probe :root nil probe))))
        ((string= operator "?") (make-jsonb-probe :any (vector (string->bytes value))))
        ((member operator '("?|" "?&") :test #'equal)
         (let ((keys (if (sql-array-p value) (sql-array-elements value) value)))
           (when (< (length keys) (integer-length most-positive-fixnum))
             (make-jsonb-probe (if (string= operator "?&") :all :any)
                               (coerce (loop for key across keys unless (eq key +null+) collect (string->bytes key))
                                       'simple-vector)))))))

(declaim (inline jsonb-key-matches-p jsonb-match-key-mask))

(defun jsonb-key-matches-p (key bytes first end)
  (declare (type (simple-array (unsigned-byte 8) (*)) key bytes)
           (type fixnum first end))
  (and (= (- end first) (length key))
       (loop for i fixnum from first below end for j fixnum from 0
             always (= (aref bytes i) (aref key j)))))

(defun jsonb-match-key-mask (mask keys bytes first end)
  (declare (type simple-vector keys)
           (type fixnum mask first end))
  (dotimes (i (length keys) mask)
    (when (jsonb-key-matches-p (svref keys i) bytes first end)
      (setf mask (logior mask (ash 1 i))))))

(defun jsonb-check-packed-string (bytes start end)
  "Validate unprojected strings too, including JSONB's prohibition of NUL."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end)
           (optimize (speed 3)))
  (loop for i fixnum from start below end
        for byte = (aref bytes i)
        do (when (zerop byte) (invalid-jsonb-container))
           (when (>= byte 128)
             (unless (and (%multibyte-utf8-span-valid-p bytes i end)
                          (not (position 0 bytes :start i :end end)))
               (invalid-jsonb-container))
             (return))))

(defun jsonb-probe-container (bytes start limit depth probe)
  "Check one container in storage order. Only top-level strings witness
existence. Object values follow all keys, so remember the matching index
until its value arrives. Continue validating after a match or a rejection.
A NIL probe means that the entire subtree is validation-only."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start limit depth)
           (inline jsonb-check-packed-string jsonb-packed-number)
           (optimize (speed 3)))
  (multiple-value-bind (flags count entries data)
      (jsonb-container-layout bytes start limit depth)
    (let* ((kind (and probe (jsonb-probe-kind probe)))
           (value (and probe (jsonb-probe-value probe)))
           (child (and probe (jsonb-probe-child probe)))
           (existence (member kind '(:any :all)))
           (object (and (= flags 2) (eq kind :object)))
           (array (or (and (= flags 4) (eq kind :array)) (and (/= flags 2) (eq kind :root))))
           (target -1)
           (matched (and (or object array) (null child)))
           (mask 0))
      (declare (type fixnum mask target))
      (do-jsonb-entries (i tag first end bytes start limit flags count entries data)
        (let* ((key (and (= flags 2) (< i count)))
               (test (and (not matched) (or array (= i target)) child)))
          (case tag
            (0
             (jsonb-check-packed-string bytes first end)
             (cond ((and existence (or key (/= flags 2)))
                    (setf mask (jsonb-match-key-mask mask value bytes first end)))
                   ((and object key child (jsonb-key-matches-p value bytes first end))
                    (setf target (+ count i)))
                   ((and test (eq (jsonb-probe-kind test) :string)
                         (jsonb-key-matches-p (jsonb-probe-value test) bytes first end))
                    (setf matched t))))
            (5
             (when (jsonb-probe-container bytes first end (1+ depth) test)
               (setf matched t)))
            (otherwise
             (let ((scalar (case tag
                             (1 (jsonb-packed-number bytes first end))
                             (2 :json-false)
                             (3 :json-true)
                             (4 :json-null))))
               (when (and test (eq (jsonb-probe-kind test) :scalar)
                          (jsonb-scalar-equal-p scalar (jsonb-probe-value test)))
                 (setf matched t)))))))
      (case kind
        (:any (plusp mask))
        (:all (= mask (1- (ash 1 (length value)))))
        (t matched)))))

(defun make-jsonb-span-test (operator value)
  "Recheck the original predicate on an uncompressed inline datum.
Never trust index tokens for key identity, nesting or numeric equality."
  (let ((probe (jsonb-predicate-probe operator value)))
    (when probe
      (lambda (bytes first end)
        (jsonb-probe-container bytes first end 0 probe)))))
