;;;; Text and CSV COPY output. Preserve raw octets received from the heap.

(in-package #:pg)

(defun copy-text-field (text output &optional (delimiter 9))
  "Append a text COPY field to an octet payload.
Escape control bytes, delimiters and backslashes, preserving all other bytes unchanged."
  (if (null text)
      (payload-push output (string->bytes "\\N"))
      (loop for code across (if (stringp text) (string->bytes text) text)
            for escaped = (case code
                            (8 98) (9 116) (10 110) (11 118) (12 102) (13 114) (92 92))
            do (when (zerop code) (ereport "22021" "COPY text cannot contain a zero byte"))
               (when (or escaped (= code delimiter)) (payload-push-byte output 92))
               (payload-push-byte output (or escaped code)))))

(defun try-store-copy-field (value type output &optional json-p)
  "Use the DataRow encoders when the current COPY buffer has space.
Before publishing text, check whether the format needs escaping. JSON
quotes are the caller's responsibility."
  (let* ((buffer (sb-ext:array-storage-vector output))
         (start (fill-pointer output))
         (limit (length buffer)))
    (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
             (type fixnum start limit)
             (optimize (speed 3)))
    (cond
      ((and (member type '(:int2 :int4 :int8)) (typep value '(signed-byte 64)))
       (let ((end (+ start (wire-integer-size value))))
         (when (<= end limit)
           (store-wire-integer value buffer end)
           (setf (fill-pointer output) end))))
      ((member type '(:text :varchar))
       (let ((end (cond ((stringp value)
                         (try-copy-utf8-string-to-octets value buffer start limit))
                        ((and (typep value '(simple-array (unsigned-byte 8) (*)))
                              (<= (+ start (length value)) limit))
                         (replace buffer value :start1 start)
                         (+ start (length value))))))
         (when (and end
                    (if json-p
                        (loop for index fixnum from start below end
                              for code = (aref buffer index)
                              never (or (< code 32) (= code 34) (= code 92)))
                        (loop for index fixnum from start below end
                              for code = (aref buffer index)
                              never (or (zerop code) (<= 8 code 13) (= code 92)))))
           (setf (fill-pointer output) end)))))))

(defun copy-csv-field (bytes output format force)
  "Quote a non-NULL field when its raw appearance would change its meaning.
Escape the escape byte only inside quotes, as in CopyAttributeOutCSV."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type (vector (unsigned-byte 8)) output)
           (type copy-format format)
           (optimize (speed 3)))
  (let* ((quote (copy-format-quote format))
         (escape (copy-format-escape format))
         (delimiter (copy-format-delimiter format))
         (null (copy-format-null format))
         (size (length bytes))
         (start (fill-pointer output))
         (quoted (or force
                     (and (= size (length null)) (equalp bytes null))
                     (and (= size 2) (= (aref bytes 0) 92) (= (aref bytes 1) 46)
                          (null (rest (copy-format-names format))))
                     (loop for code across bytes
                             thereis (or (= code delimiter) (= code quote) (= code 10) (= code 13)))))
         (out (ensure-payload-capacity output (+ start (if quoted (+ 2 (* 2 size)) size)))))
    (declare (type (simple-array (unsigned-byte 8) (*)) out))
    (when (position 0 bytes) (ereport "22021" "COPY text cannot contain a zero byte"))
    (if quoted
        (let ((pos (1+ start)))
          (declare (type fixnum pos))
          (setf (aref out start) quote)
          (loop for code across bytes
                do (when (or (= code quote) (= code escape))
                     (setf (aref out pos) escape)
                     (incf pos))
                   (setf (aref out pos) code)
                   (incf pos))
          (setf (aref out pos) quote (fill-pointer output) (1+ pos)))
        (progn
          (replace out bytes :start1 start)
          (setf (fill-pointer output) (+ start size))))))

(defun copy-output-octets (value type)
  "A projected text field may already be encoded by the scan."
  (if (and (member type '(:text :varchar)) (typep value '(simple-array (unsigned-byte 8) (*))))
      value
      (string->bytes (value->text value type))))

(defun copy-bare-integers-p (format)
  "Rule out separators, quotes and CSV NULL markers that can match a
signed decimal integer before using the allocation-free DataRow encoder."
  (flet ((part-p (code) (or (= code 45) (<= 48 code 57))))
    (and (not (part-p (copy-format-delimiter format)))
         (or (not (eq (copy-format-kind format) :csv))
             (and (not (part-p (copy-format-quote format)))
                  (let ((marker (copy-format-null format)))
                    (or (zerop (length marker)) (not (part-p (aref marker 0))))))))))

(defun copy-delimited-row (values targets output format &optional header-p (bare-p (copy-bare-integers-p format)))
  "Serialize a custom COPY row. The header uses field escaping but ignores FORCE_QUOTE."
  (setf (fill-pointer output) 0)
  (let ((delimiter (copy-format-delimiter format))
        (csv-p (eq (copy-format-kind format) :csv))
        (force (unless header-p (copy-format-force-quote format))))
    (loop for value across values for target in targets for i from 0
          for type = (if header-p :text (getf target :type))
          for quote-p = (copy-flag-p force i)
          do (when (plusp i) (payload-push-byte output delimiter))
             (cond ((eq value +null+) (payload-push output (copy-format-null format)))
                   ((and bare-p (not quote-p) (member type '(:int2 :int4 :int8))
                         (try-store-copy-field value type output)))
                   (csv-p (copy-csv-field (copy-output-octets value type) output format quote-p))
                   (t (copy-text-field (copy-output-octets value type) output delimiter)))))
  (payload-push-byte output 10)
  output)

(defun copy-text-row (values targets output)
  "Reuse the statement's octet buffer for one complete text COPY row."
  (setf (fill-pointer output) 0)
  (loop for value across values for target in targets for index from 0
        do (when (plusp index) (payload-push-byte output 9))
           (let ((type (getf target :type)))
             (unless (try-store-copy-field value type output)
               (copy-text-field (if (and (member type '(:text :varchar))
                                         (typep value '(vector (unsigned-byte 8))))
                                    value (value->text value type)) output))))
  (payload-push-byte output 10)
  output)

(defun prepare-copy-json-fields (targets)
  "Escape names once. Keep duplicate labels in projection order."
  (loop for target in targets for first = t then nil
        collect (cons (getf target :type)
                      (string->bytes
                       (with-output-to-string (out)
                         (write-char (if first #\{ #\,) out)
                         (sql-json-write-string (getf target :name) out)
                         (write-char #\: out))))))

(defun copy-json-row (values fields output array-p first)
  "Emit the record directly, delegating escaped and nontrivial values to
the SQL JSON renderer. FORCE_ARRAY separators belong in the row frame."
  (setf (fill-pointer output) 0)
  (when array-p (payload-push-byte output (if first 32 44)))
  (unless fields (payload-push-byte output 123))
  (loop for value across values for (type . prefix) in fields
        do (payload-push output prefix)
           (cond ((eq value +null+) (payload-push output #(110 117 108 108)))
                 ((and (member type '(:int2 :int4 :int8))
                       (try-store-copy-field value type output)))
                 ((member type '(:text :varchar))
                  (ensure-payload-capacity output (+ (length output) (length value) 2))
                  (payload-push-byte output 34)
                  (if (try-store-copy-field value type output t)
                      (payload-push-byte output 34)
                      (progn
                        (decf (fill-pointer output))
                        (payload-push-string output (sql-to-json value type 1)))))
                 (t (payload-push-string output (sql-to-json value type 1)))))
  (payload-push-byte output 125)
  (payload-push-byte output 10))
