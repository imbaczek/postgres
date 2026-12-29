(in-package #:pg)

;; Copy from a read scope into an exclusive receive scope.  Check length, digest,
;; and descriptor and pathname facts before accepting the file.  An error leaves
;; any partial destination in place for the caller to inspect or clean up.

(defun physical-image-copy-file
    (source-context target-context relative size expected-digest &key (source-size size))
  (physical-image-check-context source-context)
  (physical-image-check-context target-context)
  (unless (and (physical-image-read-context-p source-context)
               (not (physical-image-read-context-p target-context))
               (stringp relative)
               (typep size '(unsigned-byte 64))
               (typep source-size '(unsigned-byte 64)) (<= size source-size)
               (typep expected-digest '(unsigned-byte 64)))
    (error "physical image copy requires read and receive scopes with a bounded file entry"))
  (let* ((*physical-image-context* source-context)
         (path (pgdata-resolve-path relative (physical-image-context-root-path source-context))))
    (with-physical-image-input (input path :element-type '(unsigned-byte 8))
      (let* ((input-fd (sb-sys:fd-stream-fd input))
             (before (physical-image-file-facts input-fd)))
        (unless (= source-size (sixth before)) (error "physical image copy source length changed"))
        (let ((*physical-image-context* target-context))
          (call-with-physical-image-output
           (physical-image-context-root-path target-context) relative
           (lambda (output)
             (let ((buffer (make-array 65536 :element-type '(unsigned-byte 8)))
                   (digest #xCBF29CE484222325))
               (loop with remaining = size
                     while (plusp remaining)
                     for count = (read-sequence buffer input :end (min remaining (length buffer)))
                     do (when (zerop count) (error "physical image copy source was truncated"))
                        (setf digest (physical-store-update-digest digest (subseq buffer 0 count)))
                        (write-sequence buffer output :end count)
                        (decf remaining count)
                        (when *physical-image-test-hook*
                          (funcall *physical-image-test-hook* :after-copy-chunk relative)))
               (unless (and (or (< size source-size) (eq :eof (read-byte input nil :eof)))
                            (= expected-digest digest)
                            (equal before (physical-image-file-facts input-fd))
                            (equal before (physical-image-file-facts -100 (namestring path))))
                 (error "physical image copy source identity or checksum changed"))
               (list relative size digest)))))))))

(defvar *physical-reseed-image-test-hook* nil)

(defun physical-reseed-image-test-point (point directory)
  (when *physical-reseed-image-test-hook*
    (funcall *physical-reseed-image-test-hook* point directory)))

;; Verify the phase-zero base and its authentication policy, returning the
;; manifest and digest for comparison with the saved installation plan.
(defun physical-reseed-image-base-state (directory)
  (multiple-value-bind (manifest digest) (recovery-read-manifest directory)
    (recovery-check-manifest-schema manifest)
    (unless (zerop (getf (physical-recovery-read-control directory) :phase))
      (error "reseed preparation requires an immutable phase-zero base"))
    (let ((*pgdata* directory))
      (physical-recovery-verify-base-state)
      (authentication-check-backup-policy directory))
    (values manifest digest)))

;; Verify the phase-zero image and inventory, including digests for all six
;; metadata files and the manifest files. Compare with EXPECTED when supplied.
;; The optional reseed installation flag defaults to NIL.  When true, the
;; descriptor inventory admits the auxiliary guard names at the root.  The
;; auxiliary scope must check their bytes and identities before and after this
;; image verification.
(defun physical-reseed-image-check (directory &optional expected reseed-installation)
  (multiple-value-bind (manifest digest) (physical-reseed-image-base-state directory)
    (physical-backup-check-received-inventory directory manifest :reseed-installation reseed-installation)
    (let ((actual (list :manifest manifest :manifest-digest digest
                        :files (physical-backup-bundle-entries directory manifest))))
      (when (and expected (not (equal actual expected)))
        (error "reseed image changed during preparation"))
      actual)))

;; Return current file identity observations alongside the verified sizes and
;; digests.  A later installation must check them again.

(defun physical-reseed-image-file-facts (directory image)
  (loop for (name size digest) in (getf image :files)
        collect
        (let ((path (pgdata-resolve-path name directory)))
          (with-physical-image-input (input path :element-type '(unsigned-byte 8))
            (let* ((fd (sb-sys:fd-stream-fd input))
                   (facts (physical-reseed-file-facts (sb-posix:fstat fd))))
              (unless (and (= size (sixth facts))
                           (equal facts (physical-reseed-file-facts (sb-posix:fstat fd)))
                           (equal facts (physical-reseed-file-facts (sb-posix:lstat (namestring path)))))
                (error "reseed incoming file identity changed"))
              (list name size digest facts))))))

;; Compare mount IDs through held descriptors, including the rechecked target,
;; so equal device numbers alone do not conceal distinct mounts.

(defun physical-reseed-image-check-mounts (owner stage-fd incoming-fd)
  (let ((root-fd nil))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (setf root-fd (physical-backup-open-directory (physical-adoption-owner-directory owner))))
           (physical-reseed-check-owner owner)
           (let ((root (sb-posix:fstat root-fd)))
             (unless (and (= (physical-adoption-owner-device owner) (sb-posix:stat-dev root))
                          (= (physical-adoption-owner-inode owner) (sb-posix:stat-ino root))
                          (= (physical-adoption-install-mount-id nil :directory-fd root-fd)
                             (physical-adoption-install-mount-id nil :directory-fd stage-fd)
                             (physical-adoption-install-mount-id nil :directory-fd incoming-fd)))
               (error "reseed workspaces must share the owned target mount"))))
      (when root-fd (sb-posix:close root-fd)))))

;; READY must describe this manifest and the original lease request.

(defun physical-reseed-image-check-source (client record image)
  (physical-backup-lease-check-received-status
   (getf image :manifest) (getf image :manifest-digest) (getf record :request)
   (pg-client-native-backup-lease-status client (getf record :request))))

(defun physical-rewind-check-partial-inventory (target entries)
  (let ((root (physical-image-context-root-fd target))
        (children (physical-image-context-children target))
        (names (mapcar #'first entries)))
    (physical-image-check-children target)
    (flet ((check (fd allowed)
             (unless (subsetp (directory-entry-names (physical-image-fd-path fd) :follow-symlinks t)
                              allowed :test #'equal)
               (error "rewind receive stage has unexpected entries"))))
      (check root (append (mapcar #'car children) (remove-if (lambda (name) (find #\/ name)) names)))
      (dolist (entry children)
        (unless (= (ninth (physical-image-file-facts root))
                   (ninth (physical-image-file-facts (cdr entry))))
          (error "rewind receive stage child is on a different mount"))
        (let ((prefix (concatenate 'string (car entry) "/")))
          (check (cdr entry) (loop for name in names
                                   when (uiop:string-prefix-p prefix name)
                                     collect (subseq name (length prefix)))))))))

(defun physical-rewind-prefix-parent-present-p (context relative)
  (let ((slash (position #\/ relative)))
    (or (null slash)
        (assoc (subseq relative 0 slash) (physical-image-context-children context) :test #'equal))))

(defun physical-rewind-check-file-observation (fd parent name observed)
  (unless (and (equal observed (physical-image-file-facts fd))
               (equal observed (physical-image-file-facts parent name))
               (= (ninth observed) (ninth (physical-image-file-facts parent))))
    (error "rewind replay file identity changed")))

(defun physical-rewind-match-and-extend (source source-parent source-name output parent name entry append)
  (let* ((source-fd (sb-sys:fd-stream-fd source))
         (target-fd (sb-sys:fd-stream-fd output))
         (sealed (physical-image-file-facts source-fd))
         (partial (physical-image-file-facts target-fd))
         (length (sixth partial))
         (size (second entry))
         (source-buffer (make-array 65536 :element-type '(unsigned-byte 8)))
         (target-buffer (make-array 65536 :element-type '(unsigned-byte 8))))
    (unless (and (= (sixth sealed) size) (<= length size))
      (error "rewind receive file has an invalid prefix length"))
    (loop with remaining = length
          while (plusp remaining)
          for count = (min remaining (length source-buffer))
          do (unless (and (= count (read-sequence source-buffer source :end count)
                             (read-sequence target-buffer output :end count))
                          (not (mismatch source-buffer target-buffer :end1 count :end2 count)))
               (error "rewind receive file is not a prefix of the retained image"))
             (decf remaining count))
    (physical-rewind-check-file-observation source-fd source-parent source-name sealed)
    (physical-rewind-check-file-observation target-fd parent name partial)
    ;; Extend the matched prefix through the original inode. Recheck that
    ;; identity after syncing.
    (when (and append (< length size))
      (unless (file-position output length) (error "cannot seek to rewind receive file end"))
      (loop with remaining = (- size length)
            while (plusp remaining)
            for count = (min remaining (length source-buffer))
            do (unless (= count (read-sequence source-buffer source :end count))
                 (error "retained rewind file was truncated"))
               (write-sequence source-buffer output :end count)
               (finish-output output)
               (when *physical-image-test-hook*
                 (funcall *physical-image-test-hook* :after-rewind-prefix-append (first entry)))
               (decf remaining count)))
    (when append
      (fsync-stream output)
      (sb-posix:fsync parent)
      (let ((actual (physical-image-file-facts target-fd)))
        (unless (and (= (sixth actual) size)
                     (equal (subseq partial 0 5) (subseq actual 0 5)))
          (error "rewind receive file changed during append"))
        (physical-rewind-check-file-observation target-fd parent name actual))
      (physical-rewind-check-file-observation source-fd source-parent source-name sealed))))

(defun physical-rewind-repair-file (source target entry &key append)
  (let ((relative (first entry)))
    (when (physical-rewind-prefix-parent-present-p target relative)
      (multiple-value-bind (parent name) (physical-image-parent target relative)
        (call-with-physical-image-input-at
         parent name
         (lambda (existing)
           (cond (existing
                  (multiple-value-bind (source-parent source-name) (physical-image-parent source relative)
                    (call-with-physical-image-input-at
                     source-parent source-name
                     (lambda (input)
                       (physical-rewind-match-and-extend input source-parent source-name
                                                         existing parent name entry append))
                     :element-type '(unsigned-byte 8))))
                 (append
                  (destructuring-bind (name size digest) entry
                    (physical-image-copy-file source target name size digest)))))
         :if-does-not-exist nil :element-type '(unsigned-byte 8) :append-only append)))))

(defun physical-rewind-check-target-observation (owner target)
  "Recheck the stopped target control and history under its owner."
  (let ((*pgdata* (physical-adoption-owner-directory owner))
        (*physical-image-context* nil))
    (physical-rewind-check-reader owner)
    (unless (and (equalp (getf target :capture) (native-control-capture))
                 (equalp (getf target :history)
                         (timeline-read-history (getf target :timeline))))
      (error "native rewind target changed during shared WAL inspection"))))

(defun physical-rewind-check-origin-observation (owner receipt path)
  "Recheck the stopped target's exact durable origin receipt under its owner.
The clean-primary origin prover hashes through the target endpoint. Repeating
that full divergent suffix scan around a remote lease proof is unnecessary;
this narrow reread detects a changed receipt without weakening its first proof."
  (let ((*pgdata* (physical-adoption-owner-directory owner))
        (*physical-image-context* nil))
    (physical-rewind-check-reader owner)
    (unless (equalp receipt (physical-export-origin-read path))
      (error "native rewind target origin changed during shared WAL inspection"))))

(defun physical-rewind-shared-history-observation (owner source-root source-image origin-identity)
  "Validate the stopped target, verified source image and their shared fork.
The READY child checkpoint image can omit historical WAL before its base. The
leased remote path proves that interval against the source's retained root."
  (unless (and source-image *physical-image-context*)
    (error "native rewind requires a previously verified source image and its descriptor scope"))
  (let ((target (let ((*physical-image-context* nil))
                  (physical-rewind-inspect-primary owner))))
    (multiple-value-bind (origin receipt path)
        (let ((*physical-image-context* nil))
          (physical-prove-clean-primary-origin
           target origin-identity #'physical-rewind-check-reader
           :allow-controller-signal t))
      (let* ((manifest (getf (physical-reseed-image-check source-root source-image) :manifest))
             (source-timeline (getf manifest :timeline))
             (start (third (getf origin :identity)))
             (source-history (timeline-read-history source-timeline source-root)))
        (unless (and (= (getf target :system-id) (getf manifest :system-id))
                     (equalp (getf target :cluster-identity) (getf manifest :cluster-identity))
                     (/= (getf target :timeline) source-timeline))
          (error "native rewind requires matching cluster identities on different timelines"))
        (multiple-value-bind (common-timeline fork)
            (timeline-common-ancestor (getf target :history) source-history)
          (unless (and (= common-timeline (getf target :timeline))
                       fork (< start fork (getf target :end)) (< fork (getf manifest :end)))
            (error "native rewind requires retained shared WAL and complete divergent endpoints"))
          (physical-rewind-check-target-observation owner target)
          (values (list :system-id (getf target :system-id)
                        :cluster-identity (getf target :cluster-identity)
                        :common-timeline common-timeline :start start :fork fork
                        :target-end (getf target :end) :source-end (getf manifest :end)
                        :source-manifest-digest (getf source-image :manifest-digest))
                  target source-history receipt path))))))

(defun physical-rewind-prove-shared-history (owner source-root source-image origin-identity)
  "Compare the locked target and a supplied offline image byte for byte.
Unlike a remote READY checkpoint image, this offline comparator requires that
SOURCE-ROOT contain the complete historical interval through the fork."
  (multiple-value-bind (proof target source-history)
      (physical-rewind-shared-history-observation
       owner source-root source-image origin-identity)
    (let ((source-namespace (let ((*pgdata* source-root))
                              (nth-value 5 (wal-read-control-fields)))))
      (let ((*pgdata* (physical-adoption-owner-directory owner))
            (*physical-image-context* nil))
        (wal-check-shared-lineage-prefix
         (getf target :history) source-root source-history
         (getf proof :start) (getf proof :fork)
         :left-namespace (getf target :namespace)
         :right-namespace source-namespace)))
    (physical-rewind-check-target-observation owner target)
    (physical-reseed-image-check source-root source-image)
    proof))

(defun physical-rewind-prove-leased-origin
    (owner source-root source-image origin-identity client request)
  "Prove the stopped target's shared WAL against the READY retained root.
The target's durable export-origin receipt covers its pruned prefix. Local WAL
from that receipt through the fork is hashed under the stopped target owner;
the exact source lease independently proves the resulting base-to-fork digest.
This cooperative integrity proof does not claim literal remote byte equality."
  (multiple-value-bind (proof target source-history receipt path)
      (physical-rewind-shared-history-observation
       owner source-root source-image origin-identity)
    (declare (ignore source-history))
    (let* ((manifest (getf source-image :manifest))
           (fork (getf proof :fork))
           (proven (physical-export-origin-proven-lsn receipt))
           (history-text (bytes->string
                          (timeline-history-bytes (getf manifest :timeline) source-root))))
      (unless (<= (getf proof :start) proven fork)
        (error "rewind target origin proof extends beyond the shared fork"))
      (physical-rewind-check-target-observation owner target)
      (physical-rewind-check-origin-observation owner receipt path)
      (let ((digest (let ((*pgdata* (physical-adoption-owner-directory owner))
                          (*physical-image-context* nil))
                      (physical-adoption-hash-origin-suffix
                       receipt fork (getf target :history)
                       :namespace (getf target :namespace)))))
        (physical-rewind-check-target-observation owner target)
        (physical-rewind-check-origin-observation owner receipt path)
        (let ((root
                (pg-client-native-backup-lease-rewind-proof
                 client request manifest (getf source-image :manifest-digest)
                 (list :system-id (getf proof :system-id)
                       :base-timeline (getf proof :common-timeline)
                       :base (getf proof :start)
                       :manifest-digest (fourth origin-identity) :end fork)
                 history-text digest)))
          (physical-rewind-check-target-observation owner target)
          (physical-rewind-check-origin-observation owner receipt path)
          (physical-reseed-image-check source-root source-image)
          (append proof (list :root-id root :fork-digest digest)))))))

(defun physical-rewind-relation-offer (directory name)
  (let ((path (pgdata-resolve-path name directory)))
    (with-physical-image-input (stream path :element-type '(unsigned-byte 8))
      (let* ((fd (sb-sys:fd-stream-fd stream))
             (before (physical-image-file-facts fd))
             (size (sixth before))
             (buffer (make-array 65536 :element-type '(unsigned-byte 8)))
             (digest #xCBF29CE484222325))
        (loop with remaining = size
              while (plusp remaining)
              for count = (read-sequence buffer stream :end (min remaining (length buffer)))
              do (when (zerop count) (error "native rewind offer file was truncated"))
                 (setf digest (physical-store-update-digest-span digest buffer 0 count))
                 (decf remaining count))
        (unless (and (eq :eof (read-byte stream nil :eof))
                     (equal before (physical-image-file-facts fd))
                     (equal before (physical-image-file-facts -100 (namestring path))))
          (error "native rewind offer file changed"))
        (list name size digest)))))

(defun physical-rewind-page-name (relfilenode fork)
  (format nil "base/~d~a" relfilenode (ecase fork (:main "") (:visibility ".vm"))))

(defun physical-rewind-page-candidates (offers)
  (let ((candidates (make-hash-table :test #'equal))
        (remaining 256)
        (eligible offers))
    (loop for offset from 0 by +blcksz+
          while (and eligible (plusp remaining))
          do (setf eligible (remove-if (lambda (entry) (< (second entry) (+ offset +blcksz+)))
                                       eligible))
             (loop for (name) in eligible
                   while (plusp remaining)
                   do (setf (gethash (list name offset) candidates) t)
                      (decf remaining)))
    candidates))

(defun physical-rewind-filter-changed-pages (owner target fork candidates)
  "Scan target WAL from FORK through its endpoint and remove changed pages.
Remove a reset fork and clear all candidates for catalog changes."
  (let ((*pgdata* (physical-adoption-owner-directory owner))
        (*physical-image-context* nil))
    (multiple-value-bind (cursor files complete)
        (wal-scan-lineage
         (lambda (record timeline carrier)
           (declare (ignore timeline carrier))
           (let ((type (wal-record-type record)))
             (cond
               ((= type +wal-record-pages+)
                (dolist (image (wal-decode-page-images (wal-record-payload record)
                                                       (wal-record-end record)))
                  (remhash (list (physical-rewind-page-name (wal-page-image-relfilenode image)
                                                            (wal-page-image-fork image))
                                 (* +blcksz+ (wal-page-image-block image)))
                           candidates)))
               ((= type +wal-record-relation-reset+)
                (destructuring-bind (relation fork) (wal-decode-relation-reset record)
                  (let ((name (physical-rewind-page-name relation fork)))
                    (maphash (lambda (key value)
                               (declare (ignore value))
                               (when (equal name (first key)) (remhash key candidates)))
                             candidates))))
               ((member type (list +wal-record-catalog+ +wal-record-catalog-chunk+))
                (clrhash candidates))))
           nil)
         (getf target :history) fork (getf target :end) :namespace (getf target :namespace))
      (declare (ignore files))
      (unless (and complete (= cursor (getf target :end)))
        (error "rewind page map did not reach the target endpoint"))))
  candidates)

(defun physical-rewind-read-local-page (context name offset)
  "Read a complete local page through the held image context and recheck its file."
  (multiple-value-bind (parent leaf) (physical-image-parent context name)
    (call-with-physical-image-input-at
     parent leaf
     (lambda (input)
       (let* ((fd (sb-sys:fd-stream-fd input))
              (facts (physical-image-file-facts fd))
              (page (make-array +blcksz+ :element-type '(unsigned-byte 8))))
         (unless (and (<= (+ offset +blcksz+) (sixth facts))
                      (file-position input offset) (= (read-sequence page input) +blcksz+))
           (error "rewind local page no longer fits its relation"))
         (physical-rewind-check-file-observation fd parent leaf facts)
         page))
     :element-type '(unsigned-byte 8))))

(defun physical-rewind-page-offers (owner target fork offers context)
  "Offer digests of unchanged local candidate pages when a fork is known.
Read each page under the held target context."
  (when fork
    (let ((candidates (physical-rewind-filter-changed-pages
                       owner target fork (physical-rewind-page-candidates offers))))
      (loop for (name offset) in
                              (sort (loop for key being the hash-keys of candidates collect key)
                                    (lambda (left right)
                                      (if (equal (first left) (first right))
                                          (< (second left) (second right))
                                          (string< (first left) (first right)))))
            for page = (physical-rewind-read-local-page context name offset)
            collect (list name offset (physical-store-update-digest #xCBF29CE484222325 page))))))

(defun physical-rewind-capture-image (owner destination destination-fd client request &key fork)
  "Receive a source image using relation offers from the locked target.
Hold a read descriptor for the target and a receive descriptor for the image.
Offer unchanged pages selected from target WAL and reread requested pages through
the held descriptor. Reuse files only when name, size and digest match. Verify
the complete image and READY source lease, then recheck the target.
Return the manifest, lease record, reused files, reused pages and page offers."
  (let* ((target (physical-rewind-inspect-primary owner))
         (reused nil)
         (reused-pages nil))
    (call-with-physical-directory-root
     owner
     (lambda (root-fd anchored)
       (declare (ignore anchored))
       (call-with-physical-backup-image-directory
        root-fd
        (lambda (source-root)
          (let* ((source-context *physical-image-context*)
                 (*pgdata* source-root)
                 (*catalog* (getf target :catalog))
                 (offers
                   (loop for name in (sort (physical-bootstrap-relation-inventory) #'string<)
                         repeat +native-rewind-offer-limit+
                         collect (physical-rewind-relation-offer source-root name)))
                 (pages (physical-rewind-page-offers owner target fork offers source-context))
                 (offered (make-hash-table :test #'equal)))
            (dolist (entry offers)
              (setf (gethash (first entry) offered) entry))
            (multiple-value-bind (manifest record)
                (let ((*pgdata* (physical-adoption-owner-directory owner))
                      (*physical-image-context* nil))
                  (physical-backup-lease-capture-remote
                   destination client request :directory-fd destination-fd :rewind t :offers offers
                   :pages pages
                   :read-page (when pages
                                (lambda (name offset digest)
                                  (let ((entry (list name offset digest)))
                                    (unless (member entry pages :test #'equal)
                                      (error "native rewind source requested an unoffered page"))
                                    (push entry reused-pages)
                                    (physical-rewind-read-local-page source-context name offset))))
                   :reuse (when offers
                            (lambda (entry)
                              (destructuring-bind (name size digest) entry
                                (unless (equal entry (gethash name offered))
                                  (error "native rewind source requested an unoffered relation"))
                                (physical-image-copy-file source-context *physical-image-context*
                                                          name size digest)
                                (push entry reused))))))
              (physical-rewind-check-reader owner)
              (let ((*pgdata* (physical-adoption-owner-directory owner))
                    (*physical-image-context* nil))
                (unless (equalp (getf target :capture) (native-control-capture))
                  (error "native rewind target changed during capture")))
              (values manifest record (nreverse reused) (nreverse reused-pages) pages)))))))))

;; Copy a verified received stage into a separate empty incoming directory.
;; Check the original source is READY before and after the copy, and recheck the
;; journal, both images, and workspace identities.  The returned facts are
;; observations only: no install journal, moves, handoff, or startup retirement
;; are performed here.  Failed copies retain their partial incoming contents.

(defun physical-reseed-image-check-rewind-origin (owner client record source-root image)
  "Reprove any journaled rewind origin against the source image and lease.
Check the attempt journal before and after the proof."
  (let ((origin (getf record :rewind-origin)))
    (when origin
      (physical-reseed-require-journal owner record)
      (physical-rewind-prove-leased-origin owner source-root image origin client (getf record :request))
      (physical-reseed-require-journal owner record))))

(defun physical-reseed-prepare-image (owner incoming &key helper)
  (unless (eq (type-of owner) 'physical-reseed-owner)
    (error "reseed image preparation requires ordinary stopped-reseed ownership"))
  (let ((record (physical-reseed-attempt-recover owner)))
    (unless (and (eq :premanifest (getf record :phase)) (getf record :stage))
      (error "reseed preparation requires the original active attempt and frozen stage"))
    (call-with-physical-reseed-stage
     owner (getf (getf record :stage) :directory)
     (lambda (stage stage-facts stage-fd)
       (call-with-physical-reseed-stage
        owner incoming
        (lambda (incoming incoming-facts incoming-fd)
          (when (or (uiop:subpathp (pathname stage) (pathname incoming))
                    (uiop:subpathp (pathname incoming) (pathname stage)))
            (error "reseed incoming workspace must be separate from its stage"))
          (physical-reseed-image-check-mounts owner stage-fd incoming-fd)
          (call-with-physical-reseed-client
           owner record
           (lambda (client)
             (call-with-physical-backup-image-directory
              stage-fd
              (lambda (source-root)
                (let ((source-context *physical-image-context*)
                      (image (physical-reseed-image-check source-root)))
                  (physical-reseed-image-check-source client record image)
                  (physical-reseed-image-check-rewind-origin owner client record source-root image)
                  (physical-reseed-image-test-point :before-clone incoming)
                  (physical-reseed-require-journal owner record)
                  (physical-reseed-stage-facts owner stage stage-fd :expected stage-facts)
                  (physical-reseed-stage-facts owner incoming incoming-fd :empty t :expected incoming-facts)
                  (call-with-physical-backup-receive-directory
                   incoming-fd
                   (lambda (target-root)
                     (let ((target-context *physical-image-context*))
                       (dolist (entry (getf image :files))
                         (destructuring-bind (name size digest) entry
                           (physical-image-copy-file source-context target-context name size digest)))
                       (physical-reseed-image-check target-root image)
                       (physical-reseed-image-test-point :after-clone incoming)
                       (let ((*physical-image-context* source-context))
                         (physical-reseed-image-check source-root image))
                       (physical-reseed-image-check-source client record image)
                       (physical-reseed-require-journal owner record)
                       (physical-reseed-image-check target-root image)
                       (physical-reseed-stage-facts owner stage stage-fd :expected stage-facts)
                       (physical-reseed-stage-facts owner incoming incoming-fd :expected incoming-facts)
                       (list :incoming incoming-facts :stage stage-facts
                             :manifest (getf image :manifest)
                             :manifest-digest (getf image :manifest-digest)
                             :files (physical-reseed-image-file-facts target-root image)))))))))
           :helper helper))
        :empty t))
     :empty nil :expected (getf record :stage))))
