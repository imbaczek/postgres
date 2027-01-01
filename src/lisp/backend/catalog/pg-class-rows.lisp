;;;; pg_class metadata, relation options and sequence rows.

(in-package #:pg)

(defun sql-class-index-reloptions (index)
  (let ((pages (pg-index-pages-per-range index)))
    (if pages
        (make-sql-array :element-type-id :text :elements (vector (format nil "pages_per_range=~d" pages))
                        :dimensions '(1) :lower-bounds '(1))
        +null+)))

(defun sql-class-autovacuum-reloptions (table &optional toast-p)
  "Expose explicit heap or owned TOAST policy in pg_class.reloptions."
  (let ((entries
          (loop for (key value) on (pg-class-autovacuum-options table) by #'cddr
                for toast-key = (car (rassoc key +toast-autovacuum-option-keys+))
                when (eq toast-p (not (null toast-key)))
                  collect (format nil "~(~a~)=~a"
                                  (or toast-key key)
                                  (catalog-autovacuum-option-text key value)))))
    (if entries
        (make-catalog-array :text entries)
        +null+)))

(defun sql-class-row (oid name kind columns &key (namespace 2200) (toast-oid 0) (filenode 0) partition-p has-children
                                              (identity #\n) has-index has-triggers (check-count 0) (reloptions +null+)
                                              (reltuples -1.0f0) (all-frozen 0) (all-visible 0) (pages 0) (frozen-xid 0) (row-type 0)
                                              (owner +bootstrap-role-oid+) (acl +null+)
                                              (bound-sql +null+) (index-method +sql-btree-access-method-oid+))
  (vector oid name namespace (char-code kind) columns (char-code identity) toast-oid partition-p
          0 (case kind
              ((#\r #\t) +sql-heap-access-method-oid+)
              ((#\i #\I) index-method)
              (otherwise 0))
          0 has-index (char-code #\p) check-count (char= kind #\v)
          has-triggers nil nil bound-sql reloptions reltuples all-frozen all-visible pages (ldb (byte 32 0) (or frozen-xid 0))
          owner filenode row-type has-children acl))

(defun sql-sequence-rows ()
  "Expose live sequence definitions. Supported sequences are bigint, uncached, and non-cycling."
  (with-write-lock
    (loop for sequence being the hash-values of (catalog-visible-sequences (current-database))
          collect (vector (pg-sequence-oid sequence) (type-oid :int8)
                          (pg-sequence-start-value sequence) (pg-sequence-increment sequence)
                          (pg-sequence-max-value sequence) (pg-sequence-min-value sequence)
                          1 nil))))

(defparameter +system-class-rows+
  (loop for entry in +sql-system-relations+
        collect (sql-class-row (sql-system-relation-descriptor-oid entry)
                               (sql-system-relation-descriptor-name entry)
                               (sql-system-relation-descriptor-kind entry)
                               (sql-system-relation-descriptor-attribute-count entry)
                               :namespace (sql-namespace-oid (sql-system-relation-descriptor-schema entry))))
  "Copy the fixed catalog descriptors. User tables and indexes below
always reflect the current transaction.")

(defun sql-user-class-row (name table trigger-tables indexed-tables)
  (let* ((toast (pg-class-toast table))
         (parent-oid (pg-class-oid table))
         (view-p (pg-class-view-definition table))
         (reltuples (pg-class-reltuples table))
         (vacuum-estimate (current-vacuum-page-estimate table)))
    (sql-class-row parent-oid name (table-relation-kind table)
                   (length (pg-class-columns table))
                   :owner (pg-class-owner table) :acl (or (pg-class-acl table) +null+)
                   :partition-p (not (null (pg-class-partition-bound table)))
                   :bound-sql (or (sql-partition-bound-encode
                                   (sql-partition-bound-value table)) +null+)
                   :has-children (and (pg-class-partitioning table)
                                      (pg-class-partition-has-children-hint table))
                   :row-type (or (pg-class-row-type-oid table) 0)
                   :toast-oid (if toast (pg-toast-oid toast) 0)
                   :filenode (or (pg-class-relfilenode table) 0)
                   :identity (if view-p #\n #\d)
                   :frozen-xid (if view-p 0 (pg-class-relfrozenxid table))
                   :has-index (if indexed-tables (gethash parent-oid indexed-tables)
                                  (not (null (table-indexes table))))
                   :has-triggers (gethash parent-oid trigger-tables)
                   :check-count (length (pg-class-checks table))
                   :reltuples (float (or reltuples -1) 1.0f0)
                   :pages (if (and (pg-class-partitioning table)
                                   (pg-class-statistics table))
                              -1 (or (fifth vacuum-estimate) 0))
                   :all-frozen (or (third vacuum-estimate) 0)
                   :all-visible (or (fourth vacuum-estimate) (third vacuum-estimate) 0)
                   :reloptions (sql-class-autovacuum-reloptions table))))

(defun sql-toast-class-rows (table toast)
  (let ((parent-oid (pg-class-oid table)))
    (let ((toast-name (format nil "pg_toast_~d" parent-oid))
          (estimate (current-vacuum-page-estimate toast)))
      (values (sql-class-row (pg-toast-oid toast) toast-name #\t 3
                             :namespace 99 :owner (pg-class-owner table) :has-index t :filenode (pg-toast-relfilenode toast)
                             :frozen-xid (pg-toast-relfrozenxid toast)
                             :pages (or (fifth estimate) 0)
                             :reltuples (if (sixth estimate) (float (sixth estimate) 1.0f0) -1.0f0)
                             :all-visible (or (fourth estimate) 0)
                             :all-frozen (or (third estimate) 0)
                             :reloptions (sql-class-autovacuum-reloptions table t))
              (sql-class-row (pg-toast-index-oid toast)
                             (concatenate 'string toast-name "_index") #\i 2 :namespace 99
                             :owner (pg-class-owner table) :filenode (pg-toast-index-relfilenode toast))))))

(defun sql-class-rows (&optional relation-name relation-oid)
  "Snapshot implemented catalog relations and persisted user objects."
  (with-write-lock
    (let ((database (current-database))
          (indexed-tables (unless (or relation-name relation-oid) (make-hash-table :test #'eql)))
          (index-owners (make-hash-table :test #'eql))
          (trigger-tables (make-hash-table :test #'eql))
          (rows nil))
      (flet ((needed (name oid)
               (and (or (null relation-name) (equal relation-name name))
                    (or (null relation-oid) (eql relation-oid oid)))))
        (dolist (row +system-class-rows+)
          (when (needed (svref row 1) (svref row 0))
            (push (copy-seq row) rows)))
        (catalog-map-visible-relations
         (lambda (name table)
           (declare (ignore name))
           (unless (= +bootstrap-role-oid+ (pg-class-owner table))
             (setf (gethash (pg-class-oid table) index-owners) (pg-class-owner table)))
           (dolist (constraint (pg-class-foreign-keys table))
             (when (pg-foreign-key-trigger-oids constraint)
               (setf (gethash (pg-class-oid table) trigger-tables) t
                     (gethash (pg-foreign-key-referenced-table-oid constraint) trigger-tables) t))))
         database :table)
        (catalog-map-visible-relations
         (lambda (name index)
           ;; Full scans know which tables have indexes directly from
           ;; this overlay. Avoid a linear OID search per index per table.
           (when indexed-tables (setf (gethash (pg-index-table-oid index) indexed-tables) t))
           (when (needed name (pg-index-oid index))
             (push (sql-class-row (pg-index-oid index) name (if (pg-index-partitioned-p index) #\I #\i)
                                  (length (index-attribute-specifications index))
                                  :owner (gethash (pg-index-table-oid index) index-owners +bootstrap-role-oid+)
                                  :index-method (index-am-oid (index-access-method (pg-index-method index)))
                                  :reloptions (sql-class-index-reloptions index)
                                  :partition-p (not (null (pg-index-parent-index-oid index)))
                                  :has-children (pg-index-partition-has-children-hint index)
                                  :filenode (or (pg-index-relfilenode index) 0))
                   rows)))
         database :index)
        (catalog-map-visible-relations
         (lambda (name table)
           (when (needed name (pg-class-oid table))
             (push (sql-user-class-row name table trigger-tables indexed-tables) rows))
           (let ((toast (pg-class-toast table)))
             ;; TOAST and its index are separate pg_class entries. A lookup
             ;; for either must not depend on matching the heap's name or OID.
             (when (and toast
                        (or (null relation-name) (eql (search "pg_toast_" relation-name) 0))
                        (or (null relation-oid) (eql relation-oid (pg-toast-oid toast))
                            (eql relation-oid (pg-toast-index-oid toast))))
               (multiple-value-bind (heap index) (sql-toast-class-rows table toast)
                 (dolist (row (list heap index))
                   (when (needed (svref row 1) (svref row 0)) (push row rows)))))))
         database :table)
        (maphash (lambda (name sequence)
                   (when (needed name (pg-sequence-oid sequence))
                     (push (sql-class-row (pg-sequence-oid sequence) name #\S 3) rows)))
                 (catalog-visible-sequences database)))
      (sort rows #'< :key (lambda (row) (aref row 0))))))
