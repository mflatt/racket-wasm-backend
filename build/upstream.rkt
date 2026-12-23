#lang racket/base
;; `sync`: materialize the pinned upstream Racket commit under .work/racket as a
;; clean, pristine tree. It is built as is; there are no patches. Uses a single-commit shallow fetch so we don't pull all
;; of upstream's history.
(require racket/file
         racket/path
         "config.rkt"
         "util.rkt")

(provide sync ensure-synced!)

(define (cloned?)
  (directory-exists? (build-path clone-dir ".git")))

;; Hard-reset the tree to the pin, discarding all local changes and untracked
;; files. Nothing else is supposed to modify the clone, except that building a
;; host Chez Scheme (toolchain.rkt) downloads boot files into an ignored
;; directory.
(define (reset-to-pin!)
  (info-msg "resetting clone to pinned ~a" (substring upstream-sha 0 12))
  (git clone-dir "reset" "--hard" upstream-sha)
  (git clone-dir "clean" "-ffdx"))

(define (sync)
  (define url (upstream-fetch-url))
  (unless (cloned?)
    (make-directory* clone-dir)
    (info-msg "initializing clone at ~a" clone-dir)
    (git clone-dir "init" "-q"))
  (info-msg "fetching pin ~a from ~a" (substring upstream-sha 0 12) url)
  (git clone-dir "fetch" "--depth" "1" url upstream-sha)
  (git clone-dir "checkout" "--detach" upstream-sha)
  (reset-to-pin!)
  (info-msg "synced to pinned upstream commit"))

;; Sync only if the clone is missing or is not at the pin.
(define (ensure-synced!)
  (unless (and (cloned?)
               (equal? (git/string clone-dir "rev-parse" "--verify" "-q" "HEAD")
                       (string-append upstream-sha "\n")))
    (sync)))
