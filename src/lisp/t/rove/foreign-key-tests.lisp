;;;; Referenced keys for foreign key constraints.

(in-package #:pg)

(rove:deftest foreign-key-target-uses-valid-plain-unique-keys
    (let* ((table (make-pg-class :name "parent" :columns
                                 (vector (make-pg-column :name "a" :attnum 1 :type :int4)
                                         (make-pg-column :name "b" :attnum 2 :type :int4))))
           (primary (make-pg-index :columns '(1 2) :unique-p t :primary-p t :valid-p t))
           (partial (make-pg-index :columns '(1 2) :unique-p t :valid-p t :predicate '(:bool t)))
           (invalid (make-pg-index :columns '(1 2) :unique-p t)))
      (multiple-value-bind (attnums index)
          (resolve-foreign-key-target table '("b" "a") (list partial invalid primary))
        (rove:ok (equal attnums '(2 1)))
        (rove:ok (eq index primary)))
      (rove:ok (equal (resolve-foreign-key-target table nil (list primary)) '(1 2)))
      (rove:ok (rove:signals (resolve-foreign-key-target table '("a" "a") (list primary)) 'pg-error))
      (rove:ok (rove:signals (resolve-foreign-key-target table '("a" "b") (list partial invalid))
                             'pg-error))))

(rove:deftest foreign-key-definition-binds-column-and-index-identities
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "foreign_key_test"))
           (child (make-pg-class :oid 100 :name "child" :columns
                                 (vector (make-pg-column :name "x" :attnum 1 :type :int8)
                                         (make-pg-column :name "y" :attnum 2 :type :int4))))
           (parent (make-pg-class :oid 101 :name "parent" :columns
                                  (vector (make-pg-column :name "a" :attnum 1 :type :int4)
                                          (make-pg-column :name "b" :attnum 2 :type :int8))))
           (index (make-pg-index :oid 102 :valid-p t :unique-p t :columns '(1 2)))
           (definition '(:columns ("x" "y") :referenced-columns ("b" "a") :not-valid t
                         :delete-action :cascade))
           (key (progn
                  (setf (gethash "foreign_key_test" (catalog-databases *catalog*))
                        (make-database :name "foreign_key_test"))
                  (cook-foreign-key child parent definition 103 (list index)))))
      (rove:ok (equal (list (pg-foreign-key-oid key)
                            (pg-foreign-key-name key)
                            (pg-foreign-key-columns key)
                            (pg-foreign-key-referenced-columns key)
                            (pg-foreign-key-referenced-table-oid key)
                            (pg-foreign-key-referenced-index-oid key)
                            (pg-foreign-key-delete-action key)
                            (pg-foreign-key-validated-p key))
                      '(103 "child_x_y_fkey" (1 2) (2 1) 101 102 :cascade nil)))
      (rove:ok (signals-sqlstate-p "42830" (cook-foreign-key child parent '(:columns ("x") :referenced-columns ("b" "a"))
                                                             104 (list index))))))

(rove:deftest foreign-key-child-key-matches-parent-encoding
    (let* ((parent (make-pg-class :columns
                                  (vector (make-pg-column :type :int2)
                                          (make-pg-column :type :bool))))
           (index (make-pg-index :columns '(1 2)))
           (key (make-pg-foreign-key :columns '(1 3) :referenced-columns '(2 1) :match-type :full)))
      (rove:ok (equalp (encode-index-key '(7 nil) '(:int2 :bool))
                       (foreign-key-child-index-key key parent index (vector nil 99 7))))
      (rove:ok (eq :out-of-range (nth-value 1
                                            (foreign-key-child-index-key key parent index (vector nil 99 65543)))))
      (rove:ok (eq :mixed-null (nth-value 1
                                          (foreign-key-child-index-key key parent index (vector nil 99 +null+)))))
      (rove:ok (eq :null (nth-value 1
                                    (foreign-key-child-index-key key parent index (vector +null+ 99 +null+)))))))

(rove:deftest foreign-key-table-catalog-round-trip
    (let* ((key (make-pg-foreign-key :oid 12000 :name "child_parent"
                                     :columns '(1 3) :referenced-columns '(2 1)
                                     :referenced-table-oid 12001 :referenced-index-oid 12002
                                     :delete-action :cascade :deferrable-p t
                                     :initially-deferred-p t :validated-p t
                                     :trigger-oids '(12004 12005 12006 12007)))
           (table (make-pg-class :oid 12003 :name "child" :columns #()
                                 :foreign-keys (list key)))
           (encoded (class-to-sexp table))
           (decoded (class-from-sexp encoded)))
      (rove:ok (equal encoded (class-to-sexp decoded)))
      (rove:ok (equal '(2 1) (pg-foreign-key-referenced-columns
                              (first (pg-class-foreign-keys decoded)))))
      (rove:ok (equal '(12004 12005 12006 12007)
                      (pg-foreign-key-trigger-oids (first (pg-class-foreign-keys decoded)))))
      (rove:ok (null (pg-foreign-key-trigger-oids
                      (foreign-key-from-sexp '(:oid 12000 :name "legacy")))))
      (rove:ok (null (pg-class-foreign-keys
                      (class-from-sexp (class-to-sexp (make-pg-class :columns #()))))))))

(rove:deftest foreign-key-catalog-rejects-removed-dependencies
    (let* ((database (make-database))
           (child-column (make-pg-column :attnum 1 :type :int4))
           (parent-column (make-pg-column :attnum 1 :type :int4))
           (constraint (make-pg-foreign-key :name "fk" :columns '(1)
                                            :referenced-table-oid 201 :referenced-index-oid 202
                                            :referenced-columns '(1)))
           (child (make-pg-class :oid 200 :name "child" :columns (vector child-column)
                                 :foreign-keys (list constraint)))
           (parent (make-pg-class :oid 201 :name "parent" :columns (vector parent-column)))
           (index (make-pg-index :oid 202 :table-oid 201 :columns '(1) :valid-p t :unique-p t)))
      (setf (gethash "child" (database-tables database)) child
            (gethash "parent" (database-tables database)) parent
            (gethash "parent_key" (database-indexes database)) index)
      (rove:ok (not (rove:signals (validate-catalog-foreign-key-dependencies database) 'pg-error)))
      (setf (pg-column-dropped-p parent-column) t)
      (rove:ok (rove:signals (validate-catalog-foreign-key-dependencies database) 'pg-error))
      (setf (pg-column-dropped-p parent-column) nil)
      (remhash "parent_key" (database-indexes database))
      (rove:ok (rove:signals (validate-catalog-foreign-key-dependencies database) 'pg-error))))

(rove:deftest relation-deadlock-deadline-belongs-to-acquisition
    (let* ((*backend* (make-backend))
           (*relation-acquisition-deadlock-check-at* :unarmed)
           (delay internal-time-units-per-second))
      (setf (gethash "deadlock_timeout" (backend-settings *backend*)) 1000)
      (rove:ok (= (+ 100 delay) (relation-acquisition-deadlock-check-at 100)))
      (rove:ok (= (+ 100 delay) (relation-acquisition-deadlock-check-at 200)))
      (let ((*relation-acquisition-deadlock-check-at* :unarmed))
        (rove:ok (= (+ 300 delay) (relation-acquisition-deadlock-check-at 300))))
      (rove:ok (= (+ 100 delay) (relation-acquisition-deadlock-check-at 400)))))

(rove:deftest parse-foreign-key-definitions
    (let* ((create (first (parse-statements
                           "CREATE TABLE child (a int, b int REFERENCES parent NOT NULL, CONSTRAINT fk FOREIGN KEY (a,b) REFERENCES parent (y,x) MATCH FULL ON DELETE CASCADE ON UPDATE RESTRICT DEFERRABLE INITIALLY DEFERRED)")))
           (keys (getf create :constraints))
           (inline (first keys))
           (named (second keys)))
      (rove:ok (equal '("b") (getf inline :columns)))
      (rove:ok (getf (second (getf create :columns)) :notnull))
      (rove:ok (equal "fk" (getf named :name)))
      (rove:ok (equal '("y" "x") (getf named :referenced-columns)))
      (rove:ok (equal '(:full :cascade :restrict t t)
                      (mapcar (lambda (key) (getf named key))
                              '(:match-type :delete-action :update-action :deferrable :initially-deferred)))))
  (let* ((alter (first (parse-statements
                        "ALTER TABLE child ADD FOREIGN KEY (a) REFERENCES parent ON DELETE SET NULL NOT VALID")))
         (key (getf alter :foreign-key)))
    (rove:ok (eq :add-foreign-key (getf alter :action)))
    (rove:ok (eq :set-null (getf key :delete-action)))
    (rove:ok (getf key :not-valid)))
  (rove:ok (rove:signals
            (parse-statements "CREATE TABLE child (a int REFERENCES parent ON DELETE NO ACTION ON DELETE CASCADE)")
            'pg-error)))

(rove:deftest parse-copy-stdin-with-explicit-columns
    (let* ((ast (first (parse-statements "COPY public.child (b, a) FROM STDIN")))
           (table (getf ast :table)))
      (rove:ok (eq :copy-from (getf ast :type)))
      (rove:ok (string= "public" (sql-relation-name-schema table)))
      (rove:ok (string= "child" (sql-relation-name-name table)))
      (rove:ok (equal '("b" "a") (getf ast :columns))))
  (rove:ok (eq :copy-to (getf (first (parse-statements "COPY (SELECT 1) TO STDOUT")) :type)))
  ;; CopyGetAttnums checks duplicates during execution, after Parse and Bind.
  (let ((ast (first (parse-statements "COPY child (a,a) FROM STDIN"))))
    (rove:ok (equal '("a" "a") (getf ast :columns)))
    (rove:ok (signals-sqlstate-p "42701" (copy-column-attnums (getf ast :columns) nil '("a"))))))

(rove:deftest referenced-key-locks-share-wait-and-cancel
    (let* ((child (make-backend :xid 991001))
           (second-child (make-backend :xid 991002))
           (parent (make-backend :xid 991003 :executing t))
           (key (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(1 2)))
           (worker nil))
      (labels ((start-parent ()
                 (sb-thread:make-thread
                  (lambda ()
                    (let ((*backend* parent))
                      (setf (backend-statement-deadline parent)
                            (+ (get-internal-real-time) (* 5 internal-time-units-per-second)))
                      (handler-case
                          (progn (acquire-referenced-key-lock 994001 key :exclusive) :granted)
                        (pg-error (condition) (pg-error-sqlstate condition)))))))
               (wait-for-parent ()
                 (loop repeat 200
                       when (sb-thread:with-mutex (*relation-lock-mutex*)
                              (equal '(991001 991002)
                                     (sort (mapcar #'referenced-key-wait-xid
                                                   (gethash parent *relation-wait-dependencies*)) #'<)))
                         return t
                       do (sleep 0.005))))
        (unwind-protect
             (progn
               (let ((*backend* child)) (acquire-referenced-key-lock 994001 key :shared))
               (let ((*backend* second-child)) (acquire-referenced-key-lock 994001 (copy-seq key) :shared))
               (setf worker (start-parent))
               (rove:ok (wait-for-parent))
               (cancel-backend parent)
               (let ((result (sb-thread:join-thread worker :timeout 5 :default :timeout)))
                 (when (eq result :timeout)
                   (error "Cancelled referenced-key waiter did not exit"))
                 (rove:ok (equal "57014" result)))
               (setf worker (start-parent))
               (rove:ok (wait-for-parent))
               (release-relation-writer-xid (backend-xid child))
               (rove:ok (sb-thread:thread-alive-p worker))
               (release-relation-writer-xid (backend-xid second-child))
               (rove:ok (eq :granted (sb-thread:join-thread worker :timeout 5 :default :timeout))))
          (when (and worker (sb-thread:thread-alive-p worker))
            (cancel-backend parent)
            (sb-thread:join-thread worker :timeout 5 :default :timeout))
          (dolist (backend (list child second-child parent))
            (release-relation-writer-xid (backend-xid backend)))))))

(rove:deftest referenced-key-lock-upgrade-detects-deadlock
    (let* ((left (make-backend :xid 991004 :executing t))
           (right (make-backend :xid 991005))
           (key (make-array 1 :element-type '(unsigned-byte 8) :initial-element 3))
           (worker nil))
      (flet ((upgrade (backend)
               (let ((*backend* backend))
                 (setf (backend-statement-deadline backend)
                       (+ (get-internal-real-time) (* 5 internal-time-units-per-second)))
                 (handler-case
                     (progn (acquire-referenced-key-lock 994001 key :exclusive) :granted)
                   (error (condition)
                     ;; Stand in for transaction abort, which releases the victim's grant.
                     (release-relation-writer-xid (backend-xid backend))
                     (if (typep condition 'pg-error) (pg-error-sqlstate condition) condition))))))
        (unwind-protect
             (progn
               (sb-thread:with-mutex (*xid-lock*)
                 (setf (gethash 991004 *active-xid-backends*) left
                       (gethash 991005 *active-xid-backends*) right))
               (dolist (backend (list left right))
                 (let ((*backend* backend)) (acquire-referenced-key-lock 994001 key :shared)))
               (setf worker (sb-thread:make-thread (lambda () (upgrade left))))
               (rove:ok (loop repeat 200
                              when (sb-thread:with-mutex (*relation-lock-mutex*)
                                     (equal '(991005)
                                            (mapcar #'referenced-key-wait-xid
                                                    (gethash left *relation-wait-dependencies*))))
                                return t
                              do (sleep 0.005)))
               (let* ((right-result (upgrade right))
                      (left-result (sb-thread:join-thread worker :timeout 5 :default :timeout)))
                 (rove:ok (or (and (equal left-result "40P01") (eq right-result :granted))
                              (and (equal right-result "40P01") (eq left-result :granted)))
                          (format nil "One upgrade detects the deadlock, and the other acquires the lock (~s, ~s)"
                                  left-result right-result))))
          (release-relation-writer-xid 991005)
          (when worker (sb-thread:join-thread worker :timeout 5 :default :timeout))
          (release-relation-writer-xid 991004)))))

(cl-spec:defproperty foreign-key-drop-admits-both-tables
    ((target (range integer 0 2)) (renamed (member nil t)))
  (:about staged-table-alteration-lock-nodes)
  (:trials (:normal 36))
  (with-test-catalog (db)
    (let* ((relations (loop for i from 0 to 2
                            for name = (format nil "t~d" i)
                            collect (setf (gethash name (database-tables db))
                                          (make-pg-class :name name :oid (+ 100 i)
                                                         :relfilenode (+ 200 i) :columns #()))))
           (child (first relations))
           (name (if renamed "renamed" "fk"))
           (transaction (make-catalog-transaction db))
           (ast (first (parse-statements (format nil "ALTER TABLE t0 DROP CONSTRAINT ~a" name)))))
      (setf (pg-class-foreign-keys child)
            (list (make-pg-foreign-key :name "other" :oid 201 :referenced-table-oid 102)
                  (make-pg-foreign-key :name name :oid 202 :referenced-table-oid (+ 100 target))))
      (let ((nodes (staged-table-alteration-lock-nodes transaction child (list ast))))
        (and (eq (catalog-ddl-mode ast) :staged)
             (equal (sort nodes #'<) (if (zerop target) '(200) (list 200 (+ 200 target)))))))))

(cl-spec:defproperty foreign-key-publication-preserves-waiters
    ((edit (member :reloptions :privileges :row-array :column))
     (before-p (member nil t))
     (reset-p (member nil t)))
  (:about catalog-transaction-stage catalog-transaction-prepare-live-tables catalog-install-live-table-update)
  (:trials (:normal 64))
  (let* ((database (make-database :name "postgres" :oid 5))
         (keep (make-pg-foreign-key :oid 101 :name "keep"))
         (keys (list (make-pg-foreign-key :oid 102 :name "remove") keep))
         (child (make-pg-class :oid 100 :name "child" :relfilenode 73 :columns #() :foreign-keys keys))
         (transaction (make-catalog-transaction database))
         (view (copy-database database)))
    (setf (gethash "child" (database-tables database)) child)
    (dolist (action (if before-p (list edit :foreign-key) (list :foreign-key edit)))
      (let ((changed (copy-pg-class (catalog-transaction-lookup transaction :table "child"))))
        (ecase action
          (:foreign-key (setf (pg-class-foreign-keys changed) (list keep)))
          (:reloptions (setf (pg-class-autovacuum-options changed) '(:autovacuum_analyze_threshold 77)))
          (:privileges (setf (pg-class-owner changed) 17000))
          (:row-array (setf (pg-class-row-array-name changed) "__child"))
          (:column (setf (pg-class-columns changed)
                         (vector (make-pg-column :attnum 1 :name "v" :type :int4)))))
        (unless (eq action :row-array) (incf (pg-class-definition-revision changed)))
        (catalog-transaction-stage transaction :table "child" changed
                                   :metadata-change (unless (eq action :column) action))))
    (setf (database-tables view) (catalog-transaction-merged-name-map transaction :table))
    (when reset-p (catalog-invalidate-reset-table-statistics view '(73)))
    (let* ((updates (catalog-transaction-prepare-live-tables transaction database view))
           (live (gethash "child" (database-tables view)))
           (reuse-p (not (or (eq edit :column) reset-p))))
      (and (eq (pg-class-foreign-keys child) keys)
           (eq (eq child live) reuse-p)
           (progn
             (dolist (update updates)
               (catalog-install-live-table-update (car update) (cdr update)))
             (and (equal (pg-class-foreign-keys live) (list keep))
                  (or reuse-p (eq (pg-class-foreign-keys child) keys))
                  (= (pg-class-definition-revision live) (if (eq edit :row-array) 1 2))))))))

(rove:deftest foreign-key-drop-lock-set
    (unit-check-property 'foreign-key-drop-admits-both-tables)
  (unit-check-property 'foreign-key-publication-preserves-waiters))

(rove:deftest foreign-key-retirement-before-relation-admission
    (with-test-catalog (db)
      (let* ((*catalog-durable-generation* 7)
             (key (make-pg-foreign-key :referenced-table-oid 10 :referenced-index-oid 11))
             (stale (make-pg-class :oid 12 :name "child" :foreign-keys (list key)))
             (current (make-pg-class :oid 12 :name "child"))
             (insert '(:dml-type :insert))
             (attempts 0))
        (setf (gethash "child" (database-tables db)) current)
        ;; Publication between planning and lookup. No old parent or index
        ;; descriptor exists with which to build the pre-grant reader set.
        (rove:ok (null (with-dml-plan-retry
                         (let ((table (if (= (incf attempts) 1) stale current)))
                           (when (eq table stale) (incf *catalog-durable-generation*))
                           (dml-foreign-key-readers table insert)))))
        (rove:ok (= attempts 2))
        ;; A non-retryable caller must fail before registering a NIL index.
        (setf (gethash "parent" (database-tables db)) (make-pg-class :oid 10 :name "parent"))
        (rove:ok (signals-sqlstate-p "40001" (dml-foreign-key-readers stale insert))))))

(rove:deftest deferred-foreign-key-checks-follow-constraint-identity
    (with-test-catalog (db)
      (let* ((fk (make-pg-foreign-key :name "fk" :oid 7 :referenced-index-oid 4
                                      :referenced-table-oid 2 :columns '(1)))
             (parent (make-pg-class :columns #() :name "a" :oid 2))
             (child (make-pg-class :columns #() :name "b" :oid 3 :foreign-keys (list fk)))
             (transaction (make-catalog-transaction db)))
        (setf (gethash "a" (database-tables db)) parent
              (gethash "b" (database-tables db)) child)
        (rove:ok (eq fk (current-deferred-foreign-key child fk)))
        (setf (backend-catalog-transaction *backend*) transaction)
        (flet ((stage (oid name)
                 (let ((replacement (copy-pg-class child))
                       (new-key (copy-pg-foreign-key fk)))
                   (setf (pg-foreign-key-oid new-key) oid
                         (pg-foreign-key-name new-key) name
                         (pg-class-foreign-keys replacement) (list new-key))
                   (catalog-transaction-stage transaction :table "b" replacement)
                   new-key)))
          (let ((renamed (stage 7 "new_name")))
            (rove:ok (eq renamed (current-deferred-foreign-key child fk)))
            (rove:ok (eq renamed (cdar (drop-target-foreign-keys (list parent)))))
            (rove:ok (null (drop-target-foreign-keys (list parent child)))))
          (stage 8 "fk")
          (rove:ok (null (current-deferred-foreign-key child fk)))
          (catalog-transaction-stage transaction :table "b" nil)
          (rove:ok (null (current-deferred-foreign-key child fk)))))))

(rove:deftest pending-foreign-key-events-guard-their-trigger-relation
    (let ((*backend* (make-backend))
          (parent (make-pg-class :name "p" :oid 2))
          (child (make-pg-class :name "c" :oid 3)))
      (flet ((blocked (table trigger-only-p)
               (signals-sqlstate-p "55006"
                                   (check-no-pending-foreign-key-events table :trigger-only-p trigger-only-p))))
        (dolist (tid '(nil (1 . 2)))
          (setf (backend-deferred-foreign-key-checks *backend*) nil)
          (queue-deferred-foreign-key-check child parent nil nil nil tid)
          (rove:ok (blocked (if tid child parent) t))
          (rove:ok (not (blocked (if tid parent child) t)))
          (rove:ok (blocked parent nil))
          (rove:ok (blocked child nil))))))

(rove:deftest foreign-key-savepoint-restores-events-and-grants
    (let* ((*backend* (make-backend :xid 991006))
           (key (make-array 1 :element-type '(unsigned-byte 8) :initial-element 7))
           (younger (make-array 1 :element-type '(unsigned-byte 8) :initial-element 8))
           (index 994001)
           (shared-wait (make-referenced-key-wait :identity (cons index key) :xid 991006))
           (exclusive-wait (make-referenced-key-wait :identity (cons index key) :xid 991006 :exclusive-p t)))
      (unwind-protect
           (progn
             (acquire-referenced-key-lock index key :shared)
             (setf (backend-deferred-foreign-key-checks *backend*) (list :ancestor)
                   (backend-foreign-key-constraint-modes *backend*) (list (cons :all :immediate)))
             (let ((checkpoint (capture-foreign-key-savepoint-state *backend*)))
               (acquire-referenced-key-lock index key :exclusive)
               (acquire-referenced-key-lock index younger :exclusive)
               (push :younger (backend-deferred-foreign-key-checks *backend*))
               (push (cons :all :deferred) (backend-foreign-key-constraint-modes *backend*))
               (rove:ok (= 991006 (sb-thread:with-mutex (*relation-lock-mutex*)
                                    (referenced-key-wait-owner-xid shared-wait))))
               (restore-foreign-key-savepoint-state *backend* checkpoint)
               (rove:ok (equal '(:ancestor) (backend-deferred-foreign-key-checks *backend*)))
               (rove:ok (equal '((:all . :immediate)) (backend-foreign-key-constraint-modes *backend*)))
               (sb-thread:with-mutex (*relation-lock-mutex*)
                 (rove:ok (null (referenced-key-wait-owner-xid shared-wait)))
                 (rove:ok (= 991006 (referenced-key-wait-owner-xid exclusive-wait)))
                 (rove:ok (null (gethash (cons index younger) *referenced-key-grants*))))))
        (release-relation-writer-xid 991006))))

(rove:deftest empty-foreign-key-checkpoint-clears-first-events-and-grants
    (let* ((*backend* (make-backend :xid 991006))
           (key (make-array 1 :element-type '(unsigned-byte 8) :initial-element 7))
           (index 994001)
           (checkpoint (capture-foreign-key-savepoint-state *backend*)))
      (unwind-protect
           (progn
             (acquire-referenced-key-lock index key :exclusive)
             (setf (backend-deferred-foreign-key-checks *backend*) (list :new-check)
                   (backend-foreign-key-constraint-modes *backend*)
                   (list (cons :all :immediate)))
             (restore-foreign-key-savepoint-state *backend* checkpoint)
             (rove:ok (null (backend-deferred-foreign-key-checks *backend*)))
             (rove:ok (null (backend-foreign-key-constraint-modes *backend*)))
             (rove:ok (null (referenced-key-grant-checkpoint (backend-xid *backend*))))
             (sb-thread:with-mutex (*relation-lock-mutex*)
               (rove:ok (null (gethash (cons index key) *referenced-key-grants*)))))
        (release-relation-writer-xid 991006))))

(rove:deftest parse-subtransaction-command-names
    (let ((statements (parse-statements "SAVEPOINT p; ROLLBACK WORK TO SAVEPOINT p; RELEASE p")))
      (rove:ok (equal '(:savepoint :rollback-to-savepoint :release-savepoint)
                      (mapcar (lambda (statement) (getf statement :type)) statements)))
      (rove:ok (every (lambda (statement) (string= "p" (getf statement :name))) statements))))

(rove:deftest parse-sql-cursor-statements
    (destructuring-bind (declare-cursor fetch move close close-all)
        (parse-statements
         "DECLARE \"Query Cursor\" NO SCROLL CURSOR WITHOUT HOLD FOR SELECT $1::integer;
        FETCH FORWARD 2 FROM \"Query Cursor\";
        MOVE RELATIVE -1 IN \"Query Cursor\";
        CLOSE \"Query Cursor\";
        CLOSE ALL")
      (rove:ok (eq :declare-cursor (getf declare-cursor :type)))
      (rove:ok (equal "Query Cursor" (getf declare-cursor :name)))
      (rove:ok (equal '(:no-scroll) (getf declare-cursor :options)))
      (rove:ok (null (getf declare-cursor :hold-p)))
      (rove:ok (eq :select (getf (getf declare-cursor :query) :type)))
      (rove:ok (equal '(:type :fetch-cursor :name "Query Cursor" :direction :forward :count 2) fetch))
      (rove:ok (equal '(:type :move-cursor :name "Query Cursor" :direction :relative :count -1) move))
      (rove:ok (equal '(:type :close-cursor :name "Query Cursor") close))
      (rove:ok (equal '(:type :close-cursor :name nil) close-all)))
  (let ((declare-cursor (first (parse-statements "DECLARE foo CURSOR WITH HOLD FOR VALUES (1)")))
        (fetch (first (parse-statements "FETCH BACKWARD ALL FROM foo"))))
    (rove:ok (getf declare-cursor :hold-p))
    (rove:ok (eq :backward (getf fetch :direction)))
    (rove:ok (eq :all (getf fetch :count))))
  (rove:ok (= 2147483647
              (getf (first (parse-statements "FETCH 2147483647 FROM c")) :count)))
  (dolist (sql '("FETCH 2147483648 FROM c" "FETCH -2147483648 FROM c"
                 "FETCH FORWARD 1.5 FROM c" "DECLARE c SCROLL NO SCROLL CURSOR FOR 42"))
    (rove:ok (signals-sqlstate-p "42601" (parse-statements sql)))))
