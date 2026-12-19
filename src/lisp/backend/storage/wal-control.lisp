;;;; Primary WAL control reads and durable publication.
(in-package #:pg)

(defun wal-read-control-fields ()
  "Read one bounded regular control image, returning NIL only when absent.
Reject extra lines before decoding its CRC and checkpoint metadata."
  (let ((path (wal-control-path)))
    (handler-case
        (with-input-from-string
            (stream (bytes->string (read-bounded-regular-file path (1+ +wal-control-maximum-bytes+) :minimum 1)))
          (let ((line (read-line stream nil nil)))
            (unless (and line (<= (length line) +wal-control-maximum-bytes+) (null (read-line stream nil nil)))
              (error "WAL control file ~a is corrupt" path))
            ;; Keep asynchronous interrupts out of the bounded decode and its
            ;; error converter; they can run again once the handler is gone.
            (sb-sys:without-interrupts
              (handler-case-noninterrupt (wal-decode-control-line line)
                                         (condition
                                          (error "WAL control file ~a is corrupt: ~a" path condition))))))
      (sb-posix:syscall-error (condition)
        (unless (= sb-posix:enoent (sb-posix:syscall-errno condition))
          (error condition))))))

(defstruct wal-control-template
  "Validated fields for repeated flushes under the primary WAL lock.
Both plists encode only numbers, symbols and lists. COPY-TREE isolates all
encoded fields from in-place changes. DURABLE is the validation floor."
  checkpoint durable timeline checkpoint-timeline snapshot metadata suffix pgdata writer)

(defun wal-control-template-matches-p (template checkpoint durable time)
  "A later durable position still covers every previously validated resource LSN."
  (and template
       (eq *pgdata* (wal-control-template-pgdata template))
       (eql checkpoint (wal-control-template-checkpoint template))
       (typep durable '(unsigned-byte 64))
       (>= durable (wal-control-template-durable template))
       (eq *wal-segment-namespace* :timeline)
       (eql *wal-insert-timeline* (wal-control-template-timeline template))
       (eql *wal-checkpoint-timeline* (wal-control-template-checkpoint-timeline template))
       (eql time (getf *wal-control-metadata* :state-time))
       (equal *wal-control-metadata* (wal-control-template-metadata template))
       (equal *wal-checkpoint-snapshot* (wal-control-template-snapshot template))))

(defun wal-save-control-fields (checkpoint-lsn durable-lsn)
  "Save WAL positions and update lifecycle metadata after atomic publication.
Descriptor-backed physical images resolve paths against a live context each time."
  (let* ((buffers (when (and (null *physical-image-context*) (pathnamep *pgdata*)
                             (sb-thread:holding-mutex-p *wal-lock*))
                    (wal-transaction-buffers-under-lock)))
         (template (when buffers (wal-transaction-buffers-control-template buffers)))
         (time (when *wal-control-metadata* (- (get-universal-time) 2208988800))))
    (when (wal-control-template-matches-p template checkpoint-lsn durable-lsn time)
      (funcall (wal-control-template-writer template)
               (wal-pack-control-image checkpoint-lsn durable-lsn (wal-control-template-suffix template)))
      (return-from wal-save-control-fields (values)))
    (let* ((metadata (when *wal-control-metadata*
                       (wal-refresh-control-metadata
                        *wal-control-metadata* (getf *wal-control-metadata* :db-state) time)))
           (suffix (wal-control-image-suffix checkpoint-lsn durable-lsn *wal-checkpoint-snapshot*
                                             *wal-insert-timeline* *wal-segment-namespace*
                                             metadata *wal-checkpoint-timeline*))
           (writer (prepare-wal-atomic-writer (wal-control-path)))
           (next (when buffers
                   (make-wal-control-template
                    :checkpoint checkpoint-lsn :durable durable-lsn :timeline *wal-insert-timeline*
                    :checkpoint-timeline *wal-checkpoint-timeline* :suffix suffix
                    :metadata (copy-tree metadata) :snapshot (copy-tree *wal-checkpoint-snapshot*)
                    :pgdata *pgdata* :writer writer))))
      (funcall writer (wal-pack-control-image checkpoint-lsn durable-lsn suffix))
      (setf *wal-control-metadata* metadata)
      (when buffers (setf (wal-transaction-buffers-control-template buffers) next))))
  (values))

(defun wal-save-durable-lsn (lsn)
  (when (< lsn *wal-durable-lsn*)
    (error "WAL durable LSN cannot move backwards from ~a to ~a"
           *wal-durable-lsn* lsn))
  (wal-save-control-fields *wal-checkpoint-lsn* lsn)
  (setf *wal-durable-lsn* lsn)
  (values))

(defun wal-save-checkpoint-control (lsn &optional snapshot clog-extent)
  (when (> lsn *wal-durable-lsn*)
    (error "WAL checkpoint LSN ~a is past durable LSN ~a" lsn *wal-durable-lsn*))
  ;; WAL-FLUSH retains the old copy. Publish a candidate only after page/CLOG sync.
  (let ((metadata
          (let ((*wal-checkpoint-snapshot* snapshot)
                (*wal-checkpoint-timeline* (if snapshot (getf snapshot :timeline) *wal-insert-timeline*))
                (*wal-control-metadata* (copy-list *wal-control-metadata*)))
            (when *wal-control-metadata*
              (if clog-extent
                  (setf (getf *wal-control-metadata* :checkpoint-clog-bytes) clog-extent)
                  (remf *wal-control-metadata* :checkpoint-clog-bytes)))
            (wal-save-control-fields lsn *wal-durable-lsn*)
            *wal-control-metadata*)))
    (setf *wal-control-metadata* metadata))
  (setf *wal-checkpoint-lsn* lsn
        *wal-checkpoint-snapshot* (copy-list snapshot)
        *wal-checkpoint-timeline* (if snapshot (getf snapshot :timeline) *wal-insert-timeline*))
  (values))
