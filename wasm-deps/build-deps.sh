#!/usr/bin/env bash
#
# build-deps.sh -- build the recipe-driven WASM library dependencies
# (a user-selected set, possibly empty) and emit the
# artifacts the final emcc link consumes:
#
#   <out>/wasm_deps.inc            -- foreign-symbol registrations,
#                                     included by the C file supplied to
#                                     Racket's `--enable-emforeign`
#                                     (runtime-glue/c/em-foreign.c)
#   <out>/.wasm-deps-linkflags.txt -- the -L/-l flags, in final link
#                                     order, one per line
#
# Each dep flows through deps/<name>.sh -- see deps.sh. rktio is not a dep:
# it lives in the Racket tree and is built by Racket's own build.
#
# Driven by the orchestrator (build/em-build.rkt), before Racket is
# configured. Usage:
#
#   build-deps.sh --root <build-root> --out <artifact-dir> [--deps "<list>"]
#
# --deps is a space-separated list of recipe names, plus the group alias
# `draw` which expands to the full cairo/pango stack. An
# empty/absent --deps builds nothing and just writes empty artifacts. Racket
# itself needs libffi for the tpb32l machine type (build/em-build.rkt adds
# it) and nothing for twasm32, where libffi is only for glib.
#
# Recipes build into <root>/build-<name>-em/install. The root is outside the
# Racket clone, so the libraries survive a `sync` to a different commit.
#
# Must run with bash 3.2, which is what Mac OS provides.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---- args ----------------------------------------------------------
root=""
out=""
deps_arg=""
while [ $# -gt 0 ]; do
  case "$1" in
    --root) root="$2";  shift 2 ;;
    --out)  out="$2";  shift 2 ;;
    --deps) deps_arg="${2:-}"; shift 2 ;;
    *) echo "build-deps.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$root" ] || { echo "build-deps.sh: --root <build-root> is required" >&2; exit 2; }
[ -n "$out" ] || { echo "build-deps.sh: --out <artifact-dir> is required" >&2; exit 2; }
mkdir -p "$root" "$out"
root="$(cd "$root" && pwd)"
out="$(cd "$out" && pwd)"

# ---- emsdk on PATH -------------------------------------------------
if [ -z "${EMSDK:-}" ] && [ -f "$HOME/emsdk/emsdk_env.sh" ]; then
  # shellcheck disable=SC1091
  EMSDK_QUIET=1 source "$HOME/emsdk/emsdk_env.sh" >/dev/null 2>&1
fi
command -v emcc >/dev/null || { echo "emcc not on PATH; source emsdk_env.sh first" >&2; exit 1; }

# Recipes that scrape symbols (e.g. cairo.sh) want llvm-nm, which is not
# in PATH for either emsdk or a package-manager installation of Emscripten.
if ! command -v llvm-nm >/dev/null; then
  export PATH="$PATH:$(em-config LLVM_ROOT)"
fi

# ---- dep set resolution --------------------------------------------
#
# Canonical build order, build-leaf -> root: each dep can only reference
# earlier entries via pkg-config. fontconfig must precede cairo (cairo's
# meson links against fontconfig when present) and harfbuzz must precede
# pango. libffi is the leaf everything else can rely on.
ALL_DEPS=(libffi libpng pixman freetype pcre2 expat glib libjpeg-turbo fontconfig cairo harfbuzz pango)
# The `draw` group: everything racket/draw's Cairo/Pango FFI stack needs.
DRAW_GROUP=(libffi libpng pixman freetype pcre2 expat glib libjpeg-turbo fontconfig cairo harfbuzz pango)

# Expand group aliases and validate the requested recipe names. libffi is
# included whenever glib is, because gobject uses it.
want=" "
for tok in $deps_arg; do
  case "$tok" in
    draw) want="$want${DRAW_GROUP[*]} " ;;
    glib) want="${want}libffi glib " ;;
    *)
      case " ${ALL_DEPS[*]} " in
        *" $tok "*) want="$want$tok " ;;
        *) echo "build-deps.sh: unknown dep '$tok' (known: ${ALL_DEPS[*]}; group: draw)" >&2
           exit 2 ;;
      esac ;;
  esac
done

# Materialize the build list in canonical order.
DEPS=()
for d in "${ALL_DEPS[@]}"; do
  case "$want" in *" $d "*) DEPS+=("$d") ;; esac
done

echo "[deps] building: ${DEPS[*]:-(none)}"

# ---- build loop ----------------------------------------------------
# shellcheck disable=SC1091
source "$here/deps.sh"

export WASM_DEPS_ROOT="$root"
export WASM_RECIPE_DIR="$here"  # holds wasm-emscripten.cross (meson recipes)

# -L flags collected in any order (they apply globally); -l flags in
# reverse DEPS order: leaves of the dep tree (libffi, libpng, ...) are
# built first but must appear LAST on the wasm-ld line so more-rooted
# libs (cairo) can pull in their referents.
DEPS_LIBDIRS=()
DEPS_LIBS=()
symbols_manifest="$out/.wasm-deps-symbols.txt"
: > "$symbols_manifest"

for dep_file in "${DEPS[@]+"${DEPS[@]}"}"; do
  wasm_dep_reset
  # shellcheck disable=SC1090
  source "$here/deps/$dep_file.sh"
  wasm_dep_paths
  wasm_dep_fetch
  wasm_dep_build
  wasm_dep_symbols >> "$symbols_manifest"
  [ -d "$DEP_PREFIX/lib" ] && DEPS_LIBDIRS+=(-L "$DEP_PREFIX/lib")
  # Prepend so the iteration order produces the right link order.
  DEPS_LIBS=("${DEP_LINK_FLAGS[@]+"${DEP_LINK_FLAGS[@]}"}"
             "${DEPS_LIBS[@]+"${DEPS_LIBS[@]}"}")
done

echo "[gen] wasm_deps.inc"
"$here/symgen.sh" "$symbols_manifest" "$out"

# Persist the link flags for the link step, in final link order (all -L
# dirs first, then the -l flags reverse-ordered above), one per line.
linkflags_file="$out/.wasm-deps-linkflags.txt"
{
  if [ "${#DEPS_LIBDIRS[@]}" -gt 0 ]; then printf '%s\n' "${DEPS_LIBDIRS[@]}"; fi
  if [ "${#DEPS_LIBS[@]}" -gt 0 ]; then printf '%s\n' "${DEPS_LIBS[@]}"; fi
} > "$linkflags_file"

echo "[ok]  deps built -> $linkflags_file"
