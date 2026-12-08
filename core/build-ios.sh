#!/usr/bin/env bash
# 构建 iOS 互传 App 所需的 Rust 静态库（device + arm64 simulator），并打包成 xcframework。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$ROOT/core"
OUT="$ROOT/shells/ios/Frameworks/DaFFI.xcframework"
HEADERS="$CORE/crates/da-ffi/include"

rustup target add aarch64-apple-ios aarch64-apple-ios-sim >/dev/null 2>&1 || true

# miniaudio 的 iOS 后端是 Objective-C；只让含 miniaudio 的 C 文件走 ObjC，
# 否则 ring 的 .S 汇编会被 -x objective-c 带崩。
CC_WRAPPER="$(mktemp -t da-ios-cc)"
cat > "$CC_WRAPPER" <<'WRAP'
#!/bin/bash
for a in "$@"; do
  case "$a" in
    *miniaudio*) exec clang -x objective-c "$@" ;;
  esac
done
exec clang "$@"
WRAP
chmod +x "$CC_WRAPPER"
export CC_aarch64_apple_ios="$CC_WRAPPER"
export CC_aarch64_apple_ios_sim="$CC_WRAPPER"

echo "==> cargo build (device)"
(cd "$CORE" && env CC_aarch64-apple-ios="$CC_WRAPPER" cargo rustc -p da-ffi --lib \
  --no-default-features --features render,audio --release \
  --target aarch64-apple-ios --crate-type staticlib)

# 模拟器切片默认不构建：miniaudio 的 bindgen 不认 `arm64-apple-ios-sim` 三元组，
# 需要显式把 clang target 改成 `arm64-apple-ios17.0-simulator`。
if [ "${DA_IOS_SIM:-1}" = "1" ]; then
  echo "==> cargo build (simulator arm64)"
  (cd "$CORE" && env CC_aarch64-apple-ios-sim="$CC_WRAPPER" \
    BINDGEN_EXTRA_CLANG_ARGS_aarch64-apple-ios-sim="--target=arm64-apple-ios17.0-simulator" \
    cargo rustc -p da-ffi --lib --no-default-features --features render,audio --release \
    --target aarch64-apple-ios-sim --crate-type staticlib)
fi

DEVICE_LIB="$CORE/target/aarch64-apple-ios/release/libda_ffi.a"
SIM_LIB="$CORE/target/aarch64-apple-ios-sim/release/libda_ffi.a"

rm -rf "$OUT"
mkdir -p "$(dirname "$OUT")"
if [ "${DA_IOS_SIM:-1}" = "1" ]; then
  xcodebuild -create-xcframework \
    -library "$DEVICE_LIB" -headers "$HEADERS" \
    -library "$SIM_LIB" -headers "$HEADERS" \
    -output "$OUT" >/dev/null
else
  xcodebuild -create-xcframework \
    -library "$DEVICE_LIB" -headers "$HEADERS" \
    -output "$OUT" >/dev/null
fi

echo "built: $OUT"
echo "next:  open \"$ROOT/shells/ios/DesktopAssistant.xcodeproj\""