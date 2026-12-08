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

(defun scan-tree-minimum-width (node)
  "Return a sound lower bound on the character length of any match of NODE."
  (cond
    ((typep node '(unsigned-byte 32)) 1)
    ((atom node) 0)
    (t
     (case (first node)
       (:class 1)
       (:capture (scan-tree-minimum-width (second node)))
       (:sequence
        (loop for child in (rest node) sum (scan-tree-minimum-width child)))
       (:alternate
        (if (rest node)
            (loop for child in (rest node) minimize (scan-tree-minimum-width child))
            0))
       (:repeat
        (destructuring-bind (body minimum maximum preference) (rest node)
          (declare (ignore maximum preference))
          (if (and minimum (plusp minimum))
              (* minimum (scan-tree-minimum-width body))
              0)))
       (otherwise 0)))))

(defun scan-node-folded-char (node)
  "If NODE matches a single literal character or an ASCII case-folded letter pair,
return (VALUES CHAR FOLD-P)."
  (cond
    ((typep node '(integer 0 (#.char-code-limit)))
     (values (code-char node) nil))
    ((and (consp node) (eq (first node) :class) (null (second node)))
     (let ((ranges (third node)))
       (when (and (simple-vector-p ranges) (= (length ranges) 2))
         (let* ((r0 (svref ranges 0))
                (r1 (svref ranges 1))
                (a (car r0))
                (b (car r1)))
           (when (and (= a (cdr r0)) (= b (cdr r1)))
             (let ((lo (min a b))
                   (hi (max a b)))
               (when (and (<= 65 lo 90) (= hi (+ lo 32)))
                 (values (code-char hi) t))))))))
    (t (values nil nil))))

(defun scan-tree-required-folded-literal (node)
  "Return (VALUES LITERAL FOLD-P) for the longest mandatory literal (possibly with
ASCII letter-pair classes like [Nn][Oo][Qq][Aa]) that every match of NODE must contain."
  (labels ((pick (a af b bf)
             (cond ((null a) (values b bf))
                   ((null b) (values a af))
                   ((> (length b) (length a)) (values b bf))
                   ((and (= (length b) (length a)) af (not bf)) (values b bf))
                   (t (values a af))))
           (walk (n)
             (multiple-value-bind (ch ch-fold) (scan-node-folded-char n)
               (when ch
                 (return-from walk (values (coerce (string ch) 'simple-string) ch-fold t))))
             (when (atom n) (return-from walk (values nil nil nil)))
             (case (first n)
               (:capture (walk (second n)))
               (:repeat
                (destructuring-bind (body minimum maximum preference) (rest n)
                  (declare (ignore maximum preference))
                  (if (and minimum (plusp minimum))
                      (multiple-value-bind (lit lf exact) (walk body)
                        (declare (ignore exact))
                        (values lit lf nil))
                      (values nil nil nil))))
               (:sequence
                (let ((best nil) (best-f nil)
                                 (run-chars nil) (run-f nil)
                                 (all-exact t))
                  (flet ((flush ()
                           (when run-chars
                             (let ((s (coerce (nreverse run-chars) 'simple-string)))
                               (multiple-value-setq (best best-f) (pick best best-f s run-f)))
                             (setf run-chars nil run-f nil))))
                    (dolist (child (rest n))
                      (multiple-value-bind (ch ch-fold) (scan-node-folded-char child)
                        (if ch
                            (progn
                              (push (if ch-fold (are-fold-c ch) ch) run-chars)
                              (when ch-fold (setf run-f t)))
                            (progn
                              (flush)
                              (setf all-exact nil)
                              (multiple-value-bind (lit lf exact) (walk child)
                                (declare (ignore exact))
                                (multiple-value-setq (best best-f) (pick best best-f lit lf)))))))
                    (flush)
                    (values best best-f all-exact))))
               (:alternate
                (let ((branches (rest n)))
                  (when branches
                    (multiple-value-bind (lit0 lf0) (walk (first branches))
                      (when (and lit0 (every (lambda (b)
                                               (multiple-value-bind (lb lbf) (walk b)
                                                 (and lb (string= lit0 lb) (eq lf0 lbf))))
                                             (rest branches)))
                        (values lit0 lf0 nil))))))
               (otherwise (values nil nil nil)))))
    (multiple-value-bind (lit lf) (walk node)
      (when (and lit (>= (length lit) 2))
        (values (if lf (map 'simple-string #'are-fold-c lit) lit) lf)))))

(defun scan-tree-required-char-pair (node fold)
  "Return (VALUES CHAR0 DELTA CHAR1) where every match of NODE must contain CHAR0
(and CHAR1 at +DELTA when DELTA is non-NIL). Only returns non-folded exact chars."
  (when fold (return-from scan-tree-required-char-pair (values nil nil nil)))
  (labels ((seq-exact-chars (n)
             (cond
               ((typep n '(integer 0 (#.char-code-limit))) (list (code-char n)))
               ((and (consp n) (eq (first n) :sequence))
                (let ((out nil))
                  (dolist (c (rest n) (nreverse out))
                    (let ((sub (seq-exact-chars c)))
                      (unless sub (return nil))
                      (dolist (ch sub) (push ch out))))))
               ((and (consp n) (eq (first n) :capture)) (seq-exact-chars (second n)))
               (t nil)))
           (pick (a0 ad a1 b0 bd b1)
             (cond ((null a0) (values b0 bd b1))
                   ((null b0) (values a0 ad a1))
                   ((and bd (not ad)) (values b0 bd b1))
                   ((and ad (not bd)) (values a0 ad a1))
                   ((< (are-char-freq-rank b0 nil) (are-char-freq-rank a0 nil))
                    (values b0 bd b1))
                   (t (values a0 ad a1))))
           (walk (n)
             (when (typep n '(integer 0 (#.char-code-limit)))
               (return-from walk (values (code-char n) nil nil)))
             (when (atom n) (return-from walk (values nil nil nil)))
             (case (first n)
               (:capture (walk (second n)))
               (:repeat
                (destructuring-bind (body minimum maximum preference) (rest n)
                  (declare (ignore maximum preference))
                  (if (and minimum (plusp minimum))
                      (walk body)
                      (values nil nil nil))))
               (:sequence
                (let ((r0 nil) (rd nil) (r1 nil))
                  (dolist (child (rest n) (values r0 rd r1))
                    (multiple-value-bind (c0 cd c1) (walk child)
                      (multiple-value-setq (r0 rd r1) (pick r0 rd r1 c0 cd c1))))))
               (:alternate
                (let ((branches (rest n)))
                  (when branches
                    ;; First check if every branch is a fixed literal sharing common positions.
                    (let ((lits (mapcar #'seq-exact-chars branches)))
                      (when (every #'consp lits)
                        (let* ((min-len (reduce #'min lits :key #'length))
                               (common nil))
                          (dotimes (i min-len)
                            (let ((ch (nth i (first lits))))
                              (when (every (lambda (l) (char= ch (nth i l))) (rest lits))
                                (push (cons i ch) common))))
                          (when common
                            (setf common (nreverse common))
                            (let ((p0 (first common))
                                  (p1 (second common)))
                              (return-from walk
                                (if p1
                                    (values (cdr p0) (- (car p1) (car p0)) (cdr p1))
                                    (values (cdr p0) nil nil))))))))
                    ;; Otherwise intersect required char-pairs across all branches.
                    (multiple-value-bind (c0 cd c1) (walk (first branches))
                      (when c0
                        (when (every (lambda (b)
                                       (multiple-value-bind (b0 bd b1) (walk b)
                                         (and (eql c0 b0) (eql cd bd) (eql c1 b1))))
                                     (rest branches))
                          (values c0 cd c1)))))))
               (otherwise (values nil nil nil)))))
    (walk node)))

(defun scan-prefilter-find-folded-literal (text start end lit fold-p)
  "Return T if LIT occurs in TEXT[START, END), with ASCII case folding when FOLD-P."
  (declare (type simple-string text lit) (type fixnum start end) (optimize (speed 3)))
  (let* ((width (length lit))
         (limit (- end width)))
    (declare (type fixnum width limit))
    (when (< limit start)
      (return-from scan-prefilter-find-folded-literal nil))
    (when (>= (- limit start) 64)
      (return-from scan-prefilter-find-folded-literal
        (not (null (are-literal-find text lit 0 width fold-p nil nil nil start end)))))
    (let* ((first (char lit 0))
           (code (char-code first))
           (fold-first (and fold-p (<= 97 code 122)))
           (search-end (1+ limit))
           (probe *are-vector-probe-char*))
      (declare (type (unsigned-byte 32) code) (type fixnum search-end)
               (ignorable probe))
      (macrolet ((tail-matches-p (hit &optional folded-only)
                   (let ((from (gensym "FROM")))
                     `(let ((,from (the fixnum (1+ (the fixnum ,hit)))))
                        ,(if folded-only
                             `(loop for i of-type fixnum from 1 below width
                                    for j of-type fixnum from ,from
                                    always (char= (char lit i) (are-fold-c (char text j))))
                             `(if fold-p
                                  (tail-matches-p ,hit t)
                                  (loop for i of-type fixnum from 1 below width
                                        for j of-type fixnum from ,from
                                        always (char= (char lit i) (char text j))))))))
                 (search-loop ()
                   `(if fold-first
                        (loop for pos of-type fixnum from start below search-end
                              when (and (= (logior (char-code (char text pos)) 32) code)
                                        (tail-matches-p pos t))
                                return t)
                        (loop with pos of-type fixnum = start
                              while (< pos search-end)
                              for hit = (if (and probe (>= (- search-end pos) 64))
                                            (funcall (the function probe) text pos search-end code)
                                            (position first text :start pos :end search-end))
                              while hit
                              when (tail-matches-p hit) return t
                                do (setf pos (1+ (the fixnum hit)))))))
        (etypecase text
          (simple-base-string
           #+(and little-endian 64-bit sb-unicode)
           (when (and (not fold-first) (< code 128))
             (return-from scan-prefilter-find-folded-literal
               (if (>= (- search-end start) 8)
                   (do-swar-byte-masks
                       (base mask text start search-end (swar-broadcast code) :ascii t)
                     (do-swar-mask-hits (hit base mask)
                       (when (tail-matches-p hit)
                         (return-from scan-prefilter-find-folded-literal t))))
                   (loop for pos of-type fixnum from start below search-end
                         when (and (= (char-code (char text pos)) code) (tail-matches-p pos))
                           return t))))
           (search-loop))
          ((simple-array character (*)) (search-loop)))))))

(defun scan-prefilter-find-char-pair (text start end char0 delta char1)
  "Return T if CHAR0 (and CHAR1 at +DELTA when DELTA is non-NIL) occurs in TEXT[START, END)."
  (declare (type simple-string text) (type fixnum start end) (type character char0)
           (type (or null fixnum) delta) (type (or null character) char1)
           (optimize (speed 3)))
  (let ((search-end (if delta (- end delta) end))
        (c0-code (char-code char0))
        (probe *are-vector-probe-char*))
    (declare (type fixnum search-end) (type (unsigned-byte 32) c0-code))
    (when (<= search-end start) (return-from scan-prefilter-find-char-pair nil))
    (if (null delta)
        (not (null (if (and probe (>= (- search-end start) 64))
                       (funcall (the function probe) text start search-end c0-code)
                       (position char0 text :start start :end search-end))))
        (let ((d (the fixnum delta))
              (c1 (the character char1)))
          (declare (ignorable d c1)
                   (type fixnum d))
          (macrolet ((loop-pair ()
                       `(loop with pos of-type fixnum = start
                              while (< pos search-end)
                              for hit = (if (and probe (>= (- search-end pos) 64))
                                            (funcall (the function probe) text pos search-end c0-code)
                                            (position char0 text :start pos :end search-end))
                              while hit
                              do (when (char= (char text (the fixnum (+ (the fixnum hit) d))) c1)
                                   (return t))
                                 (setf pos (1+ (the fixnum hit))))))
            (etypecase text
              (simple-base-string (loop-pair))
              ((simple-array character (*)) (loop-pair))))))))

(defun make-scan-function (whole captures source &optional (min-width 0) req-lit req-lit-fold
                                                   req-char0 req-delta req-char1
                                                   lazy-captures-fn lazy-capture-count)
  (let ((whole-slice-safe (scan-whole-slice-safe-p whole))
        (start-probe (when (are-nfa-p whole) (are-nfa-start-probe whole)))
        ;; Single immutable publication cell (captures . captures-slice-safe) for thread-safe lazy init.
        (captures-cell (unless lazy-captures-fn (cons captures (scan-captures-slice-safe-p captures))))
        (minimum-width (max min-width
                            (if (are-wide-nfa-p whole) (are-wide-nfa-minimum-width whole) 0)))
        (capture-count (or lazy-capture-count (length captures)))
        (captures-lock (when lazy-captures-fn (sb-thread:make-mutex :name "pg-are-captures"))))
    (lambda (text start end)
      (block make-scan-function-hit
        (check-type text string)
        (unless (<= 0 start end (length text))
          (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
        (when (and (>= (- end start) minimum-width)
                   (or (not start-probe) (not (simple-string-p text))
                       (are-start-probe-p start-probe text start end)))
          (let* ((direct (and whole-slice-safe (simple-string-p text)))
                 (subject (unless direct (scan-subject text start end))))
            (when (and direct req-lit
                       (not (scan-prefilter-find-folded-literal text start end req-lit req-lit-fold)))
              (return-from make-scan-function-hit nil))
            (when (and direct (not req-lit) req-char0
                       (not (scan-prefilter-find-char-pair text start end req-char0 req-delta req-char1)))
              (return-from make-scan-function-hit nil))
            (let ((origins (make-array +are-nfa-states+ :element-type 'fixnum))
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
                    (let ((cell captures-cell))
                      (sb-thread:barrier (:read))
                      (unless cell
                        (sb-thread:with-mutex (captures-lock)
                          (setf cell captures-cell)
                          (unless cell
                            (let* ((built (funcall lazy-captures-fn))
                                   (safe (scan-captures-slice-safe-p built))
                                   (pub (cons built safe)))
                              (sb-thread:barrier (:write))
                              (setf captures-cell pub
                                    cell pub)))))
                      ;; Delay a copy until a hit when whole matching was bounded
                      ;; directly but capture extraction needs slice-local context.
                      ;; OFFSET translates positions from that copy back to TEXT.
                      (let* ((cap-plans (car cell))
                             (direct-captures (and direct (cdr cell)))
                             (subject (or subject (if direct-captures text (scan-subject text start end))))
                             (offset (if direct-captures 0 start))
                             (starts (if (plusp capture-count) (make-array capture-count :initial-element nil) #()))
                             (ends (if (plusp capture-count) (make-array capture-count :initial-element nil) #())))
                        (loop for plan in cap-plans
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
                        (values match-start match-end starts ends)))))))))))))

(defstruct branch-lazy-dfa
  (branch-count 0 :type fixnum :read-only t)
  (atoms #() :type (simple-array (unsigned-byte 32) (*)) :read-only t)
  (next #() :type (simple-array fixnum (*)) :read-only t)
  (other #() :type (simple-array fixnum (*)) :read-only t)
  (classes #() :type simple-vector :read-only t)
  (fold nil :read-only t)
  (max-states 2048 :type fixnum :read-only t)
  ;; Flat table: (max-states * 128) u16s. 0 = dead, 1 = uncomputed, >= 2 = state id.
  (trans #() :type (simple-array (unsigned-byte 16) (*)) :read-only t)
  ;; Winning branch index per state id (-1 if non-accepting, 0..branch-count-1 if accepting).
  (winner #() :type (simple-array (signed-byte 16) (*)) :read-only t)
  ;; Sorted simple-array of fixnum NFA state ids for each DFA state id.
  (sets #() :type simple-vector :read-only t)
  (table (make-hash-table :test #'equalp) :read-only t)
  (lock (sb-thread:make-mutex :name "pg-are-branch-dfa") :read-only t)
  (count 2 :type fixnum))

(defun branch-dfa-epsilon-closure (dfa seeds)
  (let* ((k (branch-lazy-dfa-branch-count dfa))
         (next (branch-lazy-dfa-next dfa))
         (other (branch-lazy-dfa-other dfa))
         (size (length (branch-lazy-dfa-atoms dfa)))
         (seen (make-array size :element-type 'bit :initial-element 0))
         (stack (copy-list seeds))
         (out nil))
    (loop while stack
          for id of-type fixnum = (pop stack)
          when (zerop (sbit seen id))
            do (setf (sbit seen id) 1)
               (if (< id k)
                   (push id out)
                   (let ((branch (aref other id)))
                     (if (>= branch 0)
                         (progn
                           (push (aref next id) stack)
                           (push branch stack))
                         (push id out)))))
    (let ((vec (make-array (length out) :element-type 'fixnum)))
      (loop for id in (sort out #'<) for i from 0 do (setf (aref vec i) id))
      vec)))

(defun branch-dfa-intern (dfa state-vec)
  (when (zerop (length state-vec))
    (return-from branch-dfa-intern 0))
  (let ((existing (gethash state-vec (branch-lazy-dfa-table dfa))))
    (when existing (return-from branch-dfa-intern existing)))
  (let ((count (branch-lazy-dfa-count dfa)))
    (when (>= count (branch-lazy-dfa-max-states dfa))
      (return-from branch-dfa-intern -1))
    (let* ((k (branch-lazy-dfa-branch-count dfa))
           (first-id (aref state-vec 0)))
      (setf (svref (branch-lazy-dfa-sets dfa) count) state-vec
            (aref (branch-lazy-dfa-winner dfa) count) (if (< first-id k) first-id -1)
            (gethash state-vec (branch-lazy-dfa-table dfa)) count
            (branch-lazy-dfa-count dfa) (1+ count))
      count)))

(defun make-branch-lazy-dfa-for (branches fold)
  "Combine BRANCHES (list of ARE-WIDE-NFA) into one joint lazy ASCII DFA where
state IDs 0..K-1 are the distinct accept states of branches 0..K-1."
  (let* ((k (length branches))
         (total (+ k (loop for b in branches sum (1- (length (are-wide-nfa-atoms b))))))
         (atoms (make-array total :element-type '(unsigned-byte 32) :initial-element 0))
         (next (make-array total :element-type 'fixnum :initial-element 0))
         (other (make-array total :element-type 'fixnum :initial-element -1))
         (classes (make-array total :initial-element nil))
         (entry-seeds nil)
         (cursor k))
    (loop for b in branches
          for bi from 0
          for ba = (are-wide-nfa-atoms b)
          for bn = (are-wide-nfa-next b)
          for bo = (are-wide-nfa-other b)
          for bc = (are-wide-nfa-classes b)
          for bsize = (length ba)
          for base = (1- cursor)
          do (flet ((remap (id) (if (zerop id) bi (+ base id))))
               (push (remap (are-wide-nfa-entry b)) entry-seeds)
               (loop for id from 1 below bsize
                     for dst = (+ base id)
                     do (setf (aref atoms dst) (aref ba id)
                              (aref next dst) (remap (aref bn id))
                              (aref other dst) (if (>= (aref bo id) 0) (remap (aref bo id)) -1)
                              (svref classes dst) (svref bc id)))
               (incf cursor (1- bsize))))
    (let* ((max-s 2048)
           (trans (make-array (* max-s 128) :element-type '(unsigned-byte 16) :initial-element 1))
           (winner (make-array max-s :element-type '(signed-byte 16) :initial-element -1))
           (sets (make-array max-s :initial-element nil))
           (dfa (make-branch-lazy-dfa :branch-count k :atoms atoms :next next :other other
                                      :classes classes :fold fold :max-states max-s
                                      :trans trans :winner winner :sets sets))
           (init-set (branch-dfa-epsilon-closure dfa entry-seeds)))
      (branch-dfa-intern dfa init-set)
      dfa)))

(defun branch-dfa-step (dfa state-id code)
  "Compute and cache transition from STATE-ID on ASCII CODE (0..127). Returns next state id or -1 on overflow."
  (sb-thread:with-mutex ((branch-lazy-dfa-lock dfa))
    (let* ((trans (branch-lazy-dfa-trans dfa))
           (slot (+ (ash state-id 7) code))
           (cached (aref trans slot)))
      (unless (= cached 1)
        (return-from branch-dfa-step cached))
      (let* ((k (branch-lazy-dfa-branch-count dfa))
             (atoms (branch-lazy-dfa-atoms dfa))
             (next (branch-lazy-dfa-next dfa))
             (classes (branch-lazy-dfa-classes dfa))
             (fold (branch-lazy-dfa-fold dfa))
             (fcode (if (and fold (<= 65 code 90)) (+ code 32) code))
             (cur-set (svref (branch-lazy-dfa-sets dfa) state-id))
             (seeds nil))
        (loop for id across cur-set
              when (>= id k)
                do (let ((atom (aref atoms id)))
                     (when (if (= atom +are-nfa-class+)
                               (are-nfa-class-p (svref classes id) fcode fold)
                               (are-fixed-atom-p atom fcode))
                       (push (aref next id) seeds))))
        (let* ((next-set (if seeds (branch-dfa-epsilon-closure dfa seeds) #()))
               (next-id (branch-dfa-intern dfa next-set)))
          (when (>= next-id 0)
            (sb-thread:barrier (:write))
            (setf (aref trans slot) next-id))
          next-id)))))

(defun branch-dfa-match-at (dfa text start end)
  "Try matching anchored at START using joint branch lazy ASCII DFA.
Returns (VALUES BEST-END WINNER T) on completion (BEST-END NIL if no match at START),
or (VALUES NIL -1 NIL) if non-ASCII or DFA cache overflow requires NFA fallback."
  (declare (ignorable end)
           (type branch-lazy-dfa dfa) (type simple-string text) (type fixnum start end)
           (optimize (speed 3) (safety 0)))
  (let ((trans (branch-lazy-dfa-trans dfa))
        (winner (branch-lazy-dfa-winner dfa))
        (state 2)
        (best-end -1)
        (best-win -1))
    (declare (ignorable trans state)
             (type (simple-array (unsigned-byte 16) (*)) trans)
             (type (simple-array (signed-byte 16) (*)) winner)
             (type fixnum state best-end best-win))
    (let ((w0 (aref winner 2)))
      (when (>= w0 0) (setf best-end start best-win w0)))
    (macrolet ((run ()
                 `(loop for pos of-type fixnum from start below end
                        for c of-type (unsigned-byte 32) = (char-code (char text pos))
                        do (when (>= c 128)
                             (return-from branch-dfa-match-at (values nil -1 nil)))
                           (let ((nxt (aref trans (the fixnum (+ (the fixnum (ash state 7)) c)))))
                             (declare (type fixnum nxt))
                             (when (= nxt 1)
                               (setf nxt (branch-dfa-step dfa state c))
                               (when (< nxt 0)
                                 (return-from branch-dfa-match-at (values nil -1 nil))))
                             (when (zerop nxt) (return))
                             (setf state nxt)
                             (let ((w (aref winner nxt)))
                               (declare (type fixnum w))
                               (when (>= w 0)
                                 (setf best-end (the fixnum (1+ pos))
                                       best-win w)))))))
      (etypecase text
        (simple-base-string (run))
        ((simple-array character (*)) (run))))
    (values (when (>= best-end 0) best-end) best-win t)))

(defun make-branch-capture-scanner (whole branches)
  ;; WHOLE selects the match first.  Every eligible branch consists of one
  ;; top-level capture, so the first branch accepting that exact span owns
  ;; the capture; all other capture slots remain NIL.
  (let* ((count (length branches))
         (use-dfa (not (are-wide-nfa-shorter-p whole)))
         (dfa (when use-dfa (make-branch-lazy-dfa-for branches (are-wide-nfa-fold whole)))))
    (lambda (text start end)
      (block branch-scan
        (check-type text string)
        (unless (<= 0 start end (length text))
          (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
        (let* ((simple (simple-string-p text))
               (subject (if simple text (scan-subject text start end)))
               (offset (if simple 0 start))
               (s-start (- start offset))
               (s-end (- end offset))
               (first nil)
               (last nil)
               (win -1))
          (declare (type fixnum offset s-start s-end win))
          (when dfa
            (loop for pos of-type fixnum from s-start to s-end
                  do (multiple-value-bind (mend w ok) (branch-dfa-match-at dfa subject pos s-end)
                       (unless ok (return))
                       (when mend
                         (setf first pos last mend win w)
                         (return)))
                  finally (return-from branch-scan nil)))
          (unless first
            (let ((span (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
              (declare (dynamic-extent span))
              (when (run-scan-wide whole subject span s-start s-end)
                (setf first (aref span 0) last (aref span 1)))))
          (when first
            (let ((starts (make-array count :initial-element nil))
                  (ends (make-array count :initial-element nil)))
              (if (>= win 0)
                  (setf (svref starts win) (+ offset (the fixnum first))
                        (svref ends win) (+ offset (the fixnum last)))
                  (let ((workspace (make-array 1024 :element-type 'fixnum)))
                    (declare (dynamic-extent workspace))
                    (loop for index from 0
                          for branch in branches
                          when (are-wide-nfa-match-core branch subject nil workspace nil 0 nil nil first last t)
                            do (setf (svref starts index) (+ offset (the fixnum first))
                                     (svref ends index) (+ offset (the fixnum last)))
                               (return))))
              (values (+ offset (the fixnum first)) (+ offset (the fixnum last)) starts ends))))))))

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
  (fold nil :read-only t)
  (min-len 1 :type fixnum :read-only t)
  (teddy2 nil :type (or null simple-vector) :read-only t)
  (start-codes nil :type (or null (simple-array (unsigned-byte 32) (8))) :read-only t)
  (start-count 0 :type (integer 0 8) :read-only t)
  (start-fold-p nil :read-only t)
  (range-low nil :type (or null (integer 0 127)) :read-only t)
  (range-high nil :type (or null (integer 0 127)) :read-only t)
  (range-fold-p nil :read-only t))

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
                (loop for (begin . end) in ranges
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
                 ;; Mixed folded/unfolded start chars: expand ASCII letters to both cases if <= 8.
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
                                :teddy2 teddy2
                                :start-codes start-codes :start-count start-count
                                :start-fold-p start-fold-p
                                :range-low range-low :range-high range-high
                                :range-fold-p range-fold-p))))))

(defun find-literal-choice (program text start end)
  "Return the earliest literal match, taking the longest branch at that position."
  (declare (type literal-choices program) (type simple-string text)
           (type fixnum start end) (ignorable start end) (optimize (speed 3)))
  (let ((root (literal-choices-ascii-root program))
        (codes (literal-choices-codes program))
        (children (literal-choices-children program))
        (siblings (literal-choices-siblings program))
        (ends (literal-choices-ends program))
        (fold (literal-choices-fold program))
        (min-len (literal-choices-min-len program))
        (teddy2 (literal-choices-teddy2 program))
        (start-codes (literal-choices-start-codes program))
        (start-count (literal-choices-start-count program))
        (start-fold-p (literal-choices-start-fold-p program))
        (range-low (literal-choices-range-low program))
        (range-high (literal-choices-range-high program))
        (range-fold-p (literal-choices-range-fold-p program)))
    (declare (ignorable root codes children siblings ends fold min-len teddy2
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
                      (when (plusp node)
                        (let ((best 0))
                          (declare (type fixnum best))
                          (loop for next of-type fixnum from (1+ ,pos) to end
                                do (when (= 1 (sbit ends node)) (setf best next))
                                   (when (or (= next end) (zerop (aref children node))) (return))
                                   (let* ((char (char text next))
                                          (code (char-code (if fold (are-fold-c char) char))))
                                     (setf node (literal-choice-child node code codes children siblings)))
                                   (when (zerop node) (return)))
                          (when (plusp best)
                            (return-from find-literal-choice (values ,pos best)))))))
                 (scan (base-p)
                   `(let ((probe-teddy ,(if base-p '*are-vector-probe-teddy2* '*are-vector-probe-wide-teddy2*))
                          (probe-teddy3 ,(if base-p nil '*are-vector-probe-wide-teddy3*))
                          (probe-chars *are-vector-probe-chars8*)
                          (probe-run *are-vector-probe-run*))
                      (declare (ignorable probe-teddy3))
                      (macrolet ((probe-loop (min-span call)
                                   `(let ((pos start)
                                          (search-end (1+ last-start)))
                                      (declare (type fixnum pos search-end))
                                      (loop while (< pos search-end)
                                            do (if (>= (- search-end pos) ,min-span)
                                                   (multiple-value-bind (hit rest) ,call
                                                     (if hit
                                                         (progn
                                                           (try-at (the fixnum hit))
                                                           (setf pos (1+ (the fixnum hit))))
                                                         (setf pos (the fixnum rest))))
                                                   (progn
                                                     (loop for p of-type fixnum from pos below search-end
                                                           do (try-at p))
                                                     (return)))))))
                        (cond
                          ((and (not ,base-p) probe-teddy3 teddy2 (= (length teddy2) 6) (>= (- end start) 8))
                           (let ((lo0 (svref teddy2 0)) (hi0 (svref teddy2 1))
                                                        (lo1 (svref teddy2 2)) (hi1 (svref teddy2 3))
                                                        (lo2 (svref teddy2 4)) (hi2 (svref teddy2 5)))
                             (probe-loop 8 (funcall (the function probe-teddy3)
                                                    text pos search-end lo0 hi0 lo1 hi1 lo2 hi2))))
                          ((and probe-teddy teddy2 (>= (- end start) ,(if base-p 32 8)))
                           (let ((lo0 (svref teddy2 0)) (hi0 (svref teddy2 1))
                                                        (lo1 (svref teddy2 2)) (hi1 (svref teddy2 3)))
                             (probe-loop ,(if base-p 32 8)
                                         (funcall (the function probe-teddy)
                                                  text pos search-end lo0 hi0 lo1 hi1))))
                          ((and probe-chars start-codes
                                (or (not ,base-p)
                                    (loop for i below start-count always (< (aref start-codes i) 256))))
                           (probe-loop ,(if base-p 32 8)
                                       (funcall (the function probe-chars)
                                                text pos search-end start-codes start-count start-fold-p)))
                          ((and probe-run range-low (>= (- end start) ,(if base-p 32 8)))
                           (let ((pos start)
                                 (lo (the (integer 0 127) range-low))
                                 (hi (the (integer 0 127) range-high)))
                             (declare (type fixnum pos))
                             (loop while (<= pos last-start)
                                   do (multiple-value-bind (hit rest run)
                                          (funcall (the function probe-run) text pos end lo hi min-len range-fold-p)
                                        (if hit
                                            (let ((p (the fixnum hit)))
                                              (declare (type fixnum p))
                                              ;; Find the end of this contiguous in-range run.
                                              (let ((run-end (+ p min-len)))
                                                (declare (type fixnum run-end))
                                                (loop while (< run-end end)
                                                      for ch = (char text run-end)
                                                      for c of-type (unsigned-byte 32) =
                                                                                       (char-code (if range-fold-p (are-fold-c ch) ch))
                                                      while (<= lo c hi)
                                                      do (incf run-end))
                                                (let ((run-limit (- run-end min-len)))
                                                  (declare (type fixnum run-limit))
                                                  (loop for q of-type fixnum from p to run-limit
                                                        do (try-at q)))
                                                (setf pos (1+ run-end))))
                                            (progn
                                              ;; Scalar tail for the final < 32/8 characters.
                                              (let ((tail-start (- (the fixnum rest) (the fixnum run))))
                                                (declare (type fixnum tail-start))
                                                (loop for q of-type fixnum from (max pos tail-start) to last-start
                                                      do (try-at q)))
                                              (return)))))))
                          (t
                           (loop for position of-type fixnum from start to last-start
                                 do (try-at position))))))))
        (etypecase text
          (simple-base-string (scan t))
          ((simple-array character (*)) (scan nil)))))))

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

(defun make-literal-scan-function (literal)
  (let ((pattern (literal-program-pattern literal))
        (first (literal-program-first literal))
        (last (literal-program-last literal))
        (fold (literal-program-fold literal))
        (anchored-start (literal-program-anchored-start literal))
        (anchored-end (literal-program-anchored-end literal)))
    (lambda (text start end)
      (declare (optimize (speed 3)))
      (check-type text string)
      (unless (<= 0 start end (length text))
        (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
      (locally (declare (type fixnum start end))
        (let* ((simple (simple-string-p text))
               (subject (if simple text (scan-subject text start end)))
               (offset (if simple 0 start)))
          (multiple-value-bind (match-start match-end)
              (are-literal-find subject pattern first last fold anchored-start anchored-end nil
                                (- start offset) (- end offset))
            (when match-start
              (values (+ offset match-start) (+ offset match-end) #() #()))))))))

;;; Single-pass direct bytecode VM for anchored (^...$) multi-capture patterns
;;; and exact-span capture dissection. Compiles the AST once (instead of K+1
;;; NFAs) and executes in one zero-copy pass with a linear step budget.
(defconstant +vm-match+ 0)
(defconstant +vm-eos+ 1)
(defconstant +vm-lit+ 2)
(defconstant +vm-atom+ 3)
(defconstant +vm-class+ 4)
(defconstant +vm-not-char-run+ 5)
(defconstant +vm-class-run+ 6)
(defconstant +vm-lazy-until-char+ 7)
(defconstant +vm-save-start+ 8)
(defconstant +vm-save-end+ 9)
(defconstant +vm-split+ 10)
(defconstant +vm-jump+ 11)
(defconstant +vm-class-exact+ 12)
(defconstant +vm-lazy-until-2char+ 13)
(defconstant +vm-cap-not-char-delim+ 14)
(defconstant +vm-cap-class-delim+ 15)
(defconstant +vm-if-char+ 16)
(defconstant +vm-capture-dot-tail+ 17)

(defstruct direct-vm
  (code #() :type (simple-array (unsigned-byte 32) (*)) :read-only t)
  (class-lo #() :type (simple-array (unsigned-byte 64) (*)) :read-only t)
  (class-hi #() :type (simple-array (unsigned-byte 64) (*)) :read-only t)
  (class-non-ascii #* :type simple-bit-vector :read-only t)
  (classes #() :type simple-vector :read-only t)
  (capture-count 0 :type fixnum :read-only t)
  (min-width 0 :type fixnum :read-only t)
  (has-splits-p nil :read-only t))

(defun direct-vm-class-masks (class-spec)
  "Precompute 128-bit ASCII bitmasks and non-ASCII fallback flag for (:CLASS neg ranges)."
  (let ((neg (second class-spec))
        (ranges (third class-spec))
        (lo 0)
        (hi 0)
        (has-non-ascii-range nil))
    (declare (type (unsigned-byte 64) lo hi))
    (loop for range across ranges
          for a of-type (unsigned-byte 32) = (car range)
          for b of-type (unsigned-byte 32) = (cdr range)
          do (when (>= b 128) (setf has-non-ascii-range t))
             (when (< a 128)
               (loop for c from a to (min b 127)
                     do (if (< c 64)
                            (setf lo (logior lo (ash 1 c)))
                            (setf hi (logior hi (ash 1 (- c 64))))))))
    (when neg
      (setf lo (logxor lo #xffffffffffffffff)
            hi (logxor hi #xffffffffffffffff))
      (when (eq neg :except-newline)
        (setf lo (logand lo (lognot (ash 1 10))))))
    (values lo hi (if (and neg (not has-non-ascii-range)) 1 0) has-non-ascii-range)))

(defun direct-vm-disjoint-branches-p (branches)
  "Return T if every branch in BRANCHES starts with a distinct exact literal char."
  (let ((seen nil))
    (dolist (b branches t)
      (let ((c (are-leading-exact-code b)))
        (unless (and c (not (member c seen)))
          (return nil))
        (push c seen)))))

(defun direct-vm-class-accepts-code-p (class-spec code)
  (are-nfa-class-p (rest class-spec) code nil))

(defun direct-vm-single-excluded-char (class-spec)
  "If CLASS-SPEC is [^c] (negated or except-newline), return (VALUES c except-nl-p)."
  (when (and (consp class-spec) (eq (first class-spec) :class) (second class-spec))
    (let ((ranges (third class-spec)))
      (when (and (simple-vector-p ranges) (= (length ranges) 1))
        (let ((r (svref ranges 0)))
          (when (= (car r) (cdr r))
            (values (car r) (if (eq (second class-spec) :except-newline) 1 0))))))))

(defun direct-vm-unconditional-captures-p (node)
  "Return T if every :CAPTURE inside NODE executes unconditionally on every match of NODE."
  (cond
    ((atom node) t)
    (t
     (case (first node)
       (:capture (direct-vm-unconditional-captures-p (second node)))
       (:sequence (every #'direct-vm-unconditional-captures-p (rest node)))
       (:alternate (every (lambda (b) (zerop (capture-count-in-tree b))) (rest node)))
       (:repeat
        (destructuring-bind (body min max pref) (rest node)
          (declare (ignore max pref))
          (if (zerop (capture-count-in-tree body))
              t
              (and (integerp min) (>= min 1) (direct-vm-unconditional-captures-p body)))))
       (otherwise t)))))

(defun direct-vm-delimited-negated-char-repeat-p (node next-node)
  "True if NODE is an unbounded repeat of [^c] immediately followed by literal c,
making its match length uniquely determined and preference-invariant."
  (and (consp node) (eq (first node) :repeat)
       (null (fourth node))
       (let ((body (second node)))
         (and (consp body) (eq (first body) :class) (second body)
              (let ((ranges (third body)))
                (and (simple-vector-p ranges) (= (length ranges) 1)
                     (let ((r (svref ranges 0)))
                       (and (= (car r) (cdr r))
                            (eql next-node (car r))))))))))

(defun direct-vm-effective-preference-bits (node &optional ignore-invariant)
  "Like ARE-NFA-PREFERENCE-BITS, except when IGNORE-INVARIANT is true (inside an
enclosing :longer repeat whose outer preference governs), preference-invariant
[^c]*?c pairs contribute 0 preference bits."
  (if (consp node)
      (case (first node)
        (:capture (direct-vm-effective-preference-bits (second node) ignore-invariant))
        (:alternate
         (let ((bits 0))
           (dolist (child (rest node) bits)
             (setf bits (logior bits (direct-vm-effective-preference-bits child ignore-invariant))))))
        (:sequence
         (let ((bits 0))
           (loop for (child . tail) on (rest node)
                 unless (and ignore-invariant tail
                             (direct-vm-delimited-negated-char-repeat-p child (first tail)))
                   do (setf bits (logior bits (direct-vm-effective-preference-bits child ignore-invariant))))
           bits))
        (:repeat
         (destructuring-bind (body min max pref) (rest node)
           (declare (ignore min max))
           (logior (ecase pref (:longer 1) (:shorter 2) ((nil) 0))
                   (direct-vm-effective-preference-bits body (or ignore-invariant (eq pref :longer))))))
        (otherwise 0))
      0))

(declaim (ftype (function (t) t) direct-vm-eligible-p))

(defun direct-vm-eligible-seq-p (nodes)
  "Check every element of sequence NODES and reject any non-final element with
mixed greedy+lazy preference (whose outer-first ARE split differs from local DFS)."
  (loop for (child . tail) on nodes
        always (and (or (null tail)
                        (/= (direct-vm-effective-preference-bits child) 3))
                    (direct-vm-eligible-p child))))

(defun direct-vm-eligible-p (node)
  "Check that NODE uses only constructs where single-pass backtracking matches ARE semantics."
  (cond
    ((typep node '(unsigned-byte 32)) t)
    ((atom node) nil)
    (t
     (case (first node)
       (:class t)
       (:capture (direct-vm-eligible-p (second node)))
       (:sequence (direct-vm-eligible-seq-p (rest node)))
       (:alternate (and (direct-vm-disjoint-branches-p (rest node))
                        (every #'direct-vm-eligible-p (rest node))))
       (:repeat
        (destructuring-bind (body min max pref) (rest node)
          (let* ((has-cap (plusp (capture-count-in-tree body)))
                 (body-bits (direct-vm-effective-preference-bits body (eq pref :longer)))
                 ;; Reject nested opposite-preference quantifiers whose outer-first
                 ;; ARE dissection differs from local depth-first backtracking.
                 (pref-ok (cond
                            ((eq pref :longer) (not (logbitp 1 body-bits)))
                            ((eq pref :shorter) (not (logbitp 0 body-bits)))
                            (t (= body-bits 0)))))
            (and pref-ok
                 (integerp min) (<= 0 min 64)
                 (or (null max) (and (integerp max) (<= min max 64)))
                 (or (not has-cap)
                     (and (<= min 1)
                          (or (and (eql max 1)
                                   ;; Lazy optional repeats of an always-empty capturing body
                                   ;; still participate in PostgreSQL ARE dissection, whereas
                                   ;; the VM's skip-first branch leaves them unmatched.
                                   (not (and (zerop min)
                                             (eq pref :shorter)
                                             (eql (are-nfa-fixed-width body) 0))))
                              ;; Multi-iteration repeats containing captures must have a
                              ;; positive fixed body width; otherwise local DFS can pick a
                              ;; different iteration partition than ARE dissection.
                              (and (null max)
                                   (let ((w (are-nfa-fixed-width body)))
                                     (and w (plusp w)))))
                          (direct-vm-unconditional-captures-p body)))
                 (direct-vm-eligible-p body)))))
       (otherwise nil)))))

(defun direct-vm-dot-tail (node suffix)
  ;; For an absolute end, the closing byte must be the final byte.  The
  ;; first opening pair after any earlier closing byte gives the lazy split.
  (when (and (consp (cdddr suffix)) (null (cddddr suffix))
             (consp node) (eq (first node) :capture)
             (equal (are-nfa-unwrap-singleton-sequences (second node))
                    (list :repeat +are-dot+ 0 nil :shorter)))
    (destructuring-bind (first second field close) suffix
      (when (and (consp field) (eq (car field) :capture)
                 (typep first '(unsigned-byte 7)) (typep second '(unsigned-byte 7))
                 (typep close '(unsigned-byte 7)) (/= first close) (/= second close))
        (let ((tail (are-nfa-unwrap-singleton-sequences (second field))))
          (when (and (consp tail) (eq (first tail) :repeat)
                     (<= 0 (third tail) 1) (null (fourth tail))
                     (eql close (direct-vm-single-excluded-char (second tail)))
                     (eq :negated (second (second tail))))
            (values (logior first (ash second 8) (ash close 16)) (third tail))))))))

(defun compile-direct-vm (body-nodes capture-count &optional require-eos)
  "Compile a list of AST nodes BODY-NODES into a DIRECT-VM, or NIL if ineligible."
  (when (> capture-count 32) (return-from compile-direct-vm nil))
  (unless (direct-vm-eligible-seq-p body-nodes)
    (return-from compile-direct-vm nil))
  (let ((insts (make-array 64 :element-type '(unsigned-byte 32) :adjustable t :fill-pointer 0))
        (c-lo (make-array 16 :element-type '(unsigned-byte 64) :adjustable t :fill-pointer 0))
        (c-hi (make-array 16 :element-type '(unsigned-byte 64) :adjustable t :fill-pointer 0))
        (c-na (make-array 16 :element-type 'bit :adjustable t :fill-pointer 0))
        (c-raw (make-array 16 :adjustable t :fill-pointer 0))
        (next-cap 0))
    (labels ((pc () (ash (fill-pointer insts) -2))
             (emit (op &optional (a1 0) (a2 0) (a3 0))
               (let ((idx (pc)))
                 (vector-push-extend op insts)
                 (vector-push-extend a1 insts)
                 (vector-push-extend a2 insts)
                 (vector-push-extend a3 insts)
                 idx))
             (patch (idx a1 &optional a2 a3)
               (let ((base (ash idx 2)))
                 (setf (aref insts (+ base 1)) a1)
                 (when a2 (setf (aref insts (+ base 2)) a2))
                 (when a3 (setf (aref insts (+ base 3)) a3))))
             (intern-class (class-spec)
               (multiple-value-bind (lo hi na non-ascii-ranges) (direct-vm-class-masks class-spec)
                 (let ((id (fill-pointer c-raw)))
                   (vector-push-extend lo c-lo)
                   (vector-push-extend hi c-hi)
                   (vector-push-extend na c-na)
                   (vector-push-extend (if non-ascii-ranges (rest class-spec) nil) c-raw)
                   id)))
             (flatten-seq (nodes)
               (let ((out nil))
                 (dolist (n nodes (nreverse out))
                   (if (and (consp n) (eq (first n) :sequence))
                       (dolist (sub (flatten-seq (rest n))) (push sub out))
                       (push n out)))))
             (next-delim (rest-nodes)
               (when (and rest-nodes (typep (first rest-nodes) '(integer 0 (#.char-code-limit))))
                 (if (and (rest rest-nodes)
                          (typep (second rest-nodes) '(integer 0 (#.char-code-limit))))
                     (cons (first rest-nodes) (second rest-nodes))
                     (first rest-nodes))))
             (delim-first (d) (if (consp d) (car d) d))
             (optional-code (node)
               (when (and (consp node) (eq (first node) :repeat)
                          (eql (third node) 0) (eql (fourth node) 1))
                 (are-leading-exact-code (second node))))
             (emit-prefix-repeat (node rest-nodes)
               (when (and (consp node) (eq (first node) :repeat) (rest rest-nodes)
                          (null (fourth node)) (<= (third node) 1)
                          (not (eq (fifth node) :shorter)))
                 (let ((class (second node))
                       (optional (optional-code (first rest-nodes)))
                       (following (are-leading-exact-code (second rest-nodes))))
                   (when (and (consp class) (eq (first class) :class)
                              optional following
                              (not (direct-vm-class-accepts-code-p class optional))
                              (not (direct-vm-class-accepts-code-p class following)))
                     (emit +vm-class-run+ (intern-class class) (third node))
                     t))))
             (emit-optional (node rest-nodes)
               (let ((optional (optional-code node))
                     (following (are-leading-exact-code (first rest-nodes))))
                 (when (and optional following (/= optional following))
                   (let ((branch (emit +vm-if-char+ optional)))
                     (emit-node (second node) (next-delim rest-nodes))
                     (patch branch optional (pc)))
                   t)))
             (emit-seq (nodes outer-delim &optional anchored-tail)
               (let ((flat (flatten-seq nodes)))
                 (loop with tail = flat
                       while tail
                       for n = (first tail)
                       for rest-tail = (rest tail)
                       for delim = (if rest-tail
                                       (next-delim rest-tail)
                                       outer-delim)
                       do (when anchored-tail
                            (multiple-value-bind (delimiters minimum)
                                (direct-vm-dot-tail n rest-tail)
                              (when delimiters
                                (emit +vm-capture-dot-tail+ next-cap delimiters minimum)
                                (incf next-cap 2)
                                (return))))
                          ;; Fuse (:CAPTURE (class-run)) followed by disjoint literal delim
                          (let ((fused nil))
                            (when (and (consp n) (eq (first n) :capture)
                                       rest-tail
                                       (typep (first rest-tail) '(integer 0 (#.char-code-limit))))
                              (let* ((d (first rest-tail))
                                     (inner (are-nfa-unwrap-singleton-sequences (second n))))
                                (when (and (consp inner) (eq (first inner) :repeat))
                                  (destructuring-bind (body min max pref) (rest inner)
                                    (when (and (null max) (<= min 1) (consp body) (eq (first body) :class))
                                      (multiple-value-bind (excl except-nl) (direct-vm-single-excluded-char body)
                                        (cond
                                          ((and excl (= excl d))
                                           (let ((cap next-cap))
                                             (incf next-cap)
                                             (emit +vm-cap-not-char-delim+ cap excl (logior min (ash except-nl 1)))
                                             (setf fused t)))
                                          ((and (not (eq pref :shorter))
                                                (not (direct-vm-class-accepts-code-p body d)))
                                           (let ((cap next-cap))
                                             (incf next-cap)
                                             (emit +vm-cap-class-delim+ cap (intern-class body) (logior min (ash d 2)))
                                             (setf fused t))))))))))
                            (if fused
                                (setf tail (rest rest-tail))
                                (progn
                                  (unless (or (emit-prefix-repeat n rest-tail)
                                              (emit-optional n rest-tail))
                                    (emit-node n delim))
                                  (setf tail rest-tail)))))))
             (emit-node (n delim)
               (cond
                 ((typep n '(integer 0 (#.char-code-limit)))
                  (emit +vm-lit+ n))
                 ((typep n '(unsigned-byte 32))
                  (emit +vm-atom+ n))
                 ((eq (first n) :class)
                  (emit +vm-class+ (intern-class n)))
                 ((eq (first n) :sequence)
                  (emit-seq (rest n) delim))
                 ((eq (first n) :capture)
                  (let ((cap next-cap))
                    (incf next-cap)
                    (emit +vm-save-start+ cap)
                    (emit-node (second n) delim)
                    (emit +vm-save-end+ cap)))
                 ((eq (first n) :alternate)
                  (let ((jumps nil))
                    (loop for (branch . tail) on (rest n)
                          do (if tail
                                 (let* ((ch (are-leading-exact-code branch))
                                        (test (emit +vm-if-char+ ch)))
                                   (emit-node branch delim)
                                   (push (emit +vm-jump+) jumps)
                                   (patch test ch (pc)))
                                 (emit-node branch delim)))
                    (dolist (jump jumps) (patch jump (pc)))))
                 ((eq (first n) :repeat)
                  (destructuring-bind (body min max pref) (rest n)
                    (let ((d0 (delim-first delim)))
                      ;; Fast path 1: fixed repeat of a class, e.g. [A-Z0-7]{16}
                      (when (and (eql min max) (consp body) (eq (first body) :class) (> min 1))
                        (emit +vm-class-exact+ (intern-class body) min)
                        (return-from emit-node))
                      ;; Fast path 2: deterministic [^c]* / [^c]+ / [^c]*? followed by c or :EOS
                      (when (and (null max) (<= min 1) (consp body) (eq (first body) :class))
                        (multiple-value-bind (excl except-nl) (direct-vm-single-excluded-char body)
                          (when (and excl (or (eql d0 excl) (eq d0 :eos)))
                            (emit +vm-not-char-run+ excl min except-nl)
                            (return-from emit-node)))
                        ;; Fast path 3: deterministic class* / class+ followed by disjoint literal or :EOS
                        (when (and (not (eq pref :shorter))
                                   (or (eq d0 :eos)
                                       (and (integerp d0) (not (direct-vm-class-accepts-code-p body d0)))))
                          (emit +vm-class-run+ (intern-class body) min)
                          (return-from emit-node)))
                      ;; Fast path 4: lazy atom*? followed by 2 literal chars (e.g. .*? followed by " {")
                      (when (and (null max) (zerop min) (eq pref :shorter)
                                 (typep body '(unsigned-byte 32)) (>= body +are-dot+)
                                 (consp delim))
                        (emit +vm-lazy-until-2char+ body (car delim) (cdr delim))
                        (return-from emit-node))
                      ;; Fast path 5: lazy atom*? followed by 1 literal char
                      (when (and (null max) (zerop min) (eq pref :shorter)
                                 (typep body '(unsigned-byte 32)) (>= body +are-dot+)
                                 (integerp d0))
                        (let ((idx (emit +vm-lazy-until-char+ body d0 0)))
                          (patch idx body d0 (pc))
                          (return-from emit-node))))
                    ;; General bounded/unbounded repeat
                    (cond
                      ((and (eql min 1) (null max))
                       ;; Emit body once: loop: body; split(loop, exit)
                       (let ((loop-pc (pc)))
                         (emit-node body nil)
                         (let ((sp (emit +vm-split+ 0 0))
                               (exit-pc (pc)))
                           (if (eq pref :shorter)
                               (patch sp exit-pc loop-pc)
                               (patch sp loop-pc exit-pc)))))
                      (t
                       (dotimes (_ min) (emit-node body nil))
                       (cond
                         ((eql min max))
                         ((null max)
                          (let* ((loop-pc (pc))
                                 (sp (emit +vm-split+ 0 0))
                                 (body-pc (pc)))
                            (emit-node body nil)
                            (emit +vm-jump+ loop-pc)
                            (let ((exit-pc (pc)))
                              (if (eq pref :shorter)
                                  (patch sp exit-pc body-pc)
                                  (patch sp body-pc exit-pc)))))
                         (t
                          (let ((splits nil))
                            (dotimes (_ (- max min))
                              (let ((sp (emit +vm-split+ 0 0)))
                                (push (cons sp (pc)) splits)
                                (emit-node body nil)))
                            (let ((exit-pc (pc)))
                              (dolist (pair splits)
                                (if (eq pref :shorter)
                                    (patch (car pair) exit-pc (cdr pair))
                                    (patch (car pair) (cdr pair) exit-pc))))))))))))))
      (emit-seq body-nodes (if require-eos :eos nil) require-eos)
      (when require-eos (emit +vm-eos+))
      (emit +vm-match+)
      (let ((has-splits nil))
        (loop for i from 0 below (fill-pointer insts) by 4
              for op = (aref insts i)
              when (or (= op +vm-split+) (= op +vm-lazy-until-char+) (= op +vm-lazy-until-2char+))
                do (setf has-splits t) (return))
        (make-direct-vm
         :code (copy-seq insts)
         :class-lo (copy-seq c-lo)
         :class-hi (copy-seq c-hi)
         :class-non-ascii (copy-seq c-na)
         :classes (copy-seq c-raw)
         :capture-count capture-count
         :min-width (loop for n in body-nodes sum (scan-tree-minimum-width n))
         :has-splits-p has-splits)))))

#+(and little-endian 64-bit sb-unicode)
(defun direct-vm-rfind-ascii-byte (text start end code)
  "Return the highest offset in [START, END) where TEXT[i] = CODE, or NIL."
  ;; The caller supplies valid bounds. The final load overlaps the nearest
  ;; processed word, so retain only the still-unvisited low lanes.
  (declare (type simple-base-string text) (type fixnum start end)
           (type (unsigned-byte 7) code)
           (optimize (speed 3) (safety 0)))
  (if (>= (- end start) 8)
      (let ((bytes (swar-broadcast code))
            (limit (the fixnum (+ start 8)))
            (index end))
        (declare (type (unsigned-byte 64) bytes) (type fixnum index limit))
        (sb-sys:with-pinned-objects (text)
          (let ((data (sb-sys:vector-sap text)))
            (loop while (>= index limit)
                  do (decf index 8)
                     (let ((mask (swar-ascii-eq (sb-sys:sap-ref-64 data index) bytes)))
                       (when (plusp mask)
                         (return-from direct-vm-rfind-ascii-byte
                           (the fixnum (+ index (ash (1- (integer-length mask)) -3)))))))
            (when (> index start)
              (let* ((keep (the (integer 1 7) (- index start)))
                     (mask (ldb (byte (the (integer 8 56) (ash keep 3)) 0)
                                (swar-ascii-eq (sb-sys:sap-ref-64 data start) bytes))))
                (when (plusp mask)
                  (the fixnum (+ start (ash (1- (integer-length mask)) -3)))))))))
      (loop for i of-type fixnum downfrom (1- end) to start
            when (= (char-code (char text i)) code)
              return i)))

#+(and little-endian 64-bit sb-unicode)
(defun direct-vm-find-ascii-pair (text start end first second)
  "Return the lowest offset i in [START, END) with TEXT[i]=FIRST and TEXT[i+1]=SECOND, or NIL."
  ;; The caller must also make END a valid index, since each candidate reads
  ;; its successor.  Search that shifted slice for SECOND first.
  (declare (type simple-base-string text) (type fixnum start end)
           (type (unsigned-byte 7) first second)
           (optimize (speed 3) (safety 0)))
  (let ((s-start (the fixnum (1+ start)))
        (s-end (the fixnum (1+ end))))
    (declare (type fixnum s-start s-end))
    (when (>= (- end start) 8)
      (do-swar-byte-masks (base mask text s-start s-end (swar-broadcast second) :ascii t)
        (do-swar-mask-hits (second-offset base mask)
          (let ((hit (the fixnum (1- second-offset))))
            (when (= (char-code (char text hit)) first)
              (return-from direct-vm-find-ascii-pair hit)))))
      (return-from direct-vm-find-ascii-pair nil))
    (loop for p of-type fixnum from start below end
          when (and (= (char-code (char text p)) first)
                    (= (char-code (char text (the fixnum (1+ p)))) second))
            return p)))

(defmacro direct-vm-exec-capture-dot-tail (fn-name on-fail)
  `(let* ((last (the fixnum (1- end)))
          (first (ldb (byte 7 0) a2))
          (second (ldb (byte 7 8) a2))
          (close-code (ldb (byte 7 16) a2))
          (close (code-char close-code))
          (limit (the fixnum (- last a3 1))))
     (declare (type fixnum last limit))
     (unless (and (< pos limit) (= (char-code (char text last)) close-code))
       ,on-fail)
     (let* ((extra #+(and little-endian 64-bit sb-unicode)
                   (if (typep text 'simple-base-string)
                       (direct-vm-rfind-ascii-byte text pos last close-code)
                       (position close text :start pos :end last :from-end t))
                   #-(and little-endian 64-bit sb-unicode)
                   (position close text :start pos :end last :from-end t))
            (search-start (if extra (the fixnum (1+ (the fixnum extra))) pos)))
       (declare (type fixnum search-start))
       (unless (< search-start limit)
         ,on-fail)
       (let ((hit #+(and little-endian 64-bit sb-unicode)
                  (if (typep text 'simple-base-string)
                      (direct-vm-find-ascii-pair text search-start limit first second)
                      (are-seek-literal-pair text search-start limit first second 1 nil nil nil))
                  #-(and little-endian 64-bit sb-unicode)
                  (are-seek-literal-pair text search-start limit first second 1 nil nil nil)))
         (unless hit ,on-fail)
         (let ((from (the fixnum (+ (the fixnum hit) 2))))
           (setf (aref cap-starts a1) pos
                 (aref cap-ends a1) hit
                 (aref cap-starts (1+ a1)) from
                 (aref cap-ends (1+ a1)) last)
           (return-from ,fn-name
             (direct-vm-match-result cap-count cap-starts cap-ends end)))))))

(defmacro direct-vm-class-match (id code lo hi non-ascii classes)
  `(if (< ,code 128)
       (if (< ,code 64)
           (logbitp ,code (aref ,lo ,id))
           (logbitp (- ,code 64) (aref ,hi ,id)))
       (let ((class (svref ,classes ,id)))
         (if class
             (are-nfa-class-p class ,code nil)
             (= 1 (sbit ,non-ascii ,id))))))

(declaim (inline direct-vm-match-result))
(defun direct-vm-match-result (count cap-starts cap-ends end)
  (declare (type fixnum count end)
           (type (simple-array fixnum (*)) cap-starts cap-ends)
           (optimize (speed 3) (safety 0)))
  (if (zerop count)
      (values t #() #() end)
      (let ((starts (make-array count :initial-element nil))
            (ends (make-array count :initial-element nil)))
        (dotimes (i count)
          (let ((start (aref cap-starts i)))
            (when (>= start 0)
              (setf (svref starts i) start
                    (svref ends i) (aref cap-ends i)))))
        (values t starts ends end))))

(defun run-direct-vm-det (vm text start end)
  "Zero-backtrack fast path for DIRECT-VM when HAS-SPLITS-P is NIL."
  (declare (ignorable end)
           (type direct-vm vm) (type simple-string text) (type fixnum start end)
           (optimize (speed 3) (safety 0)))
  (let* ((code (direct-vm-code vm))
         (class-lo (direct-vm-class-lo vm))
         (class-hi (direct-vm-class-hi vm))
         (class-na (direct-vm-class-non-ascii vm))
         (classes (direct-vm-classes vm))
         (cap-count (direct-vm-capture-count vm))
         (cap-starts (make-array 32 :element-type 'fixnum))
         (cap-ends (make-array 32 :element-type 'fixnum))
         (pc 0)
         (pos start))
    (declare (ignorable code class-lo class-hi class-na classes cap-count cap-starts cap-ends pc pos)
             (dynamic-extent cap-starts cap-ends)
             (type (simple-array (unsigned-byte 32) (*)) code)
             (type (simple-array (unsigned-byte 64) (*)) class-lo class-hi)
             (type simple-bit-vector class-na)
             (type simple-vector classes)
             (type fixnum cap-count pc pos))
    (dotimes (i cap-count)
      (setf (aref cap-starts i) -1 (aref cap-ends i) -1))
    (macrolet ((run-loop ()
                 `(loop
                    (let* ((base (ash pc 2))
                           (op (aref code base))
                           (a1 (aref code (the fixnum (+ base 1))))
                           (a2 (aref code (the fixnum (+ base 2))))
                           (a3 (aref code (the fixnum (+ base 3)))))
                      (declare (type fixnum base) (type (unsigned-byte 32) op a1 a2 a3))
                      (case op
                        (#.+vm-match+
                         (return-from run-direct-vm-det
                           (direct-vm-match-result cap-count cap-starts cap-ends pos)))
                        (#.+vm-eos+
                         (if (= pos end) (incf pc) (return-from run-direct-vm-det (values nil nil nil))))
                        (#.+vm-lit+
                         (if (and (< pos end) (= (char-code (char text pos)) a1))
                             (progn (incf pos) (incf pc))
                             (return-from run-direct-vm-det (values nil nil nil))))
                        (#.+vm-atom+
                         (if (and (< pos end) (are-fixed-atom-p a1 (char-code (char text pos))))
                             (progn (incf pos) (incf pc))
                             (return-from run-direct-vm-det (values nil nil nil))))
                        (#.+vm-class+
                         (if (and (< pos end) (direct-vm-class-match a1 (char-code (char text pos)) class-lo class-hi class-na classes))
                             (progn (incf pos) (incf pc))
                             (return-from run-direct-vm-det (values nil nil nil))))
                        (#.+vm-class-exact+
                         (let ((need (+ pos a2)))
                           (declare (type fixnum need))
                           (unless (<= need end) (return-from run-direct-vm-det (values nil nil nil)))
                           (loop for p of-type fixnum from pos below need
                                 unless (direct-vm-class-match a1 (char-code (char text p)) class-lo class-hi class-na classes)
                                   do (return-from run-direct-vm-det (values nil nil nil)))
                           (setf pos need)
                           (incf pc)))
                        (#.+vm-not-char-run+
                         (let ((p pos))
                           (declare (type fixnum p))
                           (if (= a3 1)
                               (loop while (< p end)
                                     for c of-type (unsigned-byte 32) = (char-code (char text p))
                                     while (and (/= c a1) (/= c 10))
                                     do (incf p))
                               (loop while (< p end)
                                     while (/= (char-code (char text p)) a1)
                                     do (incf p)))
                           (if (>= (- p pos) a2)
                               (progn (setf pos p) (incf pc))
                               (return-from run-direct-vm-det (values nil nil nil)))))
                        (#.+vm-class-run+
                         (let ((p pos))
                           (declare (type fixnum p))
                           (loop while (< p end)
                                 while (direct-vm-class-match a1 (char-code (char text p)) class-lo class-hi class-na classes)
                                 do (incf p))
                           (if (>= (- p pos) a2)
                               (progn (setf pos p) (incf pc))
                               (return-from run-direct-vm-det (values nil nil nil)))))
                        (#.+vm-cap-not-char-delim+
                         (let ((p pos)
                               (min-c (logand a3 1))
                               (ex-nl (ash a3 -1)))
                           (declare (type fixnum p min-c ex-nl))
                           (if (= ex-nl 1)
                               (loop while (< p end)
                                     for c of-type (unsigned-byte 32) = (char-code (char text p))
                                     while (and (/= c a2) (/= c 10))
                                     do (incf p))
                               (loop while (< p end)
                                     while (/= (char-code (char text p)) a2)
                                     do (incf p)))
                           (if (and (>= (- p pos) min-c) (< p end) (= (char-code (char text p)) a2))
                               (progn
                                 (setf (aref cap-starts a1) pos
                                       (aref cap-ends a1) p
                                       pos (the fixnum (1+ p)))
                                 (incf pc))
                               (return-from run-direct-vm-det (values nil nil nil)))))
                        (#.+vm-cap-class-delim+
                         (let ((p pos)
                               (min-c (logand a3 1))
                               (delim-c (ash a3 -2)))
                           (declare (type fixnum p min-c) (type (unsigned-byte 32) delim-c))
                           (loop while (< p end)
                                 while (direct-vm-class-match a2 (char-code (char text p)) class-lo class-hi class-na classes)
                                 do (incf p))
                           (if (and (>= (- p pos) min-c) (< p end) (= (char-code (char text p)) delim-c))
                               (progn
                                 (setf (aref cap-starts a1) pos
                                       (aref cap-ends a1) p
                                       pos (the fixnum (1+ p)))
                                 (incf pc))
                               (return-from run-direct-vm-det (values nil nil nil)))))
                        (#.+vm-capture-dot-tail+
                         (direct-vm-exec-capture-dot-tail
                          run-direct-vm-det
                          (return-from run-direct-vm-det (values nil nil nil))))
                        (#.+vm-save-start+
                         (setf (aref cap-starts a1) pos)
                         (incf pc))
                        (#.+vm-save-end+
                         (setf (aref cap-ends a1) pos)
                         (incf pc))
                        (#.+vm-if-char+
                         (if (and (< pos end) (= (char-code (char text pos)) a1))
                             (incf pc)
                             (setf pc a2)))
                        (#.+vm-jump+
                         (setf pc a1))
                        (otherwise (return-from run-direct-vm-det (values nil nil nil))))))))
      (etypecase text
        (simple-base-string (run-loop))
        ((simple-array character (*)) (run-loop))))))

(defun run-direct-vm (vm text start end)
  "Execute VM on TEXT[START, END). Returns (VALUES T STARTS ENDS MATCH-END) on match,
(VALUES NIL NIL NIL) on miss, or (VALUES :FALLBACK NIL NIL) if step/stack budget exceeded."
  (declare (type direct-vm vm) (type simple-string text) (type fixnum start end)
           (optimize (speed 3) (safety 0)))
  (unless (direct-vm-has-splits-p vm)
    (return-from run-direct-vm (run-direct-vm-det vm text start end)))
  (let* ((code (direct-vm-code vm))
         (class-lo (direct-vm-class-lo vm))
         (class-hi (direct-vm-class-hi vm))
         (class-na (direct-vm-class-non-ascii vm))
         (classes (direct-vm-classes vm))
         (cap-count (direct-vm-capture-count vm))
         (bt-pc (make-array 32 :element-type 'fixnum))
         (bt-pos (make-array 32 :element-type 'fixnum))
         (bt-undo (make-array 32 :element-type 'fixnum))
         (undo-slot (make-array 64 :element-type 'fixnum))
         (undo-val (make-array 64 :element-type 'fixnum))
         (cap-starts (make-array 32 :element-type 'fixnum))
         (cap-ends (make-array 32 :element-type 'fixnum))
         (bt-depth 0)
         (undo-depth 0)
         (steps (the fixnum (+ 256 (the fixnum (ash (the fixnum (- end start)) 3)))))
         (pc 0)
         (pos start))
    (declare (ignorable code class-lo class-hi class-na classes cap-count
                        bt-pc bt-pos bt-undo undo-slot undo-val cap-starts cap-ends
                        bt-depth undo-depth steps pc pos)
             (dynamic-extent bt-pc bt-pos bt-undo undo-slot undo-val cap-starts cap-ends)
             (type (simple-array (unsigned-byte 32) (*)) code)
             (type (simple-array (unsigned-byte 64) (*)) class-lo class-hi)
             (type simple-bit-vector class-na)
             (type simple-vector classes)
             (type fixnum cap-count bt-depth undo-depth steps pc pos))
    (dotimes (i cap-count)
      (setf (aref cap-starts i) -1 (aref cap-ends i) -1))
    (macrolet ((run-loop ()
                 `(loop
                    (when (zerop (decf steps))
                      (return-from run-direct-vm (values :fallback nil nil)))
                    (let* ((base (ash pc 2))
                           (op (aref code base))
                           (a1 (aref code (the fixnum (+ base 1))))
                           (a2 (aref code (the fixnum (+ base 2))))
                           (a3 (aref code (the fixnum (+ base 3)))))
                      (declare (type fixnum base) (type (unsigned-byte 32) op a1 a2 a3))
                      (block step
                        (flet ((fail ()
                                 (when (zerop bt-depth)
                                   (return-from run-direct-vm (values nil nil nil)))
                                 (decf bt-depth)
                                 (setf pc (aref bt-pc bt-depth)
                                       pos (aref bt-pos bt-depth))
                                 (let ((target-undo (aref bt-undo bt-depth)))
                                   (declare (type fixnum target-undo))
                                   (loop while (> undo-depth target-undo)
                                         do (decf undo-depth)
                                            (let ((slot (aref undo-slot undo-depth))
                                                  (val (aref undo-val undo-depth)))
                                              (declare (type fixnum slot val))
                                              (if (< slot 32)
                                                  (setf (aref cap-starts slot) val)
                                                  (setf (aref cap-ends (- slot 32)) val)))))
                                 (return-from step)))
                          (declare (inline fail))
                          (case op
                            (#.+vm-match+
                             (return-from run-direct-vm
                               (direct-vm-match-result cap-count cap-starts cap-ends pos)))
                            (#.+vm-eos+
                             (if (= pos end) (incf pc) (fail)))
                            (#.+vm-lit+
                             (if (and (< pos end) (= (char-code (char text pos)) a1))
                                 (progn (incf pos) (incf pc))
                                 (fail)))
                            (#.+vm-atom+
                             (if (and (< pos end) (are-fixed-atom-p a1 (char-code (char text pos))))
                                 (progn (incf pos) (incf pc))
                                 (fail)))
                            (#.+vm-class+
                             (if (and (< pos end) (direct-vm-class-match a1 (char-code (char text pos)) class-lo class-hi class-na classes))
                                 (progn (incf pos) (incf pc))
                                 (fail)))
                            (#.+vm-class-exact+
                             (let ((need (+ pos a2)))
                               (declare (type fixnum need))
                               (if (<= need end)
                                   (let ((ok t))
                                     (loop for p of-type fixnum from pos below need
                                           unless (direct-vm-class-match a1 (char-code (char text p)) class-lo class-hi class-na classes)
                                             do (setf ok nil) (return))
                                     (if ok
                                         (progn (setf pos need) (incf pc))
                                         (fail)))
                                   (fail))))
                            (#.+vm-not-char-run+
                             (let ((p pos))
                               (declare (type fixnum p))
                               (cond
                                 ((= a3 1)
                                  (loop while (< p end)
                                        for c of-type (unsigned-byte 32) = (char-code (char text p))
                                        while (and (/= c a1) (/= c 10))
                                        do (incf p)))
                                 #+(and little-endian 64-bit sb-unicode)
                                 ((and (typep text 'simple-base-string)
                                       (< a1 128) (>= (- end p) 8))
                                  (setf p
                                        (block find-stop
                                          (do-swar-byte-masks
                                              (base mask text p end (swar-broadcast a1) :ascii t)
                                            (return-from find-stop
                                              (the fixnum (+ base (swar-first-lane mask)))))
                                          end)))
                                 (t
                                  (loop while (< p end)
                                        while (/= (char-code (char text p)) a1)
                                        do (incf p))))
                               (if (>= (- p pos) a2)
                                   (progn (setf pos p) (incf pc))
                                   (fail))))
                            (#.+vm-class-run+
                             (let ((p pos))
                               (declare (type fixnum p))
                               (loop while (< p end)
                                     while (direct-vm-class-match a1 (char-code (char text p)) class-lo class-hi class-na classes)
                                     do (incf p))
                               (if (>= (- p pos) a2)
                                   (progn (setf pos p) (incf pc))
                                   (fail))))
                            (#.+vm-cap-not-char-delim+
                             (let ((p pos)
                                   (min-c (logand a3 1))
                                   (ex-nl (ash a3 -1)))
                               (declare (type fixnum p min-c ex-nl))
                               (if (= ex-nl 1)
                                   (loop while (< p end)
                                         for c of-type (unsigned-byte 32) = (char-code (char text p))
                                         while (and (/= c a2) (/= c 10))
                                         do (incf p))
                                   (loop while (< p end)
                                         while (/= (char-code (char text p)) a2)
                                         do (incf p)))
                               (if (and (>= (- p pos) min-c) (< p end) (= (char-code (char text p)) a2))
                                   (progn
                                     (when (plusp bt-depth)
                                       (when (> (+ undo-depth 2) 64)
                                         (return-from run-direct-vm (values :fallback nil nil)))
                                       (setf (aref undo-slot undo-depth) a1
                                             (aref undo-val undo-depth) (aref cap-starts a1)
                                             (aref undo-slot (1+ undo-depth)) (+ a1 32)
                                             (aref undo-val (1+ undo-depth)) (aref cap-ends a1))
                                       (incf undo-depth 2))
                                     (setf (aref cap-starts a1) pos
                                           (aref cap-ends a1) p
                                           pos (the fixnum (1+ p)))
                                     (incf pc))
                                   (fail))))
                            (#.+vm-cap-class-delim+
                             (let ((p pos)
                                   (min-c (logand a3 1))
                                   (delim-c (ash a3 -2)))
                               (declare (type fixnum p min-c) (type (unsigned-byte 32) delim-c))
                               (loop while (< p end)
                                     while (direct-vm-class-match a2 (char-code (char text p)) class-lo class-hi class-na classes)
                                     do (incf p))
                               (if (and (>= (- p pos) min-c) (< p end) (= (char-code (char text p)) delim-c))
                                   (progn
                                     (when (plusp bt-depth)
                                       (when (> (+ undo-depth 2) 64)
                                         (return-from run-direct-vm (values :fallback nil nil)))
                                       (setf (aref undo-slot undo-depth) a1
                                             (aref undo-val undo-depth) (aref cap-starts a1)
                                             (aref undo-slot (1+ undo-depth)) (+ a1 32)
                                             (aref undo-val (1+ undo-depth)) (aref cap-ends a1))
                                       (incf undo-depth 2))
                                     (setf (aref cap-starts a1) pos
                                           (aref cap-ends a1) p
                                           pos (the fixnum (1+ p)))
                                     (incf pc))
                                   (fail))))
                            (#.+vm-lazy-until-char+
                             (let ((p pos) (found -1))
                               (declare (type fixnum p found))
                               (loop while (< p end)
                                     for c of-type (unsigned-byte 32) = (char-code (char text p))
                                     do (when (= c a2) (setf found p) (return))
                                        (unless (are-fixed-atom-p a1 c) (return))
                                        (incf p))
                               (if (>= found 0)
                                   (progn
                                     (when (and (< (1+ found) end) (are-fixed-atom-p a1 a2))
                                       (when (>= bt-depth 32)
                                         (return-from run-direct-vm (values :fallback nil nil)))
                                       (setf (aref bt-pc bt-depth) pc
                                             (aref bt-pos bt-depth) (1+ found)
                                             (aref bt-undo bt-depth) undo-depth)
                                       (incf bt-depth))
                                     (setf pos found pc a3))
                                   (fail))))
                            (#.+vm-capture-dot-tail+
                             (direct-vm-exec-capture-dot-tail run-direct-vm (fail)))
                            (#.+vm-lazy-until-2char+
                             (let ((from pos) (found -1) (lim (1- end))
                                              (probe *are-vector-probe-pair*)
                                              (char-probe *are-vector-probe-char*))
                               (declare (type fixnum from found lim))
                               (cond
                                 ((and (= a1 +are-dot+) probe
                                       (>= (- lim pos) 32)
                                       (typep text 'simple-base-string)
                                       (< a2 128) (< a3 128))
                                  (multiple-value-bind (hit tail)
                                      (funcall (the function probe) text pos lim a2 a3 1 nil nil)
                                    (if hit (setf found hit) (setf from tail))))
                                 ((and (= a1 +are-dot+) char-probe
                                       (>= (- lim pos) 16))
                                  (loop while (< from lim)
                                        for hit = (funcall (the function char-probe) text from lim a2)
                                        while hit
                                        do (when (= (char-code (char text (the fixnum (1+ (the fixnum hit))))) a3)
                                             (setf found (the fixnum hit))
                                             (return))
                                           (setf from (the fixnum (1+ (the fixnum hit))))
                                        finally (setf from lim))))
                               (when (minusp found)
                                 (loop for p of-type fixnum from from below lim
                                       for c of-type (unsigned-byte 32) = (char-code (char text p))
                                       do (when (and (= c a2)
                                                     (= (char-code (char text (the fixnum (1+ p)))) a3))
                                            (setf found p) (return))
                                          (unless (or (= a1 +are-dot+) (are-fixed-atom-p a1 c))
                                            (return))))
                               (if (>= found 0)
                                   (progn
                                     (when (and (< (1+ found) lim) (are-fixed-atom-p a1 a2))
                                       (when (>= bt-depth 32)
                                         (return-from run-direct-vm (values :fallback nil nil)))
                                       (setf (aref bt-pc bt-depth) pc
                                             (aref bt-pos bt-depth) (1+ found)
                                             (aref bt-undo bt-depth) undo-depth)
                                       (incf bt-depth))
                                     (setf pos found pc (1+ pc)))
                                   (fail))))
                            (#.+vm-save-start+
                             (when (plusp bt-depth)
                               (when (>= undo-depth 64)
                                 (return-from run-direct-vm (values :fallback nil nil)))
                               (setf (aref undo-slot undo-depth) a1
                                     (aref undo-val undo-depth) (aref cap-starts a1))
                               (incf undo-depth))
                             (setf (aref cap-starts a1) pos)
                             (incf pc))
                            (#.+vm-save-end+
                             (when (plusp bt-depth)
                               (when (>= undo-depth 64)
                                 (return-from run-direct-vm (values :fallback nil nil)))
                               (setf (aref undo-slot undo-depth) (+ a1 32)
                                     (aref undo-val undo-depth) (aref cap-ends a1))
                               (incf undo-depth))
                             (setf (aref cap-ends a1) pos)
                             (incf pc))
                            (#.+vm-split+
                             (when (>= bt-depth 32)
                               (return-from run-direct-vm (values :fallback nil nil)))
                             (setf (aref bt-pc bt-depth) a2
                                   (aref bt-pos bt-depth) pos
                                   (aref bt-undo bt-depth) undo-depth)
                             (incf bt-depth)
                             (setf pc a1))
                            (#.+vm-if-char+
                             (if (and (< pos end) (= (char-code (char text pos)) a1))
                                 (incf pc)
                                 (setf pc a2)))
                            (#.+vm-jump+
                             (setf pc a1))
                            (otherwise (fail)))))))))
      (etypecase text
        (simple-base-string (run-loop))
        ((simple-array character (*)) (run-loop))))))

(defun compile-captured-fields (nodes)
  ;; This plan covers whole strings of 6 to 32 captured fields separated by
  ;; one ASCII byte.  Each field excludes the separator, so its boundaries
  ;; are fixed.  Reject other shapes and let the ordinary scanner handle them.
  (block fields
    (let ((count (ash (1+ (length nodes)) -1))
          (delimiter (second nodes)))
      (unless (and (oddp (length nodes)) (<= 6 count 32) (typep delimiter '(unsigned-byte 7)))
        (return-from fields nil))
      (let ((accept (make-array 256 :element-type '(unsigned-byte 32) :initial-element 0))
            (checks (make-array count :element-type '(unsigned-byte 8) :fill-pointer 0)))
        (loop for (node sep) on nodes by #'cddr
              for index from 0
              do (unless (and (consp node) (eq (first node) :capture)
                              (or (eql sep delimiter) (= index (1- count))))
                   (return-from fields nil))
                 (let* ((body (are-nfa-unwrap-singleton-sequences (second node)))
                        (repeat (and (consp body) (eq (first body) :repeat)))
                        (class (if repeat (second body) body)))
                   (unless (and (consp class) (eq (first class) :class)
                                (or (not repeat)
                                    (and (<= 0 (third body) 1) (null (fourth body))))
                                (not (direct-vm-class-accepts-code-p class delimiter)))
                     (return-from fields nil))
                   (cond
                     ((second class)
                      (unless (and repeat (eq (second class) :negated)
                                   (eql delimiter (direct-vm-single-excluded-char class)))
                        (return-from fields nil))
                      (when (plusp (third body))
                        (vector-push (logior index #x40) checks)))
                     (t
                      (multiple-value-bind (low high non-ascii has-non-ascii)
                          (direct-vm-class-masks class)
                        (declare (ignore non-ascii))
                        (when has-non-ascii (return-from fields nil))
                        (loop for code below 128
                              when (if (< code 64) (logbitp code low) (logbitp (- code 64) high))
                                do (setf (aref accept code)
                                         (logior (aref accept code) (ash 1 index))))
                        (vector-push (logior index (if repeat
                                                       (if (zerop (third body)) #x80 #xc0)
                                                       #xa0))
                                     checks))))))
        (values delimiter count (coerce checks '(simple-array (unsigned-byte 8) (*))) accept)))))

(declaim (inline run-captured-fields))
(defun run-captured-fields (text start end probe code count checks accept &optional starts ends)
  ;; The probe must find exactly COUNT - 1 separators.  CHECKS encode the
  ;; field width and class tests; ACCEPT maps each byte to its field bits.
  ;; STARTS and ENDS are either both absent or validated output vectors.  Do
  ;; not write them until every field has passed, so a miss leaves them intact.
  (declare (type simple-base-string text) (type fixnum start end count)
           (type function probe) (type (unsigned-byte 8) code)
           (type (simple-array (unsigned-byte 8) (*)) checks)
           (type (simple-array (unsigned-byte 32) (256)) accept)
           (type (or null simple-vector) starts ends)
           (optimize (speed 3) (safety 0)))
  (let ((delimiters (make-array 32 :element-type 'fixnum))
        (last (1- count)))
    (declare (dynamic-extent delimiters) (type fixnum last))
    (when (and (>= (- end start) last)
               (eql last (funcall probe text start end code delimiters last)))
      (setf (aref delimiters last) end)
      (loop for check of-type (unsigned-byte 8) across checks
            for index of-type fixnum = (logand check 31)
            for from of-type fixnum = (if (zerop index) start (the fixnum (1+ (aref delimiters (the fixnum (1- index))))))
            for to of-type fixnum = (aref delimiters index)
            do (cond
                 ((logbitp 5 check)
                  (unless (and (= to (the fixnum (1+ from)))
                               (logtest (the (unsigned-byte 32) (ash 1 index))
                                        (aref accept (char-code (char text from)))))
                    (return-from run-captured-fields nil)))
                 ((= from to)
                  (when (logbitp 6 check)
                    (return-from run-captured-fields nil)))
                 ((logbitp 7 check)
                  (let ((bit (ash 1 index)))
                    (declare (type (unsigned-byte 32) bit))
                    (loop for p of-type fixnum from from below to
                          unless (logtest bit (aref accept (char-code (char text p))))
                            do (return-from run-captured-fields nil))))))
      (let ((output-starts (or starts (make-array count)))
            (output-ends (or ends (make-array count))))
        (loop with from of-type fixnum = start
              for i of-type fixnum below count
              for to of-type fixnum = (aref delimiters i)
              do (setf (svref output-starts i) from
                       (svref output-ends i) to
                       from (the fixnum (1+ to))))
        (if starts
            (values start end count)
            (values start end output-starts output-ends))))))

(declaim (inline check-scan-output))

(defun check-scan-output (starts ends count)
  (declare (type fixnum count))
  (unless (simple-vector-p starts)
    (error 'type-error :datum starts :expected-type 'simple-vector))
  (unless (simple-vector-p ends)
    (error 'type-error :datum ends :expected-type 'simple-vector))
  (when (eq starts ends)
    (error "Capture starts and ends must use distinct vectors."))
  (unless (and (>= (length starts) count) (>= (length ends) count))
    (error "Capture output vectors must have room for ~D groups." count)))

(defun copy-scan-captures (scanner text start end count starts ends)
  (multiple-value-bind (first last capture-starts capture-ends)
      (funcall scanner text start end)
    (when first
      (replace starts capture-starts :end1 count)
      (replace ends capture-ends :end1 count)
      (values first last count))))

(defun make-captured-fields-scanner (separator count checks accept fallback &optional into-p)
  ;; The vector probe requires a simple byte string and valid bounds.  Other
  ;; inputs use the regular scanner, copying captures only after a match.
  (declare (type (unsigned-byte 8) separator) (type fixnum count)
           (type (simple-array (unsigned-byte 8) (*)) checks)
           (type (simple-array (unsigned-byte 32) (256)) accept)
           (type function fallback)
           (optimize (speed 3)))
  (let ((required 0) (single 0) (classes 0))
    ;; A singleton also requires a nonempty field, as do + repetitions.
    (loop for check across checks
          for bit = (ash 1 (logand check 31))
          do (when (logtest #x60 check) (setf required (logior required bit)))
             (when (logbitp 5 check) (setf single (logior single bit)))
             (when (logbitp 7 check) (setf classes (logior classes bit))))
    (flet ((run (text start end starts ends)
             (declare (type (or null simple-vector) starts ends))
             (let ((probe *are-vector-collect-char*)
                   (short *are-vector-scan-short-fields*))
               (cond
                 ((not (and probe (typep text 'simple-base-string)
                            (typep start 'fixnum) (typep end 'fixnum)
                            (<= 0 start end (length text))))
                  (if starts
                      (copy-scan-captures fallback text start end count starts ends)
                      (funcall fallback text start end)))
                 ((and short (<= 32 (- end start) 63))
                  (if starts
                      (funcall short text start end separator count required single classes accept
                               starts ends)
                      (funcall short text start end separator count required single classes accept)))
                 (t
                  (run-captured-fields text start end probe separator count checks accept
                                       starts ends))))))
      (declare (inline run))
      (values (lambda (text start end) (run text start end nil nil))
              (when into-p
                (lambda (text start end starts ends)
                  (check-scan-output starts ends count)
                  (run text start end starts ends)))))))

(defun make-lazy-scan-fallback (build)
  ;; Publish the fallback once, after it is fully built, for concurrent scans.
  (let ((scanner nil)
        (lock (sb-thread:make-mutex :name "pg-are-scan-fallback")))
    (lambda (text start end)
      (let ((ready scanner))
        (sb-thread:barrier (:read))
        (unless ready
          (sb-thread:with-mutex (lock)
            (setf ready scanner)
            (unless ready
              (setf ready (funcall build))
              (sb-thread:barrier (:write))
              (setf scanner ready))))
        (funcall ready text start end)))))

(defun make-anchored-vm-scanner (vm start-probe tree count source)
  (let ((min-width (direct-vm-min-width vm))
        (fallback (make-lazy-scan-fallback
                   (lambda ()
                     (let ((whole (scan-program (if (zerop count)
                                                    tree
                                                    (select-capture-in-tree tree 0))
                                                nil nil source)))
                       (make-scan-function whole
                                           (loop for index from 1 to count
                                                 collect (scan-capture-plan tree index nil nil source))
                                           source))))))
    (lambda (text start end)
      (declare (optimize (speed 3)))
      (check-type text string)
      (unless (<= 0 start end (length text))
        (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
      (locally (declare (type fixnum start end))
        (when (>= (- end start) min-width)
          (let* ((simple (simple-string-p text))
                 (subject (if simple text (scan-subject text start end)))
                 (offset (if simple 0 start))
                 (from (- start offset))
                 (to (- end offset)))
            (when (or (not start-probe) (are-start-probe-p start-probe subject from to))
              (multiple-value-bind (status starts ends match-end)
                  (run-direct-vm vm subject from to)
                (cond
                  ((eq status t)
                   ;; Convert capture offsets back to the original text after a slice copy.
                   (when (plusp offset)
                     (dotimes (i (length starts))
                       (when (svref starts i)
                         (incf (svref starts i) offset)
                         (incf (svref ends i) offset))))
                   (values start (+ offset match-end) starts ends))
                  ((eq status :fallback)
                   (funcall fallback text start end)))))))))))

(defun scan-try-anchored-direct (resolved fold lookarounds newline-anchor count source into-p)
  "Compile an anchored direct scanner when the VM can select the complete match."
  (when (and (not fold) (null lookarounds) (not newline-anchor) (<= count 32))
    (let ((tree (are-nfa-unwrap-singleton-sequences resolved)))
      (when (and (consp tree) (eq (first tree) :sequence) (eq (second tree) :bos) (cddr tree))
        (let* ((require-eos (eq (car (last tree)) :eos))
               (middle (if require-eos (butlast (cddr tree)) (cddr tree)))
               (vm (compile-direct-vm middle count require-eos)))
          ;; A prefix can stop before END only when the VM has one possible path.
          (when (and vm (or require-eos (not (direct-vm-has-splits-p vm))))
            (let ((scanner (make-anchored-vm-scanner vm (are-compile-start-probe tree nil)
                                                     resolved count source)))
              (multiple-value-bind (separator field-count checks accept)
                  (when require-eos (compile-captured-fields middle))
                (if separator
                    (make-captured-fields-scanner separator field-count checks accept scanner into-p)
                    scanner)))))))))

(defun make-direct-capture-scan-function (whole vm resolved fold count source min-width
                                          req-lit req-lit-fold req-char0 req-delta req-char1)
  "Scanner using WHOLE for match span selection and VM for single-pass capture dissection,
with a thread-safe lazy NFA capture fallback if VM exceeds its step/backtrack budget."
  (declare (optimize (speed 3)))
  (let ((whole-slice-safe (scan-whole-slice-safe-p whole))
        (start-probe (when (are-nfa-p whole) (are-nfa-start-probe whole)))
        (req-first (when (and req-lit req-lit-fold (plusp (length req-lit)))
                     (let ((char (char req-lit 0)))
                       (when (and (typep char 'base-char)
                                  (not (<= 97 (logior 32 (char-code char)) 122)))
                         char))))
        (minimum-width (max min-width
                            (if (are-wide-nfa-p whole) (are-wide-nfa-minimum-width whole) 0)))
        (fallback (make-lazy-scan-fallback
                   (lambda ()
                     (make-scan-function whole
                                         (loop for index from 1 to count
                                               collect (scan-capture-plan resolved index fold nil source))
                                         source min-width req-lit req-lit-fold
                                         req-char0 req-delta req-char1)))))
    (lambda (text start end)
      (block hit
        (check-type text string)
        (unless (<= 0 start end (length text))
          (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
        (when (and (>= (- end start) minimum-width)
                   (or (not start-probe) (not (simple-string-p text))
                       (are-start-probe-p start-probe text start end)))
          (let* ((direct (and whole-slice-safe (simple-string-p text)))
                 (subject (unless direct (scan-subject text start end))))
            (when (and direct req-lit)
              (let ((candidate (cond ((not req-first) start)
                                     ((typep text 'simple-base-string)
                                      (are-byte-position req-first text start end))
                                     (t (position req-first text :start start :end end)))))
                (unless (and candidate
                             (scan-prefilter-find-folded-literal text candidate end req-lit req-lit-fold))
                  (return-from hit nil))))
            (when (and direct (not req-lit) req-char0
                       (not (scan-prefilter-find-char-pair text start end req-char0 req-delta req-char1)))
              (return-from hit nil))
            (let ((origins (make-array +are-nfa-states+ :element-type 'fixnum))
                  (next-origins (make-array +are-nfa-states+ :element-type 'fixnum))
                  (span (make-array 2 :element-type '(unsigned-byte #.sb-vm:n-word-bits))))
              (declare (dynamic-extent origins next-origins span))
              (multiple-value-bind (match-start match-end)
                  (if direct
                      (run-scan-whole-slice whole text start end origins next-origins)
                      (multiple-value-bind (found handled) (run-scan-program whole subject span)
                        (unless handled (error 'unsupported-pattern :pattern source))
                        (when found (values (+ start (aref span 0)) (+ start (aref span 1))))))
                (when match-start
                  (let* ((subj (or subject text))
                         (offset (if direct 0 start)))
                    (multiple-value-bind (status starts ends)
                        (run-direct-vm vm subj (- match-start offset) (- match-end offset))
                      (cond
                        ((eq status t)
                         (when (plusp offset)
                           (dotimes (i (length starts))
                             (when (svref starts i)
                               (incf (svref starts i) offset)
                               (incf (svref ends i) offset))))
                         (values match-start match-end starts ends))
                        (t
                         (funcall fallback text start end))))))))))))))

(defun scan-try-range-repeat (resolved fold lookarounds count)
  "Recognize a bare bounded/unbounded greedy repeat of a single ASCII range
(or [A-Za-z]), such as [A-Za-z]{8,13}, and return a SIMD-accelerated scanner."
  (when (and (zerop count) (null lookarounds))
    (let ((node (are-nfa-unwrap-singleton-sequences resolved)))
      (when (and (consp node) (eq (first node) :repeat))
        (destructuring-bind (body min max pref) (rest node)
          (when (and (integerp min) (>= min 2)
                     (or (null max) (>= max min))
                     (not (eq pref :shorter))
                     (consp body) (eq (first body) :class) (null (second body)))
            (let* ((ranges (third body))
                   (lo nil) (hi nil) (fold-p nil))
              (cond
                ((and (simple-vector-p ranges) (= (length ranges) 1))
                 (let ((r (svref ranges 0)))
                   (when (<= 0 (car r) (cdr r) 127)
                     (cond
                       ((not fold) (setf lo (car r) hi (cdr r) fold-p nil))
                       ((<= 97 (car r) (cdr r) 122) (setf lo (car r) hi (cdr r) fold-p t))
                       ((<= 65 (car r) (cdr r) 90) (setf lo (+ (car r) 32) hi (+ (cdr r) 32) fold-p t))))))
                ((and (simple-vector-p ranges) (= (length ranges) 2))
                 (let* ((r0 (svref ranges 0))
                        (r1 (svref ranges 1))
                        (a0 (car r0)) (b0 (cdr r0))
                        (a1 (car r1)) (b1 (cdr r1)))
                   (when (and (<= 65 a0 b0 90) (= a1 (+ a0 32)) (= b1 (+ b0 32)))
                     (setf lo a1 hi b1 fold-p t))
                   (when (and (<= 65 a1 b1 90) (= a0 (+ a1 32)) (= b0 (+ b1 32)))
                     (setf lo a0 hi b0 fold-p t)))))
              (when lo
                (let ((min-len (the fixnum min))
                      (max-len (when max (the fixnum max)))
                      (rlo (the (integer 0 127) lo))
                      (rhi (the (integer 0 127) hi)))
                  (declare (type (or null fixnum) max-len))
                  (lambda (text start end)
                    (declare (type fixnum start end) (optimize (speed 3)))
                    (check-type text string)
                    (unless (<= 0 start end (length text))
                      (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
                    (when (>= (- end start) min-len)
                      (let* ((simple (simple-string-p text))
                             (subject (if simple text (scan-subject text start end)))
                             (offset (if simple 0 start))
                             (s-start (- start offset))
                             (s-end (- end offset))
                             (probe *are-vector-probe-run*))
                        (declare (type simple-string subject) (type fixnum offset s-start s-end))
                        (flet ((extend (hit)
                                 (declare (type fixnum hit))
                                 (let ((limit (if max-len
                                                  (min s-end (the fixnum (+ hit (the fixnum max-len))))
                                                  s-end))
                                       (p (the fixnum (+ hit min-len))))
                                   (declare (type fixnum limit p))
                                   (macrolet ((ext-loop ()
                                                `(loop while (< p limit)
                                                       for c of-type (unsigned-byte 32) =
                                                                                        (let ((cc (char-code (char subject p))))
                                                                                          (if fold-p (logior cc 32) cc))
                                                       while (<= rlo c rhi)
                                                       do (incf p))))
                                     (etypecase subject
                                       (simple-base-string (ext-loop))
                                       ((simple-array character (*)) (ext-loop))))
                                   (values (the fixnum (+ offset hit)) (the fixnum (+ offset p)) #() #()))))
                          (if (and probe (>= (- s-end s-start) 32))
                              (multiple-value-bind (hit rest run)
                                  (funcall (the function probe) subject s-start s-end rlo rhi min-len fold-p)
                                (if hit
                                    (extend (the fixnum hit))
                                    (let ((cur-run (the fixnum run))
                                          (p (the fixnum rest)))
                                      (declare (type fixnum cur-run p))
                                      (loop while (< p s-end)
                                            for c of-type (unsigned-byte 32) =
                                                                             (let ((cc (char-code (char subject p))))
                                                                               (if fold-p (logior cc 32) cc))
                                            do (if (<= rlo c rhi)
                                                   (progn
                                                     (incf cur-run)
                                                     (when (= cur-run min-len)
                                                       (return (extend (the fixnum (1+ (- p min-len)))))))
                                                   (setf cur-run 0))
                                               (incf p)))))
                              (let ((cur-run 0))
                                (declare (type fixnum cur-run))
                                (loop for p of-type fixnum from s-start below s-end
                                      for c of-type (unsigned-byte 32) =
                                                                       (let ((cc (char-code (char subject p))))
                                                                         (if fold-p (logior cc 32) cc))
                                      do (if (<= rlo c rhi)
                                             (progn
                                               (incf cur-run)
                                               (when (= cur-run min-len)
                                                 (return (extend (the fixnum (1+ (- p min-len)))))))
                                             (setf cur-run 0))))))))))))))))))

(defun scan-class-single-ascii-range (node)
  "If NODE is (:CLASS NIL #((lo . hi))) with 0 <= lo <= hi <= 127, return (VALUES lo hi)."
  (when (and (consp node) (eq (first node) :class) (null (second node)))
    (let ((ranges (third node)))
      (when (and (simple-vector-p ranges) (= (length ranges) 1))
        (let ((r (svref ranges 0)))
          (when (<= 0 (car r) (cdr r) 127)
            (values (car r) (cdr r))))))))

(defun scan-try-group-repeat (resolved fold lookarounds count)
  "Recognize (?:[lo0-hi0][lo1-hi1]+<atom>*){min,max} (disjoint classes, greedy, 0 captures)
such as (?:[A-Z][a-z]+\\s*){10,100}, and return an AVX2-prefiltered linear-time scanner."
  (when (and (zerop count) (not fold) (null lookarounds))
    (let ((node (are-nfa-unwrap-singleton-sequences resolved)))
      (when (and (consp node) (eq (first node) :repeat))
        (destructuring-bind (body min max pref) (rest node)
          (let ((inner (are-nfa-unwrap-singleton-sequences body)))
            (when (and (integerp min) (>= min 2)
                       (or (null max) (>= max min))
                       (not (eq pref :shorter))
                       (consp inner) (eq (first inner) :sequence)
                       (= (length (rest inner)) 3))
              (destructuring-bind (e0 e1 e2) (rest inner)
                (multiple-value-bind (lo0 hi0) (scan-class-single-ascii-range e0)
                  (when (and lo0
                             (consp e1) (eq (first e1) :repeat)
                             (eql (third e1) 1) (null (fourth e1)) (not (eq (fifth e1) :shorter))
                             (consp e2) (eq (first e2) :repeat)
                             (eql (third e2) 0) (null (fourth e2)) (not (eq (fifth e2) :shorter))
                             (typep (second e2) '(unsigned-byte 32)) (>= (second e2) +are-dot+))
                    (multiple-value-bind (lo1 hi1) (scan-class-single-ascii-range (second e1))
                      (let ((atom2 (the (unsigned-byte 32) (second e2))))
                        (when (and lo1
                                   ;; Ensure e0, e1, e2 are pairwise disjoint so greedy matching
                                   ;; never needs backtracking and failed runs can be skipped.
                                   (or (< hi0 lo1) (< hi1 lo0))
                                   (loop for c from lo0 to hi0 never (are-fixed-atom-p atom2 c))
                                   (loop for c from lo1 to hi1 never (are-fixed-atom-p atom2 c)))
                          (let ((min-reps (the fixnum min))
                                (max-reps (if max (the fixnum max) most-positive-fixnum))
                                (min-w (the fixnum (* 2 min)))
                                (r0-lo (the (unsigned-byte 32) lo0))
                                (r0-hi (the (unsigned-byte 32) hi0))
                                (r1-lo (the (unsigned-byte 32) lo1))
                                (r1-hi (the (unsigned-byte 32) hi1)))
                            (declare (ignorable min-reps max-reps r0-lo r0-hi r1-lo r1-hi))
                            (lambda (text start end)
                              (declare (type fixnum start end) (optimize (speed 3)))
                              (check-type text string)
                              (unless (<= 0 start end (length text))
                                (error "Invalid scan bounds [~a, ~a) for a string of length ~a." start end (length text)))
                              (when (>= (- end start) min-w)
                                (let* ((simple (simple-string-p text))
                                       (subject (if simple text (scan-subject text start end)))
                                       (offset (if simple 0 start))
                                       (s-start (- start offset))
                                       (s-end (- end offset))
                                       (limit (1+ (- s-end min-w))))
                                  (declare (ignorable s-start limit)
                                           (type simple-string subject) (type fixnum offset s-start s-end limit))
                                  (macrolet ((run-scan ()
                                               `(let ((pos s-start))
                                                  (declare (type fixnum pos))
                                                  (loop while (< pos limit)
                                                        do (let ((hit (are-seek-range subject pos limit r0-lo r0-hi nil nil)))
                                                             (unless hit (return nil))
                                                             (let ((p (the fixnum hit)))
                                                               (declare (type fixnum p))
                                                               ;; Quick check on second char before starting rep loop.
                                                               (let ((c1 (char-code (char subject (the fixnum (1+ p))))))
                                                                 (if (<= r1-lo c1 r1-hi)
                                                                     (let ((cur p)
                                                                           (reps 0))
                                                                       (declare (type fixnum cur reps))
                                                                       (loop while (and (< reps max-reps) (< (1+ cur) s-end))
                                                                             for a of-type (unsigned-byte 32) = (char-code (char subject cur))
                                                                             while (<= r0-lo a r0-hi)
                                                                             for b of-type (unsigned-byte 32) = (char-code (char subject (the fixnum (1+ cur))))
                                                                             while (<= r1-lo b r1-hi)
                                                                             do (incf cur 2)
                                                                                (loop while (< cur s-end)
                                                                                      for ch of-type (unsigned-byte 32) = (char-code (char subject cur))
                                                                                      while (<= r1-lo ch r1-hi)
                                                                                      do (incf cur))
                                                                                (loop while (< cur s-end)
                                                                                      for ch of-type (unsigned-byte 32) = (char-code (char subject cur))
                                                                                      while (are-fixed-atom-p atom2 ch)
                                                                                      do (incf cur))
                                                                                (incf reps))
                                                                       (if (>= reps min-reps)
                                                                           (return (values (the fixnum (+ offset p)) (the fixnum (+ offset cur)) #() #()))
                                                                           (setf pos (max (1+ p) cur))))
                                                                     (setf pos (1+ p))))))))))
                                    (etypecase subject
                                      (simple-base-string (run-scan))
                                      ((simple-array character (*)) (run-scan)))))))))))))))))))))

(defun compile-scanner (regex into-p &key case-insensitive-mode multi-line-mode single-line-mode
                                       extended-mode destructive)
  (declare (ignore destructive))
  (check-type regex string)
  (let* ((source (coerce (copy-seq regex) 'simple-string))
         (literal (compile-literal-program source case-insensitive-mode (not single-line-mode)
                                           multi-line-mode extended-mode)))
    (when literal (return-from compile-scanner (values (make-literal-scan-function literal) 0)))
    (multiple-value-bind (start syntax fold newline-stop newline-anchor expanded)
        (are-prefix source case-insensitive-mode (not single-line-mode) multi-line-mode extended-mode)
      (when (and (eq syntax :advanced) (not expanded))
        (let ((choices (build-literal-choices source start fold)))
          (when choices
            (return-from compile-scanner (values (make-literal-choices-scanner choices) 0)))))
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
            (let ((delimited (unless fold (are-build-delimited-runs resolved)))
                  (direct-into nil))
              (values
               (if delimited
                   (make-delimited-scan-function delimited)
                   (or (scan-try-range-repeat resolved fold lookarounds count)
                       (scan-try-group-repeat resolved fold lookarounds count)
                       (multiple-value-bind (scanner into)
                           (scan-try-anchored-direct resolved fold lookarounds newline-anchor
                                                     count source into-p)
                         (setf direct-into into)
                         scanner)
                       (let* ((whole
                                (or (when (zerop count)
                                      (are-compile-fixed-program source case-insensitive-mode (not single-line-mode)
                                                                 multi-line-mode extended-mode))
                                    (scan-program (if (zerop count) resolved (select-capture-in-tree resolved 0))
                                                  fold lookarounds source)))
                              (min-width (scan-tree-minimum-width resolved)))
                         (multiple-value-bind (req-lit req-lit-fold)
                             (unless fold (scan-tree-required-folded-literal resolved))
                           (multiple-value-bind (req-c0 req-d req-c1)
                               (unless req-lit (scan-tree-required-char-pair resolved fold))
                             (or (scan-branch-captures resolved fold whole)
                                 (when (plusp count)
                                   ;; If every capture is a fixed trim from the whole span, skip VM/NFA plans.
                                   (let ((trims
                                           (loop for index from 1 to count
                                                 for selected = (select-capture-in-tree resolved index)
                                                 collect (multiple-value-bind (pre suf) (are-nfa-capture-trim selected)
                                                           (if (and (typep pre 'fixnum) (typep suf 'fixnum))
                                                               (cons pre suf)
                                                               (return nil))))))
                                     (when trims
                                       (make-scan-function whole trims source min-width req-lit req-lit-fold
                                                           req-c0 req-d req-c1))))
                                 (let ((direct-cap-vm
                                         (when (and (plusp count) (not fold) (null lookarounds)
                                                    (not newline-anchor) (<= count 32))
                                           (compile-direct-vm (list resolved) count t))))
                                   (when direct-cap-vm
                                     (make-direct-capture-scan-function
                                      whole direct-cap-vm resolved fold count source min-width
                                      req-lit req-lit-fold req-c0 req-d req-c1)))
                                 (if (and (are-wide-nfa-p whole) (> count 1) (null lookarounds)
                                          ;; Only defer capture plan compilation when every capture is
                                          ;; structurally guaranteed to compile via trim or wide capture-plan,
                                          ;; preserving create-scanner's compile-time unsupported-pattern contract.
                                          (loop for index from 1 to count
                                                for selected = (select-capture-in-tree resolved index)
                                                always (or (multiple-value-bind (pre suf) (are-nfa-capture-trim selected)
                                                             (and (typep pre 'fixnum) (typep suf 'fixnum)))
                                                           (are-capture-plan-supported-p selected))))
                                     (make-scan-function
                                      whole nil source min-width req-lit req-lit-fold req-c0 req-d req-c1
                                      (lambda ()
                                        (loop for index from 1 to count
                                              collect (scan-capture-plan resolved index fold nil source)))
                                      count)
                                     (make-scan-function
                                      whole
                                      (loop for index from 1 to count
                                            collect (scan-capture-plan resolved index fold lookarounds source))
                                      source min-width req-lit req-lit-fold req-c0 req-d req-c1))))))))
               count direct-into))))))))

(defun create-scanner (regex &rest options)
  "Compile REGEX into a reusable CL-PPCRE-compatible scanner function following
PostgreSQL ARE (C-collation) semantics.
CASE-INSENSITIVE-MODE enables ASCII case folding; MULTI-LINE-MODE makes ^ and $
match at newlines; SINGLE-LINE-MODE lets . match newlines; EXTENDED-MODE ignores
unescaped whitespace and # comments outside bracket expressions. DESTRUCTIVE is
accepted for CL-PPCRE call-site compatibility and ignored.
Signals INVALID-PATTERN on syntax errors or UNSUPPORTED-PATTERN when REGEX
exceeds pg-are's supported capture/dissection subset."
  (nth-value 0 (apply #'compile-scanner regex nil options)))

(defun create-scanner-into (regex &rest options)
  "Compile REGEX for SCAN-INTO. Accept the same options as CREATE-SCANNER."
  (multiple-value-bind (scanner count direct) (apply #'compile-scanner regex t options)
    (or direct
        (lambda (text start end starts ends)
          (check-scan-output starts ends count)
          (copy-scan-captures scanner text start end count starts ends)))))

(declaim (inline scan-into))

(defun scan-into (regex target-string starts ends &key (start 0) (end (length target-string)))
  "Scan with REGEX or a function from CREATE-SCANNER-INTO.
STARTS and ENDS are distinct, caller-owned simple vectors with room for
each capture. On a hit, write absolute offsets or NIL for non-participating
groups in capture order. Return the whole-match start, end and capture count.
On a miss return NIL and leave both vectors untouched. Entries beyond the
capture count are preserved. Callers must use separate vectors for
concurrent scans."
  (check-type start (integer 0))
  (check-type end (integer 0))
  (funcall (etypecase regex
             (string (create-scanner-into regex))
             (function regex))
           target-string start end starts ends))

(declaim (inline scan)
         (ftype (function ((or function string) string &key (:start integer) (:end integer))
                          (values (or null fixnum) &optional (or null fixnum)
                                  (or null simple-vector) (or null simple-vector)))
                scan))
(defun scan (regex target-string &key (start 0) (end (length target-string)))
  "Search TARGET-STRING within [START, END) using REGEX (a string or a scanner
function from CREATE-SCANNER). The slice [START, END) is treated as the complete
subject for anchors and assertions, while returned offsets are relative to
TARGET-STRING. Returns (VALUES MATCH-START MATCH-END REG-STARTS REG-ENDS) on a
match (with NIL entries for non-participating captures), or NIL on a miss."
  (declare (optimize (speed 3)))
  (check-type start (integer 0))
  (check-type end (integer 0))
  (funcall (the function
                (etypecase regex
                  (string (create-scanner regex))
                  (function regex)))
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
