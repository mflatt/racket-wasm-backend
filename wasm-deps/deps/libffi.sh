# libffi recipe.
#
# Chez's --enable-libffi build links against libffi for the pb foreign
# call path. We don't register any symbols by name: Chez itself
# references the libffi entry points it needs, so wasm-ld keeps them.
# This recipe is the proof case for the deps/ pattern.
#
# Racket's Emscripten support ("racket/src/README.txt") recommends 3.8.3;
# its "em-table.js" replaces functions that libffi's JavaScript code uses.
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
