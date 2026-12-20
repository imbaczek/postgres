;;;; Backreference matching for PostgreSQL ARE.
(in-package #:pg-are)

(defconstant +are-capture-slots+ 128)
(defconstant +are-backref-work-limit+ 1048576)

(defstruct (are-backref-workspace
            (:constructor make-are-backref-workspace
                (&optional (frontier-size 0) (endpoint-size 0) (capture-size +are-capture-slots+)
                   (repeat-size 512) (repeat-retain-limit 0)
                 &aux (starts (make-array capture-size :element-type 'fixnum))
                   (ends (make-array capture-size :element-type 'fixnum))
                   (frontier (make-array frontier-size :element-type 'fixnum))
                   (endpoints (make-array endpoint-size :element-type 'bit))
                   (repeat-stack (make-array repeat-size :element-type 'fixnum)))))
  "Reusable scratch for one active compiled match."
  (starts (make-array 0 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (ends (make-array 0 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (split-starts (make-array +are-nfa-states+ :element-type 'fixnum)
   :type (simple-array fixnum (*)) :read-only t)
  (split-ends (make-array +are-nfa-states+ :element-type 'fixnum)
   :type (simple-array fixnum (*)) :read-only t)
  (frontier (make-array 0 :element-type 'fixnum)
   :type (simple-array fixnum (*)))
  (endpoints #* :type simple-bit-vector)
  ;; Both sizes count fixnum slots. A zero retain limit leaves all extra
  ;; capacity under temporary ownership.
  (repeat-stack (make-array 0 :element-type 'fixnum)
   :type (simple-array fixnum (*)))
  (repeat-retain-limit 0 :type fixnum :read-only t)
  (budget (make-array 1 :element-type 'fixnum) :type (simple-array fixnum (1)) :read-only t))

(defstruct are-backref-unit-reference
  (prefix nil :read-only t)
  (prefix-width nil :type (or null fixnum) :read-only t)
  (source-offset 0 :type fixnum :read-only t)
  (source-width nil :type (or null fixnum) :read-only t)
  (minimum 1 :type fixnum :read-only t)
  (maximum 1 :type (or null fixnum) :read-only t))

(defstruct are-backref-stage
  (separator nil :read-only t)
  (width nil :type (or null fixnum) :read-only t)
  (unit-prefix nil :read-only t)
  (extra-width 0 :type (or null fixnum) :read-only t)
  (extra-copies 0 :type fixnum :read-only t)
  (unit-references nil :read-only t)
  (unit-prefix-width 0 :type (or null fixnum) :read-only t)
  (unit-suffix nil :read-only t)
  (unit-suffix-width 0 :type (or null fixnum) :read-only t)
  ;; Later groups have a fixed displacement from the capture region's end.
  (source-offset 0 :type fixnum :read-only t)
  (source-width nil :type (or null fixnum) :read-only t)
  (minimum 1 :type fixnum :read-only t)
  (maximum 1 :type (or null fixnum) :read-only t))

(defstruct are-backref-wide-region
  (program nil :read-only t)
  (width nil :type (or null fixnum) :read-only t)
  (unconditional-empty-p nil :read-only t))

(defvar *are-backref-frontier* nil)
(defvar *are-backref-endpoints* nil)
(defvar *are-backref-endpoint-base* 0)

(defstruct are-backref
  (delimited-repeat nil :read-only t)
  (fast-ascii nil :read-only t)
  (adjacent-state nil :type (or null fixnum) :read-only t)
  (prefix nil :read-only t)
  (capture nil :read-only t)
  ;; The region includes the variable first capture and its fixed-width tail.
  (capture-tail 0 :type fixnum :read-only t)
  (stages nil :read-only t)
  (suffix nil :read-only t)
  (prefix-width nil :type (or null fixnum) :read-only t)
  (frontier-size 0 :type fixnum :read-only t)
  (wide-variable-p nil :read-only t)
  (shorter nil :read-only t)
  (capture-shorter nil :read-only t)
  (prefix-shorter nil :read-only t)
  (fold nil :read-only t)
  (terminal-literal nil :read-only t)
  (anchored-start nil :read-only t)
  (anchored-end nil :read-only t)
  (line-end nil :read-only t)
  (anchored-tail-width nil :type (or null fixnum) :read-only t)
  (copies 1 :type fixnum :read-only t))

(defun are-backref-nullable-p (node)
  "Conservatively determine whether a regular capture may be empty."
  (cond ((integerp node) nil)
        ((keywordp node) t)
        (t (ecase (first node)
             (:class nil)
             (:capture (are-backref-nullable-p (second node)))
             ((:lookaround :backref) t)
             (:sequence (every #'are-backref-nullable-p (rest node)))
             (:alternate (some #'are-backref-nullable-p (rest node)))
             (:repeat (or (zerop (third node)) (are-backref-nullable-p (second node))))))))

(defun are-backref-unconditional-empty-p (node)
  ;; Like bit zero of the narrow initial mask, this excludes assertions.
  (when (consp node)
    (case (first node)
      (:capture (are-backref-unconditional-empty-p (second node)))
      (:sequence (every #'are-backref-unconditional-empty-p (rest node)))
      (:alternate (some #'are-backref-unconditional-empty-p (rest node)))
      (:repeat (or (zerop (third node))
                   (are-backref-unconditional-empty-p (second node)))))))

(defun are-backref-iteration-delimiter (node fold)
  "Recognize an iteration with a literal boundary that cannot occur inside it."
  (loop while (and (consp node) (eq (first node) :capture))
        do (setf node (second node)))
  (when (and (consp node) (eq (first node) :sequence) (cddr node))
    (labels ((excludes (child code)
               (cond ((integerp child) (not (are-fixed-atom-p child code)))
                     ((keywordp child) t)
                     (t
                      (case (first child)
                        (:class (not (are-nfa-class-p (rest child) code fold)))
                        (:lookaround t)
                        ((:repeat :capture) (excludes (second child) code))
                        ((:sequence :alternate)
                         (every (lambda (item) (excludes item code)) (rest child)))))))
             (boundary-p (code children)
               (and (typep code '(integer 0 (#.char-code-limit)))
                    (every (lambda (child) (excludes child code)) children))))
      (let ((children (rest node)))
        (cond ((boundary-p (first children) (rest children))
               (values (code-char (first children)) nil))
              ((boundary-p (car (last children)) (butlast children))
               (values (code-char (car (last children))) t)))))))

(defun are-backref-constrained-p (node)
  (cond ((integerp node) nil)
        ((keywordp node) t)
        (t (case (first node)
             (:lookaround t)
             ((:sequence :alternate) (some #'are-backref-constrained-p (rest node)))
             ((:capture :repeat) (are-backref-constrained-p (second node)))))))

(defun are-backref-regular-p (node)
  (or (atom node)
      (case (first node)
        ((:class :lookaround) t)
        ((:sequence :alternate) (every #'are-backref-regular-p (rest node)))
        (:repeat (are-backref-regular-p (second node))))))

(defun are-remove-zero-backreferences (tree)
  "Remove zero-count references inside repeated groups after validating their sources.
The second value is true when the rewrite removes every reference."
  (let ((number 0)
        (closed 0)
        (live-reference nil))
    (labels ((walk-children (children inside-repeat)
               (when children
                 (let ((head (walk (first children) inside-repeat))
                       (tail (walk-children (rest children) inside-repeat)))
                   (if (and (eq head (first children)) (eq tail (rest children)))
                       children
                       (cons head tail)))))
             (walk (node inside-repeat)
               (if (atom node)
                   node
                   (case (first node)
                     (:capture
                      (let* ((index (incf number))
                             (body (walk (second node) inside-repeat)))
                        (setf closed (logior closed (ash 1 index)))
                        (if (eq body (second node)) node (list :capture body))))
                     ((:sequence :alternate)
                      (let ((children (walk-children (rest node) inside-repeat)))
                        (if (eq children (rest node)) node (cons (first node) children))))
                     (:repeat
                      (let ((body (second node)))
                        (if (and inside-repeat (eql (fourth node) 0) (consp body)
                                 (eq (first body) :backref))
                            (if (logbitp (second body) closed)
                                '(:sequence)
                                (return-from are-remove-zero-backreferences nil))
                            (let ((updated (walk body t)))
                              (if (eq updated body) node (list* :repeat updated (cddr node)))))))
                     (:backref
                      (unless (logbitp (second node) closed)
                        (return-from are-remove-zero-backreferences nil))
                      (setf live-reference t)
                      node)
                     (otherwise node)))))
      (let ((updated (walk tree nil)))
        (values updated (and (not (eq tree updated)) (not live-reference)))))))

(defun are-parse-reference-pattern (pattern ignore-case &optional capture-only)
  "Read the shared reference tree and prepare any assertion programs."
  (unless (typep pattern 'simple-string)
    (return-from are-parse-reference-pattern nil))
  (multiple-value-bind (start syntax fold newline-stop newline-anchor expanded)
      (are-prefix pattern ignore-case)
    (unless (or (member syntax '(:advanced :basic))
                (and capture-only (eq syntax :extended)))
      (return-from are-parse-reference-pattern nil))
    (unless (or capture-only (position #\\ pattern :start start))
      (return-from are-parse-reference-pattern nil))
    (multiple-value-bind (tree lookarounds diagnostic depth)
        (are-parse-regular pattern start syntax fold newline-stop newline-anchor t expanded)
      (declare (ignore diagnostic))
      (when (and tree (> depth +are-compile-group-depth-limit+))
        ;; Peel only noncapturing wrappers so lexical capture numbers survive.
        (loop while (and (consp tree) (eq (first tree) :sequence)
                         (consp (rest tree)) (null (cddr tree)))
              do (setf tree (second tree)))
        (setf tree (are-collapse-deep-groups tree t))
        (unless tree (return-from are-parse-reference-pattern nil)))
      (let ((normalized-regular nil))
        (when (and tree (position #\{ pattern))
          (setf (values tree normalized-regular) (are-remove-zero-backreferences tree)))
        (unless (member (first tree) '(:sequence :alternate))
          (return-from are-parse-reference-pattern nil))
        (let ((has-lookarounds lookarounds))
          (when lookarounds
            (multiple-value-bind (resolved assertions valid) (are-prepare-lookarounds tree fold t)
              (unless valid (return-from are-parse-reference-pattern nil))
              (setf tree resolved lookarounds assertions)))
          (values tree fold lookarounds has-lookarounds normalized-regular))))))

(defstruct are-ascii-repeat-reference
  (code 0 :type (unsigned-byte 8) :read-only t)
  (doubled-minimum 0 :type fixnum :read-only t)
  (suffix (make-array 0 :element-type '(unsigned-byte 8))
   :type (simple-array (unsigned-byte 8) (*)) :read-only t)
  (fold nil :read-only t))

(defun are-compile-ascii-repeat-reference (pattern ignore-case)
  "Recognize an unanchored literal run capture, one reference and a literal tail."
  (multiple-value-bind (tree fold) (are-parse-reference-pattern pattern ignore-case)
    (when (and (eq (first tree) :sequence) (equal (third tree) '(:backref 1))
               (every (lambda (node) (typep node '(unsigned-byte 7))) (cdddr tree)))
      (let ((capture (second tree)))
        (when (and (consp capture) (eq (first capture) :capture))
          (let ((body (second capture)))
            (when (and (consp body) (eq (first body) :sequence) (null (cddr body)))
              (let ((repeat (second body)))
                (when (and (consp repeat) (eq (first repeat) :repeat)
                           (typep (second repeat) '(unsigned-byte 7)) (plusp (third repeat)))
                  (make-are-ascii-repeat-reference
                   :code (second repeat) :doubled-minimum (* 2 (third repeat))
                   :suffix (make-array (length (cdddr tree)) :element-type '(unsigned-byte 8)
                                                             :initial-contents (cdddr tree))
                   :fold fold))))))))))

(defun are-ascii-repeat-reference-payload-p (program bytes start end poll)
  "Test existence on an already validated ASCII span."
  (declare (type are-ascii-repeat-reference program)
           (type (simple-array (unsigned-byte 8) (*)) bytes)
           (type fixnum start end)
           (type (or null function) poll)
           (optimize (speed 3)))
  (let* ((code (are-ascii-repeat-reference-code program))
         (minimum (are-ascii-repeat-reference-doubled-minimum program))
         (suffix (are-ascii-repeat-reference-suffix program))
         (width (length suffix))
         (fold (are-ascii-repeat-reference-fold program))
         (run 0))
    (declare (type fixnum run))
    ;; At any split after enough equal bytes, the last MINIMUM bytes form
    ;; the shortest legal pair. Choosing a longer capture adds no split.
    (loop for index of-type fixnum from start below (- end width)
          for byte = (aref bytes index)
          for folded = (if (and fold (<= 65 byte 90)) (+ byte 32) byte)
          do (when (and poll (> index start) (zerop (logand (- index start) 255)))
               (funcall poll))
             (setf run (if (= folded code) (1+ run) 0))
            thereis (and (>= run minimum)
                         (loop for offset of-type fixnum below width
                               for position of-type fixnum from (1+ index)
                               for value = (aref bytes position)
                               always (= (aref suffix offset)
                                         (if (and fold (<= 65 value 90)) (+ value 32) value)))))))

(defun are-backref-factor-unit-alternation (node)
  "Factor shared leading or trailing references around regular alternatives."
  (when (and (consp node) (eq (first node) :alternate))
    (flet ((reference-p (piece)
             (and (consp piece)
                  (or (eq (first piece) :backref)
                      (and (eq (first piece) :repeat) (consp (second piece))
                           (eq (first (second piece)) :backref))))))
      (flet ((factor (leading trailing)
               (let ((prefix nil)
                     (suffix nil)
                     (alternatives nil))
                 (dolist (branch (rest node))
                   (unless (and (consp branch) (eq (first branch) :sequence) (rest branch))
                     (return-from factor nil))
                   (let* ((children (rest branch))
                          (first (when leading (first children)))
                          (rest (if leading (rest children) children))
                          (last (when trailing (car (last rest))))
                          (middle (cons :sequence (if trailing (butlast rest) rest))))
                     (unless (and (or (not leading) (and (reference-p first)
                                                         (or (null prefix) (equal prefix first))))
                                  (or (not trailing) (and (reference-p last)
                                                          (or (null suffix) (equal suffix last))))
                                  (are-backref-regular-p middle))
                       (return-from factor nil))
                     (setf prefix first suffix last)
                     (push middle alternatives)))
                 (append (if prefix (list :sequence prefix) (list :sequence))
                         (list (cons :alternate (nreverse alternatives)))
                         (when suffix (list suffix))))))
        (or (factor nil t) (factor t nil) (factor t t))))))

(defun are-backref-repeat-unit (node)
  "Recognize references separated by regular regions within a repeated unit."
  (when (consp node)
    (let* ((body (if (eq (first node) :repeat) (second node) node))
           (capturing (and (consp body) (eq (first body) :capture)))
           (inner (if capturing (second body) body))
           (sequence (or (are-backref-factor-unit-alternation inner)
                         (when (eq (first node) :repeat) inner))))
      (when (and (consp sequence) (eq (first sequence) :sequence))
        (let ((pending nil)
              (references nil)
              (copies 0))
          (flet ((emit (reference minimum maximum)
                   (when (> (incf copies) +are-pattern-length-limit+)
                     (return-from are-backref-repeat-unit nil))
                   (push (list* (second reference) minimum maximum
                                (cons :sequence (nreverse pending)))
                         references)
                   (setf pending nil)))
            (dolist (child (rest sequence))
              (cond ((and (consp child) (eq (first child) :backref))
                     (emit child 1 1))
                    ((and (consp child) (eq (first child) :repeat)
                          (consp (second child)) (eq (first (second child)) :backref))
                     (let ((minimum (third child))
                           (maximum (fourth child)))
                       (if (and (plusp minimum) (eql minimum maximum))
                           (dotimes (index minimum) (emit (second child) 1 1))
                           (emit (second child) minimum maximum))))
                    ((are-backref-regular-p child) (push child pending))
                    (t (return-from are-backref-repeat-unit nil)))))
          ;; C eliminates an all-zero set of references before dissection.
          (when (some (lambda (reference) (not (eql (third reference) 0))) references)
            (let* ((ordered (nreverse references))
                   (first (first ordered))
                   (single (and (eql (second first) 1) (eql (third first) 1)))
                   ;; A quantified leading reference is evaluated by the same
                   ;; endpoint scanner as the subsequent references.
                   (prefix (if single (cdddr first) '(:sequence)))
                   (suffix (when pending (cons :sequence (nreverse pending))))
                   (prefix-width (are-nfa-fixed-width prefix))
                   (suffix-width (if suffix (are-nfa-fixed-width suffix) 0)))
              (when (and (or (null prefix-width) (typep prefix-width 'fixnum))
                         (or (null suffix-width) (typep suffix-width 'fixnum)))
                (values (list :backref (if single (car first) 0)) prefix prefix-width capturing
                        suffix suffix-width (if single (rest ordered) ordered))))))))))

(defun are-build-backref-terminal-literal (tree fold)
  "Identify a required terminal character and whether it must end the text."
  (unless fold
    (let ((captures nil))
      (labels ((record (node)
                 (when (consp node)
                   (case (first node)
                     (:capture (push (second node) captures) (record (second node)))
                     ((:sequence :alternate) (mapc #'record (rest node)))
                     (:repeat (record (second node))))))
               (last-character (node allow-reference)
                 (cond
                   ((typep node '(integer 0 (#.char-code-limit))) (code-char node))
                   ((consp node)
                    (case (first node)
                      (:capture (last-character (second node) allow-reference))
                      (:sequence
                       (loop for child in (reverse (rest node))
                             unless (eql (are-nfa-fixed-width child) 0)
                               return (last-character child allow-reference)))
                      (:repeat
                       (when (plusp (third node))
                         (last-character (second node) allow-reference)))
                      (:backref
                       (when allow-reference
                         (unless captures (record tree))
                         (let* ((index (- (length captures) (second node)))
                                (body (when (>= index 0) (nth index captures))))
                           (when (and body (not (are-backref-nullable-p body)))
                             (last-character body nil))))))))))
        (let ((character (last-character tree t)))
          (when character (cons character (eq (car (last tree)) :eos))))))))

(defun are-backref-terminal-possible-p (probe text poll)
  (declare (type simple-string text) (type (or null function) poll) (optimize (speed 3)))
  (let ((size (length text)))
    (or (null probe) (< size 64)
        (let ((character (car probe)))
          (declare (type character character))
          (if (cdr probe)
              (char= character (char text (1- size)))
              (loop for start of-type fixnum from 0 below size by 4096
                    for end = (+ start (min 4096 (- size start)))
                      thereis (progn
                                (when poll (funcall poll))
                                (position character text :start start :end end))))))))

(defun are-build-backref-region (tree fold &optional context)
  ;; A wide-enabled build returns either representation in one traversal.
  (let ((program (are-build-nfa tree fold nil context t)))
    (typecase program
      (are-nfa program)
      (are-wide-nfa
       (let ((width (are-nfa-fixed-width tree)))
         (when (or (null width) (typep width 'fixnum))
           (make-are-backref-wide-region
            :program program :width width
            :unconditional-empty-p
            (and (or (null width) (zerop width))
                 (are-backref-unconditional-empty-p tree)))))))))

(defstruct are-delimited-reference
  (delimiter #\Space :type character :read-only t)
  (delimiter-code 32 :type (unsigned-byte 32) :read-only t)
  (capture-run nil :read-only t)
  (minimum 1 :type fixnum :read-only t)
  (maximum nil :type (or null fixnum) :read-only t)
  (single-ascii-p nil :type boolean :read-only t)
  (run-low 0 :type (unsigned-byte 8) :read-only t)
  (run-high 0 :type (unsigned-byte 8) :read-only t)
  (run-min 1 :type fixnum :read-only t)
  (run-max nil :type (or null fixnum) :read-only t))

(defun are-build-backref-delimited-repeat (tree capture)
  ;; A delimiter excluded from the capture fixes the only capture endpoint.
  (when (and (are-nfa-p capture) (are-nfa-run capture) (eq (second tree) :bos)
             (eq (car (last tree)) :eos) (consp (third tree)) (eq (first (third tree)) :capture))
    (let ((tail (cdddr tree))
          (run (are-nfa-run capture)))
      (multiple-value-bind (delimiter minimum maximum)
          (cond ((and (= (length tail) 3) (equal (second tail) '(:backref 1)))
                 (values (first tail) 1 1))
                ((and (= (length tail) 2) (consp (first tail)) (eq (caar tail) :repeat))
                 (let ((unit (are-nfa-unwrap-singleton-sequences (second (first tail)))))
                   (when (and (consp unit) (eq (first unit) :sequence) (= (length unit) 3)
                              (equal (third unit) '(:backref 1)))
                     (values (second unit) (third (first tail)) (fourth (first tail)))))))
        (when (and (typep delimiter '(integer 0 (#.char-code-limit))) (plusp minimum)
                   (plusp (second run)) (are-run-excludes-code-p run delimiter))
          (let* ((atom (first run))
                 (run-min (second run))
                 (run-max (third run)))
            (multiple-value-bind (low high)
                (cond ((typep atom '(integer 0 127)) (values atom atom))
                      ((integerp atom) (are-fixed-atom-range atom))
                      ((and (consp atom) (eq (first atom) :class)
                            (null (second atom)) (= (length (third atom)) 1))
                       (let ((range (svref (third atom) 0)))
                         (values (car range) (cdr range)))))
              (let ((single-ascii-p (and (= minimum 1) (eql maximum 1)
                                         (< delimiter 128)
                                         low high (<= 0 low high 127))))
                (make-are-delimited-reference
                 :delimiter (code-char delimiter)
                 :delimiter-code delimiter
                 :capture-run run
                 :minimum minimum :maximum maximum
                 :single-ascii-p single-ascii-p
                 :run-low (if single-ascii-p low 0)
                 :run-high (if single-ascii-p high 0)
                 :run-min run-min
                 :run-max run-max)))))))))

(defun are-build-backref (tree fold lookarounds has-lookarounds)
  (unless (eq (first tree) :sequence) (return-from are-build-backref nil))
  (let ((prefix nil)
        (pending nil)
        (capture nil)
        (tail nil)
        (tail-width 0)
        (later-captures nil)
        (stages nil)
        (frontier-size (are-lookaround-list-frontier-size lookarounds))
        (wide-variable-p nil))
    (labels ((program (nodes &optional context)
               (let ((region (are-build-backref-region nodes fold context)))
                 (unless region (return-from are-build-backref nil))
                 (when (are-backref-wide-region-p region)
                   (unless (are-backref-wide-region-width region) (setf wide-variable-p t))
                   (setf frontier-size
                         (max frontier-size
                              (are-wide-nfa-workspace-size (are-backref-wide-region-program region)))))
                 region)))
      (dolist (node (rest tree))
        (multiple-value-bind (unit-reference unit-prefix unit-prefix-width unit-capture unit-suffix suffix-width extra-references)
            (are-backref-repeat-unit node)
          (cond ((are-backref-regular-p node)
                 (if capture (push node pending) (push node prefix)))
                ((and (eq (first node) :capture) (not stages) (are-backref-regular-p (second node)))
                 (if (not capture)
                     (setf capture (second node))
                     (let* ((gap (cons :sequence (nreverse pending)))
                            (gap-width (are-nfa-fixed-width gap))
                            (width (are-nfa-fixed-width (second node))))
                       (unless (and (typep gap-width 'fixnum) (typep width 'fixnum))
                         (return-from are-build-backref nil))
                       (incf tail-width gap-width)
                       (push (cons tail-width width) later-captures)
                       (incf tail-width width)
                       (unless (typep tail-width 'fixnum) (return-from are-build-backref nil))
                       (push gap tail)
                       (push (second node) tail)
                       (setf pending nil))))
                ((and capture
                      (or unit-reference (eq (first node) :backref)
                          (and (eq (first node) :repeat)
                               (consp (second node))
                               (eq (first (second node)) :backref))))
                 (let* ((separator (cons :sequence (nreverse pending)))
                        (width (are-nfa-fixed-width separator))
                        (repeated (eq (first node) :repeat))
                        (reference (second (or unit-reference (if repeated (second node) node))))
                        (later-count (length later-captures))
                        (source (when (<= 2 reference (1+ later-count))
                                  (nth (- (1+ later-count) reference) later-captures))))
                   (unless (and (or (= reference 1) source (and unit-prefix (zerop reference)))
                                (or (null width) (typep width 'fixnum)))
                     (return-from are-build-backref nil))
                   (let* ((nullable-reference
                            (and unit-prefix (plusp reference)
                                 (if source (zerop (cdr source)) (are-backref-nullable-p capture))))
                          (unit-constrained
                            (or (are-backref-constrained-p unit-prefix)
                                (are-backref-constrained-p unit-suffix)))
                          (references
                            (loop for (number minimum maximum . gap) in extra-references
                                  for gap-width = (are-nfa-fixed-width gap)
                                  for entry = (when (<= 2 number (1+ later-count))
                                                (nth (- (1+ later-count) number) later-captures))
                                  unless (and (or (= number 1) entry)
                                              (or (null gap-width) (typep gap-width 'fixnum)))
                                    do (return-from are-build-backref nil)
                                  collect
                                  (let ((nullable (if entry (zerop (cdr entry))
                                                      (are-backref-nullable-p capture))))
                                    (setf nullable-reference (or nullable-reference nullable)
                                          unit-constrained (or unit-constrained
                                                               (are-backref-constrained-p gap)))
                                    (make-are-backref-unit-reference
                                     :prefix (program gap) :prefix-width gap-width
                                     :minimum minimum :maximum maximum
                                     :source-offset (if entry (- (car entry) tail-width) 0)
                                     :source-width (when entry (cdr entry)))))))
                     (when (and unit-prefix unit-constrained
                                (or nullable-reference
                                    (and (zerop reference)
                                         (are-backref-nullable-p unit-prefix)
                                         (or (null unit-suffix) (are-backref-nullable-p unit-suffix))
                                         (loop for (nil minimum nil . gap) in extra-references
                                               always (and (zerop minimum)
                                                           (are-backref-nullable-p gap))))))
                       ;; Assertions can determine whether a zero-width unit is viable.
                       (return-from are-build-backref nil))
                     (push (make-are-backref-stage
                            :separator (program separator) :width width
                            :unit-prefix (when unit-prefix (program unit-prefix))
                            :unit-prefix-width (if unit-prefix unit-prefix-width 0)
                            :unit-suffix (when unit-suffix (program unit-suffix))
                            :unit-suffix-width (if unit-suffix suffix-width 0)
                            :extra-width
                            (loop for reference in references
                                  for width = (are-backref-unit-reference-prefix-width reference)
                                  unless (and width (= 1 (are-backref-unit-reference-minimum reference))
                                              (eql 1 (are-backref-unit-reference-maximum reference)))
                                    return nil
                                  sum (+ width (or (are-backref-unit-reference-source-width reference) 0)))
                            :extra-copies (count-if-not #'are-backref-unit-reference-source-width references)
                            :unit-references references
                            :source-offset (if source (- (car source) tail-width) 0)
                            :source-width (if (zerop reference) 0 (when source (cdr source)))
                            :minimum (if repeated (third node) 1)
                            :maximum (if repeated (fourth node) 1))
                           stages))
                   ;; Keep its capture number reserved for subsequent references.
                   (when unit-capture (push nil later-captures))
                   (setf pending nil)))
                (t (return-from are-build-backref nil)))))
      (when stages
        ;; C's search automaton can prune empty references in the
        ;; presence of constraints. Keep that behavior on fallback.
        (when (or (and (are-backref-nullable-p capture)
                       (or has-lookarounds (are-backref-constrained-p capture)))
                  ;; Nullable references and assertions can interact with
                  ;; the C search automaton's capture-derived constraints.
                  (and (some (lambda (entry) (and entry (zerop (cdr entry)))) later-captures)
                       (or has-lookarounds
                           (some #'are-backref-constrained-p tail))))
          (return-from are-build-backref nil))
        (let* ((prefix (cons :sequence (nreverse prefix)))
               (suffix (cons :sequence (nreverse pending)))
               (prefix-width (are-nfa-fixed-width prefix))
               (suffix-width (when (member :eos (rest suffix)) (are-nfa-fixed-width suffix)))
               (anchored-width (when suffix-width (+ tail-width suffix-width)))
               (copies 1))
          (when (and (or (null prefix-width) (typep prefix-width 'fixnum))
                     (/= (are-nfa-preference-bits prefix) 3))
            (dolist (stage stages)
              (let ((width (are-backref-stage-width stage))
                    (minimum (are-backref-stage-minimum stage)))
                (unless (and anchored-width width (are-backref-stage-extra-width stage)
                             (are-backref-stage-unit-prefix-width stage)
                             (are-backref-stage-unit-suffix-width stage)
                             (eql minimum (are-backref-stage-maximum stage)))
                  (setf anchored-width nil)
                  (return))
                (incf anchored-width
                      (+ width (* minimum (+ (are-backref-stage-unit-prefix-width stage)
                                             (are-backref-stage-unit-suffix-width stage)
                                             (are-backref-stage-extra-width stage)
                                             (or (are-backref-stage-source-width stage) 0)))))
                (incf copies (* minimum (+ (are-backref-stage-extra-copies stage)
                                           (if (are-backref-stage-source-width stage) 0 1))))))
            (let* ((capture-program (program (if tail (list* :sequence capture (nreverse tail)) capture)))
                   (adjacent-state
                     (when (and (null (rest prefix)) (consp (second tree))
                                (eq (first (second tree)) :capture)
                                (equal (cddr tree) '((:backref 1))) (are-nfa-p capture-program))
                       (are-nfa-direct-state capture-program))))
              (make-are-backref
               :delimited-repeat (when (and (not fold) (not has-lookarounds) (zerop tail-width))
                                   (are-build-backref-delimited-repeat tree capture-program))
               :adjacent-state adjacent-state
               :prefix (program prefix lookarounds)
               :capture capture-program :capture-tail tail-width
               :stages (nreverse stages) :suffix (program suffix) :prefix-width prefix-width
               :shorter (eq (are-nfa-preference tree) :shorter)
               :capture-shorter (eq (are-nfa-preference capture) :shorter)
               :prefix-shorter (eq (are-nfa-preference prefix) :shorter)
               :fold fold :frontier-size frontier-size :wide-variable-p wide-variable-p
               :terminal-literal (are-build-backref-terminal-literal tree fold)
               :anchored-start (eq (second prefix) :bos)
               :anchored-end (are-tree-requires-anchor-p suffix :eos)
               :line-end (are-tree-requires-anchor-p suffix :eol)
               :anchored-tail-width anchored-width :copies copies))))))))

(defun are-compile-backref (pattern ignore-case)
  "Compile a mandatory capture sequence and its subsequent references."
  (multiple-value-bind (tree fold lookarounds has-lookarounds)
      (are-parse-reference-pattern pattern ignore-case)
    (when tree (are-build-backref tree fold lookarounds has-lookarounds))))

(declaim (inline are-backref-tick))
(defun are-backref-tick (budget poll)
  (declare (type (simple-array fixnum (1)) budget) (type (or null function) poll)
           (optimize (speed 3)))
  (let ((work (1- (aref budget 0))))
    (when (minusp work) (throw 'are-backref-budget (values nil nil)))
    (setf (aref budget 0) work)
    (when (and poll (zerop (logand work 4095))) (funcall poll))))

(defun are-backref-identical-p (text source target width fold budget poll)
  (declare (ignorable source target budget poll)
           (type simple-string text) (type fixnum source target width)
           (type (simple-array fixnum (1)) budget) (type (or null function) poll)
           (optimize (speed 3)))
  (when (zerop width) (return-from are-backref-identical-p t))
  (if (not fold)
      (macrolet ((scan ()
                   '(progn
                     (are-backref-tick budget poll)
                     (unless (char= (char text source) (char text target))
                       (return-from are-backref-identical-p nil))
                     (loop for done of-type fixnum = 1 then (+ done chunk)
                           for remaining of-type fixnum = (if (< done width) (aref budget 0) (loop-finish))
                           for chunk of-type fixnum = (min 4096 (- width done) (1+ remaining))
                           for start1 of-type fixnum = (+ source done)
                           for start2 of-type fixnum = (+ target done)
                           for diff = (mismatch text text :start1 start1 :end1 (+ start1 chunk)
                                                          :start2 start2 :end2 (+ start2 chunk))
                           for compared of-type fixnum = (if diff (1+ (- (the fixnum diff) start1)) chunk)
                           for work of-type fixnum = (- remaining compared)
                           do (when (minusp work)
                                (throw 'are-backref-budget (values nil nil)))
                              (setf (aref budget 0) work)
                              (when (and poll (/= (ash remaining -12) (ash work -12)))
                                (funcall poll))
                              (when diff (return nil))
                           finally (return t)))))
        (%with-string-layout text
          (scan)))
      (macrolet ((scan ()
                   '(let ((work (aref budget 0)))
                     (declare (type fixnum work))
                     (loop for left of-type fixnum from source below (+ source width)
                           for right of-type fixnum from target
                           for a = (char text left)
                           for b = (char text right)
                           do (decf work)
                              (when (minusp work)
                                (throw 'are-backref-budget (values nil nil)))
                              (when (and poll (zerop (logand work 4095)))
                                (setf (aref budget 0) work)
                                (funcall poll))
                           unless (or (char= a b)
                                      (char= (are-fold-c a) (are-fold-c b)))
                             do (setf (aref budget 0) work)
                                (return nil)
                           finally (setf (aref budget 0) work)
                                   (return t)))))
        (%with-string-layout text
          (scan)))))

(declaim (inline are-backref-scan-narrow))
(defun are-backref-scan-narrow (program text start budget poll visit &optional (limit (length text)) (first-end start))
  "Visit accepting endpoints of a regular program anchored at START."
  (declare (ignorable budget poll visit limit first-end)
           (type are-nfa program) (type simple-string text) (type fixnum start limit first-end)
           (type (simple-array fixnum (1)) budget) (type (or null function) poll)
           (dynamic-extent visit) (optimize (speed 3)))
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
                 '(loop for index of-type fixnum from start to limit
                   do (when (zerop active) (return))
                   (are-backref-tick budget poll)
                   (when (plusp (logand active assertions))
                     (setf active (are-nfa-expand-assertions active assertions atoms next classes text index)))
                   (when (and (>= index first-end) (logbitp 0 active)) (funcall visit index))
                   (when (= index limit) (return))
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

(declaim (inline are-backref-region-matches-p))
(defun are-backref-region-matches-p (region text start end budget poll)
  (if (are-backref-wide-region-p region)
      (when (or (null (are-backref-wide-region-width region))
                (= (- end start) (are-backref-wide-region-width region)))
        (let ((work (- (aref budget 0) (- end start))))
          (when (minusp work) (throw 'are-backref-budget (values nil nil)))
          (setf (aref budget 0) work))
        (are-wide-nfa-match-core (are-backref-wide-region-program region) text poll
                                 *are-backref-frontier* nil 0 nil nil start end t))
      (are-nfa-matches-range-p region text start end poll)))

(defun are-backref-endpoint-capacity (length)
  "Return the default bit capacity for nested wide endpoint scans."
  (min +are-backref-work-limit+ (* 32 (1+ length))))

(declaim (inline are-backref-endpoint-workspace-size))
(defun are-backref-endpoint-workspace-size (text)
  (are-backref-endpoint-capacity (length text)))

(defun are-backref-scan-wide-variable (program text start limit budget poll visit)
  (declare (type are-wide-nfa program) (type simple-string text) (type fixnum start limit)
           (type (simple-array fixnum (1)) budget) (type (or null function) poll)
           (dynamic-extent visit) (optimize (speed 3)))
  (when (> start limit) (return-from are-backref-scan-wide-variable nil))
  (let* ((bits (the simple-bit-vector *are-backref-endpoints*))
         (base (the fixnum *are-backref-endpoint-base*))
         (capacity (min (- (length bits) base) (aref budget 0)))
         (end (min limit (+ start capacity -1))))
    (when (< end start) (throw 'are-backref-budget (values nil nil)))
    ;; Complete the frontier scan before invoking any callback. Nested scans
    ;; can reuse the frontier, while this scan's endpoints stay on the bitmap stack.
    (multiple-value-bind (ignored scanned)
        (are-wide-nfa-match-core program text poll *are-backref-frontier* bits base
                                 nil nil start end t t)
      (declare (ignore ignored) (type fixnum scanned))
      (when (and (< end limit) (= scanned capacity))
        (throw 'are-backref-budget (values nil nil)))
      (decf (aref budget 0) scanned)
      (let ((*are-backref-endpoint-base* (+ base scanned)))
        (loop for index of-type fixnum from 0 below scanned
              do (when (and poll (plusp index) (zerop (logand index 1023)))
                   (funcall poll))
                 (when (= 1 (sbit bits (+ base index)))
                   (funcall visit (+ start index))))))))

(declaim (inline are-backref-scan-fixed))
(defun are-backref-scan-fixed (program width text start limit budget poll visit)
  (declare (type fixnum width start limit) (type simple-string text)
           (dynamic-extent visit) (optimize (speed 3)))
  ;; Fixed width leaves one possible endpoint, which still needs verification.
  (when (<= width (- limit start))
    (let ((end (the fixnum (+ start width))))
      (when (are-backref-region-matches-p program text start end budget poll)
        (funcall visit end)))))

(declaim (inline are-backref-scan))
(defun are-backref-scan (program text start budget poll visit &optional (limit (length text)))
  (declare (dynamic-extent visit))
  (if (are-backref-wide-region-p program)
      (let ((width (are-backref-wide-region-width program)))
        (if width
            (are-backref-scan-fixed program width text start limit budget poll visit)
            (are-backref-scan-wide-variable (are-backref-wide-region-program program)
                                            text start limit budget poll visit)))
      (are-backref-scan-narrow program text start budget poll visit limit)))

(declaim (inline are-backref-scan-context))
(defun are-backref-scan-context (program width text start budget poll visit &optional (limit (length text)))
  (declare (type (or null fixnum) width) (type fixnum start limit) (type simple-string text)
           (dynamic-extent visit) (optimize (speed 3)))
  (if width
      (are-backref-scan-fixed program width text start limit budget poll visit)
      (are-backref-scan program text start budget poll visit limit)))

(declaim (inline are-backref-scan-capture))
(defun are-backref-scan-capture (program text begin budget poll visit)
  (declare (type are-backref program) (type simple-string text) (type fixnum begin)
           (dynamic-extent visit))
  (let ((suffix-width (are-backref-anchored-tail-width program)))
    (if suffix-width
        ;; A fixed number of copies and an absolute end constraint determine
        ;; the only possible capture width at this start.
        (let ((remaining (- (length text) begin suffix-width)))
          (when (>= remaining 0)
            (multiple-value-bind (width remainder)
                (truncate remaining (are-backref-copies program))
              (when (zerop remainder)
                (let ((end (the fixnum (+ begin width (are-backref-capture-tail program)))))
                  (are-backref-scan (are-backref-capture program) text begin budget poll
                                    (lambda (position)
                                      (when (= position end) (funcall visit position)))
                                    end))))))
        (are-backref-scan (are-backref-capture program) text begin budget poll visit))))

(declaim (inline are-backref-better-end-p))
(defun are-backref-better-end-p (candidate best shorter)
  (or (null best) (if shorter (< candidate best) (> candidate best))))

(defun are-backref-prefix-end (program text start shorter budget poll)
  "Find a preferred accepting endpoint when the start is fixed."
  (let ((end nil))
    (are-backref-scan program text start budget poll
                      (lambda (index)
                        (when shorter (return-from are-backref-prefix-end index))
                        (setf end index)))
    end))

(declaim (ftype function are-backref-follow-stages))
(declaim (inline are-backref-unit-suffix-p))
(defun are-backref-unit-suffix-p (program text start end budget poll)
  (or (null program)
      (progn
        (are-backref-tick budget poll)
        (are-backref-region-matches-p program text start end budget poll))))

(declaim (ftype function are-backref-scan-unit-references))
(defun are-backref-scan-unit-references (references program text capture-start capture-end position
                                         budget poll visit)
  (declare (type are-backref program) (type simple-string text)
           (type fixnum capture-start capture-end position)
           (dynamic-extent visit) (optimize (speed 3)))
  (if (endp references)
      (funcall visit position)
      (let* ((reference (first references))
             (fixed-width (are-backref-unit-reference-source-width reference))
             (source (if fixed-width
                         (+ capture-end (are-backref-unit-reference-source-offset reference))
                         capture-start))
             (width (or fixed-width (- capture-end capture-start (are-backref-capture-tail program)))))
        (declare (type fixnum source width))
        (are-backref-scan-context
         (are-backref-unit-reference-prefix reference)
         (are-backref-unit-reference-prefix-width reference) text position budget poll
         (lambda (start)
           (declare (type fixnum start))
           (flet ((visit-rest (end)
                    (are-backref-scan-unit-references (rest references) program text
                                                      capture-start capture-end end budget poll visit)))
             (if (zerop width)
                 (visit-rest start)
                 (loop with minimum = (are-backref-unit-reference-minimum reference)
                       with maximum = (are-backref-unit-reference-maximum reference)
                       with fold = (are-backref-fold program)
                       for count of-type fixnum from 0
                       for end of-type fixnum = start then (+ end width)
                       do (when (>= count minimum) (visit-rest end))
                       until (or (eql count maximum)
                                 (> width (- (length text) end))
                                 (not (are-backref-identical-p text source end width fold budget poll)))))))))))

(defun are-backref-region-empty-p (region)
  (etypecase region
    (are-nfa (logbitp 0 (are-nfa-initial region)))
    (are-backref-wide-region (are-backref-wide-region-unconditional-empty-p region))))

(defun are-backref-narrow-rejects-newline-p (program)
  (when (are-nfa-p program)
    (let* ((atoms (are-nfa-atoms program))
           (states (ash most-positive-fixnum (- (length atoms) +are-nfa-states+)))
           (consuming (logandc2 states (logior 1 (are-nfa-assertions program)))))
      (zerop (are-nfa-step consuming (char-code #\Newline) atoms
                           (are-nfa-next program) (are-nfa-classes program)
                           (are-nfa-fold program))))))

(defun are-backref-linear-repetitions-end (program suffix text target source width
                                           minimum maximum shorter existence-only budget poll)
  "Follow a repeat while each iteration has at most one viable continuation."
  (declare (type are-backref program) (type are-nfa suffix) (type simple-string text)
           (type fixnum target source width minimum)
           (type (or null fixnum) maximum)
           (optimize (speed 3)))
  (let* ((text-end (length text))
         (last-reference-start (- text-end width))
         (fold (are-backref-fold program))
         (tail (are-backref-suffix program))
         (anchored-end (are-backref-anchored-end program))
         (line-end (are-backref-line-end program))
         ;; Reaching past a final newline requires consuming it in the last
         ;; reference character or a consuming state of the suffix or tail.
         (rejects-final-newline
           (and (or anchored-end (not shorter))
                (char= (char text (1- text-end)) #\Newline)
                (char/= (char text (1- (+ source width))) #\Newline)
                (are-backref-narrow-rejects-newline-p suffix)
                (are-backref-narrow-rejects-newline-p tail)))
         ;; For a shorter line-end match, the first newline (or the bounded
         ;; search limit) is a lower bound on any possible endpoint.
         (optimal-end (cond (anchored-end text-end)
                            ((not shorter) (if rejects-final-newline (1- text-end) text-end))
                            (line-end
                             (let ((limit (+ target (min 4096 (- text-end target)))))
                               (or (are-seek-literal #\Newline text target limit poll) limit)))
                            (t target)))
         (best nil))
    (when (and anchored-end rejects-final-newline)
      (return-from are-backref-linear-repetitions-end (values nil t)))
    (when (zerop minimum)
      (setf best (are-backref-prefix-end tail text target shorter budget poll))
      (when (and best (or existence-only (= best optimal-end)))
        (return-from are-backref-linear-repetitions-end (values best t))))
    (loop for count of-type fixnum from 0
          do (when (or (eql count maximum) (> target last-reference-start)
                       (and shorter best (>= target best))
                       (and (zerop count)
                            (not (are-backref-identical-p text source target width fold budget poll))))
               (return (values best t)))
             ;; If the final suffix accepts empty, try one copy directly at
             ;; the proven endpoint bound. FIRST-END skips earlier callbacks,
             ;; while the narrow scan still charges work and polls through it.
             (when (and (zerop count) (or anchored-end line-end rejects-final-newline) (<= minimum 1)
                        (are-backref-region-matches-p tail text optimal-end optimal-end budget poll))
               (flet ((finish (position)
                        (return-from are-backref-linear-repetitions-end (values position t))))
                 (declare (dynamic-extent #'finish))
                 (when (<= (+ target width) optimal-end)
                   (are-backref-scan-narrow suffix text (+ target width) budget poll
                                            #'finish optimal-end optimal-end))))
             (let* ((next-count (1+ count))
                    (next nil)
                    (ambiguous nil))
               ;; Test each terminal candidate even if another copy cannot
               ;; follow. Check the reference at each possible continuation.
               ;; With a proven endpoint bound and enough copies, finish the
               ;; terminal scan despite ambiguity: a match at the bound is decisive.
               ;; Otherwise, ambiguous continuations return to the original walk.
               (flet ((visit (position)
                        (declare (type fixnum position))
                        (when (>= next-count minimum)
                          (let ((end (are-backref-prefix-end tail text position shorter budget poll)))
                            (when end
                              (when (or existence-only (= end optimal-end))
                                (return-from are-backref-linear-repetitions-end (values end t)))
                              (when (are-backref-better-end-p end best shorter) (setf best end)))))
                        (when (and (not ambiguous) (not (eql next-count maximum))
                                   (<= position last-reference-start)
                                   (not (and shorter best (>= position best)))
                                   (are-backref-identical-p text source position width fold budget poll))
                          (if next
                              (if (and (or anchored-end line-end rejects-final-newline)
                                       (>= next-count minimum))
                                  (setf ambiguous t)
                                  (return-from are-backref-linear-repetitions-end (values nil nil)))
                              (setf next position)))))
                 (declare (dynamic-extent #'visit))
                 (are-backref-scan-narrow suffix text (+ target width) budget poll #'visit text-end))
               (when ambiguous (return (values nil nil)))
               (unless next (return (values best t)))
               (setf target next)))))

(defun are-backref-variable-repetitions-end (program stages text capture-start capture-end
                                             target source width shorter existence-only budget poll depth)
  "Explore the accepting endpoints of each variable-width unit."
  (declare (type are-backref program) (type simple-string text)
           (type fixnum capture-start capture-end target source width depth)
           (type (simple-array fixnum (1)) budget)
           (optimize (speed 3)))
  (let* ((stage (first stages))
         (prefix (are-backref-stage-unit-prefix stage))
         (references (are-backref-stage-unit-references stage))
         (unit-depth (1+ (length references)))
         (prefix-width (are-backref-stage-unit-prefix-width stage))
         (suffix (are-backref-stage-unit-suffix stage))
         (suffix-width (are-backref-stage-unit-suffix-width stage))
         (empty-unit (and (zerop width) (are-backref-region-empty-p prefix)
                          (or (null suffix) (are-backref-region-empty-p suffix))
                          (loop for reference in references
                                always
                                (and (or (zerop (are-backref-unit-reference-minimum reference))
                                         (zerop (or (are-backref-unit-reference-source-width reference)
                                                    (- capture-end capture-start
                                                       (are-backref-capture-tail program)))))
                                     (are-backref-region-empty-p
                                      (are-backref-unit-reference-prefix reference))))))
         (minimum (are-backref-stage-minimum stage))
         (maximum (are-backref-stage-maximum stage))
         (text-end (length text))
         (last-reference-start (- text-end width (or suffix-width 0)))
         (fold (are-backref-fold program))
         (best nil))
    (declare (type (or null fixnum) best))
    (when (and (plusp width)
               (>= (- text-end target) (if (or (are-backref-anchored-end program)
                                               (are-backref-line-end program)) 128 256))
               (or (null prefix) (and (eql prefix-width 0) (are-backref-region-empty-p prefix)))
               (null references) (null (rest stages)) (are-nfa-p suffix))
      (multiple-value-bind (end handled)
          (are-backref-linear-repetitions-end program suffix text target source width
                                              minimum maximum shorter existence-only budget poll)
        (when handled (return-from are-backref-variable-repetitions-end end))))
    ;; On long input, try a single full-width iteration before recursively
    ;; splitting a unit whose only consuming part is its regular prefix.
    (when (and (not shorter) (> (- text-end target) 64)
               (zerop width) (null suffix) (null references) (null (rest stages))
               (<= minimum 1) (not (eql maximum 0))
               (are-backref-unit-suffix-p prefix text target text-end budget poll))
      (let ((end (are-backref-follow-stages program nil text capture-start capture-end text-end
                                            shorter existence-only budget poll depth)))
        (when end (return-from are-backref-variable-repetitions-end end))))
    (labels ((visit (position count depth last-width)
               (declare (type fixnum position count depth last-width))
               (when (and shorter best (>= position best)) (return-from visit nil))
               (when (or (>= count minimum)
                         (and empty-unit
                              (or (= minimum 1)
                                  ;; C permits padding before a final one-character
                                  ;; iteration. Reaching the end earlier stops dissection.
                                  (= last-width 1))))
                 (let ((end (are-backref-follow-stages program (rest stages) text
                                                       capture-start capture-end position
                                                       shorter existence-only budget poll depth)))
                   (declare (type (or null fixnum) end))
                   (when end
                     ;; No other partition of these units can improve this endpoint.
                     (when (or existence-only (= end (if shorter target text-end)))
                       (return-from are-backref-variable-repetitions-end end))
                     (when (are-backref-better-end-p end best shorter)
                       (setf best end))
                     (when (and shorter (= end position)) (return-from visit nil)))))
               (when (and (not (eql count maximum)) (<= position last-reference-start))
                 (flet ((scan-suffix (reference-start)
                          (declare (type fixnum reference-start))
                          (when (and (<= reference-start last-reference-start)
                                     (are-backref-identical-p text source reference-start width
                                                              fold budget poll))
                            (let ((reference-end (the fixnum (+ reference-start width))))
                              (flet ((next-unit (unit-end)
                                       (declare (type fixnum unit-end))
                                       (when (> unit-end position)
                                         ;; Bound stack use across all variable stages.
                                         (when (> (+ depth unit-depth) 128)
                                           (throw 'are-backref-budget (values nil nil)))
                                         (visit unit-end (1+ count) (+ depth unit-depth) (- unit-end position)))))
                                (declare (dynamic-extent #'next-unit))
                                (flet ((scan-tail (start)
                                         (if suffix
                                             (are-backref-scan-context suffix suffix-width text start
                                                                       budget poll #'next-unit)
                                             (next-unit start))))
                                  (declare (dynamic-extent #'scan-tail))
                                  (if references
                                      (are-backref-scan-unit-references references program text
                                                                        capture-start capture-end reference-end
                                                                        budget poll #'scan-tail)
                                      (scan-tail reference-end))))))))
                   (declare (dynamic-extent #'scan-suffix))
                   (if prefix-width
                       (are-backref-scan-context prefix prefix-width text position budget poll #'scan-suffix)
                       (are-backref-scan prefix text position budget poll #'scan-suffix
                                         last-reference-start))))))
      (visit target 0 depth 0)
      best)))

(defun are-backref-fixed-unit-references-end (references program text capture-start capture-end
                                              position budget poll)
  "Match the remaining references in a unit with fixed-width gaps."
  (declare (type are-backref program) (type simple-string text)
           (type fixnum capture-start capture-end position) (optimize (speed 3)))
  (let ((length (length text))
        (capture-width (- capture-end capture-start (are-backref-capture-tail program)))
        (fold (are-backref-fold program)))
    (declare (type fixnum capture-width))
    (dolist (reference references position)
      (let* ((gap (the fixnum (are-backref-unit-reference-prefix-width reference)))
             (fixed-width (are-backref-unit-reference-source-width reference))
             (width (or fixed-width capture-width))
             (source (if fixed-width
                         (+ capture-end (are-backref-unit-reference-source-offset reference))
                         capture-start)))
        (declare (type fixnum width source))
        (when (> gap (- length position)) (return nil))
        (let ((start (the fixnum (+ position gap))))
          (unless (and (<= width (- length start))
                       (are-backref-unit-suffix-p (are-backref-unit-reference-prefix reference)
                                                  text position start budget poll)
                       (are-backref-identical-p text source start width fold budget poll))
            (return nil))
          (setf position (+ start width)))))))

(defun are-backref-repetitions-end (program stages text capture-start capture-end target
                                    shorter existence-only budget poll depth)
  "Try each viable repeat count and keep the preferred overall end."
  (declare (type are-backref program) (type simple-string text)
           (type fixnum capture-start capture-end target) (optimize (speed 3)))
  (let* ((stage (first stages))
         (length (length text))
         (source-width (are-backref-stage-source-width stage))
         (source (if source-width (+ capture-end (are-backref-stage-source-offset stage))
                     capture-start))
         (width (or source-width (- capture-end capture-start (are-backref-capture-tail program))))
         (unit-prefix-width (are-backref-stage-unit-prefix-width stage))
         (unit-prefix (are-backref-stage-unit-prefix stage))
         (suffix (are-backref-stage-unit-suffix stage))
         (suffix-width (are-backref-stage-unit-suffix-width stage))
         (extra-width (are-backref-stage-extra-width stage))
         (references (are-backref-stage-unit-references stage))
         (minimum (are-backref-stage-minimum stage))
         (maximum (are-backref-stage-maximum stage))
         (end nil))
    (declare (type fixnum source width))
    (unless (and unit-prefix-width suffix-width extra-width)
      (return-from are-backref-repetitions-end
        (are-backref-variable-repetitions-end program stages text capture-start capture-end
                                              target source width shorter existence-only budget poll depth)))
    (when (and (zerop width) (zerop unit-prefix-width) (zerop suffix-width)
               (zerop extra-width)
               (or (zerop (are-backref-stage-extra-copies stage))
                   (= capture-end (+ capture-start (are-backref-capture-tail program)))))
      (return-from are-backref-repetitions-end
        (unless (and unit-prefix (> minimum 1))
          (are-backref-follow-stages program (rest stages) text capture-start capture-end target
                                     shorter existence-only budget poll depth))))
    (loop for count of-type fixnum from 0
          do (when (and shorter end (>= target end)) (return end))
             (when (>= count minimum)
               (let ((found (are-backref-follow-stages program (rest stages) text
                                                       capture-start capture-end target
                                                       shorter existence-only budget poll depth)))
                 (when found
                   (when (or existence-only (and shorter (= found target))) (return found))
                   (when (are-backref-better-end-p found end shorter) (setf end found)))))
             (when (or (eql count maximum) (> unit-prefix-width (- length target)))
               (return end))
             (let ((reference-start (the fixnum (+ target unit-prefix-width))))
               (when (or (> (+ width suffix-width) (- length reference-start))
                         (and unit-prefix
                              (progn
                                (are-backref-tick budget poll)
                                (not (are-backref-region-matches-p unit-prefix text target reference-start budget poll))))
                         (not (are-backref-identical-p text source reference-start width
                                                       (are-backref-fold program) budget poll)))
                 (return end))
               (let ((reference-end (the fixnum (+ reference-start width))))
                 (when references
                   (let ((next (are-backref-fixed-unit-references-end references program text
                                                                      capture-start capture-end reference-end
                                                                      budget poll)))
                     (unless next (return end))
                     (setf reference-end next)))
                 (unless (<= suffix-width (- length reference-end)) (return end))
                 (let ((unit-end (the fixnum (+ reference-end suffix-width))))
                   (unless (are-backref-unit-suffix-p suffix text reference-end unit-end budget poll)
                     (return end))
                   (setf target unit-end)))))))

(defun are-backref-follow-stages (program stages text begin capture-end start
                                  shorter existence-only budget poll depth)
  "Match successive references using the same capture. Select only the final end."
  (unless stages
    (return-from are-backref-follow-stages
      (are-backref-prefix-end (are-backref-suffix program) text start shorter budget poll)))
  (let ((stage (first stages))
        (best nil))
    (are-backref-scan-context
     (are-backref-stage-separator stage) (are-backref-stage-width stage) text start budget poll
     (lambda (target)
       (let ((end (are-backref-repetitions-end program stages text begin capture-end target
                                               shorter existence-only budget poll depth)))
         (when end
           (when existence-only (return-from are-backref-follow-stages end))
           (when (are-backref-better-end-p end best shorter) (setf best end))))))
    best))

(defun are-backref-at (program text start existence-only budget poll)
  "Select the capture for a match starting exactly at START."
  (declare (type are-backref program) (type simple-string text) (type fixnum start)
           (type (simple-array fixnum (1)) budget) (type (or null function) poll)
           (optimize (speed 3)))
  (let ((best nil)
        (best-begin nil)
        (best-capture nil)
        (shorter (are-backref-shorter program)))
    (declare (type (or null fixnum) best best-begin best-capture))
    (are-backref-scan-context
     (are-backref-prefix program) (are-backref-prefix-width program) text start budget poll
     (lambda (begin)
       (are-backref-scan-capture
        program text begin budget poll
        (lambda (index)
          (let ((end (are-backref-follow-stages program (are-backref-stages program) text
                                                begin index index (or shorter existence-only)
                                                existence-only budget poll 0)))
            (when end
              (when existence-only (return-from are-backref-at (values begin (- index (are-backref-capture-tail program)))))
              (when (or (are-backref-better-end-p end best shorter)
                        (and (= end best)
                             (if (= begin best-begin)
                                 (not (are-backref-capture-shorter program))
                                 (not (are-backref-prefix-shorter program)))))
                (setf best end best-begin begin best-capture index))))))))
    (when best (values best-begin (- best-capture (are-backref-capture-tail program))))))

(defun are-backref-region-leading-literal (region)
  (etypecase region
    (are-nfa
     (are-nfa-leading-literal (are-nfa-initial region) (are-nfa-atoms region)))
    (are-backref-wide-region
     (let* ((program (are-backref-wide-region-program region))
            (entry (are-wide-nfa-entry program))
            (code (aref (are-wide-nfa-atoms program) entry)))
       (when (and (plusp entry) (minusp (aref (are-wide-nfa-other program) entry))
                  (< code char-code-limit))
         (code-char code))))))

(defun are-backref-exec-core (program text span poll budget)
  "Return match and handled flags. Excessive candidate work requests fallback."
  (declare (type are-backref program) (type simple-string text)
           (type (or null (simple-array span-word (*))) span)
           (type (or null function) poll)
           (type (simple-array fixnum (1)) budget) (optimize (speed 3)))
  (when poll (funcall poll))
  (unless (are-backref-terminal-possible-p (are-backref-terminal-literal program) text poll)
    (return-from are-backref-exec-core (values nil t)))
  (setf (aref budget 0) +are-backref-work-limit+)
  (let* ((size (length text))
         (anchored (are-backref-anchored-start program))
         (leading (when (and (not anchored) (>= size 64))
                    (let ((first-region (if (eql (are-backref-prefix-width program) 0)
                                            (are-backref-capture program)
                                            (are-backref-prefix program))))
                      (are-backref-region-leading-literal first-region))))
         (uppercase (are-leading-uppercase leading (are-backref-fold program))))
    (catch 'are-backref-budget
      (loop for start of-type fixnum from 0 to (if anchored 0 size)
            do (when leading
                 (when (= start size) (return))
                 (when (are-leading-literal-miss-p (char text start) leading uppercase)
                   (setf start (or (are-seek-literal leading text (1+ start) size poll uppercase)
                                   (return)))))
               (are-backref-tick budget poll)
               (multiple-value-bind (capture-start capture-end)
                   (are-backref-at program text start (null span) budget poll)
                 (when capture-start
                   (when span
                     (setf (aref span 0) capture-start (aref span 1) capture-end))
                   (return-from are-backref-exec-core (values t t)))))
      (values nil t))))

(declaim (inline call-with-are-backref-scratch))
(defun call-with-are-backref-scratch (needed wide-variable-p text workspace function
                                      &optional dissection-width)
  (declare (dynamic-extent function))
  (let* ((*are-backref-frontier*
           (when (plusp needed)
             (let ((cached (when workspace (are-backref-workspace-frontier workspace))))
               (if (and cached (>= (length cached) needed))
                   cached
                   (make-array needed :element-type 'fixnum)))))
         (*are-backref-endpoints*
           (when wide-variable-p
             (let* ((needed-bits (if dissection-width
                                     (* 2 (1+ dissection-width))
                                     (are-backref-endpoint-workspace-size text)))
                    (cached (when workspace (are-backref-workspace-endpoints workspace))))
               (if (and cached (>= (length cached) needed-bits))
                   cached
                   (make-array needed-bits :element-type 'bit)))))
         (*are-backref-endpoint-base* 0))
    (funcall function)))

(defun are-backref-match-adjacent (program state text span poll)
  "Match a single captured character immediately followed by its reference."
  (declare (ignorable poll span)
           (type are-nfa program) (type fixnum state) (type simple-string text)
           (type (or null (simple-array span-word (*))) span)
           (type (or null function) poll) (optimize (speed 3)))
  (when poll (funcall poll))
  (let ((atom (aref (are-nfa-atoms program) state))
        (class (svref (are-nfa-classes program) state))
        (ascii-accept (are-nfa-ascii-accept program))
        (state-bit (ash 1 state))
        (fold (are-nfa-fold program)))
    (declare (type (integer 0 #.most-positive-fixnum) state-bit)
             (ignorable atom class ascii-accept state-bit fold))
    (macrolet ((scan ()
                 '(loop for index of-type fixnum below (1- (length text))
                   for left = (char text index)
                   for right = (char text (1+ index))
                   for character = (if fold (are-fold-c left) left)
                   do (when (and poll (plusp index) (zerop (logand index 4095))) (funcall poll))
                   when (and (or (char= left right)
                              (and fold (char= character (are-fold-c right))))
                         (let ((code (char-code character)))
                           (if (< code 128)
                               (plusp (logand state-bit (aref ascii-accept code)))
                               (if (= atom +are-nfa-class+)
                                   (are-nfa-class-p class code fold)
                                   (are-fixed-atom-p atom code)))))
                   do (when span (setf (aref span 0) index (aref span 1) (1+ index)))
                   (return (values t t))
                   finally (return (values nil t)))))
      (%with-string-layout text
        (scan)))))

(declaim (inline are-backref-delimited-copy-p))
(defun are-backref-delimited-copy-p (text start width poll)
  (declare (type simple-string text) (type fixnum start width)
           (type (or null function) poll) (optimize (speed 3)))
  (if (and poll (> width 4096))
      (loop for index of-type fixnum from 0 below width by 4096
            for end of-type fixnum = (+ index (min 4096 (- width index)))
            do (funcall poll)
            always (string= text text :start1 index :end1 end
                                      :start2 (+ start index) :end2 (+ start end)))
      (string= text text :end1 width :start2 start :end2 (+ start width))))

(declaim (inline are-backref-match-single-ascii-delimited))
(defun are-backref-match-single-ascii-delimited (plan text)
  "Match ^([low-high]{min,max})D\\1$ on a simple base string in one pass.
Returns the capture width on a match, or NIL on a miss."
  (declare (type are-delimited-reference plan)
           (type simple-base-string text)
           (optimize (speed 3) (safety 0)))
  (let ((length (length text)))
    (declare (type fixnum length))
    (when (oddp length)
      (let ((width (ash length -1))
            (run-min (are-delimited-reference-run-min plan))
            (run-max (are-delimited-reference-run-max plan)))
        (declare (type fixnum width run-min))
        (when (and (>= width run-min)
                   (or (null run-max) (<= width (the fixnum run-max)))
                   (= (char-code (char text width))
                      (are-delimited-reference-delimiter-code plan)))
          (let ((low (are-delimited-reference-run-low plan))
                (high (are-delimited-reference-run-high plan))
                (second (the fixnum (1+ width))))
            (declare (type (unsigned-byte 8) low high) (type fixnum second))
            (when (loop for index of-type fixnum below width
                        for code of-type (unsigned-byte 8) = (char-code (char text index))
                        always (and (= code (char-code (char text (the fixnum (+ second index)))))
                                    (<= low code high)))
              width)))))))

(defun are-backref-match-delimited-repeat (plan text span poll)
  (declare (type are-delimited-reference plan) (type simple-string text)
           (type (or null function) poll) (optimize (speed 3)))
  (let* ((delimiter (are-delimited-reference-delimiter plan))
         (length (length text)))
    ;; With exactly one copy, the subject length determines the capture
    ;; width and hence the delimiter position.
    (when (and (null poll) (eql (are-delimited-reference-maximum plan) 1)
               (= (are-delimited-reference-minimum plan) 1))
      (when (and (are-delimited-reference-single-ascii-p plan)
                 (typep text 'simple-base-string))
        (let ((width (are-backref-match-single-ascii-delimited plan text)))
          (when (and span width)
            (setf (aref span 0) 0 (aref span 1) width))
          (return-from are-backref-match-delimited-repeat (values (not (null width)) t))))
      (let* ((width (ash length -1))
             (matched (and (oddp length) (char= (char text width) delimiter)
                           (are-backref-delimited-copy-p text (1+ width) width nil)
                           (are-nfa-run-matches-range-p (are-delimited-reference-capture-run plan)
                                                        text 0 width nil nil))))
        (when (and span matched)
          (setf (aref span 0) 0 (aref span 1) width))
        (return-from are-backref-match-delimited-repeat (values matched t))))
    (let ((width (are-find-delimiter delimiter text poll)))
      (unless width (return-from are-backref-match-delimited-repeat (values nil t)))
      (let ((step (1+ width))
            (maximum (are-delimited-reference-maximum plan)))
        (multiple-value-bind (count remainder) (truncate (- length width) step)
          (let ((matched
                  (and (zerop remainder)
                       (>= count (are-delimited-reference-minimum plan))
                       (or (null maximum) (<= count maximum))
                       (are-nfa-run-matches-range-p (are-delimited-reference-capture-run plan)
                                                    text 0 width nil poll)
                       (loop with next-poll of-type fixnum = width
                             for index of-type fixnum from width below length by step
                             do (when (and poll (>= index next-poll))
                                  (funcall poll)
                                  (setf next-poll (+ index (min 4096 (- length index)))))
                             always (and (char= (char text index) delimiter)
                                         (are-backref-delimited-copy-p text (1+ index) width poll))))))
            (when (and matched span)
              (setf (aref span 0) 0 (aref span 1) width))
            (values matched t)))))))

(defstruct are-fast-ascii-backref
  (kind :word-dup :type keyword :read-only t)
  (open-byte 0 :type (unsigned-byte 8) :read-only t)
  (low 0 :type (unsigned-byte 8) :read-only t)
  (high 0 :type (unsigned-byte 8) :read-only t)
  (min-len 1 :type fixnum :read-only t)
  (max-len most-positive-fixnum :type fixnum :read-only t)
  (close1-byte 0 :type (unsigned-byte 8) :read-only t)
  (excl-byte 0 :type (unsigned-byte 8) :read-only t)
  (close2-bytes (make-array 0 :element-type '(unsigned-byte 8))
   :type (simple-array (unsigned-byte 8) (*)) :read-only t)
  (suffix-byte -1 :type fixnum :read-only t))

(defun are-compile-fast-ascii-backref (tree fold)
  "Recognize unanchored single-copy ASCII backreference shapes:
  1. :WORD-DUP:      \\m([lo-hi]{min,max}) <sep> \\1 \\M
     where [lo-hi] is a subset of word chars and <sep> is a non-word ASCII byte.
  2. :DELIMITED-TAG: <open>([lo-hi]{min,max})<close1>[^<excl>]*<close2...>\\1<suffix>
     where <open>, <close1>, <excl>, <suffix> are ASCII bytes disjoint from [lo-hi]
     and <close2...> starts with <excl>."
  (when fold (return-from are-compile-fast-ascii-backref nil))
  (labels ((flatten (node)
             (if (and (consp node) (eq (first node) :sequence))
                 (loop for child in (rest node) append (flatten child))
                 (list node)))
           (ascii-byte-p (x) (and (integerp x) (<= 0 x 127)))
           (word-byte-p (c)
             (or (<= 48 c 57) (<= 65 c 90) (<= 97 c 122) (= c 95)))
           (extract-cap (node)
             (when (and (consp node) (eq (first node) :capture))
               (let ((body (are-nfa-unwrap-singleton-sequences (second node))))
                 (when (and (consp body) (eq (first body) :repeat))
                   (destructuring-bind (atom min max pref) (rest body)
                     (when (and (integerp min) (>= min 1)
                                (not (eq pref :shorter))
                                (consp atom) (eq (first atom) :class) (null (second atom)))
                       (let ((ranges (third atom)))
                         (when (and (simple-vector-p ranges) (= (length ranges) 1))
                           (let ((lo (car (svref ranges 0)))
                                 (hi (cdr (svref ranges 0))))
                             (when (<= 0 lo hi 127)
                               (values lo hi min (or max most-positive-fixnum))))))))))))
           (extract-neg-star (node)
             (when (and (consp node) (eq (first node) :repeat))
               (destructuring-bind (atom min max pref) (rest node)
                 (when (and (eql min 0) (null max)
                            (not (eq pref :shorter))
                            (consp atom) (eq (first atom) :class)
                            (eq (second atom) :negated))
                   (let ((ranges (third atom)))
                     (when (and (simple-vector-p ranges) (= (length ranges) 1)
                                (eql (car (svref ranges 0)) (cdr (svref ranges 0)))
                                (ascii-byte-p (car (svref ranges 0))))
                       (car (svref ranges 0)))))))))
    (let* ((items (flatten tree))
           (n (length items)))
      ;; Shape 1: :word-start (:capture [lo-hi]{min,max}) sep (:backref 1) :word-end
      (when (and (= n 5)
                 (eq (first items) :word-start)
                 (ascii-byte-p (third items))
                 (equal (fourth items) '(:backref 1))
                 (eq (fifth items) :word-end))
        (multiple-value-bind (lo hi min-len max-len) (extract-cap (second items))
          (let ((sep (third items)))
            (when (and lo (not (word-byte-p sep))
                       (loop for c from lo to hi always (word-byte-p c)))
              (return-from are-compile-fast-ascii-backref
                (make-are-fast-ascii-backref
                 :kind :word-dup
                 :low lo :high hi
                 :min-len min-len :max-len max-len
                 :close1-byte sep))))))
      ;; Shape 2: open (:capture [lo-hi]{min,max}) close1 [^excl]* close2... (:backref 1) suffix
      (when (and (>= n 6)
                 (ascii-byte-p (first items))
                 (ascii-byte-p (third items)))
        (multiple-value-bind (lo hi min-len max-len) (extract-cap (second items))
          (let ((excl (extract-neg-star (fourth items))))
            (when (and lo excl)
              (let ((ref-pos (position '(:backref 1) items :start 4 :test #'equal)))
                (when (and ref-pos (> ref-pos 4) (= ref-pos (- n 2)))
                  (let ((open (first items))
                        (close1 (third items))
                        (close2-list (subseq items 4 ref-pos))
                        (suffix (nth (1+ ref-pos) items)))
                    (when (and (every #'ascii-byte-p close2-list)
                               (eql (first close2-list) excl)
                               (ascii-byte-p suffix)
                               (not (<= lo open hi))
                               (not (<= lo close1 hi)))
                      (make-are-fast-ascii-backref
                       :kind :delimited-tag
                       :open-byte open :low lo :high hi
                       :min-len min-len :max-len max-len
                       :close1-byte close1
                       :excl-byte excl
                       :close2-bytes (coerce close2-list '(simple-array (unsigned-byte 8) (*)))
                       :suffix-byte suffix))))))))))))

(declaim (inline are-fast-ascii-word-byte-p))
(defun are-fast-ascii-word-byte-p (code)
  (declare (type (unsigned-byte 32) code))
  (or (<= 48 code 57) (<= 65 code 90) (<= 97 code 122) (= code 95)))

(defun are-exec-fast-ascii-backref (plan text span poll)
  "Execute ARE-FAST-ASCII-BACKREF in one zero-allocation pass."
  (declare (type are-fast-ascii-backref plan)
           (type simple-string text)
           (type (or null (simple-array span-word (*))) span)
           (type (or null function) poll)
           (optimize (speed 3) (safety 0)))
  (let* ((kind (are-fast-ascii-backref-kind plan))
         (lo (are-fast-ascii-backref-low plan))
         (hi (are-fast-ascii-backref-high plan))
         (min-len (are-fast-ascii-backref-min-len plan))
         (max-len (are-fast-ascii-backref-max-len plan))
         (len (length text))
         (char-probe (and (typep text 'simple-base-string) *are-vector-probe-char*)))
    (declare (type (unsigned-byte 8) lo hi)
             (type fixnum min-len max-len len))
    (flet ((find-byte (from code limit)
             (declare (type fixnum from limit) (type (unsigned-byte 8) code))
             (cond
               ((and char-probe (>= (the fixnum (- limit from)) 16))
                (funcall (the function char-probe) text from limit code))
               (t
                (loop for i of-type fixnum from from below limit
                      when (= (char-code (char text i)) code)
                        return i))))
           (eq-slice (s1 s2 count)
             (declare (type fixnum s1 s2 count))
             (loop for k of-type fixnum from 0 below count
                   do (when (and poll (zerop (logand k 4095))) (funcall poll))
                   always (= (char-code (char text (the fixnum (+ s1 k))))
                             (char-code (char text (the fixnum (+ s2 k))))))))
      (declare (inline find-byte eq-slice))
      (flet ((find-byte-polled (from code)
               (declare (type fixnum from) (type (unsigned-byte 8) code))
               (loop while (< from len)
                     do (let ((chunk-end (if poll (are-poll-chunk-end from len) len)))
                          (declare (type fixnum chunk-end))
                          (when poll (funcall poll))
                          (let ((hit (find-byte from code chunk-end)))
                            (when hit (return hit)))
                          (setf from chunk-end)))))
        (declare (inline find-byte-polled))
        (ecase kind
          (:word-dup
           (let ((sep (are-fast-ascii-backref-close1-byte plan))
                 (pos min-len))
             (declare (type (unsigned-byte 8) sep) (type fixnum pos))
             (loop while (< pos len)
                   do (let ((limit (if poll (are-poll-chunk-end pos len) len)))
                        (declare (type fixnum limit))
                        (when poll (funcall poll))
                        (let ((sp (find-byte pos sep limit)))
                          (if (not sp)
                              (setf pos limit)
                              (let* ((sp (the fixnum sp))
                                     (ws sp))
                                (declare (type fixnum sp ws))
                                (loop while (> ws 0)
                                      do (let ((c (char-code (char text (the fixnum (1- ws))))))
                                           (declare (type (unsigned-byte 32) c))
                                           (unless (<= lo c hi) (return))
                                           (when (and poll (zerop (logand ws 4095))) (funcall poll))
                                           (decf ws)))
                                (let ((wlen (the fixnum (- sp ws))))
                                  (declare (type fixnum wlen))
                                  (when (and (>= wlen min-len) (<= wlen max-len)
                                             (or (zerop ws)
                                                 (not (are-fast-ascii-word-byte-p (char-code (char text (the fixnum (1- ws)))))))
                                             (<= (the fixnum (+ sp 1 wlen)) len)
                                             (or (= (the fixnum (+ sp 1 wlen)) len)
                                                 (not (are-fast-ascii-word-byte-p (char-code (char text (the fixnum (+ sp 1 wlen)))))))
                                             (eq-slice ws (the fixnum (1+ sp)) wlen))
                                    (when span
                                      (setf (aref span 0) ws (aref span 1) sp))
                                    (return (values t t))))
                                (setf pos (the fixnum (1+ sp)))))))
                   finally (return (values nil t)))))
          (:delimited-tag
           (let* ((open (are-fast-ascii-backref-open-byte plan))
                  (close1 (are-fast-ascii-backref-close1-byte plan))
                  (excl (are-fast-ascii-backref-excl-byte plan))
                  (close2 (are-fast-ascii-backref-close2-bytes plan))
                  (c2-len (length close2))
                  (suffix (are-fast-ascii-backref-suffix-byte plan))
                  (pos 0))
             (declare (type (unsigned-byte 8) open close1 excl)
                      (type (simple-array (unsigned-byte 8) (*)) close2)
                      (type fixnum c2-len suffix pos))
             (loop while (< pos len)
                   do (let ((limit (if poll (are-poll-chunk-end pos len) len)))
                        (declare (type fixnum limit))
                        (when poll (funcall poll))
                        (let ((op (find-byte pos open limit)))
                          (if (not op)
                              (setf pos limit)
                              (let* ((op (the fixnum op))
                                     (cap-s (the fixnum (1+ op)))
                                     (p cap-s))
                                (declare (type fixnum op cap-s p))
                                (loop while (< p len)
                                      do (let ((c (char-code (char text p))))
                                           (declare (type (unsigned-byte 32) c))
                                           (unless (<= lo c hi) (return))
                                           (when (and poll (zerop (logand p 4095))) (funcall poll))
                                           (incf p)))
                                (let ((clen (the fixnum (- p cap-s))))
                                  (declare (type fixnum clen))
                                  (when (and (>= clen min-len) (<= clen max-len)
                                             (< p len) (= (char-code (char text p)) close1))
                                    (let ((c2-pos (find-byte-polled (the fixnum (1+ p)) excl)))
                                      (unless c2-pos
                                        (return (values nil t)))
                                      (let ((c2p (the fixnum c2-pos)))
                                        (declare (type fixnum c2p))
                                        (when (and (<= (the fixnum (+ c2p c2-len clen 1)) len)
                                                   (= (char-code (char text (the fixnum (+ c2p c2-len clen)))) suffix)
                                                   (loop for k of-type fixnum from 1 below c2-len
                                                         always (= (char-code (char text (the fixnum (+ c2p k))))
                                                                   (aref close2 k)))
                                                   (eq-slice cap-s (the fixnum (+ c2p c2-len)) clen))
                                          (when span
                                            (setf (aref span 0) cap-s (aref span 1) p))
                                          (return (values t t)))))))
                                ;; OPEN is disjoint from [lo..hi], so the earliest later OPEN is >= P.
                                (setf pos p)))))
                   finally (return (values nil t))))))))))

(defun are-backref-exec (program text span poll &optional lookaround-workspace workspace)
  "Execute a compiled backreference with optional caller-owned scratch."
  (let ((plan (are-backref-delimited-repeat program)))
    (when plan
      (return-from are-backref-exec (are-backref-match-delimited-repeat plan text span poll))))
  (let ((fast (are-backref-fast-ascii program)))
    (when fast
      (return-from are-backref-exec (are-exec-fast-ascii-backref fast text span poll))))
  (let ((state (are-backref-adjacent-state program)))
    (when state
      (return-from are-backref-exec
        (are-backref-match-adjacent (are-backref-capture program) state text span poll))))
  (call-with-are-backref-scratch
   (are-backref-frontier-size program) (are-backref-wide-variable-p program) text workspace
   (lambda ()
     (flet ((execute ()
              (if workspace
                  (are-backref-exec-core program text span poll (are-backref-workspace-budget workspace))
                  (let ((budget (make-array 1 :element-type 'fixnum)))
                    (declare (dynamic-extent budget))
                    (are-backref-exec-core program text span poll budget)))))
       (declare (dynamic-extent #'execute))
       (let* ((prefix (are-backref-prefix program))
              (context (if (are-backref-wide-region-p prefix)
                           (are-backref-wide-region-program prefix)
                           prefix)))
         (call-with-are-lookarounds (are-program-lookarounds context) text poll
                                    lookaround-workspace #'execute *are-backref-frontier*))))))

(defstruct are-nested-capture
  (index 0 :type fixnum :read-only t)
  (prefix 0 :type fixnum :read-only t)
  (suffix 0 :type fixnum :read-only t))

(defstruct are-nested-capture-absent
  (start 0 :type fixnum :read-only t)
  (end 0 :type fixnum :read-only t))

(defstruct are-nested-capture-last
  (prefix 0 :type fixnum :read-only t)
  (suffix 0 :type fixnum :read-only t)
  (width nil :type (or null fixnum) :read-only t)
  (delimiter nil :type (or null character) :read-only t)
  (delimiter-at-end nil :read-only t)
  (fold nil :read-only t)
  (repeat-prefix nil :read-only t)
  (repeat-child nil :read-only t)
  (iteration-suffixes nil :read-only t)
  (shorter nil :read-only t)
  (layout nil :read-only t))

(defstruct are-nested-capture-split
  (left nil :read-only t)
  (right nil :read-only t)
  (shorter nil :read-only t)
  (prefix 0 :type fixnum :read-only t)
  (suffix 0 :type fixnum :read-only t)
  (left-captures nil :read-only t)
  (right-captures nil :read-only t))

(defstruct are-nested-capture-alternation
  (prefix 0 :type fixnum :read-only t)
  (suffix 0 :type fixnum :read-only t)
  (branches nil :read-only t))

(defstruct are-capture-sequence-step
  (program nil :read-only t)
  (capture nil :read-only t)
  (nested-captures nil :read-only t)
  (optional nil :read-only t)
  (optional-steps nil)
  (alternatives nil)
  (optional-capture-start 0 :type fixnum :read-only t)
  (optional-capture-end 0 :type fixnum :read-only t)
  (prefer-empty-capture nil :read-only t)
  (last-width nil :type (or null fixnum) :read-only t)
  (repeat-steps nil :read-only t)
  (unit-tail nil :read-only t)
  (ordered-unit-splits nil :read-only t)
  (empty-unit-p nil :read-only t)
  (unit-minimum-width 1 :type fixnum :read-only t)
  (unit-maximum-width nil :type (or null fixnum) :read-only t)
  (minimum-width 0 :type fixnum :read-only t)
  (maximum-width nil :type (or null fixnum) :read-only t)
  (suffix-minimum-width 0 :type fixnum)
  (suffix-maximum-width nil :type (or null fixnum))
  (repeat-width nil :type (or null fixnum) :read-only t)
  (repeat-capture nil :read-only t)
  (repeat-prefix nil :read-only t)
  (repeat-child nil :read-only t)
  (iteration-suffixes nil :read-only t)
  (iteration-shorter nil :read-only t)
  (reference nil :read-only t)
  (width nil :type (or null fixnum) :read-only t)
  (minimum 1 :type fixnum :read-only t)
  (maximum 1 :type (or null fixnum) :read-only t)
  (shorter nil :read-only t))

(defun are-build-reference-search (tree fold lookarounds)
  "Compile a search expression with each reference replaced by its unconstrained source."
  (let ((sources (make-array +are-capture-slots+ :adjustable t :fill-pointer 0)))
    (labels ((walk (node)
               (cond
                 ((atom node) (values node (if (keywordp node) '(:sequence) node)))
                 (t
                  (case (first node)
                    (:class (values node node))
                    (:lookaround (values node '(:sequence)))
                    (:capture
                     (let ((slot (vector-push-extend nil sources)))
                       (multiple-value-bind (exact unconstrained) (walk (second node))
                         (setf (aref sources slot) unconstrained)
                         (values exact unconstrained))))
                    (:backref
                     (let* ((slot (1- (second node)))
                            (source (when (< -1 slot (length sources)) (aref sources slot))))
                       (unless source (return-from are-build-reference-search nil))
                       (values source source)))
                    (:repeat
                     (multiple-value-bind (exact unconstrained) (walk (second node))
                       (values (list* :repeat exact (cddr node))
                               (list* :repeat unconstrained (cddr node)))))
                    ((:sequence :alternate)
                     (let ((exact nil) (unconstrained nil))
                       (dolist (child (rest node))
                         (multiple-value-bind (a b) (walk child)
                           (push a exact)
                           (push b unconstrained)))
                       (values (cons (first node) (nreverse exact))
                               (cons (first node) (nreverse unconstrained))))))))))
      (are-build-nfa (list :sequence (list :repeat +are-dot+ 0 nil t) (walk tree))
                     fold nil lookarounds t))))

(defstruct are-capture-sequence
  (capture-count 0 :type fixnum :read-only t)
  (steps nil :read-only t)
  (branches nil :read-only t)
  (impossible nil :read-only t)
  (assertion-context nil :read-only t)
  (search nil :read-only t)
  (frontier-size 0 :type fixnum :read-only t)
  (wide-variable-p nil :read-only t)
  (repeat-stack-p nil :read-only t)
  (shorter nil :read-only t)
  (anchored nil :read-only t)
  (anchored-end nil :read-only t)
  (fold nil :read-only t)
  (terminal-literal nil :read-only t))

(defun are-tree-has-backreference-p (node)
  (when (consp node)
    (case (first node)
      (:backref t)
      ((:sequence :alternate) (some #'are-tree-has-backreference-p (rest node)))
      ((:capture :repeat) (are-tree-has-backreference-p (second node))))))

(defun are-capture-steps-width (steps)
  (loop with width = 0
        for step in steps
        for step-width = (case (are-capture-sequence-step-optional step)
                           ((:never :empty) 0)
                           ((:maybe :iteration :group) nil)
                           (otherwise (are-capture-sequence-step-width step)))
        unless step-width return nil
          do (incf width step-width)
        finally (return width)))

(defun are-capture-step-maximum-width (step)
  (or (are-capture-sequence-step-width step)
      (are-capture-sequence-step-maximum-width step)))

(defun are-capture-steps-maximum-width (steps)
  (loop for step in steps
        for width = (are-capture-step-maximum-width step)
        unless width return nil
          sum width))

(defun are-reference-unit-prefix-splits-p (steps)
  "Check whether the unit can be dissected by ordered prefix splits."
  ;; The emitter admits :GROUP only with a nonnullable child and a fixed-width
  ;; trailing suffix.  For an exact unit endpoint, at most one of the present
  ;; and absent branches can fit.
  (every (lambda (step)
           (and (member (are-capture-sequence-step-optional step)
                        '(nil :maybe :iteration :never :empty :fail :group))
                (not (are-capture-sequence-step-alternatives step))))
         steps))

(defun are-reference-unit-ordered-splits-p (steps)
  (or (some (lambda (step)
              (or (are-capture-sequence-step-nested-captures step)
                  (member (are-capture-sequence-step-optional step) '(:maybe :iteration))
                  (and (are-capture-sequence-step-repeat-steps step)
                       (null (are-capture-sequence-step-width step)))
                  (and (are-capture-sequence-step-reference step)
                       (not (eql (are-capture-sequence-step-minimum step)
                                 (are-capture-sequence-step-maximum step))))))
            steps)
      (> (count-if-not (lambda (step)
                         (or (are-capture-sequence-step-reference step)
                             (are-capture-sequence-step-width step)))
                       steps)
         1)))

(defun are-build-capture-sequence (tree fold lookarounds has-lookarounds
                                   &optional capture-only branch-offset search)
  (unless (eq (first tree) :sequence)
    (return-from are-build-capture-sequence nil))
  ;; Branch offsets preserve lexical numbering. Earlier branches cannot supply
  ;; a source capture to this sequence, so their slots have no source body.
  (let ((steps nil)
        (pending nil)
        (captures (make-list (or branch-offset 0)))
        (constrained-captures nil)
        (reference-capture-widths nil)
        (reference-p nil)
        (frontier-size (max (are-lookaround-list-frontier-size lookarounds)
                            (if (are-wide-nfa-p search) (are-wide-nfa-workspace-size search) 0)))
        (wide-variable-p nil)
        (repeat-stack-p nil))
    (labels ((region (node)
               (let ((program (are-build-backref-region node fold)))
                 (when (are-backref-wide-region-p program)
                   (unless (are-backref-wide-region-width program) (setf wide-variable-p t))
                   (setf frontier-size
                         (max frontier-size
                              (are-wide-nfa-workspace-size (are-backref-wide-region-program program)))))
                 program))
             (wide-split-program (node)
               (let ((program (are-build-nfa node fold nil nil :force)))
                 (unless program (return-from are-build-capture-sequence nil))
                 (setf wide-variable-p t
                       frontier-size (max frontier-size (are-wide-nfa-workspace-size program)))
                 program))
             (split-programs (left right)
               (let ((first (are-build-nfa left fold))
                     (second (are-build-nfa right fold)))
                 (if (and first second)
                     (values first second)
                     (values (wide-split-program left)
                             (wide-split-program (are-reverse-nfa-tree right))))))
             (iteration-programs (child repeat maximum program)
               (let* ((nodes (if maximum
                                 (loop for count downfrom (1- maximum) to 0
                                       collect (list :repeat child 0 count nil))
                                 (list repeat)))
                      (left (are-build-nfa child fold))
                      (suffixes (when left
                                  (if maximum
                                      (loop for node in nodes collect (are-build-nfa node fold))
                                      (list (when (are-nfa-p program) program))))))
                 (if (and left (every #'identity suffixes))
                     (values left suffixes)
                     (values
                      (wide-split-program child)
                      (loop with remaining = +are-compile-work-limit+
                            for node in nodes
                            for right = (wide-split-program (are-reverse-nfa-tree node))
                            do (when (minusp (decf remaining (length (are-wide-nfa-atoms right))))
                                 (return-from are-build-capture-sequence nil))
                            collect right)))))
             (reserve-captures (node)
               (when (consp node)
                 (case (first node)
                   (:capture (push (second node) captures)
                    (reserve-captures (second node)))
                   (:repeat (reserve-captures (second node)))
                   ((:sequence :alternate) (mapc #'reserve-captures (rest node))))))
             (register-nested (node prefix suffix &optional constrained)
               (setf constrained (or constrained (are-backref-constrained-p node)))
               (cond
                 ((are-backref-regular-p node) nil)
                 ((eq (first node) :capture)
                  (let ((index (length captures))
                        (body (second node)))
                    (push body captures)
                    (when constrained (push index constrained-captures))
                    (cons (make-are-nested-capture :index index :prefix prefix :suffix suffix)
                          (register-nested body prefix suffix constrained))))
                 ((eq (first node) :repeat)
                  (let* ((child (second node))
                         (minimum (third node))
                         (maximum (fourth node))
                         (width (are-nfa-fixed-width child)))
                    (cond ((eql maximum 0)
                           (let ((start (length captures)))
                             (reserve-captures child)
                             (list (make-are-nested-capture-absent
                                    :start start :end (length captures)))))
                          ((and (= minimum 1) (eql maximum 1))
                           (register-nested child prefix suffix constrained))
                          ((and (typep width 'fixnum) (plusp width))
                           ;; Only the last iteration supplies its captures.
                           (list (make-are-nested-capture-last
                                  :prefix prefix :suffix suffix :width width
                                  :layout (register-nested child 0 0 constrained))))
                          ((and (zerop minimum) (eql maximum 1)
                                (not (are-backref-nullable-p child)))
                           ;; A consuming optional child and the empty choice
                           ;; cannot both match the same dissection range.
                           (register-nested (list :alternate child '(:sequence))
                                            prefix suffix constrained))
                          ((multiple-value-bind (delimiter at-end)
                               (are-backref-iteration-delimiter child fold)
                             (when delimiter
                               (list (make-are-nested-capture-last
                                      :prefix prefix :suffix suffix :delimiter delimiter
                                      :delimiter-at-end at-end :fold fold
                                      :layout (register-nested child 0 0 constrained))))))
                          ((and (plusp minimum) (not (are-tree-has-backreference-p child)))
                           ;; PostgreSQL compiles a mandatory regular repeat
                           ;; as a plain prefix followed by its final child.
                           (multiple-value-bind (left right)
                               (split-programs
                                (list :repeat child (1- minimum) (when maximum (1- maximum)) (fifth node))
                                child)
                             (list (make-are-nested-capture-last
                                    :prefix prefix :suffix suffix :repeat-prefix left :repeat-child right
                                    :shorter (eq (are-nfa-preference node) :shorter)
                                    :layout (register-nested child 0 0 constrained)))))
                          ((and (zerop minimum) (not (are-tree-has-backreference-p child)))
                           (let ((preference (are-nfa-preference child)))
                             (when (and (are-backref-nullable-p child)
                                        (are-nfa-vacuous-preference-p child))
                               (multiple-value-bind (resolved known)
                                   (are-nfa-empty-iteration-preference child width)
                                 (unless known (return-from are-build-capture-sequence nil))
                                 (setf preference resolved)))
                             (multiple-value-bind (program suffixes)
                                 (iteration-programs child node maximum (unless maximum (region node)))
                               (list (make-are-nested-capture-last
                                      :prefix prefix :suffix suffix :repeat-child program
                                      :iteration-suffixes suffixes
                                      :shorter (eq preference :shorter)
                                      :layout (register-nested child 0 0 constrained))))))
                          (t (return-from are-build-capture-sequence nil)))))
                 ((eq (first node) :alternate)
                  (list (make-are-nested-capture-alternation
                         :prefix prefix :suffix suffix
                         :branches
                         (loop for branch in (rest node)
                               for layout = (register-nested branch 0 0 constrained)
                               for program = (region branch)
                               unless program do (return-from are-build-capture-sequence nil)
                                 collect (cons program layout)))))
                 ((eq (first node) :sequence)
                  ;; A child capture can use the enclosing span when its
                  ;; siblings on either side have fixed total widths.
                  (let* ((children (rest node))
                         (widths (mapcar #'are-nfa-fixed-width children)))
                    (if (loop for preceding = nil then (cons width preceding)
                              for child in children
                              for (width . following) on widths
                              always (or (are-backref-regular-p child)
                                         (and (every #'integerp preceding)
                                              (every #'integerp following))))
                        (loop for preceding = nil then (cons width preceding)
                              for child in children
                              for (width . following) on widths
                              unless (are-backref-regular-p child)
                                append
                                (let ((left (reduce #'+ preceding :initial-value prefix))
                                      (right (reduce #'+ following :initial-value suffix)))
                                  (unless (and (typep left 'fixnum) (typep right 'fixnum))
                                    (return-from are-build-capture-sequence nil))
                                  (register-nested child left right constrained)))
                        (register-split children prefix suffix constrained))))
                 (t (return-from are-build-capture-sequence nil))))
             (register-split (children prefix suffix constrained &optional force-first)
               ;; A plain prefix stops at a structured capture or a preference
               ;; conflict. The conflicting atom gets its own split next.
               (let ((boundary children)
                     (conflict nil)
                     (preference 0))
                 (unless force-first
                   (setf boundary
                         (loop for tail on children
                               for node = (first tail)
                               unless (are-backref-regular-p node) return tail
                                 do (setf preference (logior preference (are-nfa-preference-bits node)))
                               when (= preference 3)
                                 do (setf conflict t)
                                 and return tail)))
                 (let* ((split-first (eq children boundary))
                        (left (if split-first (first children)
                                  (cons :sequence (ldiff children boundary))))
                        (tail (if split-first (rest children) boundary)))
                   (unless tail (return-from register-split (register-nested left prefix suffix constrained)))
                   (let* ((right (if (rest tail) (cons :sequence tail) (first tail)))
                          (left-captures (register-nested left 0 0 constrained))
                          (right-captures
                            (if (and conflict (not split-first))
                                (register-split tail 0 0 constrained t)
                                (register-nested right 0 0 constrained))))
                     (multiple-value-bind (left-program right-program) (split-programs left right)
                       (list (make-are-nested-capture-split
                              :left left-program :right right-program
                              :shorter (eq (are-nfa-preference left) :shorter)
                              :prefix prefix :suffix suffix
                              :left-captures left-captures :right-captures right-captures)))))))
             (emit (node capture &optional repetition nested)
               (let* ((program (region node))
                      (width (are-nfa-fixed-width node))
                      (maximum-width (unless width (are-nfa-maximum-width node))))
                 (unless (and program (or (null width) (typep width 'fixnum)))
                   (return-from are-build-capture-sequence nil))
                 (push (make-are-capture-sequence-step
                        :program program :capture capture
                        :nested-captures nested :width width
                        :maximum-width (when (typep maximum-width 'fixnum) maximum-width)
                        :minimum-width (if repetition 0 (min most-positive-fixnum (are-nfa-minimum-width node)))
                        :optional (when repetition (if (eql (fourth repetition) 0) :never :maybe))
                        :prefer-empty-capture
                        (and repetition (are-backref-nullable-p node)
                             (not (eq (are-nfa-preference node) :shorter)))
                        :shorter (eq (are-nfa-preference (or repetition node)) :shorter))
                       steps)))
             (emit-iteration (node child capture nested)
               (destructuring-bind (group minimum maximum preference) (rest node)
                 (declare (ignore group))
                 (let* ((body-width (are-nfa-fixed-width child))
                        (repeat (list :repeat child minimum maximum preference))
                        (width (are-nfa-fixed-width repeat))
                        (maximum-width (unless width (are-nfa-maximum-width repeat)))
                        (program (region repeat))
                        (optional (zerop minimum))
                        (child-shorter (eq (are-nfa-preference child) :shorter))
                        (needs-iteration (and optional (not (and body-width (plusp body-width)))))
                        (child-program nil)
                        (prefix nil)
                        (suffixes nil))
                   (unless (and program (or (null width) (typep width 'fixnum)))
                     (return-from are-build-capture-sequence nil))
                   (when (and needs-iteration (are-backref-nullable-p child)
                              (are-nfa-vacuous-preference-p child))
                     (multiple-value-bind (resolved known)
                         (are-nfa-empty-iteration-preference (second node) body-width)
                       (unless known (return-from are-build-capture-sequence nil))
                       (setf child-shorter (eq resolved :shorter))))
                   (cond
                     (needs-iteration
                      (setf (values child-program suffixes)
                            (iteration-programs child repeat maximum program)))
                     ((not body-width)
                      (setf (values prefix child-program)
                            (split-programs
                             (list :repeat child (1- minimum) (when maximum (1- maximum)) preference)
                             child))))
                   (push (make-are-capture-sequence-step
                          :program program :capture capture
                          :nested-captures nested :width width
                          :maximum-width (when (typep maximum-width 'fixnum) maximum-width)
                          :last-width body-width :repeat-prefix prefix :repeat-child child-program
                          :iteration-suffixes suffixes :iteration-shorter child-shorter
                          :optional (when optional :iteration)
                          :shorter (eq (are-nfa-preference repeat) :shorter))
                         steps))))
             (emit-reference (node &optional capture never)
               (let* ((repeated (eq (first node) :repeat))
                      (number (second (if repeated (second node) node)))
                      (count (length captures))
                      (child (when (<= 1 number count) (nth (- count number) captures)))
                      (minimum (if repeated (third node) 1))
                      (maximum (if repeated (fourth node) 1))
                      (source-width (or (cdr (assoc (1- number) reference-capture-widths))
                                        (and child (are-nfa-fixed-width child))))
                      (width (cond ((or never (eql maximum 0) (eql source-width 0)) 0)
                                   ((and source-width (eql minimum maximum))
                                    (* minimum source-width))))
                      (maximum-width (and source-width maximum (* source-width maximum))))
                 (setf reference-p t)
                 (cond
                   ((and branch-offset (<= 1 number branch-offset))
                    ;; A capture from an earlier top-level branch is absent.
                    ;; Keep the failure local so a repeat can skip this step.
                    (cond ((or never (eql maximum 0))
                           (when capture
                             (push (make-are-capture-sequence-step
                                    :capture capture :optional (if never :never :empty) :width 0)
                                   steps)))
                          (t (push (make-are-capture-sequence-step :optional :fail :width 0)
                                   steps))))
                   ((and child
                         (not (and (not search) (are-backref-nullable-p child)
                                   (or has-lookarounds (are-backref-constrained-p child)
                                       (member (1- number) constrained-captures)))))
                    (push (if never
                              (make-are-capture-sequence-step :capture capture :optional :never :width 0)
                              (make-are-capture-sequence-step
                               :capture capture :reference (1- number)
                               :minimum minimum :maximum maximum
                               :minimum-width
                               (min +are-pattern-length-limit+
                                    (* minimum (or source-width
                                                   (if (are-backref-nullable-p child) 0 1))))
                               :width (when (typep width 'fixnum) width)
                               :maximum-width (when (typep maximum-width 'fixnum) maximum-width)
                               :shorter (eq (are-nfa-preference node) :shorter)))
                          steps))
                   (t (return-from are-build-capture-sequence nil)))
                 ;; Keep the source tree for participation and assertion
                 ;; checks while passing this width proof to later references.
                 (when (and capture (typep width 'fixnum))
                   (push (cons capture width) reference-capture-widths))))
             (flush ()
               (when pending
                 (let ((prefix (nreverse pending))
                       (preference 0))
                   (loop for tail on prefix
                         for node = (first tail)
                         for bits = (are-nfa-preference-bits node)
                         do (setf preference (logior preference bits))
                            (when (= preference 3)
                              ;; C keeps the plain prefix separate from a
                              ;; conflicting atom or mixed-preference group.
                              (unless (eq prefix tail)
                                (emit (cons :sequence (ldiff prefix tail)) nil))
                              (emit node nil)
                              (setf prefix (rest tail) preference 0)))
                   (when prefix (emit (cons :sequence prefix) nil))
                   (setf pending nil))))
             (emit-optional-group (node)
               (flush)
               (let ((outer-steps steps)
                     (start (length captures)))
                 (setf steps nil)
                 (loop for (child . tail) on (rest (second node)) do (emit-node child tail))
                 (flush)
                 (setf steps
                       (cons (make-are-capture-sequence-step
                              :optional :group :optional-steps (nreverse steps)
                              :optional-capture-start start :optional-capture-end (length captures)
                              :shorter (eq (are-nfa-preference node) :shorter))
                             outer-steps))))
             (check-reference-alternation (body)
               (when (and (not search) (are-backref-nullable-p tree)
                          (some (lambda (branch)
                                  (and (are-backref-constrained-p branch)
                                       (are-backref-nullable-p branch)))
                                (rest body)))
                 ;; C's approximate search can suppress an assertion-only
                 ;; empty branch beside a backreference.
                 (return-from are-build-capture-sequence nil)))
             (emit-alternation (body)
               (check-reference-alternation body)
               (let ((outer-steps steps)
                     (start (length captures))
                     (width nil)
                     (minimum-width most-positive-fixnum)
                     (ordered-splits nil))
                 (let ((branches
                         (loop for branch in (rest body)
                               collect
                               (progn
                                 (setf steps nil)
                                 (loop for (node . tail) on (rest branch) do (emit-node node tail t))
                                 (flush)
                                 (let ((branch-width (are-capture-steps-width steps)))
                                   (cond
                                     ((typep branch-width 'fixnum)
                                      (setf minimum-width (min minimum-width branch-width)
                                            width (cond ((null width) branch-width)
                                                        ((eql width branch-width) width)
                                                        (t :variable))))
                                     ((are-reference-unit-prefix-splits-p steps)
                                      (setf width :variable
                                            minimum-width
                                            (min minimum-width
                                                 (loop for step in steps
                                                       sum (are-capture-sequence-step-minimum-width step)))
                                            ordered-splits
                                            (or ordered-splits (are-reference-unit-ordered-splits-p steps))))
                                     (t (return-from are-build-capture-sequence nil))))
                                 (nreverse steps)))))
                   (setf steps
                         (cons (make-are-capture-sequence-step
                                :alternatives branches :ordered-unit-splits ordered-splits
                                :width (unless (eq width :variable) width)
                                :maximum-width
                                (loop for branch in branches
                                      for bound = (are-capture-steps-maximum-width branch)
                                      unless (typep bound 'fixnum) return nil
                                        maximize bound)
                                :minimum-width minimum-width
                                :optional-capture-start start
                                :optional-capture-end (length captures))
                               outer-steps)))))
             (emit-reference-alternation (body)
               (check-reference-alternation body)
               (flush)
               (let ((outer-steps steps))
                 (let ((branches
                         (loop for branch in (rest body)
                               collect
                               (progn
                                 (setf steps nil)
                                 (loop for (node . tail) on (rest branch) do (emit-node node tail))
                                 (flush)
                                 (nreverse steps)))))
                   (setf steps
                         (cons (make-are-capture-sequence-step :alternatives branches)
                               outer-steps)))))
             (link-optional-groups (steps continuation)
               ;; Link paths that leave the captures unchanged to the same suffix.
               (let ((linked continuation)
                     (minimum-width (if continuation
                                        (+ (are-capture-sequence-step-minimum-width (first continuation))
                                           (are-capture-sequence-step-suffix-minimum-width (first continuation)))
                                        0)))
                 (dolist (step (reverse steps) linked)
                   (let* ((next (first linked))
                          (width (and next (are-capture-step-maximum-width next)))
                          (suffix (and next (are-capture-sequence-step-suffix-maximum-width next)))
                          (bound (if next (and width suffix (+ width suffix)) 0)))
                     (setf (are-capture-sequence-step-suffix-maximum-width step)
                           (when (typep bound 'fixnum) bound)))
                   (setf (are-capture-sequence-step-suffix-minimum-width step)
                         (min +are-pattern-length-limit+ minimum-width))
                   (setf minimum-width (+ (are-capture-sequence-step-minimum-width step)
                                          (are-capture-sequence-step-suffix-minimum-width step)))
                   (when (eq (are-capture-sequence-step-optional step) :group)
                     (setf (are-capture-sequence-step-optional-steps step)
                           (link-optional-groups (are-capture-sequence-step-optional-steps step)
                                                 linked)))
                   (when (are-capture-sequence-step-alternatives step)
                     (setf (are-capture-sequence-step-alternatives step)
                           (loop for branch in (are-capture-sequence-step-alternatives step)
                                 collect (link-optional-groups branch linked))))
                   (push step linked))))
             (emit-reference-repeat (node body capturing)
               (flush)
               (let* ((outer-steps steps)
                      (start (length captures))
                      (minimum (third node))
                      (maximum (fourth node)))
                 (when capturing (push nil captures))
                 (setf steps nil)
                 (if (eq (first body) :alternate)
                     (emit-alternation body)
                     (progn
                       (loop for (piece . tail) on (rest body) do (emit-node piece tail t))
                       (flush)))
                 (let* ((width (are-capture-steps-width steps))
                        (minimum-width (loop for step in steps sum (are-capture-sequence-step-minimum-width step)))
                        (nullable (if width (zerop width)
                                      (and (zerop minimum-width) (are-backref-nullable-p body))))
                        (total (when (and width (eql minimum maximum)) (* minimum width)))
                        (unit-maximum (are-capture-steps-maximum-width steps))
                        (maximum-width (and maximum unit-maximum (* maximum unit-maximum)))
                        (unit-preference (are-nfa-preference body)))
                   (when (and (zerop minimum) (eql width 0)
                              (are-nfa-vacuous-preference-p body))
                     (multiple-value-bind (resolved known)
                         (are-nfa-empty-iteration-preference
                          (if capturing (list :capture body) body) width)
                       (unless known (return-from are-build-capture-sequence nil))
                       (setf unit-preference resolved)))
                   (unless (and (if width
                                    (typep width 'fixnum)
                                    (or (eq (first body) :alternate)
                                        (are-reference-unit-prefix-splits-p steps)))
                                (or (null total) (typep total 'fixnum)))
                     (return-from are-build-capture-sequence nil))
                   (when (and (or (null width) (zerop width))
                              (not (and (= minimum 1) (eql maximum 1))))
                     (setf repeat-stack-p t))
                   (when capturing
                     (setf (nth (- (length captures) start 1) captures)
                           (list :repeat +are-dot+ (or width (if nullable 0 1)) width nil))
                     (when (are-backref-constrained-p body) (push start constrained-captures)))
                   (setf steps
                         (cons (make-are-capture-sequence-step
                                :minimum-width (min +are-pattern-length-limit+ (* minimum minimum-width))
                                :maximum-width (when (typep maximum-width 'fixnum) maximum-width)
                                :unit-minimum-width (max 1 (min +are-pattern-length-limit+ minimum-width))
                                :unit-maximum-width (when (typep unit-maximum 'fixnum) unit-maximum)
                                :ordered-unit-splits
                                (and (null width) (are-reference-unit-ordered-splits-p steps))
                                :unit-tail
                                (when (and (null width) (null unit-maximum)
                                           (consp (rest steps)) (null (cddr steps)))
                                  (let* ((tail (first steps))
                                         (head (second steps))
                                         (head-width (are-capture-sequence-step-width head))
                                         (program (are-capture-sequence-step-program tail)))
                                    (when (and (are-capture-sequence-step-reference head)
                                               head-width (plusp head-width)
                                               (null (are-capture-sequence-step-optional tail))
                                               (are-nfa-p program))
                                      program)))
                                :repeat-steps (link-optional-groups (nreverse steps) nil)
                                :repeat-width (when (and width (plusp width)) width)
                                :empty-unit-p nullable
                                :repeat-capture (when capturing start)
                                :iteration-shorter (eq unit-preference :shorter)
                                :optional-capture-start start :optional-capture-end (length captures)
                                :width total
                                :minimum minimum :maximum maximum
                                :shorter (eq (are-nfa-preference node) :shorter))
                               outer-steps)))))
             (emit-node (node tail &optional in-unit)
               (cond
                 ((are-backref-regular-p node) (push node pending))
                 ((and (eq (first node) :repeat) (eql (fourth node) 0)
                       (consp (second node))
                       (not (eq (first (second node)) :backref))
                       (are-tree-has-backreference-p node))
                  ;; The syntax pass already validated dead references.
                  (flush)
                  (setf reference-p t)
                  (emit '(:sequence) nil nil (register-nested node 0 0)))
                 ((eq (first node) :capture)
                  (flush)
                  (let* ((index (length captures))
                         (body (second node))
                         (reference (are-single-reference-node body)))
                    (cond (reference
                           (emit-reference reference index)
                           (push body captures))
                          ((and (member (first body) '(:sequence :alternate))
                                (are-tree-has-backreference-p body))
                           (emit-reference-repeat (list :repeat node 1 1 nil) body t))
                          (t
                           (push body captures)
                           (emit body index nil (register-nested body 0 0))))))
                 ((and (eq (first node) :repeat)
                       (consp (second node))
                       (not (eql (fourth node) 0))
                       (let* ((child (second node))
                              (body (if (eq (first child) :capture) (second child) child)))
                         (and (member (first body) '(:sequence :alternate))
                              (or in-unit (eq (first child) :capture)
                                  (eq (first body) :alternate)
                                  (not (and (zerop (third node)) (eql (fourth node) 1)))
                                  (are-backref-nullable-p body)
                                  (not (are-nfa-fixed-width (cons :sequence tail))))
                              (not (and (eq (first child) :alternate)
                                        (eql (third node) 1) (eql (fourth node) 1)
                                        (null (fifth node))
                                        (null (are-nfa-first-capture body))))
                              (are-tree-has-backreference-p body))))
                  (let* ((child (second node))
                         (capturing (eq (first child) :capture)))
                    (emit-reference-repeat node (if capturing (second child) child) capturing)))
                 ((and (eq (first node) :repeat)
                       (consp (second node)) (eq (first (second node)) :capture))
                  (flush)
                  (let* ((index (length captures))
                         (body (second (second node)))
                         (reference (are-single-reference-node body)))
                    (if reference
                        (progn
                          (unless (eql (fourth node) 0) (return-from are-build-capture-sequence nil))
                          (emit-reference reference index t)
                          (push body captures))
                        (progn
                          (push body captures)
                          (let ((nested (register-nested body 0 0)))
                            (if (and (zerop (third node))
                                     (or (eql (fourth node) 0)
                                         (and (eql (fourth node) 1)
                                              (not (and (are-backref-nullable-p body)
                                                        (are-nfa-vacuous-preference-p body))))))
                                (emit body index node nested)
                                (emit-iteration node body index nested)))))))
                 ((and (eq (first node) :repeat) (eql (third node) 0) (eql (fourth node) 1)
                       (consp (second node)) (eq (first (second node)) :sequence)
                       (not (are-backref-nullable-p (second node)))
                       ;; With a fixed suffix, an endpoint fixes this group's width.
                       (are-nfa-fixed-width (cons :sequence tail)))
                  (emit-optional-group node))
                 ((and (eq (first node) :repeat) (eql (third node) 1) (eql (fourth node) 1)
                       (null (fifth node)) (consp (second node))
                       (eq (first (second node)) :alternate))
                  (emit-node (second node) tail in-unit))
                 ((and (not in-unit) (eq (first node) :alternate)
                       (not (are-nfa-first-capture node))
                       (are-tree-has-backreference-p node)
                       ;; A variable regular suffix cannot record a capture or
                       ;; consult the branch's split point through a reference.
                       (or (are-nfa-fixed-width (cons :sequence tail))
                           (every #'are-backref-regular-p tail)))
                  (emit-reference-alternation node))
                 ((and (member (first node) '(:sequence :alternate))
                       (are-tree-has-backreference-p node))
                  ;; Dissect the group's selected span before trying the
                  ;; enclosing sequence's suffix.
                  (emit-reference-repeat (list :repeat node 1 1 nil) node nil))
                 ((or (member (first node) '(:alternate :sequence))
                      (and (eq (first node) :repeat)
                           (not (are-tree-has-backreference-p node))))
                  (flush)
                  (emit node nil nil (register-nested node 0 0)))
                 ((are-single-reference-node node)
                  (flush)
                  (emit-reference node))
                 (t (return-from are-build-capture-sequence nil)))))
      (loop for (node . tail) on (rest tree) do (emit-node node tail))
      (when (or branch-offset reference-p (and capture-only captures))
        (flush)
        (values
         (make-are-capture-sequence
          :capture-count (length captures)
          :impossible (not (null (find :fail steps :key #'are-capture-sequence-step-optional)))
          :steps (link-optional-groups (nreverse steps) nil)
          :search search
          :frontier-size frontier-size :wide-variable-p wide-variable-p
          :repeat-stack-p repeat-stack-p
          :assertion-context (when lookarounds (are-build-nfa '(:sequence) fold nil lookarounds))
          :shorter (eq (are-nfa-preference tree) :shorter)
          :anchored (are-tree-requires-anchor-p tree :bos)
          :anchored-end (are-tree-requires-anchor-p tree :eos)
          :fold fold
          :terminal-literal (when (and reference-p (not branch-offset))
                              (are-build-backref-terminal-literal tree fold)))
         (length captures)
         reference-p)))))

(defun are-build-capture-alternation (tree fold lookarounds has-lookarounds capture-only)
  (let* ((needs-search
           (some (lambda (branch)
                   (and (are-backref-constrained-p branch)
                        (are-backref-nullable-p branch)))
                 (rest tree)))
         (search (when (and needs-search (are-tree-has-backreference-p tree))
                   (are-build-reference-search tree fold lookarounds)))
         (offset 0)
         (has-references nil))
    (when (and needs-search (not search))
      (return-from are-build-capture-alternation nil))
    (let ((branches
            (loop for branch in (rest tree)
                  for sequence = (if (eq (first branch) :sequence) branch (list :sequence branch))
                  collect
                  (multiple-value-bind (program count references)
                      (are-build-capture-sequence sequence fold nil has-lookarounds nil offset search)
                    (unless program (return-from are-build-capture-alternation nil))
                    (setf offset count
                          has-references (or has-references references))
                    program))))
      (setf branches (remove-if #'are-capture-sequence-impossible branches))
      (when (or has-references (and capture-only (plusp offset)))
        (make-are-capture-sequence
         :branches branches
         :capture-count offset
         :search search
         :impossible (null branches)
         :frontier-size (loop for branch in branches maximize (are-capture-sequence-frontier-size branch)
                                into maximum
                              finally (return (max maximum (are-lookaround-list-frontier-size lookarounds)
                                                   (if (are-wide-nfa-p search)
                                                       (are-wide-nfa-workspace-size search) 0))))
         :wide-variable-p (some #'are-capture-sequence-wide-variable-p branches)
         :repeat-stack-p (some #'are-capture-sequence-repeat-stack-p branches)
         :assertion-context (when lookarounds (are-build-nfa '(:sequence) fold nil lookarounds))
         :anchored (every #'are-capture-sequence-anchored branches)
         :fold fold)))))

(defun are-build-general-reference (tree fold lookarounds has-lookarounds capture-only allow-search)
  (or (are-build-capture-sequence tree fold lookarounds has-lookarounds capture-only)
      (when allow-search
        (let ((search (are-build-reference-search tree fold lookarounds)))
          (when search
            (are-build-capture-sequence tree fold lookarounds has-lookarounds
                                        capture-only nil search))))))

(defun are-compile-capture-sequence (pattern ignore-case &optional allow-search)
  "Compile a sequence of captures, regular regions, and references."
  (multiple-value-bind (tree fold lookarounds has-lookarounds)
      (are-parse-reference-pattern pattern ignore-case)
    (when tree
      (are-build-general-reference tree fold lookarounds has-lookarounds nil allow-search))))

(defun are-compile-reference-pattern (pattern ignore-case &optional capture-only)
  "Compile a reference pattern, preferring the fixed-layout matcher for sequences."
  (multiple-value-bind (tree fold lookarounds has-lookarounds normalized-regular)
      (are-parse-reference-pattern pattern ignore-case capture-only)
    (when tree
      (or (when (and (not has-lookarounds) (not fold))
            (let ((fast (are-compile-fast-ascii-backref tree fold)))
              (when fast (make-are-backref :fast-ascii fast))))
          (when normalized-regular
            (let ((program (are-build-nfa tree fold capture-only lookarounds t)))
              (when (and program (or (not capture-only)
                                     (are-wide-nfa-p program)
                                     (are-nfa-extractable-p program)))
                program)))
          (if (eq (first tree) :alternate)
              (are-build-capture-alternation tree fold lookarounds has-lookarounds capture-only)
              (or (are-build-backref tree fold lookarounds has-lookarounds)
                  (are-build-general-reference tree fold lookarounds has-lookarounds
                                               capture-only t)))))))

(defun are-capture-sequence-charge-range (budget start end)
  (declare (type (simple-array fixnum (1)) budget) (type fixnum start end)
           (optimize (speed 3)))
  (let ((work (- (aref budget 0) (- end start))))
    (when (minusp work) (throw 'are-backref-budget (values nil nil)))
    (setf (aref budget 0) work)))

(defun are-capture-sequence-split (left right text start end shorter poll origins next-origins
                                   budget minimum-middle)
  (are-capture-sequence-charge-range budget start end)
  (or (if (are-wide-nfa-p left)
          (let ((bits *are-backref-endpoints*)
                (base *are-backref-endpoint-base*))
            (when (<= (+ base (* 2 (1+ (- end start)))) (length bits))
              (are-wide-nfa-split left right text start end shorter poll
                                  *are-backref-frontier* bits minimum-middle base)))
          (are-nfa-split left right text start end shorter poll origins next-origins minimum-middle))
      (throw 'are-backref-budget (values nil nil))))

(defun are-capture-sequence-empty-iteration-p (program text position budget poll)
  (if (are-wide-nfa-p program)
      (are-wide-nfa-match-core program text poll *are-backref-frontier*
                               nil 0 nil nil position position t)
      (are-backref-region-matches-p program text position position budget poll)))

(defun are-capture-sequence-last-iteration (child suffixes shorter text start end
                                            poll origins next-origins budget)
  "Follow C's preferred nonempty iterations and return the final start."
  (loop
    (let ((split (are-capture-sequence-split child (first suffixes) text start end shorter
                                             poll origins next-origins budget (1+ start))))
      (when (= split end) (return start))
      (setf start split)
      ;; An unbounded repeat can reuse its only suffix program.
      (when (rest suffixes) (setf suffixes (rest suffixes))))))

(defun are-delimited-last-iteration-start (entry text begin finish budget poll)
  "Find the start of the final iteration in an already matched span."
  (declare (type are-nested-capture-last entry) (type simple-string text)
           (type fixnum begin finish) (optimize (speed 3)))
  (let ((delimiter (are-nested-capture-last-delimiter entry))
        (at-end (are-nested-capture-last-delimiter-at-end entry))
        (fold (are-nested-capture-last-fold entry)))
    (loop for index of-type fixnum downfrom (- finish (if at-end 2 1)) to begin
          for character = (char text index)
          do (are-backref-tick budget poll)
          when (eql delimiter (if fold (are-fold-c character) character))
            return (if at-end (1+ index) index)
          finally (return begin))))

(defun are-store-nested-captures (layout text start end starts ends
                                  poll split-starts split-ends budget)
  (declare (type simple-string text) (type fixnum start end)
           (type (simple-array fixnum (*)) starts ends split-starts split-ends)
           (optimize (speed 3)))
  (dolist (entry layout)
    (etypecase entry
      (are-nested-capture
       (let ((index (are-nested-capture-index entry)))
         (setf (aref starts index)
               (if (minusp start) -1 (+ start (are-nested-capture-prefix entry)))
               (aref ends index)
               (if (minusp start) -1 (- end (are-nested-capture-suffix entry))))))
      (are-nested-capture-absent
       (loop for index from (are-nested-capture-absent-start entry)
               below (are-nested-capture-absent-end entry)
             do (setf (aref starts index) -1 (aref ends index) -1)))
      (are-nested-capture-alternation
       (let* ((begin (if (minusp start) -1 (+ start (are-nested-capture-alternation-prefix entry))))
              (finish (if (minusp start) -1 (- end (are-nested-capture-alternation-suffix entry))))
              (matched nil))
         (dolist (branch (are-nested-capture-alternation-branches entry))
           (let ((selected (and (>= begin 0) (not matched)
                                (progn
                                  (are-capture-sequence-charge-range budget begin finish)
                                  (are-backref-region-matches-p (car branch) text begin finish budget poll)))))
             (setf matched (or matched selected))
             (are-store-nested-captures (cdr branch) text
                                        (if selected begin -1) (if selected finish -1)
                                        starts ends poll split-starts split-ends budget)))
         (when (and (>= begin 0) (not matched))
           (throw 'are-backref-budget (values nil nil)))))
      (are-nested-capture-last
       (let* ((begin (+ start (are-nested-capture-last-prefix entry)))
              (finish (- end (are-nested-capture-last-suffix entry)))
              (width (are-nested-capture-last-width entry))
              (last (when (and (>= start 0) (<= begin finish))
                      (cond ((and width (< begin finish)) (- finish width))
                            ((are-nested-capture-last-repeat-prefix entry)
                             (are-capture-sequence-split
                              (are-nested-capture-last-repeat-prefix entry)
                              (are-nested-capture-last-repeat-child entry)
                              text begin finish (are-nested-capture-last-shorter entry)
                              poll split-starts split-ends budget begin))
                            ((are-nested-capture-last-iteration-suffixes entry)
                             (let ((child (are-nested-capture-last-repeat-child entry))
                                   (shorter (are-nested-capture-last-shorter entry)))
                               (if (< begin finish)
                                   (are-capture-sequence-last-iteration
                                    child (are-nested-capture-last-iteration-suffixes entry)
                                    shorter text begin finish poll split-starts split-ends budget)
                                   (when (and (not shorter)
                                              (are-capture-sequence-empty-iteration-p
                                               child text begin budget poll))
                                     begin))))
                            ((and (are-nested-capture-last-delimiter entry) (< begin finish))
                             (are-delimited-last-iteration-start entry text begin finish budget poll))))))
         (are-store-nested-captures (are-nested-capture-last-layout entry) text
                                    (or last -1) (if last finish -1)
                                    starts ends poll split-starts split-ends budget)))
      (are-nested-capture-split
       (let* ((begin (if (minusp start) -1 (+ start (are-nested-capture-split-prefix entry))))
              (finish (if (minusp start) -1 (- end (are-nested-capture-split-suffix entry))))
              (middle (if (minusp start) -1
                          (are-capture-sequence-split
                           (are-nested-capture-split-left entry) (are-nested-capture-split-right entry)
                           text begin finish (are-nested-capture-split-shorter entry)
                           poll split-starts split-ends budget begin))))
         (are-store-nested-captures (are-nested-capture-split-left-captures entry)
                                    text begin middle starts ends poll split-starts split-ends budget)
         (are-store-nested-captures (are-nested-capture-split-right-captures entry)
                                    text middle finish starts ends poll split-starts split-ends budget))))))

(defvar *are-capture-repeat-stack* nil)
(defvar *are-capture-repeat-base* 0)
(defvar *are-capture-repeat-workspace* nil)

(defun are-grow-capture-repeat-stack (stack base top)
  ;; Preserve this invocation's frames. Nested calls borrow above them.
  ;; Growth beyond the retention limit remains temporary.
  (let* ((needed (+ top 4))
         (capacity (max 64 needed (* 2 (length stack))))
         (workspace *are-capture-repeat-workspace*)
         (limit (if workspace (are-backref-workspace-repeat-retain-limit workspace) 0))
         (larger
           (if (<= needed limit)
               (let ((cached (are-backref-workspace-repeat-stack workspace)))
                 (if (>= (length cached) needed)
                     cached
                     (setf (are-backref-workspace-repeat-stack workspace)
                           (make-array (min capacity limit) :element-type 'fixnum))))
               (make-array capacity :element-type 'fixnum))))
    (replace larger stack :start1 base :start2 base :end2 top)
    larger))

(declaim (ftype function are-capture-sequence-at))
(defun are-capture-variable-repeat-at (step text start end starts ends
                                       split-starts split-ends fold budget poll)
  "Dissect a selected repeat span, keeping captures only from its last unit."
  (declare (type are-capture-sequence-step step) (type simple-string text)
           (type fixnum start end)
           (type (simple-array fixnum (*)) starts ends split-starts split-ends)
           (type (simple-array fixnum (1)) budget) (type (or null function) poll)
           (optimize (speed 3)))
  (let* ((unit (are-capture-sequence-step-repeat-steps step))
         (group (are-capture-sequence-step-repeat-capture step))
         (minimum (are-capture-sequence-step-minimum step))
         (unit-width (are-capture-sequence-step-unit-minimum-width step))
         (unit-maximum (are-capture-sequence-step-unit-maximum-width step))
         (repeat-maximum (are-capture-sequence-step-maximum-width step))
         (fixed-width (are-capture-sequence-step-repeat-width step))
         (maximum (are-capture-sequence-step-maximum step))
         (shorter (are-capture-sequence-step-iteration-shorter step))
         (ordered-splits (are-capture-sequence-step-ordered-unit-splits step)))
    (labels ((clear-unit ()
               (loop for index of-type fixnum from (are-capture-sequence-step-optional-capture-start step)
                       below (are-capture-sequence-step-optional-capture-end step)
                     do (setf (aref starts index) -1 (aref ends index) -1))))
      (when (and (= minimum 1) (eql maximum 1))
        (return-from are-capture-variable-repeat-at
          (when (or (null fixed-width) (= (- end start) fixed-width))
            (clear-unit)
            (when (are-capture-sequence-at unit text start starts ends split-starts split-ends
                                           shorter fold t budget poll end ordered-splits)
              (when group (setf (aref starts group) start (aref ends group) end))
              t))))
      (when (and (= start end) (not (are-capture-sequence-step-empty-unit-p step)))
        (clear-unit)
        (return-from are-capture-variable-repeat-at (zerop minimum)))
      (when fixed-width
        (return-from are-capture-variable-repeat-at
          (multiple-value-bind (count remainder) (truncate (- end start) fixed-width)
            (when (and (zerop remainder) (>= count minimum)
                       (or (null maximum) (<= count maximum)))
              (loop for position of-type fixnum from start below end by fixed-width
                    for boundary = (+ position fixed-width)
                    do (clear-unit)
                    always
                    (and (are-capture-sequence-at unit text position starts ends
                                                  split-starts split-ends nil fold t
                                                  budget poll boundary)
                         (progn
                           (when group (setf (aref starts group) position (aref ends group) boundary))
                           t)))))))
      (let* ((nullable (are-capture-sequence-step-empty-unit-p step))
             (required (max 1 minimum))
             (span (- end start))
             (limit (if nullable (max required (min span (or maximum span))) maximum))
             (stride (if shorter 1 -1))
             (unit-tail (are-capture-sequence-step-unit-tail step))
             (head-width (when unit-tail (are-capture-sequence-step-width (first unit))))
             (base (the fixnum *are-capture-repeat-base*))
             (top base)
             (stack (the (simple-array fixnum (*)) *are-capture-repeat-stack*))
             (position start)
             (count 0)
             (boundary 0)
             (last-boundary 0))
        (declare (type fixnum top position count boundary last-boundary))
        (labels ((advance ()
                   (let* ((space (- end position))
                          (next (1+ count))
                          (need (max 1 (- minimum count))))
                     (when (or (eql count limit)
                               (and (not nullable) (> (* need unit-width) space)))
                       (return-from advance nil))
                     (let* ((first (if nullable
                                       (if (or (zerop space)
                                               (and (< next required) (>= (- required next) space)))
                                           position (1+ position))
                                       (+ position unit-width)))
                            (available (if nullable space (- space (* (1- need) unit-width))))
                            (last (+ position (if unit-maximum
                                                  (min available unit-maximum) available))))
                       (when (and unit-maximum limit repeat-maximum)
                         (setf first (max first (- end (the fixnum (* (- limit next) unit-maximum))))))
                       ;; The first reference has an exact positive width.
                       ;; Its regular tail bounds the endpoints worth trying.
                       ;; Full unit matching verifies each candidate.
                       (when (and unit-tail (>= (- last first) 8))
                         (let ((tail-start (+ position head-width))
                               (accepted nil))
                           (when (<= tail-start last)
                             (flet ((record (candidate) (setf accepted candidate)))
                               (declare (dynamic-extent #'record))
                               (are-backref-scan-narrow unit-tail text tail-start budget poll #'record last)))
                           (unless accepted (return-from advance nil))
                           (setf last accepted)))
                       (setf boundary (if shorter first last)
                             last-boundary (if shorter last first))
                       (<= first last))))
                 (more-p ()
                   (if shorter (< boundary last-boundary) (> boundary last-boundary)))
                 ;; A frame saves the unit start, completed count, next
                 ;; boundary and final boundary.  LIFO resumption tries
                 ;; boundaries in the unit's shorter/longer preference order.
                 (save-frame ()
                   (when (> (+ top 4) (length stack))
                     (setf stack (are-grow-capture-repeat-stack stack base top)))
                   (setf (aref stack top) position
                         (aref stack (+ top 1)) count
                         (aref stack (+ top 2)) (+ boundary stride)
                         (aref stack (+ top 3)) last-boundary)
                   (incf top 4))
                 (resume ()
                   (when (> top base)
                     (decf top 4)
                     (setf position (aref stack top)
                           count (aref stack (+ top 1))
                           boundary (aref stack (+ top 2))
                           last-boundary (aref stack (+ top 3)))
                     t)))
          (unless (and nullable (= start end) (zerop minimum) shorter)
            (when (advance)
              (loop
                (are-backref-tick budget poll)
                (cond
                  ((and (if nullable
                            (if (= boundary end) (>= (1+ count) required)
                                (< (1+ count) limit))
                            (or (= boundary end)
                                (and (not (eql (1+ count) maximum))
                                     (>= (- end boundary) unit-width))))
                        (progn
                          (clear-unit)
                          ;; Nested units borrow space above this call's frames.
                          (let ((*are-capture-repeat-stack* stack)
                                (*are-capture-repeat-base* top))
                            (are-capture-sequence-at unit text position starts ends split-starts split-ends
                                                     shorter fold t budget poll boundary ordered-splits))))
                   (when (= boundary end)
                     (when group (setf (aref starts group) position (aref ends group) end))
                     (return-from are-capture-variable-repeat-at t))
                   (when (more-p) (save-frame))
                   (setf position boundary)
                   (incf count)
                   (unless (or (advance) (resume)) (return)))
                  ((more-p) (incf boundary stride))
                  ((not (resume)) (return))))))
          (when (and nullable (= start end) (zerop minimum))
            (clear-unit)
            t))))))

(defun are-capture-sequence-at (steps text position starts ends split-starts split-ends
                                shorter fold existence budget poll &optional required-end ordered-splits)
  "Return the best final endpoint and first-capture offsets for this suffix."
  (declare (type simple-string text) (type fixnum position)
           (type (or null fixnum) required-end)
           (type (simple-array fixnum (*)) starts ends split-starts split-ends)
           (type (simple-array fixnum (1)) budget) (type (or null function) poll)
           (optimize (speed 3)))
  (are-backref-tick budget poll)
  (when (and required-end (> position required-end))
    (return-from are-capture-sequence-at nil))
  (unless steps
    (return-from are-capture-sequence-at
      (when (or (null required-end) (= position required-end))
        (values position (aref starts 0) (aref ends 0)))))
  (let* ((step (first steps))
         (remaining (rest steps))
         (reference (are-capture-sequence-step-reference step))
         (capture (are-capture-sequence-step-capture step))
         (nested (are-capture-sequence-step-nested-captures step))
         (local-shorter (are-capture-sequence-step-shorter step))
         (best nil)
         (best-start 0)
         (best-end 0))
    (declare (type (or null fixnum) best) (type fixnum best-start best-end))
    (flet ((try (end &optional (participates t) preserve-tie)
             (declare (type fixnum end))
             (when (and required-end (> end required-end)) (return-from try nil))
             (when (or capture nested)
               (let* ((width (are-capture-sequence-step-last-width step))
                      (prefix (are-capture-sequence-step-repeat-prefix step))
                      (start
                        (cond ((not participates) -1)
                              ((= end position) position)
                              (width (- end width))
                              ((are-capture-sequence-step-iteration-suffixes step)
                               (are-capture-sequence-last-iteration
                                (are-capture-sequence-step-repeat-child step)
                                (are-capture-sequence-step-iteration-suffixes step)
                                (are-capture-sequence-step-iteration-shorter step)
                                text position end poll split-starts split-ends budget))
                              (prefix
                               (are-capture-sequence-split
                                prefix (are-capture-sequence-step-repeat-child step)
                                text position end local-shorter poll split-starts split-ends
                                budget position))
                              (t position))))
                 (when capture
                   (setf (aref starts capture) start
                         (aref ends capture) (if participates end -1)))
                 (when nested
                   (are-store-nested-captures nested text start end starts ends
                                              poll split-starts split-ends budget))))
             (multiple-value-bind (final start finish)
                 (are-capture-sequence-at remaining text end starts ends split-starts split-ends
                                          shorter fold existence budget poll required-end ordered-splits)
               (declare (type (or null fixnum) final start finish))
               (when final
                 (when existence
                   (return-from are-capture-sequence-at (values final start finish)))
                 (when (or (are-backref-better-end-p final best shorter)
                           (and (= final best) (not local-shorter) (not preserve-tie)))
                   (setf best final best-start (the fixnum start) best-end (the fixnum finish)))))))
      (declare (dynamic-extent #'try))
      (cond
        ((and (are-capture-sequence-step-repeat-steps step)
              (or (null (are-capture-sequence-step-repeat-width step))
                  (and required-end ordered-splits (not local-shorter)
                       (null (are-capture-sequence-step-width step)))))
         (let* ((limit (or required-end (length text)))
                (suffix-width (are-capture-sequence-step-suffix-minimum-width step))
                (suffix-maximum (are-capture-sequence-step-suffix-maximum-width step))
                (minimum-end (+ position (are-capture-sequence-step-minimum-width step)))
                (first (if (and required-end suffix-maximum)
                           (max minimum-end (- required-end suffix-maximum))
                           minimum-end))
                (maximum-width (are-capture-sequence-step-maximum-width step))
                (available (- limit suffix-width position))
                (last (+ position (if maximum-width (min available maximum-width) available)))
                (optimal (or required-end (if shorter (+ first suffix-width) limit))))
           ;; Skip endpoints that cannot fit the repeat and its suffix.
           ;; Visit the remaining endpoints in the left child's preference order.
           (loop for offset of-type fixnum from 0 to (- last first)
                 for end of-type fixnum = (if local-shorter (+ first offset) (- last offset))
                 do (are-backref-tick budget poll)
                 when (are-capture-variable-repeat-at step text position end starts ends
                                                      split-starts split-ends fold budget poll)
                   do (try end t t)
                      (when (eql best optimal) (return)))))
        ((are-capture-sequence-step-repeat-steps step)
         (let* ((unit (are-capture-sequence-step-repeat-steps step))
                (width (are-capture-sequence-step-repeat-width step))
                (group (are-capture-sequence-step-repeat-capture step))
                (minimum (are-capture-sequence-step-minimum step))
                (maximum (are-capture-sequence-step-maximum step))
                (suffix-minimum (are-capture-sequence-step-suffix-minimum-width step))
                (suffix-maximum (are-capture-sequence-step-suffix-maximum-width step))
                (limit (- (or required-end (length text)) suffix-minimum)))
           (declare (type (integer 1 #.most-positive-fixnum) width))
           ;; With a required end and an exact suffix width, the remaining
           ;; span fixes the copy count for this positive-width unit. Reject
           ;; non-integral or out-of-range counts before matching any copies.
           (when (and required-end (eql suffix-minimum suffix-maximum))
             (multiple-value-bind (copies remainder) (truncate (the fixnum (- limit position)) width)
               (unless (and (zerop remainder)
                            (>= copies minimum)
                            (or (null maximum) (<= copies maximum)))
                 (return-from are-capture-sequence-at nil))))
           (flet ((clear-unit-captures ()
                    (loop for index from (are-capture-sequence-step-optional-capture-start step)
                            below (are-capture-sequence-step-optional-capture-end step)
                          do (setf (aref starts index) -1 (aref ends index) -1))))
             (clear-unit-captures)
             ;; Verify each copy in order, even when its endpoint is too early
             ;; for the suffix. Clear the unit's captures before each copy so
             ;; only the last copy's captures survive, as in C.
             (loop for count of-type fixnum from 0
                   for start of-type fixnum from position by width
                   do (when (and (>= count minimum)
                                 (or (null required-end) (null suffix-maximum)
                                     (>= start (- required-end suffix-maximum))))
                        (try start))
                      (when (or (eql count maximum) (> width (- limit start)))
                        (return))
                      (clear-unit-captures)
                      (let ((end (+ start width)))
                        (unless (eql end (are-capture-sequence-at unit text start starts ends
                                                                  split-starts split-ends nil fold t budget poll end))
                          (return))
                        (when group (setf (aref starts group) start (aref ends group) end)))))))
        ((are-capture-sequence-step-alternatives step)
         (dolist (branch (are-capture-sequence-step-alternatives step))
           (are-backref-tick budget poll)
           (loop for index from (are-capture-sequence-step-optional-capture-start step)
                   below (are-capture-sequence-step-optional-capture-end step)
                 do (setf (aref starts index) -1 (aref ends index) -1))
           (multiple-value-bind (final first last)
               (are-capture-sequence-at branch text position starts ends split-starts split-ends
                                        shorter fold existence budget poll required-end
                                        (or ordered-splits
                                            (are-capture-sequence-step-ordered-unit-splits step)))
             (when final
               (when existence (return-from are-capture-sequence-at (values final first last)))
               (when (are-backref-better-end-p final best shorter)
                 (setf best final best-start (the fixnum first) best-end (the fixnum last)))))))
        ((eq (are-capture-sequence-step-optional step) :group)
         (flet ((match-branch (branch)
                  (are-backref-tick budget poll)
                  (loop for index from (are-capture-sequence-step-optional-capture-start step)
                          below (are-capture-sequence-step-optional-capture-end step)
                        do (setf (aref starts index) -1 (aref ends index) -1))
                  (are-capture-sequence-at branch text position starts ends split-starts split-ends
                                           shorter fold existence budget poll required-end ordered-splits)))
           (multiple-value-bind (present first last)
               (match-branch (are-capture-sequence-step-optional-steps step))
             (when (and present existence)
               (return-from are-capture-sequence-at (values present first last)))
             (multiple-value-bind (absent absent-first absent-last) (match-branch remaining)
               (return-from are-capture-sequence-at
                 (if (and present
                          (or (are-backref-better-end-p present absent shorter)
                              (and (eql present absent) (not local-shorter))))
                     (values present first last)
                     (values absent absent-first absent-last)))))))
        (reference
         (let* ((source (aref starts reference))
                (width (- (aref ends reference) source))
                (minimum (are-capture-sequence-step-minimum step))
                (maximum (are-capture-sequence-step-maximum step)))
           (declare (type fixnum width))
           (cond ((eql maximum 0) (try position))
                 ((minusp source) nil)
                 ((zerop width) (try position))
                 ((and (= minimum 1) (eql maximum 1))
                  ;; At a required end, the final reference fills the rest.
                  (let ((limit (or required-end (length text))))
                    (when (and (<= width (- limit position))
                               (or remaining (null required-end)
                                   (= width (- required-end position)))
                               (are-backref-identical-p text source position width fold budget poll))
                      (try (the fixnum (+ position width))))))
                 ((and required-end (null remaining))
                  ;; At the end of a chosen unit, its extent fixes the copy count.
                  (multiple-value-bind (copies remainder) (truncate (- required-end position) width)
                    (when (and (zerop remainder) (>= copies minimum)
                               (or (null maximum) (<= copies maximum))
                               (loop for target of-type fixnum from position below required-end by width
                                     always (are-backref-identical-p text source target width fold budget poll)))
                      (try required-end))))
                 ((and required-end ordered-splits (not local-shorter)
                       (not (eql minimum maximum)))
                  ;; Verify each copy once, then try feasible greedy splits
                  ;; from the longest run down to the required count.
                  (multiple-value-bind (copies end)
                      (loop for copies of-type fixnum from 0
                            for end of-type fixnum = position then (+ end width)
                            when (or (eql copies maximum)
                                     (> width (- required-end end))
                                     (not (are-backref-identical-p text source end width fold budget poll)))
                              return (values copies end))
                    (loop for count downfrom copies to minimum
                          for target of-type fixnum downfrom end by width
                          do (try target))))
                 (t
                  (loop for copies of-type fixnum from 0
                        for target of-type fixnum = position then (+ target width)
                        do (when (>= copies minimum) (try target))
                        until (or (eql copies maximum)
                                  (> width (- (or required-end (length text)) target))
                                  (not (are-backref-identical-p text source target width fold budget poll))))))))
        ((eq (are-capture-sequence-step-optional step) :fail) nil)
        ((eq (are-capture-sequence-step-optional step) :never)
         (try position nil))
        ((eq (are-capture-sequence-step-optional step) :empty)
         (try position))
        ((eq (are-capture-sequence-step-optional step) :iteration)
         (let ((program (are-capture-sequence-step-program step))
               (width (are-capture-sequence-step-width step)))
           (flet ((try-iteration (end)
                    (declare (type fixnum end))
                    (try end (or (> end position)
                                 (and (are-capture-sequence-step-iteration-suffixes step)
                                      (not (are-capture-sequence-step-iteration-shorter step))
                                      (are-capture-sequence-empty-iteration-p
                                       (are-capture-sequence-step-repeat-child step)
                                       text position budget poll))))))
             (declare (dynamic-extent #'try-iteration))
             (if (and required-end ordered-splits (not local-shorter) (null width))
                 (loop for end of-type fixnum downfrom required-end to position
                       do (are-capture-sequence-charge-range budget position end)
                          (when (are-backref-region-matches-p program text position end budget poll)
                            (try-iteration end)))
                 (are-backref-scan-context program width text position budget poll #'try-iteration
                                           (or required-end (length text)))))))
        (t
         ;; Reserve the suffix minimum when proposing endpoints.  Matching
         ;; still sees the full text, so assertions retain their context.
         (let* ((program (are-capture-sequence-step-program step))
                (optional (are-capture-sequence-step-optional step))
                (limit (- (or required-end (length text))
                          (are-capture-sequence-step-suffix-minimum-width step)))
                (prefer-empty (are-capture-sequence-step-prefer-empty-capture step))
                (skip (and optional
                           (not (and prefer-empty
                                     (are-backref-region-matches-p program text position position
                                                                   budget poll)))))
                (skip-last (and skip ordered-splits required-end (not local-shorter))))
           (when (and skip (not skip-last))
             (try position nil))
           (cond
             ((and required-end (null remaining) (null optional))
              (when (or (null (are-capture-sequence-step-width step))
                        (= (- required-end position) (are-capture-sequence-step-width step)))
                (are-capture-sequence-charge-range budget position required-end)
                (when (are-backref-region-matches-p program text position required-end budget poll)
                  (try required-end))))
             ((and ordered-splits required-end (not local-shorter)
                   (null (are-capture-sequence-step-width step)))
              ;; C dissects a concatenation using the left child's preference.
              ;; At an exact endpoint we stop at the first viable split, so
              ;; the capture registers still hold the chosen dissection.
              (loop for end of-type fixnum downfrom limit
                      to (if (and optional (not prefer-empty)) (1+ position) position)
                    do (are-capture-sequence-charge-range budget position end)
                       (when (are-backref-region-matches-p program text position end budget poll)
                         (try end))))
             (t
              (when (>= limit position)
                (are-backref-scan-context
                 program (are-capture-sequence-step-width step) text position budget poll
                 (lambda (end)
                   (declare (type fixnum end))
                   (when (or (not optional) prefer-empty (> end position))
                     (try end)))
                 limit))))
           (when skip-last (try position nil))))))
    (values best best-start best-end)))

(defun are-capture-alternation-at (program text origin starts ends split-starts split-ends
                                   existence budget poll)
  (declare (type simple-string text) (type fixnum origin)
           (type (simple-array fixnum (*)) starts ends split-starts split-ends)
           (type (simple-array fixnum (1)) budget) (type (or null function) poll)
           (optimize (speed 3)))
  ;; Top-level alternation prefers the longest endpoint and the first branch on ties.
  (let ((text-end (length text))
        (best-end nil)
        (best-first -1)
        (best-last -1))
    (dolist (branch (are-capture-sequence-branches program))
      (unless (and (plusp origin) (are-capture-sequence-anchored branch))
        (setf (aref starts 0) -1 (aref ends 0) -1)
        (multiple-value-bind (end first last)
            (are-capture-sequence-at (are-capture-sequence-steps branch)
                                     text origin starts ends split-starts split-ends
                                     nil (are-capture-sequence-fold program) existence budget poll
                                     (when (are-capture-sequence-anchored-end branch) text-end))
          (when end
            (when (or existence (eql end text-end))
              (return-from are-capture-alternation-at (values end first last)))
            (when (or (null best-end) (> end best-end))
              (setf best-end end best-first first best-last last))))))
    (values best-end best-first best-last)))

(defun are-reference-search-end (search text origin budget poll)
  (declare (type simple-string text) (type fixnum origin)
           (type (simple-array fixnum (1)) budget))
  (if (are-wide-nfa-p search)
      (let ((limit (+ origin (min (- (length text) origin) (1- (aref budget 0))))))
        ;; This scan needs only its first endpoint, so it can leave the
        ;; frontier available for dissection without reserving endpoint bits.
        (when (< limit origin) (throw 'are-backref-budget (values nil nil)))
        (multiple-value-bind (found scanned)
            (are-wide-nfa-match-core search text poll *are-backref-frontier*
                                     nil 0 nil nil origin limit t nil t)
          (decf (aref budget 0) scanned)
          (cond (found (+ origin scanned -1))
                ((and (< limit (length text)) (zerop (aref budget 0)))
                 (throw 'are-backref-budget (values nil nil))))))
      (block candidate
        (are-backref-scan-narrow search text origin budget poll
                                 (lambda (end) (return-from candidate end)))
        nil)))

(defun are-capture-sequence-exec-core (program text span poll starts ends split-starts split-ends budget)
  (declare (type are-capture-sequence program) (type simple-string text)
           (type (or null (simple-array span-word (*))) span)
           (type (or null function) poll)
           (type (simple-array fixnum (1)) budget) (optimize (speed 3)))
  (setf (aref budget 0) +are-backref-work-limit+)
  (let* ((size (length text))
         (search (are-capture-sequence-search program))
         (close -1)
         (anchored (are-capture-sequence-anchored program))
         (step (first (are-capture-sequence-steps program)))
         (leading (when (and step (not search) (not anchored) (>= size 64)
                             (not (are-capture-sequence-step-optional step)))
                    (let ((first-region (are-capture-sequence-step-program step)))
                      (when first-region
                        (are-backref-region-leading-literal first-region)))))
         (uppercase (are-leading-uppercase leading (are-capture-sequence-fold program))))
    (declare (type fixnum close))
    (catch 'are-backref-budget
      (loop for origin of-type fixnum from 0 to (if anchored 0 size)
            do (when (and search (> origin close))
                 ;; After a rejected batch, C restarts only before end of text.
                 (when (and (plusp origin) (= origin size))
                   (return (values nil t)))
                 (setf close
                       (the fixnum (or (are-reference-search-end search text origin budget poll)
                                       (return (values nil t))))))
               (when leading
                 (when (= origin size) (return (values nil t)))
                 (when (are-leading-literal-miss-p (char text origin) leading uppercase)
                   (setf origin (or (are-seek-literal leading text (1+ origin) size poll uppercase)
                                    (return (values nil t))))))
               (multiple-value-bind (end first last)
                   (if (are-capture-sequence-branches program)
                       (are-capture-alternation-at program text origin starts ends
                                                   split-starts split-ends (null span) budget poll)
                       (are-capture-sequence-at (are-capture-sequence-steps program)
                                                text origin starts ends split-starts split-ends
                                                (are-capture-sequence-shorter program)
                                                (are-capture-sequence-fold program) (null span) budget poll
                                                (when (are-capture-sequence-anchored-end program) size)))
                 (when end
                   (when span
                     (when (minusp (the fixnum first)) (return (values nil t)))
                     (setf (aref span 0) (the fixnum first) (aref span 1) (the fixnum last)))
                   (return (values t t))))
            finally (return (values nil t))))))

(defun are-capture-sequence-exec (program text span poll &optional lookaround-workspace workspace)
  "Execute with caller-owned scratch or temporary stack storage."
  (when poll (funcall poll))
  (when (are-capture-sequence-impossible program)
    (return-from are-capture-sequence-exec (values nil t)))
  (unless (are-backref-terminal-possible-p
           (are-capture-sequence-terminal-literal program) text poll)
    (return-from are-capture-sequence-exec (values nil t)))
  (call-with-are-backref-scratch
   (are-capture-sequence-frontier-size program) (are-capture-sequence-wide-variable-p program) text workspace
   (lambda ()
     (let ((local-stack (make-array 64 :element-type 'fixnum)))
       (declare (dynamic-extent local-stack))
       (let ((*are-capture-repeat-stack* (if workspace
                                             (are-backref-workspace-repeat-stack workspace)
                                             local-stack))
             (*are-capture-repeat-base* 0)
             (*are-capture-repeat-workspace* workspace))
         (flet ((execute ()
                  (let ((needed (max 1 (are-capture-sequence-capture-count program))))
                    (if (and workspace
                             (>= (length (are-backref-workspace-starts workspace)) needed)
                             (>= (length (are-backref-workspace-ends workspace)) needed))
                        (are-capture-sequence-exec-core
                         program text span poll
                         (are-backref-workspace-starts workspace) (are-backref-workspace-ends workspace)
                         (are-backref-workspace-split-starts workspace) (are-backref-workspace-split-ends workspace)
                         (are-backref-workspace-budget workspace))
                        (let ((starts (make-array needed :element-type 'fixnum))
                              (ends (make-array needed :element-type 'fixnum))
                              (split-starts (make-array +are-nfa-states+ :element-type 'fixnum))
                              (split-ends (make-array +are-nfa-states+ :element-type 'fixnum))
                              (budget (make-array 1 :element-type 'fixnum)))
                          (declare (dynamic-extent starts ends split-starts split-ends budget))
                          (are-capture-sequence-exec-core
                           program text span poll starts ends split-starts split-ends budget))))))
           (declare (dynamic-extent #'execute))
           (let ((context (are-capture-sequence-assertion-context program)))
             (call-with-are-lookarounds (and context (are-program-lookarounds context))
                                        text poll lookaround-workspace #'execute
                                        *are-backref-frontier*))))))))
