;;;; Bind scalar heap readers and evaluate integer filters before deforming tuples.

(in-package #:pg)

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
