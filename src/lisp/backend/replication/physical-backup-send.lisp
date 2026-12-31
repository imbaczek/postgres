;;;; Stream a staged base image as checksummed native COPY frames.

(in-package #:pg)

(defun physical-backup-file-header-image (entry tag)
  (destructuring-bind (name size digest) entry
    (let ((path (string->bytes name))
          (header (make-payload)))
      (unless (<= 1 (length path) 512) (error "native backup bundle path exceeds its bound"))
      (payload-push-byte header (char-code tag))
      (payload-push-u32 header (length path))
      (loop for byte across path do (payload-push-byte header byte))
      (replication-push-u64 header size)
      (replication-push-u64 header digest)
      header)))

(defun physical-backup-page-reference (offset digest)
  (let ((payload (make-payload)))
    (payload-push-byte payload (char-code #\P))
    (replication-push-u64 payload offset)
    (replication-push-u64 payload digest)
    payload))

(defun physical-backup-file-data (buffer count)
  (let ((payload (make-array (1+ count) :element-type '(unsigned-byte 8))))
    (setf (aref payload 0) (char-code #\D))
    (replace payload buffer :start1 1 :end2 count)
    payload))

(defun physical-backup-send-file (directory entry timeline emit &key pages)
  "Send a checked bundle file as a header, data frames and an end frame.
Compare each offered page digest with the source page before sending a reference.
Send source bytes on mismatch. Hash all source bytes and check the complete file
length and digest before sending the end frame."
  (destructuring-bind (name size expected-digest) entry
    (unless (and (physical-backup-bundle-path-p name timeline)
                 (typep size '(unsigned-byte 64))
                 (typep expected-digest '(unsigned-byte 64)))
      (error "invalid native backup bundle file"))
    (let ((header (physical-backup-file-header-image entry #\F))
          (digest #xCBF29CE484222325)
          (buffer (make-array 65535 :element-type '(unsigned-byte 8))))
      (multiple-value-bind (input actual-size)
          (open-bounded-regular-file (pgdata-resolve-path name directory) size)
        (unwind-protect
             (progn
               (unless (= size actual-size) (error "native backup bundle file length changed"))
               (funcall emit header)
               (loop with remaining = size
                     with offsets = (when pages
                                      (sort (loop for offset being the hash-keys of pages collect offset) #'<))
                     while (plusp remaining)
                     for offset = (- size remaining)
                     for offered = (when (eql offset (first offsets))
                                     (gethash (pop offsets) pages))
                     for extent = (cond (offered +blcksz+)
                                        (offsets (- (first offsets) offset))
                                        (t (length buffer)))
                     for count = (read-sequence buffer input :end (min remaining extent (length buffer)))
                     do (when (zerop count) (error "native backup bundle file was truncated"))
                        (setf digest (physical-store-update-digest-span digest buffer 0 count))
                        (let ((hash (and offered (= count +blcksz+)
                                         (physical-store-update-digest-span
                                          #xCBF29CE484222325 buffer 0 count))))
                          (funcall emit (if (and hash (= offered hash))
                                            (physical-backup-page-reference offset hash)
                                            (physical-backup-file-data buffer count))))
                        (decf remaining count))
               (unless (and (eq :eof (read-byte input nil :eof)) (= digest expected-digest))
                 (error "native backup bundle file changed"))
               (let ((end (make-payload)))
                 (payload-push-byte end (char-code #\E))
                 (funcall emit end)))
          (close input))))))

;; Send B (bundle header), F/D/E (file header, data and end), then Z
;; (count and checksum).  The checksum covers all preceding payloads, including
;; file checksums; it detects corruption and is not an authentication mechanism.
(defun physical-backup-send-bundle (directory manifest emit &key reuse expected-entries pages)
  (let* ((entries (physical-backup-bundle-entries directory manifest))
         (digest #xCBF29CE484222325))
    (when (and expected-entries (not (equal expected-entries entries)))
      (error "native backup bundle changed after capture verification"))
    (flet ((send (payload)
             (setf digest (physical-store-update-digest digest payload))
             (funcall emit payload)))
      (let ((header (make-payload)))
        (payload-push-byte header (char-code #\B))
        (loop for byte across (string->bytes "PGNATIVEBACKUP1") do (payload-push-byte header byte))
        (payload-push-u32 header (length entries))
        (send header))
      (dolist (entry entries)
        (if (and reuse (physical-backup-reuse-path-p (first entry)) (funcall reuse entry))
            (send (physical-backup-file-header-image entry #\R))
            (physical-backup-send-file directory entry (getf manifest :timeline) #'send
                                       :pages (and pages (gethash (first entry) pages))))))
    (let ((end (make-payload)))
      (payload-push-byte end (char-code #\Z))
      (payload-push-u32 end (length entries))
      (replication-push-u64 end digest)
      (funcall emit end))))

;; Once CopyOutResponse has been sent, a failure must end the connection.
;; Propagate a fatal condition so the outer command loop cannot send a second
;; error or ReadyForQuery.  Before COPY, ordinary query error handling applies.
(defun native-backup-command-condition (condition copy-mode)
  (let ((failure (if (typep condition 'pg-error) condition
                     (make-condition 'pg-error
                                     :sqlstate (if (typep condition 'wal-input-validation-error) "55000" "XX000")
                                     :message "native backup export failed"))))
    (if (and copy-mode (not (fatal-error-p failure)))
        (make-condition 'pg-error :sqlstate (pg-error-sqlstate failure)
                                  :message (pg-error-message failure) :severity "FATAL"
                                  :detail (pg-error-detail failure) :position (pg-error-position failure)
                                  :hint (pg-error-hint failure))
        failure)))

;; Own the temporary stage and offer PRODUCER a one-shot begin-copy callback.
;; Allocate the stage before CopyOutResponse, and delete it on every exit,
;; including before CopyDone and successful command completion.  After COPY
;; starts, report errors if possible and abort the stream before propagating.
(defun call-with-native-backup-copy-out (stream tag producer &key reuse pages retain-stage with-existing-image)
  (call-with-wal-sender-stream
   (lambda ()
     (let ((copy-mode nil))
       (labels ((begin-copy ()
                  (when copy-mode (error "native backup COPY already started"))
                  (let ((response (make-payload)))
                    (payload-push-byte response 1)
                    (payload-push-u16 response 0)
                    (setf copy-mode t)
                    (copy-write-frame stream #\H response)
                    (finish-output stream)))
                (send-image (directory)
                  (multiple-value-bind (manifest expected-entries retained)
                      (funcall producer directory #'begin-copy)
                    (unless copy-mode (error "native backup producer did not start COPY"))
                    (let ((image (or retained directory)))
                      (physical-bootstrap-test-point :before-stream image)
                      (physical-backup-send-bundle
                       image manifest
                       (lambda (payload) (copy-write-frame stream #\d payload) (finish-output stream))
                       :reuse reuse :pages pages :expected-entries expected-entries)))))
         (handler-case
             (progn
               (if with-existing-image
                   (funcall with-existing-image #'send-image)
                   (let ((stage nil))
                     (unwind-protect
                          (progn
                            (sb-sys:without-interrupts (setf stage (physical-backup-create-stage)))
                            (send-image stage))
                       (when stage (physical-backup-delete-stage stage :missing-ok retain-stage)))))
               (copy-write-frame stream #\c (make-payload))
               (send-command-complete stream tag)
               (send-ready-for-query stream (transaction-status-char)))
           (error (condition)
             (let ((failure (native-backup-command-condition condition copy-mode)))
               (when copy-mode
                 (when (open-stream-p stream)
                   (ignore-errors (send-error-response stream failure)))
                 (ignore-errors (close stream :abort t)))
               (error failure)))))))
   :kind :backup))
