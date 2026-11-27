#!/bin/bash
# 构建 libplacebo 7.387.0（headless）iOS arm64 + 模拟器 arm64 静态 xcframework。
# 用法：
#   LIBPLACEBO_SRC=/path/to/libplacebo VULKAN_HEADERS=/path/to/Vulkan-Headers ./构建libplacebo.sh
# 前置：git checkout v7.387.0、git submodule update --init --recursive、
#        python3 可导入 jinja2（可用 pip --target 指定目录后设 PYTHONPATH）。
set -euo pipefail

PROJECT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="${LIBPLACEBO_SRC:?需要指定 libplacebo 源码目录（v7.387.0）}"
VK="${VULKAN_HEADERS:?需要指定 Vulkan-Headers 目录}"
WORK="${WORK:-/tmp/yy-libplacebo-build}"

rm -rf "$WORK"; mkdir -p "$WORK"

cross_file() {
  local NAME=$1 SDKNAME=$2 TARGET=$3
  local SDK CLANG CLANGXX AR
  SDK=$(xcrun --sdk "$SDKNAME" --show-sdk-path)
  CLANG=$(xcrun --sdk "$SDKNAME" --find clang)
  CLANGXX=$(xcrun --sdk "$SDKNAME" --find clang++)
  AR=$(xcrun --sdk "$SDKNAME" --find ar)
  cat > "$WORK/cross-$NAME.ini" <<EOF
[binaries]
c = '$CLANG'
cpp = '$CLANGXX'
objc = '$CLANG'
ar = '$AR'
strip = '$AR'
pkg-config = '$(command -v pkg-config)'
[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
[properties]
needs_exe_wrapper = true
[built-in options]
c_args = ['-target', '$TARGET', '-isysroot', '$SDK', '-O3', '-I$VK/include']
cpp_args = ['-target', '$TARGET', '-isysroot', '$SDK', '-O3', '-I$VK/include']
c_link_args = ['-target', '$TARGET', '-isysroot', '$SDK']
cpp_link_args = ['-target', '$TARGET', '-isysroot', '$SDK']
EOF
}

cross_file ios iphoneos arm64-apple-ios17.0
cross_file sim iphonesimulator arm64-apple-ios17.0-simulator

OPTIONS=(-Dvulkan=disabled -Dopengl=disabled -Dglslang=disabled -Dshaderc=disabled
         -Dd3d11=disabled -Ddemos=false -Dtests=false -Dbench=false -Dfuzz=false
         -Dlcms=disabled -Ddefault_library=static -Dbuildtype=release)

for P in ios sim; do
  meson setup "$WORK/build-$P" "$SRC" --cross-file "$WORK/cross-$P.ini" "${OPTIONS[@]}" >/dev/null
  ninja -C "$WORK/build-$P" -j8
  DESTDIR="$WORK/inst-$P" ninja -C "$WORK/build-$P" install >/dev/null
done

# meson 默认 prefix 可能是 /usr/local 或 Homebrew 前缀，按实际查找头文件目录。
HDR=$(find "$WORK/inst-ios" -type d -name libplacebo | head -1)
[ -n "$HDR" ] || { echo "未找到 libplacebo 头文件目录"; exit 1; }

rm -rf "$WORK/Libplacebo.xcframework"
xcodebuild -create-xcframework \
  -library "$WORK/build-ios/src/libplacebo.a" -headers "$HDR" \
  -library "$WORK/build-sim/src/libplacebo.a" -headers "$HDR" \
  -output "$WORK/Libplacebo.xcframework" >/dev/null
echo "产物：$WORK/Libplacebo.xcframework"
