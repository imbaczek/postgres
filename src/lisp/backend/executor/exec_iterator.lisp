;;;; exec_iterator.lisp -- same-thread resumable rows and appendable replay storage.
(in-package #:pg)

;; Recursive entry points for node factories. Dispatch lives in exec_cursor.
(declaim (ftype (function (t t &optional t) *) make-physical-plan-iterator)
         (ftype (function (t t) *) make-count-input-iterator))

(defvar *sql-open-iterators* nil)

;; NEXT returns (values row present-p); a false PRESENT-P means exhaustion,
;; including when ROW itself can be NIL.  Exhaustion does not close the iterator:
;; its owner must close it on normal completion, early stop, or error.  CLOSE is
;; idempotent, releases the captured callbacks, and unregisters the iterator.
;; When dynamically bound, *SQL-OPEN-ITERATORS* tracks live iterators for cleanup.
(defstruct (sql-iterator (:constructor %make-sql-iterator))
  ;; Additional values are optional datum origins, TOAST slice context, and
  ;; source presence.  Presence NIL is unknown; #() is known empty.  Borrowed
  ;; carriers are immutable and must be copied when retained.
  ;; NIL NEXT-FUNCTION marks closing or closed. EOF alone leaves it present.
  next-function close-function release-function registry slot)

;; Portal owners retain the same registry across suspension and resume.
;; Like ResourceOwnerRemember, keep small sets in an array. Each iterator
;; knows its slot, so removal stays constant time even for wide plans.
(defstruct (sql-iterator-registry
            (:print-object
             (lambda (registry stream)
               (print-unreadable-object (registry stream :type t :identity t)))))
  (items (make-array 8 :initial-element nil) :type simple-vector)
  (count 0 :type fixnum))

(defun register-sql-iterator (registry iterator)
  "Retain ITERATOR in REGISTRY on its owner's thread until it closes."
  (let ((n (sql-iterator-registry-count registry))
        (items (sql-iterator-registry-items registry)))
    (when (= n (length items))
      (setf items (replace (make-array (* 2 n) :initial-element nil) items)
            (sql-iterator-registry-items registry) items))
    (sb-sys:without-interrupts
      (setf (svref items n) iterator
            (sql-iterator-registry iterator) registry
            (sql-iterator-slot iterator) n
            (sql-iterator-registry-count registry) (1+ n)))))

(defun unregister-sql-iterator (iterator)
  "Remove ITERATOR on its owner's thread under CLOSE-SQL-ITERATOR's interrupt mask.
Use its retained registry even when a nested query is active. Move the last
iterator into the vacated slot and update its slot index."
  (let ((registry (sql-iterator-registry iterator)))
    (when registry
      (let* ((items (sql-iterator-registry-items registry))
             (n (decf (sql-iterator-registry-count registry)))
             (tail (svref items n))
             (slot (sql-iterator-slot iterator)))
        (setf (svref items slot) tail
              (sql-iterator-slot tail) slot
              (svref items n) nil
              (sql-iterator-registry iterator) nil)))))

(defun open-sql-iterators (registry)
  "Snapshot before callbacks close other iterators and rearrange live slots."
  (loop with items = (sql-iterator-registry-items registry)
        for i below (sql-iterator-registry-count registry)
        collect (svref items i)))

(defun make-sql-iterator (next &optional close release)
  ;; RELEASE is for short ownership cleanup that must survive an interrupted
  ;; CLOSE.  It runs in the protected cleanup even if CLOSE signals an error;
  ;; page-handle release therefore belongs here rather than in CLOSE alone.
  (unless next (error "SQL iterator requires a pull function"))
  (let ((iterator (%make-sql-iterator :next-function next :close-function close
                                      :release-function release)))
    (when *sql-open-iterators* (register-sql-iterator *sql-open-iterators* iterator))
    iterator))

(declaim (inline sql-iterator-next-after-poll))

(defun sql-iterator-next-after-poll (iterator)
  "Forward a pull from a wrapper that already checked for interrupts."
  (let ((next (sql-iterator-next-function iterator)))
    (when next (funcall next))))

(defun sql-iterator-next (iterator)
  (check-for-interrupts)
  (sql-iterator-next-after-poll iterator))

(defun close-sql-iterator (iterator)
  (sb-sys:without-interrupts
    (when (and iterator (sql-iterator-next-function iterator))
      ;; Mark closed before a callback can recursively pull or close this iterator.
      (setf (sql-iterator-next-function iterator) nil)
      (unwind-protect
           (sb-sys:with-local-interrupts
             (when (sql-iterator-close-function iterator)
               (funcall (sql-iterator-close-function iterator))))
        (unwind-protect
             (when (sql-iterator-release-function iterator)
               (funcall (sql-iterator-release-function iterator)))
          (unregister-sql-iterator iterator)
          (setf (sql-iterator-close-function iterator) nil
                (sql-iterator-release-function iterator) nil)))))
  (values))

(defun map-sql-iterator (iterator callback)
  (loop
    (multiple-value-bind (row present origins toast-context presence) (sql-iterator-next iterator)
      (declare (ignore toast-context))
      (unless present (return))
      (let ((*query-row-origins* (and *datum-origin-capture* origins))
            (*query-row-presence* presence))
        (when (eq (funcall callback row) :stop) (return :stop))))))

(defun table-row-presence (identity table &optional through-parent)
  "Source IDs are positive fixnums. Put a leaf OID in a disjoint range
beside its source so joins, subplans and spill replay retain both."
  (if (and table (or through-parent (pg-class-partition-bound table)))
      (vector identity (- (pg-class-oid table)))
      (vector identity)))

(defun combine-query-row-presence (left right)
  (when (and (simple-vector-p left) (simple-vector-p right))
    (concatenate 'simple-vector left right)))

(defun make-source-presence-iterator (input relation)
  ;; A CTE, derived table, or worktable is a new source: discard inner source
  ;; identities and report the identity of this scan for every produced row.
  (let ((presence (vector (ensure-select-source-identity relation))))
    (make-sql-iterator
     (lambda ()
       (multiple-value-bind (row present origins) (sql-iterator-next input)
         (values row present origins nil (and present presence))))
     (lambda () (close-sql-iterator input)))))

(defun cached-query-row-presence (left right cache)
  "Reuse the last immutable source identity vector, including across spill replay."
  (when (and (simple-vector-p left) (simple-vector-p right))
    (let ((previous (car cache))
          (split (length left)))
      (if (and previous
               (= (length previous) (+ split (length right)))
               (loop for i below split always (eql (svref left i) (svref previous i)))
               (loop for i below (length right)
                     always (eql (svref right i) (svref previous (+ split i)))))
          previous
          (setf (car cache) (combine-query-row-presence left right))))))
