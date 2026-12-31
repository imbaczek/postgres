;;;; Select MERGE actions and stream matching source and target pairs.

(in-package #:pg)

(defun validate-merge-when-clauses (arms)
  "Reject arms after an unconditional arm of the same match kind."
  (let ((terminal-kinds nil))
    (dolist (arm arms)
      (let ((kind (getf arm :match)))
        (when (member kind terminal-kinds)
          (ereport "42601" "unreachable WHEN clause specified after unconditional WHEN clause"))
        (unless (getf arm :condition)
          (push kind terminal-kinds))))))

(defun select-merge-when-clause (arms kind environment)
  "Return the first eligible analyzed arm, including an explicit DO NOTHING."
  (find-if (lambda (arm)
             (and (eq (getf arm :match) kind)
                  (let ((condition (getf arm :condition)))
                    (or (null condition)
                        (with-dml-expression-evaluation
                          (true-p (eval-expr condition environment)))))))
           arms))

(defun merge-hash-join-keys (prepared target-width source-width)
  "Use the SELECT hash-join key rules when equality covers MERGE's entire ON clause."
  (multiple-value-bind (keys residual)
      (hash-join-key-slots (list :left-width target-width :right-width source-width
                                 :qual (getf prepared :on)))
    (unless residual keys)))

(defun stream-merge-nested-candidates (prepared table source-width function)
  "Offer ON matches and needed unmatched rows from the statement snapshot.
FUNCTION receives the match kind, target tuple, source row and combined values."
  (let* ((arms (getf prepared :arms))
         (target (first (select-scope-relations (getf prepared :scope))))
         (target-presence (vector (select-relation-identity target)))
         (target-width (length (pg-class-columns table)))
         (empty-target (make-array target-width :initial-element +null+))
         (empty-source (make-array source-width :initial-element +null+))
         (on (getf prepared :on))
         (emit-target-only-p (find :not-matched-by-source arms :key (lambda (arm) (getf arm :match))))
         (emit-source-only-p (find :not-matched-by-target arms :key (lambda (arm) (getf arm :match))))
         (source-matches (when emit-source-only-p
                           (make-array 0 :element-type 'bit :adjustable t :fill-pointer 0)))
         (store (make-dml-source-replay (getf prepared :dml-source-plan))))
    (labels ((visit-source (callback)
               (let ((reader (make-query-replay-reader store))
                     (index 0))
                 (unwind-protect
                      (map-sql-iterator reader
                                        (lambda (source)
                                          (check-for-interrupts)
                                          (funcall callback source index)
                                          (incf index)))
                   (close-sql-iterator reader)))))
      (unwind-protect
           (progn
             (do-table-tuples (tuple table)
               (materialize-select-tuple table tuple *current-snapshot*)
               (let ((matched-p nil))
                 (visit-source
                  (lambda (source index)
                    (let* ((environment (concatenate 'vector (htup-values tuple) source))
                           (*query-row-presence*
                             (combine-query-row-presence target-presence *query-row-presence*))
                           (*query-row-origins*
                             (and *datum-origin-capture*
                                  (dml-row-origins tuple *query-row-origins* environment))))
                      (when (and source-matches (= index (length source-matches)))
                        (vector-push-extend 0 source-matches))
                      (when (with-dml-expression-evaluation
                              (true-p (eval-expr on environment)))
                        (setf matched-p t)
                        (when source-matches (setf (bit source-matches index) 1))
                        (funcall function :matched tuple source environment)))))
                 (when (and emit-target-only-p (not matched-p))
                   (let* ((environment (concatenate 'vector (htup-values tuple) empty-source))
                          (*query-row-presence* target-presence)
                          (*query-row-origins*
                            (and *datum-origin-capture* (dml-row-origins tuple nil environment))))
                     (funcall function :not-matched-by-source tuple empty-source environment)))))
             (when emit-source-only-p
               (visit-source
                (lambda (source index)
                  (when (or (>= index (length source-matches)) (zerop (bit source-matches index)))
                    (let* ((environment (concatenate 'vector empty-target source))
                           (*query-row-origins*
                             (when (and *datum-origin-capture* *query-row-origins*)
                               (let ((origins (make-array (length environment) :initial-element nil)))
                                 (replace origins *query-row-origins* :start1 target-width)
                                 origins))))
                      (funcall function :not-matched-by-target nil source environment)))))))
        (close-query-replay-store store)))))

(defun make-merge-target-iterator (table presence)
  "Scan target rows with a final slot carrying a spillable physical tuple ID."
  (let* ((rel (pg-class-relfilenode table))
         (columns (pg-class-columns table))
         (snapshot *current-snapshot*)
         (nblocks (buf-nblocks rel))
         (handle (make-buf-page-handle))
         (block 0)
         (pending nil))
    (make-sql-iterator
     (lambda ()
       (loop while (and (null pending) (< block nblocks))
             do (check-for-interrupts)
                (unwind-protect
                     (let ((page (buf-acquire-read-page handle rel block)))
                       (when page
                         (heapam-scan-page page block columns snapshot
                                           (lambda (tuple) (push tuple pending) nil))))
                  (sb-sys:without-interrupts (buf-release-page handle)))
                (incf block)
                (setf pending (nreverse pending)))
       (when pending
         (let* ((tuple (pop pending))
                (tid (btree-tid-key (htup-block tuple) (htup-offnum tuple))))
           (materialize-select-tuple table tuple snapshot)
           (values (concatenate 'vector (htup-values tuple) (vector tid)) t
                   (when *datum-origin-capture* (htup-origins tuple)) nil presence))))
     (lambda () (setf pending nil)))))

(defun make-merge-source-iterator (store)
  "Add a presence marker independently of the visible source values and origins."
  (let ((reader (make-query-replay-reader store)))
    (make-sql-iterator
     (lambda ()
       (multiple-value-bind (row present origins toast presence) (sql-iterator-next reader)
         (declare (ignore toast))
         (when present
           (values (concatenate 'vector row #(t)) t origins nil presence))))
     (lambda () (close-sql-iterator reader)))))

(defun stream-merge-hash-candidates (prepared table source-width keys function)
  "Use the shared spill-capable full join while keeping target TIDs outside SQL slots."
  (destructuring-bind (target-slots source-slots types) keys
    (let* ((arms (getf prepared :arms))
           (target (first (select-scope-relations (getf prepared :scope))))
           (presence (vector (select-relation-identity target)))
           (target-width (length (pg-class-columns table)))
           (source-start (1+ target-width))
           (store (make-dml-source-replay (getf prepared :dml-source-plan)))
           (join nil))
      (unwind-protect
           (progn
             (setf join
                   (make-hash-join-iterator
                    (make-merge-target-iterator table presence) (make-merge-source-iterator store)
                    target-slots source-slots types
                    :preserve-probe-width
                    (when (find :not-matched-by-source arms :key (lambda (arm) (getf arm :match)))
                      (1+ source-width))
                    :preserve-build-width
                    (when (find :not-matched-by-target arms :key (lambda (arm) (getf arm :match)))
                      source-start)))
             (map-sql-iterator
              join
              (lambda (row)
                (check-for-interrupts)
                (let* ((tid (aref row target-width))
                       (target-values (subseq row 0 target-width))
                       (source-end (+ source-start source-width))
                       (source (subseq row source-start source-end))
                       (kind (cond ((eq tid +null+) :not-matched-by-target)
                                   ((eq (aref row source-end) +null+)
                                    :not-matched-by-source)
                                   (t :matched)))
                       (tuple (unless (eq tid +null+)
                                (make-htup :block (packed-tid-block tid) :offnum (packed-tid-offset tid)
                                           :values target-values)))
                       (environment (concatenate 'vector target-values source))
                       (*query-row-origins*
                         (when *query-row-origins*
                           (concatenate 'vector (subseq *query-row-origins* 0 target-width)
                                        (subseq *query-row-origins* source-start source-end)))))
                  (funcall function kind tuple source environment)))))
        (when join (close-sql-iterator join))
        (close-query-replay-store store)))))

(defun stream-merge-candidates (prepared table source-width function)
  (let ((keys (merge-hash-join-keys prepared (length (pg-class-columns table)) source-width)))
    (if keys
        (stream-merge-hash-candidates prepared table source-width keys function)
        (stream-merge-nested-candidates prepared table source-width function))))
