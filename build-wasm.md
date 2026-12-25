# Building Racket for WebAssembly (Emscripten)

This document is the design record for the port: how the build works, the native
dependency recipes, the browser runtime, known traps, and why things are the way
they are. The orchestrator (`build/main.rkt`) builds *unmodified* upstream
Racket and adds this project's parts through
hooks that upstream's Emscripten build provides.

> **History.** The port started as a fork of Racket and then became a set of
> patches plus an overlay on upstream. Upstream Racket CS now supports
> Emscripten directly (see "Cross-compiling for WebAssembly via Emscripten" in
> its `racket/src/README.txt`), so there are no patches to Racket or Chez Scheme
> any more. Then Chez Scheme gained the `wasm32` and `twasm32` machine types, which
> replaced the bytecode-based `tpb32l` as the default, and the build stopped pinning an upstream
> commit. Sections below that describe measurements from the patched era say so.

## Building on upstream's Emscripten support

### What upstream provides

- A configuration, `configure --enable-wasm`, that builds `racket.js` +
  `racket.wasm`. The machine type is `twasm32`, where Scheme code is compiled
  directly to WebAssembly, whether ahead of time or at run time (`eval`, the REPL,
  loading a module from source). Racket runs in a pthread (`-sPROXY_TO_PTHREAD`),
  and places are enabled. The WebAssembly engine must support tail calls.
- A bytecode variant, `--enable-pb`, with machine type `tpb32l`; see "Choosing a
  machine type".
- An entry point that sets up boot files, collections, and configuration. Boot
  files and the main collections are *embedded in* `racket.wasm`
  (`--embed-file`); there is no `.data` file.
- A file layout of `/racket/{collects,etc,lib,share}`, so installation-wide
  packages are at `/racket/share/pkgs` with `/racket/share/links.rktd`.
- `--enable-emforeign=<file.c>`, which names a C file that defines
  `racket_em_init_foreign` to register C functions (`Sforeign_symbol`) and to
  declare libraries that `ffi-lib` should accept
  (`racket_em_builtin_library`).
- `EM_LDFLAGS`, a `make` variable of extra arguments for the final `emcc` link.
- A console protocol: `Module.consoleRead(n, nonblocking)` and
  `Module.consoleWrite(fd, bytes)`, called in the Emscripten runtime's main
  thread, implement file descriptors 0-2.

### What this project adds

`build/em-build.rkt` drives the build and is the only place that knows about
the hooks above. For a given native-dependency set, it

1. builds the native deps (`wasm-deps/build-deps.sh`, see "Native library
   deps") in `.work/deps`;
2. writes `.work/glue/em-foreign.c`, a wrapper that includes
   `runtime-glue/c/em-foreign.c` and the deps' generated `wasm_deps.inc`. The
   wrapper has hashes of both, because upstream's build notices a change to the
   named file but not to files that it includes;
3. runs `racket/src/cs/c/configure` from the clone in `.work/build-<machine>`, recording
   the arguments in a stamp so that it reconfigures only when they change;
4. links twice with different `EM_LDFLAGS`, once for each *surface*, and copies
   each result to `.work/runtime`:
   - **node**: `racket.{js,wasm}`, with `node-load-share.js` as a `--pre-js`;
   - **browser**: `racket-web.{js,wasm}`, with WASMFS, a pthread pool, the
     console rings, and exports that `shell-worker.js` needs.

The clone in `.work/racket` stays clean. `build/upstream.rkt` checks it out
and nothing is ever written over it, except ignored files: `make fetch-pb` adds
Chez Scheme's portable boot files when a host Chez Scheme has to be built.

Details worth knowing:

- **A later `-s` setting replaces an earlier one.** `EM_LDFLAGS` comes after
  upstream's own flags, so our `EXPORTED_FUNCTIONS` and
  `EXPORTED_RUNTIME_METHODS` must repeat upstream's entries
  (`upstream-exported-functions`, `upstream-runtime-methods`). Compare with
  `em-link-flags` in the clone's `racket/src/cs/c/build.zuo` after a `sync`.
- **`mainScriptUrlOrBlob` must be listed in `INCOMING_MODULE_JS_API`.** Recent
  `emcc` versions dropped it from the default list and then *silently ignore*
  the property. The pthread workers then load `shell-worker.js` instead of
  `racket-web.js`, and the runtime hangs while loading, with no error message.
- **Content changes in linked files aren't detected.** Upstream's build records
  the `EM_LDFLAGS` string, but not the content of the files that it names, so
  `racket.{js,wasm}` in the build directory are deleted before each link.
- **Glue is linked as object files**, not as an archive: the linker doesn't find
  `EM_JS` functions in archive members.
- **All C code is compiled with `-sSUPPORT_LONGJMP=wasm`** to match upstream.
  Mixing the two `longjmp` implementations is a link error.
- **`-pthread` everywhere**, since shared memory requires that every object agree.
- **Paths can't contain spaces**, since they go through shell-split variables.

### Host Racket and host Chez Scheme

Cross-compiling needs a host Racket with the same version as the clone and a host
Chez Scheme that exactly matches the clone's Chez Scheme version (including its
pre-release number). `build/toolchain.rkt` finds them:

- `--racket <exe>`, or else `racket` in `PATH`. The version is compared to the
  clone's `racket_version.h`, and a mismatch is an error.
- `--scheme <exe>`, or else the first matching one of: the one built as part of
  the host Racket's own source tree, a previously bootstrapped one in
  `.work/host-chez`, and `scheme` in `PATH`. If none matches, one is built in
  `.work/host-chez`.

The bootstrap uses `make fetch-pb` plus Chez Scheme's own `configure --threads`.
Upstream can also find or bootstrap Chez Scheme itself (`--enable-racket=auto`, the
default for `--enable-wasm`). We pass both explicitly because the package steps
need the same host Racket that built the cross-compiler.

### Which upstream commit is used

No commit is pinned, because this project relies only on hooks that upstream
documents. The rules, implemented in `build/upstream.rkt`, are

- The first build clones the latest commit. After that, a build uses whatever
  commit the clone is at, so it doesn't change unexpectedly.
- `racket build/main.rkt sync` moves the clone to the latest commit, and
  `sync <ref>` moves it to a specific branch, tag, or commit (as a full SHA, since
  `git fetch` doesn't accept an abbreviated one).
- Setting `RACKET_WASM_REF` to a full SHA requests that commit for a build, and
  the clone is moved to it if necessary. CI does this so that all steps agree.

The commit is still part of the build key and is recorded in the metadata of
every output, so a build can be reproduced with `sync <sha>`. Computing the key
when there's no clone uses `git ls-remote`, so a cached build doesn't need a clone.
`app --runtime <pkg>` accepts the package's commit, whatever it is.

A `sync` can reach a Racket version that is newer than the host Racket. The
build reports that as an error; update the host Racket or `sync` to an older
commit.

To fetch from a different repository, such as a local checkout with unpushed
commits, set `RACKET_WASM_UPSTREAM` or put the URL or path in `upstream.local`
(which is ignored by git). The "latest" commit is then whatever that repository has
checked out. Uncommitted changes are not included.

### Choosing a machine type

`app`, `package`, and `cross-sdk` accept `--machine <type>`:

- **`twasm32`** (the default) compiles all Scheme code to WebAssembly.
- **`tpb32l`** compiles Scheme code to pb bytecode, which an interpreter in the
  kernel runs. The core functions in the boot files are still compiled to
  WebAssembly via C ("pbchunk").

See "Performance vs. native Racket CS" for how they compare. Everything after that
choice is the same, but note:

- The machine type is a build-key component, so the runtime, SDK, catalog, and
  payload caches are separate. Each machine type also has its own
  `.work/build-<machine>`, so switching back and forth doesn't start over.
  `.work/runtime` is shared and holds whichever was *linked* last (a cache hit
  doesn't update it). To test a specific build, set `RACKET_WASM_JS`.
- `app --runtime <pkg>` accepts the package's machine type unless `--machine` is
  given, and `cross-install` gets the machine type from the SDK.
- A runtime can load only `.zo` files for its own machine type, so `share.data`
  can't be mixed between them.
- With `tpb32l`, a foreign callback must be called in the OS-level thread that
  created it.

Sections below say `twasm32` where the point applies to whichever is selected.

### Commands

| step | command |
|---|---|
| get the latest upstream | `racket build/main.rkt sync` (automatic only when there's no clone) |
| build an app | `racket build/main.rkt app apps/ide [--racket ..] [--scheme ..]` |
| build with smaller, slower code | `racket build/main.rkt app apps/ide --machine tpb32l` |
| serve an app | `racket build/main.rkt serve apps/ide/dist 8123` |
| run the core tests | `test/node/run-tests.sh` |

A build needs `emcc` and `emconfigure` in `PATH` (from an activated emsdk or a
package manager), plus `meson`, `ninja`, `cmake`, and `pkg-config` for the
`draw` native deps.

### Traps to remember

- **Function pointers must be called at their real types.** WebAssembly's
  `call_indirect` checks signatures and traps, where native ABIs tolerate a
  mismatch. See "Text / Pango" for the cases that came up.
- **`serve.rkt` serves `(current-directory)`.** `main.rkt serve <dir>` sets that.
  A stale server that still holds the port silently serves an old runtime, which
  has led to wrong conclusions more than once; check the boot banner.
- **There are no sockets.** `tcp-connect` and `tcp-listen` raise
  `exn:fail:network` promptly on both surfaces. If they ever hang after a
  `sync`, suspect a helper pthread in rktio's name lookup that needs the
  runtime's main thread to make progress.
- **Fixnums are 30 bits** on `twasm32`, so bignums appear much sooner than on a
  64-bit platform.

- **DrRacket is at Firefox's limit on executable memory.** Firefox (tested with
  162 on Apple Silicon) allows about 2 GB of compiled code per process, and even a
  trivial module can take 128 KB of it: a test page failed after 16,348 modules
  with one tiny function each. The `twasm32` kernel creates a module each time that
  it installs code, and starting DrRacket creates about 8,000 (290 MB of
  WebAssembly), most of them under 16 KB. Startup in a fresh Firefox succeeded in
  most runs but not all, and reloading the page failed every time, with "failed to
  allocate executable memory for module" and then an abort. Terminating the old
  worker on `pagehide` or waiting 10 seconds after a reload doesn't help. The fix
  would be for the kernel to create fewer modules (see `wasm32_instantiate_at` in
  `ChezScheme/c/pb.c`). Chromium runs DrRacket without this problem.

### Native library deps (the Cairo/Pango stack)

Cross-compiled native libraries are built by the recipe driver in `wasm-deps/`:

```sh
wasm-deps/build-deps.sh --root .work/deps --out .work/deps/out-draw --deps draw
```

`build/em-build.rkt` runs it before configuring Racket. `--deps` is a list of recipe names from
`wasm-deps/deps/`, plus the group alias **`draw`**, which expands to the
`racket/draw` stack (`libffi libpng pixman freetype pcre2 expat glib libjpeg-turbo
fontconfig cairo harfbuzz pango`, in leaf→root order; fontconfig must precede
cairo, and harfbuzz must precede pango). An app selects deps with `'wasm-libs`
in its manifest or `--wasm-deps`. For `twasm32`, Racket itself needs none of
them: foreign calls and callbacks are compiled directly to WebAssembly, so
**libffi is only for GLib** (gobject calls it), and it's added automatically with
`glib`. For `tpb32l`, Racket's kernel uses libffi, so `build/em-build.rkt` always
adds it.

Each dep is built in `<root>/build-<name>-em/`, and a manifest hash there skips
the build when nothing changed. Two outputs go in `--out`:

- `wasm_deps.inc`: `Sforeign_symbol` registrations and
  `racket_em_builtin_library` declarations, included by the `em-foreign.c`
  wrapper;
- `.wasm-deps-linkflags.txt`: the `-L`/`-l` flags in final link order.

Registering a function references it, so the linker keeps it; no `-Wl,-u` flags
are needed. **Don't run two dep builds with the same `--root` at once**: they
overwrite each other's build directories.

Each `deps/<name>.sh` sets some `DEP_*` variables, and `deps.sh` provides the
fetch / configure / build / cache logic. In brief:

```sh
DEP_NAME=libpng
DEP_VERSION=...
DEP_SOURCE_URL=https://...             # omit for libs Emscripten
DEP_SOURCE_SHA256=...                  #   already bundles (USE_FOO=1)
DEP_BUILD_SYSTEM=autotools             # or "meson" or "cmake"
DEP_BUILD_ARGS=(--enable-static ...)   # autotools style, or -Dfoo=bar (meson)
DEP_INSTALL_LIB=libpng16.a
DEP_LINK_FLAGS=(-lpng16)
DEP_SYMBOLS_MODE=scrape                # or "explicit" or "none"
DEP_SYMBOLS=()                         # for "explicit"
DEP_FFI_LIBS=(libpng16 ...)            # names that `ffi-lib` should accept
```

`DEP_FFI_LIBS` matters: upstream's `ffi-lib` succeeds only for declared
libraries, so a library that a package opens by name needs its base name there.
A dep that no package opens directly (pixman) doesn't need it.

Meson recipes use `wasm-deps/wasm-emscripten.cross`. `PKG_CONFIG_PATH`
accumulates as deps are installed, so later deps find earlier ones.

libffi must be 3.5 or later. Older versions use Emscripten JS-library names
(`generateFuncType`, `uleb128Encode`) that newer `emcc` versions renamed. The
recipes are part of the build key, so editing one invalidates cached runtimes.

#### Building a custom app (`make-wasm-racket` / the `app` subcommand)

Because the runtime is surface-agnostic, a *custom* web app is just "the shared
runtime + glue, plus a different page surface, into a different output dir."
`build/app.rkt` exposes that as `make-wasm-racket`:

```racket
(make-wasm-racket #:dest "out"
                  #:pkgs '(draw-lib)      ; -> PKGS  ('() = core only)
                  #:wasm-libs '(draw)     ; -> WASM_DEPS ('() = none)
                  #:public "app/public")  ; the page surface (html/js/rkt)
```

It wraps `build-runtime` (`build/stages.rkt`), differing only in the output
`dest` and the page `surface-dir`. An app dir carries an `app.rkt` manifest that
`(provide app)` a hash of those fields
(`'pkgs 'wasm-libs 'public 'local-pkgs 'target`, plus optional `'pre-js`/
`'post-js`/`'extern-pre-js` and `'hooks`, below);
`read-app-manifest` normalizes it and `run-app-manifest` builds it.
`racket build/main.rkt app <dir>` builds into `<dir>/dist` (override `--dest`).
`examples/hello/` is the minimal example: a non-IDE page that seeds a `main.rkt`
into the FS, runs it (`argv ["-u" "/tmp/main.rkt"]`), and drains its stdout from
the output ring -- the smallest counterpart to `ide.js`. `apps/node-repl/` is the
node-target counterpart: a manifest-only app (`'target 'node`, no page surface)
whose `dist/` is `racket.{js,wasm}` plus `share.data{,.js}`, run directly as a Racket REPL with
`node apps/node-repl/dist/racket.js`.

**The IDE is just an app (dogfood).** There is no bespoke IDE build and no
separate `build` subcommand: `racket build/main.rkt app apps/ide` builds the
IDE through exactly the same `run-app-manifest` -> `make-wasm-racket` path any
custom app uses, landing in `apps/ide/dist/` by default. The IDE's package /
native-dep / surface config lives in `apps/ide/app.rkt` (the single source of
truth -- `build/config.rkt` no longer hardcodes a default package set), and its
page is `apps/ide/public/index.html` plus a `dist/ide.js` generated by a
post-build hook from `apps/ide/ide.js` + `apps/ide/examples/` (see below). To
ship a different surface or dep set, just write another app under `apps/` --
the IDE has no privileged path.

**Local app packages (`#:local-pkgs`).** Catalog packages come from `#:pkgs`
(by name); an app's own packages are passed as **source dirs** in
`#:local-pkgs`, so app code can live anywhere. The consume step installs them
with `raco pkg install --copy`: a `--link` from an outside path would record a
*host* path in `links.rktd` that doesn't exist in the runtime's file system.
Their contents feed the payload key, so editing a local package rebuilds the
payload. The repo's own `web-repl` (`packages/web-repl`) is a local package of
the IDE.

**App-supplied link JS (`#:pre-js` / `#:post-js` / `#:extern-pre-js`).** An app
can contribute its own JS to the `emcc` link via the manifest fields `'pre-js`,
`'post-js`, `'extern-pre-js` (each a list of app-relative `.js` paths, a bare
string accepted as one). `read-app-manifest` resolves them to absolute paths,
and `build-em-runtime!` adds them to `EM_LDFLAGS` after the built-in glue, so an
app's JS runs after the runtime's and can override it. The JS lands in the app's
**target surface only** (a node app's JS in `racket.*`, a browser app's in
`racket-web.*`). Because the JS changes the linked binary, its **contents feed
the build-key**, together with the target: an app *with* link JS keys separately
per surface, while link-JS-free apps share one cache entry. The paths can't
contain spaces.

**Build hooks (`'hooks`).** The manifest may carry a `'hooks` field: a hash
mapping a hook-name symbol to a procedure the build calls at that point. The only
point so far is **`'post-build`**, called by `run-app-manifest` *after*
`make-wasm-racket` returns — i.e. once `dist/` is fully assembled (binaries +
glue + the verbatim `public/` copy + payload). The hook receives a context hash
`(hash 'dist <dist-dir> 'app-dir <app-dir> 'target 'browser|'node)` and is free to
generate or transform files in `dist/`. It runs on **every** build, outside the
runtime cache, so it always re-fires even on a cache hit (handy for codegen whose
inputs aren't part of the build-key). `read-app-manifest` validates `'hooks` is a
hash of procedures; the hash is named generically so more hook points can be added
without reshaping the manifest. The field is ignored by `package`/`cross-sdk`
(they assemble no surface). **The IDE uses this** (`apps/ide/build-examples.rkt`,
wired in `apps/ide/app.rkt`): its example programs live one-per-file under
`apps/ide/examples/` (`NN-name.rkt`/`.rhm` — the `NN-` prefix orders them and,
stripped along with the extension and with dashes→spaces, names the dropdown
entry), and the page driver source lives at `apps/ide/ide.js` with an
`__EXAMPLES__` placeholder token. Both sit *outside* `public/` so
`collect-outputs` doesn't ship them verbatim; the hook reads the examples, builds
the `[{name, code}, …]` JSON, splices it in place of the token, and writes
`dist/ide.js`.

#### Runtime cache (build isolation)

The runtime binary + package payload are fully determined by the **upstream
commit SHA**, a **hash of this repo's build inputs** (`build/em-build.rkt`,
`runtime-glue/{c,fonts}`, `node-load-share.js`, `wasm-deps/`, and
`package-patches/`; the metadata still calls it `delta-hash`), the native-dep
selection (**`WASM_DEPS`**), the package set, the **local packages** (hashed by
content), and, when an app supplies link JS, that **JS's contents plus the
surface it targets** -- *not* by the page surface. `build/cache.rkt` hashes those
into a short **build-key** and caches the runtime set (`runtime-output-names`)
under `.work/runtime-cache/<key>/`. `build-runtime` (`build/stages.rkt`) checks
it first:

- **cache hit** -- a config built before is reassembled by *copying from the
  cache*: no `make` and no relink. Two apps with different configs get separate
  cache entries and never clobber each other.
- **cache miss** -- `build-em-runtime!`, and then the runtime set is copied into
  the cache for next time.

Only the heavy runtime set is cached; glue (`runtime-glue/`) and the page surface
(an app's `public/`) are repo-side and copied fresh on every
assemble, so editing a surface or `serve.rkt` is picked up immediately and never
invalidates the cache. Editing any of the hashed inputs *does* change the
build-key, so the cache self-invalidates. `--force` (CLI) / `#:force?`
(`make-wasm-racket`) bypasses the cache and forces a real build. Entries are
large (~200 MB each); they live under the disposable `.work/`.

##### Package-blank runtime/SDK; packages via the clone-free consume

`build-runtime` keeps the runtime in **three independently cached layers**. Only
the first two need the clone and `emcc`; the app's packages are added
**clone-free** by cross-installing them against a pure SDK, which is the same
path that an external consumer uses:

- **Base runtime** (`ensure-base-runtime!`) -- `build-em-runtime!` links both
  surfaces, then `pack-packages` packs the package-agnostic **base
  `share.data`**. That has just the `base` and `racket-lib` packages, installed
  into `.work/base-share`. They have only metadata, since the collections that
  they stand for are the main ones, but they must register as installed or else
  every catalog package would fetch them. They're not installed in Racket's own
  build, because that would embed a `links.rktd` in `racket.wasm` that the
  payload couldn't replace. Binaries + base `share.data` are cached under
  **base-key** (omits `pkgs`/`local-pkgs`), reused by every app with the same
  (build inputs, `wasm-deps`, link JS, target).
- **Pure SDK** (`ensure-sdk!`) -- `build-em-content!` runs upstream's
  `em-content` target, and `package-cross-sdk` collects the result (retarget
  files + `twasm32` cross-root). Keyed by **(build inputs, `wasm-deps`)**: one SDK
  serves every app on that native-dep profile. Upstream configures the kernel for
  Emscripten first, so *producing* an SDK needs `emcc` (it didn't in the patched
  era); *using* one doesn't.
- **App payload** (`ensure-app-payload!` -> `cross-install`, **clone-free,
  emsdk-free**) -- the only place the app's `pkgs`/`local-pkgs` flow. It
  cross-compiles them to `twasm32` against the SDK **via a built-package catalog**
  (next paragraph) and folds their bytecode into the base `share.data`
  (`extend-data-package!`), writing the extended `share.data`/`share.data.js` into
  `work-dir/app-payload-cache/<pkg-key>/`. `build-runtime` copies that over dist's
  base `share.data`. With **no** app packages, the base `share.data`
  collect-outputs already shipped is final.

The consume (`build/consume.rkt`) is a **two-pass, catalog-mediated** install,
both passes running `raco pkg install` under a custom `-G` config whose
`pkgs-dir`/`links-file`/`lib-dir` point at the SDK cross-root (so the **base
package set registers as installed** and only the app's delta is fetched +
compiled) while `collects` stays on the host racket (host-form expansion). It is
host-safe by construction: `PLTADDONDIR` confines new packages to a throwaway
addon, and `-MCR <hostzo>:<xtgt>` (no in-place root) keeps every `.zo` out of the
host trees. `lib-dir`'s `system.rktd` makes the cross target `twasm32`.

1. **Stage + catalog** (`refresh-pkg-catalog!`) -- stage-install the catalog
   `pkgs` (+ their non-base closure) from the network into a **persistent,
   SDK-keyed** tree (`work-dir/pkg-catalog/<sdk-key>/`) in three steps so any
   repo-side source patch lands *before* compilation: **(a) fetch** with
   `--no-setup` (resolves + registers the closure, no compile); **(b) patch** the
   staged source (`apply-pkg-patches!`, see "Text / Pango"); **(c) compile** the
   *whole* staged closure in one dependency-ordered cross `raco setup`
   (`setup-pkgs!`). Compiling everything in one pass (rather than the old
   install-all-then-recompile-just-the-patched-packages) ensures **dependents are
   built against the patched source**, not the unpatched version. Then harvest
   the `twasm32` `.zo` in place, then re-emit each package through `pkg/strip`
   (`generate-stripped-directory`) into `build-catalog/pkgs/` and (re)build a
   `pkg/dirs-catalog` index over it -- the strip + index run as a **cross
   subprocess** (`build/strip-catalog.rkt`, see below). The catalog **accumulates**
   (`--skip-installed`
   -> incremental) and is keyed by the SDK because its `twasm32` `.zo` depend on
   the build inputs + `wasm-deps`. The strip `STRIP-MODE` is the size knob: `'built`
   keeps source (a pure copy that never reads a `.zo` -- host-safe), `'binary-lib`
   drops source/docs (`.zo`-only). See "Binary-only packages via the catalog".
2. **Final consume** (`cross-install`) -- install the app's `pkgs` **from the
   local built catalog** (`catalogs (<file://build-catalog> #f)`) into a fresh
   addon, selecting just this app's closure out of the (possibly multi-app)
   catalog; `local-pkgs` install by `--copy` (they stay source -- they're tiny and
   you may be editing them). Harvest the `twasm32` delta, verify each requested
   package produced a `.zo`, merge `/racket/share/links.rktd`, and `extend-data-package!`.

Both passes keep their hostzo/xtgt compile shadows (staging's under the catalog
dir, the final pass's under `consume-work-cache`, both per-SDK) so repeats only
compile what's new.

The upshot: **a package change is a base + SDK cache hit + an emsdk-free
`cross-install`** -- a full `build` of a package change runs with the emsdk
entirely off `PATH` and **no clone mutation**. Native deps (`wasm-libs`, e.g. the
cairo/pango stack `draw` links) stay in the base build (linked *into* the wasm
binary, can't be layered on). Both surfaces consume the same surface-independent
`share.data` payload: the browser loads it via `importScripts` (shell-worker.js),
node via `node-load-share.js`'s indirect-eval (a `--pre-js` on the node link). So a
package change is an emsdk-free `cross-install` for node too -- the node
`racket.wasm` carries only the core (collections + boot), never the app packages.

> First-consume cost: with an empty catalog + compile shadows, the staging pass
> regenerates the host-form + target bytecode of the new packages' dependency
> closure (draw/pict are sizable). The accumulating catalog + per-SDK shadows make
> subsequent consumes incremental. A lean SDK that pre-ships those shadows is a
> follow-on (the SDK ships sources, not shadows, today).

#### Build metadata + distributable binary packages

Every assembled output -- an app build's `dist/`, a runtime cache entry, and a
distributable package -- carries a **`racket-wasm.build.rktd`** sidecar (an
S-expression `hash`, `build/metadata.rkt`). It records the **`build-key`** and,
under `'components`, the *inputs* that produced it: `upstream-sha`/`upstream-url`,
`delta-hash`, `wasm-deps`, `pkgs`, `local-pkgs` (each `(basename . content-hash)`),
the surface-tagged `link-js` component (or `#f`), and `target`. It also records
the build's `racket-version` -- **informational provenance only, deliberately
*not* part of the key** (the commit determines the version, and the host must match). `build/cache.rkt` is the single source of truth:
`build-key-components` builds the components hash, `key-from-components` hashes it
into the key,
and `build-key` composes the two.

A **distributable binary package** is just a directory of the full runtime set
(`runtime-output-names`, *both* surfaces) plus that metadata file -- a portable
cache entry. `racket build/main.rkt package [<app-dir>]` builds (or reuses the
cache for) the app's config and emits `<app-dir>/package/` (override `--dest`)
plus a sibling **`.tar.gz`**. Because a package is keyed by the same components,
it is config-specific (and, for a link-JS app, surface-specific via that
component), but it always ships the union of surfaces so either `target` can
consume it.

**Consuming a package (`--runtime <pkg-dir>`).** `racket build/main.rkt app
<dir> --runtime <pkg-dir>` (also on `build`) assembles the app's surface against
a prebuilt package **with no clone, no `make`, no emsdk** -- the
"`build`-without-the-Racket-source" path. `build-runtime` (`build/stages.rkt`)
takes a separate branch (`assemble-from-package`) that recomputes the app's
*expected* `build-key` from the local repo + manifest (all the inputs live here,
not in the upstream clone) and compares it to the package's recorded key. A
**mismatch errors**, reporting which components differ (e.g. `pkgs: app expects
… / package has …`); `--force` downgrades that to a warning and assembles anyway.
The resulting `dist/` records the *package's* provenance (it describes the actual
binaries shipped). The `target` filter still selects which surface subset is
copied, and the package must contain that surface's files.

#### Licenses bundle

Every `dist/`, distributable package, and cross-SDK ships a **`licenses/`** tree
so the distribution is license-compliant. `build/licenses.rkt`
(`assemble-licenses!`) builds it; the grouped-by-origin layout is:

- `README.txt` -- the umbrella notice (`config.rkt` `license-readme-text`):
  this project is dual MIT/Apache 2.0, the bundled components carry their own
  licenses, all included here.
- `racket-wasm-MIT.txt` -- this repo's `LICENSE-MIT.txt`.
- `racket-wasm-APACHE.txt` -- this repo's `LICENSE-APACHE.txt`.
- `racket/` -- upstream Racket's `LICENSE*.txt` set (Apache/MIT/LGPL/GPL/
  libscheme), globbed from `<clone>/racket/src`.
- `deps/<name>/` -- one subdir per built native dep, holding its license file(s).
- `licenses.html` -- a browsable index: the umbrella notice followed by relative
  links to every collected file, grouped into *This project* / *Racket* /
  *Dependencies* (per dep). Written last so it links the final tree.

**Discovery is clone-driven and cache-keyed.** All texts except the repo licenses live
in the disposable clone (`<clone>/racket/src`) or `.work/deps` (the extracted dep sources), which
exist only on a build **miss**. So `assemble-licenses!` runs in
`ensure-base-runtime!` (writing the tree into the **base cache**, keyed by
`wasm-deps`+build inputs -- exactly what the dep license set depends on) and in
`package-cross-sdk` (writing into the SDK). `collect-outputs` / `build-package` /
`assemble-from-package` then **copy** the prebuilt `licenses/` tree from the
cache (or the consumed package) into `dist/` -- they never regenerate it, so it
survives cache hits and the clone-free `--runtime` path. `cache-complete?` takes
`#:require-licenses?` (the base layer passes `#t`) so a cache entry predating
license collection is rebuilt once.

**Deps are found by scanning** `.work/deps` for `build-<name>-em` dirs --
exactly the wasm-deps recipes that ran (whatever `WASM_DEPS` /
the `draw` alias selected), so no knowledge of the dep-set string or the bash
alias is needed. rktio is in-tree (no `build-*-em` dir) and covered by Racket's
own license, so it's correctly excluded. Within each dep's `src/`, license files
are located by a **filename glob** (`license`/`licence`/`copying`/`copyright`/
`notice`/`ftl`/`gpl`, case-insensitive) over the root, with a small
**override table** for deps whose texts sit in subdirs or a whole SPDX dir
(`freetype`: `docs/FTL.TXT` + `docs/GPLv2.TXT`; `glib`: `COPYING` + the
`LICENSES/` SPDX dir). An override path naming a **file** is flattened to
`<dep>/<basename>`; one naming a **directory** is copied as a tree, keeping its
structure (e.g. `glib/LICENSES/*.txt`). To support a new dep whose license the
glob misses, add an override entry naming its file(s)/dir(s) relative to the dep
source root; a dep that yields no license file logs a non-fatal warning. **Deferred:** the
licenses of packages installed into `share.data` are not yet collected.

#### Cross-compiler SDK (custom packages without the clone)

The runtime binary package lets you *assemble an app* without the clone. To
cross-compile **new** `raco` packages for `twasm32` you also need a
**cross-compiler SDK** -- shipped as a **separate** artifact (not bundled into
the runtime package). `racket build/main.rkt cross-sdk [<app-dir>]` builds it
into `<app-dir>/cross-sdk/` (override `--dest`) plus a sibling `.tar.gz`.

The cross-compiler and the `twasm32` `.zo` files that it generates are
independent of Emscripten: they're pure target bytecode. So *using* the SDK needs
only a same-version host Racket, with no `emcc`. *Producing* it goes through
upstream's Emscripten configuration, which does need `emcc`.

The SDK contains (`build/config.rkt` `cross-sdk-layout`, collected by
`build/stages.rkt` `package-cross-sdk`):
- **`cross-compiler/`** -- the retarget files `cross-serve.so` +
  `compile-xpatch.twasm32` + `library-xpatch.twasm32` (~15M). `cross-serve.so` is
  host-arch but target-generic (the target is a runtime arg); the xpatches carry
  the `twasm32` target. All three are **host-arch + Racket-version locked** (Chez
  fasl, version-stamped) and **cannot** be regenerated by a consumer, so they
  pin the SDK to a host OS/arch + Racket version.
- **`cross-root/`** -- `collects/` + `share/pkgs/` (just the base packages) carrying **both sources and
  the `twasm32` `.zo`**, plus `links.rktd`/`etc`/`config` and
  `lib/system.rktd` (which records `target-machine twasm32` -- the consume path
  reads it to know it must cross-compile for `twasm32`, not the host). The
  sources let the consumer's racket regenerate its host-loadable shadows on
  demand, so the ~143M `build/zo` (host-arch bytecode keyed by *absolute host
  paths*, non-portable) and `build/cs/c/compiled` are deliberately **not**
  shipped -- they rebuild on the consumer.
- **metadata** (`kind: 'cross-sdk`) recording the `build-key` (matching the
  runtime package for the same package set), plus `host-machine` + `chez-version`
  + `racket-version` as the **hard** host-compatibility gate.

Production path: `build-em-content!` runs `bin/zuo . em-content` in
`.work/build-<machine>`, which builds the cross-compiler and compiles the main collections,
stopping before the link. `package-cross-sdk` then collects the pieces and
`.work/base-share`.

**Consuming the SDK** -- `racket build/main.rkt cross-install --sdk <dir>
--share-data <runtime/share.data> --dest <out> [--racket <p>] [--local <dir>]...
<catalog-name>...` (`build/consume.rkt`). It **fetches** packages (catalog by
name, and/or local source dirs via `--local`) and **cross-compiles** them for
`twasm32` with the SDK's retarget files -- a same-version host racket, **no emsdk
and no clone** -- folding their `twasm32` `.zo` (plus sources and an updated
`/racket/share/links.rktd`) into a runtime's `share.data`, writing a fresh
`share.data`/`share.data.js` into `<out>`. This is the path `build`'s package
layer dogfoods (`ensure-app-payload!`); the IDE's full 63-package closure
(draw/pict/datalog + the local `web-repl`) is cross-installed this way and boots.

The fetch + cross-compile invocation (proven host-safe):
```
PLTADDONDIR=<addon> <host-racket> -G <xcfg/etc> -MCR <hostzo>:<xtgt> \
  --cross-compiler twasm32 <sdk>/cross-compiler \
  -l- raco pkg install --scope user --no-docs --deps search-auto \
      --skip-installed <names...>            # locals: a separate --copy <dir> each
```
The crux is the custom `-G <xcfg>` config, which makes the SDK's **base package
set count as already installed** so only the app's *delta* is fetched + compiled:
```
#hash((pkgs-dir   . "<cross-root>/share/pkgs")   ; base pkgs register as installed
      (links-file . "<cross-root>/share/links.rktd")
      (lib-dir    . "<cross-root>/lib")           ; system.rktd -> target twasm32
      (catalogs   . (#f)))                         ; network, for the app's NEW pkgs
```
`collects` stays on the **host racket** (host-form expansion). Setting only the
config etc-dir is *not* enough -- `find-pkgs-dir` then still resolves to the host's
`share/pkgs` and the whole base closure reinstalls; `pkgs-dir`/`links-file` are what
redirect it. `lib-dir`'s `system.rktd` makes the cross target `twasm32`
(without it the compile silently emits *host* bytecode); the running host racket
keeps its own machine identity regardless.

`-MCR` expands to `-M -C -R <hostzo>:<xtgt>` -- **cross-multi mode**
(`compiler/private/cm-minimal.rkt cross-multi-compile?`): two compiled-file roots,
**host form to `hostzo`, `twasm32` form to `xtgt`**. Both roots are *explicit* (no
in-place `:` root) and `--scope user` + `PLTADDONDIR` confine the new packages to a
throwaway addon, so nothing is written to the host trees -- the discipline that
keeps the consume host-safe (cross-multi pointed at the host's own collects, e.g.
`raco pkg install -i` or `-X cross-root` with an empty shadow, would **silently
overwrite host bytecode with `twasm32` and brick the host racket**).

`cross-install` then **harvests** only the `xtgt` artifacts under the addon package
tree (never the recompiled host-collects deps `xtgt` also holds), **verifies** each
requested package actually produced `twasm32` `.zo`, and calls `build/pack.rkt`'s
`extend-data-package!` to append the new files after the existing `share.data` blob
and rewrite the loader manifest -- so the consumer never re-packs the whole tree.
`raco pkg install`'s host-side launcher step fails benignly (the cross `lib-dir`
lacks the `starter-sh` template); the consume tolerates *only* that signature
(`packages installed, although setup reported errors`) and the post-harvest `.zo`
verification catches any real compile failure. The `hostzo`/`xtgt` shadows persist
per-SDK (`consume-work-cache`) so a repeat consume only compiles the new packages.

### Browser shell

The browser shell is a
**shared runtime + per-surface host** design: one
`racket-web.{js,wasm}` binary backs every browser surface. Today
there is one surface -- `index.html`/`ide.js`, the DrRacket-like IDE (see
"IDE page" below) -- but the architecture is deliberately surface-
agnostic (future doc widgets / embeds / canvas GUIs are just another
HTML+JS pair that drives the same worker with a different init
payload).

It is a separate link from the node `racket.js` because it uses WASMFS (for OPFS)
and exports the ring buffers that connect the runtime to a page.

#### Per-surface init protocol

`shell-worker.js` no longer loads the runtime at top level. It waits
for an `init` message from the page, then sets `self.Module` and
`importScripts("./racket-web.js")`. The init payload lets the page
choose:

- `argv` -- becomes `Module.arguments`, which Racket sees as its
  command line. `[]` runs a plain interactive REPL (and keeps the
  default `racket/init`, so the REPL namespace has the full `racket`
  bindings); `["-u","/tmp/main.rkt"]` runs a module and exits;
  `["-e","(form)"]` evaluates an expression. The IDE uses `[]` and then
  drives `enter!` over the input ring (see "IDE page"). **Don't** reach
  for a startup action like `-l racket/enter` to preload the helper: any
  of `-l`/`-t`/`-e`/`-u` *suppresses* `racket/init`, leaving the REPL
  namespace bare (`#%top-interaction` unbound) -- require it from inside
  the REPL instead.
- `files` -- `{ "/abs/path": "<text>" }` written into the FS during
  `preRun` (before `main()`). The IDE uses this to drop the editor's
  source at `/tmp/main.rkt` before the runtime starts.

There is no longer an `idbfs` init field: persistence is unconditional.
`/home/web_user` is mounted on an OPFS backend by
`racket_wasm_browser_fs_init` (`wasm_shell_io.c`) early in `main()`, and
OPFS is durable on `close()` -- so a transient process-per-run still sees
files an earlier run wrote and closed, with no opt-in flag and no
save-on-exit `FS.syncfs`. (Mount is fail-soft: an in-memory `/home/web_user`
if OPFS is unavailable / single-tab-locked, emscripten #24648.)

#### Threads and console I/O

There are three kinds of threads:

- the **page**, which runs `ide.js` and must never block;
- the **shell worker** (`shell-worker.js`), which the page spawns. It loads
  `racket-web.js`, so it is Emscripten's "main thread". It never runs Racket, and
  it stays free to handle events: proxied calls, `pthread_create`, and the
  console;
- **pthread workers**, spawned by Emscripten, one of which runs Racket's `main`
  (`-sPROXY_TO_PTHREAD`). Others are for places and helper threads.

The page and the shell worker exchange console bytes through ring buffers in the
module's shared memory, which `runtime-glue/c/wasm_shell_io.c` reserves. The shell
worker implements upstream's console protocol on top of them:

- `consoleRead` waits for the page to add input with `Atomics.waitAsync` (or by
  polling where that's not available), and sets the io-state flag while it waits.
- `consoleWrite` copies into the output ring. If the ring is full, it returns a
  promise, and upstream's console support makes Racket wait on it, so a large
  output isn't lost.
- `print` and `printErr` also write to the output ring. They get output that
  doesn't go through `consoleWrite`: C stdio, and output from a **place**, which
  writes to a `dup` of descriptor 1 or 2. That path is line-buffered, so an
  unterminated line from a place doesn't show up until its newline.

The read never blocks Racket's scheduler, so other Racket threads keep running
while a REPL waits for input. In the patched era, the read blocked the whole
runtime, and WASMFS devices created from C replaced descriptors 0-2; neither is
needed now.

On `onRuntimeInitialized`, `shell-worker.js` posts the shared
`HEAPU8.buffer` (a `SharedArrayBuffer`) plus the ring offsets to the page. The page
polls the output ring on each animation frame, and writes typed lines into the
input ring followed by `Atomics.notify`.

`shell-worker.js` must set `Module.mainScriptUrlOrBlob`; see "Building on
upstream's Emscripten support".

Serve with **COOP/COEP headers** — `SharedArrayBuffer` is unavailable
without cross-origin isolation, so a plain static server will not start
the runtime. `runtime-glue/serve.rkt` (repo-side glue, run in place against
the output dir — not copied into `dist/`) sets the headers:

```sh
racket build/main.rkt serve apps/ide/dist 8123
# or: cd apps/ide/dist && racket ../../../runtime-glue/serve.rkt 8123
# browse to http://127.0.0.1:8123/
```

Notes / status:

- Output (stdout and stderr) is currently merged into one ring and
  rendered without color; the input ring is line-buffered on the page.
- The Definitions editor is a **CodeMirror 5** instance (syntax
  highlighting); the Interactions output is a scrolling `<pre>`, not a
  terminal emulator -- `ide.js` strips the few ANSI CSI sequences Racket
  emits. The REPL input box stays a plain `<textarea>` (a single
  submission line, not an editing surface). See "Syntax highlighting"
  below.
- This cannot be validated under node: a headless harness can't drive
  the page+worker handshake. Test in a browser.

### IDE page

`index.html` + `ide.js` is a single DrRacket-like page: a **Definitions**
editor on the left, an **Interactions** pane (output + REPL + the
program's stdin) on the right. It replaces the earlier split
`browser-shell` (bare REPL) and `playground` (run-a-module) pages --
one surface now does both.

Lifecycle is **process-per-run**. The Interactions pane is inert until
*Run*; a Run click:

1. Tears down any existing worker and clears the output.
2. Spawns a fresh worker with
   `{argv:[], files:{"/tmp/main.rkt": <editor text>}}` -- a
   plain interactive REPL (argv `[]` keeps `racket/init`, so the
   namespace has the full `racket` bindings), with the editor text
   dropped at `/tmp/main.rkt`.
3. On `ready`, injects a one-line prelude into the stdin ring (not
   echoed), as separate top-level forms -- each `require` takes effect
   before the next form is read:
   - install the **submission-oriented REPL reader** (`web-repl/ide-repl`'s
     `install-ide-prompt-read!`, guarded `dynamic-require`) -- see
     "Submission-oriented REPL reader" below. This is the *first* form, so
     the default per-datum reader reads it; once it installs itself, the
     remaining prelude forms are read by it as a single submission.
   - `(require racket/enter)` -- for `enter!`.
   - install the **bitmap printer** (`web-repl/print`'s
     `install-bitmap-printer!`, via a guarded `dynamic-require` so a
     missing `web-repl` still lets the program run): a `current-print`
     hook that renders bitmap-valued results via `display-bm`, so a
     bare top-level bitmap shows as an image rather than
     `#<object:bitmap%>`. Installed *before* `enter!` so the program's
     own top-level expressions get it too (`#lang racket` prints
     module top-level expression results through `current-print`).
   - `(begin (enter! (file "/tmp/main.rkt")) <configure-runtime> <re-install
     printer>)` -- `enter!` instantiates the module (its body runs --
     output streams in) **and** switches the REPL's current namespace to
     the module's, so every top-level definition is in scope. That is
     exactly DrRacket's Run: run the definitions, then a REPL that sees
     them (not just the `provide`d names a plain `-i -t` would expose).
     Bundled in the *same* `begin` (read+compiled in the `racket`
     namespace before `enter!` flips it), two follow-ups run for
     non-`racket` `#lang`s: a guarded `dynamic-require` of the module's
     `(submod ... configure-runtime)` if it `module-declared?`s one --
     that is what binds the language's REPL reader to
     `current-read-interaction` (e.g. rhombus's shrubbery reader; see
     the reader note below) -- and a re-install of the bitmap printer so
     it wraps whatever `current-print` `configure-runtime` set, keeping
     picts/bitmaps rendering at the REPL. These **must** sit inside the
     `begin`: once the namespace has switched, the REPL's
     `#%top-interaction` is the language's and rejects bare racket forms.

   The prelude ends with a trailing `"\n"` that delimits the submission;
   the submission reader (installed in the first form) consumes it as the
   line terminator, leaving the stdin ring empty for the program's first
   real `read-line`.

The single Interactions input box is both the REPL (Cmd/Ctrl+Enter
submits an expression) and the program's stdin (a submitted line
reaches a blocked `read-line`).

**Submission-oriented REPL reader (`web-repl/ide-repl`).** The stock REPL
reads *one* datum, then evaluates it. With the REPL's stdin doubling as
the program's stdin (one shared byte stream), that interleaving leaks:
submit `(foo)(foo)` where `foo` does `(read-line)`, and the first `foo`'s
read-line eats the trailing `(foo)` as its input instead of it being
evaluated. Two earlier symptoms had the same root cause -- the original
"`read-line` returns `""`" bug was the prelude's own trailing newline
leaking into the program the same way.

The fix replaces only the REPL's *read* step (`current-prompt-read`; the
stock loop still evals/prints/handles errors -- see `racket/repl`). The
new reader consumes a whole **submission** -- one line, or several lines
accumulated until the forms balance (`exn:fail:read:eof` => read more) --
parses *all* its top-level forms up front with the s-expression
`read-syntax`, and hands them to the REPL one at a time from a `pending`
queue (no extra `> ` between forms of one submission). Because the
submission's bytes are fully drained before any form runs, a `read-line`
during evaluation blocks for a *fresh* submission rather than eating the
rest of the line. That is DrRacket's separation: submitted expressions
and the input a running program reads are distinct streams in effect,
even though they ride the same ring. `(foo)(foo)` now prompts twice, once
per `foo`.

**Non-`racket` `#lang`s (rhombus, …).** That s-expression buffering is
correct only for languages whose surface syntax *is* s-expressions.
After `enter!` the REPL's namespace -- and so its `#%top-interaction` --
belongs to the module's `#lang`; for rhombus that macro wants a
*shrubbery* group, and handing it a Racket datum read by `read-syntax`
fails with `#%top-interaction: bad syntax in: (#%top-interaction . 4)`.
(`#lang datalog` has the same hole; it only looks fine because its output
comes from the module *body* on Run, not from REPL interaction.) So
`ide-repl` captures the default `current-read-interaction` at load and,
when a `#lang`'s `configure-runtime` (run in the `enter!` `begin` above)
has swapped in a different one, **defers to it** -- reading one
interaction form with the language's own reader instead of the s-expr
buffering. The buffering path is kept for the default reader, where the
shared-stdin interleaving problem it solves still applies; a language
reader does its own multi-line handling against the same ring.

**Waiting-for-input affordance.** Because the program's `read-line` and
the REPL's own prompt-read are the same fd, they are indistinguishable
at the I/O layer -- there is no way to label one block "stdin" and the
other "REPL". Instead a single honest signal covers both: `shell-worker.js`'s
`consoleRead` sets the `shell_io_state` flag (`wasm_shell_io.c`, exported as
`_shell_io_state_addr`, posted to the page as `stateBase`) to `1` while
it waits for the stdin ring, and back to `0` once input is
available. `ide.js` polls it each animation frame (`reflectIoState`) and,
on a transition, highlights + focuses the input box with a "⌨ waiting for
input" label (or dims it with "running…" while busy). The flag lives in
the same shared linear memory as the rings, so no extra messaging is
needed; the page never has to guess from ring head/tail. A second Run
spawns a brand-new process -- fresh namespace, like DrRacket. Bitmaps
drawn via
`web-repl/display-bm` (or just evaluated bare, thanks to the printer)
and DOM pokes via `web-repl/dom` both land in this pane (inline
`<canvas>` per blit; see the `wasm_canvas`/`wasm_dom` notes).

A "not started" placeholder in the Interactions pane carries its own
Run button so the inert state isn't confusing. The persistent-worker
alternative (custodian shutdown + fresh namespace per Run, for sub-
second re-runs) is deferred; process-per-run matches the latency users
expect from comparable in-browser IDEs.

**Syntax highlighting (CodeMirror 5).** The Definitions editor is a
[CodeMirror 5](https://codemirror.net/5/) instance, overlaid on the
`<textarea id="editor">` via `fromTextArea`. The REPL input (`#input`)
deliberately stays a plain textarea -- it's a single submission line,
not an editing surface.

CM5 ships no racket mode; the editor uses the built-in **`scheme`**
mode, which covers every shared s-expression keyword (`define`,
`lambda`, `let`, `quote`, `cond`, ...) and renders Racket source
faithfully. Racket-only tokens (`#lang`, `#f`/`#t`, `#'`, `#%app`,
`#:keyword` args) render as plain text, which is fine. The mode is
chosen from the buffer's `#lang` line by `detectMode()` in `ide.js`:
lispy `#lang`s (`racket`, `typed/racket`, `scheme`, `at-exp`, ...)
map to `scheme`; non-lisp `#lang`s (`rhombus`, `datalog`,
`scribble`) map to `text/plain`. An unknown `#lang` defaults to
`scheme` (most are s-expr based). `detectMode` runs on
`loadExample` and on a 300 ms-debounced `change` event, so editing
the `#lang` line re-highlights.

The CM5 tree is **vendored** under `apps/ide/vendor/codemirror/` (not
CDN-loaded) and copied into `dist/codemirror/` by the `build-ide-js`
post-build hook (`build-examples.rkt`), alongside the examples splice.
The vendor dir lives outside `public/` so `collect-outputs` doesn't
ship it verbatim (it only copies flat files); the hook hand-copies the
subtree. Vendoring keeps `dist/` self-contained -- the page needs
COOP/COEP headers for SharedArrayBuffer, and a CDN dependency would
work but break the "ship one directory" property. The loaded pieces:
`lib/codemirror.{js,css}`, `mode/scheme/scheme.js`, and the
`matchbrackets`/`closebrackets` addons. `extraKeys` wires
Cmd/Ctrl+Enter to `restart()` and Tab to "insert two spaces",
replacing the textarea's old `keydown` handler; `matchBrackets` and
`autoCloseBrackets` are on. A small `.cm-s-default` palette in
`index.html` recolors tokens to the page's existing
`--accent`/`--accent-2`/`--muted` CSS variables so highlighting
matches the page rather than CM's defaults.

Serve and visit `http://127.0.0.1:8123/`.

## Running the Racket test suite

`test/node/run-tests.sh` runs a slice of the
checked-in Racket core tests (the `.rktl` files in
`pkgs/racket-test-core/tests/racket/`) under the WASM/node build. Each
`.rktl` is a flat script that expects to be `load`ed inside a session
that already evaluated `testing.rktl`, so the script concatenates the
two and pipes them through `node racket.js`, then greps for the per-test
summary line. It runs `.work/runtime/racket.js` with the test files in
`.work/racket` by default; set `RACKET_WASM_JS` and `RACKET_WASM_CLONE` to use
others. Suites run in parallel (`JOBS`, default 4).

```sh
test/node/run-tests.sh             # default slice
test/node/run-tests.sh list hash   # by name
JOBS=1 test/node/run-tests.sh      # one at a time
```

The default slice covers `control` (delimited continuations / prompts),
`contmark`, `generator`, `list`, `hash`, `string`, `bytes`, `for`,
`number`, `fixnum`, `flonum`, `math`, `chaperone`, `error`, and
`stxparam`. All 15 suites pass at upstream
`ed460648b8` (324,656 tests). (`param.rktl` and
`port.rktl` are intentionally not in the default slice: the former has
a cosmetic test that pattern-matches on the source-file name in an
error trace, which fails because we drive the harness through stdin;
the latter exercises subprocess/network features that rktio does not
implement on Emscripten and hangs.)

`test/node/run-wasm-backend.sh` covers what is specific to the machine type and
not in those suites: run-time compilation, foreign calls and callbacks with various
C types, reclaiming compiled code, and places, where each has its own WebAssembly
function table.

## Continuous integration

`.github/workflows/ci.yml` builds the IDE and runs its tests on every push to
`main` and on PRs. Two jobs:

- **`build`** — `racket build/main.rkt app apps/ide` (the IDE is built like any
  other app), then the FFI draw-stack smoke (below), then it uploads
  `apps/ide/dist/` as the `ide-dist` artifact. It sets up Racket/Node/emsdk,
  restores the content-addressed runtime cache, and — only on a cold build —
  builds + caches a host toolchain (see below) to pass as `--scheme/--racket`.
- **`browser-tests`** — `needs: build`; it calls the reusable
  `browser-tests.yml`, which downloads the `ide-dist` artifact and runs the
  Playwright smoke suite (`test/browser/`) in headless Chromium.

**Why it's usually fast.** Cold builds are heavy (emsdk + a host threaded Chez +
the emcc link, ~30–45 min), but a build whose key inputs are unchanged is a
*clone-free, emsdk-free* cache assemble in seconds (`ensure-base-runtime!`
returns straight from the cache without touching the clone — see "the two build
layers"). `actions/cache` persists `.work/{runtime,sdk,app-payload}-cache` keyed
on the same inputs the build-key is computed from: the upstream commit,
`build/em-build.rkt`, `wasm-deps/`, `runtime-glue/`, `package-patches/`,
`apps/ide/app.rkt`, and `packages/web-repl/`. Any change to those busts the
cache → a full cold rebuild; everything else (app/page/example/test edits) hits
it. The clone and Racket build (`.work/{racket,build}`) are **not** cached.

**FFI draw-stack smoke.** `test/node/run-draw-stack.sh` wraps
`draw-stack-test.rkt` into a pass/fail gate: it asserts `ffi-lib` resolves
`libcairo` and that a real `cairo_image_surface_create_for_data` + paint back the expected `40 80 ff ff` pixel. It runs `.work/runtime/racket.js`, which
exists **iff a cold build happened**, exactly when the cairo/png/freetype linkage
could have changed. On a warm cache-hit build the wrapper skips (exit 0). It does
*not* assert on the test's `dynamic-require racket/draw/unsafe/...` lines: the
base runtime has no `draw-lib`, so those requires error benignly (the live cairo
paint is the real end-to-end proof).

**Host toolchain for the cold path.** A cold build needs a host Racket whose
version matches upstream and a matching host Chez Scheme (see "Host Racket and
host Chez Scheme"). A stock runner has neither. The orchestrator can build the
Chez Scheme but not the Racket, so CI builds both from `racket/racket` at the same commit,
starting with `make fetch-pb`, and caches the tree on the commit SHA. The host build
is gated on the orchestrator cache *missing*. The **first CI run is cold**: the
host toolchain build plus the orchestrator's own cross-build.

**No pinned upstream.** The first step gets the latest upstream commit and sets
`RACKET_WASM_REF`. That commit is part of both cache keys, so the first run after
any push to `racket/racket` is a cold build. If that turns out to be too often, set
`sha` in that step less eagerly (e.g., to the latest commit as of some day of the
week).

**emsdk version.** CI pins the version that was verified locally, because a
floating `latest` broke the browser surface once: between 5.0.7 and 6.0.2,
`mainScriptUrlOrBlob` stopped being read by default, and the runtime hung at
"Preparing (1)". The link now asks for that property explicitly.

**Deploy** to Netlify (COOP/COEP headers already in
`apps/ide/public/netlify.toml`) is intentionally left as a commented `deploy`
sketch in `ci.yml`; wire it as a `needs: [build, browser-tests]` gate once the
suite is trusted.

## Performance vs. native Racket CS

`test/node/perf-bench.rktl` is a single-threaded, CPU-bound
microbenchmark shared by both runtimes. It is timed *internally* with
`current-process-milliseconds` / `current-inexact-milliseconds`, so the
WASM runtime's startup cost is excluded -- the
numbers below are steady-state compute only. Run it by piping the script
through either runtime's stdin REPL:

```sh
# native host racket
racket < test/node/perf-bench.rktl | grep BENCH
# WASM under node
node .work/runtime/racket.js < test/node/perf-bench.rktl | grep BENCH
```

Measured on December 25, 2026 on a 10-core Apple Silicon Mac with Node v26.15.1.
Both WebAssembly builds are from upstream commit `ed46064`. Each figure is
wall-clock ms from one run, and the script repeats each kernel 5-20 times, so
differences of 10% or so don't mean anything.

| kernel | what it stresses | native | twasm32 | tpb32l | twasm32 / native | tpb32l / twasm32 |
|--------|------------------|-------:|--------:|-------:|-----------------:|-----------------:|
| `fib33`        | non-tail integer recursion / call overhead | 148 | 726 | 3,134 | 4.9x | 4.3x |
| `tak.24.16.8`  | deep recursion                              | 76 | 267 | 1,493 | 3.5x | 5.6x |
| `ack.3.9`      | recursion + branching                       | 115 | 439 | 2,358 | 3.8x | 5.4x |
| `sum-loop-50M` | counted loop, integer accumulate            | 212 | 4,854 | 8,771 | 23x | 1.8x |
| `fsum-20M`     | flonum divide/add in a loop                 | 450 | 2,312 | 5,182 | 5.1x | 2.2x |
| `sieve-10M`    | vector read/write, memory-bound             | 391 | 399 | 3,168 | 1.0x | 7.9x |
| `list-sort-1M` | cons allocation + `sort`                    | 277 | 1,000 | 5,204 | 3.6x | 5.2x |
| `string-1M`    | `number->string` + output-string port       | 324 | 1,330 | 2,424 | 4.1x | 1.8x |

- **`sum-loop-50M` is slow because fixnums are 30 bits**, not because loops are slow.
  The accumulator reaches 1.25e15, so the kernel measures bignum addition, while a
  64-bit platform uses fixnums throughout. See "Traps to remember".

The speed of `twasm32` has costs in size, loading, and memory (times and memory are
typical of three runs in Node, with the IDE's packages in `share.data`):

| | tpb32l | twasm32 | ratio |
|---|---:|---:|---:|
| `racket.wasm` (with the `draw` deps) | 100 MB | 170 MB | 1.7x |
| ... with gzip | 34 MB | 56 MB | 1.6x |
| the IDE's `share.data` | 88 MB | 166 MB | 1.9x |
| ... with gzip | 56 MB | 115 MB | 2.1x |
| `node racket.js -n -e ''` | 0.34 s | 1.1 s | 3.3x |
| ... peak memory | 0.7 GB | 1.7 GB | 2.5x |
| load `racket` and `pict` | 1.0 s | 3.0 s | 3.0x |
| ... peak memory | 0.8 GB | 2.2 GB | 2.7x |
| compile and run a small Rhombus program | 1.3 s | 3.6 s | 2.9x |
| ... peak memory | 0.9 GB | 2.6 GB | 3.0x |

So, `tpb32l` suits a page that needs to load quickly and does little computing, and
`twasm32` suits long-running computation.

`twasm32` code is larger because each code object has both a WebAssembly function
body and the pb instructions that it was generated from (see "Compiling Directly
to WebAssembly" in Chez Scheme's `IMPLEMENTATION.md`). Startup is slower because
the boot files' WebAssembly code is in the boot files, instead of in `racket.wasm`,
so it's compiled by the engine after loading. The same is true of every `.zo` file
that a program loads. The engine compiles in several threads, so loading also uses
more CPU time than these wall-clock times suggest.

## Preloading additional Racket packages

The main collections are embedded in `racket.wasm`; everything else has to be
opted in as a package.

### The mechanism

Racket finds installation-wide packages through `/racket/share/links.rktd` in the
runtime's file system. An entry of the form `(root (#"pkgs" #"<name>"))` says
"treat everything under `/racket/share/pkgs/<name>/` as if it were on the
collection root path."

Neither the links file nor the package tree is embedded in `racket.wasm`. Both
come from the **package payload**, `share.data`, which is loaded before Racket
starts; see "Packages as a separate data file". Upstream's build
also embeds packages installed in its own `em/share` directory; nothing is
installed there, because an embedded `links.rktd` would conflict with the
payload's.

### Adding a new package

1. **Catalog package** (like `draw-lib`)? Add its name to `'pkgs` in the app's
   `app.rkt`, or use `--pkgs`. Transitive deps come along. **Local package?** Add
   its directory to `'local-pkgs`; see "Local app packages" above.
2. Check whether it needs native libraries (see "FFI dependencies" below), and add
   them to `'wasm-libs`.
3. Rebuild with `racket build/main.rkt app <dir>`.

### Trimming doc-only build-deps

`raco pkg install --deps search-auto` resolves a package's `build-deps`
(docs/tests) as well as its runtime `deps` -- `pkg/private/install.rkt`'s
`get-all-deps` appends both unconditionally, and there is **no**
`--no-build-deps` flag. `--no-docs`/`-D` only stops docs from *building*;
the build-deps are still fetched and compiled. `--binary-lib` only strips
files *after* staging; it doesn't change which deps get resolved. So for a
monolithic catalog package whose `build-deps` drag in a large tree (the
classic offender is `racket-doc`), the only lever is the package
*metadata*.

The general fix is **binary-only packages via the catalog** (next section): a
`binary-lib` strip drops `build-deps` from every package's `info.rkt`, so the
final consume from the binary catalog resolves only runtime `deps` -- no
per-package work. **Use that, not a vendored trim.**

Historically (before the binary preload existed) the only lever was to
**vendor a hand-trimmed copy** as a local package: drop `build-deps` from
the copy's `info.rkt` so it shadows the upstream catalog entry. The lone
example was **`datalog`** (`pkgs/datalog/`), whose `build-deps`
(`racket-doc`, `scribble-lib`, `rackunit-lib`) were the entire bloat. That
vendored fork has been **removed** -- `datalog` now installs from the
upstream catalog and the binary strip prunes its build-deps like any other
package. Don't reintroduce per-package vendoring for build-dep trimming.

### Binary-only packages via the catalog

Shrinking the payload below the ~70 MB source ship means **binary-only**
packages: `.zo`-only, source + docs stripped, `build-deps` pruned. This now
lives in the **clone-free consume** (`build/consume.rkt`). The consume's
first pass (`refresh-pkg-catalog!`) re-emits each staged, in-place
twasm32-compiled package through `pkg/strip`'s `generate-stripped-directory` into
an SDK-keyed **dirs-catalog** of stripped package *directories*
(`work-dir/pkg-catalog/<sdk-key>/build-catalog/`); the second pass installs the
app's closure *from* that catalog. `pkg/dirs-catalog` over stripped dirs is used
rather than `raco pkg create` archives -- `generate-stripped-directory` already
emits a directory, so there is no archive/unarchive round-trip, and the repo
already builds dirs-catalogs.

`STRIP-MODE` (a constant in `consume.rkt`) is the size knob, and the two modes
have very different host-safety profiles:

- **`'built`** (initial/default) -- a near-pure copy: it drops only doc
  `.css`/`.js` + `synced.rktd`, and rewrites the package-level `info.rkt`. It
  **never reads or loads a `.zo`**, so it is completely host-safe on twasm32
  bytecode. Ships source, so the payload size is unchanged (~70 MB) -- it exists
  to prove the catalog pipeline end-to-end before the strip.
- **`'binary-lib`** (default) -- the real win: drops every `.rkt`/`.ss` that has a
  sibling `.zo`, plus `tests`/`scribblings`/`doc`/`.scrbl`/`.dep`, sets
  `assume-virtual-sources`, and prunes `build-deps` from the rewritten `info.rkt`.
  This mode calls `fixup-zo`, which `(read)`s each module `.zo` with
  `read-accept-compiled` (to strip test/doc submodules), so the strip **must run
  under the cross xpatch** -- a plain host racket traps decoding twasm32 fasl
  (`fasl-read: incompatible ... machine-type 'twasm32`). That is why the strip runs
  as a **subprocess** (`build/strip-catalog.rkt`) of the host racket with the same
  cross flags as the install (`-G <etc> -MCR <hostzo>:<xtgt> --cross-compiler
  twasm32 <cc>`): under it, `read` decodes the target `.zo`. `(strip-binary-compile-info #f)` keeps the
  strip from `managed-compile-zo`-ing the rewritten `info.rkt` on the host (which
  would inject host bytecode); the final cross `raco setup` compiles it for twasm32.
  On the IDE closure this took the payload 67 MB -> ~45 MB and the install set
  63 -> 52 packages (build-only deps pruned).

Both the strip and `create-dirs-catalog` call `get-info/full`, which **loads** a
package's `compiled/info_rkt.zo` if present -- and a twasm32 (or wrong-version) one
traps the host orchestrator (`fasl-read: incompatible ... machine-type 'twasm32`).
So `harvest!` **skips `info_rkt.zo`/`.dep`**: with them absent, `get-info` falls
back to the always-present source `info.rkt` everywhere (strip, dirs-catalog, and
`pkg-link-entry`), host-safe under any orchestrator version. `info.rkt` is
setup/pkg metadata, never loaded at program runtime, so the payload doesn't need
its `.zo` (the final cross `raco setup` regenerates it for twasm32 if wanted). This
is the in-process equivalent of the old path's `build/zo` machine-independent
mirror.

The catalog is **keyed by the SDK** (build inputs + `wasm-deps`) because its twasm32 `.zo`
depend on them, and it **accumulates**: each app's packages are staged + stripped
once (`--skip-installed` keeps re-runs incremental) and the final consume selects
just that app's closure out of it. A `STRIP-MODE` change is detected via a
`.strip-mode` sentinel and rebuilds the stripped dirs. `build-deps` pruning is
automatic in `'binary-lib`: with the local binary catalog as the install source,
`--deps search-auto` walks only runtime `deps`, so build-only packages
(`racket-doc`, `scribble-lib`, `rackunit-lib`, …) are never fetched -- the general
replacement for per-package vendoring (the old `datalog` hand-trim, long removed).

**Notes / traps (catalog path):**

- **`-lib` packages, not metapackages, in `PKGS`.** A metapackage like `pict`
  (vs `pict-lib`) or `draw` (vs `draw-lib`) is a catalog-only entry that just
  `implies` an implementation package plus a `-doc`; it has no directory, so it
  never enters the dirs-catalog and the final consume fails with `cannot find
  package on catalogs`. It also drags its `-doc` sibling's whole build-dep closure
  into the staging install. Use the `-lib` package, matching `draw-lib`.
- **List `-lib` package metadata is the only build-dep lever.** `--deps
  search-auto` resolves `build-deps` as well as runtime `deps` and there is no
  `--no-build-deps` flag; `--no-docs` only stops docs from *building*. So the
  staging pass still fetches build-deps -- the `'binary-lib` strip is what prunes
  them from the catalog `info.rkt` so the *final* consume resolves runtime `deps`
  only.

### Packages as a separate data file

The package tree is the part of the preload that changes most often (every
`PKGS` edit), and re-linking just to repackage it is the slow step. So **both**
surfaces ship the package payload as a **separate Emscripten data file** —
`share.data` + its loader `share.data.js` — instead of baking it into the emcc
link. Changing packages then means: re-install + repack (`pack-pkgs`),
**no relink** (and, since the packer is pure Racket, **no emsdk** either).

`racket.wasm` embeds only the boot files, main collections, and `/racket/etc`,
which change only with the upstream commit. The package tree isn't part of the link.

The packer (`build/pack.rkt`) is a **pure-Racket equivalent of
`file_packager.py`**, so it needs no `emcc`. The artifact is dead simple:
`share.data` is the package files concatenated, and `share.data.js` carries each
file's `[start,end)` + the directory tree and replays them into the file system via
the preload ABI below. Files go under `/racket/share/pkgs`, plus
`/racket/share/links.rktd`. A build packs automatically, and
`racket build/main.rkt pack-pkgs` repacks the base payload alone.

> The pure packer was verified equivalent to `file_packager.py` three ways: the
> two `share.data`s are byte-size-identical (same file set/bytes; only the
> *order* within the blob differs — `.data` and `.data.js` are a matched pair, so
> order is immaterial); executing **both** generated loaders against a mock
> `Module` builds a byte-identical virtual FS (same paths, same per-file hashes);
> and the real browser IDE boots on the pure `share.data` and loads packages from
> it (`racket/draw`, `pict`, `datalog`). The browser test harness
> (`test/browser`, `tools/eval.mjs`) drives that last check.
>
> One sharp edge the loader must respect: it does **all** FS work
> (`FS_createPath`/`FS_createDataFile`) inside its `preRun` callback, never at
> import time — `shell-worker.js` `importScripts`es it *before* `racket-web.js`,
> so the runtime and those hooks don't exist yet when the loader is first
> evaluated. (A loader that calls `FS_createPath` at import silently hangs the
> worker.)

Both surfaces emit and share **one** `share.data`/`share.data.js` pair; the
generated loader is environment-aware (browser `fetch` vs node `readFileSync`),
and `Module.locateFile` resolves `share.data` next to the script in either case.

The loader reproduces emscripten's **`--use-preload-cache`** (ported from
`tools/file_packager.py`'s `if options.use_preload_cache:` branch — the
`openDatabase`/`checkCachedPackage`/`fetchCachedPackage`/`cacheRemotePackage`
helpers and the try/catch preload flow, trimmed to this loader's FS-replay
shape). After the first download `share.data` is cached in IndexedDB
(`EM_PRELOAD_CACHE`, the upstream DB name/schema/64MB-chunking) keyed on a
content hash — `package_uuid`, embedded in the loader's manifest by
`data-package-uuid` in `build/pack.rkt`. A matching cache entry is served from
IndexedDB with no network; a mismatch (the bytes changed) re-fetches and
re-caches. The cache path is **browser-only and guarded**: the node and
`getPreloadedPackage` paths bypass it, a missing `indexedDB` falls straight
through to a plain `fetch`, and any IDB error is caught and falls back to a
direct fetch — so loading never *depends* on the cache and node never hits the
`indexedDB`-undefined throw. (file_packager uses sha256 for the uuid; Racket
ships no built-in sha256 and the value is an opaque equality token, so the pure
packer uses sha1, prefixed `sha1-` to keep the scheme explicit.)

Runtime wiring loads `share.data.js` so its loader pushes onto `Module.preRun`
and gates `run()` via `addRunDependency` until `share.data` is in MEMFS — so
`/racket/share/pkgs` is present before `main()`:

- **Browser:** `shell-worker.js` does `importScripts("./share.data.js")`
  **before** `importScripts("./racket-web.js")`. The loader runs in the worker's
  global scope, where its self-declared `var Module` binds to the `self.Module`
  the worker set up.
- **Node:** `racket.js`'s `Module` is module-scoped (not global) and there is no
  `importScripts`, so the baked-in `--pre-js` `node-load-share.js` reproduces the
  worker's environment: it puts this module's `Module` and `require` on
  `globalThis`, then runs `./share.data.js` via **indirect** `eval` (global
  scope). Direct eval would not do — the loader's own `var Module` would shadow
  ours and disconnect. Loading at runtime (not as another `--pre-js` payload) is
  what keeps the packages out of the link.

Two runtime methods the externally-loaded loader reaches by name —
`FS_createPath` and `FS_createDataFile` — plus `addRunDependency` /
`removeRunDependency` are added to each link's `-sEXPORTED_RUNTIME_METHODS` (the
two `RunDependency` helpers are also used by the share.data loader itself; the
embedded core files need none exported). If the loader references a method not
yet exported, boot aborts with an "X is not exported" error — add it to that list
and rebuild. (The pure packer deliberately uses only these four, the same set
`file_packager` reached for, so the export list is unchanged.)

### A `web-repl` helper collection

`packages/web-repl` is the home for the WASM browser-surface helpers, so IDE users
`(require ...)` them instead of pasting `vm-eval` blobs. It's a local package that
the IDE lists in its `'local-pkgs`. Modules:

- `web-repl/display-bm` -- `(display-bm bm)` blits a racket/draw
  `bitmap%` to the page (one inline `<canvas>` per call).
- `web-repl/canvas` -- raw `canvas-blit-{rgba,argb,bgra}` over the
  three `wasm_canvas_blit*` channels.
- `web-repl/dom` -- `(dom-eval js)`, the synchronous DOM RPC.
- `web-repl/http` -- `(http-get url)` -> `(values status body)`.
- `web-repl/print` -- `install-bitmap-printer!`, a `current-print`
  hook that renders bitmap-valued results via `display-bm` (the IDE
  installs it as a prelude). Bitmap detection is duck-typed on
  `get-argb-pixels` (only `racket/class`); picts are rendered with
  `pict?`/`pict->bitmap`/`inset`, bound via **`dynamic-require` at module
  load** (not a static `require`) -- see "pict printing" below.
- `web-repl` (`main.rkt`) re-provides all five.

> **pict printing: `dynamic-require`-at-load + a 1px inset.** Two
> non-obvious constraints shape `web-repl/print`:
>
> 1. **Why not `(require pict)` / `(require pict/convert)` statically.**
>    `pict-balloon2` (pulled transitively by `rhombus-pict-lib`) is a
>    *single-collection* package literally named `pict`
>    (`(define collection "pict")`, `assume-virtual-sources #t`). In the
>    cross `raco setup` that compiles the local `web-repl` source package,
>    its directory shadows the `pict` collection: resolving any `pict` /
>    `pict/convert` module path lands in `pict-balloon2/<x>.rkt` (which
>    doesn't exist) and errors -- and because `assume-virtual-sources`
>    makes setup *believe* the file is there, it doesn't fall through to
>    `pict-lib`. Worse, `run-install`'s benign-error tolerance
>    (`consume.rkt`, the "packages installed, although setup reported
>    errors" launcher-template case) swallows this *real* compile error,
>    so the build silently ships `share.data` **without** `print.zo` /
>    `main.zo`. Binding the entry points through `dynamic-require` (a
>    runtime call) means compiling `web-repl` never resolves `pict`; the
>    runtime module resolver in the packed image resolves it fine. (If you
>    touch this and see picts stop rendering, check the manifest:
>    `grep -o 'web-repl/compiled/print_rkt.zo' apps/ide/dist/share.data.js`.)
> 2. **Why `dynamic-require` at *module load*, not at print time.**
>    Deferring the `dynamic-require` into the `current-print` lambda trips
>    a draw-lib init-order bug under WASM (`cairo-lock-name` referenced
>    before `cairo.rkt`'s instance initializes `pango.rkt`'s import) when
>    draw-lib is first instantiated lazily mid-REPL. Resolving the
>    bindings at module instantiation -- the prelude loads `web-repl/print`
>    before `enter!` runs the user program, in the clean REPL namespace --
>    instantiates cairo/pango once, in order, exactly as the old static
>    `(require pict)` did.
> 3. **The 1px inset.** `pict->bitmap` sizes the bitmap to exactly
>    `ceiling(width) x ceiling(height)`, so a border drawn on the pict's
>    bounding edge (e.g. `frame`) sits on the last pixel boundary. The
>    WASM cairo build's `'aligned` snapping rounds that stroke *outward*
>    and clips the right/bottom border (desktop cairo rounds inward, so it
>    shows there). Rendering `(inset v 1)` gives a 1px transparent margin
>    so the edge stroke always has a pixel column to land in.

Each wraps a `Sforeign_symbol`-registered primitive through
`ffi/unsafe/vm` (`vm-eval` + `foreign-procedure`), the only FFI path
that works without dlopen (see "Calling WASM-specific primitives from
Racket"). The `vm-eval`s run at module *instantiation* -- inside the
wasm image, where the symbols exist -- so the host/cross `raco setup`
that only compiles these to `.zo` never trips on them. Nothing in the
collection requires `racket/draw`: the primitives are reached by name
and `display-bm` takes its `bitmap%` by argument (the user's drawing
code is what requires `racket/draw`).

### FFI dependencies

Most non-trivial packages bind to native libraries via `ffi-lib` +
`get-ffi-obj`. There is no dynamic linking, so everything is linked statically,
and both steps consult tables:

- `(ffi-lib "<name>")` succeeds only if the library was declared with
  `racket_em_builtin_library`. A recipe's `DEP_FFI_LIBS` does that. Otherwise,
  the failure is the same as for a missing library on any platform.
- `(get-ffi-obj "<symbol>" lib)` succeeds only if the function was registered with
  `Sforeign_symbol`. The `DEP_SYMBOLS_MODE=scrape` line in a recipe registers every
  public symbol of the static archive, as found by `llvm-nm`. Otherwise, the
  failure is `could not find export from foreign library`, which names the missing
  entry point.

The fix for either is a recipe for the library; `wasm-deps/deps/cairo.sh` is the
template for a meson recipe with symbol scraping.

`runtime-glue/c/wasm_stubs.c` has stubs for the few cases where binding to a no-op
unblocks load (`wasm_unimplemented_stub` and `wasm_passthrough_stub`, registered
in `em-foreign.c`). That's not a substitute for linking the library: WASM
`call_indirect` is signature-typed, so a stub works only for callers whose
signature matches the stub's.

### `racket/draw`

**`(require racket/draw)` works.** Tier 2's full native dep tree is
linked (Cairo + libpng + FreeType + libjpeg-turbo + pcre2 + expat +
GLib + FontConfig + HarfBuzz + Pango, ~12 archives totalling several
megabytes of static code). `make-bitmap` returns a real `bitmap%`,
`make-dc` returns a working `bitmap-dc%`, and `(send dc draw-ellipse
...)` / `(send dc draw-rectangle ...)` execute through Cairo's
software backend without error.

> **Text rendering -- works on node AND the browser.** Drawing (geometry)
> works as above. *Text* (`get-text-extent`, `draw-text`, `pict`'s `text`)
> required three function-pointer/signature fixes plus fontconfig
> provisioning (node), and then `-sPROXY_TO_PTHREAD` + two glue/runtime
> tweaks (browser). See the "Text / Pango" section
> just below for the node fixes and "Browser text" for the PROXY fix and where
> each change lives. The browser IDE now renders Pango text inline (verified in
> headless Chromium); `web-repl/text`'s Canvas-2D path remains available as a
> font-free alternative.

A handful of libm / libc essentials (fmod, pow, sqrt, sin/cos/tan,
atan2, exp/log, floor/ceil/round/trunc, fabs) are registered in
`runtime-glue/c/em-foreign.c` because draw-lib's color math reaches them via
`(ffi-lib #f)` (look in any opened library). The Emscripten sysroot
links the math library statically; the Sforeign_symbol entries
just expose the addresses to `Sforeign_lookup`.

Stubs in `wasm_stubs.c` cover the small set of libc functions
GLib/FontConfig reference but the wasm32-emscripten sysroot doesn't
ship: copy_file_range, splice, fallocate, close_range, free_sized,
free_aligned_sized, pthread_setname_np, pthread_getaffinity_np,
__sched_cpucount, posix_spawnp, res_query, g_inotify_file_monitor_get_type,
getprogname. None get called on the drawing path; they exist so
wasm-ld can satisfy references.

### Text / Pango: three function-pointer-cast traps + fontconfig (node)

Text -- `racket/draw`'s `get-text-extent`/`draw-text`, and anything on them
(`pict`'s `text`) -- used to die with `RuntimeError: null function or
function signature mismatch`. Pure geometry was always fine; only the font
path trapped. All three root causes are the **same class of bug**: a function
pointer called through a signature that doesn't match the callee's real wasm
type. Native ABIs tolerate this; WebAssembly's `call_indirect` is strictly
type-checked and traps. Empirically only an **argument-count** mismatch traps
(a return-type-only mismatch does not). The trap surfaced at three layers,
peeled one at a time:

1. **GObject `class_init`** (GLib). The first font call,
   `pango_cairo_font_map_new` -> `g_object_new`, registers the font-map's
   GObject type hierarchy; GLib's `GTypeInfo`/`G_DEFINE_TYPE` cast a narrowly
   typed `class_init` (`void (SomeClass*)`, wasm `vi`) to the generic
   `GClassInitFunc` (`void (gpointer, gpointer)`, wasm `vii`). **Fix:**
   backport the gobject subset of the Fluendo glib WASM fork's "Fix function
   pointer cast issues" commit as `wasm-deps/deps/glib-fpcast.patch`, applied
   in `wasm-deps/deps/glib.sh`'s `wasm_dep_patch` (idempotent, guarded on the
   new `class_data` arg). Pango's own types, compiled against the patched
   `gtype.h`, are fixed too. No `-sEMULATE_FUNCTION_POINTER_CASTS`.
2. **GObject `iface_init`** (GLib). `G_IMPLEMENT_INTERFACE` only drops the
   cast; it can't adapt a consumer's 1-arg `iface_init`, so `gtype.c`'s
   `type_iface_vtable_iface_init_Wm` still called it as a 2-arg
   `GInterfaceInitFunc`. Every `iface_init` on this stack is genuinely 1-arg,
   so `glib.sh` additionally `sed`s `gtype.c`'s call site to invoke it through
   its real 1-arg signature (covers all consumers without patching them).
3. **`cairo_font_options_copy`** (draw-lib, a genuine upstream Racket bug). It
   is `cairo_font_options_t* (const cairo_font_options_t*)` -- **one** arg
   returning a pointer -- but `cairo.rkt` declared it
   `(_cfun _cfo _cfo -> _void)` (two args, void). `set-font-antialias` calls
   it only `(when o ...)` where `o` is the context's existing font options;
   that is usually NULL (so it never bit native or a fresh context) but is
   non-null on the real dc path. **Fix:** rebind it 1-arg `-> _cfo` with the
   `allocator` wrap (like `cairo_font_options_create`), and in `dc.rkt` use
   `(if o (cairo_font_options_copy o) (cairo_font_options_create))`.

**How fix #3 is carried (catalog source patch).** This repo fetches `draw-lib`
from the network catalog via the clone-free consume rather than vendoring it,
so the fix lives as `package-patches/draw-lib/cairo-font-options-copy.patch`.
`build/consume.rkt`'s `refresh-pkg-catalog!` applies it to the *staged*
`draw-lib` source after the `--no-setup` fetch (no compile yet) and then runs a
single `raco setup --pkgs <whole staged closure>` (`setup-pkgs!`, same host-safe
`-MCR`/`-G` cross discipline), so the built catalog archives **patched**
`twasm32` `.zo` and every dependent compiles against the patched source
(`discover-pkg-patches` scans `package-patches/<pkg>/*.patch`). The patch dir is
folded into the **build key** (`build/cache.rkt` / `config.rkt`
`package-patches-dir`), so editing it yields a fresh SDK/catalog/payload. (The
real fix is upstream in `racket/draw`, worth a PR.)

> **Two traps that cost time here, both now handled:**
> - **Apply with `patch`, not `git apply`.** The staged tree lives under
>   `.work/` (inside the racket-wasm git repo). `git apply` is repo-aware: it
>   resolves paths against the repo *toplevel*, not the cwd, so it silently
>   no-ops (exit 0!) on the gitignored staging dir. `apply-pkg-patches!` uses
>   `patch -p1` (repo-agnostic, cwd-relative) with a **forward dry-run** as the
>   idempotency probe (exit 0 = not yet applied; nonzero + "previously applied"
>   = skip; other nonzero = the patch drifted from the package version → error).
>   BSD `patch -R --dry-run` succeeds on *both* states, so it can't detect
>   already-applied.
> - **Recipe edits must invalidate the dep cache.** `wasm-deps/deps.sh`'s
>   `wasm_dep_manifest_hash` now folds in the recipe `.sh` + its sibling
>   `.patch` files; before this, editing a recipe's `wasm_dep_patch` (e.g.
>   adding the glib fpcast patch) left the dep "up to date" and silently linked
>   the **unpatched** library. **Cross-dep caveat:** the manifest tracks only a
>   dep's *own* recipe, so patching a dependency's *headers* (glib's `gtype.h`)
>   does not auto-rebuild its consumers (pango). The fpcast change here forced a
>   full stack rebuild (the manifest *formula* changed), which recompiled pango
>   against the patched glib in leaf→root order; a future targeted glib-only
>   edit must force-rebuild the GObject consumers by hand.

**A fourth cast trap, surfaced by the GUI backend: `cairo_pattern_reference`.**
The same class of bug bit the mred/wasm backing-store flush path (`backing-draw-bm`
in `mred/private/wx/common/backing-dc.rkt`, reached when a canvas paints).
`cairo_pattern_reference` is `cairo_pattern_t* (cairo_pattern_t*)` -- it returns
the pattern -- but `cairo.rkt` bound it `(_cfun _cairo_pattern_t -> _void)` with a
`(retainer cairo_pattern_destroy car)` wrap (the retainer extracts the *arg* via
`car`, so the ignored return was fine on native). Under wasm's typed
`call_indirect` the `(i32)->()` call site vs the real `(i32)->i32` function traps
("null function or function signature mismatch"). **Fix:** rebind it
`-> _cairo_pattern_t` (the retainer wrap is unchanged -- it still retains the
first arg). Carried as `package-patches/draw-lib/cairo-pattern-reference.patch`,
same mechanism as fix #3. Lesson: any cairo binding declared `-> _void` whose C
function actually returns a value is a latent wasm trap; audit `*_reference`/
`*_copy`/`*_create` siblings when a new draw path lights up.

**A fifth class of cast traps, surfaced by DrRacket's text editor: Pango
GFunc/GCopyFunc casts.** The editor calls `pango_layout_get_iter` which calls
`pango_layout_check_lines` → `pango_layout_get_effective_attributes` →
`pango_attr_list_copy` → `g_ptr_array_copy(attrs, (GCopyFunc)pango_attribute_copy,
NULL)`. `pango_attribute_copy` is `PangoAttribute* (const PangoAttribute*)` --
one arg, wasm type `(i32)->i32` -- but `GCopyFunc` is
`gpointer (gconstpointer, gpointer)` -- two args, `(i32,i32)->i32`. The same
pattern appears at five more Pango call sites on the text path: four `(GFunc)`
casts of 1-arg free functions (`free_metrics_info`, `pango_item_free`,
`pango_attribute_destroy`) passed to `g_slist_foreach` / `g_list_foreach`. These
are all in Pango's own source (not a Racket binding issue). **Fix:** add thin
static 2-arg wrapper functions at each call site in `wasm_dep_patch` inside
`wasm-deps/deps/pango.sh` (idempotent, guarded on wrapper presence). Affected
files: `pango/pango-attributes.c`, `pango/pangocairo-font.c`,
`pango/pangofc-font.c`, `pango/pango-context.c`, `pango/pango-item.c`,
`pango/pango-markup.c`.

**A sixth class: GLib's own `g_list_free_full` / `g_slist_free_full` /
`g_queue_free_full` / `g_queue_clear_full` / `g_async_queue_unref`.** GLib
implements these by casting the `GDestroyNotify` free argument (1-arg: `void
f(ptr)`) to `GFunc` (2-arg: `void f(ptr, ptr)`) and passing it to the
corresponding `_foreach`. The trap is latent -- it only fires when the list/queue
is non-empty. On the text path, `pango_layout_check_lines` calls
`g_list_free_full(state.baseline_shifts, g_free)` on every layout check; this is
safe only as long as `baseline_shifts` is NULL (no baseline-shift attributes in
the text). **Fix:** in `wasm-deps/deps/glib.sh`'s `wasm_dep_patch`, replace the
foreach-with-cast bodies with direct loops that call the `GDestroyNotify` at its
correct 1-arg type. Four files patched: `glib/glist.c`, `glib/gslist.c`,
`glib/gqueue.c`, `glib/gasyncqueue.c`.

**A seventh: libpng and libjpeg result types, exposed by `twasm32`.** draw-lib
declared the wrong result type for two libpng functions and seven libjpeg
functions, such as `png_get_IHDR` as `-> _void` when it returns `png_uint_32`.
With `tpb32l`, any call that didn't match one of the kernel's fixed prototypes went
through libffi, whose JavaScript calls the function in a way that ignores extra or
missing results. A `twasm32` foreign call is a direct `call_indirect`, so it traps,
and reading any PNG killed the runtime. **Fix:**
`package-patches/draw-lib/png-jpeg-result-types.patch`; the real fix belongs in
draw-lib.

All of draw-lib's bindings were compared with the function types in the
`.work/deps` archives on December 24, 2026: apart from functions that don't exist
on this platform, those nine and the two cairo functions above were the only
mismatches out of 240. To repeat that for another package or version, make
`_cprocedure*` and `get-ffi-obj*` in a copy of `ffi/unsafe` print each name with
the `ctype->layout` of its argument and result types, load the package's modules,
and compare to the type and "linking" sections of the archives' object files.

**Systematic detection: `-Wcast-function-type`.** This clang flag warns at
compile time on any explicit cast of a function pointer to an incompatible type.
It is now threaded through `wasm-deps/wasm-emscripten.cross` (`c_args`/`cpp_args`)
and `deps.sh`'s autotools `emflags`. Future dep version bumps or new deps will
surface remaining mismatches in the build log rather than as runtime traps.
*Note:* `g_list_sort` / `g_slist_sort` (which cast `GCompareFunc` through `GFunc`
to `GCompareDataFunc` in their internal sort helpers) are also technically
affected, but those code paths are not on our Pango text path and the fix would
require rewriting the sort infrastructure; defer until actually triggered.

**Fontconfig provisioning (makes node text reliable).** With the three casts
fixed, text *executes*, but was flaky without a config + a font
(`FcInitLoadConfigAndFonts` returns NULL; Pango then sometimes returns
degenerate metrics and `pict->bitmap` fails). Fixed by shipping
`runtime-glue/fonts/` (DejaVuSans.ttf + a minimal `fonts.conf`): the link embeds
them at `/share/fonts/DejaVuSans.ttf` and `/etc/fonts/fonts.conf` on both surfaces,
and `em-foreign.c` sets `FONTCONFIG_FILE`/`FONTCONFIG_PATH`/`HOME`/`XDG_CACHE_HOME`
and makes a writable cache directory before boot. **Under node, text now renders
reliably.**

**Why not `-sEMULATE_FUNCTION_POINTER_CASTS=1`.** It would fix the C-side casts
at once, but (a) it doesn't link -- `wasm-opt --fpcast-emu` aborts with
`max-func-params needs to be at least 17` and Emscripten exposes no knob to
forward `--pass-arg`; (b) it rewrites the whole function table, endangering
Chez's self-tagged foreign-callable indices; and (c) it wouldn't fix #3, which
is a Racket-level binding bug, not a C cast.

#### Browser text: the GLib thread deadlock and its fix (`-sPROXY_TO_PTHREAD`)

`racket/draw` text first appeared to **hang in the browser shell** -- not a
signature bug, the shell's threading model. The font path makes GLib spin up a
helper thread and `g_cond_wait`s for it:

```
S_pb_interp -> ffi_call -> pango_layout_get_iter -> ...
  -> pango_fc_font_map_get_config -> g_cond_wait
  -> pthread_cond_wait -> _do_futex_wait        (blocks forever)
```

The cause: `shell-worker.js` runs the Emscripten module *inside a Web Worker*
that boots Racket and then blocks synchronously (`Atomics.wait` on the SAB
stdin/DOM rings). When Racket runs **on** that worker, the worker is the
module's "main thread", so it can never spawn/handshake the GLib helper thread
the cond waits on (node spawns it fine, hence node always worked).

**Fixed by running Racket on a proxied pthread (`-sPROXY_TO_PTHREAD`).** The
pieces are:

1. **The link** uses `-sPROXY_TO_PTHREAD` (from upstream, on both surfaces) and
   `-sPTHREAD_POOL_SIZE=4` (ours, browser only). `main()`/Racket runs on a child
   pthread (a nested worker); the shell worker becomes the proxy-pump/main thread
   and stays free to service `pthread_create` + proxied main-thread ops, so the
   GLib helper thread spawns and `g_cond_wait` completes. The rings are shared
   memory, so they keep working across the thread boundary.
2. **`runtime-glue/shell-worker.js`** sets `Module.mainScriptUrlOrBlob =
   "./racket-web.js"`. Without it, Emscripten spawns its pthread pool by
   `new Worker(_scriptName)` where `_scriptName` is the *current* worker's URL
   (`shell-worker.js`, because the module is loaded via `importScripts` and
   can't discover its own URL) -- spawning useless extra `shell-worker.js`
   instances so the proxied `main()` never boots (stuck at "Downloading…").
   Pointing it at the real module makes the pool spawn `racket-web.js` in
   pthread mode.
3. **`wasm_canvas.c`** delivers the pixel blit via `MAIN_THREAD_EM_ASM` instead
   of `EM_JS`. Under PROXY the blit runs on the Racket pthread, whose
   `self.postMessage` reaches the shell worker, *not* the page -- so picts
   computed but never rendered. `MAIN_THREAD_EM_ASM` proxies the `postMessage`
   to the main thread (the shell worker), whose `postMessage` reaches the page;
   when Racket already runs on the main thread (non-proxy / node) it runs
   inline, so the change is surface-agnostic. (Watch the EM_ASM comma trap: the
   C preprocessor protects commas only inside parens, not the `{ }` body, so use
   one `var` per statement, not `var a=$0, b=$1`.)

**Verified end-to-end in headless Chromium** against a freshly served `dist/`:
the core REPL boots/evals/exits under PROXY; `get-text-extent`/`draw-text` run
with correct metrics and no hang (run-then-exit *and* the interactive IDE REPL);
and a `(text …)` pict **renders inline as a `<canvas>`** in the IDE Interactions
pane. `-sPTHREAD_POOL_SIZE` alone (no PROXY) was the earlier dead end -- it hung
at startup because the pool handshake also needs the worker to pump messages,
which it can't once it boots Racket synchronously; PROXY is what frees it.

**Page-side follow-up: PROXY reorders `ready` ahead of the loader-status drain.**
With PROXY the worker posts `ready` (from `onRuntimeInitialized`) *before* the
final Emscripten `setStatus("")` that fires as the file-packager drains its
~thousands of per-file run-dependencies (one `removeRunDependency` per packaged
`share.data` file, each also calling `setStatus`). The page driver
(`apps/ide/ide.js`) showed "Running" on `ready`, then that one trailing
`status ""` downgraded the chip back to "Assets loaded" and it stuck there --
the runtime was actually up, but the surface looked hung (and headless tests
that wait for `#status === "Running"` timed out). Fix: `ide.js`'s `status`
handler ignores all loader status once `ioReady` is set (after `ready`) --
Emscripten's loader status only describes boot and is meaningless once Racket is
running. (`ide.js` is app surface, not part of the runtime cache key, so this is
picked up by the post-build example-merge with no relink.)

## Calling WASM-specific primitives from Racket

WASM-specific C functions (sync-XHR HTTP, pixel-buffer-to-canvas blit, etc.) live
in `runtime-glue/c/wasm_*.c`. `runtime-glue/c/em-foreign.c` registers them with
`Sforeign_symbol` in `racket_em_init_foreign`, which upstream's
`--enable-emforeign` arranges to call during boot. A new file also needs to be
listed in `common-glue` or `browser-glue` in `build/em-build.rkt`.

Available primitives today (both reachable from Racket via the
`vm-eval` + `foreign-procedure` pattern shown below):

- `int wasm_http_get(const char *url, void *out_buf, int out_buf_len)`
  -- synchronous HTTP GET from the runtime worker; status as int32
  followed by body bytes.
- `int wasm_canvas_blit(int id, int w, int h, const void *rgba)` -- copy a
  `w*h*4` RGBA8888 buffer out of the WASM heap and `postMessage` it
  to the page; the canvas surface (`ide.js` today) renders it
  via `putImageData`. Returns 0 in a Worker, -1 in node / wherever
  `self.postMessage` is unavailable. This is the Tier 1 pixel-output
  path for everything from manual byte-pushing to the `racket/draw`
  Cairo backend. The `_argb` / `_bgra` variants accept
  `racket/draw get-argb-pixels` output and Cairo `ARGB32` memory order
  respectively, rotating channels to RGBA during the copy out.

  **Canvas id contract.** The leading `id` selects the destination canvas,
  so output can address *multiple* canvases:

  - `id == 0` -- *ephemeral*: the page appends a **fresh** `<canvas>` into
    the `#output` pane per blit (`ide.js`'s `appendCanvas`), so a run that
    draws N bitmaps reads back as N inline images. This is the REPL pict /
    bitmap-printing path.
  - `id > 0` -- *addressable*: the page creates the `<canvas>` on the first
    blit for that id, then reuses + updates it in place. Each GUI window (a
    `frame%`, see the GUI backend section) and each `web-repl` canvas-window
    owns one such id. Ids come from a single global counter,
    `wasm_canvas_alloc_id()` (shared by the GUI backend and `web-repl`, so
    the two never collide in the page's id->element map); tear a canvas down
    with `wasm_canvas_destroy(id)`, which posts `{ type:"canvas-destroy", id }`.

  For GUI windows the id doubles as the event frame-id: each id'd `<canvas>`
  carries its own input listeners that tag events with that id, so the page
  owns where the windows sit (page-managed stacking) while the backend routes
  input per window.

  The `web-repl` collection wraps the ephemeral path: `(require
  web-repl/display-bm)` then `(display-bm bm)` reads a `bitmap%` with
  `get-argb-pixels` and calls `wasm_canvas_blit_argb` with id 0. For a
  persistent, addressable canvas use `web-repl/window`:
  `(open-canvas-window w h)` allocates an id, hands back a `bitmap-dc%` to
  draw into, and `(canvas-window-flush! win)` updates that one canvas in
  place; `(close-canvas-window win)` removes it.
  (Companion helpers in the same collection: `web-repl/canvas`,
  `web-repl/dom`, `web-repl/http` -- see "A `web-repl` helper
  collection" below.)
- `int wasm_dom_eval(const char *js_src, int src_len, char *out,
  int out_cap)` -- synchronous DOM RPC. See the next subsection.

### DOM interaction (synchronous RPC via SAB)

Workers have no DOM access (no `document`, no `window`), but the
WASM runtime hosts Racket on a worker so it can `Atomics.wait`-block
inside its REPL/stdin without freezing the page's event loop.
`wasm_dom_eval` bridges the gap by using the shared linear memory
as a single-slot RPC channel:

```
worker -> page    [cmd_seq, cmd_len, cmd_buf[]]
page   -> worker  [reply_seq, reply_len, reply_buf[]]
```

Worker side (the `wasm_dom_eval` EM_JS body in
`runtime-glue/c/wasm_dom.c`):

1. Copy the JS source string into `cmd_buf`, set `cmd_len`.
2. Atomically increment `cmd_seq` (release-publishes the data).
3. Loop on `Atomics.wait(reply_seq_addr, current)` until
   `reply_seq == cmd_seq`.
4. Copy `reply_buf[0..reply_len]` into the caller's output buffer.

Page side (an rAF loop in `ide.js`):

1. Each frame, read `cmd_seq`; if it advanced past the last value
   the page handled, decode `cmd_buf[0..cmd_len]` as UTF-8.
2. Run `eval(src)`, stringify the result.
3. Encode the result into `reply_buf`, set `reply_len`, store
   `reply_seq = cmd_seq`, `Atomics.notify` the worker.

This design preserves the worker architecture (no Asyncify cost on
everything else), gives Racket a synchronous-feeling DOM call from
its perspective, and caps per-call latency at one animation frame
(~16 ms) because the page only services commands on rAF. Reading
DOM state in a tight loop will be visibly slow at that rate; for
high-frequency UI the right answer is either a typed batch protocol
on top of the same transport or selective use of Asyncify on
specific hot paths.

#### v0 limits / future direction

`wasm_dom_eval` literally evaluates an arbitrary JS string. That is
fast to prototype with, but unsuitable for exposing to untrusted
Racket programs as-is. The clean migration path:

- Define a typed opcode list (`MAKE_ELEMENT`, `SET_TEXT`,
  `SET_ATTR`, `ON_EVENT`, `GET_ATTR`, ...).
- Encode commands as opcode + serialized args (CBOR or a compact
  custom format), replies as result-shape + bytes.
- The page-side dispatcher becomes a `switch (opcode)` over the
  typed operations rather than a JS `eval()`.
- Racket-side wrapper (`web-dom` collection?) exposes idiomatic
  Racket procedures over the typed protocol.

The transport (single-slot SAB, rAF service, `Atomics.wait`-blocked
return) does not change between v0 and the typed version -- only
the payload format and the page-side handler do. Event delivery
(page -> Racket, e.g. button clicks) reuses the existing stdin
ring with a typed framing, or adds a third dedicated ring.

A Racket-side wrapper (the `web-repl/dom` collection packages this):

```racket
(define wasm-dom-eval-raw
  (vm-eval '(foreign-procedure "wasm_dom_eval" (u8* int u8* int) int)))
(define (dom-eval js)
  (define src (string->bytes/utf-8 js))
  (define out (make-bytes 65536))
  (define n (wasm-dom-eval-raw src (bytes-length src) out (bytes-length out)))
  (bytes->string/utf-8 out #\? 0 n))

(dom-eval "document.title = 'hello'")
(define ua (dom-eval "navigator.userAgent"))
```

**`get-ffi-obj` on `#f` is not the usual access path.** These functions aren't in
any library, so the `web-repl` modules and the GUI backend use Chez's
`foreign-procedure`.

Reach `Sforeign_symbol`-registered names directly via Chez's
`foreign-procedure`, available from Racket through the
`ffi/unsafe/vm` shim that Racket itself uses for the rktio surface.
The pattern:

```racket
(require ffi/unsafe/vm)

(define wasm-http-get-raw
  (vm-eval '(foreign-procedure "wasm_http_get" (string u8* int) int)))

(define (http-get url)
  (define buf (make-bytes (* 1024 1024)))
  (define n (wasm-http-get-raw url buf (bytes-length buf)))
  (cond
    [(= n -1) (error 'http-get "transport error")]
    [(negative? n) (error 'http-get "response too large (~a bytes)" (- n))]
    [else
     (values (integer-bytes->integer buf #f #f 0 4)   ; HTTP status
             (subbytes buf 4 n))]))                    ; body

(define-values (status body) (http-get "https://api.github.com/zen"))
```

`vm-eval` runs the Chez form inside Racket's Chez runtime and returns
the resulting procedure. Bytevector-shaped args go straight through
(`bytes` IS a bytevector on CS), so allocation is `make-bytes` from
Racket. This pattern works for every Sforeign_symbol-registered
primitive without going through `ffi-lib` at all -- it's the right
recipe to give users of the WASM REPL.

### Browser GUI backend (mred) -- in progress

A `wx/wasm/` backend for `racket/gui` (mred) is being added to render to
HTML canvases: one `<canvas>` per top-level `frame%`, every widget drawn
by Racket via `racket/draw` onto a cairo image surface and blitted out with
`wasm_canvas_blit_argb` (editors/snips/picts draw through `dc<%>` so they
come for free). Each frame's blit is tagged with its frame-id (= canvas id;
see the canvas id contract above), so the page renders each window onto its
own addressable canvas, created on first blit and removed via
`wasm_canvas_destroy` when the frame hides. The page owns window placement
(page-managed stacking); `wx/wasm/queue.rkt` keeps a z-order only to decide
modal **input** grab, not which canvas paints. The runtime-level foundation
is in place; the mred backend itself + page event wiring are WIP.
See `gui-backend/README.md`.

Page->worker GUI input rides a third SAB ring, the mirror of the stdin
ring: **`runtime-glue/c/wasm_gui_events.c`** holds a fixed-width record
ring (6 int32 per record: type, frame-id, x, y, k, mods) and exposes
`wasm_gui_events_poll(out, max)` (registered in `em-foreign.c`,
reachable via `vm-eval`/`foreign-procedure`; node stub returns 0). The
ring accessors `_gui_events_addr/_cap/_fields` are added to the browser
link's `EXPORTED_FUNCTIONS`, and `shell-worker.js` posts their offsets to
the page in the `ready` message (`guiEvents`). `wasm_gui_events` is a
common prim (`common-glue`), linked into both surfaces.

The event-pump idle-wake is deliberately deferred: Cocoa's
`unsafe-set-sleep-in-thread!` needs OS threads this build disables, and
GTK's `unsafe-poll-ctx-fd-wakeup` depends on rktio `poll()` parking the
worker under WasmFS (unverified). The first milestone uses a periodic
~60 Hz poll of the ring (proves blit-out + event-in + the backend);
0%-idle wake (fd-wakeup or `Atomics.wait`-with-timeout) is a later
refinement once measured against a real build.

## What still has to be written

### Capability gaps (concrete TODOs)

1. **`#:pool 'own` thread pool slowdown surfaced by `port.rktl`.**
   The hypothesis that `port.rktl` was tripping an unimplemented
   rktio call turned out to be wrong on bisection. Output is
   *heavily* buffered in the WASM/node pipeline (no flush until a
   buffer fills, an explicit `(flush-output)`, or process exit), so
   the test pane looked stuck while the runtime was actually still
   making progress. The slowdown is real, though: the test at
   lines 152-164 (10 threads racing `(write-bytes #"a" o)` /
   `(read-bytes 1 i)` 1000× on a shared `make-pipe`) runs in
   milliseconds with plain `(thread ...)`, but takes effectively
   forever with `(thread #:pool 'own ...)` -- it scales fine up to
   ~100 iterations per thread and falls off a cliff between 100 and
   1000. Other patterns that use `#:pool 'own` for a single small
   workload (e.g. `port.rktl`'s 137-150 silent for-loop) finish
   fine. The smoking gun is "own-pool pthread workers + many
   write/read round-trips per iteration"; the conjecture is that
   `#:pool 'own` is spinning up an OS-thread-pool worker per thread
   and we are paying a per-iteration wake/yield round-trip that on
   a real OS costs microseconds but on WASM, where we link
   `-pthread` without `PROXY_TO_PTHREAD` / `PTHREAD_POOL_SIZE`,
   either falls back to something synchronous-ish or spins on a
   broken signal.

   Action items: (a) audit `racket/src/cs/rumble`'s
   `make-pthread-parameter` / pthread-pool layer to see whether
   `#:pool 'own` actually fans out to OS threads under WASM or
   transparently degrades to cooperative; (b) if it does fan out,
   either bump `PTHREAD_POOL_SIZE` in the link or short-circuit
   `#:pool 'own` to plain `thread` on `__EMSCRIPTEN__`; (c) if it
   doesn't, find the per-iteration cost. Either way port.rktl
   itself is *correct* on WASM, just unusably slow; once this is
   addressed it should re-join the default test slice.

   **Measured**: a full run of `port.rktl` under `node racket.js`
   takes about **6m49s wall time**, all 797 value tests + 278
   exception-field tests pass. The same suite on a native build
   takes a few seconds.

2. **Persistent home via WASMFS + OPFS (shipped 2026-06).**
   The browser surface runs on **WASMFS** (`-sWASMFS=1`, replacing the
   old `-sFORCE_FILESYSTEM=1 -lidbfs.js`), with `/home/web_user`
   mounted on an **OPFS** backend. OPFS gives synchronous
   `FileSystemSyncAccessHandle` I/O **directly on the Racket pthread**,
   durable on `close()`/`flush()` -- so persistence needs *no*
   exit-window flush and *no* clean `(exit 0)`: anything Racket has
   written and closed is already on disk. The IDE's
   process-per-run (`apps/ide/ide.js` still `worker.terminate()`s on
   Run/Stop) therefore persists user files across runs for free; only
   files left *open* at terminate are lost (as with any process kill).

   **As-built wiring** (browser only; the node surface uses Emscripten's default
   file system): `racket_wasm_browser_fs_init` (`runtime-glue/c/wasm_shell_io.c`,
   called from `racket_em_init_foreign`) does `wasmfs_create_opfs_backend()` +
   `wasmfs_create_directory("/home/web_user", ...)`, **fail-soft** to an
   in-memory directory if OPFS is unavailable or single-tab-locked (emscripten
   #24648). `wasm_shell_io.o` is linked into the browser surface only, so
   `em-foreign.c` declares the function weak. The console doesn't involve WASMFS;
   see "Threads and console I/O".

   **Why not the cheaper routes** (investigated 2026-06; answers the
   old "maybe proxy-to-pthread fixed mid-run flush?" TODO -- it did
   not). The browser link uses `-sPROXY_TO_PTHREAD` (the GLib
   font-helper-thread deadlock fix -- see the link flags), so `main()`
   runs on a child pthread and, *under legacy FS*, the canonical
   Emscripten FS lives on the shell-worker main thread (pthread
   syscalls proxied there). That main thread is **parked servicing the
   proxy for the entire run**, even while Racket idles in
   `Atomics.wait` on stdin -- so a legacy `FS.syncfs` can only run at
   `preRun`/`onExit`, never mid-run. Empirically (toy build +
   Playwright): a `postMessage` flush handler never ran mid-session; a
   `setInterval` armed in `onRuntimeInitialized` fired ~2 ticks then
   went silent; and `self.addEventListener("message", ...)` *broke
   PROXY_TO_PTHREAD boot* (collides with the proxy's message channel --
   only `self.onmessage` replacement is safe). The two rejected
   alternatives: **`-sASYNCIFY=1`** + an `emscripten_sleep(0)` yield in
   the stdin read (a real ~1.5-3x runtime / ~25% size tax on every
   build), and **page-mediated write-through** (hook FS writes, ship
   bytes over a SAB ring to the always-free page, have it write
   IndexedDB -- generic but you reimplement incremental FS-op mirroring
   + delivery guarantees). OPFS sidesteps both: durability is on the
   pthread itself, no parked thread in the path.

   A lower-blast-radius alternative that was **not** taken
   ("Route B"): keep legacy FS + console and write a *custom legacy-FS
   OPFS backend* mounted only at the persistent path -- rejected
   because it reimplements the async-acquire-then-sync-I/O proxy that
   WASMFS provides for free.

3. **Networking, real TCP via a WebSocket-bridged `rktio_network`.**
   *Partially shipped*: the browser build has a `wasm_http_get` C
   primitive (sync XHR from the runtime worker, see
   `runtime-glue/c/wasm_http.c`), reachable from the REPL via the
   `ffi/unsafe/vm` pattern above. Covers the HTTP / CORS-allowed
   case end-to-end.

   What it does *not* do: raw TCP, `racket/tcp`, sockets, persistent
   connections, anything POST-shaped that needs custom framing. The
   real fix is a WebSocket tunnel: a small server (~50 lines of node
   + `ws`), a JS shim on the page that owns the WebSocket and
   proxies bytes to/from per-connection shared-memory rings, and an
   `__EMSCRIPTEN__` branch in `racket/src/rktio/rktio_network.c`
   that delegates to those rings instead of calling `socket(2)`.
   With this, `(get-pure-port (string->url "..."))` would Just Work.
   Significant effort, on the order of a week, plus the
   bridge-server deployment caveat (must be locally hosted or
   target-allowlisted; otherwise it's an open relay).

   A useful intermediate alternative: a `racket/websocket` library
   that lets Racket *be* a WebSocket client (no bridge needed,
   server must speak WebSocket). Half-day; orthogonal to the bridge
   work.

4. **Native-feel line editing (libedit on WASM).** macOS / Linux
   Racket gets readline-style line editing because `readline-lib`
   FFIs against libedit/libreadline. We don't have either in the
   WASM build. Two paths: (a) port libedit (~10k LOC of BSD-licensed
   C, with termcap and signals to stub) and statically link it;
   (b) write a pure-Racket readline-equivalent that uses raw-mode
   terminal escapes. (a) is the smaller language project (~1-3
   days) and would make `(require readline)` Just Work. (b) helps
   every Racket user without readline installed and could be a new
   package, but is a bigger ergonomics undertaking. The current
   browser shell sidesteps both by using a `<textarea>`; a node
   REPL still wants this.

5. **Remaining upstream wish list.** Racket and Chez Scheme need no patches. What
   would simplify `build/em-build.rkt` further: detecting content changes in files
   named by `EM_LDFLAGS`, and the `rktboot` problem described in "Host Racket and
   host Chez Scheme". The `racket/draw` fixes in `package-patches/draw-lib` belong
   in that package's repository.

### Lower priority

1. Profile and trim the **browser** shell's startup and asset
   download (the ~100 MB `racket-web.wasm`, ~28 MB with Brotli, is fine for node but
   heavy for the web): compression, streaming instantiation, lazy
   `/collects`.
2. (Stretch) Emscripten linear-memory prewarm snapshot — only if a
   sub-second cold start is needed.
