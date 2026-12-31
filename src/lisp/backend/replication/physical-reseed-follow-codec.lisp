(in-package #:pg)

;;; Bounded structural codec for a private target follow record.  The original
;;; attempt includes credentials and must not be printed.  This module neither
;;; publishes a journal nor grants ownership, performs RPC, or activates follow.

(defun physical-reseed-follow-copy (record)
  "Return a private, canonical copy. Each phase requires every earlier
group. Cancellation can follow any valid prefix. The field check rejects
gaps and duplicates before a group borrows its checked predecessors."
  (physical-reseed-install-check-literal record)
  (let* ((keys (loop for key in record by #'cddr collect key))
         (phases (cond
                   ((member :retirement keys) '(:configuration :settlement :activation :retirement))
                   ((member :activation keys) '(:configuration :settlement :activation))
                   ((member :settlement keys) '(:configuration :settlement))
                   ((member :configuration keys) '(:configuration))))
         (groups (if (member :cancellation keys) (append phases '(:cancellation)) phases)))
    (physical-follow-check-plist record (append '(:version :attempt :install :base :generations) groups))
    (let ((result (%physical-reseed-follow-core-copy record)))
      (dolist (key groups result)
        (let* ((value (getf record key))
               (copy (ecase key
                       (:configuration (%physical-reseed-follow-configuration-copy value result))
                       (:settlement (%physical-reseed-follow-settlement-copy value result))
                       (:activation (%physical-reseed-follow-activation-copy value result))
                       (:retirement (%physical-reseed-follow-retirement-copy value result))
                       (:cancellation (physical-reseed-follow-cancellation-copy value result)))))
          (setf result (append result (list key copy))))))))

(defun physical-reseed-follow-activation-predecessor (record)
  ;; Validate only the core, configuration and settlement.  Later groups
  ;; must not become part of their own predecessor.
  (physical-reseed-follow-copy
   (append (physical-reseed-follow-core-projection record)
           (list :configuration (getf record :configuration)
                 :settlement (getf record :settlement)))))

(defun physical-reseed-follow-activation-copy (value record)
  ;; The image is (byte-count digest); entry describes the private active
  ;; file.  Building has no entry, staged has one, and activating advances
  ;; through steps 0 to 2 before active at step 2.
  ;; These are structural checks, not evidence that a file was published.
  (physical-reseed-install-check-literal (list value record))
  (physical-follow-check-plist value '(:phase :step :image :entry))
  (%physical-reseed-follow-activation-copy value (physical-reseed-follow-activation-predecessor record)))

(defun physical-reseed-follow-retirement-predecessor (record)
  ;; Validate against the core and all groups through activation, excluding
  ;; retirement itself.
  (physical-reseed-follow-copy
   (append (physical-reseed-follow-core-projection record)
           (loop for key in '(:configuration :settlement :activation)
                 append (list key (getf record key))))))

(defun physical-reseed-follow-retirement-copy (value record)
  ;; Retirement records the attempt-file identity and digest, with an archive
  ;; prefix in steps 0 to 2.  It requires active step 2; retired is step 2.
  ;; Retired permits final follow-fence removal; it does not say the fence
  ;; is already absent.
  (physical-reseed-install-check-literal (list value record))
  (physical-follow-check-plist value '(:phase :step :attempt-file))
  (%physical-reseed-follow-retirement-copy value (physical-reseed-follow-retirement-predecessor record)))

;; Check the bounded image and the reserve for remaining forward work.
;; Pending settlement without cancellation also needs room for the larger
;; terminal receipt.  Cancellation cleanup uses its separate capacity preflight.
(defun physical-reseed-follow-image (record)
  (let* ((record (physical-reseed-follow-copy record))
         (bytes (physical-backup-lease-encode-literal
                 "PGRESEEDFOLLOW1" record +physical-reseed-follow-maximum-bytes+)))
    (physical-reseed-follow-check-image-capacity
     record (length bytes) +physical-reseed-follow-maximum-bytes+)
    bytes))

(defun physical-reseed-follow-decode (bytes)
  (let ((record (physical-backup-lease-decode-literal
                 "PGRESEEDFOLLOW1" bytes +physical-reseed-follow-maximum-bytes+
                 #'physical-reseed-follow-copy)))
    ;; The literal decoder has normalized the record and required an exact
    ;; canonical re-encoding.  Its input length therefore checks capacity and
    ;; reserve without copying and rendering the record again.  This does not
    ;; establish authority to use the decoded record.
    (physical-reseed-follow-check-image-capacity
     record (length bytes) +physical-reseed-follow-maximum-bytes+)
    record))
