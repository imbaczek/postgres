;;;; exec_index_scan.lisp -- Index scan keys, B-tree cursors, and read lease ownership.

(in-package #:pg)

(defun resolve-select-index-range (table path range environment)
  "Evaluate the runtime bounds once for this cursor, including on a rescan."
  (let ((template (select-index-range-runtime-terms range)))
    (unless template (return-from resolve-select-index-range range))
    (let* ((types (index-types (select-scan-path-index path) table))
           (terms (loop for term in template
                        for parameter = (sixth term)
                        collect (if parameter
                                    (let ((value (eval-expr parameter environment)))
                                      ;; A strict conjunct with a NULL parameter admits no rows.
                                      (when (eq value +null+)
                                        (return-from resolve-select-index-range nil))
                                      (let* ((attnum (first term))
                                             (operator (second term))
                                             (input-type (fourth term))
                                             (column-type (when (member input-type '(:date :timestamp))
                                                            (pg-column-type
                                                             (aref (pg-class-columns table) (1- attnum))))))
                                        (when (mixed-datetime-index-pair-p column-type input-type)
                                          (setf (values operator value)
                                                (mixed-datetime-index-bound column-type input-type
                                                                            operator value))
                                          ;; No key equals a timestamp between two date midnights.
                                          (unless operator
                                            (return-from resolve-select-index-range nil)))
                                        (list attnum operator value)))
                                    term)))
           (equality-count (select-index-range-equality-count range))
           (resolved (build-select-index-range (subseq terms 0 equality-count)
                                               (nthcdr equality-count terms) types)))
      (setf (select-index-range-backward-p resolved) (select-index-range-backward-p range))
      resolved)))

(defun encode-select-parameter-key (value value-type types &optional scratch)
  "Reject mismatched representations and integers outside the indexed width
before encoding. The encoder consumes its list synchronously."
  (let ((type (first types)))
    (when (if (member type '(:int2 :int4 :int8))
              (index-key-value-fits-p value value-type type)
              (indexable-equality-value-p value type))
      (let ((values (list value)))
        (declare (dynamic-extent values))
        (encode-index-key values types scratch)))))

(defun resolve-select-scan-index-key (table path environment)
  "Resolve the index key or range for this execution.
Return NIL when a parameter cannot form a matching key. Check integers
against the indexed column width before encoding to avoid wrapped probes."
  (let ((parameter (select-scan-path-parameter-expr path)))
    (if (null parameter)
        (let ((range (select-scan-path-range path)))
          (if (null range)
              (select-scan-path-key path)
              (let* ((resolved (resolve-select-index-range table path range environment))
                     (lower (and resolved (select-index-range-lower resolved))))
                ;; A shared inclusive prefix bound with every column bound is
                ;; a forward point probe. Reuse the equality cursor for it.
                (if (and lower
                         (eq lower (select-index-range-upper resolved))
                         (btree-scan-bound-inclusive-p lower)
                         (not (select-index-range-backward-p resolved))
                         (= (select-index-range-equality-count resolved)
                            (length (index-types (select-scan-path-index path) table))))
                    (btree-scan-bound-prefix lower)
                    resolved))))
        (encode-select-parameter-key (eval-expr parameter environment) (expr-type parameter)
                                     (index-types (select-scan-path-index path) table)))))

(defun select-scan-index-key (table path environment)
  "Equality scans that can return values need the exact leaf slot.
Use two inclusive bounds instead of the compact TID-only cursor."
  (let ((key (resolve-select-scan-index-key table path environment)))
    (if (and (vectorp key) (eq (select-scan-path-kind path) :index-only-scan))
        (let ((bound (make-btree-scan-bound :prefix key :inclusive-p t)))
          (make-select-index-range :lower bound :upper bound))
        key)))

(defun open-select-index-cursor-unlocked (node key &optional lease spare)
  (etypecase key
    (vector (if lease (open-btree-equal-rescan node key lease spare)
                (open-btree-equal-cursor-unlocked node key)))
    (select-index-range
     (open-btree-scan-cursor-unlocked node
                                      (select-index-range-lower key)
                                      (select-index-range-upper key)
                                      :backward-p (select-index-range-backward-p key)))))

(defun call-with-select-btree-cursor (node key function)
  (etypecase key
    (vector (call-with-btree-equal-cursor node key function))
    (select-index-range
     (call-with-btree-relation-read-lease
      node (lambda (lease) (funcall function (open-select-index-cursor-unlocked node key) lease))))))

(defun select-index-cursor-next-tid (cursor &optional leaf-scratch tid-scratch)
  "Return the next TID. Either cursor can return the caller's TID-SCRATCH."
  (etypecase cursor
    (btree-equal-cursor (btree-cursor-next-tid cursor tid-scratch))
    (btree-scan-cursor (btree-scan-next-tid cursor leaf-scratch tid-scratch))))

(defun clone-select-index-cursor (cursor)
  "Copy the cursor position, including independent mutable range scan frames."
  (etypecase cursor
    (btree-equal-cursor (clone-btree-equal-cursor cursor))
    (btree-scan-cursor
     (let ((copy (copy-btree-scan-cursor cursor)))
       (setf (btree-scan-cursor-stack copy)
             (mapcar #'copy-btree-scan-frame (btree-scan-cursor-stack cursor)))
       copy))))

(defstruct (select-index-scan
            (:constructor make-select-index-scan
                (&key cursor lease spool borrowed-lease-p visibility
                 &aux (leaf-scratch (when (btree-scan-cursor-p cursor) (list nil))))))
  "A cursor and lease, or a sealed spool of its unread TIDs.
A borrowed lease belongs to the enclosing group and is released by that group.
LEAF-SCRATCH holds one private image for the live range cursor. Detachment
borrows the current frame image and uses a separate buffer for later leaves."
  cursor lease spool borrowed-lease-p leaf-scratch visibility)

(defvar *select-index-scans* nil)
(defvar *iterator-index-scan-domain-p* nil)

(defstruct select-index-lease-domain
  "The fixed, sorted index nodes available to a query and its nested plans."
  nodes)

(defstruct select-index-lease-group
  "Scoped leases for a domain, paired with their nodes in descending order."
  domain leases)

(defvar *select-index-lease-domain* nil)

(defvar *select-index-lease-groups* nil)

(defun select-index-lease-owner-count (lease)
  "Count supported scan and group owners of LEASE."
  (+ (count-if (lambda (scan) (and (not (select-index-scan-borrowed-lease-p scan))
                                   (eq lease (select-index-scan-lease scan))))
               *select-index-scans*)
     (loop for group in *select-index-lease-groups*
           sum (count lease (select-index-lease-group-leases group) :key #'cdr :test #'eq))))

(defun check-select-index-lease-groups ()
  "Check group ownership and that held nodes form an ascending domain prefix."
  (dolist (group *select-index-lease-groups*)
    (let* ((domain (select-index-lease-group-domain group))
           (pairs (select-index-lease-group-leases group))
           (nodes (select-index-lease-domain-nodes domain))
           (held (reverse (loop for pair in pairs
                                when (btree-read-lease-active-p (cdr pair))
                                  collect (car pair)))))
      (unless (and (eq domain *select-index-lease-domain*)
                   (equal (mapcar #'car pairs) (reverse nodes))
                   (equal held (subseq nodes 0 (length held))))
        (error "index lease group is outside its ordered domain prefix"))
      (dolist (pair pairs)
        (let ((lease (cdr pair)))
          (unless (and (btree-read-lease-p lease)
                       (member lease *btree-read-leases* :test #'eq)
                       (eq (btree-read-lease-thread lease) sb-thread:*current-thread*)
                       (not (btree-read-lease-writer-reentrant-p lease))
                       (member (btree-read-lease-status lease) '(:held :released))
                       (= 1 (select-index-lease-owner-count lease))
                       (eq (btree-read-lease-lock-state lease)
                           (btree-relation-lock (car pair))))
            (error "index lease group ownership mismatch"))))))
  (values))

(defun covering-select-index-lease-group (domain)
  "Return the first group still holding every lease in DOMAIN.
Pairs run in reverse node order, so only compare lengths during the status walk."
  (dolist (group *select-index-lease-groups*)
    (when (eq domain (select-index-lease-group-domain group))
      (let ((nodes (select-index-lease-domain-nodes domain)))
        (when (loop for pair in (select-index-lease-group-leases group)
                    unless (and nodes (btree-read-lease-active-p (cdr pair))) return nil
                      do (pop nodes)
                    finally (return (null nodes)))
          (return group))))))

(defun call-with-select-index-lease-group (domain function)
  "Call FUNCTION with full domain coverage, acquiring a new group if needed.

Reject held ungrouped leases before reacquisition so lock order is preserved."
  (if (covering-select-index-lease-group domain)
      (funcall function)
      (progn
        (check-select-index-lease-groups)
        (when (select-index-lease-domain-nodes domain)
          (dolist (lease *btree-read-leases*)
            (when (and (btree-read-lease-active-p lease)
                       (/= 1 (loop for group in *select-index-lease-groups*
                                   sum (count lease (select-index-lease-group-leases group)
                                              :key #'cdr :test #'eq))))
              (error "cannot reacquire an index domain under an ungrouped read lease"))))
        (call-with-btree-relation-read-leases
         (select-index-lease-domain-nodes domain)
         (lambda (leases)
           (let ((*select-index-lease-groups*
                   (cons (make-select-index-lease-group :domain domain :leases leases)
                         *select-index-lease-groups*)))
             (funcall function)))))))

(defun call-with-select-index-lease-domain (relfilenodes function)
  "Call FUNCTION within a fixed, ordered index domain.

Nested plans may reuse a subset but cannot expand the domain.  Reject held
leases before initializing a nonempty new domain."
  (let ((nodes (btree-ordered-relfilenodes relfilenodes)))
    (if *select-index-lease-domain*
        (progn
          (unless (subsetp nodes (select-index-lease-domain-nodes *select-index-lease-domain*)
                           :test #'eql)
            (error "nested query expands its enclosing index lease domain"))
          (call-with-select-index-lease-group *select-index-lease-domain* function))
        (let ((*select-index-lease-domain* (make-select-index-lease-domain :nodes nodes)))
          (when (and nodes (some #'btree-read-lease-active-p *btree-read-leases*))
            (error "cannot initialize an index domain under an existing read lease"))
          (call-with-select-index-lease-group *select-index-lease-domain* function)))))

(defvar *portal-index-restart* nil
  "The admitted physical scan node paired with its owner's mutable (node . lease) pair.")

(defun call-with-portal-index-leases (nodes candidate function)
  "Lend CANDIDATE a replaceable one-node lease only in a fresh outer domain.
The enclosing acquisition owns the initial token. Keep a private thread
list so that every replacement is visible to detachment until cleanup
restores the original pair. Other plans retain normal domain ownership."
  (let ((eligible (and candidate nodes (null (rest nodes))
                       (null *select-index-lease-domain*) (null *select-index-scans*)
                       (null *select-index-lease-groups*) (null *btree-read-leases*))))
    (call-with-select-index-lease-domain
     nodes
     (lambda ()
       (let* ((pair (and eligible
                         (first (select-index-lease-group-leases (first *select-index-lease-groups*)))))
              (original (cdr pair)))
         (if (and original (not (btree-read-lease-writer-reentrant-p original)))
             (let ((*btree-read-leases* (list original))
                   (*portal-index-restart* (cons candidate pair)))
               (unwind-protect (funcall function)
                 (sb-sys:without-interrupts
                   (let ((current (shiftf (cdr pair) original)))
                     (unless (eq current original)
                       (release-btree-read-lease current))))))
             (let ((*portal-index-restart* nil))
               (funcall function))))))))

(defun reacquire-select-index-range (scan pair)
  "Replace the sole lease and return whether the reader had to wait.
Until acquisition succeeds the group exposes only its released token.
Transfer cleanup to the portal before opening or validating a path."
  (let* ((old (select-index-scan-lease scan))
         (lease (make-btree-read-lease :lock-state (btree-read-lease-lock-state old)
                                       :thread sb-thread:*current-thread*)))
    (unless (and (eq old (cdr pair)) (eq old (car *btree-read-leases*))
                 (eq (btree-read-lease-status old) :released) (null *select-index-scans*))
      (error "invalid owner for B-tree range restart"))
    (unwind-protect
         (prog1 (nth-value 1 (acquire-btree-read-lease lease))
           (sb-sys:without-interrupts
             (setf (select-index-scan-lease scan) lease
                   (car *btree-read-leases*) lease
                   (cdr pair) lease)))
      (sb-sys:without-interrupts
        (unless (eq (cdr pair) lease) (release-btree-read-lease lease))))))

(defun resume-select-index-range (scan pair bound proof path)
  "Restart inclusively at BOUND. Return the previously checked frame only
when the original path is still current, and whether acquisition waited."
  (let* ((waited (reacquire-select-index-range scan pair))
         (cursor (select-index-scan-cursor scan))
         (backward (minusp (btree-scan-cursor-step cursor)))
         (frame (and proof (btree-branch-cache-current-p proof (car pair)) (first path))))
    (if frame
        (let ((end (+ (btree-scan-frame-end frame) (btree-scan-cursor-step cursor))))
          (assert (and (= end (btree-scan-frame-next frame))
                       (zerop (btree-scan-frame-posting-remaining frame))))
          (setf (btree-scan-frame-end frame) end
                (btree-scan-cursor-stack cursor) path))
        (setf (select-index-scan-cursor scan)
              (open-btree-scan-cursor-unlocked
               (car pair)
               (if backward (btree-scan-cursor-lower cursor) bound)
               (if backward bound (btree-scan-cursor-upper cursor))
               :backward-p backward :leaf-scratch (select-index-scan-leaf-scratch scan))))
    (push scan *select-index-scans*)
    (values frame waited)))

(declaim (inline pull-held-index-tid))
(defun pull-held-index-tid (scan pull tid-scratch)
  "Pull a TID while the scan's lease still protects its cursor.
Signal an error if the scan has outlived that lease."
  (unless (btree-read-lease-active-p (select-index-scan-lease scan))
    (error "iterator index scan outlived its group lease"))
  (funcall pull (select-index-scan-cursor scan) (select-index-scan-leaf-scratch scan) tid-scratch))

(defun make-restarting-range-puller (pair)
  "Inspect each leaf after its first scalar TID. Allow packed lookahead
inside an isolated prefix or a leaf that declined a cut. The packed reader
drains before a frame transition and enters the next leaf by scalar pull.
A saved path stays inaccessible while the private prefix drains. Reuse it
only after the fresh lease confirms the unchanged-tree proof."
  ;; Issue the clean token before START-SELECT-INDEX-TIDS opens the path.
  ;; After one invalidation, use root descent for the rest of this scan.
  (let ((proof (btree-new-branch-cache (car pair)))
        (bound nil) (path nil) (tested nil) (held-frames-left 0))
    (lambda (scan pull tid-scratch)
      (loop
        (let ((cursor (select-index-scan-cursor scan)))
          (if bound
              (let ((tid (funcall pull cursor (select-index-scan-leaf-scratch scan) tid-scratch)))
                (when tid (return tid))
                (multiple-value-bind (frame waited)
                    (resume-select-index-range scan pair bound proof (shiftf path nil))
                  (setf tested frame bound nil)
                  (unless frame (setf proof nil))
                  ;; A busy reader can queue behind a fresh group of writers
                  ;; on every leaf. After an actual wait, try the sixteenth
                  ;; frame that delivers a TID. A restored leaf is already tested.
                  ;; A fresh descent checks its first leaf against the budget.
                  (when waited (setf held-frames-left 15))))
              (let* ((next (if tested pull #'select-index-cursor-next-tid))
                     (tid (pull-held-index-tid scan next tid-scratch))
                     (frame (first (btree-scan-cursor-stack cursor))))
                (when (and tid (not (eq frame tested)))
                  (if (plusp held-frames-left)
                      (decf held-frames-left)
                      (multiple-value-setq (bound path) (isolate-btree-scan-prefix cursor)))
                  (setf tested (unless bound frame))
                  (when bound
                    (unless proof (setf path nil))
                    (unless (and (eq scan (first *select-index-scans*)) (null (rest *select-index-scans*))
                                 (eq (select-index-scan-lease scan) (cdr pair)))
                      (error "unexpected owner for B-tree range prefix"))
                    (pop *select-index-scans*)
                    (release-btree-read-lease (cdr pair))))
                (return tid))))))))

(defun require-select-index-domain-member (relfilenode domain)
  (unless (member relfilenode (select-index-lease-domain-nodes domain) :test #'eql)
    (error "cursor index is outside the enclosing plan lease domain")))

(defun borrow-select-index-lease (node)
  "Borrow only from a group already covering the entire domain.
A temporary repair group would release its leases before the next iterator pull."
  (let ((group (covering-select-index-lease-group *select-index-lease-domain*)))
    (when group
      (require-select-index-domain-member node *select-index-lease-domain*)
      (or (cdr (assoc node (select-index-lease-group-leases group)))
          (error "iterator index scan requires an active group lease")))))

(defun call-with-current-select-index-domain (relfilenode function)
  "Check cursor membership and restore full domain coverage when needed."
  (if *select-index-lease-domain*
      (progn
        (require-select-index-domain-member relfilenode *select-index-lease-domain*)
        (call-with-select-index-lease-group *select-index-lease-domain* function))
      (funcall function)))

(defmacro with-select-btree-cursor ((cursor lease) (key relfilenode &optional empty-result) &body body)
  "Evaluate KEY once before taking any lease. It can park the current scan
and release the plan's index domain. A NULL parameter needs no index.
Otherwise restore domain coverage before opening the synchronous cursor."
  (let ((bound (gensym "KEY-"))
        (node (gensym "NODE-"))
        (visit (gensym "VISIT-"))
        (open (gensym "OPEN-")))
    `(let ((,bound ,key))
       (if ,bound
           (let ((,node ,relfilenode))
             (labels ((,visit (,cursor ,lease) ,@body)
                      (,open () (call-with-select-btree-cursor ,node ,bound #',visit)))
               (declare (dynamic-extent #',visit #',open))
               (call-with-current-select-index-domain ,node #',open)))
           ,empty-result))))

(defvar *select-can-suspend-p* nil
  "A bounded Execute, FETCH or routine scan can see SET between rows.")

(defun trigram-similarity-path-p (path)
  (and (trigram-index-p (select-scan-path-index path))
       (eq (gin-query-mode (select-scan-path-key path)) :similarity)))

(defun gin-heap-fallback-required-p (path)
  "Check the live budget before opening the posting cursors of a cached
plan. A similarity search must also include rows with no postings if
its threshold is zero or can become zero while the portal is parked."
  (and (eq (pg-index-method (select-scan-path-index path)) :gin)
       (or (not (gin-query-fits-work-memory-p (select-scan-path-key path)))
           (and (trigram-similarity-path-p path)
                (or *select-can-suspend-p* (zerop (session-trigram-threshold)))))))

(defun make-lossy-index-puller (path &optional heap-blocks)
  "Return NEXT and CLOSE for heap candidates in physical order.
A TID scan returns one packed TID. A block scan needs HEAP-BLOCKS
and returns a start block and an exclusive end. The buffer stores
either TIDs or consecutive pairs of block numbers. Reuse the cursor while
its original group lease is active. A park may release the entire group,
so reopen under the next ordered group. GIN resumes after the last
buffered TID. BRIN starts at the exclusive end of the last interval.
The registered snapshot protects every still-visible heap version."
  (let* ((index (select-scan-path-index path))
         (node (pg-index-relfilenode index))
         (method (index-access-method (pg-index-method index)))
         (ranges-p (eq (index-am-candidates method) :block-range))
         ;; Reopening after a lease change must preserve the initial
         ;; threshold, even if SET LOCAL ran while a portal was parked.
         (minimum (unless ranges-p (gin-query-minimum (select-scan-path-key path))))
         (items (make-array (if ranges-p (* 2 +select-index-tid-chunk-size+) +select-index-tid-chunk-size+) :element-type '(unsigned-byte 64)))
         (cursor nil)
         (lease nil)
         (resume-position 0)
         (pos 0)
         (count 0)
         (finished nil))
    (assert (eq ranges-p (not (null heap-blocks))))
    (labels ((retire ()
               (when cursor
                 (funcall (index-am-close method) cursor)
                 (setf cursor nil lease nil)))
             (refill ()
               (let ((current (borrow-select-index-lease node)))
                 (unless (and cursor (eq current lease))
                   (retire)
                   (setf lease current
                         cursor (funcall (index-am-open method) index (select-scan-path-key path)
                                         resume-position (if ranges-p heap-blocks minimum)))))
               (setf pos 0 count 0)
               (loop repeat +select-index-tid-chunk-size+
                     do (multiple-value-bind (item end) (funcall (index-am-next method) cursor)
                          (unless item (return))
                          (setf (aref items count) item resume-position (if ranges-p end item))
                          (incf count)
                          (when ranges-p
                            (setf (aref items count) end)
                            (incf count))))
               (when (< count (length items))
                 (setf finished t)
                 (retire)))
             (pull ()
               (when (and (= pos count) (not finished))
                 (check-for-interrupts)
                 (call-with-select-index-lease-domain (list node) #'refill))
               (when (< pos count)
                 (let ((item (aref items pos)))
                   (incf pos)
                   (if ranges-p
                       (values item (prog1 (aref items pos) (incf pos)))
                       item)))))
      (values #'pull #'retire))))

(defun make-index-block-puller (path heap-blocks &optional window)
  "Expand candidate intervals only as the heap reader needs them.
A suspended reader keeps its next block, never an index page address."
  (multiple-value-bind (next close) (make-lossy-index-puller path heap-blocks)
    (let ((block 0) (end 0))
      (values (lambda ()
                (when (eql block end)
                  (multiple-value-setq (block end) (funcall next))
                  (when (and block window) (setf (smgr-read-window-block-limit window) end)))
                (when block (prog1 block (incf block))))
              close))))

(defun release-select-index-lease-groups ()
  "Release held group leases in descending node order.

Use a fresh list and finish the releases after a timeout before reporting it."
  (let ((pairs (sort (loop for group in *select-index-lease-groups*
                           append (loop for pair in (select-index-lease-group-leases group)
                                        when (btree-read-lease-active-p (cdr pair))
                                          collect pair))
                     #'> :key #'car))
        (pending nil))
    (sb-sys:without-interrupts
      (dolist (pair pairs)
        (handler-case (release-btree-read-lease (cdr pair))
          (sb-ext:timeout (condition) (unless pending (setf pending condition)))))
      (when pending (error pending))))
  (values))

(defun select-index-tid-chunk-length (chunk)
  (unless (and (typep chunk '(simple-array (unsigned-byte 8) (*)))
               (<= +select-index-tid-bytes+ (length chunk) +select-index-tid-chunk-bytes+)
               (zerop (mod (length chunk) +select-index-tid-bytes+)))
    (ereport "XX001" "invalid detached index TID chunk"))
  (length chunk))

(defconstant +select-index-tid-run-bytes+ 8)
(defconstant +select-index-tid-run-marker+ 1)
(defconstant +select-index-tid-run-buffer-bytes+
  (1+ (* +select-index-tid-chunk-size+ +select-index-tid-run-bytes+)))

(defstruct select-index-tid-chunk-reader
  (chunk nil)
  (position 0 :type fixnum)
  (end 0 :type fixnum)
  (encoded-runs-p nil :type boolean)
  (run-block 0 :type (unsigned-byte 32))
  (run-offset 0 :type fixnum)
  (run-left 0 :type fixnum)
  (run-rows 0 :type fixnum))

(defun reset-select-index-tid-chunk-reader (reader chunk)
  "Prepare a raw chunk or a marker followed by block, first offset and count runs."
  (unless (typep chunk '(simple-array (unsigned-byte 8) (*)))
    (ereport "XX001" "invalid detached index TID chunk"))
  (let* ((end (length chunk))
         ;; A run chunk has odd length, whereas every raw TID is six bytes.
         (encoded-runs-p (oddp end)))
    (if encoded-runs-p
        (unless (and (< 1 end) (<= end +select-index-tid-run-buffer-bytes+)
                     (= 1 (mod end +select-index-tid-run-bytes+))
                     (= +select-index-tid-run-marker+ (aref chunk 0)))
          (ereport "XX001" "invalid detached index TID run chunk"))
        (select-index-tid-chunk-length chunk))
    (setf (select-index-tid-chunk-reader-chunk reader) chunk
          (select-index-tid-chunk-reader-position reader) (if encoded-runs-p 1 0)
          (select-index-tid-chunk-reader-end reader) end
          (select-index-tid-chunk-reader-encoded-runs-p reader) encoded-runs-p
          (select-index-tid-chunk-reader-run-left reader) 0
          (select-index-tid-chunk-reader-run-rows reader) 0))
  reader)

(declaim (inline next-select-index-chunk-tid))

(defun next-select-index-chunk-tid (reader)
  "Return the next heap block and offset, or NIL at the end of the chunk."
  (let ((page (select-index-tid-chunk-reader-chunk reader))
        (position (select-index-tid-chunk-reader-position reader)))
    (declare (type fixnum position))
    (cond
      ((plusp (select-index-tid-chunk-reader-run-left reader))
       (decf (select-index-tid-chunk-reader-run-left reader))
       (values (select-index-tid-chunk-reader-run-block reader)
               (prog1 (select-index-tid-chunk-reader-run-offset reader)
                 (incf (select-index-tid-chunk-reader-run-offset reader)))))
      ((= position (select-index-tid-chunk-reader-end reader)) nil)
      ((select-index-tid-chunk-reader-encoded-runs-p reader)
       (let ((block (page-u32 page position))
             (first-offset (page-u16 page (+ position 4)))
             (count (page-u16 page (+ position 6))))
         (unless (and (plusp first-offset) (plusp count)
                      (<= (+ first-offset count -1) #xffff)
                      (<= (+ count (select-index-tid-chunk-reader-run-rows reader))
                          +select-index-tid-chunk-size+))
           (ereport "XX001" "invalid detached index TID run extent"))
         (incf (select-index-tid-chunk-reader-position reader) +select-index-tid-run-bytes+)
         (incf (select-index-tid-chunk-reader-run-rows reader) count)
         (setf (select-index-tid-chunk-reader-run-block reader) block
               (select-index-tid-chunk-reader-run-offset reader) (1+ first-offset)
               (select-index-tid-chunk-reader-run-left reader) (1- count))
         (values block first-offset)))
      (t
       (incf (select-index-tid-chunk-reader-position reader) +select-index-tid-bytes+)
       (values (page-u32 page position) (page-u16 page (+ position 4)))))))

(defun unpack-select-index-tid-runs (chunk rows)
  "Write a raw chunk for a batch whose run representation was larger."
  (let ((reader (reset-select-index-tid-chunk-reader
                 (make-select-index-tid-chunk-reader) chunk))
        (raw (make-array (* rows +select-index-tid-bytes+) :element-type '(unsigned-byte 8))))
    (loop for position from 0 below (length raw) by +select-index-tid-bytes+
          do (multiple-value-bind (block offset) (next-select-index-chunk-tid reader)
               (page-set-u32 raw position block)
               (page-set-u16 raw (+ position 4) offset)))
    raw))

(defun spool-raw-select-index-tids (cursor spool)
  "Copy unread TIDs in order as bounded blocks of heap block and offset pairs."
  (let* ((chunk (make-array +select-index-tid-chunk-bytes+ :element-type '(unsigned-byte 8)))
         (position 0)
         ;; A clone can share its current leaf with the original. Only
         ;; newly visited leaves can use the private copy.
         (leaf-scratch (when (btree-scan-cursor-p cursor) (list nil)))
         (tid-scratch (when leaf-scratch (cons nil nil))))
    (loop for tid = (if leaf-scratch
                        (btree-scan-next-tid cursor leaf-scratch tid-scratch)
                        (select-index-cursor-next-tid cursor))
          while tid
          do (check-for-interrupts)
             (when (= position +select-index-tid-chunk-bytes+)
               (query-row-spool-append spool chunk)
               (setf chunk (make-array +select-index-tid-chunk-bytes+ :element-type '(unsigned-byte 8))
                     position 0))
             (page-set-u32 chunk position (car tid))
             (page-set-u16 chunk (+ position 4) (cdr tid))
             (incf position +select-index-tid-bytes+))
    (when (plusp position)
      (query-row-spool-append spool (if (= position (length chunk)) chunk (subseq chunk 0 position))))))

(defun spool-select-index-tids (cursor spool)
  "Save unread TIDs in order, compacting consecutive slots on one heap page.
Use raw chunks for forced spill and after the first full batch that cannot
be encoded in fewer bytes."
  (when (<= (query-row-spool-memory-limit spool) 1)
    (return-from spool-select-index-tids (spool-raw-select-index-tids cursor spool)))
  (let* ((scratch (make-array +select-index-tid-run-buffer-bytes+
                              :element-type '(unsigned-byte 8)))
         (position 1) (rows 0) (run 0) (first-offset 0) (block nil)
         ;; Only newly visited leaves may use this private copy.
         (leaf-scratch (when (btree-scan-cursor-p cursor) (list nil)))
         (tid-scratch (when leaf-scratch (cons nil nil))))
    (setf (aref scratch 0) +select-index-tid-run-marker+)
    (labels ((finish-run ()
               (when (plusp run)
                 (page-set-u32 scratch position block)
                 (page-set-u16 scratch (+ position 4) first-offset)
                 (page-set-u16 scratch (+ position 6) run)
                 (incf position +select-index-tid-run-bytes+)
                 (setf run 0)))
             (flush-chunk ()
               (finish-run)
               (let* ((encoded (subseq scratch 0 position))
                      (smaller-p (< position (* rows +select-index-tid-bytes+))))
                 (query-row-spool-append spool
                                         (if smaller-p
                                             encoded
                                             (unpack-select-index-tid-runs encoded rows)))
                 (setf position 1 rows 0)
                 smaller-p)))
      (loop for tid = (if leaf-scratch
                          (btree-scan-next-tid cursor leaf-scratch tid-scratch)
                          (select-index-cursor-next-tid cursor))
            while tid
            for next-block = (car tid)
            for next-offset = (cdr tid)
            do (check-for-interrupts)
               (if (and (plusp run) (= block next-block)
                        (= (+ first-offset run) next-offset))
                   (incf run)
                   (progn
                     (finish-run)
                     (setf block next-block first-offset next-offset run 1)))
               (incf rows)
               ;; The cursor is at the next unread TID when switching writers.
               (when (and (= rows +select-index-tid-chunk-size+) (not (flush-chunk)))
                 (return-from spool-select-index-tids (spool-raw-select-index-tids cursor spool))))
      (when (plusp rows) (flush-chunk)))))

(defun stream-select-index-cursor (scan callback)
  "Deliver TIDs from the cursor or its detached spool.

Without parking, :STOP leaves the cursor lazy.  After detachment, it stops
spool delivery without invoking the callback for the remaining tail."
  (loop
    (when (select-index-scan-spool scan)
      (return
        (let ((reader (make-select-index-tid-chunk-reader)))
          (map-query-row-spool
           (select-index-scan-spool scan)
           (lambda (chunk index)
             (declare (ignore index))
             (reset-select-index-tid-chunk-reader reader chunk)
             (loop
               (multiple-value-bind (block offset) (next-select-index-chunk-tid reader)
                 (unless block (return))
                 (when (eq :stop (funcall callback (cons block offset)))
                   (return :stop)))))))))
    (let ((tid (select-index-cursor-next-tid (select-index-scan-cursor scan)
                                             (select-index-scan-leaf-scratch scan))))
      (unless tid (return (values)))
      (when (eq (funcall callback tid) :stop) (return :stop)))))

(defun call-with-select-index-cursor (cursor lease callback &optional visibility)
  "Stream CURSOR under its lease and own any detached spool until scope exit."
  (unless (and (btree-read-lease-active-p lease)
               (eq (btree-read-lease-thread lease) sb-thread:*current-thread*)
               (eq (btree-read-lease-lock-state lease)
                   (btree-relation-lock (etypecase cursor
                                          (btree-equal-cursor (btree-equal-cursor-relfilenode cursor))
                                          (btree-scan-cursor (btree-scan-cursor-relfilenode cursor))))))
    (error "index cursor requires its owning read lease"))
  (with-query-temp-files
    (let ((scan (make-select-index-scan :cursor cursor :lease lease :visibility visibility)))
      (unwind-protect
           (let ((*select-index-scans* (cons scan *select-index-scans*)))
             (stream-select-index-cursor scan callback))
        (sb-sys:without-interrupts
          (close-index-only-visibility visibility)
          (when (select-index-scan-spool scan)
            (close-query-row-spool (select-index-scan-spool scan))))))))

(defun check-select-index-scan-ownership ()
  "Check that every held lease has one supported, non-writer-reentrant owner."
  (check-select-index-lease-groups)
  (dolist (lease *btree-read-leases*)
    (when (btree-read-lease-active-p lease)
      (unless (and (not (btree-read-lease-writer-reentrant-p lease))
                   (= 1 (select-index-lease-owner-count lease)))
        (error "cannot park while owning an unsupported B-tree read lease"))))
  (dolist (scan *select-index-scans*)
    (let ((lease (select-index-scan-lease scan))
          (spool (select-index-scan-spool scan)))
      (unless (if (and spool (select-index-scan-borrowed-lease-p scan))
                  (and (null lease) (null (select-index-scan-cursor scan))
                       (query-row-spool-sealed-p spool))
                  (and (member lease *btree-read-leases* :test #'eq)
                       (= 1 (select-index-lease-owner-count lease))
                       (eq (btree-read-lease-thread lease) sb-thread:*current-thread*)
                       (if spool
                           (and (null (select-index-scan-cursor scan))
                                (not (btree-read-lease-active-p lease))
                                (query-row-spool-sealed-p spool))
                           (and (select-index-scan-cursor scan)
                                (btree-read-lease-active-p lease)))))
        (error "index scan ownership mismatch"))))
  (values))

(defun detach-select-index-scan (scan &optional (memory-limit 1))
  "Save unread TIDs before releasing SCAN's cursor.

Read a cursor copy without fetching or evaluating tuples.  Publish the sealed
spool and clear the cursor before releasing an owned lease. A borrowed lease is
left to its group. On failure before publication, close the partial spool and
retain the original cursor and lease. An existing spool keeps its position."
  (unless (select-index-scan-spool scan)
    (let ((cursor (clone-select-index-cursor (select-index-scan-cursor scan)))
          (spool (make-compact-query-row-spool memory-limit))
          (installed nil))
      (unwind-protect
           (progn
             (spool-select-index-tids cursor spool)
             (query-row-spool-seal spool)
             (sb-sys:without-interrupts
               (close-index-only-visibility (select-index-scan-visibility scan))
               (setf (select-index-scan-visibility scan) nil
                     (select-index-scan-spool scan) spool
                     (select-index-scan-cursor scan) nil
                     (select-index-scan-leaf-scratch scan) nil
                     installed t)
               (if (select-index-scan-borrowed-lease-p scan)
                   (setf (select-index-scan-lease scan) nil)
                   (release-btree-read-lease (select-index-scan-lease scan)))))
        (sb-sys:without-interrupts
          (unless installed
            (close-query-row-spool spool)
            (let ((path (query-row-spool-pathname spool)))
              (when path (delete-query-temp-file path))))))))
  (values))

(defun detach-select-index-scans (&optional (memory-limit 1))
  "Detach owned scans and release group leases before parking.
MEMORY-LIMIT is the compact spool budget for each detached scan.

If a later scan fails, earlier completed detachments remain published for their
scopes to clean up."
  (when (and (null *select-index-scans*)
             (null *select-index-lease-groups*)
             (null *btree-read-leases*))
    (return-from detach-select-index-scans (values)))
  (check-select-index-scan-ownership)
  (dolist (scan *select-index-scans*)
    (detach-select-index-scan scan memory-limit))
  (release-select-index-lease-groups)
  (when (some #'btree-read-lease-active-p *btree-read-leases*)
    (error "index detachment left a held B-tree read lease"))
  (values))

(defmacro with-detached-select-index-scope (&body body)
  "Detach active SELECT index scans and clear all three index lease/scan specials."
  `(progn
     (detach-select-index-scans)
     (let ((*select-index-scans* nil)
           (*select-index-lease-domain* nil)
           (*select-index-lease-groups* nil))
       ,@body)))
