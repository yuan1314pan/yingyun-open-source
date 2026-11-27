#!/bin/bash
# 离线重建 Libavcodec（含异步 VideoToolbox 补丁）。
# 用法：./构建Libavcodec.sh
# 可选环境变量：FFMPEG_TARBALL、FFMPEG_PATCH、DEPS、WORK、JOBS
set -euo pipefail

PROJECT="$(cd "$(dirname "$0")/../.." && pwd)"
TARBALL="${FFMPEG_TARBALL:-$PROJECT/内核/Upstream/ffmpeg-8.1.3.tar.xz}"
PATCH="${FFMPEG_PATCH:-$PROJECT/内核/Upstream/异步VideoToolbox解码-ffmpeg8.1.3.diff}"
DEPS="${DEPS:-$PROJECT/Packages/MPVKit/Dependencies}"
WORK="${WORK:-/tmp/yy-libavcodec-build}"
JOBS="${JOBS:-8}"
EXPECTED_SHA="7138d28c96d9d3e3af4ee3d8cad72741f8ffb40da90c1112235dea3ecd3178a3"

[ -f "$TARBALL" ] || { echo "缺少 FFmpeg 源码归档：$TARBALL"; exit 1; }
[ -f "$PATCH" ]   || { echo "缺少异步补丁：$PATCH"; exit 1; }
[ "$(shasum -a 256 "$TARBALL" | awk '{print $1}')" = "$EXPECTED_SHA" ] || {
  echo "FFmpeg 归档校验失败"; exit 1; }

mkdir -p "$WORK/src" "$WORK/deps"
tar -xf "$TARBALL" -C "$WORK/src"
SRC="$WORK/src/ffmpeg-8.1.3"
( cd "$SRC" && patch -p1 < "$PATCH" ) || { echo "补丁应用失败"; exit 1; }
grep -q "ff_yy_nonref_skipped" "$SRC/libavcodec/hevc/hevcdec.c" || {
  echo "补丁未生效"; exit 1; }

for L in Libssl Libcrypto Libdav1d; do
  mkdir -p "$WORK/deps/$L"
  cp -R "$DEPS/$L/$L.xcframework" "$WORK/deps/$L/"
done

build_one() {
  local SDKNAME=$1 TARGET=$2 SLICE=$3 OUT=$4
  local SDK CLANG CLANGXX AR RANLIB STRIP NM
  SDK=$(xcrun --sdk "$SDKNAME" --show-sdk-path)
  CLANG=$(xcrun --sdk "$SDKNAME" --find clang)
  CLANGXX=$(xcrun --sdk "$SDKNAME" --find clang++)
  AR=$(xcrun --sdk "$SDKNAME" --find ar)
  RANLIB=$(xcrun --sdk "$SDKNAME" --find ranlib)
  STRIP=$(xcrun --sdk "$SDKNAME" --find strip)
  NM=$(xcrun --sdk "$SDKNAME" --find nm)
  local SSL="$WORK/deps/Libssl/Libssl.xcframework/$SLICE/Libssl.framework"
  local CRYPTO="$WORK/deps/Libcrypto/Libcrypto.xcframework/$SLICE/Libcrypto.framework"
  local DAV1D="$WORK/deps/Libdav1d/Libdav1d.xcframework/$SLICE"
  local PC="$WORK/$OUT/pkgconfig"
  mkdir -p "$PC" "$WORK/$OUT/build"

  cat > "$PC/openssl.pc" <<EOF
Name: openssl
Description: openssl
Version: 3.3.5
Cflags: -I$SSL/Headers -I$CRYPTO/Headers
Libs: $SSL/Libssl $CRYPTO/Libcrypto
EOF
  cp "$PC/openssl.pc" "$PC/libssl.pc"; cp "$PC/openssl.pc" "$PC/libcrypto.pc"
  cat > "$PC/dav1d.pc" <<EOF
Name: dav1d
Description: dav1d
Version: 1.5.0
Cflags: -I$DAV1D/Headers
Libs: $DAV1D/libdav1d.a
EOF

  cd "$WORK/$OUT/build"
  export PKG_CONFIG_LIBDIR="$PC" PKG_CONFIG_PATH="$PC"
  "$SRC/configure" --target-os=darwin --arch=arm64 --enable-cross-compile \
    --cc="$CLANG" --cxx="$CLANGXX" --ar="$AR" --ranlib="$RANLIB" --strip="$STRIP" --nm="$NM" \
    --sysroot="$SDK" \
    --enable-pic --disable-shared --enable-static --disable-programs --disable-doc --disable-debug \
    --disable-autodetect --enable-videotoolbox --enable-audiotoolbox \
    --enable-openssl --enable-libdav1d --enable-zlib \
    --disable-gnutls --disable-libuavs3d --disable-libplacebo --disable-libshaderc \
    --disable-libass --disable-libbluray --disable-libxml2 \
    --extra-cflags="-target $TARGET -isysroot $SDK -O3 -fPIC -I$SSL/Headers -I$DAV1D/Headers" \
    --extra-ldflags="-target $TARGET -isysroot $SDK" > "$WORK/$OUT/configure.log" 2>&1 || {
      tail -25 "$WORK/$OUT/configure.log"; exit 1; }
  make -j"$JOBS" > "$WORK/$OUT/make.log" 2>&1 || {
      grep -E "error:" "$WORK/$OUT/make.log" | head -20; tail -20 "$WORK/$OUT/make.log"; exit 1; }
  echo "built $OUT"
}

build_one iphoneos arm64-apple-ios17.0 ios-arm64_arm64e ios
build_one iphonesimulator arm64-apple-ios17.0-simulator ios-arm64_x86_64-simulator sim


for component in avcodec avdevice avfilter avformat avutil swresample swscale; do
  framework=$(printf '%s' "$component" | sed 's/^/Lib/')
  HDR="$WORK/headers/$component"
  mkdir -p "$HDR/lib$component"
  cp "$SRC/lib$component/"*.h "$HDR/lib$component/"
  xcodebuild -create-xcframework \
    -library "$WORK/ios/build/lib$component/lib$component.a" -headers "$HDR" \
    -library "$WORK/sim/build/lib$component/lib$component.a" -headers "$HDR" \
    -output "$WORK/$framework.xcframework"
done
