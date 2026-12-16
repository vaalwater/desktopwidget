# da-ledger —— 共享台账（核心）

同一本台账装在两台设备里，平时各记各的，碰面时自动对一次表。没有云端、没有中继、没有实时协同。

产品口径见 [`docs/共享台账-产品与技术方案.md`](../../../docs/共享台账-产品与技术方案.md)。

## 模块地图

| 文件 | 职责 | 关键点 |
|---|---|---|
| `model.rs` | 行 / 台账 / 冲突 / 三路合并 | 行 UUID、墓碑、`seq` 定序、冲突判定 |
| `service.rs` | 收到字节 → 台账发生了什么 → 回什么 | 不碰网络、不碰 UI，可纯内存跑通 |
| `store.rs` | 一本台账一个 JSON，原子写，7 天回收站 | 目录扫描出清单，不做 index.json |
| `proto.rs` | 线格式（`Msg` + `__DA_LEDGER__` 前缀） | 挂到既有 TCP/AWDL 链路上，自带 `mime` |
| `lib.rs` | 表头文案（新鲜度 / 冲突计数 / 归属标签） | 两套壳共用，避免文案漂移 |

## 用法

```rust
let svc = LedgerService::new(state_dir.join("ledgers"), Device::new("dev-a", "我的 iPhone"));

// 本地
let mut l = svc.create("记账", now)?;
let row = l.add_row("早饭 12", now, svc.device()).unwrap();
l.set_row_color(&row, Some("yellow"), now, svc.device());
svc.save(&l)?;

// 对外：把字节喂进来、把消息发出去
let out: Vec<Msg> = svc.on_peer_online(peer_id, now)?;      // 对端上线
let reply = svc.on_payload(&peer, &bytes, now)?;             // 收到载荷
for m in reply { transport.send(peer_id, &encode(&m))?; }
```

跑一遍完整交互看输出：

```bash
cargo run -p da-ledger --example two_devices
cargo test -p da-ledger
```

## 同步语义（三句话）

1. **快进**：只有一边改过 → 静默替换。
2. **自动合并**：两边改的不是同一个属性 → 静默合并。
3. **冲突**：同一行的同一属性被改成不同值（或一边删一边改）→ 记一条 `Conflict`，`UI` 标红，用户二选一。

判定依据是 `clock`（单调修订号），**不是设备本地时间**。

## 增量同步

对完第一次之后，再见面只传「上次对上之后变过的行」：

```
A → Hello(base_digest)          // 我上次同步到的是这份内容
B → Delta(rows[改过的行])        // 指纹一样才发增量，对不上直接回 Snapshot
A → Delta(rows) / Ack           // 合并前先切好自己的增量，一趟换完
B → Ack(state_digest)           // 两边内容一致才推进基线
```

- 判定基线用**内容指纹**（`base_digest`），不是时钟编号：两台设备的 `clock`
  不会严格对齐，编号相等不代表内容相同。
- `delta_since()` 返回 `None`（没基线 / 有 `changed_clock == 0` 的老数据）时
  一律退回整份快照——宁可多传，不可传错。
- 一条 `Delta` 装完所有变动行，不分多条：传输层自己分块、sha256 保证整帧原子，
  不会出现「应用了一半」的中间态。

## 静默（对齐之后不许开口）

`hello_book` 按 `(ledger, peer)` 记 `(内容指纹, 上次招呼时间)`；`on_peer_online`
只在「没记录 / 指纹变了 / 距上次 ≥ `HELLO_REFRESH_SECS`(300s)」时才发 `Hello`。
`Ack` 对齐、`on_delta` 里对端已给齐而本机无改动、`on_snapshot` 合并后内容相等，
这三处都调 `note_synced()` 推进指纹；`on_peer_offline()` 清记录，重连必再招呼一次。
没有这一步，两端会每隔一个 tick 互发一轮 `Hello → Delta(空) → Ack`。

## 已知限制

- 单对端。`shares` 是数组，但第一版只按一台设备验证。
- 无列定义：行是原子文本块，列只是宽屏排版。
- 墓碑长期不压缩会占体积，`sweep_tombstones` 只在本地调用，不参与同步。
- 一台设备丢了本地基线之后，和对端的分歧只能靠冲突提示暴露出来（这是刻意的：
  没有共同基线时，任何「自动挑一个」的动作都是猜）。

## 接线位置（都已完成）

| 层 | 落点 |
|---|---|
| 载荷类型 | `da-types`：`PayloadKind::Ledger`、`is_internal()`、`MAX_LEDGER_BYTES`（900KB） |
| 传输 | `da-net`：`send_ledger()` 复用离线队列与重试；收到的台账帧进 `drain_ledger_inbox()`，**不进消息列表、不弹提醒** |
| 装配 | `da-app/src/ledger.rs`：`Core::ledger_*`（列表 / 详情 / 增删改 / 共享 / 处置冲突 / `ledger_tick`） |
| FFI | `da-ffi/src/ledger.rs`（`da_ledger_*`，iOS）+ `shell.rs` 尾部（`da_shell_ledger_*`，macOS），`include/da_ffi.h` 已同步 |
| iOS | `LedgerView.swift`（Store + 列表 / 详情 / 共享弹层 / 冲突卡片），`MainTab.ledger` |
| macOS | `LedgerWindow.swift`（AppKit），菜单栏「台账…」 |

界面文案直接用 `freshness_label` / `conflict_label` / `owner_label`，别在壳里另写一套。
