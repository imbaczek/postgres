;;;; Catalog snapshots and readable schema data for logical replication.

(in-package #:pg)

(defun catalog-sequence-state-data (sequence)
  (list :name (pg-sequence-name sequence)
        :oid (pg-sequence-oid sequence)
        :start (pg-sequence-start-value sequence)
        :increment (pg-sequence-increment sequence)
        :min (pg-sequence-min-value sequence)
        :max (pg-sequence-max-value sequence)
        :last (pg-sequence-last-value sequence)
        :called (pg-sequence-called-p sequence)))

(defun catalog-sequence-bootstrap-entry (sequence)
  (list :definition (catalog-sequence-definition-sql sequence)
        :state (catalog-sequence-state-data sequence)))

(defun catalog-sequence-bootstrap-snapshot (db)
  "Copy sequence definitions and state while the caller holds *WRITE-LOCK*."
  (sort (loop for sequence being the hash-values of (database-sequences db)
              collect (catalog-sequence-bootstrap-entry sequence))
        #'string< :key (lambda (entry) (getf (getf entry :state) :name))))

(defun catalog-replication-bootstrap-data (db &optional snapshot require-replayable-p)
  "Return supported schema and sequence state for the imported base snapshot.

Only table columns backed by the implemented int4/int8/varchar types, btree
indexes, and integer sequences are serialized, matching catalog SQL helpers and
the feature boundary in pg_dump.c's schema/data phases. Standalone index entries
carry their owning table, as pg_index.indrelid does in PostgreSQL's catalog.
REQUIRE-REPLAYABLE-P checks the exported snapshot for expressions that need
user-defined routines, which the logical bootstrap cannot restore."
  (when require-replayable-p
    (require-unpartitioned-database db "logical bootstrap"))
  (let ((tables (sort (loop for table being the hash-values of
                                                            (database-tables db)
                            unless (pg-class-view-definition table)
                              collect table)
                      #'string< :key #'pg-class-name))
        (sequences
          (if (and snapshot
                   (snapshot-sequence-state-captured-p snapshot)
                   (= (snapshot-sequence-database-oid snapshot)
                      (database-oid db)))
              (snapshot-sequence-states snapshot)
              (catalog-sequence-bootstrap-snapshot db))))
    (list :database-oid (database-oid db)
          :tables
          (mapcar (lambda (table)
                    (when (and require-replayable-p
                               (or (loop for column across (pg-class-columns table)
                                           thereis (and (not (pg-column-dropped-p column))
                                                        (catalog-expression-uses-routine-p
                                                         (pg-column-default-expression column))))
                                   (some (lambda (check)
                                           (catalog-expression-uses-routine-p
                                            (getf check :expression)))
                                         (pg-class-checks table))))
                      (ereport "0A000"
                               (format nil "logical bootstrap cannot export table ~S with a routine-backed default or CHECK constraint"
                                       (pg-class-name table))))
                    (list :name (pg-class-name table)
                          :sql (concatenate
                                'string "CREATE TABLE IF NOT EXISTS "
                                (subseq (catalog-table-definition-sql table db)
                                        (length "CREATE TABLE ")))))
                  tables)
          :indexes
          (loop for table in tables
                append (loop for index in (sort (table-indexes table db)
                                                #'string<
                                                :key #'pg-index-name)
                             when (and (pg-index-logical-visible-p index)
                                       (not (pg-index-constraint-p index)))
                               collect
                             ;; pg_index.indrelid records index ownership;
                             ;; preserve that relation before schema filtering.
                               (progn
                                 (when require-replayable-p
                                   (map-index-expression-routine-oids
                                    (lambda (oid)
                                      (declare (ignore oid))
                                      (ereport "0A000" "logical bootstrap cannot export routine-backed index ~s"
                                               (pg-index-name index)))
                                    index))
                                 (list :table-name (pg-class-name table)
                                       :name (pg-index-name index)
                                       :sql (catalog-standalone-index-definition-sql index table)))))
          :sequences sequences)))

(defun publication-definition-data (publication db)
  (list :database-oid (database-oid db)
        :name (pg-publication-name publication)
        :all-tables (pg-publication-all-tables-p publication)
        :generation (pg-publication-generation publication)
        :publish-actions (copy-list (pg-publication-publish-actions publication))
        :tables (if (pg-publication-all-tables-p publication)
                    (mapcar (lambda (name)
                              (list :name name
                                    :table-oid
                                    (pg-class-oid (gethash name
                                                           (database-tables db)))
                                    :filter nil))
                            (publication-selected-table-names publication db))
                    (copy-tree (pg-publication-tables publication)))
        :sequences
        (loop for name in (publication-sequence-names publication db)
              for sequence = (gethash name (database-sequences db))
              when sequence
                collect (list :name name
                              :oid (pg-sequence-oid sequence)
                              :start (pg-sequence-start-value sequence)
                              :increment (pg-sequence-increment sequence)
                              :last (pg-sequence-last-value sequence)
                              :called (pg-sequence-called-p sequence)))))

(defun write-catalog-readable-data (data stream)
  "Print catalog data using the existing readable S-expression format."
  (with-standard-io-syntax
    (let ((*print-readably* t) (*print-pretty* nil))
      (prin1 data stream))))

(defun catalog-readable-data-string (data)
  (with-output-to-string (stream)
    (write-catalog-readable-data data stream)))
