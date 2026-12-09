# 桌面小助理 · iOS 壳

四 Tab：环境（六景 + 场景内宠物 + 环境音 + Jamendo + 天气 / 云图）、网邻（局域网发现与 IM 收发）、文件（收件箱 + 文件工具）、设置。
环境页的渲染与音频都走共享 Rust core（`da-ffi` 的 `render,audio` feature），不重写一套。

## 构建

```bash
# 1. Rust 静态库 + xcframework（device + arm64 simulator）
core/build-ios.sh

# 2. Xcode 打开工程，或命令行构建模拟器包
open shells/ios/DesktopAssistant.xcodeproj
xcodebuild -project shells/ios/DesktopAssistant.xcodeproj \
  -scheme DesktopAssistant -configuration Debug \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

真机需要在 Xcode 里选择自己的 Team；`Info.plist` 已声明本地网络权限文案。

## 结构

| 文件 | 作用 |
|---|---|
| `DesktopAssistant/TransferStore.swift` | SwiftUI ↔ Rust 传输会话桥，0.6s 轮询 JSON 快照 |
| `DesktopAssistant/RootView.swift` | 「附近 / 收件箱」两个 Tab、设备列表、收件箱 |
| `DesktopAssistant/ChatView.swift` | 会话页：文本 / 文件气泡、状态方块、选择文件 + 发送 |
| `DesktopAssistant/SettingsView.swift` | 本机口令、设备名、接收目录、诊断 |
| `DesktopAssistant/FileActions/DocumentTools.swift` | PDF 拆分、docx/doc/rtf/txt → A4 PDF、ZIP 解包 |
| `DesktopAssistant/FileActions/ZipArchive.swift` | 只读 ZIP 解包（stored / deflate，拒绝路径穿越与符号链接） |
| `DesktopAssistant/FileActions/FileTools.swift` | 「文件工具」面板，挂在消息气泡 / 收件箱右键菜单上 |
| `Frameworks/DaFFI.xcframework` | 由 `core/build-ios.sh` 生成，不进 git |

## 与 macOS 的差异

- 传输入口是独立的 `DaTransferSession`，不创建 `DaShell`，所以 iOS 包不带 wgpu / Metal 渲染。
- 接收目录默认 `Documents/Received`，配合 `UIFileSharingEnabled`，
  可在「文件 → 我的 iPhone → 桌面小助理」直接查看。
- 设备名首次启动时引导用户修改，保存在 `UserDefaults[daDeviceName]`，之后可在「通用设置 → 设备名」修改，通过 `da_transfer_session_set_name` 同步给 Rust。
- 附近设备不默认展示：点设备页右上角「+」进入扫描页，选中设备后输入口令验证；分组提供「家 / 单位 / 学校 / 自定义」，默认「家」。
- iOS 进入后台会暂停局域网接收，回前台自动恢复；离线补发（RESUME）尚未实现。

## 调试钩子（仅 DEBUG 编译）

| 环境变量 | 作用 |
|---|---|
| `DA_IOS_OPEN_PEER` | 发现同名设备后自动进入会话（截图 / 联调） |
| `DA_IOS_OPEN_SETTINGS=1` | 启动即打开通用设置 |
| `DA_IOS_LOG_CODE=1` | 把本机口令打到系统日志 |
| `DA_IOS_DEMO_TEXT` / `DA_IOS_DEMO_FILE` + `DA_IOS_DEMO_CODE` | 自动发一条文本 / 文件，验证 FFI 链路 |

模拟器联调时注意：Mac 与模拟器共用宿主机的 UDP 47200，二者不能同时占用；
可先退出 Mac 版，或只保留一端，再用假设备脚本注入发现包。

## 尚未实现

- 分享扩展（从相册 / 文件 App 直接分享进来）
- 后台接收与离线补发
- 语音录制、图片多选
- 真机签名 / TestFlight 分发
