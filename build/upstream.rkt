#lang racket/base
;; Manages the clone of upstream Racket under .work/racket, which is a clean,
;; pristine tree that is built as is; there are no patches. There's also no
;; pinned commit: `sync` moves the clone to the latest commit, and a build uses
;; the clone's commit. Uses a single-commit shallow fetch so we don't pull all
;; of upstream's history.
(require racket/file
         racket/string
         "config.rkt"
         "util.rkt")

(provide sync ensure-synced! upstream-sha)

(define (sha? s) (regexp-match? #px"^[0-9a-f]{40}$" s))

;; The commit of the clone, or #f if there's no usable clone
(define (clone-sha)
  (and (directory-exists? (build-path clone-dir ".git"))
       (with-handlers ([exn:fail? (lambda (_) #f)])
         (define s (string-trim (git/string clone-dir "rev-parse" "--verify" "-q" "HEAD")))
         (and (sha? s) s))))

;; The latest commit in the upstream repository. The answer is remembered so that
;; a build key and a subsequent `ensure-synced!` agree.
(define latest-sha
  (let ([known #f])
    (lambda ()
      (unless known
        (define url (upstream-fetch-url))
        (define ref (upstream-ref))
        (define m (regexp-match #px"^([0-9a-f]{40})\\s"
                                (run/string "git" #:args (list "ls-remote" url ref))))
        (unless m (error 'upstream "could not find ~a in ~a" ref url))
        (set! known (cadr m)))
      known)))

;; The commit that a build uses. That's the clone's commit, unless a specific one
;; is requested. Without a clone, it's the commit that `ensure-synced!` would get;
;; asking doesn't create a clone, because a cached build doesn't need one.
(define (upstream-sha)
  (cond
    [(sha? (upstream-ref)) (upstream-ref)]
    [else (or (clone-sha) (latest-sha))]))

;; Move the clone to `ref`, discarding all local changes and untracked files.
;; Nothing else is supposed to modify the clone, except that building a host Chez
;; Scheme (toolchain.rkt) downloads boot files into an ignored directory.
(define (sync [ref (upstream-ref)])
  (define url (upstream-fetch-url))
  (unless (directory-exists? (build-path clone-dir ".git"))
    (make-directory* clone-dir)
    (info-msg "initializing clone at ~a" clone-dir)
    (git clone-dir "init" "-q"))
  (info-msg "fetching ~a from ~a" ref url)
  (git clone-dir "fetch" "--depth" "1" url ref)
  (git clone-dir "checkout" "--force" "--detach" "FETCH_HEAD")
  (git clone-dir "clean" "-ffdx")
  (info-msg "clone is at upstream commit ~a" (clone-sha)))

;; Sync only if the clone is missing or is not at a specifically requested commit.
(define (ensure-synced!)
  (define sha (upstream-sha))
  (unless (equal? sha (clone-sha))
    (sync sha))
  ;; An old clone could predate the support that we rely on
  (unless (regexp-match? #rx"--enable-wasm"
                         (file->string (build-path clone-dir "racket" "src" "cs" "c" "configure")))
    (error 'upstream
           (string-append "upstream commit ~a does not support `--enable-wasm`.\n"
                          "Run `racket build/main.rkt sync` to get the latest commit.")
           sha)))
