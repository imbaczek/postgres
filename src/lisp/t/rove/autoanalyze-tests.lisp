;;;; autoanalyze-tests.lisp -- transaction accounting and automatic statistics refresh.
(in-package #:pg)

(cl-spec:defproperty autoanalyze-counts-committed-changes
    ((inserted (range integer 0 1000))
     (updated (range integer 0 1000))
     (deleted (range integer 0 1000))
     (commit-p (member nil t)))
  (:about publish-maintenance-changes restore-maintenance-savepoint)
  (:trials (:normal 150))
  (let* ((*maintenance-counters* (make-hash-table :test #'eql))
         (entry (make-maintenance-counters))
         (backend (make-backend))
         (checkpoint (list (list 42 inserted updated deleted nil))))
    (setf (gethash 42 *maintenance-counters*) entry
          (backend-maintenance-changes backend) (cons '(42 9 2 3 nil) checkpoint))
    (restore-maintenance-savepoint backend checkpoint)
    (publish-maintenance-changes backend commit-p)
    (let ((stats (maintenance-counters-analyze entry)))
      (and (= (analyze-counters-changes stats) (if commit-p (+ inserted updated deleted) 0))
           (= (maintenance-counters-dead entry)
              (+ 11 (if commit-p (+ updated deleted) (+ inserted updated))))))))

(rove:deftest autoanalyze-transaction-outcomes
    (unit-check-property 'autoanalyze-counts-committed-changes
                         :seed 1515 :profile :normal :expected-trials 150))

(rove:deftest autoanalyze-reset-and-rewrite
    (let* ((*maintenance-counters* (make-hash-table :test #'eql))
           (backend (make-backend))
           (original (make-maintenance-counters :dead 5 :inserted 4)))
      (setf (gethash 42 *maintenance-counters*) original)
      (report-analyze 42 t (- (postgres-current-timestamp) 1200))
      (let ((stats (maintenance-counters-analyze original)))
        (rove:ok (= 1 (analyze-counters-auto-count stats)))
        (rove:ok (plusp (analyze-counters-last-auto stats)))
        (setf (analyze-counters-changes stats) 6)
        (setf (backend-maintenance-changes backend)
              '((42 2 1 1 :second) (42 nil nil nil :second)
                (42 5 1 2 :first) (42 nil nil nil :first) (42 7 0 0 nil)))
        (publish-maintenance-changes backend t)
        (let ((current (gethash 42 *maintenance-counters*)))
          (rove:ok (not (eq current original)))
          (rove:ok (eq stats (maintenance-counters-analyze current)))
          (rove:ok (= 10 (analyze-counters-changes stats)))
          (rove:ok (= 2 (maintenance-counters-dead current)))
          (rove:ok (= 2 (maintenance-counters-inserted current)))
          (report-analyze 42 nil (- (postgres-current-timestamp) 10000))
          (rove:ok (>= (analyze-counters-total-ms stats) 10))
          (rove:ok (>= (analyze-counters-total-auto-ms stats) 2))
          (rove:ok (zerop (analyze-counters-changes stats)))
          (rove:ok (= 1 (analyze-counters-count stats)))
          (rove:ok (= 1 (analyze-counters-auto-count stats)))
          (rove:ok (= 2 (maintenance-counters-inserted current)))
          (rove:ok (= 2 (maintenance-counters-dead current)))))))

(cl-spec:defproperty autoanalyze-threshold-is-strict
    ((base (range integer 0 4096))
     (rows (range integer 0 100000))
     (quarters (range integer 0 8))
     (extra (range integer -1 1)))
  (:about autoanalyze-score pg-class-reltuples)
  (:trials (:normal 150))
  ;; Exact quarter steps keep the oracle independent of float conversion.
  (let* ((threshold (+ base (/ (* rows quarters) 4)))
         (changes (max 0 (+ (floor threshold) extra)))
         (table (make-pg-class
                 :relfilenode 42 :vacuum-page-estimate (list 42 1 0 0 100 rows)
                 :autovacuum-options (list :autovacuum_analyze_threshold base
                                           :autovacuum_analyze_scale_factor (/ quarters 4d0))))
         (entry (make-maintenance-counters :analyze (make-analyze-counters :changes changes))))
    (eq (> changes threshold) (not (null (autoanalyze-score table entry))))))

(rove:deftest autoanalyze-threshold-boundaries
    (unit-check-property 'autoanalyze-threshold-is-strict
                         :seed 1516 :profile :normal :expected-trials 150))

(rove:deftest autoanalyze-eligibility
    (let* ((*startup-server-settings* (startup-default-settings "."))
           (table (make-pg-class :relfilenode 42))
           (entry (make-maintenance-counters))
           (stats (maintenance-counters-analyze entry)))
      (flet ((score (changes)
               (setf (analyze-counters-changes stats) changes)
               (autoanalyze-score table entry)))
        (rove:ok (null (score 50)))
        (rove:ok (> (score 51) 1))
        (setf (pg-class-statistics table) (make-pg-table-statistics :row-count 90))
        (rove:ok (null (score 59)))
        (rove:ok (> (score 60) 1))
        (setf (pg-class-autovacuum-options table)
              '(:autovacuum_analyze_threshold 0 :autovacuum_analyze_scale_factor 0.7d0))
        (rove:ok (null (score 63)))
        (rove:ok (> (score 64) 1))
        (setf (pg-class-autovacuum-options table) '(:autovacuum_enabled nil))
        (rove:ok (null (score 1000)))
        (setf (pg-class-autovacuum-options table)
              '(:autovacuum_analyze_threshold 0 :autovacuum_analyze_scale_factor 0d0))
        (rove:ok (null (score 0)))
        (rove:ok (= 1 (score 1))))))

(rove:deftest autoanalyze-combined-phases
    (let* ((*catalog* (make-catalog))
           (*maintenance-counters* (make-hash-table :test #'eql))
           (*startup-server-settings* (startup-default-settings "."))
           (db (make-database :name "primary" :oid 1))
           (table (make-pg-class
                   :name "both" :relfilenode 99 :oid 197
                   :autovacuum-options '(:autovacuum_analyze_threshold 0 :autovacuum_analyze_scale_factor 1d0
                                         :autovacuum_vacuum_insert_threshold 0 :autovacuum_vacuum_insert_scale_factor 1d0)))
           (entry (make-maintenance-counters :inserted 111 :analyze (make-analyze-counters :changes 111)))
           (retry (make-hash-table :test #'equal))
           (key (autovacuum-job-key db table 99 :heap))
           (job (list db table 99 key)))
      (setf (gethash "primary" (catalog-databases *catalog*)) db
            (gethash "both" (database-tables db)) table
            (gethash 99 *maintenance-counters*) entry)
      ;; A busy VACUUM cannot be bypassed on the next ANALYZE turn.
      (setf (gethash key retry) (+ (get-internal-real-time) +maintenance-retry-delay+))
      (multiple-value-bind (vacuum-p rows) (automatic-maintenance-phases job :autoanalyze retry)
        (rove:ok (not (or vacuum-p rows))))
      (remhash key retry)
      (multiple-value-bind (vacuum-p rows) (automatic-maintenance-phases job :autoanalyze retry)
        (rove:ok vacuum-p)
        (rove:ok (zerop rows)))
      (multiple-value-bind (vacuum-p rows revision) (automatic-maintenance-phases job :autovacuum retry)
        (rove:ok vacuum-p)
        (rove:ok (eql revision 0))
        (rove:ok (zerop rows))
        ;; VACUUM has just published a new density and released the gate.
        (setf (pg-class-vacuum-page-estimate table) '(99 1 0 0 1 111))
        (rove:ok (null (autoanalyze-score table entry)))
        (rove:ok (autoanalyze-target-ready-p db table 99 0 rows revision))
        (incf (pg-class-definition-revision table))
        (rove:ok (null (autoanalyze-target-ready-p db table 99 0 rows revision)))
        (setf (pg-class-autovacuum-options table) '(:autovacuum_enabled nil))
        (rove:ok (null (autoanalyze-target-ready-p db table 99 0 rows 1)))
        (multiple-value-bind (vacuum-p rows) (automatic-maintenance-phases job :autovacuum retry)
          (rove:ok (not (or vacuum-p rows))))
        ;; Mandatory work remains eligible even on a disabled table.
        (rove:ok (equal '(t nil 1) (multiple-value-list (automatic-maintenance-phases job :mandatory retry)))))))

(rove:deftest autoanalyze-failed-turn
    (let* ((*backend* nil)
           (*wal-poisoned* nil)
           (*error-output* (make-string-output-stream))
           (saved #'perform-automatic-maintenance)
           (failure (make-condition 'simple-error :format-control "failed ANALYZE")))
      (flet ((dispatch ()
               (handler-case (dispatch-autovacuum-job '(:test) nil (constantly nil))
                 (error (condition) condition))))
        (unwind-protect
             (progn
               (setf (symbol-function 'perform-automatic-maintenance)
                     (lambda (&rest args) (declare (ignore args)) (error failure)))
               ;; Returning true lets the next source run even after a failure.
               (rove:ok (eq t (dispatch)))
               (rove:ok (search "failed ANALYZE" (get-output-stream-string *error-output*)))
               (let ((*wal-poisoned* t))
                 (rove:ok (eq failure (dispatch))))
               (setf failure (make-condition 'pg-error :severity "FATAL"))
               (rove:ok (eq failure (dispatch))))
          (setf (symbol-function 'perform-automatic-maintenance) saved)))))

(rove:deftest autoanalyze-rotates-ready-heaps
    (let* ((*catalog* (make-catalog))
           (*maintenance-counters* (make-hash-table :test #'eql))
           (*startup-server-settings* (startup-default-settings "."))
           (db (make-database :name "primary" :oid 1))
           (secondary (make-database :name "secondary" :oid 2))
           (*catalog-read-token* (list :prepared))
           (token *catalog-read-token*))
      (dolist (database (list db secondary))
        (setf (gethash (database-name database) (catalog-databases *catalog*)) database))
      (flet ((add (db name node changes &rest options)
               (setf (gethash node *maintenance-counters*)
                     (make-maintenance-counters :analyze (make-analyze-counters :changes changes))
                     (gethash name (database-tables db))
                     (apply #'make-pg-class :name name :oid node :relfilenode node options))))
        (add db "small" 41 51)
        (add secondary "large" 42 100 :heap-generation 3 :toast (make-pg-toast :oid 44 :relfilenode 44))
        (add db "disabled" 43 500 :autovacuum-options '(:autovacuum_enabled nil))
        (setf (gethash 44 *maintenance-counters*)
              (make-maintenance-counters :analyze (make-analyze-counters :changes 1000))))
      (multiple-value-bind (database table node generation job) (next-autoanalyze-job)
        (rove:ok (eq secondary database))
        (rove:ok (eq table (gethash "large" (database-tables secondary))))
        (rove:ok (= 42 node))
        (rove:ok (= 3 generation))
        (rove:ok (functionp job)))
      (rove:ok (= 41 (nth-value 2 (next-autoanalyze-job))))
      (rove:ok (null (next-autoanalyze-job)))
      (rove:ok (eq token *catalog-read-token*))))

(cl-spec:defproperty analyze-inline-width-limit
    ((size (member 0 1 63 126 127 128 340 510 1020 1021))
     (type (member :text :varchar :bytea))
     (code (member 65 233 29483 128578)))
  (:about deform-heap-tuple heap-inline-raw-size)
  (:trials (:normal 150))
  (let* ((columns (vector (make-pg-column :type type) (make-pg-column :type :int8)))
         (text (make-string size :initial-element (code-char code)))
         (octets (string->bytes text))
         (value (if (eq type :bytea) octets text))
         (raw-size (+ 4 (length octets)))
         (tuple (form-heap-tuple (vector value 37) columns +frozen-xid+ 0 0 0 0)))
    (flet ((decode (limit)
             (deform-heap-tuple tuple columns :metadata :none :max-varlena-size limit
                                              :wide-value +analyze-wide-value+)))
      (let ((narrow (decode raw-size)) (wide (decode (1- raw-size))))
        (and (if (eq type :bytea) (equalp value (aref narrow 0)) (string= value (aref narrow 0)))
             (eq +analyze-wide-value+ (aref wide 0))
             (= 37 (aref narrow 1) (aref wide 1)))))))

(rove:deftest autoanalyze-inline-width
    (unit-check-property 'analyze-inline-width-limit :seed 1517 :profile :normal :expected-trials 150))

(rove:deftest autoanalyze-priority-sampling
    (call-with-wal-scan-test-files
     nil 0
     (lambda ()
       (let* ((*relation-streams* (make-hash-table :test #'equal))
              (*smgr-clean-limit-pages* 2)
              (*wal-ready* nil)
              (*wal-control-metadata* nil)
              (*next-xid* 10)
              (node 7316)
              (columns (vector (make-pg-column :name "v" :type :int4 :attnum 1)))
              (table (make-pg-class :relfilenode node :columns columns))
              (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
              ;; With an estimate of 1,200 the initial weight is 1/2.
              ;; A draw near 3/8 selects every second row through row 602.
              (*analyze-random-function*
                (lambda (limit) (if (= limit +analyze-sample-size+) 0 (* 5 (ash limit -3)))))
              (expected-bytes 0))
         (flet ((scan (estimate)
                  (setf (pg-class-statistics table) (make-pg-table-statistics :row-count estimate))
                  (multiple-value-bind (rows sample bytes blocks order)
                      (analyze-sample-visible-rows table node snapshot)
                    (rove:ok (= 602 rows))
                    (rove:ok (= expected-bytes bytes))
                    (rove:ok (= 6 blocks))
                    (rove:ok (= +analyze-sample-size+ (length sample) (length order)))
                    (loop for index across order
                          collect (analyze-physical-column-value table (aref sample index) 0 snapshot)))))
           (unwind-protect
                (progn
                  (smgr-create node)
                  (dotimes (block 6)
                    (let ((page (page-init (make-page))))
                      (page-add-item page (form-heap-tuple #(9999) columns 10 0 0 0 0))
                      (loop for id from (1+ (* 100 block)) to (if (= block 5) 602 (* 100 (1+ block)))
                            for tuple = (form-heap-tuple (vector id) columns +frozen-xid+ 0 0 0 0)
                            do (incf expected-bytes (length tuple))
                               (assert (page-add-item page tuple)))
                      (smgr-write node block page)))
                  ;; The first post-fill replacement evicts row 2 from slot zero.
                  (rove:ok (equal (scan 1200) (loop for id from 4 to 602 by 2 collect id)))
                  ;; A stale estimate misses the entire heap. The retry selects
                  ;; every initial row and can only replace the first slot.
                  (rove:ok (equal (butlast (scan 1000000))
                                  (loop for id from 2 to 300 collect id))))
             (smgr-close-all)))))))

(rove:deftest autoanalyze-reloptions
    (let* ((statement (first (parse-statements
                              "CREATE TABLE a(i int) WITH (autovacuum_analyze_threshold=3,
                               autovacuum_analyze_scale_factor=0.25)")))
           (options (getf statement :autovacuum-options)))
      (rove:ok (= 3 (getf options :autovacuum_analyze_threshold)))
      (rove:ok (= 0.25d0 (getf options :autovacuum_analyze_scale_factor)))
      (rove:ok (logical-ddl-autovacuum-options-p options)))
  (dolist (option '("autovacuum_analyze_threshold=-1" "autovacuum_analyze_scale_factor=101"
                    "toast.autovacuum_analyze_threshold=1" "autovacuum_analyze_scale_factor=-1"))
    (rove:ok (signals-sqlstate-p "22023"
                                 (parse-statements (format nil "CREATE TABLE a(i int) WITH (~a)" option)))))
  (rove:ok (not (logical-ddl-autovacuum-options-p '(:autovacuum_analyze_threshold -1))))
  (rove:ok (not (logical-ddl-autovacuum-options-p '(:autovacuum_analyze_scale_factor 101d0)))))
