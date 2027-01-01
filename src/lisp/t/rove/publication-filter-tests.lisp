;;;; Publication expressions and the row choices carried by logical WAL.

(in-package #:pg)

(cl-spec:defproperty publication-filter-survives-catalog
    ((threshold (range integer -5000 5000)) (value (range integer -5000 5000)))
  (:about validate-publication-definition)
  (:trials (:normal 160))
  (with-test-catalog (db)
    (let* ((key (make-pg-column :attnum 1 :name "k" :type :int4))
           (table (make-pg-class :name "t" :oid 17000 :columns (vector key)))
           (sql (format nil "CREATE PUBLICATION p FOR TABLE t WHERE (k >= ~d)" threshold))
           (ast (first (parse-statements sql)))
           (publication (make-pg-publication :name "p" :oid 17100 :tables (getf ast :tables))))
      (setf (gethash "t" (database-tables db)) table)
      (validate-publication-definition publication db)
      (let* ((restored (publication-from-sexp (publication-to-sexp publication)))
             (entry (first (pg-publication-tables restored)))
             (filter (getf entry :filter)))
        (and (eql 17000 (getf entry :table-oid))
             (equal '(1) (catalog-check-expression-attnums filter))
             (eql (>= value threshold) (true-p (eval-expr filter (vector value))))
             (eq +null+ (eval-expr filter (vector +null+))))))))

(cl-spec:defproperty publication-union-follows-old-and-new-rows
    ((old (range integer -3 3)) (new (range integer -3 3)) (mask (range integer 0 15)))
  (:about standard-map-selected-changes)
  (:trials (:normal 512))
  (with-test-catalog (db)
    (let* ((column (make-pg-column :attnum 1 :name "k" :type :int4 :typmod -1 :notnull t))
           (table (make-pg-class :name "t" :oid 17000 :columns (vector column)))
           (changes nil) (names nil))
      (setf (gethash "t" (database-tables db)) table)
      (loop for predicate in '(" WHERE (k < 0)" " WHERE (k > 0)" " WHERE (NULL)" "")
            for name in '("neg" "pos" "unknown" "all_keys") for bit from 0
            for sql = (format nil "CREATE PUBLICATION ~a FOR TABLE t~a" name predicate)
            for ast = (first (parse-statements sql))
            for publication = (make-pg-publication :name name :oid (+ 17100 bit) :tables (getf ast :tables))
            do (setf (gethash name (database-publications db))
                     (validate-publication-definition publication db))
               (when (logbitp bit mask) (push name names)))
      (let* ((selection (with-write-lock (logical-capture-publications (list table) :update)))
             (change (make-logical-change :kind :update :database-oid (database-oid db)
                                          :relation-name "t" :relation-oid 17000
                                          :columns (logical-relation-columns table) :key-attnums '(1)
                                          :old-values (vector old) :new-values (vector new)
                                          :publication-selection selection)))
        (logical-resolve-publication-filters change table '(1))
        (let ((decoded (logical-decode-change (logical-encode-change change))))
          (clrhash (database-publications db))
          (standard-map-selected-changes
           (make-logical-transaction :changes (list decoded)) names
           (lambda (item) (push item changes)))
          (flet ((matches (value)
                   (or (logbitp 3 mask)
                       (and (minusp value) (logbitp 0 mask))
                       (and (plusp value) (logbitp 1 mask)))))
            (let* ((before (matches old)) (after (matches new))
                                          (expected (cond ((and before after) :update) (before :delete) (after :insert))))
              (and (eq :update (logical-change-kind decoded))
                   (equalp (vector old) (logical-change-old-values decoded))
                   (equalp (vector new) (logical-change-new-values decoded))
                   (if expected
                       (and (= 1 (length changes))
                            (eq expected (logical-change-kind (first changes)))
                            (equalp (and before (vector old)) (logical-change-old-values (first changes)))
                            (equalp (and after (vector new)) (logical-change-new-values (first changes))))
                       (null changes))))))))))

(rove:deftest stored-publication-filter-uses-table-identity
    (unit-check-property 'publication-filter-survives-catalog :seed 3620))

(cl-spec:defproperty publication-insert-uses-default-identity
    ((key (range integer 1 4)) (primary (range integer 0 1)) (value (range integer -500 500)))
  (:about standard-selected-row)
  (:trials (:normal 64))
  (let* ((columns (loop for i from 1 to 4
                        collect (list :attnum i :name (format nil "c~d" i) :type :int4 :typmod -1 :notnull t)))
         (selection '((:relation-oid 10 :publications ((:name "p" :oid 20 :generation 1 :filter-result nil)))))
         (row (make-logical-change :kind :insert :database-oid 1 :relation-oid 10 :relation-name "t"
                                   :columns columns :key-attnums (list key) :private-key-p (zerop primary)
                                   :publication-selection selection
                                   :new-values (make-array 4 :initial-element value)))
         (decoded (logical-decode-change (logical-encode-change row)))
         (standard (standard-selected-row '("p") decoded)))
    (and (equal (logical-change-key-attnums standard) (and (plusp primary) (list key)))
         (equal (logical-change-key-attnums decoded) (list key))
         (equalp (logical-change-new-values standard) (logical-change-new-values row)))))

(rove:deftest publication-filters-union-before-update-conversion
    (unit-check-property 'publication-union-follows-old-and-new-rows :seed 3621))

(cl-spec:defproperty standard-filter-preserves-boolean-groups
    ((lo (range integer -900 900)) (hi (range integer -900 900)) (eq (range integer -900 900)))
  (:about logical-standard-copy-filter)
  (:trials (:normal 128))
  (let* ((original (format nil "(id >= ~d AND id < ~d) OR NOT (id = ~d OR id IS NULL)" lo hi eq))
         (copy (logical-standard-copy-filter original '("id"))))
    (flet ((read-condition (sql)
             (let* ((parser (make-sql-parser :tokens (tokenize sql)))
                    (condition (parse-expr parser)))
               (and (at-eof-p parser) condition))))
      (equal (read-condition original) (read-condition copy)))))

(rove:deftest publication-insert-hides-private-fallback
    (unit-check-property 'publication-insert-uses-default-identity :seed 3622))

(rove:deftest standard-snapshot-restricts-remote-predicates
    (unit-check-property 'standard-filter-preserves-boolean-groups :seed 3623)
  (rove:ok (equal "(\"id\" = 'a''b'::text)"
                  (logical-standard-copy-filter "(id = 'a''b'::text)" '("id"))))
  (rove:ok (equal "NULL::boolean" (logical-standard-copy-filter "NULL::boolean" '("id"))))
  (rove:ok (equal "(\"id\" > 32767::smallint)"
                  (logical-standard-copy-filter "(id > (32767)::smallint)" '("id"))))
  (dolist (sql '("id > (32768)::smallint" "id > (2147483648)::integer"))
    (rove:ok (handler-case (progn (logical-standard-copy-filter sql '("id")) nil)
               (pg-error (e) (equal (pg-error-sqlstate e) "22003")))))
  (dolist (sql '("id > 0; SELECT 1" "id > 0 FOR UPDATE" "id IN (SELECT 1)"
                 "nonkey > 0" "other.id = 1" "length(id) > 3" "id = $1"
                 "id::smallint > 0" "id::integer > 1" "id::other = 1"
                 "id > 0 UNION SELECT 1" ""))
    (rove:ok (handler-case (progn (logical-standard-copy-filter sql '("id")) nil)
               (simple-error (e) (search "unsupported standard publication filter" (princ-to-string e)))))))

(cl-spec:defproperty changed-publication-members-get-fresh-oids
    ((threshold (range integer -500 500)) (delta (range integer -1 1)))
  (:about assign-publication-member-oids)
  (:trials (:normal 64))
  (with-test-catalog (db)
    (let ((key (make-pg-column :attnum 1 :name "k" :type :int4)))
      (setf (gethash "t" (database-tables db))
            (make-pg-class :name "t" :oid 17000 :columns (vector key))))
    (flet ((publication (value previous)
             (let* ((sql (format nil "CREATE PUBLICATION p FOR TABLE t WHERE (k > ~d)" value))
                    (ast (first (parse-statements sql)))
                    (pub (make-pg-publication :name "p" :oid 17100 :tables (getf ast :tables))))
               (validate-publication-definition pub db)
               (assign-publication-member-oids pub previous)
               (publication-from-sexp (publication-to-sexp pub))))
           (member-oid (pub) (getf (first (pg-publication-tables pub)) :member-oid)))
      (let* ((first (publication threshold nil))
             (next (publication (+ threshold delta) first))
             (last (publication threshold next)))
        (and (plusp (member-oid first))
             (if (zerop delta)
                 (= (member-oid first) (member-oid next) (member-oid last))
                 (< (member-oid first) (member-oid next) (member-oid last))))))))

(rove:deftest standard-publication-signature-rejects-filter-drift
    (let* ((options (make-logical-subscription-options :mode :standard))
           (one '("a" . "SELECT * FROM ONLY public.a WHERE (k = 1)"))
           (two '("b" . "SELECT * FROM ONLY public.b WHERE (k = 2)")))
      (logical-standard-bind-filters options (list one two))
      (let ((digest (logical-subscription-options-filter-signature options)))
        (rove:ok (= (length digest) 64))
        (logical-standard-bind-filters options (list two one))
        (rove:ok (equal digest (logical-subscription-options-filter-signature options)))
        (dolist (changed (list nil (list one) (list one (cons "b" "SELECT * FROM ONLY public.b WHERE (k = 3)"))))
          (rove:ok (handler-case (progn (logical-standard-bind-filters options changed) nil)
                     (error () t))))
        (rove:ok (equal digest (logical-subscription-options-filter-signature options))))))

(rove:deftest publication-membership-follows-filter-identity
    (unit-check-property 'changed-publication-members-get-fresh-oids :seed 3624))

(rove:deftest standard-progress-retains-original-membership
    (let* ((options (make-logical-subscription-options :mode :standard))
           (members '(("51" "61" "71" "rows"))))
      (logical-standard-check-members options members)
      (logical-standard-check-members options (copy-tree members))
      (dolist (changed '(nil (("52" "61" "71" "rows")) (("51" "62" "71" "rows"))
                         (("51" "61" "72" "rows")) (("51" "61" "71" "renamed"))))
        (rove:ok (handler-case (progn (logical-standard-check-members options changed) nil)
                   (error (condition) (search "membership changed" (princ-to-string condition))))))
      (rove:ok (equal members (logical-subscription-options-publication-members options)))))

(defclass stalled-publication-input (sb-gray:fundamental-binary-input-stream) ())

(defmethod sb-gray:stream-read-byte ((stream stalled-publication-input))
  (declare (ignore stream))
  (error 'sb-ext:timeout))

(rove:deftest standard-stream-times-out-before-commit
    (let* ((input (make-instance 'stalled-publication-input))
           (monitor (make-pg-client :stream (make-two-way-stream input (make-broadcast-stream))))
           (options (make-logical-subscription-options :mode :standard :publication "pub"))
           (runtime (make-logical-subscription-runtime
                     :options options :current-lsn 23 :transaction-open-p t :final-lsn 41
                     :publication-monitor monitor))
           (message (handler-case (logical-apply-stream-operation runtime '(#\C 42 41) 102)
                      (error (c) (princ-to-string c)))))
      (rove:ok (equal message "standard publication check timed out"))
      (rove:ok (= 23 (logical-subscription-runtime-current-lsn runtime)))
      (rove:ok (null (logical-subscription-runtime-publication-check-time runtime)))
      (rove:ok (logical-subscription-runtime-transaction-open-p runtime))))

(rove:deftest standard-stream-rechecks-commit-after-a-recent-probe
    ;; Model a publisher returning zero memberships. Only an explicit probe
    ;; can report this error because there is no usable target connection.
    (let* ((options (make-logical-subscription-options :mode :standard :publication "pub"
                                                       :publication-members '(("11" "12" "13" "rows"))))
           (runtime (make-logical-subscription-runtime
                     :options options :current-lsn 23 :transaction-open-p t :final-lsn 41
                     :publication-check-time 100)))
      (uiop:with-temporary-file (:stream out :pathname path :element-type '(unsigned-byte 8))
        (dotimes (i 3)
          (send-command-complete out "SELECT 0")
          (send-ready-for-query out #\I))
        (finish-output out)
        (with-open-file (in path :element-type '(unsigned-byte 8))
          (setf (logical-subscription-runtime-publication-monitor runtime)
                (make-pg-client :stream (make-two-way-stream in out)))
          (dotimes (i 50)
            (logical-apply-stream-operation runtime (list #\k (+ i 25) nil) 101))
          (rove:ok (zerop (file-position in)))
          (flet ((rejected (frame now)
                   (handler-case (progn (logical-apply-stream-operation runtime frame now) nil)
                     (error (c) (search "membership changed" (princ-to-string c))))))
            (rove:ok (rejected '(#\C 42 41) 102))
            (rove:ok (rejected '(#\k 45 t) 103))
            (rove:ok (rejected '(#\k 55 nil) (+ 100 internal-time-units-per-second))))
          (rove:ok (= 23 (logical-subscription-runtime-current-lsn runtime)))
          (rove:ok (logical-subscription-runtime-transaction-open-p runtime))))))

(cl-spec:defproperty publication-spool-is-an-owned-byte-snapshot
    ((n (range integer 0 1700)) (kind (range integer 0 2))
                                (code (range integer 0 2)) (extra (range integer -1 1)))
  (:about logical-spool-append-change)
  (:trials (:normal 256))
  (let* ((*query-temp-directory* (uiop:temporary-directory))
         (spool (make-logical-spool))
         (value (make-string n :initial-element (char "aą🙂" code)))
         (row (vector 7 11 value))
         (change (logical-test-change (nth kind '(:insert :update :delete)) 11 702
                                      :old-values (unless (zerop kind) row)
                                      :new-values (unless (= kind 2) row)))
         (checks nil))
    (setf (logical-change-publication-selection change)
          '((:relation-oid 702 :publications ((:name "pub_α" :oid 710 :generation 42 :filter-result :match)))))
    (let* ((expected (logical-encode-change change))
           (size (length expected))
           (*logical-capture-memory-bytes* (+ size extra)))
      (unwind-protect
           (progn
             (logical-spool-append-change spool change size :after-measure (lambda (n) (push n checks)))
             (fill value #\z)
             (logical-spool-seal spool)
             (and (equal (list size) checks) (= (logical-spool-bytes spool) size)
                  (= (logical-spool-count spool) 1)
                  (eql (not (null (logical-spool-stream spool))) (minusp extra))
                  (equalp (logical-spool-events-in-order spool) (list expected))))
        (close-logical-spool spool)))))

(rove:deftest publication-spool-measures-before-storage
    (unit-check-property 'publication-spool-is-an-owned-byte-snapshot :seed 3625)
  (dolist (pad '(0 1023 1024 4095 4096 8192))
    (let* ((message (make-string pad :initial-element #\λ))
           (change (logical-test-change :insert 11 702 :new-values (vector 3 19 message)))
           (event (logical-encode-change change))
           (size (length event))
           (*logical-capture-memory-bytes* (* 2 size))
           (spool (make-logical-spool)))
      (unwind-protect
           (progn
             (rove:ok (signals-sqlstate-p "54000" (logical-spool-append-change spool change (1- size))))
             (rove:ok (logical-spool-failed-p spool))
             (rove:ok (zerop (logical-spool-count spool)))
             (rove:ok (zerop (logical-spool-bytes spool))))
        (close-logical-spool spool)))))

(rove:deftest publication-spool-checks-resident-admission-boundary
    ;; The admission callback runs after sizing. A short event is already
    ;; captured. A longer event must fit and reproduce the measured bytes.
    (dolist (size '(1024 1025))
      (dolist (delta '(-1 0 65536))
        (let* ((*logical-capture-memory-bytes* size)
               (row (vector 7 11 ""))
               (change (logical-test-change :insert 11 702 :new-values row))
               (n (- size (length (logical-encode-change change))))
               (spool (make-logical-spool))
               (measured nil))
          (setf (aref row 2) (make-string n :initial-element #\x))
          (flet ((mutate (length)
                   (setf measured length
                         (aref row 2) (make-string (+ n delta) :initial-element #\y))))
            (unwind-protect
                 (let* ((expected (logical-encode-change change))
                        (outcome (handler-case
                                     (logical-spool-append-change spool change size :after-measure #'mutate)
                                   (pg-error (c) (pg-error-sqlstate c))
                                   (error (c) (princ-to-string c)))))
                   (rove:ok (eql measured size))
                   (cond ((= size 1024)
                          (rove:ok (eql outcome size))
                          (logical-spool-seal spool)
                          (rove:ok (null (logical-spool-stream spool)))
                          (rove:ok (equalp (logical-spool-events-in-order spool) (list expected))))
                         (t
                          (rove:ok (equal outcome (if (plusp delta) "54000" "logical event changed during encoding")))
                          (rove:ok (logical-spool-failed-p spool))
                          (rove:ok (zerop (logical-spool-count spool)))
                          (rove:ok (zerop (logical-spool-bytes spool))))))
              (close-logical-spool spool)))))))
