;;;; exec_scan.lisp -- Visible tuple scans and scan and join row assembly.

(in-package #:pg)

(defmacro do-table-tuples ((tuple table &key relfilenode prefilter demand values-filter raw-filter decode-through) &body body)
  "Run BODY for visible tuples in TABLE, checking interrupts per tuple.

An already-bound RELFILENODE may be supplied when relation registration must
precede scanning. Registration and locking remain the caller's responsibility."
  (let ((table-value (gensym "TABLE-"))
        (rel (gensym "RELFILENODE-"))
        (columns (gensym "COLUMNS-"))
        (snapshot (gensym "SNAPSHOT-")))
    `(let* ((,table-value ,table)
            (,rel ,(or relfilenode `(pg-class-relfilenode ,table-value)))
            (,columns (pg-class-columns ,table-value))
            (,snapshot *current-snapshot*))
       (heapam-scan ,rel ,columns ,snapshot
                    (lambda (,tuple)
                      (check-for-interrupts)
                      ,@body)
                    ,@(when prefilter `(:prefilter ,prefilter :demand ,demand))
                    ,@(when values-filter `(:values-filter ,values-filter))
                    ,@(when raw-filter `(:raw-filter ,raw-filter))
                    ,@(when decode-through `(:decode-through ,decode-through))))))

(defun scan-select-index (table path snapshot callback &optional environment)
  "Scan matching index TIDs and pass visible heap tuples to CALLBACK.

Evaluate the parameter key once before restoring domain coverage; key evaluation
can itself park.  A new cursor restores coverage if an earlier park released it."
  (let* ((idx (select-scan-path-index path))
         (relfilenode (pg-class-relfilenode table))
         (key (select-scan-index-key table path environment)))
    (when key
      (call-with-current-select-index-domain
       (pg-index-relfilenode idx)
       (lambda ()
         (call-with-select-btree-cursor
          (pg-index-relfilenode idx) key
          (lambda (cursor lease)
            (call-with-select-index-cursor
             cursor lease
             (lambda (tid)
               (check-for-interrupts)
               (let ((tuple (heapam-get-tuple relfilenode (car tid) (cdr tid)
                                              (pg-class-columns table))))
                 (when (and tuple (htup-visible-p tuple snapshot))
                   (let ((row (materialize-select-tuple table tuple snapshot :demand *select-toast-demand*)))
                     (let ((*select-toast-demand* nil))
                       (funcall callback row))))))))))))))

(defun scan-select-path (table relfilenode path snapshot callback
                         &optional environment)
  (ecase (select-scan-path-kind path)
    (:seq-scan
     (heapam-scan relfilenode (pg-class-columns table) snapshot
                  (lambda (tuple)
                    (let* ((*toast-slice-current*
                             (and *select-toast-slice-plan*
                                  (select-row-toast-slice-context *select-toast-slice-plan* table
                                                                  (htup-values tuple) snapshot)))
                           (row (materialize-select-tuple table tuple snapshot :demand *select-toast-demand*)))
                      (let ((*select-toast-demand* nil)
                            (*select-toast-slice-plan* nil))
                        (funcall callback row))))))
    (:index-scan
     (scan-select-index table path snapshot callback environment))))

(defun scan-select-relation (relation path snapshot callback
                             &optional environment)
  "Scan a registered relation, including executor-backed virtual catalogs."
  (let ((row-source (getf relation :row-source))
        (table (getf relation :table)))
    (if row-source
        (dolist (row (funcall row-source))
          (check-for-interrupts)
          (when (eq (funcall callback row) :stop)
            (return-from scan-select-relation :stop)))
        (scan-select-path table (pg-class-relfilenode table) path snapshot
                          callback environment))))

(defun make-select-scan-row-placement (relations relation)
  "Return a row and origin placer for a scan with reordered join inputs."
  (when (getf relation :join-order-base)
    (let ((width (or (getf relation :environment-width)
                     (reduce #'+ relations :key (lambda (spec) (getf spec :width))
                                           :initial-value 0)))
          (offset (getf relation :offset)))
      (lambda (row origins)
        (let ((environment (make-array width :initial-element +null+))
              (placed-origins (when origins (make-array width :initial-element nil))))
          (replace environment row :start1 offset)
          (when placed-origins (replace placed-origins origins :start1 offset))
          (values environment placed-origins))))))

(defun make-select-result-row (environment where targets)
  "Apply WHERE before projecting ENVIRONMENT, retaining it for ORDER BY."
  (when (or (null where) (true-p (eval-expr where environment)))
    (cons (if (and (consp targets) (null (rest targets)))
              (vector (eval-expr (getf (first targets) :expr) environment))
              (map 'vector
                   (lambda (target)
                     (eval-expr (getf target :expr) environment))
                   targets))
          environment)))

(defun combine-select-join-environment (left right join)
  (if (getf join :reordered)
      (let* ((offset (getf join :right-offset))
             (environment (copy-seq left)))
        (replace environment right :start1 offset)
        environment)
      (concatenate 'vector left right)))

(defun combine-select-join-origins (left left-origins right right-origins join)
  "Combine origin slots using the same layout as the corresponding join values."
  (when (or left-origins right-origins)
    (combine-select-join-environment
     (or left-origins (make-array (length left) :initial-element nil))
     (or right-origins (make-array (length right) :initial-element nil))
     join)))

(defun null-extend-select-join-row (row origins null-row null-first-p capture-p)
  "Pad an unmatched join row and its optional origin vector on the missing side."
  (let* ((values (if null-first-p (concatenate 'vector null-row row)
                     (concatenate 'vector row null-row)))
         (padded-origins (when (and capture-p origins)
                           (make-array (length values) :initial-element nil))))
    (when padded-origins
      (replace padded-origins origins :start1 (if null-first-p (length null-row) 0)))
    (values values padded-origins)))

(defun qualify-select-join-pair (join qual left right left-origins right-origins
                                 left-presence right-presence capture-p presence-cache
                                 &optional qual-proven-p)
  "Return a matching joined row with its origins and source presence."
  (let* ((joined (combine-select-join-environment left right join))
         (origins (and capture-p (combine-select-join-origins left left-origins right right-origins join)))
         (presence (cached-query-row-presence left-presence right-presence presence-cache))
         (*query-row-origins* origins)
         (*query-row-presence* presence))
    (when (or qual-proven-p
              (let ((prefix (getf join :qual-prefix-width)))
                (if prefix
                    (let ((*query-row-origins*
                            (and origins (concatenate 'vector (make-array prefix :initial-element nil) origins))))
                      (true-p (eval-expr qual (concatenate 'vector (make-array prefix :initial-element +null+)
                                                           joined))))
                    (true-p (eval-expr qual joined)))))
      (values joined origins presence))))

(defun nested-loop-spool-memory (track-right-p)
  "Reserve half the work memory for right-row matches when the join needs them."
  (max 1 (if track-right-p
             (floor (effective-query-work-memory-bytes) 2)
             (effective-query-work-memory-bytes))))

(defun nested-loop-match-memory (spool-memory)
  "Use the remaining work memory for the match map, with a one-byte minimum."
  (max 1 (- (effective-query-work-memory-bytes) spool-memory)))
