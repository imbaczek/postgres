;;;; Thompson NFA for regular PostgreSQL ARE patterns.
(in-package #:pg-are)

;; One nonnegative fixnum can hold every active state. State zero accepts.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (defconstant +are-nfa-states+ (integer-length most-positive-fixnum)))

(defun are-class-complement (ranges)
  "Return the gaps in a sorted class for character codes below CHAR-CODE-LIMIT."
  (let ((start 0)
        (complement nil))
    (dolist (range ranges)
      (when (< start (car range))
        (push (cons start (1- (car range))) complement))
      (setf start (1+ (cdr range))))
    (push (cons start (1- char-code-limit)) complement)
    complement))

(defun are-parse-bracket (pattern position syntax newline-stop capture-count &optional (length (length pattern)))
  "Read bracket ranges and classes. Return a node and next offset on success."
  (let* ((pattern-end (length pattern))
         (negated (and (< position length) (char= (char pattern position) #\^)))
         (ranges nil)
         ;; Memoize validated members at compile time for this capped bracket.
         ;; RANGE-KEY is temporary lookup scratch. Stored range keys stay fixed.
         (seen-members (when (< length pattern-end) (make-hash-table :test 'equal)))
         (range-key (when seen-members (cons 0 0))))
    (when negated (incf position))
    (labels ((invalid (message)
               (return-from are-parse-bracket (values nil nil message length)))
             ;; For capped brackets keep a sorted, disjoint union, merging
             ;; overlaps and neighbors without mutating stored hash keys.
             (record-range (range)
               (unless seen-members
                 (push range ranges)
                 (return-from record-range nil))
               (let ((low (car range))
                     (high (cdr range))
                     (previous nil)
                     (remaining ranges))
                 (loop while (and remaining (< (1+ (cdar remaining)) low))
                       do (setf previous remaining remaining (cdr remaining)))
                 (loop while (and remaining (<= (caar remaining) (1+ high)))
                       do (setf low (min low (caar remaining))
                                high (max high (cdar remaining))
                                remaining (cdr remaining)))
                 (let ((merged (acons low high remaining)))
                   (if previous
                       (setf (cdr previous) merged)
                       (setf ranges merged)))))
             (range-covered-p (low high)
               (loop for (first . last) in ranges
                     until (> first low)
                       thereis (<= high last)))
             (covered-p (key begin)
               (when (or (gethash key seen-members)
                         (cond ((integerp key) (range-covered-p key key))
                               ((and (consp key) (integerp (car key)))
                                (range-covered-p (car key) (cdr key)))
                               (t (loop for (low . high) in key
                                        always (range-covered-p low high)))))
                 (incf length (min (- position begin) (- pattern-end length)))
                 t))
             (peek (&optional (offset 0))
               (let ((index (+ position offset)))
                 (when (< index length) (char pattern index))))
             (check-next-token ()
               ;; PostgreSQL advances the lexer after a plain endpoint and
               ;; after a class terminator before checking their meaning.
               (case (peek)
                 ((nil) (invalid "brackets [] not balanced"))
                 (#\[ (unless (peek 1) (invalid "brackets [] not balanced")))
                 (#\\
                  (when (and (eq syntax :advanced)
                             (not (are-character-escape pattern (1+ position) syntax capture-count)))
                    (invalid "invalid escape \\ sequence")))))
             (item ()
               (let ((character (peek)))
                 (unless character (invalid "brackets [] not balanced"))
                 (incf position)
                 (cond
                   ((and (char= character #\[) (eql (peek) #\:))
                    (let ((end (search ":]" pattern :start2 (1+ position) :end2 length)))
                      (unless end (invalid "brackets [] not balanced"))
                      (let ((entry (assoc (subseq pattern (1+ position) end)
                                          +are-class-ranges+ :test #'string=)))
                        (setf position (+ end 2))
                        (check-next-token)
                        (unless entry (invalid "invalid character class"))
                        (rest entry))))
                   ((and (char= character #\[) (member (peek) '(#\. #\=)))
                    (multiple-value-bind (value next equivalent)
                        (are-collating-element pattern (1- position) length)
                      (unless value
                        (let ((end (search (if (eql (peek) #\.) ".]" "=]")
                                           pattern :start2 (1+ position) :end2 length)))
                          (unless end (invalid "brackets [] not balanced"))
                          (setf position (+ end 2))
                          (check-next-token)
                          (invalid "invalid collating element")))
                      (setf position next)
                      (check-next-token)
                      (if equivalent (list (cons value value)) value)))
                   ((and (char= character #\\) (eq syntax :advanced))
                    (multiple-value-bind (code end)
                        (are-character-escape pattern position syntax capture-count)
                      (unless code (invalid "invalid escape \\ sequence"))
                      (when (> end length) (invalid nil))
                      (setf position end)
                      (cond ((< code +are-dot+) code)
                            (t (let* ((name
                                        (case code
                                          ((#.+are-digit+ #.+are-non-digit+) "digit")
                                          ((#.+are-space+ #.+are-non-space+) "space")
                                          ((#.+are-word+ #.+are-non-word+) "word")
                                          (otherwise (invalid "invalid character range"))))
                                      (class (rest (assoc name +are-class-ranges+ :test #'string=))))
                                 (if (member code '(#.+are-non-digit+ #.+are-non-space+ #.+are-non-word+))
                                     (are-class-complement class)
                                     class))))))
                   (t (char-code character))))))
      (loop for first-p = t then nil
            for character = (peek)
            for ordinary = (and seen-members (not (member character '(#\[ #\] #\- #\\))))
            do (unless character (invalid "brackets [] not balanced"))
               (when (and (not first-p) (char= character #\]))
                 (return (values (list :class
                                       (when negated (if newline-stop :except-newline :negated))
                                       (coerce ranges 'simple-vector))
                                 (1+ position) nil length)))
               (when (and (not first-p) (char= character #\-) (not (eql (peek 1) #\])))
                 (invalid "invalid character range"))
               ;; Leave the last duplicate for ITEM: it may begin a range.
               (when (and (< length pattern-end) ordinary
                          (< (1+ position) pattern-end)
                          (char= character (char pattern (1+ position))))
                 (let* ((next (or (position character pattern :start (+ position 2) :test-not #'char=)
                                  pattern-end))
                        (skipped (- next position 1)))
                   (incf position skipped)
                   (incf length (min skipped (- pattern-end length)))))
               (let* ((begin position)
                      (lower (item)))
                 (if (and (eql (peek) #\-) (not (eql (peek 1) #\])))
                     (progn
                       (incf position)
                       (unless (integerp lower) (invalid "invalid character range"))
                       (when (and (eql (peek) #\[) (member (peek 1) '(#\: #\=)))
                         (invalid "invalid character range"))
                       (let ((upper (item)))
                         (when (integerp upper) (check-next-token))
                         (unless (and (integerp lower) (integerp upper) (<= lower upper))
                           (invalid "invalid character range"))
                         (when range-key
                           (setf (car range-key) lower (cdr range-key) upper))
                         (unless (and range-key (covered-p range-key begin))
                           (let ((range (cons lower upper)))
                             (when seen-members (setf (gethash range seen-members) t))
                             (record-range range)))))
                     (unless (and seen-members (covered-p lower begin))
                       (when seen-members (setf (gethash lower seen-members) t))
                       (if (integerp lower)
                           (record-range (cons lower lower))
                           (dolist (range lower) (record-range range))))))))))

(defconstant +are-pattern-length-limit+ +are-compile-work-limit+)
(defconstant +are-group-depth-limit+ (floor +are-pattern-length-limit+ 2))
(defconstant +are-compile-group-depth-limit+ 512)

(defun are-plain-consuming-tree-p (node)
  ;; Deduplication excludes captures, references and assertions, whose
  ;; effects cannot be discarded with an identical-looking branch.
  (if (atom node)
      (integerp node)
      (case (first node)
        (:class t)
        ((:sequence :alternate) (every #'are-plain-consuming-tree-p (rest node)))
        (:repeat (are-plain-consuming-tree-p (second node))))))

(defun are-parse-regular (pattern start syntax fold newline-stop newline-anchor
                          &optional recognize-backref expanded diagnose
                            (pattern-length-limit +are-pattern-length-limit+))
  "Parse the regular operators and return an expression tree.
Return NIL for unsupported constructs, with a diagnostic when certain."
  (declare (type simple-string pattern)
           (type fixnum start pattern-length-limit)
           (optimize (speed 3)))
  (let ((position start)
        (length (length pattern))
        (budget-end (min (length pattern) (the fixnum (+ start pattern-length-limit))))
        (basic (eq syntax :basic))
        (capture-count 0)
        (closed-captures 0)
        (group-depth 0)
        (maximum-depth 0)
        (inside-lookaround nil)
        (has-lookarounds nil))
    (declare (type fixnum position length budget-end capture-count group-depth maximum-depth))
    (labels ((peek () (when (< position length) (char pattern position)))
             (eat (character)
               (when (and (< position length) (char= (char pattern position) character))
                 (incf position)))
             (unsupported (&optional message)
               (return-from are-parse-regular (values nil nil message)))
             (reference-node (number)
               (when (or inside-lookaround
                         (and diagnose
                              (or (not (<= 1 number capture-count))
                                  (not (logbitp number closed-captures)))))
                 (unsupported "invalid backreference number"))
               (unless recognize-backref (unsupported))
               (list :backref number))
             ;; BUDGET-END is a raw offset extended only by lexer-skipped
             ;; comments or spaces, so significant text remains bounded.
             (skip-to (next)
               (declare (type fixnum next))
               (when (< budget-end length)
                 (when (> position budget-end) (unsupported))
                 (incf budget-end (min (the fixnum (- next position))
                                       (the fixnum (- length budget-end)))))
               (setf position next))
             (skip-expanded ()
               (when expanded (skip-to (are-skip-expanded-space pattern position))))
             (skip-tokens ()
               (cond
                 ((or expanded
                      (and (eq syntax :advanced)
                           (<= (the fixnum (+ position 3)) length)
                           (char= (char pattern position) #\()
                           (char= (char pattern (the fixnum (1+ position))) #\?)
                           (char= (char pattern (the fixnum (+ position 2))) #\#)))
                  (skip-to (are-skip-regex-comments pattern position syntax expanded)))
                 ((and (< budget-end length) (> position budget-end))
                  (unsupported))))
             (digit-p ()
               (and (< position length) (char<= #\0 (char pattern position) #\9)))
             (escaped-p (character)
               (and (< (1+ position) length)
                    (eql (peek) #\\)
                    (char= (char pattern (1+ position)) character)))
             (eat-escaped (character)
               (when (escaped-p character) (incf position 2)))
             (group-end-p ()
               (if basic (escaped-p #\)) (eql (peek) #\))))
             (basic-escape ()
               (let ((character (peek)))
                 (unless character (unsupported "invalid escape \\ sequence"))
                 (incf position)
                 (case character
                   (#\< :word-start)
                   (#\> :word-end)
                   ((#\1 #\2 #\3 #\4 #\5 #\6 #\7 #\8 #\9)
                    (reference-node (- (char-code character) 48)))
                   (#\{ (unsupported "quantifier operand invalid"))
                   (#\) (unsupported "parentheses () not balanced"))
                   (otherwise (char-code (if fold (are-fold-c character) character))))))
             (bound-start-p ()
               (when (eql (peek) #\{)
                 ;; Lookahead must not spend or extend the real parse budget.
                 (let ((saved position)
                       (saved-budget budget-end))
                   (incf position)
                   (skip-expanded)
                   (prog1 (digit-p) (setf position saved budget-end saved-budget)))))
             (decimal ()
               (skip-expanded)
               (unless (digit-p) (unsupported (if (peek) "invalid repetition count(s)"
                                                  "braces {} not balanced")))
               (loop with count = 0
                     for first = t then nil
                     for digit = (if (and (digit-p) (< count 255)) (- (char-code (peek)) 48) (loop-finish))
                     ;; Keep the first digit in the significant budget even
                     ;; when subsequent leading zeroes can be skipped.
                     do (if (and (< budget-end length) (not first) (zerop count) (zerop digit))
                            (skip-to (1+ position))
                            (progn
                              (setf count (+ (* count 10) digit))
                              (incf position)))
                        (skip-expanded)
                     finally
                        ;; C's scannum advances the lexer after each digit.
                        ;; EOF reports unbalanced braces before the range check.
                        (unless (peek) (unsupported "braces {} not balanced"))
                        (when (or (digit-p) (> count 255))
                          (unsupported "invalid repetition count(s)"))
                        (return count)))
             (atom-node (first-p after-caret)
               (let ((character (peek)))
                 (incf position)
                 (when basic
                   (case character
                     (#\\ (return-from atom-node (basic-escape)))
                     (#\^ (return-from atom-node
                            (if first-p (if newline-anchor :bol :bos) (char-code character))))
                     (#\$ (skip-expanded)
                      (return-from atom-node
                        (if (or (not (peek)) (group-end-p))
                            (if newline-anchor :eol :eos)
                            (char-code character))))
                     (#\* (unless (or first-p after-caret) (unsupported "quantifier operand invalid"))
                      (return-from atom-node (char-code character)))
                     ((#\. #\[) nil)
                     (otherwise
                      (return-from atom-node (char-code (if fold (are-fold-c character) character))))))
                 (case character
                   (#\^ (if newline-anchor :bol :bos))
                   (#\$ (if newline-anchor :eol :eos))
                   (#\. (if newline-stop +are-non-newline+ +are-dot+))
                   (#\\ (case (and (eq syntax :advanced) (peek))
                          (#\A (incf position) :bos)
                          (#\Z (incf position) :eos)
                          (#\m (incf position) :word-start)
                          (#\M (incf position) :word-end)
                          (#\y (incf position) :word-boundary)
                          (#\Y (incf position) :non-word-boundary)
                          ((#\0 #\1 #\2 #\3 #\4 #\5 #\6 #\7 #\8 #\9)
                           (multiple-value-bind (value end reference)
                               (are-numeric-escape pattern position capture-count)
                             (unless value (unsupported "invalid escape \\ sequence"))
                             (setf position end)
                             (cond (reference (reference-node value))
                                   ((and fold (<= 65 value 90)) (+ value 32))
                                   (t value))))
                          (otherwise
                           (multiple-value-bind (code end)
                               (are-character-escape pattern position syntax capture-count)
                             (unless code (unsupported "invalid escape \\ sequence"))
                             (setf position end)
                             (let ((atom (are-escape-atom code)))
                               (if (and fold (<= 65 atom 90)) (+ atom 32) atom))))))
                   (#\[ (let ((end (+ position 6)))
                          (cond
                            ((and (<= end length)
                                  (string= "[:<:]]" pattern :start2 position :end2 end))
                             (setf position end)
                             :word-start)
                            ((and (<= end length)
                                  (string= "[:>:]]" pattern :start2 position :end2 end))
                             (setf position end)
                             :word-end)
                            ;; A truncated bracket view cannot establish a
                            ;; syntax error in the complete pattern.
                            (t (multiple-value-bind (node end diagnostic bracket-budget)
                                   (are-parse-bracket pattern position syntax newline-stop capture-count budget-end)
                                 (unless node (unsupported (when (= bracket-budget length) diagnostic)))
                                 (setf position end budget-end bracket-budget)
                                 node)))))
                   (#\{ (skip-expanded)
                    (when (digit-p) (unsupported "quantifier operand invalid"))
                    (char-code #\{))
                   ((#\* #\+ #\?) (unsupported "quantifier operand invalid"))
                   (otherwise (char-code (if fold (are-fold-c character) character))))))
             (quantify (node first-p)
               (skip-tokens)
               (let ((next-ch (peek)))
                 (unless (and next-ch
                              (if basic
                                  (or (char= next-ch #\*) (char= next-ch #\\))
                                  (or (char= next-ch #\*) (char= next-ch #\+)
                                      (char= next-ch #\?) (char= next-ch #\{))))
                   (return-from quantify node)))
               (when (and diagnose
                          (or (keywordp node)
                              (and (consp node) (eq (first node) :lookaround)))
                          (if basic
                              (or (escaped-p #\{)
                                  (and (eql (peek) #\*)
                                       (not (and first-p (member node '(:bos :bol))))))
                              (or (member (peek) '(#\* #\+ #\?)) (bound-start-p))))
                 (unsupported "quantifier operand invalid"))
               (multiple-value-bind (minimum maximum preference-p)
                   (cond ((and (not (and basic first-p (member node '(:bos :bol))))
                               (eat #\*))
                          (values 0 nil t))
                         ((and (not basic) (eat #\+)) (values 1 nil t))
                         ((and (not basic) (eat #\?)) (values 0 1 t))
                         ((if basic (eat-escaped #\{) (bound-start-p))
                          (unless basic (incf position))
                          (let* ((lower (if (and basic (progn (skip-expanded)
                                                              (or (eql (peek) #\,)
                                                                  (escaped-p #\}))))
                                            0
                                            (decimal)))
                                 (comma (prog1 (eat #\,) (skip-expanded)))
                                 (upper (if comma
                                            (unless (if basic (escaped-p #\}) (eql (peek) #\}))
                                              (decimal))
                                            lower)))
                            (unless (if basic (eat-escaped #\}) (eat #\}))
                              (unsupported (if (peek) "invalid repetition count(s)"
                                               "braces {} not balanced")))
                            (when (and upper (> lower upper))
                              (unsupported "invalid repetition count(s)"))
                            (values lower upper comma))))
                 (if minimum
                     (let ((shorter (and (eq syntax :advanced) (eat #\?))))
                       (when (or (keywordp node)
                                 (and (consp node) (eq (first node) :lookaround)))
                         (unsupported))
                       (list :repeat node minimum maximum
                             (when preference-p (if shorter :shorter :longer))))
                     node)))
             (finish-branch (nodes branches)
               (let ((branch (cons :sequence (nreverse nodes))))
                 (if branches
                     (cons :alternate (nreverse (cons branch branches)))
                     branch))))
      (let ((groups nil)
            (nodes nil)
            (branches nil)
            ;; Per active group, allocated on the first eligible oversized
            ;; branch and keyed by its completed node list.
            (seen-branches nil)
            (oversized (< budget-end length))
            (branch-start start)
            (branch-budget budget-end))
        (loop
          (skip-tokens)
          (when (and (< budget-end length) (null nodes))
            (setf branch-start position branch-budget budget-end))
          (cond
            ((not (peek))
             (when groups (unsupported "parentheses () not balanced"))
             (return (values (finish-branch nodes branches) has-lookarounds nil maximum-depth)))
            ((and (group-end-p) (or groups (not (eq syntax :extended))))
             (unless groups (unsupported "parentheses () not balanced"))
             (incf position (if basic 2 1))
             (decf group-depth)
             (destructuring-bind (parent-nodes parent-branches capture number direction outer
                                  &optional parent-start parent-budget parent-seen) (pop groups)
               (let ((body (finish-branch nodes branches)))
                 (setf inside-lookaround outer
                       nodes parent-nodes
                       branches parent-branches
                       seen-branches parent-seen
                       branch-start parent-start
                       branch-budget parent-budget)
                 (when number (setf closed-captures (logior closed-captures (ash 1 number))))
                 (push (quantify (cond (direction (list :lookaround direction body))
                                       (capture (list :capture body))
                                       (t body))
                                 (null nodes))
                       nodes))))
            ((and (not basic) (eat #\|))
             (setf nodes (nreverse nodes))
             (let ((table (when (and oversized nodes (<= maximum-depth +are-compile-group-depth-limit+)
                                     (every #'are-plain-consuming-tree-p nodes))
                            (or seen-branches
                                (setf seen-branches (make-hash-table :test 'equalp))))))
               (if (and table (gethash nodes table))
                   (when (< budget-end length)
                     (incf budget-end (min (- (- position branch-start) (- budget-end branch-budget))
                                           (- length budget-end))))
                   (progn
                     (when table (setf (gethash nodes table) t))
                     (push (cons :sequence nodes) branches))))
             (setf nodes nil))
            ((if basic (eat-escaped #\() (eat #\())
             (when (> (incf group-depth) +are-group-depth-limit+) (unsupported))
             (setf maximum-depth (max maximum-depth group-depth))
             (let* ((outer inside-lookaround)
                    (capture (if basic t (not (eat #\?))))
                    (direction nil))
               (unless capture
                 (unless (eq syntax :advanced) (unsupported "quantifier operand invalid"))
                 (unless (eat #\:)
                   (let ((behind (eat #\<)))
                     (setf direction
                           (cond ((eat #\=) (if behind :behind :ahead))
                                 ((eat #\!) (if behind :not-behind :not-ahead))
                                 (t (unsupported "quantifier operand invalid")))))))
               (when (and capture (not outer) (or (not basic) diagnose))
                 (incf capture-count))
               ;; Restore the parent's markers after this group so credits
               ;; earned inside it are deducted once from a parent refund.
               (push (list* nodes branches (and capture (not outer))
                            (when (and diagnose capture (not outer)) capture-count)
                            direction outer (when oversized (list branch-start branch-budget seen-branches)))
                     groups)
               (when direction (setf inside-lookaround t has-lookarounds t))
               (setf nodes nil branches nil seen-branches nil)))
            (t
             (let ((first-p (null nodes))
                   (after-caret (and (null (rest nodes)) (member (first nodes) '(:bos :bol)))))
               (push (quantify (atom-node first-p after-caret) first-p) nodes)))))))))

(defun are-regex-syntax-diagnostic (pattern ignore-case)
  "Return a PostgreSQL diagnostic for a syntax error identified by the Lisp parser."
  (when (typep pattern 'simple-string)
    (multiple-value-bind (start syntax fold newline-stop newline-anchor expanded)
        (are-prefix pattern ignore-case)
      (cond ((stringp start) start)
            ((member syntax '(:advanced :extended :basic))
             (nth-value 2 (are-parse-regular pattern start syntax fold newline-stop newline-anchor
                                             t expanded t)))))))

(defun are-nfa-preference (node)
  "Return the first length preference imposed by NODE."
  (when (consp node)
    (case (first node)
      (:alternate :longer)
      (:sequence (some #'are-nfa-preference (rest node)))
      (:capture (are-nfa-preference (second node)))
      (:repeat
       (unless (eql (fourth node) 0)
         (or (fifth node) (are-nfa-preference (second node))))))))

(defun are-nfa-first-capture (node)
  (when (consp node)
    (case (first node)
      (:capture node)
      ((:sequence :alternate) (some #'are-nfa-first-capture (rest node)))
      (:repeat (are-nfa-first-capture (second node))))))

(defun are-nfa-fixed-width (node)
  "Return the consumed width when every possible match has the same width."
  (cond ((integerp node) 1)
        ((keywordp node) 0)
        (t (case (first node)
             (:class 1)
             (:lookaround 0)
             (:capture (are-nfa-fixed-width (second node)))
             (:sequence
              (loop with total = 0
                    for child in (rest node)
                    for width = (are-nfa-fixed-width child)
                    unless width return nil
                      do (incf total width)
                    finally (return total)))
             (:alternate
              (let ((width (are-nfa-fixed-width (second node))))
                (when (and width
                           (every (lambda (child) (eql width (are-nfa-fixed-width child)))
                                  (cddr node)))
                  width)))
             (:repeat
              (destructuring-bind (body minimum maximum preference) (rest node)
                (declare (ignore preference))
                (let ((width (are-nfa-fixed-width body)))
                  (cond ((or (eql maximum 0) (eql width 0)) 0)
                        ((and width (eql minimum maximum)) (* width minimum))))))))))

(defun are-nfa-capture-trim (node)
  "Return fixed counts before and after the first capture, if it is mandatory."
  (when (consp node)
    (case (first node)
      (:capture (values 0 0))
      (:sequence
       (loop with prefix = 0
             for (child . tail) on (rest node)
             do (if (are-nfa-first-capture child)
                    (return
                      (multiple-value-bind (before after) (are-nfa-capture-trim child)
                        (when before
                          (loop for item in tail
                                for width = (are-nfa-fixed-width item)
                                unless width return nil
                                  do (incf after width)
                                finally (return (values (+ prefix before) after))))))
                    (let ((width (are-nfa-fixed-width child)))
                      (unless width (return nil))
                      (incf prefix width))))))))

(defstruct are-lookaround
  (offset 0 :type fixnum :read-only t)
  (direction nil :read-only t)
  (program nil :read-only t)
  (predecessors nil :read-only t)
  (direct-state nil :read-only t)
  (direct-min 0 :type fixnum :read-only t)
  (direct-max nil :type (or null fixnum) :read-only t))

(defstruct are-literal-anchor
  (literal "" :type simple-string :read-only t)
  (pair nil :type (or null simple-vector) :read-only t)
  (rev-prefix nil :read-only t)
  (suffix nil :read-only t))

(defstruct are-literal-run
  (prefix "" :type simple-base-string :read-only t)
  (suffix "" :type simple-base-string :read-only t)
  (anchor 0 :type (unsigned-byte 64) :read-only t)
  (anchor-width 0 :type fixnum :read-only t)
  (anchor-plan nil :read-only t)
  (low 0 :type (unsigned-byte 8) :read-only t)
  (high 0 :type (unsigned-byte 8) :read-only t)
  suffix-anchor capture assertion)

;; Widths bound the same mandatory occurrence.  NIL max-prefix means no
;; finite bound is known.  Each neighbor mask is split at code 64; two zero
;; halves mean that no safe restriction on that neighbor was derived.
(defstruct are-required-byte
  (code 0 :type (unsigned-byte 7) :read-only t)
  (broadcast 0 :type (unsigned-byte 64) :read-only t)
  (min-prefix 0 :type fixnum :read-only t)
  (max-prefix nil :type (or null fixnum) :read-only t)
  (min-suffix 0 :type fixnum :read-only t)
  (prev-lo 0 :type (unsigned-byte 64) :read-only t)
  (prev-hi 0 :type (unsigned-byte 64) :read-only t)
  (next-lo 0 :type (unsigned-byte 64) :read-only t)
  (next-hi 0 :type (unsigned-byte 64) :read-only t)
  (pair-range-p nil :type boolean :read-only t)
  (prev0 0 :type (unsigned-byte 8) :read-only t)
  (prev1 0 :type (unsigned-byte 8) :read-only t)
  (next-low 0 :type (unsigned-byte 8) :read-only t)
  (next-high 0 :type (unsigned-byte 8) :read-only t))

(defstruct are-nfa
  (initial 0 :type fixnum :read-only t)
  (atoms #() :type (simple-array (unsigned-byte 32) (*)) :read-only t)
  (next #() :type (simple-array fixnum (*)) :read-only t)
  (classes #() :type simple-vector :read-only t)
  (ascii-accept (make-array 128 :element-type 'fixnum :initial-element 0)
   :type (simple-array fixnum (128)) :read-only t)
  (assertions 0 :type fixnum :read-only t)
  (fold nil :read-only t)
  (leading-range nil :read-only t)
  (leading-first nil :type (or null character) :read-only t)
  (leading-second nil :type (or null character) :read-only t)
  (leading-uppercase nil :type (or null character) :read-only t)
  (leading-other-uppercase nil :type (or null character) :read-only t)
  (leading-bytes nil :type (or null (simple-array (unsigned-byte 8) (8))) :read-only t)
  (required-literal nil :type (or null simple-string) :read-only t)
  (required-prefix nil :type (or null simple-string) :read-only t)
  (required-byte nil :type (or null are-required-byte) :read-only t)
  (min-width 0 :type fixnum :read-only t)
  (literal-anchor nil :read-only t)
  (literal-run nil :type (or null are-literal-run) :read-only t)
  (alt-triples nil :type (or null simple-vector) :read-only t)
  (teddy2 nil :type (or null simple-vector) :read-only t)
  (dfa nil :read-only t)
  (start-probe nil :type (or null simple-vector) :read-only t)
  (start-dfa nil :read-only t)
  (extractable-p nil :read-only t)
  (capture-plan nil :read-only t)
  (lookarounds nil :read-only t)
  (paired-run nil :read-only t)
  (delimited-runs nil :read-only t)
  (anchored-start-p nil :read-only t)
  (absolute-span-p nil :read-only t)
  ;; A sole consuming atom repeated with its bounds, when the tree permits
  ;; exact-range matching without NFA traversal.
  (run nil :read-only t)
  (span-prefix 0 :type fixnum :read-only t)
  (span-suffix 0 :type fixnum :read-only t)
  (shorter-p nil :read-only t))

(defstruct are-wide-nfa
  (entry 0 :type fixnum :read-only t)
  (atoms #() :type (simple-array (unsigned-byte 32) (*)) :read-only t)
  (next #() :type (simple-array fixnum (*)) :read-only t)
  (other #() :type (simple-array fixnum (*)) :read-only t)
  (classes #() :type simple-vector :read-only t)
  (fold nil :read-only t)
  (required-literal nil :type (or null simple-string) :read-only t)
  (req-window nil :read-only t)
  (leading-range nil :read-only t)
  (second-range nil :read-only t)
  (lookarounds nil :read-only t)
  (extractable-p nil :read-only t)
  (capture-plan nil :read-only t)
  (capture-frontier-size 0 :type fixnum :read-only t)
  (minimum-width 0 :type fixnum :read-only t)
  (span-prefix 0 :type fixnum :read-only t)
  (span-suffix 0 :type fixnum :read-only t)
  (shorter-p nil :read-only t))

;; The code field stores consuming atom codes or an assertion.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (defconstant +are-nfa-bos+ #x80000010)
  (defconstant +are-nfa-bol+ #x80000011)
  (defconstant +are-nfa-eos+ #x80000012)
  (defconstant +are-nfa-eol+ #x80000013)
  (defconstant +are-nfa-class+ #x80000014)
  (defconstant +are-nfa-word-start+ #x80000015)
  (defconstant +are-nfa-word-end+ #x80000016)
  (defconstant +are-nfa-word-boundary+ #x80000017)
  (defconstant +are-nfa-non-word-boundary+ #x80000018)
  (defconstant +are-nfa-lookaround+ #x80000019))

(declaim (ftype function are-build-nfa are-compile-capture-plan are-nfa-dissect-capture
                are-prepare-lookarounds are-nfa-predecessors are-reverse-nfa-tree
                are-wide-capture-frontier-size))

(defvar *are-lookaround-results* nil)
(defvar *are-lookaround-stride* 0)

(declaim (type fixnum *are-lookaround-stride*))

(defun are-nfa-first-capture-mandatory-p (tree)
  "True when every match has a substring result."
  (let ((capture (are-nfa-first-capture tree)))
    (labels ((required (node)
               (or (eq node capture)
                   (and (consp node) (eq (first node) :sequence)
                        (some #'required (rest node))))))
      (or (null capture) (required tree)))))

(defun are-collapse-deep-groups (tree preserve-captures)
  "Collapse redundant group chains and check the remaining compiler depth."
  (let* ((root (list tree))
         (pending (list (cons root 0))))
    (loop for (slot . depth) = (if pending (pop pending) (loop-finish))
          for node = (car slot)
          when (consp node)
            do (let ((body node)
                     (capture nil)
                     (groups 0))
                 (loop while (and (consp body) (consp (rest body)) (null (cddr body))
                                  (or (eq (first body) :sequence)
                                      (and (not preserve-captures)
                                           (eq (first body) :capture))))
                       do (when (eq (first body) :capture) (setf capture t))
                          (incf groups)
                          (setf body (second body)))
                 (when (> groups 1)
                   ;; Keep one grouping boundary for the surrounding sequence.
                   (setf node (list (if capture :capture :sequence) body)
                         (car slot) node)))
               (when (>= depth +are-compile-group-depth-limit+)
                 (return-from are-collapse-deep-groups nil))
               (let ((next (1+ depth)))
                 (case (first node)
                   ((:repeat :capture) (push (cons (cdr node) next) pending))
                   (:lookaround (push (cons (cddr node) next) pending))
                   ((:sequence :alternate)
                    (loop for children on (rest node)
                          do (push (cons children next) pending))))))
    (let ((result (first root)))
      (if (and (consp result) (member (first result) '(:sequence :alternate)))
          result
          (list :sequence result)))))

#+(and little-endian 64-bit)
(defun are-build-literal-run (tree)
  "Recognize two literal delimiters around a single required ASCII range run."
  ;; Both delimiter edges must be outside the range.  Thus a run cannot
  ;; consume either edge, and its maximal extent fixes the match for a given
  ;; delimiter occurrence.  Searching the longer delimiter reduces probes;
  ;; the complete delimiter is still checked after the packed anchor hits.
  (when (and (consp tree) (eq (first tree) :sequence))
    (let* ((nodes (rest tree))
           (split (position-if-not #'integerp nodes))
           (group (and split (nth split nodes)))
           (capture (and (consp group) (eq (first group) :capture)))
           (body (if capture (second group) group)))
      (when (and split (plusp split) (consp body))
        (when (and (eq (first body) :sequence) (null (cddr body)))
          (setf body (second body)))
        (when (and (consp body) (eq (first body) :repeat)
                   (eql (third body) 1) (null (fourth body)))
          (let* ((atom (second body))
                 (prefix (subseq nodes 0 split))
                 (suffix (nthcdr (1+ split) nodes))
                 (assertion (and (null (cdr suffix)) (consp (first suffix))
                                 (eq (first (first suffix)) :lookaround)
                                 (eq (second (first suffix)) :ahead))))
            (when assertion
              (let ((look (third (first suffix))))
                (setf suffix (when (and (consp look) (eq (first look) :sequence))
                               (rest look)))))
            (multiple-value-bind (low high)
                (cond ((integerp atom) (are-fixed-atom-range atom))
                      ((and (consp atom) (eq (first atom) :class)
                            (null (second atom)) (= (length (third atom)) 1))
                       (let ((range (svref (third atom) 0)))
                         (values (car range) (cdr range)))))
              (when (and low (< high 128) suffix
                         (every (lambda (code) (typep code '(integer 0 127))) prefix)
                         (every (lambda (code) (typep code '(integer 0 127))) suffix)
                         (not (<= low (car (last prefix)) high))
                         (not (<= low (first suffix) high)))
                (let* ((suffix-anchor (> (length suffix) (length prefix)))
                       (anchor (if suffix-anchor suffix prefix))
                       (width (min 8 (length anchor)))
                       (prefix-str (map 'simple-base-string #'code-char prefix))
                       (suffix-str (map 'simple-base-string #'code-char suffix))
                       (anchor-str (if suffix-anchor suffix-str prefix-str))
                       (anchor-start (- (length anchor-str) width)))
                  (make-are-literal-run
                   :prefix prefix-str
                   :suffix suffix-str
                   :anchor (loop for code in (last anchor width)
                                 for shift from 0 by 8 sum (ash code shift))
                   :anchor-width width
                   :anchor-plan
                   #+(and sbcl little-endian 64-bit)
                   (when (<= 2 width 8)
                     (make-are-short-literal anchor-str anchor-start (+ anchor-start width)))
                   #-(and sbcl little-endian 64-bit) nil
                   :low low :high high
                   :suffix-anchor suffix-anchor :capture capture :assertion assertion))))))))))

(defun are-compile-nfa (pattern ignore-case &optional capture-p wide-p mandatory-capture-p)
  "Compile a pattern into a reusable NFA, or return NIL for fallback.
Small state sets fit in registers. WIDE-P allows larger programs."
  (unless (typep pattern 'simple-string)
    (return-from are-compile-nfa nil))
  (multiple-value-bind (start syntax fold newline-stop newline-anchor expanded)
      (are-prefix pattern ignore-case)
    (unless (member syntax '(:advanced :extended :basic))
      (return-from are-compile-nfa nil))
    (multiple-value-bind (tree has-lookarounds diagnostic depth)
        (are-parse-regular pattern start syntax fold newline-stop newline-anchor nil expanded)
      (declare (ignore diagnostic))
      (when (and tree (> depth +are-compile-group-depth-limit+))
        ;; Keep recursive compiler passes bounded for trees with choices.
        (setf tree (are-collapse-deep-groups tree nil)))
      (when (and tree (or (not mandatory-capture-p) (are-nfa-first-capture-mandatory-p tree)))
        (let ((literal-run #+(and little-endian 64-bit)
                           (unless fold (are-build-literal-run tree))
                           #-(and little-endian 64-bit) nil))
          (if has-lookarounds
              (multiple-value-bind (resolved lookarounds valid) (are-prepare-lookarounds tree fold wide-p)
                (when valid (are-build-nfa resolved fold capture-p lookarounds wide-p t literal-run)))
              (are-build-nfa tree fold capture-p nil wide-p t literal-run)))))))

(defun are-nfa-character-alternation (branches fold)
  "Compile alternatives of literals and positive bracket classes to one atom."
  (flet ((character-node (branch)
           (if (and (consp branch) (eq (first branch) :sequence)
                    (consp (rest branch)) (null (cddr branch)))
               (second branch)
               branch))
         (literal-p (node)
           (typep node '(integer 0 (#.char-code-limit)))))
    (let ((first (character-node (first branches)))
          (second (character-node (second branches))))
      (when (and (null (cddr branches)) (literal-p first) (literal-p second))
        (cond ((= first second) (return-from are-nfa-character-alternation first))
              ((and (< first 128) (< second 128))
               (return-from are-nfa-character-alternation
                 (are-pack-bracket first second t 0)))))
      (let ((ranges nil)
            (merged nil))
        (dolist (branch branches)
          (let ((node (character-node branch)))
            (cond ((literal-p node) (push (cons node node) ranges))
                  ((and (consp node) (eq (first node) :class) (null (second node)))
                   (loop for range across (third node)
                         do (push range ranges)))
                  (t (return-from are-nfa-character-alternation nil)))))
        ;; The parsed ranges can be shared across repeated instances of the
        ;; same class. Use fresh pairs when extending overlapping intervals.
        (dolist (range (sort ranges #'< :key #'car))
          (if (and merged (<= (car range) (1+ (cdar merged))))
              (setf (cdar merged) (max (cdr range) (cdar merged)))
              (push (cons (car range) (cdr range)) merged)))
        (when (and merged (null (rest merged)) (< (cdar merged) 128))
          (return-from are-nfa-character-alternation
            (are-pack-bracket (caar merged) (cdar merged) nil (if fold (ash 1 17) 0))))
        (values +are-nfa-class+ (list nil (coerce merged 'simple-vector)))))))

;; Splits only exist while compiling. Runtime masks index consuming,
;; assertion, and accepting states, so splits need no bits of their own.
(defstruct (are-nfa-split-node (:constructor make-are-nfa-split-node (left &optional right)))
  left right
  (visited 0 :type fixnum))

(defun are-nfa-minimum-width (node)
  (cond ((integerp node) 1)
        ((keywordp node) 0)
        (t (ecase (first node)
             (:class 1)
             (:lookaround 0)
             (:capture (are-nfa-minimum-width (second node)))
             (:sequence (loop for child in (rest node) sum (are-nfa-minimum-width child)))
             (:alternate (loop for child in (rest node) minimize (are-nfa-minimum-width child)))
             (:repeat (let ((minimum (third node)))
                        (if (zerop minimum)
                            0
                            (* minimum (are-nfa-minimum-width (second node))))))))))

(defun are-nfa-maximum-width (node)
  "Return a finite character bound, or NIL when the width is unknown."
  (cond ((integerp node) 1)
        ((keywordp node) 0)
        ((consp node)
         (case (first node)
           (:class 1)
           (:lookaround 0)
           (:capture (are-nfa-maximum-width (second node)))
           (:sequence
            (loop for child in (rest node)
                  for width = (are-nfa-maximum-width child)
                  unless width return nil
                    sum width))
           (:alternate
            (loop for child in (rest node)
                  for width = (are-nfa-maximum-width child)
                  unless width return nil
                    maximize width))
           (:repeat
            (let ((maximum (fourth node)))
              (if (eql maximum 0)
                  0
                  (let ((width (are-nfa-maximum-width (second node))))
                    (cond ((eql width 0) 0)
                          ((and width maximum) (* width maximum)))))))))))

(defun are-tree-leading-literal-prefix (tree)
  "Return a mandatory literal prefix of length >= 2 starting at offset 0 of TREE
(ignoring leading zero-width assertions and capture wrappers), or NIL."
  (let ((codes nil))
    (labels ((collect (node)
               (cond
                 ((typep node '(integer 0 (#.char-code-limit)))
                  (push node codes) t)
                 ((keywordp node) t)
                 ((atom node) nil)
                 (t (case (first node)
                      (:capture (collect (second node)))
                      (:sequence
                       (loop for child in (rest node)
                             always (collect child)))
                      (otherwise nil))))))
      (collect tree))
    (when (>= (length codes) 2)
      (let* ((ordered (nreverse codes))
             (n (length ordered))
             (ascii-p (every (lambda (c) (< c 128)) ordered))
             (s (make-string n :element-type (if ascii-p 'base-char 'character))))
        (loop for c in ordered for i from 0 do (setf (char s i) (code-char c)))
        s))))

(defun are-tree-required-literal (node)
  "Return the longest mandatory literal string that every match of NODE must contain,
plus whether NODE matches that exact literal string and nothing else.
Breaks length ties by preferring the rarest character (lowest frequency rank)."
  (labels ((min-rank (s)
             (loop for i below (length s)
                   minimize (are-char-freq-rank (char s i) nil)))
           (pick (a b)
             (cond ((null a) b)
                   ((null b) a)
                   ((> (length b) (length a)) b)
                   ((> (length a) (length b)) a)
                   ((< (min-rank b) (min-rank a)) b)
                   (t a))))
    (cond
      ((typep node '(integer 0 (#.char-code-limit)))
       (values (coerce (string (code-char node)) 'simple-string) t))
      ((atom node) (values nil nil))
      (t
       (case (first node)
         (:capture (are-tree-required-literal (second node)))
         (:repeat
          (destructuring-bind (body minimum maximum preference) (rest node)
            (declare (ignore preference))
            (if (or (null minimum) (zerop minimum))
                (values nil nil)
                (multiple-value-bind (lit exact) (are-tree-required-literal body)
                  (if (and exact lit (<= (length lit) 32))
                      (let* ((copies (min minimum (floor 32 (length lit))))
                             (out (if (= copies 1)
                                      lit
                                      (let ((buf (make-string (* copies (length lit))
                                                              :element-type (array-element-type lit))))
                                        (dotimes (i copies buf)
                                          (replace buf lit :start1 (* i (length lit))))))))
                        (values (coerce out 'simple-string)
                                (and (eql minimum maximum) (= copies minimum))))
                      (values lit nil))))))
         (:sequence
          (let ((best nil)
                (run nil)
                (all-exact t))
            (flet ((flush ()
                     (when run
                       (let* ((parts (nreverse run))
                              (total (loop for p in parts sum (length p)))
                              (buf (if (null (rest parts))
                                       (first parts)
                                       (let ((s (make-string total :element-type 'character))
                                             (pos 0))
                                         (dolist (p parts)
                                           (replace s p :start1 pos)
                                           (incf pos (length p)))
                                         (if (every (lambda (c) (typep c 'base-char)) s)
                                             (coerce s 'simple-base-string)
                                             s)))))
                         (setf best (pick best buf)
                               run nil)))))
              (dolist (child (rest node))
                (multiple-value-bind (lit exact) (are-tree-required-literal child)
                  (if (and exact lit)
                      (push lit run)
                      (progn
                        (setf all-exact nil)
                        (flush)
                        (when lit (setf best (pick best lit)))))))
              (flush)
              (values best (and all-exact (not (null best)))))))
         (otherwise (values nil nil)))))))

(defun are-build-wide-nfa (states count entry fold tree capture-p lookarounds)
  ;; Give each reachable split an index after the consuming and assertion
  ;; states. VISITED is unused here because no fixnum closure was computed.
  (let ((splits (make-array 16 :adjustable t :fill-pointer 0)))
    (flet ((index (target)
             (etypecase target
               (fixnum target)
               (are-nfa-split-node
                (let ((id (are-nfa-split-node-visited target)))
                  (if (plusp id)
                      id
                      (setf (are-nfa-split-node-visited target)
                            (+ count (vector-push-extend target splits)))))))))
      (let ((start (index entry)))
        (loop for id from 1 below count do (index (second (aref states id))))
        (loop for cursor from 0
              while (< cursor (length splits))
              do (let ((split (aref splits cursor)))
                   (index (are-nfa-split-node-left split))
                   (index (are-nfa-split-node-right split))))
        (let* ((size (+ count (length splits)))
               (atoms (make-array size :element-type '(unsigned-byte 32) :initial-element 0))
               (next (make-array size :element-type 'fixnum :initial-element 0))
               (other (make-array size :element-type 'fixnum :initial-element -1))
               (classes (make-array size :initial-element nil)))
          (loop for id from 1 below count
                for (code target data) = (aref states id)
                do (setf (aref atoms id) code
                         (aref next id) (index target)
                         (svref classes id) data))
          (loop for split across splits
                for id from count
                do (setf (aref next id) (index (are-nfa-split-node-left split))
                         (aref other id) (index (are-nfa-split-node-right split))))
          (multiple-value-bind (prefix suffix)
              (if (are-nfa-first-capture tree) (are-nfa-capture-trim tree) (values 0 0))
            (let* ((simple-span (and (typep prefix 'fixnum) (typep suffix 'fixnum)))
                   (plan (when (and capture-p (not simple-span))
                           (are-compile-capture-plan tree fold t)))
                   (extractable (or simple-span (not (null plan))))
                   (req (values (are-tree-required-literal tree)))
                   (req-window (when (and req (not lookarounds))
                                 (are-tree-req-window tree req))))
              (when (and capture-p (not extractable))
                (return-from are-build-wide-nfa nil))
              (multiple-value-bind (leading-range second-range)
                  (if (or lookarounds req-window)
                      (values nil nil)
                      (are-wide-nfa-leading-ranges start atoms next other classes fold))
                (make-are-wide-nfa :entry start :atoms atoms :next next :other other
                                   :classes classes :fold fold
                                   :required-literal req
                                   :req-window req-window
                                   :leading-range leading-range
                                   :second-range second-range
                                   :lookarounds lookarounds
                                   :extractable-p extractable :capture-plan plan
                                   :capture-frontier-size (if plan (are-wide-capture-frontier-size plan) 0)
                                   :minimum-width (are-nfa-minimum-width tree)
                                   :span-prefix (if simple-span prefix 0)
                                   :span-suffix (if simple-span suffix 0)
                                   :shorter-p (eq (are-nfa-preference tree) :shorter))))))))))

(defun are-tree-max-width (node)
  "Return the exact maximum character width of NODE, or NIL if unbounded."
  (cond
    ((typep node '(unsigned-byte 32)) 1)
    ((null node) 0)
    ((member node '(:bos :bol :eos :eol :word-start :word-end :word-boundary :non-word-boundary)) 0)
    ((atom node) nil)
    (t
     (case (first node)
       (:class 1)
       (:capture (are-tree-max-width (second node)))
       (:sequence
        (let ((total 0))
          (dolist (child (rest node) total)
            (let ((w (are-tree-max-width child)))
              (unless w (return nil))
              (incf total w)))))
       (:alternate
        (if (rest node)
            (let ((best 0))
              (dolist (child (rest node) best)
                (let ((w (are-tree-max-width child)))
                  (unless w (return nil))
                  (when (> w best) (setf best w)))))
            0))
       (:repeat
        (destructuring-bind (body min max pref) (rest node)
          (declare (ignore min pref))
          (when max
            (let ((w (are-tree-max-width body)))
              (when w (* max w))))))
       (otherwise nil)))))

(defun are-tree-single-atom-repeat (node)
  "If NODE is an unbounded repeat of a single fixed atom (>= +are-dot+), return that atom."
  (when (and (consp node) (eq (first node) :repeat))
    (destructuring-bind (body min max pref) (rest node)
      (declare (ignore min pref))
      (when (and (null max) (typep body '(unsigned-byte 32)) (>= body +are-dot+))
        body))))

(defun are-tree-bounded-or-one-atom-window (nodes)
  "Analyze a list of sequence NODES (in order from anchor outward).
Returns (HEAD-MAX UNBOUNDED-ATOM TAIL-MAX) where HEAD-MAX is the max width
nearest the anchor, UNBOUNDED-ATOM (or NIL) is a single unbounded fixed-atom
repeat, and TAIL-MAX is the max width beyond that repeat; or NIL if unsupported."
  (let ((head-max 0)
        (unbounded nil)
        (tail-max 0))
    (dolist (n nodes (list head-max unbounded tail-max))
      (let ((w (are-tree-max-width n)))
        (cond
          (w (if unbounded (incf tail-max w) (incf head-max w)))
          ((null unbounded)
           (let ((atom (are-tree-single-atom-repeat n)))
             (unless atom (return nil))
             (setf unbounded atom)))
          (t (return nil)))))))

(defun are-tree-req-window (tree req)
  "If TREE is a sequence containing REQ as an exact literal run with bounded
(or single-atom-unbounded) prefix and suffix, return (PREFIX-SPEC SUFFIX-SPEC)."
  (when (and req (plusp (length req)))
    (let ((unwrapped (are-nfa-unwrap-singleton-sequences tree)))
      (when (and (consp unwrapped) (eq (first unwrapped) :sequence))
        (let* ((nodes (rest unwrapped))
               (rlen (length req))
               (len (length nodes)))
          (loop for i from 0 to (- len rlen)
                when (loop for j below rlen
                           for n = (nth (+ i j) nodes)
                           always (eql n (char-code (char req j))))
                  do (let* ((prefix-nodes (reverse (subseq nodes 0 i)))
                            (suffix-nodes (subseq nodes (+ i rlen)))
                            (pre-spec (are-tree-bounded-or-one-atom-window prefix-nodes))
                            (suf-spec (are-tree-bounded-or-one-atom-window suffix-nodes)))
                       (when (and pre-spec suf-spec)
                         (return (cons pre-spec suf-spec))))))))))

(defun are-wide-state-positive-ascii-range (atom class)
  "If a wide NFA state accepts a single positive ASCII range [LO, HI], return (LO . HI)."
  (cond
    ((= atom +are-nfa-class+)
     (destructuring-bind (negation ranges) class
       (when (and (not negation) (= (length ranges) 1))
         (let* ((r (svref ranges 0))
                (lo (car r))
                (hi (cdr r)))
           (when (and (<= 0 lo hi 127) (> (- hi lo) 1))
             (cons lo hi))))))
    ((and (logtest +are-packed-bracket+ atom) (not (logbitp 14 atom)) (not (logbitp 15 atom)))
     (let ((lo (ldb (byte 7 0) atom))
           (hi (ldb (byte 7 7) atom)))
       (when (> (- hi lo) 1) (cons lo hi))))))

(defun are-wide-nfa-leading-ranges (entry atoms next other classes fold)
  "If the epsilon closure of ENTRY has a unique consuming state matching a positive
ASCII range, return (VALUES FIRST-RANGE SECOND-RANGE)."
  (when fold (return-from are-wide-nfa-leading-ranges (values nil nil)))
  (let* ((size (length atoms))
         (visited (make-array size :element-type 'bit :initial-element 0))
         (stack (list entry))
         (first-id nil))
    (loop for id = (if stack (pop stack) (loop-finish))
          when (zerop (sbit visited id))
            do (setf (sbit visited id) 1)
               (let ((branch (aref other id))
                     (atom (aref atoms id)))
                 (cond
                   ((zerop id) (return-from are-wide-nfa-leading-ranges (values nil nil)))
                   ((>= branch 0)
                    (push (aref next id) stack)
                    (push branch stack))
                   ((or (<= +are-nfa-bos+ atom +are-nfa-eol+)
                        (<= +are-nfa-word-start+ atom +are-nfa-lookaround+))
                    (return-from are-wide-nfa-leading-ranges (values nil nil)))
                   (t
                    (when first-id
                      (return-from are-wide-nfa-leading-ranges (values nil nil)))
                    (setf first-id id)))))
    (when first-id
      (let ((r1 (are-wide-state-positive-ascii-range (aref atoms first-id) (svref classes first-id))))
        (when r1
          ;; Check if first-id transitions to a unique second positive ASCII range.
          (let ((nxt (aref next first-id))
                (r2 nil))
            (when (and (plusp nxt) (< (aref other nxt) 0))
              (setf r2 (are-wide-state-positive-ascii-range (aref atoms nxt) (svref classes nxt))))
            (values r1 r2)))))))

(defun are-nfa-initial-range (initial atoms classes)
  "Recognize a mandatory leading positive range wider than two characters."
  (when (and (> initial 1) (zerop (logand initial (1- initial))))
    (let* ((index (1- (integer-length initial)))
           (atom (aref atoms index)))
      (cond ((= atom +are-nfa-class+)
             (destructuring-bind (negation ranges) (svref classes index)
               (when (and (not negation) (= (length ranges) 1))
                 (let ((range (svref ranges 0)))
                   (when (> (- (cdr range) (car range)) 1) range)))))
            ((and (logtest +are-packed-bracket+ atom) (not (logbitp 14 atom))
                  (not (logbitp 15 atom)))
             (let ((low (ldb (byte 7 0) atom))
                   (high (ldb (byte 7 7) atom)))
               (when (> (- high low) 1) (cons low high))))))))

(defun are-tree-requires-anchor-p (node anchor)
  "True when every main match must pass the absolute boundary ANCHOR."
  (or (eq node anchor)
      (and (consp node)
           (case (first node)
             (:capture (are-tree-requires-anchor-p (second node) anchor))
             (:repeat (and (plusp (third node))
                           (are-tree-requires-anchor-p (second node) anchor)))
             (:sequence
              (some (lambda (child) (are-tree-requires-anchor-p child anchor)) (rest node)))
             (:alternate
              (every (lambda (child) (are-tree-requires-anchor-p child anchor)) (rest node)))))))

(defun are-nfa-build-run (tree absolute-span)
  ;; Admit one consuming repeat. Allow boundary assertions only when the
  ;; caller has proven that the match spans the entire string.
  (let ((run nil))
    (labels ((visit (node)
               (cond ((eq node :bos)
                      (when (or (not absolute-span) run)
                        (return-from are-nfa-build-run nil)))
                     ((eq node :eos)
                      (unless (and absolute-span run)
                        (return-from are-nfa-build-run nil)))
                     ((consp node)
                      (case (first node)
                        (:sequence (mapc #'visit (rest node)))
                        (:capture (visit (second node)))
                        (:repeat
                         (let ((atom (second node)))
                           (unless (and (not run)
                                        (or (integerp atom)
                                            (and (consp atom) (eq (first atom) :class))))
                             (return-from are-nfa-build-run nil))
                           (setf run (rest node))))
                        (otherwise (return-from are-nfa-build-run nil))))
                     (t (return-from are-nfa-build-run nil)))))
      (visit tree)
      run)))

(defun are-nfa-build-paired-run (tree)
  ;; An absolutely anchored repeat of either literal pair followed by one
  ;; literal can be checked directly without state-set traversal.
  (when (and (consp tree) (eq (first tree) :sequence) (= (length tree) 5))
    (destructuring-bind (sequence start repeat suffix end) tree
      (declare (ignore sequence))
      (when (and (eq start :bos) (eq end :eos)
                 (typep suffix '(integer 0 (#.char-code-limit)))
                 (consp repeat) (eq (first repeat) :repeat))
        (let ((body (are-nfa-unwrap-singleton-sequences (second repeat))))
          (when (and (consp body) (eq (first body) :alternate) (= (length body) 3))
            (destructuring-bind (alternate left right) body
              (declare (ignore alternate))
              (when (and (every (lambda (branch)
                                  (and (consp branch) (eq (first branch) :sequence)
                                       (= (length branch) 3)
                                       (every (lambda (atom) (typep atom '(integer 0 (#.char-code-limit))))
                                              (rest branch))))
                                (rest body)))
                (vector (second left) (third left) (second right) (third right)
                        suffix (third repeat) (fourth repeat))))))))))

(defun are-run-excludes-code-p (run code)
  (let ((atom (first run)))
    (not (if (integerp atom)
             (are-fixed-atom-p atom code)
             (are-nfa-class-p (rest atom) code nil)))))

(defun are-delimited-run (node)
  ;; Any capture must enclose the entire run. An empty sibling capture
  ;; can have a different span even though it consumes no characters.
  (loop with captures = 0
        do (unless (consp node) (return nil))
           (case (first node)
             (:capture (incf captures) (setf node (second node)))
             (:sequence
              (unless (and (cdr node) (null (cddr node))) (return nil))
              (setf node (second node)))
             (:repeat (return (values (are-nfa-build-run node nil) captures)))
             (otherwise (return nil)))))

(defstruct are-delimited-plan
  (delimiter #\Space :type character :read-only t)
  (before nil :read-only t)
  (after nil :read-only t)
  (left-captures 0 :type fixnum :read-only t)
  (right-captures 0 :type fixnum :read-only t))

(defun are-build-delimited-runs (tree)
  ;; Neither run can consume the delimiter. With both anchors there is
  ;; only one split, so each capture is exactly one of the two runs.
  (when (and (consp tree) (eq (first tree) :sequence) (= (length tree) 6))
    (destructuring-bind (sequence start left delimiter right end) tree
      (declare (ignore sequence))
      (when (and (eq start :bos) (eq end :eos)
                 (typep delimiter '(integer 0 (#.char-code-limit))))
        (multiple-value-bind (before left-captures) (are-delimited-run left)
          (when (and before (are-run-excludes-code-p before delimiter))
            (multiple-value-bind (after right-captures) (are-delimited-run right)
              (when (and after (are-run-excludes-code-p after delimiter))
                (make-are-delimited-plan
                 :delimiter (code-char delimiter) :before before :after after
                 :left-captures left-captures :right-captures right-captures)))))))))

(declaim (ftype function are-nfa-class-p are-nfa-leading-literal))

(defun are-nfa-build-ascii-accept (atoms classes assertions count fold)
  "Precompute for each ASCII code 0..127 the bitmask of consuming states that accept it."
  (declare (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type simple-vector classes)
           (type (integer 0 #.most-positive-fixnum) assertions)
           (type fixnum count)
           (optimize (speed 3) (safety 0)))
  (let ((table (make-array 128 :element-type 'fixnum :initial-element 0)))
    (flet ((or-mask (lo64 hi64 bit)
             (declare (type (unsigned-byte 64) lo64 hi64)
                      (type (integer 0 #.most-positive-fixnum) bit))
             (cond
               ((= lo64 #xffffffffffffffff)
                (loop for c of-type fixnum from 0 below 64
                      do (setf (aref table c) (logior (aref table c) bit))))
               ((plusp lo64)
                (if (> (logcount lo64) 24)
                    (loop for c of-type fixnum from 0 below 64
                          when (logbitp c lo64)
                            do (setf (aref table c) (logior (aref table c) bit)))
                    (loop while (plusp lo64)
                          do (let ((c (are-mask-ctz64 lo64)))
                               (declare (type fixnum c))
                               (setf (aref table c) (logior (aref table c) bit)
                                     lo64 (logand lo64 (1- lo64))))))))
             (cond
               ((= hi64 #xffffffffffffffff)
                (loop for c of-type fixnum from 64 below 128
                      do (setf (aref table c) (logior (aref table c) bit))))
               ((plusp hi64)
                (if (> (logcount hi64) 24)
                    (loop for i of-type fixnum from 0 below 64
                          when (logbitp i hi64)
                            do (let ((c (the fixnum (+ i 64))))
                                 (setf (aref table c) (logior (aref table c) bit))))
                    (loop while (plusp hi64)
                          do (let ((c (the fixnum (+ 64 (are-mask-ctz64 hi64)))))
                               (declare (type fixnum c))
                               (setf (aref table c) (logior (aref table c) bit)
                                     hi64 (logand hi64 (1- hi64)))))))))
           (range-masks (lo hi)
             (declare (type (integer 0 127) lo hi))
             (let ((lo64 0) (hi64 0))
               (declare (type (unsigned-byte 64) lo64 hi64))
               (when (< lo 64)
                 (let ((e (min hi 63)))
                   (setf lo64 (dpb -1 (byte (the (integer 1 64) (1+ (- e lo))) lo) 0))))
               (when (>= hi 64)
                 (let ((s (max lo 64)))
                   (setf hi64 (dpb -1 (byte (the (integer 1 64) (1+ (- hi s))) (- s 64)) 0))))
               (values lo64 hi64))))
      (declare (inline or-mask range-masks))
      (loop for index of-type fixnum from 1 below count
            unless (logbitp index assertions)
              do (let ((atom (aref atoms index))
                       (bit (ash 1 index)))
                   (declare (type (unsigned-byte 32) atom)
                            (type (integer 0 #.most-positive-fixnum) bit))
                   (cond
                     ((< atom 128)
                      (if fold
                          (cond ((<= 65 atom 90) nil)
                                ((<= 97 atom 122)
                                 (let ((upper (the fixnum (- atom 32))))
                                   (setf (aref table atom) (logior (aref table atom) bit)
                                         (aref table upper) (logior (aref table upper) bit))))
                                (t
                                 (setf (aref table atom) (logior (aref table atom) bit))))
                          (setf (aref table atom) (logior (aref table atom) bit))))
                     ((< atom char-code-limit)
                      nil)
                     ((= atom +are-nfa-class+)
                      (let* ((class (svref classes index))
                             (negation (car class))
                             (ranges (the simple-vector (cadr class)))
                             (lo64 0)
                             (hi64 0))
                        (declare (type (unsigned-byte 64) lo64 hi64))
                        (loop for range across ranges
                              for rlo of-type (unsigned-byte 32) = (car range)
                              for rhi of-type (unsigned-byte 32) = (cdr range)
                              when (< rlo 128)
                                do (multiple-value-bind (lm hm)
                                       (range-masks rlo (min rhi 127))
                                     (setf lo64 (logior lo64 lm)
                                           hi64 (logior hi64 hm))))
                        (when fold
                          (let ((letters (logior (ldb (byte 26 1) hi64)
                                                 (ldb (byte 26 33) hi64))))
                            (setf hi64 (logior hi64 (ash letters 1) (ash letters 33)))))
                        (case negation
                          (:negated
                           (setf lo64 (logandc2 #xffffffffffffffff lo64)
                                 hi64 (logandc2 #xffffffffffffffff hi64)))
                          (:except-newline
                           (setf lo64 (logandc2 #xfffffffffffffbff lo64)
                                 hi64 (logandc2 #xffffffffffffffff hi64))))
                        (or-mask lo64 hi64 bit)))
                     ((= atom +are-dot+)
                      (or-mask #xffffffffffffffff #xffffffffffffffff bit))
                     ((= atom +are-non-newline+)
                      (or-mask #xfffffffffffffbff #xffffffffffffffff bit))
                     ((= atom +are-digit+)
                      (or-mask #x03ff000000000000 0 bit))
                     ((= atom +are-non-digit+)
                      (or-mask #xfc00ffffffffffff #xffffffffffffffff bit))
                     ((= atom +are-space+)
                      (or-mask #x0000000100003e00 0 bit))
                     ((= atom +are-non-space+)
                      (or-mask #xfffffffeffffc1ff #xffffffffffffffff bit))
                     ((= atom +are-word+)
                      (or-mask #x03ff000000000000 #x07fffffe87fffffe bit))
                     ((= atom +are-non-word+)
                      (or-mask #xfc00ffffffffffff #xf800000178000001 bit))
                     ((= atom +are-never+)
                      nil)
                     ((and (logbitp 30 atom) (not fold) (not (logbitp 17 atom)))
                      (let ((low (ldb (byte 7 0) atom))
                            (high (ldb (byte 7 7) atom))
                            (lo64 0)
                            (hi64 0))
                        (declare (type (unsigned-byte 64) lo64 hi64))
                        (if (logbitp 14 atom)
                            (progn
                              (if (< low 64)
                                  (setf lo64 (logior lo64 (ash 1 low)))
                                  (setf hi64 (logior hi64 (ash 1 (- low 64)))))
                              (if (< high 64)
                                  (setf lo64 (logior lo64 (ash 1 high)))
                                  (setf hi64 (logior hi64 (ash 1 (- high 64))))))
                            (multiple-value-setq (lo64 hi64) (range-masks low high)))
                        (when (logbitp 15 atom)
                          (setf lo64 (logandc2 (if (logbitp 16 atom)
                                                   #xfffffffffffffbff
                                                   #xffffffffffffffff)
                                               lo64)
                                hi64 (logandc2 #xffffffffffffffff hi64)))
                        (or-mask lo64 hi64 bit)))
                     (t
                      (dotimes (code 128)
                        (let ((folded (if (and fold (<= 65 code 90)) (+ code 32) code)))
                          (when (are-fixed-atom-p atom folded)
                            (setf (aref table code) (logior (aref table code) bit))))))))))
    table))

(defun are-compute-leading-bytes (initial atoms classes fold)
  "Collect 3..8 distinct ASCII starting byte codes for multi-byte SIMD seeking."
  (declare (type (integer 0 #.most-positive-fixnum) initial)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type simple-vector classes))
  (when (and (plusp initial) (not (logbitp 0 initial)))
    (let ((codes nil)
          (count 0))
      (flet ((include-code (code)
               (when (or (< code 0) (>= code 128))
                 (return-from are-compute-leading-bytes nil))
               (when (and fold (<= 65 code 90)) (incf code 32))
               (unless (member code codes)
                 (when (= count 8) (return-from are-compute-leading-bytes nil))
                 (push code codes)
                 (incf count))
               (when (and fold (<= 97 code 122))
                 (let ((upper (- code 32)))
                   (unless (member upper codes)
                     (when (= count 8) (return-from are-compute-leading-bytes nil))
                     (push upper codes)
                     (incf count))))))
        (loop for bits = initial then (logand bits (1- bits))
              for index = (if (plusp bits) (1- (integer-length (logand bits (- bits)))) (loop-finish))
              for code = (aref atoms index)
              do (cond
                   ((= code +are-nfa-class+)
                    (destructuring-bind (negation ranges) (svref classes index)
                      (when negation (return-from are-compute-leading-bytes nil))
                      (loop for (low . high) across ranges
                            do (when (or (>= high 128) (> (- high low) 7))
                                 (return-from are-compute-leading-bytes nil))
                               (loop for c from low to high do (include-code c)))))
                   ((logtest +are-packed-bracket+ code)
                    (when (logbitp 15 code) (return-from are-compute-leading-bytes nil))
                    (let ((low (ldb (byte 7 0) code))
                          (high (ldb (byte 7 7) code)))
                      (if (logbitp 14 code)
                          (progn (include-code low) (include-code high))
                          (progn
                            (when (> (- high low) 7) (return-from are-compute-leading-bytes nil))
                            (loop for c from low to high do (include-code c))))))
                   ((< code 128) (include-code code))
                   (t (return-from are-compute-leading-bytes nil)))))
      (when (<= 3 count 8)
        (let ((vec (make-array 8 :element-type '(unsigned-byte 8)
                                 :initial-element (first codes))))
          (loop for c in codes
                for i from 0
                do (setf (aref vec i) c))
          vec)))))

(defun are-make-literal-pair (lit fold)
  "Precompute a rare-pair probe vector #(pos0 c0 c1 delta) for unfolded ASCII LIT of length >= 2."
  (when (and (not fold) (>= (length lit) 2)
             (every (lambda (c) (< (char-code c) 128)) lit))
    (multiple-value-bind (p0 p1) (are-literal-rare-pair lit 0 (length lit) nil)
      (when (> p0 p1) (rotatef p0 p1))
      (vector p0
              (char-code (char lit p0))
              (char-code (char lit p1))
              (- p1 p0)))))

(defun are-find-literal-with-pair (text pos end lit lit-len pair)
  "Find the first exact occurrence of unfolded ASCII LIT in simple-base-string TEXT[POS, END)
using precomputed rare-pair probe vector PAIR."
  (declare (type simple-base-string text) (type simple-string lit)
           (type fixnum pos end lit-len) (type simple-vector pair)
           (optimize (speed 3) (safety 0)))
  (let ((last-start (the fixnum (- end lit-len)))
        (p0 (the fixnum (svref pair 0)))
        (c0 (the (unsigned-byte 8) (svref pair 1)))
        (c1 (the (unsigned-byte 8) (svref pair 2)))
        (delta (the fixnum (svref pair 3)))
        (probe *are-vector-probe-pair*))
    (declare (type fixnum last-start p0 delta))
    (when (> pos last-start) (return-from are-find-literal-with-pair nil))
    (if (and probe (>= (the fixnum (- last-start pos)) 32))
        (let ((pair-end (the fixnum (+ last-start p0 1))))
          (declare (type fixnum pair-end))
          (flet ((check-cand (cand)
                   (declare (type fixnum cand))
                   (loop for k of-type fixnum from 0 below lit-len
                         always (= (char-code (char text (the fixnum (+ cand k))))
                                   (char-code (char lit k))))))
            (declare (inline check-cand))
            (let ((cur (the fixnum (+ pos p0))))
              (declare (type fixnum cur))
              (loop while (< cur pair-end)
                    do (multiple-value-bind (hit rest)
                           (if (>= (the fixnum (- pair-end cur)) 32)
                               (funcall (the function probe) text cur pair-end c0 c1 delta nil nil)
                               (values nil cur))
                         (cond
                           (hit
                            (let* ((hit-pos (the fixnum hit))
                                   (cand (the fixnum (- hit-pos p0))))
                              (declare (type fixnum hit-pos cand))
                              (when (check-cand cand)
                                (return-from are-find-literal-with-pair cand))
                              (setf cur (the fixnum (1+ hit-pos)))))
                           (t
                            (loop for i of-type fixnum from (the fixnum rest) below pair-end
                                  when (and (= (char-code (char text i)) c0)
                                            (= (char-code (char text (the fixnum (+ i delta)))) c1)
                                            (check-cand (the fixnum (- i p0))))
                                    do (return-from are-find-literal-with-pair (the fixnum (- i p0))))
                            (return-from are-find-literal-with-pair nil))))))))
        (loop for cand of-type fixnum from pos to last-start
              when (and (= (char-code (char text (the fixnum (+ cand p0)))) c0)
                        (= (char-code (char text (the fixnum (+ cand p0 delta)))) c1)
                        (loop for k of-type fixnum from 0 below lit-len
                              always (= (char-code (char text (the fixnum (+ cand k))))
                                        (char-code (char lit k)))))
                return cand))))

(defun are-tree-literal-anchor (tree fold)
  "Build an interior/suffix literal anchor plan for a lookaround-free sequence."
  (let ((node tree))
    (loop while (and (consp node)
                     (or (eq (first node) :capture)
                         (and (eq (first node) :sequence)
                              (consp (rest node)) (null (cddr node)))))
          do (setf node (second node)))
    (when (and (consp node) (eq (first node) :sequence))
      (let* ((items (coerce (rest node) 'simple-vector))
             (len (length items))
             (best-score 0)
             (best-start -1)
             (best-end -1)
             (best-lit nil))
        (flet ((score-lit (lit)
                 (let ((n (length lit)))
                   (+ (* 16 n)
                      (if (= n 1)
                          (let ((c (char lit 0)))
                            (cond ((char= c #\@) 12)
                                  ((find c "!$%#~^&=?:;/-.") 8)
                                  (t 0)))
                          0)))))
          (let ((i 0))
            (loop while (< i len)
                  do (if (typep (svref items i) '(integer 0 (#.char-code-limit)))
                         (let ((start i))
                           (loop while (and (< i len)
                                            (typep (svref items i) '(integer 0 (#.char-code-limit))))
                                 do (incf i))
                           (let* ((count (- i start))
                                  (buf (make-string count :element-type 'character)))
                             (loop for j below count
                                   do (setf (char buf j) (code-char (svref items (+ start j)))))
                             (let* ((lit (if (every (lambda (c) (typep c 'base-char)) buf)
                                             (coerce buf 'simple-base-string)
                                             buf))
                                    (sc (score-lit lit)))
                               (when (> sc best-score)
                                 (setf best-score sc best-start start best-end i best-lit lit)))))
                         (incf i)))))
        ;; Only use an interior/suffix anchor when there is a non-empty prefix
        ;; (or a multi-char literal with a suffix) and not the entire pattern.
        (when (and best-lit
                   (or (plusp best-start) (< best-end len))
                   (or (plusp best-start) (>= (length best-lit) 2)))
          (let* ((prefix-tree (when (plusp best-start)
                                (are-reverse-nfa-tree
                                 (cons :sequence (coerce (subseq items 0 best-start) 'list)))))
                 (suffix-tree (when (< best-end len)
                                (cons :sequence (coerce (subseq items best-end len) 'list))))
                 (rev-prefix (when prefix-tree (are-build-nfa prefix-tree fold nil nil nil nil)))
                 (suffix (when suffix-tree (are-build-nfa suffix-tree fold nil nil nil nil))))
            (when (and (or (null prefix-tree)
                           (and (are-nfa-p rev-prefix)
                                (not (are-nfa-lookarounds rev-prefix))))
                       (or (null suffix-tree)
                           (and (are-nfa-p suffix)
                                (not (are-nfa-lookarounds suffix)))))
              (make-are-literal-anchor :literal best-lit
                                       :pair (are-make-literal-pair best-lit fold)
                                       :rev-prefix rev-prefix
                                       :suffix suffix))))))))

(defun are-tree-alt-triples (tree fold)
  "Extract a 2-branch ASCII triple signature for top-level binary alternations."
  (when fold (return-from are-tree-alt-triples nil))
  (let ((node tree))
    (loop while (and (consp node)
                     (or (eq (first node) :capture)
                         (and (eq (first node) :sequence)
                              (consp (rest node)) (null (cddr node)))))
          do (setf node (second node)))
    (when (and (consp node) (eq (first node) :alternate) (= (length (rest node)) 2))
      (labels ((branch-triple (branch repeat-p)
                 (let ((b branch))
                   (loop while (and (consp b)
                                    (or (eq (first b) :capture)
                                        (and (eq (first b) :sequence)
                                             (consp (rest b)) (null (cddr b)))))
                         do (setf b (second b)))
                   (when (and (consp b) (eq (first b) :sequence))
                     (let ((prefix-max 0)
                           (items (coerce (rest b) 'simple-vector))
                           (len (length (rest b)))
                           (i 0))
                       (loop while (< i len)
                             do (if (typep (svref items i) '(integer 0 127))
                                    (let ((start i))
                                      (loop while (and (< i len)
                                                       (typep (svref items i) '(integer 0 127)))
                                            do (incf i))
                                      (let* ((run-len (- i start))
                                             (pair (if repeat-p
                                                       (loop for index from start
                                                               to (min (- i 3) (+ start (- 16 prefix-max)))
                                                             when (= (svref items index)
                                                                     (svref items (1+ index)))
                                                               return index)
                                                       start)))
                                        (when (and pair (>= run-len 3))
                                          (return-from branch-triple
                                            (values (svref items pair)
                                                    (svref items (1+ pair))
                                                    (svref items (1- i))
                                                    (- i pair 1)
                                                    (+ prefix-max (- pair start)))))
                                        (incf prefix-max run-len)))
                                    (let ((w (are-nfa-maximum-width (svref items i))))
                                      (when (or (null w) (> (+ prefix-max w) 16))
                                        (return-from branch-triple nil))
                                      (incf prefix-max w)
                                      (incf i))))))))
               (collect-triples (repeat-p)
                 (multiple-value-bind (a0 a1 a2 da p1) (branch-triple (second node) repeat-p)
                   (when a0
                     (multiple-value-bind (b0 b1 b2 db p2) (branch-triple (third node) repeat-p)
                       (when b0
                         (vector a0 a1 a2 da b0 b1 b2 db (max p1 p2))))))))
        ;; Two repeated pairs admit one common XOR rejection for SWAR.
        (or (collect-triples t) (collect-triples nil))))))

(defun are-nfa-optimistic-initial (initial next assertions)
  "Epsilon-close INITIAL assuming every zero-width assertion succeeds, then drop assertion bits."
  (declare (type (integer 0 #.most-positive-fixnum) initial assertions)
           (type (simple-array fixnum (*)) next))
  (let ((expanded initial)
        (pending (logand initial assertions))
        (seen 0))
    (loop while (plusp pending)
          do (let* ((bit (logand pending (- pending)))
                    (index (1- (integer-length bit))))
               (setf seen (logior seen bit)
                     expanded (logior expanded (aref next index))
                     pending (logand expanded assertions (lognot seen)))))
    (logandc2 expanded assertions)))

(defun are-tree-strip-assertions (node)
  "Drop zero-width anchor/boundary keywords for sound leading-byte prefilter extraction."
  (cond ((keywordp node) '(:sequence))
        ((atom node) node)
        (t (case (first node)
             (:class node)
             (:capture (list :capture (are-tree-strip-assertions (second node))))
             (:sequence
              (cons :sequence
                    (loop for child in (rest node)
                          unless (keywordp child)
                            collect (are-tree-strip-assertions child))))
             (:alternate (cons :alternate (mapcar #'are-tree-strip-assertions (rest node))))
             (:repeat (destructuring-bind (body min max pref) (rest node)
                        (list :repeat (are-tree-strip-assertions body) min max pref)))
             (otherwise node)))))

(defun are-tree-teddy2 (tree fold &optional small-dfa-p)
  "Build two-byte Teddy tables from mandatory ASCII prefixes.
Each branch has one bit, reused after eight branches. The nibble tables
are duplicated across 128-bit lanes for AVX2 VPSHUFB."
  (labels ((unwrap (node)
             (loop while (and (consp node)
                              (or (eq (first node) :capture)
                                  (and (eq (first node) :sequence) (null (cddr node)))))
                   do (setf node (second node)))
             node)
           (prefix-bytes (node)
             (let ((atom (unwrap node)))
               (cond
                 ((typep atom '(integer 0 127)) (list atom))
                 ((and small-dfa-p (not fold) (consp atom)
                       (eq (first atom) :class) (not (second atom)))
                  (let ((ranges (third atom)))
                    (when (and (loop for (lo . hi) across ranges always (<= 0 lo hi 127))
                               (<= (loop for (lo . hi) across ranges sum (1+ (- hi lo))) 4))
                      (loop for (lo . hi) across ranges
                            append (loop for code from lo to hi collect code))))))))
           (branch-prefix (node)
             (let ((branch (unwrap node)))
               (when (and (consp branch) (eq (first branch) :sequence) (consp (cddr branch)))
                 (let ((first (prefix-bytes (second branch)))
                       (second (prefix-bytes (third branch)))
                       (third (when (consp (cdddr branch))
                                (prefix-bytes (fourth branch)))))
                   (when (and first second) (list first second third))))))
           (mark (lo hi mask code bit)
             (let ((l (logand code 15))
                   (h (ash code -4)))
               (setf (aref lo l) (logior (aref lo l) bit)
                     (aref lo (+ 16 l)) (aref lo l)
                     (aref hi h) (logior (aref hi h) bit)
                     (aref hi (+ 16 h)) (aref hi h))
               (when mask
                 (setf (aref mask code) (logior (aref mask code) bit))))))
    (let* ((node (unwrap tree))
           (head (if (and small-dfa-p (consp node) (eq (first node) :sequence))
                     (unwrap (second node))
                     node))
           (branches (cond
                       ((and (consp head) (eq (first head) :alternate)
                             (<= 2 (length (rest head)) 16))
                        (rest head))
                       (small-dfa-p (list node))))
           (prefixes (mapcar #'branch-prefix branches)))
      (when (and prefixes (every #'identity prefixes))
        (let* ((lo0 (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))
               (hi0 (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))
               (lo1 (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))
               (hi1 (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))
               (m0 (make-array 128 :element-type '(unsigned-byte 8) :initial-element 0))
               (m1 (make-array 128 :element-type '(unsigned-byte 8) :initial-element 0))
               (all-three-p (every #'third prefixes))
               (m2 (when all-three-p
                     (make-array 128 :element-type '(unsigned-byte 8) :initial-element 0)))
               (first-ones 127)
               (first-used 0)
               (second-ones 127)
               (second-used 0))
          (flet ((cases (codes)
                   (if fold
                       (loop for code in codes
                             collect code
                             when (<= 97 code 122) collect (- code 32))
                       codes)))
            (loop for (starts seconds thirds) in prefixes
                  for bucket from 0
                  for bit = (ash 1 (logand bucket 7))
                  do (dolist (code (cases starts))
                       (setf first-ones (logand first-ones code)
                             first-used (logior first-used code))
                       (mark lo0 hi0 m0 code bit))
                     (dolist (code (cases seconds))
                       (setf second-ones (logand second-ones code)
                             second-used (logior second-used code))
                       (mark lo1 hi1 m1 code bit))
                     (when m2
                       (dolist (code (cases thirds))
                         (setf (aref m2 code) (logior (aref m2 code) bit))))))
          ;; The common bits can reject a block before the SWAR probe
          ;; checks individual candidates against the nibble tables.
          ;; Slots 6..8 hold pre-flattened 128-byte ASCII masks for portable callers.
          (flet ((shared (ones used)
                   (cons (logior ones (logxor 127 used)) ones)))
            (vector lo0 hi0 lo1 hi1 (shared first-ones first-used)
                    (shared second-ones second-used) m0 m1 m2)))))))

(declaim (inline are-nfa-low-index))
(defun are-nfa-low-index (bits)
  (declare (type (integer 1 #.most-positive-fixnum) bits))
  (1- (integer-length (logand bits (- bits)))))

(declaim (inline are-nfa-step-ascii))
(defun are-nfa-step-ascii (active code next ascii-accept)
  "Collect the destinations of every active state matching ASCII CODE."
  (declare (type (integer 0 #.most-positive-fixnum) active)
           (type (integer 0 127) code)
           (type (simple-array fixnum (*)) next)
           (type (simple-array fixnum (128)) ascii-accept)
           (optimize (speed 3)))
  (let ((matched (logand active (aref ascii-accept code)))
        (following 0))
    (declare (type (integer 0 #.most-positive-fixnum) matched following))
    (loop for index = (if (plusp matched) (are-nfa-low-index matched) (loop-finish))
          do (setf following (logior following (aref next index))
                   matched (logand matched (1- matched))))
    following))

(defun are-build-small-dfa (initial atoms next classes ascii-accept fold)
  "Build the transition table for a small, unanchored, assertion-free NFA.
State offsets index rows directly. The last column also covers every code
beyond the table, since no consuming atom can distinguish those codes."
  (declare (type (integer 0 #.most-positive-fixnum) initial)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type (simple-array fixnum (*)) next)
           (type simple-vector classes)
           (type (simple-array fixnum (128)) ascii-accept)
           (optimize (speed 3)))
  (let ((maximum 127)
        (class-ranges 0)
        (num-atoms (length atoms)))
    (declare (type fixnum maximum class-ranges num-atoms))
    (loop for index of-type fixnum from 1 below num-atoms
          for atom of-type (unsigned-byte 32) = (aref atoms index)
          do (cond ((= atom +are-nfa-class+)
                    (let ((ranges (the simple-vector (cadr (svref classes index)))))
                      (when (> (incf class-ranges (length ranges)) +are-compile-work-limit+)
                        (return-from are-build-small-dfa nil))
                      (loop for range across ranges
                            for high of-type (unsigned-byte 32) = (cdr range)
                            do (when (>= high 2047)
                                 (return-from are-build-small-dfa nil))
                               (when (>= high 128)
                                 (setf maximum (max maximum high))))))
                   ((< atom char-code-limit)
                    (when (>= atom 2047)
                      (return-from are-build-small-dfa nil))
                    (when (>= atom 128)
                      (setf maximum (max maximum atom))))
                   ((logbitp 29 atom)
                    (setf maximum (max maximum 159)))))
    ;; Fast path: all codes >= 128 behave identically (columns = 129: 0..127 + non-ASCII).
    (when (= maximum 127)
      (locally (declare (optimize (speed 3) (safety 0)))
        (let ((non-ascii-mask 0)
              (seg-start (make-array 128 :element-type '(unsigned-byte 8)))
              (seg-end (make-array 128 :element-type '(unsigned-byte 8)))
              (seg-acc (make-array 128 :element-type 'fixnum))
              (n-segs 0)
              (states (make-array 32 :element-type 'fixnum))
              (scratch (make-array 4128 :element-type '(unsigned-byte 16)))
              (count 1))
          (declare (dynamic-extent seg-start seg-end seg-acc states scratch)
                   (type (integer 0 #.most-positive-fixnum) non-ascii-mask)
                   (type (simple-array (unsigned-byte 8) (128)) seg-start seg-end)
                   (type (simple-array fixnum (128)) seg-acc)
                   (type (simple-array fixnum (32)) states)
                   (type (simple-array (unsigned-byte 16) (4128)) scratch)
                   (type fixnum n-segs count))
          (loop for index of-type fixnum from 1 below num-atoms
                for atom of-type (unsigned-byte 32) = (aref atoms index)
                do (when (cond ((< atom 128) nil)
                               ((= atom +are-nfa-class+)
                                (not (null (car (svref classes index)))))
                               (t (are-fixed-atom-p atom 128)))
                     (setf non-ascii-mask (logior non-ascii-mask (ash 1 index)))))
          ;; Compress ASCII 0..127 into contiguous non-zero acceptance intervals.
          (let ((c 0))
            (declare (type fixnum c))
            (loop while (< c 128)
                  do (let ((acc (aref ascii-accept c)))
                       (declare (type fixnum acc))
                       (if (zerop acc)
                           (incf c)
                           (let ((s c))
                             (declare (type fixnum s))
                             (incf c)
                             (loop while (and (< c 128) (= (aref ascii-accept c) acc))
                                   do (incf c))
                             (setf (aref seg-start n-segs) s
                                   (aref seg-end n-segs) c
                                   (aref seg-acc n-segs) acc)
                             (incf n-segs))))))
          (setf (aref states 0) initial)
          (flet ((step-bits (matched)
                   (declare (type (integer 0 #.most-positive-fixnum) matched))
                   (let ((following 0))
                     (declare (type (integer 0 #.most-positive-fixnum) following))
                     (loop while (plusp matched)
                           do (let ((idx (are-nfa-low-index matched)))
                                (declare (type fixnum idx))
                                (setf following (logior following (aref next idx))
                                      matched (logand matched (1- matched)))))
                     following))
                 (lookup-entry (following)
                   (declare (type (integer 0 #.most-positive-fixnum) following))
                   (if (logbitp 0 following)
                       #xffff
                       (let ((state (logior following initial)))
                         (declare (type fixnum state))
                         (if (= state initial)
                             0
                             (let ((idx (loop for k of-type fixnum from 1 below count
                                              when (= (aref states k) state)
                                                return k)))
                               (unless idx
                                 (when (= count 32)
                                   (return-from are-build-small-dfa nil))
                                 (setf idx count
                                       (aref states count) state)
                                 (incf count))
                               (the (unsigned-byte 16) (* idx 129))))))))
            (declare (inline step-bits lookup-entry))
            ;; Row 0: active = initial.
            (loop for c of-type fixnum from 0 below 128
                  do (setf (aref scratch c) 0))
            (let ((row0-na (let ((m (logand initial non-ascii-mask)))
                             (if (plusp m) (lookup-entry (step-bits m)) 0))))
              (declare (type (unsigned-byte 16) row0-na))
              (setf (aref scratch 128) row0-na)
              (let ((prev-m -1)
                    (prev-e 0))
                (declare (type fixnum prev-m) (type (unsigned-byte 16) prev-e))
                (loop for k of-type fixnum from 0 below n-segs
                      for acc of-type fixnum = (aref seg-acc k)
                      for m of-type fixnum = (logand initial acc)
                      when (plusp m)
                        do (let ((e (if (= m prev-m)
                                        prev-e
                                        (let ((ne (lookup-entry (step-bits m))))
                                          (setf prev-m m prev-e ne)
                                          ne)))
                                 (s (aref seg-start k))
                                 (end (aref seg-end k)))
                             (declare (type (unsigned-byte 16) e) (type fixnum s end))
                             (if (= end (the fixnum (1+ s)))
                                 (setf (aref scratch s) e)
                                 (loop for c of-type fixnum from s below end
                                       do (setf (aref scratch c) e))))))
              ;; Rows 1..count-1: start from row 0 template and patch only intervals accepted by EXTRA.
              (loop for id of-type fixnum from 1
                    while (< id count)
                    do (let* ((active (aref states id))
                              (extra (logandc2 active initial))
                              (row-off (the fixnum (* id 129)))
                              (prev-m -1)
                              (prev-e 0))
                         (declare (type fixnum active extra row-off prev-m)
                                  (type (unsigned-byte 16) prev-e))
                         (replace scratch scratch
                                  :start1 row-off :end1 (the fixnum (+ row-off 129))
                                  :start2 0 :end2 129)
                         (loop for k of-type fixnum from 0 below n-segs
                               for acc of-type fixnum = (aref seg-acc k)
                               when (plusp (logand extra acc))
                                 do (let* ((m (logand active acc))
                                           (e (if (= m prev-m)
                                                  prev-e
                                                  (let ((ne (lookup-entry (step-bits m))))
                                                    (setf prev-m m prev-e ne)
                                                    ne)))
                                           (s (the fixnum (+ row-off (aref seg-start k))))
                                           (end (the fixnum (+ row-off (aref seg-end k)))))
                                      (declare (type fixnum m s end) (type (unsigned-byte 16) e))
                                      (if (= end (the fixnum (1+ s)))
                                          (setf (aref scratch s) e)
                                          (loop for c of-type fixnum from s below end
                                                do (setf (aref scratch c) e)))))
                         (when (plusp (logand extra non-ascii-mask))
                           (setf (aref scratch (the fixnum (+ row-off 128)))
                                 (lookup-entry (step-bits (logand active non-ascii-mask))))))))
            (let* ((total (the fixnum (* count 129)))
                   (table (make-array total :element-type '(unsigned-byte 16))))
              (replace table scratch :end2 total)
              (return-from are-build-small-dfa (cons 129 table)))))))
    ;; General path: pattern distinguishes some codes >= 128.
    (let ((boundaries (make-array 2048 :element-type 'bit :initial-element 0)))
      (setf (sbit boundaries 0) 1
            (sbit boundaries 128) 1)
      (flet ((record (low high)
               (when (>= high 128)
                 (setf (sbit boundaries (max low 128)) 1
                       (sbit boundaries (1+ high)) 1))))
        (loop for index of-type fixnum from 1 below num-atoms
              for atom of-type (unsigned-byte 32) = (aref atoms index)
              do (cond ((= atom +are-nfa-class+)
                        (loop for range across (the simple-vector (cadr (svref classes index)))
                              do (record (car range) (cdr range))))
                       ((< atom char-code-limit)
                        (record atom atom))
                       ((logbitp 29 atom)
                        (record 128 159)))))
      (loop for code of-type fixnum from 1 below 128
            unless (= (aref ascii-accept code) (aref ascii-accept (1- code)))
              do (setf (sbit boundaries code) 1))
      (let* ((columns (max 256 (+ maximum 2)))
             (edges (loop for code of-type fixnum below columns
                          when (= 1 (sbit boundaries code))
                            collect code into edges
                          finally (return (nconc edges (list columns)))))
             (limit 32)
             (states (make-array limit :element-type 'fixnum))
             (rows (make-array limit))
             (count 1))
        (declare (type fixnum columns limit count))
        (when (> (* (1- (count-if (lambda (edge) (>= (the fixnum edge) 128)) edges))
                    (+ num-atoms class-ranges))
                 +are-compile-work-limit+)
          (return-from are-build-small-dfa nil))
        (setf (aref states 0) initial)
        (loop for id of-type fixnum from 0
              for active of-type fixnum = (if (< id count) (aref states id) (loop-finish))
              for row = (make-array columns :element-type '(unsigned-byte 16))
              do (setf (svref rows id) row)
                 (loop for (code end) on edges
                       while end
                       do (let* ((code (the fixnum code))
                                 (end (the fixnum end))
                                 (following (if (< code 128)
                                                (are-nfa-step-ascii active code next ascii-accept)
                                                (are-nfa-step active code atoms next classes fold)))
                                 (state (logior following initial))
                                 (entry
                                   (if (logbitp 0 following)
                                       #xffff
                                       (let ((index (loop for k of-type fixnum from 0 below count
                                                          when (= (aref states k) state)
                                                            return k)))
                                         (unless index
                                           (when (= count limit) (return-from are-build-small-dfa nil))
                                           (setf index count (aref states count) state)
                                           (incf count))
                                         (the (unsigned-byte 16) (* index columns))))))
                            (declare (type (unsigned-byte 16) entry))
                            (loop for i of-type fixnum from code below end
                                  do (setf (aref row i) entry)))))
        (let ((table (make-array (* count columns) :element-type '(unsigned-byte 16))))
          (dotimes (id count)
            (replace table (the (simple-array (unsigned-byte 16) (*)) (svref rows id))
                     :start1 (* id columns)))
          (cons columns table))))))

(defun are-build-start-dfa (initial atoms next classes ascii-accept fold)
  "Build a tiny anchored-start DFA (256 columns: 0..127 ASCII + 128..255 non-ASCII, max 16 states)
with pre-shifted row offsets (state * 256) for leftmost-longest span finding on small
assertion-free greedy NFAs."
  (declare (type (integer 0 #.most-positive-fixnum) initial)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type (simple-array fixnum (*)) next)
           (type simple-vector classes)
           (type (simple-array fixnum (128)) ascii-accept)
           (optimize (speed 3)))
  ;; Only handle patterns where all codes >= 128 behave identically.
  (let ((num-atoms (length atoms))
        (non-ascii-mask 0))
    (declare (type fixnum num-atoms)
             (type (integer 0 #.most-positive-fixnum) non-ascii-mask))
    (loop for i of-type fixnum from 1 below num-atoms
          for atom of-type (unsigned-byte 32) = (aref atoms i)
          do (cond
               ((= atom +are-nfa-class+)
                (let ((class (svref classes i)))
                  (loop for range across (the simple-vector (cadr class))
                        when (>= (the (unsigned-byte 32) (cdr range)) 128)
                          do (return-from are-build-start-dfa nil))
                  (when (car class)
                    (setf non-ascii-mask (logior non-ascii-mask (ash 1 i))))))
               ((and (< atom char-code-limit) (>= atom 128))
                (return-from are-build-start-dfa nil))
               ((logbitp 29 atom)
                (return-from are-build-start-dfa nil))
               ((>= atom 128)
                (when (are-fixed-atom-p atom 128)
                  (setf non-ascii-mask (logior non-ascii-mask (ash 1 i)))))))
    (let ((states (make-array 16 :element-type 'fixnum :initial-element 0))
          (trans (make-array 4096 :element-type '(unsigned-byte 16) :initial-element 0))
          (accept-bits 0)
          (count 2))
      (declare (dynamic-extent states trans)
               (type (simple-array fixnum (16)) states)
               (type (simple-array (unsigned-byte 16) (4096)) trans)
               (type fixnum accept-bits count))
      (setf (aref states 1) initial)
      (flet ((step-bits (matched)
               (declare (type (integer 0 #.most-positive-fixnum) matched))
               (let ((out 0))
                 (declare (type (integer 0 #.most-positive-fixnum) out))
                 (loop while (plusp matched)
                       do (let ((idx (are-nfa-low-index matched)))
                            (declare (type fixnum idx))
                            (setf out (logior out (aref next idx))
                                  matched (logand matched (1- matched)))))
                 out))
             (intern-state (out)
               (declare (type (integer 0 #.most-positive-fixnum) out))
               (let ((target (loop for k of-type fixnum from 1 below count
                                   when (= (aref states k) out)
                                     return k)))
                 (unless target
                   (when (>= count 16)
                     (return-from are-build-start-dfa nil))
                   (setf target count
                         (aref states count) out)
                   (incf count))
                 (the (unsigned-byte 16) (ash target 8)))))
        (declare (inline step-bits intern-state))
        (loop for s of-type fixnum from 1
              while (< s count)
              do (let ((mask (aref states s))
                       (row-off (ash s 8)))
                   (declare (type fixnum mask row-off))
                   (when (logbitp 0 mask)
                     (setf accept-bits (logior accept-bits (ash 1 s))))
                   (let* ((na-matched (logand mask non-ascii-mask))
                          (na-out (if (plusp na-matched) (step-bits na-matched) 0))
                          (non-ascii-target (if (plusp na-out) (intern-state na-out) 0))
                          (prev-m -1)
                          (prev-t 0))
                     (declare (type fixnum na-matched na-out prev-m)
                              (type (unsigned-byte 16) non-ascii-target prev-t))
                     (dotimes (col 128)
                       (let* ((fcode (if (and fold (<= 65 col 90)) (the fixnum (+ col 32)) col))
                              (active (logand mask (aref ascii-accept fcode))))
                         (declare (type fixnum fcode active))
                         (when (plusp active)
                           (if (= active prev-m)
                               (setf (aref trans (the fixnum (+ row-off col))) prev-t)
                               (let* ((out (step-bits active))
                                      (target (if (plusp out) (intern-state out) 0)))
                                 (declare (type fixnum out) (type (unsigned-byte 16) target))
                                 (setf prev-m active prev-t target
                                       (aref trans (the fixnum (+ row-off col))) target))))))
                     (when (plusp non-ascii-target)
                       (loop for col of-type fixnum from (the fixnum (+ row-off 128))
                               below (the fixnum (+ row-off 256))
                             do (setf (aref trans col) non-ascii-target)))))))
      (let* ((total (the fixnum (ash count 8)))
             (out (make-array total :element-type '(unsigned-byte 16))))
        (replace out trans :end2 total)
        ;; Store shifted accept-bits: bit s is set iff state s (offset s*256) accepts.
        (cons out accept-bits)))))

(defun are-start-dfa-find (start-dfa text subject-start subject-end)
  "Find leftmost-longest match in TEXT[SUBJECT-START, SUBJECT-END) using START-DFA."
  (declare (ignorable subject-start subject-end)
           (type cons start-dfa) (type simple-string text)
           (type fixnum subject-start subject-end)
           (optimize (speed 3) (safety 0)))
  (let ((trans (car start-dfa))
        (accept-bits (cdr start-dfa)))
    (declare (ignorable trans accept-bits)
             (type (simple-array (unsigned-byte 16) (*)) trans)
             (type fixnum accept-bits))
    (macrolet ((run (base-p)
                 `(loop for start of-type fixnum from subject-start below subject-end
                        do (let ((state-off 256)
                                 (best-end -1))
                             (declare (type fixnum state-off best-end))
                             (loop for p of-type fixnum from start below subject-end
                                   for c of-type (unsigned-byte 32) = (char-code (char text p))
                                   for col of-type fixnum = ,(if base-p 'c '(if (< c 128) c 128))
                                   for nxt of-type fixnum = (aref trans (the fixnum (+ state-off col)))
                                   do (when (zerop nxt) (return))
                                      (setf state-off nxt)
                                      (when (logbitp (the (integer 0 15) (ash nxt -8)) accept-bits)
                                        (setf best-end (the fixnum (1+ p)))))
                             (when (>= best-end 0)
                               (return-from are-start-dfa-find (values start best-end)))))))
      (%string-layout-case text
                           (simple-base-string (run #.(not (subtypep 'character 'base-char))))
                           ((simple-array character (*)) (run nil)))))
  nil)

(defun are-leading-exact-code (node)
  (cond ((typep node '(integer 0 (#.char-code-limit))) node)
        ((and (consp node) (member (first node) '(:sequence :capture)))
         (are-leading-exact-code (second node)))))

(defun are-leading-exact-codes (node &optional (limit 4))
  "Collect up to LIMIT leading exact code points of NODE, descending into sequences and captures."
  ;; Stop at the first nonliteral node or the limit.  The collected prefix
  ;; is necessary for a match, but does not establish a complete match.
  (let ((acc nil))
    (labels ((walk (n)
               (when (< (length acc) limit)
                 (cond
                   ((typep n '(integer 0 (#.char-code-limit)))
                    (push n acc)
                    t)
                   ((and (consp n) (eq (first n) :capture))
                    (walk (second n)))
                   ((and (consp n) (eq (first n) :sequence))
                    (loop for child in (rest n)
                          always (walk child)))
                   (t nil)))))
      (walk node))
    (when acc
      (coerce (nreverse acc) '(simple-array (unsigned-byte 32) (*))))))

(defun are-compile-start-probe (tree fold)
  "Compile a prefix probe for an anchored pattern with optional leading class run."
  ;; After BOS, either an optional class* run precedes a mandatory literal prefix
  ;; (whose first character is outside that class), or a mandatory literal prefix
  ;; begins directly at BOS (mask = 0). Supports optional ASCII case folding.
  (when (and (consp tree) (eq (first tree) :sequence) (eq (second tree) :bos))
    (let ((items (cddr tree)))
      (flet ((build-probe (mask head rest-nodes)
               (let* ((optional (and (consp head) (eq (first head) :repeat)
                                     (eql (third head) 0) (eql (fourth head) 1)))
                      (first-node (if optional (second head) head))
                      (other-node (if optional (cons :sequence rest-nodes) (cons :sequence (cons head rest-nodes))))
                      (first-codes (are-leading-exact-codes (if optional first-node other-node) 4))
                      (other-codes (if optional (are-leading-exact-codes other-node 4) first-codes)))
                 (when (and first-codes other-codes
                            (or (zerop mask)
                                (and (not (and (< (aref first-codes 0) (integer-length most-positive-fixnum))
                                               (logbitp (aref first-codes 0) mask)))
                                     (not (and (< (aref other-codes 0) (integer-length most-positive-fixnum))
                                               (logbitp (aref other-codes 0) mask))))))
                   (vector mask
                           (aref first-codes 0) (aref other-codes 0)
                           first-codes other-codes (and fold t))))))
        (destructuring-bind (&optional run next &rest tail) items
          (or (when (and (consp run) (eq (first run) :repeat) (eql (third run) 0) (null (fourth run)))
                (let ((class (second run)))
                  (when (and (consp class) (eq (first class) :class) (null (second class))
                             (every (lambda (range)
                                      (< (cdr range) (if fold 65 (integer-length most-positive-fixnum))))
                                    (third class)))
                    (let ((mask (loop with bits = 0
                                      for (lo . hi) across (third class)
                                      do (setf bits (logior bits (- (ash 1 (1+ hi)) (ash 1 lo))))
                                      finally (return bits))))
                      (build-probe mask next tail)))))
              (when run
                (build-probe 0 run (if next (cons next tail) nil)))))))))

(defun are-start-probe-p (probe text start end)
  ;; A true result is only a possible match; the matcher still checks it.
  ;; Reaching END without a character outside the class rules out a match.
  (declare (type simple-vector probe) (type simple-string text) (type fixnum start end)
           (ignorable start end) (optimize (speed 3) (safety 0)))
  (let ((mask (the fixnum (svref probe 0)))
        (first (the (unsigned-byte 32) (svref probe 1)))
        (other (the (unsigned-byte 32) (svref probe 2)))
        (fold (svref probe 5)))
    (declare (ignorable mask first other fold))
    (macrolet ((fold-code (c)
                 `(if (and fold (<= 65 ,c 90)) (the (unsigned-byte 32) (+ ,c 32)) ,c))
               (prefix-ok (slot i)
                 `(let* ((codes (the (simple-array (unsigned-byte 32) (*)) (svref probe ,slot)))
                         (n (length codes)))
                    (declare (type fixnum n))
                    (and (<= (the fixnum (+ ,i n)) end)
                         (loop for k of-type fixnum from 1 below n
                               for c of-type (unsigned-byte 32) = (char-code (char text (the fixnum (+ ,i k))))
                               always (= (fold-code c) (aref codes k))))))
               (check-at (pos raw-code)
                 `(let ((code (fold-code ,raw-code)))
                    (declare (type (unsigned-byte 32) code))
                    (or (and (= code first) (prefix-ok 3 ,pos))
                        (and (= code other) (prefix-ok 4 ,pos)))))
               (probe-loop (from)
                 `(if (zerop mask)
                      (and (< ,from end)
                           (check-at ,from (char-code (char text ,from))))
                      (loop for i of-type fixnum from ,from below end
                            for raw of-type (unsigned-byte 32) = (char-code (char text i))
                            unless (and (< raw (integer-length most-positive-fixnum))
                                        (logbitp raw mask))
                              return (check-at i raw)))))
      (%string-layout-case text
                           (simple-base-string
                            (if (zerop mask)
                                (and (< start end)
                                     (check-at start (char-code (char text start))))
                                (let ((i start))
                                  (declare (type fixnum i))
                                  #+(and sbcl little-endian 64-bit)
                                  (when (and (logbitp 32 mask) (<= (the fixnum (+ i 8)) end))
                                    (sb-sys:with-pinned-objects (text)
                                      (let ((data (sb-sys:vector-sap text))
                                            (limit (the fixnum (- end 8))))
                                        (declare (type fixnum limit))
                                        (loop while (<= i limit)
                                              do (let* ((word (sb-sys:sap-ref-64 data i))
                                                        (diff (logxor word #x2020202020202020)))
                                                   (declare (type (unsigned-byte 64) word diff))
                                                   (when (plusp diff)
                                                     (let* ((lane (ash (are-mask-ctz64 diff) -3))
                                                            (pos (the fixnum (+ i lane)))
                                                            (raw (ldb (byte 8 (ash lane 3)) word)))
                                                       (declare (type fixnum lane pos) (type (unsigned-byte 8) raw))
                                                       (if (and (< raw (integer-length most-positive-fixnum))
                                                                (logbitp raw mask))
                                                           (setf i (the fixnum (1+ pos)))
                                                           (return-from are-start-probe-p (check-at pos raw))))
                                                     (return))
                                                   (incf i 8))))))
                                  (probe-loop i))))
                           ((simple-array character (*))
                            (probe-loop start))))))

(defun are-tree-edge-ascii-mask (node from-end-p &optional fold)
  "Return (VALUES LO HI ALL-ASCII-P) for the first (or last, if FROM-END-P) character of NODE.
LO covers ASCII [0..63], HI covers ASCII [64..127]. ALL-ASCII-P is T only when every
possible edge character is strictly ASCII (< 128)."
  (let ((lo 0) (hi 0) (ok t))
    (labels ((add-raw (c)
               (if (< c 64)
                   (setf lo (logior lo (ash 1 c)))
                   (setf hi (logior hi (ash 1 (- c 64))))))
             (add-code (c)
               (if (< c 128)
                   (progn
                     (add-raw c)
                     (when fold
                       (cond ((<= 65 c 90) (add-raw (+ c 32)))
                             ((<= 97 c 122) (add-raw (- c 32))))))
                   (setf ok nil)))
             (walk (n)
               (when ok
                 (cond
                   ((typep n '(integer 0 (#.char-code-limit)))
                    (add-code n))
                   ((atom n) (setf ok nil))
                   (t
                    (case (first n)
                      (:class
                       (destructuring-bind (negation ranges) (rest n)
                         (if negation
                             (setf ok nil)
                             (loop for (a . b) across ranges
                                   do (if (>= b 128)
                                          (progn (setf ok nil) (return))
                                          (loop for c from a to b do (add-code c)))))))
                      (:capture (walk (second n)))
                      (:alternate
                       (dolist (branch (rest n))
                         (walk branch)
                         (unless ok (return))))
                      (:repeat
                       (walk (second n)))
                      (:sequence
                       (let ((children (if from-end-p (reverse (rest n)) (rest n))))
                         (loop for child in children
                               do (walk child)
                                  (unless ok (return))
                                  (when (plusp (are-nfa-minimum-width child)) (return)))))
                      (otherwise (setf ok nil))))))))
      (walk node)
      (values lo hi (and ok (plusp (logior lo hi)))))))

(defun are-tree-common-alternate-tail (tree)
  "Return a rare ASCII literal byte that every alternative ends with."
  ;; Restrict this to explicit literal tails: the byte is then mandatory in
  ;; every branch and can safely reject a subject that lacks it.
  (labels ((tail-code (node)
             (cond ((typep node '(integer 0 127)) node)
                   ((consp node)
                    (case (first node)
                      (:capture (tail-code (second node)))
                      (:sequence (tail-code (car (last (rest node))))))))))
    (let ((node (are-nfa-unwrap-singleton-sequences tree)))
      (when (and (consp node) (eq :alternate (first node)) (rest node))
        (let ((code (tail-code (second node))))
          (when (and code (<= (aref *are-ascii-freq-rank* code) 20)
                     (every (lambda (branch) (eql code (tail-code branch))) (cddr node)))
            (coerce (string (code-char code)) 'simple-base-string)))))))

(defun are-tree-required-char-bounds (tree req fold)
  "Prepare a rare mandatory ASCII byte and conservative bounds for its occurrence."
  (when (and (not fold) req (= (length req) 1))
    (let ((code (char-code (char req 0))))
      (when (and (< code 128) (<= (aref *are-ascii-freq-rank* code) 20))
        (let* ((unwrapped (are-nfa-unwrap-singleton-sequences tree))
               (nodes (when (and (consp unwrapped) (eq (first unwrapped) :sequence))
                        (rest unwrapped)))
               (index (position code nodes :test #'eql))
               (broadcast #+(and little-endian 64-bit) (swar-broadcast code)
                          #-(and little-endian 64-bit) 0))
          ;; Widths and neighbor masks describe the same mandatory
          ;; occurrence. Without its position, search for the byte anywhere.
          (if (null index)
              (make-are-required-byte :code code :broadcast broadcast)
              (let* ((prefix (cons :sequence (subseq nodes 0 index)))
                     (suffix (cons :sequence (nthcdr (1+ index) nodes)))
                     (min-prefix (are-nfa-minimum-width prefix))
                     (max-prefix (are-nfa-maximum-width prefix))
                     (min-suffix (are-nfa-minimum-width suffix)))
                (multiple-value-bind (prev-lo prev-hi prev-ok)
                    (when (plusp min-prefix)
                      (are-tree-edge-ascii-mask prefix t))
                  (multiple-value-bind (next-lo next-hi next-ok)
                      (when (plusp min-suffix)
                        (are-tree-edge-ascii-mask suffix nil))
                    (let* ((plo (if prev-ok prev-lo 0))
                           (phi (if prev-ok prev-hi 0))
                           (nlo (if next-ok next-lo 0))
                           (nhi (if next-ok next-hi 0))
                           (pcount (+ (logcount plo) (logcount phi)))
                           (ncount (+ (logcount nlo) (logcount nhi)))
                           (p0 0) (p1 0) (rlo 0) (rhi 0)
                           (pair-range-p nil))
                      (when (and (plusp min-prefix) (plusp min-suffix)
                                 (<= 1 pcount 2) (plusp ncount))
                        (let ((found 0))
                          (loop for bit below 128
                                when (if (< bit 64) (logbitp bit plo) (logbitp (- bit 64) phi))
                                  do (if (zerop found)
                                         (setf p0 bit p1 bit found 1)
                                         (setf p1 bit found 2))))
                        (let ((lo-bit nil) (hi-bit nil))
                          (loop for bit below 128
                                when (if (< bit 64) (logbitp bit nlo) (logbitp (- bit 64) nhi))
                                  do (unless lo-bit (setf lo-bit bit))
                                     (setf hi-bit bit))
                          (when (and lo-bit (= ncount (1+ (- hi-bit lo-bit))))
                            (setf rlo lo-bit rhi hi-bit pair-range-p t))))
                      (make-are-required-byte
                       :code code :broadcast broadcast
                       :min-prefix min-prefix
                       :max-prefix (and (typep max-prefix 'fixnum) max-prefix)
                       :min-suffix min-suffix
                       :prev-lo plo :prev-hi phi
                       :next-lo nlo :next-hi nhi
                       :pair-range-p pair-range-p
                       :prev0 p0 :prev1 p1
                       :next-low rlo :next-high rhi)))))))))))

(defun are-nfa-build-steps (node &optional fold)
  "Return the exact number of build steps ARE-BUILD-NFA takes on NODE,
capping at (1+ +ARE-COMPILE-WORK-LIMIT+)."
  (let ((limit (1+ +are-compile-work-limit+)))
    (labels ((steps (n)
               (cond
                 ((or (integerp n) (keywordp n)) 1)
                 (t
                  (ecase (first n)
                    ((:lookaround :class) 1)
                    (:capture (min limit (1+ (steps (second n)))))
                    (:sequence
                     (let ((total 1))
                       (dolist (child (rest n) total)
                         (incf total (steps child))
                         (when (>= total limit) (return limit)))))
                    (:alternate
                     (if (are-nfa-character-alternation (rest n) fold)
                         1
                         (let ((total 1))
                           (dolist (branch (rest n) total)
                             (incf total (steps branch))
                             (when (>= total limit) (return limit))))))
                    (:repeat
                     (destructuring-bind (body minimum maximum preference) (rest n)
                       (declare (ignore preference))
                       (let ((reps (or maximum (1+ minimum))))
                         (if (zerop reps)
                             1
                             (let ((body-steps (steps body)))
                               (if (>= body-steps (ceiling (1- limit) reps))
                                   limit
                                   (min limit (1+ (* reps body-steps))))))))))))))
      (steps node))))

(defun are-build-nfa (tree fold &optional capture-p lookarounds wide-p (anchor-p t) literal-run)
  (declare (optimize (speed 3)))
  (let ((s-code (make-array +are-nfa-states+ :element-type '(unsigned-byte 32)))
        (s-next (make-array +are-nfa-states+))
        (s-data (make-array +are-nfa-states+))
        (wide-states nil)
        (count 1)
        (remaining-build-steps +are-compile-work-limit+))
    (declare (dynamic-extent s-code s-next s-data)
             (type (simple-array (unsigned-byte 32) (#.+are-nfa-states+)) s-code)
             (type (simple-array t (#.+are-nfa-states+)) s-next s-data)
             (type fixnum count remaining-build-steps))
    (labels ((materialize-wide (size)
               (declare (type fixnum size))
               (let ((vec (make-array size)))
                 (loop for i of-type fixnum from 1 below count
                       do (setf (svref vec i) (list (aref s-code i) (svref s-next i) (svref s-data i))))
                 vec))
             (emit (code next &optional data)
               (declare (type (unsigned-byte 32) code))
               (cond
                 (wide-states
                  (let ((ws (the simple-vector wide-states)))
                    (when (= count (length ws))
                      (let ((larger (make-array (the fixnum (* 2 count)))))
                        (replace larger ws)
                        (setf wide-states larger ws larger)))
                    (prog1 count
                      (setf (svref ws count) (list code next data))
                      (incf count))))
                 ((= count +are-nfa-states+)
                  (unless wide-p (return-from are-build-nfa nil))
                  (let ((ws (materialize-wide (the fixnum (* 2 count)))))
                    (setf wide-states ws)
                    (prog1 count
                      (setf (svref ws count) (list code next data))
                      (incf count))))
                 (t
                  (prog1 count
                    (setf (aref s-code count) code
                          (svref s-next count) next
                          (svref s-data count) data)
                    (incf count)))))
             (build (node next)
               (when (minusp (decf remaining-build-steps))
                 (return-from are-build-nfa nil))
               (cond
                 ((integerp node) (emit node next))
                 ((keywordp node)
                  (emit (ecase node
                          (:bos +are-nfa-bos+) (:bol +are-nfa-bol+)
                          (:eos +are-nfa-eos+) (:eol +are-nfa-eol+)
                          (:word-start +are-nfa-word-start+) (:word-end +are-nfa-word-end+)
                          (:word-boundary +are-nfa-word-boundary+)
                          (:non-word-boundary +are-nfa-non-word-boundary+))
                        next))
                 (t
                  (ecase (first node)
                    (:lookaround (emit +are-nfa-lookaround+ next (second node)))
                    (:capture (build (second node) next))
                    (:class (emit +are-nfa-class+ next (rest node)))
                    (:sequence
                     (dolist (item (reverse (rest node)) next)
                       (setf next (build item next))))
                    (:alternate
                     (multiple-value-bind (atom class) (are-nfa-character-alternation (rest node) fold)
                       (if atom
                           (emit atom next class)
                           (let ((tail (build (second node) next)))
                             (dolist (item (cddr node) tail)
                               (setf tail (make-are-nfa-split-node tail (build item next))))))))
                    (:repeat
                     (destructuring-bind (body minimum maximum preference) (rest node)
                       (declare (ignore preference))
                       (if maximum
                           (dotimes (i (the fixnum (- (the fixnum maximum) (the fixnum minimum))))
                             (setf next (make-are-nfa-split-node next (build body next))))
                           (let ((split (make-are-nfa-split-node next)))
                             (setf (are-nfa-split-node-right split) (build body split)
                                   next split)))
                       (dotimes (i (the fixnum minimum) next)
                         (setf next (build body next)))))))))
             (closure (entry stamp)
               (declare (type fixnum stamp))
               (let ((result 0))
                 (declare (type (integer 0 #.most-positive-fixnum) result))
                 (labels ((visit (target)
                            (etypecase target
                              (fixnum (setf result (logior result (ash 1 target))))
                              (are-nfa-split-node
                               (unless (= stamp (are-nfa-split-node-visited target))
                                 (setf (are-nfa-split-node-visited target) stamp)
                                 (visit (are-nfa-split-node-left target))
                                 (visit (are-nfa-split-node-right target)))))))
                   (visit entry))
                 result)))
      (let ((entry (build tree 0)))
        (when (or wide-states (> count +are-nfa-states+) (eq wide-p :force))
          (return-from are-build-nfa
            (are-build-wide-nfa (or wide-states (materialize-wide count))
                                count entry fold tree capture-p lookarounds)))
        (let ((atoms (make-array count :element-type '(unsigned-byte 32) :initial-element 0))
              (next (make-array count :element-type 'fixnum :initial-element 0))
              (classes (make-array count :initial-element nil))
              (assertions 0))
          (declare (type (integer 0 #.most-positive-fixnum) assertions))
          (loop for index of-type fixnum from 1 below count
                for code of-type (unsigned-byte 32) = (aref s-code index)
                for target = (svref s-next index)
                for data = (svref s-data index)
                do (setf (aref atoms index) code
                         (aref next index) (closure target index))
                   (when (or (<= +are-nfa-bos+ code +are-nfa-eol+)
                             (<= +are-nfa-word-start+ code +are-nfa-lookaround+))
                     (setf assertions (logior assertions (ash 1 index))))
                   (when (or (= code +are-nfa-class+) (= code +are-nfa-lookaround+))
                     (setf (svref classes index) data)))
          (let* ((initial (closure entry count))
                 (opt-init (if (or (zerop assertions) lookarounds)
                               initial
                               (are-nfa-optimistic-initial initial next assertions)))
                 (leading-range (if (or (not (logbitp 0 opt-init)) (zerop assertions))
                                    (are-nfa-initial-range opt-init atoms classes)
                                    nil))
                 (ascii-accept (are-nfa-build-ascii-accept atoms classes assertions count fold)))
            (unless (or anchor-p capture-p lookarounds)
              (return-from are-build-nfa
                (make-are-nfa :initial initial :atoms atoms :next next
                              :ascii-accept ascii-accept
                              :leading-range leading-range
                              :classes classes :assertions assertions :fold fold)))
            (multiple-value-bind (prefix suffix)
                (if (are-nfa-first-capture tree) (are-nfa-capture-trim tree) (values 0 0))
              (let* ((simple-span (and (typep prefix 'fixnum) (typep suffix 'fixnum)))
                     ;; Both absolute boundaries fix the match extent; simple
                     ;; capture offsets then fix the extracted span as well.
                     (anchored-start (are-tree-requires-anchor-p tree :bos))
                     (absolute-span (and simple-span anchored-start
                                         (are-tree-requires-anchor-p tree :eos)))
                     (delimited (when (and anchored-start (not fold)) (are-build-delimited-runs tree)))
                     (plan (when (and capture-p (not simple-span) (not delimited))
                             (are-compile-capture-plan tree fold)))
                     (can-prefilter (and (not anchored-start) (not (logbitp 0 opt-init)))))
                (multiple-value-bind (leading second)
                    (when (and can-prefilter (not leading-range))
                      (are-nfa-leading-literal opt-init atoms classes fold))
                  (let* ((leading-bytes (when (and can-prefilter (not leading-range) (not leading))
                                          (are-compute-leading-bytes opt-init atoms classes fold)))
                         (literal-anchor (when (and anchor-p (not (eq anchor-p :scan)) (not lookarounds) can-prefilter)
                                           (are-tree-literal-anchor tree fold)))
                         (alt-triples (when (and anchor-p (not (eq anchor-p :scan)) (zerop assertions) (not lookarounds)
                                                 (not anchored-start) (not (logbitp 0 initial)))
                                        (are-tree-alt-triples tree fold)))
                         (req-lit (or (are-tree-required-literal tree)
                                      (unless fold (are-tree-common-alternate-tail tree))))
                         (req-prefix (when (and anchor-p (not lookarounds) can-prefilter)
                                       (are-tree-leading-literal-prefix tree)))
                         (dfa (when (and anchor-p wide-p (not capture-p)
                                         (zerop assertions) (not (logbitp 0 initial)))
                                (are-build-small-dfa initial atoms next classes ascii-accept fold)))
                         (teddy2 (when (and anchor-p (not lookarounds) can-prefilter
                                            (or dfa (plusp assertions)
                                                (and (not leading) (not leading-range) (not alt-triples))))
                                   (are-tree-teddy2 (if (zerop assertions) tree (are-tree-strip-assertions tree))
                                                    fold (or dfa (plusp assertions))))))
                    (make-are-nfa :initial initial :atoms atoms :next next
                                  :ascii-accept ascii-accept
                                  :leading-range leading-range
                                  :leading-first leading
                                  :leading-second second
                                  :leading-uppercase (are-leading-uppercase leading fold)
                                  :leading-other-uppercase (are-leading-uppercase second fold)
                                  :leading-bytes leading-bytes
                                  :required-literal req-lit
                                  :required-prefix req-prefix
                                  :required-byte (when dfa
                                                   (are-tree-required-char-bounds tree req-lit fold))
                                  :min-width (if dfa (are-nfa-minimum-width tree) 0)
                                  :literal-anchor literal-anchor
                                  :literal-run literal-run
                                  :alt-triples alt-triples
                                  :teddy2 teddy2
                                  :start-probe (when anchored-start
                                                 (are-compile-start-probe tree fold))
                                  :dfa dfa
                                  :start-dfa (when (and anchor-p (zerop assertions) (not lookarounds)
                                                        (not (logbitp 0 initial))
                                                        (not (eq (are-nfa-preference tree) :shorter))
                                                        (<= (length atoms) 12)
                                                        (not leading) (not leading-range)
                                                        (not leading-bytes) (not literal-anchor)
                                                        (not alt-triples) (not teddy2)
                                                        (not req-lit))
                                               (are-build-start-dfa initial atoms next classes ascii-accept fold))
                                  :classes classes :assertions assertions :fold fold
                                  :extractable-p (or simple-span (not (null delimited)) (not (null plan)))
                                  :capture-plan plan :lookarounds lookarounds
                                  :delimited-runs delimited
                                  :absolute-span-p absolute-span
                                  :anchored-start-p anchored-start
                                  :paired-run (when (and absolute-span (not fold))
                                                (are-nfa-build-paired-run tree))
                                  :run (are-nfa-build-run tree absolute-span)
                                  :span-prefix (if simple-span prefix 0)
                                  :span-suffix (if simple-span suffix 0)
                                  :shorter-p (eq (are-nfa-preference tree) :shorter))))))))))))

(declaim (inline are-nfa-anchor-p))
(defun are-nfa-anchor-p (atom text position &optional (begin 0) (end (length text)))
  ;; Bounds describe the subject, not merely a search window: anchors and
  ;; word boundaries must not inspect characters outside it.
  (declare (type simple-string text) (type fixnum position begin end))
  (case atom
    (#.+are-nfa-bos+ (= begin position))
    (#.+are-nfa-bol+ (or (= begin position) (char= (char text (1- position)) #\Newline)))
    (#.+are-nfa-eos+ (= position end))
    (#.+are-nfa-eol+ (or (= position end) (char= (char text position) #\Newline)))
    (otherwise
     (let ((before (and (< begin position)
                        (are-fixed-atom-p +are-word+ (char-code (char text (1- position))))))
           (after (and (< position end)
                       (are-fixed-atom-p +are-word+ (char-code (char text position))))))
       (case atom
         (#.+are-nfa-word-start+ (and (not before) after))
         (#.+are-nfa-word-end+ (and before (not after)))
         (#.+are-nfa-word-boundary+ (not (eql before after)))
         (#.+are-nfa-non-word-boundary+ (eql before after)))))))

(declaim (ftype function are-nfa-direct-lookaround-p))
(declaim (inline are-nfa-assertion-p))
(declaim (ftype function are-nfa-bounded-lookaround-p))
(defun are-nfa-assertion-p (atom data text position &optional (begin 0) (end (length text)))
  (if (= atom +are-nfa-lookaround+)
      (cond ((are-lookaround-direct-state data)
             (are-nfa-direct-lookaround-p data text position))
            ((are-lookaround-direct-max data)
             (are-nfa-bounded-lookaround-p data text position))
            (t
             (let ((index (the fixnum (+ (the fixnum (* (are-lookaround-offset data) *are-lookaround-stride*))
                                         position))))
               (= 1 (sbit (the simple-bit-vector *are-lookaround-results*) index)))))
      (are-nfa-anchor-p atom text position begin end)))

(defun are-nfa-expand-assertions (active assertions atoms next classes text position)
  "Follow the anchors satisfied at POSITION and remove assertion states."
  (declare (type (integer 0 #.most-positive-fixnum) active assertions)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type (simple-array fixnum (*)) next)
           (type simple-vector classes)
           (type simple-string text) (type fixnum position)
           (optimize (speed 3)))
  (let ((pending (logand active assertions))
        (seen 0))
    (declare (type (integer 0 #.most-positive-fixnum) pending seen))
    (loop for index = (if (plusp pending) (are-nfa-low-index pending) (loop-finish))
          do (setf seen (logior seen (ash 1 index)))
             (when (are-nfa-assertion-p (aref atoms index) (svref classes index) text position)
               (setf active (logior active (aref next index))))
             (setf pending (logand active assertions (lognot seen))))
    (logandc2 active assertions)))

(defun are-nfa-class-p (class code fold)
  (declare (type (unsigned-byte 32) code) (optimize (speed 3)))
  (destructuring-bind (negation ranges) class
    (declare (type simple-vector ranges))
    (let* ((upper (if (and fold (<= 97 code 122)) (- code 32) code))
           (inside (loop for range across ranges
                         for low of-type (unsigned-byte 32) = (car range)
                         for high of-type (unsigned-byte 32) = (cdr range)
                           thereis (or (<= low code high) (<= low upper high)))))
      (case negation
        (:except-newline (and (/= code 10) (not inside)))
        (:negated (not inside))
        (otherwise inside)))))

(defun are-wide-nfa-workspace-size (program)
  (* 4 (length (are-wide-nfa-atoms program))))

(defun are-wide-nfa-match-core (program text poll &optional workspace results (base 0) reverse negate
                                                    (begin 0) (end (length text)) exact-start stream-results first-end)
  "Match a large Boolean program with two sparse frontiers in caller scratch.
With FIRST-END, stop at the first acceptance and return the visited position count."
  (declare (type are-wide-nfa program) (type simple-string text)
           (type (or null function) poll)
           (type (or null (simple-array fixnum (*))) workspace)
           (type (or null simple-bit-vector) results) (type fixnum base begin end)
           (optimize (speed 3)))
  (let* ((atoms (are-wide-nfa-atoms program))
         (next (are-wide-nfa-next program))
         (other (are-wide-nfa-other program))
         (classes (are-wide-nfa-classes program))
         (entry (are-wide-nfa-entry program))
         (fold (are-wide-nfa-fold program))
         (anchored (or exact-start
                       (and (null results) (= (aref atoms entry) +are-nfa-bos+))))
         (size (length atoms))
         (length (the fixnum (- end begin)))
         (count-positions (or stream-results first-end))
         (req (when (and (not anchored) (not results) (not count-positions) (>= length 64))
                (are-wide-nfa-required-literal program)))
         (last-start (the fixnum (if count-positions length (- length (are-wide-nfa-minimum-width program)))))
         (needed (are-wide-nfa-workspace-size program))
         (scratch (progn
                    (when (and req (not (are-literal-find text req 0 (length req) fold nil nil poll begin end)))
                      (return-from are-wide-nfa-match-core (values nil 0)))
                    (or workspace (make-array needed :element-type 'fixnum))))
         (front 0)
         (following size)
         (seen (* 2 size))
         (following-seen (* 3 size))
         (tail 0)
         (scanned 0))
    (declare (type fixnum length last-start front following seen following-seen tail scanned))
    (assert (>= (length scratch) needed))
    (fill scratch 0 :start seen :end needed)
    (when (and results (not stream-results))
      (fill results (if negate 1 0) :start base :end (the fixnum (+ base length 1))))
    (flet ((enqueue (id stamp queue marks tail)
             (declare (type fixnum id stamp queue marks tail) (optimize (speed 3)))
             (let ((slot (+ marks id)))
               (if (= stamp (aref scratch slot))
                   tail
                   (progn
                     (setf (aref scratch slot) stamp
                           (aref scratch (+ queue tail)) id)
                     (1+ tail))))))
      (declare (inline enqueue))
      (loop for offset of-type fixnum from 0 to length
            for stamp of-type fixnum from 1
            for position of-type fixnum = (if reverse (- end offset) (+ begin offset))
            for consuming = (< offset length)
            for code of-type (unsigned-byte 32) =
                                                (if consuming
                                                    (let ((character (char text (if reverse (1- position) position))))
                                                      (char-code (if fold (are-fold-c character) character)))
                                                    0)
            do (when (and poll (zerop (logand offset 1023))) (funcall poll))
               (when (and (<= offset last-start) (or (not anchored) (zerop offset)))
                 (setf tail (enqueue entry stamp front seen tail)))
               (when (and (zerop tail) (or anchored (>= offset last-start))) (return))
               (when count-positions (setf scanned (1+ offset)))
               (when stream-results (setf (sbit results (+ base offset)) 0))
               (let ((following-tail 0))
                 (declare (type fixnum following-tail))
                 (loop for cursor of-type fixnum from 0
                       for id = (if (< cursor tail) (aref scratch (+ front cursor)) (loop-finish))
                       for target = (aref next id)
                       for branch = (aref other id)
                       for atom = (aref atoms id)
                       do (cond
                            ((zerop id)
                             (if results
                                 (setf (sbit results (+ base (- position begin))) (if negate 0 1))
                                 (cond (first-end
                                        (return-from are-wide-nfa-match-core (values t scanned)))
                                       ((or (not exact-start) (= offset length))
                                        (return-from are-wide-nfa-match-core t)))))
                            ((>= branch 0)
                             (setf tail (enqueue target stamp front seen tail)
                                   tail (enqueue branch stamp front seen tail)))
                            ((or (<= +are-nfa-bos+ atom +are-nfa-eol+)
                                 (<= +are-nfa-word-start+ atom +are-nfa-lookaround+))
                             (when (are-nfa-assertion-p atom (svref classes id) text position)
                               (setf tail (enqueue target stamp front seen tail))))
                            ((and consuming
                                  (if (= atom +are-nfa-class+)
                                      (are-nfa-class-p (svref classes id) code fold)
                                      (are-fixed-atom-p atom code)))
                             (setf following-tail
                                   (enqueue target (1+ stamp) following following-seen
                                            following-tail)))))
                 (setf tail following-tail))
               (rotatef front following)
               (rotatef seen following-seen)))
    (values nil scanned)))

(defun are-wide-nfa-extract-workspace-size (program)
  (max (* 7 (length (are-wide-nfa-atoms program)))
       (are-wide-nfa-capture-frontier-size program)))

(defun are-wide-nfa-capture-workspace-size (program text)
  "Return the bit scratch size needed for capture dissection."
  (if (are-wide-nfa-capture-plan program) (* 2 (1+ (length text))) 0))

(defun are-wide-nfa-extract-core (program text span poll
                                  &optional workspace capture-bits (begin 0) (end (length text))
                                    windowed-p (scan-begin begin) (scan-end end))
  "Store the first capture, or the whole span on patterns without captures.
Non-default bounds require a program without lookaround or capture dissection.
SCAN-BEGIN and SCAN-END restrict the NFA scan window while preserving TRUE
subject bounds [BEGIN, END) for assertions."
  (declare (type are-wide-nfa program) (type simple-string text)
           (type (simple-array span-word (*)) span)
           (type fixnum begin end scan-begin scan-end)
           (type (or null function) poll)
           (type (or null (simple-array fixnum (*))) workspace)
           (optimize (speed 3)))
  (assert (are-wide-nfa-extractable-p program))
  (let* ((atoms (are-wide-nfa-atoms program))
         (next (are-wide-nfa-next program))
         (other (are-wide-nfa-other program))
         (classes (are-wide-nfa-classes program))
         (entry (are-wide-nfa-entry program))
         (fold (are-wide-nfa-fold program))
         (shorter (are-wide-nfa-shorter-p program))
         (anchored (= (aref atoms entry) +are-nfa-bos+))
         (size (length atoms))
         (req (when (and (not anchored) (not windowed-p) (>= (- end begin) 64))
                (are-wide-nfa-required-literal program)))
         (req-window (when req (are-wide-nfa-req-window program)))
         (leading-range (unless anchored (are-wide-nfa-leading-range program)))
         (second-range (when leading-range (are-wide-nfa-second-range program)))
         (last-start (- scan-end (are-wide-nfa-minimum-width program)))
         (needed (are-wide-nfa-extract-workspace-size program)))
    (declare (type fixnum size last-start needed))
    ;; Required-literal windowing: jump straight to each occurrence of REQ and
    ;; run the wide NFA only on the sound enclosing window.
    (when (and req req-window (null (are-wide-nfa-capture-plan program)) (>= (- end begin) 256))
      (let* ((pre-spec (car req-window))
             (suf-spec (cdr req-window))
             (pre-head (the fixnum (first pre-spec)))
             (pre-atom (second pre-spec))
             (pre-tail (the fixnum (third pre-spec)))
             (suf-head (the fixnum (first suf-spec)))
             (suf-atom (second suf-spec))
             (suf-tail (the fixnum (third suf-spec)))
             (rlen (length req))
             (scratch (or workspace (make-array needed :element-type 'fixnum)))
             (search-pos begin))
        (declare (type fixnum pre-head pre-tail suf-head suf-tail rlen search-pos))
        (let ((suf-run-start end)
              (suf-run-end end))
          (declare (type fixnum suf-run-start suf-run-end))
          (flet ((compute-win-start (req-pos &optional (stop-at begin))
                   (declare (type fixnum req-pos stop-at))
                   (let* ((p0 (max begin (- req-pos pre-head)))
                          (stop-p (max begin (+ stop-at pre-tail)))
                          (p1 (cond
                                ((null pre-atom) p0)
                                ((<= p0 stop-p) p0)
                                ((= (the (unsigned-byte 32) pre-atom) +are-dot+) begin)
                                (t
                                 (let ((atom (the (unsigned-byte 32) pre-atom))
                                       (p p0))
                                   (declare (type fixnum p))
                                   (loop while (> p stop-p)
                                         do (when (and poll (zerop (logand p 4095)))
                                              (funcall poll))
                                         while (are-fixed-atom-p atom (char-code (char text (1- p))))
                                         do (decf p))
                                   p)))))
                     (max begin (- p1 pre-tail))))
                 (compute-win-end (req-end)
                   (declare (type fixnum req-end))
                   (let ((p (min end (+ req-end suf-head))))
                     (declare (type fixnum p))
                     (when (and suf-atom (< p end))
                       (cond
                         ((= (the (unsigned-byte 32) suf-atom) +are-dot+)
                          (setf p end))
                         ((and (<= suf-run-start p) (<= p suf-run-end))
                          (setf p suf-run-end))
                         (t
                          (let ((atom (the (unsigned-byte 32) suf-atom))
                                (start-p p))
                            (declare (type fixnum start-p))
                            (loop while (< p end)
                                  do (when (and poll (zerop (logand p 4095)))
                                       (funcall poll))
                                  while (are-fixed-atom-p atom (char-code (char text p)))
                                  do (incf p))
                            (setf suf-run-start start-p
                                  suf-run-end p)))))
                     (min end (+ p suf-tail)))))
            (loop while (< search-pos end)
                  do (multiple-value-bind (req-pos req-end)
                         (are-literal-find text req 0 rlen fold nil nil poll search-pos end)
                       (unless req-pos (return-from are-wide-nfa-extract-core nil))
                       (let* ((win-start (compute-win-start (the fixnum req-pos)))
                              (win-end (compute-win-end (the fixnum req-end)))
                              (probe-pos (1+ (the fixnum req-pos)))
                              (next-search (if (= win-end end) end probe-pos)))
                         (declare (type fixnum win-start win-end probe-pos next-search))
                         ;; Merge any overlapping or adjacent REQ occurrences whose window
                         ;; touches [win-start, win-end] so leftmost-longest matches are exact.
                         (when (< win-end end)
                           (loop while (< probe-pos end)
                                 do (multiple-value-bind (next-pos next-end)
                                        (are-literal-find text req 0 rlen fold nil nil poll probe-pos end)
                                      (unless next-pos
                                        (setf next-search end)
                                        (return))
                                      (let ((next-ws (compute-win-start (the fixnum next-pos) win-end)))
                                        (declare (type fixnum next-ws))
                                        (if (<= next-ws win-end)
                                            (let ((ext (compute-win-end (the fixnum next-end))))
                                              (declare (type fixnum ext))
                                              (when (> ext win-end) (setf win-end ext))
                                              (if (= win-end end)
                                                  (progn
                                                    (setf next-search end)
                                                    (return))
                                                  (setf probe-pos (1+ (the fixnum next-pos))
                                                        next-search probe-pos)))
                                            (progn
                                              (setf next-search (the fixnum next-pos))
                                              (return)))))))
                         (when (are-wide-nfa-extract-core program text span poll scratch capture-bits
                                                          begin end t win-start win-end)
                           (return-from are-wide-nfa-extract-core t))
                         (setf search-pos next-search))))
            (return-from are-wide-nfa-extract-core nil)))))
    (let* ((scratch (progn
                      (when (and req (not (are-literal-find text req 0 (length req) fold nil nil poll scan-begin scan-end)))
                        (return-from are-wide-nfa-extract-core nil))
                      (or workspace (make-array needed :element-type 'fixnum))))
           (front 0)
           (following (* 2 size))
           (stack (* 4 size))
           (visited (* 5 size))
           (queued (* 6 size))
           (tail 0)
           (best-start (1+ scan-end))
           (best-end 0)
           (position scan-begin)
           (stamp 0))
      (declare (type fixnum front following stack visited queued tail best-start best-end position stamp))
      (assert (>= (length scratch) needed))
      (fill scratch 0 :start visited :end (* 7 size))
      (loop while (<= position scan-end)
            do (when (and (zerop tail) (> best-start scan-end) leading-range)
                 (let ((lo1 (the (unsigned-byte 32) (car leading-range)))
                       (hi1 (the (unsigned-byte 32) (cdr leading-range)))
                       (limit (1+ last-start)))
                   (declare (type fixnum limit))
                   (loop
                     (when (>= position limit) (return-from are-wide-nfa-extract-core nil))
                     (let ((hit (are-seek-range text position limit lo1 hi1 nil poll)))
                       (unless hit (return-from are-wide-nfa-extract-core nil))
                       (setf position (the fixnum hit))
                       (if second-range
                           (let ((lo2 (the (unsigned-byte 32) (car second-range)))
                                 (hi2 (the (unsigned-byte 32) (cdr second-range))))
                             (if (and (< (1+ position) scan-end)
                                      (let ((c2 (char-code (char text (1+ position)))))
                                        (<= lo2 c2 hi2)))
                                 (return)
                                 (progn
                                   (incf position)
                                   (when (and poll (zerop (logand position 4095)))
                                     (funcall poll)))))
                           (return))))))
               (incf stamp)
               (let* ((consuming (< position scan-end))
                      (code (if consuming
                                (let ((character (char text position)))
                                  (char-code (if fold (are-fold-c character) character)))
                                0))
                      (following-tail 0))
                 (declare (type (unsigned-byte 32) code) (type fixnum following-tail))
                 (when (and poll (zerop (logand (1- stamp) 1023))) (funcall poll))
                 ;; Finish each seed's closure before advancing to the next seed.
                 ;; This keeps the next frontier ordered by origin and makes the
                 ;; first visit to a state the one with the earliest origin.
                 (flet ((advance (seed origin)
                          (declare (type fixnum seed origin))
                          (let ((depth 0))
                            (declare (type fixnum depth))
                            (flet ((push-state (id)
                                     (declare (type fixnum id))
                                     (unless (= stamp (aref scratch (+ visited id)))
                                       (setf (aref scratch (+ visited id)) stamp
                                             (aref scratch (+ stack depth)) id)
                                       (incf depth))))
                              (declare (inline push-state))
                              (push-state seed)
                              (loop for id = (if (plusp depth) (aref scratch (+ stack (decf depth))) (loop-finish))
                                    for target = (aref next id)
                                    for branch = (aref other id)
                                    for atom = (aref atoms id)
                                    do (cond
                                         ((zerop id)
                                          (when (or (< origin best-start) (not shorter))
                                            (setf best-start origin best-end position)))
                                         ((>= branch 0)
                                          (push-state target)
                                          (push-state branch))
                                         ((or (<= +are-nfa-bos+ atom +are-nfa-eol+)
                                              (<= +are-nfa-word-start+ atom +are-nfa-lookaround+))
                                          (when (are-nfa-assertion-p atom (svref classes id) text position begin end)
                                            (push-state target)))
                                         ((and consuming
                                               (/= stamp (aref scratch (+ queued target)))
                                               (if (= atom +are-nfa-class+)
                                                   (are-nfa-class-p (svref classes id) code fold)
                                                   (are-fixed-atom-p atom code)))
                                          (setf (aref scratch (+ queued target)) stamp
                                                (aref scratch (+ following following-tail)) target
                                                (aref scratch (+ following following-tail 1)) origin)
                                          (incf following-tail 2))))))))
                   (loop for cursor of-type fixnum from 0 below tail by 2
                         for origin = (aref scratch (+ front cursor 1))
                         while (or (< origin best-start) (and (= origin best-start) (not shorter)))
                         do (advance (aref scratch (+ front cursor)) origin))
                   (when (and (<= position last-start) (< position best-start)
                              (or (not anchored) (= position begin)))
                     (advance entry position)))
                 (setf tail following-tail))
               (rotatef front following)
               (when (and (zerop tail) (or anchored (>= position last-start) (<= best-start scan-end)))
                 (return))
               (incf position))
      (when (<= best-start scan-end)
        (let ((plan (are-wide-nfa-capture-plan program)))
          (if plan
              ;; Dissection visits positions within the selected whole match;
              ;; its bit scratch need not scale with the surrounding subject.
              (let* ((needed-bits (* 2 (1+ (- best-end best-start))))
                     (bits (or capture-bits (make-array needed-bits :element-type 'bit))))
                (assert (>= (length bits) needed-bits))
                (multiple-value-bind (start end)
                    (are-nfa-dissect-capture plan text best-start best-end poll nil nil scratch bits)
                  (when start
                    (setf (aref span 0) start (aref span 1) end)
                    t)))
              (progn
                (setf (aref span 0) (+ best-start (are-wide-nfa-span-prefix program))
                      (aref span 1) (- best-end (are-wide-nfa-span-suffix program)))
                t)))))))

(defun are-nfa-step (active code atoms next classes fold)
  "Collect the destinations of every active state matching CODE."
  (declare (type (integer 0 #.most-positive-fixnum) active)
           (type (unsigned-byte 32) code)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type (simple-array fixnum (*)) next)
           (type simple-vector classes)
           (optimize (speed 3)))
  (let ((following 0))
    (declare (type (integer 0 #.most-positive-fixnum) following))
    (loop for index = (if (plusp active) (are-nfa-low-index active) (loop-finish))
          for atom = (aref atoms index)
          do (when (if (= atom +are-nfa-class+)
                       (are-nfa-class-p (svref classes index) code fold)
                       (are-fixed-atom-p atom code))
               (setf following (logior following (aref next index))))
             (setf active (logand active (1- active))))
    following))

(defun are-nfa-leading-literal (initial atoms &optional classes fold)
  "Return up to two possible start literals when CLASSES is supplied."
  (declare (type (integer 0 #.most-positive-fixnum) initial)
           (type (simple-array (unsigned-byte 32) (*)) atoms)
           (type (or null simple-vector) classes))
  (when (and (plusp initial) (not (logbitp 0 initial)))
    (let ((first nil)
          (second nil))
      (flet ((include-code (code)
               (when (and fold (<= 65 code 90)) (incf code 32))
               (cond ((>= code char-code-limit)
                      (return-from are-nfa-leading-literal nil))
                     ((null first) (setf first code))
                     ((or (eql first code) (eql second code)))
                     ((and classes (null second)) (setf second code))
                     (t (return-from are-nfa-leading-literal nil)))))
        (loop for bits = initial then (logand bits (1- bits))
              for index = (if (plusp bits) (are-nfa-low-index bits) (loop-finish))
              for code = (aref atoms index)
              do (cond ((and classes (= code +are-nfa-class+))
                        (destructuring-bind (negation ranges) (svref classes index)
                          (when negation (return-from are-nfa-leading-literal nil))
                          (loop for (low . high) across ranges
                                do (when (> (- high low) 1)
                                     (return-from are-nfa-leading-literal nil))
                                   (include-code low)
                                   (unless (= low high) (include-code high)))))
                       ((and classes (logtest +are-packed-bracket+ code))
                        (let ((low (ldb (byte 7 0) code))
                              (high (ldb (byte 7 7) code)))
                          (unless (or (logbitp 14 code) (<= (- high low) 1))
                            (return-from are-nfa-leading-literal nil))
                          (include-code low)
                          (include-code high)))
                       (t (include-code code)))))
      (values (when first (code-char first)) (when second (code-char second))))))

(defun are-nfa-match-ascii-p (program bytes start end poll)
  "Test an assertion-free NFA against an already validated ASCII span."
  (declare (type are-nfa program)
           (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end)
           (type (or null function) poll)
           (optimize (speed 3)))
  (let ((initial (are-nfa-initial program))
        (next (are-nfa-next program))
        (ascii-accept (are-nfa-ascii-accept program))
        (active 0))
    (declare (type (integer 0 #.most-positive-fixnum) active))
    (loop for index of-type fixnum from start below end
          do (when (and poll (> index start) (zerop (logand (- index start) 1023)))
               (funcall poll))
             (setf active (logior active initial))
             (when (logbitp 0 active) (return t))
             (let ((code (aref bytes index)))
               (setf active (are-nfa-step-ascii active code next ascii-accept)))
          finally (return (logbitp 0 (logior active initial))))))

(defun are-nfa-stable-range (code active following next ascii-accept)
  "Find the contiguous ASCII interval containing CODE with the same transition."
  (declare (type (unsigned-byte 32) code)
           (type (integer 0 #.most-positive-fixnum) active following)
           (type (simple-array fixnum (*)) next)
           (type (simple-array fixnum (128)) ascii-accept)
           (optimize (speed 3)))
  (when (> code 127) (return-from are-nfa-stable-range (values code code)))
  (flet ((same-transition-p (candidate)
           (declare (type (integer 0 127) candidate))
           (= following (are-nfa-step-ascii active candidate next ascii-accept))))
    (values (loop for low of-type fixnum from (1- code) downto 0
                  while (same-transition-p low)
                  finally (return (1+ low)))
            (loop for high of-type fixnum from (1+ code) to 127
                  while (same-transition-p high)
                  finally (return (1- high))))))

(defun are-nfa-anchor-match-p (anchor text fold poll)
  "Boolean match by seeking ANCHOR's mandatory literal and verifying prefix/suffix locally.
When the anchor literal is 1 ASCII byte, FOLD is NIL, and REV-PREFIX requires a
non-nullable ASCII range immediately before it (e.g. [0-9]{1,3}\\.), promotes the
seek to ARE-SEEK-RANGE-LIT to eliminate false positives on common delimiters.
Returns (VALUES MATCHED HANDLED); falls back to (VALUES NIL NIL) if local
verification exceeds 64 steps on one candidate or 16,384 steps total."
  (declare (type are-literal-anchor anchor) (type simple-string text)
           (type (or null function) poll) (optimize (speed 3)))
  (let* ((lit (are-literal-anchor-literal anchor))
         (lit-len (length lit))
         (pair (are-literal-anchor-pair anchor))
         (rev-prefix (are-literal-anchor-rev-prefix anchor))
         (suffix (are-literal-anchor-suffix anchor))
         (length (length text))
         (pre-range (when (and (not fold) (= lit-len 1) rev-prefix
                               (zerop (are-nfa-assertions rev-prefix))
                               (not (logbitp 0 (are-nfa-initial rev-prefix))))
                      (let ((r (are-nfa-leading-range rev-prefix)))
                        (when (and r (<= 0 (the fixnum (car r)) (the fixnum (cdr r)) 127)
                                   (< (char-code (char lit 0)) 128))
                          r))))
         (pre-low (if pre-range (car pre-range) 0))
         (pre-high (if pre-range (cdr pre-range) 0))
         (lit0-code (if pre-range (char-code (char lit 0)) 0))
         (total-budget 16384))
    (declare (type fixnum lit-len length total-budget)
             (type (unsigned-byte 8) pre-low pre-high lit0-code))
    (flet ((verify-backward (program end-pos)
             (declare (type are-nfa program) (type fixnum end-pos))
             (let ((active (are-nfa-initial program))
                   (atoms (are-nfa-atoms program))
                   (next (are-nfa-next program))
                   (classes (are-nfa-classes program))
                   (ascii-accept (are-nfa-ascii-accept program))
                   (assertions (are-nfa-assertions program))
                   (steps 0))
               (declare (type (integer 0 #.most-positive-fixnum) active assertions)
                        (type fixnum steps))
               (when (plusp (logand active assertions))
                 (setf active (are-nfa-expand-assertions active assertions atoms next classes text end-pos)))
               (when (logbitp 0 active) (return-from verify-backward :match))
               (when (zerop active) (return-from verify-backward :miss))
               (loop for i of-type fixnum from (1- end-pos) downto 0
                     do (when (or (>= steps 64) (minusp (decf total-budget)))
                          (return :budget))
                        (incf steps)
                        (let* ((ch (char text i))
                               (raw (char-code ch)))
                          (setf active
                                (if (< raw 128)
                                    (are-nfa-step-ascii active raw next ascii-accept)
                                    (are-nfa-step active
                                                  (char-code (if fold (are-fold-c ch) ch))
                                                  atoms next classes fold))))
                        (when (plusp (logand active assertions))
                          (setf active (are-nfa-expand-assertions active assertions atoms next classes text i)))
                        (when (logbitp 0 active) (return :match))
                        (when (zerop active) (return :miss))
                     finally (return :miss))))
           (verify-forward (program start-pos)
             (declare (type are-nfa program) (type fixnum start-pos))
             (let ((active (are-nfa-initial program))
                   (atoms (are-nfa-atoms program))
                   (next (are-nfa-next program))
                   (classes (are-nfa-classes program))
                   (ascii-accept (are-nfa-ascii-accept program))
                   (assertions (are-nfa-assertions program))
                   (steps 0))
               (declare (type (integer 0 #.most-positive-fixnum) active assertions)
                        (type fixnum steps))
               (when (plusp (logand active assertions))
                 (setf active (are-nfa-expand-assertions active assertions atoms next classes text start-pos)))
               (when (logbitp 0 active) (return-from verify-forward :match))
               (when (zerop active) (return-from verify-forward :miss))
               (loop for i of-type fixnum from start-pos below length
                     do (when (or (>= steps 64) (minusp (decf total-budget)))
                          (return :budget))
                        (incf steps)
                        (let* ((ch (char text i))
                               (raw (char-code ch)))
                          (setf active
                                (if (< raw 128)
                                    (are-nfa-step-ascii active raw next ascii-accept)
                                    (are-nfa-step active
                                                  (char-code (if fold (are-fold-c ch) ch))
                                                  atoms next classes fold))))
                        (when (plusp (logand active assertions))
                          (setf active (are-nfa-expand-assertions active assertions atoms next classes text (the fixnum (1+ i)))))
                        (when (logbitp 0 active) (return :match))
                        (when (zerop active) (return :miss))
                     finally (return :miss)))))
      (when (and poll pre-range)
        (funcall poll))
      (loop for pos of-type fixnum = (if pre-range 1 0) then (the fixnum (1+ hit))
            for nil = (unless (<= (the fixnum (+ pos lit-len)) length) (loop-finish))
            for hit = (cond
                        (pre-range
                         (let ((prev (are-seek-range-lit text (the fixnum (1- pos)) length
                                                         pre-low pre-high lit0-code poll)))
                           (when prev (the fixnum (1+ prev)))))
                        ((and pair (not poll) (typep text 'simple-base-string)
                              (>= (the fixnum (- length pos)) 64))
                         (are-find-literal-with-pair text pos length lit lit-len pair))
                        (t
                         (are-literal-find text lit 0 lit-len fold nil nil poll pos length)))
            unless hit return (values nil t)
              do (let ((pre-res (if rev-prefix (verify-backward rev-prefix hit) :match)))
                   (when (eq pre-res :budget)
                     (return (values nil nil)))
                   (when (eq pre-res :match)
                     (let ((suf-res (if suffix (verify-forward suffix (the fixnum (+ hit lit-len))) :match)))
                       (when (eq suf-res :budget)
                         (return (values nil nil)))
                       (when (eq suf-res :match)
                         (return (values t t))))))
            finally (return (values nil t))))))

(defun are-nfa-match-core (program text poll)
  "Test for any match in one pass. PROGRAM is immutable and reusable.
Execution follows a tiered pre-filter pipeline before falling back to the NFA:
  1. Interior/suffix literal anchoring (ARE-NFA-ANCHOR-MATCH-P) with local
     reverse-prefix / forward-suffix verification and bounded step budget.
  2. SIMD candidate seek (2-branch triples, required literal, 2-byte Teddy,
     leading literal/range/8-byte start set) to skip non-matching spans.
  3. Stack-allocated 64-state lazy ASCII DFA (zero heap consing) for assertion-
     free programs, with SIMD stable-range skipping on self-looping ASCII
     transitions, inline Thompson steps on non-ASCII characters, and fallback
     to the bit-parallel Thompson NFA loop on 64-state cache overflow."
  (declare (ignorable poll)
           (type are-nfa program) (type simple-string text)
           (type (or null function) poll) (optimize (speed 3)))
  (let* ((initial (are-nfa-initial program))
         (atoms (are-nfa-atoms program))
         (next (are-nfa-next program))
         (classes (are-nfa-classes program))
         (ascii-accept (are-nfa-ascii-accept program))
         (assertions (are-nfa-assertions program))
         (fold (are-nfa-fold program))
         (length (length text))
         (anchored (are-nfa-anchored-start-p program))
         (seek-p (and (not anchored) (>= length 64)))
         (assert-seek-p (and (not anchored) (plusp assertions)))
         (req (when (or seek-p assert-seek-p) (are-nfa-required-literal program)))
         (range (when seek-p (are-nfa-leading-range program)))
         (leading (when (or seek-p assert-seek-p) (are-nfa-leading-first program)))
         (second (when (or seek-p assert-seek-p) (are-nfa-leading-second program)))
         (uppercase (when (or seek-p assert-seek-p) (are-nfa-leading-uppercase program)))
         (other-uppercase (when (or seek-p assert-seek-p) (are-nfa-leading-other-uppercase program)))
         (teddy2 (when (and (or seek-p assert-seek-p)
                            (or *are-vector-probe-teddy2*
                                (and *are-swar-probe-teddy2* (typep text 'simple-base-string))
                                assert-seek-p))
                   (are-nfa-teddy2 program)))
         (leading-bytes (when (and seek-p (not teddy2)) (are-nfa-leading-bytes program)))
         (anchor (when (or seek-p assert-seek-p) (are-nfa-literal-anchor program)))
         (alt-triples (when seek-p (are-nfa-alt-triples program)))
         (previous-code -1)
         (previous-active 0)
         (previous-following 0)
         (active 0)
         (start-position 0))
    (declare (type (integer 0 #.most-positive-fixnum) active previous-active previous-following)
             (type fixnum previous-code start-position)
             (ignorable initial atoms classes fold next assertions ascii-accept
                        previous-code previous-active previous-following
                        active start-position uppercase other-uppercase leading second range
                        leading-bytes teddy2 anchor alt-triples))
    (when anchor
      (multiple-value-bind (matched handled) (are-nfa-anchor-match-p anchor text fold poll)
        (when handled (return-from are-nfa-match-core matched))))
    (when (and assert-seek-p teddy2 (not poll) (typep text 'simple-base-string))
      (let ((hit (cond
                   ((< length 2) nil)
                   ((and (>= length 33) *are-vector-probe-teddy2*)
                    (funcall (the function *are-vector-probe-teddy2*) text 0 (1- length)
                             (svref teddy2 0) (svref teddy2 1)
                             (svref teddy2 2) (svref teddy2 3)))
                   ((and (>= length 17) *are-vector-probe-short-teddy2*)
                    (funcall (the function *are-vector-probe-short-teddy2*) text (1- length) teddy2))
                   (t (are-seek-teddy2 text 0 length teddy2 nil)))))
        (unless hit (return-from are-nfa-match-core nil))
        (setf start-position (the fixnum hit))))
    (when alt-triples
      (let ((hit (are-seek-two-triples text 0 length
                                       (svref alt-triples 0) (svref alt-triples 1)
                                       (svref alt-triples 2) (svref alt-triples 3)
                                       (svref alt-triples 4) (svref alt-triples 5)
                                       (svref alt-triples 6) (svref alt-triples 7)
                                       poll)))
        (unless hit (return-from are-nfa-match-core nil))
        (setf start-position (max 0 (the fixnum (- (the fixnum hit) (the fixnum (svref alt-triples 8))))))))
    (when (and req (not anchor)
               (or (and (not leading) (not range)) (>= (length req) 2))
               (not (are-literal-find text req 0 (length req) fold nil nil poll)))
      (return-from are-nfa-match-core nil))
    ;; For assertion-free programs on longer subjects, use a stack-local 64-state
    ;; lazy ASCII DFA (8 KiB) to avoid per-byte NFA bit-looping on mixed text.
    (when (and (zerop assertions) (>= length 256) (not (logbitp 0 initial)))
      (let ((state-masks (make-array 64 :element-type 'fixnum :initial-element 0))
            (trans (make-array 8192 :element-type '(unsigned-byte 8) :initial-element 255))
            (num-states 1)
            (dfa-state 0)
            (zero-run 16))
        (declare (dynamic-extent state-masks trans)
                 (type (simple-array fixnum (64)) state-masks)
                 (type (simple-array (unsigned-byte 8) (8192)) trans)
                 (type (integer 0 64) num-states dfa-state)
                 (type fixnum zero-run)
                 (ignorable state-masks trans num-states dfa-state zero-run))
        (setf (aref state-masks 0) initial)
        (macrolet ((dfa-scan ()
                     '(block dfa-overflow
                       (loop for position of-type fixnum from start-position below length
                             do (when (and poll (zerop (logand position 4095))) (funcall poll))
                                (if (zerop dfa-state)
                                    (if (>= zero-run 16)
                                        (progn
                                          (when (and leading
                                                     (are-leading-literal-miss-p (char text position) leading second uppercase other-uppercase))
                                            (setf position (or (are-seek-literal leading text (1+ position) length poll second uppercase other-uppercase)
                                                               (return-from are-nfa-match-core nil))))
                                          (when range
                                            (setf position (or (are-seek-range text position length (car range) (cdr range) fold poll)
                                                               (return-from are-nfa-match-core nil))))
                                          (when teddy2
                                            (setf position (or (are-seek-teddy2 text position length teddy2 poll)
                                                               (return-from are-nfa-match-core nil))))
                                          (when leading-bytes
                                            (setf position (or (are-seek-bytes8 text position length leading-bytes poll)
                                                               (return-from are-nfa-match-core nil))))
                                          (setf zero-run 0))
                                        (incf zero-run))
                                    (setf zero-run 0))
                                (let* ((character (char text position))
                                       (raw-code (char-code character)))
                                  (if (< raw-code 128)
                                      (let* ((slot (the fixnum (+ (ash dfa-state 7) raw-code)))
                                             (next-id (aref trans slot)))
                                        (cond
                                          ((< next-id 64)
                                           (when (and (zerop (logand position 255)) *are-vector-probe*
                                                      (> (- length position) 64)
                                                      (= next-id dfa-state)
                                                      (plusp dfa-state))
                                             (let* ((cur-mask (aref state-masks dfa-state))
                                                    (step-mask (are-nfa-step-ascii cur-mask raw-code next ascii-accept)))
                                               (when (= cur-mask (if anchored step-mask (logior step-mask initial)))
                                                 (multiple-value-bind (low high)
                                                     (are-nfa-stable-range raw-code cur-mask step-mask next ascii-accept)
                                                   (let ((limit (if poll (are-poll-chunk-end position length) length)))
                                                     (setf position
                                                           (1- (or (are-probe-characters text (1+ position) limit low high t nil)
                                                                   limit))))))))
                                           (setf dfa-state next-id))
                                          ((= next-id 254)
                                           (return-from are-nfa-match-core t))
                                          ((= next-id 253)
                                           (return-from are-nfa-match-core nil))
                                          (t
                                           (let ((following (are-nfa-step-ascii (aref state-masks dfa-state) raw-code next ascii-accept)))
                                             (cond
                                               ((logbitp 0 following)
                                                (setf (aref trans slot) 254)
                                                (return-from are-nfa-match-core t))
                                               ((zerop following)
                                                (let ((dead (if anchored 253 0)))
                                                  (setf (aref trans slot) dead)
                                                  (if anchored
                                                      (return-from are-nfa-match-core nil)
                                                      (setf dfa-state 0))))
                                               (t
                                                (let* ((eff (if anchored following (logior following initial)))
                                                       (found (loop for id of-type fixnum from 1 below num-states
                                                                    when (= (aref state-masks id) eff)
                                                                      return id)))
                                                  (unless found
                                                    (if (< num-states 64)
                                                        (setf found num-states
                                                              (aref state-masks num-states) eff
                                                              num-states (1+ num-states))
                                                        (progn
                                                          (setf active following
                                                                start-position (1+ position))
                                                          (return-from dfa-overflow nil))))
                                                  (setf (aref trans slot) found
                                                        dfa-state found))))))))
                                      (let* ((code (char-code (if fold (are-fold-c character) character)))
                                             (following (are-nfa-step (aref state-masks dfa-state) code atoms next classes fold)))
                                        (cond
                                          ((logbitp 0 following)
                                           (return-from are-nfa-match-core t))
                                          ((zerop following)
                                           (if anchored
                                               (return-from are-nfa-match-core nil)
                                               (setf dfa-state 0)))
                                          (t
                                           (let* ((eff (if anchored following (logior following initial)))
                                                  (found (loop for id of-type fixnum from 1 below num-states
                                                               when (= (aref state-masks id) eff)
                                                                 return id)))
                                             (unless found
                                               (if (< num-states 64)
                                                   (setf found num-states
                                                         (aref state-masks num-states) eff
                                                         num-states (1+ num-states))
                                                   (progn
                                                     (setf active following
                                                           start-position (1+ position))
                                                     (return-from dfa-overflow nil))))
                                             (setf dfa-state found)))))))
                             finally (when (and poll (zerop (logand length 4095))) (funcall poll))
                                     (return-from are-nfa-match-core nil)))))
          (%with-string-layout text
            (dfa-scan)))))
    ;; Select the string layout once before entering the scan loop.
    (macrolet ((scan ()
                 '(loop for position of-type fixnum from start-position to length
                   do (when (and poll (zerop (logand position 4095))) (funcall poll))
                   (when (and teddy2 (zerop active) (< position length))
                     (setf position (or (are-seek-teddy2 text position length teddy2 poll)
                                        (return nil))))
                   (when (and (not teddy2) leading (zerop active) (< position length)
                              (are-leading-literal-miss-p (char text position) leading second uppercase other-uppercase))
                     (setf position (or (are-seek-literal leading text (1+ position) length poll second uppercase other-uppercase)
                                        (return nil))))
                   (when (and range (zerop active) (< position length))
                     (setf position (or (are-seek-range text position length (car range) (cdr range) fold poll)
                                        (return nil))))
                   (if anchored
                       (when (zerop position) (setf active initial))
                       (setf active (logior active initial)))
                   (when (plusp (logand active assertions))
                     (setf active (are-nfa-expand-assertions active assertions atoms next classes text position)))
                   (when (logbitp 0 active) (return t))
                   (when (or (= position length) (and anchored (zerop active))) (return nil))
                   (let* ((character (char text position))
                          (raw-code (char-code character)))
                     (if (< raw-code 128)
                         (unless (and (= raw-code previous-code) (= active previous-active))
                           (setf previous-code raw-code
                                 previous-active active
                                 previous-following (are-nfa-step-ascii active raw-code next ascii-accept)))
                         (let ((code (char-code (if fold (are-fold-c character) character))))
                           (unless (and (= code previous-code) (= active previous-active))
                             (setf previous-code code
                                   previous-active active
                                   previous-following (are-nfa-step active code atoms next classes fold)))))
                     ;; Sample stable transitions infrequently to bound setup work on mixed text.
                     ;; The same nonaccepting state set must recur without evaluating assertions.
                     (when (and (zerop (logand position 255)) *are-vector-probe*
                                (> (- length position) 64)
                                (plusp previous-following)
                                (zerop (logand active assertions))
                                (= active (if anchored previous-following
                                              (logior previous-following initial))))
                       (multiple-value-bind (low high)
                           (are-nfa-stable-range raw-code active previous-following next ascii-accept)
                         (let ((limit (if poll
                                          (are-poll-chunk-end position length)
                                          length)))
                           (setf position
                                 (1- (or (are-probe-characters text (1+ position) limit low high t nil)
                                         limit))))))
                     (setf active previous-following)))))
      (%with-string-layout text
        (scan)))))

(declaim (inline are-nfa-tag-states))
(defun are-nfa-tag-states (bits present tag positions shorter)
  (declare (type (integer 0 #.most-positive-fixnum) bits present)
           (type fixnum tag) (type (simple-array fixnum (*)) positions)
           (optimize (speed 3)))
  (let ((changed 0))
    (declare (type (integer 0 #.most-positive-fixnum) changed))
    (loop for state = (if (plusp bits) (are-nfa-low-index bits) (loop-finish))
          for rest = (logand bits (1- bits))
          do (when (or (not (logbitp state present))
                       (if shorter (< tag (aref positions state))
                           (> tag (aref positions state))))
               (setf (aref positions state) tag
                     changed (logior changed (logxor bits rest))))
             (setf bits rest))
    changed))

(defun are-nfa-find (program text poll origins next-origins
                     &optional (subject-start 0) (subject-end (length text)))
  "Return the leftmost match's offsets. The two origin arrays are disjoint scratch.
Non-default SUBJECT-START/SUBJECT-END require a program without lookaround."
  (declare (ignorable poll next-origins)
           (type are-nfa program) (type simple-string text)
           (type fixnum subject-start subject-end)
           (type (simple-array fixnum (*)) origins next-origins)
           (type (or null function) poll) (optimize (speed 3)))
  (let ((sdfa (and (not poll) (<= (- subject-end subject-start) 4096)
                   (are-nfa-start-dfa program))))
    (when sdfa
      (return-from are-nfa-find (are-start-dfa-find sdfa text subject-start subject-end))))
  (let* ((initial (are-nfa-initial program))
         (atoms (are-nfa-atoms program))
         (next (are-nfa-next program))
         (classes (are-nfa-classes program))
         (ascii-accept (are-nfa-ascii-accept program))
         (assertions (are-nfa-assertions program))
         (fold (are-nfa-fold program))
         (shorter (are-nfa-shorter-p program))
         (anchored (are-nfa-anchored-start-p program))
         (length subject-end)
         (span-length (- subject-end subject-start))
         (seek-p (and (not anchored) (>= span-length 64)))
         (range (when seek-p (are-nfa-leading-range program)))
         (leading (are-nfa-leading-first program))
         (second (are-nfa-leading-second program))
         (uppercase (are-nfa-leading-uppercase program))
         (other-uppercase (are-nfa-leading-other-uppercase program))
         (teddy2 (when (and seek-p (or *are-vector-probe-teddy2*
                                       (typep text 'simple-base-string)))
                   (are-nfa-teddy2 program)))
         (req (when seek-p (are-nfa-required-literal program)))
         (req-prefix (when (not anchored) (are-nfa-required-prefix program)))
         (best-start most-positive-fixnum)
         (best-end -1)
         (active 0))
    (declare (type fixnum length span-length best-start best-end)
             (type (integer 0 #.most-positive-fixnum) active)
             (ignorable initial length active atoms next classes ascii-accept assertions fold shorter anchored
                        seek-p range leading second uppercase other-uppercase teddy2 req-prefix))
    (when (and req
               (not (and req-prefix (string= req req-prefix)))
               (or (and (not leading) (not range)) (>= (length req) 2))
               (not (are-literal-find text req 0 (length req) fold nil nil poll subject-start subject-end)))
      (return-from are-nfa-find nil))
    (flet ((uniform-origin-p (bits)
             (declare (type (integer 1 #.most-positive-fixnum) bits))
             (let* ((first-state (are-nfa-low-index bits))
                    (first-origin (aref origins first-state))
                    (rest (logand bits (1- bits))))
               (declare (type fixnum first-origin)
                        (type (integer 0 #.most-positive-fixnum) rest))
               (loop for state = (if (plusp rest) (are-nfa-low-index rest) (loop-finish))
                     always (= first-origin (aref origins state))
                     do (setf rest (logand rest (1- rest)))))))
      (declare (inline uniform-origin-p) (ignorable #'uniform-origin-p))
      (macrolet ((scan ()
                   '(loop for position of-type fixnum from subject-start to length
                     do (when (and poll (zerop (logand position 4095))) (funcall poll))
                     (when (and (zerop active) (< best-start position)) (return))
                     (when (and req-prefix (zerop active) (< position length))
                       (setf position (or (are-literal-find text req-prefix 0 (length req-prefix)
                                                            fold nil nil poll position length)
                                          (return))))
                     (when (and (not req-prefix) teddy2 (zerop active) (< position length))
                       (setf position (or (are-seek-teddy2 text position length teddy2 poll)
                                          (return))))
                     (when (and (not req-prefix) (not teddy2) leading seek-p (zerop active) (< position length)
                                (are-leading-literal-miss-p (char text position) leading second uppercase other-uppercase))
                       (setf position (or (are-seek-literal leading text (1+ position) length poll second uppercase other-uppercase)
                                          (return))))
                     (when (and range (zerop active) (< position length))
                       (setf position (or (are-seek-range text position length (car range) (cdr range) fold poll)
                                          (return))))
                     (unless (and leading (zerop active) (< position length)
                                  (are-leading-literal-miss-p (char text position) leading second uppercase other-uppercase))
                       (when (if anchored (= position subject-start) (<= position best-start))
                         (setf active (logior active (are-nfa-tag-states initial active position origins t))))
                       (when (plusp (logand active assertions))
                         (loop with pending of-type (integer 0 #.most-positive-fixnum)
                                 = (logand active assertions)
                               for index = (if (plusp pending) (are-nfa-low-index pending) (loop-finish))
                               do (setf pending (logand pending (1- pending)))
                                  (when (are-nfa-assertion-p (aref atoms index) (svref classes index) text position
                                                             subject-start subject-end)
                                    (let ((added (are-nfa-tag-states (aref next index) active
                                                                     (aref origins index) origins t)))
                                      (setf active (logior active added)
                                            pending (logior pending (logand assertions added)))))))
                       (when (logbitp 0 active)
                         (let ((start (aref origins 0)))
                           (when (or (< start best-start) (and (= start best-start) (not shorter)))
                             (setf best-start start best-end position))))
                       (when (or (= position length) (and anchored (zerop active))) (return))
                       (let* ((character (char text position))
                              (raw-code (char-code character))
                              (live (logandc2 active (logior assertions 1)))
                              (following 0))
                         (declare (type (integer 0 #.most-positive-fixnum) live following))
                         (if (< raw-code 128)
                             (let ((matched (logand live (aref ascii-accept raw-code))))
                               (declare (type (integer 0 #.most-positive-fixnum) matched))
                               (loop for index = (if (plusp matched) (are-nfa-low-index matched) (loop-finish))
                                     for start = (aref origins index)
                                     do (when (or (< start best-start)
                                                  (and (= start best-start) (not shorter)))
                                          (setf following
                                                (logior following
                                                        (are-nfa-tag-states (aref next index) following
                                                                            start next-origins t))))
                                        (setf matched (logand matched (1- matched)))))
                             (let ((code (char-code (if fold (are-fold-c character) character))))
                               (loop for index = (if (plusp live) (are-nfa-low-index live) (loop-finish))
                                     for start = (aref origins index)
                                     for atom = (aref atoms index)
                                     do (when (and (or (< start best-start)
                                                       (and (= start best-start) (not shorter)))
                                                   (if (= atom +are-nfa-class+)
                                                       (are-nfa-class-p (svref classes index) code fold)
                                                       (are-fixed-atom-p atom code)))
                                          (setf following
                                                (logior following
                                                        (are-nfa-tag-states (aref next index) following
                                                                            start next-origins t))))
                                        (setf live (logand live (1- live))))))
                         (when (and (or (>= best-end 0) anchored) (zerop following)) (return))
                         ;; When no match has been found yet and a uniform-origin state set
                         ;; reproduces itself without assertions, skip the stable ASCII run.
                         (when (and (zerop (logand position 255)) *are-vector-probe*
                                    (< best-end 0)
                                    (> (- length position) 64)
                                    (plusp following)
                                    (zerop (logand active assertions))
                                    (= active following)
                                    (uniform-origin-p active))
                           (multiple-value-bind (low high)
                               (are-nfa-stable-range raw-code active following next ascii-accept)
                             (let ((limit (if poll
                                              (are-poll-chunk-end position length)
                                              length)))
                               (setf position
                                     (1- (or (are-probe-characters text (1+ position) limit low high t nil)
                                             limit))))))
                         (rotatef origins next-origins)
                         (setf active following))))))
        (%with-string-layout text
          (scan))))
    (when (>= best-end 0) (values best-start best-end))))

(defun are-nfa-positive-range-run-p (text begin end low high second-low second-high poll
                                     &optional third fourth)
  (declare (type simple-string text) (type fixnum begin end)
           (type (unsigned-byte 32) low high second-low second-high)
           (type (or null function) poll) (optimize (speed 3))
           (ignorable begin end low high second-low second-high poll))
  (when (and (null third) (= low second-low) (= high second-high)
             *are-vector-probe* (>= (- end begin) 32))
    (when (and poll (plusp (logand begin 4095))) (funcall poll))
    (return-from are-nfa-positive-range-run-p
      (null (are-seek-range-chunks text begin end low high nil poll 0 t))))
  ;; Select the string representation and range count before entering the loop.
  (macrolet ((scan (string-type extended)
               `(let ((text text)) (declare (type ,string-type text))
                  (loop with chunk-end of-type fixnum = begin
                        for start of-type fixnum = begin then chunk-end
                        while (< start end)
                        do (setf chunk-end (+ start (min 4096 (- end start))))
                           (when poll (funcall poll))
                        always (loop for index of-type fixnum from start below chunk-end
                                     for code = (char-code (char text index))
                                     always (or (<= low code high)
                                                (<= second-low code second-high)
                                                ,@(when extended
                                                    '((<= third-low code third-high)
                                                      (<= fourth-low code fourth-high)))))))))
    (cond (third
           (let ((third-low (car third)) (third-high (cdr third))
                                         (fourth-low (car fourth)) (fourth-high (cdr fourth)))
             (declare (type (unsigned-byte 32) third-low third-high fourth-low fourth-high)
                      (ignorable third-low third-high fourth-low fourth-high))
             (if (typep text 'simple-base-string)
                 (scan simple-base-string t)
                 (scan (simple-array character (*)) t))))
          ((typep text 'simple-base-string) (scan simple-base-string nil))
          (t (scan (simple-array character (*)) nil)))))

(defun are-nfa-run-matches-range-p (run text begin end fold poll)
  (declare (type simple-string text) (type fixnum begin end)
           (type (or null function) poll) (optimize (speed 3)))
  (destructuring-bind (atom minimum maximum preference) run
    (declare (ignore preference) (type fixnum minimum) (type (or null fixnum) maximum))
    (let ((size (- end begin)))
      (declare (type fixnum size))
      (when (and (>= size minimum) (or (null maximum) (<= size maximum)))
        ;; Expand the predicate into each loop so SBCL can inline the atom test.
        (macrolet ((scan ((code) &body predicate)
                     (let ((index (gensym "INDEX"))
                           (character (gensym "CHARACTER")))
                       `(macrolet ((inner ()
                                     `(loop for ,',index of-type fixnum from begin below end
                                            do (when (and poll (zerop (logand (- ,',index begin) 4095)))
                                                 (funcall poll))
                                            always (let* ((,',character (char text ,',index))
                                                          (,',code (char-code (if fold (are-fold-c ,',character) ,',character))))
                                                     ,@',predicate))))
                          (%with-string-layout text
                            (inner))))))
          (cond
            ((and (not fold) (typep atom '(integer 0 (#.char-code-limit))))
             (are-nfa-positive-range-run-p text begin end atom atom atom atom poll))
            ((integerp atom)
             (scan (code) (are-fixed-atom-p atom code)))
            (t
             (let ((class (rest atom)))
               (destructuring-bind (negation ranges) class
                 (declare (type simple-vector ranges))
                 (if (and (not fold) (not negation) (<= 1 (length ranges) 4))
                     (let* ((last (1- (length ranges)))
                            (first (svref ranges 0))
                            (second (svref ranges (min 1 last))))
                       (if (< last 2)
                           (are-nfa-positive-range-run-p text begin end (car first) (cdr first)
                                                         (car second) (cdr second) poll)
                           (are-nfa-positive-range-run-p text begin end (car first) (cdr first)
                                                         (car second) (cdr second) poll
                                                         (svref ranges 2) (svref ranges last))))
                     (scan (code) (are-nfa-class-p class code fold))))))))))))

(declaim (inline are-find-delimiter))
(defun are-find-delimiter (delimiter text poll)
  "Find the first delimiter, polling at entry and between chunks when requested."
  (declare (type character delimiter) (type simple-string text)
           (type (or null function) poll) (optimize (speed 3)))
  (if poll
      (progn (funcall poll) (are-seek-literal delimiter text 0 (length text) poll))
      (position delimiter text)))

(defun are-delimited-run-split (plan text poll)
  (declare (type are-delimited-plan plan) (type simple-string text)
           (type (or null function) poll) (optimize (speed 3)))
  ;; Delimiter search and both run checks retain their own polling, including
  ;; when a candidate fails before the full span is checked.
  (let* ((end (length text))
         (split (are-find-delimiter (are-delimited-plan-delimiter plan) text poll)))
    (when (and split
               (are-nfa-run-matches-range-p (are-delimited-plan-before plan) text 0 split nil poll)
               (are-nfa-run-matches-range-p (are-delimited-plan-after plan) text (1+ split) end nil poll))
      split)))

(defun are-nfa-extract-core (program text span poll origins next-origins)
  "Store a span for a program with ARE-NFA-EXTRACTABLE-P.
When supplied, the two distinct scratch arrays have at least one fixnum per state."
  (let ((plan (are-nfa-delimited-runs program)))
    (when plan
      (return-from are-nfa-extract-core
        (let ((split (are-delimited-run-split plan text poll)))
          (when split
            (cond ((plusp (are-delimited-plan-left-captures plan))
                   (setf (aref span 0) 0 (aref span 1) split))
                  ((plusp (are-delimited-plan-right-captures plan))
                   (setf (aref span 0) (1+ split) (aref span 1) (length text)))
                  (t (setf (aref span 0) 0 (aref span 1) (length text))))
            t)))))
  (when (are-nfa-absolute-span-p program)
    (return-from are-nfa-extract-core
      (when (are-nfa-matches-range-p program text 0 (length text) poll)
        (setf (aref span 0) (are-nfa-span-prefix program)
              (aref span 1) (- (length text) (are-nfa-span-suffix program)))
        t)))
  (flet ((extract (origins next-origins)
           (multiple-value-bind (start end) (are-nfa-find program text poll origins next-origins)
             (when start
               (let ((plan (are-nfa-capture-plan program)))
                 (if plan
                     (setf (values start end)
                           (are-nfa-dissect-capture plan text start end poll origins next-origins))
                     (setf start (+ start (are-nfa-span-prefix program))
                           end (- end (are-nfa-span-suffix program))))
                 (when start
                   (setf (aref span 0) start (aref span 1) end)
                   t))))))
    (if (and origins next-origins)
        (extract origins next-origins)
        (let ((first (make-array +are-nfa-states+ :element-type 'fixnum))
              (second (make-array +are-nfa-states+ :element-type 'fixnum)))
          (declare (dynamic-extent first second))
          (extract first second)))))

(defun are-nfa-preference-bits (node)
  "Summarize preferences within an expression for plain prefix grouping."
  (if (consp node)
      (case (first node)
        (:capture (are-nfa-preference-bits (second node)))
        ((:alternate :sequence)
         (reduce #'logior (rest node) :key #'are-nfa-preference-bits
                                      :initial-value (if (eq (first node) :alternate) 1 0)))
        (:repeat
         (if (eql (fourth node) 0) 0
             (logior (are-nfa-preference-bits (second node))
                     (case (fifth node) (:longer 1) (:shorter 2) (t 0)))))
        (t 0))
      0))

(defun are-nfa-vacuous-preference-p (node)
  (when (consp node)
    (case (first node)
      ((:sequence :alternate) (some #'are-nfa-vacuous-preference-p (rest node)))
      (:capture (are-nfa-vacuous-preference-p (second node)))
      (:repeat
       (or (and (eql (third node) 1) (eql (fourth node) 1) (fifth node))
           (are-nfa-vacuous-preference-p (second node)))))))

(defun are-nfa-unwrap-singleton-sequences (node)
  (loop while (and (consp node) (eq (first node) :sequence)
                   (rest node) (null (cddr node)))
        do (setf node (second node))
        finally (return node)))

(defun are-single-reference-node (node)
  (when (and (consp node) (eq (first node) :sequence) (null (cddr node)))
    (setf node (second node)))
  (when (and (consp node)
             (or (eq (first node) :backref)
                 (and (eq (first node) :repeat) (consp (second node))
                      (eq (first (second node)) :backref))))
    node))

(defun are-nfa-reference-atom (node)
  "Recognize a bare, quantified, or captured backreference."
  (are-single-reference-node
   (if (and (consp node) (eq (first node) :capture))
       (are-nfa-unwrap-singleton-sequences (second node))
       node)))

(defun are-nfa-empty-iteration-preference (node width)
  "Return the child preference and whether empty iteration dissection is known."
  (let ((preference (are-nfa-preference node)))
    (if (and (eq preference :shorter) (are-nfa-vacuous-preference-p node))
        (when (eql width 0)
          ;; C strips exactly-once preferences along a chain of singleton
          ;; groups. Sequences with siblings can retain those preferences.
          (loop
            (unless (consp node) (return (values nil t)))
            (case (first node)
              (:capture
               ;; A capture enclosing the lazy empty atom retains its
               ;; preference. A lazy exact repeat outside a capture can
               ;; instead be stripped by PostgreSQL's compiler.
               (setf node (second node))
               (when (equal (are-nfa-unwrap-singleton-sequences node)
                            '(:repeat (:sequence) 1 1 :shorter))
                 (return (values :shorter t))))
              (:sequence
               (when (cddr node)
                 ;; The leading atom's preference can control the split
                 ;; before the remaining siblings.
                 (let ((leading (second node)))
                   (return
                     (cond
                       ((and (consp leading) (eq (first leading) :repeat)
                             (not (eql (fourth leading) 0))
                             (eq (fifth leading) :shorter))
                        (values :shorter t))
                       ;; A live reference here has a proven zero-width
                       ;; source. Dissection still checks that it participated.
                       ((every (lambda (child)
                                 (let ((body (are-nfa-unwrap-singleton-sequences child)))
                                   (or (keywordp body)
                                       (and (consp body) (eq (first body) :lookaround))
                                       (are-nfa-reference-atom body)
                                       (member body '((:sequence)
                                                      (:capture (:sequence))
                                                      (:repeat (:capture (:sequence)) 1 1 :shorter))
                                               :test #'equal)
                                       (and (consp body) (eq (first body) :repeat)
                                            (eql (fourth body) 0)))))
                               (rest node))
                        (values
                         (loop for (child . tail) on (rest node)
                               for reference = (are-nfa-reference-atom
                                                (are-nfa-unwrap-singleton-sequences child))
                               when (and tail
                                         (equal child '(:repeat (:capture (:sequence)) 1 1 :shorter)))
                                 return :shorter
                               when (and (eq (first reference) :repeat)
                                         (not (eql (fourth reference) 0))
                                         (fifth reference))
                                 return (fifth reference))
                         t))
                       (t (values nil nil))))))
               (setf node (second node)))
              (:repeat
               (when (eql (fourth node) 0) (return (values nil t)))
               (when (and (fifth node)
                          (not (and (eql (third node) 1) (eql (fourth node) 1))))
                 ;; A real child quantifier makes the outer reluctant
                 ;; preference observable, even when both spans are empty.
                 (return (values :shorter t)))
               (setf node (second node)))
              (otherwise (return (values nil nil))))))
        (values preference t))))

(defun are-capture-plan-supported-p (tree)
  "Lightweight AST check mirroring ARE-COMPILE-CAPTURE-PLAN's structural rejection
conditions without building any NFAs."
  (let ((first (are-nfa-first-capture tree)))
    (unless first (return-from are-capture-plan-supported-p t))
    (labels ((prefix-preference-bits (node)
               (if (and (consp node) (eq (first node) :repeat)
                        (eql (third node) 1) (eql (fourth node) 1)
                        (fifth node))
                   (ecase (fifth node) (:longer 1) (:shorter 2))
                   (are-nfa-preference-bits node)))
             (walk (node)
               (cond
                 ((eq node first) t)
                 ((not (eq (are-nfa-first-capture node) first)) t)
                 (t
                  (case (first node)
                    (:alternate (every #'walk (rest node)))
                    (:repeat
                     (destructuring-bind (body minimum maximum preference) (rest node)
                       (declare (ignore preference))
                       (cond
                         ((eql maximum 0) t)
                         ((zerop minimum)
                          (let ((width (are-nfa-fixed-width body)))
                            (multiple-value-bind (pref known)
                                (are-nfa-empty-iteration-preference body width)
                              (declare (ignore pref))
                              (and known (or (eql maximum 1) width) (walk body)))))
                         ((eql maximum 1) (walk body))
                         (t (walk body)))))
                    (:sequence
                     (let ((bits 0))
                       (loop for child in (rest node)
                             do (when (eq (are-nfa-first-capture child) first)
                                  (return (walk child)))
                                (setf bits (logior bits (prefix-preference-bits child)))
                                (when (= bits 3) (return nil))
                             finally (return t))))
                    (otherwise nil))))))
      (walk tree))))

(defun are-compile-capture-plan (tree fold &optional wide-p)
  "Compile the splits needed to locate PostgreSQL's first capture."
  (let ((first (are-nfa-first-capture tree)))
    (labels ((program (node)
               (or (are-build-nfa node fold nil nil (when wide-p :force))
                   (return-from are-compile-capture-plan nil)))
             (split (left right shorter side plan)
               (list :split (program left)
                     (program (if wide-p (are-reverse-nfa-tree right) right))
                     shorter side plan))
             (prefix-preference-bits (node)
               ;; An explicit preference on a group repeated exactly once
               ;; governs how it splits from the following capture.
               (if (and (consp node) (eq (first node) :repeat)
                        (eql (third node) 1) (eql (fourth node) 1)
                        (fifth node))
                   (ecase (fifth node) (:longer 1) (:shorter 2))
                   (are-nfa-preference-bits node)))
             (walk (node)
               (cond
                 ((eq node first) :capture)
                 ((not (eq (are-nfa-first-capture node) first)) :absent)
                 (t
                  (ecase (first node)
                    (:alternate
                     (cons :alternate
                           (loop for branch in (rest node)
                                 collect (cons (program branch) (walk branch)))))
                    (:repeat
                     (destructuring-bind (body minimum maximum preference) (rest node)
                       (declare (ignore preference))
                       (cond
                         ((eql maximum 0) :absent)
                         ((zerop minimum)
                          (let ((width (are-nfa-fixed-width body)))
                            (multiple-value-bind (preference known)
                                (are-nfa-empty-iteration-preference body width)
                              (unless known (return-from are-compile-capture-plan nil))
                              (let ((shorter (eq preference :shorter)))
                                (cond ((eql maximum 1)
                                       (list :optional (program body) shorter (walk body)))
                                      (width (list :fixed-iteration (program body) shorter width
                                                   (walk body)))
                                      (t (return-from are-compile-capture-plan nil)))))))
                         ((eql maximum 1) (walk body))
                         (t
                          ;; With no backrefs, C separates the repetitions before
                          ;; the final iteration, whose captures are retained.
                          (split (list :repeat body (1- minimum) (and maximum (1- maximum)) nil)
                                 body (eq (are-nfa-preference node) :shorter)
                                 :right (walk body))))))
                    (:sequence
                     (let ((prefix nil)
                           (bits 0))
                       (loop for (child . suffix) on (rest node)
                             do (when (eq (are-nfa-first-capture child) first)
                                  (let* ((child-plan (walk child))
                                         (right (if suffix (cons :sequence (cons child suffix))
                                                    child))
                                         (right-plan
                                           (if suffix
                                               (split child (cons :sequence suffix)
                                                      (eq (are-nfa-preference child) :shorter)
                                                      :left child-plan)
                                               child-plan)))
                                    (return
                                      (if prefix
                                          (let ((left (cons :sequence (nreverse prefix))))
                                            (split left right
                                                   (eq (are-nfa-preference left) :shorter)
                                                   :right right-plan))
                                          right-plan))))
                                ;; A mixed preference creates an earlier structural
                                ;; split in C. Leave this case to the general matcher.
                                (setf bits (logior bits (prefix-preference-bits child)))
                                (when (= bits 3) (return-from are-compile-capture-plan nil))
                                (push child prefix)))))))))
      (walk tree))))

(defun are-nfa-paired-run-p (run text end poll)
  (declare (type simple-string text) (type fixnum end)
           (type (or null function) poll) (optimize (speed 3)))
  (let ((limit (1- end)))
    (when (and (>= limit 0) (evenp limit))
      (let ((count (ash limit -1))
            (maximum (svref run 6)))
        (when (and (>= count (svref run 5)) (or (null maximum) (<= count maximum)))
          (when poll (funcall poll))
          (when (= (char-code (char text limit)) (the (unsigned-byte 32) (svref run 4)))
            (let ((left-start (svref run 0)) (left-end (svref run 1))
                                             (right-start (svref run 2)) (right-end (svref run 3)))
              (declare (type (unsigned-byte 32) left-start left-end right-start right-end)
                       (ignorable left-start left-end right-start right-end))
              (macrolet ((scan (string-type)
                           `(let ((text text)) (declare (type ,string-type text))
                              (loop for index of-type fixnum from 0 below limit by 2
                                    do (when (and poll (plusp index) (zerop (logand index 4095)))
                                         (funcall poll))
                                    always (let ((first (char-code (char text index)))
                                                 (second (char-code (char text (1+ index)))))
                                             (or (and (= first left-start) (= second left-end))
                                                 (and (= first right-start) (= second right-end))))))))
                (if (typep text 'simple-base-string)
                    (scan simple-base-string)
                    (scan (simple-array character (*))))))))))))

(defun are-nfa-matches-range-p (program text begin end poll)
  "Check acceptance of exactly [BEGIN, END), keeping assertions relative to TEXT."
  (declare (ignorable poll)
           (type are-nfa program) (type simple-string text) (type fixnum begin end)
           (type (or null function) poll) (optimize (speed 3)))
  ;; An unanchored pure run accepts exactly this range; a run with absolute
  ;; assertions can do so only when the range is the entire text.
  (let ((paired (are-nfa-paired-run program)))
    (when paired
      (return-from are-nfa-matches-range-p
        (when (and (zerop begin) (= end (length text)))
          (are-nfa-paired-run-p paired text end poll)))))
  (let ((run (are-nfa-run program)))
    (when run
      (return-from are-nfa-matches-range-p
        (when (or (not (are-nfa-absolute-span-p program))
                  (and (zerop begin) (= end (length text))))
          (are-nfa-run-matches-range-p run text begin end (are-nfa-fold program) poll)))))
  (let ((active (are-nfa-initial program))
        (atoms (are-nfa-atoms program))
        (next (are-nfa-next program))
        (classes (are-nfa-classes program))
        (ascii-accept (are-nfa-ascii-accept program))
        (assertions (are-nfa-assertions program))
        (fold (are-nfa-fold program)))
    (declare (type (integer 0 #.most-positive-fixnum) active)
             (ignorable active atoms next classes ascii-accept assertions fold))
    (macrolet ((scan ()
                 '(loop for index of-type fixnum from begin to end
                   do (when (zerop active) (return nil))
                   (when (and poll (zerop (logand index 4095))) (funcall poll))
                   (when (plusp (logand active assertions))
                     (setf active (are-nfa-expand-assertions active assertions atoms next classes text index)))
                   (when (= index end) (return (logbitp 0 active)))
                   (let* ((character (char text index))
                          (raw-code (char-code character))
                          (live (logandc2 active 1)))
                     (setf active
                           (if (< raw-code 128)
                               (are-nfa-step-ascii live raw-code next ascii-accept)
                               (are-nfa-step live
                                             (char-code (if fold (are-fold-c character) character))
                                             atoms next classes fold)))))))
      (%with-string-layout text
        (scan)))))

(defun are-nfa-split (left right text begin end shorter poll origins next-origins
                      &optional (minimum-middle begin))
  "Find the preferred split of an already accepted concatenation.
A right-hand state retains only the best split reaching it at the current offset."
  (declare (ignorable poll end shorter origins next-origins minimum-middle)
           (type are-nfa left right) (type simple-string text) (type fixnum begin end minimum-middle)
           (type (simple-array fixnum (*)) origins next-origins)
           (type (or null function) poll) (optimize (speed 3)))
  (let ((left-active (are-nfa-initial left))
        (left-atoms (are-nfa-atoms left))
        (left-next (are-nfa-next left))
        (left-classes (are-nfa-classes left))
        (left-ascii (are-nfa-ascii-accept left))
        (left-assertions (are-nfa-assertions left))
        (right-active 0)
        (right-initial (are-nfa-initial right))
        (right-atoms (are-nfa-atoms right))
        (right-next (are-nfa-next right))
        (right-classes (are-nfa-classes right))
        (right-ascii (are-nfa-ascii-accept right))
        (right-assertions (are-nfa-assertions right))
        (fold (are-nfa-fold left)))
    (declare (type (integer 0 #.most-positive-fixnum) left-active right-active)
             (ignorable left-active right-active left-atoms left-next left-classes left-ascii left-assertions
                        right-initial right-atoms right-next right-classes right-ascii
                        right-assertions fold))
    (macrolet ((scan ()
                 '(loop for index of-type fixnum from begin to end
                   do (when (and poll (zerop (logand index 4095))) (funcall poll))
                   (when (plusp (logand left-active left-assertions))
                     (setf left-active
                           (are-nfa-expand-assertions left-active left-assertions
                                                      left-atoms left-next left-classes text index)))
                   (when (and (>= index minimum-middle) (logbitp 0 left-active))
                     (setf right-active
                           (logior right-active
                                   (are-nfa-tag-states right-initial right-active index origins shorter))))
                   (when (plusp (logand right-active right-assertions))
                     (loop with pending of-type (integer 0 #.most-positive-fixnum)
                             = (logand right-active right-assertions)
                           for state = (if (plusp pending) (are-nfa-low-index pending) (loop-finish))
                           do (setf pending (logand pending (1- pending)))
                              (when (are-nfa-assertion-p (aref right-atoms state) (svref right-classes state) text index)
                                (let ((changed (are-nfa-tag-states (aref right-next state) right-active
                                                                   (aref origins state) origins shorter)))
                                  (setf right-active (logior right-active changed)
                                        pending (logior pending (logand changed right-assertions)))))))
                   (when (= index end)
                     (return (when (logbitp 0 right-active) (aref origins 0))))
                   (let* ((character (char text index))
                          (raw-code (char-code character))
                          (live (logandc2 right-active (logior right-assertions 1)))
                          (following 0))
                     (declare (type (integer 0 #.most-positive-fixnum) live following))
                     (if (< raw-code 128)
                         (progn
                           (setf left-active (are-nfa-step-ascii (logandc2 left-active 1) raw-code
                                                                 left-next left-ascii))
                           (let ((matched (logand live (aref right-ascii raw-code))))
                             (declare (type (integer 0 #.most-positive-fixnum) matched))
                             (loop for state = (if (plusp matched) (are-nfa-low-index matched) (loop-finish))
                                   do (setf following
                                            (logior following
                                                    (are-nfa-tag-states (aref right-next state) following
                                                                        (aref origins state) next-origins
                                                                        shorter))
                                            matched (logand matched (1- matched))))))
                         (let ((code (char-code (if fold (are-fold-c character) character))))
                           (setf left-active (are-nfa-step (logandc2 left-active 1) code
                                                           left-atoms left-next left-classes fold))
                           (loop for state = (if (plusp live) (are-nfa-low-index live) (loop-finish))
                                 for atom = (aref right-atoms state)
                                 do (when (if (= atom +are-nfa-class+)
                                              (are-nfa-class-p (svref right-classes state) code fold)
                                              (are-fixed-atom-p atom code))
                                      (setf following
                                            (logior following
                                                    (are-nfa-tag-states (aref right-next state) following
                                                                        (aref origins state) next-origins
                                                                        shorter))))
                                    (setf live (logand live (1- live))))))
                     (rotatef origins next-origins)
                     (setf right-active following)))))
      (%with-string-layout text
        (scan)))))

(defun are-wide-capture-frontier-size (plan)
  (if (atom plan)
      0
      (ecase (first plan)
        (:alternate
         (loop for (program . branch) in (rest plan)
               maximize (max (are-wide-nfa-workspace-size program)
                             (are-wide-capture-frontier-size branch))))
        ((:optional :fixed-iteration)
         (max (are-wide-nfa-workspace-size (second plan))
              (are-wide-capture-frontier-size (car (last plan)))))
        (:split
         (max (are-wide-nfa-workspace-size (second plan))
              (are-wide-nfa-workspace-size (third plan))
              (are-wide-capture-frontier-size (sixth plan)))))))

(defun are-wide-nfa-split (left right text begin end shorter poll workspace bits
                           &optional (minimum-middle begin) (base 0))
  (let ((stride (1+ (- end begin))))
    (are-wide-nfa-match-core left text poll workspace bits base nil nil begin end t)
    (are-wide-nfa-match-core right text poll workspace bits (+ base stride) t nil begin end t)
    (loop for offset from 0 below stride
          for index = (if shorter offset (- stride offset 1))
          do (when (and poll (plusp offset) (zerop (logand offset 1023)))
               (funcall poll))
          when (and (>= (+ begin index) minimum-middle)
                    (= 1 (sbit bits (+ base index)))
                    (= 1 (sbit bits (+ base stride index))))
            return (+ begin index))))

(defun are-nfa-dissect-capture (plan text begin end poll origins next-origins &optional wide-workspace bits)
  "Follow the selected path to the first capture. NIL means it did not participate."
  (flet ((matches (program)
           (if wide-workspace
               (are-wide-nfa-match-core program text poll wide-workspace nil 0 nil nil begin end t)
               (are-nfa-matches-range-p program text begin end poll))))
    (loop
      (case plan
        (:capture (return (values begin end)))
        (:absent (return nil))
        (otherwise
         (ecase (first plan)
           (:alternate
            (let ((branch (loop for branch in (rest plan)
                                when (matches (car branch))
                                  return branch)))
              (unless branch (return nil))
              (setf plan (cdr branch))))
           ((:optional :fixed-iteration)
            (when (and (= begin end) (third plan)) (return nil))
            (if (eq (first plan) :optional)
                (progn
                  (unless (matches (second plan))
                    (return nil))
                  (setf plan (fourth plan)))
                (progn
                  (if (= begin end)
                      (unless (matches (second plan))
                        (return nil))
                      (setf begin (- end (fourth plan))))
                  (setf plan (fifth plan)))))
           (:split
            (destructuring-bind (left right shorter side next) (rest plan)
              (let ((mid (if wide-workspace
                             (are-wide-nfa-split left right text begin end shorter poll wide-workspace bits)
                             (are-nfa-split left right text begin end shorter poll origins next-origins))))
                (unless mid (return nil))
                (if (eq side :left) (setf end mid) (setf begin mid))
                (setf plan next))))))))))

(defun are-nfa-direct-state (program)
  "Recognize assertions consisting of one character predicate."
  (let ((initial (are-nfa-initial program)))
    (when (and (> initial 1) (= (logcount initial) 1) (zerop (are-nfa-assertions program)))
      (let ((index (are-nfa-low-index initial)))
        (when (= (aref (are-nfa-next program) index) 1) index)))))

(defun are-nfa-direct-lookaround-p (assertion text position)
  (declare (type are-lookaround assertion) (type simple-string text) (type fixnum position)
           (optimize (speed 3)))
  (let* ((direction (are-lookaround-direction assertion))
         (index (if (member direction '(:behind :not-behind)) (1- position) position))
         (matched
           (when (and (>= index 0) (< index (length text)))
             (let* ((program (are-lookaround-program assertion))
                    (state (are-lookaround-direct-state assertion))
                    (atom (aref (are-nfa-atoms program) state))
                    (fold (are-nfa-fold program))
                    (character (char text index))
                    (code (char-code (if fold (are-fold-c character) character))))
               (if (= atom +are-nfa-class+)
                   (are-nfa-class-p (svref (are-nfa-classes program) state) code fold)
                   (are-fixed-atom-p atom code))))))
    (if (member direction '(:not-ahead :not-behind)) (not matched) matched)))

(defun are-nfa-bounded-lookaround-p (assertion text position)
  "Evaluate a narrow, bounded-width lookaround lazily at POSITION."
  (declare (type are-lookaround assertion) (type simple-string text) (type fixnum position)
           (optimize (speed 3)))
  (let* ((direction (are-lookaround-direction assertion))
         (program (are-lookaround-program assertion))
         (min-w (are-lookaround-direct-min assertion))
         (max-w (the fixnum (are-lookaround-direct-max assertion)))
         (length (length text))
         (initial (are-nfa-initial program))
         (atoms (are-nfa-atoms program))
         (next (are-nfa-next program))
         (classes (are-nfa-classes program))
         (ascii-accept (are-nfa-ascii-accept program))
         (assertions (are-nfa-assertions program))
         (fold (are-nfa-fold program))
         (ahead (member direction '(:ahead :not-ahead)))
         (matched
           (if ahead
               (when (<= (the fixnum (+ position min-w)) length)
                 (let ((limit (min length (the fixnum (+ position max-w))))
                       (active initial))
                   (declare (type fixnum limit) (type (integer 0 #.most-positive-fixnum) active))
                   (loop for index of-type fixnum from position to limit
                         do (when (zerop active) (return nil))
                            (when (plusp (logand active assertions))
                              (setf active (are-nfa-expand-assertions active assertions atoms next classes text index)))
                            (when (logbitp 0 active) (return t))
                            (when (= index limit) (return nil))
                            (let* ((character (char text index))
                                   (raw-code (char-code character))
                                   (live (logandc2 active 1)))
                              (setf active
                                    (if (< raw-code 128)
                                        (are-nfa-step-ascii live raw-code next ascii-accept)
                                        (are-nfa-step live
                                                      (char-code (if fold (are-fold-c character) character))
                                                      atoms next classes fold)))))))
               (when (>= position min-w)
                 (let ((start (max 0 (the fixnum (- position max-w))))
                       (active 0))
                   (declare (type fixnum start) (type (integer 0 #.most-positive-fixnum) active))
                   (loop for index of-type fixnum from start to position
                         do (setf active (logior active initial))
                            (when (plusp (logand active assertions))
                              (setf active (are-nfa-expand-assertions active assertions atoms next classes text index)))
                            (when (= index position) (return (logbitp 0 active)))
                            (let* ((character (char text index))
                                   (raw-code (char-code character))
                                   (live (logandc2 active 1)))
                              (setf active
                                    (if (< raw-code 128)
                                        (are-nfa-step-ascii live raw-code next ascii-accept)
                                        (are-nfa-step live
                                                      (char-code (if fold (are-fold-c character) character))
                                                      atoms next classes fold))))))))))
    (if (member direction '(:not-ahead :not-behind)) (not matched) matched)))

(defun are-reverse-nfa-tree (node)
  ;; A reverse scan consumes the character before the current boundary.
  ;; Assertions still inspect the same boundary in the original text.
  (if (consp node)
      (case (first node)
        (:sequence (cons :sequence (mapcar #'are-reverse-nfa-tree
                                           (reverse (rest node)))))
        (:alternate (cons :alternate (mapcar #'are-reverse-nfa-tree (rest node))))
        ((:capture :repeat)
         (list* (first node) (are-reverse-nfa-tree (second node)) (cddr node)))
        (otherwise node))
      node))

(defun are-prepare-lookarounds (tree fold &optional wide-p)
  "Replace assertion bodies with programs, ordered from innermost to outermost."
  (let ((lookarounds nil)
        (count 0))
    (labels ((walk (node cancelled)
               (when (consp node)
                 (case (first node)
                   ((:sequence :alternate)
                    (dolist (child (rest node)) (walk child cancelled)))
                   (:capture (walk (second node) cancelled))
                   (:repeat (walk (second node) (or cancelled (eql (fourth node) 0))))
                   (:lookaround
                    (when cancelled
                      (setf (car node) :sequence (cdr node) nil)
                      (return-from walk nil))
                    (destructuring-bind (direction body) (rest node)
                      (walk body nil)
                      (let* ((ahead (member direction '(:ahead :not-ahead)))
                             (program (or (are-build-nfa body fold nil nil nil nil)
                                          (and wide-p
                                               (are-build-nfa
                                                (if ahead (are-reverse-nfa-tree body) body)
                                                fold nil nil t nil)))))
                        (unless program (return-from are-prepare-lookarounds nil))
                        (let* ((narrow (are-nfa-p program))
                               (direct (and narrow (are-nfa-direct-state program)))
                               (bounded-max (when (and narrow (not direct)
                                                       (not (find +are-nfa-lookaround+ (are-nfa-atoms program))))
                                              (let ((max-w (are-nfa-maximum-width body)))
                                                (when (and max-w (<= max-w 64)) max-w))))
                               (bounded-min (if bounded-max (are-nfa-minimum-width body) 0))
                               (lazy (or direct bounded-max))
                               (assertion
                                 (make-are-lookaround
                                  :offset count :direction direction :program program
                                  :direct-state direct
                                  :direct-min bounded-min
                                  :direct-max bounded-max
                                  :predecessors
                                  (when (and narrow ahead (not lazy))
                                    (are-nfa-predecessors program)))))
                          (unless lazy
                            (incf count)
                            (push assertion lookarounds))
                          (setf (cdr node) (list assertion))))))))))
      (walk tree nil)
      (values tree (nreverse lookarounds) t))))

(defun are-nfa-predecessors (program)
  "Transpose the epsilon-closed destination sets for a reverse scan."
  (let* ((next (are-nfa-next program))
         (result (make-array (length next) :element-type 'fixnum :initial-element 0)))
    (loop for index from 1 below (length next)
          for bit = (ash 1 index)
          do (loop for bits = (aref next index) then (logand bits (1- bits))
                   for dest = (if (plusp bits) (are-nfa-low-index bits) (loop-finish))
                   do (setf (aref result dest) (logior (aref result dest) bit))))
    result))

(defun are-nfa-lookaround-behind (program text poll results base negate)
  (declare (ignorable poll results base negate)
           (type are-nfa program) (type simple-string text)
           (type (or null function) poll) (type simple-bit-vector results)
           (type fixnum base) (optimize (speed 3)))
  (let ((active 0)
        (initial (are-nfa-initial program))
        (atoms (are-nfa-atoms program))
        (next (are-nfa-next program))
        (classes (are-nfa-classes program))
        (ascii-accept (are-nfa-ascii-accept program))
        (assertions (are-nfa-assertions program))
        (fold (are-nfa-fold program))
        (length (length text)))
    (declare (type (integer 0 #.most-positive-fixnum) active)
             (ignorable active length initial atoms next classes ascii-accept assertions fold))
    (macrolet ((scan ()
                 '(loop for pos of-type fixnum from 0 to length
                   do (when (and poll (zerop (logand pos 4095))) (funcall poll))
                   (setf active (logior active initial))
                   (when (plusp (logand active assertions))
                     (setf active (are-nfa-expand-assertions active assertions atoms next classes text pos)))
                   (setf (sbit results (the fixnum (+ base pos))) (if (eq (logbitp 0 active) negate) 0 1))
                   (when (= pos length) (return))
                   (let* ((character (char text pos))
                          (raw-code (char-code character))
                          (live (logandc2 active 1)))
                     (setf active
                           (if (< raw-code 128)
                               (are-nfa-step-ascii live raw-code next ascii-accept)
                               (are-nfa-step live
                                             (char-code (if fold (are-fold-c character) character))
                                             atoms next classes fold)))))))
      (%with-string-layout text
        (scan)))))

(declaim (inline are-nfa-reverse-candidates))
(defun are-nfa-reverse-candidates (destinations predecessors)
  (declare (type (integer 0 #.most-positive-fixnum) destinations)
           (type (simple-array fixnum (*)) predecessors) (optimize (speed 3)))
  (let ((sources 0))
    (declare (type (integer 0 #.most-positive-fixnum) sources))
    (loop for index = (if (plusp destinations) (are-nfa-low-index destinations) (loop-finish))
          do (setf sources (logior sources (aref predecessors index))
                   destinations (logand destinations (1- destinations))))
    sources))

(defun are-nfa-lookaround-ahead (program predecessors text poll results base negate)
  (declare (ignorable poll predecessors results base negate)
           (type are-nfa program) (type simple-string text)
           (type (simple-array fixnum (*)) predecessors)
           (type (or null function) poll) (type simple-bit-vector results)
           (type fixnum base) (optimize (speed 3)))
  (let ((viable 0)
        (initial (are-nfa-initial program))
        (atoms (are-nfa-atoms program))
        (classes (are-nfa-classes program))
        (ascii-accept (are-nfa-ascii-accept program))
        (assertions (are-nfa-assertions program))
        (fold (are-nfa-fold program))
        (length (length text)))
    (declare (type (integer 0 #.most-positive-fixnum) viable)
             (ignorable viable length initial atoms classes ascii-accept assertions fold))
    (macrolet ((scan ()
                 '(loop for pos of-type fixnum from length downto 0
                   do (when (and poll (zerop (logand pos 4095))) (funcall poll))
                   (let ((candidates (logandc2 (are-nfa-reverse-candidates viable predecessors)
                                               assertions)))
                     (declare (type (integer 0 #.most-positive-fixnum) candidates))
                     (setf viable 1) ; A lookahead may end at any position.
                     (when (< pos length)
                       (let* ((character (char text pos))
                              (raw-code (char-code character)))
                         (if (< raw-code 128)
                             (setf viable (logior viable (logand candidates (aref ascii-accept raw-code))))
                             (let ((code (char-code (if fold (are-fold-c character) character))))
                               (loop for state = (if (plusp candidates) (are-nfa-low-index candidates) (loop-finish))
                                     for atom = (aref atoms state)
                                     for remaining = (logand candidates (1- candidates))
                                     do (when (if (= atom +are-nfa-class+)
                                                  (are-nfa-class-p (svref classes state) code fold)
                                                  (are-fixed-atom-p atom code))
                                          (setf viable (logior viable (logxor candidates remaining))))
                                        (setf candidates remaining)))))))
                   ;; Follow assertions in reverse at the same offset. A state
                   ;; whose assertion fails need not be checked again here.
                   (loop with pending of-type (integer 0 #.most-positive-fixnum)
                           = (logand assertions (are-nfa-reverse-candidates viable predecessors))
                         with seen of-type (integer 0 #.most-positive-fixnum) = 0
                         for state = (if (plusp pending) (are-nfa-low-index pending) (loop-finish))
                         for remaining = (logand pending (1- pending))
                         for bit = (logxor pending remaining)
                         do (setf pending remaining seen (logior seen bit))
                            (when (are-nfa-assertion-p (aref atoms state) (svref classes state) text pos)
                              (setf viable (logior viable bit)
                                    pending (logior pending
                                                    (logandc2 (logand assertions (aref predecessors state))
                                                              seen)))))
                   (setf (sbit results (the fixnum (+ base pos)))
                    (if (eq (plusp (logand viable initial)) negate) 0 1)))))
      (%with-string-layout text
        (scan)))))

(defun are-fill-lookaround-results (lookarounds text poll results &optional frontier)
  (dolist (assertion lookarounds)
    (let ((program (are-lookaround-program assertion))
          (base (* (are-lookaround-offset assertion) *are-lookaround-stride*))
          (direction (are-lookaround-direction assertion)))
      (if (are-wide-nfa-p program)
          (are-wide-nfa-match-core program text poll frontier results base
                                   (member direction '(:ahead :not-ahead))
                                   (member direction '(:not-ahead :not-behind)))
          (ecase direction
            ((:ahead :not-ahead)
             (are-nfa-lookaround-ahead program (are-lookaround-predecessors assertion)
                                       text poll results base (eq direction :not-ahead)))
            ((:behind :not-behind)
             (are-nfa-lookaround-behind program text poll results base (eq direction :not-behind))))))))

(declaim (inline are-program-lookarounds))
(defun are-program-lookarounds (program)
  (etypecase program
    (are-nfa (are-nfa-lookarounds program))
    (are-wide-nfa (are-wide-nfa-lookarounds program))))

(defun are-nfa-lookaround-workspace-size (program text)
  "Return the number of bits the caller should reserve for this match."
  (* (1+ (length text)) (length (are-program-lookarounds program))))

(defun are-lookaround-list-frontier-size (lookarounds)
  ;; MAXIMIZE has an implementation-dependent result with no candidates.
  (loop with size = 0
        for assertion in lookarounds
        for body = (are-lookaround-program assertion)
        when (are-wide-nfa-p body)
          do (setf size (max size (are-wide-nfa-workspace-size body)))
        finally (return size)))

(defun are-lookaround-frontier-size (program)
  "Return the fixnum scratch size for evaluating wide assertion bodies."
  (are-lookaround-list-frontier-size (are-program-lookarounds program)))

(declaim (inline call-with-are-lookarounds))
(defun call-with-are-lookarounds (lookarounds text poll workspace function &optional frontier)
  "Supply result bits innermost first, or call FUNCTION directly for NIL."
  (declare (dynamic-extent function))
  (unless lookarounds
    (return-from call-with-are-lookarounds (funcall function)))
  (when poll (funcall poll))
  (let* ((*are-lookaround-stride* (1+ (length text)))
         (needed (* *are-lookaround-stride* (length lookarounds)))
         (frontier-size (are-lookaround-list-frontier-size lookarounds))
         (scratch (cond ((zerop frontier-size) nil)
                        ((and frontier (>= (length frontier) frontier-size)) frontier)
                        (t (make-array frontier-size :element-type 'fixnum)))))
    (flet ((run (bits)
             (let ((*are-lookaround-results* bits))
               (are-fill-lookaround-results lookarounds text poll bits scratch)
               (funcall function))))
      (cond (workspace
             (unless (and (typep workspace 'simple-bit-vector) (>= (length workspace) needed))
               (error "Lookaround workspace needs ~d bits" needed))
             (run workspace))
            ((<= needed 8192)
             (let ((buffer (make-array 8192 :element-type 'bit)))
               (declare (dynamic-extent buffer))
               (run buffer)))
            (t (run (make-array needed :element-type 'bit)))))))

#+(and little-endian 64-bit)
(declaim (inline are-short-range-run-end)
         (ftype (function (simple-base-string fixnum fixnum (unsigned-byte 8) (unsigned-byte 8))
                          (values fixnum &optional))
                are-short-range-run-end))

#+(and sbcl little-endian 64-bit)
(defun are-short-range-run-end (text start end low high)
  "Find the end of a short positive ASCII range run."
  (declare (type simple-base-string text)
           (type fixnum start end)
           (type (unsigned-byte 8) low high)
           (optimize (speed 3) (safety 0)))
  (let (#+sb-unicode (lower (swar-broadcast (- 128 low)))
        #+sb-unicode (upper (swar-broadcast (- 127 high)))
        #-sb-unicode (bits #x8080808080808080)
        #-sb-unicode (lower (* #x0101010101010101 low))
        #-sb-unicode (upper (* #x0101010101010101 high)))
    (declare (type (unsigned-byte 64) lower upper))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (loop for index of-type fixnum from start by 8
              for word = (if (<= index (- end 8)) (sb-sys:sap-ref-64 data index) (loop-finish))
              for outside of-type (unsigned-byte 64) =
              #+sb-unicode (swar-outside-range word lower upper)
              #-sb-unicode
               (logand bits
                       (logior word (lognot
                                     (logand (- (logior word bits) lower)
                                             (- (logior upper bits)
                                                (logand word #x7f7f7f7f7f7f7f7f))))))
              when (plusp outside)
                return (+ index #+sb-unicode (swar-first-lane outside)
                                #-sb-unicode (ash (1- (integer-length (logand outside (- outside)))) -3))
              finally (return (or (loop for tail of-type fixnum from index below end
                                        unless (<= low (char-code (char text tail)) high)
                                          return tail)
                                  end)))))))

#+(and little-endian 64-bit sb-unicode)
(declaim (inline are-match-short-literal-run))

#+(and little-endian 64-bit sb-unicode)
(defun are-match-short-literal-run (plan text length width packed low high suffix)
  "Scan a short record with a packed prefix and a single-byte suffix."
  ;; Candidate starts leave room for the prefix, a nonempty range run and
  ;; the suffix.  Verify the packed prefix and the maximal run before returning.
  (declare (type are-literal-run plan) (type simple-base-string text)
           (type fixnum length) (type (integer 2 4) width)
           (type (unsigned-byte 32) packed) (type (unsigned-byte 8) low high suffix)
           (optimize (speed 3) (safety 0)))
  (let ((end (- length width 1))
        (first (swar-broadcast (ldb (byte 8 0) packed)))
        (prefix-mask (ldb (byte (* width 8) 0) #xffffffff)))
    (declare (type fixnum end) (type (unsigned-byte 64) first)
             (type (unsigned-byte 32) prefix-mask))
    (sb-sys:with-pinned-objects (text)
      (let ((data (sb-sys:vector-sap text)))
        (flet ((verify (candidate)
                 (declare (type fixnum candidate))
                 (when (= packed (logand prefix-mask (sb-sys:sap-ref-32 data candidate)))
                   (let* ((start (the fixnum (+ candidate width)))
                          (stop (are-short-range-run-end text start length low high)))
                     (when (and (< start stop length)
                                (= suffix (sb-sys:sap-ref-8 data stop)))
                       (return-from are-match-short-literal-run
                         (if (are-literal-run-capture plan)
                             (values start stop)
                             (values candidate (1+ stop)))))))))
          (declare (inline verify))
          (if (< end 8)
              (loop for index of-type fixnum from 0 below end
                    when (= (sb-sys:sap-ref-8 data index) (ldb (byte 8 0) packed))
                      do (verify index))
              (do-swar-byte-masks (base mask text 0 end first :ascii t)
                (do-swar-mask-hits (candidate base mask)
                  (verify candidate))))))))
  (values nil nil))

#+(and sbcl little-endian 64-bit)
(defun are-match-literal-run (plan text)
  "Match a required range run bounded by literal strings on a short subject."
  ;; Occurrences are visited in subject order.  With the suffix as anchor,
  ;; scan backwards to the beginning of its maximal run; with the prefix,
  ;; scan forwards to its end.  The disjoint delimiter edges make these the
  ;; only possible run bounds and preserve the leftmost match and capture.
  (declare (type are-literal-run plan) (type simple-base-string text)
           (optimize (speed 3)))
  (let* ((prefix (are-literal-run-prefix plan))
         (suffix (are-literal-run-suffix plan))
         (before (length prefix))
         (after (length suffix))
         (length (length text))
         (width (are-literal-run-anchor-width plan))
         (packed (are-literal-run-anchor plan))
         (anchor-plan (are-literal-run-anchor-plan plan))
         (low (are-literal-run-low plan))
         (high (are-literal-run-high plan)))
    (when (< length (the fixnum (+ before after 1)))
      (return-from are-match-literal-run (values nil nil)))
    #+sb-unicode
    (when (and (= before width) (<= 2 width 4) (= after 1))
      (return-from are-match-literal-run
        (are-match-short-literal-run plan text length width packed low high
                                     (char-code (char suffix 0)))))
    (flet ((seek (start limit)
             (declare (type fixnum start limit))
             (cond
               (anchor-plan
                (are-short-literal-search anchor-plan text start limit))
               (t
                (are-short-literal-find text start limit packed width))))
           (found (start end)
             (declare (type fixnum start end))
             (return-from are-match-literal-run
               (if (are-literal-run-capture plan)
                   (values start end)
                   (values (- start before) (+ end after))))))
      (declare (inline seek))
      (if (are-literal-run-suffix-anchor plan)
          (loop with displacement of-type fixnum = (- after width)
                for position of-type fixnum = (+ before displacement 1) then (1+ hit)
                for hit of-type (or null fixnum) = (seek position length)
                for end of-type fixnum = (if hit (- hit displacement) (loop-finish))
                when (or (zerop displacement)
                         (string= suffix text :end1 displacement :start2 end :end2 hit))
                  do (let ((start
                             (loop for index of-type fixnum downfrom (1- end) to before
                                   while (<= low (char-code (char text index)) high)
                                   finally (return (1+ index)))))
                       (declare (type fixnum start))
                       (when (and (< start end)
                                  (string= prefix text :start2 (- start before) :end2 start))
                         (found start end))))
          (loop with displacement of-type fixnum = (- before width)
                for position of-type fixnum = displacement then (1+ hit)
                for hit of-type (or null fixnum) =
                                                 (seek position (max 0 (- length after 1)))
                for start of-type fixnum = (if hit (+ hit width) (loop-finish))
                when (or (zerop displacement)
                         (string= prefix text :end1 displacement :start2 (- start before) :end2 hit))
                  do (let ((end (are-short-range-run-end text start length low high)))
                       (declare (type fixnum end))
                       (when (and (< start end) (<= (+ end after) length)
                                  (if (= after 1)
                                      (char= (char suffix 0) (char text end))
                                      (string= suffix text :start2 end :end2 (+ end after))))
                         (found start end))))))
    (values nil nil)))

(declaim (inline are-ascii-mask-member-p are-required-byte-start))

(defun are-ascii-mask-member-p (code lo hi)
  (declare (type (unsigned-byte 32) code)
           (type (unsigned-byte 64) lo hi)
           (optimize (speed 3) (safety 0)))
  (if (< code 64)
      (logbitp code lo)
      (and (< code 128) (logbitp (- code 64) hi))))

(defun are-required-byte-start (required text length)
  "Return the earliest possible match start, or NIL if no candidate can match."
  ;; LENGTH is the length of TEXT.  A neighbor mask is present only when the
  ;; corresponding minimum width makes its character safe to read.  Subtract
  ;; MAX-PREFIX from the first eligible byte to get a lower bound on any match
  ;; start.  With no finite maximum the DFA must start at zero.
  (declare (type are-required-byte required) (type simple-base-string text)
           (type fixnum length) (optimize (speed 3) (safety 0)))
  (let* ((from (are-required-byte-min-prefix required))
         (to (- length (are-required-byte-min-suffix required)))
         (max-prefix (are-required-byte-max-prefix required)))
    (declare (type fixnum from to))
    (when (< from to)
      (when (and (are-required-byte-pair-range-p required) (>= (- to from) 16))
        (let ((probe *are-vector-probe-req-pair-range*))
          (when probe
            (let ((hit (funcall (the function probe)
                                text from to
                                (are-required-byte-code required)
                                (are-required-byte-prev0 required)
                                (are-required-byte-prev1 required)
                                (are-required-byte-next-low required)
                                (are-required-byte-next-high required))))
              (return-from are-required-byte-start
                (when hit
                  (if max-prefix (max 0 (- (the fixnum hit) (the fixnum max-prefix))) 0)))))))
      (let* ((prev-lo (are-required-byte-prev-lo required))
             (prev-hi (are-required-byte-prev-hi required))
             (next-lo (are-required-byte-next-lo required))
             (next-hi (are-required-byte-next-hi required))
             (has-prev (plusp (logior prev-lo prev-hi)))
             (has-next (plusp (logior next-lo next-hi))))
        (when (and (not has-prev) (not has-next) (>= (- to from) 16))
          (let ((probe *are-vector-probe-char*))
            (when probe
              (let ((hit (funcall (the function probe) text from to
                                  (are-required-byte-code required))))
                (return-from are-required-byte-start
                  (when hit
                    (if max-prefix (max 0 (- (the fixnum hit) (the fixnum max-prefix))) 0)))))))
        (flet ((accept-hit-p (hit)
                 (declare (type fixnum hit))
                 (and (or (not has-prev)
                          (are-ascii-mask-member-p (char-code (char text (1- hit)))
                                                   prev-lo prev-hi))
                      (or (not has-next)
                          (are-ascii-mask-member-p (char-code (char text (1+ hit)))
                                                   next-lo next-hi)))))
          (declare (inline accept-hit-p))
          (let ((hit
                  (block find-hit
                    #+(and little-endian 64-bit sb-unicode)
                    (when (>= (- to from) 8)
                      (let ((any-hit (and (not has-prev) (not has-next) (not max-prefix))))
                        (do-swar-byte-masks
                            (base mask text from to (are-required-byte-broadcast required) :ascii t)
                          (when any-hit (return-from are-required-byte-start 0))
                          (do-swar-mask-hits (hit base mask)
                            (when (accept-hit-p hit)
                              (return-from find-hit hit)))))
                      (return-from find-hit nil))
                    (let ((code (are-required-byte-code required)))
                      (loop for hit of-type fixnum from from below to
                            when (and (= (char-code (char text hit)) code) (accept-hit-p hit))
                              return hit)))))
            (when hit
              (if max-prefix (max 0 (- (the fixnum hit) max-prefix)) 0))))))))

(defun are-small-dfa-match-p (program text)
  "Search a short subject using the prepared transition table."
  (declare (type are-nfa program) (type simple-string text) (optimize (speed 3)))
  (let ((length (length text)))
    (declare (type fixnum length))
    (when (< length (are-nfa-min-width program))
      (return-from are-small-dfa-match-p nil))
    (let ((start 0)
          (teddy (are-nfa-teddy2 program))
          (required (are-nfa-required-byte program)))
      (declare (type fixnum start))
      (when (and required (typep text 'simple-base-string))
        (let* ((from (are-required-byte-min-prefix required))
               (to (- length (are-required-byte-min-suffix required)))
               (probe *are-vector-probe-char*)
               (restart
                 (cond
                   ((>= from to) nil)
                   ((and probe (>= (- to from) 16)
                         (zerop (logior (are-required-byte-prev-lo required)
                                        (are-required-byte-prev-hi required)
                                        (are-required-byte-next-lo required)
                                        (are-required-byte-next-hi required))))
                    (let ((hit (funcall (the function probe) text from to
                                        (are-required-byte-code required))))
                      (when hit
                        (let ((max-prefix (are-required-byte-max-prefix required)))
                          (if max-prefix (max 0 (- (the fixnum hit) (the fixnum max-prefix))) 0)))))
                   (t (are-required-byte-start required text length)))))
          (unless restart (return-from are-small-dfa-match-p nil))
          (setf start restart)))
      (when (and teddy (typep text 'simple-base-string) (>= length 17))
        (let* ((short (< length 33))
               (probe (if short *are-vector-probe-short-teddy2* *are-vector-probe-teddy2*))
               (swar *are-swar-probe-teddy2*)
               (end (1- length)))
          (when (or probe swar)
            (let ((hit (cond
                         ((not probe) (funcall (the function swar) text 0 end teddy))
                         (short (funcall probe text end teddy))
                         (t (funcall probe text 0 end
                                     (svref teddy 0) (svref teddy 1)
                                     (svref teddy 2) (svref teddy 3))))))
              (unless hit (return-from are-small-dfa-match-p nil))
              (setf start (max start (the fixnum hit)))))))
      ;; The DFA searches for any match from START; the prefilter has not
      ;; selected a match or supplied capture positions.
      (let* ((dfa (are-nfa-dfa program))
             (last-code (1- (the fixnum (car dfa))))
             (transitions (the (simple-array (unsigned-byte 16) (*)) (cdr dfa))))
        (declare (type (integer 0 2047) last-code))
        (macrolet ((scan (table code)
                     `(loop with state of-type (unsigned-byte 16) = 0
                            for position of-type fixnum from start below length
                            for code of-type (unsigned-byte 32) = (char-code (char text position))
                            do (setf state (aref ,table (+ state ,code)))
                              thereis (= state #xffff))))
          (%string-layout-case text
                               (simple-base-string
                                (scan transitions
                                      #.(if (and (not (subtypep 'character 'base-char))
                                                 (not (typep (code-char 128) 'base-char)))
                                            'code
                                            '(min code last-code))))
                               ((simple-array character (*)) (scan transitions (min code last-code)))))))))

(defun are-nfa-match-p (program text poll &optional lookaround-workspace assertion-frontier)
  "Test for any match in an immutable compiled program."
  ;; Boolean matching may search for a substring, so only an absolute-span
  ;; run can be tested directly against the whole text.
  (cond
    #+(and sbcl little-endian 64-bit)
    ((and (not poll) (< (length text) 128) (typep text 'simple-base-string)
          (are-nfa-literal-run program))
     (not (null (are-match-literal-run (are-nfa-literal-run program) text))))
    ((and (not poll) (< (length text) 256) (are-nfa-dfa program))
     (are-small-dfa-match-p program text))
    ((are-nfa-delimited-runs program)
     (not (null (are-delimited-run-split (are-nfa-delimited-runs program) text poll))))
    ((and (are-nfa-absolute-span-p program) (not (are-nfa-lookarounds program)))
     (are-nfa-matches-range-p program text 0 (length text) poll))
    ((and (are-nfa-lookarounds program)
          (not (are-nfa-anchored-start-p program))
          (>= (length text) 64)
          (are-nfa-required-literal program)
          (let ((req (are-nfa-required-literal program)))
            (not (are-literal-find text req 0 (length req) (are-nfa-fold program) nil nil poll))))
     nil)
    ((not (are-nfa-lookarounds program))
     (are-nfa-match-core program text poll))
    (t (call-with-are-lookarounds (are-nfa-lookarounds program) text poll lookaround-workspace
                                  (lambda () (are-nfa-match-core program text poll)) assertion-frontier))))

(defun are-nfa-extract (program text span poll &optional origins next-origins lookaround-workspace assertion-frontier)
  "Store the selected capture offsets, using supplied scratch arrays when present."
  #+(and sbcl little-endian 64-bit)
  (let ((run (are-nfa-literal-run program)))
    (when (and run (not (are-literal-run-assertion run)) (not poll)
               (< (length text) 128) (typep text 'simple-base-string))
      (return-from are-nfa-extract
        (multiple-value-bind (start end) (are-match-literal-run run text)
          (when start
            (setf (aref span 0) start (aref span 1) end)
            t)))))
  (when (and (are-nfa-lookarounds program)
             (not (are-nfa-anchored-start-p program))
             (>= (length text) 64)
             (are-nfa-required-literal program))
    (let ((req (are-nfa-required-literal program)))
      (unless (are-literal-find text req 0 (length req) (are-nfa-fold program) nil nil poll)
        (return-from are-nfa-extract nil))))
  (call-with-are-lookarounds (are-nfa-lookarounds program) text poll lookaround-workspace
                             (lambda () (are-nfa-extract-core program text span poll origins next-origins))
                             assertion-frontier))

(defun are-wide-nfa-match-p (program text poll &optional workspace lookaround-workspace assertion-frontier)
  "Match a large program, optionally reusing frontier and assertion scratch."
  (call-with-are-lookarounds (are-wide-nfa-lookarounds program) text poll lookaround-workspace
                             (lambda () (are-wide-nfa-match-core program text poll workspace))
                             assertion-frontier))

(defun are-wide-nfa-extract (program text span poll &optional workspace lookaround-workspace assertion-frontier capture-bits)
  "Store the selected span, optionally reusing frontier and assertion scratch."
  (call-with-are-lookarounds (are-wide-nfa-lookarounds program) text poll lookaround-workspace
                             (lambda () (are-wide-nfa-extract-core program text span poll workspace capture-bits))
                             assertion-frontier))

(defconstant +are-literal-choice-source-limit+ 65536)
(defconstant +are-literal-choice-fanout-limit+ 128)

(defstruct literal-choices
  (ascii-root #() :type (simple-array fixnum (*)) :read-only t)
  (codes #() :type (simple-array (unsigned-byte 32) (*)) :read-only t)
  (children #() :type (simple-array fixnum (*)) :read-only t)
  (siblings #() :type (simple-array fixnum (*)) :read-only t)
  (ends #* :type simple-bit-vector :read-only t)
  (fold nil :read-only t)
  (min-len 1 :type fixnum :read-only t)
  (lead-boundary 0 :type (unsigned-byte 32) :read-only t)
  (trail-boundary 0 :type (unsigned-byte 32) :read-only t)
  (teddy2 nil :type (or null simple-vector) :read-only t)
  (start-codes nil :type (or null (simple-array (unsigned-byte 32) (8))) :read-only t)
  (start-count 0 :type (integer 0 8) :read-only t)
  (start-fold-p nil :read-only t)
  (range-low nil :type (or null (integer 0 127)) :read-only t)
  (range-high nil :type (or null (integer 0 127)) :read-only t)
  (range-fold-p nil :read-only t))

(defun literal-choice-boundary-code (ch)
  (case ch
    (#\y +are-nfa-word-boundary+)
    (#\Y +are-nfa-non-word-boundary+)
    (#\m +are-nfa-word-start+)
    (#\M +are-nfa-word-end+)
    (otherwise 0)))

(defun literal-choice-ranges (source start)
  "Recognize a flat alternation of nonempty literals, optionally wrapped in (?:...)
and optional outer word-boundary escapes (\\y, \\Y, \\m, \\M) around (?:...)."
  (when (<= (- (length source) start) +are-literal-choice-source-limit+)
    (let ((end-limit (length source))
          (lead-boundary 0)
          (trail-boundary 0)
          (outer-group nil))
      ;; Check optional leading \y / \Y / \m / \M (only valid with outer (?:...)).
      (when (and (<= (+ start 2) end-limit)
                 (char= (char source start) #\\))
        (let ((b (literal-choice-boundary-code (char source (1+ start)))))
          (when (plusp b)
            (setf lead-boundary b)
            (incf start 2))))
      ;; Check optional trailing \y / \Y / \m / \M (ensure preceding char is not itself \).
      (when (and (<= (+ start 2) end-limit)
                 (char= (char source (- end-limit 2)) #\\)
                 (not (and (>= (- end-limit 3) start)
                           (char= (char source (- end-limit 3)) #\\))))
        (let ((b (literal-choice-boundary-code (char source (1- end-limit)))))
          (when (plusp b)
            (setf trail-boundary b)
            (decf end-limit 2))))
      ;; Strip an outer (?:...) wrapping the whole alternation when no inner parens exist.
      (when (and (<= (+ start 4) end-limit)
                 (string= "(?:" source :start2 start :end2 (+ start 3))
                 (char= (char source (1- end-limit)) #\))
                 (not (position-if (lambda (c) (or (char= c #\() (char= c #\))))
                                   source :start (+ start 3) :end (1- end-limit))))
        (setf start (+ start 3)
              end-limit (1- end-limit)
              outer-group t))
      ;; Outer boundaries must wrap the entire alternation via (?:...).
      (when (and (or (plusp lead-boundary) (plusp trail-boundary)) (not outer-group))
        (return-from literal-choice-ranges nil))
      (let ((ranges nil))
        (loop
          (let* ((wrapped (and (not outer-group)
                               (<= (+ start 3) end-limit)
                               (string= "(?:" source :start2 start :end2 (+ start 3))))
                 (begin (if wrapped (+ start 3) start))
                 (end (or (position-if (lambda (char) (find char ".^$[]()|*+?{}\\"))
                                       source :start begin :end end-limit)
                          end-limit))
                 (next (if wrapped (1+ end) end)))
            (unless (and (< begin end)
                         (or (not wrapped) (and (< end end-limit) (char= (char source end) #\))))
                         (or (= next end-limit) (char= (char source next) #\|)))
              (return nil))
            (push (cons begin end) ranges)
            (when (= next end-limit)
              (return (when (cdr ranges)
                        (values ranges lead-boundary trail-boundary))))
            (setf start (1+ next))))))))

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
  (multiple-value-bind (ranges lead-boundary trail-boundary)
      (literal-choice-ranges source start)
    (when ranges
      (let* ((size (1+ (loop for (begin . end) in ranges sum (- end begin))))
             (ascii-root (make-array 128 :element-type 'fixnum :initial-element 0))
             (codes (make-array size :element-type '(unsigned-byte 32)))
             (children (make-array size :element-type 'fixnum :initial-element 0))
             (siblings (make-array size :element-type 'fixnum))
             (fanout (make-array size :element-type '(unsigned-byte 8) :initial-element 0))
             (ends (make-array size :element-type 'bit :initial-element 0))
             (count 1)
             (min-len most-positive-fixnum)
             (min-code most-positive-fixnum)
             (max-code 0)
             (start-list nil)
             (start-overflow nil))
        (loop for (begin . end) in ranges
              do (let ((len (- end begin))
                       (node 0))
                   (when (< len min-len) (setf min-len len))
                   (loop for index from begin below end
                         for char = (char source index)
                         for code = (char-code (if fold (are-fold-c char) char))
                         for ascii-root-p = (and (zerop node) (< code 128))
                         for child = (if ascii-root-p
                                         (aref ascii-root code)
                                         (literal-choice-child node code codes children siblings))
                         do (when (< code min-code) (setf min-code code))
                            (when (> code max-code) (setf max-code code))
                            (when (zerop child)
                              (when (and (zerop node) (not start-overflow))
                                (push code start-list)
                                (when (> (length start-list) 8)
                                  (setf start-overflow t)))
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
        (let* ((teddy2 nil)
               (start-codes nil)
               (start-count 0)
               (start-fold-p nil)
               (range-low nil)
               (range-high nil)
               (range-fold-p nil))
          (when (and (>= min-len 2) (<= 2 (length ranges) 64))
            (let ((lo0 (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))
                  (hi0 (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))
                  (lo1 (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))
                  (hi1 (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))
                  (lo2 (when (>= min-len 3) (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0)))
                  (hi2 (when (>= min-len 3) (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))))
              (labels ((mark-byte (lo hi byte bit)
                         (let ((ln (logand byte #x0f))
                               (hn (ash (logand byte #xf0) -4)))
                           (setf (aref lo ln) (logior (aref lo ln) bit)
                                 (aref lo (+ ln 16)) (logior (aref lo (+ ln 16)) bit)
                                 (aref hi hn) (logior (aref hi hn) bit)
                                 (aref hi (+ hn 16)) (logior (aref hi (+ hn 16)) bit))))
                       (mark-char (lo hi ch bit)
                         (let ((code (char-code ch)))
                           (mark-byte lo hi (logand code #xff) bit)
                           (when fold
                             (let ((fc (char-code (are-fold-c ch))))
                               (when (<= 97 fc 122)
                                 (mark-byte lo hi fc bit)
                                 (mark-byte lo hi (- fc 32) bit)))))))
                (loop for (begin) in ranges
                      for branch from 0
                      for bit = (ash 1 (logand branch 7))
                      do (mark-char lo0 hi0 (char source begin) bit)
                         (mark-char lo1 hi1 (char source (1+ begin)) bit)
                         (when lo2
                           (mark-char lo2 hi2 (char source (+ begin 2)) bit))))
              (setf teddy2 (if lo2
                               (vector lo0 hi0 lo1 hi1 lo2 hi2)
                               (vector lo0 hi0 lo1 hi1)))))
          (unless start-overflow
            (let ((all-lower-ascii (every (lambda (c) (<= 97 c 122)) start-list)))
              (cond
                ((or (not fold) all-lower-ascii)
                 (setf start-fold-p (and fold all-lower-ascii)
                       start-count (length start-list)
                       start-codes (make-array 8 :element-type '(unsigned-byte 32)
                                                 :initial-element (first start-list)))
                 (loop for c in start-list for i from 0 do (setf (aref start-codes i) c)))
                (t
                 (let ((expanded nil))
                   (dolist (c start-list)
                     (pushnew c expanded)
                     (when (<= 97 c 122) (pushnew (- c 32) expanded)))
                   (when (<= (length expanded) 8)
                     (setf start-count (length expanded)
                           start-codes (make-array 8 :element-type '(unsigned-byte 32)
                                                     :initial-element (first expanded)))
                     (loop for c in expanded for i from 0 do (setf (aref start-codes i) c))))))))
          (when (and (>= min-len 8) (<= 0 min-code max-code 127)
                     (or (not fold) (<= 97 min-code max-code 122)))
            (setf range-low min-code
                  range-high max-code
                  range-fold-p (and fold t)))
          (make-literal-choices :ascii-root ascii-root :codes (subseq codes 0 count)
                                :children (subseq children 0 count) :siblings (subseq siblings 0 count)
                                :ends (subseq ends 0 count) :fold fold :min-len min-len
                                :lead-boundary lead-boundary :trail-boundary trail-boundary
                                :teddy2 teddy2
                                :start-codes start-codes :start-count start-count
                                :start-fold-p start-fold-p
                                :range-low range-low :range-high range-high
                                :range-fold-p range-fold-p))))))

(defun find-literal-choice (program text start end &optional poll)
  "Return the earliest literal match, taking the longest branch at that position."
  (declare (type literal-choices program) (type simple-string text)
           (type fixnum start end) (type (or null function) poll)
           (ignorable start end poll) (optimize (speed 3)))
  (let ((root (literal-choices-ascii-root program))
        (codes (literal-choices-codes program))
        (children (literal-choices-children program))
        (siblings (literal-choices-siblings program))
        (ends (literal-choices-ends program))
        (fold (literal-choices-fold program))
        (min-len (literal-choices-min-len program))
        (lead-boundary (literal-choices-lead-boundary program))
        (trail-boundary (literal-choices-trail-boundary program))
        (teddy2 (literal-choices-teddy2 program))
        (start-codes (literal-choices-start-codes program))
        (start-count (literal-choices-start-count program))
        (start-fold-p (literal-choices-start-fold-p program))
        (range-low (literal-choices-range-low program))
        (range-high (literal-choices-range-high program))
        (range-fold-p (literal-choices-range-fold-p program)))
    (declare (ignorable root codes children siblings ends fold min-len
                        lead-boundary trail-boundary teddy2
                        start-codes start-count start-fold-p range-low range-high range-fold-p))
    (when (< (- end start) min-len)
      (return-from find-literal-choice nil))
    (let ((last-start (- end min-len)))
      (declare (ignorable last-start) (type fixnum last-start))
      (macrolet ((try-at (pos)
                   `(let* ((char (char text ,pos))
                           (code (char-code (if fold (are-fold-c char) char)))
                           (node (if (< code 128)
                                     (aref root code)
                                     (literal-choice-child 0 code codes children siblings))))
                      (declare (type fixnum node))
                      (when (and (plusp node)
                                 (or (zerop lead-boundary)
                                     (are-nfa-anchor-p lead-boundary text ,pos start end)))
                        (let ((best 0))
                          (declare (type fixnum best))
                          (loop for next of-type fixnum from (1+ ,pos) to end
                                do (when (and (= 1 (sbit ends node))
                                              (or (zerop trail-boundary)
                                                  (are-nfa-anchor-p trail-boundary text next start end)))
                                     (setf best next))
                                   (when (or (= next end) (zerop (aref children node))) (return))
                                   (let* ((char (char text next))
                                          (code (char-code (if fold (are-fold-c char) char))))
                                     (setf node (literal-choice-child node code codes children siblings)))
                                   (when (zerop node) (return)))
                          (when (plusp best)
                            (return-from find-literal-choice (values ,pos best)))))))
                 (scan (base-p)
                   `(let ((probe-teddy ,(if base-p '*are-vector-probe-teddy2* '*are-vector-probe-wide-teddy2*))
                          (probe-teddy3 ,(if base-p '*are-vector-probe-teddy3* '*are-vector-probe-wide-teddy3*))
                          (probe-short-teddy3 ,(if base-p '*are-vector-probe-short-teddy3* nil))
                          (probe-chars *are-vector-probe-chars8*)
                          (probe-run *are-vector-probe-run*))
                      (declare (ignorable probe-teddy probe-teddy3 probe-short-teddy3 probe-chars probe-run))
                      (macrolet ((probe-loop (min-span call &optional short-call)
                                   `(let ((pos start)
                                          (search-end (1+ last-start)))
                                      (declare (type fixnum pos search-end))
                                      (loop while (< pos search-end)
                                            do (let ((limit (if poll
                                                                (min search-end (are-poll-chunk-end pos search-end))
                                                                search-end)))
                                                 (declare (type fixnum limit))
                                                 (when poll (funcall poll))
                                                 (loop while (< pos limit)
                                                       do (cond
                                                            ((>= (- limit pos) ,min-span)
                                                             (multiple-value-bind (hit rest) ,call
                                                               (if hit
                                                                   (progn
                                                                     (try-at (the fixnum hit))
                                                                     (setf pos (1+ (the fixnum hit))))
                                                                   (setf pos (the fixnum rest)))))
                                                            ,@(when short-call
                                                                `(((and probe-short-teddy3 (>= (- limit pos) 16))
                                                                   (multiple-value-bind (hit rest) ,short-call
                                                                     (if hit
                                                                         (progn
                                                                           (try-at (the fixnum hit))
                                                                           (setf pos (1+ (the fixnum hit))))
                                                                         (setf pos (the fixnum rest)))))))
                                                            (t
                                                             (loop for p of-type fixnum from pos below limit
                                                                   do (try-at p))
                                                             (setf pos limit)))))))))
                        (cond
                          ((and probe-teddy3 teddy2 (= (length teddy2) 6)
                                (>= (- (1+ last-start) start) ,(if base-p 16 8)))
                           (let ((lo0 (svref teddy2 0)) (hi0 (svref teddy2 1))
                                                        (lo1 (svref teddy2 2)) (hi1 (svref teddy2 3))
                                                        (lo2 (svref teddy2 4)) (hi2 (svref teddy2 5)))
                             (probe-loop ,(if base-p 32 8)
                                         (funcall (the function probe-teddy3)
                                                  text pos limit lo0 hi0 lo1 hi1 lo2 hi2)
                                         ,@(when base-p
                                             `((funcall (the function probe-short-teddy3)
                                                        text pos limit lo0 hi0 lo1 hi1 lo2 hi2))))))
                          ((and probe-teddy teddy2 (>= (- (1+ last-start) start) ,(if base-p 32 8)))
                           (let ((lo0 (svref teddy2 0)) (hi0 (svref teddy2 1))
                                                        (lo1 (svref teddy2 2)) (hi1 (svref teddy2 3)))
                             (probe-loop ,(if base-p 32 8)
                                         (funcall (the function probe-teddy)
                                                  text pos limit lo0 hi0 lo1 hi1))))
                          ((and probe-chars start-codes
                                (or (not ,base-p)
                                    (loop for i below start-count always (< (aref start-codes i) 256))))
                           (probe-loop ,(if base-p 32 8)
                                       (funcall (the function probe-chars)
                                                text pos limit start-codes start-count start-fold-p)))
                          ((and probe-run range-low
                                (not (and poll (> min-len 2048)))
                                (>= (- end start) ,(if base-p 32 8)))
                           (let ((pos start)
                                 (lo (the (integer 0 127) range-low))
                                 (hi (the (integer 0 127) range-high)))
                             (declare (type fixnum pos))
                             (loop while (<= pos last-start)
                                   do (let ((chunk-end (if poll (min end (are-poll-chunk-end pos end)) end)))
                                        (declare (type fixnum chunk-end))
                                        (when poll (funcall poll))
                                        (multiple-value-bind (hit rest run)
                                            (funcall (the function probe-run) text pos chunk-end lo hi min-len range-fold-p)
                                          (if hit
                                              (let ((p (the fixnum hit)))
                                                (declare (type fixnum p))
                                                (let ((run-end (+ p min-len)))
                                                  (declare (type fixnum run-end))
                                                  (loop while (< run-end end)
                                                        do (let* ((ch (char text run-end))
                                                                  (c (char-code (if range-fold-p (are-fold-c ch) ch))))
                                                             (declare (type (unsigned-byte 32) c))
                                                             (unless (<= lo c hi) (return))
                                                             (when (and poll (zerop (logand run-end 4095))) (funcall poll))
                                                             (incf run-end)))
                                                  (let ((run-limit (- run-end min-len)))
                                                    (declare (type fixnum run-limit))
                                                    (loop for q of-type fixnum from p to run-limit
                                                          do (when (and poll (zerop (logand q 4095))) (funcall poll))
                                                             (try-at q)))
                                                  (setf pos (1+ run-end))))
                                              (progn
                                                (let ((tail-start (- (the fixnum rest) (the fixnum run))))
                                                  (declare (type fixnum tail-start))
                                                  (loop for q of-type fixnum from (max pos tail-start)
                                                          to (min last-start (- chunk-end min-len))
                                                        do (try-at q)))
                                                (if (< chunk-end end)
                                                    (setf pos (max (1+ pos) (- chunk-end (1- min-len))))
                                                    (return)))))))))
                          (t
                           (loop for position of-type fixnum from start to last-start
                                 do (when (and poll (zerop (logand position 4095))) (funcall poll))
                                    (try-at position))))))))
        (%string-layout-case text
                             (simple-base-string (scan #.(not (subtypep 'character 'base-char))))
                             ((simple-array character (*)) (scan nil)))))))
