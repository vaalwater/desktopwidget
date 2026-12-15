#!/bin/bash
# 校验两份 NearbyDirect.swift 没有分叉。
#
# 直连实现是 iOS 与 macOS 各存一份、靠手工同步的（能共享的话早共享了：
# 两端工程结构不同，共用源文件要改两套 target 的编译配置）。只要有一边改了
# 忘了同步，症状就是「Mac 连得上、iPhone 连不上」这种最难查的错。
#
# 约定：macOS 版只允许比 iOS 版多两处平台差异 ——
#   1. platform 字段的值
#   2. stop() 里那句 macOS 独有的 NSLog
# 本脚本把这两处改回 iOS 形态再逐行比，只要还有别的差异就报错。
#
# 用法：scripts/check-direct-sync.sh（退出码 0 一致，1 分叉）

set -u

root=$(cd "$(dirname "$0")/.." && pwd)
ios="$root/shells/ios/DesktopAssistant/NearbyDirect.swift"
mac="$root/shells/macos/Sources/NearbyDirect.swift"

for f in "$ios" "$mac"; do
    if [ ! -f "$f" ]; then
        echo "缺文件：$f"
        exit 1
    fi
done

tmp=$(mktemp "${TMPDIR:-/tmp}/nearbydirect.XXXXXX")
trap 'rm -f "$tmp"' EXIT

sed -e 's/private var platform = "macos"/private var platform = "ios"/' \
    -e '/NSLog("direct: stop 被调用 running=%@"/d' "$mac" > "$tmp"

if diff -q "$tmp" "$ios" >/dev/null 2>&1; then
    echo "OK: 两份 NearbyDirect.swift 一致（只差已知的两处平台差异）"
    exit 0
fi

echo "FAIL: NearbyDirect.swift 已经分叉。"
echo "左 = macOS 规范化后，右 = iOS。改完记得把另一份也同步。"
echo
diff -u "$tmp" "$ios" | sed -n '1,120p'
exit 1
