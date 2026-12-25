# racket-wasm

A nearly-complete **Racket CS** — the compiler *and* the runtime — running
entirely **inside a web browser**. Racket is compiled to
[WebAssembly](https://webassembly.org/) (a portable binary format browsers run
at near-native speed) via [Emscripten](https://emscripten.org/), so everything
executes client-side: there is no server-side Racket, no remote evaluation, just
Racket itself running on the page.

**▶ Try the live playground/REPL: <https://racket-wasm.netlify.app/>**

This project builds *unmodified* upstream Racket, which supports Emscripten
directly. It adds the parts that make a complete
application: native libraries for drawing, a browser console and GUI, packages,
and a way to bundle everything.

## What's in this repo

- **A Racket orchestrator** (`build/`) that checks out upstream, drives its Emscripten build, and packages the result into a
  static bundle that runs in a browser (or under node).
- **Runtime glue** (`runtime-glue/`): C and JavaScript that connect Racket to a
  page, linked in through hooks that upstream's build provides.
- **Native library recipes** (`wasm-deps/`) for the Cairo/Pango stack that
  `racket/draw` needs.
- **Sample applications** (`apps/`) — including a browser playground/REPL
  (`apps/ide`, the live demo above) and a node REPL (`apps/node-repl`).

## How it runs (the short version)

A few of the less-obvious runtime decisions, for orientation:

- Racket runs in **Web Workers** so that it doesn't freeze the page. The page and
  a worker exchange console bytes through `SharedArrayBuffer` ring buffers.
- Racket is linked with **`-sPROXY_TO_PTHREAD`**, running it off the worker's own
  main thread so Emscripten's main-thread-proxied calls can complete (this is
  what fixed a GLib/font deadlock).
- By default, Racket code is compiled to WebAssembly, both ahead of time and for code that is
  compiled at run time (such as at the REPL), through Chez Scheme's **twasm32**
  machine type. That needs a browser or Node version whose WebAssembly engine
  supports tail calls. Building with `--machine tpb32l` runs Racket code in a
  bytecode interpreter, instead, which is slower but makes smaller files.

These and the rest of the design history are written up in
[`build-wasm.md`](build-wasm.md) — see the note on it below.

## Hosting a generated bundle

The output is just static files (`racket-web.{js,wasm}`, `share.data{,.js}`,
`index.html`, and the worker glue), but the page **must be served cross-origin isolated**. The
host has to send:

```
Cross-Origin-Opener-Policy: same-origin
Cross-Origin-Embedder-Policy: require-corp
```

Browsers gate `SharedArrayBuffer` (used for the stdin/stdout ring buffers
between the page and the runtime worker) behind cross-origin isolation, so a
plain static server will not start the runtime. The repo sets these two ways:
the dev server `runtime-glue/serve.rkt` sends them on every response, and the
Netlify deploy ships a `netlify.toml`/`_headers` with them.

**Size caveat.** The runtime payload is large: `racket-web.wasm` is roughly
**170 MB** with the drawing libraries (about 56 MB with gzip), including the boot files and main collections, and packages are extra.
That's fine for demos, playgrounds, and teaching, but likely impractical for a
production web app where download size matters.

## Layout

- `build/` — the Racket orchestrator (`racket build/main.rkt <subcommand>`).
- `runtime-glue/` — C glue (`c/`), a font and its configuration (`fonts/`), link
  JS, the browser worker bootstrap, and the dev server.
- `wasm-deps/` — native-dependency build recipes.
- `packages/` — repo-side Racket packages bundled into the build, e.g.
  `web-repl` (the DOM/canvas/REPL collection the browser IDE is built on).
- `package-patches/` — patches applied to upstream Racket *packages* (as opposed
  to the core tree), e.g. a cairo font-options fix for `draw-lib`.
- `apps/` — sample applications (`ide`, `node-repl`); each builds into its own
  `<app>/dist/` (gitignored) — e.g. `apps/ide/dist/`.
- `examples/` — minimal standalone example app (`hello`).
- `test/node/` — WASM test/bench scripts, run against the built runtime.
- `.work/` — the cloned tree + build artifacts (gitignored, disposable).

## Prerequisites

- **Emscripten**: `emcc` and `emconfigure` in `PATH`, such as from an active emsdk
  (`source <emsdk>/emsdk_env.sh`). Version 7.0.5 is known to work.
- A host **Racket** of the same version as the upstream clone (`--racket`).
- `meson`, `ninja`, `cmake`, and `pkg-config`, for the drawing libraries.
- A matching host **Chez Scheme** is found in the host Racket's build tree, or
  given with `--scheme`, or else built automatically.

## Usage

```sh
racket build/main.rkt app apps/ide --racket <host-racket>
racket build/main.rkt serve apps/ide/dist 8123   # COOP/COEP server -> http://127.0.0.1:8123/
```

The first build checks out the latest upstream commit automatically, and later
builds keep using that commit until you run `racket build/main.rkt sync`. Use
`sync <ref>` for a specific branch, tag, or full commit SHA. To fetch from a different repository, such as
a local checkout, put its path or URL in `upstream.local`, or set
`RACKET_WASM_UPSTREAM`.

## About `build-wasm.md`

[`build-wasm.md`](build-wasm.md) is an **AI-generated** running log of this
port: design decisions, build instructions, dependency recipes, and known
issues. It's the record of what actually got Racket building and running on
WASM, and it's genuinely useful — but take it **with a grain of salt**,
especially anywhere it claims an approach is *necessary*. In many cases that's
just the path that happened to work, not the only one.
