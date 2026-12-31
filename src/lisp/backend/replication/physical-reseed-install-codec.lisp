;;;-------------------------------------------------------------------------
;;;
;;; physical-reseed-install-codec.lisp
;;;   Encode and check the durable physical reseed installation record.
;;;
;;; The record describes the original attempt, its directories and control
;;; files, and the old and incoming inventories.  The codec checks their
;;; structure and relationships and returns copies of the supplied facts.
;;; It does not open files or establish that those facts still hold.
;;;
;;; A future publisher must prove the held descriptors, guards, incoming image
;;; and source READY state before publishing.  An executor must validate the
;;; actual namespace before recovering a torn tail or moving entries.  The
;;; attempt-file identity records the initial alias-exclusion observation.
;;; Cancellation may replace the actual attempt inode.
;;;
;;;-------------------------------------------------------------------------
(in-package #:pg)

(defconstant +physical-reseed-install-body-maximum+ (* 64 1024 1024))
(defconstant +physical-reseed-install-maximum-bytes+
  (+ +physical-reseed-install-body-maximum+ (* 4 1024 1024)))

(declaim (inline reseed-literal-atom-weight))

(defun reseed-literal-atom-weight (node allow-true)
  (cond
    ((stringp node)
     (when (> (length node) +physical-reseed-install-body-maximum+)
       (error "oversized reseed install string"))
     (+ 2 (* 2 (bounded-utf8-size node))))
    ((integerp node) (+ 2 (max 1 (ceiling (integer-length node) 3))))
    ((or (null node) (and allow-true (eq node t))) 3)
    ((keywordp node) (1+ (length (symbol-name node))))
    (t (error "unsupported reseed install literal"))))

(defun grow-reseed-literal-stack (stack top active)
  "Index the active path once, when traversal outgrows the local stack."
  (unless active
    (setf active (make-hash-table :test #'eq :size top))
    (dotimes (i top)
      (let ((parent (svref stack i)))
        (when parent (setf (gethash parent active) t)))))
  (values (replace (make-array (* 2 (length stack))) stack) active))

;; Bound the work and allocation needed to inspect an untrusted plan.  Shared
;; lists are allowed, but cycles and values outside the literal format are not.
(defun physical-reseed-install-check-literal (value &key allow-true)
  "Check every occurrence, including shared tails. Use a stack because an
untrusted input can be deeper than the Lisp call stack. A pending right
branch is marked by NIL immediately above its parent. Switch from a
bounded ancestor scan to an identity set on long paths. ALLOW-TRUE
is for in-memory bindings outside the journal grammar."
  (declare (optimize (speed 3) (safety 1)))
  (let* ((local (make-array 64 :initial-element nil))
         (stack local) (top 0) (active nil) (cells 0) (weight 0))
    (declare (dynamic-extent local) (type simple-vector stack)
             (type fixnum top cells weight))
    (loop with node = value
          for branch = (consp node)
          do (cond
               (branch
                (when (> (+ top 2) (length stack))
                  (multiple-value-setq (stack active)
                    (grow-reseed-literal-stack stack top active)))
                (when (if active (gethash node active) (find node stack :end top :test #'eq))
                  (error "cyclic reseed install plan"))
                (when active (setf (gethash node active) t))
                (incf cells)
                (incf weight 2)
                (setf (svref stack top) node (svref stack (1+ top)) nil
                      node (car node))
                (incf top 2))
               (t (incf weight (reseed-literal-atom-weight node allow-true))))
             (when (or (> cells 4000000) (> weight (* 2 +physical-reseed-install-body-maximum+)))
               (error "reseed install plan exceeds its literal bound"))
             (unless branch
               (loop
                 (when (zerop top) (return-from physical-reseed-install-check-literal t))
                 (let ((parent (svref stack (decf top))))
                   (unless parent
                     (setf node (cdr (svref stack (1- top))))
                     (return))
                   (when active (remhash parent active))))))))

(defun physical-reseed-install-register (device inode expected identities)
  (let ((key (list device inode)))
    (unless (and (typep device '(unsigned-byte 64)) (= device expected)
                 (typep inode '(integer 1 18446744073709551615))
                 (not (gethash key identities)))
      (error "invalid or aliased reseed installation identity"))
    (setf (gethash key identities) t)))

(defun physical-reseed-install-control-copy (value device identities)
  (physical-follow-check-plist value '(:device :inode))
  (physical-reseed-install-register (getf value :device) (getf value :inode) device identities)
  (list :device (getf value :device) :inode (getf value :inode)))

(defun physical-reseed-install-auxiliary-copy (value local identities)
  (physical-follow-check-plist value '(:directory :device :inode :lock-inode :fence-inode))
  (let ((fact (physical-reseed-attempt-stage-copy
               (list :directory (getf value :directory) :device (getf value :device) :inode (getf value :inode))
               local)))
    (dolist (key '(:inode :lock-inode :fence-inode))
      (physical-reseed-install-register (getf value :device) (getf value key) (getf local :device) identities))
    (append fact (list :lock-inode (getf value :lock-inode) :fence-inode (getf value :fence-inode)))))

(defun physical-reseed-install-check-directories (directories)
  (loop for tail on directories
        do (dolist (other (rest tail))
             (when (or (uiop:subpathp (pathname (first tail)) (pathname other))
                       (uiop:subpathp (pathname other) (pathname (first tail))))
               (error "reseed installation directories overlap")))))

(defun physical-reseed-install-manifest-copy (manifest request)
  (unless (and (listp (getf manifest :files)) (<= (length (getf manifest :files)) 99991))
    (error "reseed install manifest exceeds its file bound"))
  (recovery-check-manifest-schema manifest)
  (unless (and (equal (getf manifest :source-pin) (getf request :name))
               (equal (getf manifest :cluster-identity) (getf request :cluster-identity))
               (eql (getf manifest :system-id) (getf request :system-id))
               (eql (getf manifest :timeline) (getf request :timeline)))
    (error "reseed install manifest belongs to another source request"))
  (loop for (key value) on manifest by #'cddr
        append (list key (cond
                           ((eq key :files)
                            (loop for (name size digest) in value collect (list (copy-seq name) size digest)))
                           ((stringp value) (copy-seq value))
                           (t value)))))

;; Check the private incoming inventory against the manifest and the fixed
;; metadata and directory entries.  Each incoming object has its own identity.
(defun physical-reseed-install-new-copy (rows manifest manifest-digest device identities)
  (let ((expected (make-hash-table :test #'equal)) (previous nil) (name-bytes 0))
    (dolist (name '("base" "global" "pg_wal")) (setf (gethash name expected) '(:directory)))
    (dolist (entry (physical-backup-metadata-bounds))
      (setf (gethash (first entry) expected) (cons :metadata (rest entry))))
    (dolist (entry (getf manifest :files))
      (setf (gethash (first entry) expected) (cons :file (rest entry))))
    (unless (and (listp rows) (= (length rows) (hash-table-count expected)) (<= (length rows) 100000))
      (error "reseed incoming inventory has missing or extra entries"))
    (loop for row in rows
          collect
          (progn
            (unless (and (physical-reseed-install-row-facts-p row device 10)
                         (stringp (first row))
                         (<= (- (length (first row))
                                (let ((slash (position #\/ (first row) :from-end t)))
                                  (if slash (1+ slash) 0))) 255)
                         (or (null previous) (string< previous (first row)))
                         (<= (incf name-bytes (bounded-utf8-size (first row))) 16777216))
              (error "invalid or unordered reseed incoming inventory"))
            (let* ((name (first row)) (spec (gethash name expected))
                                      (directory (eq :directory (first spec))) (size (seventh row)) (digest (tenth row)))
              (unless (and spec (>= size 0)
                           (= (fourth row) (if directory #o040700 #o100600))
                           (if directory (null digest)
                               (and (= 1 (fifth row)) (typep digest '(unsigned-byte 64))
                                    (or (plusp size) (= digest #xCBF29CE484222325)))))
                (error "invalid private reseed incoming object"))
              (case (first spec)
                (:file
                 (unless (and (= size (second spec)) (= digest (third spec)))
                   (error "reseed incoming file differs from its manifest")))
                (:metadata
                 (unless (and (<= size (second spec))
                              (or (not (equal name "physical-backup.manifest")) (= digest manifest-digest)))
                   (error "reseed incoming metadata exceeds its bound or differs"))))
              (physical-reseed-install-register (second row) (third row) device identities)
              (setf previous name)
              (cons (copy-seq name) (copy-list (rest row))))))))

;; Old non-directory entries may be hardlinked.  All rows for an inode must
;; carry consistent facts, and their count must fit the recorded link count.
;; No old entry may alias an installation object.
(defun physical-reseed-install-check-old-aliases (rows identities)
  (let ((aliases (make-hash-table :test #'equal)))
    (dolist (row rows)
      (let* ((key (subseq row 1 3)) (previous (gethash key aliases)))
        (when (gethash key identities) (error "reseed old entry aliases an installation object"))
        (if previous
            (progn
              (unless (and (not (sb-posix:s-isdir (fourth row))) (equal (cdr row) (cdr (second previous))))
                (error "inconsistent reseed old hardlink facts"))
              (incf (first previous)))
            (setf (gethash key aliases) (list 1 row)))))
    (maphash (lambda (key value)
               (declare (ignore key))
               (unless (<= (first value) (fifth (second value)))
                 (error "reseed old hardlink count is inconsistent")))
             aliases)))

(defun physical-reseed-install-check-pid-row (attempt rows)
  (let ((pid (getf (getf attempt :local) :pid))
        (row (assoc "postmaster.pid" rows :test #'equal)))
    (unless (if pid
                (and row (sb-posix:s-isreg (fourth row)) (= 1 (fifth row))
                     (equal (getf pid :identity)
                            (physical-reseed-install-row-file-facts row)))
                (null row))
      (error "reseed old PID entry differs from its original evidence"))))

;; Check the plan and make a private copy of its mutable components.  Identity
;; checks compare recorded device and inode values, so callers must still
;; establish ownership and verify the objects through held descriptors.
(defun physical-reseed-install-copy (plan)
  (physical-reseed-install-check-literal plan)
  (physical-follow-check-plist
   plan '(:version :attempt :attempt-file :incoming :quarantine :journal :manifest :manifest-digest :old :new))
  (unless (and (eql 1 (getf plan :version)) (typep (getf plan :manifest-digest) '(unsigned-byte 64)))
    (error "invalid reseed install version or manifest digest"))
  (let* ((attempt (physical-reseed-attempt-copy (getf plan :attempt)))
         (local (getf attempt :local)) (stage (getf attempt :stage))
         (device (getf local :device)) (identities (make-hash-table :test #'equal)))
    (unless (and (eq :premanifest (getf attempt :phase)) stage)
      (error "reseed install requires the original active attempt and stage"))
    (dolist (pair (list (list device (getf local :inode))
                        (list (getf local :lock-device) (getf local :lock-inode))
                        (list (getf stage :device) (getf stage :inode))))
      (physical-reseed-install-register (first pair) (second pair) device identities))
    (let* ((attempt-file (physical-reseed-install-control-copy (getf plan :attempt-file) device identities))
           (incoming (physical-reseed-install-auxiliary-copy (getf plan :incoming) local identities))
           (quarantine (physical-reseed-install-auxiliary-copy (getf plan :quarantine) local identities))
           (journal (physical-reseed-install-control-copy (getf plan :journal) device identities))
           (manifest (physical-reseed-install-manifest-copy (getf plan :manifest) (getf attempt :request))))
      (physical-reseed-install-check-directories
       (mapcar (lambda (fact) (getf fact :directory)) (list local stage incoming quarantine)))
      (let* ((new (physical-reseed-install-new-copy
                   (getf plan :new) manifest (getf plan :manifest-digest) device identities))
             (old (physical-reseed-install-old-copy (getf plan :old) device)))
        (physical-reseed-install-check-old-aliases old identities)
        (physical-reseed-install-check-pid-row attempt old)
        (list :version 1 :attempt attempt :attempt-file attempt-file :incoming incoming :quarantine quarantine
              :journal journal
              :manifest manifest :manifest-digest (getf plan :manifest-digest) :old old :new new)))))

;; Progress covers the sorted old entries, then the top-level incoming entries,
;; followed by a terminal step.  The executor must verify the full image before
;; recording that final step.
(defun physical-reseed-install-last-step (plan)
  (+ 1 (length (getf plan :old))
     (count-if (lambda (row) (not (find #\/ (first row)))) (getf plan :new))))

;; Write a canonical body with its length and CRC, followed by consecutive
;; checksummed progress lines.  The initial image has no progress lines.
(defun physical-reseed-install-image (plan step)
  "Encode PLAN at STEP and return the image and its canonical body CRC.
The caller reuses the CRC to bind the installed follow configuration to this journal."
  (let* ((plan (physical-reseed-install-copy plan))
         (body (string->bytes (physical-bootstrap-manifest-text plan)))
         (crc (wal-crc32 body))
         (header (metadata-sized-literal-header "PGRESEEDINSTALL1" (length body) crc)))
    (unless (and (typep step '(integer 0 100012)) (<= step (physical-reseed-install-last-step plan))
                 (<= (length body) +physical-reseed-install-body-maximum+))
      (error "reseed install image or progress exceeds its bound"))
    (let ((parts (loop for index from 1 to step collect (physical-install-step-image crc index))))
      (let ((size (+ (length header) (length body) 1 (reduce #'+ parts :key #'length :initial-value 0))))
        (unless (<= size +physical-reseed-install-maximum-bytes+) (error "oversized reseed install journal"))
        (let ((image (make-array size :element-type '(unsigned-byte 8))) (position 0))
          (dolist (part (list* header body #(10) parts))
            (replace image part :start1 position)
            (incf position (length part)))
          (values image crc))))))

;; Accept only the canonical body and consecutive progress lines.  A trailing
;; prefix of the next line is reported as partial, with valid-length marking
;; the end of the last complete line.  The caller must validate the namespace
;; before using that boundary for recovery.
(defun physical-reseed-install-decode (bytes)
  "Read a validated reseed install plan and its complete or partial progress."
  (multiple-value-bind (start end crc)
      (metadata-sized-literal-span bytes "PGRESEEDINSTALL1" +physical-reseed-install-maximum-bytes+
                                   +physical-reseed-install-body-maximum+ "reseed install journal"
                                   :maximum-header 64 :maximum-size-digits 8)
    (let* ((plan (physical-reseed-install-copy
                  (pg.metadata-literal:parse-literal-span bytes start end)))
           (header-length (1+ end)))
      (when (mismatch bytes (string->bytes (physical-bootstrap-manifest-text plan))
                      :start1 start :end1 end)
        (error "noncanonical reseed install body"))
      (multiple-value-bind (step valid-length partial)
          (physical-install-read-progress bytes header-length crc
                                          (physical-reseed-install-last-step plan)
                                          "reseed install")
        (list :plan plan :step step :valid-length valid-length :file-size (length bytes)
              :header-length header-length :body-crc crc :partial partial)))))
