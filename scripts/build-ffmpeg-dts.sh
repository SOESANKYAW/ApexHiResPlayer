#!/bin/bash
# Builds Vendor/FFmpegDTS/FFmpegDTS.xcframework: a minimal LGPL FFmpeg (DTS/DCA parser + decoder + avutil only)
# plus the small C shim in Vendor/FFmpegDTS/shim, linked into one dynamic framework per platform:
#   ios-arm64, ios-arm64-simulator, ios-arm64_x86_64-maccatalyst
#
# No --enable-gpl / --enable-nonfree: the result is LGPL-2.1-or-later (see Vendor/FFmpegDTS/NOTICE.md).
# Needs only Xcode command line tools (plus curl, and gpg if you want the signature checked).
# Usage: scripts/build-ffmpeg-dts.sh            (output replaces Vendor/FFmpegDTS/FFmpegDTS.xcframework)
set -euo pipefail
# Apple's toolchain only (a conda/Homebrew ar or ranlib on PATH would otherwise be picked up by configure).
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

FFMPEG_VERSION="9.1"
FFMPEG_SHA256="1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433"
IOS_MIN="18.0"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/.build-ffmpeg"
SRC="$WORK/ffmpeg-$FFMPEG_VERSION"
SHIM="$ROOT/Vendor/FFmpegDTS/shim"
OUT="$ROOT/Vendor/FFmpegDTS/FFmpegDTS.xcframework"
JOBS="$(sysctl -n hw.ncpu)"

mkdir -p "$WORK"
cd "$WORK"
TARBALL="ffmpeg-$FFMPEG_VERSION.tar.xz"
if [ ! -f "$TARBALL" ]; then
    curl -fsSLO "https://ffmpeg.org/releases/$TARBALL"
    curl -fsSLO "https://ffmpeg.org/releases/$TARBALL.asc" || true
fi
echo "$FFMPEG_SHA256  $TARBALL" | shasum -a 256 -c -
if command -v gpg >/dev/null && [ -f "$TARBALL.asc" ]; then
    export GNUPGHOME="$WORK/gnupg"; mkdir -p -m 700 "$GNUPGHOME"
    [ -f ffmpeg-devel.asc ] || curl -fsSL https://ffmpeg.org/ffmpeg-devel.asc -o ffmpeg-devel.asc
    gpg --quiet --import ffmpeg-devel.asc 2>/dev/null || true
    gpg --verify "$TARBALL.asc" "$TARBALL" 2>&1 | grep -q "Good signature" || { echo "FFmpeg signature check failed" >&2; exit 1; }
fi
rm -rf "$SRC" && tar xf "$TARBALL"

# build_slice <name> <sdk> <arch> <clang target triple>
build_slice() {
    local name="$1" sdk="$2" arch="$3" triple="$4"
    local sysroot; sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
    local cc="xcrun -sdk $sdk clang -target $triple"
    local build="$WORK/build-$name" prefix="$WORK/install-$name"
    local asm=()
    [ "$arch" = "x86_64" ] && asm=(--disable-x86asm)
    rm -rf "$build" "$prefix"; mkdir -p "$build"
    (cd "$build" && "$SRC/configure" \
        --prefix="$prefix" \
        --enable-cross-compile --target-os=darwin --arch="$arch" \
        --cc="$cc" --sysroot="$sysroot" \
        --extra-cflags="-fvisibility=hidden" \
        --disable-everything --disable-programs --disable-doc --disable-debug \
        --disable-avdevice --disable-avformat --disable-avfilter --disable-swscale --disable-swresample \
        --disable-network --disable-autodetect \
        --enable-static --disable-shared --enable-pic --enable-small \
        --enable-decoder=dca --enable-parser=dca \
        ${asm[@]+"${asm[@]}"} >/dev/null)
    make -C "$build" -j"$JOBS" >/dev/null
    make -C "$build" install >/dev/null
    # Shim + static libs -> one dylib that exports only hr_dts_*.
    $cc -isysroot "$sysroot" -O2 -fPIC -I"$prefix/include" -c "$SHIM/hr_dts.c" -o "$build/hr_dts.o"
    printf '_hr_dts_*\n' > "$build/exports.txt"
}

# make_framework <dir> <dylib> <versioned:0|1> <platform>
make_framework() {
    local fw="$1/FFmpegDTS.framework" dylib="$2" versioned="$3" platform="$4"
    rm -rf "$fw"
    local base="$fw"
    if [ "$versioned" = 1 ]; then base="$fw/Versions/A"; fi
    mkdir -p "$base/Headers" "$base/Modules"
    cp "$dylib" "$base/FFmpegDTS"
    cp "$SHIM/hr_dts.h" "$SHIM/FFmpegDTS.h" "$base/Headers/"
    cp "$SHIM/module.modulemap" "$base/Modules/"
    local plist="$base/Info.plist"
    if [ "$versioned" = 1 ]; then mkdir -p "$base/Resources"; plist="$base/Resources/Info.plist"; fi
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>FFmpegDTS</string>
  <key>CFBundleIdentifier</key><string>com.soesan.FFmpegDTS</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>FFmpegDTS</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$FFMPEG_VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$platform</string></array>
  <key>MinimumOSVersion</key><string>$IOS_MIN</string>
</dict></plist>
PLIST
    if [ "$versioned" = 1 ]; then
        ln -s A "$fw/Versions/Current"
        for f in FFmpegDTS Headers Modules Resources; do ln -s "Versions/Current/$f" "$fw/$f"; done
    fi
}

# link_dylib <build dir> <sdk> <triple> <install name> <out>
link_dylib() {
    local name="$1" sdk="$2" triple="$3" iname="$4" out="$5"
    local build="$WORK/build-$name" prefix="$WORK/install-$name"
    xcrun -sdk "$sdk" clang -target "$triple" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -dynamiclib "$build/hr_dts.o" "$prefix/lib/libavcodec.a" "$prefix/lib/libavutil.a" \
        -install_name "$iname" -compatibility_version 1 -current_version 1 \
        -Wl,-exported_symbols_list,"$build/exports.txt" -Wl,-dead_strip -o "$out"
    xcrun strip -x "$out"
}

FLAT="@rpath/FFmpegDTS.framework/FFmpegDTS"
VERS="@rpath/FFmpegDTS.framework/Versions/A/FFmpegDTS"

B_IOS="$WORK/build-ios"; B_SIM="$WORK/build-sim"; B_MA="$WORK/build-cat-arm64"; B_MX="$WORK/build-cat-x86_64"
build_slice ios iphoneos aarch64 "arm64-apple-ios$IOS_MIN"
link_dylib ios iphoneos "arm64-apple-ios$IOS_MIN" "$FLAT" "$B_IOS/FFmpegDTS"
build_slice sim iphonesimulator aarch64 "arm64-apple-ios$IOS_MIN-simulator"
link_dylib sim iphonesimulator "arm64-apple-ios$IOS_MIN-simulator" "$FLAT" "$B_SIM/FFmpegDTS"
build_slice cat-arm64 macosx aarch64 "arm64-apple-ios$IOS_MIN-macabi"
link_dylib cat-arm64 macosx "arm64-apple-ios$IOS_MIN-macabi" "$VERS" "$B_MA/FFmpegDTS"
build_slice cat-x86_64 macosx x86_64 "x86_64-apple-ios$IOS_MIN-macabi"
link_dylib cat-x86_64 macosx "x86_64-apple-ios$IOS_MIN-macabi" "$VERS" "$B_MX/FFmpegDTS"
mkdir -p "$WORK/cat"
lipo -create "$B_MA/FFmpegDTS" "$B_MX/FFmpegDTS" -output "$WORK/cat/FFmpegDTS"

make_framework "$WORK/fw-ios" "$B_IOS/FFmpegDTS" 0 iPhoneOS
make_framework "$WORK/fw-sim" "$B_SIM/FFmpegDTS" 0 iPhoneSimulator
make_framework "$WORK/fw-cat" "$WORK/cat/FFmpegDTS" 1 MacOSX

rm -rf "$OUT"
xcodebuild -create-xcframework \
    -framework "$WORK/fw-ios/FFmpegDTS.framework" \
    -framework "$WORK/fw-sim/FFmpegDTS.framework" \
    -framework "$WORK/fw-cat/FFmpegDTS.framework" \
    -output "$OUT" >/dev/null
echo "Built $OUT (FFmpeg $FFMPEG_VERSION)"
du -sh "$OUT"
