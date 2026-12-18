# 桌面小助理 · iOS 壳

四 Tab：环境（六景 + 场景内宠物 + 环境音 + Jamendo + 天气 / 云图）、网邻（局域网发现与 IM 收发）、文件（收件箱）、设置。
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
| `DesktopAssistant/TransferStore.swift` | SwiftUI ↔ Rust 传输会话桥；core 变更事件驱动拉快照（80ms 合并），另有 10s 心跳兜底 |
| `DesktopAssistant/RootView.swift` | 「附近 / 收件箱」两个 Tab、设备列表、收件箱 |
| `DesktopAssistant/ChatView.swift` | 会话页：文本 / 文件气泡、状态方块、选择文件 + 发送 |
| `DesktopAssistant/SettingsView.swift` | 本机口令、设备名、接收目录、诊断 |
| `DesktopAssistant/GameStore.swift` | 局域网游戏桥：房主 `da_game_host_*` / 客人 `da_game_client_*`，100ms 轮询，视图 JSON → Swift 模型 |
| `DesktopAssistant/GameView.swift` | 游戏页：入口（开房 / 加入）、大厅环形座位、牌桌（看词 / 描述 / 投票）、结算 |
| `DesktopAssistant/FileActions/DocumentTools.swift` | PDF 拆分、docx/doc/rtf/txt → A4 PDF、ZIP 解包 |
| `DesktopAssistant/FileActions/ZipArchive.swift` | 只读 ZIP 解包（stored / deflate，拒绝路径穿越与符号链接） |
| `DesktopAssistant/FileActions/DocumentSplitView.swift` | 「文档拆分」独立页：任意文档先导临时 PDF；分段拆分按多段规则各出一个新 PDF，试卷拆分自动识别答案页并拆成试卷 + 答案 |
| `DesktopAssistant/FileActions/FileTools.swift` | 「解压查看」独立页：zip 解到临时目录，结果可另存为、分享、打印、转发 |
| `DesktopAssistant/FileActions/MessageActions.swift` | 消息长按菜单（与桌面端同一套矩阵）与 sheet 分发 |
| `DesktopAssistant/FileActions/PrintService.swift` | 系统打印面板、分队列打印、打印机选择 |
| `DesktopAssistant/FileActions/SimplePrintView.swift` | 简单打印：自建面板 + 手动双面（偶数 → 翻纸 → 奇数 → 补第 1 页） |
| `DesktopAssistant/FileActions/ShareExport.swift` | 系统分享面板与「存储到文件」导出 |
| `DesktopAssistant/FileActions/ForwardSheet.swift` | 把收到的文件 / 文本转发到另一台在线设备 |
| `DesktopAssistant/FileActions/ExternalFiles.swift` | 外部文件入口：微信「用其它方式打开」/ 文件 App 交来的文件入库 |
| `Frameworks/DaFFI.xcframework` | 由 `core/build-ios.sh` 生成，不进 git |

## 与 macOS 的差异

- 传输入口是独立的 `DaTransferSession`，不创建 `DaShell`，所以 iOS 包不带 wgpu / Metal 渲染。
- 接收目录默认 `Documents/Received`，配合 `UIFileSharingEnabled`，
  可在「文件 → 我的 iPhone → 桌面小助理」直接查看。
- 设备名首次启动时引导用户修改，保存在 `UserDefaults[daDeviceName]`，之后可在「通用设置 → 设备名」修改，通过 `da_transfer_session_set_name` 同步给 Rust。
- 附近设备不默认展示：点设备页右上角「+」进入扫描页，选中设备后输入口令验证；分组提供「家 / 单位 / 学校 / 自定义」，默认「家」。
- iOS 进入后台会暂停局域网接收，回前台自动恢复；离线补发（RESUME）尚未实现。

## 外部文件（微信 / 文件 App 打开）

`Info.plist` 注册了 `CFBundleDocumentTypes`（`public.data` / `public.content`，`Alternate` 优先级），
所以微信「用其它方式打开」和文件 App 的「打开方式」里会出现仔坞。文件经 `onOpenURL` 进来后：

1. 先复制到沙盒临时目录（外部 URL 的授权只在这一瞬有效）；
2. 调 core 的 `da_transfer_session_ingest_file`，复制进接收目录并登记成一条「已收到」的消息，
   归属「助手」这个本机会话（网邻里显示为「助手」，只收不发），同名文件自动改名 `xxx (1).ext`，不覆盖；
3. 直接打开「助手」会话看到这条文件；后续拆分 / 解压 / 打印 / 分享 / 转发都在长按菜单里。

## 滑动操作

消息和文件行统一用滑动：**右滑出「删除」**（连同接收目录里的文件一起删，删前二次确认），
**左滑出「收藏 / 操作」**，点「操作」弹出与长按菜单一致的动作列表。
文件页的 `List` 用系统 `.swipeActions`；聊天页是 ScrollView + 自绘气泡，用 `FileActions/SwipeActions.swift`
里的 `SwipeActionRow` 实现同样的手势。

## 调试钩子（仅 DEBUG 编译）

| 环境变量 | 作用 |
|---|---|
| `DA_IOS_OPEN_PEER` | 发现同名设备后自动进入会话（截图 / 联调） |
| `DA_IOS_OPEN_SETTINGS=1` | 启动即打开通用设置 |
| `DA_IOS_LOG_CODE=1` | 把本机口令打到系统日志 |
| `DA_IOS_DEMO_TEXT` / `DA_IOS_DEMO_FILE` + `DA_IOS_DEMO_CODE` | 自动发一条文本 / 文件，验证 FFI 链路 |
| `DA_IOS_SENT_LIST` | 启动即打开「已发送」提醒列表（对方离线排队、上线补发成功的消息） |
| `DA_IOS_FILE_TOOLS=/path/to/file` | 启动即打开对应工具页：zip 进「解压查看」，其余进「文档拆分」 |
| `DA_IOS_SPLIT_RULES="1,3,5;2-8"` | 自动按规则拆分（会先转临时 PDF） |
| `DA_IOS_EXAM_ANSWER_PAGE=8` | 自动切到「试卷拆分」，把第 8 页作为答案起始页并直接拆分 |
| `DA_IOS_FILL=odd|even` | 加一段并点「提取奇数页 / 偶数页」，验证写进最后一段 |
| `DA_IOS_UNZIP=1` / `DA_IOS_CONVERT=1` / `DA_IOS_SIMPLE_PRINT=1` | 自动解压 / 转 PDF / 打开简单打印面板 |
| `DA_IOS_OPEN_EXTERNAL_FILE=/path/to/file` | 模拟外部 App「用其它方式打开」一个文件 |

模拟器联调时注意：Mac 与模拟器共用宿主机的 UDP 47200，二者不能同时占用；
可先退出 Mac 版，或只保留一端，再用假设备脚本注入发现包。

## 尚未实现

- 分享扩展（从相册 / 文件 App 的分享菜单直接选中仔坞，而不是「用其它方式打开」）
- 后台接收与离线补发
- 语音录制、图片多选
- 真机签名 / TestFlight 分发
