(in-package #:pg)

;; Installation moves old top-level entries to quarantine, then moves incoming
;; top-level entries into the root. Nested rows remain part of their directory.
(defun physical-reseed-install-top-rows (plan)
  (remove-if (lambda (row) (find #\/ (first row))) (getf plan :new)))

;; Describe the exact names expected after PREFIX moves. The root keeps its lock,
;; attempt and install journal throughout movement.
(defun physical-reseed-install-prefix-names (plan prefix)
  (let* ((old (getf plan :old)) (top (physical-reseed-install-top-rows plan))
                                (old-count (length old)) (old-moves (min prefix old-count))
                                (new-moves (max 0 (- prefix old-count))))
    (unless (typep prefix `(integer 0 ,(+ old-count (length top))))
      (error "invalid reseed namespace prefix"))
    (flet ((names (rows) (mapcar #'first rows)))
      (list :root
            (sort (append (list ".pg_lisp.lock" "physical-reseed.attempt" "physical-reseed.install")
                          (names (nthcdr old-moves old)) (names (subseq top 0 new-moves))) #'string<)
            :incoming
            (sort (append (list ".pg_lisp.lock" "physical-reseed.install") (names (nthcdr new-moves top))) #'string<)
            :quarantine
            (sort (append (list ".pg_lisp.lock" "physical-reseed.install") (names (subseq old 0 old-moves))) #'string<)))))

;; Bound enumeration before comparing the complete directory inventory.
(defun physical-reseed-install-directory-names (fd)
  (sort (directory-entry-names (physical-image-fd-path fd) :follow-symlinks t
                                                           :maximum-entries 100003 :maximum-name-bytes (+ 16777216 256)) #'string<))

;; Capture all three inventories for comparison with a single move prefix.
(defun physical-reseed-install-namespace-names (root-fd incoming-fd quarantine-fd)
  (list :root (physical-reseed-install-directory-names root-fd)
        :incoming (physical-reseed-install-directory-names incoming-fd)
        :quarantine (physical-reseed-install-directory-names quarantine-fd)))

;; A rename can change ctime. Other recorded metadata must still match.
(defun physical-reseed-install-namespace-row-matches-p (expected current renamed)
  (and (equal (subseq expected 0 8) (subseq current 0 8))
       (or renamed (= (ninth expected) (ninth current)))))

;; Old entries are opaque and are tracked by name. A moved hard link can change
;; the shared inode ctime of another name, including one still in the root.
(defun physical-reseed-install-namespace-old-rows (plan prefix root-fd quarantine-fd mount)
  (let ((moved (make-hash-table :test #'equal)) (old (getf plan :old)))
    (loop for row in old for ordinal from 1 while (<= ordinal prefix)
          do (setf (gethash (subseq row 1 3) moved) t))
    (loop for row in old for ordinal from 1
          for current = (physical-reseed-install-old-observe
                         (if (<= ordinal prefix) quarantine-fd root-fd) (first row) mount)
          do (unless (physical-reseed-install-namespace-row-matches-p
                      row current (gethash (subseq row 1 3) moved))
               (error "reseed old namespace metadata differs from its move prefix"))
          collect current)))

(defun reseed-open-child-directory (parent name message owned)
  "Add a single descriptor to OWNED with interrupts masked by the caller.
Allocate the list cells first. Once openat succeeds, registration cannot
fail for lack of memory."
  (let* ((next (acons name nil owned))
         (fd (physical-image-openat parent name
                                    (logior sb-posix:o-rdonly sb-posix:o-directory
                                            sb-posix:o-nofollow +postmaster-o-cloexec+) 0)))
    (when (minusp fd) (error "~a" message))
    (setf (cdar next) fd)
    next))

(defmacro with-reseed-directories ((open-child &optional (active (gensym "ACTIVE"))) &body body)
  "OPEN-CHILD lends a descriptor to BODY. Keep ownership separate from
the caller's mutable observation lists. Revoke ACTIVE before the first
close, including on a nonlocal exit. An ordinary close error is reported
only after a successful body, once all siblings have been drained."
  (let ((owned (gensym "OWNED")) (complete (gensym "COMPLETE")))
    `(let ((,owned nil) (,complete nil) (,active t))
       (flet ((,open-child (parent name message)
                (unless ,active (error "reseed directory scope has ended"))
                (sb-sys:without-interrupts
                  (setf ,owned (reseed-open-child-directory parent name message ,owned))
                  (cdar ,owned))))
         (sb-sys:without-interrupts
           (unwind-protect
                (multiple-value-prog1
                    (sb-sys:with-local-interrupts ,@body)
                  (setf ,complete t))
             (setf ,active nil)
             (let ((failure (physical-image-drain-descriptors ,owned nil)))
               (when (and ,complete failure) (error failure)))))))))

;; Hold the three incoming data directories while resolving nested names. The
;; closures are valid only during FUNCTION and check each named descriptor binding
;; and child inventory before and after the caller uses them.
(defun call-with-physical-reseed-install-new-directories (root-fd incoming-fd plan prefix mount function)
  (let ((ordinals (make-hash-table :test #'equal)) (children nil))
    (loop for row in (physical-reseed-install-top-rows plan)
          for ordinal from (1+ (length (getf plan :old)))
          do (setf (gethash (first row) ordinals) ordinal))
    (with-reseed-directories (open-child active)
      (labels ((top-parent (name)
                 (let ((ordinal (gethash name ordinals)))
                   (unless ordinal (error "unknown reseed incoming top-level name"))
                   (values (if (<= ordinal prefix) root-fd incoming-fd) (<= ordinal prefix))))
               (resolve (name)
                 (unless active (error "reseed new-directory scope has ended"))
                 (let ((slash (position #\/ name)))
                   (if slash
                       (let ((child (assoc (subseq name 0 slash) children :test #'equal)))
                         (unless child (error "unknown reseed incoming child directory"))
                         (values (cdr child) (subseq name (1+ slash)) nil))
                       (multiple-value-bind (parent renamed) (top-parent name)
                         (values parent name renamed)))))
               (check ()
                 (unless active (error "reseed new-directory scope has ended"))
                 (dolist (entry children)
                   (let* ((name (car entry)) (fd (cdr entry))
                                             (expected (assoc name (getf plan :new) :test #'equal)))
                     (multiple-value-bind (parent renamed) (top-parent name)
                       (let ((current (physical-reseed-install-old-observe parent name mount)))
                         (unless (and (physical-reseed-install-namespace-row-matches-p expected current renamed)
                                      (equal (physical-reseed-install-row-file-facts current)
                                             (physical-reseed-file-facts (physical-image-check-directory fd)))
                                      (= mount (physical-adoption-install-mount-id nil :directory-fd fd)))
                           (error "reseed new directory lost its named descriptor binding"))))
                     (let ((expected-names
                             (loop for row in (getf plan :new) for path = (first row)
                                   for slash = (position #\/ path)
                                   when (and slash (string= name path :end2 slash))
                                     collect (subseq path (1+ slash)))))
                       (unless (equal (sort expected-names #'string<) (physical-reseed-install-directory-names fd))
                         (error "reseed new child directory inventory differs")))))))
        (dolist (name '("base" "global" "pg_wal"))
          (push (cons name (open-child (top-parent name) name "cannot open reseed new child directory"))
                children))
        (check)
        (multiple-value-prog1 (funcall function #'resolve #'check)
          (check))))))

;; Recheck every incoming file's contents and metadata at this boundary. Only a
;; moved top-level entry gets the rename-aware ctime comparison.
(defun physical-reseed-install-namespace-new-rows (plan mount resolve)
  (loop for row in (getf plan :new)
        collect
        (multiple-value-bind (parent leaf renamed) (funcall resolve (first row))
          (let ((current
                  (if (sb-posix:s-isdir (fourth row))
                      (append (physical-reseed-install-old-observe parent leaf mount) (list nil))
                      (physical-reseed-install-file-row-at
                       parent leaf (first row) (seventh row) (tenth row) mount nil))))
            (unless (physical-reseed-install-namespace-row-matches-p row current renamed)
              (error "reseed new image metadata differs from its move prefix"))
            current))))

;; Recheck the complete metadata rows after hashing before accepting the
;; namespace observation.
(defun physical-reseed-install-namespace-check-new-rows (rows mount resolve)
  (dolist (row rows)
    (multiple-value-bind (parent leaf) (funcall resolve (first row))
      (let ((current (physical-reseed-install-old-observe parent leaf mount)))
        (unless (equal (subseq row 0 9) (cons (first row) (rest current)))
          (error "reseed new image changed during namespace verification"))))))

;; A specialized owner may supply checked root entries for namespace proof.
;; The default permits none; entry metadata is compared again at the boundary.

(defgeneric physical-reseed-install-extra-entries (owner root-fd))

(defmethod physical-reseed-install-extra-entries ((owner t) root-fd)
  (declare (ignore owner root-fd))
  nil)

(defun physical-reseed-install-expected-names (plan prefix extra)
  (let ((names (physical-reseed-install-prefix-names plan prefix)))
    (setf (getf names :root)
          (sort (append (mapcar #'car extra) (getf names :root)) #'string<))
    names))

;; A crash can leave the namespace at recorded step S or one rename ahead at
;; S+1. Reject every other inventory. The attempt, journal, old entries and
;; new image must remain stable across the complete observation.
(defun physical-reseed-install-namespace-state (owner root-fd incoming-fd quarantine-fd plan guards-check)
  ;; Each proof hashes the incoming image again so a later boundary checks the
  ;; current contents as well as the saved metadata.
  (physical-reseed-check-owner owner)
  (funcall guards-check)
  (let* ((state (physical-reseed-install-read-at root-fd "physical-reseed.install"))
         (mount (physical-adoption-install-mount-id nil :directory-fd root-fd))
         (attempt-row (physical-reseed-install-old-observe root-fd "physical-reseed.attempt" mount))
         (attempt (physical-reseed-attempt-read-at root-fd "physical-reseed.attempt"))
         (step (getf state :step)) (maximum (1- (physical-reseed-install-last-step plan)))
         (recorded (min step maximum))
         (extra (physical-reseed-install-extra-entries owner root-fd))
         (names (physical-reseed-install-namespace-names root-fd incoming-fd quarantine-fd))
         (prefix (cond ((equal names (physical-reseed-install-expected-names plan recorded extra)) recorded)
                       ((and (< step maximum)
                             (equal names (physical-reseed-install-expected-names plan (1+ step) extra)))
                        (1+ step))
                       (t (error "reseed namespaces disagree with recorded or single-ahead progress"))))
         (old (physical-reseed-install-namespace-old-rows plan prefix root-fd quarantine-fd mount)))
    (unless (and (equal plan (getf state :plan))
                 (equal attempt (physical-reseed-cleanup-owner-attempt owner)))
      (error "reseed namespace journal plan or current attempt changed"))
    (call-with-physical-reseed-install-new-directories
     root-fd incoming-fd plan prefix mount
     (lambda (resolve check-directories)
       (let ((new (physical-reseed-install-namespace-new-rows plan mount resolve)))
         (physical-reseed-install-test-point :after-install-namespace-files (physical-image-fd-path root-fd))
         (physical-reseed-check-owner owner)
         (unless (equal state (physical-reseed-install-read-at root-fd "physical-reseed.install"))
           (error "reseed journal changed during namespace verification"))
         (funcall guards-check)
         (unless (and (equal attempt (physical-reseed-attempt-read-at root-fd "physical-reseed.attempt"))
                      (equal attempt-row (physical-reseed-install-old-observe root-fd "physical-reseed.attempt" mount)))
           (error "reseed attempt changed during namespace verification"))
         (physical-reseed-install-namespace-check-new-rows new mount resolve)
         (funcall check-directories)
         (unless (and (equal extra (physical-reseed-install-extra-entries owner root-fd))
                      (equal old (physical-reseed-install-namespace-old-rows plan prefix root-fd quarantine-fd mount))
                      (equal names (physical-reseed-install-namespace-names root-fd incoming-fd quarantine-fd)))
           (error "reseed namespace changed during verification"))
         (values state prefix))))))

;; Hold the root, incoming and quarantine directories and check their identity
;; around FUNCTION.  This scope does not prove their contents.  The descriptors
;; are closed and the check closures revoked when FUNCTION returns or exits
;; nonlocally; the caller must not retain them.
(defun call-with-physical-reseed-install-directories (owner function)
  (unless (physical-reseed-install-owner-p owner)
    (error "reseed directory scope requires an install owner"))
  (physical-reseed-check-owner owner)
  (let ((plan (physical-reseed-install-copy (physical-reseed-install-owner-plan owner))))
    (call-with-physical-directory-root
     owner
     (lambda (root-fd root)
       (declare (ignore root))
       (call-with-physical-reseed-install-auxiliary
        owner (getf (getf plan :incoming) :directory)
        (lambda (incoming incoming-facts incoming-fd incoming-check)
          (declare (ignore incoming incoming-facts))
          (call-with-physical-reseed-install-auxiliary
           owner (getf (getf plan :quarantine) :directory)
           (lambda (quarantine quarantine-facts quarantine-fd quarantine-check)
             (declare (ignore quarantine quarantine-facts))
             (flet ((guards-check ()
                      (funcall incoming-check)
                      (funcall quarantine-check)))
               (guards-check)
               (multiple-value-prog1
                   (funcall function root-fd incoming-fd quarantine-fd plan #'guards-check)
                 (physical-reseed-check-owner owner)
                 (guards-check))))
           :expected (getf plan :quarantine)))
        :expected (getf plan :incoming))))))

;; Prove the contents of the held directories at the observed move prefix.
;; CHECK repeats that proof within the scope, and a final check runs before
;; the descriptors are closed.  Neither CHECK nor the descriptors may escape.
(defun call-with-physical-reseed-install-namespace (owner function)
  (call-with-physical-reseed-install-directories
   owner
   (lambda (root-fd incoming-fd quarantine-fd plan guards-check)
     (flet ((check ()
              (physical-reseed-install-namespace-state
               owner root-fd incoming-fd quarantine-fd plan guards-check)))
       (multiple-value-bind (state prefix) (check)
         (multiple-value-prog1
             (funcall function root-fd incoming-fd quarantine-fd state prefix #'check)
           (check)))))))

;; Report both the recorded journal step and the observed move prefix.
(defun physical-reseed-install-observe (owner)
  (call-with-physical-reseed-install-namespace
   owner
   (lambda (root-fd incoming-fd quarantine-fd state prefix check)
     (declare (ignore root-fd incoming-fd quarantine-fd check))
     (list :step (getf state :step) :observed prefix :partial (getf state :partial)))))
