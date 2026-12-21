;;;; Admission pressure for retained primary WAL publication resources.
(in-package #:pg)

(declaim (special *logical-capture-memory-bytes* *query-temp-directory*))

(defstruct wal-pressure-ticket
  "A publication's retained resource counts, captured before FIFO handoff."
  (page-entries 0 :read-only t)
  (contributor-entries 0 :read-only t)
  (page-capacity 0 :read-only t)
  (contributor-capacity 0 :read-only t)
  (contributor-cells 0 :read-only t)
  (resets 0 :read-only t)
  (spool-bytes 0 :read-only t)
  (spool-records 0 :read-only t)
  (disk-references 0 :read-only t))

(defparameter *wal-publication-pressure-limits*
  (list :owners 16 :page-map-entries 4096 :contributor-map-entries 4096
        :page-map-capacity 8192 :contributor-map-capacity 8192
        :contributor-cells 16384 :resets 256
        :spool-bytes (* 32 1024 1024) :spool-records 512
        :scratch-disk-references 4096 :scratch-bytes (* 32 1024 1024)
        :cleanup-owners 24 :cleanup-entries 64 :temporary-paths 24
        :open-streams 24 :private-directories 24 :temporary-bytes (* 64 1024 1024))
  "Limits for asynchronous acceptance of retained publication resources.
They do not bound the transient allocation of an individual transaction.")

(defparameter *wal-publication-pressure-keys*
  '(:owners :page-map-entries :contributor-map-entries :page-map-capacity
    :contributor-map-capacity :contributor-cells :resets :spool-bytes :spool-records
    :scratch-disk-references :scratch-bytes :cleanup-owners :cleanup-entries
    :temporary-paths :open-streams :private-directories :temporary-bytes))

(defun wal-pressure-vector-valid-p (vector complete-p)
  (let ((length (ignore-errors (list-length vector))) (seen nil))
    (and length (evenp length)
         (loop for (key value) on vector by #'cddr
               always (and (member key *wal-publication-pressure-keys*)
                           (not (member key seen))
                           (push key seen)
                           (typep value '(integer 0))))
         (or (not complete-p) (= (length seen) (length *wal-publication-pressure-keys*))))))

(defun wal-publication-pressure-exceeded-p (footprint &optional (limits *wal-publication-pressure-limits*))
  ;; Production footprints and limits have the same complete key order.
  ;; Validate every pair even after a limit is exceeded. Partial or reordered
  ;; inputs use the general plist checks below.
  (loop with costs = footprint and bounds = limits and exceeded = nil
        for key in *wal-publication-pressure-keys*
        unless (and (consp costs) (eq key (pop costs))
                    (consp bounds) (eq key (pop bounds))
                    (consp costs) (typep (car costs) '(integer 0))
                    (consp bounds) (typep (car bounds) '(integer 0)))
          do (return)
        when (> (pop costs) (pop bounds)) do (setf exceeded t)
          finally (when (and (null costs) (null bounds))
                    (return-from wal-publication-pressure-exceeded-p exceeded)))
  (unless (and (wal-pressure-vector-valid-p footprint nil)
               (wal-pressure-vector-valid-p limits t))
    (wal-invalid-input "invalid WAL publication pressure vector"))
  (some (lambda (key) (> (getf footprint key 0) (getf limits key)))
        *wal-publication-pressure-keys*))

(defun wal-pressure-ticket-footprint (ticket &optional cost)
  "Add TICKET to a private footprint, or return its charges alone.
Summing into COST avoids constructing a plist for every queued owner."
  (unless (wal-pressure-ticket-p ticket) (wal-invalid-input "missing WAL publication pressure ticket"))
  (incf (getf cost :owners 0))
  (incf (getf cost :page-map-entries 0) (wal-pressure-ticket-page-entries ticket))
  (incf (getf cost :contributor-map-entries 0) (wal-pressure-ticket-contributor-entries ticket))
  (incf (getf cost :page-map-capacity 0) (wal-pressure-ticket-page-capacity ticket))
  (incf (getf cost :contributor-map-capacity 0) (wal-pressure-ticket-contributor-capacity ticket))
  (incf (getf cost :contributor-cells 0) (wal-pressure-ticket-contributor-cells ticket))
  (incf (getf cost :resets 0) (wal-pressure-ticket-resets ticket))
  (incf (getf cost :spool-bytes 0) (wal-pressure-ticket-spool-bytes ticket))
  (incf (getf cost :spool-records 0) (wal-pressure-ticket-spool-records ticket))
  (incf (getf cost :scratch-disk-references 0) (wal-pressure-ticket-disk-references ticket))
  (incf (getf cost :scratch-bytes 0) (* +blcksz+ (wal-pressure-ticket-disk-references ticket)))
  cost)

(defun wal-pressure-ticket-from-maps (pages contributors resets bytes records)
  (make-wal-pressure-ticket
   :page-entries (hash-table-count pages) :contributor-entries (hash-table-count contributors)
   :page-capacity (hash-table-size pages) :contributor-capacity (hash-table-size contributors)
   :contributor-cells (loop for xids being the hash-values of contributors sum (length xids))
   :resets (length resets) :spool-bytes bytes :spool-records records
   :disk-references (loop for reference being the hash-values of pages
                          count (and (wal-dirty-reference-p reference)
                                     (null (wal-dirty-reference-page reference))))))

(defun wal-project-publication-pressure (keys resets)
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((bytes 0) (records 0))
    (map-wal-primary-page-key-chunks
     keys
     (lambda (chunk image-bytes)
       (declare (ignore chunk))
       (incf bytes (+ +wal-primary-page-spool-prefix-size+ 4 image-bytes))
       (incf records))
     t)
    (wal-pressure-ticket-from-maps *wal-page-cache* *wal-page-cache-xids* resets bytes records)))

(defun wal-actual-publication-pressure (owner)
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (multiple-value-bind (bytes records)
      (logical-spool-resource-size (wal-page-publication-spool owner))
    (wal-pressure-ticket-from-maps
     (wal-page-publication-pages owner) (wal-page-publication-contributors owner)
     (wal-page-publication-resets owner) bytes records)))

(defun wal-incoming-pressure-exceeded-p (ticket &optional projected-p)
  "Keep temporary admission counts private to this limit check."
  (let ((cost (make-list (* 2 (length *wal-publication-pressure-keys*)) :initial-element 0)))
    (declare (dynamic-extent cost))
    (wal-publication-pressure-exceeded-p
     (wal-publication-pressure-footprint ticket projected-p cost))))

(defun wal-publication-pressure-footprint (&optional incoming projected-p scratch)
  "Count queued tickets and live domain resources, plus an optional incoming ticket.
Projection includes the expected owner and file resources for a new spool.
SCRATCH is private zeroed storage for two cells per pressure key."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((cost (or scratch (make-list (* 2 (length *wal-publication-pressure-keys*)) :initial-element 0))))
    (loop for key in *wal-publication-pressure-keys* for tail on cost by #'cddr
          do (setf (car tail) key))
    (loop for owner = *wal-pending-page-publication* then (wal-page-publication-next owner)
          while owner do
            (setf cost (wal-pressure-ticket-footprint (wal-page-publication-pressure-ticket owner) cost)))
    (when incoming (setf cost (wal-pressure-ticket-footprint incoming cost)))
    (when *wal-temp-cleanup-domain*
      (setf cost (query-temp-cleanup-domain-resource-counts (wal-temp-cleanup-domain-under-lock) cost)))
    (when (and incoming projected-p)
      (incf (getf cost :cleanup-owners))
      (when (> (wal-pressure-ticket-spool-bytes incoming) *wal-transaction-spool-memory-bytes*)
        (incf (getf cost :cleanup-entries))
        (incf (getf cost :temporary-paths))
        (incf (getf cost :open-streams))
        (unless *query-temp-directory* (incf (getf cost :private-directories)))
        (incf (getf cost :temporary-bytes)
              (+ (wal-pressure-ticket-spool-bytes incoming)
                 (* 8 (wal-pressure-ticket-spool-records incoming))))))
    cost))

(defun wal-preflight-publication-pressure (keys resets)
  "Project the incoming publication and settle predecessors if it exceeds a limit.
Return the revised ticket and whether this publication must complete synchronously
before asynchronous acceptance."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (flet ((project ()
           (let ((ticket (wal-project-publication-pressure keys resets)))
             (values ticket (wal-incoming-pressure-exceeded-p ticket t)))))
    (multiple-value-bind (ticket exceeded-p) (project)
      (if (and exceeded-p *wal-pending-page-publication*)
          (progn (wal-settle-page-publications-under-lock) (project))
          (values ticket exceeded-p)))))

(defun wal-publication-pressure-requires-flush-p (owner projection forced-p)
  "Recheck the prepared owner's actual cost before publication.
Force synchronous completion if the actual ticket exceeds its projection,
a limit is exceeded, or preflight already required it."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless (and (eq :stack (wal-page-publication-state owner))
               (wal-page-publication-prepared-p owner))
    (wal-invalid-input "pressure recheck requires an unpublished prepared owner"))
  (let ((actual (wal-page-publication-pressure-ticket owner)))
    (unless (and (wal-pressure-ticket-p actual) (wal-pressure-ticket-p projection))
      (wal-invalid-input "missing WAL publication pressure ticket"))
    (or forced-p
        ;; Matching tickets still require the live cleanup-domain check.
        (and (not (equalp actual projection))
             (let ((projected (wal-pressure-ticket-footprint projection)))
               (loop for (key value) on (wal-pressure-ticket-footprint actual) by #'cddr
                       thereis (> value (getf projected key 0)))))
        (wal-incoming-pressure-exceeded-p actual))))
