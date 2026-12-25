#lang racket/base
;; racket-wasm build orchestrator CLI.
;;
;;   racket build/main.rkt <subcommand> [args...]
;;
;; Subcommands:
;;   sync [<ref>]              move the upstream clone to the latest commit, or to
;;                             <ref> (a full commit SHA, branch, or tag); a build otherwise
;;                             uses the commit that the clone is already at
;;   app <dir> [opts]          build a custom app from <dir>/app.rkt -> <dir>/dist
;;                             (the IDE is just an app: `app apps/ide`)
;;   package [<dir>] [opts]    emit a distributable binary package (runtime set +
;;                             metadata + .tar.gz) for <dir>'s config (default IDE)
;;   cross-sdk [<dir>] [opts]  emit a standalone cross-compiler SDK (retarget files
;;                             + twasm32 cross-root + .tar.gz); lets a same-version
;;                             host racket cross-build new packages, emsdk-free
;;   cross-install --sdk <dir> --share-data <path> --dest <dir> [--racket <p>]
;;                 [--work <d>] [--catalog <d>] [--local <dir>]... <catalog-name>...
;;                             fetch + cross-compile package(s) for twasm32 with a
;;                             cross-SDK, stage them into a built-package catalog,
;;                             then install the app's closure from it and fold into
;;                             a runtime's share.data (no clone, no emsdk). Bare
;;                             args = catalog names; --local <dir> = a local package
;;                             source dir; --catalog <d> = the persistent built-
;;                             package catalog dir (default: under --work).
;;   pack-pkgs                 repack the base package data file (share.data) and
;;                             refresh the IDE's dist/ -- no emcc relink
;;   serve <dir> [port]        COOP/COEP server over <dir> (e.g. an app's dist/)
;;   clean                     remove the cloned tree and Racket's build
;;                             (.work/{racket,build-<machine>}), but not deps or caches
;;
;; build options:
;;   --pkgs "<p1 p2 ...>"   packages to install (default from config.rkt)
;;   --wasm-deps "<d ...>"  native dep selection ("draw" alias) (default from config)
;;   --machine <type>       twasm32 (default: faster) or tpb32l (smaller)
;;   --scheme <path>        native host Chez that matches --racket (else find/build)
;;   --racket <path>        host Racket, same version as the clone (else in PATH)
;;
;; app / build options:
;;   --runtime <pkg-dir>    assemble against a prebuilt binary package (no clone/
;;                          make); errors on a build-key mismatch unless --force
;;   --force                bypass the cache / proceed despite a key mismatch
(require racket/list
         racket/file
         racket/string
         "config.rkt"
         "util.rkt"
         "upstream.rkt"
         "stages.rkt"
         "pack.rkt"
         "app.rkt"
         "consume.rkt")

;; --- option parsing for build-like subcommands --------------------------

;; Parse "--key value" / "--flag" pairs into a hash. Recognized value keys map
;; to symbols; unknown args error.
(define (parse-build-opts args)
  (let loop ([as args] [h (hash)])
    (cond
      [(null? as) h]
      [else
       (define a (car as))
       (define (val key)
         (when (null? (cdr as)) (error 'build "~a requires a value" a))
         (loop (cddr as) (hash-set h key (cadr as))))
       (case a
         [("--pkgs") (val 'pkgs)]
         [("--wasm-deps") (val 'wasm-deps)]
         [("--scheme") (val 'scheme)]
         [("--racket") (val 'racket)]
         [("--dest") (val 'dest)]
         [("--machine") (val 'machine)]
         ;; A prebuilt binary package dir to assemble against (no clone/make).
         [("--runtime") (val 'runtime)]
         ;; Boolean flag: bypass the runtime cache and force a real build; with
         ;; --runtime, proceed despite a build-key mismatch.
         [("--force") (loop (cdr as) (hash-set h 'force? #t))]
         [("--emcc-flags") (val 'emcc-flags)]
         [else (error 'build "unknown option: ~a" a)])])))

;; --- subcommands --------------------------------------------------------

(define (cmd-sync args)
  (if (null? args) (sync) (sync (car args))))

;; Build a custom app: `app <dir> [--dest <dir>] [--scheme <p>] [--racket <p>]`.
;; <dir>/app.rkt provides `app` (a hash); output lands in <dir>/dist (or --dest).
(define (cmd-app args)
  (when (null? args)
    (error 'app "usage: app <dir> [--dest <dir>] [--scheme <path>] [--racket <path>]"))
  (define dir (car args))
  (define opts (parse-build-opts (cdr args)))
  (parameterize ([requested-target-machine (hash-ref opts 'machine #f)])
    (run-app-manifest dir
                      #:dest (hash-ref opts 'dest #f)
                      #:scheme (hash-ref opts 'scheme #f)
                      #:racket (hash-ref opts 'racket #f)
                      #:runtime-pkg (hash-ref opts 'runtime #f)
                      #:force? (hash-ref opts 'force? #f)
                      #:emcc-flags (hash-ref opts 'emcc-flags ""))))

;; Emit a distributable binary package: `package [<app-dir>] [--dest <dir>]
;; [opts]`. Default app = the IDE; default dest = <app-dir>/package. Produces the
;; package dir (runtime set + metadata) and a sibling .tar.gz.
(define (cmd-package args)
  (define-values (dir rest)
    (if (or (null? args) (string-prefix? (car args) "--"))
        (values ide-app-dir args)
        (values (car args) (cdr args))))
  (define opts (parse-build-opts rest))
  (parameterize ([requested-target-machine (hash-ref opts 'machine #f)])
    (package-app-manifest dir
                          #:dest (hash-ref opts 'dest #f)
                          #:scheme (hash-ref opts 'scheme #f)
                          #:racket (hash-ref opts 'racket #f)
                          #:force? (hash-ref opts 'force? #f))))

;; Emit a standalone cross-compiler SDK: `cross-sdk [<app-dir>] [--dest <dir>]
;; [opts]`. Default app = the IDE; default dest = <app-dir>/cross-sdk. Builds the
;; cross-compiler + twasm32 cross-root (no --runtime / --force: the SDK is its own
;; from-scratch artifact) and writes the dir + a sibling .tar.gz.
(define (cmd-cross-sdk args)
  (define-values (dir rest)
    (if (or (null? args) (string-prefix? (car args) "--"))
        (values ide-app-dir args)
        (values (car args) (cdr args))))
  (define opts (parse-build-opts rest))
  (parameterize ([requested-target-machine (hash-ref opts 'machine #f)])
    (cross-sdk-app-manifest dir
                            #:dest (hash-ref opts 'dest #f)
                            #:scheme (hash-ref opts 'scheme #f)
                            #:racket (hash-ref opts 'racket #f))))

;; Fetch + cross-compile new package(s) for twasm32 with a cross-SDK and fold them
;; into a runtime's share.data: `cross-install --sdk <dir> --share-data <path>
;; --dest <dir> [--racket <p>] [--work <d>] [--local <dir>]... <catalog-name>...`.
;; Bare args are catalog package names; `--local <dir>` adds a local source dir.
;; No clone, no emsdk -- just a same-version host racket + the SDK. See
;; build/consume.rkt.
(define (cmd-cross-install args)
  (let loop ([as args] [sdk #f] [share-data #f] [dest #f] [racket #f] [work #f]
                       [catalog #f] [pkgs '()] [locals '()])
    (define (val k) (when (null? (cdr as)) (error 'cross-install "~a requires a value" (car as))) (cadr as))
    (cond
      [(null? as)
       (unless sdk (error 'cross-install "missing --sdk <dir>"))
       (unless share-data (error 'cross-install "missing --share-data <path/share.data>"))
       (unless dest (error 'cross-install "missing --dest <dir>"))
       (when (and (null? pkgs) (null? locals))
         (error 'cross-install "nothing to install (give catalog names and/or --local <dir>)"))
       (cross-install #:sdk sdk #:share-data share-data #:dest dest
                      #:racket racket #:work work #:catalog-dir catalog
                      #:pkgs (reverse pkgs) #:local-pkgs (reverse locals))]
      [else
       (case (car as)
         [("--sdk")        (loop (cddr as) (val '_) share-data dest racket work catalog pkgs locals)]
         [("--share-data") (loop (cddr as) sdk (val '_) dest racket work catalog pkgs locals)]
         [("--dest")       (loop (cddr as) sdk share-data (val '_) racket work catalog pkgs locals)]
         [("--racket")     (loop (cddr as) sdk share-data dest (val '_) work catalog pkgs locals)]
         [("--work")       (loop (cddr as) sdk share-data dest racket (val '_) catalog pkgs locals)]
         [("--catalog")    (loop (cddr as) sdk share-data dest racket work (val '_) pkgs locals)]
         [("--local")      (loop (cddr as) sdk share-data dest racket work catalog pkgs (cons (val '_) locals))]
         [else
          (when (string-prefix? (car as) "--") (error 'cross-install "unknown option: ~a" (car as)))
          (loop (cdr as) sdk share-data dest racket work catalog (cons (car as) pkgs) locals)])])))

;; Repack only the base package data file (share.data/share.data.js), then
;; refresh the IDE's dist/ from the most recent build, without a relink.
(define (cmd-pack-pkgs args)
  (pack-packages #:dest runtime-out-dir)
  (collect-outputs #:dest (build-path ide-app-dir "dist")))

(define (parse-serve-args args)
  (when (empty? args) (error "must specify directory to serve"))
  (define path (car args))
  (define port (if (>= (length args) 2)
                   (car (cdr args))
                   "8123"))

  (values path port)
  )
(define (cmd-serve args)
  (define-values (path port) (parse-serve-args args))
  ; (define port (if (pair? args) (car args) "8123"))
  ; (define path (build-path "apps" "ide" "dist"))
  (unless (directory-exists? path)
    (error 'serve "no ~a -- run `build` first" path))
  ;; serve.rkt is repo-side glue, not copied into dist/; run it in place with the
  ;; process cwd set to dist/ (it serves the current directory).
  (define serve.rkt (build-path runtime-glue-dir "serve.rkt"))
  (info-msg "serving ~a on port ~a (COOP/COEP) -> http://127.0.0.1:~a/"
            path port port)
  (run "racket" #:dir path #:args (list (path->string serve.rkt) port)))

(define (cmd-clean args)
  (for ([dir (in-list (cons clone-dir (map em-build-dir target-machines)))]
        #:when (directory-exists? dir))
    (info-msg "removing ~a" dir)
    (delete-directory/files dir))
  (info-msg "clean done"))

(define commands
  (list (cons "sync" cmd-sync)
        (cons "app" cmd-app)
        (cons "package" cmd-package)
        (cons "cross-sdk" cmd-cross-sdk)
        (cons "cross-install" cmd-cross-install)
        (cons "pack-pkgs" cmd-pack-pkgs)
        (cons "serve" cmd-serve)
        (cons "clean" cmd-clean)))

(define (usage)
  (eprintf "usage: racket build/main.rkt <subcommand> [args]\n")
  (eprintf "subcommands: ~a\n" (map car commands))
  (exit 2))

(module+ main
  (define argv (vector->list (current-command-line-arguments)))
  (when (null? argv) (usage))
  (define name (car argv))
  (define handler (assoc name commands))
  (unless handler (eprintf "unknown subcommand: ~a\n" name) (usage))
  ((cdr handler) (cdr argv)))
