;;;; Guard subscriber session ownership against concurrent partition DDL.

(in-package #:pg)

(defvar *logical-subscription-owners* (make-hash-table :test #'equal))

(defvar *logical-subscription-owner-lock*
  (sb-thread:make-mutex :name "subscriber session ownership"))

(defun reject-active-logical-subscriber (database)
  "Call under the write lock at DDL admission and again before publication.
A worker can claim the database while the new parent is still private."
  (when (sb-thread:with-mutex (*logical-subscription-owner-lock*)
          (loop for key being the hash-keys of *logical-subscription-owners*
                  thereis (equal (first key) (database-name database))))
    (ereport "0A000" "partition DDL is unsupported on an active logical subscriber")))

(defun logical-acquire-subscription-owner (slot)
  "Own one target subscription until this backend connection closes."
  (unless (and *backend* (wal-valid-replication-slot-name-p slot))
    (ereport "22023" "invalid subscription key"))
  (with-write-lock-if-needed
    (require-unpartitioned-session "logical subscription")
    (let ((key (list (backend-database *backend*) slot)))
      (sb-thread:with-mutex (*logical-subscription-owner-lock*)
        (let ((owner (gethash key *logical-subscription-owners*)))
          (when (and owner (not (eq owner *backend*)))
            (ereport "55006" "subscription ~s already has an active worker" slot))
          (setf (gethash key *logical-subscription-owners*) *backend*)))))
  t)

(defun logical-release-subscription-owner (backend)
  (sb-thread:with-mutex (*logical-subscription-owner-lock*)
    (loop for key being the hash-keys of *logical-subscription-owners*
            using (hash-value owner)
          when (eq owner backend) collect key into keys
            finally (dolist (key keys) (remhash key *logical-subscription-owners*))))
  (values))
