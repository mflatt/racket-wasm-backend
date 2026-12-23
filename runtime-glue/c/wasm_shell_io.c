/* wasm_shell_io.c
 *
 * Shared-memory console rings for the WASM browser shell.
 *
 * The browser build runs the runtime inside a dedicated Web Worker that
 * the page (ide.js) spawns explicitly -- shell-worker.js
 * `importScripts`'s racket-web.js, which runs Racket in a further
 * pthread worker. The page's main thread stays free to drive the UI.
 * The page and shell-worker.js exchange console bytes through these rings,
 * which live in the module's *shared* linear memory (the build uses
 * `-pthread`, which makes `WebAssembly.Memory({shared:true})` and
 * therefore `Module.HEAPU8.buffer` a SharedArrayBuffer), so a plain
 * `Int32Array` view over the heap on either thread sees the same bytes
 * and `Atomics` can coordinate them.
 *
 * Layout of each ring (one byte per int32 slot, which keeps the JS side
 * trivial: every cell is independently addressable with Atomics):
 *
 *     int[0] = head   (next index the consumer will read)
 *     int[1] = tail   (next index the producer will write)
 *     int[2 + (i % cap)] = byte i of the stream
 *
 * head/tail are free-running counters; the data index wraps with `% cap`.
 *
 * stdin  ring: producer = page (keystrokes), consumer = runtime worker.
 *              The producer bumps `tail` and `Atomics.notify`s it.
 * stdout ring: producer = runtime worker, consumer = page, which polls each
 *              animation frame (the page's main thread may not Atomics.wait).
 *
 * The C side never touches the contents; it only reserves the storage in
 * the data segment and hands its address to JS. The worker-side ends of the
 * rings are `Module.consoleRead` and `Module.consoleWrite` in
 * runtime-glue/shell-worker.js, which is the protocol that Racket uses for
 * file descriptors 0-2 (see racket/src/cs/c/em-console.c in the Racket
 * sources). Racket calls those functions in the runtime's main thread, i.e.
 * in shell-worker.js's own thread, while Racket itself runs in a pthread.
 */

#include <emscripten.h>
#include <emscripten/console.h>
#include <emscripten/wasmfs.h>
#include <sys/stat.h>

#define SHELL_IN_CAP   (1 << 16)  /* 64 KiB of pending input  */
#define SHELL_OUT_CAP  (1 << 18)  /* 256 KiB of pending output */

static volatile int shell_in_ring[2 + SHELL_IN_CAP];
static volatile int shell_out_ring[2 + SHELL_OUT_CAP];

/* A single int that shell-worker.js sets to 1 while Racket is waiting for
 * input that hasn't arrived -- i.e. while a program's `read-line` or the REPL
 * prompt wants the user to type a line (the two are indistinguishable here).
 * The page (ide.js) polls it each animation frame to show a "waiting for
 * input" affordance and focus the input box. */
static volatile int shell_io_state[1];

EMSCRIPTEN_KEEPALIVE int *shell_in_addr(void)     { return (int *)shell_in_ring; }
EMSCRIPTEN_KEEPALIVE int  shell_in_cap(void)      { return SHELL_IN_CAP; }
EMSCRIPTEN_KEEPALIVE int *shell_out_addr(void)    { return (int *)shell_out_ring; }
EMSCRIPTEN_KEEPALIVE int  shell_out_cap(void)     { return SHELL_OUT_CAP; }
EMSCRIPTEN_KEEPALIVE int *shell_io_state_addr(void) { return (int *)shell_io_state; }

/* Browser-surface filesystem setup, called once from `racket_em_init_foreign`
 * (em-foreign.c) before Racket starts. This file is linked only into the
 * browser surface (`racket-web.*`); the node surface uses the weak no-op in
 * em-foreign.c.
 *
 * The browser surface is linked with -sWASMFS, and this mounts an OPFS-backed
 * persistent home at /home/web_user. OPFS gives synchronous, durable-on-close
 * I/O. Fail-soft: if OPFS is unavailable or locked by another tab (the
 * FileSystemSyncAccessHandle single-tab limit, emscripten #24648), fall back to
 * an in-memory /home/web_user so the IDE still runs (without persistence) this
 * session.
 */
void racket_wasm_browser_fs_init(void) {
  mkdir("/home", 0777);
  backend_t opfs = wasmfs_create_opfs_backend();
  if (!opfs || wasmfs_create_directory("/home/web_user", 0777, opfs) != 0) {
    emscripten_err("racket-wasm: OPFS unavailable; /home/web_user is not persistent this session");
    mkdir("/home/web_user", 0777);
  }
}
