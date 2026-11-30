#!/usr/bin/env bash
# 构建 P0-3 的 macOS 壳：Rust staticlib + Swift/AppKit，输出 .app。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CORE="$ROOT/core"
APP="$HERE/build/DesktopAssistant.app"
BIN="$APP/Contents/MacOS/DesktopAssistant"

echo "==> cargo build -p da-ffi (release, staticlib)"
# miniaudio 默认在运行时用相对路径 dlopen CoreFoundation；桌面包里会失败。
# 已在下方直接链接 CoreAudio/AudioToolbox/CoreFoundation，这里关掉运行时链接。
CFLAGS="${CFLAGS:-} -DMA_NO_RUNTIME_LINKING=1" \
  cargo build --release --manifest-path "$CORE/Cargo.toml" -p da-ffi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$HERE/build/.module-cache"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"

# 背景音效的实录循环（da-audio 会去 Contents/Resources/ambience 找）
AMBIENCE="$ROOT/assets/ambience"
if [ -d "$AMBIENCE" ]; then
  echo "==> assets/ambience -> Contents/Resources/ambience"
  rm -rf "$APP/Contents/Resources/ambience"
  mkdir -p "$APP/Contents/Resources/ambience"
  # 只打运行时需要的循环 WAV；sources/ 里的原始录音和脚本留在仓库里备查。
  cp "$AMBIENCE"/*.wav "$APP/Contents/Resources/ambience/"
fi

# 菜单天气用的彩色贴图图标（da 壳从 Contents/Resources/weather 读）
WEATHER_ICONS="$ROOT/assets/weather"
if [ -d "$WEATHER_ICONS" ]; then
  echo "==> assets/weather -> Contents/Resources/weather"
  rm -rf "$APP/Contents/Resources/weather"
  mkdir -p "$APP/Contents/Resources/weather"
  cp "$WEATHER_ICONS"/*.png "$APP/Contents/Resources/weather/"
fi

echo "==> swiftc"
swiftc -O -swift-version 5 \
  -module-cache-path "$HERE/build/.module-cache" \
  -import-objc-header "$CORE/crates/da-ffi/include/da_ffi.h" \
  -L "$CORE/target/release" -lda_ffi \
  -framework AppKit \
  -framework Metal \
  -framework QuartzCore \
  -framework CoreGraphics \
  -framework Foundation \
  -framework MediaPlayer \
  -framework CoreFoundation \
  -framework CoreAudio \
  -framework CoreLocation \
  -framework AudioToolbox \
  -framework AudioUnit \
  -framework IOSurface \
  -framework CoreVideo \
  -framework ServiceManagement \
  "$HERE/Sources/main.swift" \
  "$HERE/Sources/Settings.swift" \
  "$HERE/Sources/Weather.swift" \
  "$HERE/Sources/WeatherForecastRow.swift" \
  "$HERE/Sources/WeatherOverlay.swift" \
  "$HERE/Sources/MusicOverlay.swift" \
  -o "$BIN"

codesign --force --deep --sign - "$APP" >/dev/null 2>&1 \
  || echo "warn: codesign 失败（本地运行一般仍可）"

echo "built: $APP"
echo "run:   open \"$APP\"   # 或直接 \"$BIN\" 看 stderr"
