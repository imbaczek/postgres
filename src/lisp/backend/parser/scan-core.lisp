;;;; scan.lisp -- hand-written SQL lexer for the MVP subset.

(in-package #:pg)

(defstruct full-token quoted-p kind value pos)

(declaim (inline make-token token-pos token-kind token-value token-quoted-p))

(defconstant +token-position-bits+ 30)

(declaim (inline sql-punctuation))

(defun sql-punctuation (character)
  (case character
    (#\( "(") (#\) ")") (#\[ "[") (#\] "]")
    (#\, ",") (#\; ";") (#\. ".")))

(defun make-token (&key kind value pos quoted-p)
  "Keep common SQL tokens in a fixnum instead of allocating one object
per delimiter and small integer in VALUES lists. Low bits retain the
character offset, which also distinguishes repeated tokens during
statement normalization. Negative payloads encode punctuation. Fall
back to full tokens for larger inputs and platforms with short fixnums."
  (when (and (>= most-positive-fixnum (1- (ash 1 61)))
             (<= 0 pos (1- (ash 1 +token-position-bits+))) (not quoted-p))
    (case kind
      (:integer
       (when (typep value '(unsigned-byte 31))
         (return-from make-token (logior pos (ash value +token-position-bits+)))))
      (:punct
       (when (and (= (length value) 1) (sql-punctuation (char value 0)))
         (let ((payload (lognot (char-code (char value 0)))))
           (return-from make-token (logior pos (ash payload +token-position-bits+))))))))
  (make-full-token :kind kind :value value :pos pos :quoted-p quoted-p))

(defun token-pos (token)
  (if (typep token 'fixnum) (ldb (byte +token-position-bits+ 0) token) (full-token-pos token)))

(defun token-kind (token)
  (if (typep token 'fixnum)
      (if (minusp token) :punct :integer)
      (full-token-kind token)))

(defun token-value (token)
  (if (typep token 'fixnum)
      (let ((payload (ash token (- +token-position-bits+))))
        (if (minusp payload)
            (sql-punctuation (code-char (lognot payload)))
            payload))
      (full-token-value token)))

(defun token-quoted-p (token)
  (and (not (typep token 'fixnum)) (full-token-quoted-p token)))

(defun scan-error (message pos)
  (ereport "42601" message :position (1+ pos)))

(defun scan-quoted-text (sql start delimiter)
  "Return quoted contents and the next position, accepting doubled delimiters."
  (let* ((input (1+ start))
         (quote-end (position delimiter sql :start input)))
    (when (and quote-end
               (or (= (1+ quote-end) (length sql))
                   (char/= delimiter (char sql (1+ quote-end)))))
      (return-from scan-quoted-text (values (subseq sql input quote-end) (1+ quote-end)))))
  (let ((position (1+ start)) (count 0) (end nil))
    ;; Count first so a large literal never needs a growable buffer and copy.
    (loop
      (when (>= position (length sql))
        (scan-error (if (char= delimiter #\') "unterminated quoted string"
                        "unterminated quoted identifier") start))
      (let ((character (char sql position)))
        (incf position)
        (cond ((char/= character delimiter) (incf count))
              ((and (< position (length sql)) (char= (char sql position) delimiter))
               (incf count) (incf position))
              (t (setf end position) (return)))))
    (let ((result (make-string count)) (input (1+ start)))
      (loop for output below count
            for character = (char sql input)
            do (setf (char result output) character)
               (incf input)
               (when (char= character delimiter) (incf input)))
      (values result end))))

(defun sql-number-digit-p (character radix)
  (and character (< (char-code character) 128) (digit-char-p character radix)))

(defun scan-escape-string (sql start)
  "Decode an E-prefixed string, interpreting octal and hex escapes as UTF-8 bytes."
  (let ((i (+ start 2))
        (bytes (make-array 32 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (labels ((peek (&optional (offset 0))
               (when (< (+ i offset) (length sql)) (char sql (+ i offset))))
             (emit-byte (byte)
               (vector-push-extend (logand byte #xff) bytes))
             (emit-character (character)
               (if (< (char-code character) 128)
                   (emit-byte (char-code character))
                   (loop for byte across (sb-ext:string-to-octets (string character) :external-format :utf-8)
                         do (emit-byte byte))))
             (digits (radix limit)
               (loop with value = 0
                     repeat limit for digit = (sql-number-digit-p (peek) radix)
                     while digit do (setf value (+ (* value radix) digit)) (incf i)
                     finally (return value)))
             (read-code-point (escape)
               (let* ((width (if (char= escape #\u) 4 8))
                      (begin i)
                      (value (digits 16 width)))
                 (unless (= (- i begin) width)
                   (ereport "22025" "invalid Unicode escape" :position (1+ (- begin 2))))
                 value))
             (emit-unicode (escape)
               (let ((code (read-code-point escape)))
                 (when (<= #xd800 code #xdbff)
                   (unless (and (eql (peek) #\\) (member (peek 1) '(#\u #\U)))
                     (scan-error "invalid Unicode surrogate pair" i))
                   (incf i 2)
                   (let ((low (read-code-point (char sql (1- i)))))
                     (unless (<= #xdc00 low #xdfff)
                       (scan-error "invalid Unicode surrogate pair" i))
                     (setf code (+ #x10000 (ash (- code #xd800) 10) (- low #xdc00)))))
                 (when (<= #xdc00 code #xdfff)
                   (scan-error "invalid Unicode surrogate pair" i))
                 (unless (<= 1 code #x10ffff)
                   (scan-error "invalid Unicode escape value" start))
                 (emit-character (code-char code))))
             (escaped ()
               (let ((character (peek)))
                 (unless character (scan-error "unterminated quoted string" start))
                 (incf i)
                 (cond ((sql-number-digit-p character 8)
                        (decf i)
                        (emit-byte (digits 8 3)))
                       ((and (char= character #\x) (sql-number-digit-p (peek) 16))
                        (emit-byte (digits 16 2)))
                       ((member character '(#\u #\U)) (emit-unicode character))
                       (t (emit-character
                           (case character
                             (#\b #\Backspace) (#\f #\Page) (#\n #\Newline)
                             (#\r #\Return) (#\t #\Tab) (#\v (code-char 11)) (otherwise character))))))))
      (loop for character = (peek)
            do (unless character (scan-error "unterminated quoted string" start))
               (incf i)
               (cond ((char= character #\\) (escaped))
                     ((char/= character #\') (emit-character character))
                     ((eql (peek) #\') (incf i) (emit-character character))
                     (t (return))))
      (when (position 0 bytes)
        (ereport "22021" "invalid byte sequence for encoding UTF8" :position (1+ start)))
      (values
       (handler-case (sb-ext:octets-to-string bytes :external-format :utf-8)
         (sb-int:character-decoding-error ()
           (ereport "22021" "invalid byte sequence for encoding UTF8" :position (1+ start))))
       i))))

(defun scan-sql-number (sql start)
  "Preserve C scan.l numeric spelling; no decimal conversion or Lisp reader is used."
  (let ((i start) (size (length sql)) (numeric-p nil) (separated-p nil))
    (labels ((peek (&optional (offset 0))
               (when (< (+ i offset) size) (char sql (+ i offset))))
             (invalid () (scan-error "invalid numeric literal" start))
             (digits (radix)
               (let ((before i))
                 (loop while (sql-number-digit-p (peek) radix)
                       do (incf i)
                          (when (and (eql (peek) #\_)
                                     (sql-number-digit-p (peek 1) radix))
                            (setf separated-p t)
                            (incf i)))
                 (when (= before i) (invalid))))
             (integer-at (begin radix)
               (if separated-p
                   (parse-integer (remove #\_ (subseq sql begin i)) :radix radix)
                   (parse-integer sql :start begin :end i :radix radix)))
             (junk-p ()
               (let ((character (peek)))
                 (and character
                      (or (> (char-code character) 127) (alphanumericp character)
                          (find character "_$"))))))
      (let ((radix (and (eql (peek) #\0) (peek 1)
                        (case (char-downcase (peek 1)) (#\x 16) (#\o 8) (#\b 2)))))
        (when radix
          (incf i 2)
          (when (eql (peek) #\_) (incf i))
          (let ((begin i))
            (digits radix)
            (when (junk-p) (invalid))
            (return-from scan-sql-number
              (values :integer (integer-at begin radix) i)))))
      (if (eql (peek) #\.)
          (progn (setf numeric-p t) (incf i) (digits 10))
          (progn
            (digits 10)
            (when (and (eql (peek) #\.) (not (eql (peek 1) #\.)))
              (setf numeric-p t)
              (incf i)
              (when (sql-number-digit-p (peek) 10) (digits 10)))))
      (when (and (peek) (find (peek) "eE"))
        (setf numeric-p t)
        (incf i)
        (when (and (peek) (find (peek) "+-")) (incf i))
        (digits 10))
      (when (junk-p) (invalid))
      (values (if numeric-p :numeric :integer)
              (if numeric-p (subseq sql start i)
                  (integer-at start 10))
              i))))

(defun sql-dollar-tag-character-p (character &optional continuation-p)
  "Recognize a dollar tag character; digits are allowed only in continuation.
Like C's scanner, non-ASCII characters are allowed in tags."
  (and character
       (or (char= character #\_)
           (char<= #\a character #\z)
           (char<= #\A character #\Z)
           (> (char-code character) 127)
           (and continuation-p (sql-number-digit-p character 10)))))

(defun scan-dollar-quoted-text (sql start)
  "Return raw quoted text and the position after its matching delimiter.
START must point at a dollar sign. Tags match exactly, including case. A non-opener returns NIL, NIL for the
caller to handle; an unterminated valid opener reports an error at START."
  (let ((tag-end (1+ start)) (size (length sql)))
    (when (and (< tag-end size) (sql-dollar-tag-character-p (char sql tag-end)))
      (incf tag-end)
      (loop while (and (< tag-end size)
                       (sql-dollar-tag-character-p (char sql tag-end) t))
            do (incf tag-end)))
    (unless (and (< tag-end size) (char= (char sql tag-end) #\$))
      (return-from scan-dollar-quoted-text (values nil nil)))
    (let* ((begin (1+ tag-end))
           (delimiter (subseq sql start begin))
           (end (search delimiter sql :start2 begin)))
      (unless end (scan-error "unterminated dollar-quoted string" start))
      (values (subseq sql begin end) (+ end (length delimiter))))))

(defun scan-sql-parameter (sql start)
  "Scan the parameter digits and reject trailing identifier junk.
A dollar after the digits begins the next token."
  (let ((position (1+ start)) (index 0))
    (loop for digit = (and (< position (length sql))
                           (sql-number-digit-p (char sql position) 10))
          while digit
          do (setf index (min 65536 (+ (* index 10) digit)))
             (incf position))
    (when (and (< position (length sql))
               (sql-dollar-tag-character-p (char sql position)))
      (scan-error "trailing junk after parameter" start))
    (values index position)))

(defun scan-prefixed-quoted-token (sql start prefix)
  "Decode an escape string or retain the radix prefix of a bit literal."
  (if (find prefix "eE")
      (multiple-value-bind (value next) (scan-escape-string sql start)
        (values (make-token :kind :string :value value :pos start) next))
      (multiple-value-bind (value next) (scan-quoted-text sql (1+ start) #\')
        (values (make-token :kind :bit-string
                            :value (concatenate 'string (string prefix) value) :pos start)
                next))))

(defstruct token-buffer
  "Stage tokens in a stack block or borrowed frontend vector. Full blocks
spill in reverse order. Copy the used tokens into an owned vector unless
the whole message fits in the borrowed storage."
  (block #() :type simple-vector)
  (used 0 :type fixnum)
  blocks)

(declaim (inline emit-token))

(defun emit-token (token out)
  (let ((block (token-buffer-block out)))
    (when (= (token-buffer-used out) (length block))
      (push (copy-seq block) (token-buffer-blocks out))
      (setf (token-buffer-used out) 0))
    (setf (svref block (token-buffer-used out)) token)
    (incf (token-buffer-used out))))

(defun finish-tokens (out)
  (let* ((block (token-buffer-block out))
         (blocks (token-buffer-blocks out))
         (offset (* (length block) (length blocks)))
         (tokens (make-array (+ offset (token-buffer-used out)))))
    (replace tokens block :start1 offset :end2 (token-buffer-used out))
    (dolist (full blocks tokens)
      (replace tokens full :start1 (decf offset (length block))))))

(defun scan-integer-list-tail (sql i out)
  "Continue a delimited run without dispatching each character through
the general scanner. Preserve separate signs, source offsets and token
identity for normalization. Leave any unproven number at its first
character for SCAN-SQL-NUMBER, which handles radix, separators, numeric
spelling and trailing junk."
  (declare (type simple-string sql) (type fixnum i))
  (let ((n (length sql)))
    (loop while (< i n)
          for c = (char sql i)
          for punctuation = (case c (#\( "(") (#\) ")") (#\, ","))
          do (cond
               (punctuation
                (emit-token (make-token :kind :punct :value punctuation :pos i) out)
                (incf i))
               ((member c '(#\Space #\Tab #\Newline #\Return #\Page)) (incf i))
               (t
                (let* ((sign (case c (#\- "-") (#\+ "+")))
                       (start (if sign (1+ i) i))
                       (end start)
                       (value 0))
                  (declare (type fixnum start end value))
                  (loop while (< end n)
                        for digit = (- (char-code (char sql end)) (char-code #\0))
                        while (<= 0 digit 9)
                        do (when (> value (floor (- most-positive-fixnum 9) 10))
                             (return-from scan-integer-list-tail i))
                           (setf value (+ (* 10 value) digit))
                           (incf end))
                  (unless (and (> end start)
                               (or (= end n) (member (char sql end) '(#\, #\) #\Space #\;))))
                    (return))
                  (when sign (emit-token (make-token :kind :op :value sign :pos i) out))
                  (emit-token (make-token :kind :integer :value value :pos start) out)
                  (setf i end)))))
    i))

(defun tokenize (sql &optional scratch)
  "Return an EOF-terminated vector and its used length. SCRATCH, if supplied,
must be a nonempty cleared vector. Only the simple message parser can
lend one because it never defers normalization or caches token spans."
  (let* ((i 0)
         (n (length sql))
         (block (make-array 128))
         (out (make-token-buffer :block (or scratch block))))
    (declare (type (integer 0 *) i n)
             (dynamic-extent block out))
    (labels ((peek (&optional (k 0))
               (let ((j (+ i k)))
                 (and (< j n) (char sql j))))
             (skip-space ()
               (loop
                 (cond
                   ((and (< i n)
                         (member (char sql i)
                                 '(#\Space #\Tab #\Newline #\Return #\Page)))
                    (incf i))
                   ((and (char= (or (peek) (code-char 0)) #\-)
                         (char= (or (peek 1) (code-char 0)) #\-))
                    (loop while (and (< i n) (not (char= (char sql i) #\Newline)))
                          do (incf i)))
                   ((and (char= (or (peek) (code-char 0)) #\/)
                         (char= (or (peek 1) (code-char 0)) #\*))
                    (incf i 2)
                    (loop until (or (>= i n)
                                    (and (char= (char sql i) #\*)
                                         (< (1+ i) n)
                                         (char= (char sql (1+ i)) #\/)))
                          do (incf i))
                    (when (<= (+ i 2) n) (incf i 2)))
                   (t (return))))))
      (loop
        (skip-space)
        (when (>= i n) (return))
        (let* ((c (char sql i))
               (punctuation (sql-punctuation c)))
          (cond
            ((and (find c "eEbBxX") (eql (peek 1) #\'))
             (multiple-value-bind (token next) (scan-prefixed-quoted-token sql i c)
               (setf i next)
               (emit-token token out)))
            ((and (char= c #\$) (sql-number-digit-p (peek 1) 10))
             (let ((start i))
               (multiple-value-bind (index next) (scan-sql-parameter sql start)
                 (setf i next)
                 (emit-token (make-token :kind :parameter :value index :pos start) out))))
            ((char= c #\$)
             (let ((start i))
               (multiple-value-bind (value next) (scan-dollar-quoted-text sql start)
                 (unless next
                   (scan-error (format nil "syntax error at or near ~s" "$") start))
                 (setf i next)
                 (emit-token (make-token :kind :string :value value :pos start) out))))
            ((or (alpha-char-p c) (char= c #\_))
             (let ((start i))
               (incf i)
               (loop while (and (< i n)
                                (or (alphanumericp (char sql i))
                                    (member (char sql i) '(#\_ #\$))))
                     do (incf i))
               (emit-token (make-token :kind :ident
                                       :value (string-downcase (subseq sql start i))
                                       :pos start)
                           out)))
            ((or (sql-number-digit-p c 10)
                 (and (char= c #\.) (sql-number-digit-p (peek 1) 10)))
             (let ((start i))
               (multiple-value-bind (kind value next) (scan-sql-number sql i)
                 (setf i next)
                 (emit-token (make-token :kind kind :value value :pos start) out))))
            ((member c '(#\' #\"))
             (let ((start i))
               (multiple-value-bind (value next) (scan-quoted-text sql start c)
                 (setf i next)
                 (emit-token (make-token :kind (if (char= c #\') :string :ident)
                                         :quoted-p (char= c #\")
                                         :value value :pos start)
                             out))))
            ((and (char= c #\.) (eql (peek 1) #\.))
             (emit-token (make-token :kind :dot-dot :value ".." :pos i) out)
             (incf i 2))
            (punctuation
             (emit-token (make-token :kind :punct :value punctuation :pos i) out)
             (incf i)
             (when (and (or (char= c #\() (char= c #\,)) (simple-string-p sql))
               (setf i (scan-integer-list-tail sql i out))))
            ((member c '(#\= #\< #\> #\! #\+ #\- #\* #\/ #\% #\: #\| #\^ #\& #\# #\@ #\~ #\? #\`))
             (let ((start i))
               (incf i)
               (cond
                 ((char= c #\:)
                  (when (and (peek) (member (peek) '(#\: #\=))) (incf i)))
                 (t
                  ;; scan.l truncates an operator before either comment opener.
                  (loop while (and (peek) (find (peek) "+-*/%<>=~!@#^&|?`")
                                   (not (or (and (eql (peek) #\-) (eql (peek 1) #\-))
                                            (and (eql (peek) #\/) (eql (peek 1) #\*)))))
                        do (incf i))
                  ;; SQL permits trailing +/- only with a non-SQL operator character.
                  (unless (find-if (lambda (ch) (find ch "~!@#^&|?`%"))
                                   (subseq sql start i))
                    (loop while (and (> (- i start) 1)
                                     (find (char sql (1- i)) "+-"))
                          do (decf i)))))
               (emit-token (make-token :kind :op
                                       :value (subseq sql start i)
                                       :pos start)
                           out)))
            (t
             (scan-error
              (format nil "syntax error at or near \"~a\"" c)
              i)))))
      (emit-token (make-token :kind :eof :value nil :pos n) out)
      (if (and scratch (null (token-buffer-blocks out)))
          (values scratch (token-buffer-used out))
          (let ((tokens (finish-tokens out)))
            (values tokens (length tokens)))))))
