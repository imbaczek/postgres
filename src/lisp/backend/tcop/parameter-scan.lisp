;;;; Prepared scan reuse, registration checks and relation admission.

(in-package #:pg)

(defstruct extended-parameter-scan plan bindings generation read-token columns formats relations nodes queryid
  terminal-rescan (builder #'bind-terminal-index-rescan))

(defun reusable-parameter-scan-p (ast relations prepared)
  "Recognize a parameterized index scan eligible for reuse across Binds.
Require one ordinary table, a plain index and column projections. Check
the query syntax as well as the chosen path to exclude routines, subqueries
and other dependencies outside the cached scan."
  (let* ((spec (first relations))
         (path (getf spec :path))
         (qual (getf ast :where)))
    (and path (plain-scan-projection-p ast relations)
         (eq (select-scan-path-kind path) :index-scan)
         (select-scan-path-parameter-expr path)
         (not (pg-index-predicate (select-scan-path-index path)))
         (not (index-has-expressions-p (select-scan-path-index path)))
         (reusable-scan-qualification-p qual (getf prepared :where)
                                        (select-scan-path-qual path)))))

(defun parameter-scan-reader-nodes (spec)
  "Capture the heap, scan index and optional TOAST pair from an admitted scan."
  (list* (pg-class-relfilenode (getf spec :table))
         (pg-index-relfilenode (select-reader-index spec))
         (getf spec :registered-toast-nodes)))

(defun parameter-scan-storage-current-p (spec nodes)
  "Check physical identities even if a descriptor was changed in place."
  (let ((table (getf spec :table))
        (index (select-reader-index spec)))
    (and index
         (eql (pg-class-relfilenode table) (first nodes))
         (eql (pg-index-relfilenode index) (second nodes))
         (toast-storage-current-p table (getf spec :registered-toast) (cddr nodes)))))

(defun reusable-parameter-scan-bindings-p (bindings)
  "Limit reuse to primary frontend readers of one plain relation.
Private name caches require an accepting boundary before registration."
  (and *backend-mutex-spins* bindings (not (recovery-in-progress-p))
       (not (backend-catalog-transaction *backend*))
       (not (backend-relation-replacements *backend*))
       (not (backend-relation-name-cache *backend*))
       (not (backend-portal-routine-catalog *backend*))
       (not (prepared-routine-bindings-calls bindings))
       (not (prepared-routine-bindings-regclass-literals bindings))
       (not (prepared-routine-bindings-virtual-relation-reads bindings))
       (prepared-routine-bindings-relations bindings)
       (= 1 (hash-table-count (prepared-routine-bindings-relations bindings)))))

(defun catalog-read-token-current-p (token)
  "Test catalog identity and revocation without inspecting shared descriptors."
  (and token (eq token *catalog-read-token*)
       (eq *catalog* (sb-ext:weak-pointer-value token))))

(defun parameter-scan-registration-check (cached spec nodes simple-plan)
  "Return NIL for a stale plan, T for ordinary admission or a revocable check.
An unlocked hit reads only session state and the token. Never inspect a
shared descriptor outside the mutex. Only cache the token after a
locked post-registration check of all descriptors and physical identities."
  (let* ((bindings *prepared-routine-bindings*)
         (generation (extended-parameter-scan-generation cached))
         (reuse (and (not simple-plan) (reusable-parameter-scan-bindings-p bindings)))
         (token (and reuse (extended-parameter-scan-read-token cached))))
    (if (and (catalog-read-token-current-p token)
             (eql generation *catalog-durable-generation*)
             (equal (prepared-routine-bindings-search-path bindings) (effective-sql-search-path)))
        token
        (with-catalog-read-lock
          (unless (transaction-select-relation-held-p (getf spec :table))
            (accept-relation-catalog-changes))
          (when (and (eql generation *catalog-durable-generation*)
                     (parameter-scan-storage-current-p spec nodes)
                     (if simple-plan
                         (and (null bindings)
                              (eq (extended-parameter-scan-plan cached) (simple-scan-plan-plan simple-plan)))
                         (prepared-routine-bindings-current-p bindings)))
            (cond
              (reuse
               (unless (catalog-read-token-current-p *catalog-read-token*)
                 (setf *catalog-read-token* (sb-ext:make-weak-pointer *catalog*)))
               *catalog-read-token*)
              (t t)))))))

(defun registered-parameter-scan-current-p (cached spec nodes check)
  "Recheck plan validity after reader registration, as in CheckCachedPlan.
Only a prior full check of this scan can authorize reuse. Registration can
wait behind DDL, so read the revocable token again after publishing the
reader. A writer invalidates it even when the catalog generation survives."
  (when (eq check (extended-parameter-scan-read-token cached))
    (sb-thread:barrier (:memory))
    (when (and (catalog-read-token-current-p check)
               (eql (extended-parameter-scan-generation cached) *catalog-durable-generation*))
      (return-from registered-parameter-scan-current-p t)))
  (with-catalog-read-lock
    (and (eql (extended-parameter-scan-generation cached) *catalog-durable-generation*)
         (parameter-scan-storage-current-p spec nodes)
         (revalidate-select-relation spec (getf spec :registered-toast) (cddr nodes))
         (or (eq check t)
             (and (catalog-read-token-current-p check)
                  (setf (extended-parameter-scan-read-token cached) check))
             (prepared-routine-bindings-current-p *prepared-routine-bindings*)))))

(defun call-with-current-parameter-scan (cached function &optional simple-plan)
  "Check dependencies around fresh reader registration. Keep the shared
plan read-only because another portal may still be executing it."
  (declare (dynamic-extent function))
  (let* ((plan (extended-parameter-scan-plan cached))
         (prepared (query-plan-prepared plan))
         (relations (extended-parameter-scan-relations cached))
         (nodes (extended-parameter-scan-nodes cached))
         (spec (first relations))
         (check (and (eq (extended-parameter-scan-builder cached) #'bind-terminal-index-rescan)
                     (eq (extended-parameter-scan-bindings cached) *prepared-routine-bindings*)
                     (parameter-scan-registration-check cached spec nodes simple-plan))))
    (when check
      (register-query-readers (relation-access-set nodes))
      (when (registered-parameter-scan-current-p cached spec nodes check)
        (values (funcall function plan (getf prepared :targets)
                         (extended-parameter-scan-columns cached) relations cached)
                t)))))

(defun capture-admitted-parameter-scan (plan relations generation columns formats &optional queryid)
  "Keep the validated access path and its storage identities for the next admission."
  (make-extended-parameter-scan
   :plan plan :queryid queryid :bindings *prepared-routine-bindings*
   :relations relations :nodes (parameter-scan-reader-nodes (first relations))
   :generation generation :columns columns :formats formats
   :terminal-rescan (bind-terminal-index-rescan plan relations)))
