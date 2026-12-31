;;;; Run SELECT slices and deliver bounded portal rows.

(in-package #:pg)

(defun extended-send-batched-rows (stream iterator targets &key (values-only-p t) packed-rows row-receiver)
  "Send an unbounded result, writing runs of complete small frames together.
PACKED-ROWS is the SQL row count when the iterator mixes rows and encoded runs."
  (call-with-select-row-batch
   stream targets (not (eq stream *buffered-select-stream*))
   (lambda (emit emit-run)
     (loop for count from 0
           do (multiple-value-bind (row present) (sql-iterator-next iterator)
                (unless present (return (values (or packed-rows count) t)))
                (if (and packed-rows (typep row 'simple-vector)
                         (= (length row) 2) (eq t (svref row 1)))
                    ;; A spilled run may borrow the reader's frame buffer.
                    (funcall emit-run (svref row 0))
                    (let ((values (if values-only-p row (car row))))
                      (when row-receiver (funcall row-receiver values))
                      (let ((*select-toast-demand* nil)
                            (*select-toast-slice-plan* nil)
                            (*toast-slice-current* nil))
                        (funcall emit values count)))))))))

(defun send-materialized-portal-row (stream row targets)
  "Send a complete row outside the scan's TOAST demand and slice context."
  (let ((*select-toast-demand* nil)
        (*select-toast-slice-plan* nil)
        (*toast-slice-current* nil))
    (send-select-row-frame stream row targets (not (eq stream *buffered-select-stream*)))))

(defun extended-send-portal-rows (stream iterator targets limit &key values-only-p batch-p row-receiver)
  (when (and stream batch-p (<= limit 0))
    (return-from extended-send-portal-rows
      (extended-send-batched-rows stream iterator targets
                                  :values-only-p values-only-p :row-receiver row-receiver)))
  ;; Observe EOF only through a pull allowed by LIMIT, even for a sealed store.
  (let ((count 0))
    (loop while (or (<= limit 0) (< count limit))
          do (multiple-value-bind (row present) (sql-iterator-next iterator)
               (unless present
                 (return-from extended-send-portal-rows (values count t)))
               (let ((values (if values-only-p row (car row))))
                 (when row-receiver (funcall row-receiver values))
                 (when stream
                   (send-materialized-portal-row stream values targets)))
               (incf count)))
    (values count nil)))

(defvar *scalar-fetch-receiver* nil
  "The exact row receiver that consumes a borrowed terminal projection.")

(defun try-terminal-index-result (stream plan targets relations rescan)
  "Return a count only when an unbounded wire probe consumed the entire result."
  (let ((slot (terminal-wire-column-slot (query-plan-physical plan))))
    (when (and rescan slot stream (null *before-frontend-message*))
      (flet ((probe ()
               (let ((*iterator-index-scan-domain-p* t))
                 (check-for-interrupts)
                 (multiple-value-bind (row handled) (funcall rescan relations slot t)
                   (when handled
                     (when row
                       (send-materialized-portal-row stream row targets)
                       ;; The streaming path polls again on the final pull for EOF.
                       (check-for-interrupts))
                     (if row 1 0))))))
        (declare (dynamic-extent #'probe))
        (call-with-select-index-lease-domain (query-plan-index-relfilenodes plan relations) #'probe)))))

(defun try-parameter-scan-portal (stream execution)
  "Try a fresh, unbounded wire probe before entering resumable execution."
  (let ((owner (extended-select-execution-owner execution)))
    (when (and (extended-select-execution-terminal-rescan execution)
               ;; Simple queries already have a temp owner from analysis.
               ;; Never restart a portal that has pulled a partial result.
               (null (extended-select-execution-iterator execution))
               (eq (query-execution-owner-state owner) :open))
      (call-with-query-execution-owner-context
       owner
       (lambda ()
         (try-terminal-index-result stream (extended-select-execution-plan execution)
                                    (extended-select-execution-targets execution)
                                    *subquery-registered-relations*
                                    (extended-select-execution-terminal-rescan execution)))
       t))))

(defvar *simple-select-execution* nil
  "The unsuspendable simple-query execution. Execute with count zero can also be extended.")

(defun simple-portal-range-scan (execution plan relations)
  "Require the same registered snapshot and retained table for the entire scan."
  (when (and (eq execution *simple-select-execution*) *backend* *current-snapshot*
             (null *query-plan-instrumentation-p*)
             (null (extended-select-execution-terminal-rescan execution))
             (eq *query-execution-owner* (extended-select-execution-owner execution))
             *query-executor-tables* (null (rest *query-executor-tables*))
             (eq (first *query-executor-tables*) (getf (first relations) :table)))
    (let ((registration (query-execution-owner-snapshot-registration *query-execution-owner*)))
      (when (and (snapshot-registration-active-p registration)
                 (eq (snapshot-registration-snapshot registration) *current-snapshot*)
                 (not (recovery-in-progress-p)))
        (restartable-ordered-index-scan plan relations)))))

(defun run-select-portal-slice (stream execution limit &optional row-receiver)
  "Send SELECT rows and return the count and whether the portal reached the end.
A nonpositive LIMIT requests all remaining rows. Keep the iterator in the
portal owner so a bounded Execute can resume the same plan and snapshot.
Detach active index scans before a suspended execution releases its leases.
Close the iterators before unwinding the group. A simple range can finish
inside a private prefix after it has already released its read lease."
  (let ((count 0)
        (*select-frontend-output-p* (and stream (null row-receiver)))
        (*select-routine-evaluator-cache* :empty)
        (*select-plpgsql-body-cache* :empty)
        (*select-plpgsql-template-cache* :pending)
        (*select-plpgsql-return-query-call* :empty)
        (*select-plpgsql-execute-cache* :pending)
        (*plpgsql-variable-pool* :pending)
        (*plpgsql-variable-pool-position* 0)
        (*select-stored-routine-cache* :empty)
        (*use-portal-routine-catalog* t))
    (unless execution (ereport "55000" "portal has no initialized SELECT execution"))
    (when (extended-select-execution-failed-p execution)
      (ereport "55000" "portal cannot be run"))
    (unless (extended-select-execution-at-end-p execution)
      (when (and stream (<= limit 0) (null row-receiver))
        (let ((delivered (try-parameter-scan-portal stream execution)))
          (when delivered
            (setf (extended-select-execution-at-end-p execution) t)
            (return-from run-select-portal-slice (values delivered t)))))
      (with-query-execution-owner ((extended-select-execution-owner execution))
        (let* ((plan (extended-select-execution-plan execution))
               (relations *subquery-registered-relations*)
               (targets (extended-select-execution-targets execution))
               (iterator (extended-select-execution-iterator execution))
               ;; Later unbounded FETCH can still open lazy children of
               ;; the execution that paused. Decide before taking leases.
               (*select-can-suspend-p* (or *select-can-suspend-p* (plusp limit) (not (null iterator))))
               (terminal-slot (portal-wire-column-slot (query-plan-physical plan)))
               ;; Both wire encoders consume the complete row before pulling again.
               ;; Other receivers can keep a vector beyond the current Execute.
               (*terminal-fetch-row*
                 (when (and terminal-slot
                            (if row-receiver (eq row-receiver *scalar-fetch-receiver*) stream))
                   (make-array 1))))
          (call-with-portal-index-leases
           (query-plan-index-relfilenodes plan relations)
           (and stream (null row-receiver) (null iterator) (zerop limit) terminal-slot
                (simple-portal-range-scan execution plan relations))
           (lambda ()
             (let ((batch-p (and (<= limit 0) (null iterator)))
                   (*iterator-index-scan-domain-p* t)
                   (suspend-p nil))
               (unwind-protect
                    (progn
                      (unless iterator
                        (setf iterator (make-resumable-query-plan-iterator
                                        plan relations
                                        :projected-only-p t :terminal-column-slot terminal-slot
                                        :terminal-rescan (extended-select-execution-terminal-rescan execution)
                                        :terminal-wire-p (and stream batch-p (not row-receiver)))
                              (extended-select-execution-iterator execution) iterator))
                      (multiple-value-bind (delivered at-end)
                          (extended-send-portal-rows stream iterator targets limit
                                                     :batch-p batch-p :row-receiver row-receiver
                                                     :values-only-p (not (null terminal-slot)))
                        (setf count delivered
                              (extended-select-execution-at-end-p execution) at-end)
                        (unless at-end
                          ;; Preserve spill accounting under finite temp quotas.
                          (if (effective-query-temp-file-limit *backend*)
                              (detach-select-index-scans)
                              (detach-select-index-scans
                               (effective-query-work-memory-bytes)))
                          (setf suspend-p t))))
                 (unless suspend-p
                   (sb-sys:without-interrupts
                     (unwind-protect
                          (sb-sys:with-local-interrupts
                            (unwind-protect (close-sql-iterator iterator)
                              ;; A shared CTE producer can outlive its last result reader.
                              (dolist (open (open-sql-iterators *sql-open-iterators*))
                                (close-sql-iterator open))))
                       ;; Never try to spool a cursor after its group has unwound.
                       ;; The iterator and temp owners still own any unfinished cleanup.
                       (setf *select-index-scans*
                             (delete-if #'select-index-scan-borrowed-lease-p *select-index-scans*))))
                   (setf (extended-select-execution-iterator execution) nil)))))))))
    (values count (extended-select-execution-at-end-p execution))))

(defun run-select-portal (stream portal limit &optional row-receiver finish-receiver)
  "Account the active slice and mark its own execution on failure."
  (let* ((execution (extended-select-execution-for portal))
         (observation (and execution
                           (not (extended-select-execution-at-end-p execution))
                           (extended-select-execution-observation execution))))
    (flet ((run-slice ()
             (multiple-value-prog1
                 (run-select-portal-slice stream execution limit row-receiver)
               (when finish-receiver (funcall finish-receiver)))))
      (declare (dynamic-extent #'run-slice))
      (with-portal-failure-guard
          ((when execution (setf (extended-select-execution-failed-p execution) t)))
        (if (null observation)
            (run-slice)
            (multiple-value-bind (count at-end)
                (call-with-statement-execution-slice observation #'run-slice)
              (incf (statement-observation-rows observation) count)
              (values count at-end)))))))

(defun execute-select-portal (stream portal limit)
  (multiple-value-bind (count at-end) (run-select-portal stream portal limit)
    (if at-end
        (progn
          (let ((execution (extended-select-execution-for portal)))
            (when execution
              (finish-statement-observation
               (extended-select-execution-observation execution) :success)))
          (send-command-complete stream "SELECT" count)
          t)
        (suspend-extended-portal stream))))

(defun try-simple-index-result (stream ast cache)
  "Use the active statement snapshot for a cached, unsuspendable literal lookup.
No iterator or spill state can escape this call. If multiple visible rows
require a streaming scan, hand the admitted plan and key to a transient portal
without repeating admission or sending a second description."
  (let* ((admitted (cdr cache))
         (rescan (and admitted (extended-parameter-scan-terminal-rescan admitted))))
    (when (and rescan stream *current-snapshot* (not *query-execution-owner*)
               (not *before-frontend-message*) (not *statement-statistics-store*)
               (simple-scan-eligible-p cache)
               (terminal-wire-column-slot (query-plan-physical (extended-parameter-scan-plan admitted))))
      (retry-pending-query-temp-cleanup)
      (multiple-value-bind (plan targets columns simple scan)
          (match-simple-scan-template (simple-statement-syntax ast) cache *catalog-durable-generation*)
        (declare (ignore targets columns))
        (when plan
          (multiple-value-bind (count current)
              (call-with-current-parameter-scan
               scan
               (lambda (plan targets columns relations cached)
                 (declare (ignore cached))
                 (send-row-description stream columns)
                 (try-terminal-index-result stream plan targets relations rescan))
               simple)
            (when current
              (setf (car cache) simple (cdr cache) scan)
              (values count scan))))))))

(defun exec-select (stream ast)
  "Run a simple query to completion, opening a portal only for general execution."
  (let ((*query-parameter-values* nil) (*query-parameter-types* nil)
                                       (*select-result-formats* nil) (*select-frontend-output-p* t))
    (multiple-value-bind (count admitted) (try-simple-index-result stream ast (simple-scan-cache-slot ast))
      (when count (return-from exec-select (send-command-complete stream "SELECT" count)))
      (let ((portal (make-extended-portal :statement (make-extended-statement :ast ast :types (and admitted *query-parameter-types*))
                                          :values (and admitted *query-parameter-values*)))
            (original-fatal nil))
        (unwind-protect
             (handler-case
                 (progn
                   (let ((columns (extended-initialize-select-portal portal :snapshot *current-snapshot* :admitted admitted)))
                     (unless admitted (send-row-description stream columns)))
                   (let ((*simple-select-execution*
                           (and (null *query-execution-owner*) (null *plpgsql-routine*)
                                (zerop *sql-routine-call-depth*) (null admitted)
                                (extended-select-execution-for portal))))
                     (setf count (run-select-portal stream portal 0))))
               (pg-error (condition)
                 (when (fatal-error-p condition) (setf original-fatal condition))
                 (error condition)))
          (handler-case
              (unless (or (extended-close-portal portal) (null count))
                (ereport "58030" "portal cleanup remains incomplete"))
            (error (condition)
              (error (or original-fatal condition)))))
        (send-command-complete stream "SELECT" count)))))
