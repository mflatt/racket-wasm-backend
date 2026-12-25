#lang racket/base
;; Resolve the two host toolchains that a cross build needs:
;;   * a host Racket with the same version as the clone -- it compiles for the
;;     target by loading the cross-compiler (`--cross-compiler`).
;;   * a native host Chez Scheme that has the same version and machine type as
;;     the one inside the host Racket -- it builds the cross-compiler.
;;
;; Both can be passed explicitly (--racket / --scheme). A Chez Scheme that
;; matches is found automatically if it's in the source tree where the host
;; Racket was built or in PATH; otherwise, it's built from the clone into
;; `host-chez-dir`.
(require racket/file
         racket/path
         racket/string
         "config.rkt"
         "util.rkt")

(provide resolve-host-scheme resolve-host-racket)

;; --- host Racket --------------------------------------------------------

(define (resolve-host-racket [explicit #f])
  (define r (or explicit (find-executable-path "racket")))
  (unless r
    (error 'toolchain
           (string-append "no host Racket found. Pass --racket <path> to a Racket of the "
                          "same version as upstream (it loads the version-stamped xpatch).")))
  (define p (path->complete-path (if (path? r) r (string->path r))))
  (unless (file-exists? p)
    (error 'toolchain "host Racket not executable: ~a" p))
  (info-msg "host Racket: ~a" p)
  (path->string p))

;; The version in the clone, or #f if there's no clone
(define (upstream-racket-version)
  (define h (build-path clone-dir "racket" "src" "version" "racket_version.h"))
  (and (file-exists? h)
       (let ([txt (file->string h)])
         (define (part name)
           (cadr (regexp-match (pregexp (format "#define MZSCHEME_VERSION_~a ([0-9]+)" name)) txt)))
         (define all (map part '("X" "Y" "Z" "W")))
         ;; Like `(version)`, drop trailing zeros after "X.Y"
         (define trimmed
           (let loop ([l (reverse all)])
             (if (and (> (length l) 2) (equal? (car l) "0")) (loop (cdr l)) (reverse l))))
         (string-join trimmed "."))))

(define (racket-eval racket expr)
  (string-trim (run/string racket #:args (list "-I" "" "-l" "racket/base" "-l" "ffi/unsafe/vm"
                                               "-e" (format "(display ~a)" expr)))))

;; --- host Chez ----------------------------------------------------------

;; Shows version, pre-release, and machine type, but works for a version of Chez
;; Scheme that doesn't have `scheme-pre-release`
(define identity-expr
  (string-append "(list (scheme-version)"
                 " (guard (x (else 0)) ((eval 'scheme-pre-release)))"
                 " (machine-type))"))

(define (scheme-identity exe)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define f (make-temporary-file "rktwasm-sch-~a.ss"))
    (dynamic-wind
     void
     (lambda ()
       (call-with-output-file f #:exists 'truncate
         (lambda (o) (fprintf o "(display ~a)\n" identity-expr)))
       (string-trim (run/string (if (path? exe) (path->string exe) exe)
                                #:args (list "--script" (path->string f)))))
     (lambda () (delete-file f)))))

(define (racket-scheme-identity racket)
  (racket-eval racket (format "(vm-eval '~a)" identity-expr)))

;; Executables in a Chez Scheme build directory, ignoring a bootstrapping "pb"
(define (schemes-in dir)
  (if (directory-exists? dir)
      (for*/list ([mach (in-list (directory-list dir))]
                  #:unless (regexp-match? #rx"^t?pb" (path->string mach))
                  [exe (in-value (build-path dir mach "bin" mach "scheme"))]
                  #:when (file-exists? exe))
        exe)
      '()))

(define (build-host-scheme!)
  (info-msg "no matching host Chez Scheme found; building one in ~a" host-chez-dir)
  (define src (build-path clone-dir "racket" "src" "ChezScheme"))
  ;; Racket's repository doesn't include Chez Scheme's boot files, but this
  ;; target gets the ones that go with the sources
  (unless (directory-exists? (build-path src "boot" "pb"))
    (run "make" #:dir clone-dir #:args '("fetch-pb")))
  (when (directory-exists? host-chez-dir) (delete-directory/files host-chez-dir))
  (make-directory* host-chez-dir)
  (run (path->string (simplify-path (path->complete-path (build-path src "configure"))))
       #:dir host-chez-dir #:args '("--threads" "--disable-x11" "--disable-curses"))
  (run "make" #:dir host-chez-dir))

;; `racket` is the result of `resolve-host-racket`; the clone must exist
(define (resolve-host-scheme racket [explicit #f])
  (define want-version (upstream-racket-version))
  (define racket-version (racket-eval racket "(version)"))
  (unless (equal? want-version racket-version)
    (error 'toolchain
           (string-append "host Racket is version ~a, but the upstream clone is version ~a.\n"
                          "Pass --racket <path> to a Racket with the same version, or use\n"
                          "`racket build/main.rkt sync [<ref>]` to change the clone.")
           racket-version want-version))
  (define want (racket-scheme-identity racket))
  (define (ok? exe) (equal? (scheme-identity exe) want))
  (define exe
    (cond
      [explicit
       (unless (ok? explicit)
         (error 'toolchain "host Chez Scheme ~a is ~a, but the host Racket needs ~a"
                explicit (scheme-identity explicit) want))
       explicit]
      [else
       (define racket-dir (path-only (simplify-path (resolve-path racket))))
       (define candidates
         (append (schemes-in (build-path racket-dir 'up "src" "build" "cs" "c" "ChezScheme"))
                 (schemes-in host-chez-dir)
                 (let ([p (find-executable-path "scheme")]) (if p (list p) '()))))
       (or (for/first ([c (in-list candidates)] #:when (ok? c)) c)
           (begin
             (build-host-scheme!)
             (for/first ([c (in-list (schemes-in host-chez-dir))] #:when (ok? c)) c))
           (error 'toolchain
                  "built a host Chez Scheme, but it does not match the host Racket, which has ~a"
                  want))]))
  (define p (path->string (simplify-path (path->complete-path exe))))
  (info-msg "host Chez Scheme: ~a" p)
  p)
