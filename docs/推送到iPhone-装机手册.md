# 推送到 iPhone：装机手册

一句话结论：**本机推真机不需要 Xcode 账号，也不需要 Apple ID 密码。**
`xcodebuild` 那句 `No Accounts` 是它想走「Xcode 托管签名」时的报错，跟我们这条链路无关——
我们走的是「无签名编译 + 手动 codesign + 嵌描述文件 + devicectl 安装」，全程离线。

写这份文档的原因是：每次新会话看到 `No Accounts` 都容易误判成「Xcode 登录坏了 / 需要重新登录 Apple ID」，
然后花半小时去 Sign Out / Sign In。**不要去动 Xcode 账号**，直接按下面做。

---

## 0. 一次性确认（只读，不改任何东西）

```bash
# 1) 手机连得上吗（要亮出 udid，不是 unavailable）
xcrun devicectl list devices

# 2) 钥匙串里有没有有效开发证书（名字后面括号里是 team id）
#    注意：可能有两张同名证书，其中一张已被吊销（CSSMERR_TP_CERT_REVOKED），
#    所以签名时必须用 sha1 指纹，不能用名字。
security find-identity -v -p codesigning

# 3) 可用的描述文件：找 team K8A6K8QFXF、带本机 udid 的那张
ls ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/
security cms -D -i <profile>.mobileprovision | plutil -extract ProvisionedDevices json -o - -
```

判据（这三条都满足就能装，跟 Xcode 是否登录无关）：

| 要素 | 期望值 |
| --- | --- |
| 开发证书 | `Apple Development: WEIWEI RONG (53TGC886F4)`，sha1 `9845D746…440A` |
| 描述文件 | `iOS Team Provisioning Profile: *`，team `K8A6K8QFXF`，`ProvisionedDevices` 含 `00008110-00090CA83622801E` |
| 设备 | `xcrun devicectl list devices` 里 `weiweiiPhone` 状态 available |

> 历史坑：`PlistBuddy -c Print :ProvisionedDevices` 对数组不打印内容，会被误读成「设备不在 profile 里」。
> 用 `plutil -extract … json` 看。

---

## 1. 正常装机：一条命令

```bash
cd shells/ios
./install-device.sh
```

脚本做四件事，全离线：

1. `xcodebuild … CODE_SIGNING_ALLOWED=NO` —— 只编译，不签名（所以不碰账号）。
2. `codesign` —— 按**证书 sha1 指纹**签 `__preview.dylib`、`DesktopAssistant.debug.dylib`、`.app`，
   entitlements 固定为 `application-identifier=K8A6K8QFXF.com.rongweiwei.docklet`、
   `com.apple.developer.team-identifier=K8A6K8QFXF`、`get-task-allow=true`、
   `keychain-access-groups=[K8A6K8QFXF.*]`，并加 `--generate-entitlement-der`。
3. `cp <profile> .app/embedded.mobileprovision`。
4. `xcrun devicectl device install app --device <udid>` + `device process launch`，最后打印设备上的版本号。

版本号：`shells/ios/DesktopAssistant/Info.plist` 的 `CFBundleVersion` 手工 +1 再装，
这样 `devicectl` 会覆盖旧版本，也能一眼看出装没装新包。

## 2. Rust 核心改了要先重建 xcframework

iOS 侧用的是预编译 `DaFFI.xcframework`，**改 `core/` 不重建，手机上跑的还是旧逻辑**（这个已经踩过）。

```bash
cd core && ./build-ios.sh          # --no-default-features --features render,audio --release
cd ../shells/ios && ./install-device.sh
```

顺序不能反：先 xcframework，再编译 App。

## 3. Mac 端

```bash
cd shells/macos && ./build.sh
# 重启（不要用 pkill -f，这个环境会报 Cannot get process list）
for p in $(ps -axo pid,comm | awk '$2 ~ /MacOS\/DesktopAssistant$/ {print $1}'); do kill -9 $p; done
nohup "./build/仔坞Docklet.app/Contents/MacOS/DesktopAssistant" > /tmp/mac-direct.log 2>&1 &
```

改了 `core/` 的话先 `cargo build --release -p da-ffi`，再 `./build.sh`。

## 4. 模拟器（跟真机是两套安装路径）

模拟器不需要签名、不碰账号，但**它不会跟着真机自动更新**——很容易出现「真机已经是 23，模拟器还停在 10」，
然后在模拟器里验着旧行为。查一眼当前版本：

```bash
D=$(xcrun simctl list devices booted -j | python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; print([x["udid"] for v in d.values() for x in v if x["state"]=="Booted"][0])')
P=$(xcrun simctl get_app_container "$D" com.rongweiwei.docklet app)
/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$P/Info.plist"     # 跟 Info.plist 里的版本对一下
```

要更新就两条命令：

```bash
cd shells/ios
xcodebuild -project DesktopAssistant.xcodeproj -scheme DesktopAssistant -configuration Debug \
  -destination 'platform=iOS Simulator,id=<模拟器 udid>' \
  -derivedDataPath /tmp/dd-sim build
xcrun simctl install <模拟器 udid> /tmp/dd-sim/Build/Products/Debug-iphonesimulator/DesktopAssistant.app
xcrun simctl launch <模拟器 udid> com.rongweiwei.docklet
```

模拟器 udid 用 `xcrun simctl list devices booted` 看（形如 `605B921D-D928-4F7D-8182-3DDF9C4BE518`）。
改过 `core/` 同样要先跑 `build-ios.sh`，它会把 `aarch64-apple-ios-sim` 那份一起重建。

**模拟器验不了什么**：它没有 Wi-Fi、也没有 AWDL，`NWBrowser` 扫不到任何东西。
所以「无路由器直连」在这里只能验 UI 与状态流转（横幅、滑动开关、显隐、倒计时、自动关闭），
真正的发现与收发必须上真机。模拟器里也不要指望 `NetworkStatus` 报出正常的有/无网。

## 5. 常见报错对照

| 现象 | 真实原因 | 处理 |
| --- | --- | --- |
| `No Accounts` / `IDEProvisioningTeamByIdentifier` 为空 | `xcodebuild` 想用托管签名；与本链路无关 | 忽略，别去重新登录 Xcode |
| `is Xcode managed, but signing settings require a manually managed profile` | 拿 Xcode 托管 profile 走 xcodebuild 手动模式 | 不要走 xcodebuild 签名，用 `install-device.sh` |
| `codesign` 报 ambiguous / `CSSMERR_TP_CERT_REVOKED` | 两张同名证书，其中一张已吊销 | 用 sha1 指纹指定证书 |
| `This device is not currently reachable (CoreDeviceError 1011)` | 手机锁屏 / 休眠 / USB 抖了 | 唤醒解锁重插，再跑一次 |
| 装完行为没变 | 装的是旧包，或核心没重编 | 看脚本最后打印的版本号；确认 `build-ios.sh` 跑过 |
| 手机 App 一断开就退 | `devicectl --console` 进程被回收会连带杀掉 App | 调试才挂 console，平时直接 `device process launch` |
| 模拟器里行为是老样子 | 真机和模拟器两套安装路径，模拟器不会自动跟着更新 | 按 §4 重新 `simctl install`，先看 `CFBundleVersion` 对不对 |

## 6. 联调要看的两份日志

- Mac：`/tmp/mac-direct.log`（含 `direct:` 前缀的 NSLog、Rust `eprintln!`）
- 手机：`xcrun devicectl device process launch --console --device <udid> com.rongweiwei.docklet`（仅调试时用）

直连协议：service type `_ziwoo-da._tcp`，帧格式 `4B 长度 + 4B 通道号 + 1B 类型 + 负载`，
类型 0 data / 1 open / 2 close / 3 hello / 4 ping / 5 bye。

## 7. 直连 / 聚会游戏进不去时怎么查

先分清「链路没通」和「通道通了但协议层失败」，这是两套完全不同的怀疑对象。

### 7.1 拿 Rust 侧日志（真机唯一可靠途径）

Rust 的 `eprintln!` 进不了 iOS 系统日志，所以核心把日志同时写文件：
App 启动时调 `da_log_set_file(<容器>/Library/Caches/da-core.log)`。

```
# 真机
xcrun devicectl device copy from --device <UDID> \
  --domain-type appDataContainer --domain-identifier com.rongweiwei.docklet \
  --source "Library/Caches/da-core.log" --destination /tmp/iphone-core.log
# 模拟器
c=$(xcrun simctl get_app_container <SIM> com.rongweiwei.docklet data)
tail -50 "$c/Library/Caches/da-core.log"
```

每行带 UTC 时分秒毫秒，减 8 小时换算成本地时间，能和 `log show` 对齐。
日志是追加模式，重装后容器换了路径，拷到的才是这一轮的。

### 7.2 Swift 侧探针（`[GAME]` 前缀）

```
xcrun simctl spawn <SIM> log show --last 10m \
  --predicate 'process CONTAINS "DesktopAssistant"' --style compact | grep "\[GAME\]"
```

一条游戏通道的完整正常序列应该是：

| 顺序 | 日志 | 含义 |
| --- | --- | --- |
| 1 | `openOutbound core=… game=yes chan=N` | 客人要开通道 |
| 2 | `inbound open chan=N wantGame=yes host=ok` | 房主接住，并交给房主 |
| 3 | `data 帧已投递 pid=… chan=N len=…` | Hello 字节进了通道缓冲 |
| 4 | 核心日志 `游戏: 读线程启动 #1` | Rust 开始读 |
| 5 | 核心日志 `游戏: hello conn=1 code=… device=…` | 房主读到了 Hello |
| 6 | 核心日志 `游戏: 已回 accept conn=1 seat=1` | 房主回话 |

断在哪一行，就查那一段：

- 卡在 1 之后没有 2：open 帧没到房主。查 `send 失败: 没有到 … 的链路`、链路是否 `链路就绪`。
- 有 2、有 3，但没有 5：**通道字节流被污染或读线程没起来**。核对「3 的 len 之和」是否等于「5 之前读回调的 n」。曾经就栽在这里：open 帧的 `game` 标记被当成数据 push 进通道，多出 4 个字节，Rust 按帧长度解析得到天文数字，直接判坏帧关连接。
- 有 5 但没 6：房间码不符或连接已不在，看 `游戏: 房间码不符 收到 X 实际 Y`。
- 客人侧 1 秒就失败：正常（900ms 握手超时）。如果以前要等 20 秒，是通道读一次阻塞 20s 把超时吞了，现在按 200ms 分片。

逐帧日志（`发帧` / `读回调` / `data 帧已投递`）是 `debug` 级别，默认不输出；
要开就临时改成 `notice` 重新装。

### 7.3 别忘了核心要先重建

改了 `core/` 之后必须 `cd core && ./build-ios.sh`，再装；只 Xcode 重编拿到的是旧静态库，
表现是「代码看了半天没问题，但行为一点没变」。

### 7.4 改直连实现必须两端一起改

`NearbyDirect.swift` 在 iOS 和 macOS 各有一份（两端工程结构不同，没法直接共享源文件），
靠手工同步。只要一边改了没同步，症状就是「Mac 连得上、iPhone 连不上」这类最难查的错。

约定：macOS 版只允许比 iOS 版多两处平台差异 —— `platform` 字段的值，和 `stop()` 里那句
macOS 独有的 `NSLog`。改完任一端后跑一次校验：

```bash
./scripts/check-direct-sync.sh
```

退出码 0 表示一致，1 会把差异按 unified diff 打出来。同步的惯例是以 iOS 版为底稿：

```bash
# 改完 iOS 版之后，重新生成 macOS 版（只替换这两处平台差异）
python3 - <<'PY'
src='shells/ios/DesktopAssistant/NearbyDirect.swift'
dst='shells/macos/Sources/NearbyDirect.swift'
s=open(src).read()
s=s.replace('    private var platform = "ios"','    private var platform = "macos"',1)
s=s.replace('    func stop() {\n        guard running else { return }',
            '    func stop() {\n        NSLog("direct: stop 被调用 running=%@", running ? "yes" : "no")\n        guard running else { return }',1)
open(dst,'w').write(s)
PY
```

### 7.5 核心日志的时间戳

`da-core.log` 每行开头是 `2026-12-15 17:58:13.149 [INFO] target: msg`，**本地时间**：
壳子启动时调 `da_log_set_timezone_offset(TimeZone.current.secondsFromGMT())`，不调就是 UTC。

文件超过 1MB 会在下次启动时被挪成 `da-core.log.1`（旧的 `.1` 直接覆盖），不会无限长。
