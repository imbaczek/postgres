;;;; Run the extended FETCH receiver against held rows and compare its wire output.
(in-package #:pg)

(cl-spec:defproperty fetch-span-matches-binary-row
    ((n (range integer 0 512)) (character-index (range integer 0 3))
                               (prefix (range integer 0 31)) (start (range integer 0 127)))
  (:about encode-select-data-row-span)
  (:trials (:normal 500))
  (let* ((value (make-string n :initial-element (char "aé猫🙂" character-index)))
         (encoded (string->bytes value))
         (begin prefix)
         (end (+ begin (length encoded)))
         (source (make-array (+ end 7) :element-type '(unsigned-byte 8) :initial-element 255))
         (length (+ start +single-field-data-row-overhead+ (length encoded)))
         (expected (make-array length :element-type '(unsigned-byte 8) :initial-element 165))
         (actual (copy-seq expected))
         (short (subseq actual 0 (1- length)))
         (*select-result-formats* #(1)))
    (replace source encoded :start1 begin)
    (and (= length (encode-small-select-data-row (vector value) '((:type :varchar)) expected start))
         (= length (encode-select-data-row-span source begin end actual start))
         (equalp actual expected)
         (not (encode-select-data-row-span source begin end short start))
         (every (lambda (octet) (= octet 165)) short))))

(rove:deftest fetch-stages-only-whole-data-rows
    (unit-check-property 'fetch-span-matches-binary-row :seed 2802 :profile :normal))

(defun call-with-test-held-cursor (values type function &optional (memory 65536))
  "Supply already materialized rows, leaving FETCH its own memory and spill owner."
  (let* ((*backend* (make-backend :database "postgres"))
         (*extended-query-state* (make-extended-query-state))
         (*query-work-memory-bytes* memory)
         (*query-temp-directory* (uiop:temporary-directory))
         (source (make-query-row-spool (* 16 1024 1024) nil t))
         (targets (list (list :type type)))
         (columns (mapcar #'target->result-column targets))
         (cursor (make-extended-portal :sql-cursor-p t :scroll-p t :hold-p t :held-p t
                                       :result-columns columns :scroll-spool source
                                       :hold-targets targets :hold-owner (make-query-execution-owner)))
         (statement (make-extended-statement :result-signature (extended-result-signature columns)))
         (portal (make-extended-portal :statement statement :result-columns columns :result-formats #(1))))
    (unwind-protect
         (progn
           (setf (gethash "held" (extended-query-state-portals *extended-query-state*)) cursor)
           (map nil (lambda (value) (query-row-spool-append source (vector value))) values)
           (query-row-spool-seal source)
           (funcall function cursor portal))
      (extended-close-portal portal)
      (extended-close-portal cursor)
      (close-query-row-spool source))))

(defun collect-held-fetch (portal count pack-p)
  "Serialize ordinary scalar rows with the normal encoder and copy borrowed runs before the next pull."
  (let* ((ast (list :type :fetch-cursor :name "held" :direction :forward :count count))
         (lease (when pack-p (list nil)))
         (packed (materialize-extended-fetch portal ast pack-p lease))
         (iterator (extended-portal-fetch-iterator portal))
         (output (make-array 100000 :element-type '(unsigned-byte 8)))
         (end 0) (runs 0))
    (call-with-query-execution-owner
     (extended-portal-fetch-owner portal)
     (lambda ()
       (loop for row = (sql-iterator-next iterator) while row
             do (if (= (length row) 2)
                    (let ((bytes (aref row 0)))
                      (replace output bytes :start1 end)
                      (incf end (length bytes))
                      (incf runs))
                    (setf end (encode-small-select-data-row
                               row (extended-portal-fetch-targets portal) output end))))))
    (values (subseq output 0 end) packed runs (eq iterator (car lease)))))

(rove:deftest fetch-run-replay-preserves-held-cursor-rows
    (let ((items (loop for i below 5600 collect (if (zerop (mod i 53)) +null+ (- 1000 i)))))
      (call-with-test-held-cursor
       (append items items) :int4
       (lambda (cursor portal)
         (let ((second (copy-extended-portal portal)))
           (unwind-protect
                (multiple-value-bind (reference packed runs leased)
                    (collect-held-fetch portal 5600 nil)
                  (rove:ok (and (not packed) (zerop runs) (not leased)))
                  (rove:ok (= (extended-portal-cursor-position cursor) 5600))
                  (multiple-value-bind (bytes count packets leased) (collect-held-fetch second :all t)
                    (rove:ok (and leased (= count 5600) (> packets 3)))
                    (rove:ok (equalp bytes reference))
                    (rove:ok (= (extended-portal-cursor-position cursor) 11201))))
             (extended-close-portal second)))))))

(rove:deftest held-fetch-quota-keeps-ordinary-record-accounting
    (let ((*query-temp-file-limit-bytes* 0))
      (call-with-test-held-cursor
       (loop for i below 1024 collect i) :int4
       (lambda (cursor portal)
         (rove:ok (signals-sqlstate-p "53400" (collect-held-fetch portal :all t)))
         (rove:ok (extended-portal-fetch-failed-p cursor))
         (rove:ok (signals-sqlstate-p "55000" (exec-fetch-cursor nil '(:name "held" :direction :forward :count 1))))
         (rove:ok (null (backend-fetch-wire-buffer *backend*)))))))

(rove:deftest fetch-run-backing-memory-survives-the-spill-transition
    (let* ((*backend* (make-backend :database "postgres"))
           (*query-temp-directory* (uiop:temporary-directory))
           (budget (* 64 1024))
           (spool (make-compact-query-row-spool budget))
           (lease (list nil)))
      (setf (query-row-spool-compact-buffer-size spool) (replay-buffer-limit spool))
      (with-query-temp-files ()
                             (unwind-protect
                                  (let* ((buffer (fetch-run-buffer spool lease))
                                         (free (- budget (query-row-spool-memory-bytes spool)))
                                         (row (vector (make-array free :element-type '(unsigned-byte 8) :initial-element 65))))
                                    (rove:ok (eq buffer (backend-fetch-wire-buffer *backend*)))
                                    (rove:ok (plusp free))
                                    ;; A fallback row slightly larger than the unreserved space
                                    ;; must spill even though the row by itself fits in memory.
                                    (rove:ok (< (compact-query-row-charge row nil) budget))
                                    (query-row-spool-append spool row)
                                    (rove:ok (query-row-spool-pathname spool))
                                    (let ((writer (query-row-spool-compact-output-buffer spool)))
                                      (rove:ok (and writer
                                                    (<= (+ (query-spill-value-size writer) (query-spill-value-size buffer))
                                                        budget))))
                                    (query-row-spool-seal spool))
                               (close-query-row-spool spool)))
      (let ((small (make-compact-query-row-spool +query-sort-spill-buffer-size+)))
        (rove:ok (null (fetch-run-buffer small lease)))
        (rove:ok (zerop (query-row-spool-memory-bytes small))))))

(rove:deftest fetch-run-spill-keeps-the-reserved-writer-for-an-oversized-row
    ;; FETCH writes to the spool directly. Reusing the replay store's growing
    ;; writer here could leave too little room for the packet buffer.
    (let ((budget (* 192 1024))
          (value (make-array 40000 :element-type '(unsigned-byte 8) :initial-element 65)))
      (call-with-test-held-cursor
       (list (subseq value 0 8) (subseq value 0 13) value) :bytea
       (lambda (cursor portal)
         (let ((spool (make-compact-query-row-spool budget))
               (ast (list :type :fetch-cursor :name "held" :direction :forward :count :all)))
           (with-query-temp-files ()
                                  (unwind-protect
                                       (let* ((count (spool-extended-fetch-rows portal ast cursor spool '((:type :bytea)) t (list nil)))
                                              (buffer (backend-fetch-wire-buffer *backend*))
                                              (writer (query-row-spool-compact-output-buffer spool)))
                                         (query-row-spool-seal spool)
                                         (let ((last nil))
                                           (map-query-row-spool spool (lambda (r i) (when (= i 2) (setf last r))))
                                           (rove:ok (= 3 count))
                                           (rove:ok (query-row-spool-pathname spool))
                                           (rove:ok (< (length writer) (length value) (replay-buffer-limit spool)))
                                           (rove:ok (<= (+ (query-spill-value-size writer) (query-spill-value-size buffer))
                                                        budget))
                                           (rove:ok (equalp last (vector value)))))
                                    (close-query-row-spool spool)))))
       budget)))
