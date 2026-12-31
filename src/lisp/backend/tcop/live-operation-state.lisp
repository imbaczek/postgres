;;;; Track SQL ownership across admission, frontend waits, reload and shutdown.

(in-package #:pg)

;; Among reload paths, only code reload uses this admission protocol.

;; A reload closes admission to SQL operations and waits for current queries to
;; leave before redefining functions used by backend threads.
(defvar *live-operation-lock*
  (sb-thread:make-mutex :name "pg live operation lock"))
(defvar *live-operation-cv*
  (sb-thread:make-waitqueue :name "pg live operation condition"))
(defvar *live-operation-admission-open* t)

(defvar *live-operation-terminal-shutdown* nil)

(defvar *live-operation-shutdown-drain-open* nil)

(defvar *live-operation-shutdown-drain-check* nil)

(defvar *live-operation-drain-open* nil)
(defvar *live-operation-count* 0)
(defvar *live-operation-backend-counts* (make-hash-table :test #'eq))
(defvar *live-operation-depth* 0)

(defstruct live-operation-token
  "Ownership of one outer operation, whether active or parked.

BACKEND and THREAD identify the original owner.  SNAPSHOT-OWNERS records the
statement registrations captured while parked."
  backend thread lane
  (state :pending)
  snapshot-owners)

(defvar *live-operation-current-token* nil)

(defvar *live-operation-parked-p* nil)

(defvar *live-operation-parked* (make-hash-table :test #'eq)
  "Parked operation tokens, protected by *LIVE-OPERATION-LOCK*.")

(defvar *live-operation-park-generation* 0)

(defvar *live-operation-parking-test-hook* nil)

(defvar *live-operation-current-lane* nil)
(defvar *live-operation-check-cancel-p* nil)
(defvar *live-operation-quiescence-owner* nil)
(defvar *live-operation-quiescence-owner-thread* nil)
(defvar *live-operation-drain-backends* nil)
(defvar *live-operation-cleanup-backends* nil)
(defvar *live-operation-admission-wait-hook* nil)
(defvar *live-operation-pending-cancel-requests* nil)
(defvar *live-operation-cancel-request-admission-hook* nil)
(defvar *live-operation-before-open-hook* nil)

(defvar *live-operation-drain-cancel-check* nil)

(defvar *swank-listener-enabled-p* nil
  "The optional debugger evaluates outside normal operation admission.")
