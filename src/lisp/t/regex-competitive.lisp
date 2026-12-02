;;;; Run via regex-competitive.sh.
(require :asdf)
(let ((*standard-output* *error-output*)
      (*trace-output* *error-output*))
  (asdf:load-asd
   (if (uiop:getenv "PG_ARE_ASD")
       (pathname (uiop:getenv "PG_ARE_ASD"))
       (merge-pathnames "../pg-are/pg-are.asd" *load-truename*)))
  (asdf:load-system "pg-are"))
(load (merge-pathnames "regex-benchmark-cases.lisp" *load-truename*))

(defmacro define-regex-adapter (name)
  (labels ((entry (suffix) (intern (format nil "~A-~A" name suffix)))
           (foreign (suffix) (string-downcase (format nil "bench_~A_~A" name suffix))))
    `(progn
       (sb-alien:define-alien-routine (,(foreign "compile") ,(entry "COMPILE"))
         sb-alien:system-area-pointer
         (pattern sb-alien:system-area-pointer) (length sb-alien:size-t)
         (unicode sb-alien:int) (capture sb-alien:int))
       (sb-alien:define-alien-routine (,(foreign "free") ,(entry "FREE")) sb-alien:void
         (compiled sb-alien:system-area-pointer))
       (sb-alien:define-alien-routine (,(foreign "exec") ,(entry "EXEC")) sb-alien:int
         (compiled sb-alien:system-area-pointer) (data sb-alien:system-area-pointer)
         (offsets sb-alien:system-area-pointer) (rows sb-alien:size-t)
         (repetitions sb-alien:size-t) (out sb-alien:system-area-pointer) (capture sb-alien:int)))))
(define-regex-adapter pcre)
(define-regex-adapter rust)
(sb-alien:define-alien-routine ("bench_pcre_version" pcre-version) sb-alien:c-string)

(deftype benchmark-word () '(unsigned-byte #.sb-vm:n-word-bits))
(defconstant +no-match+ (1- (ash 1 sb-vm:n-word-bits)))

(defstruct runner
  engine execute release results repetitions samples)

;; Foreign runners own their compiled object until RELEASE.  Lisp owns the
;; concatenated subject, row boundaries and result buffer, pinning them only
;; for each call; the adapters must not retain pointers to those buffers.
;; Results have two machine words per row: SIZE_MAX means no match, zero
;; denotes a boolean hit, and capture hits hold half-open offsets.  The
;; second word is meaningful only for a capture hit.  Foreign offsets are
;; bytes; capture fixtures use ASCII so they also equal Lisp character offsets.
(defun make-foreign-runner (engine pattern texts capture unicode)
  (destructuring-bind (compile execute release)
      (ecase engine
        (:pcre (list #'pcre-compile #'pcre-exec #'pcre-free))
        (:rust (list #'rust-compile #'rust-exec #'rust-free)))
    (let* ((encoded-pattern (if unicode
                                (sb-ext:string-to-octets pattern :external-format :utf-8)
                                (coerce pattern 'simple-base-string)))
           (capture-flag (if capture 1 0))
           (rows (length texts))
           (offsets (make-array (1+ rows) :element-type 'benchmark-word :initial-element 0))
           (results (make-array (* 2 rows) :element-type 'benchmark-word :initial-element 0))
           (parts (if unicode
                      (map 'vector (lambda (s) (sb-ext:string-to-octets s :external-format :utf-8)) texts)
                      texts)))
      (loop for part across parts for row from 0
            do (setf (aref offsets (1+ row)) (+ (aref offsets row) (length part))))
      (let ((data (make-array (aref offsets rows)
                              :element-type (if unicode '(unsigned-byte 8) 'base-char))))
        (loop for part across parts for row from 0
              do (replace data part :start1 (aref offsets row)))
        (let ((compiled
                (sb-sys:with-pinned-objects (encoded-pattern)
                  (funcall compile (sb-sys:vector-sap encoded-pattern) (length encoded-pattern)
                           (if unicode 1 0) capture-flag))))
          (when (zerop (sb-sys:sap-int compiled))
            (error "~A could not compile ~S" engine pattern))
          (make-runner
           :engine engine :results results
           :release (lambda () (funcall release compiled))
           :execute
           (lambda (repetitions)
             (sb-sys:with-pinned-objects (data offsets results)
               (let ((status (funcall execute compiled (sb-sys:vector-sap data)
                                      (sb-sys:vector-sap offsets) rows repetitions
                                      (sb-sys:vector-sap results) capture-flag)))
                 (unless (zerop status) (error "~A returned error ~D" engine status)))))))))))

(defun make-are-runner (pattern texts capture)
  (declare (type simple-vector texts))
  (let* ((compiled (pg-are:compile-pattern pattern :capture capture))
         (scratch (pg-are:make-workspace compiled (reduce #'max texts :key #'length)))
         (results (make-array (* 2 (length texts)) :element-type 'benchmark-word :initial-element 0)))
    (declare (type (simple-array benchmark-word (*)) results))
    (make-runner
     :engine :are :results results
     :execute
     (if capture
         (lambda (repetitions)
           (dotimes (_ repetitions)
             (loop for text across texts for i from 0 by 2
                   do (multiple-value-bind (start end) (pg-are:match-span compiled text :workspace scratch)
                        (setf (aref results i) (or start +no-match+))
                        (when start (setf (aref results (1+ i)) end))))))
         (lambda (repetitions)
           (dotimes (_ repetitions)
             (loop for text across texts for i from 0 by 2
                   do (setf (aref results i)
                            (if (pg-are:match-p compiled text :workspace scratch) 0 +no-match+)))))))))

#+(or linux darwin)
(sb-alien:define-alien-routine ("clock_gettime" clock-gettime) sb-alien:int
  (clock sb-alien:int) (time (* sb-alien:long)))

(defun monotonic-ns ()
  #+(or linux darwin)
  (sb-alien:with-alien ((stamp (array sb-alien:long 2)))
    (unless (zerop (clock-gettime #+linux 1 #+darwin 6 (sb-alien:addr (sb-alien:deref stamp 0))))
      (error "clock_gettime failed"))
    (+ (* 1000000000 (sb-alien:deref stamp 0)) (sb-alien:deref stamp 1)))
  #-(or linux darwin)
  (floor (* 1000000000 (get-internal-real-time)) internal-time-units-per-second))

(defun elapsed (execute repetitions)
  ;; Time the complete execution call, including the FFI crossing and result
  ;; writes. Compilation, input preparation and result validation occur outside.
  (let ((start (monotonic-ns)))
    (funcall execute repetitions)
    (- (monotonic-ns) start)))

(defun calibrate (execute)
  (loop for repetitions = 1 then (* repetitions 2)
        for ns = (elapsed execute repetitions)
        when (> ns 8000000)
          return (max 1 (round (* repetitions 35000000) ns))))

(defvar *random-seed* 218938)

(defun shuffled (runners)
  (let ((order (coerce runners 'vector)))
    (loop for i downfrom (1- (length order)) above 0
          do (setf *random-seed* (mod (+ 12345 (* 1103515245 *random-seed*)) 2147483648))
             (rotatef (aref order i) (aref order (mod *random-seed* (1+ i)))))
    order))

(defvar *max-ratio* (and (uiop:getenv "PG_ARE_MAX_RATIO")
                         (parse-integer (uiop:getenv "PG_ARE_MAX_RATIO"))))
(defvar *slow-cases* nil)

(defun run-case (name pattern texts hits &key capture span unicode (rust t))
  (let ((rows (length texts))
        (runners nil))
    (unwind-protect
         (progn
           (push (make-are-runner pattern texts capture) runners)
           (push (make-foreign-runner :pcre pattern texts capture unicode) runners)
           (if rust
               (push (make-foreign-runner :rust pattern texts capture unicode) runners)
               (format *error-output* "~A skips Rust, which lacks this regex construct.~%" name))
           (dolist (runner runners)
             (funcall (runner-execute runner) 1))
           (let* ((results (runner-results (first runners)))
                  (actual (loop for i below (length results) by 2 count (/= +no-match+ (aref results i)))))
             (unless (and (= actual hits)
                          (or (not span) (equal span (list (aref results 0) (aref results 1))))
                          (every (lambda (runner) (equalp (runner-results runner) results)) runners))
               (error "~A returned inconsistent results (~D hits, expected ~D)" name actual hits)))
           ;; Warm and validate each engine before calibration and sampling.
           ;; The allocation column counts SBCL heap bytes, not foreign heaps.
           (sb-ext:gc :full t)
           (dolist (runner runners)
             (setf (runner-repetitions runner) (calibrate (runner-execute runner))))
           (dotimes (sample 9)
             (loop for runner across (shuffled runners)
                   for repetitions = (runner-repetitions runner)
                   do (let* ((bytes (sb-ext:get-bytes-consed))
                             (ns (elapsed (runner-execute runner) repetitions))
                             (per-row (/ ns repetitions rows 1d0))
                             (lisp-bytes (/ (- (sb-ext:get-bytes-consed) bytes) repetitions rows 1d0)))
                        (push per-row (runner-samples runner))
                        (format t "~(~A~),~A,~D,~D,~,3F,~,3F~%"
                                (runner-engine runner) name (1+ sample) rows per-row lisp-bytes))))
           (let* ((medians (loop for runner in runners
                                 collect (cons (runner-engine runner)
                                               (nth 4 (sort (runner-samples runner) #'<)))))
                  (are (cdr (assoc :are medians)))
                  (best (reduce #'min (remove :are medians :key #'car) :key #'cdr))
                  (ratio (/ are best)))
             (format *error-output* "~A  ~D subjects  pg-are / fastest competitor ~,2Fx~%" name rows ratio)
             (when (and *max-ratio* (> ratio *max-ratio*))
               (push name *slow-cases*))))
      (dolist (runner runners)
        (when (runner-release runner)
          (funcall (runner-release runner)))))))

(defun ascii (string)
  (map 'simple-base-string (lambda (char) (if (< (char-code char) 128) char #\Space)) string))

(defun repeated-text (length source &optional tail)
  (let* ((text (make-array length :element-type (if (typep source 'simple-base-string) 'base-char 'character)))
         (prefix (min length (length source))))
    (replace text source :end2 prefix)
    (loop for start = prefix then end
          while (< start length)
          for end = (min length (* start 2))
          do (replace text text :start1 start :end1 end :end2 (- end start)))
    (when tail (replace text tail :start1 (- length (length tail))))
    (vector text)))

(defun read-rows (path maximum wide)
  (with-open-file (stream path :external-format :utf-8)
    (coerce (loop repeat maximum for line = (read-line stream nil) while line
                  when (plusp (length line)) collect (if wide line (ascii line)))
            'simple-vector)))

(defun generated-rows (generator)
  (let ((rows (make-array 4096)))
    (dotimes (i (length rows) rows)
      (setf (svref rows i) (ascii (funcall generator i))))))

(defun run-holdouts (rebar)
  (let* ((root (merge-pathnames "benchmarks/haystacks/" (uiop:ensure-directory-pathname rebar)))
         (sherlock-path (merge-pathnames "sherlock.txt" root))
         (sherlock (read-rows sherlock-path 8192 nil))
         (subtitles (read-rows (merge-pathnames "opensubtitles/ru-medium.txt" root) 8192 t))
         (prose (ascii (uiop:read-file-string sherlock-path :external-format :utf-8)))
         (logs (generated-rows
                (lambda (index)
                  (format nil "~4,'0D-01-02T03:04:05Z ~A service=orders id=~6,'0D result=~A"
                          (+ 2000 (mod index 27))
                          (aref #("INFO" "WARN" "ERROR" "DEBUG" "NOTICE") (mod index 5))
                          index (if (zerop (mod index 7)) "fail" "ok")))))
         (backrefs (generated-rows
                    (lambda (index)
                      (format nil "~A-~A" (aref #("ant" "crane" "swan" "albatross") (mod index 4))
                              (aref #("ant" "crane" "swan" "albatross") (mod index 3))))))
         (mib (ash 1 20)))
    (run-case "64m-literal-tail" "zzzy0X" (repeated-text (* 64 mib) prose "zzzy0X") 1)
    (run-case "10m-redundant-candidates" "[a-z]{5}[0-9][a-z]{2}[0-9]"
              (repeated-text (* 10 mib) (ascii "abcde0abcdefx1fghij2x")) 0)
    (run-case "1m-transition-heavy" "([a-c][d-f]){8}" (repeated-text mib (ascii "adbfcdeadfbeaefb")) 0)
    (run-case "1m-wide-literal-tail" "примечание"
              (repeated-text mib "собака говорит: кошка слушает! " "примечание") 1 :unicode t)
    (run-case "sherlock-literal" "Holmes" sherlock 331)
    (run-case "sherlock-alternation" "Sherlock|Holmes|Watson|Irene|Adler" sherlock 406)
    (run-case "sherlock-word-suffix" "[A-Za-z]+ing" sherlock 1527)
    (run-case "log-prefix" "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:" logs 4096)
    (run-case "log-capture" "id=([0-9]+) " logs 4096 :capture t)
    (run-case "log-lookahead" "id=[0-9]+(?= result=fail)" logs 586 :rust nil)
    (run-case "record-backref" "^([a-z]+)-\\1$" backrefs 1026 :rust nil)
    (run-case "subtitles-wide" "([А-Яа-я]{4,8})[,.!?]" subtitles 1204 :unicode t)))

(defun run-stock ()
  (loop with length = (* 10 1024 1024)
        for (name pattern filler suffix result) in *cases*
        for contents = (repeated-text length (ascii (string filler)) suffix)
        do (run-case name pattern contents (if result 1 0)
                     :capture (consp result)
                     :span (when (consp result)
                             (mapcar (lambda (offset) (+ length offset)) result)))))

(defun run-compile ()
  (format t "case,ns_per_compile,lisp_bytes_per_compile~%")
  (loop for (name pattern capture) in '(("literal" "Holmes")
                                        ("alternation" "Sherlock|Holmes|Watson|Irene|Adler")
                                        ("word-suffix" "[A-Za-z]+ing")
                                        ("wide-bounded" "([А-Яа-я]{4,8})[,.!?]")
                                        ("lookahead" "id=[0-9]+(?= result=fail)")
                                        ("capture" "id=([0-9]+) " t))
        do (pg-are:compile-pattern pattern :capture capture)
           (let* ((repetitions 1000)
                  (bytes (sb-ext:get-bytes-consed))
                  (ns (elapsed (lambda (count)
                                 (dotimes (_ count) (pg-are:compile-pattern pattern :capture capture)))
                               repetitions)))
             (format t "~A,~,3F,~,3F~%" name (/ ns repetitions 1d0)
                     (/ (- (sb-ext:get-bytes-consed) bytes) repetitions 1d0)))))

(destructuring-bind (suite &optional pcre rust corpus) (cdr sb-ext:*posix-argv*)
  (if (string= suite "compile")
      (run-compile)
      (progn
        (when (and *max-ratio* (not (plusp *max-ratio*)))
          (error "PG_ARE_MAX_RATIO must be a positive integer"))
        (sb-alien:load-shared-object pcre)
        (sb-alien:load-shared-object rust)
        (format *error-output* "SBCL ~A~%PCRE2 ~A~%" (lisp-implementation-version) (pcre-version))
        (format t "engine,case,sample,rows,ns_per_subject,lisp_bytes_per_subject~%")
        (when (member suite '("all" "stock") :test #'string=) (run-stock))
        (when (member suite '("all" "holdouts") :test #'string=) (run-holdouts corpus))
        (finish-output)
        (when *slow-cases*
          (format *error-output* "Exceeded ~Dx on ~{~A~^, ~}.~%" *max-ratio* (nreverse *slow-cases*))
          (uiop:quit 1)))))
