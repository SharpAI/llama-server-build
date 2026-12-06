#!/bin/bash
# build.sh — Build llama-server from source (Linux & macOS)
#
# Usage:
#   ./scripts/build.sh <version> <acceleration> [cuda_architectures]
#
# Examples:
#   ./scripts/build.sh b8416 cpu
#   ./scripts/build.sh b8416 cuda "75;80;86;89;90;100;120"
#   ./scripts/build.sh b8416 vulkan
#   ./scripts/build.sh b8416 metal
#
# Environment:
#   CUDA_HOME — path to CUDA toolkit (auto-detected if not set)
#   BUILD_DIR — cmake build directory (default: /tmp/llama-build, as a physical path)
#   OUTPUT_DIR — where to place the final tarball (default: ./dist)
#   SSL_VARIANT — "default" (unset: whatever cmake finds, historical behaviour),
#                 "noopenssl" (LLAMA_OPENSSL=OFF, no HTTPS in llama-server),
#                 "staticssl" (OpenSSL linked statically from OPENSSL_ROOT_DIR,
#                 which must hold lib/libssl.a + lib/libcrypto.a; build it with
#                 scripts/build-static-openssl.sh). Non-default variants add
#                 "-<variant>" to the tarball file name only; the directory
#                 layout inside the archive is unchanged.

set -euo pipefail

VERSION="${1:?Usage: build.sh <version> <acceleration> [cuda_architectures]}"
ACCELERATION="${2:?Usage: build.sh <version> <acceleration> [cuda_architectures]}"
CUDA_ARCHS="${3:-}"

SSL_VARIANT="${SSL_VARIANT:-default}"
case "$SSL_VARIANT" in
    default|noopenssl|staticssl) ;;
    *) echo "❌ Unknown SSL_VARIANT: $SSL_VARIANT"; exit 1 ;;
esac

# Physical /tmp: on macOS /tmp is a symlink to /private/tmp. llama.cpp's
# scripts/ui-assets.cmake (v0.4.1+) gzips the UI assets by their REALPATH,
# and file(ARCHIVE_CREATE) then stores a path relative to the logical
# /tmp/llama-build/... build dir, which does not resolve from the physical
# working directory ("Can't lstat ../../../../private/tmp/...").
TMP_ROOT="$(cd /tmp && pwd -P)"
BUILD_DIR="${BUILD_DIR:-${TMP_ROOT}/llama-build}"
OUTPUT_DIR="${OUTPUT_DIR:-./dist}"
SOURCE_DIR="${TMP_ROOT}/llama-source"

# ── Derived values ────────────────────────────────────────────────────────────

ARCH="$(uname -m)"
OS="$(uname -s)"

case "$ARCH" in
    x86_64)  PLATFORM_ARCH="x64" ;;
    aarch64) PLATFORM_ARCH="arm64" ;;
    arm64)   PLATFORM_ARCH="arm64" ;;
    *)       echo "❌ Unsupported architecture: $ARCH"; exit 1 ;;
esac

case "$OS" in
    Linux)  PLATFORM_OS="linux" ;;
    Darwin) PLATFORM_OS="macos" ;;
    *)      echo "❌ Unsupported OS: $OS"; exit 1 ;;
esac

# macOS minimum version. GitHub retired the macos-14 runners, and a build on a
# newer runner otherwise defaults its minimum to the runner's own macOS, so the
# binaries would refuse to start on older Macs. Pin it (clang and cmake both read
# MACOSX_DEPLOYMENT_TARGET); check-macos-linkage.sh fails any file above it.
if [ "$PLATFORM_OS" = "macos" ]; then
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
    echo "🍎 macOS deployment target: ${MACOSX_DEPLOYMENT_TARGET}"
fi

# Cross-compilation support (e.g. CROSS_ARCH=x86_64 on arm64 macOS)
CROSS_COMPILE_ARGS=()
if [ -n "${CROSS_ARCH:-}" ]; then
    case "$CROSS_ARCH" in
        x86_64) PLATFORM_ARCH="x64" ;;
        arm64)  PLATFORM_ARCH="arm64" ;;
        *)      PLATFORM_ARCH="$CROSS_ARCH" ;;
    esac
    CROSS_COMPILE_ARGS+=( -DGGML_NATIVE=OFF )
    CROSS_COMPILE_ARGS+=( -DLLAMA_BUILD_BORINGSSL=OFF )
    if [ "$SSL_VARIANT" != "staticssl" ]; then
        # Host (arm64) OpenSSL cannot be linked into an x86_64 binary.
        CROSS_COMPILE_ARGS+=( -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON )
    fi
    if [ "$PLATFORM_OS" = "macos" ]; then
        CROSS_COMPILE_ARGS+=( -DCMAKE_OSX_ARCHITECTURES="$CROSS_ARCH" )
    fi
    echo "🔄 Cross-compiling for $CROSS_ARCH (artifact arch: $PLATFORM_ARCH)"
fi

if [ "$ACCELERATION" = "cuda" ]; then
    # Determine CUDA label from CUDA_HOME path
    CUDA_LABEL="cuda-12"
    if [ -n "${CUDA_HOME:-}" ]; then
        case "$CUDA_HOME" in
            *13*) CUDA_LABEL="cuda-13" ;;
            *12*) CUDA_LABEL="cuda-12" ;;
        esac
    fi
    ARTIFACT_NAME="llama-server-${VERSION}-${PLATFORM_OS}-${PLATFORM_ARCH}-${CUDA_LABEL}"
else
    ARTIFACT_NAME="llama-server-${VERSION}-${PLATFORM_OS}-${PLATFORM_ARCH}-${ACCELERATION}"
fi
# Archive file name only; the top-level directory inside stays ARTIFACT_NAME.
ARCHIVE_NAME="$ARTIFACT_NAME"
if [ "$SSL_VARIANT" != "default" ]; then
    ARCHIVE_NAME="${ARTIFACT_NAME}-${SSL_VARIANT}"
fi

echo "╔══════════════════════════════════════════════════════════════╗"
echo "║  llama-server builder                                       ║"
echo "╠══════════════════════════════════════════════════════════════╣"
echo "║  Version:       ${VERSION}"
echo "║  OS:            ${PLATFORM_OS}"
echo "║  Acceleration:  ${ACCELERATION}"
echo "║  Architecture:  ${ARCH} (${PLATFORM_ARCH})"
echo "║  CUDA archs:    ${CUDA_ARCHS:-n/a}"
echo "║  SSL variant:   ${SSL_VARIANT}"
echo "║  Artifact:      ${ARCHIVE_NAME}.tar.gz"
echo "╚══════════════════════════════════════════════════════════════╝"

# ── Clone source ──────────────────────────────────────────────────────────────

echo "📦 Cloning llama.cpp @ ${VERSION}..."
rm -rf "$SOURCE_DIR"
git clone --depth 1 --branch "${VERSION}" \
    https://github.com/ggml-org/llama.cpp.git "$SOURCE_DIR"

# ── Configure ─────────────────────────────────────────────────────────────────

CMAKE_ARGS=(
    -B "$BUILD_DIR"
    -S "$SOURCE_DIR"
    -DCMAKE_BUILD_TYPE=Release
    -DLLAMA_BUILD_TESTS=OFF
    -DLLAMA_BUILD_EXAMPLES=OFF
    -DLLAMA_BUILD_SERVER=ON
)

# EMBED_UI=0 builds the server without its embedded web page. Newer llama.cpp
# (v0.x) fetches prebuilt UI assets from a Hugging Face bucket at build time;
# rebuilding an older tag later can fail when the bucket no longer serves the
# matching assets (v0.7.0 on 2026-12-06: b1 gone, "latest" fails the asset
# check). The HTTP API (/health, /completion, /v1/*) is unaffected; only the
# browser page at / is absent. Older tags ignore these unknown options.
if [ "${EMBED_UI:-1}" = "0" ]; then
    CMAKE_ARGS+=( -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_BUILD_UI=OFF )
    echo "🧩 Embedded web UI: off (EMBED_UI=0)"
fi

if [ "$PLATFORM_OS" = "macos" ]; then
    CMAKE_ARGS+=(
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON
        -DCMAKE_INSTALL_RPATH="@loader_path"
        -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET}"
    )
elif [ "$PLATFORM_OS" = "linux" ]; then
    CMAKE_ARGS+=(
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON
        -DCMAKE_INSTALL_RPATH="\$ORIGIN"
    )
fi

# Generic ARM64 portability: when GGML_NATIVE=OFF, disable host-native CPU
# detection and force a conservative baseline so the binary runs on
# Jetson Orin (A78AE), Raspberry Pi 4 (A72), Pi 5 (A76), etc.
# Without this, builds on Graviton runners bake in SVE/i8mm/bf16 instructions
# that SIGILL on those targets.
if [ "${GGML_NATIVE:-ON}" = "OFF" ]; then
    CMAKE_ARGS+=( -DGGML_NATIVE=OFF )
    if [ "$PLATFORM_ARCH" = "arm64" ] && [ -z "${CROSS_ARCH:-}" ]; then
        # armv8-a = ARMv8.0 baseline: mandatory NEON, no dotprod/i8mm/SVE/BF16.
        # Runs on every 64-bit ARM board from Pi 4 onward.
        CMAKE_ARGS+=(
            -DCMAKE_C_FLAGS="-march=armv8-a"
            -DCMAKE_CXX_FLAGS="-march=armv8-a"
        )
    fi
fi

# OpenSSL handling (llama.cpp b8672: option LLAMA_OPENSSL in the top-level
# CMakeLists.txt, consumed by vendor/cpp-httplib/CMakeLists.txt).
case "$SSL_VARIANT" in
    noopenssl)
        CMAKE_ARGS+=(
            -DLLAMA_OPENSSL=OFF
            -DLLAMA_BUILD_BORINGSSL=OFF
            -DLLAMA_BUILD_LIBRESSL=OFF
            -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON
        )
        ;;
    staticssl)
        : "${OPENSSL_ROOT_DIR:?SSL_VARIANT=staticssl needs OPENSSL_ROOT_DIR (lib/libssl.a, lib/libcrypto.a)}"
        for f in "$OPENSSL_ROOT_DIR/lib/libssl.a" "$OPENSSL_ROOT_DIR/lib/libcrypto.a"; do
            [ -f "$f" ] || { echo "❌ missing $f"; exit 1; }
        done
        CMAKE_ARGS+=(
            -DLLAMA_OPENSSL=ON
            -DOPENSSL_USE_STATIC_LIBS=ON
            -DOPENSSL_ROOT_DIR="$OPENSSL_ROOT_DIR"
        )
        ;;
esac

case "$ACCELERATION" in
    cuda)
        if [ -z "$CUDA_ARCHS" ]; then
            echo "❌ CUDA build requires cuda_architectures argument"
            exit 1
        fi

        # Auto-detect CUDA_HOME if not set
        if [ -z "${CUDA_HOME:-}" ]; then
            for candidate in /usr/local/cuda /usr/local/cuda-13 /usr/local/cuda-13.1 /usr/local/cuda-12 /usr/local/cuda-12.8; do
                if [ -d "$candidate" ]; then
                    export CUDA_HOME="$candidate"
                    break
                fi
            done
        fi

        if [ -z "${CUDA_HOME:-}" ]; then
            echo "❌ CUDA_HOME not set and no CUDA toolkit found"
            exit 1
        fi

        echo "🔧 Using CUDA toolkit: $CUDA_HOME"
        export PATH="${CUDA_HOME}/bin:${PATH}"

        CMAKE_ARGS+=(
            -DGGML_CUDA=ON
            -DCMAKE_CUDA_ARCHITECTURES="${CUDA_ARCHS}"
        )
        ;;
    vulkan)
        CMAKE_ARGS+=( -DGGML_VULKAN=ON )
        ;;
    metal)
        CMAKE_ARGS+=( -DGGML_METAL=ON )
        ;;
    cpu)
        CMAKE_ARGS+=( -DGGML_CUDA=OFF )
        ;;
    *)
        echo "❌ Unknown acceleration: $ACCELERATION"
        exit 1
        ;;
esac

echo "🔧 Configuring cmake..."
cmake "${CMAKE_ARGS[@]}" ${CROSS_COMPILE_ARGS[@]+"${CROSS_COMPILE_ARGS[@]}"}

# ── Build ─────────────────────────────────────────────────────────────────────

NPROC="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
echo "🔨 Building with ${NPROC} jobs..."
cmake --build "$BUILD_DIR" --config Release -j"${NPROC}" --target llama-server

# ── Package ───────────────────────────────────────────────────────────────────

echo "📦 Packaging..."
STAGING_DIR="/tmp/llama-staging/${ARTIFACT_NAME}"
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR"

# Copy the binary
if [ -f "${BUILD_DIR}/bin/llama-server" ]; then
    cp "${BUILD_DIR}/bin/llama-server" "$STAGING_DIR/"
elif [ -f "${BUILD_DIR}/bin/Release/llama-server" ]; then
    cp "${BUILD_DIR}/bin/Release/llama-server" "$STAGING_DIR/"
else
    echo "❌ Cannot find llama-server binary in build output"
    find "${BUILD_DIR}/bin" -type f 2>/dev/null || true
    exit 1
fi
chmod +x "$STAGING_DIR/llama-server"

# Copy shared libraries if present
find "${BUILD_DIR}" \( -name '*.so' -o -name '*.so.*' -o -name '*.dylib' -o -name '*.metal' \) | while read -r lib; do
    cp "$lib" "$STAGING_DIR/" 2>/dev/null || true
done

# Create tarball
mkdir -p "$OUTPUT_DIR"
TARBALL="${OUTPUT_DIR}/${ARCHIVE_NAME}.tar.gz"
tar -czf "$TARBALL" -C "/tmp/llama-staging" "${ARTIFACT_NAME}"

SIZE_MB=$(du -m "$TARBALL" | cut -f1)
echo ""
echo "✅ Built: ${TARBALL} (${SIZE_MB} MB)"

# Print binary info
echo ""
echo "📋 Binary info:"
"${STAGING_DIR}/llama-server" --version 2>&1 || true

# Clean up source and build dirs (keep staging for CI upload)
rm -rf "$SOURCE_DIR" "$BUILD_DIR"
