# Claude operating notes for racket-wasm

This repo builds **Racket CS for WebAssembly** (Emscripten) from *unmodified
upstream Racket*, using Chez Scheme's `twasm32` machine type by default, or
`tpb32l` with `--machine tpb32l`. A Racket
orchestrator under `build/` clones upstream into `.work/racket`, drives upstream's own
Emscripten build out-of-tree in `.work/build-<machine>`, and adds this repo's native deps
and glue through that build's hooks (`--enable-emforeign`, `EM_LDFLAGS`). Each app
gets a node or browser surface in its own `dist/`.

The substantive design documentation — architecture, build stages, dependency
recipes, known issues, and the rationale for every non-obvious decision — lives
in [`build-wasm.md`](build-wasm.md). Read it before doing anything in the build
area.

## Repo structure

- `build/` — the orchestrator (Racket). `main.rkt` is the CLI; `config.rkt`
  holds paths and defaults; `upstream.rkt` (`sync`, and which commit is used), `toolchain.rkt`
  (host Racket and Chez Scheme), `em-build.rkt` (deps, configure, and link),
  `stages.rkt`, `cache.rkt`, `consume.rkt`, `pack.rkt`, `util.rkt` implement the
  rest.
- `runtime-glue/` — `c/` has C glue, where `em-foreign.c` registers functions with
  Racket; `fonts/` is embedded for fontconfig; `node-load-share.js` is link JS for
  the node surface; `shell-worker.js` and `serve.rkt` are host-side. Everything
  that is linked is a **build-key input** (cache.rkt).
- `wasm-deps/` — native-dependency recipes (build-deps.sh + deps/*.sh), built in
  `.work/deps`. Also a **build-key input**.
- `package-patches/` — patches to catalog *packages* (draw-lib, gui-lib).
- `test/node/` — WASM test/bench scripts (run-tests.sh, perf-bench.rktl);
  they run `.work/runtime/racket.js` (`RACKET_WASM_JS` overrides).
- `upstream.local` (gitignored) or `RACKET_WASM_UPSTREAM` overrides where to fetch
  upstream from, such as a local checkout.
- `.work/` (gitignored) — the disposable clone + build artifacts.
- `<app>/dist/` (gitignored) — collected build outputs.

## Conventions

- **No patches to Racket or Chez Scheme.** If something needs a change there, it
  belongs upstream; `sync` after it lands.
- **The clone is disposable and stays clean.** Never commit into `.work/racket`;
  `sync` replaces its content.
- **Mind the call signatures.** WebAssembly traps on a call through a function
  pointer of the wrong type; see "Text / Pango" in `build-wasm.md`.
- **Don't run two builds at once.** They share `.work/deps` and
  `.work/runtime`, even for different machine types.

## Keep `build-wasm.md` current

Any non-trivial decision made in a session (a new dep recipe, a build-system
workaround, a known limitation future work must respect, a why-X-over-Y
rationale) belongs in `build-wasm.md` near the relevant section — it is the
project's durable memory.

## Prerequisites for a real build

- `emcc` and `emconfigure` in `PATH` (`source <emsdk>/emsdk_env.sh`), plus
  `meson`, `ninja`, `cmake`, and `pkg-config` for the `draw` deps.
- A host **Racket** with the same version as the clone (`--racket`). A matching host
  Chez Scheme (`--scheme`) is found or built automatically.

## Moving to a newer upstream

There is no pinned commit. A build uses the commit that the clone is at, and
`racket build/main.rkt sync` moves the clone to the latest one (or `sync <ref>` to
a specific one). After a sync, compare `em-link-flags` in the clone's
`racket/src/cs/c/build.zuo` with the lists in `build/em-build.rkt`, since our
settings replace upstream's. Then run `test/node/run-tests.sh`,
`test/node/run-draw-stack.sh`, and the `test/browser` suite.
