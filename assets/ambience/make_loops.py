#!/usr/bin/env python3
"""从实录采样里切出无缝循环片段，生成 app 内置的 ambience 素材。

把 `sources/` 里的原始录音（ogg/wav）切段、EQ、软限幅，输出到同目录的
`*.wav`（48kHz、16bit、单声道、80ms 尾接头交叉淡化，可首尾相接）。

用法：
    python3 make_loops.py

依赖：ffmpeg、numpy。原始录音由 Wikimedia Commons 提供（许可证见 README.md）。
"""
import os
import subprocess
import wave

import numpy as np

SR = 48000
RAW = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".pcm")
OUT = os.path.dirname(os.path.abspath(__file__))
os.makedirs(RAW, exist_ok=True)
os.makedirs(OUT, exist_ok=True)


def decode(path, af=None):
    name = os.path.basename(path).replace("%28", "(").replace("%29", ")")
    out = os.path.join(RAW, name + ".raw")
    if not os.path.exists(out):
        cmd = ["ffmpeg", "-v", "error", "-y", "-i", path, "-ac", "1", "-ar", str(SR)]
        if af:
            cmd += ["-af", af]
        cmd += ["-f", "s16le", out]
        subprocess.run(cmd, check=True)
    return np.fromfile(out, dtype="<i2").astype(np.float32) / 32768.0


def pick(x, seconds, skip=0.0, stop=None):
    """挑一段能量稳定、电平够的片段（局部 RMS 起伏最小）。"""
    n = int(seconds * SR)
    step = SR // 4
    best = None
    end = len(x) - n - 1 if stop is None else min(int(stop * SR), len(x) - n - 1)
    for start in range(int(skip * SR), end, step):
        seg = x[start:start + n]
        w = SR // 2
        r = np.sqrt((seg[:n - n % w].reshape(-1, w) ** 2).mean(axis=1) + 1e-12)
        score = r.std() / (r.mean() + 1e-9)
        if np.abs(seg).max() > 0.98:      # 别挑到削波
            continue
        if best is None or score < best[0]:
            best = (score, start)
    return best[1], n


def seamless(seg, fade=0.08):
    """把尾部 fade 秒交叉进开头，得到能首尾相接的循环。"""
    f = int(fade * SR)
    out = seg[:-f].copy()
    ramp = np.linspace(0.0, 1.0, f, dtype=np.float32)
    out[:f] = seg[:f] * ramp + seg[-f:] * (1.0 - ramp)
    return out


def write(path, x, gain=1.0):
    x = np.asarray(x, dtype=np.float32) * gain
    peak = np.abs(x).max()
    if peak > 0.98:
        x *= 0.98 / peak
    data = (x * 32767).astype("<i2").tobytes()
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(data)
    rms = np.sqrt((x.astype(np.float64) ** 2).mean())
    print(f"{os.path.basename(path):18s} {len(x)/SR:4.1f}s peak={np.abs(x).max():.3f} rms={rms:.3f}")


# 目标 RMS 统一到 0.12（后面 Rust 里再按床加权）
TARGET = 0.12


def norm(x):
    # 先按 99.5 百分位做软限幅吃掉偶发尖峰（鸟叫/水滴），再按 RMS 对齐电平
    p = np.percentile(np.abs(x), 99.5) + 1e-6
    y = np.tanh(x / p) * p
    rms = np.sqrt((y.astype(np.float64) ** 2).mean())
    y = y * (TARGET / rms) if rms > 1e-6 else y
    peak = np.abs(y).max()
    return y * (0.90 / peak) if peak > 0.90 else y


SRC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sources") + "/"

jobs = [
    # 输出名, 源文件, 滤波链, 长度, 起点偏移(用来错开同一段素材)
    ("stream_a", "Brook.ogg", None, 9.1, 30),
    ("stream_b", "Brook.ogg", "highpass=f=350", 7.3, 240),
    ("waves_a", "Lake_Okeechobee_Surf_in_April_2016.ogg", "lowpass=f=1600", 10.5, 20),
    ("waves_b", "Sea_waves.wav", "lowpass=f=1400", 9.0, 4),
    ("forest_a", "Wind_in_forest_%28Gravity_Sound%29.wav", "lowpass=f=4500", 9.3, 6),
    ("forest_b", "Wind_in_Swedish_pine_forest_at_25_mps.ogg", "highpass=f=300,lowpass=f=4200", 7.7, 8),
    ("desert_a", "Wind_in_Swedish_pine_forest_at_25_mps.ogg", "highpass=f=1200,lowpass=f=7000", 8.3, 20),
    ("country_wind", "Wind_in_forest_%28Gravity_Sound%29.wav", "highpass=f=400,lowpass=f=5000", 8.7, 28),
    ("country_insects", "Crickets_choir.ogg", "highpass=f=1500,lowpass=f=9000", 8.9, 100),
    ("street_a", "Sunday_in_the_city_street_noise1.ogg", "lowpass=f=6000", 9.0, 40),
    ("rain_a", "Sound_of_light_rainfall.ogg", None, 8.0, 4),
    ("wind_a", "Wind_in_forest_%28Gravity_Sound%29.wav", "highpass=f=800", 8.0, 40),
    ("water_a", "Brook.ogg", "highpass=f=250", 8.0, 400),
    # 鸟鸣：取中段群鸟啾鸣带宽（雷声无合格公开实录，由 gen_thunder.py 程序合成）
    ("birds_a", "Birds_chirping_in_a_garden.ogg", "highpass=f=1800,lowpass=f=9000", 10.0, 120, 165),
    # 平静湖水：溪流与湖浪都重低通，只留柔和的水体起伏
    ("lake_a", "Brook.ogg", "highpass=f=180,lowpass=f=1500", 8.6, 60),
    ("lake_b", "Lake_Okeechobee_Surf_in_April_2016.ogg", "highpass=f=120,lowpass=f=900", 9.2, 260),
]

for job in jobs:
    name, src, af, seconds, skip, *rest = job
    stop = rest[0] if rest else None
    x = decode(SRC + src, af)
    start, n = pick(x, seconds, skip=skip, stop=stop)
    seg = x[start:start + n]
    write(os.path.join(OUT, name + ".wav"), norm(seamless(seg)))
