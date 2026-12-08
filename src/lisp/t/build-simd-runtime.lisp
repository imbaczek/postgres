;;;; Package metadata needed to load precompiled SIMD kernels into a saved image.
(in-package #:cl-user)

(defun saved-simd-package-layout (package)
  (list (package-name package)
        (package-nicknames package)
        (mapcar #'package-name (package-use-list package))
        (loop for symbol being the symbols of package
              for name = (symbol-name symbol)
              for status = (nth-value 1 (find-symbol name package))
              when (member status '(:internal :external))
                collect (list name (package-name (symbol-package symbol))
                              (eq status :external)
                              (not (null (member symbol (package-shadowing-symbols package))))))))

(defun write-saved-simd-layout (path)
  "Describe the package and type identities used by PG's precompiled kernels."
  (when (and (member :pg-utf8-avx2 *features*)
             (member "SB-SIMD" *modules* :test #'string-equal))
    (with-standard-io-syntax
      (with-open-file (stream path :direction :output :if-exists :error)
        (write (list (lisp-implementation-version)
                     (machine-type)
                     (loop for package in (list-all-packages)
                           when (eql (search "SB-SIMD" (package-name package)) 0)
                             collect (saved-simd-package-layout package))
                     ;; Runtime type checks in the compiled UTF-8 and CRC kernels
                     ;; refer to these aliases. The SIMD operators themselves are compiled.
                     (loop for (package name) in '(("SB-SIMD" "U64") ("SB-SIMD" "U8")
                                                   ("SB-SIMD-SSE2" "U64.2")
                                                   ("SB-SIMD-AVX2" "U64.4") ("SB-SIMD-AVX2" "U8.32"))
                           for symbol = (find-symbol name package)
                           for expansion = (sb-ext:typexpand symbol)
                           collect (list package name (write-to-string expansion :readably t))))
               :stream stream :readably t)))))

(defun load-saved-simd-layout (path)
  "Recreate the compiler's SIMD symbol identities without loading operator definitions."
  (let ((layout (with-standard-io-syntax
                  (let ((*read-eval* nil))
                    (with-open-file (stream path)
                      (read stream))))))
    (destructuring-bind (version machine packages types) layout
      (unless (and (equal version (lisp-implementation-version))
                   (equal machine (machine-type))
                   (not (member "SB-SIMD" *modules* :test #'string-equal)))
        (error "SIMD layout requires the original compiler and a fresh runtime"))
      (loop for (name nicknames) in packages
            do (make-package name :nicknames nicknames :use nil))
      (loop for (name nil nil symbols) in packages
            for package = (find-package name)
            do (loop for (symbol home nil shadowed) in symbols
                     when (equal home name)
                       do (if shadowed (shadow symbol package) (intern symbol package))))
      (loop for (name nil nil symbols) in packages
            for package = (find-package name)
            do (loop for (name home exported shadowed) in symbols
                     for symbol = (find-symbol name home)
                     do (unless symbol (error "missing SIMD symbol ~A::~A" home name))
                        (unless (eq (symbol-package symbol) package)
                          (if shadowed (shadowing-import symbol package) (import symbol package)))
                        (when exported (export symbol package))))
      (loop for (name nil uses) in packages
            do (use-package uses name))
      (with-standard-io-syntax
        (let ((*read-eval* nil))
          ;; The builder requires the same SBCL for both phases. Register constant
          ;; type expanders directly so the manifest supplies data only.
          (loop for (package name expansion) in types
                for symbol = (find-symbol name package)
                for specifier = (read-from-string expansion)
                do (sb-impl::%deftype symbol
                                      (sb-impl::constant-type-expander symbol specifier)
                                      (sb-c:source-location))))))))

(defun install-simd-replay-compile-guard ()
  "Allow ASDF compile actions to use FASLs from this build's private cache.
The fresh runtime has no ASDF action history. It loads existing compiler
outputs instead of running their compile methods again."
  (defmethod asdf:perform :around ((operation asdf:compile-op) (component asdf:cl-source-file))
    (let ((source-date (file-write-date (asdf:component-pathname component)))
          (outputs (asdf:output-files operation component)))
      (unless (and source-date outputs
                   (every (lambda (path)
                            (let ((date (file-write-date path)))
                              (and date (>= date source-date))))
                          outputs))
        (error "Missing or stale SIMD replay FASL for ~A" component)))))

(defun load-precompiled-simd-server (layout)
  "Load the server from the fresh compiler output without retaining SB-SIMD."
  (load-saved-simd-layout layout)
  (let ((guard (install-simd-replay-compile-guard)))
    (unwind-protect
         (progn
           ;; Remove just this marker so feature probes from the ASDs survive.
           (pushnew :pg-precompiled-simd-runtime *features*)
           (asdf:load-system "pg")
           (asdf:load-system "pg-swank"))
      (setf *features* (remove :pg-precompiled-simd-runtime *features*))
      (remove-method #'asdf:perform guard)))
  (unless (member :pg-utf8-avx2 *features*)
    (error "SIMD runtime replay lost the compiled AVX2 feature"))
  (when (member "SB-SIMD" *modules* :test #'string-equal)
    (error "SIMD runtime replay unexpectedly retained the compiler contrib")))
