# 背景音效实录循环

这 17 个 WAV 是桌面小助理六景环境床的环境声：16 个由 `make_loops.py` 从
Wikimedia Commons 的公开录音里切段、EQ、做无缝循环得到；雷声 `thunder_a.wav`
没有合格的公开实录（候选多为单次炸裂或被误标的打击乐），由 `gen_thunder.py`
程序合成低频隆隆。Rust 端（`da-audio/src/samples.rs`）负责把它们叠起来播放。

| 文件 | 用在哪 | 原始录音 | 作者 | 许可证 |
|---|---|---|---|---|
| `lake_a.wav` `lake_b.wav` | 山地湖平静湖水（重低通的水体） | [Brook.ogg](https://commons.wikimedia.org/wiki/File:Brook.ogg) / [Lake Okeechobee Surf](https://commons.wikimedia.org/wiki/File:Lake_Okeechobee_Surf_in_April_2016.ogg) | Onegoodtune / Andrew Migneault | CC BY-SA 3.0 / CC BY-SA 4.0 |
| `stream_a.wav` `stream_b.wav` `water_a.wav` | 天气「水」（溪流声，景色床已不再使用） | [Brook.ogg](https://commons.wikimedia.org/wiki/File:Brook.ogg) | Onegoodtune | CC BY-SA 3.0 |
| `waves_a.wav` | 海洋海浪 | [Lake Okeechobee Surf in April 2016](https://commons.wikimedia.org/wiki/File:Lake_Okeechobee_Surf_in_April_2016.ogg) | Andrew Migneault | CC BY-SA 4.0 |
| `waves_b.wav` | 海洋海浪 | [Sea waves.wav](https://commons.wikimedia.org/wiki/File:Sea_waves.wav) | Ganesh Mohan T | CC BY-SA 4.0 |
| `forest_a.wav` `wind_a.wav` `country_wind.wav` | 小岛林风 / 天气「风」 / 乡村风 | [Wind in forest (Gravity Sound)](https://commons.wikimedia.org/wiki/File:Wind_in_forest_(Gravity_Sound).wav) | Gravity Sound | CC BY 4.0 |
| `forest_b.wav` `desert_a.wav` | 小岛林风 / 沙漠风沙 | [Wind in Swedish pine forest at 25 mps](https://commons.wikimedia.org/wiki/File:Wind_in_Swedish_pine_forest_at_25_mps.ogg) | W.carter | CC BY-SA 4.0 |
| `country_insects.wav` | 乡村虫鸣 | [Crickets choir.ogg](https://commons.wikimedia.org/wiki/File:Crickets_choir.ogg) | Serg Childed | CC BY-SA 4.0 |
| `street_a.wav` | 城市街道 | [Sunday in the city street noise1](https://commons.wikimedia.org/wiki/File:Sunday_in_the_city_street_noise1.ogg) | cori | 公有领域 |
| `rain_a.wav` | 天气「雨」 | [Sound of light rainfall.ogg](https://commons.wikimedia.org/wiki/File:Sound_of_light_rainfall.ogg) | Mijesty | CC BY-SA 4.0 |
| `thunder_a.wav` | 天气「雷」 | 程序合成（`gen_thunder.py`）：布朗噪声低通隆隆 + 三次慢起音远雷滚动，无高频 crack、无短促击发 | — | 自有合成 |
| `birds_a.wav` | 天气「鸟」 | [Birds chirping in a garden.ogg](https://commons.wikimedia.org/wiki/File:Birds_chirping_in_a_garden.ogg) | Akum20 | CC0 |

## 处理流程（`make_loops.py`）

1. `ffmpeg` 解码成 48kHz 单声道，按床做 EQ（沙漠 1.2–7kHz 高通、林风 7kHz 低通等）；
2. 自动挑一段局部 RMS 起伏最小的片段（约 8–9.5s），避开削波；
3. 尾部 80ms 交叉进开头，得到能首尾相接的循环；
4. 99.5 百分位软限幅吃掉偶发鸟叫/水滴尖峰，再统一到 RMS 0.12、峰值 ≤0.9；
5. 写 16bit WAV。

运行时每张床叠 1–2 个不同长度的循环（合起来的重复周期很长），每个循环再加一条
0.05–0.2Hz、深度 10% 的慢速增益起伏，避免"同一段录音在转"的感觉。

## 雷声合成（`gen_thunder.py`）

公开采样库里的雷声实录多是单次炸雷或带周期性击发的打击乐，低频隆隆不足，
因此雷声床改为程序合成：布朗噪声低通 110Hz 做持续 rumble 底；三次慢起音
（0.9–1.3s）、长衰减（2.6–5.0s）的远雷滚动，主体低通 200Hz，再叠一层
100–250Hz 带通质感补小喇叭可闻的滚动频段，带 30–45Hz 湍流脉动；不做高频
crack、不加可辨基频、能量控制在 250Hz 以下，避免听成鼓点。14s 循环，首尾
80ms 交叉，RMS 0.12。
