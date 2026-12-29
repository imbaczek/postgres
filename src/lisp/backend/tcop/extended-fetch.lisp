;;;; SQL FETCH materialization and replay for the extended query protocol.

(in-package #:pg)

(defun packed-fetch-source-p (cursor)
  "Check that the remaining output cannot execute SQL while charging the FETCH spill."
  (or (extended-portal-scroll-spool cursor)
      ;; Scroll and hold spools fill the requested range before emitting it.
      (let* ((execution (extended-select-execution-for cursor))
             (owner (and execution (extended-select-execution-owner execution)))
             (plan (and execution (query-plan-physical (extended-select-execution-plan execution))))
             (relations (and owner (query-execution-owner-binding owner '*subquery-registered-relations*)))
             (scan (third plan)))
        (labels ((simple-comparison-p (qual)
                   (or (null qual)
                       (every
                        (lambda (item)
                          (multiple-value-bind (column operator value type parameter) (index-comparison-constant item)
                            (declare (ignore operator value))
                            (and column (member type '(:int2 :int4 :int8))
                                 (or (null parameter) (eq (first parameter) :parameter)))))
                        (where-conjuncts qual)))))
          (and (terminal-wire-column-slot plan)
               (loop while (eq (first scan) :filter)
                     always (simple-comparison-p (second scan))
                     do (setf scan (third scan)))
               (member (first scan) '(:seq-scan :index-scan))
               (let ((relation (physical-scan-relation scan relations)))
                 (and (not (getf relation :row-source))
                      (not (getf relation :join-order-base))
                      (or (eq (first scan) :seq-scan)
                          (and (simple-comparison-p (fifth scan))
                               (let ((parameter (physical-index-scan-parameter scan)))
                                 (or (null parameter)
                                     (eq (first parameter) :parameter))))))))))))

(defconstant +packed-fetch-run-overhead+ 9
  "Compact envelope, vector header, octet header and marker for a packet.")

(defun packable-binary-fetch-row-p (row field-type capacity)
  "Recognize rows whose bounded binary encoder cannot need a renderer."
  (and (typep row 'simple-vector) (= (length row) 1)
       (let ((value (aref row 0)))
         (or (eq value +null+)
             (case field-type
               (:int2 (typep value '(signed-byte 16)))
               (:int4 (typep value '(signed-byte 32)))
               (:int8 (typep value '(signed-byte 64)))
               ((:text :varchar :bytea)
                (and (typep value '(simple-array (unsigned-byte 8) (*)))
                     (<= (length value)
                         (- capacity +single-field-data-row-overhead+)))))))))

(defun fetch-wire-packet (buffer start end)
  "Borrow complete DataRow frames through the end of their Execute."
  (vector (make-array (- end start) :element-type '(unsigned-byte 8)
                                    :displaced-to buffer :displaced-index-offset start)
          t))

(defun spool-extended-fetch-rows (portal ast cursor spool targets pack-p wire-lease)
  "Materialize FETCH under the cursor owner and return the SQL row count for a packed run."
  (let ((formats (extended-portal-result-formats portal))
        (field-type (getf (first targets) :type))
        (rows 0) (used 0) (start 0) (limit 0) (pending nil)
        (frames nil) (emitted-packet-p nil)
        (*extended-fetch-portal* portal)
        (temp-owner *query-temp-cleanup-owner*))
    (labels ((append-row (row)
               ;; The projection may reuse its outer vector on the next pull.
               (query-row-spool-append spool row #'query-row-spool-spill temp-owner
                                       (when pack-p #'copy-seq))
               (when (and frames (plusp start) (query-row-spool-output-stream spool))
                 (next-run)))
             (next-run ()
               (let ((capacity (- (query-row-spool-compact-buffer-size spool)
                                  +packed-fetch-run-overhead+)))
                 ;; The spill writer has consumed all older views synchronously.
                 ;; Before a spill the spool still owns every completed run.
                 (when (query-row-spool-output-stream spool) (setf used 0))
                 (setf start used limit (min (+ used capacity) (length frames)))))
             (flush-frames ()
               (when (< start used)
                 ;; The spool will charge the payload as part of the view.
                 ;; Release that many bytes from the backing buffer reservation.
                 (unless (query-row-spool-output-stream spool)
                   (decf (query-row-spool-memory-bytes spool) (- used start)))
                 (query-row-spool-append spool (fetch-wire-packet frames start used)
                                         #'query-row-spool-spill temp-owner)
                 (setf emitted-packet-p t)
                 (next-run)))
             (pack-row (row)
               (let* ((*select-result-formats* formats)
                      (room (- limit used))
                      (end (when (and (>= room (+ +single-field-data-row-overhead+ 8))
                                      (packable-binary-fetch-row-p row field-type room))
                             (encode-small-select-data-row row targets frames used))))
                 (if end
                     (setf used end)
                     (progn (flush-frames) (append-row row)))))
             (start-packing ()
               ;; A finite quota must see ordinary spill byte accounting. A
               ;; scroll or hold spool may have run SQL before the first row.
               (when (and (not (effective-query-temp-file-limit *backend*))
                          (packed-fetch-source-p cursor))
                 (setf (query-row-spool-compact-buffer-size spool) (min 16384 (replay-buffer-limit spool))
                       frames (fetch-run-buffer spool wire-lease))
                 (when frames (next-run))))
             (stage (source begin end)
               (when (and frames (<= (+ (- end begin) +single-field-data-row-overhead+) (- limit used)))
                 (setf pending (encode-select-data-row-span source begin end frames used))
                 (when pending :staged-fetch-wire-field)))
             (receive (row)
               (cond ((zerop rows)
                      ;; Keep the first DataRow on the sender's immediate flush path.
                      (start-packing)
                      (append-row row))
                     ((not frames) (append-row row))
                     ((eq (aref row 0) :staged-fetch-wire-field)
                      ;; The scan can overwrite a frame until its qual succeeds.
                      (setf used pending))
                     (t (pack-row row)))
               (incf rows)))
      (let ((*scalar-fetch-receiver* (when pack-p #'receive))
            (*canonical-fetch-span-writer*
              (when (and pack-p (member field-type '(:text :varchar))
                         (direct-fetch-wire-source-p cursor))
                #'stage)))
        (exec-fetch-cursor nil ast
                           (if pack-p #'receive #'append-row)
                           (when pack-p #'flush-frames)))
      (when emitted-packet-p rows))))

(defun in-memory-scalar-fetch-count (ast targets)
  "Return the capacity when a flat scalar result fits within work_mem."
  (let ((count (getf ast :count))
        (target (first targets)))
    (when (and target (null (rest targets))
               (eq (getf ast :direction) :forward) (typep count '(integer 1 *)))
      (let ((value-bytes
              (case (getf target :type)
                ((:int2 :int4 :int8 :bool :oid :xid) 24)
                (:varchar
                 (let ((length (sql-varchar-typmod-length (or (getf target :typmod) -1))))
                   (when length (+ +query-spill-vector-overhead+ (* 4 length))))))))
        (when (and value-bytes
                   (<= count (floor (- (effective-query-work-memory-bytes)
                                       ;; Two value vectors can coexist with the scratch row.
                                       (* 3 +query-spill-vector-overhead+) 8)
                                    (+ 16 (max value-bytes (query-spill-value-size +null+))))))
          count)))))

(defun materialize-scalar-fetch-iterator (portal ast capacity)
  "Retain scalar values before replaying them through one borrowed row."
  (let ((values (make-array (min capacity 512)))
        (count 0)
        (*extended-fetch-portal* portal))
    (flet ((receive (row)
             ;; A large request can return few rows. Grow only as they arrive.
             (when (= count (length values))
               (setf values (replace (make-array (min capacity (* 2 count))) values)))
             (setf (svref values count) (svref row 0))
             (incf count)))
      (let ((*scalar-fetch-receiver* #'receive))
        (exec-fetch-cursor nil ast *scalar-fetch-receiver*)))
    (let ((row (make-array 1))
          (position 0))
      (make-sql-iterator
       (lambda ()
         (when (< position count)
           (setf (svref row 0) (svref values position))
           (incf position)
           (values row t)))
       (lambda ()
         (setf values nil (svref row 0) nil))))))

(defconstant +fetch-wire-buffer-capacity+ (* 512 1024)
  "Maximum cached wire buffer size for one backend.")

(defvar *fetch-wire-buffer-leased-p* nil)

(defun canonical-fetch-wire-column-p (plan owner)
  "Check that the index iterator can pass the projected inline span to FETCH."
  (let* ((demand (query-execution-owner-binding owner '*select-wire-text-demand*))
         (scan (car demand))
         (slot (terminal-wire-column-slot plan)))
    (when (and (eq (first scan) :index-scan) (member slot (cdr demand)))
      (let* ((relations (query-execution-owner-binding owner '*subquery-registered-relations*))
             (table (getf (physical-scan-relation scan relations) :table))
             (columns (pg-class-columns table)))
        (and (= slot (1- (length columns)))
             (notany #'pg-column-dropped-p columns)
             (loop for index below slot
                   always (fixed-heap-column-reader (aref columns index))))))))

(defun direct-fetch-wire-source-p (cursor)
  "Can this projection take its column from the current heap row under the scan lease?"
  (unless (or (extended-portal-scroll-p cursor)
              (extended-portal-hold-p cursor)
              (extended-portal-scroll-spool cursor))
    (let ((execution (extended-select-execution-for cursor)))
      (and execution (packed-fetch-source-p cursor)
           (canonical-fetch-wire-column-p
            (query-plan-physical (extended-select-execution-plan execution))
            (extended-select-execution-owner execution))))))

(defun fetch-run-buffer (spool wire-lease)
  "Charge the backing vector and the writer needed to spill its retained views.
Keep an eighth of the budget available for ordinary rows and packet headers.
Only an unbounded Execute can borrow backend storage."
  (let* ((space (query-row-spool-memory-limit spool))
         (overhead (+ (* 2 +query-spill-vector-overhead+) (query-row-spool-compact-buffer-size spool)))
         (size (min +fetch-wire-buffer-capacity+ (- space overhead (floor space 8)))))
    (when (>= size (+ +single-field-data-row-overhead+ 8))
      (incf (query-row-spool-memory-bytes spool) (+ overhead size))
      (if (and *backend* wire-lease)
          (let ((buffer (backend-fetch-wire-buffer *backend*)))
            (if (and buffer (= size (length buffer)))
                buffer
                (setf (backend-fetch-wire-buffer *backend*)
                      (make-array size :element-type '(unsigned-byte 8)))))
          (make-array size :element-type '(unsigned-byte 8))))))

(defun extended-fetch-wire-buffer (portal cursor targets capacity)
  "Lease candidates are binary, direct, nonscrolling varchar FETCH commands."
  (when (and *backend* capacity
             (equalp (extended-portal-result-formats portal) #(1))
             (eq (getf (first targets) :type) :varchar)
             (direct-fetch-wire-source-p cursor))
    (let* ((width (sql-varchar-typmod-length (getf (first targets) :typmod)))
           (payload (* 4 width))
           (size (* capacity (+ +single-field-data-row-overhead+ payload)))
           (buffer (backend-fetch-wire-buffer *backend*))
           (existing-size (if buffer (length buffer) 0))
           (growth-size (if (< existing-size size) size 0)))
      (when (and (<= size +fetch-wire-buffer-capacity+)
                 ;; Allow both the leased bytes and the scalar fallback budget.
                 (<= (+ existing-size growth-size
                        (* capacity (+ 16 +query-spill-vector-overhead+ payload)))
                     (effective-query-work-memory-bytes)))
        (values (if (and buffer (>= (length buffer) size))
                    buffer
                    (setf (backend-fetch-wire-buffer *backend*)
                          (make-array size :element-type '(unsigned-byte 8))))
                payload)))))

(defun materialize-wire-fetch-iterator (portal ast buffer max-payload)
  "Stage complete frames under the scan lease and expose them after FETCH succeeds."
  (let ((rows nil) (count 0) (used 0) (run-start 0) (pending nil)
                   (*extended-fetch-portal* portal))
    (labels ((finish-run ()
               (unless (= run-start used)
                 (push (fetch-wire-packet buffer run-start used) rows)
                 (setf run-start used)))
             (stage (source begin end)
               (when (and (plusp count) (<= (- end begin) max-payload))
                 (setf pending (encode-select-data-row-span source begin end buffer used))
                 (when pending :staged-fetch-wire-field)))
             (receive (row)
               (let ((value (svref row 0)))
                 (if (eq value :staged-fetch-wire-field)
                     ;; A rejected scan row can overwrite the uncommitted frame.
                     (setf used pending)
                     (progn (finish-run) (push value rows))))
               (incf count)))
      (let ((*scalar-fetch-receiver* #'receive)
            (*canonical-fetch-span-writer* #'stage))
        (exec-fetch-cursor nil ast *scalar-fetch-receiver*))
      (finish-run))
    (setf rows (nreverse rows))
    (let ((row (make-array 1)))
      (values (make-sql-iterator
               (lambda ()
                 (when rows
                   (let ((entry (pop rows)))
                     ;; Packet vectors are distinct from varchar's typed octets.
                     (values (if (simple-vector-p entry)
                                 entry
                                 (progn (setf (svref row 0) entry) row))
                             t))))
               (lambda () (setf rows nil (svref row 0) nil)))
              (when (plusp used) count)))))

(defun materialize-extended-fetch (portal ast &optional pack-p wire-lease)
  "Advance the SQL cursor once and retain this FETCH's rows in the wire portal."
  (let ((owner (make-extended-portal-execution-owner portal :suppress-datum-origins t))
        (spool nil) (store nil))
    (setf (extended-portal-fetch-owner portal) owner)
    (call-with-query-execution-owner
     owner
     (lambda ()
       (let* ((cursor (find-sql-cursor (getf ast :name)))
              (targets (or (extended-portal-hold-targets cursor)
                           (extended-select-execution-targets (extended-select-execution-for cursor))))
              (capacity (in-memory-scalar-fetch-count ast targets)))
         (flet ((install-iterator (iterator packed-count)
                  ;; Publish the iterator and the backend lease together.
                  (when (and packed-count wire-lease) (setf (car wire-lease) iterator))
                  (setf (extended-portal-fetch-iterator portal) iterator
                        (extended-portal-fetch-targets portal) targets
                        (extended-portal-fetch-ready-p portal) t)
                  packed-count))
           (when capacity
             (multiple-value-bind (buffer max-payload)
                 (when wire-lease (extended-fetch-wire-buffer portal cursor targets capacity))
               (multiple-value-bind (iterator packed-count)
                   (if buffer
                       (materialize-wire-fetch-iterator portal ast buffer max-payload)
                       (materialize-scalar-fetch-iterator portal ast capacity))
                 (sb-sys:without-interrupts
                   (query-execution-owner-add-cleanup owner (lambda () (close-sql-iterator iterator)))
                   (return-from materialize-extended-fetch (install-iterator iterator packed-count))))))
           (query-execution-owner-add-cleanup
            owner (lambda () (if store (close-query-replay-store store)
                                 (when spool (close-query-row-spool spool)))))
           (setf spool (make-compact-query-row-spool))
           (let ((packed-rows
                   (spool-extended-fetch-rows
                    portal ast cursor spool targets
                    (and pack-p (null (rest targets))
                         (member (getf (first targets) :type) '(:int2 :int4 :int8 :text :varchar :bytea))
                         (equalp (extended-portal-result-formats portal) #(1)))
                    wire-lease)))
             (query-row-spool-seal spool)
             (let ((wire-text-slots
                     (cond (packed-rows
                            ;; The second slot marks packet records. Keep ordinary
                            ;; one-column text fields borrowable in the same spool.
                            (if (member (getf (first targets) :type) '(:text :varchar))
                                '(#*10 #*1)
                                #*10))
                           ((and (query-row-spool-pathname spool)
                                 (some (lambda (target) (member (getf target :type) '(:text :varchar)))
                                       targets))
                            (map 'simple-bit-vector
                                 (lambda (target) (if (member (getf target :type) '(:text :varchar)) 1 0))
                                 targets)))))
               (sb-sys:without-interrupts
                 (setf store (adopt-sealed-query-row-spool spool))
                 (install-iterator
                  (make-query-replay-reader store :borrow-memory-p t :wire-text-slots wire-text-slots)
                  packed-rows))))))))))

(defun execute-extended-fetch (stream portal ast limit)
  "Read bounded protocol slices from the materialized SQL FETCH."
  (handler-case
      (progn
        (when (extended-portal-fetch-failed-p portal)
          (ereport "55000" "portal cannot be run"))
        (let* ((pack-p (and stream (zerop limit)))
               (wire-lease (when (and pack-p (not *fetch-wire-buffer-leased-p*)) (list nil)))
               (*fetch-wire-buffer-leased-p* t))
          (unwind-protect
               (let* ((packed-rows
                        (unless (extended-portal-fetch-ready-p portal)
                          (materialize-extended-fetch portal ast pack-p wire-lease)))
                      (owner (extended-portal-fetch-owner portal)))
                 (multiple-value-bind (count at-end)
                     (if owner
                         (call-with-query-execution-owner
                          owner
                          (lambda ()
                            (let ((iterator (extended-portal-fetch-iterator portal))
                                  (targets (extended-portal-fetch-targets portal)))
                              (if pack-p
                                  (extended-send-batched-rows stream iterator targets :packed-rows packed-rows)
                                  (extended-send-portal-rows stream iterator targets limit :values-only-p t)))))
                         (values 0 t))
                   (if at-end
                       (progn
                         (unless (extended-close-portal portal)
                           (ereport "58030" "portal cleanup remains incomplete"))
                         (send-command-complete stream "FETCH" count)
                         t)
                       (suspend-extended-portal stream))))
            ;; On a socket or cancellation error, discard arena views before release.
            (when (car wire-lease) (close-sql-iterator (car wire-lease))))))
    (error (condition)
      (setf (extended-portal-fetch-failed-p portal) t)
      (error condition))))
