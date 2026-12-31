;;;; Move or re-sync one local control file, then witness the resulting prefix for publication.

(in-package #:pg)

(defvar *physical-reseed-follow-activation-progress* nil)

(defvar *physical-reseed-follow-activation-moving*
  ;; Bind the current context while a local move is in progress.
  nil)

(defun physical-reseed-follow-activation-check-local-entry ()
  ;; Exclude recursive moves and overlap with either publication proof.
  (when (or *physical-reseed-follow-activation-authority*
            *physical-reseed-follow-activation-progress*)
    (error "activation progress overlaps an active publication authority"))
  (when *physical-reseed-follow-activation-moving*
    (error "activation move is already active"))
  t)

(defstruct (physical-reseed-follow-activation-progress
            (:constructor %make-physical-reseed-follow-activation-progress)
            (:print-function physical-libpq-print-private-object))
  ;; A private, thread-bound witness for one progress publication.  It holds
  ;; the predecessor, snapshot, candidate, synced prefix and layout facts.
  ;; PUBLISHED records the single adopted snapshot before the scope ends.
  ;; The context owns the borrowed descriptors and the printer keeps private
  ;; credentials out of output.
  context thread active-p before snapshot candidate prefix facts published)

(defun physical-reseed-follow-activation-progress (context)
  ;; Require the live witness for this context and thread.
  (let ((proof *physical-reseed-follow-activation-progress*))
    (unless (and (physical-reseed-follow-activation-progress-p proof)
                 (physical-reseed-follow-activation-progress-active-p proof)
                 (eq context (physical-reseed-follow-activation-progress-context proof))
                 (eq sb-thread:*current-thread*
                     (physical-reseed-follow-activation-progress-thread proof))
                 (eq context
                     (physical-reseed-follow-activation-context
                      (physical-reseed-follow-activation-context-owner context))))
      (error "activation progress requires its live thread-bound durability proof"))
    proof))

(defun physical-reseed-follow-activation-progress-observe (context)
  ;; Capture the layout facts that must remain fixed during publication.  Root
  ;; directory size and times, and the two journal names, can change as the
  ;; journal is written and adopted.  Other captured facts remain checked.
  (let* ((layout (physical-reseed-follow-activation-layout
                  context (lambda () (physical-reseed-follow-activation-guard context))))
         (names (copy-metadata-literal (getf layout :names))))
    (setf (getf names :root)
          (set-difference (getf names :root)
                          '("physical-reseed.follow" "physical-reseed.follow.tmp") :test #'equal))
    (copy-metadata-literal
     (list :attempt (physical-reseed-follow-activation-context-attempt context)
           :install (physical-reseed-follow-activation-context-install-state context)
           :plan (physical-reseed-follow-activation-context-plan context)
           :prefix (physical-reseed-follow-activation-context-prefix context)
           :new (getf layout :new) :images (getf layout :images)
           :active (getf layout :active) :old (getf layout :old)
           :directories (loop for row in (getf layout :directories)
                              collect (if (eq :root (first row)) (subseq row 0 7) row))
           :names names))))

(defun physical-reseed-follow-activation-check-progress-candidate (context value)
  ;; Require the exact successor frozen by the live progress witness.
  (let* ((proof (physical-reseed-follow-activation-progress context))
         (before (physical-reseed-follow-activation-progress-before proof))
         (candidate (physical-reseed-follow-copy value))
         (expected (physical-reseed-follow-activation-progress-record before)))
    (unless (and (equal candidate expected)
                 (equal candidate (physical-reseed-follow-activation-progress-candidate proof))
                 (equal (physical-reseed-follow-activation-context-record context)
                        (if (physical-reseed-follow-activation-progress-published proof) candidate before)))
      (error "activation progress differs from its frozen exact next transition"))
    candidate))

(defun physical-reseed-follow-activation-check-progress (context)
  ;; Recheck the candidate, attempt, prefix, journal snapshot and synced
  ;; layout facts before and after publication.
  (let* ((proof (physical-reseed-follow-activation-progress context))
         (published (physical-reseed-follow-activation-progress-published proof)))
    (physical-reseed-follow-activation-require-attempt context)
    (physical-reseed-follow-activation-check-progress-candidate
     context (physical-reseed-follow-activation-progress-candidate proof))
    (unless (and (= (physical-reseed-follow-activation-context-prefix context)
                    (physical-reseed-follow-activation-progress-prefix proof))
                 (equal (physical-reseed-follow-activation-context-snapshot context)
                        (or published (physical-reseed-follow-activation-progress-snapshot proof)))
                 (equal (physical-reseed-follow-activation-progress-observe context)
                        (physical-reseed-follow-activation-progress-facts proof)))
      (error "activation progress lost its synced local facts"))
    t))

(defun physical-reseed-follow-activation-move-file-check
    (context stream parent leaf logical bytes expected row)
  ;; Check the held file and its current name against the captured identity,
  ;; metadata and canonical bytes throughout the move.
  (physical-reseed-follow-activation-guard context)
  (physical-reseed-follow-activation-require-attempt context)
  (let* ((fd (sb-sys:fd-stream-fd stream))
         (mount (physical-adoption-install-mount-id nil :directory-fd parent))
         (actual (make-array (length bytes) :element-type '(unsigned-byte 8))))
    (unless (and (equal row (physical-reseed-install-old-observe parent leaf mount))
                 (equal (physical-reseed-install-row-file-facts row)
                        (physical-reseed-file-facts (sb-posix:fstat fd)))
                 (= mount (physical-adoption-install-mount-id nil :directory-fd fd))
                 (file-position stream 0)
                 (= (length bytes) (read-sequence actual stream))
                 (eq :eof (read-byte stream nil :eof))
                 (equalp bytes actual)
                 (equal expected
                        (physical-reseed-follow-configuration-file-row parent leaf logical bytes))
                 (equal row (physical-reseed-install-old-observe parent leaf mount))
                 (equal (physical-reseed-install-row-file-facts row)
                        (physical-reseed-file-facts (sb-posix:fstat fd))))
      (error "activation move file changed its held identity, metadata or canonical bytes")))
  (physical-reseed-follow-activation-guard context)
  t)

(defun physical-reseed-follow-activation-move-point (context check guard event)
  ;; Check the scope and held file at each move boundary.
  ;; Repeat the checks if a fault hook ran.
  (funcall check)
  (funcall guard)
  (when *physical-reseed-follow-test-hook*
    (physical-reseed-follow-test-point
     event (physical-image-fd-path
            (physical-reseed-follow-configuration-role-fd
             (physical-reseed-follow-activation-context-descriptors context) :root)))
    (funcall check)
    (funcall guard)))

(defun physical-reseed-follow-activation-next-move (context check)
  ;; Keep the file descriptor open through the move and sync both directories.
  ;; Rename may change ctime while the other recorded file facts remain fixed.
  ;; A one-ahead layout is resynced without repeating the rename.
  (declare (notinline sb-posix:fsync physical-adoption-renameat2))
  (physical-reseed-follow-activation-check-local-entry)
  (unless (eq context
              (physical-reseed-follow-activation-context
               (physical-reseed-follow-activation-context-owner context)))
    (error "activation move requires its current context"))
  (let* ((*physical-reseed-follow-activation-moving* context)
         (record (physical-reseed-follow-activation-context-record context))
         (activation (getf record :activation))
         (step (getf activation :step))
         (prefix (physical-reseed-follow-activation-context-prefix context))
         (descriptors (physical-reseed-follow-activation-context-descriptors context))
         (binding (physical-reseed-follow-activation-context-binding context))
         (owner (physical-reseed-follow-activation-context-owner context)))
    (unless (and (eq :activating (getf activation :phase))
                 (< step 2) (member prefix (list step (1+ step))))
      (error "activation move requires its recorded step or one-ahead layout"))
    (funcall check)
    (physical-reseed-follow-activation-require-attempt context)
    (destructuring-bind (logical from-role from-leaf to-role to-leaf)
        (nth step (physical-reseed-follow-activation-moves record binding))
      (let* ((from (physical-reseed-follow-configuration-role-fd descriptors from-role))
             (to (physical-reseed-follow-configuration-role-fd descriptors to-role))
             (parent (if (= prefix step) from to))
             (leaf (if (= prefix step) from-leaf to-leaf))
             (bytes (if (zerop step)
                        (cdr (assoc logical (physical-reseed-follow-activation-context-images context)
                                    :test #'equal))
                        (physical-follow-config-image
                         (physical-reseed-follow-activation-config record binding))))
             (expected (if (zerop step)
                           (first (second (assoc logical (getf (getf record :configuration) :entries)
                                                 :test #'equal)))
                           (getf activation :entry)))
             (mount (physical-adoption-install-mount-id nil :directory-fd parent))
             (row (physical-reseed-install-old-observe parent leaf mount)))
        (call-with-physical-image-input-at
         parent leaf
         (lambda (stream)
           (flet ((guard ()
                    (physical-reseed-follow-activation-move-file-check
                     context stream parent leaf logical bytes expected row)))
             (flet ((point (event)
                      (physical-reseed-follow-activation-move-point context check #'guard event)))
               (guard)
               (setf (physical-reseed-follow-owner-uncertain-p owner) t)
               (point :before-activation-move-file-fsync)
               (sb-posix:fsync (sb-sys:fd-stream-fd stream))
               (point :after-activation-move-file-fsync)
               (when (= prefix step)
                 (point :before-activation-move)
                 (sb-sys:without-interrupts
                   (unless (zerop (physical-adoption-renameat2
                                   from from-leaf to to-leaf +physical-adoption-rename-noreplace+))
                     (error "cannot move activation file: errno ~d" (sb-alien:get-errno)))
                   (setf parent to leaf to-leaf
                         (physical-reseed-follow-activation-context-prefix context) (1+ step)))
                 (let ((after (physical-reseed-install-old-observe parent leaf mount)))
                   (unless (equal (subseq row 1 8) (subseq after 1 8))
                     (error "activation rename changed immutable file metadata"))
                   (setf row after))
                 (point :after-activation-move))
               (point :before-activation-moved-file-fsync)
               (sb-posix:fsync (sb-sys:fd-stream-fd stream))
               (point :after-activation-moved-file-fsync)
               (point :before-activation-source-directory-fsync)
               (sb-posix:fsync from)
               (point :after-activation-source-directory-fsync)
               (point :before-activation-destination-directory-fsync)
               (sb-posix:fsync to)
               (point :after-activation-destination-directory-fsync)
               (funcall check)
               (guard)
               (values (1+ step)
                       (physical-reseed-follow-activation-layout
                        context (lambda () (physical-reseed-follow-activation-guard context)))))))
         :element-type '(unsigned-byte 8))))))

(defun call-with-physical-reseed-follow-activation-progress (context check function &key recovery)
  ;; The initial source authority scope must end before local progress begins.
  ;; Sync the next move or its one-ahead layout, freeze the resulting facts,
  ;; and revoke the thread-bound witness after the callback.
  (physical-reseed-follow-activation-check-local-entry)
  (let* ((before (physical-reseed-follow-copy
                  (physical-reseed-follow-activation-context-record context)))
         (candidate (physical-reseed-follow-activation-progress-record before))
         (step (getf (getf before :activation) :step))
         (prefix (min 2 (1+ step)))
         (snapshot (copy-metadata-literal
                    (physical-reseed-follow-activation-context-snapshot context))))
    (when (and recovery (/= prefix (physical-reseed-follow-activation-context-prefix context)))
      (error "activation recovery requires the move already at its candidate prefix"))
    (if (< step 2)
        (physical-reseed-follow-activation-next-move context check)
        (funcall check))
    (funcall check)
    (let* ((proof (%make-physical-reseed-follow-activation-progress
                   :context context :thread sb-thread:*current-thread* :active-p t
                   :before before :snapshot snapshot :candidate candidate :prefix prefix
                   :facts (physical-reseed-follow-activation-progress-observe context)))
           (*physical-reseed-follow-activation-progress* proof))
      (unwind-protect
           (progn
             (physical-reseed-follow-activation-check-progress context)
             (funcall function candidate))
        (setf (physical-reseed-follow-activation-progress-active-p proof) nil)))))
