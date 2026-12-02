(in-package #:pg-are)

(defconstant +are-scan-pattern-length-limit+ (* 2 +are-pattern-length-limit+))

(defun capture-count-in-tree (tree)
  (if (consp tree)
      (case (first tree)
        (:capture (1+ (capture-count-in-tree (second tree))))
        (:repeat (capture-count-in-tree (second tree)))
        ((:sequence :alternate)
         (loop for child in (rest tree) sum (capture-count-in-tree child)))
        (otherwise 0))
      0))

(defun select-capture-in-tree (tree capture)
  (let ((number 0))
    (labels ((walk (node)
               (if (consp node)
                   (case (first node)
                     (:capture
                      (let ((selected (= (incf number) capture))
                            (body (walk (second node))))
                        (if selected (list :capture body) body)))
                     (:repeat (list* :repeat (walk (second node)) (cddr node)))
                     ((:sequence :alternate) (cons (first node) (mapcar #'walk (rest node))))
                     (otherwise node))
                   node)))
      (walk tree))))

(defun scan-program (tree fold lookarounds source)
  (let ((program (are-build-nfa tree fold t lookarounds t)))
    (or (when (or (are-wide-nfa-p program) (and program (are-nfa-extractable-p program)))
          program)
        (are-build-general-reference tree fold lookarounds (not (null lookarounds)) t t)
        (error 'unsupported-pattern :pattern source))))

(defun scan-capture-plan (tree index fold lookarounds source)
  ;; Fixed trims derive a capture directly from the selected whole match;
  ;; other captures need their own dissection plan.
  (let ((selected (select-capture-in-tree tree index)))
    (multiple-value-bind (prefix suffix) (are-nfa-capture-trim selected)
      (if (and (typep prefix 'fixnum) (typep suffix 'fixnum))
          (cons prefix suffix)
          (scan-program selected fold lookarounds source)))))

(defun scan-subject (text start end)
  ;; The bounded slice is the whole subject for anchors and assertions.
  (check-type text string)
  (unless (<= 0 start end (length text))
    (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
  (if (and (zerop start) (= end (length text)) (simple-string-p text))
      text
      (coerce (subseq text start end) 'simple-string)))

(defun scan-wide-without-dissection-p (program)
  (and (are-wide-nfa-p program)
       (are-wide-nfa-extractable-p program)
       (not (are-wide-nfa-lookarounds program))
       (not (are-wide-nfa-capture-plan program))))

(defun run-scan-wide (program subject span start end)
  (when (<= (are-wide-nfa-minimum-width program) (- end start))
    (let ((size (are-wide-nfa-extract-workspace-size program)))
      (cond ((<= size 1024)
             (let ((frontier (make-array 1024 :element-type 'fixnum)))
               (declare (dynamic-extent frontier))
               (are-wide-nfa-extract-core program subject span nil frontier nil start end)))
            ((<= size 8192)
             (let ((frontier (make-array 8192 :element-type 'fixnum)))
               (declare (dynamic-extent frontier))
               (are-wide-nfa-extract-core program subject span nil frontier nil start end)))
            (t (are-wide-nfa-extract-core program subject span nil nil nil start end))))))

(defun run-scan-program (program subject span)
  ;; Fixed-width programs use their direct atom path. Small wide programs
  ;; without assertion or capture scratch can use a temporary frontier.
  (when (are-fixed-program-p program)
    (return-from run-scan-program
      (are-execute-fixed-atoms subject span nil (are-fixed-program-atoms program)
                               (are-fixed-program-width program) (are-fixed-program-fold program)
                               (are-fixed-program-anchored-start program)
                               (are-fixed-program-anchored-end program) nil nil nil)))
  (if (scan-wide-without-dissection-p program)
      (values (run-scan-wide program subject span 0 (length subject)) t)
      (run-program program subject span nil nil)))

(defun scan-dissection (program)
  (typecase program
    (are-nfa
     (unless (are-nfa-lookarounds program)
       (are-nfa-capture-plan program)))
    (are-wide-nfa
     (unless (are-wide-nfa-lookarounds program)
       (are-wide-nfa-capture-plan program)))))

(defun scan-wide-assertions-p (program)
  (some (lambda (atom)
          (or (<= +are-nfa-bos+ atom +are-nfa-eol+)
              (<= +are-nfa-word-start+ atom +are-nfa-lookaround+)))
        (are-wide-nfa-atoms program)))

(defun scan-dissect (program plan subject begin end origins next-origins)
  (etypecase program
    (are-nfa
     (are-nfa-dissect-capture plan subject begin end nil origins next-origins))
    (are-wide-nfa
     (let ((frontier (make-array (are-wide-nfa-capture-frontier-size program) :element-type 'fixnum))
           (bits (make-array (* 2 (1+ (- end begin))) :element-type 'bit)))
       (are-nfa-dissect-capture plan subject begin end nil nil nil frontier bits)))))

(defun scan-whole-slice-safe-p (whole)
  (typecase whole
    (literal-program t)
    (are-fixed-program t)
    (are-nfa (and (not (find +are-nfa-lookaround+ (are-nfa-atoms whole)))
                  (not (are-nfa-delimited-runs whole))
                  (not (are-nfa-absolute-span-p whole))))
    (are-wide-nfa (and (scan-wide-without-dissection-p whole)
                       (not (find +are-nfa-lookaround+ (are-wide-nfa-atoms whole)))))
    (t nil)))

(defun scan-captures-slice-safe-p (captures)
  ;; Dissection against the original string is safe only when assertions
  ;; cannot observe context outside the selected subject slice.
  (every (lambda (plan)
           (or (consp plan)
               (and (scan-dissection plan)
                    (etypecase plan
                      (are-nfa (zerop (are-nfa-assertions plan)))
                      (are-wide-nfa (not (scan-wide-assertions-p plan)))))))
         captures))

(defun run-scan-whole-slice (whole text start end origins next-origins)
  (declare (type simple-string text) (type fixnum start end))
  (etypecase whole
    (literal-program
     (are-literal-find text (literal-program-pattern whole)
                       (literal-program-first whole) (literal-program-last whole)
                       (literal-program-fold whole) (literal-program-anchored-start whole)
                       (literal-program-anchored-end whole) nil start end))
    (are-fixed-program
     (are-fixed-find text (are-fixed-program-atoms whole) (are-fixed-program-width whole)
                     (are-fixed-program-fold whole) (are-fixed-program-anchored-start whole)
                     (are-fixed-program-anchored-end whole) nil start end))
    (are-nfa
     (are-nfa-find whole text nil origins next-origins start end))
    (are-wide-nfa
     (let ((span (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
       (declare (dynamic-extent span))
       (when (run-scan-wide whole text span start end)
         (values (aref span 0) (aref span 1)))))))

(defun make-scan-function (whole captures source)
  (let ((whole-slice-safe (scan-whole-slice-safe-p whole))
        (captures-slice-safe (scan-captures-slice-safe-p captures))
        (minimum-width (if (are-wide-nfa-p whole) (are-wide-nfa-minimum-width whole) 0))
        (capture-count (length captures)))
    (lambda (text start end)
      (check-type text string)
      (unless (<= 0 start end (length text))
        (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
      (when (>= (- end start) minimum-width)
        (let* ((direct (and whole-slice-safe (simple-string-p text)))
               (subject (unless direct (scan-subject text start end)))
               (origins (make-array +are-nfa-states+ :element-type 'fixnum))
               (next-origins (make-array +are-nfa-states+ :element-type 'fixnum))
               (span (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
          (declare (dynamic-extent origins next-origins span))
          (flet ((extract (program subject)
                   (multiple-value-bind (found handled) (run-scan-program program subject span)
                     (unless handled (error 'unsupported-pattern :pattern source))
                     found)))
            (multiple-value-bind (match-start match-end)
                (if direct
                    (run-scan-whole-slice whole text start end origins next-origins)
                    (when (extract whole subject)
                      (values (+ start (aref span 0)) (+ start (aref span 1)))))
              (when match-start
                ;; Delay a copy until a hit when whole matching was bounded
                ;; directly but capture extraction needs slice-local context.
                ;; OFFSET translates positions from that copy back to TEXT.
                (let* ((direct-captures (and direct captures-slice-safe))
                       (subject (or subject (if direct-captures text (scan-subject text start end))))
                       (offset (if direct-captures 0 start))
                       (starts (if (plusp capture-count) (make-array capture-count :initial-element nil) #()))
                       (ends (if (plusp capture-count) (make-array capture-count :initial-element nil) #())))
                  (loop for plan in captures
                        for index from 0
                        for dissection = (scan-dissection plan)
                        do (cond ((consp plan)
                                  (setf (svref starts index) (+ match-start (car plan))
                                        (svref ends index) (- match-end (cdr plan))))
                                 (dissection
                                  (multiple-value-bind (first last)
                                      (scan-dissect plan dissection subject (- match-start offset)
                                                    (- match-end offset) origins next-origins)
                                    (when first
                                      (setf (svref starts index) (+ offset first)
                                            (svref ends index) (+ offset last)))))
                                 ((extract plan subject)
                                  (setf (svref starts index) (+ offset (aref span 0))
                                        (svref ends index) (+ offset (aref span 1))))))
                  (values match-start match-end starts ends))))))))))

(defun make-branch-capture-scanner (whole branches)
  ;; WHOLE selects the match first.  Every eligible branch consists of one
  ;; top-level capture, so the first branch accepting that exact span owns
  ;; the capture; all other capture slots remain NIL.
  (let ((count (length branches)))
    (lambda (text start end)
      (check-type text string)
      (unless (<= 0 start end (length text))
        (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
      (let* ((simple (simple-string-p text))
             (subject (if simple text (scan-subject text start end)))
             (offset (if simple 0 start))
             (span (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
        (declare (dynamic-extent span))
        (when (run-scan-wide whole subject span (- start offset) (- end offset))
          (let ((first (aref span 0))
                (last (aref span 1))
                (workspace (make-array 1024 :element-type 'fixnum))
                (starts (make-array count :initial-element nil))
                (ends (make-array count :initial-element nil)))
            (declare (dynamic-extent workspace))
            (loop for index from 0
                  for branch in branches
                  when (are-wide-nfa-match-core branch subject nil workspace nil 0 nil nil first last t)
                    do (setf (svref starts index) (+ offset first)
                             (svref ends index) (+ offset last))
                       (return))
            (values (+ offset first) (+ offset last) starts ends)))))))

(defun scan-branch-captures (tree fold whole)
  (let ((alternate (are-nfa-unwrap-singleton-sequences tree)))
    (when (and (consp alternate) (eq (first alternate) :alternate)
               (scan-wide-without-dissection-p whole)
               (not (scan-wide-assertions-p whole)))
      (let ((branches
              (loop for branch in (rest alternate)
                    for capture = (are-nfa-unwrap-singleton-sequences branch)
                    unless (and (consp capture) (eq (first capture) :capture)
                                (= 1 (capture-count-in-tree capture)))
                      do (return-from scan-branch-captures nil)
                    collect (or (are-build-nfa (second capture) fold nil nil :force)
                                (return-from scan-branch-captures nil)))))
        (when (every (lambda (branch) (<= (are-wide-nfa-workspace-size branch) 1024)) branches)
          (make-branch-capture-scanner whole branches))))))

(defun scan-drop-redundant-quantifiers (tree)
  (if (consp tree)
      (case (first tree)
        ((:sequence :alternate)
         (cons (first tree) (mapcar #'scan-drop-redundant-quantifiers (rest tree))))
        (:capture (list :capture (scan-drop-redundant-quantifiers (second tree))))
        (:repeat
         (destructuring-bind (tag operand minimum maximum preference) tree
           (let ((body (scan-drop-redundant-quantifiers operand)))
             (if (and (eql minimum 1) (eql maximum 1)
                      (eq preference (are-nfa-preference body))
                      (eql (are-nfa-preference-bits body)
                           (case preference (:longer 1) (:shorter 2))))
                 body
                 (list tag body minimum maximum preference)))))
        (otherwise tree))
      tree))

(defun make-delimited-scan-function (plan)
  ;; The immutable plan counts whole-side wrappers in lexical order: left
  ;; wrappers first, then right. Capture them once for every scanner call.
  (let* ((left (are-delimited-plan-left-captures plan))
         (count (+ left (are-delimited-plan-right-captures plan))))
    (lambda (text start end)
      (let* ((subject (scan-subject text start end))
             (split (are-delimited-run-split plan subject nil)))
        (when split
          (let ((middle (+ start split))
                (starts (if (zerop count) #() (make-array count)))
                (ends (if (zerop count) #() (make-array count))))
            (loop for index below count
                  do (setf (svref starts index) (if (< index left) start (1+ middle))
                           (svref ends index) (if (< index left) middle end)))
            (values start end starts ends)))))))

(defconstant +are-literal-choice-source-limit+ 65536)
(defconstant +are-literal-choice-fanout-limit+ 128)

(defstruct literal-choices
  (ascii-root #() :type (simple-array fixnum (*)) :read-only t)
  (codes #() :type (simple-array (unsigned-byte 32) (*)) :read-only t)
  (children #() :type (simple-array fixnum (*)) :read-only t)
  (siblings #() :type (simple-array fixnum (*)) :read-only t)
  (ends #* :type simple-bit-vector :read-only t)
  (fold nil :read-only t))

(defun literal-choice-ranges (source start)
  "Recognize a flat alternation of nonempty literals, optionally wrapped in (?:...)."
  (when (<= (- (length source) start) +are-literal-choice-source-limit+)
    (let ((length (length source))
          (ranges nil))
      (loop
        (let* ((wrapped (and (<= (+ start 3) length)
                             (string= "(?:" source :start2 start :end2 (+ start 3))))
               (begin (if wrapped (+ start 3) start))
               (end (or (position-if (lambda (char) (find char ".^$[]()|*+?{}\\"))
                                     source :start begin)
                        length))
               (next (if wrapped (1+ end) end)))
          (unless (and (< begin end)
                       (or (not wrapped) (and (< end length) (char= (char source end) #\))))
                       (or (= next length) (char= (char source next) #\|)))
            (return nil))
          (push (cons begin end) ranges)
          (when (= next length)
            (return (when (cdr ranges) ranges)))
          (setf start (1+ next)))))))

(declaim (inline literal-choice-child))
(defun literal-choice-child (node code codes children siblings)
  (declare (type fixnum node) (type (unsigned-byte 32) code)
           (type (simple-array (unsigned-byte 32) (*)) codes)
           (type (simple-array fixnum (*)) children siblings)
           (optimize (speed 3)))
  (loop for index of-type fixnum = (aref children node) then (aref siblings index)
        while (plusp index)
        when (= code (aref codes index)) return index
          finally (return 0)))

(defun build-literal-choices (source start fold)
  ;; The source limit bounds storage, and the fanout limit bounds each sibling
  ;; search.  Zero is the absent-child sentinel; ASCII root edges have a
  ;; separate direct index.  Failure leaves compilation to the general path.
  (let ((ranges (literal-choice-ranges source start)))
    (when ranges
      (let* ((size (1+ (loop for (begin . end) in ranges sum (- end begin))))
             (ascii-root (make-array 128 :element-type 'fixnum :initial-element 0))
             (codes (make-array size :element-type '(unsigned-byte 32)))
             (children (make-array size :element-type 'fixnum :initial-element 0))
             (siblings (make-array size :element-type 'fixnum))
             (fanout (make-array size :element-type '(unsigned-byte 8) :initial-element 0))
             (ends (make-array size :element-type 'bit :initial-element 0))
             (count 1))
        (loop for (begin . end) in ranges
              do (let ((node 0))
                   (loop for index from begin below end
                         for char = (char source index)
                         for code = (char-code (if fold (are-fold-c char) char))
                         for ascii-root-p = (and (zerop node) (< code 128))
                         for child = (if ascii-root-p
                                         (aref ascii-root code)
                                         (literal-choice-child node code codes children siblings))
                         do (when (zerop child)
                              (setf child count
                                    (aref codes child) code)
                              (if ascii-root-p
                                  (setf (aref ascii-root code) child)
                                  (progn
                                    (when (= (aref fanout node) +are-literal-choice-fanout-limit+)
                                      (return-from build-literal-choices nil))
                                    (incf (aref fanout node))
                                    (setf (aref siblings child) (aref children node)
                                          (aref children node) child)))
                              (incf count))
                            (setf node child))
                   (setf (sbit ends node) 1)))
        (make-literal-choices :ascii-root ascii-root :codes (subseq codes 0 count)
                              :children (subseq children 0 count) :siblings (subseq siblings 0 count)
                              :ends (subseq ends 0 count) :fold fold)))))

(defun find-literal-choice (program text start end)
  "Return the earliest literal match, taking the longest branch at that position."
  (declare (type literal-choices program) (type simple-string text)
           (type fixnum start end) (ignorable start end) (optimize (speed 3)))
  (let ((root (literal-choices-ascii-root program))
        (codes (literal-choices-codes program))
        (children (literal-choices-children program))
        (siblings (literal-choices-siblings program))
        (ends (literal-choices-ends program))
        (fold (literal-choices-fold program)))
    (declare (ignorable root codes children siblings ends fold))
    (macrolet ((scan ()
                 '(loop for position of-type fixnum from start below end
                   for char = (char text position)
                   for code = (char-code (if fold (are-fold-c char) char))
                   for node of-type fixnum = (if (< code 128)
                                                 (aref root code)
                                                 (literal-choice-child 0 code codes children siblings))
                   when (plusp node)
                   do (let ((best 0))
                        (declare (type fixnum best))
                        (loop for next of-type fixnum from (1+ position) to end
                              do (when (= 1 (sbit ends node)) (setf best next))
                                 (when (or (= next end) (zerop (aref children node))) (return))
                                 (let* ((char (char text next))
                                        (code (char-code (if fold (are-fold-c char) char))))
                                   (setf node (literal-choice-child node code codes children siblings)))
                                 (when (zerop node) (return)))
                        (when (plusp best)
                          (return (values position best)))))))
      (etypecase text
        (simple-base-string (scan))
        ((simple-array character (*)) (scan))))))

(defun make-literal-choices-scanner (program)
  (lambda (text start end)
    (check-type text string)
    (unless (<= 0 start end (length text))
      (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
    (let* ((simple (simple-string-p text))
           (subject (if simple text (scan-subject text start end)))
           (offset (if simple 0 start)))
      (multiple-value-bind (first last)
          (find-literal-choice program subject (- start offset) (- end offset))
        (when first (values (+ offset first) (+ offset last) #() #()))))))

(defun create-scanner (regex &key case-insensitive-mode multi-line-mode single-line-mode
                               extended-mode destructive)
  "Compile REGEX into a reusable CL-PPCRE-compatible scanner function following
PostgreSQL ARE (C-collation) semantics.
CASE-INSENSITIVE-MODE enables ASCII case folding; MULTI-LINE-MODE makes ^ and $
match at newlines; SINGLE-LINE-MODE lets . match newlines; EXTENDED-MODE ignores
unescaped whitespace and # comments outside bracket expressions. DESTRUCTIVE is
accepted for CL-PPCRE call-site compatibility and ignored.
Signals INVALID-PATTERN on syntax errors or UNSUPPORTED-PATTERN when REGEX
exceeds pg-are's supported capture/dissection subset."
  (declare (ignore destructive))
  (check-type regex string)
  (let* ((source (coerce (copy-seq regex) 'simple-string))
         (literal (compile-literal-program source case-insensitive-mode (not single-line-mode)
                                           multi-line-mode extended-mode)))
    (when literal (return-from create-scanner (make-scan-function literal nil source)))
    (multiple-value-bind (start syntax fold newline-stop newline-anchor expanded)
        (are-prefix source case-insensitive-mode (not single-line-mode) multi-line-mode extended-mode)
      (when (and (eq syntax :advanced) (not expanded))
        (let ((choices (build-literal-choices source start fold)))
          (when choices
            (return-from create-scanner (make-literal-choices-scanner choices)))))
      (multiple-value-bind (tree has-lookarounds diagnostic depth)
          (are-parse-regular source start syntax fold newline-stop newline-anchor nil expanded nil
                             +are-scan-pattern-length-limit+)
        (unless (and tree (<= depth +are-compile-group-depth-limit+))
          (let ((reason (or diagnostic
                            (nth-value 2 (are-parse-regular source start syntax fold newline-stop
                                                            newline-anchor t expanded t
                                                            +are-scan-pattern-length-limit+)))))
            (if reason
                (error 'invalid-pattern :pattern source :diagnostic reason)
                (error 'unsupported-pattern :pattern source))))
        (multiple-value-bind (resolved lookarounds valid)
            (if has-lookarounds (are-prepare-lookarounds tree fold t) (values tree nil t))
          (unless valid (error 'unsupported-pattern :pattern source))
          (let ((count (capture-count-in-tree resolved)))
            ;; Erasing a capture can expose an exactly-once quantifier's
            ;; otherwise vacuous preference and change the selected dissection.
            (when (and (plusp count) (are-nfa-vacuous-preference-p resolved))
              (setf resolved (scan-drop-redundant-quantifiers resolved))
              (when (are-nfa-vacuous-preference-p resolved)
                (error 'unsupported-pattern :pattern source)))
            ;; Recognition must see the original capture tree. An erased
            ;; empty sibling could otherwise masquerade as a whole-side capture.
            (let ((delimited (unless fold (are-build-delimited-runs resolved))))
              (if delimited
                  (make-delimited-scan-function delimited)
                  (let ((whole
                          (or (are-compile-fixed-program source case-insensitive-mode (not single-line-mode)
                                                         multi-line-mode extended-mode)
                              (scan-program (if (zerop count) resolved (select-capture-in-tree resolved 0))
                                            fold lookarounds source))))
                    (or (scan-branch-captures resolved fold whole)
                        (make-scan-function whole
                                            (loop for index from 1 to count
                                                  collect (scan-capture-plan resolved index fold lookarounds source))
                                            source)))))))))))

(defun scan (regex target-string &key (start 0) (end (length target-string)))
  "Search TARGET-STRING within [START, END) using REGEX (a string or a scanner
function from CREATE-SCANNER). The slice [START, END) is treated as the complete
subject for anchors and assertions, while returned offsets are relative to
TARGET-STRING. Returns (VALUES MATCH-START MATCH-END REG-STARTS REG-ENDS) on a
match (with NIL entries for non-participating captures), or NIL on a miss."
  (check-type start (integer 0))
  (check-type end (integer 0))
  (funcall (etypecase regex
             (string (create-scanner regex))
             (function regex))
           target-string start end))

(defun scan-to-strings (regex target-string &key (start 0) (end (length target-string)) sharedp)
  "Like SCAN, but returns (VALUES MATCH-STRING REG-STRINGS) where MATCH-STRING is
the matched substring and REG-STRINGS is a vector of captured substrings (with
NIL for non-participating captures), or NIL on a miss. When SHAREDP is true,
returned substrings are displaced arrays sharing storage with TARGET-STRING."
  (multiple-value-bind (first last starts ends) (scan regex target-string :start start :end end)
    (when first
      (flet ((portion (begin finish)
               (when begin
                 (if sharedp
                     (make-array (- finish begin) :element-type (array-element-type target-string)
                                                  :displaced-to target-string :displaced-index-offset begin)
                     (subseq target-string begin finish)))))
        (values (portion first last) (map 'vector #'portion starts ends))))))
