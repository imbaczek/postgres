;;;; trigram-opclass.lisp -- pg_trgm's GIN token and consistency rules.
(in-package #:pg)

(defun trigram-gin-token (code &optional scratch)
  (encode-single-index-component code :int4 scratch))

(defun trigram-gin-tokens (value &optional pattern-p)
  "Order the packed trgm2int keys with the same int4 encoder as B-tree.
SQL NULL and values with no words have no posting."
  (unless (eq value +null+)
    (let ((codes (trigram-set value pattern-p)))
      (when codes
        (loop for code across codes collect (trigram-gin-token code))))))

(defun trigram-gin-query (value similarity-p)
  "An empty search or zero threshold can match a row without a posting.
NIL requests a heap scan, the equivalent of GIN_SEARCH_MODE_ALL here."
  (unless (and similarity-p (zerop (session-trigram-threshold)))
    (let ((tokens (trigram-gin-tokens value (not similarity-p))))
      (when tokens
        (make-gin-query (if similarity-p :similarity :and) tokens)))))

(defun trigram-minimum-matches (count threshold)
  "Find the least number of matches accepted by gin_trgm_consistent.
The upper bound is the fraction of the query's trigrams that match.
Compare a rounded float4 ratio with the real GUC. Rounding COUNT times
THRESHOLD up as a double can lose a match at a float4 boundary."
  (loop with low = 0 and high = count
        while (< low high)
        for middle = (ash (+ low high) -1)
        do (if (>= (/ (float middle 1f0) (float count 1f0)) threshold)
               (setf high middle)
               (setf low (1+ middle)))
        finally (return low)))
