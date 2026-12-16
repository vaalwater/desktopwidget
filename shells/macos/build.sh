#!/usr/bin/env bash
# 构建 P0-3 的 macOS 壳：Rust staticlib + Swift/AppKit，输出 .app。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CORE="$ROOT/core"
APP="$HERE/build/仔坞Docklet.app"
BIN="$APP/Contents/MacOS/DesktopAssistant"
OLD_APP="$HERE/build/DesktopAssistant.app"
APP_ICON_PNG="$HERE/Assets/仔坞图标设计.png"

echo "==> cargo build -p da-ffi (release, staticlib)"
# miniaudio 默认在运行时用相对路径 dlopen CoreFoundation；桌面包里会失败。
# 已在下方直接链接 CoreAudio/AudioToolbox/CoreFoundation，这里关掉运行时链接。
CFLAGS="${CFLAGS:-} -DMA_NO_RUNTIME_LINKING=1" \
  cargo build --release --manifest-path "$CORE/Cargo.toml" -p da-ffi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$HERE/build/.module-cache"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"

if [ -d "$OLD_APP" ] && [ "$OLD_APP" != "$APP" ]; then
  echo "==> remove old bundle: $OLD_APP"
  rm -rf "$OLD_APP"
fi

echo "==> app icon -> Contents/Resources/AppIcon.icns"
ICONSET="$HERE/build/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
while IFS=: read -r size name; do
  sips -s format png -z "$size" "$size" "$APP_ICON_PNG" --out "$ICONSET/$name" >/dev/null
done <<'EOF'
16:icon_16x16.png
32:icon_16x16@2x.png
32:icon_32x32.png
64:icon_32x32@2x.png
128:icon_128x128.png
256:icon_128x128@2x.png
256:icon_256x256.png
512:icon_256x256@2x.png
512:icon_512x512.png
1024:icon_512x512@2x.png
EOF
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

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
  -framework MapKit \
  -framework AudioToolbox \
  -framework AudioUnit \
  -framework AVFoundation \
  -framework AVKit \
  -framework IOSurface \
  -framework CoreVideo \
  -framework ServiceManagement \
  -framework Carbon \
  -framework PDFKit \
  -framework CoreText \
  -framework ApplicationServices \
  -framework ScreenCaptureKit \
  "$HERE/Sources/main.swift" \
  "$HERE/Sources/Settings.swift" \
  "$HERE/Sources/TransferPanel.swift" \
  "$HERE/Sources/LedgerWindow.swift" \
  "$HERE/Sources/NearbyDirect.swift" \
  "$HERE/Sources/DocumentTools.swift" \
  "$HERE/Sources/ResultFilesWindow.swift" \
  "$HERE/Sources/SimplePrintPanel.swift" \
  "$HERE/Sources/Onboarding.swift" \
  "$HERE/Sources/TourSwitch.swift" \
  "$HERE/Sources/Weather.swift" \
  "$HERE/Sources/WeatherForecastRow.swift" \
  "$HERE/Sources/WeatherOverlay.swift" \
  "$HERE/Sources/WeatherMapPanel.swift" \
  "$HERE/Sources/PetController.swift" \
  "$HERE/Sources/WindowScanner.swift" \
  "$HERE/Sources/MusicOverlay.swift" \
  "$HERE/Sources/Screenshot.swift" \
  "$HERE/Sources/StitchCapture.swift" \
  "$HERE/Sources/StitchRegister.swift" \
  "$HERE/Sources/ScreenRecorder.swift" \
  "$HERE/Sources/ShortcutSettings.swift" \
  "$HERE/Sources/LongCaptureCore.swift" \
  "$HERE/Sources/LongCaptureDrivers.swift" \
  "$HERE/Sources/LongCaptureEngine.swift" \
  -o "$BIN"

# 用本机 Apple Development 证书签名：签名稳定，屏幕录制/辅助功能授权不会因为重新编译就失效。
# 注意：证书可能被吊销（Apple 在重发/重置证书时会把旧的 revoke），被吊销的证书
# launchd 会在 spawn 阶段直接拒绝启动（open 报 POSIX 163 / Launch failed）。
# 所以这里逐个试：签完用 spctl 看有没有 CERT_REVOKED，全都不行再退回 ad-hoc。
SIGN_IDS=()
[ -n "${DA_CODESIGN_IDENTITY:-}" ] && SIGN_IDS+=("$DA_CODESIGN_IDENTITY")
while read -r hash; do
  [ -n "$hash" ] && SIGN_IDS+=("$hash")
done < <(security find-identity -v -p codesigning 2>/dev/null | awk '/"/ {print $2}')

signed=""
for id in "${SIGN_IDS[@]}"; do
  codesign --force --deep --sign "$id" "$APP" >/dev/null 2>&1 || continue
  SPCTL_OUT="$(spctl -a -vv "$APP" 2>&1 || true)"
  case "$SPCTL_OUT" in
  *CERT_REVOKED*)
    echo "warn: 证书 $id 已被吊销，换下一张"
    continue
    ;;
  esac
  signed="$id"
  break
done

if [ -n "$signed" ]; then
  echo "==> codesign: $signed"
else
  echo "warn: 没有可用证书，改用 ad-hoc 签名（每次重编后屏幕录制权限可能需要重新授权）"
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 \
    || echo "warn: ad-hoc 签名失败（本地运行一般仍可）"
fi

echo "built: $APP"
echo "run:   open \"$APP\"   # 或直接 \"$BIN\" 看 stderr"
