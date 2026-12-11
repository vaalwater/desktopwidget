# 卡牌玩法配置格式 v2（通用玩法描述）

> 目标：App 里只有一个**通用引擎**，服务端下发的 JSON 描述"这款牌怎么玩"。谁是卧底、斗地主、UNO 都是同一套格式的实例，新增玩法不改 App。
>
> 状态：格式已定稿（schema 2），实例配置见仓库根的 `playcards/`。卧底已按本格式重写待接引擎；斗地主 / UNO 的配置只做**可表达性验证**（能通过静态校验，玩法内核后续实现）。

## 1. 边界

配置是**纯数据**，引擎里写死的是一组有限原语（下表）。配置不能引入新原语，遇到不认识的 `kind` / `op` / `pred` 一律拒绝加载——这条既是安全边界，也避免格式慢慢长成一门脚本语言（那样就成了"下发可执行代码"）。

引擎版本用 `engine.min` 钉住；配置用 `min_engine` 声明依赖的引擎能力，不满足就不加载，避免旧 App 吃到新字段。

## 2. 顶层结构

```jsonc
{
  "schema": 2,
  "id": "undercover",           // 全局唯一，用作缓存文件名
  "name": "谁是卧底",
  "subtitle": "3–8 人 · 描述 · 投票",
  "version": "2.0.0",           // 玩法内容版本，只增不减
  "engine": { "min": "2.0.0" },
  "players": { "min": 3, "max": 8, "default": 5 },
  "cards":    { … },            // §3 牌的定义
  "zones":    [ … ],            // §4 牌的去处
  "deal":     [ … ],            // §5 发牌
  "phases":   [ … ],            // §6 阶段机
  "actions":  [ … ],            // §7 允许的动作
  "patterns": [ … ],            // §8 牌型识别（比大小类玩法才用）
  "beats":    { … },            // §9 牌型偏序与跟牌合法性
  "effects":  { … },            // §10 效果（引用库，不是独立字段）
  "visibility":{ … },           // §11 每个座位看到的投影
  "win":      [ … ],            // §12 胜负条件
  "presets":  [ … ],            // 预设覆盖（快节奏等）
  "ui":       { … },
  "meta":     { … }             // 展示用：规则说明、来源、审核备注
}
```

七件事的映射：名字 = `name`；人数 = `players`；卡片列表 = `cards`；抽取规则 = `deal` + `zones`；大小比较 = `patterns` + `beats`；出牌规则 = `phases` + `actions`；胜负 = `win`。

## 3. cards —— 牌的定义

两种形态，不能混用：

**A. pool（同构牌堆）**：条目是模板，`count` 是副数/张数，实际牌由引擎展开。

```jsonc
"cards": {
  "shape": "pool",
  "attributes": ["suit", "rank", "wild"],     // 允许出现的属性名（白名单）
  "pool": [
    { "id": "S3", "suit": "spade", "rank": 3 },
    { "id": "joker_big", "suit": "joker", "rank": 17, "wild": true }
  ],
  "replicate": 1                                 // 整池复制几份（UNO 用 1，双副扑克用 2）
}
```

**B. variants（带变体的牌，给隐藏信息类玩法）**：一张"牌"对同一个持有者呈现两个可能的面，卧底的词对就是这种。

```jsonc
"cards": {
  "shape": "variants",
  "attributes": ["word", "tier", "cat"],
  "pool": [
    { "id": "p1", "tier": "easy", "cat": "食物",
      "faces": [ { "word": "牛奶" }, { "word": "豆浆" } ] }
  ]
}
```

`faces` 至少 2 个；`deal` 里用 `assign_face` 决定谁拿第几个面。`attributes` 是引擎允许读的字段集合，配置里出现白名单外的属性名直接拒绝（防止属性名拼错导致静默失效）。

## 4. zones —— 牌的去处

```jsonc
"zones": [
  { "id": "deck",    "label": "牌堆", "owner": "table", "visibility": "hidden", "order": "shuffle" },
  { "id": "hand",    "label": "手牌", "owner": "seat",  "visibility": "self",   "order": "none" },
  { "id": "discard", "label": "弃牌", "owner": "table", "visibility": "public", "order": "insert" },
  { "id": "kitty",   "label": "底牌", "owner": "table", "visibility": "hidden", "order": "none" }
]
```

- `owner`：`table` 全桌一份 / `seat` 每人一份。
- `visibility`：`public` 所有人可见 / `self` 只有持有者可见（人数与张数公开）/ `hidden` 连张数都不公开。
- `order`：`none` 无序 / `insert` 追加 / `sorted` 按 `sort_key` 排（展示用）。

## 5. deal —— 发牌

有序步骤列表，每步一个 `op`：

| op | 参数 | 语义 |
|---|---|---|
| `shuffle` | `zone` | 洗该牌堆，种子走 §13 |
| `draw` | `from, to, count, per_seat: bool` | 抽牌；`per_seat` 为真则每人 `count` 张 |
| `deal_all` | `from, to` | 按座位均分（有余数留牌堆） |
| `leave` | `zone, count` | 从牌堆留 `count` 张到该区（斗地主底牌） |
| `assign_face` | `to, face_index` | 按角色分面：`{ "role": "undercover", "index": 1 }`；`index: "random"` 表示随机面 |

卧底：`shuffle(deck) → draw(deck→hand, per_seat) → assign_face(hand, undercover=1, others=0)`。斗地主：`shuffle → draw(per_seat 17) → leave(kitty, 3)`。UNO：`shuffle → draw(per_seat 7)`。

## 6. phases —— 阶段机

```jsonc
{ "id": "speak", "kind": "speak", "label": "描述",
  "sec": 45, "open": ["speak_turn"], "advance": "all_open_consumed",
  "timeout": "advance", "repeat": { "over": "alive", "max_rounds": 4 } }
```

- `kind`：`deal` / `reveal` / `speak` / `play` / `vote` / `score` / `end`。`kind` 只影响 UI 呈现，行为全部由 `open` + `advance` 决定。
- `open`：本阶段开放哪些 `actions`（引用 §7 的 id）。
- `advance`：`all_open_consumed`（所有该动的人都动过）/ `all_ready` / `host`（房主点继续）/ `pred`（谓词为真）/ `next_after_sec`。
- `timeout`：超时行为——`advance` 直接推进 / `auto` 执行该动作的默认值（卧底投票超时=弃权）/ `skip`。
- `repeat`：把该阶段按条件重复（`over` 的存活者逐人、或整轮重复到 `max_rounds`）。
- `next`：显式指定下一阶段 id，不写则按数组顺序（末尾回第一个非 `end` 阶段）。

**必须可终止**：静态校验会检查每条路径要么到 `end`、要么有 `max_rounds`/`max_turns` 上限。

## 7. actions —— 允许的动作

```jsonc
{ "id": "vote", "label": "投票", "phase": "vote",
  "who": "any_alive",            // current | any_alive | host | self
  "target": "seat",              // none | seat | card | pattern
  "check": [ … ],                // 谓词，§7.1
  "effects": [ … ],              // §10
  "once": true,                  // 每人只能一次（卧底投票：一票定生死）
  "limits": { "per_phase": 1 } }
```

### 7.1 谓词（check）

固定的组合子，全部是数据：

```jsonc
{ "all": [ {"phase":"vote"}, {"alive":"target"}, {"neq":["target","self"]} ] }
{ "any": [ {"has_pattern":"bomb"}, {"eq":["hand.count",1]} ] }
{ "cmp": { "lhs": "hand.count", "op": "lte", "rhs": 2 } }
```

可用原语：`all` / `any` / `not` / `cmp` / `eq` / `neq` / `has_pattern` / `alive` / `phase` / `turn`。`lhs`/`rhs` 只能是 `self`、`target`、`hand.count`、`field.<name>`、字面量——**不允许函数调用**，所以它不是脚本。

## 8. patterns —— 牌型识别

只有"出牌比大小"类玩法需要（`beats` 非空时必填）。

```jsonc
{ "id": "single", "match": { "same": 1 } }
{ "id": "pair",   "match": { "same": 2 } }
{ "id": "triple", "match": { "same": 3 } }
{ "id": "straight", "match": { "run": { "min": 5, "step": 1, "same_suit": false, "exclude": ["2","joker"] } } }
{ "id": "bomb",   "match": { "same": 4 }, "trump": true }
{ "id": "rocket", "match": { "exact": ["joker_small","joker_big"] }, "trump": true }
```

`match` 组合子：`same(n)`（同点数 n 张）、`run{min,step,...}`（连续）、`exact[ids]`（指定牌）、`with_kicker{n,m}`（n 带 m，斗地主三带）。识别结果带 `key`（比较用的主键，如最大点数）和 `len`。

## 9. beats —— 偏序与跟牌

```jsonc
"beats": {
  "follow": "same_pattern_key_higher",   // 跟牌合法性：同型且主键更大
  "cross": "trump_only",                 // 跨型：只有 trump 能压
  "first": "any",                        // 首家：任意合法牌型
  "pass": { "allowed": true, "reset_on_all_pass": true }
}
```

UNO 不填 `beats`，改用 `follow: "match_color_or_value"`（跟色或跟数），此时 `patterns` 只需 `single`/`group` 两种。

## 10. effects —— 效果

效果是 `actions` 里的数组元素，固定 op 集合：

| op | 参数 | 语义 |
|---|---|---|
| `move` | `from,to,count,select` | 牌移动（select: `chosen`/`top`/`random`） |
| `draw` | `seat,count` | 摸牌（UNO 罚摸） |
| `discard` | `from,count` | 弃牌 |
| `skip` | `seat` | 跳过某座位 |
| `reverse` | — | 反向出牌顺序 |
| `set` | `path,value` | 写状态（如 `field.current_suit`） |
| `incr` | `path,by` | 计数（如票数） |
| `eliminate` | `seat` | 淘汰（卧底投票） |
| `reveal` | `seat,what` | 揭示（卧底出局亮词） |
| `score` | `seat,delta` | 记分 |
| `end` | `winner` | 立即结束（`winner`: `last_alive`/`empty_hand`/`side`） |

## 11. visibility —— 投影

```jsonc
"visibility": {
  "self": "full",
  "others": { "count": true, "attrs": ["word"], "reveal_when": "eliminated" },
  "table": { "tally": true, "phase": true }
}
```

这是硬约束：房主广播给每个座位的必须是投影后的视图，不能把全部词一起发出去。引擎的 `view(seat)` 只能读本座位的 `hand` 内容，其他人只给 `count`。

## 12. win —— 胜负条件

按顺序求值，先命中先结束：

```jsonc
"win": [
  { "id": "all_undercover_out", "when": { "alive_side": { "side": "undercover", "count": 0 } }, "winner": "civilian" },
  { "id": "undercover_majority", "when": { "side_parity": true }, "winner": "undercover" },
  { "id": "rounds_out", "when": { "rounds": { "gte": 4 } }, "winner": "civilian" }
]
```

## 13. 随机与公平

种子 = `sha256(seed || config_hash || match_id)`，`seed_commit` 在开局时广播给所有座位，局后可复核"牌是不是真洗过"。配置里任何 `random` 都从这条流里取，不允许 `Math.random` 之类。`config_hash` 已进现有 `seed_commit`，格式升级后哈希算法不变（`canonical_json` + sha256）。

## 14. 静态校验清单

加载时逐项检查，任何一条不过就拒绝加载并回落到内置版：

1. `schema == 2`，`id` / `name` / `players.min≤default≤max` 合法。
2. `attributes` 白名单外的属性名 → 拒。
3. `cards.pool` 非空；`shape=variants` 时每张 `faces ≥ 2`。
4. 牌总数 ≥ `players.max × deal 每人张数` + `leave` 张数（不够发是最常见的配置事故）。
5. 所有 `zone` 引用存在；`owner=seat` 的区不能被 `table` 动作写。
6. `phases[].open` 引用的 action 存在，且 action 的 `phase` 反过来对得上。
7. 至少一个 `win` 条件；每条路径到 `end` 或带 `max_rounds`（防死循环）。
8. `beats` 非空时：`patterns` 至少 2 种，`beats.order` 里的 id 都在 `patterns` 中，至少一个 `trump`。
9. `effects` / `pred` 的 op 在固定集合内，未知 op → 拒（不忽略）。
10. `presets[].overrides` 的点路径能落到真实字段。

## 15. 三份实例的可表达性结论

| 玩法 | 关键点 | 落在哪 |
|---|---|---|
| 谁是卧底 | 词对是"一人一张两面的牌" | `cards.shape=variants` + `assign_face` |
| | 描述按顺序逐人 | `phase.kind=speak` + `open:[speak_turn]` + `repeat.over=alive` |
| | 一票定生死、平票重投一次 | `actions[vote].once=true` + `phases.revote` |
| | 出局亮词 | `effects.reveal` + `visibility.others.reveal_when` |
| 斗地主 | 底牌 3 张、地主多 3 张 | `deal.leave` + `effects.move` |
| | 顺子/连对/飞机/炸弹 | `patterns[].match.run` / `same` / `with_kicker` / `trump` |
| | 抢地主/加倍是限时动作 | `actions[bid].who=current` + `phase.sec=20` + `timeout=skip` |
| | 春天/倍数结算 | `win[]` + `effects.score` |
| UNO | 跟色跟数 | `beats.follow=match_color_or_value` |
| | +2 / 反转 / 跳过 / 变色 | `effects.draw/skip/reverse/set` |
| | 喊 UNO 的 3 秒打断窗口 | `actions[call_uno]` 挂在 `play` 阶段，`limits.per_phase=1` |
| | 无牌可出摸一张 | `actions[draw_one].check` + `effects.draw` |

缺口（格式已预留，引擎待实现）：斗地主的"跟牌必须同张数且同型"需要 `beats.follow` 读 `len`；UNO 的"变色后下一家跟新色"依赖 `set field.current_suit` 参与 `match_color_or_value` 求值。这两条是二期引擎实现的重点，格式层面不需要再改。

## 16. 落地状态（v2 第一步，2026-12-11）

已接通、且被测试钉住的部分：

| 项 | 现状 |
|---|---|
| 词库 | 从 `cards.pool[].faces` 取词，146 组进二进制；v1 的 `params.words` 只作兜底 |
| 角色分配 | `roles.{undercover,blank}.by_players` 给表：3–5 人 1 卧底、6–8 人 2 卧底；白板全 0 |
| 洗牌发牌 | 座位洗牌 + 按位置填角色（`assign_roles`），第 0 面平民、第 1 面卧底 |
| 轮次上限 | `phases[].repeat.max_rounds`（6）——改成 2，测试里同一局面立刻在第 2 轮判平民赢 |
| 平票策略 | 投票阶段 `tie: revote_once` / `none`，由有没有 `revote` 阶段决定 |
| 胜负 | `win[]` 顺序求值，支持 `alive_side` / `side_parity` / `rounds`；都不命中才回落到默认逻辑 |

对应代码：`src/engine.rs`（`config_for` / `role_counts` / `assign_roles` / `word_pair` / `max_rounds` / `tie_policy` / `judge` / `RuleBook`），`deduction.rs` 里删掉了这些硬编码，改成调 `RuleBook`。

**还留在代码里的**：阶段流转（`Phase` 枚举的 Reveal→Speak→Vote→Settle）仍是内核状态机，配置只改其参数与出口，不改形状。这样做是为了不动线上协议——`DeductionView` 的 JSON 形状被 iOS 端和 `da_ffi.h` 依赖，换状态机等于换协议。

**下一步**（按顺序）：

1. 把 `phases/actions/effects` 的解释器接上，让阶段流转本身也由配置生成（届时 `Phase` 枚举退化成 `phase_id` 字符串，视图加一层映射保持 JSON 不变）。
2. 出牌类引擎：`patterns` 识别 + `beats` 偏序 + 效果栈（斗地主/UNO 的配置已经能通过静态校验，就差执行）。
3. 远端下发：`playcards/` 打包成静态文件，客户端按 `ETag` 拉取 + sha256 校验 + 本地缓存 + 版本回滚。

## 17. 修订：发牌是统一的，"出牌"只是动作之一

上一版把隐藏信息类写成"不发明牌、只发私密信息"，这是错的。**卧底也有牌**——每人一张词卡，只是拿到手不往外打，翻给自己看一眼就完事。德州扑克同理：每人 2 张底牌，整局都不"出"，只在河牌后比大小。

所以格式里不再区分"有牌的玩法"和"没牌的玩法"，统一成：

1. **所有玩法都发牌**：`deal` 把牌放进 `hand`（`owner=seat`、`visibility=self`）。卧底的词即 `faces[0]/faces[1]`，德扑的两张即两张普通牌。
2. **看牌是一个动作**：新增 `peek` 效果（`{op:"peek", seat:"self", zone:"hand", count:1}`）。卧底的"看词"阶段就是 `open:["peek"]`；德扑开局也是 `peek` 翻两张底牌。
3. **出牌与否由动作集决定**：斗地主/UNO 的阶段里有 `play_cards`，卧底的阶段里只有 `peek` / `speak_turn` / `vote`，德扑的阶段里是 `fold/check/call/raise`。同一套 `phases + actions`，差别只在开放哪些动作。
4. **牌的去向都是 zone**：出牌是 `hand → discard`，德扑比牌是 `hand + community → 结算`（读，不移动），弃牌是 `hand → muck`。

德州扑克带来的新原语（已验证可表达，执行引擎待实现）：

| 需求 | 原语 |
|---|---|
| 底牌私密、公共牌公开 | `zones.hand(seat/self)` + `zones.community(table/public)` |
| 翻牌 3 张、转牌 1、河牌 1 | `effects.draw{ from:"deck", to:"community", count:3/1 }` 挂在对应阶段 |
| 跟注/加注动筹码 | `effects.transfer{ from:"stack@self", to:"pot", amount:"field.to_call" }`，动作 `target:"amount"` |
| 弃牌退出本局 | `effects.fold` + `effects.eliminate` |
| 轮到我、底池不够大时不能跟 | 谓词 `{"cmp":{"lhs":"field.to_call","op":"gt","rhs":0}}` |
| 7 选 5 的最优牌力 | `patterns[].match.hand_class` + `beats.compare:"best_of_7"`，九档顺序（高牌→同花顺） |

德扑的 `beats.follow = "none"`：它不比"能否压上家"，只在自己打完后比牌——这跟斗地主的 `same_pattern_key_higher` 是同一字段的两个取值，引擎按取值分派。

配置移到服务端后，`playcards/` 现在是四份实例：卧底（隐藏信息 + 投票）、斗地主（出牌 + 比大小）、UNO（出牌 + 跟色跟数）、德扑（不发牌出去 + 比牌）。四份都能通过静态校验，共 44 条测试全绿。

## 18. 积分的合规边界

结论：**本局记分没有风险，跨局账户积分有风险，能变成钱或有价物的积分是红线。**

| 形态 | 例子 | 风险 |
|---|---|---|
| 本局分数 | 打完一局显示「平民 3 : 卧底 1」，散桌即清空 | 无。等同桌游记分纸 |
| 历史战绩 | 打了几局、胜率、最长连胜 | 低。只读统计，不可交易、不可购买、不可兑换 |
| 账户积分 + 排行 | 全服积分榜、赛季榜 | 中。容易被认定为"游戏服务"，且中国区可能要求版号 |
| 可购买 / 可兑换 | 充值积分、积分换皮肤/会员 | 高。必须走 App Store 内购（3.1.1），一次性虚拟道具还受国内虚拟货币规定约束 |
| 积分可换现金/实物 | 积分提现、换礼品卡 | 红线。直接触发涉赌与支付合规 |

审核真正看的不是"有没有积分"，而是三件事的组合：**能不能下注赢走别人的积分** + **积分能不能变成有价值的东西** + **平台有没有抽成**。三者同时成立就是赌博；只满足第一条是"竞技游戏"，只满足第二条是"虚拟货币"，两条都不满足就是记分板。

落到这款 App 的做法：

1. **积分只活在单局内**。`effects.score` 只在 match 状态里累加，结算页展示，`back_to_lobby` 时清零。不进账户、不上传、不落库。
2. **叫"分数"，不叫"积分/金币/钻石/筹码"**。后四个词在审核眼里是虚拟货币的强信号；界面文案和商店描述都避开。
3. **输赢不做转移**。只记"谁赢了几局"，不做"输家扣分给赢家"——积分转移是判定赌博的关键动作。
4. **不做兑换、不做充值**。哪怕只换一个表情包，也会把"分数"变成"有价物"。
5. **历史战绩可以做，但只读**：局数、胜率、最长连胜，不给任何消耗/交易入口。
6. **不做全服榜**。真要做，就是"本机历史最佳"这种本地记录。

配置层不需要新原语：`win[]` 已经能表达"哪边赢"，`effects.score` 记分，`score` 的目标限定为座位而非账户——这条我会在引擎实现时用校验钉死（`score` 只能写 `seat@match`，写入失败即拒载）。

## 19. 房间分数（credits）的配置方式

规则按你说的定：**开房时设一个总额 → 开局平分给每个座位 → 每局按配置结算转移 → 关闭房间清空**。分数只在房间内存活，不落盘、不进账户。

### 19.1 配置结构

```jsonc
"scoring": {
  "wallet": {
    "scope": "match",
    "init": { "from": "room.credits", "split": "even", "remainder": "host" }
  },
  "stake": 10,                                  // 基础分，公式里的 stake
  "settle": [
    { "on_win": "undercover",
      "pay": { "from": "losing_side", "to": "winning_side",
               "amount": "stake", "divide": "even", "remainder": "first" } },
    { "on_tie": "refund" }
  ],
  "clamp": { "min": 0 },                        // 不允许透支
  "lifecycle": { "lobby_return": "keep", "room_close": "clear" }
}
```

字段含义：

| 字段 | 取值 | 说明 |
|---|---|---|
| `wallet.init.from` | `room.credits` | 一期只支持从房间总额分 |
| `wallet.init.split` | `even` / `winner_takes_all` | 平分 / 首局赢家通吃 |
| `wallet.init.remainder` | `host` / `first` | 除不尽的余数给房主还是第 0 座 |
| `stake` | 正整数 | 基础分，房主开房时用它算默认总额（`stake × 人数 × 局数`） |
| `settle[].on_win` | `undercover` / `civilian` / `landlord` / `farmer` / `first_out` / `pot` | 命中的胜负结果 |
| `settle[].on_tie` | `refund` / `split` | 平局退分 / 均分 |
| `pay.amount` | 公式白名单，见下 | 每个输家付多少 |
| `pay.divide` | `even` / `winner_takes_all` | 收到的总分怎么分给赢家 |
| `clamp.min` | `0` | 分数下限，付不起就付到 0，不透支 |
| `lifecycle.lobby_return` | `keep` / `reset` | 再来一局是否保留分数 |
| `lifecycle.room_close` | `clear` | **必须 clear**，校验器会拒掉 keep |

### 19.2 金额公式（白名单，四选一）

| 公式 | 含义 | 用在哪 |
|---|---|---|
| `stake` | 固定基础分 | 谁是卧底：每局赢方每人从每个输家收 10 |
| `stake*multiplier` | 基础分 × 倍数 | 斗地主：叫分/炸弹把倍数抬起来，结算按倍数 |
| `stake*hand_points` | 基础分 × 剩余手牌点数 | UNO：剩 7 张就是赔 7 份 |
| `pot` | 底池全额 | 德扑：直接分池 |

公式是白名单，配置里写 `stake^2` 或 `sqrt(stake)` 一律拒载——不会变成可执行的表达式。

### 19.3 四份实例的结算口径

- **谁是卧底**：`stake 10`。卧底赢 → 每个平民付 10，收到 40 全给卧底；平民赢 → 卧底付 10，4 个平民各得 2（余 2 给第一人）。5 人房 500 分开局 → 每人 100，一局后 140 / 90 / 90 / 90 / 90，总分恒为 500。
- **斗地主**：`stake 10 × 倍数`。地主赢 → 两个农民各付 `10×倍`；农民赢 → 地主付 `10×倍`，两农民均分。
- **UNO**：`stake 5 × 剩余手牌点数`。先出完的人收全部；剩多少张就赔多少份。
- **德扑**：`pot`。弃牌的人不参与分池，活到最后或比牌最大者分池。

### 19.4 守恒与不透支（已实现并测过）

- `settle` **零和**：所有座位分数变化求和恒为 0（测试断言）。
- **不透支**：某座位只剩 5 分、应付 10 分，就只付 5 分，池子相应变小；赢家分到的就少。绝不出现负分。
- 房间关闭 → 整份钱包丢弃；「再来一局」→ 分数带进下一局（`lobby_return: keep`）。

### 19.5 房间层与界面（已落地）

1. `Room.credits: Vec<i64>`：`start()` 按 `ScoreBook::init` 平分填满，空座位补 0；`back_to_lobby()` 按 `lobby_return` 决定保留或清空；散桌/关闭直接丢弃。
2. `Room.set_room_total(total)`：`0` = 按玩法默认（`stake × 人数 × 3`），`> 0` = 房主指定总额，`< 0` = 这一局不计分（`credits` 保持空，界面也不显示分数列）。总额仍只在开局那一刻参与分池，改它不影响已在进行的牌局。
3. 视图 JSON 顶层加 `credits: [i64]`；房主 `snapshot` 额外带 `credits` / `room_total` / `last_deltas: [{seat, delta}]`；结算 `settled_view` / `outcome` 带 `credits` 与 `deltas`。
4. FFI：新增 `da_game_host_set_credits(DaGameHost*, int64_t)`，`HostCmd::Credits` 进房间线程，ABI 提到 19。
5. iOS：大厅房主多一行「分数池」菜单（默认 / 每人 50 / 每人 100 / 这局不计分），座位卡名字下方用金色数字显示余额，结算页在人数摘要下面加一行「我 +40 · 座位 2 -20」的增减摘要。
6. 口径仍是"只活在房间内"：无账户、无充值、无兑换、无跨局存档；分数随散桌消失。

### 19.6 测试

`cargo test -p da-game` 共 **51** 条（25 lib / 9 deduction / 3 net / 14 schema_v2），其中 5 条覆盖分数：平分含余数给房主、默认池 = `stake × 人数 × 3`、零和守恒、触底不透支、`set_room_total(-1)` 关掉计分。`cargo test -p da-ffi --no-default-features` 3 条（含 C ABI 全链路一局）仍全绿。

## 20. 配置下发与回滚（2026-12-11）

实现在 `core/crates/da-game/src/config_store.rs`，职责边界：**Rust 不联网**。下载交给壳子（iOS `URLSession`，桌面走现有传输层），Rust 只回答"这份字节能不能信、能不能用、当前该用哪一份"。

**清单** `index.json`（`MANIFEST_SCHEMA = 1`）

```json
{ "schema": 1, "rev": 12, "items": [
  { "id": "undercover", "name": "谁是卧底", "sha256": "<64 位小写 hex>",
    "url": "undercover.json", "min_abi": 20, "revoked": false }
]}
```

- `schema` 不认识就整份拒绝；`sha256` 必须 64 位，不做前缀匹配。
- `min_abi`：低于当前 ABI 的条目在 `usable(abi)` 里就被过滤，老 App 不会拿到读不懂的格式。
- `revoked: true`：远程下架，拉到也不装，本地已有的下次 `effective()` 仍会用它——真要作废需要配合 `sweep` 或版本号下发一份空内容。

**安装顺序**（任何一步失败都不动 `current`）

1. `revoked` / `min_abi` 门槛；
2. `sha256(bytes)` 与清单比对（只防损坏和截断，不做签名——熟人局不需要）；
3. `V2Config::parse`（含 §2–§15 全套静态校验）+ 配置内 `id` 必须与清单一致；
4. 正文以 `<sha256>.json` 原子落盘（临时文件 + rename）；
5. 旧的 `current` 挤到 `prev`，再写新的 `current`。

**目录**

```text
root/<id>/<sha256>.json
root/<id>/current     {"sha256":"…","rev":12,"name":"谁是卧底"}
root/<id>/prev        上一份，供回滚
```

**语义**

- `effective(id)`：缓存优先，读不到/校验坏了自动回落内置 `schema_v2::BUILTIN`，并顺手删掉坏指针；`effective_source(id)` 返回 `cache` / `builtin` 供界面显示。
- `rollback(id)`：只退一步，退完清掉 `prev`，连按两次不会在两版之间来回跳。
- `sweep(id)`：只保留 `current` + `prev` 两份正文。
- 重复安装同一份内容：直接返回，不把 `current` 挤进 `prev`。

**测试**（`tests/config_store.rs`，7 条）：正常安装并从缓存生效、重复安装、哈希不匹配不动现状、非法配置被拒且旧版存活、回滚一次成功第二次返回 false、ABI 门槛与下架跳过、sweep 只留两份、清单解析的短哈希/未知 schema/过滤规则。

## 21. `intro`：配置里带一份给人看的玩法说明（2026-12-11）

规则引擎能从配置里推出每一步该判什么，但桌边的人需要一个"怎么玩"。所以 `intro` 和 `rules` 并列，属于配置的第一类字段，不是注释。

```jsonc
"intro": {
  "one_line": "一句话说清这是什么局",   // 必填，非空；大厅里折叠着只显示这一行
  "steps": ["发牌后每人看自己的词", "..."], // 必填，非空且每条非空；按顺序编号显示
  "tips":  ["别把词说太具体", "..."]        // 可选；带感叹号图标显示
}
```

约束与取舍：

1. **只做"给人看"**。引擎不读 `intro`，判胜负永远只看 `rules`/`effects`，所以文案写错不会改变玩法，只会误导人。
2. **`one_line` 和 `steps` 强制非空**，静态校验直接拒。一个没有步骤说明的玩法，桌边没人知道下一步干什么，等于不能玩。
3. **长度控制在手机上不滚也能读**：`one_line` ≤ 30 字，`steps` 4～6 条、每条 ≤ 40 字，`tips` 至多 3 条。四份内置配置都按这个尺度写。
4. **说明随房间走**。房主选完玩法，`Msg::Lobby.game` 里带的就是 `{id,name,subtitle,min,max,playable,intro}`，所有人的手机看到的是同一份。不额外做"规则页"入口，避免出现版本不一致的第二份文案。

对应内核改动：`schema_v2::Intro` + `V2Config.intro` + 校验；`engine::intro_of(id)`；`Room::game_info()` 输出给下发用；FFI `da_game_games`（带 `intro`/`playable`）+ `da_game_host_select_game` + `da_game_host_load_games`。

**来源只有一处：配置目录。** 界面不暴露清单地址，只显示最近更新时间与版本（正文哈希前 8 位）；没有开机自动检查，只有手动刷新，缓存永久有效直到下次刷新。

 `da_game_games` 列的就是 `ConfigStore::list()` 扫出来的已安装玩法，`ConfigStore::effective()` 也不再回落内置样例。包里不带任何玩法正文，代码里的四份 v2 只是测试素材。没装过配置 → 列表为空、房主大厅出「还没有下载任何玩法」提示、`start()` 返回"还没有玩法配置"。

## 22. `show`：上不上桌由清单说（2026-12-11，已从正文挪到 index.json）

```jsonc
// index.json 的条目里
{ "id": "doudizhu", "show": false, ... }
```

`show` 是"要不要摆出来"的运营决定，不是玩法内容，所以放在清单里：改可见性只要动这一行，不用改正文、不用重算 sha256、客户端也不用重下 30KB。

优先级：**清单写了就按清单**；清单没写（字段缺省）才退回正文自己的 `show`（正文里留这个字段只是给作者一个默认值，不影响运营切换）。装的时候算出的最终值写进 `<id>/current` 指针的 `show`，`ConfigStore::list()` 只返回 `show: true` 的，所以大厅列表和"能选哪些"是同一个来源。

用途正是现在这一批没做完的玩法：斗地主 / UNO / 德扑的内核还没写，但配置要能下发、能被静态校验、能在后续版本直接切上来。设 `show:false` 之后它们仍然会被下载安装（`ConfigStore` 照常校验），只是不进列表——桌边的人看不到，也就不会点到"开发中"。

FFI 的 `da_game_config_install` 多了一个 `show` 参数（1 / 0 / -1 表示听正文）；正文没变但可见性变了时，只改指针、不重写正文，也不会把 `current` 挤进 `prev`。ABI 因此升到 21。

和 `playable` 的区别：`playable` 是内核有没有执行器（App 说了算，跟着版本走）；`show` 是运营要不要摆出来（配置说了算，改一下清单就能换）。一期只有卧底是 `show:true`。

## 23. 分数池改成"开房时定"（2026-12-11）

`Room::room_total` 默认从 `0（按 stake 推算）` 改成 `-1（不计分）`：没设就没有分数池，`credits` 为空，座位卡不显示余额，结算不显示增减。设了总额才均分、才按 `scoring` 结算。

开房仍然是一步（点「开一间房」直接进大厅），总额在大厅里填：房主那一行是个输入框（留空=不计分），改一下立刻写进房间；客人看到的是只读一行（`分数池 · 共 300（每人约 100）` 或 `这局不计分`），因为总额已经定了，局中改总额会让已经结算过的分数对不上。

保留的口径：`set_room_total(0)` 仍表示"按玩法默认（stake × 人数 × 3）"，只在代码里用，界面上不再出现这个选项。

## 24. 二进制里不再带玩法（2026-12-11）

到此为止，App 包里**一份配置都没有**了：

- 删掉 `schema_v2::BUILTIN`（四份 v2 样例）和 `lib.rs` 的 `BUILTIN` / `builtin_configs()` / `load_builtins()`；
- `Room::new` 不再用 `sample_games()` 兜底，玩法表只由 `ConfigStore` 的 `list()` 灌进来；
- `Room` 的"房主配置"不在包里，而是**从已下载的 v2 卧底配置派生**：`GameConfig::from_v2()` 把 `cards.pool` 的两个 face 变成词对、`roles.*.by_players` 变成卧底/白板人数、`phases` 变成阶段秒数、`RuleBook` 变成 `deduction_rules`；
- 一款都没装时 `da_game_host_new` 用 `GameConfig::stub()` 开一个空房（只有 id/人数区间，没有词表），大厅显示「还没有下载任何玩法」，开局被挡住；
- 仓库里的 v1 正文 `configs/undercover.json` 已删除；四份 v2 正文与 `index.json` 一起放在仓库根的 `playcards/`（唯一发布源），测试用 `da_game::fixtures` 现读磁盘，不参与编译。

副作用：房间 hash（`hash8`）从"v1 正文哈希"变成"派生后的 v1 哈希"，客户端不校验这个值，只有测试断言长度，无协议影响。

## 25. Room 两条执行线（2026-12-11）

`Room` 按所选玩法分流，不看玩法名，只看配置形状：

| 条件 | 执行器 |
| --- | --- |
| `patterns` 为空且 id 与房主配置一致 | v1 卧底内核（`DeductionState`） |
| `patterns` 非空、动作 ⊆ `bid / play_cards / pass_turn` | 表引擎 `Table`（schema v2 解释器） |
| 其余（UNO / 德扑） | 开不了局，返回"还没做完" |

出牌类的房间行为：开局发牌（地主 20 张）、`action` 收 `{"act":"play_cards","cards":[…]}`、`tick` 到点替当前人过牌、结算按 `stake × multiplier` 由赢家向其余人收分。协议仍是 `Msg::State { view }`，iOS 无需改帧格式。

进 App 的最后一公里是牌桌页——在它做完之前，线上清单里 `doudizhu.show` 保持 `false`。
