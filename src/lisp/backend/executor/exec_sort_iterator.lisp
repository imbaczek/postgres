;;;; Sorted item delivery, duplicate filtering and sort run ownership.

(in-package #:pg)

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
                                                memory-limit sorted-item-consumer resident-run-consumer distinct-node sort-node
                                                hash-input-factory window-p indexed-window-p)
  "Prepare the sort on the first pull and return one sorted row per call.
SOURCE can replace INPUT for a blocking sort. It calls the sort consumer
synchronously for each row and owns its scan resources.
HASH-INPUT-FACTORY, when provided, opens the DISTINCT ON winners under
the active temporary owner. ORDER then describes their materialized keys.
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
         (hash-input nil)
         (owner nil)
         (private-owner-p nil)
         (remaining limit)
         (limit-checked nil)
         (capture-p *datum-origin-capture*)
         (accept-item-p (when (and distinct-node (not hash-input-factory))
                          (make-distinct-on-sort-filter order (second distinct-node))))
         (prepare
           (lambda ()
             (when hash-input-factory
               (setf hash-input (funcall hash-input-factory)))
             (if (and hash-input-factory (null order))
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
           (when (and distinct-node (or (not hash-input-factory) order) *query-plan-instrumentation-p*)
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
                       (values (cond (hash-input-factory (cdr (query-sort-item-row item)))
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
      (cond (hash-input-factory output)
            (distinct-node (instrument-physical-plan-iterator distinct-node output))
            (sort-node (instrument-physical-plan-iterator sort-node output))
            (t output)))))
