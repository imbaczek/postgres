;;;; exec_explain_text.lisp -- EXPLAIN labels, collected metrics, and text rendering.

(in-package #:pg)

(defun explain-set-operation-command (kind)
  (format nil "~a~:[~; All~]" (string-capitalize (sql-set-operation-name kind))
          (member kind '(:intersect-all :except-all))))

(defun physical-plan-node-label (node relations)
  (case (first node)
    (:seq-scan
     (let* ((relation (physical-scan-relation node relations))
            (table (getf relation :table)))
       (select-path-description table (make-select-scan-path :kind :seq-scan))))
    ((:index-scan :index-only-scan)
     (let* ((relation (physical-scan-relation node relations))
            (table (getf relation :table))
            (path (physical-scan-path node relation)))
       (select-path-description table path)))
    (:bitmap-heap-scan
     (format nil "Bitmap Heap Scan on ~a" (pg-class-name (getf (physical-scan-relation node relations) :table))))
    (:bitmap-index-scan (format nil "Bitmap Index Scan on ~a" (third node)))
    (:bitmap-and "BitmapAnd")
    (:bitmap-or "BitmapOr")
    (:result "Result")
    (:append "Append")
    (:set-op
     (destructuring-bind (kind strategy keys) (second node)
       (declare (ignore keys))
       (format nil "~:[SetOp~;HashSetOp~] ~a"
               (eq strategy :hashed) (explain-set-operation-command kind))))
    (:recursive-union "Recursive Union")
    (:worktable-scan (format nil "WorkTable Scan on ~a" (sql-cte-name (getf (physical-scan-relation node relations) :cte))))
    (:subquery-scan
     (let ((relation (physical-scan-relation node relations)))
       (format nil "Subquery Scan~@[ on ~a~]" (getf relation :alias))))
    (:with-ctes "WITH")
    (:cte-scan (format nil "CTE Scan on ~a" (sql-cte-name (getf (physical-scan-relation node relations) :cte))))
    (:filter "Filter")
    (:project "Project")
    (:project-set "ProjectSet")
    (:window "WindowAgg")
    (:window-input "Window Key Projection")
    (:sort "Sort")
    (:top-n (format nil "Top-N Sort (limit ~a)" (third node)))
    (:limit "Limit")
    (:hash-aggregate "HashAggregate")
    (:sorted-aggregate "GroupAggregate")
    (:hash-distinct "HashDistinct")
    ((:sorted-distinct :distinct-on) "Unique")
    (:hash-distinct-on "HashAggregate")
    (:hash-join (format nil "Hash ~a Join" (string-capitalize (getf (second node) :type))))
    (:merge-join "Merge Left Join")
    (:nested-loop-join
     (format nil "Nested Loop ~a Join"
             (case (getf (second node) :type)
               (:inner "Inner")
               (:left "Left")
               (:right "Right")
               (:full "Full")
               (:cross "Cross")
               (otherwise ""))))
    (otherwise (string-downcase (symbol-name (first node))))))

(defun plan-node-average-time-ms (ticks loops)
  (internal-time-ticks->milliseconds (/ ticks loops)))

(defun map-explain-dependent-plans (function plan relations)
  "Visit each separately planned expression subquery and CTE in display order."
  (let ((*subquery-registered-relations* (or *subquery-registered-relations* relations)))
    (labels ((visit (child relationship label)
               (let ((child-relations (subquery-registered-relations child)))
                 (reconcile-query-plan-access-paths child child-relations)
                 (funcall function child child-relations relationship label))))
      (loop for descriptor in (query-plan-expression-subplans plan)
            for number from 1
            for kind = (sql-subplan-kind descriptor)
            for relationship = (if (and (member kind '(:scalar :exists :array))
                                        (not (member 1 (sql-subplan-depths descriptor))))
                                   "InitPlan" "SubPlan")
            do (visit (sql-subplan-plan descriptor) relationship
                      (format nil "~a ~d (~a)" relationship number
                              (string-downcase (symbol-name kind)))))
      (dolist (definition (query-plan-cte-definitions plan))
        (when (sql-cte-shared-p definition)
          (visit (sql-cte-plan definition) "InitPlan"
                 (format nil "CTE ~a (shared)" (sql-cte-name definition)))))
      (dolist (node (collect-query-plan-nodes (query-plan-physical plan)))
        (when (eq (first node) :cte-scan)
          (let* ((relation (physical-scan-relation node relations))
                 (reference (getf relation :cte-reference-plan)))
            (when reference
              (visit reference "SubPlan"
                     (format nil "CTE ~a (per reference)"
                             (sql-cte-name (getf relation :cte)))))))))))

(defun explain-execution-tree (node)
  "Build the displayed tree using the original nodes as instrumentation keys."
  (if (member (first node) '(:distinct-on :hash-distinct-on))
      (let* ((sort (third node))
             (project (third sort))
             (set-node (postponable-sort-project-set sort project node))
             (input (explain-execution-tree (if set-node (third set-node) project)))
             (sorted
               (cond ((eq (first node) :distinct-on) (list node (list sort input)))
                     ((plusp (fourth node)) (list sort (list node input)))
                     (t (list node input)))))
        (if set-node (list project (list set-node sorted)) sorted))
      (let* ((project (when (member (first node) '(:sort :top-n))
                        (physical-buffered-node-child node)))
             (set-node (when project (postponable-sort-project-set node project))))
        (if set-node
            (list project
                  (list set-node (list node (explain-execution-tree (third set-node)))))
            (cons node (mapcar #'explain-execution-tree
                               (physical-plan-node-children node)))))))

(defun explain-plan-shape-id (plan relations)
  "Identify an admitted physical tree by node kinds, scan objects and join shape."
  (labels ((node-shape (tree)
             (let* ((node (car tree))
                    (kind (first node)))
               (list kind
                     (case kind
                       ((:seq-scan :bitmap-heap-scan) (third node))
                       (:bitmap-index-scan (second node))
                       ((:index-scan :index-only-scan) (list (third node) (fourth node)))
                       (:nested-loop-join (getf (second node) :type)))
                     (mapcar #'node-shape (cdr tree)))))
           (plan-shape (current registered)
             (let ((dependent nil))
               (map-explain-dependent-plans
                (lambda (child child-relations relationship label)
                  (declare (ignore label))
                  (push (list relationship (plan-shape child child-relations)) dependent))
                current registered)
               (list (node-shape (explain-execution-tree (query-plan-physical current))) (nreverse dependent)))))
    (statement-shape-id (cons :physical-plan (plan-shape plan relations)) 1)))

(defun explain-filter-count-label (node)
  (case (first node)
    (:filter "Rows Removed by Filter")
    ((:nested-loop-join :hash-join) "Rows Removed by Join Filter")))

(defun write-explain-resource-usage (stream usage json-p)
  "Write native storage and spill counters at a query or plan-node boundary."
  (let ((reads (statement-resource-usage-relation-reads usage))
        (hits (statement-resource-usage-clean-cache-hits usage))
        (writes (statement-resource-usage-relation-writes usage))
        (spill-reads (statement-resource-usage-spill-read-bytes usage))
        (spill-writes (statement-resource-usage-spill-written-bytes usage))
        (wal-records (statement-resource-usage-wal-records usage))
        (wal-bytes (statement-resource-usage-wal-bytes usage)))
    (if json-p
        (format stream ",\"Native Relation Reads\":~d,\"Native Clean Cache Hits\":~d,~
                        \"Native Relation Writes\":~d,\"Native Spill Read Bytes\":~d,~
                        \"Native Spill Written Bytes\":~d,\"Native WAL Records\":~d,\"Native WAL Bytes\":~d"
                reads hits writes spill-reads spill-writes wal-records wal-bytes)
        (format stream
                "Native Buffers: relation reads=~d clean cache hits=~d relation writes=~d spill read bytes=~d spill written bytes=~d WAL records=~d WAL bytes=~d"
                reads hits writes spill-reads spill-writes wal-records wal-bytes))))

(defun write-explain-sort-methods (stream methods json-p)
  "Report the native sort methods seen across this node's executions."
  (flet ((label (method)
           (ecase method
             (:in-memory "in-memory stable sort")
             (:top-n-heap "top-N heap")
             (:external-runs "external run concatenation")
             (:external-merge "external merge")))
         (disk-p (method) (member method '(:external-runs :external-merge))))
    (let ((name (format nil "~{~a~^, ~}" (mapcar #'label methods)))
          (space (cond ((every #'disk-p methods) "Disk")
                       ((some #'disk-p methods) "Mixed")
                       (t "Memory"))))
      (if json-p
          (format stream ",\"Sort Method\":~s,\"Sort Space Type\":~s" name space)
          (format stream "Sort Method: ~a  Space Type: ~a" name space)))))

(defun write-explain-decimal (stream value &optional (places 2))
  "Write costs, rows and milliseconds without FORMAT's float conversion buffers.
Below 2^40 scaled units the spacing is at most 2^-13. Use FORMAT near
halfway cases, for larger magnitudes, signed values and other types."
  (let ((scale (ecase places (2 100) (3 1000))))
    (when (and (typep value 'double-float) (plusp (float-sign value))
               (< value (if (= places 2) 1.0d10 1.0d9)))
      (multiple-value-bind (units remainder) (round (* value scale))
        (when (< (abs remainder) 0.499d0)
          (multiple-value-bind (whole fraction) (floor units scale)
            (format stream "~d.~v,'0d" whole places fraction))
          (return-from write-explain-decimal))))
    (format stream "~,vf" places value)))

(defun write-explain-index-only-stats (stream stats json-p)
  "Report candidate heap fetches, page acquisitions and leaf returns
across loops. A second fetch from the same pin acquires no new page."
  (with-slots (heap-fetches heap-reads vm-reads returns) stats
    (if json-p
        (format stream ",~s:~d,~s:~d,~s:~d,~s:~d"
                "Heap Fetches" heap-fetches "Native Heap Page Reads" heap-reads
                "Native VM Page Reads" vm-reads "Native Index Returns" returns)
        (format stream "Heap Fetches: ~d  Heap Page Reads: ~d  VM Page Reads: ~d  Index Returns: ~d"
                heap-fetches heap-reads vm-reads returns))))

(defun write-explain-bitmap-stats (stream stats json-p)
  "Report total page visits and candidate rows, with the largest build's
array charge across rescans. An exact offset still requires recheck."
  (with-slots (exact lossy rechecked bytes all-pages-p) stats
    (if json-p
        (format stream ",~s:~d,~s:~d,~s:~d,~s:~d,~s:~a"
                "Exact Heap Blocks" exact "Lossy Heap Blocks" lossy
                "Native Rechecked Rows" rechecked "Native Bitmap Bytes" bytes
                "Native All Pages" (if all-pages-p "true" "false"))
        (format stream "Heap Blocks: exact=~d lossy=~d  Rechecked Rows: ~d  Bitmap Bytes: ~d~:[~;  ALL_PAGES~]"
                exact lossy rechecked bytes all-pages-p))))

(defun format-query-plan (plan &optional registered-relations analyze-p
                                 execution-time nested-p)
  "Format the selected physical tree for EXPLAIN, with run stats if requested."
  (let ((relations (or registered-relations
                       (getf (query-plan-prepared plan) :relations))))
    (with-output-to-string (stream)
      (labels ((print-node (tree depth &aux (node (car tree)))
                 (format stream "~a~a"
                         (make-string (* depth 2) :initial-element #\Space)
                         (physical-plan-node-label node relations))
                 (let ((removed (partition-subplans-removed node)))
                   (when removed (format stream " (Subplans Removed: ~d)" removed)))
                 (let* ((metadata (gethash node (query-plan-metadata plan)))
                        (estimated (and metadata (plan-node-metadata-estimated-rows metadata))))
                   (when estimated
                     (let ((cost (plan-node-metadata-estimated-cost metadata)))
                       (if cost
                           (progn
                             (write-string " (cost=" stream)
                             (write-explain-decimal stream (plan-node-metadata-estimated-startup-cost metadata))
                             (write-string ".." stream)
                             (write-explain-decimal stream cost)
                             (format stream " rows=~d)" estimated))
                           (format stream " (rows=~d)" estimated)))))
                 (when analyze-p
                   (let* ((metadata (gethash node
                                             (query-plan-metadata plan)))
                          (loops (and metadata
                                      (plan-node-metadata-actual-loops metadata))))
                     (cond
                       ((not (and loops (plusp loops)))
                        (write-string " (never executed)" stream))
                       ((eq *query-plan-instrumentation-p* :rows)
                        (format stream " (actual rows=~,2f loops=~d)"
                                (float (plan-node-metadata-actual-rows metadata) 1.0d0)
                                loops))
                       (t
                        (format stream
                                " (actual time=~,3f..~,3f rows=~,2f loops=~d)"
                                (plan-node-average-time-ms
                                 (plan-node-metadata-actual-startup-time-ticks
                                  metadata)
                                 loops)
                                (plan-node-average-time-ms
                                 (plan-node-metadata-actual-total-time-ticks
                                  metadata)
                                 loops)
                                (float
                                 (plan-node-metadata-actual-rows metadata)
                                 1.0d0)
                                loops)))
                     (let ((label (explain-filter-count-label node)))
                       (when (and label loops (plusp loops)
                                  (plusp (plan-node-metadata-filtered-row-count metadata)))
                         (format stream " (~a: ~d)" label
                                 (round (plan-node-metadata-filtered-row-count metadata) loops))))
                     (when (eq (first node) :index-only-scan)
                       (format stream "~%~v@T" (+ 2 (* depth 2)))
                       (write-explain-index-only-stats
                        stream (or (and metadata (plan-node-metadata-index-only-stats metadata))
                                   (make-index-only-stats)) nil))
                     (when (and metadata (plan-node-metadata-bitmap-stats metadata))
                       (format stream "~%~v@T" (+ 2 (* depth 2)))
                       (write-explain-bitmap-stats stream (plan-node-metadata-bitmap-stats metadata) nil))
                     (when (and metadata (plan-node-metadata-sort-methods metadata))
                       (format stream "~%~v@T" (+ 2 (* depth 2)))
                       (write-explain-sort-methods stream (plan-node-metadata-sort-methods metadata) nil))
                     (when (and metadata (plan-node-metadata-resources metadata))
                       (format stream "~%~v@T" (+ 2 (* depth 2)))
                       (write-explain-resource-usage stream (plan-node-metadata-resources metadata) nil))))
                 (dolist (child (cdr tree))
                   (terpri stream)
                   (print-node child (1+ depth)))))
        (print-node (explain-execution-tree (query-plan-physical plan)) 0)
        (map-explain-dependent-plans
         (lambda (child child-relations relationship label)
           (declare (ignore relationship))
           (format stream "~%  ~a" label)
           (dolist (line (uiop:split-string
                          (format-query-plan child child-relations analyze-p nil t)
                          :separator (string #\Newline)))
             (format stream "~%    ~a" line)))
         plan relations)
        (when (and analyze-p (not nested-p))
          (terpri stream)
          (format stream "Execution Time: ~,3f ms" (or execution-time 0.0d0)))))))
