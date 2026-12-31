;;;; Backend-private fork replacement, publication and abort cleanup.

(in-package #:pg)

(defstruct relation-replacement
  ;; PAGES owns private dirty references until abort or commit cleanup; the
  ;; original remains visible to other backends until publication.
  relfilenode fork (nblocks 0)
  (pages (make-hash-table :test #'eql)))

(defun current-relation-replacement (relfilenode fork)
  (let ((replacements (and *backend* (backend-relation-replacements *backend*))))
    (and replacements (gethash (list relfilenode fork) replacements))))

(defun call-with-replacement-page-lock (function)
  (if (eq (sb-thread:mutex-owner *wal-lock*) sb-thread:*current-thread*)
      (funcall function)
      (with-wal-page-state-lock (funcall function))))

(defun replacement-read-page (replacement block &optional scratch)
  "Return a private copy while the replacement still owns the dirty reference.
A spill can fill SCRATCH directly. A resident page must be copied under the
lock because the next write can retire it."
  (call-with-replacement-page-lock
   (lambda ()
     (let ((reference (gethash block (relation-replacement-pages replacement))))
       (when reference
         (let* ((key (wal-page-key (relation-replacement-relfilenode replacement)
                                   block (relation-replacement-fork replacement)))
                (page (wal-dirty-read-reference key reference nil scratch)))
           (if (eq page scratch) page (copy-private-page page scratch))))))))

(defun replacement-write-page (replacement block page &optional owned-p)
  (call-with-replacement-page-lock
   (lambda ()
     (sb-sys:without-interrupts
       (let* ((key (wal-page-key (relation-replacement-relfilenode replacement)
                                 block (relation-replacement-fork replacement)))
              (pages (relation-replacement-pages replacement))
              (reference
                (handler-case
                    (wal-dirty-new-reference key (wal-prepare-dirty-page page owned-p))
                  (wal-dirty-store-error (condition)
                    ;; The old reference is still owned and nothing has been published.
                    ;; Abort the private replacement without fencing shared WAL.
                    (ereport "58030" "~a" condition))))
              (old (gethash block pages)))
         (setf (gethash block pages) reference
               (relation-replacement-nblocks replacement)
               (max (1+ block) (relation-replacement-nblocks replacement)))
         (when old (wal-dirty-release-reference old))))))
  (values))

(defun discard-replacement-pages (replacement)
  (maphash (lambda (block reference)
             (declare (ignore block))
             (wal-dirty-release-reference reference))
           (relation-replacement-pages replacement))
  (clrhash (relation-replacement-pages replacement))
  (values))

(defun transaction-replace-relation (relfilenode)
  "Start an empty private relation while retaining the original pages for abort."
  (call-with-replacement-page-lock
   (lambda ()
     (let ((replacements
             (or (backend-relation-replacements *backend*)
                 (setf (backend-relation-replacements *backend*)
                       (make-hash-table :test #'equal)))))
       (dolist (fork '(:main :visibility))
         (let* ((key (list relfilenode fork))
                (previous (gethash key replacements))
                (replacement (make-relation-replacement :relfilenode relfilenode :fork fork)))
           (sb-sys:without-interrupts
             (when previous (discard-replacement-pages previous))
             (setf (gethash key replacements) replacement)))))))
  (heap-fsm-forget relfilenode)
  (values))

(defun backend-main-fork-replacement-nodes (backend)
  "Return main forks with private replacements owned by the committing backend."
  (let ((replacements (and backend (backend-relation-replacements backend))))
    (when replacements
      (loop for (node fork) being the hash-keys of replacements
            when (eq fork :main) collect node))))

(defun transaction-has-relation-replacements-p (backend)
  "Check private reset work from the owning backend or under the WAL lock."
  (let ((replacements (and backend (backend-relation-replacements backend))))
    (and replacements (plusp (hash-table-count replacements)))))

(defun publish-transaction-replacements-under-wal-lock (backend &optional direct-p)
  "Publish private pages and return owned fork-reset descriptors for commit.
The descriptors remain valid across the durable commit callback, which may
release the private replacements. Discarding cached pages costs work in the
staged cache, but does not scan the old physical relation."
  (let ((replacements (and backend (backend-relation-replacements backend)))
        (resets nil)
        (scratch nil))
    (when replacements
      (when (and direct-p (getf *wal-control-metadata* :page-checksum-version))
        (error "qualified relation replacement requires WAL"))
      (let ((nodes nil))
        (maphash (lambda (key replacement)
                   (declare (ignore key))
                   (pushnew (relation-replacement-relfilenode replacement) nodes :test #'eql))
                 replacements)
        (wal-discard-relation-pages-under-lock nodes))
      (maphash
       (lambda (key replacement)
         (declare (ignore key))
         (let ((node (relation-replacement-relfilenode replacement))
               (fork (relation-replacement-fork replacement)))
           (push (list node fork) resets)
           (when direct-p (smgr-reset-fork node fork))
           (maphash
            (lambda (block reference)
              (let* ((key (wal-page-key node block fork))
                     (page (wal-dirty-read-reference key reference nil
                                                     (or scratch (setf scratch (make-page))))))
                (if direct-p
                    (smgr-write node block page fork)
                    (let ((*wal-row-page-write-p* nil))
                      ;; REPLACEMENT-WRITE-PAGE already cleared the LSN and checksum.
                      ;; Treat both private pages and scratch as caller workspaces.
                      ;; WAL copies resident bytes and spills directly from PAGE.
                      (wal-dirty-install-page key page t)))))
            (relation-replacement-pages replacement))
           (when direct-p (smgr-fsync node fork))))
       replacements))
    (nreverse resets)))

(defun discard-transaction-replacements (backend &optional relfilenode)
  "Release private references for BACKEND, or only those for RELFILENODE."
  (let ((replacements (backend-relation-replacements backend)))
    (when replacements
      (call-with-replacement-page-lock
       (lambda ()
         (maphash (lambda (key replacement)
                    (let ((node (relation-replacement-relfilenode replacement)))
                      (when (or (null relfilenode) (eql relfilenode node))
                        (sb-sys:without-interrupts
                          (discard-replacement-pages replacement)
                          (remhash key replacements))
                        (heap-fsm-forget node))))
                  replacements)
         ;; Keep the empty table attached if cleanup fails so reset retries.
         (wal-dirty-close-empty-store)
         (when (zerop (hash-table-count replacements))
           (setf (backend-relation-replacements backend) nil))))))
  (values))
