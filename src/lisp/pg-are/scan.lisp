(in-package #:pg-are)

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

(defun run-scan-program (program subject span)
  ;; Fixed-width programs use their direct atom path. Small wide programs
  ;; without assertion or capture scratch can use a temporary frontier.
  (when (are-fixed-program-p program)
    (return-from run-scan-program
      (are-execute-fixed-atoms subject span nil (are-fixed-program-atoms program)
                               (are-fixed-program-width program) (are-fixed-program-fold program)
                               (are-fixed-program-anchored-start program)
                               (are-fixed-program-anchored-end program) nil nil nil)))
  (if (and (are-wide-nfa-p program)
           (not (are-wide-nfa-lookarounds program))
           (not (are-wide-nfa-capture-plan program))
           (<= (are-wide-nfa-extract-workspace-size program) 1024))
      (let ((frontier (make-array 1024 :element-type 'fixnum)))
        (declare (dynamic-extent frontier))
        (values (are-wide-nfa-extract program subject span nil frontier) t))
      (run-program program subject span nil nil)))

(defun scan-dissect (program subject begin end)
  (let ((origins (make-array +are-nfa-states+ :element-type 'fixnum))
        (next-origins (make-array +are-nfa-states+ :element-type 'fixnum)))
    (declare (dynamic-extent origins next-origins))
    (are-nfa-dissect-capture (are-nfa-capture-plan program) subject begin end nil origins next-origins)))

(defun scan-slice-safe-p (whole captures)
  (and (typecase whole
         (literal-program t)
         (are-fixed-program t)
         (are-nfa (and (zerop (are-nfa-assertions whole))
                       (not (are-nfa-lookarounds whole))
                       (not (are-nfa-delimited-runs whole))
                       (not (are-nfa-absolute-span-p whole))))
         (t nil))
       (every (lambda (plan)
                (or (consp plan)
                    (and (are-nfa-p plan)
                         (are-nfa-capture-plan plan)
                         (not (are-nfa-lookarounds plan))
                         (zerop (are-nfa-assertions plan)))))
              captures)))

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
     (are-nfa-find whole text nil origins next-origins start end))))

(defun make-scan-function (whole captures source)
  (let ((slice-safe (scan-slice-safe-p whole captures))
        (capture-count (length captures)))
    (lambda (text start end)
      (check-type text string)
      (unless (<= 0 start end (length text))
        (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
      (if (and slice-safe (simple-string-p text))
          (let ((origins (make-array +are-nfa-states+ :element-type 'fixnum))
                (next-origins (make-array +are-nfa-states+ :element-type 'fixnum)))
            (declare (dynamic-extent origins next-origins))
            (multiple-value-bind (match-start match-end)
                (run-scan-whole-slice whole text start end origins next-origins)
              (when match-start
                (let ((starts (if (plusp capture-count) (make-array capture-count :initial-element nil) #()))
                      (ends (if (plusp capture-count) (make-array capture-count :initial-element nil) #())))
                  (loop for plan in captures
                        for index of-type fixnum from 0
                        do (if (consp plan)
                               (setf (svref starts index) (+ match-start (car plan))
                                     (svref ends index) (- match-end (cdr plan)))
                               (multiple-value-bind (first last)
                                   (are-nfa-dissect-capture (are-nfa-capture-plan plan) text
                                                            match-start match-end nil origins next-origins)
                                 (when first
                                   (setf (svref starts index) first
                                         (svref ends index) last)))))
                  (values match-start match-end starts ends)))))
          (let ((subject (scan-subject text start end))
                (span (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
            (declare (dynamic-extent span))
            (flet ((extract (program)
                     (multiple-value-bind (found handled) (run-scan-program program subject span)
                       (unless handled (error 'unsupported-pattern :pattern source))
                       found)))
              (when (extract whole)
                (let ((match-start (+ start (aref span 0)))
                      (match-end (+ start (aref span 1)))
                      (starts (if (plusp capture-count) (make-array capture-count :initial-element nil) #()))
                      (ends (if (plusp capture-count) (make-array capture-count :initial-element nil) #())))
                  (loop for plan in captures
                        for index from 0
                        do (cond ((consp plan)
                                  (setf (svref starts index) (+ match-start (car plan))
                                        (svref ends index) (- match-end (cdr plan))))
                                 ((and (are-nfa-p plan) (are-nfa-capture-plan plan)
                                       (not (are-nfa-lookarounds plan)))
                                  (multiple-value-bind (first last)
                                      (scan-dissect plan subject (- match-start start) (- match-end start))
                                    (when first
                                      (setf (svref starts index) (+ start first)
                                            (svref ends index) (+ start last)))))
                                 ((extract plan)
                                  (setf (svref starts index) (+ start (aref span 0))
                                        (svref ends index) (+ start (aref span 1))))))
                  (values match-start match-end starts ends)))))))))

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
      (multiple-value-bind (tree has-lookarounds diagnostic depth)
          (are-parse-regular source start syntax fold newline-stop newline-anchor nil expanded)
        (unless (and tree (<= depth +are-compile-group-depth-limit+))
          (let ((reason (or diagnostic
                            (nth-value 2 (are-parse-regular source start syntax fold newline-stop
                                                            newline-anchor t expanded t)))))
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
              (error 'unsupported-pattern :pattern source))
            ;; Recognition must see the original capture tree. An erased
            ;; empty sibling could otherwise masquerade as a whole-side capture.
            (let ((delimited (unless fold (are-build-delimited-runs resolved))))
              (if delimited
                  (make-delimited-scan-function delimited)
                  (make-scan-function
                   (or (are-compile-fixed-program source case-insensitive-mode (not single-line-mode)
                                                  multi-line-mode extended-mode)
                       (scan-program (if (zerop count) resolved (select-capture-in-tree resolved 0))
                                     fold lookarounds source))
                   (loop for index from 1 to count
                         collect (scan-capture-plan resolved index fold lookarounds source))
                   source)))))))))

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
