#lang racket/base
;; Central configuration for the racket-wasm build orchestrator: where upstream
;; Racket comes from, the target machine type, and the on-disk layout under
;; .work/.
(require racket/runtime-path
         racket/path
         racket/file
         racket/string)

(provide (all-defined-out))

;; --- repo layout --------------------------------------------------------

;; build/ lives one level under the repo root.
(define-runtime-path build-dir ".")
(define repo-root (simplify-path (build-path build-dir 'up)))

(define (at-root . parts) (apply build-path repo-root parts))

;; Runtime glue. Holds (a) host-side glue (browser worker bootstrap + dev
;; server); the worker bootstrap is copied into an app's dist/ by
;; collect-outputs, so it can be changed without the (expensive) link; and (b)
;; code that is linked with Racket: the C sources in c/, the fontconfig setup in
;; fonts/, and node-load-share.js. See build/em-build.rkt.
(define runtime-glue-dir  (at-root "runtime-glue"))
(define glue-c-dir        (build-path runtime-glue-dir "c"))
(define glue-fonts-dir    (build-path runtime-glue-dir "fonts"))
;; The link-JS part of (b). Only (b) is part of the build key (cache.rkt).
(define link-glue-names '("node-load-share.js"))
;; Native-dep recipe sources (build-deps.sh + per-dep recipes), also part of the
;; build key.
(define wasm-deps-src-dir (at-root "wasm-deps"))
;; Repo-side source patches applied to CATALOG packages during the clone-free
;; consume (build/consume.rkt `discover-pkg-patches`): `package-patches/<pkg>/
;; *.patch`. Folded into the delta-hash so editing one yields a fresh SDK/catalog
;; (its twasm32 .zo depend on the patch). See build-wasm.md "Text / Pango".
(define package-patches-dir (at-root "package-patches"))

;; The repo's canonical app: the DrRacket-like IDE / web-repl, built like any
;; other app via `app apps/ide` (there is no bespoke `build` subcommand -- it
;; is the dogfood of the generic make-wasm-racket path), landing in
;; apps/ide/dist/ by default. The binary-catalog rebuild reads its package/dep
;; set. Its config lives in apps/ide/app.rkt; its page surface in apps/ide/public.
(define ide-app-dir (at-root "apps" "ide"))
(define work-dir      (at-root ".work"))
;; The cloned upstream tree, which is never modified.
(define clone-dir     (build-path work-dir "racket"))
;; Native deps: a build-<name>-em directory for each dep (sources and install),
;; and an out-<deps> directory for each combination.
(define deps-root     (build-path work-dir "deps"))
;; Compiled C glue and the generated `--enable-emforeign` file.
(define glue-work-dir (build-path work-dir "glue"))
;; Where upstream's Emscripten build is configured and run. It also holds the
;; cross-compiler's files, and em/ has collections compiled for the target.
;; Each machine type has its own, so switching doesn't start over.
(define (em-build-dir [machine (target-machine)])
  (build-path work-dir (string-append "build-" machine)))
;; A native Chez Scheme built from the clone, if one was needed.
(define host-chez-dir (build-path work-dir "host-chez"))
;; The runtime files for both surfaces (`runtime-output-names`).
(define runtime-out-dir (build-path work-dir "runtime"))
;; An installation's "share" directory with just the base packages.
(define base-share-dir (build-path work-dir "base-share"))

;; --- licenses -----------------------------------------------------------
;;
;; The build collects every applicable license text into a `licenses/` tree in
;; dist/ and the SDK (see build/licenses.rkt). The texts come from three places,
;; the repo, the clone, and the deps:
;;   * this repo's LICENSE-MIT.txt and LICENSE-APACHE.txt (dual MIT/Apache 2.0);
;;   * upstream Racket's license set, under <clone>/racket/src;
;;   * each built native dep's license file(s), under the dep's extracted source
;;     dir (.work/deps/build-<name>-em/src).
(define repo-license-mit-file    (at-root "LICENSE-MIT.txt"))
(define repo-license-apache-file (at-root "LICENSE-APACHE.txt"))

;; The umbrella notice written to licenses/README.txt. Names this project's
;; dual MIT/Apache license and points at the bundled component licenses.
(define license-readme-text #<<EOF
racket-wasm license notice
==========================

This project (racket-wasm) is licensed under the MIT License and the Apache
License, Version 2.0, at your option. The full texts are in this directory:

  * racket-wasm-MIT.txt    -- MIT License
  * racket-wasm-APACHE.txt -- Apache License, Version 2.0

The distributed runtime bundles other software, each under its own license. The
full texts are included here:

  * racket/  -- upstream Racket and the Chez Scheme runtime it embeds
                (Apache 2.0, MIT, LGPL, GPL, and the libscheme license).
  * deps/    -- the native C libraries linked into the WebAssembly runtime
                (the cairo/pango drawing stack and others, when the build
                selects them). One subdirectory per bundled library.

Your use of the distributed runtime is subject to all of the above licenses.
EOF
)

;; --- upstream -----------------------------------------------------------
;;
;; There is no pinned commit. A build uses whatever commit the clone is at, and
;; `sync` (upstream.rkt) moves the clone to the latest one. The commit is part of
;; the build key, so outputs from different commits are never confused.

(define upstream-url "https://github.com/racket/racket.git")

;; Where to fetch from, if not `upstream-url`: a Git repository URL or path in
;; the environment variable RACKET_WASM_UPSTREAM or in an (unversioned) file
;; "upstream.local". That's useful for commits that aren't pushed yet. It doesn't
;; affect the build key, since the commit determines the content.
(define upstream-local-path (at-root "upstream.local"))
(define (upstream-fetch-url)
  (or (getenv "RACKET_WASM_UPSTREAM")
      (and (file-exists? upstream-local-path)
           (let ([s (string-trim (file->string upstream-local-path))])
             (and (not (string=? s "")) s)))
      upstream-url))

;; The commit, branch, or tag to use: normally "HEAD", which is the default
;; branch of a public repository or whatever is checked out in a local one. The
;; environment variable RACKET_WASM_REF overrides that.
(define (upstream-ref) (or (getenv "RACKET_WASM_REF") "HEAD"))

;; --- build defaults -----------------------------------------------------
;;
;; The IDE app's package / native-dep / surface config lives in its manifest
;; (apps/ide/app.rkt), read via build/app.rkt `read-app-manifest` -- not here.
;; This keeps a single source of truth for what the default build ships.

;; Host toolchains: overridable on the CLI. #f means "resolve/build".
(define default-host-scheme #f)   ; native *threaded* Chez (cross-compiler host)
(define default-host-racket #f)   ; same-version host Racket (raco cross-server)

;; The target Chez machine type for the WASM build (`--machine`):
;;   twasm32  Scheme code is compiled to WebAssembly: faster, but larger
;;   tpb32l   Scheme code is compiled to bytecode, except for the core functions
;;            in boot files, which are WebAssembly: smaller, but slower
;; See build-wasm.md "Choosing a machine type".
(define target-machines '("twasm32" "tpb32l"))
(define default-target-machine "twasm32")
;; The machine type that was asked for, or #f for the default. The distinction
;; matters with `--runtime`, where a package's machine type is the default.
(define requested-target-machine
  (make-parameter #f (lambda (m)
                       (unless (or (not m) (member m target-machines))
                         (error 'build "machine type must be one of ~a, got: ~a"
                                (string-join target-machines ", ") m))
                       m)))
(define (target-machine) (or (requested-target-machine) default-target-machine))
(define (pb-machine? machine) (regexp-match? #rx"^t?pb" machine))

;; The runtime proper: what the emcc links + `pack-packages` produce, split by
;; surface. A build always produces (and the cache always stores) both surfaces;
;; an app's `target` then selects which subset collect-outputs copies to dist/.
;; The boot files and main collections are embedded in the ".wasm" files, while
;; other packages are in the separate payload share.data/share.data.js.
;; Glue/surface are repo-side and copied separately, so they are NOT in this set.
(define node-runtime-names
  '("racket.js" "racket.wasm"))
(define web-runtime-names
  '("racket-web.js" "racket-web.wasm"
    "share.data" "share.data.js"))
;; The full set a build emits and the cache snapshots (both surfaces).
(define runtime-output-names (append node-runtime-names web-runtime-names))

;; The package-agnostic runtime BINARIES (everything the emcc link emits) vs the
;; separable package PAYLOAD (share.data*, packed emsdk-free from the package
;; tree). The runtime is built once with PKGS= and cached under a
;; package-agnostic key; the payload is made with a cross-SDK and
;; cached under the package key. See build/stages.rkt `build-runtime` and
;; build-wasm.md "Package-agnostic runtime + packages via the cross-SDK".
(define pkg-payload-names '("share.data" "share.data.js"))
;; Where the payload goes in the runtime's filesystem, which is where Racket's
;; Emscripten build looks for packages:
(define runtime-share-vpath "/racket/share")
(define base-runtime-names
  (filter (lambda (n) (not (member n pkg-payload-names))) runtime-output-names))

;; An app's `target` field: which surface it runs on. Default is browser.
;; `web` is accepted as an alias for `browser`.
(define (normalize-target t)
  (define s (if (string? t) (string->symbol t) t))
  (case s
    [(browser web) 'browser]
    [(node) 'node]
    [else (error 'app "target must be 'browser or 'node, got: ~s" t)]))

;; The runtime files a given target ships in dist/. Both surfaces ship the
;; separate package payload (share.data*): the browser loads it via importScripts,
;; node via node-load-share.js's indirect-eval. node-runtime-names is the binaries
;; only, so append the payload here.
(define (runtime-names-for-target target)
  (case (normalize-target target)
    [(node) (append node-runtime-names pkg-payload-names)]
    [(browser) web-runtime-names]))

;; --- cross-compiler SDK -------------------------------------------------
;;
;; A standalone artifact, distributed SEPARATELY from the runtime binary
;; package (build/stages.rkt `build-cross-sdk`): the cross-compiler retarget
;; files + a cross-root of `twasm32` dependency bytecode (sources + .zo), enough
;; for a host Racket of the same version to cross-compile NEW raco packages for
;; `twasm32` with no clone and no emsdk. (Creating the SDK does need the emsdk,
;; because Racket's build is configured for Emscripten as a whole.) The cross-compiler and the `twasm32` .zo
;; are emscripten-INDEPENDENT (pure target bytecode); only the C runtime is
;; emscripten. See build-wasm.md "Cross-compiler SDK".

;; The three retarget files (host-arch + Racket-version locked, target-machine
;; tagged): the cross-compile server + the compile/library xpatches. They're in
;; `em-build-dir`.
(define (cross-sdk-retarget-names)
  (list "cross-serve.so"
        (format "compile-xpatch.~a" (target-machine))
        (format "library-xpatch.~a" (target-machine))))

;; The machine type of an SDK, given its "cross-compiler" directory
(define (cross-compiler-target-machine cc-dir)
  (or (for/or ([m (in-list target-machines)])
        (and (file-exists? (build-path cc-dir (format "compile-xpatch.~a" m))) m))
      (error 'cross-install "no cross-compiler for a known machine type in ~a" cc-dir)))

;; The SDK's on-disk layout, as a list of (dest-relative-path . source-path):
;; a directory is copied as a tree. Later entries merge into earlier ones.
;; Single source of truth for the collector (build/stages.rkt) and the consume
;; side (build/consume.rkt).
(define (cross-sdk-layout)
  (define collects (build-path clone-dir "racket" "collects"))
  (append
   (for/list ([n (in-list (cross-sdk-retarget-names))])
     (cons (build-path "cross-compiler" n) (build-path (em-build-dir) n)))
   (list
    ;; Sources plus `twasm32` bytecode in place. The build keeps the latter in a
    ;; separate tree that mirrors absolute paths, with just "compiled"
    ;; directories, so the two trees can be merged.
    (cons (build-path "cross-root" "collects") collects)
    (cons (build-path "cross-root" "collects")
          (reroot-path (simplify-path (path->complete-path collects))
                       (build-path (em-build-dir) "em" "compiled")))
    ;; `base` and `racket-lib`, registered as installed (else `raco pkg install`
    ;; would try to fetch them).
    (cons (build-path "cross-root" "share" "pkgs") (build-path base-share-dir "pkgs"))
    (cons (build-path "cross-root" "share" "links.rktd")
          (build-path base-share-dir "links.rktd"))
    ;; `lib/system.rktd` carries `target-machine twasm32`; the consumer's running
    ;; racket reads it (via the cross config's `find-lib-dir`) to know it must
    ;; cross-compile for twasm32 rather than the host machine. Without it the
    ;; cross-compile silently emits HOST bytecode -- see build/consume.rkt and
    ;; build-wasm.md "Consuming the cross-compiler SDK".
    (cons (build-path "cross-root" "lib" "system.rktd")
          (build-path (em-build-dir) "em" "lib" "system.rktd")))))
