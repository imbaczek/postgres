;;;; exec_foreign_keys.lisp -- Foreign-key planning and enforcement.

(in-package #:pg)

(defun resolve-attnums (table names)
  (mapcar (lambda (n)
            (pg-column-attnum (resolve-column-or-error table n)))
          names))

(defun resolve-foreign-key-target (table names &optional (indexes (table-indexes table)))
  "Return the referenced attnums in SQL order and the supporting unique index.
An omitted column list uses the primary key's order."
  (let ((attnums (and names (resolve-attnums table names))))
    (when (and attnums (/= (length attnums) (length (remove-duplicates attnums))))
      (ereport "42830" "foreign key referenced-columns list must not contain duplicates"))
    (let ((index
            (find-if (lambda (candidate)
                       (and (pg-index-live-p candidate)
                            (pg-index-ready-p candidate)
                            (pg-index-valid-p candidate)
                            (pg-index-unique-p candidate)
                            (not (index-has-expressions-p candidate))
                            (if attnums
                                (let ((keys (pg-index-columns candidate)))
                                  (and (= (length keys) (length attnums))
                                       (subsetp attnums keys :test #'eql)))
                                (pg-index-primary-p candidate))))
                     indexes)))
      (unless index
        (if names
            (ereport "42830" "there is no unique constraint matching given keys for referenced table ~s"
                     (pg-class-name table))
            (ereport "42830" "there is no primary key for referenced table ~s" (pg-class-name table))))
      (values (or attnums (copy-list (pg-index-columns index))) index))))

(defun cook-foreign-key (child parent definition oid &optional (parent-indexes (table-indexes parent)))
  "Bind a parsed constraint to the target index and to physical attribute identities."
  (let* ((names (getf definition :columns))
         (columns (resolve-attnums child names))
         (base (format nil "~a_~{~a~^_~}_fkey" (pg-class-name child) names))
         (name (or (getf definition :name)
                   (loop for suffix from 0
                         for candidate = (if (zerop suffix) base (format nil "~a~d" base suffix))
                         unless (table-constraint-name-used-p child candidate) return candidate))))
    (when (table-constraint-name-used-p child name)
      (ereport "42710" "constraint ~a for relation ~a already exists" name (pg-class-name child)))
    (multiple-value-bind (targets index)
        (resolve-foreign-key-target parent (getf definition :referenced-columns) parent-indexes)
      (unless (= (length columns) (length targets))
        (ereport "42830" "number of referencing and referenced columns for foreign key disagree"))
      (loop for child-slot in columns
            for parent-slot in targets
            for child-type = (pg-column-type (aref (pg-class-columns child) (1- child-slot)))
            for parent-type = (pg-column-type (aref (pg-class-columns parent) (1- parent-slot)))
            unless (or (eq child-type parent-type)
                       (and (member child-type '(:int2 :int4 :int8))
                            (member parent-type '(:int2 :int4 :int8)))
                       (and (member child-type '(:text :varchar))
                            (member parent-type '(:text :varchar))))
              do (ereport "42804" "foreign key constraint ~a cannot match ~a to ~a"
                          name child-type parent-type))
      (make-pg-foreign-key :oid oid :name name :columns columns :referenced-columns targets
                           :referenced-table-oid (pg-class-oid parent)
                           :referenced-index-oid (pg-index-oid index)
                           :update-action (getf definition :update-action :no-action)
                           :delete-action (getf definition :delete-action :no-action)
                           :match-type (getf definition :match-type :simple)
                           :deferrable-p (getf definition :deferrable)
                           :initially-deferred-p (getf definition :initially-deferred)
                           :validated-p (not (getf definition :not-valid))))))

(defstruct child-foreign-key-probe
  constraint parent index slots types)

(defun prepare-child-foreign-key-probe (constraint parent index)
  "Map child row slots to the referenced index's physical key order."
  (let ((child-columns (pg-foreign-key-columns constraint))
        (parent-columns (pg-foreign-key-referenced-columns constraint)))
    (make-child-foreign-key-probe
     :constraint constraint :parent parent :index index
     :slots (mapcar (lambda (attnum)
                      (1- (nth (position attnum parent-columns :test #'eql) child-columns)))
                    (pg-index-columns index))
     :types (index-types index parent))))

(defun prepare-child-foreign-key-probes (child)
  "Resolve the counterpart descriptors after the statement has admitted them."
  (when (pg-class-foreign-keys child)
    (with-write-lock
      (loop for constraint in (pg-class-foreign-keys child)
            for parent = (find-table-by-oid (pg-foreign-key-referenced-table-oid constraint))
            for index = (find-index-by-oid (pg-foreign-key-referenced-index-oid constraint))
            collect (prepare-child-foreign-key-probe constraint parent index)))))

(defun child-foreign-key-integer-overflow-p (value type)
  (case type
    (:int2 (not (typep value '(signed-byte 16))))
    (:int4 (not (typep value '(signed-byte 32))))
    (:int8 (not (typep value '(signed-byte 64))))))

(defun encode-child-foreign-key (probe row &optional varlena columns)
  "Encode ROW in the referenced index's domain, or return a reason it has no key."
  (let ((slots (child-foreign-key-probe-slots probe))
        (types (child-foreign-key-probe-types probe)))
    (when (and slots (null (rest slots)))
      (let* ((slot (first slots))
             (value (aref row slot))
             (type (first types)))
        (return-from encode-child-foreign-key
          (cond ((eq value +null+) (values nil :null))
                ((child-foreign-key-integer-overflow-p value type) (values nil :out-of-range))
                (t (values
                    (or (and varlena (stringp value)
                             (member type '(:text :varchar))
                             (member (pg-column-type (aref columns slot)) '(:text :varchar))
                             (encode-index-inline-text-key (aref varlena slot)))
                        (encode-index-key (list value) types))
                    :key)))))))
  (let* ((values (mapcar (lambda (slot) (aref row slot)) (child-foreign-key-probe-slots probe)))
         (types (child-foreign-key-probe-types probe))
         (nulls (count +null+ values :test #'eq)))
    (cond ((plusp nulls)
           (values nil (if (and (< nulls (length values))
                                (eq :full (pg-foreign-key-match-type
                                           (child-foreign-key-probe-constraint probe))))
                           :mixed-null
                           :null)))
          ((loop for value in values for type in types
                   thereis (child-foreign-key-integer-overflow-p value type))
           (values nil :out-of-range))
          (t (values (encode-index-key values types) :key)))))

(defun foreign-key-child-index-key (constraint parent index row)
  "Encode one child key when no prepared probe is available."
  (encode-child-foreign-key (prepare-child-foreign-key-probe constraint parent index) row))

(defun foreign-key-parent-visible-p (parent index key snapshot &optional probe read-parent-page)
  "Probe the referenced index for a parent visible to SNAPSHOT."
  (let ((node (pg-class-relfilenode parent)))
    (flet ((visible (block offnum)
             (check-for-interrupts)
             (if read-parent-page
                 (heapam-page-tid-visible-p (funcall read-parent-page block) offnum snapshot)
                 (heapam-tid-visible-p node block offnum snapshot))))
      (declare (dynamic-extent #'visible))
      (if probe
          (funcall probe key #'visible)
          (btree-some-equal-tid (pg-index-relfilenode index) key #'visible)))))

(defun check-foreign-key-parent (child parent constraint index key latest retained &optional probe read-parent-page)
  "Probe under already acquired key grants and the statement's check horizons."
  (let ((has-parent (foreign-key-parent-visible-p parent index key latest probe read-parent-page)))
    (when retained
      (let ((previously-visible (foreign-key-parent-visible-p parent index key retained probe read-parent-page)))
        (when (and previously-visible (not has-parent))
          (ereport "40001" "could not serialize access due to concurrent update"))
        (setf has-parent (and has-parent previously-visible))))
    (unless has-parent
      (ereport "23503" "insert or update on table ~s violates foreign key constraint ~s"
               (pg-class-name child) (pg-foreign-key-name constraint)))))

(defun lock-foreign-key-child-references (child probes row tid &optional old-row old-own-p varlena)
  "Hold new non-null child references before probing at statement end."
  (loop for probe in probes
        for constraint = (child-foreign-key-probe-constraint probe)
        unless (and old-row (not (and old-own-p (foreign-key-deferred-p constraint)))
                    (loop for slot in (child-foreign-key-probe-slots probe)
                          for before = (aref old-row slot)
                          for after = (aref row slot)
                          always (or (eql before after) (true-p (sql-compare "=" before after)))))
          append
          (let ((parent (child-foreign-key-probe-parent probe))
                (index (child-foreign-key-probe-index probe)))
            (multiple-value-bind (key status) (encode-child-foreign-key probe row varlena (pg-class-columns child))
              (ecase status
                (:null nil)
                (:key
                 (let ((grant (acquire-referenced-key-lock (pg-index-oid index) key :shared)))
                   (list (list parent constraint index key tid grant))))
                ((:mixed-null :out-of-range)
                 (cond ((foreign-key-deferred-p constraint)
                        (list (list parent constraint index status tid)))
                       ((eq status :mixed-null)
                        (ereport "23503" "MATCH FULL does not allow mixing null and nonnull key values"))
                       (t
                        (ereport "23503" "insert or update on table ~s violates foreign key constraint ~s"
                                 (pg-class-name child) (pg-foreign-key-name constraint))))))))))

(defun foreign-key-deferred-p (constraint)
  (when (pg-foreign-key-deferrable-p constraint)
    (let* ((modes (backend-foreign-key-constraint-modes *backend*))
           (override (or (assoc (pg-foreign-key-oid constraint) modes)
                         (assoc :all modes))))
      (if override (eq (cdr override) :deferred)
          (pg-foreign-key-initially-deferred-p constraint)))))

(defun queue-deferred-foreign-key-check (child parent constraint index key &optional child-tid)
  (push (list child parent constraint index key child-tid)
        (backend-deferred-foreign-key-checks *backend*)))

(defun foreign-key-queued-child-visible-p (child identity snapshot)
  "Check only the inserted version that queued the child-side event."
  (destructuring-bind (block off cid) identity
    (let ((tuple (heapam-get-tuple (pg-class-relfilenode child) block off (pg-class-columns child))))
      (and tuple (eql (htup-xmin tuple) (backend-xid *backend*))
           (htup-visible-p tuple snapshot)
           (eql cid (htup-cid tuple))))))

(defun check-deferred-foreign-key-event (event latest retained)
  (destructuring-bind (child parent constraint index key child-tid) event
    (when (if child-tid
              (foreign-key-queued-child-visible-p child child-tid latest)
              (foreign-key-child-visible-p child parent constraint index key latest))
      (let* ((latest-parent (and (not (symbolp key))
                                 (foreign-key-parent-visible-p parent index key latest)))
             (retained-parent (and retained child-tid (not (symbolp key))
                                   (foreign-key-parent-visible-p parent index key retained))))
        (when (and retained
                   (if child-tid
                       (and retained-parent (not latest-parent))
                       (and (not latest-parent)
                            (not (foreign-key-child-visible-p child parent constraint index key retained)))))
          (ereport "40001" "could not serialize access due to concurrent update"))
        (unless (and latest-parent (or (null retained) (null child-tid) retained-parent))
          (let ((name (with-write-lock
                        (let* ((table (find-table-by-oid (pg-class-oid child)))
                               (current (when table
                                          (find (pg-foreign-key-oid constraint)
                                                (pg-class-foreign-keys table)
                                                :key #'pg-foreign-key-oid))))
                          (pg-foreign-key-name (or current constraint))))))
            (ereport "23503" "foreign key constraint ~s on table ~s has no referenced row in ~s"
                     name (pg-class-name child) (pg-class-name parent))))))))

(defmacro with-fresh-foreign-key-snapshot ((snapshot command-id) &body body)
  "Read the current visibility horizon at COMMAND-ID, with registered cleanup."
  (let ((registration (gensym "REGISTRATION-")))
    `(with-statement-snapshot
         (,snapshot (lambda (,registration) (make-snapshot ,command-id :register ,registration)))
       ,@body)))

(defun run-deferred-foreign-key-checks (&optional constraint-oids)
  "Check surviving references for selected constraints, or all pending checks."
  (let* ((cid (1+ (backend-command-id *backend*)))
         (base (backend-transaction-snapshot *backend*))
         (retained (when (and base (member (backend-isolation-level *backend*) '(:repeatable-read :serializable)))
                     (copy-snapshot base)))
         (remaining nil))
    (when retained (setf (snapshot-curcid retained) cid))
    (with-fresh-foreign-key-snapshot (latest cid)
      (dolist (event (backend-deferred-foreign-key-checks *backend*))
        (if (or (null constraint-oids) (member (pg-foreign-key-oid (third event)) constraint-oids))
            (check-deferred-foreign-key-event event latest retained)
            (push event remaining))))
    (setf (backend-deferred-foreign-key-checks *backend*) (nreverse remaining)))
  (values))

(defun foreign-key-mode-targets (names mode)
  "Resolve all visible foreign key constraints with each requested name."
  (let ((matches (make-hash-table :test #'equal)))
    (with-write-lock
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (dolist (constraint (pg-class-foreign-keys table))
           (when (member (pg-foreign-key-name constraint) names :test #'string=)
             (push constraint (gethash (pg-foreign-key-name constraint) matches)))))
       (current-database) :table))
    (loop for name in names
          for constraints = (gethash name matches)
          unless constraints do (ereport "42704" "constraint ~s does not exist" name)
            append (loop for constraint in constraints
                         when (and (eq :deferred mode) (not (pg-foreign-key-deferrable-p constraint)))
                           do (ereport "42809" "constraint ~s is not deferrable" name)
                         collect (pg-foreign-key-oid constraint)))))

(defun exec-set-constraints (stream ast)
  "Change transaction-local timing, first checking events made immediate."
  (let* ((names (getf ast :names))
         (mode (getf ast :mode))
         (targets (when names (foreign-key-mode-targets names mode))))
    (when (and (eq mode :immediate) (backend-deferred-foreign-key-checks *backend*))
      (run-deferred-foreign-key-checks targets))
    (if names
        (dolist (oid targets)
          (push (cons oid mode) (backend-foreign-key-constraint-modes *backend*)))
        (setf (backend-foreign-key-constraint-modes *backend*) (list (cons :all mode)))))
  (send-command-complete stream "SET CONSTRAINTS"))

(defun check-foreign-key-child-references (child references)
  "Check immediate references under one fresh snapshot after acquiring all key grants."
  (when references
    (let ((checked nil))
      (labels ((check-reference (reference latest retained probe read-parent-page)
                 (destructuring-bind (parent constraint index key tid &optional grant) reference
                   (cond ((foreign-key-deferred-p constraint)
                          (queue-deferred-foreign-key-check child parent constraint index key tid))
                         ((not (and grant (gethash grant checked)))
                          ;; A grant identifies an index and canonical key.
                          ;; Immediate probes share the same visibility horizons.
                          (check-foreign-key-parent child parent constraint index key latest retained probe
                                                    read-parent-page)
                          (when grant (setf (gethash grant checked) t))))))
               (check-references (latest retained)
                 (loop with pending = references
                       while pending
                       for index = (third (first pending))
                       do (if (and (rest pending) (eq index (third (second pending))))
                              (call-with-btree-equal-tid-probe
                               (pg-index-relfilenode index)
                               (lambda (probe)
                                 ;; The registered snapshots protect heap versions and
                                 ;; the index lease prevents TID reuse in this chunk.
                                 (call-with-buf-read-page-cache
                                  (pg-class-relfilenode (first (first pending)))
                                  (lambda (read-parent-page)
                                    ;; Yield the lease between chunks during large COPY.
                                    (loop repeat 64
                                          while (and pending (eq index (third (first pending))))
                                          do (check-reference (pop pending) latest retained
                                                              probe read-parent-page))))))
                              (check-reference (pop pending) latest retained nil nil)))))
        (if (every (lambda (reference) (foreign-key-deferred-p (second reference))) references)
            (dolist (reference references) (check-reference reference nil nil nil nil))
            (let ((cid (1+ (backend-command-id *backend*)))
                  (retained
                    (when (member (backend-isolation-level *backend*) '(:repeatable-read :serializable))
                      (copy-snapshot *current-snapshot*))))
              (setf checked (make-hash-table :test #'eq))
              (when retained (setf (snapshot-curcid retained) cid))
              (with-fresh-foreign-key-snapshot (latest cid)
                (check-references latest retained))))))))

(defun referencing-foreign-keys-locked (parent)
  "Read child constraints in the current catalog view while holding the write lock."
  (let* ((transaction (backend-catalog-transaction *backend*))
         (tables (if transaction
                     (catalog-transaction-merged-name-map transaction :table)
                     (database-tables (current-database)))))
    (loop for child being the hash-values of tables
          append (loop for constraint in (pg-class-foreign-keys child)
                       when (eql (pg-class-oid parent) (pg-foreign-key-referenced-table-oid constraint))
                         collect (cons child constraint)))))

(defun referencing-foreign-keys (parent)
  "Return child tables and constraints that use PARENT as their referenced relation."
  (with-write-lock
    (referencing-foreign-keys-locked parent)))

(defun foreign-key-stored-keys-equal-p (parent index old new)
  ;; Compare stored datum images when SQL equality hides a representation change.
  (or (every #'eq old new)
      (let ((columns (map 'vector (lambda (attnum)
                                    (aref (pg-class-columns parent) (1- attnum)))
                          (pg-index-columns index))))
        (equalp (form-heap-tuple (coerce old 'vector) columns 0 0 0 0 0)
                (form-heap-tuple (coerce new 'vector) columns 0 0 0 0 0)))))

(defun lock-foreign-key-parent-change (parent references tuple &optional new-values)
  "Lock the old referenced keys of the actual version that will be changed."
  (let ((old-values (htup-values (materialize-select-tuple parent tuple *current-snapshot*))))
    (loop for (child . constraint) in references
          for index = (find-index-by-oid (pg-foreign-key-referenced-index-oid constraint))
          for types = (index-types index parent)
          for old = (index-values index old-values)
          unless (member +null+ old :test #'eq)
            append (let ((key (encode-index-key old types)))
                     (unless (and new-values
                                  (let ((new (index-values index new-values)))
                                    (and (equalp key (encode-index-key new types))
                                         (or (eq (pg-foreign-key-update-action constraint) :no-action)
                                             (foreign-key-stored-keys-equal-p parent index old new)))))
                       (acquire-referenced-key-lock (pg-index-oid index) key :exclusive)
                       (list (list child constraint index key
                                   (loop for attnum in (pg-foreign-key-referenced-columns constraint)
                                         collect (aref old-values (1- attnum)))
                                   (when new-values
                                     (loop for attnum in (pg-foreign-key-referenced-columns constraint)
                                           collect (aref new-values (1- attnum)))))))))))

(defun foreign-key-child-visible-p (child parent constraint index key snapshot)
  "Find a referencing row using the same canonical encoding as the parent grant."
  (let ((demand (cons child (pg-foreign-key-columns constraint)))
        (probe (prepare-child-foreign-key-probe constraint parent index)))
    (heapam-scan
     (pg-class-relfilenode child) (pg-class-columns child) snapshot
     (lambda (tuple)
       (check-for-interrupts)
       (let ((row (htup-values (materialize-select-tuple child tuple snapshot :demand demand))))
         (when (equalp key (encode-child-foreign-key probe row))
           (return-from foreign-key-child-visible-p t))))))
  nil)

(defun apply-foreign-key-action (parent child constraint action old new &optional additional-old)
  "Run the referential action through ordinary DML in the same transaction."
  (let* ((parent-columns (pg-class-columns parent))
         (child-columns (pg-class-columns child))
         (attnums (pg-foreign-key-columns constraint))
         (types (mapcar (lambda (attnum) (pg-column-type (aref parent-columns (1- attnum))))
                        (pg-foreign-key-referenced-columns constraint)))
         (delete-p (and (eq action :cascade) (null new)))
         (predicate
           (if (and additional-old (null (rest attnums))
                    (eq (first types) (pg-column-type (aref child-columns (1- (first attnums))))))
               (list :in (list :column (pg-column-name (aref child-columns (1- (first attnums)))))
                     (loop for key in (cons old additional-old)
                           collect (list :foreign-key-datum (first key) (first types)))
                     nil)
               (flet ((match-key (key)
                        (reduce (lambda (left right) (list :and left right))
                                (loop for attnum in attnums for value in key for type in types
                                      collect (list :binop "="
                                                    (list :column (pg-column-name (aref child-columns (1- attnum))))
                                                    (list :foreign-key-datum value type))))))
                 (reduce (lambda (left right) (list :or left right))
                         (mapcar #'match-key (cons old additional-old))))))
         (sets
           (unless delete-p
             (loop for attnum in attnums for type in types for position from 0
                   collect (list :column (pg-column-name (aref child-columns (1- attnum)))
                                 :expr (ecase action
                                         (:cascade (list :foreign-key-datum (nth position new) type))
                                         (:set-null (list :const +null+))
                                         (:set-default (list :default)))))))
         (ast (list :type (if delete-p :delete :update) :table (pg-class-name child)
                    :where predicate
                    :sets sets)))
    (advance-used-backend-command-id)
    (detach-select-index-scans)
    (let ((*select-index-lease-domain* nil)
          (*select-index-lease-groups* nil)
          (*select-index-scans* nil)
          (*select-suppress-description* nil)
          (*select-expected-result-columns* nil)
          (crosscheck (when (backend-transaction-snapshot *backend*)
                        (copy-snapshot (backend-transaction-snapshot *backend*)))))
      (when crosscheck
        (setf (snapshot-curcid crosscheck) (backend-command-id *backend*)))
      (with-fresh-foreign-key-snapshot (snapshot (backend-command-id *backend*))
        (note-backend-command-id-used)
        (if delete-p
            (exec-delete-subqueries (make-broadcast-stream) ast t crosscheck)
            (exec-update-subqueries (make-broadcast-stream) ast crosscheck))))))

(defun reject-referenced-key-change (parent child constraint)
  (ereport "23503" "update or delete on table ~s violates foreign key constraint ~s on table ~s"
           (pg-class-name parent) (pg-foreign-key-name constraint) (pg-class-name child)))

(defun check-foreign-key-set-default-result (parent child constraint index key)
  "SET DEFAULT can leave an unchanged reference to the removed key."
  (let ((cid (1+ (backend-command-id *backend*))))
    (with-fresh-foreign-key-snapshot (latest cid)
      (when (and (not (foreign-key-parent-visible-p parent index key latest))
                 (foreign-key-child-visible-p child parent constraint index key latest))
        (reject-referenced-key-change parent child constraint)))))

(defun foreign-key-cascade-group-limit (parent child constraint)
  "Use a larger bounded group when child matching uses a constant hash lookup."
  (let ((columns (pg-foreign-key-columns constraint)))
    (if (null (rest columns))
        (let ((child-type (pg-column-type (aref (pg-class-columns child) (1- (first columns)))))
              (parent-type (pg-column-type
                            (aref (pg-class-columns parent)
                                  (1- (first (pg-foreign-key-referenced-columns constraint)))))))
          (if (and (eq child-type parent-type) (hashed-row-membership-type-p child-type))
              64 16))
        16)))

(defun check-foreign-key-parent-changes (parent changes update-p)
  "Run referential actions or verify immediate restrictions at statement end."
  (when changes
    (let ((retained
            (when (backend-transaction-snapshot *backend*)
              (copy-snapshot (backend-transaction-snapshot *backend*)))))
      (loop for pending = changes then (rest pending)
            while pending
            for (child constraint index key old new) = (first pending)
            for action = (if update-p (pg-foreign-key-update-action constraint)
                             (pg-foreign-key-delete-action constraint))
            for cid = (1+ (backend-command-id *backend*))
            do
               (cond
                 ((and (eq action :no-action) (foreign-key-deferred-p constraint))
                  (queue-deferred-foreign-key-check child parent constraint index key))
                 ((and (eq action :cascade) (not update-p) (null retained)
                       (null (referencing-foreign-keys child)))
                  ;; Leaf DELETE rechecks child rows under a fresh snapshot.
                  ;; For chains, avoid admitting downstream tables on a miss.
                  (let ((additional-old
                          (when (and (rest pending)
                                     (not (logical-capture-xid-needed-p (backend-xid *backend*)))
                                     (with-write-lock
                                       (null (table-indexes child nil #'pg-index-ready-p))))
                            (loop repeat (1- (foreign-key-cascade-group-limit parent child constraint))
                                  for next = (second pending)
                                  while (and next (eq (first next) child) (eq (second next) constraint))
                                  collect (fifth next)
                                  do (pop pending)))))
                    (apply-foreign-key-action parent child constraint action old new additional-old)))
                 (t
                  (when retained (setf (snapshot-curcid retained) cid))
                  (with-fresh-foreign-key-snapshot (latest cid)
                    (when (and (or (not (eq action :no-action))
                                   (not (foreign-key-parent-visible-p parent index key latest)))
                               (foreign-key-child-visible-p child parent constraint index key latest))
                      (when (and retained (member action '(:no-action :restrict))
                                 (not (foreign-key-child-visible-p child parent constraint index key retained)))
                        (ereport "40001" "could not serialize access due to concurrent update"))
                      (if (member action '(:no-action :restrict))
                          (reject-referenced-key-change parent child constraint)
                          (progn
                            (apply-foreign-key-action parent child constraint action old new)
                            (when (eq :set-default action)
                              (check-foreign-key-set-default-result parent child constraint index key))))))))))))
