"""内置合成器（移植 `builtin.rs` 全套波形、包络与鼓组）。"""

import math

from .styles import DRUM_BUS, KICK_WEIGHT, SNARE_WEIGHT

TAU = math.tau

# 攻击时间（builtin.rs:316-320）
ATTACK = {"pad": 0.08, "strings": 0.08, "piano": 0.008}
DEFAULT_ATTACK = 0.005

# 释放时间（builtin.rs:350-356）
RELEASE = {"pad": 0.20, "piano": 0.12}
DEFAULT_RELEASE = 0.06

# 打击乐时长（builtin.rs:362-372）
DRUM_LENGTH = {
	35: 0.22, 36: 0.22,
	38: 0.18, 39: 0.18, 40: 0.18,
	42: 0.065, 44: 0.065,
	46: 0.14,
	49: 0.55, 51: 0.55, 52: 0.55, 55: 0.55, 57: 0.55, 59: 0.55,
}
DEFAULT_DRUM_LENGTH = 0.22


def frequency(key):
	return 440.0 * 2.0 ** ((key - 69.0) / 12.0)


def noise(seed, sample):
	"""xorshift-multiply 白噪声（builtin.rs:211-219），完全确定可复现。"""
	MASK = 0xFFFFFFFF
	value = (seed ^ ((sample & MASK) * 0x9E3779B9)) & MASK
	value ^= value >> 16
	value = (value * 0x7FEB352D) & MASK
	value ^= value >> 15
	value = (value * 0x846CA68B) & MASK
	value ^= value >> 16
	return (value / MASK) * 2.0 - 1.0


def _triangle(phase):
	return phase * 4.0 - 1.0 if phase < 0.5 else 3.0 - phase * 4.0


def waveform(phase, instrument, sample, seed):
	"""14 种波形（builtin.rs:262-312；piano 走专用泛音模型）。"""
	if instrument == "square":
		return 0.7 if phase < 0.5 else -0.7
	if instrument == "pulse":
		return 0.75 if phase < 0.25 else -0.45
	if instrument == "saw":
		return 1.0 - phase * 2.0
	if instrument in ("triangle", "pluck"):
		return _triangle(phase)
	if instrument == "sine":
		return math.sin(phase * TAU)
	if instrument == "sub":
		return math.sin(phase * TAU) * 0.85 + math.sin(phase * TAU * 2.0) * 0.15
	if instrument == "organ":
		return math.sin(phase * TAU) * 0.72 + math.sin(phase * TAU * 3.0) * 0.28
	if instrument == "bell":
		return math.sin(phase * TAU) * 0.68 + math.sin(phase * TAU * 4.0) * 0.32
	if instrument == "fm":
		return math.sin(phase * TAU + math.sin(phase * TAU * 3.0) * 2.2)
	if instrument == "pad":
		return math.sin(phase * TAU) * 0.65 + _triangle(phase) * 0.35
	if instrument == "guitar":
		return _triangle(phase) * 0.72 + math.sin(phase * TAU * 3.0) * 0.28
	if instrument == "strings":
		return (1.0 - phase * 2.0) * 0.55 + math.sin(phase * TAU) * 0.45
	if instrument == "noise":
		return noise(seed, sample)
	return 0.0


def resolve_piano(key, velocity):
	"""钢琴四泛音模型（builtin.rs:221-251）。返回 (ratio2..4, weights, decay_rate)。"""
	if key <= 69:
		blend = min(1.0, max(0.0, (key - 45) / 24.0))
		w2 = 0.88 + (0.22 - 0.88) * blend
		w3 = 0.52 + (0.07 - 0.52) * blend
		w4 = 0.20 + (0.04 - 0.20) * blend
	else:
		blend = min(1.0, max(0.0, (key - 69) / 24.0))
		w2 = 0.22 + (0.08 - 0.22) * blend
		w3 = 0.07 + (0.02 - 0.07) * blend
		w4 = 0.04 * (1.0 - blend)

	brightness = 0.72 + min(1.0, max(0.0, velocity)) * 0.38
	w2 *= brightness
	w3 *= brightness
	w4 *= brightness
	wsum = 1.0 + w2 + w3 + w4

	inharmonicity = min(1.0, max(0.0, (key - 69) / 24.0)) * 0.004
	decay = 1.2 + min(1.0, max(0.0, (key - 45) / 48.0)) * 6.0
	return {
		"freq": frequency(key),
		"r2": 2.0 * math.sqrt(1.0 + inharmonicity * 4.0),
		"r3": 3.0 * math.sqrt(1.0 + inharmonicity * 9.0),
		"r4": 4.0 * math.sqrt(1.0 + inharmonicity * 16.0),
		"w1": 1.0 / wsum, "w2": w2 / wsum, "w3": w3 / wsum, "w4": w4 / wsum,
		"decay": decay,
	}


def _render_melodic(notes, instrument, sr, total_frames):
	out = [0.0] * total_frames
	attack = ATTACK.get(instrument, DEFAULT_ATTACK)
	release_sec = RELEASE.get(instrument, DEFAULT_RELEASE)
	release_n = max(1, int(sr * release_sec))
	sin = math.sin

	for note in notes:
		key = note.key
		dest = out
		velocity = note.velocity / 127.0
		start = int(round(note.start * sr))
		stop = int(round(note.end * sr))
		if start >= total_frames:
			continue
		last = min(stop + release_n, total_frames)
		freq = frequency(key)
		phase = 0.0
		piano = resolve_piano(key, velocity) if instrument == "piano" else None
		attack_n = max(1.0, sr * attack)
		seed = (key * 0x9E3779B9 + start * 0x85EBCA6B) & 0xFFFFFFFF

		for i in range(start, last):
			age_n = i - start
			age = age_n / sr
			attack_gain = min(1.0, age_n / attack_n)

			if piano is not None:
				p = age * piano["freq"] * TAU
				wave = (sin(p) * piano["w1"] + sin(p * piano["r2"]) * piano["w2"]
						+ sin(p * piano["r3"]) * piano["w3"] + sin(p * piano["r4"]) * piano["w4"])
				decay = math.exp(-age * piano["decay"]) * 0.97 + math.exp(-age * 1.2) * 0.03
			else:
				wave = waveform(phase, instrument, age_n, seed)
				if instrument in ("pluck", "guitar"):
					decay = 1.0 / (1.0 + age * 8.0)
				elif instrument == "bell":
					decay = 1.0 / (1.0 + age * 3.5)
				else:
					decay = 1.0

			if i >= stop:
				rel = 1.0 - (i - stop) / release_n
				release = max(0.0, rel)
			else:
				release = 1.0

			dest[i] += wave * velocity * attack_gain * decay * release
			phase = (phase + freq / sr) % 1.0
	return out


def _render_drums(notes, kit, sr, total_frames, drum_level):
	out = [0.0] * total_frames
	brush = kit == "brush"
	kick_w = KICK_WEIGHT.get(kit, 1.0)
	snare_w = SNARE_WEIGHT.get(kit, 1.0)
	mix, drive = DRUM_BUS.get(kit, DRUM_BUS["acoustic"])
	TAU_ = TAU

	for note in notes:
		key = note.key
		velocity = note.velocity / 127.0
		start = int(round(note.start * sr))
		if start >= total_frames:
			continue
		length = DRUM_LENGTH.get(key, DEFAULT_DRUM_LENGTH)
		count = int(sr * length)
		last = min(start + count, total_frames)
		seed = (key * 0x9E3779B9 + start * 0x85EBCA6B) & 0xFFFFFFFF

		for i in range(start, last):
			age_n = i - start
			t = age_n / sr
			raw = noise(seed, age_n)
			prev = noise(seed, max(0, age_n - 1))
			high = raw - prev

			if key in (35, 36):
				decay = min(1.0, max(0.0, 1.0 - t / 0.22))
				phase = 47.0 * t + 104.0 / 28.0 * (1.0 - math.exp(-t * 28.0))
				body = math.sin(TAU_ * phase) * decay * decay
				sub = math.sin(TAU_ * 47.0 * t) * decay * 0.40
				click = high * math.exp(-t * 95.0) * 0.28
				sample = (body + sub + click) * kick_w * 1.08
			elif key in (38, 40):
				ln = 0.20 if brush else 0.18
				decay = min(1.0, max(0.0, 1.0 - t / ln)) ** 1.35
				snare_noise = raw - prev * 0.62
				body = math.sin(TAU_ * 185.0 * t) * 0.30 + math.sin(TAU_ * 330.0 * t) * 0.12
				snap = high * math.exp(-t * 55.0) * 0.34
				brush_gain = 0.72 if brush else 1.0
				sample = (snare_noise * 0.82 + body + snap) * decay * snare_w * 0.92 * brush_gain
			elif key == 39:
				decay = min(1.0, max(0.0, 1.0 - t / 0.18)) ** 1.35
				burst = 1.0 if ((t * 42.0) % 1.0) < 0.18 else 0.0
				sample = (raw - prev * 0.62) * decay * burst * (0.18 * 127.0 / 62.0)
			elif key in (42, 44):
				decay = min(1.0, max(0.0, 1.0 - t / 0.065)) ** 2
				sample = high * decay * 0.34
			elif key == 46:
				sample = high * min(1.0, max(0.0, 1.0 - t / 0.14)) * 0.28
			elif key in (49, 51, 52, 55, 57, 59):
				metallic = (math.sin(TAU_ * 1327.0 * t)
							+ math.sin(TAU_ * 1867.0 * t) * 0.6
							+ high * 0.8)
				sample = metallic * math.exp(-t * 7.0) * 0.32
			elif key in (41, 43, 45, 47, 48, 50):
				pitch = 92.0 + (key - 41) * 12.0
				sample = math.sin(TAU_ * pitch * t) * math.exp(-t * 18.0) * 0.72
			else:
				sample = raw * math.exp(-t * 20.0) * 0.45

			out[i] += sample * velocity

	# 鼓 bus 软压缩（builtin.rs:442-456）
	if drive > 1.0 or mix != 1.0:
		for i in range(total_frames):
			s = out[i] * mix * drum_level
			if drive <= 1.0:
				out[i] = s
			else:
				driven = s * drive / (1.0 + abs(s) * (drive - 1.0) * 0.82)
				out[i] = s * 0.52 + driven * 0.68
	return out


def render_track(track, sr, total_frames):
	"""渲染单轨为单声道浮点数组。"""
	if track["instrument"] == "drums":
		return _render_drums(track["notes"], track.get("kit", "acoustic"), sr,
							 total_frames, track.get("drum_level", 1.0))
	return _render_melodic(track["notes"], track["instrument"], sr, total_frames)
