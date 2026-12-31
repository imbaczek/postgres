;;;; Control image encoding, metadata and retained archive reference validation.

(in-package #:pg)

(defun wal-split-fields (line)
  (loop with start = 0
        for end = (position #\Space line :start start)
        collect (subseq line start end)
        while end
        do (setf start (1+ end))))

(defparameter *wal-retained-reference-keys*
  '(:root-id :base-timeline :base :manifest-digest :end :end-digest))

(defun wal-retained-reference-valid-p (reference)
  "Check the six named fields of a retained archive reference."
  (and (listp reference) (= 12 (length reference))
       (let ((keys (loop for (key value) on reference by #'cddr collect key)))
         (and (= 6 (length (remove-duplicates keys)))
              (null (set-difference keys *wal-retained-reference-keys*))))
       (every (lambda (key) (typep (getf reference key) '(unsigned-byte 64)))
              '(:root-id :base :manifest-digest :end :end-digest))
       (typep (getf reference :base-timeline) '(integer 1 4294967295))
       (<= (getf reference :base) (getf reference :end))))

(defun parse-metadata-integer (text &key (radix 10))
  "Parse a metadata integer field, returning NIL on malformed input without swallowing interrupts."
  (handler-case-noninterrupt (parse-integer text :radix radix) (condition nil)))

(defun wal-decode-control-metadata (fields)
  "Decode lifecycle metadata and optional retained and resource extensions.
The resource extension uses tag R, encoded tuple, LSN and timeline. Store the
five integers as a list so EQUAL compares metadata without case-folding strings."
  (when (member (length fields) '(11 15 17 21))
    (let ((metadata
            (make-wal-control-metadata
             (parse-metadata-integer (eighth fields))
             (parse-metadata-integer (ninth fields))
             (parse-metadata-integer (tenth fields)))))
      (when (member (length fields) '(17 21))
        (setf metadata
              (append metadata
                      (list :retained-reference
                            (loop for key in *wal-retained-reference-keys*
                                  for field in (subseq fields 10 16)
                                  append (list key (parse-metadata-integer field)))))))
      (when (member (length fields) '(15 21))
        (let ((offset (if (= 21 (length fields)) 16 10)))
          (unless (equal "R" (nth offset fields))
            (error "invalid resource control extension tag"))
          (setf metadata
                (append metadata
                        (list :resource-parameters (resource-parameters-values (wal-resource-parameters-from-hex (nth (1+ offset) fields)))
                              :resource-lsn (parse-metadata-integer (nth (+ offset 2) fields))
                              :resource-timeline (parse-metadata-integer (nth (+ offset 3) fields)))))))
      (unless (wal-control-metadata-valid-p metadata)
        (error "invalid primary control metadata"))
      metadata)))

(defun wal-control-metadata-valid-p (metadata)
  "Check required fields and reject duplicate or unknown keys without copying the plist."
  (and (listp metadata) (member (length metadata) '(6 8 10 12 14 16 18 20))
       (loop for (key value . rest) on metadata by #'cddr
             always (and (not (loop for (other) on rest by #'cddr thereis (eq key other)))
                         (case key
                           ((:system-id :db-state :state-time
                                        :resource-parameters :resource-lsn :resource-timeline) t)
                           (:checkpoint-clog-bytes (typep value '(integer 0 1073741824)))
                           (:page-checksum-version (eql value 1))
                           (:logical-slot-evidence-digest
                            (and (getf metadata :retained-reference)
                                 (typep value '(unsigned-byte 64))))
                           (:retained-reference (wal-retained-reference-valid-p value)))))
       (typep (getf metadata :system-id) '(unsigned-byte 64))
       (typep (getf metadata :db-state) '(integer 0 6))
       (typep (getf metadata :state-time) '(signed-byte 64))
       (wal-control-resource-fields-valid-p metadata)))

(defun make-wal-control-metadata (system-id state &optional (time (- (get-universal-time) 2208988800)))
  "Build checked primary lifecycle metadata, using Unix seconds for TIME."
  (let ((metadata (list :system-id system-id :db-state state :state-time time)))
    (unless (wal-control-metadata-valid-p metadata) (error "invalid primary control metadata"))
    metadata))

(defun wal-refresh-control-metadata (metadata state &optional (time (- (get-universal-time) 2208988800)))
  "Change lifecycle state without losing existing durable metadata."
  (unless (wal-control-metadata-valid-p metadata)
    (error "invalid primary control metadata"))
  (append (make-wal-control-metadata (getf metadata :system-id) state time)
          (when (getf metadata :retained-reference)
            (list :retained-reference (copy-list (getf metadata :retained-reference))))
          (wal-copy-control-resource-fields metadata)
          (when (getf metadata :logical-slot-evidence-digest)
            (list :logical-slot-evidence-digest (getf metadata :logical-slot-evidence-digest)))
          (when (getf metadata :checkpoint-clog-bytes)
            (list :checkpoint-clog-bytes (getf metadata :checkpoint-clog-bytes)))
          (when (getf metadata :page-checksum-version)
            (list :page-checksum-version (getf metadata :page-checksum-version)))))

(defun wal-control-base-metadata (metadata)
  "Remove local-only control facts while retaining checksum intent for verified promotion.
Return the copied metadata and whether any field was removed."
  (let* ((copy (copy-list metadata))
         (removed-reference (remf copy :retained-reference))
         (removed-logical-evidence (remf copy :logical-slot-evidence-digest))
         (removed-clog-extent (remf copy :checkpoint-clog-bytes)))
    (values copy (or removed-reference removed-logical-evidence removed-clog-extent))))

(defun wal-control-checkpoint-copy-matches-p (checkpoint timeline snapshot)
  "Require a copy at every nonzero checkpoint and match its recorded position."
  (if (zerop checkpoint)
      (null snapshot)
      (and snapshot (= checkpoint (getf snapshot :end))
           (= timeline (getf snapshot :timeline)))))

(defun wal-control-field-bytes (fields)
  "Pack PGWAL6 and its nonempty ASCII fields and checksum into one buffer.
FORMAT builds intermediate strings and requires encoding the prefix twice."
  (let* ((size (1- (loop for field in fields
                         sum (1+ (if (integerp field) (wire-integer-size field) (length field))))))
         (bytes (make-array (+ size 10) :element-type '(unsigned-byte 8)))
         (offset 0))
    (dolist (field fields)
      (unless (zerop offset)
        (setf (aref bytes offset) (char-code #\Space))
        (incf offset))
      (if (integerp field)
          (store-wire-integer field bytes (incf offset (wire-integer-size field)))
          (loop for char across field
                do (setf (aref bytes offset) (char-code char))
                   (incf offset))))
    (let ((crc (wal-crc32 bytes 0 size)))
      (setf (aref bytes size) (char-code #\Space))
      (loop for shift from 28 downto 0 by 4
            do (setf (aref bytes (incf offset))
                     (char-code (digit-char (ldb (byte 4 shift) crc) 16))))
      (setf (aref bytes (1+ offset)) (char-code #\Newline)))
    bytes))

(defun wal-control-image-suffix (checkpoint durable snapshot timeline namespace metadata checkpoint-timeline)
  "Validate the entire control image and return the fields after the two LSNs."
  (unless (and (typep checkpoint '(unsigned-byte 64))
               (typep durable '(unsigned-byte 64)) (<= checkpoint durable)
               (typep timeline '(integer 1 4294967295))
               (typep checkpoint-timeline '(integer 1 4294967295))
               (<= checkpoint-timeline timeline)
               (eq namespace :timeline)
               (or (null metadata)
                   (and (wal-control-metadata-valid-p metadata)
                        (wal-control-resource-position-valid-p metadata durable timeline)))
               (or (null snapshot) (wal-checkpoint-snapshot-valid-p snapshot))
               (wal-control-checkpoint-copy-matches-p checkpoint checkpoint-timeline snapshot))
    (error "invalid WAL control checkpoint copy"))
  (let ((reference (getf metadata :retained-reference))
        (parameters (wal-control-resource-parameters metadata))
        (digest (getf metadata :logical-slot-evidence-digest))
        (extent (getf metadata :checkpoint-clog-bytes)))
    (nconc (list timeline checkpoint-timeline "timeline"
                 (if snapshot (wal-checkpoint-snapshot-hex snapshot) "-"))
           (when metadata
             (list (getf metadata :system-id) (getf metadata :db-state) (getf metadata :state-time)))
           (when reference
             (mapcar (lambda (key) (getf reference key)) *wal-retained-reference-keys*))
           (when parameters
             (list "R" (wal-resource-parameters-hex parameters)
                   (getf metadata :resource-lsn) (getf metadata :resource-timeline)))
           (when digest (list "L" digest))
           (when extent (list (format nil "X~d" extent)))
           (when (getf metadata :page-checksum-version) (list "C1")))))

(defun wal-pack-control-image (checkpoint durable suffix)
  (wal-control-field-bytes (list* "PGWAL6" checkpoint durable suffix)))

(defun wal-encode-control-image (checkpoint durable snapshot
                                 &key (timeline 1) (namespace :timeline) metadata
                                   (checkpoint-timeline (if snapshot (getf snapshot :timeline) 1)))
  "Encode a CRC-bound control image with independent insertion/checkpoint TLIs.

PGWAL6 has eight fields without metadata and eleven with lifecycle metadata.
A retained reference adds six fields; resource metadata adds R, tuple hex, LSN
and timeline, giving 15 fields alone or 21 with a reference. Reference values
follow the fixed key order. Optional C1 adds one field for native checksum mode.
An optional X token records the locally fsynced CLOG byte extent. The CRC covers
all fields before the CRC itself."
  (wal-pack-control-image
   checkpoint durable
   (wal-control-image-suffix checkpoint durable snapshot timeline namespace metadata checkpoint-timeline)))

(defun wal-decode-control-line (line)
  "Decode a CRC-bound control image, including the optional native C1 mode.
The control CRC does not verify relation pages. Resource facts may be absent."
  (let* ((fields (and line (wal-split-fields line)))
         (extent-tail (if (equal "C1" (first (last fields 2))) 3 2))
         (extent-token (first (last fields extent-tail)))
         (extent-p (and extent-token (plusp (length extent-token))
                        (char= #\X (char extent-token 0))))
         (shape-fields (if extent-p (append (butlast fields extent-tail) (rest (last fields extent-tail))) fields))
         (checksum-p (member (length shape-fields) '(12 16 18 20 22 24)))
         (base-fields (if checksum-p (append (butlast shape-fields 2) (last shape-fields)) shape-fields))
         (logical-evidence-p (member (length base-fields) '(19 23)))
         (metadata-fields (if logical-evidence-p
                              (append (butlast base-fields 3) (last base-fields))
                              base-fields))
         (checkpoint (parse-metadata-integer (second fields)))
         (durable (parse-metadata-integer (third fields)))
         (timeline (parse-metadata-integer (fourth fields)))
         (checkpoint-timeline (parse-metadata-integer (fifth fields)))
         (namespace (cond ((equal (sixth fields) "legacy") :legacy)
                          ((equal (sixth fields) "timeline") :timeline)))
         (crc (parse-metadata-integer (car (last fields)) :radix 16)))
    (unless (and (equal "PGWAL6" (first fields))
                 (member (length metadata-fields) '(8 11 15 17 21))
                 (or (not checksum-p) (equal "C1" (first (last shape-fields 2))))
                 (or (not logical-evidence-p) (equal "L" (first (last base-fields 3))))
                 (typep checkpoint '(unsigned-byte 64))
                 (typep durable '(unsigned-byte 64)) (<= checkpoint durable)
                 (typep timeline '(integer 1 4294967295))
                 (typep checkpoint-timeline '(integer 1 4294967295))
                 (<= checkpoint-timeline timeline) namespace
                 crc (= crc (wal-crc32 (string->bytes (format nil "~{~a~^ ~}" (butlast fields))))))
      (error "corrupt WAL control image"))
    (when (eq namespace :legacy)
      (error "startup requires timeline-qualified WAL. Initialize a fresh cluster."))
    (let* ((payload (seventh fields))
           (snapshot (unless (equal payload "-")
                       (wal-checkpoint-snapshot-from-hex payload))))
      (unless (wal-control-checkpoint-copy-matches-p checkpoint checkpoint-timeline snapshot)
        (error "missing or mismatched checkpoint control copy"))
      (let ((metadata (wal-decode-control-metadata metadata-fields)))
        (when logical-evidence-p
          (setf metadata
                (append metadata
                        (list :logical-slot-evidence-digest
                              (parse-metadata-integer (first (last base-fields 2)))))))
        (when extent-p
          (unless metadata (error "transaction status extent requires primary control metadata"))
          (setf metadata (append metadata
                                 (list :checkpoint-clog-bytes (parse-integer extent-token :start 1)))))
        (when checksum-p
          (setf metadata (append metadata (list :page-checksum-version 1))))
        (unless (or (null metadata) (wal-control-metadata-valid-p metadata))
          (error "invalid primary control metadata"))
        (unless (wal-control-resource-position-valid-p metadata durable timeline)
          (error "resource facts exceed durable control coordinates"))
        (values checkpoint durable snapshot timeline checkpoint-timeline namespace metadata)))))
