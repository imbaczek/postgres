;;;; Stream distinct target TIDs and replay rejected page groups.

(in-package #:pg)

(defun map-dml-page-batches (prepared table scalar publish toast-demand &key decode-through delete-tids-p inline-only-p (page-limit 1))
  "Offer distinct TIDs from one target scan without a joined source.
Replay a rejected group in its original expression environment. Return only
the number published in batches. INLINE-ONLY-P keeps expanded TOAST values
out of the pending group and preserves their origins through scalar execution.
DELETE-TIDS-P accepts page offsets for qualified deletes. Materialize
an HTUP for scalar retry only when a batch claim fails.
Only UPDATE admits multiple pages. Keep distinct blocks increasing within each batch
so a private page is never published twice from the same validation."
  (when delete-tids-p (assert (= page-limit 1)))
  (let (;; UPDATE claims every source page before publishing any of them.
        ;; Give those retired vectors and the heap/VM pair room to survive
        ;; until the next group without growing the frontend's idle pool.
        (*wal-dirty-page-recycle-pool*
          (if (= page-limit 1) *wal-dirty-page-recycle-pool*
              (make-array (+ page-limit 2) :fill-pointer 0 :initial-element nil)))
        (block nil)
        (candidates nil)
        (candidate-origins nil)
        (presence nil)
        (size 0)
        (pages 0)
        (published 0))
    (labels ((flush ()
               (when candidates
                 (check-for-interrupts)
                 (setf candidates (nreverse candidates)
                       candidate-origins (nreverse candidate-origins))
                 (detach-select-index-scans)
                 (if (funcall publish block candidates)
                     (incf published size)
                     (let ((*query-row-presence* presence))
                       (if (htup-p (first candidates))
                           (loop for candidate in candidates
                                 for origins in candidate-origins
                                 do (let ((*query-row-origins* origins))
                                      (funcall scalar candidate #() (htup-values candidate) nil)))
                           (let ((*query-row-origins* nil))
                             (dolist (offnum candidates)
                               (funcall scalar (make-htup :block block :offnum offnum) #() nil nil))))))
                 (setf candidates nil candidate-origins nil size 0 pages 0 block nil)))
             (enqueue (candidate-block candidate)
               ;; Stop at a page boundary once half full to avoid splitting dense pages.
               (when (or (= size +dml-page-batch-size+)
                         (and candidates (/= block candidate-block)
                              (or (< candidate-block block) (= pages page-limit)
                                  (>= size (ash +dml-page-batch-size+ -1)))))
                 (flush))
               (unless (and candidates (= block candidate-block)) (incf pages))
               (setf block candidate-block
                     presence *query-row-presence*)
               (incf size)
               (push candidate candidates)
               (when (htup-p candidate) (push *query-row-origins* candidate-origins))
               nil))
      (stream-joined-dml-candidates
       prepared table
       (lambda (candidate source environment modified-p)
         (if (and inline-only-p
                  (or (logtest +heap-hasexternal+ (htup-infomask candidate))
                      (htup-physical-compressed candidate)))
             (progn
               (flush)
               (funcall scalar candidate source environment modified-p))
             (enqueue (htup-block candidate) candidate)))
       toast-demand decode-through t
       (when delete-tids-p
         (lambda (candidate-block offnum)
           (check-for-interrupts)
           (enqueue candidate-block offnum))))
      (flush))
    published))
