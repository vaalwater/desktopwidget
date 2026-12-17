#!/bin/bash
# 无 Apple ID 账号也能装机：用本机已有的通配开发描述文件手动签名，再 devicectl 安装。
# 前提：~/.ssh 之类都不用管，只需要
#   1) 钥匙串里有 Apple Development: WEIWEI RONG (53TGC886F4)
#   2) ~/Library/Developer/Xcode/UserData/Provisioning Profiles/9f77d884-...mobileprovision
#      （iOS Team Provisioning Profile: *，团队 K8A6K8QFXF，含本机 UDID）
set -euo pipefail
cd "$(dirname "$0")"

DEVICE="${DEVICE:-00008110-00090CA83622801E}"
BUNDLE_ID="com.rongweiwei.docklet"
TEAM="K8A6K8QFXF"
CERT="9845D746A6CA844DEDA6C7C3BDCF54733513440A"   # 必须用指纹，同名证书有两张（一张已吊销）
PROFILE="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/3a4be0e1-bb47-43c6-b275-2e6899e0caa7.mobileprovision"   # Docklet Dev（显式 App ID，含 Access WiFi Information）
OUT="build-signless/Build/Products/Debug-iphoneos/DesktopAssistant.app"

echo "==> 编译（不签名）"
# 关掉 Xcode 16 的「调试动态库」：Debug 会额外产出一个 DesktopAssistant.debug.dylib，
# 用这套免账号手工签名时它拿不到有效签名，装上去就是启动即闪退（dyld: Library not loaded）。
xcodebuild -project DesktopAssistant.xcodeproj -scheme DesktopAssistant -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath build-signless \
  ENABLE_DEBUG_DYLIB=NO CODE_SIGNING_ALLOWED=NO build | tail -2

echo "==> 手动签名"
cat > /tmp/docklet-ent.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>application-identifier</key>
	<string>$TEAM.$BUNDLE_ID</string>
	<key>com.apple.developer.team-identifier</key>
	<string>$TEAM</string>
	<key>get-task-allow</key>
	<true/>
	<key>keychain-access-groups</key>
	<array><string>$TEAM.*</string></array>
	<key>com.apple.developer.networking.wifi-info</key>
	<true/>
</dict>
</plist>
EOF

cp "$PROFILE" "$OUT/embedded.mobileprovision"
# 先把包里所有动态库/框架/插件签一遍（xcframework 里来的 .dylib 一个都不能漏，
# 漏一个 dyld 就报「missing code signature」），最后再签 App 本体。
find "$OUT" -depth \( -name "*.dylib" -o -name "*.framework" -o -name "*.bundle" -o -name "*.appex" \) -print0 |
  while IFS= read -r -d '' f; do codesign -f -s "$CERT" "$f"; done
codesign -f -s "$CERT" --entitlements /tmp/docklet-ent.plist --generate-entitlement-der "$OUT"
codesign --verify --deep --strict "$OUT"

echo "==> 安装到 $DEVICE"
xcrun devicectl device install app --device "$DEVICE" "$OUT" | tail -4

echo "==> 启动"
xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID" | tail -1

echo "==> 设备上的版本"
xcrun devicectl device info apps --device "$DEVICE" | grep "$BUNDLE_ID" || true
