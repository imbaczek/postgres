;;;; Resolve an execution plan and register mutation targets, snapshots and readers.

(in-package #:pg)

(defvar *dml-bound-preparation* nil)

(defun prepare-observed-dml (ast store toplevel)
  "Return the preparation, optional observation, and analyzed DML query ID."
  (unless (and *backend* *statement-statistics-store*)
    (return-from prepare-observed-dml (prepare-dml-subqueries ast)))
  (with-statement-planning ((analyzed (analyze-dml-subqueries ast))
                            (query-id (statement-dml-fingerprint (getf ast :type) analyzed))
                            ((prepared) (plan-dml-subqueries analyzed))
                            ticks (and store (statement-track-planning-p)))
    (values prepared
            (begin-planned-statement-observation
             store toplevel query-id ticks (getf ast :normalized-statement-text))
            query-id)))

(defun call-with-observed-dml (ast function)
  "Share one resolved plan between fingerprinting and ordinary DML execution."
  (declare (dynamic-extent function))
  (if (and *dml-bound-preparation* (eq ast (car *dml-bound-preparation*)))
      (funcall function)
      (with-dml-plan-retry
        (if (not (and *backend* *statement-statistics-store*))
            (let ((*dml-statement-observation* nil))
              (funcall function))
            (multiple-value-bind (store toplevel) (statement-tracking-store)
              (multiple-value-bind (prepared observation) (prepare-observed-dml ast store toplevel)
                (let ((*dml-bound-preparation* (cons ast prepared))
                      (*dml-statement-observation* observation))
                  (multiple-value-prog1
                      (call-with-statement-execution-slice observation function)
                    (finish-statement-observation observation :success)))))))))

(defun dml-execution-preparation (ast)
  (cond ((and *dml-bound-preparation* (eq ast (car *dml-bound-preparation*)))
         (cdr *dml-bound-preparation*))
        ((and *simple-dml-cache* (eq ast *simple-query-statement*)
              (member (getf ast :type) '(:update :delete))
              (not *statement-statistics-store*) (not *prepared-routine-bindings*)
              (not *query-plan-instrumentation-p*) (not (backend-catalog-transaction *backend*)))
         (prepare-simple-dml ast))
        (t (prepare-dml-subqueries ast))))

(defun revalidate-subquery-relations (relations)
  "Revalidate DML subquery reader relations and return RELATIONS."
  (revalidate-select-relations relations)
  relations)

(defun dml-target-actions (prepared)
  "Return every possible command, including arms that find no rows."
  (ecase (getf prepared :dml-type)
    (:update '(:update))
    (:delete '(:delete))
    (:insert (if (eq :update (getf (getf prepared :conflict) :action))
                 '(:insert :update) '(:insert)))
    (:merge (remove-duplicates (mapcar (lambda (arm) (getf arm :action)) (getf prepared :arms))))))

(defun dml-foreign-key-readers (table prepared)
  "Read both ends of each foreign key under one catalog lock. A concurrent
drop may retire a constraint and its referenced table in a single commit."
  (with-write-lock
    (let* ((actions (dml-target-actions prepared))
           (incoming (when (or (member :update actions) (member :delete actions))
                       (referencing-foreign-keys-locked table)))
           (outgoing (when (or (member :insert actions) (member :update actions))
                       (pg-class-foreign-keys table))))
      (flet ((retired ()
               ;; A stale plan can lose its referenced object before we
               ;; even have a complete set for the pre-grant check.
               (when *dml-admission-check* (funcall *dml-admission-check*))
               (ereport "40001" "foreign key target changed during write admission")))
        (values (append (mapcar #'car incoming)
                        (mapcar (lambda (constraint)
                                  (or (find-table-by-oid (pg-foreign-key-referenced-table-oid constraint))
                                      (retired)))
                                outgoing))
                (mapcar (lambda (constraint)
                          (or (find-index-by-oid (pg-foreign-key-referenced-index-oid constraint))
                              (retired)))
                        (append outgoing (mapcar #'cdr incoming)))
                actions)))))

(defun register-dml-subquery-relations (prepared &optional (bind-xid nil bind-p))
  ;; Admit the target write and every source read together. Registering the target
  ;; first can deadlock with an index builder waiting on that writer while blocking
  ;; a source reader. Admission excludes ordinary conflicting DDL. Concurrent
  ;; index readiness can change, so insertion rechecks the ready set under tree leases.
  ;; Check the portal's advertised shape before admission or any target write.
  (when *select-suppress-description*
    (check-result-column-shape
     (mapcar #'target->result-column (getf prepared :returning))
     *select-expected-result-columns*))
  (let* ((bound (getf prepared :bound-dml-sources))
         (table (if bound (bound-partition-table (getf prepared :table)) (getf prepared :table)))
         (relfilenode (pg-class-relfilenode table))
         (routing (prepare-partition-routing prepared table))
         (targets (when routing (partition-routing-targets routing)))
         (target-toast (pg-class-toast table))
         (target-toast-nodes (toast-storage-nodes target-toast))
         (relations (mapcar #'copy-list
                            (append (when (getf prepared :insert-source-plan)
                                      (getf (query-plan-prepared (getf prepared :insert-source-plan)) :relations))
                                    (when (getf prepared :dml-source-plan)
                                      (getf (query-plan-prepared (getf prepared :dml-source-plan)) :relations))
                                    (expression-subquery-relations prepared)
                                    (query-cte-relations prepared)
                                    (routine-partition-readers prepared))))
         (xid (or bind-xid (get-current-xid))))
    (when bound
      (dolist (spec relations)
        (when (partition-scan-spec-p spec)
          (setf (getf spec :table) (bound-partition-table (getf spec :table))))))
    (multiple-value-bind (counterparts indexes actions) (dml-foreign-key-readers table prepared)
      (register-relation-accesses
       (cons (table-admission-node table)
             (loop for target in targets collect (pg-class-relfilenode (partition-target-table target))))
       (append target-toast-nodes (partition-write-readers targets)
               (select-relation-reader-relfilenodes relations)
               (remove (table-admission-node table) (mapcan #'catalog-relation-storage-nodes counterparts) :test #'=)
               (mapcar #'pg-index-relfilenode indexes))
       ;; Even an empty set of foreign keys can change while waiting for
       ;; ALTER TABLE. Retry before ownership, side effects or row output.
       xid *dml-admission-check*)
      (with-write-lock
        (dolist (counterpart counterparts) (ensure-current-table counterpart))
        (dolist (index indexes)
          (unless (eq index (find-index-by-oid (pg-index-oid index)))
            (ereport "40001" "referenced index changed during write admission")))
        ;; A direct write may have waited for ATTACH to install a new
        ;; constraint or for DETACH to remove one. Keep the granted scan
        ;; set for a parent, and refresh a direct target before projecting.
        (let ((current (admitted-partition-table table)))
          (unless routing (setf table current)))
        (validate-partition-targets targets)
        (unless (toast-storage-current-p table target-toast target-toast-nodes)
          (ereport "0A000" "TOAST storage changed during query planning"))
        (unless (eq (getf prepared :columns) (pg-class-columns table))
          (ereport "0A000" "table definition changed during query planning"))
        (refresh-on-conflict-arbiters table (getf prepared :conflict))
        (revalidate-subquery-relations relations)
        (unless bind-p
          (dolist (kind actions)
            (when (member kind '(:update :delete))
              (check-publication-change table kind (visible-publications)))))))
    (when (and target-toast-nodes (< (buf-nblocks (second target-toast-nodes)) 2))
      (ereport "XX001" "TOAST index is missing"))
    (values table relfilenode xid relations
            (append (when target-toast-nodes (list (second target-toast-nodes)))
                    (query-plan-index-relfilenodes
                     (%make-query-plan :physical '(:result)) relations))
            routing)))

(defun execute-admitted-dml (prepared function table relfilenode xid relations domain)
  ;; Target scans and unique probes repeatedly check the same XIDs.
  ;; Keep the cache on the stack even for a single-row statement.
  (let* ((*dml-admission-check* nil)
         (*active-dml-target-oids* (cons (pg-class-oid table) *active-dml-target-oids*))
         (cache (when (and (null *clog-terminal-status-cache*)
                           (or (getf prepared :conflict)
                               (member (getf prepared :dml-type) '(:update :delete :merge))))
                  (make-clog-terminal-status-cache)))
         (*clog-terminal-status-cache* (or cache *clog-terminal-status-cache*))
         ;; Reuse the path while keeping WAL and file existence checks live.
         (*smgr-visibility-probe* (when relfilenode (make-smgr-visibility-probe relfilenode)))
         (*dml-column-defaults* (getf prepared :column-defaults))
         (*subquery-execution-active-p* t)
         (*subquery-result-cache* :deferred)
         (*subquery-registered-relations* relations)
         (*subquery-outer-frames* nil)
         (*correlated-set-subplans* (getf prepared :correlated-set-subplans))
         (*iterator-index-scan-domain-p* t)
         (*select-index-scans* *select-index-scans*))
    (declare (dynamic-extent cache))
    (call-with-query-cte-execution
     (null *query-execution-owner*)
     (lambda ()
       (call-with-select-index-lease-domain
        domain
        (lambda ()
          (detach-select-index-scans)
          (call-with-cte-definitions
           (getf prepared :ctes)
           (lambda ()
             (call-with-dml-returning-spool
              (getf prepared :returning)
              (lambda () (funcall function table relfilenode xid)))))))))))

(defun call-with-dml-subqueries (prepared function)
  (multiple-value-bind (table relfilenode xid relations domain *partition-routing*)
      (register-dml-subquery-relations prepared)
    (flet ((execute ()
             (execute-admitted-dml prepared function table relfilenode xid relations domain)))
      (if (and *dml-admission-check* (not (getf prepared :copy-from-p))
               (fresh-partition-snapshot-p relations *partition-routing*))
          (with-statement-snapshot (snap (lambda (token) (statement-start token nil)))
            (execute))
          (execute)))))

(defun bind-dml-portal-relations (prepared xid)
  "Retain the scan set, including an empty one, for Execute. Resolve
destination-only leaves again there. A savepoint may have discarded
storage created after Bind."
  (multiple-value-bind (table node reader relations domain routing)
      (register-dml-subquery-relations prepared xid)
    (declare (ignore node reader domain))
    (cond
      ((or routing (some #'partition-scan-spec-p relations))
       (let ((sources (map 'vector #'partition-target-table
                           (when routing (partition-routing-sources routing)))))
         (push table *query-executor-tables*)
         (loop for source across sources do (push source *query-executor-tables*))
         (dolist (spec relations)
           (when (select-relation-needs-gate-p spec)
             (push (getf spec :table) *query-executor-tables*)))
         (list* :bound-dml-sources sources prepared)))
      (t prepared))))

(defun call-with-changing-targets (stream prepared function)
  "Report a single UPDATE or DELETE command across every source heap.
The callback keeps the leaf identity with each tuple and returns the
number of rows it changed, including moves."
  (call-with-dml-subqueries
   prepared
   (lambda (table rel xid)
     (let* ((returning (getf prepared :returning))
            (mode (and *partition-routing* (partition-update-mode *partition-routing* prepared)))
            (prepared (if mode (list* :partition-update-mode mode prepared) prepared)))
       (send-dml-returning-description stream returning)
       (let ((count (map-dml-targets prepared function table rel xid)))
         (when *partition-routing* (note-partition-changes *partition-routing*))
         (finish-dml-command stream returning
                             (format nil "~a ~a" (getf prepared :dml-type) count) count))))))
