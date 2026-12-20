#!/bin/bash
#
# Builds the three codec libraries dz links, as universal binaries.
#
# This script installs nothing. It needs cmake, ninja, meson, nasm, curl, tar
# and patch on PATH and says so plainly when one is missing, because which
# package manager provides it is a property of the machine, not of this repository.
#
# SVT-AV1 is built with dz's tracked patch in scripts/patches. The patch makes
# an on-demand keyframe take the scheduled intra's rate-control branch instead
# of being coded at the coarsest QP. Applying it is part of the build, not a
# manual step: a source tree that lacks the patch is patched and rebuilt.
#
#   ./scripts/build-codecs.sh            # universal (arm64 + x86_64)
#   ./scripts/build-codecs.sh --native   # just this machine, much faster
#   ./scripts/build-codecs.sh --force    # rebuild everything
#
# Sources are fetched into .agents/tools, which is ignored by git. If fetching
# from GitHub directly does not work, point DZ_MIRROR at a prefix:
#   DZ_MIRROR=https://gh-proxy.com/ ./scripts/build-codecs.sh

set -eo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$ROOT/.agents/tools"
MIRROR="$DZ_MIRROR"

DAV1D_VER="1.5.1"
SVT_VER="3.1.2"
SVT_PATCH="$ROOT/scripts/patches/svt-av1-$SVT_VER-on-demand-keyframe-quality.patch"
# Written only after a complete build succeeds. The source being patched is
# not proof that the cached dylib was built from it: an interrupted rebuild
# leaves patched source next to the previous binary.
SVT_STAMP="$T/svt-av1-$SVT_VER-keyframe-quality.stamp"
OPUS_VER="1.5.2"

FORCE=0
UNIVERSAL=1
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --native) UNIVERSAL=0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

note() { echo "  $*"; }

missing=""
for tool in cmake ninja meson curl tar patch; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if [ "$UNIVERSAL" = 1 ] && ! command -v nasm >/dev/null 2>&1; then
  missing="$missing nasm"
fi
if [ -n "$missing" ]; then
  echo "error: missing build tools:$missing" >&2
  echo >&2
  echo "Install them however this machine does that. On macOS with Homebrew:" >&2
  echo "  brew install cmake ninja meson nasm" >&2
  exit 1
fi

mkdir -p "$T"
cd "$T"

build_dav1d_slice() {
  arch="$1"
  ( cd "dav1d-$DAV1D_VER"
    rm -rf "build-$arch"
    if [ "$arch" = "x86_64" ]; then
      # meson cannot take two -arch flags in one invocation, so the second
      # slice is described by a cross file instead.
      cat > cross-x86_64.txt <<'CROSS'
[binaries]
c = ['clang', '-arch', 'x86_64']
cpp = ['clang++', '-arch', 'x86_64']
ar = 'ar'
strip = 'strip'

[host_machine]
system = 'darwin'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
CROSS
      CC=clang meson setup "build-$arch" --buildtype=release \
        --cross-file cross-x86_64.txt \
        -Denable_tests=false -Denable_tools=false -Dbitdepths=8 >/dev/null
    else
      CC=clang meson setup "build-$arch" --buildtype=release \
        -Denable_tests=false -Denable_tools=false -Dbitdepths=8 >/dev/null
    fi
    ninja -C "build-$arch" >/dev/null )
}

if [ "$FORCE" = 1 ] || [ ! -f "dav1d-$DAV1D_VER/build/src/libdav1d.dylib" ]; then
  note "building dav1d $DAV1D_VER"
  if [ ! -d "dav1d-$DAV1D_VER" ]; then
    curl -sSL -o dav1d.tar.gz "$MIRROR""https://github.com/videolan/dav1d/archive/refs/tags/$DAV1D_VER.tar.gz"
    tar xzf dav1d.tar.gz && rm dav1d.tar.gz
  fi
  # Slices are built before the installed library is replaced, so a failed
  # slice cannot take a working one with it.
  rm -rf "dav1d-$DAV1D_VER/build-arm64" "dav1d-$DAV1D_VER/build-x86_64"
  if [ "$UNIVERSAL" = 1 ]; then
    note "  arm64"
    build_dav1d_slice arm64
    note "  x86_64"
    build_dav1d_slice x86_64
    mkdir -p "dav1d-$DAV1D_VER/build/src"
    lipo -create "dav1d-$DAV1D_VER/build-arm64/src/libdav1d.7.dylib" \
                 "dav1d-$DAV1D_VER/build-x86_64/src/libdav1d.7.dylib" \
                 -output "dav1d-$DAV1D_VER/build/src/libdav1d.7.dylib.new"
  else
    build_dav1d_slice arm64
    mkdir -p "dav1d-$DAV1D_VER/build/src"
    cp "dav1d-$DAV1D_VER/build-arm64/src/libdav1d.7.dylib" \
       "dav1d-$DAV1D_VER/build/src/libdav1d.7.dylib.new"
  fi
  mv -f "dav1d-$DAV1D_VER/build/src/libdav1d.7.dylib.new" \
        "dav1d-$DAV1D_VER/build/src/libdav1d.7.dylib"
  ln -sf libdav1d.7.dylib "dav1d-$DAV1D_VER/build/src/libdav1d.dylib"
  rm -rf "dav1d-$DAV1D_VER/build-arm64" "dav1d-$DAV1D_VER/build-x86_64"
fi

# One cached dependency is not enough to know it is the binary this tree
# intends to run. Fetch first, then prove the pinned source is patched, and
# rebuild whenever this run had to apply the patch.
need_svt=0
expected_svt_patch=$(shasum -a 256 "$SVT_PATCH" 2>/dev/null | awk '{print $1}')
if [ "$FORCE" = 1 ] || [ ! -f "SVT-AV1-$SVT_VER/Bin/Release/libSvtAv1Enc.3.dylib" ] \
   || [ ! -f "$SVT_STAMP" ] || [ "$(cat "$SVT_STAMP" 2>/dev/null)" != "$expected_svt_patch" ]; then
  need_svt=1
fi
if [ ! -d "SVT-AV1-$SVT_VER" ]; then
  curl -sSL -o svt.tar.gz "$MIRROR""https://github.com/AOMediaCodec/SVT-AV1/archive/refs/tags/v$SVT_VER.tar.gz"
  tar xzf svt.tar.gz && rm svt.tar.gz
  need_svt=1
fi
if [ ! -f "$SVT_PATCH" ]; then
  echo "error: missing SVT-AV1 patch: $SVT_PATCH" >&2
  exit 1
fi
# -f is required: without it Apple's patch treats "previously applied" as a
# prompt and exits 0, so an unpatched tree would look patched.
if ( cd "SVT-AV1-$SVT_VER" && patch -p1 -f -R --dry-run -s < "$SVT_PATCH" >/dev/null 2>&1 ); then
  : # already patched
elif ( cd "SVT-AV1-$SVT_VER" && patch -p1 -f --dry-run -s < "$SVT_PATCH" >/dev/null 2>&1 ); then
  note "applying the on-demand keyframe quality patch to SVT-AV1 $SVT_VER"
  ( cd "SVT-AV1-$SVT_VER" && patch -p1 -f -s < "$SVT_PATCH" )
  need_svt=1
else
  echo "error: $SVT_PATCH neither applies cleanly nor is already applied to SVT-AV1-$SVT_VER" >&2
  echo "       the cached source is modified; rebuild it with --force or point a clean checkout at the build" >&2
  exit 1
fi

if [ "$need_svt" = 1 ]; then
  # Remove any old success marker before touching the build, so failure or an
  # interrupt can never leave it paired with a stale library.
  rm -f "$SVT_STAMP"
  note "building SVT-AV1 $SVT_VER"
  # One architecture at a time, then lipo.
  #
  # SVT decides which hand-written assembly to compile by test-compiling a
  # snippet guarded on __aarch64__ or __x86_64__. A universal build defines
  # both per slice, every probe fails, and the library ends up with no assembly
  # at all: it still works, prints "asm level: up to c" and runs about four
  # times slower, and nothing warns. Building each slice natively keeps the
  # probes honest. The build writes its output to Bin/Release regardless of the
  # build directory, so each slice is copied aside before the next one starts.
  svt_build_slice() {
    local arch="$1"
    local stash="$2"
    rm -rf "build-$arch"
    cmake -S . -B "build-$arch" -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DBUILD_SHARED_LIBS=ON -DBUILD_APPS=OFF -DENABLE_AVX512=OFF \
      -DCMAKE_OSX_ARCHITECTURES="$arch" >/dev/null
    if ! ninja -C "build-$arch" >"build-$arch.log" 2>&1; then
      echo "SVT-AV1: build failed for $arch (see $PWD/build-$arch.log)" >&2
      tail -20 "build-$arch.log" >&2
      exit 1
    fi
    local built="Bin/Release/libSvtAv1Enc.3.1.2.dylib"
    [ -f "$built" ] || built="$(find Bin/Release -name 'libSvtAv1Enc.*.dylib' ! -name '*.3.dylib' | head -1)"
    if [ ! -f "$built" ]; then
      echo "SVT-AV1: no library produced for $arch" >&2
      exit 1
    fi
    cp "$built" "$stash"
  }
  ( cd "SVT-AV1-$SVT_VER"
    rm -rf build
    svt_build_slice arm64 "$T/svt-arm64.dylib"
    if [ "$UNIVERSAL" = 1 ]; then
      svt_build_slice x86_64 "$T/svt-x86_64.dylib"
      lipo -create "$T/svt-arm64.dylib" "$T/svt-x86_64.dylib" \
           -output "Bin/Release/libSvtAv1Enc.3.dylib.new"
    else
      cp "$T/svt-arm64.dylib" "Bin/Release/libSvtAv1Enc.3.dylib.new"
    fi
    mv -f "Bin/Release/libSvtAv1Enc.3.dylib.new" "Bin/Release/libSvtAv1Enc.3.dylib"
    ln -sf libSvtAv1Enc.3.dylib "Bin/Release/libSvtAv1Enc.dylib"
    rm -rf build-arm64 build-x86_64 build-arm64.log build-x86_64.log )

    # A C-only library is exactly the failure this exists to catch, so it is
    # refused rather than installed.
    svt_lib="SVT-AV1-$SVT_VER/Bin/Release/libSvtAv1Enc.3.dylib"
    if lipo -archs "$svt_lib" | grep -q arm64; then
      count=$(nm -arch arm64 "$svt_lib" 2>/dev/null | grep -ci neon || true)
      if [ "$count" -eq 0 ]; then
        echo "SVT-AV1 was built without arm64 assembly, which is about four times slower. Refusing it." >&2
        exit 1
      fi
      note "SVT-AV1 arm64 assembly: $count neon symbols"
    fi
  printf '%s\n' "$expected_svt_patch" > "$SVT_STAMP"
fi

if [ "$FORCE" = 1 ] || [ ! -f "opus-$OPUS_VER/build/libopus.dylib" ]; then
  note "building opus $OPUS_VER"
  if [ ! -d "opus-$OPUS_VER" ]; then
    curl -sSL -o opus.tar.gz "$MIRROR""https://github.com/xiph/opus/releases/download/v$OPUS_VER/opus-$OPUS_VER.tar.gz"
    tar xzf opus.tar.gz && rm opus.tar.gz
  fi
  archs="arm64"
  [ "$UNIVERSAL" = 1 ] && archs="arm64;x86_64"
  ( cd "opus-$OPUS_VER"
    rm -rf build
    cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_OSX_ARCHITECTURES="$archs" -DBUILD_SHARED_LIBS=ON \
      -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF >/dev/null
    ninja -C build >/dev/null )
fi

echo
echo "codecs ready in $T"
note "dav1d:   $(lipo -archs "dav1d-$DAV1D_VER/build/src/libdav1d.7.dylib")"
note "SVT-AV1: $(lipo -archs "SVT-AV1-$SVT_VER/Bin/Release/libSvtAv1Enc.3.dylib")"
note "opus:    $(lipo -archs "opus-$OPUS_VER/build/libopus.dylib")"
