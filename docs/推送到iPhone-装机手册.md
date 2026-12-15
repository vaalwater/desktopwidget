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

## 4. 常见报错对照

| 现象 | 真实原因 | 处理 |
| --- | --- | --- |
| `No Accounts` / `IDEProvisioningTeamByIdentifier` 为空 | `xcodebuild` 想用托管签名；与本链路无关 | 忽略，别去重新登录 Xcode |
| `is Xcode managed, but signing settings require a manually managed profile` | 拿 Xcode 托管 profile 走 xcodebuild 手动模式 | 不要走 xcodebuild 签名，用 `install-device.sh` |
| `codesign` 报 ambiguous / `CSSMERR_TP_CERT_REVOKED` | 两张同名证书，其中一张已吊销 | 用 sha1 指纹指定证书 |
| `This device is not currently reachable (CoreDeviceError 1011)` | 手机锁屏 / 休眠 / USB 抖了 | 唤醒解锁重插，再跑一次 |
| 装完行为没变 | 装的是旧包，或核心没重编 | 看脚本最后打印的版本号；确认 `build-ios.sh` 跑过 |
| 手机 App 一断开就退 | `devicectl --console` 进程被回收会连带杀掉 App | 调试才挂 console，平时直接 `device process launch` |

## 5. 联调要看的两份日志

- Mac：`/tmp/mac-direct.log`（含 `direct:` 前缀的 NSLog、Rust `eprintln!`）
- 手机：`xcrun devicectl device process launch --console --device <udid> com.rongweiwei.docklet`（仅调试时用）

直连协议：service type `_ziwoo-da._tcp`，帧格式 `4B 长度 + 4B 通道号 + 1B 类型 + 负载`，
类型 0 data / 1 open / 2 close / 3 hello / 4 ping / 5 bye。
