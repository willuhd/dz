#!/bin/bash
#
# Builds the three codec libraries dz links, as universal binaries.
#
# This script installs nothing. It needs cmake, ninja, meson, nasm, curl, tar,
# patch and shasum on PATH and says so plainly when one is missing, because which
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
MIRROR="${DZ_MIRROR:-}"
if [ -n "$MIRROR" ]; then
  MIRROR="$(printf '%s' "$MIRROR" | sed 's:/*$::')/"
fi

NATIVE_ARCH="$(uname -m)"
case "$NATIVE_ARCH" in
  arm64|x86_64) ;;
  *) echo "error: unsupported architecture: $NATIVE_ARCH" >&2; exit 1 ;;
esac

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

if [ "$UNIVERSAL" = 1 ]; then
  REQUIRED_ARCHS="arm64 x86_64"
else
  REQUIRED_ARCHS="$NATIVE_ARCH"
fi

missing=""
for tool in cmake ninja meson curl tar patch shasum; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if { [ "$UNIVERSAL" = 1 ] || [ "$NATIVE_ARCH" = "x86_64" ]; } && ! command -v nasm >/dev/null 2>&1; then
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

lib_has_archs() {
  local lib="$1"; shift
  [ -n "$lib" ] && [ -f "$lib" ] || return 1
  local archs
  archs="$(lipo -archs "$lib" 2>/dev/null)" || return 1
  for want in "$@"; do
    case " $archs " in
      *" $want "*) ;;
      *) return 1 ;;
    esac
  done
  return 0
}

dav1d_lib() {
  local expected="dav1d-$DAV1D_VER/build/src/libdav1d.7.dylib"
  if [ -f "$expected" ]; then printf '%s\n' "$expected"; return 0; fi
  find "dav1d-$DAV1D_VER/build/src" -maxdepth 1 -type f -name 'libdav1d.*.dylib' 2>/dev/null | sort | head -1 || true
}

dav1d_slice_lib() {
  local arch="$1"
  local expected="dav1d-$DAV1D_VER/build-$arch/src/libdav1d.7.dylib"
  if [ -f "$expected" ]; then printf '%s\n' "$expected"; return 0; fi
  find "dav1d-$DAV1D_VER/build-$arch/src" -maxdepth 1 -type f -name 'libdav1d.*.dylib' 2>/dev/null | sort | head -1 || true
}

svt_lib() {
  local expected="SVT-AV1-$SVT_VER/Bin/Release/libSvtAv1Enc.3.dylib"
  if [ -f "$expected" ]; then printf '%s\n' "$expected"; return 0; fi
  local best="" f base
  for f in "SVT-AV1-$SVT_VER/Bin/Release"/libSvtAv1Enc.*.dylib; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    if [ -z "$best" ] || [ "${#base}" -lt "${#best}" ]; then best="$base"; fi
  done
  [ -n "$best" ] && printf 'SVT-AV1-%s/Bin/Release/%s\n' "$SVT_VER" "$best"
  return 0
}

svt_soname_from() {
  local base="$1"
  local rest="${base#libSvtAv1Enc.}"
  local major="${rest%%.*}"
  if [ "$major" != "$rest" ] && [ -n "$major" ]; then
    printf 'libSvtAv1Enc.%s.dylib\n' "$major"
  else
    printf '%s\n' "$base"
  fi
}

opus_lib() {
  local expected="opus-$OPUS_VER/build/libopus.dylib"
  if [ -f "$expected" ]; then printf '%s\n' "$expected"; return 0; fi
  find "opus-$OPUS_VER/build" -maxdepth 1 -name 'libopus*.dylib' 2>/dev/null | sort | head -1 || true
}

build_dav1d_slice() {
  arch="$1"
  ( cd "dav1d-$DAV1D_VER"
    rm -rf "build-$arch"
    if [ "$arch" != "$NATIVE_ARCH" ]; then
      # meson cannot take two -arch flags in one invocation, so a slice for
      # the other architecture is described by a cross file instead.
      cat > "cross-$arch.txt" <<CROSS
[binaries]
c = ['clang', '-arch', '$arch']
cpp = ['clang++', '-arch', '$arch']
ar = 'ar'
strip = 'strip'

[host_machine]
system = 'darwin'
cpu_family = '$arch'
cpu = '$arch'
endian = 'little'
CROSS
      CC=clang meson setup "build-$arch" --buildtype=release \
        --cross-file "cross-$arch.txt" \
        -Denable_tests=false -Denable_tools=false -Dbitdepths=8 >/dev/null
    else
      CC=clang meson setup "build-$arch" --buildtype=release \
        -Denable_tests=false -Denable_tools=false -Dbitdepths=8 >/dev/null
    fi
    ninja -C "build-$arch" >/dev/null )
}

if [ "$FORCE" = 1 ] || ! lib_has_archs "$(dav1d_lib)" $REQUIRED_ARCHS; then
  note "building dav1d $DAV1D_VER"
  if [ ! -d "dav1d-$DAV1D_VER" ]; then
    curl -fsSL -o dav1d.tar.gz "$MIRROR""https://github.com/videolan/dav1d/archive/refs/tags/$DAV1D_VER.tar.gz"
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
    arm_lib="$(dav1d_slice_lib arm64)"
    x86_lib="$(dav1d_slice_lib x86_64)"
    soname="$(basename "$arm_lib")"
    mkdir -p "dav1d-$DAV1D_VER/build/src"
    lipo -create "$arm_lib" "$x86_lib" \
         -output "dav1d-$DAV1D_VER/build/src/$soname.new"
  else
    note "  $NATIVE_ARCH"
    build_dav1d_slice "$NATIVE_ARCH"
    native_lib="$(dav1d_slice_lib "$NATIVE_ARCH")"
    soname="$(basename "$native_lib")"
    mkdir -p "dav1d-$DAV1D_VER/build/src"
    cp "$native_lib" "dav1d-$DAV1D_VER/build/src/$soname.new"
  fi
  mv -f "dav1d-$DAV1D_VER/build/src/$soname.new" \
        "dav1d-$DAV1D_VER/build/src/$soname"
  ln -sf "$soname" "dav1d-$DAV1D_VER/build/src/libdav1d.dylib"
  rm -rf "dav1d-$DAV1D_VER/build-arm64" "dav1d-$DAV1D_VER/build-x86_64"
fi

# One cached dependency is not enough to know it is the binary this tree
# intends to run. Fetch first, then prove the pinned source is patched, and
# rebuild whenever this run had to apply the patch.
if [ ! -f "$SVT_PATCH" ]; then
  echo "error: missing SVT-AV1 patch: $SVT_PATCH" >&2
  exit 1
fi
expected_svt_patch=$(shasum -a 256 "$SVT_PATCH" 2>/dev/null | awk '{print $1}' || true)
if [ -z "$expected_svt_patch" ]; then
  echo "error: could not hash SVT-AV1 patch: $SVT_PATCH" >&2
  exit 1
fi
need_svt=0
svt_cached="$(svt_lib)"
svt_stamp="$(cat "$SVT_STAMP" 2>/dev/null || true)"
if [ "$FORCE" = 1 ] || ! lib_has_archs "$svt_cached" $REQUIRED_ARCHS \
   || [ -z "$svt_stamp" ] || [ "$svt_stamp" != "$expected_svt_patch" ]; then
  need_svt=1
fi
if [ ! -d "SVT-AV1-$SVT_VER" ]; then
  curl -fsSL -o svt.tar.gz "$MIRROR""https://github.com/AOMediaCodec/SVT-AV1/archive/refs/tags/v$SVT_VER.tar.gz"
  tar xzf svt.tar.gz && rm svt.tar.gz
  need_svt=1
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
    if [ ! -f "$built" ]; then
      built="$(find Bin/Release -maxdepth 1 -name 'libSvtAv1Enc.*.dylib' ! -name 'libSvtAv1Enc.dylib' 2>/dev/null | sort | head -1 || true)"
    fi
    if [ ! -f "$built" ]; then
      echo "SVT-AV1: no library produced for $arch" >&2
      exit 1
    fi
    cp "$built" "$stash"
  }
  ( cd "SVT-AV1-$SVT_VER"
    rm -rf build
    if [ "$UNIVERSAL" = 1 ]; then
      svt_build_slice arm64 "$T/svt-arm64.dylib"
      first_built="$(find Bin/Release -maxdepth 1 -name 'libSvtAv1Enc.*.dylib' ! -name 'libSvtAv1Enc.dylib' 2>/dev/null | sort | head -1 || true)"
      svt_soname="$(svt_soname_from "$(basename "$first_built")")"
      svt_build_slice x86_64 "$T/svt-x86_64.dylib"
      lipo -create "$T/svt-arm64.dylib" "$T/svt-x86_64.dylib" \
           -output "Bin/Release/$svt_soname.new"
    else
      svt_build_slice "$NATIVE_ARCH" "$T/svt-$NATIVE_ARCH.dylib"
      first_built="$(find Bin/Release -maxdepth 1 -name 'libSvtAv1Enc.*.dylib' ! -name 'libSvtAv1Enc.dylib' 2>/dev/null | sort | head -1 || true)"
      svt_soname="$(svt_soname_from "$(basename "$first_built")")"
      cp "$T/svt-$NATIVE_ARCH.dylib" "Bin/Release/$svt_soname.new"
    fi
    if [ -z "$svt_soname" ]; then
      echo "SVT-AV1: could not determine the built library name" >&2
      exit 1
    fi
    mv -f "Bin/Release/$svt_soname.new" "Bin/Release/$svt_soname"
    ln -sf "$svt_soname" "Bin/Release/libSvtAv1Enc.dylib"
    rm -rf build-arm64 build-x86_64 build-arm64.log build-x86_64.log )

    # A C-only library is exactly the failure this exists to catch, so it is
    # refused rather than installed.
    svt_lib_path="$(svt_lib)"
    if lipo -archs "$svt_lib_path" | grep -q arm64; then
      count=$(nm -arch arm64 "$svt_lib_path" 2>/dev/null | grep -ci neon || true)
      if [ "$count" -eq 0 ]; then
        echo "SVT-AV1 was built without arm64 assembly, which is about four times slower. Refusing it." >&2
        exit 1
      fi
      note "SVT-AV1 arm64 assembly: $count neon symbols"
    fi
  printf '%s\n' "$expected_svt_patch" > "$SVT_STAMP"
fi

if [ "$FORCE" = 1 ] || ! lib_has_archs "$(opus_lib)" $REQUIRED_ARCHS; then
  note "building opus $OPUS_VER"
  if [ ! -d "opus-$OPUS_VER" ]; then
    curl -fsSL -o opus.tar.gz "$MIRROR""https://github.com/xiph/opus/releases/download/v$OPUS_VER/opus-$OPUS_VER.tar.gz"
    tar xzf opus.tar.gz && rm opus.tar.gz
  fi
  if [ "$UNIVERSAL" = 1 ]; then archs="arm64;x86_64"; else archs="$NATIVE_ARCH"; fi
  ( cd "opus-$OPUS_VER"
    rm -rf build
    cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_OSX_ARCHITECTURES="$archs" -DBUILD_SHARED_LIBS=ON \
      -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF >/dev/null
    ninja -C build >/dev/null )
fi

echo
echo "codecs ready in $T"
note "dav1d:   $(lipo -archs "$(dav1d_lib)")"
note "SVT-AV1: $(lipo -archs "$(svt_lib)")"
note "opus:    $(lipo -archs "$(opus_lib)")"
