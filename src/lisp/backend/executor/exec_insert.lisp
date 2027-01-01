;;;; exec_insert.lisp -- INSERT with NOT NULL and unique-index enforcement.

(in-package #:pg)

(defun check-not-null (values columns)
  (loop for i from 0 below (length columns)
        for col = (aref columns i)
        when (and (pg-column-notnull col)
                  (eq (aref values i) +null+))
          do (ereport "23502"
                      "null value in column \"~a\" violates not-null constraint"
                      (pg-column-name col))))

(defvar *dml-column-defaults* nil)

(defun insert-column-default (column)
  (cond ((pg-column-default-expression column)
         (eval-expr (pg-column-default-expression column) #()))
        ((pg-column-default-sequence-name column)
         (sequence-nextval (pg-column-default-sequence-name column)))
        (t +null+)))

(defun unique-xid-conflict-status (xmin xmax my-xid)
  "Classify a version for uniqueness, checking the common committed case first.
A concurrent commit after the first status read can cause a harmless retry."
  (cond ((and my-xid (= xmin my-xid))
         (if (= xmax my-xid) :free :violation))
        ((not (xid-committed-p xmin))
         (if (xid-aborted-p xmin) :free (cons :wait xmin)))
        ((zerop xmax) :violation)
        ((and my-xid (= xmax my-xid)) :free)
        ((xid-committed-p xmax) :free)
        ((xid-in-progress-p xmax) (cons :wait xmax))
        ;; The deleting transaction may have committed between probes.
        ((xid-committed-p xmax) :free)
        (t :violation)))

(defun unique-conflict-status (tuple my-xid)
  (unique-xid-conflict-status (htup-xmin tuple) (htup-xmax tuple) my-xid))

(defun key-has-null-p (values)
  (some (lambda (v) (eq v +null+)) values))

(defun index-key-requires-uniqueness-check-p (index values &optional (unique (pg-index-unique-p index)))
  (and unique
       (or (pg-index-nulls-not-distinct-p index) (not (key-has-null-p values)))))

(defun check-unique-indexes (table indexes values exclude-tid expression-keys)
  "Return :ok, (:violation . index-name), or (:wait . xid).
Also return an alist of indexes and their unambiguous insertion leaf blocks.
The caller holds the writer lock for each unique index in INDEXES."
  (let ((leaves nil)
        (wait nil)
        (violation nil)
        (my-xid (backend-xid *backend*)))
    (dolist (idx indexes)
      (when (pg-index-unique-p idx)
        (let ((vals (index-row-key-values idx values expression-keys)))
          (when (and vals (index-key-requires-uniqueness-check-p idx vals t))
            (multiple-value-bind (matched leaf)
                (call-with-btree-equal-tid-probe-unlocked
                 (pg-index-relfilenode idx)
                 (lambda (probe)
                   (funcall probe (encode-index-key vals (index-types idx table))
                            (lambda (block offset)
                              (unless (and exclude-tid
                                           (= block (car exclude-tid)) (= offset (cdr exclude-tid)))
                                (multiple-value-bind (xmin xmax)
                                    (heapam-get-tuple-xids (pg-class-relfilenode table) block offset)
                                  (when xmin
                                    (let ((status (unique-xid-conflict-status xmin xmax my-xid)))
                                      (cond ((eq status :violation)
                                             (setf violation (pg-index-name idx)))
                                            ((not (eq status :free))
                                             (setf wait (cdr status))))))))
                              ;; Preserve the last wait and violation seen in index order.
                              nil))))
              (declare (ignore matched))
              (when leaf (push (cons idx leaf) leaves)))))))
    (values (cond (violation (cons :violation violation))
                  (wait (cons :wait wait))
                  (t :ok))
            leaves)))

(defun capture-insert-indexes (table)
  "Capture ordinary indexes, their lock nodes, and owned TOAST identity.
Release the catalog lock before acquiring the sorted B-tree leases.
The caller rechecks both the ready set and TOAST after acquiring them."
  (with-catalog-read-lock
    (let* ((indexes (table-indexes table nil #'pg-index-ready-p))
           (toast (pg-class-toast table))
           (toast-nodes (toast-storage-nodes toast)))
      (values indexes
              (append (mapcar #'pg-index-relfilenode indexes)
                      (rest toast-nodes))
              toast toast-nodes))))

(defun insert-indexes-current-p (table indexes &key (toast nil check-toast-p) toast-nodes (inline-toast-p t))
  "Revalidate the target after locking the proposed indexes. Concurrent
builds can publish a new ready set during lock acquisition. If readiness
changes later, validation drains this admitted writer before taking its
reference snapshot."
  (with-catalog-read-lock
    (ensure-current-table table)
    (when (and check-toast-p
               (not (toast-storage-current-p table toast toast-nodes)))
      (ereport "0A000" "TOAST storage changed during INSERT"))
    (and (or inline-toast-p (null (pg-class-toast table)))
         (equal indexes (table-indexes table nil #'pg-index-ready-p)))))

(defun lossy-index-row-value (index row)
  "Single-column methods consume the logical column, including SQL NULL.
B-tree key encoding would lose the type-specific values needed by the method."
  (aref row (1- (first (pg-index-columns index)))))

(defun insert-index-row-unlocked (index table row physical expression-keys leaves block off)
  (if (btree-index-p index)
      (let ((key-values (index-row-key-values index row expression-keys)))
        (when key-values
          (btree-insert-unlocked (pg-index-relfilenode index)
                                 (index-row-storage-key index table key-values row physical)
                                 block off (cdr (assoc index leaves :test #'eq)))))
      (funcall (index-am-insert (index-access-method (pg-index-method index)))
               index (lossy-index-row-value index row) block off)))

(defun insert-tuple-with-unique (table values &key exclude-tid on-success publication-kind resolve-arbiters before-check
                                                toast-reuse compressed-reuse command-id)
  "Insert logical VALUES, externalizing them only after uniqueness succeeds.
Use logical index keys and a physical heap tuple. The sorted index leases
cover arbitration through index insertion. RESOLVE-ARBITERS runs before
taking leases. BEFORE-CHECK can claim a tuple or request a transaction
wait under the leases. Drop every lease before a
wait or a new catalog snapshot. ON-SUCCESS can link a claimed predecessor."
  (let* ((xid (get-current-xid))
         (relfilenode (pg-class-relfilenode table))
         (*relation-acquisition-deadlock-check-at* :unarmed))
    (detach-select-index-scans)
    (register-relation-writer relfilenode xid)
    (let ((capture (and publication-kind (logical-capture-xid-needed-p xid))))
      (flet ((publish (indexes expression-keys toast leaves)
               (let* ((columns (pg-class-columns table))
                      (cid (or command-id (backend-command-id *backend*)))
                      (physical (toast-externalize-tuple-unlocked
                                 toast values columns xid cid toast-reuse compressed-reuse)))
                 (with-dml-publication-lock (capture)
                   (multiple-value-bind (block off)
                       (heapam-insert relfilenode columns physical xid cid :maintenance-p t)
                     (dolist (idx indexes)
                       (insert-index-row-unlocked idx table values physical expression-keys leaves block off))
                     (when on-success (funcall on-success block off))
                     (return-from insert-tuple-with-unique
                       (values block off
                               (when capture
                                 (logical-capture-publications (list table) publication-kind)))))))))
        (loop
          (multiple-value-bind (indexes nodes toast toast-nodes) (capture-insert-indexes table)
            (let* ((expression-keys (prepare-expression-index-row-keys indexes values))
                   (arbiters (when resolve-arbiters (funcall resolve-arbiters indexes))))
              (loop
                (let ((wait-xid nil))
                  (with-btree-relation-locks (nodes)
                    (unless (insert-indexes-current-p table indexes :toast toast :toast-nodes toast-nodes)
                      (return))
                    (multiple-value-bind (action payload)
                        (when before-check (funcall before-check indexes expression-keys arbiters))
                      (when (eq action :conflict)
                        (return-from insert-tuple-with-unique
                          (values nil nil nil :conflict payload)))
                      (multiple-value-bind (check leaves)
                          (if (eq action :wait)
                              (cons :wait payload)
                              (check-unique-indexes table indexes values exclude-tid expression-keys))
                        (cond
                          ((eq check :ok)
                           (publish indexes expression-keys toast leaves))
                          ((eq (car check) :violation)
                           (ereport "23505" "duplicate key value violates unique constraint \"~a\"" (cdr check)))
                          (t (setf wait-xid (cdr check)))))))
                  (wait-for-xid wait-xid :recheck-on-wakeup-p t))))))))))

(defun literal-insert-batch-index-p (index)
  "Recognize index keys that can be prepared before earlier rows publish.
Use the DML integer qualification proof for partial indexes. Exact native
unary calls have no side effects and can be replayed on an arithmetic error."
  (labels ((positive-literal-p (form)
             (let ((value (if (and (eq (first form) :cast)
                                   (member (expr-type form) '(:int2 :int4 :int8)))
                              (second form)
                              form)))
               (and (eq (first value) :const)
                    (typep (second value) '(integer 1 32767)))))
           (mod-key-p (form)
             (and (consp form) (eq (first form) :binop) (equal (second form) "%")
                  (eq (first (third form)) :col)
                  (member (expr-type (third form)) '(:int2 :int4 :int8))
                  (positive-literal-p (fourth form)))))
    (and (batch-integer-qualification-p (pg-index-predicate index))
         (every (lambda (key) (or (integerp key) (mod-key-p key) (native-unary-integer-column key)))
                (index-key-specifications index)))))


(defun literal-insert-replayable-error-p (condition)
  "A speculative literal batch can replay ordinary errors in row order."
  (and (not (fatal-error-p condition))
       (string= (pg-error-severity condition) "ERROR")
       (not (string= (pg-error-sqlstate condition) "57014"))))


(defun prepare-insert-batch-index-keys (table indexes prepared)
  "Prepare keys and uniqueness flags in row-major order before any heap write.
A NIL key marks a row outside a partial index. Predicate evaluation precedes
key evaluation, so excluded rows cannot signal key errors. Return NIL for
the entire matrix to replay a rejected chunk."
  (handler-case
      (when prepared
        (let* ((size (* (length prepared) (length indexes)))
               (keys (make-array size :initial-element nil))
               (uniqueness-checks (make-array size :element-type 'bit :initial-element 0))
               (key-offset 0))
          (loop for (row) in prepared
                do (dolist (index indexes)
                     (cond
                       ((not (btree-index-p index))
                        (setf (svref keys key-offset) (lossy-index-row-value index row)))
                       ((index-tuple-qualifies-p index row)
                        (let* ((values (evaluate-index-key index row))
                               (key (index-row-storage-key index table values row)))
                          (when (or (btree-segmented-payload key)
                                    (not (btree-singleton-entry-fits-p key)))
                            (return-from prepare-insert-batch-index-keys nil))
                          (setf (svref keys key-offset) key)
                          (when (index-key-requires-uniqueness-check-p index values)
                            (setf (sbit uniqueness-checks key-offset) 1)))))
                     (incf key-offset)))
          (values keys uniqueness-checks)))
    (pg-error (condition)
      (unless (literal-insert-replayable-error-p condition)
        (error condition))
      nil)))

(defun literal-insert-unique-range-empty-p (index index-position index-count keys uniqueness-checks)
  "Prove that the applicable unique keys increase and their physical range is empty.
Any existing TID requires the normal scalar conflict and transaction-wait checks."
  (let ((first nil)
        (last nil))
    (loop for key-offset from index-position below (length keys) by index-count
          when (= (sbit uniqueness-checks key-offset) 1)
            do (let ((key (btree-logical-key (svref keys key-offset))))
                 (when (and last (not (key< last key)))
                   (return-from literal-insert-unique-range-empty-p nil))
                 (unless first (setf first key))
                 (setf last key)))
    (or (null first)
        (let ((node (pg-index-relfilenode index))
              (lower (make-btree-scan-bound :prefix first)))
          (or (btree-right-edge-below-bound-p node lower)
              (not (btree-scan-next-tid
                    (open-btree-scan-cursor-unlocked node lower
                                                     (make-btree-scan-bound :prefix last)))))))))


(defun insert-batch-unique-keys-free-p (index index-position index-count keys uniqueness-checks &optional candidates try-groups-p)
  "Prove that a prepared chunk needs no scalar uniqueness checks.
The caller holds the index writer lock. Check only keys marked for uniqueness.
INSERT first tries an empty range. UPDATE usually retains its keys, so
probe them directly and keep the leaf hints even for a move to an empty
range. Check only logical comparison bytes. Equal keys can carry
different return tuples. For UPDATE, ignore only the current row's own TID.
A repeated key or any other physical match requires scalar replay in
input order for visibility, waits and errors.
Individual probes return a second value of leaf hints in row order. Skipped
or ambiguous probes leave NIL slots. The empty-range shortcut returns no
hint vector. For a single full index on INSERT, TRY-GROUPS-P permits
returning a grouped proof as the third value instead of individual hints.
Hints expire on a split or release of the index writer lock."
  (or (if candidates
          (loop for i from index-position below (length keys) by index-count
                never (= 1 (sbit uniqueness-checks i)))
          (literal-insert-unique-range-empty-p index index-position index-count keys uniqueness-checks))
      (when (and try-groups-p (not (index-stores-tuple-p index)) (not (find 0 uniqueness-checks)))
        (let ((groups (btree-probe-insert-groups (pg-index-relfilenode index) keys)))
          (when groups (return-from insert-batch-unique-keys-free-p (values t nil groups)))))
      (let* ((rows (truncate (length keys) index-count))
             ;; SBCL's general EQUALP hash visits each octet as a number.
             ;; Hash the encoded span directly. EQUALP resolves collisions.
             (seen (make-hash-table :test #'equalp :size rows :hash-function #'wal-crc32))
             (leaves (make-array rows :initial-element nil)))
        (call-with-btree-equal-tid-probe-unlocked
         (pg-index-relfilenode index)
         (lambda (probe)
           (loop for i from index-position below (length keys) by index-count
                 for row from 0
                 for candidate = (pop candidates)
                 when (= (sbit uniqueness-checks i) 1)
                   do (let ((key (btree-logical-key (svref keys i))))
                        (when (gethash key seen) (return nil))
                        (multiple-value-bind (found leaf) (funcall probe key
                                                                   (if candidate
                                                                       (lambda (block offnum)
                                                                         (not (and (= block (htup-block candidate))
                                                                                   (= offnum (htup-offnum candidate)))))
                                                                       (constantly t)))
                          (when found (return nil))
                          (setf (svref leaves row) leaf))
                        (setf (gethash key seen) t))
                 finally (return (values t leaves))))))))


(defun compact-partial-index-batch (route keys position stride tids)
  "Return the qualifying heap TIDs, packing their keys and probe hints in order.
Only this index's column may move. Other indexes still need the original
heap row positions and UPDATE probes need them until all checks finish."
  (let ((leaves (btree-insert-route-checked-leaves route)))
    (loop with target = position
          with kept = 0
          for tid in tids
          for row from 0
          for source from position by stride
          for key = (svref keys source)
          when key
            collect tid
            and do (setf (svref keys target) key)
                   (when leaves (setf (svref leaves kept) (svref leaves row)))
                   (incf target stride)
                   (incf kept))))


(defun publish-indexed-insert-batch (table relfilenode xid indexes prepared &key branch-scratch branch-scratches inline-toast-p update-candidates group-leaves-p)
  "Publish the heap batch, then each index under its writer lease.
GROUP-LEAVES-P lets large literal batches reuse leaf positions
of a single fully checked unique index to group plain writes by leaf.
All other index writes follow input order. The second value tells the
literal caller whether every key had an unambiguous leaf. It conveys no page addresses across lease releases.
INLINE-TOAST-P permits an owned TOAST relation after the caller has checked
that each physical tuple fits inline and contains no TOAST pointers or compressed values.
BRANCH-SCRATCHES supplies statement-owned buffers in INDEXES order.
UPDATE-CANDIDATES supplies the old versions in exactly the same order as PREPARED.
All uniqueness checks run before any write. The scalar replay may wait only after
the locks held here have been released."
  (multiple-value-bind (keys uniqueness-checks) (prepare-insert-batch-index-keys table indexes prepared)
    (let ((*relation-acquisition-deadlock-check-at* :unarmed))
      (when keys
        (detach-select-index-scans)
        (let ((nodes (mapcar #'pg-index-relfilenode indexes))
              (index-count (length indexes)))
          (with-btree-relation-locks (nodes)
            (when (insert-indexes-current-p table indexes :inline-toast-p inline-toast-p)
              (let* ((single-p (and (= index-count 1) (null update-candidates)
                                    (null (pg-index-predicate (car indexes)))))
                     (groups nil)
                     (routes
                       (loop for index in indexes for position from 0
                             collect
                             (multiple-value-bind (free-p leaves proof)
                                 (if (pg-index-unique-p index)
                                     (insert-batch-unique-keys-free-p
                                      index position index-count keys uniqueness-checks update-candidates
                                      (and group-leaves-p single-p))
                                     t)
                               (unless free-p (return-from publish-indexed-insert-batch nil))
                               (setf groups proof)
                               (make-btree-insert-route :checked-leaves leaves))))
                     (groupable (or (not (null groups))
                                    (and single-p
                                         (let ((leaves (btree-insert-route-checked-leaves (car routes))))
                                           (and leaves (every #'identity leaves))))))
                     (tuples (mapcar #'second prepared))
                     (tids (if update-candidates
                               (heapam-update-page-candidates relfilenode update-candidates tuples xid
                                                              (backend-command-id *backend*))
                               (heapam-insert-formed-tuples relfilenode tuples xid))))
                (unless tids (return-from publish-indexed-insert-batch nil))
                (loop for node in nodes for route in routes for index in indexes for position from 0
                      for scratches = branch-scratches then (cdr scratches)
                      for entries = (if (pg-index-predicate index)
                                        (compact-partial-index-batch route keys position index-count tids)
                                        tids)
                      for scratch = (or (car scratches) branch-scratch)
                      do (cond ((not (btree-index-p index))
                                (funcall (index-am-insert-batch (index-access-method (pg-index-method index)))
                                         index keys position index-count entries))
                               (groups (btree-insert-checked-groups node groups keys entries scratch))
                               (t (btree-insert-batch-unlocked node route keys position index-count entries scratch))))
                (values tids groupable)))))))))
