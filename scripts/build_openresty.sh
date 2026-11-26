#!/usr/bin/env bash
# Build OpenResty from source into .run/openresty.
# Used when Homebrew is unavailable or blocked; the resulting binary is
# picked up automatically by scripts/dev_up.sh.
#
#   ./scripts/build_openresty.sh
#
# Needs: curl, make, cc, perl and PCRE2 + OpenSSL headers
#   macOS: brew install pcre2 openssl@3
#   Debian: apt install libpcre2-dev libssl-dev
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_DIR="${WR_RUN_DIR:-$PROJECT_DIR/.run}"
SRC="$RUN_DIR/src"
PREFIX="$RUN_DIR/openresty"
VERSION="${OPENRESTY_VERSION:-1.31.9.1}"
PCRE_PREFIX="${PCRE_PREFIX:-/opt/homebrew/opt/pcre2}"
OPENSSL_PREFIX="${OPENSSL_PREFIX:-/opt/homebrew/opt/openssl@3}"

export TMPDIR="$RUN_DIR/tmp"
mkdir -p "$SRC" "$TMPDIR"

# LuaJIT and nginx both refuse to build on macOS without a deployment target
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-11.0}"

if [ ! -x "$PREFIX/nginx/sbin/nginx" ]; then
  cd "$SRC"
  if [ ! -s "openresty-$VERSION.tar.gz" ]; then
    echo "[build] downloading openresty $VERSION"
    curl -fsSL --retry 3 --max-time 600 -o "openresty-$VERSION.tar.gz" \
      "https://openresty.org/download/openresty-$VERSION.tar.gz"
  fi
  if [ ! -d "openresty-$VERSION" ]; then
    echo "[build] extracting"
    tar xzf "openresty-$VERSION.tar.gz"
  fi
  cd "openresty-$VERSION"

  LUAJIT_SRC="$(echo "$PWD"/bundle/LuaJIT-*)"
  if [ ! -d "$LUAJIT_SRC" ]; then
    echo "[build] bundled LuaJIT source not found" >&2
    exit 1
  fi
  LUAJIT_PREFIX="$RUN_DIR/luajit"

  # a POSIX-ish shell for the build recipes (see _shell_compat.py)
  WRAPPER="$RUN_DIR/bin/posix-sh"
  if command -v zsh >/dev/null 2>&1; then
    python3 "$PROJECT_DIR/scripts/_shell_compat.py" "$WRAPPER" "$PWD" "$PWD/bundle/nginx-1.31.9"
    SHELL_ARG="$WRAPPER"
  else
    echo "[build] zsh not found, building with /bin/sh" >&2
    SHELL_ARG=""
  fi

  # nginx aborts at startup when a BSD sysctl cannot be read (sandboxed env)
  python3 "$PROJECT_DIR/scripts/_nginx_patches.py" "$PWD/bundle/nginx-1.31.9"

  JOBS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"

  # ---- LuaJIT ------------------------------------------------------------
  if [ ! -x "$LUAJIT_PREFIX/bin/luajit" ]; then
    echo "[build] building LuaJIT into $LUAJIT_PREFIX"
    cd "$LUAJIT_SRC"
    if [ -n "$SHELL_ARG" ]; then
      make -j"$JOBS" PREFIX="$LUAJIT_PREFIX" SHELL="$SHELL_ARG"
      make install PREFIX="$LUAJIT_PREFIX" SHELL="$SHELL_ARG"
    else
      make -j"$JOBS" PREFIX="$LUAJIT_PREFIX"
      make install PREFIX="$LUAJIT_PREFIX"
    fi
    cd "$PWD/../.."
  fi

  CC_OPT="-I$PCRE_PREFIX/include -I$OPENSSL_PREFIX/include"
  LD_OPT="-L$PCRE_PREFIX/lib -L$OPENSSL_PREFIX/lib -Wl,-rpath,$PCRE_PREFIX/lib -Wl,-rpath,$OPENSSL_PREFIX/lib"

  echo "[build] configuring (luajit: $LUAJIT_PREFIX)"
  if [ -d build ]; then
    find build -mindepth 1 -delete 2>/dev/null || true
  fi
  ./configure --prefix="$PREFIX" \
    --with-luajit="$LUAJIT_PREFIX" \
    --with-cc-opt="$CC_OPT" \
    --with-ld-opt="$LD_OPT"

  BUILD_DIR="$(find "$PWD/build" -maxdepth 1 -type d -name 'nginx-*' | head -1)"
  if [ -z "$BUILD_DIR" ] || [ ! -d "$BUILD_DIR" ]; then
    echo "[build] configure did not produce a build/nginx-* directory" >&2
    exit 1
  fi

  echo "[build] compiling with $JOBS jobs in $BUILD_DIR"
  cd "$BUILD_DIR"
  if [ -n "$SHELL_ARG" ]; then
    make -j"$JOBS" SHELL="$SHELL_ARG"
    make install SHELL="$SHELL_ARG"
  else
    make -j"$JOBS"
    make install
  fi

  # the Lua libraries (resty.core, resty.redis, cjson, ...) are installed by
  # the Makefile in the OpenResty root, not by the nginx build directory
  cd "$SRC/openresty-$VERSION"
  if [ -n "$SHELL_ARG" ]; then
    make install SHELL="$SHELL_ARG"
  else
    make install
  fi
  echo "[build] installed to $PREFIX"
else
  echo "[build] already installed: $PREFIX/nginx/sbin/nginx"
fi

"$PREFIX/nginx/sbin/nginx" -V 2>&1 | head -3
