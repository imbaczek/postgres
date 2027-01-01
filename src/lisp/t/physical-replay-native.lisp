;;;; Private task-owned control hooks. This file is not a network WAL protocol.
(in-package #:pg)

(defvar *physical-test-restartpoint-due-function* (symbol-function 'physical-restartpoint-due-p))

(defun physical-test-restartpoint-thresholds (timeout wal-bytes)
  "Run the normal scheduling predicate with short thresholds for the process fixture."
  (setf (symbol-function 'physical-restartpoint-due-p)
        (lambda (applied floor now last-time configured-timeout configured-wal-bytes)
          (declare (ignore configured-timeout configured-wal-bytes))
          (funcall *physical-test-restartpoint-due-function*
                   applied floor now last-time timeout wal-bytes))))

(defun physical-test-export-wal (start-lsn path)
  (sb-thread:with-mutex (*wal-lock*)
    (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                              :if-exists :supersede)
      (wal-scan
       (lambda (record)
         (let* ((start (wal-record-start record))
                (length (- (wal-record-end record) start))
                (header (make-array 12 :element-type '(unsigned-byte 8)))
                (bytes (make-array length :element-type '(unsigned-byte 8))))
           (with-open-file (input (wal-segment-path (floor start +wal-segment-size+))
                                  :element-type '(unsigned-byte 8))
             (file-position input (mod start +wal-segment-size+))
             (assert (= length (read-sequence bytes input))))
           (wal-set-u64 header 0 start)
           (wal-set-u32 header 8 length)
           (write-sequence header out)
           (write-sequence bytes out)))
       start-lsn :end-lsn *wal-durable-lsn*)))
  *wal-durable-lsn*)

(defun physical-test-receive-file (path &key omit-last only-last)
  (let ((frames nil))
    (with-open-file (input path :element-type '(unsigned-byte 8))
      (loop while (< (file-position input) (file-length input))
            do (let ((header (make-array 12 :element-type '(unsigned-byte 8))))
                 (assert (= 12 (read-sequence header input)))
                 (let ((bytes (make-array (wal-u32 header 8) :element-type '(unsigned-byte 8))))
                   (assert (= (length bytes) (read-sequence bytes input)))
                   (push (cons (wal-u64 header 0) bytes) frames)))))
    (setf frames (nreverse frames))
    (dolist (frame (cond (omit-last (butlast frames))
                         (only-last (last frames))
                         (t frames)))
      (physical-recovery-receive (car frame) (cdr frame)))
    (physical-recovery-flush)))

(defun physical-test-crash-after-redo ()
  (let ((saw-pages nil))
    (setf *physical-replay-test-hook*
          (lambda (point record)
            (when (and (eq point :before-record)
                       (wal-page-contributor-record-p record))
              (setf saw-pages t))
            (when (and (eq point :after-redo) saw-pages)
              (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill))))))

(defun physical-test-crash-at-recovery-boundary (cut expected)
  "Check durable receipt before redo, then die at CUT on the last terminal.
Re-read both controls rather than trusting their in-memory frontiers."
  (let* ((store *physical-receive-store*)
         (target (physical-store-flushed-lsn store))
         (before nil))
    (assert (< *last-replay-lsn* target))
    (labels ((check-receipt ()
               (let ((probe (copy-physical-store store)))
                 (physical-store-load-control probe)
                 (assert (= target (physical-store-flushed-lsn probe)))
                 (assert (= (physical-store-flushed-digest probe)
                            (physical-store-flushed-digest store)))))
             (cut-here ()
               (assert before)
               (check-receipt)
               (let* ((control (physical-recovery-read-control *pgdata*))
                      (applied (getf control :applied)))
                 (assert (= applied *last-replay-lsn*
                            (if (eq cut :after-redo) before target)))
                 (assert (= (getf control :applied-timeline (getf control :timeline))
                            (physical-recovery-replay-timeline))))
               (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill)))
      (setf *physical-replay-test-hook*
            (lambda (point record)
              (when (= (wal-record-end record) target)
                (when (eq point :before-record)
                  (let ((type (wal-record-type record)))
                    (assert (ecase expected
                              (:commit (= type +wal-record-commit+))
                              (:catalog (wal-catalog-terminal-type-p type))
                              (:reset (= type +wal-record-clog-reset+)))))
                  (check-receipt)
                  (setf before *last-replay-lsn*)
                  (assert (< before target)))
                (when (eq point cut) (cut-here))))
            *physical-restartpoint-test-hook*
            (lambda (point)
              (when (eq point cut) (cut-here)))))))

(defun physical-test-complete-xid-epoch ()
  "Reserve the end of the first epoch without generating four billion transactions.
The disposable source is idle. Use normal WAL reservation, freeze and reset."
  (with-wal-critical
    (wal-settle-page-publications-under-lock)
    (sb-thread:with-mutex (*xid-lock*)
      (assert (and (null *active-xids*) (< *next-xid* +xid-cycle+)))
      (setf *next-xid* (1- +xid-cycle+))
      (xid-reserve-wal-batch-under-lock)
      (setf *next-xid* *xid-batch-end*)))
  (complete-xid-wraparound)
  (assert (= *next-xid* *xid-wrap-completed-through* (+ +xid-cycle+ +first-normal-xid+))))

(defun physical-test-error-after-redo ()
  (let ((saw-pages nil))
    (setf *physical-replay-test-hook*
          (lambda (point record)
            (when (and (eq point :before-record)
                       (wal-page-contributor-record-p record))
              (setf saw-pages t))
            (when (and (eq point :after-redo) saw-pages)
              (error "injected redo failure after mutation"))))))

(defun physical-test-hide-disk-table (directory name)
  "Hide a base table in an offline clone so startup checks its missing fork.
Avoid drop helpers because they would change WAL deletion state on the source."
  (let* ((*pgdata* (uiop:ensure-directory-pathname directory))
         (*catalog* (load-catalog))
         (database (gethash "postgres" (catalog-databases *catalog*)))
         (table (gethash name (database-tables database))))
    (unless table
      (error "test clone has no table ~a" name))
    ;; An orphaned index would fail catalog validation before the base fork check.
    (dolist (index (table-indexes table database))
      (remhash (pg-index-name index) (database-indexes database)))
    (remhash name (database-tables database))
    (wal-atomic-write-bytes (catalog-path) (catalog-image-bytes))))

(defun physical-test-verify-source-xids (&key generation)
  (let ((source (sb-thread:with-mutex (*xid-lock*)
                  (let ((source (copy-tree (getf *physical-recovery-state* :source-xids))))
                    (running-xacts-check-state source)
                    (assert (getf source :complete))
                    (assert (= *next-xid* (getf source :next-xid)))
                    (assert (= *last-replay-lsn* (getf source :through)))
                    source))))
    (when generation
      (let ((metadata (physical-restartpoint-read *physical-recovery-state*)))
        (assert (equal source (getf metadata :source-xids)))))
    (format t "source-xids: applied membership~a PASS~%"
            (if generation " and restartpoint generation" ""))))
