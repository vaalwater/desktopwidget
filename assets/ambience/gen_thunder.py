#!/usr/bin/env python3
"""程序合成雷声循环素材（无外部录音源）。

公开采样库能拿到的雷声实录多为单次炸裂 / 被误标的打击乐，低频隆隆不足，
这里按远雷的物理特征合成：通道湍流的低频滚动，能量集中 20–100Hz，音高缓慢
下滑，**不做高频 crack、不做短促 attack、不加可辨基频**，避免听成鼓点。

输出 48kHz / 16bit / 单声道 wav，首尾 80ms 交叉淡化，可无缝循环；
电平对齐到 RMS 0.10 附近，后面 Rust 里再按床加权。
"""
import os
import wave

import numpy as np

SR = 48000
OUT = os.path.dirname(os.path.abspath(__file__))
rng = np.random.default_rng(20261130)


def brown_noise(n, leak=0.995):
    """布朗噪声：白噪指数泄漏积分，能量集中低频（向量化递推）。"""
    white = rng.normal(0.0, 1.0, n)
    acc = np.zeros(n)
    run = 0.0
    for i in range(n):
        run = leak * run + white[i]
        acc[i] = run
    acc -= acc.mean()
    acc /= np.abs(acc).max() + 1e-9
    return acc.astype(np.float32)


def lowpass(x, cutoff, sr=SR):
    """矩形移动平均低通：窗长 ≈ sr/(2·fc)，稳定无系数归一化问题。"""
    win = max(1, int(sr / (2.0 * cutoff)))
    c = np.cumsum(x, dtype=np.float64)
    out = np.empty_like(x, dtype=np.float64)
    out[win:] = (c[win:] - c[:-win]) / win
    out[:win] = c[:win] / np.arange(1, win + 1)
    return out.astype(np.float32)


def seamless(x, fade=0.08):
    """尾部 fade 秒交叉进开头，得到能首尾相接的循环。"""
    f = int(fade * SR)
    out = x[:-f].copy()
    ramp = np.linspace(0.0, 1.0, f, dtype=np.float32)
    out[:f] = x[:f] * ramp + x[-f:] * (1.0 - ramp)
    return out


def write(name, x, target_rms):
    x = np.asarray(x, dtype=np.float32)
    rms = float(np.sqrt((x.astype(np.float64) ** 2).mean()))
    if rms > 1e-6:
        x *= target_rms / rms
    peak = float(np.abs(x).max())
    if peak > 0.9:
        x *= 0.9 / peak
    with wave.open(os.path.join(OUT, name), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes((x * 32767).astype("<i2").tobytes())
    print(f"{name:16s} {len(x) / SR:4.1f}s rms={rms:.3f} peak={peak:.3f}")


DUR = 14.0
n = int(DUR * SR)
t = np.arange(n) / SR

# 持续 rumble 底：布朗噪声低通 110Hz，保留 80–120Hz 可闻隆隆（纯次低频普通
# 喇叭放不出来），再叠一条 0.07Hz 的缓慢起伏，避免机械平稳。
base = brown_noise(n)
base = lowpass(base, 110.0)
slow = 0.75 + 0.25 * np.sin(2 * np.pi * 0.07 * t + rng.uniform(0, 2 * np.pi))
thunder = base * slow * 0.35

# 三次远雷滚动：慢起音 + 长衰减，叠 30–45Hz 的湍流脉动；事件避开循环首尾 1.5s，
# 保证接缝处只有稳态底噪。不做高频 crack、不做短促击发沿。
events = [(2.6, 1.1, 5.0, 0.55), (7.2, 1.3, 4.6, 0.48), (10.4, 0.9, 2.6, 0.34)]
for center, attack, decay, amp in events:
    c = int(center * SR)
    lo = max(0, c - int(attack * SR))
    hi = min(n, c + int(decay * SR))
    m = hi - lo
    tt = np.arange(m) / SR
    env = (1.0 - np.exp(-tt / attack)) * np.exp(-tt / (decay * 0.55))
    env /= env.max() + 1e-9
    raw = brown_noise(m)
    # 主体：200Hz 低通的低频隆隆；质感层：100–250Hz 带通，补小喇叭可闻的滚动频段。
    body = lowpass(raw, 200.0)
    texture = lowpass(raw, 250.0) - lowpass(raw, 100.0)
    rumble = body + 0.60 * texture
    wob = 0.7 + 0.3 * np.sin(2 * np.pi * rng.uniform(30.0, 45.0) * tt)
    thunder[lo:hi] += (rumble * env * wob * amp)

# 末级只压 >500Hz 的残留白噪，保留中低频隆隆的可闻质感。
thunder = lowpass(thunder, 500.0)

write("thunder_a.wav", seamless(thunder), 0.12)
