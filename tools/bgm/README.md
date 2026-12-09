# bgm —— 程序化背景音乐引擎（Python 版）

把 `reference/dora-ssr` 里那套 Rust 引擎的核心算法（乐理编排 → 内置合成器 → 混音 → 响度归一 → 写盘）独立移植成**纯标准库**的 Python 包，不依赖 Dora SSR、不强制依赖 numpy（采样模式可选加速），也不需要系统里装 fluidsynth。

- 入口：`generate(definition)`
- 命令行：`python3 -m bgm --style jazz_hop --duration 24 --out ../../outputs/x.wav`
- 规模：12 个 `.py`、约 2200 行（含 SoundFont 采样）；无第三方依赖（Python ≥ 3.9；转 ogg 时才需要 `ffmpeg`）

---

## 1. 快速开始

```bash
cd ours/python

# 默认参数快速出一条
python3 -m bgm

# 指定风格/调性/时长，并额外转 ogg
python3 -m bgm --style jazz_hop --seed 2407 --duration 24 \
    --tempo 88 --key D --mode dorian \
    --progression ii,V,I,vi --structure A,A,B,A \
    --lead guitar --bass sub --harmony piano --drums lofi \
    --intensity 0.84 --rhythm-complexity 0.82 --drum-gain 2 \
    --reverb 0.14 --delay 0.08 --volume 0.72 \
    --out ../../outputs/jazz_hop_night_walk.wav --ogg
```

`--out` 的相对路径以**当前工作目录**为准，默认 `../../outputs/bgm.wav`（即在 `ours/python` 下执行时落到项目根的 `outputs/`）。

产物：`..wav` 一定生成；加 `--ogg` 时再额外转一份同名 `.ogg`（编码器见第 6 节）。

---

## 2. Python API

```python
import sys
sys.path.insert(0, "ours/python")
from bgm import generate

stat = generate({
    "output": "outputs/demo.wav",                 # 必填
    "composition": {
        "style": "jazz_hop",                      # 7 种风格 + random
        "seed": 2407,                             # 同 seed 必得同一份音频
        "duration": 24,                           # 秒，会量化到整小节（最小 4s）
        "tempo": 88, "key": "D", "mode": "dorian",
        "progression": ["ii", "V", "I", "vi"],
        "structure": ["A", "A", "B", "A"],
    },
    "arrangement": {
        "intensity": 0.84, "barsPerSection": 2,
        "melodyComplexity": 0.5, "rhythmComplexity": 0.82,
        "variation": 0.35, "drumGain": 2,
    },
    "instruments": {"lead": "guitar", "bass": "sub",
                    "harmony": "piano", "drums": "lofi"},
    "effects": {"volume": 0.72, "reverb": 0.14, "delay": 0.08},
}, sr=44100, ogg=True)

print(stat["files"], stat["duration"], stat["lufs"], stat["elapsed"])
```

- `score` 与 `composition` 二选一；`score` 用来做非音乐型音效（UI 确认音、打击音），结构见 `bgm/score.py`。
- 返回 `dict`：`success / files / duration / sample_rate / lufs / peak / gain / clipping / elapsed / describe`。
- 非法参数一律抛 `ValueError`，不做静默兜底（与 Rust 侧校验对齐）。

### 参数速查

| 字段 | 取值 | 说明 |
|---|---|---|
| `style` | `chiptune` `adventure` `calm` `tense` `victory` `hiphop` `jazz_hop` `random` | `chiptune` 在 Dora 里没有独立分支，落兜底表（138 BPM / major / square），这里保持一致 |
| `mode` | `auto` `major` `minor` `pentatonic` `harmonic_minor` `dorian` `phrygian` `chromatic` | `auto` 取风格默认调式 |
| `progression` | 罗马数字列表，如 `ii,V,I,vi` | 省略则用风格内置进行 |
| `structure` | `A,A,B,A` | 段落序列，`variation` 决定 A/B 的差异强度 |
| `instruments.lead/bass/harmony` | `square` `pulse` `saw` `triangle` `sine` `organ` `piano` `bell` `pluck` `fm` `pad` `sub` `guitar` `strings` | 14 种内置波形/合成音色 |
| `instruments.drums` | `acoustic` `electronic` `lofi` `brush` | 4 套鼓组，软压缩参数不同 |
| `effects` | `volume` `reverb` `delay` `chorus` `lowPass` `distortion` `bitCrush` `stereo` | 顺序固定：delay → reverb → lowPass → distortion → bitCrush |

---

## 3. 模块地图

| 文件 | 职责 | 对应 Rust |
|---|---|---|
| `__init__.py` | `generate()` 总入口：音色库挂载、合成、混音、归一、写盘、ogg 转码、stats | — |
| `definition.py` | 参数校验、默认值、seed 派生、LCG 随机数 | `engine.rs` 的 `MusicDefinition` 解析 |
| `styles.py` | 7 种风格的硬编码参数表（BPM/调式/和弦/各轨音量/swing…） | `style_config` 区段 |
| `theory.py` | 音阶、罗马数字级数、音名换算 | 乐理工具函数 |
| `compose.py` | 和弦推进、旋律/贝斯/和声/鼓组编排、swing、力度 | `build_procedural_song` 主路径 |
| `synth.py` | 14 种波形、钢琴泛音模型、包络、鼓组与鼓 bus 压缩 | `builtin.rs` |
| `render.py` | 轨道叠加、pan/chorus、效果链、母带、RMS 近似 LUFS、WAV/Ogg 写出 | `render_song` / `Dsp` / `normalize_rendered_wavs` |
| `score.py` | `score` 模式（显式音符/音效） | `RenderScore` 分支 |
| `soundfont.py` | `.sf2/.sf3` 解析、预设/乐器/采样三层表、sf3 解码与缓存 | `soundfont.rs` + rustysynth 的音色库层 |
| `sampler.py` | 区合并与 key/vel 命中、包络、循环、音高换算、按预设渲轨 | rustysynth 的采样渲染 |
| `cli.py` / `__main__.py` | 命令行封装 | — |

---

## 4. 与 Dora（Rust）实现的对齐情况

| 项 | 状态 |
|---|---|
| 7 种风格参数、和弦进行读法、swing 值 | 逐值照抄（tense = i–VI–VII–v、hiphop = i–VI–iv–v、jazz_hop = ii–V–i–VI） |
| 鼓组 16 步权重表、鼓 bus 软压缩、kick/snare 权重 | 照抄；实测 `lofi(0.4, 0.83) = 0.25305305`，Rust 单测断言 `0.25305304` |
| 钢琴泛音权重 / decay | 照抄；`w1..w4 ≈ 0.54776512 / 0.26222612 / 0.13391762 / 0.05609115`，`decay 3.075`，与 Rust 断言一致 |
| seed 派生公式与 LCG | 照抄：`seed + hash*131 + bar*104729 + floor(variation*10000)*8191`；`state = state*16807 % 2147483647` |
| swing 作用范围 | 只作用于鼓轨（与 Dora 生产路径 `build_procedural_song` 一致，旋律/贝斯/琶音不带 swing） |
| chorus | 只作用于内置轨，0.35 Hz 正弦，幅度 `chorus*0.16`，melody 正向 / harmony 反向 |
| 响度归一 | **近似**：RMS dBFS + 4 dB 经验偏移当作 LUFS，目标 -14 LUFS、真峰上限 -1 dBTP；不做 K 加权 |
| SoundFont 音源 | **已移植**：自研 `.sf2/.sf3` 解析 + 采样播放器，287 个 GM 预设可直用，见第 5 节 |
| `build_procedural_song_modern()` | 上游本身是 `#[allow(dead_code)]` 未走主路径，故不移植 |

---

## 5. SoundFont 音源（GeneralUser GS 那条线）

除了 14 种内置波形，还可以直接吃 `.sf2/.sf3` 音色库，用**真采样**乐器出音乐——这是 Dora 博客里「Night Walk」那种质感的来源。

```bash
# ① 显式指定预设（bank:program）
python3 -m bgm --style jazz_hop --duration 24 --key D --mode dorian \
    --lead 0:24 --bass 0:38 --harmony 0:0 --drums 128:32 \
    --soundfont /Users/rongweiwei/code/Dora-SSR/Assets/Audio/GeneralUserGS.sf3 \
    --out ../../outputs/x.wav --ogg

# ② 沿用内置音色名，自动按 GM program 映射（推荐，参数不用改）
python3 -m bgm --gm --lead guitar --bass sub --harmony piano --drums lofi \
    --soundfont .../GeneralUserGS.sf3 --out ../../outputs/y.wav

# ③ 浏览音色库
python3 -m bgm --soundfont .../GeneralUserGS.sf3 --presets piano
```

API 侧等价写法：

```python
generate({
    "output": "out.wav",
    "synth": {"file": "/path/GeneralUserGS.sf3"},   # 或 generate(..., soundfont=...)
    "composition": {...},
    "instruments": {
        "lead": {"bank": 0, "program": 24},          # 吉他
        "drums": {"bank": 128, "program": 32},       # 打击乐 bank 128–255
    },
}, sr=44100)
```

### 内置音色 → GM program（`synth.gm = true` / `--gm`）

| 内置 | GM | 内置 | GM |
|---|---|---|---|
| square / pulse / triangle / sine | 80 | piano | 0 |
| saw | 81 | bell | 14 |
| organ | 16 | pluck | 45 |
| fm | 5 | pad | 88 |
| sub | 38 | guitar | 24 |
| strings | 48 | drums（acoustic/electronic/lofi/brush） | 128:0 / 128:24 / 128:26 / 128:40 |

### 音色库

- **`.sf2`**：`smpl` 里是 16-bit PCM，直接切片，无需任何外部程序。
- **`.sf3`**：采样是逐样本 Ogg Vorbis，需要系统 `ffmpeg` 解码；首次加载约 25s，之后走缓存（`~/.cache/bgm/sf3-*.pcm`，本机实测约 31MB），二次加载 < 0.2s。
- Dora 自带的 `GeneralUserGS.sf3`：287 个预设 / 920 个采样，覆盖 GM 全表（含 11 套打击乐）。

### 实现范围（`soundfont.py` + `sampler.py`）

已支持：预设/乐器/采样三层 bag-gen 结构、keyRange / velRange、`overridingRootKey`、coarse/fine tune、`sampleModes`（单次 / 循环）、`initialAttenuation`、`pan`、音量包络（delay/attack/hold/decay/sustain/release，timecents 换算）。

未实现（与 rustysynth 的差距）：调制器（modulator）、滤波器、采样起始偏移、SoundFont 内部 chorus/reverb 发送量、exclusive class。

> Dora 用 rustysynth 走 MIDI 事件流 + 内部状态机；这里是「按音符直接算采样位置」，音高/包络一致，但不逐样本相同。采样轨不做 chorus 调制，pan 用 cos/sin 等功率（与 `engine.rs` 的 3723-3731 一致）。

### 性能

采样模式下用 numpy 做向量化（缺失时自动退回逐样本循环）：

- 24.5s / 4 轨 / 44100 Hz：**约 1.0–1.2s**（含音色库加载，缓存命中）
- 内置波形模式 3.5s → 采样模式反而更快，因为 numpy 替代了 Python 内层循环

---

## 6. 已验证的行为

- 7 种风格全部可出音频，无异常。
- 同 `seed` 两次生成的文件 MD5 完全一致（确定性）。
- 非法参数（越界 duration/tempo、未知风格乐器、`score` 与 `composition` 同时给）均抛 `ValueError`。
- 单声道（`stereo=False`）、`score` 模式鼓轨、swing 只作用于鼓轨，均已单独验证。
- 性能（44100 Hz，本机 Python 3.9.6）：编排 < 0.01s，合成 4 轨约 1.3s/16s，混音+效果约 1.7s/16s；一首 24s 的 jazz_hop 端到端约 3.5s。

---

## 7. 已知限制

1. **`.sf3` 需要 ffmpeg**。采样是 Ogg Vorbis，本机解码靠外部 ffmpeg；没有 ffmpeg 时只能读未压缩的 `.sf2`。解码结果缓存在 `~/.cache/bgm/`，换机器/删缓存后首次要重建（约 25s）。
2. **LUFS 是近似值**。用 RMS + 经验偏移代替 EBU R128，只保证多首作品之间响度一致，不能当作正式响度测量。需要精确值时换 `pyloudnorm` 或 `ffmpeg loudnorm`。
3. **ogg 编码依赖本机 ffmpeg 的编码器**。代码按 `libvorbis` → `libopus` 顺序尝试：本机 ffmpeg 没有 libvorbis（只有实验性 `vorbis` 与 `libopus`），因此产物实际是 **Opus-in-Ogg**；容器和扩展名是 `.ogg`，但编解码器不是 Vorbis。若要与 Dora 完全一致，需装带 libvorbis 的 ffmpeg。
4. **内置波形仍是纯 Python 逐样本循环**。24s/44.1kHz 约 3.5s；采样模式有 numpy 加速（约 1s），但内置波形路径还没向量化。
5. **采样播放只覆盖常用生成器**。调制器、滤波器、采样偏移、SF 内部效果都没做，所以和商业软音源（如 fluidsynth / Kontakt）的听感仍有差距。
6. 未实现 MIDI 导出与 Dora 的 FFI/异步接口（Python 版是同步阻塞调用）。

---

## 8. 目录内的示例产物

项目根 `outputs/` 里的六首成品就是本包生成的（每首都有 `.wav` 与 `.ogg`）：

| 文件 | 风格 | 时长 | 说明 |
|---|---|---|---|
| `jazz_hop_night_walk` | jazz_hop / D dorian | 24.5s | 对照 Dora 博客 Night Walk 的夜晚城市循环 BGM |
| `chiptune_valley` | chiptune / G | 16.4s | 零采样、纯波形，版权最干净的像素风 |
| `calm_title` | calm / A pentatonic | 22.9s | 标题/探索氛围 |
| `hiphop_street` | hiphop / G minor | 23.5s | 街头感，鼓组加重 |
| `tense_battle` | tense / E minor | 15.8s | 战斗紧张段 |
| `adventure_main` | adventure / C major | 23.2s | 主菜单/冒险主题 |
| `*_sf.*`（六首同名副本） | 同风格 | 同长度 | **同一份参数走 GeneralUser GS 采样音源**，可与左边逐首 A/B |

生成命令与参数见第 1 节；同 seed 重跑可原样复现。
