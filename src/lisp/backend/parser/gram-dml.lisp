;;;; COPY, INSERT, UPDATE, DELETE, MERGE and TRUNCATE.

(in-package #:pg)

(defun parse-copy (p)
  (let* ((query (when (match-punct p #\()
                  (with-parens (p :opening-consumed t) (parse-select-expression p))))
         (table (unless query (parse-relation-reference p)))
         (columns (when (and table (match-punct p #\())
                    (with-parens (p :opening-consumed t) (parse-ident-list p)))))
    (when (/= (length columns) (length (remove-duplicates columns :test #'string=)))
      (ereport "42701" "COPY column specified more than once"))
    (let ((from-p (and table (match-kw p "from"))))
      (if from-p
          (unless (match-kw p "stdin") (ereport "0A000" "only COPY FROM STDIN is supported"))
          (unless (and (match-kw p "to") (match-kw p "stdout"))
            (ereport "0A000" "only COPY TO STDOUT is supported")))
      (when (match-kw p "with")
        (ereport "0A000" "COPY options are not supported"))
      (if from-p
          (list :type :copy-from :table table :columns columns)
          (list :type :copy-to :columns columns :query
                (or query
                    (list :type :select :from table
                          :targets (if columns
                                       (mapcar (lambda (column) (list :expr (list :column column)))
                                               columns)
                                       (list (list :star t))))))))))

(defun parse-dml-target-column (p &key fields-p plain-name-p)
  "Read a column and the subscripts on its assignment target."
  (let ((column (pident p)) (dimensions nil) (slice-p nil))
    (when (and fields-p (match-punct p #\.))
      (return-from parse-dml-target-column (list :column column :field (pident p))))
    (loop while (match-punct p #\[)
          do (let* ((first (unless (op-p p ":") (parse-expr p)))
                    (colon (match-op p ":"))
                    (upper (if colon (unless (punct-p p #\]) (parse-expr p)) first)))
               (when colon (setf slice-p t))
               (push (list colon (if colon first nil) upper) dimensions)
               (expect-punct p #\])))
    (when (and plain-name-p (null dimensions))
      (return-from parse-dml-target-column column))
    (setf dimensions (nreverse dimensions))
    (list :column column
          :indices (and (not slice-p) (mapcar #'third dimensions))
          :slice (when slice-p
                   (mapcar (lambda (dimension)
                             (if (first dimension) (rest dimension)
                                 (list (list :const 1) (third dimension))))
                           dimensions)))))

(defun parse-insert (p)
  (expect-kw p "into")
  (let* ((table (parse-dml-target p))
         (alias (when (match-kw p "as") (pident p)))
         (targets (when (punct-p p #\()
                    (with-parens (p)
                      (loop collect (parse-dml-target-column p :fields-p t :plain-name-p t)
                            while (match-punct p #\,)))))
         (partial-p (some #'consp targets))
         (columns (if partial-p
                      (mapcar (lambda (item) (if (consp item) (getf item :column) item)) targets)
                      targets)))
    (let ((rows nil) (source nil) (default-values nil))
      (cond ((kw-p p "default")
             (when partial-p (syntax-error p "syntax error at or near \"DEFAULT\""))
             (expect-kw p "default")
             (expect-kw p "values") (setf default-values t))
            ((match-kw p "values")
             (setf rows (loop collect (parse-values-row p) while (match-punct p #\,))))
            ((or (select-start-p p) (punct-p p #\())
             (setf source (parse-select-expression p)))
            (t (syntax-error p "expected VALUES or SELECT")))
      (let ((conflict (parse-on-conflict p)))
        (multiple-value-bind (returning options) (parse-returning-clause p)
          (list :type :insert :table table :alias alias :columns columns :rows rows
                :source source :default-values default-values :on-conflict conflict
                :returning returning :returning-options options
                :column-targets (when partial-p
                                  (mapcar (lambda (item)
                                            (if (consp item) item (list :column item)))
                                          targets))))))))

(defun parse-dml-source (p)
  ;; Reuse SELECT source planning while keeping the mutation target separate;
  ;; name analysis later applies the stricter FROM/USING target visibility.
  (multiple-value-bind (from alias joins only-p) (parse-from p)
    (list* :type :select :from from :from-alias alias :joins joins :targets '((:star t))
           (when only-p (list :only t)))))

(defun parse-dml-set-clauses (p)
  "Read scalar and row assignments in destination order for the shared UPDATE analyzer."
  (flet ((target () (parse-dml-target-column p :fields-p t)))
    (loop append
          (if (punct-p p #\()
              (let ((targets (with-parens (p)
                               (loop collect (target) while (match-punct p #\,)))))
                (expect-op p "=")
                (let ((source (parse-expr p)))
                  (cond ((eq (first source) :row-constructor)
                         (let ((values (second source)))
                           (if (find :whole-row values :key #'first)
                               ;; The source scope determines the width of alias.*.
                               (progn
                                 (setf (getf (first targets) :row-set-fields) values
                                       (getf (first targets) :row-set-width) (length targets))
                                 targets)
                               (progn
                                 (unless (= (length targets) (length values))
                                   (ereport "42601" "number of columns does not match number of values"))
                                 (mapcar (lambda (item value) (append item (list :expr value))) targets values)))))
                        ((and (eq (first source) :sublink) (eq (second source) :scalar))
                         (setf (getf (first targets) :row-set-query) source
                               (getf (first targets) :row-set-width) (length targets))
                         targets)
                        (t
                         (ereport "0A000"
                                  "source for a multiple-column UPDATE item must be a sub-SELECT or ROW() expression")))))
              (let ((item (target)))
                (expect-op p "=")
                (list (append item (list :expr (parse-expr p))))))
          while (match-punct p #\,))))

(defun parse-modification-target (p only-p)
  "Read ONLY's optional parentheses or a trailing descendant marker."
  (let ((table (if (and only-p (punct-p p #\())
                   (with-parens (p) (parse-dml-target p))
                   (parse-dml-target p))))
    (values table (and (not only-p) (match-op p "*")))))

(defun parse-update (p)
  (let* ((only-p (match-kw p "only"))
         (table (parse-modification-target p only-p))
         (alias (cond ((match-kw p "as") (pident p))
                      ((and (eq (pkind p) :ident) (not (kw-p p "set"))) (pident p)))))
    (expect-kw p "set")
    (let ((sets (parse-dml-set-clauses p))
          (source nil) (where nil))
      (when (match-kw p "from") (setf source (parse-dml-source p)))
      (when (match-kw p "where")
        (setf where (parse-expr p)))
      (multiple-value-bind (returning options) (parse-returning-clause p)
        (list :type :update :table table :alias alias :only only-p :sets sets :where where :dml-source source
              :returning returning :returning-options options)))))

(defun parse-delete (p)
  (expect-kw p "from")
  (let* ((only-p (match-kw p "only"))
         (table (parse-modification-target p only-p))
         (alias (cond ((match-kw p "as") (pident p))
                      ((and (eq (pkind p) :ident)
                            (or (token-quoted-p (pcur p))
                                (not (member (pval p) '("where" "returning" "using") :test #'equal))))
                       (pident p))))
         (source nil) (where nil))
    (when (match-kw p "using") (setf source (parse-dml-source p)))
    (when (match-kw p "where")
      (setf where (parse-expr p)))
    (multiple-value-bind (returning options) (parse-returning-clause p)
      (list :type :delete :table table :alias alias :only only-p :where where :dml-source source
            :returning returning :returning-options options))))

(defun parse-merge-insert (p)
  (if (match-kw p "default")
      (progn (expect-kw p "values") (list :action :insert :default-values t))
      (let ((columns (when (punct-p p #\()
                       (with-parens (p)
                         (loop collect (parse-dml-target-column p :fields-p t :plain-name-p t)
                               while (match-punct p #\,)))))
            (override (when (match-kw p "overriding")
                        (prog1 (cond ((match-kw p "user") :user)
                                     ((match-kw p "system") :system)
                                     (t (syntax-error p "expected USER or SYSTEM")))
                          (expect-kw p "value")))))
        (expect-kw p "values")
        (list :action :insert :columns columns :overriding override :values (parse-values-row p)))))

(defun parse-merge-when (p)
  (let* ((kind (cond ((match-kw p "matched") :matched)
                     (t (expect-kw p "not")
                        (expect-kw p "matched")
                        (if (match-kw p "by")
                            (cond ((match-kw p "source") :not-matched-by-source)
                                  (t (expect-kw p "target") :not-matched-by-target))
                            :not-matched-by-target))))
         (condition (when (match-kw p "and") (parse-expr p))))
    (expect-kw p "then")
    (list* :match kind :condition condition
           (cond ((match-kw p "do")
                  (expect-kw p "nothing")
                  (list :action :nothing))
                 ((eq kind :not-matched-by-target)
                  (expect-kw p "insert")
                  (parse-merge-insert p))
                 ((match-kw p "update")
                  (expect-kw p "set")
                  (list :action :update :sets (parse-dml-set-clauses p)))
                 (t (expect-kw p "delete") (list :action :delete))))))

(defun parse-merge (p)
  "Read MERGE after consuming its leading keyword."
  (expect-kw p "into")
  (let ((only-p (match-kw p "only")))
    (multiple-value-bind (table include-descendants-p) (parse-modification-target p only-p)
      (let ((alias (unless (kw-p p "using")
                     (match-kw p "as")
                     (pident p))))
        (expect-kw p "using")
        (let ((source (parse-dml-source p)))
          (when (find-if (lambda (join) (getf join :from-item-start)) (getf source :joins))
            (syntax-error p "MERGE USING requires one source table reference"))
          (expect-kw p "on")
          (let ((on (parse-expr p)))
            (expect-kw p "when")
            (let ((arms (loop collect (parse-merge-when p) while (match-kw p "when"))))
              (multiple-value-bind (returning options) (parse-returning-clause p)
                (list :type :merge :table table :only-p only-p :include-descendants-p include-descendants-p
                      :alias alias :dml-source source :on on :arms arms
                      :returning returning :returning-options options)))))))))

(defun parse-truncate (p)
  (match-kw p "table")
  (let ((only nil))
    (list* :type :truncate
           :tables (loop for only-p = (match-kw p "only")
                         for table = (if (and only-p (punct-p p #\())
                                         (with-parens (p) (parse-public-ddl-relation-name p))
                                         (parse-public-ddl-relation-name p))
                         do (if only-p (push table only) (match-op p "*"))
                         collect table while (match-punct p #\,))
           (when only (list :only-tables only)))))
