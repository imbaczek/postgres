;;;; Text and CSV COPY input. Keep frame assembly separate from field conversion.

(in-package #:pg)

(defun fill-copy-defaults (row columns attnums)
  "Evaluate omitted columns only after all supplied fields converted."
  (unless (= (length columns) (length attnums))
    (loop for column across columns for attnum from 1
          unless (or (member attnum attnums) (pg-column-dropped-p column))
            do (setf (aref row (1- attnum)) (coerce-dml-column-default column))))
  row)

(defun check-copy-raw-input (bytes start end)
  "C verifies raw input before unescaping or raising structural errors.
Ordinary fields already pass through the UTF-8 decoder."
  (when (or (position 0 bytes :start start :end end) (not (%utf8-span-valid-p bytes start end)))
    (ereport "22021" "invalid UTF-8 or zero byte in COPY data")))

(defun copy-field-string (bytes start end)
  "Decode an owned string directly from a COPY frame or an escape buffer."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end))
  (when (position 0 bytes :start start :end end)
    (ereport "22021" "null byte in COPY field"))
  (handler-case (bytes->string bytes :start start :end end :compact-ascii-p t)
    (sb-int:character-decoding-error ()
      (ereport "22021" "invalid UTF-8 in COPY field"))))

(defun copy-field-marker (bytes start end format index)
  "NULL and DEFAULT compare the original field, before any unescaping.
Check for an absent column default before attempting any type conversions."
  (flet ((match (marker)
           (and (= (- end start) (length marker))
                (not (mismatch bytes marker :start1 start :end1 end)))))
    (cond ((match (copy-format-null format)) +null+)
          ((and (copy-format-default format)
                (< index (length (copy-format-defaults format)))
                (match (copy-format-default format)))
           (unless (svref (copy-format-defaults format) index)
             (ereport "22P04" "unexpected default marker in COPY data"))
           :default))))

(defun decode-copy-text-field (bytes start end escapes-p &optional format)
  "Only fields containing a backslash require an unescape buffer."
  (unless escapes-p (return-from decode-copy-text-field (copy-field-string bytes start end)))
  (when (and (not format) (= (- end start) 2) (= (aref bytes start) 92) (= (aref bytes (1+ start)) 78))
    (return-from decode-copy-text-field +null+))
  ;; An octal or hex escape must not complete a broken UTF-8 sequence.
  (check-copy-raw-input bytes start end)
  (let ((output (make-array (- end start) :element-type '(unsigned-byte 8) :fill-pointer 0)))
    (labels ((digit (byte radix)
               (digit-char-p (code-char byte) radix))
             (numeric-escape (offset radix limit)
               (loop with number = 0
                     repeat limit
                     for value = (and (< offset end) (digit (aref bytes offset) radix))
                     while value
                     do (setf number (+ (* number radix) value))
                        (incf offset)
                     finally (return (values (logand number 255) offset)))))
      (loop with offset = start
            for byte = (and (< offset end) (aref bytes offset))
            while byte
            do (incf offset)
               (when (and (= byte 92) (< offset end))
                 (setf byte (aref bytes offset))
                 (cond ((digit byte 8)
                        (multiple-value-setq (byte offset) (numeric-escape offset 8 3)))
                       ((and (= byte 120) (< (1+ offset) end)
                             (digit (aref bytes (1+ offset)) 16))
                        (multiple-value-setq (byte offset) (numeric-escape (1+ offset) 16 2)))
                       (t
                        (incf offset)
                        (setf byte (case byte
                                     (98 8) (102 12) (110 10) (114 13) (116 9) (118 11)
                                     (otherwise byte))))))
               (vector-push byte output)))
    (copy-field-string (sb-ext:array-storage-vector output) 0 (length output))))

(defun decode-copy-text-row (bytes start end column-count &optional format)
  "Split unescaped delimiters before decoding so escaped delimiters stay in their field."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes) (type fixnum start end))
  (when (and (zerop column-count) (= start end))
    (return-from decode-copy-text-row nil))
  (let ((escaped-p nil) (escapes-p nil) (fields nil) (i 0)
                        (separator (if format (copy-format-delimiter format) 9)))
    (flet ((emit (limit)
             (push (or (when format (copy-field-marker bytes start limit format i))
                       (decode-copy-text-field bytes start limit escapes-p format))
                   fields)
             (incf i)
             (setf start (1+ limit) escapes-p nil)))
      (if (and (>= (- end start) 64) (not (position 92 bytes :start start :end end)))
          (loop for sep = (position separator bytes :start start :end end)
                while sep do (emit sep))
          (loop for offset from start below end
                for byte = (aref bytes offset)
                do (cond (escaped-p (setf escaped-p nil))
                         ((= byte 92) (setf escaped-p t escapes-p t))
                         ((= byte separator) (emit offset)))))
      ;; CopyReadAttributesText stops *before* a lone final backslash,
      ;; including when it compares the raw field with NULL and DEFAULT.
      (emit (if escaped-p (1- end) end)))
    (when (> i column-count)
      (ereport "22P04" "COPY expected ~d fields, got ~d" column-count i))
    (nreverse fields)))

(defun copy-csv-quoted-field (bytes start end format buffer)
  "Decode a field containing at least one quote into reusable BUFFER.
CopyReadAttributesCSV permits quoted and unquoted runs in the same field.
Return the index of the unquoted delimiter or END."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end)
           (type (vector (unsigned-byte 8)) buffer)
           (optimize (speed 3)))
  (let ((quote (copy-format-quote format))
        (escape (copy-format-escape format))
        (separator (copy-format-delimiter format))
        (out (ensure-payload-capacity buffer (- end start)))
        (in-quote-p nil)
        (i start)
        (used 0))
    (declare (type fixnum i used) (type (simple-array (unsigned-byte 8) (*)) out))
    (loop while (< i end)
          for byte = (aref bytes i)
          do (cond ((and (not in-quote-p) (= byte separator)) (return))
                   ((and in-quote-p (= byte escape) (< (1+ i) end)
                         (let ((next (aref bytes (1+ i)))) (or (= next escape) (= next quote))))
                    (setf (aref out used) (aref bytes (incf i)))
                    (incf used))
                   ((= byte quote)
                    ;; Removing an ASCII quote can repair bad UTF-8 only
                    ;; when a continuation byte immediately follows it.
                    ;; Escaped quotes retain an ASCII byte in the output.
                    (when (and (< (1+ i) end) (<= #x80 (aref bytes (1+ i)) #xbf))
                      (ereport "22021" "invalid UTF-8 in COPY field"))
                    (setf in-quote-p (not in-quote-p)))
                   (t
                    (setf (aref out used) byte)
                    (incf used)))
             (incf i))
    (when in-quote-p
      (check-copy-raw-input bytes start end)
      (ereport "22P04" "unterminated CSV quoted field"))
    (values (copy-field-string out 0 used) i)))

(defun decode-copy-csv-row (bytes start end column-count format &optional header-p scratch)
  "Preserve the distinction between unquoted NULL and quoted marker text.
FORCE options operate only on data fields and follow COPY column order."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes) (type fixnum start end))
  (when (and (zerop column-count) (= start end))
    (return-from decode-copy-csv-row nil))
  (let ((quote (copy-format-quote format)) (separator (copy-format-delimiter format))
                                           (force-null (unless header-p (copy-format-force-null format)))
                                           (force-not-null (unless header-p (copy-format-force-not-null format)))
                                           (buffer scratch) (fields nil))
    (loop for i from 0
          for limit = (or (position separator bytes :start start :end end) end)
          for quoted = (position quote bytes :start start :end limit)
          for value = nil
          do (when (>= i column-count)
               (check-copy-raw-input bytes start end)
               (ereport "22P04" "extra data after last expected column"))
             (if quoted
                 (progn
                   (unless buffer (setf buffer (make-payload)))
                   (multiple-value-setq (value limit) (copy-csv-quoted-field bytes start end format buffer))
                   (when (and (copy-flag-p force-null i) (equal value (copy-format-null-text format)))
                     (setf value +null+)))
                 (let ((marker (copy-field-marker bytes start limit format i)))
                   (setf value
                         (cond ((and (eq marker +null+) (copy-flag-p force-not-null i))
                                (copy-format-null-text format))
                               (marker marker)
                               (t (copy-field-string bytes start limit))))))
             (push value fields)
             (when (= limit end) (return (nreverse fields)))
             (setf start (1+ limit)))))

(defun decode-copy-row (bytes start end width format &optional header-p scratch)
  (if (and format (eq (copy-format-kind format) :csv))
      (decode-copy-csv-row bytes start end width format header-p scratch)
      (decode-copy-text-row bytes start end width format)))

(defun map-copy-in-text-rows (stream function &optional format)
  "Pass the byte span of each complete text or CSV row to FUNCTION. The span
excludes the terminator and is valid only during the call. Buffer only a
partial row across frames, including a CR until the next byte disambiguates CRLF."
  (let* ((csv-p (and format (eq (copy-format-kind format) :csv)))
         (special (if csv-p (copy-format-quote format) 92))
         (escape (when (and csv-p (/= special (copy-format-escape format))) (copy-format-escape format)))
         (in-quote-p nil)
         (line (make-payload))
         (escaped-p nil)
         (pending-cr-p nil)
         (line-ending nil)
         (marker-in-line-p nil)
         (end-marker-p nil))
    (labels ((buffer-span (bytes start end)
               (when (> (+ (length line) (- end start)) +max-query-message-size+)
                 (ereport "54000" "COPY row exceeds the size limit"))
               (when (< start end) (payload-push-span line bytes start end)))
             (consume-line (bytes start end terminator)
               (when marker-in-line-p
                 ;; CopyReadLineText accepts only an unescaped marker alone
                 ;; on a terminated line. In CR mode a following LF already
                 ;; lies beyond that terminator and is discarded with the rest.
                 (unless (and terminator (= (+ (length line) (- end start)) 2))
                   (ereport "22P04" "end-of-copy marker is not alone on its line"))
                 (when (and line-ending (not (eq terminator line-ending)))
                   (ereport "22P04" "end-of-copy marker does not match previous newline style"))
                 (setf end-marker-p t (fill-pointer line) 0)
                 (return-from consume-line))
               (when terminator
                 (when (and line-ending (not (eq terminator line-ending)))
                   (ereport "22P04" "inconsistent line endings in COPY data"))
                 (setf line-ending terminator))
               (when (plusp (length line))
                 (buffer-span bytes start end)
                 (setf bytes (sb-ext:array-storage-vector line) start 0 end (length line)
                       (fill-pointer line) 0))
               (funcall function bytes start end))
             (consume-frame (bytes)
               (declare (type (simple-array (unsigned-byte 8) (*)) bytes))
               ;; Use vector searches inside a frame. CopyReadLineText's
               ;; scalar path decides errors as soon as the offending byte
               ;; arrives. Do not fetch a later message to fill a SIMD word.
               ;; After an escape, marker or pending CR, inspect the next byte.
               (let ((start 0) (end (length bytes)))
                 (flet ((next (byte pos) (or (position byte bytes :start pos) end)))
                   (loop with lf = (next 10 0)
                         with cr = (next 13 0)
                         with mark = (next special 0)
                         with esc = (if escape (next escape 0) end)
                         for from = 0 then (1+ i)
                         for i = (if (or pending-cr-p escaped-p marker-in-line-p) from (min lf cr mark esc))
                         for byte = (when (< i end) (aref bytes i))
                         until (or end-marker-p (= i end))
                         do (when (= i lf) (setf lf (next 10 (1+ i))))
                            (when (= i cr) (setf cr (next 13 (1+ i))))
                            (when (= i mark) (setf mark (next special (1+ i))))
                            (when (= i esc) (setf esc (next escape (1+ i))))
                            (when pending-cr-p
                              (setf pending-cr-p nil)
                              (let ((lf-p (= byte 10)))
                                (consume-line bytes start start (if lf-p :crlf :cr))
                                (when end-marker-p (return))
                                (when lf-p (setf start (1+ i)))))
                            (when (>= i start)
                              ;; Doubled CSV quotes toggle twice. A distinct ESCAPE
                              ;; only suppresses an adjacent quote inside a field.
                              (when csv-p
                                (when (and (= byte special) (not escaped-p))
                                  (setf in-quote-p (not in-quote-p)))
                                (setf escaped-p (and in-quote-p (eql byte escape) (not escaped-p))))
                              (cond (in-quote-p)
                                    ((and (not csv-p) escaped-p)
                                     (setf escaped-p nil)
                                     (when (= byte 46) (setf marker-in-line-p t)))
                                    ((and marker-in-line-p (/= byte 13) (/= byte 10))
                                     (ereport "22P04" "end-of-copy marker is not alone on its line"))
                                    ((and (not csv-p) (= byte 92)) (setf escaped-p t))
                                    ((= byte 13)
                                     ;; In CR mode coerce this row before any
                                     ;; following LF. In LF mode the CR alone
                                     ;; is already a format error.
                                     (if (member line-ending '(:cr :lf))
                                         (consume-line bytes start i :cr)
                                         (progn (buffer-span bytes start i)
                                                (setf pending-cr-p t)))
                                     (setf start (1+ i)))
                                    ((= byte 10)
                                     (consume-line bytes start i :lf)
                                     (setf start (1+ i)))))))
                 (unless end-marker-p (buffer-span bytes start (length bytes))))))
      ;; Read through CopyDone, even after a text end marker. CopyFail
      ;; and EOF must abort without releasing a pending last row.
      (loop for frame = (read-copy-in-frame stream) while frame do (consume-frame frame))
      (when (or pending-cr-p (plusp (length line)))
        (consume-line (sb-ext:array-storage-vector line) 0 0 (when pending-cr-p :cr))))))

(defun map-copy-data-rows (stream format function)
  "Skip complete logical rows. MATCH checks names in transfer order even at EOF."
  (let ((skip (if format (copy-format-header format) 0)))
    (if (eql skip 0)
        (map-copy-in-text-rows stream function format)
        (flet ((read-row (bytes start end)
                 (cond ((eq skip :match)
                        (let* ((names (copy-format-names format))
                               (fields (decode-copy-row bytes start end (length names) format t)))
                          (unless (equal names fields)
                            (ereport "22P04" "column name mismatch in header line")))
                        (setf skip 0))
                       ((plusp skip)
                        (check-copy-raw-input bytes start end)
                        (decf skip))
                       (t (funcall function bytes start end)))))
          (map-copy-in-text-rows stream #'read-row format)
          ;; At EOF C still matches an empty header against zero columns.
          (when (and (eq skip :match) (copy-format-names format))
            (ereport "22P04" "empty input for HEADER MATCH"))))))
