;;;; ACL text I/O, rights, iteration, updates and hashes.

(in-package #:pg)

(defconstant +sql-acl-name-limit+ 63)
(defparameter +sql-acl-privileges+
  #((#\a . "INSERT") (#\r . "SELECT") (#\w . "UPDATE") (#\d . "DELETE")
    (#\D . "TRUNCATE") (#\x . "REFERENCES") (#\t . "TRIGGER") (#\X . "EXECUTE")
    (#\U . "USAGE") (#\C . "CREATE") (#\T . "TEMPORARY") (#\c . "CONNECT")
    (#\s . "SET") (#\A . "ALTER SYSTEM") (#\m . "MAINTAIN")))

(defparameter +sql-acl-rights+ (map 'string #'car +sql-acl-privileges+))

(defun sql-acl-name-character-p (character &optional input-p)
  (let ((code (char-code character)))
    (or (<= 48 code 57) (<= 65 code 90) (<= 97 code 122)
        (= code 95) (and input-p (>= code 128)))))

(defun read-sql-acl-name (text start)
  (let ((end (length text))
        (position (or (position-if-not #'pg.sql-runtime::sql-array-space-p text :start start)
                      (length text)))
        (quoted nil)
        (bytes 0))
    (flet ((emit (character output)
             (let ((code (char-code character)))
               (incf bytes (cond ((< code #x80) 1) ((< code #x800) 2)
                                 ((< code #x10000) 3) (t 4))))
             (when (> bytes +sql-acl-name-limit+)
               (ereport "42622" "identifier too long"
                        :detail "Identifier must be less than 64 characters."))
             (write-char character output)))
      (let ((name
              (with-output-to-string (output)
                (loop while (< position end)
                      for character = (char text position)
                      do (cond ((char= character #\")
                                (incf position)
                                (if (and quoted (< position end)
                                         (char= (char text position) #\"))
                                    (progn (emit character output) (incf position))
                                    (setf quoted (not quoted))))
                               ((or quoted (sql-acl-name-character-p character t))
                                (emit character output)
                                (incf position))
                               (t (return)))))))
        (values name (or (position-if-not #'pg.sql-runtime::sql-array-space-p text :start position)
                         end))))))

(defun sql-acl-role-oid (name roles)
  (let ((role (find name roles :key #'pg-role-name :test #'string=)))
    (unless role (ereport "42704" "role \"~a\" does not exist" name))
    (pg-role-oid role)))

(defun sql-aclitem-input (text &optional (roles (sql-visible-roles)))
  "Parse a scalar ACL item and bind role names to the visible role identifiers."
  (let* ((end (length text))
         (privileges 0)
         (grant-options 0)
         (last-mode 0))
    (multiple-value-bind (name position) (read-sql-acl-name text 0)
      (unless (and (< position end) (char= (char text position) #\=))
        (unless (member name '("group" "user") :test #'string=)
          (ereport "22P02" "unrecognized key word: \"~a\"" name
                   :hint "ACL key word must be \"group\" or \"user\"."))
        (multiple-value-setq (name position) (read-sql-acl-name text position))
        (when (zerop (length name))
          (ereport "22P02" "missing name"
                   :hint "A name must follow the \"group\" or \"user\" key word.")))
      (unless (and (< position end) (char= (char text position) #\=))
        (ereport "22P02" "missing \"=\" sign"))
      (incf position)
      (loop while (< position end)
            for character = (char text position)
            for code = (char-code character)
            while (or (char= character #\*) (<= 65 code 90) (<= 97 code 122))
            do (if (char= character #\*)
                   (setf grant-options (logior grant-options last-mode))
                   (let ((index (position character +sql-acl-rights+)))
                     (unless index
                       (ereport "22P02" "invalid mode character: must be one of \"~a\""
                                +sql-acl-rights+))
                     (setf last-mode (ash 1 index))))
               (setf privileges (logior privileges last-mode))
               (incf position))
      (let ((grantee (if (zerop (length name)) 0 (sql-acl-role-oid name roles)))
            (grantor +bootstrap-role-oid+))
        (if (and (< position end) (char= (char text position) #\/))
            (progn
              (multiple-value-setq (name position) (read-sql-acl-name text (1+ position)))
              (when (zerop (length name))
                (ereport "22P02" "a name must follow the \"/\" sign"))
              (setf grantor (sql-acl-role-oid name roles)))
            (when *output-stream*
              (send-notice *output-stream* (format nil "defaulting grantor to user ID ~d" grantor)
                           "WARNING" "0L000")))
        (when (position-if-not #'pg.sql-runtime::sql-array-space-p text :start position)
          (ereport "22P02" "extra garbage at the end of the ACL specification"))
        (make-sql-aclitem :grantee grantee :grantor grantor
                          :privileges privileges :grant-options grant-options)))))

(defun sql-acl-name-output (name)
  (if (every #'sql-acl-name-character-p name)
      name
      (catalog-sql-quote-ident name)))

(defun write-sql-acl-role (oid roles output)
  (let ((role (find oid roles :key #'pg-role-oid)))
    (if role
        (write-string (sql-acl-name-output (pg-role-name role)) output)
        (princ oid output))))

(defun sql-aclitem-output (value)
  "Render an ACL item using current role names, or its numeric OIDs after a drop."
  ;; Catalog projections can already contain canonical ACL strings.
  (if (stringp value)
      value
      (let ((roles (sql-visible-roles)))
        (with-output-to-string (output)
          (unless (zerop (sql-aclitem-grantee value))
            (write-sql-acl-role (sql-aclitem-grantee value) roles output))
          (write-char #\= output)
          (loop for right across +sql-acl-rights+ for bit from 0
                do (when (logbitp bit (sql-aclitem-privileges value)) (write-char right output))
                   (when (logbitp bit (sql-aclitem-grant-options value)) (write-char #\* output)))
          (write-char #\/ output)
          (write-sql-acl-role (sql-aclitem-grantor value) roles output)))))

(defparameter +sql-default-acl-rights+
  '((#\c "" "") (#\r "" "arwdDxtm") (#\s "" "rwU") (#\d "Tc" "CTc")
    (#\f "X" "X") (#\l "U" "U") (#\L "" "rw") (#\n "" "UC")
    (#\p "" "sA") (#\t "" "C") (#\F "" "U") (#\S "" "U") (#\T "U" "U"))
  "Object abbreviation followed by PUBLIC and owner privileges in C acldefault order.")

(defun sql-acl-rights-mask (rights)
  (reduce #'logior rights
          :key (lambda (right) (ash 1 (position right +sql-acl-rights+)))
          :initial-value 0))

(defun sql-acldefault (abbreviation owner)
  "Return the built-in ACL for OWNER before applying configurable default grants."
  (let ((defaults (assoc (code-char abbreviation) +sql-default-acl-rights+)))
    (unless defaults
      (ereport "22023" "unrecognized object type abbreviation: \"~a\""
               (if (<= 32 abbreviation 126)
                   (code-char abbreviation)
                   (format nil "\\~3,'0o" abbreviation))))
    (destructuring-bind (object-type public-rights owner-rights) defaults
      (declare (ignore object-type))
      (make-catalog-array
       :aclitem
       (loop for grantee in (list 0 owner)
             for rights in (list public-rights owner-rights)
             when (plusp (length rights))
               collect (make-sql-aclitem :grantee grantee :grantor owner
                                         :privileges (sql-acl-rights-mask rights)
                                         :grant-options 0))))))

(defparameter +aclexplode-result-fields+
  '(("grantor" :oid) ("grantee" :oid) ("privilege_type" :text) ("is_grantable" :bool)))

(defun checked-sql-acl-items (acl)
  "Validate an ACL array and return its entries in storage order."
  (unless (eq (sql-array-element-type-id acl) :aclitem)
    (ereport "22023" "ACL array contains wrong data type"))
  (unless (= (length (sql-array-dimensions acl)) 1)
    (ereport "22023" "ACL arrays must be one-dimensional"))
  (let ((items (sql-array-elements acl)))
    (when (find +null+ items)
      (ereport "22004" "ACL arrays must not contain null values"))
    items))

(defun sql-acl-contains-p (acl value)
  "Find a single matching grantee and grantor with all requested rights."
  (let* ((items (checked-sql-acl-items acl))
         (roles (when (or (stringp value) (some #'stringp items))
                  (sql-visible-roles)))
         (needle (if (stringp value) (sql-aclitem-input value roles) value))
         (privileges (sql-aclitem-privileges needle))
         (options (sql-aclitem-grant-options needle)))
    (loop for entry across items
          for item = (if (stringp entry) (sql-aclitem-input entry roles) entry)
            thereis (and (= (sql-aclitem-grantee item) (sql-aclitem-grantee needle))
                         (= (sql-aclitem-grantor item) (sql-aclitem-grantor needle))
                         (= (logand (sql-aclitem-privileges item) privileges) privileges)
                         (= (logand (sql-aclitem-grant-options item) options) options)))))

(defun sql-acl-insert (acl item)
  (declare (ignore acl item))
  (ereport "0A000" "aclinsert is no longer supported"))

(defun sql-acl-remove (acl item)
  (declare (ignore acl item))
  (ereport "0A000" "aclremove is no longer supported"))

(defun make-aclexplode-iterator (acl)
  "Emit one record per privilege in ACL array order and canonical privilege order."
  (when (eq acl +null+)
    (return-from make-aclexplode-iterator
      (make-sql-record-iterator +aclexplode-result-fields+ nil)))
  (let* ((items (checked-sql-acl-items acl))
         (roles (when (some #'stringp items) (sql-visible-roles)))
         (index 0)
         (bit 0)
         (item nil))
    (lambda ()
      (block next
        (loop while (< index (length items))
              do (unless item
                   (let ((value (aref items index)))
                     ;; Catalog ACL projections already hold canonical text.
                     (setf item (if (stringp value) (sql-aclitem-input value roles) value))))
                 (loop while (< bit (length +sql-acl-rights+))
                       for current = bit
                       do (incf bit)
                          (when (logbitp current (sql-aclitem-privileges item))
                            (return-from next
                              (values
                               (make-sql-record
                                :fields +aclexplode-result-fields+
                                :values (vector (sql-aclitem-grantor item)
                                                (sql-aclitem-grantee item)
                                                (cdr (aref +sql-acl-privileges+ current))
                                                (logbitp current (sql-aclitem-grant-options item))))
                               t))))
                 (incf index)
                 (setf bit 0 item nil))
        (values nil nil)))))

(defun map-sql-privileges (privileges function)
  "Visit every comma-separated privilege after trimming SQL whitespace."
  (loop for start = 0 then (1+ end)
        for end = (position #\, privileges :start start)
        do (funcall function
                    (string-trim '(#\Space #\Tab #\Newline #\Return #\Page #\Vt)
                                 (subseq privileges start end)))
        while end))

(defun sql-makeaclitem (grantee grantor privileges grantable-p)
  "Construct an ACL value from role OIDs and comma-separated privilege names."
  (let ((rights 0))
    (map-sql-privileges
     privileges
     (lambda (privilege)
       (let ((index
               (when (every (lambda (character) (< (char-code character) 128)) privilege)
                 (position (if (string-equal privilege "TEMP") "TEMPORARY" privilege)
                           +sql-acl-privileges+ :key #'cdr :test #'string-equal))))
         (unless index
           (ereport "22023" "unrecognized privilege type: \"~a\"" privilege))
         (setf rights (logior rights (ash 1 index))))))
    (make-sql-aclitem :grantee grantee :grantor grantor :privileges rights
                      :grant-options (if grantable-p rights 0))))

(defun sql-aclitem-equal-p (left right)
  "Compare role OIDs, privileges and grant options for typed and catalog ACL items."
  (when (or (stringp left) (stringp right))
    (let ((roles (sql-visible-roles)))
      (when (stringp left) (setf left (sql-aclitem-input left roles)))
      (when (stringp right) (setf right (sql-aclitem-input right roles)))))
  (and (= (sql-aclitem-grantee left) (sql-aclitem-grantee right))
       (= (sql-aclitem-grantor left) (sql-aclitem-grantor right))
       (= (sql-aclitem-privileges left) (sql-aclitem-privileges right))
       (= (sql-aclitem-grant-options left) (sql-aclitem-grant-options right))))

(defun sql-aclitem-hash-sum (value)
  "Return the low word of PostgreSQL's ACL hash sum.
Grant options occupy the high word of the rights field."
  (let ((item (if (stringp value) (sql-aclitem-input value) value)))
    (ldb (byte 32 0)
         (+ (sql-aclitem-grantee item) (sql-aclitem-grantor item)
            (sql-aclitem-privileges item)))))

(defun sql-aclitem-hash (value)
  (let ((sum (sql-aclitem-hash-sum value)))
    (- (logxor sum #x80000000) #x80000000)))

(defun sql-aclitem-hash-extended (value seed)
  "Hash the ACL sum with PostgreSQL's unsigned-word hash when SEED is nonzero."
  (let ((sum (sql-aclitem-hash-sum value)))
    (if (zerop seed)
        sum
        ;; A native-order four-byte input adds the same word to the hash state.
        (let ((bytes (make-array 4 :element-type '(unsigned-byte 8))))
          (dotimes (index 4)
            (setf (aref bytes index)
                  (ldb (byte 8 (* 8 #+big-endian (- 3 index) #-big-endian index)) sum)))
          (postgres-hash-octets-extended bytes seed)))))
