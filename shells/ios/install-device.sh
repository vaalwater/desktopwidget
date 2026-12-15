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
PROFILE="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/9f77d884-dd03-4fdc-b0e8-afd458ba4618.mobileprovision"
OUT="build-signless/Build/Products/Debug-iphoneos/DesktopAssistant.app"

echo "==> 编译（不签名）"
xcodebuild -project DesktopAssistant.xcodeproj -scheme DesktopAssistant -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath build-signless \
  CODE_SIGNING_ALLOWED=NO build | tail -2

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
</dict>
</plist>
EOF

cp "$PROFILE" "$OUT/embedded.mobileprovision"
codesign -f -s "$CERT" "$OUT/__preview.dylib"
codesign -f -s "$CERT" "$OUT/DesktopAssistant.debug.dylib"
codesign -f -s "$CERT" --entitlements /tmp/docklet-ent.plist --generate-entitlement-der "$OUT"

echo "==> 安装到 $DEVICE"
xcrun devicectl device install app --device "$DEVICE" "$OUT" | tail -4

echo "==> 启动"
xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID" | tail -1

echo "==> 设备上的版本"
xcrun devicectl device info apps --device "$DEVICE" | grep "$BUNDLE_ID" || true
