;;;; Shared large-subject fixtures for the regex benchmarks.

(defparameter *prose-filler*
  "The fog rolled slowly over the quiet street of London as the clock struck twelve. A carriage passed by the tall brick houses, its lanterns glowed warm amber against the damp cobblestones, and a lone watchman paused near the corner lamp post to check his pocket watch (12-34) before he walked on down the lane. ")

(defparameter *dna-filler*
  (format nil "~A~%~A~%~A~%"
          "acgtacgttgcaatgcctaggctaatgcgcatcgatgctagctagctagctagctagcta"
          "tgcatgcatgcatgcatgcatgcatgcatgcatgcatgcatgcatgcatgcatgcatgca"
          "cgatcgatcgatcgatcgatcgatcgatcgatcgatcgatcgatcgatcgatcgatcgat"))

(defparameter *cases*
  `(("literal" "needle" #\a "needle" t)
    ("fixed" "id=[0-9][0-9]" #\a "id=42" t)
    ("dense" "^[a-z]+![0-9]" #\a "" nil)
    ("holdout-dense" "(a|b)c+d" #\b "" nil)
    ("holdout-span" "(xy|xz)[0-9]+" #\a "xz42" (-4 -2))
    ("holdout-mixed" "^[a-z]+![0-9]" "aaaaabbaabbaabbcdefghijk" "" nil)
    ("holdout-range" "[0-9]+!" "abcdefghijklmnopqrstuvwxyz" "7!" t)
    ("holdout-dense-range" "[a-z]z" #\a "" nil)
    ("dense-range-tail" "[a-z]z" #\a "z" t)
    ("dense-range-class" "[a-z][0-9]" #\a "7" t)
    ("dense-range-reverse" "[0-9]a" #\a "7a" t)
    ("dense-range-fold" "(?i)[a-z]z" #\A "Z" t)
    ("dense-range-reject" "[a-z][^a][a-z]" #\a "" nil)
    ("rebar-alt" "Sherlock|Holmes|Watson|Irene|Adler" ,*prose-filler* "Watson" t)
    ("rebar-words" "[A-Za-z]+ing" ,*prose-filler* "running" t)
    ("rebar-bounded" "[a-q][^u-z]{13}x" ,*prose-filler* "a1234567890123x" t)
    ("rebar-date" "[0-9]{4}-[0-9]{2}-[0-9]{2}" ,*prose-filler* "2026-12-02" t)
    ("redux-dna" "agggtaaa|tttaccct" ,*dna-filler* "agggtaaa" t)
    ("redux-dna-class" "[cgt]gggtaaa|tttaccc[acg]" ,*dna-filler* "cgggtaaa" t)
    ("mariomka-email" "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,4}" ,*prose-filler* "user.name@example.org" t)
    ("mariomka-ipv4" "[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}" ,*prose-filler* "192.168.0.1" t)))
