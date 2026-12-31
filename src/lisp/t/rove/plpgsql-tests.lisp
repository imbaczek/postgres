;;;; PL/pgSQL loop bounds and the lifetime of invocation-local bindings.

(in-package #:pg)

(cl-spec:defproperty plpgsql-for-crosses-int4-limit
    ((descending boolean)
     (distance (range integer 0 65535))
     (step (range integer 1024 65536))
     (stop (range integer 1 72)))
  (:about run-plpgsql-integer-range)
  (:trials (:normal 120))
  (let* ((end (if descending -2147483648 2147483647))
         (start (if descending (+ end distance) (- end distance)))
         (delta (if descending (- step) step))
         (expected (min stop (1+ (floor distance step))))
         (variable (make-plpgsql-variable :name "i" :type :int4))
         (seen nil))
    (run-plpgsql-integer-range
     variable start end delta
     (lambda ()
       (push (plpgsql-variable-value variable) seen)
       (when (= (length seen) stop) :do-exit)))
    (equal (nreverse seen)
           (loop for index below expected collect (+ start (* index delta))))))

(rove:deftest plpgsql-for-inclusive-edges-and-early-exit
    (unit-check-property 'plpgsql-for-crosses-int4-limit)
  (dolist (span '((-2147483648 2147483647 2147483647 (-2147483648 -1 2147483646))
                  (2147483647 -2147483648 -2147483647 (2147483647 0 -2147483647))
                  (4 2 1 nil) (2 5 -1 nil)))
    (destructuring-bind (start end step expected) span
      (let ((variable (make-plpgsql-variable :name "i" :type :int4)) (seen nil))
        (run-plpgsql-integer-range
         variable start end step
         (lambda () (push (plpgsql-variable-value variable) seen)))
        (rove:ok (equal expected (nreverse seen)))))))

(rove:deftest plpgsql-for-pool-unwinds-across-labels-and-errors
    (let* ((caller (make-plpgsql-variable :name "live" :value 71))
           (*plpgsql-variable-pool* (make-array 12 :initial-element nil))
           (*plpgsql-variable-pool-position* 1)
           (routine (make-pg-routine
                     :name "nested_loops" :language :plpgsql :result-type :int4
                     :argument-names '("n") :argument-types '(:int4)
                     :source "DECLARE v smallint := 0;
                       BEGIN
                         <<outermost>> FOR i IN 1..(n % 10) LOOP
                           FOR i IN 1..2 LOOP
                             v := v + i;
                             CONTINUE outermost WHEN i = 1;
                           END LOOP;
                         END LOOP;
                         IF NOT FOUND THEN RETURN -1; END IF;
                         IF v <> n % 10 THEN RETURN -2; END IF;
                         FOR j IN n..n LOOP v := j; END LOOP;
                         RETURN v;
                       END"))
           (block (cached-stored-routine-body routine)))
      (setf (svref *plpgsql-variable-pool* 0) caller)
      (flet ((run (n) (run-plpgsql-block nil block routine (list n))))
        (rove:ok (= -1 (run 0)))
        (rove:ok (= 3 (run 3)))
        (rove:ok (signals-sqlstate-p "22003" (run 32768)))
        (rove:ok (= 7 (run 7))))
      (rove:ok (= 1 *plpgsql-variable-pool-position*))
      (rove:ok (= 71 (plpgsql-variable-value caller)))
      (rove:ok (loop for slot from 1 below (length *plpgsql-variable-pool*)
                     for cell = (svref *plpgsql-variable-pool* slot)
                     always (or (not cell) (null (plpgsql-variable-value cell)))))))

(rove:deftest plpgsql-for-publishes-found-on-outward-control-transfer
    (let ((*backend* (make-backend)))
      (dolist (body '("<<outermost>> FOR i IN 1..2 LOOP
                        IF FOUND THEN RETURN 1; END IF;
                        FOR j IN 1..1 LOOP CONTINUE outermost; END LOOP;
                      END LOOP;
                      RETURN 0;"
                      "<<outloop>> LOOP
                        FOR i IN 1..2 LOOP
                          PERFORM 1 WHERE false;
                          EXIT outloop;
                        END LOOP;
                      END LOOP;
                      IF FOUND THEN RETURN 1; END IF;
                      RETURN 0;"
                      "<<done>> BEGIN
                        FOR i IN 1..1 LOOP
                          FOR j IN 1..1 LOOP EXIT done; END LOOP;
                        END LOOP;
                      END;
                      IF FOUND THEN RETURN 1; END IF;
                      RETURN 0;"
                      "<<again>> FOR i IN 1..2 LOOP
                        IF FOUND THEN RETURN 0; END IF;
                        LOOP CONTINUE again; END LOOP;
                      END LOOP;
                      IF FOUND THEN RETURN 1; END IF;
                      RETURN 0;"
                      "FOR i IN 1..2 LOOP
                        <<inner_block>> BEGIN EXIT inner_block; END;
                        IF FOUND THEN RETURN 0; END IF;
                      END LOOP;
                      RETURN 1;"
                      "BEGIN
                        FOR i IN 1..1 LOOP RAISE EXCEPTION 'expected'; END LOOP;
                      EXCEPTION WHEN raise_exception THEN
                        IF FOUND THEN RETURN 0; END IF;
                      END;
                      RETURN 1;"
                      "<<outloop>> LOOP
                        FOR j IN 1..0 LOOP EXIT outloop; END LOOP;
                        EXIT outloop;
                      END LOOP;
                      IF FOUND THEN RETURN 0; END IF;
                      RETURN 1;"
                      "<<outloop>> LOOP
                        FOR j IN 1..1 LOOP
                          EXIT outloop WHEN FALSE;
                          IF FOUND THEN RETURN 0; END IF;
                        END LOOP;
                        EXIT outloop;
                      END LOOP;
                      IF FOUND THEN RETURN 1; END IF;
                      RETURN 0;"))
        (let ((routine (make-pg-routine :name "loop_transfer" :language :plpgsql :result-type :int4
                                        :source (format nil "BEGIN ~a END" body))))
          (rove:ok (eql 1 (run-plpgsql-block nil (cached-stored-routine-body routine) routine)) body)))))
