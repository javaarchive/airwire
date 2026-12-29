#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_ROOT="${TMPDIR:-/tmp}/airwire-libopus-build"
OPUS_VERSION="1.5.2"
OPUS_TARBALL="opus-${OPUS_VERSION}.tar.gz"
OPUS_URL="https://downloads.xiph.org/releases/opus/${OPUS_TARBALL}"
OUT_XCFRAMEWORK="$IOS_DIR/Frameworks/libopus.xcframework"

mkdir -p "$BUILD_ROOT"
cd "$BUILD_ROOT"

if [ ! -f "$OPUS_TARBALL" ]; then
    echo "Downloading libopus ${OPUS_VERSION}..."
    curl -fsSL "$OPUS_URL" -o "$OPUS_TARBALL"
fi

rm -rf "opus-${OPUS_VERSION}" build-ios build-sim headers-stage "$OUT_XCFRAMEWORK"
tar -xzf "$OPUS_TARBALL"

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
CC="$(xcrun --sdk iphoneos --find clang)"

build_slice() {
    local NAME="$1"
    local SDK="$2"
    local MIN_FLAG="$3"
    local SYS_NAME="iOS"

    cmake -S "opus-${OPUS_VERSION}" -B "build-${NAME}" \
        -DCMAKE_SYSTEM_NAME="${SYS_NAME}" \
        -DCMAKE_OSX_SYSROOT="${SDK}" \
        -DCMAKE_OSX_ARCHITECTURES="arm64" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="15.0" \
        -DCMAKE_C_COMPILER="${CC}" \
        -DCMAKE_C_FLAGS="${MIN_FLAG} -O3 -fembed-bitcode=off" \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=OFF \
        -DOPUS_BUILD_PROGRAMS=OFF \
        -DOPUS_BUILD_TESTING=OFF \
        -DOPUS_BUILD_SHARED_LIBRARY=OFF \
        -DOPUS_INSTALL_PKG_CONFIG_MODULE=OFF \
        -DOPUS_INSTALL_CMAKE_CONFIG_MODULE=OFF \
        -DOPUS_FORTIFY_SOURCE=OFF

    cmake --build "build-${NAME}" --config Release -j"$(sysctl -n hw.ncpu)"
}

build_slice "ios" "$IOS_SDK" "-miphoneos-version-min=15.0"
build_slice "sim" "$SIM_SDK" "-mios-simulator-version-min=15.0"

mkdir -p headers-stage/opus
cp "opus-${OPUS_VERSION}/include/"*.h headers-stage/opus/

cat > headers-stage/module.modulemap <<'EOF'
module COpus {
    header "opus/opus.h"
    header "opus/opus_defines.h"
    header "opus/opus_types.h"
    export *
}
EOF

xcodebuild -create-xcframework \
    -library "build-ios/libopus.a" -headers headers-stage \
    -library "build-sim/libopus.a" -headers headers-stage \
    -output "$OUT_XCFRAMEWORK"

echo "Built $OUT_XCFRAMEWORK successfully."
