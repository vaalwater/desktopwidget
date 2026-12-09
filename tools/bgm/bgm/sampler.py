"""SoundFont 采样播放器：把一个 Note 列表渲成单声道浮点轨道。

只实现"够用且可解释"的那部分 SF2 语义：

- 生成器：keyRange / velRange / sampleModes / overridingRootKey /
  coarseTune / fineTune / initialAttenuation / pan /
  delay-attack-hold-decay-sustain-release 音量包络
- 忽略：调制器（modulator）、滤波器（initialFilterFc）、
  采样偏移（startOffset）、chorus/reverb 的 SoundFont 内部发送量

与 Dora（rustysynth）的差异：rustysynth 走 MIDI 事件流、内部有完整包络状态机；
这里是"按音符直接算采样位置"，结果在音高与包络上一致，但不会逐样本完全相同。
"""

import math

from .soundfont import (
	GEN_ATTACK_ENV, GEN_ATTENUATION, GEN_COARSE_TUNE, GEN_DECAY_ENV,
	GEN_DELAY_ENV, GEN_FINE_TUNE, GEN_HOLD_ENV, GEN_KEY_RANGE, GEN_PAN,
	GEN_RELEASE_ENV, GEN_ROOT_KEY, GEN_SAMPLE_MODES, GEN_SUSTAIN_ENV,
	GEN_VEL_RANGE, DEFAULT_ENV, _timecents,
)

try:  # numpy 只用于加速；缺失时退回逐样本循环
	import numpy as _np
except ImportError:  # pragma: no cover
	_np = None


def _zone_params(preset_gens, zone, sample):
	"""合并 采样区 → 乐器区 → 预设区 的生成器（后者覆盖前者）。"""
	gens = dict(zone.gens)
	gens.update(preset_gens)

	root = gens.get(GEN_ROOT_KEY, sample.root_key)
	cents = (gens.get(GEN_COARSE_TUNE, 0) * 100
			 + gens.get(GEN_FINE_TUNE, 0)
			 + sample.correction)
	attenuation = gens.get(GEN_ATTENUATION, 0) / 10.0  # 0.1 dB → dB
	pan = max(-1.0, min(1.0, gens.get(GEN_PAN, 0) / 500.0))
	loop_mode = gens.get(GEN_SAMPLE_MODES, 0)
	env = {
		"delay": _timecents(gens.get(GEN_DELAY_ENV, DEFAULT_ENV["delay"])),
		"attack": _timecents(gens.get(GEN_ATTACK_ENV, DEFAULT_ENV["attack"])),
		"hold": _timecents(gens.get(GEN_HOLD_ENV, DEFAULT_ENV["hold"])),
		"decay": _timecents(gens.get(GEN_DECAY_ENV, DEFAULT_ENV["decay"])),
		"release": _timecents(gens.get(GEN_RELEASE_ENV, DEFAULT_ENV["release"])),
		"sustain": max(0.0, min(1.0, 10.0 ** (-gens.get(GEN_SUSTAIN_ENV, 0) / 200.0))),
	}
	return dict(root=root, cents=cents, gain=10.0 ** (-attenuation / 20.0),
				pan=pan, loop=loop_mode, env=env)


def _envelope(t, hold_seconds, release_start, env):
	"""分段包络：delay → attack → hold → decay → sustain → release（线性）。"""
	d = env["delay"]
	a = env["attack"]
	h = env["hold"]
	k = env["decay"]
	s = env["sustain"]
	r = env["release"]

	if t < d:
		return 0.0
	t1 = d + a
	if t < t1:
		return (t - d) / a if a > 1e-6 else 1.0
	t2 = t1 + h
	if t < t2:
		return 1.0
	t3 = t2 + k
	if t < t3:
		return 1.0 - (1.0 - s) * ((t - t2) / k if k > 1e-6 else 1.0)
	level = s
	if release_start is not None and t >= release_start:
		span = t - release_start
		if r <= 1e-6:
			return 0.0
		level *= max(0.0, 1.0 - span / r)
	return level


def _envelope_vec(t, release_start, env):
	"""分段包络（向量化）：delay → attack → hold → decay → sustain → release。"""
	np = _np
	d = max(0.0, env["delay"])
	a = max(1e-6, env["attack"])
	h = max(0.0, env["hold"])
	k = max(1e-6, env["decay"])
	s = env["sustain"]
	r = max(0.0, env["release"])

	xs = np.array([0.0, d, d + a, d + a + h, d + a + h + k])
	ys = np.array([0.0, 0.0, 1.0, 1.0, s])
	amp = np.interp(t, xs, ys)
	if release_start is not None:
		fade = np.clip(1.0 - (t - release_start) / max(r, 1e-6), 0.0, 1.0)
		amp = np.where(t >= release_start, s * fade, amp)
	return amp.astype("float32")


def _note_frames(note, sr, total_frames, release_seconds):
	start = int(round(note.start * sr))
	stop = int(round(note.end * sr))
	if start >= total_frames:
		return None
	last = min(total_frames, stop + int(round(release_seconds * sr)) + 1)
	return start, stop, last


def _render_note_np(out, note, params, sample, sr, total_frames):
	np = _np
	start, stop, last = _note_frames(note, sr, total_frames, params["env"]["release"])
	if last <= start:
		return

	ratio = 2.0 ** (params["cents"] / 1200.0) * (sample.rate / float(sr))
	key_cents = (note.key - params["root"]) * 100.0
	ratio *= 2.0 ** (key_cents / 1200.0)

	frames = last - start
	src = sample.float_samples()
	n_src = len(src)
	pos = np.arange(frames, dtype="float64") * ratio
	loop = params["loop"]
	lo, hi = sample.loop_start, sample.loop_end
	if loop in (1, 3) and sample.loopable:
		loop_len = float(hi - lo)
		pos = np.where(pos < hi, pos, lo + np.mod(pos - lo, loop_len))
	else:
		pos = np.minimum(pos, n_src - 2)

	i0 = np.floor(pos).astype("int32")
	frac = (pos - i0).astype("float32")
	left = src[i0]
	right = src[np.minimum(i0 + 1, n_src - 1)]
	wave = left * (1.0 - frac) + right * frac

	if loop not in (1, 3) or not sample.loopable:
		valid = np.arange(frames) * ratio < n_src
		wave = wave * valid

	t = np.arange(frames, dtype="float64") / sr
	amplitude = _envelope_vec(t, (stop - start) / sr, params["env"])
	wave = wave * amplitude * (note.velocity / 127.0) * params["gain"]
	out[start:last] += wave


def _render_note_py(out, note, params, sample, sr, total_frames):
	start, stop, last = _note_frames(note, sr, total_frames, params["env"]["release"])
	if last <= start:
		return
	ratio = 2.0 ** ((params["cents"] + (note.key - params["root"]) * 100.0) / 1200.0)
	ratio *= sample.rate / float(sr)
	src = sample.float_samples()
	n_src = len(src)
	loop = params["loop"]
	lo, hi = sample.loop_start, sample.loop_end
	looped = loop in (1, 3) and sample.loopable
	release_start = (stop - start) / float(sr)
	velocity = note.velocity / 127.0
	gain = params["gain"]
	env = params["env"]
	pos = 0.0
	for i in range(start, last):
		if looped:
			if pos >= hi:
				pos = lo + (pos - lo) % (hi - lo)
		elif pos >= n_src:
			break
		i0 = int(pos)
		frac = pos - i0
		v = src[i0] * (1.0 - frac) + src[min(i0 + 1, n_src - 1)] * frac
		t = (i - start) / float(sr)
		out[i] += v * _envelope(t, None, release_start, env) * velocity * gain
		pos += ratio


def _velocity_zone_ok(zone, key, velocity):
	return zone.key_lo <= key <= zone.key_hi and zone.vel_lo <= velocity <= zone.vel_hi


def render_preset_track(track, soundfont, sr, total_frames):
	"""按 preset 渲染整条轨道（单声道 float 列表）。"""
	preset = soundfont.preset(track["bank"], track["program"])
	if preset is None:
		raise ValueError(
			f"SoundFont 里没有 preset bank={track['bank']} program={track['program']}")

	out = _np.zeros(total_frames, dtype="float32") if _np is not None else [0.0] * total_frames
	for note in track["notes"]:
		key, velocity = note.key, note.velocity
		for preset_gens, pk_lo, pk_hi, pv_lo, pv_hi, zones in preset.zones:
			if not (pk_lo <= key <= pk_hi and pv_lo <= velocity <= pv_hi):
				continue
			for zone in zones:
				if not _velocity_zone_ok(zone, key, velocity):
					continue
				sample = soundfont.samples[zone.sample_id]
				if sample.frames == 0:
					continue
				params = _zone_params(preset_gens, zone, sample)
				if _np is not None:
					_render_note_np(out, note, params, sample, sr, total_frames)
				else:
					_render_note_py(out, note, params, sample, sr, total_frames)

	return out.tolist() if _np is not None else out
