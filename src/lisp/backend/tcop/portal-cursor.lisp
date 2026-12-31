;;;; SQL cursors, forward and scroll fetches and materialization at commit.

(in-package #:pg)

(defun cursor-plan-default-scroll-p (query plan relations)
  "Follow PostgreSQL's backward-scan test for the corresponding plan shapes."
  (labels ((backward-p (node)
             (case (first node)
               ((:seq-scan :index-scan :index-only-scan :cte-scan :sort :top-n) t)
               ((:project :filter :limit :with-ctes) (backward-p (third node)))
               (:subquery-scan
                (or (getf (physical-scan-relation node relations) :default-scroll-scan)
                    (backward-p (fourth node))))
               (:append (every (lambda (arm) (backward-p (second arm))) (second node))))))
    ;; PostgreSQL has a native ValuesScan. Pg-lisp represents its multi-row
    ;; VALUES with an append of Result nodes that would otherwise fail this test.
    (or (getf query :values-rows) (backward-p (query-plan-physical plan)))))

(defun exec-declare-cursor (stream ast)
  "Register a transaction-scoped SQL cursor in the protocol portal namespace."
  (validate-declare-cursor-options ast)
  (unless (or (getf ast :hold-p) (backend-explicit *backend*)
              (and (backend-implicit-query-block *backend*)
                   (not (and *extended-query-state*
                             (extended-query-state-implicit-p *extended-query-state*)))))
    (ereport "25P01" "DECLARE CURSOR can only be used in transaction blocks"))
  (let* ((state (or *extended-query-state* (extended-query-state-for-backend *backend*)))
         (name (getf ast :name))
         (portals (extended-query-state-portals state))
         (portal (make-extended-portal
                  :statement (make-extended-statement :ast (getf ast :query)
                                                      :types *query-parameter-types*
                                                      :coercions *prepared-coercions*)
                  :values *query-parameter-values* :returns-rows-p t :sql-cursor-p t
                  :hold-p (getf ast :hold-p) :scroll-p (member :scroll (getf ast :options))))
         (registered-p nil))
    (when (gethash name portals)
      (ereport "42P03" "cursor \"~a\" already exists" name))
    (unwind-protect
         (progn
           (setf (extended-portal-result-columns portal)
                 (extended-initialize-select-portal portal :snapshot *current-snapshot*))
           (when (member :binary (getf ast :options))
             (let* ((formats (extended-select-result-formats '(1) (extended-portal-result-columns portal)))
                    (owner (extended-select-execution-owner (extended-select-execution-for portal))))
               (setf (extended-portal-result-formats portal) formats
                     (query-execution-owner-binding owner '*select-result-formats*) formats)))
           (unless (some (lambda (option) (member option '(:scroll :no-scroll))) (getf ast :options))
             (let* ((execution (extended-select-execution-for portal))
                    (owner (extended-select-execution-owner execution)))
               (setf (extended-portal-scroll-p portal)
                     (cursor-plan-default-scroll-p
                      (getf ast :query) (extended-select-execution-plan execution)
                      (query-execution-owner-binding owner '*subquery-registered-relations*)))))
           (unless (or (extended-portal-hold-p portal) (extended-portal-scroll-p portal))
             (let* ((execution (extended-select-execution-for portal))
                    (owner (extended-select-execution-owner execution))
                    (demand (simple-select-wire-text-demand
                             (query-plan-physical (extended-select-execution-plan execution))
                             (query-execution-owner-binding owner '*subquery-registered-relations*))))
               (when demand
                 (setf (query-execution-owner-binding owner '*select-wire-text-demand*) demand))))
           (when (extended-portal-scroll-p portal)
             (let* ((owner (extended-select-execution-owner (extended-select-execution-for portal)))
                    (spool (make-query-row-spool (effective-query-work-memory-bytes) nil t)))
               (query-execution-owner-add-cleanup owner (lambda () (close-query-row-spool spool)))
               (setf (extended-portal-scroll-spool portal) spool)))
           (sb-sys:without-interrupts
             (setf (gethash name portals) portal
                   registered-p t)))
      (unless registered-p (extended-close-portal portal)))
    (send-command-complete stream "DECLARE CURSOR")))

(defvar *extended-fetch-portal* nil
  "The protocol portal executing a SQL FETCH, with per-command result formats.")

(defun mark-sql-cursor-failed (portal)
  (setf (extended-portal-fetch-failed-p portal) t)
  (let ((execution (extended-select-execution-for portal)))
    (when execution (setf (extended-select-execution-failed-p execution) t))))

(defun reject-backward-cursor-scan (portal)
  (mark-sql-cursor-failed portal)
  (ereport "55000" "cursor can only scan forward"))

(defun run-sql-cursor-slice (stream portal limit formats &optional row-receiver finish-receiver)
  "Run a cursor slice with FETCH's output formats, restoring the cursor default."
  (let* ((execution (extended-select-execution-for portal))
         (owner (extended-select-execution-owner execution))
         (already-at-end (extended-select-execution-at-end-p execution))
         (previous-formats (query-execution-owner-binding owner '*select-result-formats*)))
    (unwind-protect
         (with-portal-failure-guard ((mark-sql-cursor-failed portal))
           (setf (query-execution-owner-binding owner '*select-result-formats*) formats)
           (multiple-value-bind (rows at-end)
               (run-select-portal stream portal limit row-receiver finish-receiver)
             (setf (extended-portal-cursor-on-row-p portal) (and (plusp rows) (not at-end)))
             (unless (or (extended-portal-scroll-spool portal) already-at-end)
               (incf (extended-portal-cursor-position portal) (+ rows (if at-end 1 0))))
             (when at-end
               (finish-statement-observation (extended-select-execution-observation execution) :success))
             rows))
      (setf (query-execution-owner-binding owner '*select-result-formats*) previous-formats))))

(defun scroll-cursor-bounds (position direction count total)
  "Return one-based endpoints, with zero and NIL denoting the two boundaries."
  (case direction
    (:absolute
     (let ((target (if (minusp count) (+ total count 1) count)))
       (values target target 1)))
    (:relative (let ((target (+ position count))) (values target target 1)))
    (otherwise
     (let ((step (if (eq direction :forward) 1 -1)))
       (cond ((eq count :all) (values (+ position step) (when (minusp step) 0) step))
             ((zerop count) (values position position 1))
             (t (let ((actual-step (if (minusp count) (- step) step)))
                  (values (+ position actual-step) (+ position (* step count)) actual-step))))))))

(defun emit-cached-cursor-rows (stream owner spool targets formats start end row-receiver)
  "Deliver a cached range under its storage owner and the caller's wire formats."
  (when (or stream row-receiver)
    (call-with-query-execution-owner
     owner
     (lambda ()
       (let ((*select-result-formats* formats))
         (map-query-scroll-spool-range
          spool start end
          (lambda (row)
            (when row-receiver (funcall row-receiver row))
            (when stream
              (send-select-row-frame stream row targets t)))))))))

(defun run-scroll-cursor-fetch (stream portal direction count formats row-receiver)
  "Fill and emit a range, accounting for rows consumed before a forward-only hold."
  (let* ((execution (extended-select-execution-for portal))
         (owner (or (extended-portal-hold-owner portal) (extended-select-execution-owner execution)))
         (targets (or (extended-portal-hold-targets portal)
                      (and execution (extended-select-execution-targets execution))))
         (spool (extended-portal-scroll-spool portal))
         (position (extended-portal-cursor-position portal))
         (offset (extended-portal-hold-row-offset portal)))
    (flet ((fill-through (end)
             (let ((cached (query-row-spool-count spool)))
               (when (and execution (not (extended-select-execution-at-end-p execution))
                          (or (null end) (> end cached)))
                 (run-sql-cursor-slice nil portal (if end (- end cached) 0) formats
                                       (lambda (row) (query-row-spool-append spool row)))))))
      (when (and (eq direction :absolute) (minusp count)) (fill-through nil))
      (multiple-value-bind (start end step)
          (scroll-cursor-bounds position direction count (+ offset (query-row-spool-count spool)))
        (when (plusp step) (fill-through end))
        (let* ((total (+ offset (query-row-spool-count spool)))
               (target (or end (1+ total)))
               (low (max (1+ offset) (if (plusp step) start target)))
               (high (min total (if (plusp step) target start))))
          (when (<= low high)
            (emit-cached-cursor-rows
             stream owner spool targets formats
             (- (if (plusp step) low high) offset 1)
             (- (if (plusp step) high low) offset 1) row-receiver))
          (setf (extended-portal-cursor-position portal) (min (1+ total) (max 0 target)))
          (max 0 (1+ (- high low))))))))

(defun check-forward-cursor-absolute (portal count formats)
  "Permit forward absolute positions and the no-op rewind at the initial position."
  (let ((position (extended-portal-cursor-position portal)))
    (when (minusp count)
      ;; PostgreSQL consumes the remaining rows before attempting the backward fetch.
      (if (extended-portal-scroll-spool portal)
          (run-scroll-cursor-fetch nil portal :forward :all formats nil)
          (run-sql-cursor-slice nil portal 0 formats)))
    (unless (or (> count position) (and (zerop count) (zerop position)))
      (reject-backward-cursor-scan portal))))

(defun cached-cursor-on-row-p (portal)
  (<= 1 (extended-portal-cursor-position portal)
      (+ (extended-portal-hold-row-offset portal)
         (query-row-spool-count (extended-portal-scroll-spool portal)))))

(defun exec-fetch-cursor (stream ast &optional row-receiver finish-receiver)
  "Fetch or move forward through a SQL cursor's retained SELECT execution."
  (let* ((portal (find-sql-cursor (getf ast :name)))
         (direction (getf ast :direction))
         (count (getf ast :count))
         (move-p (eq (getf ast :type) :move-cursor))
         (columns (extended-portal-result-columns portal))
         (formats (if *extended-fetch-portal*
                      (extended-portal-result-formats *extended-fetch-portal*)
                      (extended-portal-result-formats portal))))
    (when (or (extended-portal-fetch-failed-p portal)
              (let ((execution (extended-select-execution-for portal)))
                (and execution (extended-select-execution-failed-p execution))))
      (ereport "55000" "cursor ~s cannot be run" (getf ast :name)))
    (when *extended-fetch-portal*
      (extended-check-result-signature (extended-portal-statement *extended-fetch-portal*) columns))
    (when (and (eq direction :absolute) (not (extended-portal-scroll-p portal)))
      (check-forward-cursor-absolute portal count formats))
    (when (extended-portal-scroll-spool portal)
      (unless (extended-portal-scroll-p portal)
        (unless (or (and (member direction '(:forward :relative))
                         (or (eq count :all) (not (minusp count))))
                    (and (eq direction :backward) (integerp count) (<= count 0))
                    (eq direction :absolute))
          (reject-backward-cursor-scan portal))
        (when (and (eql count 0) (not move-p) (cached-cursor-on-row-p portal))
          (reject-backward-cursor-scan portal)))
      (unless (or move-p *extended-fetch-portal*)
        (send-row-description stream columns))
      (let ((delivered
              (if (and move-p (eql count 0) (not (eq direction :absolute))
                       (not (extended-portal-scroll-p portal)))
                  (if (cached-cursor-on-row-p portal) 1 0)
                  (handler-case
                      (multiple-value-prog1
                          (run-scroll-cursor-fetch (unless move-p stream) portal direction count formats row-receiver)
                        (when finish-receiver (funcall finish-receiver)))
                    (error (condition)
                      (mark-sql-cursor-failed portal)
                      (error condition))))))
        (when stream
          (send-command-complete stream (if move-p "MOVE" "FETCH") delivered))
        (return-from exec-fetch-cursor delivered)))
    (case direction
      (:absolute
       (when (plusp count)
         (let ((skip (- count (extended-portal-cursor-position portal) 1)))
           (when (plusp skip)
             (run-sql-cursor-slice nil portal skip formats))))
       (setf direction :forward count (min 1 count)))
      (:backward
       (when (and (integerp count) (<= count 0))
         (setf count (- count) direction :forward)))
      (:relative
       (when (and (integerp count) (not (minusp count)))
         (when (> count 1)
           (run-sql-cursor-slice nil portal (1- count) formats))
         (setf count (min 1 count) direction :forward))))
    (unless (and (eq direction :forward)
                 (or (eq count :all) (not (minusp count))))
      (reject-backward-cursor-scan portal))
    (when (and (eql count 0) (not move-p) (extended-portal-cursor-on-row-p portal))
      (reject-backward-cursor-scan portal))
    (unless (or move-p *extended-fetch-portal*)
      (send-row-description stream columns))
    (let ((delivered (if (eql count 0)
                         (if (extended-portal-cursor-on-row-p portal) 1 0)
                         (run-sql-cursor-slice (unless move-p stream) portal
                                               (if (eq count :all) 0 count) formats
                                               row-receiver finish-receiver))))
      (when stream
        (send-command-complete stream (if move-p "MOVE" "FETCH") delivered))
      delivered)))

(defun materialize-holdable-cursor (portal execution)
  "Retain all scrollable rows or only unread forward rows before releasing the live SELECT."
  (let* ((owner (make-extended-portal-execution-owner portal :suppress-datum-origins t))
         (source (extended-portal-scroll-spool portal))
         (position (extended-portal-cursor-position portal))
         (row-offset (if (extended-portal-scroll-p portal) 0
                         (- position (if (extended-select-execution-at-end-p execution) 1 0))))
         (source-owner (extended-select-execution-owner execution))
         (targets (extended-select-execution-targets execution))
         (spool nil) (temp-owner nil))
    (setf (extended-portal-hold-owner portal) owner)
    (call-with-query-execution-owner
     owner
     (lambda ()
       (query-execution-owner-add-cleanup owner (lambda () (when spool (close-query-row-spool spool))))
       (setf spool (make-query-row-spool (effective-query-work-memory-bytes) nil t)
             temp-owner *query-temp-cleanup-owner*)))
    (flet ((append-row (row)
             (query-row-spool-append spool row #'query-row-spool-spill temp-owner)))
      (let ((cached (if source (query-row-spool-count source) 0)))
        (when (plusp cached)
          (call-with-query-execution-owner
           source-owner (lambda () (map-query-scroll-spool-range source 0 (1- cached) #'append-row)))))
      (unless (extended-select-execution-at-end-p execution)
        (run-sql-cursor-slice nil portal 0 (extended-portal-result-formats portal) #'append-row)))
    (call-with-query-execution-owner owner (lambda () (query-row-spool-seal spool)))
    (unless (close-extended-select-execution portal nil nil)
      (ereport "58030" "cursor cleanup remains incomplete"))
    (setf (extended-portal-scroll-spool portal) spool
          (extended-portal-cursor-position portal) position
          (extended-portal-hold-row-offset portal) row-offset
          (extended-portal-hold-targets portal) targets)))

(defun prepare-extended-holdable-portals (backend)
  (let ((state (backend-extended-query-state backend)))
    (when state
      (loop for portal being the hash-values of (extended-query-state-portals state)
            for execution = (extended-select-execution-for portal)
            when (and (extended-portal-hold-p portal) execution
                      (not (extended-select-execution-failed-p execution)))
              do (materialize-holdable-cursor portal execution)))))
