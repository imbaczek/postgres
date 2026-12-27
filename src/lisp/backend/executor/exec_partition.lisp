;;;; exec_partition.lisp -- RANGE scans in the ordinary SELECT plan domain.

(in-package #:pg)

(defun partition-scan-member (source child)
  "Keep the logical source identity and offsets of the parent. Each leaf
gets its own reader registration, physical row descriptor and TOAST files."
  (let ((spec (make-select-relation-spec (pg-class-name child) (getf source :alias)
                                         child (getf source :offset))))
    (setf (getf spec :identity) (ensure-select-source-identity source)
          (getf spec :path) (make-select-scan-path :kind :seq-scan)
          (getf spec :environment-width) (getf source :environment-width)
          (getf spec :join-order-base) (getf source :join-order-base))
    spec))

(defun partition-scan-members (parent offset filter)
  "Resolve only possibly matching leaves under one catalog read lock.
The caller registers the entire set, including the parent, before I/O.
Admission revalidates the captured identities so a changed parent requires
planning the leaf set again."
  (let* ((descriptor (pg-class-partitioning parent))
         (matches (if (and filter (not (equal "off" (session-extra-setting-value "enable_partition_pruning"))))
                      (partition-qual-mask descriptor offset filter)
                      -1)))
    (with-catalog-read-lock
      ;; A changed parent invalidates this entire provisional plan at
      ;; admission. Avoid looking up names that could already be gone.
      (when (eq parent (lookup-table-by-name (pg-class-name parent)))
        (loop for bound across (partition-descriptor-ranges descriptor)
              for i from 0
              when (logbitp i matches)
                collect (partition-member-table bound))))))

(defun expand-partition-scans (prepared)
  "Keep all logical sources first, then append leaf scans for registration.
Rebasing a subquery adjusts their indexes like ordinary SeqScans. Only
prune on a single source. Null extension can make a WHERE clause true
after the join when no scanned row could have satisfied it."
  (let* ((relations (getf prepared :relations))
         (next (length relations))
         (leaves nil)
         (filter (unless (getf prepared :joins) (getf prepared :where))))
    (loop for owner on relations
          for source = (car owner)
          for parent = (getf source :table)
          when (and parent (pg-class-partitioning parent))
            do (let* ((only (getf source :only))
                      (children (unless only (partition-scan-members parent (getf source :offset) filter)))
                      (arms (loop for child in children
                                  do (push (partition-scan-member source child) leaves)
                                  collect (list nil (list :seq-scan next (pg-class-oid child)))
                                  do (incf next))))
                 (setf (getf (car owner) :partition-append) (list :append arms nil parent only))))
    (append relations (nreverse leaves))))

(defun partition-subplans-removed (node)
  "ONLY excludes descendants by syntax. Report no pruning count for it."
  (when (and (eq (first node) :append) (fourth node) (not (fifth node)))
    (- (length (partition-descriptor-ranges (pg-class-partitioning (fourth node))))
       (length (second node)))))
