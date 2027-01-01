;;;; Cursors, CALL, maintenance, EXPLAIN, transactions and settings.

(in-package #:pg)

(defun parse-declare-cursor (p)
  (let* ((name (pident p))
         (options
           (loop for option = (cond ((match-kw p "no") (expect-kw p "scroll") :no-scroll)
                                    ((match-kw p "scroll") :scroll)
                                    ((match-kw p "binary") :binary)
                                    ((match-kw p "asensitive") :asensitive)
                                    ((match-kw p "insensitive") :insensitive))
                 while option collect option)))
    (expect-kw p "cursor")
    (let ((hold-p (cond ((match-kw p "with") (expect-kw p "hold") t)
                        ((match-kw p "without") (expect-kw p "hold") nil))))
      (expect-kw p "for")
      (list :type :declare-cursor :name name :options options :hold-p hold-p
            :query (parse-select-expression p)))))

(defun parse-fetch-cursor (p type)
  (flet ((count-start-p ()
           (or (eq (pkind p) :integer) (op-p p "+") (op-p p "-")))
         (signed-count ()
           (let ((sign (if (match-op p "-") -1 (progn (match-op p "+") 1))))
             (unless (eq (pkind p) :integer)
               (syntax-error p "expected an integer cursor count"))
             (let ((magnitude (parse-integer-literal p)))
               (when (> magnitude #x7fffffff)
                 (syntax-error p "cursor count exceeds integer range"))
               (* sign magnitude)))))
    (multiple-value-bind (direction count)
        (cond ((match-kw p "next") (values :forward 1))
              ((match-kw p "prior") (values :backward 1))
              ((match-kw p "first") (values :absolute 1))
              ((match-kw p "last") (values :absolute -1))
              ((match-kw p "absolute") (values :absolute (signed-count)))
              ((match-kw p "relative") (values :relative (signed-count)))
              ((match-kw p "all") (values :forward :all))
              ((or (kw-p p "forward") (kw-p p "backward"))
               (let ((direction (if (match-kw p "forward") :forward
                                    (progn (expect-kw p "backward") :backward))))
                 (values direction (cond ((match-kw p "all") :all)
                                         ((count-start-p) (signed-count))
                                         (t 1)))))
              ((count-start-p) (values :forward (signed-count)))
              (t (values :forward 1)))
      (or (match-kw p "from") (match-kw p "in"))
      (list :type type :name (pident p) :direction direction :count count))))

(defun parse-call-statement (p)
  (let ((reference (parse-routine-ddl-name p)))
    (expect-punct p #\()
    (multiple-value-bind (arguments variadic order) (parse-call-arguments p)
      (when order (syntax-error p))
      (list :type :call :name reference :arguments arguments :variadic variadic))))

(defun parse-apply-logical-event (p)
  ;; Private worker command; exec-apply-logical-event checks the connection's
  ;; application name before accepting this trusted replication payload.
  (expect-kw p "logical")
  (expect-kw p "event")
  (let ((event-key (parse-string-literal p))
        (event-lsn (parse-integer-literal p))
        (payload (parse-string-literal p)))
    (list :type :apply-logical-event :event-key event-key
          :event-lsn event-lsn :payload payload)))

(defun parse-maintenance-targets (p)
  "Keep each ONLY marker with its named VACUUM or ANALYZE target."
  (flet ((target ()
           (let ((only-p (match-kw p "only")))
             (cons (parse-dml-target p) only-p))))
    (let* ((first (target))
           (rest (loop while (match-punct p #\,) collect (target))))
      (list* :table (car first) :other-tables (mapcar #'car rest)
             :only-flags (mapcar #'cdr (cons first rest)) nil))))

(defun parse-utility-option-value (p)
  "Read the raw utility option argument before applying option-specific rules."
  (when (or (punct-p p #\,) (punct-p p #\)))
    (return-from parse-utility-option-value (values nil :omitted)))
  (let* ((negative-p (match-op p "-"))
         (signed-p (or negative-p (match-op p "+")))
         (kind (pkind p)))
    (unless (or (member kind '(:integer :numeric))
                (and (not signed-p) (member kind '(:ident :string))))
      (syntax-error p))
    (let ((value (token-value (pnext p))))
      (values (cond ((not negative-p) value)
                    ((eq kind :integer) (- value))
                    (t (concatenate 'string "-" value)))
              kind))))

(defun decode-utility-boolean (key name value kind)
  "Use defGetBoolean's accepted spellings for utility options.
Return the diagnostic separately so EXPLAIN can defer reporting it."
  (cond ((or (eq kind :omitted) (and (eq kind :integer) (= value 1)))
         (values key t))
        ((and (eq kind :integer) (zerop value)) (values key nil))
        ((and (member kind '(:ident :string))
              (member value '("true" "false" "on" "off") :test #'string-equal))
         (values key (not (null (member value '("true" "on") :test #'string-equal)))))
        (t (values nil nil (list "42601" "~a requires a Boolean value" name)))))

(defun parse-vacuum (p)
  (let ((options (list :full-p nil :freeze-p nil :analyze-p nil)))
    (if (match-punct p #\()
        (progn
          (loop for name = (pident p)
                for key = (cdr (assoc name '(("full" . :full-p) ("freeze" . :freeze-p)
                                             ("analyze" . :analyze-p) ("analyse" . :analyze-p)
                                             ("disable_page_skipping" . :disable-page-skipping-p))
                                      :test #'string=))
                do (unless key (ereport "42601" "unrecognized VACUUM option ~s" name))
                   (multiple-value-bind (value kind) (parse-utility-option-value p)
                     (multiple-value-bind (property enabled diagnostic)
                         (decode-utility-boolean key name value kind)
                       (when diagnostic (apply #'ereport diagnostic))
                       (setf (getf options property) enabled)))
                while (match-punct p #\,))
          (expect-punct p #\)))
        (setf (getf options :full-p) (match-kw p "full")
              (getf options :freeze-p) (match-kw p "freeze")
              (getf options :analyze-p) (or (match-kw p "analyze") (match-kw p "analyse"))))
    (list* :type :vacuum (nconc options (parse-maintenance-targets p)))))

(defun parse-analyze (p)
  (list* :type :analyze (parse-maintenance-targets p)))

(defun decode-explain-option (name value kind)
  "Return the option property and value, or a diagnostic.
A true fourth value marks a result-descriptor error that precedes volatility checks."
  (let ((key (cdr (assoc name '(("analyze" . :analyze-p) ("timing" . :timing-p)
                                ("buffers" . :buffers-p) ("costs" . :costs-p))
                         :test #'string=))))
    (cond
      (key (decode-utility-boolean key name value kind))
      ((string= name "format")
       (cond ((eq kind :omitted) (values nil nil (list "42601" "~a requires a parameter" name) t))
             ((and (stringp value) (string-equal value "text")) (values :format :text))
             ((and (stringp value) (string-equal value "json")) (values :format :json))
             ((and (stringp value) (member value '("xml" "yaml") :test #'string-equal))
              (values nil nil (list "0A000" "unsupported EXPLAIN format: ~a" value)))
             (t (values nil nil
                        (list "22023" "unrecognized value for EXPLAIN option \"format\": \"~a\"" value)))))
      ((member name '("verbose" "wal" "settings" "generic_plan" "summary"
                      "memory" "serialize" "io") :test #'string=)
       (values nil nil (list "0A000" "unsupported EXPLAIN option: ~a" name)))
      (t (values nil nil (list "42601" "unrecognized EXPLAIN option ~s" name))))))

(defun explain-timing-diagnostic (analyze-p timing-p)
  (when (and (eq timing-p t) (not analyze-p))
    (list "22023" "EXPLAIN option TIMING requires ANALYZE")))

(defun parse-explain (p &optional defer-options-p)
  (let ((options (list :analyze-p (match-kw p "analyze")
                       :timing-p :default :costs-p :default :format :text :buffers-p nil))
        (option-error nil))
    (when (match-punct p #\()
      (loop
        (let ((name (pident p)))
          (multiple-value-bind (value kind) (parse-utility-option-value p)
            (multiple-value-bind (key decoded diagnostic descriptor-error-p)
                (decode-explain-option name value kind)
              (cond (key (setf (getf options key) decoded))
                    ((not defer-options-p) (apply #'ereport diagnostic))
                    (descriptor-error-p (setf (getf options :descriptor-error) diagnostic))
                    (t (unless option-error (setf option-error diagnostic)))))))
        (unless (match-punct p #\,) (return)))
      (expect-punct p #\)))
    (let ((analyze-p (getf options :analyze-p))
          (timing-p (getf options :timing-p)))
      (unless option-error
        (setf option-error (explain-timing-diagnostic analyze-p timing-p)))
      (when (and option-error (not defer-options-p))
        (apply #'ereport option-error))
      (setf (getf options :timing-p) (or (eq timing-p t) (and analyze-p (not (null timing-p))))))
    (when (eq (getf options :costs-p) :default)
      (setf (getf options :costs-p) (eq (getf options :format) :json)))
    (when option-error
      (setf (getf options :option-error) option-error))
    (if (or (select-keyword-start-p p) (punct-p p #\())
        (list* :type :explain :statement (parse-select-expression p) options)
        (ereport "0A000" "EXPLAIN currently supports SELECT only"))))

(defun parse-isolation-level (p)
  (expect-kw p "isolation")
  (expect-kw p "level")
  (cond
    ((match-kw p "read")
     (cond
       ((match-kw p "committed") :read-committed)
       ((match-kw p "uncommitted")
        (ereport "0A000" "read uncommitted is not supported"))
       (t (syntax-error p))))
    ((match-kw p "repeatable")
     (expect-kw p "read")
     :repeatable-read)
    ((match-kw p "serializable")
     (ereport "0A000" "serializable is not supported"))
    (t (syntax-error p))))

(defun transaction-characteristic-start-p (p)
  (or (kw-p p "isolation") (kw-p p "read")))

(defun parse-transaction-characteristics (p)
  "Parse the supported per-transaction isolation and access-mode options."
  (let ((isolation-level nil)
        (isolation-seen nil)
        (read-only nil)
        (read-mode-seen nil))
    (loop while (transaction-characteristic-start-p p)
          do (cond
               ((kw-p p "isolation")
                (when isolation-seen
                  (ereport "42601" "transaction isolation level specified more than once"))
                (setf isolation-level (parse-isolation-level p)
                      isolation-seen t))
               ((match-kw p "read")
                (when read-mode-seen
                  (ereport "42601" "transaction access mode specified more than once"))
                (setf read-only
                      (cond ((match-kw p "only") t)
                            ((match-kw p "write") nil)
                            (t (syntax-error p "expected ONLY or WRITE")))
                      read-mode-seen t))
               (t (return)))
             (when (match-punct p #\,)
               (unless (transaction-characteristic-start-p p)
                 (syntax-error p "expected transaction characteristic after comma"))))
    (append (when isolation-seen (list :isolation-level isolation-level))
            (when read-mode-seen (list :read-only read-only)))))

(defun parse-set-value (p)
  "Keep numeric SET values as text for the setting's own input conversion."
  (cond
    ((or (op-p p "-") (op-p p "+"))
     (let ((sign (pval p)))
       (pnext p)
       (unless (member (pkind p) '(:integer :numeric))
         (syntax-error p "expected setting value"))
       (concatenate 'string (if (string= sign "+") "" sign)
                    (princ-to-string (token-value (pnext p))))))
    ((member (pkind p) '(:integer :numeric))
     (princ-to-string (token-value (pnext p))))
    ((eq (pkind p) :string)
     (token-value (pnext p)))
    ((eq (pkind p) :ident)
     (if (kw-p p "default")
         (progn (pnext p) :default)
         (pident p)))
    (t (syntax-error p "expected setting value"))))

(defun parse-search-path-setting (p)
  "Keep SET's list elements distinct from commas within a quoted SQL value."
  (let ((values (loop collect (parse-set-value p) while (match-punct p #\,))))
    (if (equal values '(:default))
        :default
        (progn
          (when (member :default values)
            (syntax-error p "DEFAULT cannot be combined with other search_path values"))
          (format nil "~{~a~^, ~}"
                  (mapcar (lambda (name)
                            (if (member name '("public" "pg_catalog") :test #'string=)
                                name
                                (catalog-sql-quote-ident name)))
                          values))))))

(defun parse-setting-name (p)
  (format nil "~{~a~^.~}"
          (cons (pident p)
                (loop while (match-punct p #\.) collect (pident p)))))

(defun parse-set (p)
  (let ((session-p (match-kw p "session")))
    (when (match-kw p "local")
      (when session-p (syntax-error p "SESSION and LOCAL are alternatives"))
      (when (match-kw p "time")
        (expect-kw p "zone")
        (return-from parse-set
          (list :type :set :name "timezone" :local-p t
                :value (if (match-kw p "local") :default (parse-set-value p)))))
      (let ((name (parse-setting-name p)))
        (unless (member name *session-local-setting-names* :test #'string-equal)
          (ereport "0A000" "SET LOCAL is unsupported for parameter ~s" name))
        (when (eq (pkind p) :op) (pnext p))
        (match-kw p "to")
        (return-from parse-set
          (list :type :set :name name :local-p t
                :value (if (string-equal name "search_path")
                           (parse-search-path-setting p)
                           (parse-set-value p))))))
    (cond
      ((and (not session-p) (match-kw p "constraints"))
       (let ((names (unless (match-kw p "all") (parse-ident-list p))))
         (list :type :set-constraints :names names
               :mode (cond ((match-kw p "immediate") :immediate)
                           ((match-kw p "deferred") :deferred)
                           (t (syntax-error p))))))
      ((match-kw p "transaction")
       (when session-p
         (ereport "0A000" "session transaction characteristics are not supported"))
       (if (match-kw p "snapshot")
           (list :type :set-transaction-snapshot
                 :token (parse-set-value p))
           (let ((characteristics (parse-transaction-characteristics p)))
             (unless characteristics
               (syntax-error p "expected transaction characteristic"))
             (list :type :set :transaction-options-p t
                   :transaction-options characteristics))))
      ((match-kw p "time")
       (expect-kw p "zone")
       (list :type :set :name "timezone"
             :value (if (match-kw p "local") :default (parse-set-value p))))
      ((match-kw p "characteristics")
       (expect-kw p "as")
       (expect-kw p "transaction")
       (let ((isolation-level (parse-isolation-level p)))
         (unless (eq isolation-level :read-committed)
           (ereport "0A000" "session transaction characteristics are not supported")))
       (list :type :set :session-characteristics-p t
             :name "transaction_isolation" :value "read committed"))
      (t
       (let ((name (parse-setting-name p)))
         (when (eq (pkind p) :op)
           (pnext p))
         (match-kw p "to")
         (list :type :set :name name
               :value (if (string-equal name "search_path")
                          (parse-search-path-setting p)
                          (parse-set-value p))))))))

(defun parse-show (p)
  (let ((name (parse-setting-name p)))
    (when (string= name "transaction")
      (expect-kw p "isolation")
      (expect-kw p "level")
      (setf name "transaction_isolation"))
    (list :type :show :name name)))

(defun parse-reset (p)
  (cond
    ((match-kw p "all")
     (list :type :reset :name "all"))
    ((match-kw p "time")
     (expect-kw p "zone")
     (list :type :reset :name "timezone"))
    (t
     (list :type :reset :name (parse-setting-name p)))))
