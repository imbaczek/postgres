;;;; Batch visible heap keys, scan selected pages and count join matches.

(in-package #:pg)

;; Fixed-width page walkers need the constructor inline for stack allocation.
(defmacro do-visible-fixed-page-key-batches ((page snapshot my-xid cache keys consume)
                                             (start index width alignment words) &body decode)
  "Feed visible non-NULL fixed heap keys into full and partial batches.
DECODE writes WORDS signed 32-bit values beginning at INDEX. The result
counts all visible rows, including NULLs excluded from the batches."
  (let ((visible-count (gensym "VISIBLE-COUNT"))
        (capacity (gensym "CAPACITY"))
        (state (gensym "VISIBILITY"))
        (visible (gensym "VISIBLE"))
        (infomask (gensym "INFOMASK"))
        (offnum (gensym "OFFNUM"))
        (offset (gensym "OFFSET"))
        (length (gensym "LENGTH")))
    `(let ((,index 0) (,visible-count 0) (,capacity (length ,keys))
                      (,state (make-heap-page-visibility ,cache)))
       (declare (type fixnum ,index ,visible-count) (dynamic-extent ,state))
       (assert (and (plusp ,capacity) (zerop (mod ,capacity ,words))))
       (do-live-page-items (,page ,offnum ,offset ,length)
         (multiple-value-bind (,visible ,infomask)
             (heap-page-item-visibility ,page ,offset ,snapshot ,my-xid ,state)
           (when ,visible
             (incf ,visible-count)
             (let ((,start (single-fixed-heap-tuple-offset
                            ,page ,offset (+ ,offset ,length) ,infomask ,width ,alignment)))
               (when ,start
                 ,@decode
                 (incf ,index ,words)
                 (when (= ,index ,capacity)
                   (funcall ,consume ,keys ,index)
                   (setf ,index 0)))))))
       (when (plusp ,index) (funcall ,consume ,keys ,index))
       ,visible-count)))

(defun map-visible-int4-page-key-batches (page snapshot my-xid committed-xid-cache keys consume &optional float-p)
  "Send blocks of visible non-NULL four-byte keys through caller-owned KEYS."
  (declare (type (simple-array (signed-byte 32) (*)) keys)
           (dynamic-extent consume))
  (do-visible-fixed-page-key-batches (page snapshot my-xid committed-xid-cache keys consume)
      (start index 4 4 1)
    (let ((key (heap-read-int4 page start)))
      (setf (aref keys index)
            (if float-p
                (let ((magnitude (logand key #x7fffffff)))
                  (cond ((zerop magnitude) 0)
                        ((> magnitude #x7f800000) #x7fc00000)
                        (t key)))
                key)))))

(defun map-visible-int8-page-key-batches (page snapshot my-xid committed-xid-cache keys consume &optional float-p)
  "Visit eight-byte keys as pairs of signed 32-bit words."
  (declare (type (simple-array (signed-byte 32) (*)) keys)
           (dynamic-extent consume))
  (do-visible-fixed-page-key-batches (page snapshot my-xid committed-xid-cache keys consume)
      (start index 8 8 2)
    (let ((low (heap-read-int4 page start))
          (high (heap-read-int4 page (+ start 4))))
      (when float-p
        (let ((magnitude (logand high #x7fffffff)))
          (cond ((and (zerop magnitude) (zerop low))
                 (setf high 0))
                ((or (> magnitude #x7ff00000)
                     (and (= magnitude #x7ff00000) (not (zerop low))))
                 (setf low 0 high #x7ff80000)))))
      (setf (aref keys index) low
            (aref keys (1+ index)) high))))

(declaim (inline signed-hash-low-word))

(defun signed-hash-low-word (value)
  "Store the low 32 bits of an integer in the signed hash batch format."
  (- (ldb (byte 31 0) value) (ash (ldb (byte 1 31) value) 31)))

(defun read-interval-hash-key (page start)
  "Encode the PostgreSQL comparison span as whole days and subday microseconds.
The 13-bit factor of a day lets us normalize the signed time using fixnums
even when its full 64-bit heap value exceeds the fixnum range."
  (declare (optimize (speed 3) (safety 1))
           (type (simple-array (unsigned-byte 8) (*)) page)
           (type fixnum start))
  (let* ((low (ldb (byte 32 0) (heap-read-int4 page start)))
         (high (heap-read-int4 page (+ start 4)))
         (scaled (+ (ash high 19) (ash low -13))))
    (multiple-value-bind (carry remainder) (floor scaled (ash +sql-microseconds-per-day+ -13))
      (let ((days (+ (* 30 (heap-read-int4 page (+ start 12)))
                     (heap-read-int4 page (+ start 8)) carry))
            (micros (logior (ash remainder 13) (logand low #x1fff))))
        (values (signed-hash-low-word micros)
                (signed-hash-low-word days)
                (logior (ash (ash days -32) 5) (ash micros -32)))))))

(defun map-visible-interval-page-key-batches (page snapshot my-xid committed-xid-cache keys consume &optional float-p)
  "Visit canonical interval keys as three signed 32-bit words."
  (declare (type (simple-array (signed-byte 32) (*)) keys)
           (dynamic-extent consume)
           (ignore float-p))
  (do-visible-fixed-page-key-batches (page snapshot my-xid committed-xid-cache keys consume)
      (start index 16 8 3)
    (multiple-value-bind (low days high) (read-interval-hash-key page start)
      (setf (aref keys index) low
            (aref keys (+ index 1)) days
            (aref keys (+ index 2)) high))))

(defun map-heap-scan-pages (table map-page &optional block-path)
  "Visit pinned heap pages under the caller's snapshot, polling between pages.
Sum the row counts supplied by MAP-PAGE."
  (declare (dynamic-extent map-page))
  (multiple-value-bind (next close window cache) (make-select-heap-block-source table block-path)
    (let* ((relfilenode (pg-class-relfilenode table))
           (my-xid (and *backend* (backend-xid *backend*)))
           (committed-xid-cache (list nil))
           (*clog-terminal-status-cache* cache)
           (handle (make-buf-page-handle))
           ;; Private replacements and spilled dirty pages need reusable storage.
           (*smgr-read-window* window)
           (scratch (cond (window (smgr-read-window-scratch window))
                          ((current-relation-replacement relfilenode :main) (make-page))
                          (t (make-buf-spill-read-cache :spill-only-p t))))
           (visible-count 0))
      (declare (dynamic-extent committed-xid-cache))
      (unwind-protect
           (loop for block = (funcall next) while block
                 do (check-for-interrupts)
                    (with-buf-read-page (page relfilenode block :main scratch handle)
                      (when page
                        (incf visible-count (funcall map-page page my-xid committed-xid-cache))))
                 finally (return visible-count))
        (when close (funcall close))))))

(defun map-visible-fixed-heap-key-batches (table snapshot keys consume map-page &optional float-p)
  "Visit a one-column fixed-width heap within the caller's relation and snapshot domain.
KEYS is writable, nonempty workspace. CONSUME may read but must not retain it."
  (declare (type (simple-array (signed-byte 32) (*)) keys)
           (dynamic-extent consume))
  (assert (plusp (length keys)))
  (map-heap-scan-pages
   table (lambda (page my-xid cache)
           (funcall map-page page snapshot my-xid cache keys consume float-p))))

(defun map-visible-int4-heap-key-batches (table snapshot keys consume)
  (declare (dynamic-extent consume))
  (map-visible-fixed-heap-key-batches table snapshot keys consume #'map-visible-int4-page-key-batches
                                      (eq (pg-column-type (aref (pg-class-columns table) 0)) :float4)))

(defun map-visible-int8-heap-key-batches (table snapshot keys consume)
  (declare (dynamic-extent consume))
  (map-visible-fixed-heap-key-batches table snapshot keys consume #'map-visible-int8-page-key-batches
                                      (eq (pg-column-type (aref (pg-class-columns table) 0)) :float8)))

(defun map-visible-interval-heap-key-batches (table snapshot keys consume)
  (declare (dynamic-extent consume))
  (map-visible-fixed-heap-key-batches table snapshot keys consume #'map-visible-interval-page-key-batches))

(defun make-join-page-counter (relation probe test filter-slot accept span)
  "After the first replay, count a complete new page against the sealed
inner frequencies. Return NIL while the caller still needs individual rows."
  (let* ((table (getf relation :table))
         (columns (and table (pg-class-columns table)))
         (slot (count-join-probe-slot probe))
         (snapshot *current-snapshot*)
         (cache (list nil)))
    (when (and table (not *statement-statistics-store*) (not *select-toast-slice-plan*)
               (not (getf relation :row-source)) (not (getf relation :virtual-p))
               (not (getf relation :join-order-base)) (notany #'pg-column-dropped-p columns)
               (< -1 slot (length columns)))
      (multiple-value-bind (reader fallback) (make-scalar-page-reader table slot snapshot test filter-slot accept span)
        (when reader
          (lambda (page)
            (let ((counts (count-join-probe-counts probe))
                  (my-xid (and *backend* (backend-xid *backend*)))
                  (matches 0))
              (when counts
                (do-visible-scalar-values (key page snapshot my-xid cache reader fallback)
                  (incf matches (integer-join-frequency probe counts key)))
                matches))))))))
