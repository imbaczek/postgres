;;;; Base backup inventory, manifest validation and immutable metadata.

(in-package #:pg)

(defun physical-bootstrap-manifest-image (manifest)
  "Return an owned manifest image with its CRC envelope.
Encode the canonical text as UTF-8 once and calculate the CRC over those bytes."
  (let* ((payload (string->bytes (physical-bootstrap-manifest-text manifest)))
         (crc (wal-crc32 payload))
         (image (make-array (+ 28 (length payload)) :element-type '(unsigned-byte 8))))
    (%physical-bootstrap-write-manifest-envelope payload crc image)))

(defun recovery-decode-manifest (bytes)
  "Parse the bounded original manifest envelope and return its value and digest.
This checks bytes only and grants no filesystem authority."
  (unless (and (typep bytes '(vector (unsigned-byte 8)))
               (<= 1 (length bytes) (* 16 1024 1024)))
    (error "invalid physical recovery manifest bytes"))
  (let* ((newline (position 10 bytes))
         (header (and newline (bytes->string bytes :end newline))))
    (unless (and header (= (length header) 26)
                 (uiop:string-prefix-p "PGPHYSICALBACKUP1 " header)
                 (= (aref bytes (1- (length bytes))) 10))
      (error "invalid physical recovery manifest envelope"))
    (let* ((text-start (1+ newline))
           (text-end (1- (length bytes)))
           (crc (ignore-errors (parse-integer header :start 18 :radix 16))))
      (unless (and crc (= crc (wal-crc32 bytes text-start text-end)))
        (error "physical recovery manifest checksum mismatch"))
      (values (recovery-parse-manifest-text
               (bytes->string bytes :start text-start :end text-end))
              (physical-store-update-digest #xCBF29CE484222325 bytes)))))

(defun recovery-read-manifest (directory)
  "Check the envelope CRC before safely reading its bounded literal payload."
  (recovery-decode-manifest
   (recovery-read-bytes (merge-pathnames "physical-backup.manifest" directory))))

(defun recovery-history-file-timeline (name)
  "Return the timeline from a canonical child history path, or NIL if it is invalid."
  (when (and (stringp name) (= (length name) 23)
             (uiop:string-prefix-p "pg_wal/" name)
             (string= name ".history" :start1 15)
             (every (lambda (character) (find character "0123456789ABCDEF"))
                    (subseq name 7 15)))
    (let ((timeline (parse-integer name :start 7 :end 15 :radix 16)))
      (when (> timeline 1) timeline))))

(defun recovery-manifest-path-p (name &optional (timeline 1))
  "Check that NAME is a permitted base-image path for TIMELINE.
Child images may include history files no newer than their selected timeline."
  (and (stringp name)
       (or (member name '("PG_VERSION" "pg_xact" "global/pg_control"
                          "global/pg_catalog.dat" "global/pg_wal_control") :test #'equal)
           (bootstrap-scram-path-p name)
           (and (uiop:string-prefix-p "base/" name)
                (let* ((suffix (subseq name 5))
                       (digits (if (uiop:string-suffix-p suffix ".vm")
                                   (subseq suffix 0 (- (length suffix) 3)) suffix)))
                  (and (plusp (length digits)) (every #'digit-char-p digits))))
           (and (> timeline 1) (recovery-history-file-timeline name)
                (<= (recovery-history-file-timeline name) timeline))
           (and (uiop:string-prefix-p "pg_wal/" name)
                (uiop:string-suffix-p name ".wal")
                (let ((stem (subseq name 7 (- (length name) 4))))
                  (eql timeline (wal-parse-segment-name stem :timeline)))))))

(defun physical-manifest-checkpoint-start (manifest)
  (getf manifest :checkpoint-start))

(defun recovery-manifest-keys-valid-p (manifest)
  "Check the required keys and ordered optional suffix of a version 3 manifest."
  (let* ((keys (loop for (key value) on manifest by #'cddr collect key))
         (anchor (get-properties manifest '(:logical-base-anchor)))
         (copy (get-properties manifest '(:logical-slot-copy-id))))
    (and (eql 3 (getf manifest :version))
         (eql 1 (getf manifest :auth-policy-required))
         (member (getf manifest :checksum-intent) '(0 1))
         (or (not copy)
             (handler-case-noninterrupt
              (progn (logical-slot-parse-generation (getf manifest :logical-slot-copy-id)) t)
              (condition nil)))
         (equal keys (append '(:version :system-id :cluster-identity :timeline :checkpoint
                               :checkpoint-start :end :next-xid :source-pin :files)
                             '(:auth-policy-required :checksum-intent)
                             (when anchor '(:logical-base-anchor))
                             (when copy '(:logical-slot-copy-id)))))))

(defun recovery-check-manifest-schema (manifest)
  (unless (and (listp manifest)
               (recovery-manifest-keys-valid-p manifest)
               (typep (getf manifest :timeline) '(integer 1 4294967295))
               (typep (getf manifest :system-id) '(unsigned-byte 64))
               (stringp (getf manifest :cluster-identity))
               (plusp (length (getf manifest :cluster-identity)))
               (typep (getf manifest :checkpoint) '(integer 32 18446744073709551615))
               (= (getf manifest :checkpoint) (getf manifest :end))
               (typep (physical-manifest-checkpoint-start manifest) '(unsigned-byte 64))
               (wal-checkpoint-record-length-p
                (- (getf manifest :checkpoint) (physical-manifest-checkpoint-start manifest)))
               (typep (getf manifest :next-xid) '(integer 3 18446744073709551616))
               (wal-valid-replication-slot-name-p (getf manifest :source-pin))
               (listp (getf manifest :files)) (getf manifest :files))
    (error "unsupported or malformed physical recovery manifest"))
  (when (get-properties manifest '(:logical-base-anchor))
    (let ((fact (physical-logical-decode-base-anchor (getf manifest :logical-base-anchor))))
      (unless (physical-logical-fact-at-p fact (getf manifest :end) (getf manifest :timeline))
        (error "logical base anchor differs from its manifest frontier"))))
  (let ((names (make-hash-table :test #'equal)))
    (dolist (entry (getf manifest :files))
      (unless (and (listp entry) (= (length entry) 3)
                   (recovery-manifest-path-p (first entry) (getf manifest :timeline))
                   (typep (second entry) '(unsigned-byte 64))
                   (or (not (bootstrap-scram-path-p (first entry)))
                       (<= 1 (second entry) +bootstrap-scram-maximum-bytes+))
                   (typep (third entry) '(unsigned-byte 64))
                   (not (gethash (first entry) names)))
        (error "invalid or duplicate physical recovery file entry"))
      (setf (gethash (first entry) names) t)))
  (when (and (> (getf manifest :timeline) 1)
             (not (find (concatenate 'string "pg_wal/" (timeline-history-filename (getf manifest :timeline)))
                        (getf manifest :files) :key #'first :test #'equal)))
    (error "child physical recovery manifest lacks its timeline history"))
  manifest)

;; In a receive scope, resolve and read through held descriptors; ordinary
;; recovery retains its pathname and symlink checks.

(defun recovery-check-manifest-files (manifest directory)
  "Verify every declared immutable base file before any storage initializer runs."
  (let ((root (if *physical-image-context* directory (truename directory)))
        (buffer (make-array 65536 :element-type '(unsigned-byte 8))))
    (dolist (entry (getf manifest :files))
      (destructuring-bind (name length digest) entry
        (let ((path (pgdata-resolve-path name root))
              (actual #xCBF29CE484222325))
          (unless (or *physical-image-context* (equal path (truename path)))
            (error "symlink in physical recovery image"))
          (with-physical-image-input (stream path :element-type '(unsigned-byte 8))
            (unless (= length (physical-image-stream-length stream)) (error "physical recovery file length mismatch: ~a" name))
            (loop for count = (read-sequence buffer stream)
                  while (plusp count)
                  do (setf actual (physical-store-update-digest-span actual buffer 0 count))))
          (unless (= digest actual) (error "physical recovery file checksum mismatch: ~a" name)))))))

(defun physical-recovery-check-checkpoint-resources (snapshot metadata)
  "Validate checkpoint and copied control resource facts.
When the snapshot has facts, require an exact match and check their origin
timeline against selected history. A legacy snapshot without facts remains
unknown, even if the copied control has known resource metadata."
  (unless (and (wal-control-resource-fields-valid-p snapshot)
               (wal-control-resource-fields-valid-p metadata)
               (or (null (getf snapshot :resource-parameters))
                   (equal (wal-copy-control-resource-fields snapshot)
                          (wal-copy-control-resource-fields metadata))))
    (error "base checkpoint resource facts differ from copied control"))
  (if (getf snapshot :resource-parameters)
      (timeline-check-resource-origin snapshot (timeline-read-history (getf snapshot :timeline)))
      (wal-copy-control-resource-fields snapshot)))

;; Scoped verification enumerates the held child directories.  Its inventory
;; check describes this verification, not a later installation of the image.

;; Check the exact immediate contents of the base image directories against
;; the manifest.  Metadata checks can be used separately when an installation
;; has already proved a different, complete namespace.
(defun recovery-check-image-directories (manifest directory)
  (let ((names (sort (mapcar #'first (getf manifest :files)) #'string<)))
    (dolist (subdirectory '("base/" "global/" "pg_wal/"))
      (let* ((path (pgdata-resolve-path subdirectory directory))
             (actual (sort (mapcar (lambda (file)
                                     (concatenate 'string subdirectory (file-namestring file)))
                                   (if *physical-image-context*
                                       (directory-entry-names path :follow-symlinks t)
                                       (uiop:directory-files path))) #'string<))
             (expected (remove-if-not
                        (lambda (name) (uiop:string-prefix-p subdirectory name)) names)))
        (unless (and (null (uiop:subdirectories path)) (equal expected actual))
          (error "unexpected files in physical recovery directory ~a" subdirectory))))
    t))

;; Check the image's catalog, checkpoint and reservation facts.  This does not
;; establish the exact contents of the image directories.
(defun recovery-check-image-metadata-facts (manifest directory)
  "Bind catalog identity, declared file inventory, WAL checkpoint and XID reservation."
  (let* ((*pgdata* directory)
         (*catalog* (load-catalog))
         (*wal-checkpoint-lsn* (getf manifest :checkpoint))
         (*wal-durable-lsn* (getf manifest :end))
         (control-fields (multiple-value-list (wal-read-control-fields)))
         (*wal-checkpoint-snapshot* (third control-fields))
         (*wal-insert-timeline* (fourth control-fields))
         (*wal-checkpoint-timeline* (fifth control-fields))
         (*wal-segment-namespace* (sixth control-fields))
         (names (sort (mapcar #'first (getf manifest :files)) #'string<)))
    (unless (and (= *wal-insert-timeline* *wal-checkpoint-timeline* (getf manifest :timeline))
                 (or (= *wal-insert-timeline* 1) (eq *wal-segment-namespace* :timeline))
                 (equal (catalog-cluster-identity *catalog*) (getf manifest :cluster-identity))
                 (= (catalog-system-identifier) (getf manifest :system-id))
                 (gethash "postgres" (catalog-databases *catalog*))
                 (equal names (physical-bootstrap-inventory)))
      (error "physical recovery catalog identity or inventory mismatch"))
    (physical-recovery-check-checkpoint-resources *wal-checkpoint-snapshot* (seventh control-fields))
    (with-physical-image-input (stream (pgdata-resolve-path "PG_VERSION" directory))
      (unless (and (equal "16" (read-line stream nil nil)) (null (read-line stream nil nil)))
        (error "unsupported native physical recovery data version")))
    (multiple-value-bind (checkpoint durable) (wal-read-control-fields)
      (unless (and (eql checkpoint *wal-checkpoint-lsn*) (eql durable *wal-durable-lsn*)
                   (= (physical-manifest-checkpoint-start manifest) (wal-checkpoint-record-start)))
        (error "physical recovery WAL control differs from manifest")))
    (unless (and (not (probe-file (xid-wrap-marker-path)))
                 (<= (getf manifest :next-xid) (load-next-xid)))
      (error "physical recovery XID reservation mismatch"))
    (physical-source-pin-check-wal
     (make-physical-source-pin :name (getf manifest :source-pin)
                               :system-id (getf manifest :system-id) :timeline (getf manifest :timeline)
                               :consistent-lsn *wal-checkpoint-lsn*
                               :restart-lsn (physical-manifest-checkpoint-start manifest)))
    *catalog*))

(defun recovery-check-image-metadata (manifest directory)
  (let ((catalog (recovery-check-image-metadata-facts manifest directory)))
    (recovery-check-image-directories manifest directory)
    catalog))

(defun physical-backup-bundle-path-p (name timeline)
  (or (member name '("physical-backup.manifest" "recovery.required" "physical-recovery.control"
                     "pg_hba.conf" "pg_ident.conf" "authentication.initialized") :test #'equal)
      (recovery-manifest-path-p name timeline)))

(defun physical-backup-reuse-path-p (name)
  (and (stringp name) (uiop:string-prefix-p "base/" name)
       (recovery-manifest-path-p name)))

(defun physical-backup-metadata-bounds ()
  "Return metadata size limits, including the shared recovery control maximum."
  `(("physical-backup.manifest" 16777216)
    ("recovery.required" 1024)
    ("physical-recovery.control" ,+physical-recovery-control-maximum-bytes+)
    ("pg_hba.conf" 1048576)
    ("pg_ident.conf" 1048576)
    ("authentication.initialized" 1024)))

(defun physical-backup-bundle-entries (directory manifest &key manifest-digest)
  (recovery-check-manifest-schema manifest)
  (when (get-properties manifest '(:logical-slot-copy-id))
    (error "ordinary native backup bundles cannot carry logical slot copy adjuncts"))
  (append
   (loop for (name maximum) in (physical-backup-metadata-bounds)
         for bytes = (read-bounded-regular-file (merge-pathnames name directory) maximum)
         for digest = (if (equal name "physical-backup.manifest")
                          (multiple-value-bind (actual hash) (recovery-decode-manifest bytes)
                            (unless (and (equal manifest actual)
                                         (or (null manifest-digest) (= manifest-digest hash)))
                              (error "native backup bundle manifest changed"))
                            hash)
                          (physical-store-update-digest #xCBF29CE484222325 bytes))
         collect (list name (length bytes) digest))
   (getf manifest :files)))

(defun authentication-check-backup-policy (directory)
  "Require the marker and both canonical policy files when the backup manifest
requires them. Validate the files before allowing startup to create defaults."
  (when (authentication-entry-exists-p (merge-pathnames "physical-backup.manifest" directory))
    (let ((manifest (recovery-check-manifest-schema (recovery-read-manifest directory))))
      (when (find-if #'bootstrap-scram-path-p (getf manifest :files) :key #'first)
        (let ((*pgdata* directory))
          (read-bootstrap-scram-verifier)))
      (when (eql 1 (getf manifest :auth-policy-required))
        (authentication-check-marker directory)
        (hba-read-file (merge-pathnames "pg_hba.conf" directory))
        (ident-read-file (merge-pathnames "pg_ident.conf" directory))
        t))))
