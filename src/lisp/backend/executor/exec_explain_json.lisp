;;;; exec_explain_json.lisp -- JSON EXPLAIN rendering and EXPLAIN dispatch.

(in-package #:pg)

(defun write-explain-json-node-identity (stream node relations)
  "Write structural scan names separately from their catalog object names."
  (let ((kind (first node)))
    (case kind
      ((:seq-scan :index-scan :index-only-scan)
       (let* ((relation (physical-scan-relation node relations))
              (table (getf relation :table))
              (index-p (not (eq kind :seq-scan))))
         (write-string (ecase kind
                         (:index-scan "\"Node Type\":\"Index Scan\",\"Relation Name\":")
                         (:index-only-scan "\"Node Type\":\"Index Only Scan\",\"Relation Name\":")
                         (:seq-scan "\"Node Type\":\"Seq Scan\",\"Relation Name\":"))
                       stream)
         (sql-jsonb-write-string (pg-class-name table) stream)
         (when index-p
           (write-string (if (eq (eighth node) :backward)
                             ",\"Scan Direction\":\"Backward\",\"Index Name\":"
                             ",\"Scan Direction\":\"Forward\",\"Index Name\":") stream)
           (let ((index (select-scan-path-index (physical-scan-path node relation))))
             (sql-jsonb-write-string (pg-index-name index) stream)
             (unless (btree-index-p index)
               (format stream ",\"Native Index Method\":\"~(~a~)\",\"Native Candidate\":\"~a\""
                       (pg-index-method index) (if (block-range-index-p index) "Block Range" "TID")))))))
      (:bitmap-heap-scan
       (write-string "\"Node Type\":\"Bitmap Heap Scan\",\"Relation Name\":" stream)
       (sql-jsonb-write-string (pg-class-name (getf (physical-scan-relation node relations) :table)) stream))
      (:bitmap-index-scan
       (format stream "\"Node Type\":\"Bitmap Index Scan\",\"Native Index Method\":\"~(~a~)\",\"Index Name\":"
               (fourth node))
       (sql-jsonb-write-string (third node) stream))
      ((:cte-scan :worktable-scan :subquery-scan)
       (let* ((relation (physical-scan-relation node relations))
              (node-type (ecase kind
                           (:cte-scan "CTE Scan")
                           (:worktable-scan "WorkTable Scan")
                           (:subquery-scan "Subquery Scan")))
              (cte (getf relation :cte))
              (alias (getf relation :alias)))
         (write-string "\"Node Type\":" stream)
         (sql-jsonb-write-string node-type stream)
         (when cte
           (write-string ",\"CTE Name\":" stream)
           (sql-jsonb-write-string (sql-cte-name cte) stream))
         (when alias
           (write-string ",\"Alias\":" stream)
           (sql-jsonb-write-string alias stream))))
      (:hash-join (format stream "~s:~s,~s:~s,~s:~s" "Node Type" "Hash Join" "Join Type"
                          (string-capitalize (getf (second node) :type))
                          "Build Side" (if (getf (second node) :build-left-p) "Left" "Right")))
      (:merge-join
       (format stream "~s:~s,~s:~s" "Node Type" "Merge Join" "Join Type" "Left"))
      (:nested-loop-join
       (let ((join-type (getf (second node) :type)))
         (format stream "~s:~s,~s:~s" "Node Type" "Nested Loop" "Join Type"
                 (if (eq join-type :cross) "Inner" (string-capitalize (symbol-name join-type))))))
      (:append
       (write-string "\"Node Type\":\"Append\"" stream)
       (let ((removed (partition-subplans-removed node)))
         (when removed (format stream ",\"Subplans Removed\":~d" removed))))
      (:set-op
       (destructuring-bind (operation strategy keys) (second node)
         (declare (ignore keys))
         (format stream "~s:~s,~s:~s,~s:~s" "Node Type" "SetOp" "Strategy"
                 (if (eq strategy :hashed) "Hashed" "Sorted")
                 "Command" (explain-set-operation-command operation))))
      (:hash-distinct-on
       (write-string "\"Node Type\":\"Aggregate\",\"Strategy\":\"Hashed\"" stream))
      (otherwise
       (write-string "\"Node Type\":" stream)
       (sql-jsonb-write-string (physical-plan-node-label node relations) stream)))))

(defun format-query-plan-json (plan relations analyze-p timing-p execution-time &optional planning-time resources query-id temp-peak)
  "Encode the selected physical plan and its available execution statistics."
  (with-output-to-string (stream)
    (labels ((write-node (tree plan relations &optional root-p relationship label
                          &aux (node (car tree)))
               (write-char #\{ stream)
               (write-explain-json-node-identity stream node relations)
               (when relationship
                 (write-string ",\"Parent Relationship\":" stream)
                 (sql-jsonb-write-string relationship stream))
               (when label
                 (write-string ",\"Subplan Name\":" stream)
                 (sql-jsonb-write-string label stream))
               (let* ((metadata (gethash node (query-plan-metadata plan)))
                      (estimated (and metadata (plan-node-metadata-estimated-rows metadata))))
                 (when estimated
                   (let ((cost (plan-node-metadata-estimated-cost metadata)))
                     (when cost
                       (write-string ",\"Startup Cost\":" stream)
                       (write-explain-decimal stream (plan-node-metadata-estimated-startup-cost metadata))
                       (write-string ",\"Total Cost\":" stream)
                       (write-explain-decimal stream cost)))
                   (format stream ",\"Plan Rows\":~d" estimated)))
               (when analyze-p
                 (let* ((metadata (gethash node (query-plan-metadata plan)))
                        (loops (if metadata (plan-node-metadata-actual-loops metadata) 0))
                        (rows (if (plusp loops) (plan-node-metadata-actual-rows metadata) 0)))
                   (write-string ",\"Actual Rows\":" stream)
                   (write-explain-decimal stream (float rows 1.0d0))
                   (format stream ",\"Actual Loops\":~d" loops)
                   ;; B-tree quals are exact. Lossy candidates are
                   ;; rechecked and counted by the parent filter.
                   (when (and (member (first node) '(:index-scan :index-only-scan)) (fifth node)
                              (btree-index-p (select-scan-path-index
                                              (physical-scan-path node (physical-scan-relation node relations)))))
                     (write-string ",\"Rows Removed by Index Recheck\":0" stream))
                   (let ((label (explain-filter-count-label node)))
                     (when label
                       (format stream ",~s:~d" label
                               (if (plusp loops)
                                   (round (plan-node-metadata-filtered-row-count metadata) loops)
                                   0))))
                   (when (eq (first node) :index-only-scan)
                     (write-explain-index-only-stats
                      stream (or (and metadata (plan-node-metadata-index-only-stats metadata))
                                 (make-index-only-stats)) t))
                   (when (and metadata (plan-node-metadata-bitmap-stats metadata))
                     (write-explain-bitmap-stats stream (plan-node-metadata-bitmap-stats metadata) t))
                   (when (and metadata (plan-node-metadata-sort-methods metadata))
                     (write-explain-sort-methods stream (plan-node-metadata-sort-methods metadata) t))
                   (when (and metadata (plan-node-metadata-resources metadata))
                     (write-explain-resource-usage stream (plan-node-metadata-resources metadata) t))
                   (when (and metadata (plan-node-metadata-hash-join-stats metadata))
                     (let ((stats (plan-node-metadata-hash-join-stats metadata)))
                       (let ((probes (hash-join-stats-key-probes stats)))
                         (format stream ",~s:~d"
                                 (if probes "Native Hash Key Probes" "Native Hash Candidates")
                                 (or probes (hash-join-stats-candidates stats))))
                       (format stream ",~s:~d,~s:~d,~s:~d"
                               "Native Hash Spill Batches" (hash-join-stats-spill-batches stats)
                               "Native Hash Build Blocks" (hash-join-stats-build-blocks stats)
                               "Native Hash Peak Build Bytes" (hash-join-stats-peak-build-bytes stats))))
                   (when timing-p
                     (write-string ",\"Actual Startup Time\":" stream)
                     (write-explain-decimal stream
                                            (if (plusp loops)
                                                (plan-node-average-time-ms (plan-node-metadata-actual-startup-time-ticks metadata) loops)
                                                0.0d0) 3)
                     (write-string ",\"Actual Total Time\":" stream)
                     (write-explain-decimal stream
                                            (if (plusp loops)
                                                (plan-node-average-time-ms (plan-node-metadata-actual-total-time-ticks metadata) loops)
                                                0.0d0) 3))))
               (let ((opened-p nil))
                 (flet ((write-child (child child-plan child-relations
                                      &optional child-root-p child-relationship child-label)
                          (if opened-p
                              (write-char #\, stream)
                              (progn
                                (write-string ",\"Plans\":[" stream)
                                (setf opened-p t)))
                          (write-node child child-plan child-relations
                                      child-root-p child-relationship child-label)))
                   (loop for child in (cdr tree)
                         for position from 0
                         for role = (cond ((member (first node) '(:append :bitmap-and :bitmap-or)) "Member")
                                          ((eq (first node) :subquery-scan) "Subquery")
                                          ((zerop position) "Outer")
                                          ((= position 1) "Inner"))
                         do (write-child child plan relations nil role))
                   (when root-p
                     (map-explain-dependent-plans
                      (lambda (child-plan child-relations child-relationship child-label)
                        (write-child (explain-execution-tree (query-plan-physical child-plan))
                                     child-plan child-relations
                                     t child-relationship child-label))
                      plan relations)))
                 (when opened-p (write-char #\] stream)))
               (write-char #\} stream)))
      (write-string "[{\"Plan\":" stream)
      (write-node (explain-execution-tree (query-plan-physical plan)) plan relations t)
      (when query-id
        (format stream ",\"Query Identifier\":~d,\"Plan Identifier\":~d"
                query-id (explain-plan-shape-id plan relations)))
      (when planning-time
        (write-string ",\"Planning Time\":" stream)
        (write-explain-decimal stream planning-time 3))
      (when analyze-p
        (write-string ",\"Execution Time\":" stream)
        (write-explain-decimal stream execution-time 3))
      (when resources
        (write-explain-resource-usage stream resources t))
      (when temp-peak
        (format stream ",\"Native Peak Temp Bytes\":~d" temp-peak))
      (write-string "}]" stream))))

(defun render-explain (ast &optional before-plan)
  "Render EXPLAIN, calling BEFORE-PLAN after SELECT analysis and before planning."
  (declare (dynamic-extent before-plan) (special *query-execution-owner*))
  (with-partition-plan-retry (check)
    (let* ((analyze-p (getf ast :analyze-p))
           (timing-p (getf ast :timing-p t))
           (descriptor-error (getf ast :descriptor-error))
           (option-error (getf ast :option-error))
           (json-p (eq (getf ast :format) :json))
           (planning-start (when (and analyze-p json-p) (get-internal-real-time)))
           (resources (when (getf ast :buffers-p) (make-statement-resource-usage)))
           (query-id nil)
           (plan (let ((*statement-resource-usage* (if analyze-p *statement-resource-usage* resources))
                       (*explain-estimates-p* (getf ast :costs-p json-p)))
                   (multiple-value-bind (prepared routine-map)
                       (let ((*select-analysis-only-p* (or *select-analysis-only-p*
                                                           descriptor-error option-error)))
                         (prepare-select (getf ast :statement) :explain))
                     (when descriptor-error (apply #'ereport descriptor-error))
                     (when before-plan (funcall before-plan))
                     (when option-error (apply #'ereport option-error))
                     (setf prepared (bind-select-portal-inline-routines prepared routine-map))
                     (when (and json-p *statement-statistics-store*)
                       (setf query-id (statement-select-fingerprint prepared)))
                     (plan-prepared-select prepared))))
           (planning-time (when planning-start
                            (internal-time-ticks->milliseconds
                             (- (get-internal-real-time) planning-start))))
           (*query-plan-instrumentation-p* (and analyze-p (if timing-p t :rows)))
           (description nil)
           (temp-peak nil)
           (execution-time 0.0d0))
      (labels ((prepare-explain (registered)
                 (when analyze-p
                   (let ((started (get-internal-real-time))
                         (*statement-resource-usage* (or resources *statement-resource-usage*))
                         (*query-temp-space-sample* (when resources (make-query-temp-space-sample))))
                     (map-query-plan-rows
                      plan registered
                      (lambda (row)
                        (declare (ignore row))
                        nil)
                      :projected-only-p t)
                     (setf execution-time
                           (internal-time-ticks->milliseconds
                            (- (get-internal-real-time) started))
                           temp-peak (when *query-temp-space-sample*
                                       (query-temp-space-sample-peak-bytes *query-temp-space-sample*)))))
                 (setf description
                       (if json-p
                           (format-query-plan-json plan registered analyze-p timing-p
                                                   execution-time planning-time resources query-id temp-peak)
                           (let ((text (format-query-plan plan registered analyze-p execution-time)))
                             (if resources
                                 (with-output-to-string (output)
                                   (write-line text output)
                                   (write-explain-resource-usage output resources nil)
                                   (when temp-peak
                                     (format output "~%Native Peak Temp Bytes: ~d" temp-peak)))
                                 text))))))
        (call-with-admitted-select-plan
         plan #'prepare-explain :partition-check #'check
         :execution-snapshot-p (and analyze-p (or *fresh-routine-statement-p*
                                                  (and (not before-plan) (null *query-execution-owner*))))))
      description)))

(defun explain-output-type (ast)
  (if (eq (getf ast :format) :json) :json :text))

(defun explain-result-column (ast)
  "Describe the single column shared by simple and extended EXPLAIN."
  (make-result-column :name "QUERY PLAN"
                      :type-oid (type-oid (explain-output-type ast))
                      :typlen -1 :typmod -1))

(defun map-explain-output (ast output start limit receive)
  "Emit up to LIMIT rendered rows and return the next offset and completion status."
  (declare (dynamic-extent receive))
  (let ((json-p (eq (getf ast :format) :json))
        (length (length output)))
    (loop while (< start length)
          for end = (and (not json-p) (position #\Newline output :start start))
          for count from 1
          do (funcall receive (if json-p output (subseq output start end)))
             (setf start (if end (1+ end) length))
             (when (= count limit)
               (return (values start nil)))
          finally (return (values start t)))))

(defun send-explain-output (stream ast output start limit)
  "Send up to LIMIT output rows and return the next offset and completion status."
  (map-explain-output ast output start limit
                      (lambda (value) (send-data-row-text stream (list value)))))

(defun exec-explain (stream ast)
  (let ((description (render-explain ast)))
    (send-row-description stream (list (explain-result-column ast)))
    (send-explain-output stream ast description 0 0)
    (send-command-complete stream "EXPLAIN")))
