#lang racket/base
;; The build sequence: ensure the clone, resolve host toolchains, run Racket's
;; Emscripten build (em-build.rkt), and assemble outputs into dist/, with a cache
;; for each layer.
(require racket/file
         racket/path
         racket/string
         "config.rkt"
         "util.rkt"
         "upstream.rkt"
         "toolchain.rkt"
         "em-build.rkt"
         "cache.rkt"
         "metadata.rkt"
         "licenses.rkt"
         "pack.rkt"
         "consume.rkt")

(provide build-runtime build-package collect-outputs
         build-cross-sdk package-cross-sdk)

;; Returns the host toolchains as (values scheme racket), and makes sure that the
;; clone is ready.
(define (ensure-toolchain! scheme-opt racket-opt)
  (ensure-synced!)
  (define racket (resolve-host-racket racket-opt))
  (values (resolve-host-scheme racket scheme-opt) racket))

;; The runtime set (link products + the separate package payload share.data*)
;; is `runtime-output-names` (config.rkt) -- shared with the cache so the cached
;; set and the collected set can't drift. share.data / share.data.js are produced
;; by `pack-packages` (build/pack.rkt, a pure-Racket file_packager), not the
;; link -- see that module and build-wasm.md "Packages as a separate data file".

;; Host-side glue for the *browser* surface, copied from the repo (runtime-glue/)
;; rather than staged by the link: shell-worker.js bootstraps the browser runtime
;; worker. Node apps don't need it. serve.rkt (the COOP/COEP dev server) lives in
;; runtime-glue/ and is run in place by `serve` -- it is NOT copied into dist/.
(define browser-glue-files '("shell-worker.js"))

;; The package payload (share.data + share.data.js) is built as a SEPARATE data
;; file by `pack-packages` (build/pack.rkt) -- a pure-Racket file_packager, no
;; emsdk -- instead of baking the package tree into the emcc link. This decouples
;; package changes from the (expensive) relink: re-install packages and re-run
;; pack, no emcc link needed. Both surfaces consume it -- the browser via
;; importScripts in shell-worker.js, node via node-load-share.js's indirect-eval.

;; Assemble dist/: the runtime binaries from the link output, the
;; host-side glue from the repo, and a page surface from the repo. `target`
;; selects which surface's runtime ships (browser = racket-web.* + share.data*;
;; node = racket.*), defaulting to browser. The surface dir defaults to the IDE
;; -- make-wasm-racket overrides #:surface-dir / #:dest / #:target to assemble an
;; arbitrary app from its own public/ dir.
(define (collect-outputs #:dest        [dest (build-path ide-app-dir "dist")]
                         #:surface-dir [surface-dir (build-path ide-app-dir "public")]
                         #:target      [target 'browser]
                         #:runtime-src [runtime-src runtime-out-dir]
                         #:runtime-srcs [runtime-srcs #f])
  ;; The runtime files may come from one dir (the clone / a package) or be split
  ;; across several (the package-agnostic binaries cache + the package payload
  ;; cache). `runtime-srcs` (a search list) takes precedence; `runtime-src` is the
  ;; single-dir shorthand. Each target file is taken from the first src that has it.
  (define srcs (or runtime-srcs (list runtime-src)))
  (for ([s (in-list srcs)])
    (unless (directory-exists? s)
      (error 'collect-outputs "no runtime output dir at ~a (did the link run / cache exist?)" s)))
  (make-directory* dest)
  (define (copy-from from name)
    (define s (build-path from name))
    (and (file-exists? s)
         (let ([d (build-path dest name)])
           (when (file-exists? d) (delete-file d))
           (copy-file s d)
           #t)))
  (define (copy-into _from name) ; surface/glue (single dir)
    (copy-from _from name))
  ;; 1. Runtime files for this surface, taken from whichever src holds each.
  (for ([n (in-list (runtime-names-for-target target))])
    (for/or ([s (in-list srcs)]) (copy-from s n)))
  ;; 2. Host-side glue (from the repo) -- browser only.
  (when (eq? (normalize-target target) 'browser)
    (for ([n (in-list browser-glue-files)]) (copy-into runtime-glue-dir n)))
  ;; 3. Surface assets (from the repo; default = the IDE). Copies every file in
  ;;    the surface dir, so an app's public/ html+js+css all ship.
  (when (and surface-dir (directory-exists? surface-dir))
    (for ([p (in-list (directory-list surface-dir))]
          #:when (file-exists? (build-path surface-dir p)))
      (copy-into surface-dir (path->string p))))
  ;; 4. License tree, from whichever runtime src carries it (the base cache, the
  ;;    package). Generated when the clone was warm; copied here verbatim.
  (copy-licenses-from srcs dest)
  (info-msg "outputs collected into ~a" dest))

;; Copy a `licenses/` tree into `dest` from the first of `srcs` (dirs) that has
;; one. A no-op when none does -- a tolerated state for an older cache entry or a
;; runtime package built before licenses were collected.
(define (copy-licenses-from srcs dest)
  (for/or ([s (in-list srcs)])
    (define src (build-path s "licenses"))
    (and (directory-exists? src)
         (begin (copy-tree src (build-path dest "licenses")) #t))))

;; The runtime-output files actually present in `dir` (a cache entry / package /
;; dist), for the metadata's `runtime-files`.
(define (present-runtime-files dir)
  (for/list ([n (in-list runtime-output-names)]
             #:when (file-exists? (build-path dir n)))
    n))

;; Write the build-metadata sidecar into `dir` describing the assembled output:
;; the freshly computed components/key plus the build's Racket version.
(define (write-metadata-into! dir key components racket-version)
  (write-build-metadata!
   dir
   (make-build-metadata #:key key #:components components
                        #:racket-version racket-version
                        #:runtime-files (present-runtime-files dir))))

;; Assemble an app's surface against an *external* prebuilt binary package
;; (`pkg`, a dir of runtime files + a build-metadata sidecar) -- no clone, no
;; `make`, no emsdk. Verifies the app's expected `key`/`components` against the
;; package's recorded build-key; a mismatch errors (component-by-component)
;; unless `force?`, which downgrades it to a warning. The assembled `dist/`
;; records the package's own provenance (it describes the actual binaries).
(define (assemble-from-package pkg key components #:dest dest #:surface-dir surface-dir
                              #:target target #:force? force?)
  (define meta (read-build-metadata pkg))
  (unless meta
    (error 'app "runtime package ~a has no build metadata (~a) -- is it a racket-wasm package?"
           pkg build-metadata-filename))
  (define pkg-key (hash-ref meta 'build-key #f))
  (unless (equal? pkg-key key)
    (define report (key-mismatch-report key components meta))
    (if force?
        (info-msg "WARNING (forced): ~a" report)
        (error 'app "~a\n(pass --force to assemble against this package anyway)" report)))
  ;; The target's runtime files must be present in the package.
  (for ([n (in-list (runtime-names-for-target target))])
    (unless (file-exists? (build-path pkg n))
      (error 'app "runtime package ~a is missing ~a (needed for target ~a)"
             pkg n (normalize-target target))))
  (info-msg "assembling from runtime package ~a (build-key ~a), no build" pkg pkg-key)
  (collect-outputs #:dest dest #:surface-dir surface-dir #:target target #:runtime-src pkg)
  ;; dist describes the binaries it actually contains -- i.e. the package's.
  (write-metadata-into! dest (or pkg-key key) (hash-ref meta 'components components)
                        (hash-ref meta 'racket-version #f)))

(define (->path p) (if (path? p) p (string->path p)))

;; --- the two build layers -----------------------------------------------
;;
;; The runtime is split into a package-AGNOSTIC binary layer (the emcc link
;; products, built with PKGS=) and a package PAYLOAD layer (share.data*, the
;; twasm32 package bytecode packed emsdk-free from a cross-SDK cross-root). Each
;; caches under its own key, so changing the app's packages re-runs only the
;; emsdk-free payload layer -- no emcc relink. See build-wasm.md.

;; Build (or cache-hit) the package-agnostic runtime for (wasm-deps, link-js,
;; target), then pack the package-AGNOSTIC base `share.data` alongside the
;; binaries. Both are package-agnostic, so the whole set caches under base-key and
;; serves every app on that native-dep/link profile -- the app's packages are
;; layered on later by the clone-free consume (build/consume.rkt). Returns the
;; build's Racket version for the dist metadata. Needs the emsdk on a miss (the
;; emcc link); a hit copies from cache with no build and no clone mutation.
(define (ensure-base-runtime! base-key base-components
                              #:wasm-deps wasm-deps #:target target
                              #:pre-js pre-js #:post-js post-js #:extern-pre-js extern-pre-js
                              #:scheme scheme-opt #:racket racket-opt #:force? force?
                              #:emcc-flags [emcc-flags ""])
  (cond
    [(and (not force?) (cache-complete? base-key #:require-licenses? #t))
     (info-msg "base runtime cache hit (~a): no emcc link" base-key)
     (let ([m (read-build-metadata (cache-dir-for base-key))]) (and m (hash-ref m 'racket-version #f)))]
    [else
     (require-emsdk!)
     (define-values (scheme racket) (ensure-toolchain! scheme-opt racket-opt))
     (build-em-runtime! #:scheme scheme #:racket racket #:wasm-deps wasm-deps
                        #:app-target target
                        #:pre-js pre-js #:post-js post-js #:extern-pre-js extern-pre-js
                        #:emcc-flags emcc-flags)
     ;; Pack the package-agnostic base share.data, which the consume extends
     ;; later. Then cache binaries + base payload together under base-key.
     (ensure-base-packages! racket)
     (pack-packages #:dest runtime-out-dir)
     (snapshot-runtime! base-key runtime-out-dir)
     ;; Collect the license tree into the base cache while the clone + dep
     ;; sources are warm (keyed by base-key = wasm-deps+delta). collect-outputs
     ;; copies it into dist/ from here, so it survives cache hits.
     (assemble-licenses! (cache-dir-for base-key) #:clone clone-dir)
     (define rv (host-racket-version racket))
     (write-metadata-into! (cache-dir-for base-key) base-key base-components rv)
     rv]))

;; Build (or cache-hit) the pure cross-compiler SDK for (delta, wasm-deps): the
;; `cross-sdk` artifact (retarget files + twasm32 cross-root), built via
;; `build-cross-sdk` and cached under sdk-key. The app's packages
;; are NOT in it -- they are cross-installed against it. Returns the SDK dir.
(define (ensure-sdk! sdk-key #:wasm-deps wasm-deps
                     #:scheme scheme-opt #:racket racket-opt #:force? force?)
  (define sdk-dir (sdk-cache-dir-for sdk-key))
  (cond
    [(and (not force?) (sdk-cached? sdk-key))
     (info-msg "cross-SDK cache hit (~a): no cross build" sdk-key)
     sdk-dir]
    [else
     (build-cross-sdk #:wasm-deps wasm-deps #:scheme scheme-opt #:racket racket-opt
                      #:dest sdk-dir)
     sdk-dir]))

;; Build (or cache-hit) the app PAYLOAD (the base `share.data` extended with the
;; app's packages) for (pkgs, wasm-deps, local-pkgs), into the app-payload cache.
;; The app's packages flow ONLY here, through the clone-free consume: fetch +
;; cross-compile them against the pure SDK and fold their twasm32 `.zo` into the
;; base share.data -- emsdk-FREE, no clone-bound install. `base-key` locates the
;; base share.data the consume extends.
(define (ensure-app-payload! pkg-key sdk-key base-key
                             #:pkgs pkgs #:wasm-deps wasm-deps #:local-pkgs local-pkgs
                             #:scheme scheme-opt #:racket racket-opt #:force? force?)
  (cond
    [(and (not force?) (app-payload-cached? pkg-key))
     (info-msg "app payload cache hit (~a): no cross-install" pkg-key)]
    [else
     (define sdk-dir (ensure-sdk! sdk-key #:wasm-deps wasm-deps
                                  #:scheme scheme-opt #:racket racket-opt #:force? force?))
     (cross-install #:sdk sdk-dir
                    #:share-data (build-path (cache-dir-for base-key) "share.data")
                    #:dest (app-payload-cache-dir-for pkg-key)
                    #:pkgs (string-split pkgs)
                    #:local-pkgs (map (lambda (p) (path->string (path->complete-path p))) local-pkgs)
                    #:racket racket-opt
                    #:work (consume-work-dir-for sdk-key)
                    ;; The persistent built-package catalog is SDK-keyed (its
                    ;; twasm32 .zo match the delta+wasm-deps); the consume stages
                    ;; the app's packages into it then installs the app's closure
                    ;; back out. See build/consume.rkt `refresh-pkg-catalog!`.
                    #:catalog-dir (pkg-catalog-dir-for sdk-key))]))

;; Copy a payload cache's share.data{,.js} into `dest`, overwriting.
(define (copy-payload! payload-dir dest)
  (for ([n (in-list pkg-payload-names)])
    (define s (build-path payload-dir n))
    (when (file-exists? s)
      (define d (build-path dest n))
      (when (file-exists? d) (delete-file d))
      (copy-file s d))))

;; Core build sequence: assemble `dest` (with `surface-dir` as the page) from the
;; two layers. The binaries come from the package-agnostic base cache (one emcc
;; link, reused across apps); the package payload from the cross-SDK-sourced
;; payload cache (emsdk-free). `pkgs`/`wasm-deps` are the make-var strings;
;; scheme/racket are explicit host paths or #f to resolve. Shared engine for the
;; CLI `build` and the app API (`build/app.rkt` make-wasm-racket).
;;
;; `runtime-pkg` (a prebuilt binary package dir) takes a separate path entirely:
;; assemble against it with no clone/make/emsdk after a build-key check.
(define (build-runtime #:pkgs pkgs #:wasm-deps wasm-deps
                       #:local-pkgs [local-pkgs '()]
                       #:pre-js [pre-js '()] #:post-js [post-js '()]
                       #:extern-pre-js [extern-pre-js '()]
                       #:scheme [scheme-opt #f] #:racket [racket-opt #f]
                       #:dest [dest (build-path ide-app-dir "dist")]
                       #:surface-dir [surface-dir (build-path ide-app-dir "public")]
                       #:target [target 'browser]
                       #:runtime-pkg [runtime-pkg #f]
                       #:force? [force? #f]
                       #:emcc-flags [emcc-flags ""])
  (define link-js (append extern-pre-js pre-js post-js))
  ;; An app doesn't specify an upstream commit, so a prebuilt package's commit is
  ;; accepted as is (and there's no need for a clone or for asking upstream). The
  ;; same goes for its machine type, unless one was requested.
  (define (pkg-component k)
    (define meta (and runtime-pkg (read-build-metadata (->path runtime-pkg))))
    (and meta (hash-ref (hash-ref meta 'components (hash)) k #f)))
  (define sha (or (pkg-component 'upstream-sha) (upstream-sha)))
  (define machine (or (requested-target-machine) (pkg-component 'machine) (target-machine)))
  ;; Package-agnostic binary+base-payload key (PKGS=/LOCAL_PKGS=); the SDK key
  ;; (delta, wasm-deps -- the SDK is link/surface-agnostic too); the app-payload
  ;; key (pkgs+locals, no link-js/surface -- the payload is surface-independent);
  ;; and the full config key the dist records for provenance / `--runtime` match.
  (define base-components (build-key-components #:upstream-sha sha #:machine machine #:pkgs "" #:wasm-deps wasm-deps
                                               #:local-pkgs '()
                                               #:link-js link-js #:target target))
  (define base-key (key-from-components base-components))
  (define sdk-key (key-from-components
                   (build-key-components #:upstream-sha sha #:machine machine #:pkgs "" #:wasm-deps wasm-deps #:local-pkgs '())))
  (define pkg-key (key-from-components
                   (build-key-components #:upstream-sha sha #:machine machine #:pkgs pkgs #:wasm-deps wasm-deps
                                         #:local-pkgs local-pkgs)))
  (define full-components (build-key-components #:upstream-sha sha #:machine machine #:pkgs pkgs #:wasm-deps wasm-deps
                                               #:local-pkgs local-pkgs
                                               #:link-js link-js #:target target))
  (define full-key (key-from-components full-components))
  (define has-pkgs? (or (not (string=? pkgs "")) (pair? local-pkgs)))
  (cond
    [runtime-pkg
     (assemble-from-package (->path runtime-pkg) full-key full-components
                            #:dest dest #:surface-dir surface-dir
                            #:target target #:force? force?)]
    [else
     (define rv (ensure-base-runtime! base-key base-components
                                      #:wasm-deps wasm-deps #:target target
                                      #:pre-js pre-js #:post-js post-js #:extern-pre-js extern-pre-js
                                      #:scheme scheme-opt #:racket racket-opt #:force? force?
                                      #:emcc-flags emcc-flags))
     ;; Binaries + surface + the package-agnostic BASE share.data from the base
     ;; cache.
     (collect-outputs #:dest dest #:surface-dir surface-dir #:target target
                      #:runtime-srcs (list (cache-dir-for base-key)))
     ;; When the app adds packages, ship the separate package payload (both
     ;; surfaces): cross-install them (the only place PKGS flow) against the pure
     ;; SDK and fold into the base share.data, emsdk-free; then overwrite dist's
     ;; base share.data with the extended one. The browser loads share.data via
     ;; importScripts, node via node-load-share.js's indirect-eval. With no app
     ;; packages the base share.data already shipped by collect-outputs is final.
     (when has-pkgs?
       (ensure-app-payload! pkg-key sdk-key base-key
                            #:pkgs pkgs #:wasm-deps wasm-deps #:local-pkgs local-pkgs
                            #:scheme scheme-opt #:racket racket-opt #:force? force?)
       (copy-payload! (app-payload-cache-dir-for pkg-key) dest))
     (write-metadata-into! dest full-key full-components rv)]))

;; Build (or reuse the cache for) a config and emit a *distributable* binary
;; package into `dest`: the full runtime set (`runtime-output-names`, both
;; surfaces) + the build-metadata sidecar, plus a sibling `<dest>.tar.gz`. The
;; package is a portable cache entry -- `app <dir> --runtime <dest>` assembles
;; against it with no clone/make. `target` only affects the key when the app
;; supplies link JS (which is surface-specific); the package always ships the
;; union of surfaces.
(define (build-package #:pkgs pkgs #:wasm-deps wasm-deps
                       #:local-pkgs [local-pkgs '()]
                       #:pre-js [pre-js '()] #:post-js [post-js '()]
                       #:extern-pre-js [extern-pre-js '()]
                       #:scheme [scheme-opt #f] #:racket [racket-opt #f]
                       #:dest dest
                       #:target [target 'browser]
                       #:force? [force? #f])
  (define link-js (append extern-pre-js pre-js post-js))
  (define components (build-key-components #:pkgs pkgs #:wasm-deps wasm-deps
                                           #:local-pkgs local-pkgs
                                           #:link-js link-js #:target target))
  (define key (key-from-components components))
  ;; The package's files now live in two caches: the package-agnostic binaries
  ;; (base-key) and the package payload (pkg-key). Build both via build-runtime
  ;; (into a throwaway dir, no surface), then gather the union from each cache.
  (define base-key (key-from-components
                    (build-key-components #:pkgs "" #:wasm-deps wasm-deps
                                          #:local-pkgs '() #:link-js link-js #:target target)))
  (define pkg-key (key-from-components
                   (build-key-components #:pkgs pkgs #:wasm-deps wasm-deps
                                         #:local-pkgs local-pkgs)))
  (define has-pkgs? (or (not (string=? pkgs "")) (pair? local-pkgs)))
  (define scratch (make-temporary-file "rktwasm-pkg-~a" 'directory))
  (dynamic-wind
   void
   (lambda ()
     (build-runtime #:pkgs pkgs #:wasm-deps wasm-deps #:local-pkgs local-pkgs
                    #:pre-js pre-js #:post-js post-js #:extern-pre-js extern-pre-js
                    #:scheme scheme-opt #:racket racket-opt
                    #:dest scratch #:surface-dir #f #:target target #:force? force?))
   (lambda () (when (directory-exists? scratch) (delete-directory/files scratch))))
  (define pkg-dest (->path dest))
  (make-directory* pkg-dest)
  ;; Binaries (both surfaces) from the base cache; share.data* from the app-payload
  ;; cache (the cross-installed packages) when the app adds any, else the base
  ;; share.data -- both populated by build-runtime above.
  (for ([n (in-list base-runtime-names)])
    (define s (build-path (cache-dir-for base-key) n))
    (when (file-exists? s)
      (define d (build-path pkg-dest n))
      (when (file-exists? d) (delete-file d))
      (copy-file s d)))
  (copy-payload! (if has-pkgs? (app-payload-cache-dir-for pkg-key) (cache-dir-for base-key))
                 pkg-dest)
  ;; The license tree from the base cache, so the distributable .tar.gz carries it.
  (copy-licenses-from (list (cache-dir-for base-key)) pkg-dest)
  (define rv (let ([m (read-build-metadata (cache-dir-for base-key))]) (and m (hash-ref m 'racket-version #f))))
  (write-metadata-into! pkg-dest key components rv)
  ;; Single distributable artifact next to the dir: <name>.tar.gz of its contents.
  (define parent (path-only (path->complete-path (simplify-path pkg-dest))))
  (define base (file-name-from-path (simplify-path (path->complete-path pkg-dest))))
  (define tgz (path-replace-extension (build-path parent base) ".tar.gz"))
  (when (file-exists? tgz) (delete-file tgz))
  (run "tar" #:dir parent
       #:args (list "-czf" (path->string tgz) (path->string base)))
  (info-msg "binary package -> ~a (build-key ~a)\n    archive -> ~a"
            pkg-dest key tgz))

;; --- cross-compiler SDK -------------------------------------------------
;;
;; A standalone artifact (NOT part of the runtime binary package): the
;; cross-compiler retarget files + a cross-root of `twasm32` dependency bytecode,
;; enough for a host Racket of the same version to cross-compile NEW packages
;; for `twasm32` with no clone and no emsdk. Producing it does need the emsdk,
;; since it's a step of Racket's Emscripten build. See build-wasm.md and
;; config.rkt `cross-sdk-layout`.

;; Copy one (dest-relative . source) layout entry, file or tree (merging).
(define (copy-sdk-entry! dest-root dest-rel src)
  (define dst (build-path dest-root dest-rel))
  (define-values (base name dir?) (split-path dst))
  (make-directory* base)
  (cond
    [(directory-exists? src) (copy-tree src dst)]
    [(file-exists? src)      (copy-file src dst)]
    [else (error 'cross-sdk "missing SDK input (did the cross build run?): ~a" src)]))

;; Collect the cross-SDK file-set (config.rkt `cross-sdk-layout`) into `dest`, write the build-metadata sidecar (kind 'cross-sdk + the host
;; arch/version gate), and create a sibling `<dest>.tar.gz`. The files must
;; have been built already (`build-cross-sdk` ensures this).
(define (package-cross-sdk #:key key #:components components #:dest dest
                           #:scheme scheme #:racket racket)
  (define dest* (->path dest))
  (when (directory-exists? dest*) (delete-directory/files dest*))
  (make-directory* dest*)
  (for ([e (in-list (cross-sdk-layout))])
    (copy-sdk-entry! dest* (car e) (cdr e)))
  ;; License tree, from the clone;
  ;; the tar below then bundles it into the SDK archive.
  (assemble-licenses! dest* #:clone clone-dir)
  (write-build-metadata!
   dest*
   (make-build-metadata #:key key #:components components #:kind 'cross-sdk
                        #:racket-version (host-racket-version racket)
                        #:host-machine   (host-scheme-machine scheme)
                        #:chez-version   (host-scheme-version scheme)))
  (define parent (path-only (path->complete-path (simplify-path dest*))))
  (define base (file-name-from-path (simplify-path (path->complete-path dest*))))
  (define tgz (path-replace-extension (build-path parent base) ".tar.gz"))
  (when (file-exists? tgz) (delete-file tgz))
  (run "tar" #:dir parent
       #:args (list "-czf" (path->string tgz) (path->string base)))
  (info-msg "cross-compiler SDK -> ~a (build-key ~a, host ~a)\n    archive -> ~a"
            dest* key (host-scheme-machine scheme) tgz))

;; Build a *pure*, package-blank cross-compiler SDK into `dest`: the
;; cross-compiler retarget files + the base `twasm32` cross-root, with NO app
;; packages. A consumer adds packages with `cross-install`. The key is
;; (delta, wasm-deps) only, so one SDK serves every app on that native-dep profile.
(define (build-cross-sdk #:wasm-deps wasm-deps
                         #:scheme [scheme-opt #f] #:racket [racket-opt #f]
                         #:dest dest)
  (define components (build-key-components #:pkgs "" #:wasm-deps wasm-deps #:local-pkgs '()))
  (define key (key-from-components components))
  (require-emsdk!)
  (define-values (scheme racket) (ensure-toolchain! scheme-opt racket-opt))
  (build-em-content! #:wasm-deps wasm-deps #:scheme scheme #:racket racket)
  (ensure-base-packages! racket)
  (package-cross-sdk #:key key #:components components #:dest dest
                     #:scheme scheme #:racket racket))
