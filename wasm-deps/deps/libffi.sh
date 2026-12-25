# libffi recipe.
#
# GLib uses libffi: gobject's generic closure marshaling calls it. Racket
# uses it only for the tpb32l machine type, because foreign calls and
# callbacks for twasm32 are compiled directly to WebAssembly. No symbols are
# registered by name; the users reference the entry points that they need.
#
# 3.4.x and earlier do not work with recent Emscripten.

DEP_NAME=libffi
DEP_VERSION=3.8.3
DEP_SOURCE_URL=https://github.com/libffi/libffi/releases/download/v3.8.3/libffi-3.8.3.tar.gz
DEP_SOURCE_SHA256=ec4eced49619165c5a18a66b00a0a501250e74eb1b0e7b6547c8beabf95a98e2
DEP_BUILD_ARGS=(
  --enable-static
  --disable-shared
  --disable-docs
  --disable-multi-os-directory
)
# libffi is compiled with -fexceptions, which conflicts with the default
# flag, and it does not use setjmp.
DEP_LONGJMP_FLAG=
DEP_INSTALL_LIB=libffi.a
DEP_LINK_FLAGS=(-lffi)
DEP_SYMBOLS_MODE=none
