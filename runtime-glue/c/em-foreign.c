/* em-foreign.c
 *
 * Supplied to Racket's `configure` as `--enable-emforeign=<file>` (via a
 * small generated wrapper; see build/em-build.rkt). Racket calls
 * `racket_em_init_foreign` once during startup, on the thread that runs
 * Racket and before any Racket code runs, so that's where to
 *
 *  - register C functions that are linked into the executable, so that they
 *    are reachable via `ffi-lib` + `get-ffi-obj` or `foreign-procedure`; and
 *
 *  - set up the environment that the linked C libraries need.
 *
 * See "em-foreign.h" and "racket/src/README.txt" in the Racket sources. Add
 * new wasm-specific primitives here, declaring each with its real prototype
 * so the C type is correct.
 *
 * The generated file that is named by WASM_DEPS_INC has registrations for
 * the native-library deps. It is created by wasm-deps/symgen.sh, which draws
 * on the symbol manifests of the recipes in wasm-deps/deps/. It declares
 * functions without prototypes, so don't include a header here for any
 * library that has a recipe.
 */

#include "em-foreign.h"

#include <math.h>
#include <stdlib.h>
#include <sys/stat.h>

/* Primitives that are implemented in this directory: */
extern int wasm_http_get(const char *, void *, int);
extern int wasm_canvas_blit(int, int, int, const void *);
extern int wasm_canvas_blit_bgra(int, int, int, const void *);
extern int wasm_canvas_blit_argb(int, int, int, const void *);
extern int wasm_canvas_alloc_id(void);
extern int wasm_canvas_destroy(int);
extern int wasm_dom_eval(const char *, int, char *, int);
extern int wasm_gui_events_poll(int *, int);

/* Browser-surface filesystem setup: mounts the OPFS-backed persistent home.
   The strong definition is in wasm_shell_io.c, which is linked only into the
   browser surface, so the Node surface gets this no-op. */
__attribute__((weak)) void racket_wasm_browser_fs_init(void) { }

#define REGISTER(name) Sforeign_symbol(#name, (void *)name)

static void register_deps(void) {
#include WASM_DEPS_INC
}

/* libm / libc functions that racket/draw (and friends) reach via
   `(ffi-lib #f)`. Only registered functions are accessible that way. */
static void register_libc(void) {
  extern int abs(int);
  REGISTER(abs);
  Sforeign_symbol("fmod", (void *)(double (*)(double, double))fmod);
  Sforeign_symbol("pow", (void *)(double (*)(double, double))pow);
  Sforeign_symbol("atan2", (void *)(double (*)(double, double))atan2);
#define REGISTER_D(name) Sforeign_symbol(#name, (void *)(double (*)(double))name)
  REGISTER_D(sqrt);
  REGISTER_D(sin);
  REGISTER_D(cos);
  REGISTER_D(tan);
  REGISTER_D(asin);
  REGISTER_D(acos);
  REGISTER_D(atan);
  REGISTER_D(exp);
  REGISTER_D(log);
  REGISTER_D(log2);
  REGISTER_D(log10);
  REGISTER_D(floor);
  REGISTER_D(ceil);
  REGISTER_D(round);
  REGISTER_D(trunc);
  REGISTER_D(fabs);
}

static void register_primitives(void) {
  REGISTER(wasm_http_get);
  REGISTER(wasm_canvas_blit);
  REGISTER(wasm_canvas_blit_bgra);
  REGISTER(wasm_canvas_blit_argb);
  REGISTER(wasm_canvas_alloc_id);
  REGISTER(wasm_canvas_destroy);
  REGISTER(wasm_dom_eval);
  REGISTER(wasm_gui_events_poll);
}

/* Fontconfig (racket/draw -> Pango) environment. The image embeds a single
   font under /share/fonts and a config at /etc/fonts/fonts.conf (see
   build/em-build.rkt and runtime-glue/fonts/). Point fontconfig at the config
   explicitly -- the library's compiled-in default sysconfdir is not /etc here
   -- and give it a writable HOME/cache dir so its cache build doesn't fail
   (or, in the browser worker, hang) trying to create ~/.cache. Without any of
   this, FcInitLoadConfigAndFonts returns a NULL config; see build-wasm.md
   "Text / Pango". */
static void init_environment(void) {
  setenv("FONTCONFIG_FILE", "/etc/fonts/fonts.conf", 1);
  setenv("FONTCONFIG_PATH", "/etc/fonts", 1);
  setenv("HOME", "/tmp", 1);
  setenv("XDG_CACHE_HOME", "/tmp/.cache", 1);
  mkdir("/tmp", 0777);
  mkdir("/tmp/fontconfig", 0777);
  mkdir("/tmp/.cache", 0777);
}

void racket_em_init_foreign(void) {
  register_deps();
  register_libc();
  register_primitives();
  init_environment();
  racket_wasm_browser_fs_init();
}
