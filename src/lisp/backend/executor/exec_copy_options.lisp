;;;; Resolve a COPY format once, before entering the frontend subprotocol.

(in-package #:pg)

(defstruct (copy-format (:copier nil))
  (kind :text)
  (delimiter 9 :type (unsigned-byte 8))
  (quote 34 :type (unsigned-byte 8))
  (escape 34 :type (unsigned-byte 8))
  null null-text default defaults
  (header 0)
  names force-quote force-not-null force-null force-array-p)

(defun copy-column-attnums (requested table &optional output-names)
  "CopyGetAttnums checks each name for duplicates before resolving the next.
RESOLVE-ATTNUMS allows repetitions. For a query, use the first matching
output label, since a SELECT can return multiple fields of the same name."
  (let ((attnums nil))
    (dolist (name requested (nreverse attnums))
      (let ((number (if table
                        (pg-column-attnum (resolve-column-or-error table name))
                        (let ((index (position name output-names :test #'string=)))
                          (unless index (ereport "42703" "column ~s does not exist" name))
                          (1+ index)))))
        (when (member number attnums)
          (ereport "42701" "column ~s specified more than once" name))
        (push number attnums)))))

(defun copy-column-flags (value names table)
  "Resolve the whole FORCE list before testing transfer membership.
Use positions in the transfer, even for reordered or dropped columns."
  (when value
    (let ((flags (make-array (length names) :element-type 'bit
                                            :initial-element (if (eq value :all) 1 0))))
      (unless (eq value :all)
        (loop for number in (copy-column-attnums value table names)
              for name in value
              for index = (if table (position name names :test #'string=) (1- number))
              do (unless index (ereport "42P10" "column ~s not referenced by COPY" name))
                 (setf (sbit flags index) 1)))
      flags)))

(defun copy-option-byte (text option)
  (unless (and (= (length text) 1) (< (char-code (char text 0)) 128))
    (ereport "0A000" "COPY ~a must be a single one-byte character" option))
  (char-code (char text 0)))

(defun check-copy-mode (options kind from-p)
  "Keep unsupported conversions and load policies out of the ordinary path."
  (when (getf options :option-error)
    (destructuring-bind (state message) (getf options :option-error)
      (ereport state "~a" message)))
  (let ((encoding (getf options :encoding))
        (on-error (getf options :on_error))
        (verbosity (getf options :log_verbosity))
        (header (getf options :header 0)))
    (when encoding
      (case (sql-encoding-id encoding)
        (-1 (ereport "22023" "invalid encoding name ~s" encoding))
        (6 nil)
        (otherwise (ereport "0A000" "COPY only supports UTF8 encoding"))))
    (when (and (not from-p) (or (eq header :match) (> header 1)))
      (ereport "0A000" "COPY TO supports at most one header line"))
    (when (and (member kind '(:binary :json))
               (or (getf options :delimiter) (getf options :null) (getf options :default)))
      (ereport "42601" "cannot specify text field options in ~a mode" kind))
    (when (and (member kind '(:binary :json)) (not (eql header 0)))
      (ereport "0A000" "cannot specify HEADER in ~a mode" kind))
    (unless (eq kind :csv)
      (dolist (key '(:quote :escape :force_quote :force_null :force_not_null))
        (when (getf options key) (ereport "0A000" "COPY ~a requires CSV mode" key))))
    (when (and from-p (getf options :force_quote))
      (ereport "0A000" "COPY FORCE_QUOTE cannot be used with COPY FROM"))
    (when (and (not from-p) (getf options :default))
      (ereport "0A000" "COPY DEFAULT cannot be used with COPY TO"))
    (when (and (not from-p)
               (or (getf options :force_null) (getf options :force_not_null)
                   on-error (getf options :freeze)))
      (ereport "22023" "input option cannot be used with COPY TO"))
    (when (and (eq kind :json) from-p)
      (ereport "22023" "FORMAT JSON is not supported for COPY FROM"))
    (when (and (getf options :force_array) (not (eq kind :json)))
      (ereport "22023" "COPY FORCE_ARRAY can only be used with JSON mode"))
    (when (and verbosity (not (member verbosity '("silent" "default" "verbose") :test #'string-equal)))
      (ereport "22023" "COPY LOG_VERBOSITY ~s not recognized" verbosity))
    (when (and on-error (not (member on-error '("stop" "ignore" "set_null") :test #'string-equal)))
      (ereport "22023" "COPY ON_ERROR ~s not recognized" on-error))
    (when (and (getf options :reject_limit)
               (or (not (plusp (sql-cast-integer-input (getf options :reject_limit) :int8)))
                   (not (string-equal on-error "ignore"))))
      (ereport "22023" "COPY requires a positive REJECT_LIMIT with ON_ERROR IGNORE"))
    (when (and on-error (not (string-equal on-error "stop")))
      (ereport "0A000" "COPY only supports ON_ERROR STOP"))
    (when (getf options :freeze) (ereport "0A000" "COPY FREEZE is not supported"))))

(defun check-copy-markers (csv-p delimiter quote null default)
  "Validate raw field markers before unescaping, as in ProcessCopyOptions."
  (when (or (member delimiter '(10 13))
            (and (not csv-p) (find (code-char delimiter) "\\.abcdefghijklmnopqrstuvwxyz0123456789")))
    (ereport "22023" "invalid COPY delimiter"))
  (when (and csv-p (= quote delimiter))
    (ereport "22023" "COPY delimiter and quote must be different"))
  (flet ((invalid-p (marker)
           (when (or (find 10 marker) (find 13 marker))
             (ereport "22023" "COPY marker cannot contain newline or carriage return"))
           (or (find delimiter marker) (and csv-p (find quote marker)))))
    (when (invalid-p null) (ereport "22023" "invalid COPY NULL marker"))
    (when (and default (or (invalid-p default) (equalp default null)))
      (ereport "0A000" "invalid COPY DEFAULT marker"))))

(defun prepare-copy-format (options names &key from-p table)
  "Return NIL for the ordinary text codec, including explicit FORMAT TEXT.
Resolve FORCE lists once against the admitted table or query output names."
  (unless options (return-from prepare-copy-format nil))
  (let ((kind (getf options :format :text)))
    (check-copy-mode options kind from-p)
    (when (member kind '(:binary :json))
      (return-from prepare-copy-format
        (make-copy-format :kind kind :force-array-p (getf options :force_array))))
    (let* ((csv-p (eq kind :csv))
           (header (getf options :header 0))
           (sep (getf options :delimiter))
           (delimiter (if sep (copy-option-byte sep "delimiter") (if csv-p 44 9)))
           (quote (if (getf options :quote) (copy-option-byte (getf options :quote) "quote") 34))
           (escape (if (getf options :escape) (copy-option-byte (getf options :escape) "escape") quote))
           (null-text (getf options :null (if csv-p "" "\\N")))
           (null (string->bytes null-text))
           (default (when (getf options :default) (string->bytes (getf options :default)))))
      (check-copy-markers csv-p delimiter quote null default)
      (unless (and (eq kind :text) (= delimiter 9) (equal null-text "\\N")
                   (not default) (eql header 0))
        (make-copy-format
         :kind kind :delimiter delimiter :quote quote :escape escape
         :null null :null-text null-text :default default
         :defaults (when default
                     (map 'simple-vector
                          (lambda (name)
                            (let ((column (resolve-column-or-error table name)))
                              (or (pg-column-default-expression column)
                                  (pg-column-default-sequence-name column))))
                          names))
         :names names :header header
         :force-quote (copy-column-flags (getf options :force_quote) names table)
         :force-not-null (copy-column-flags (getf options :force_not_null) names table)
         :force-null (copy-column-flags (getf options :force_null) names table))))))

(declaim (inline copy-flag-p))
(defun copy-flag-p (flags index)
  (and flags (plusp (sbit flags index))))
