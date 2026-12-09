"""混音、效果链、响度归一与文件写出。

对应 `engine.rs`：`Dsp` :2906-2985、`render_song` :3559-3733、
`normalize_rendered_wavs` :3255-3288、`WavWriter` :2987-3117。

与 Dora 的一处差异：Python 版用 RMS + 经验偏移近似 LUFS（不做 K 加权），
足以保证不同作品响度一致；正式发行建议换成 pyloudnorm / ffmpeg loudnorm。
"""

import array
import math
import subprocess
import wave
from pathlib import Path

from .sampler import render_preset_track
from .synth import render_track

INTERNAL_VOLUME = 0.25  # 保守电平，之后统一归一（engine.rs:56）
TARGET_LUFS = -14.0
TRUE_PEAK_CEILING_DBTP = -1.0
LUFS_RMS_OFFSET = 4.0  # RMS dBFS → LUFS 的经验修正（近似）


class Dsp:
	"""效果链：delay → reverb → lowPass → distortion → bitCrush（顺序不可换）。"""

	def __init__(self, effects, sr, bpm):
		self.fx = effects
		self.delay_n = max(1, int(round(sr * 60.0 / bpm * 0.5)))
		self.reverb_n = max(1, int(sr * 0.073))
		self.dl = [0.0] * self.delay_n
		self.dr = [0.0] * self.delay_n
		self.rl = [0.0] * self.reverb_n
		self.rr = [0.0] * self.reverb_n
		self.pos = 0
		self.fpos = 0
		self.fl = 0.0
		self.fr = 0.0

	def process(self, left, right):
		fx = self.fx
		delay = fx["delay"]
		reverb = fx["reverb"]
		lowpass = fx["lowPass"]
		distortion = fx["distortion"]
		bitcrush = fx["bitCrush"]

		if delay > 0.0:
			dl, dr = self.dl, self.dr
			p = self.pos
			dlv, drv = dl[p], dr[p]
			dl[p] = left + drv * 0.34
			dr[p] = right + dlv * 0.34
			self.pos = (p + 1) % self.delay_n
			left += dlv * delay
			right += drv * delay

		if reverb > 0.0:
			rl, rr = self.rl, self.rr
			p = self.fpos
			rlv, rrv = rl[p], rr[p]
			rl[p] = left + rrv * 0.42
			rr[p] = right + rlv * 0.42
			self.fpos = (p + 1) % self.reverb_n
			left += rlv * reverb * 0.45
			right += rrv * reverb * 0.45

		if lowpass > 0.0:
			rate = 1.0 - lowpass * 0.94
			self.fl += (left - self.fl) * rate
			self.fr += (right - self.fr) * rate
			left, right = self.fl, self.fr
		else:
			self.fl, self.fr = left, right

		if distortion > 0.0:
			drive = 1.0 + distortion * 5.0
			left = left * drive / (1.0 + abs(left) * drive * 0.58)
			right = right * drive / (1.0 + abs(right) * drive * 0.58)

		if bitcrush > 0.0:
			bits = max(4.0, math.floor(16.0 - bitcrush * 12.0))
			levels = 2.0 ** (bits - 1)
			left = math.floor(left * levels + 0.5) / levels
			right = math.floor(right * levels + 0.5) / levels

		return left, right


def _pan_gains(pan):
	"""内置轨的线性 pan（engine.rs:3477-3478）。"""
	return (1.0 - pan) * 0.5, (1.0 + pan) * 0.5


def mix_song(song, options, sr):
	"""渲染四轨 → (left, right)，含 pan / chorus / 效果 / 母带增益 / 边缘淡化。"""
	effects = dict(options.effects)
	effects["volume"] = INTERNAL_VOLUME
	total_frames = int(round(song["duration"] * sr))
	left = [0.0] * total_frames
	right = [0.0] * total_frames
	master_gain = song["master_gain"]

	for track in song["tracks"]:
		if track.get("voice") == "preset":
			mono = render_preset_track(track, options.soundfont, sr, total_frames)
			# 采样轨用 cos/sin 等功率 pan（engine.rs:3723-3731），且不叠 chorus 调制
			angle = (track["pan"] + 1.0) * math.pi * 0.25
			lg, rg = math.cos(angle), math.sin(angle)
		else:
			mono = render_track(track, sr, total_frames)
			lg, rg = _pan_gains(track["pan"])
		volume = track["volume"] * track.get("render_gain", 1.0)
		chorus = effects["chorus"]
		direction = track["chorus_direction"]

		if chorus > 0.0 and direction != 0.0 and track.get("voice") != "preset":
			# 内置轨：0.35 Hz 正弦调制 pan（engine.rs:3660-3667）
			pan = track["pan"]
			for i in range(total_frames):
				time = i / sr
				mod = math.sin(time * math.tau * 0.35) * chorus * 0.16 * direction
				p = min(1.0, max(-1.0, pan + mod))
				s = mono[i] * volume
				left[i] += s * (1.0 - p) * 0.5
				right[i] += s * (1.0 + p) * 0.5
		else:
			for i in range(total_frames):
				s = mono[i] * volume
				left[i] += s * lg
				right[i] += s * rg

	# 效果链 + 母带 + 首尾 8 ms 淡化（engine.rs:3628 / 3679-3689）
	dsp = Dsp(effects, sr, song["bpm"])
	fade = max(1, sr // 125)
	vol = effects["volume"] * master_gain
	peak = 0.0
	clipping = 0
	for i in range(total_frames):
		edge = min(1.0, i / fade, (total_frames - 1 - i) / fade)
		l, r = dsp.process(left[i], right[i])
		l *= vol * edge
		r *= vol * edge
		left[i] = l
		right[i] = r
		mag = max(abs(l), abs(r))
		if mag > peak:
			peak = mag
		if mag > 1.0:
			clipping += 1

	return left, right, dict(peak=peak, clipping=clipping)


def normalize(left, right, volume):
	"""响度归一（近似 EBU R128）：目标 -14 LUFS，真峰不超过 -1 dBTP。"""
	total = len(left)
	if total == 0:
		return dict(gain=1.0, lufs=-70.0, peak=0.0)

	sum_sq = 0.0
	peak = 0.0
	for i in range(total):
		l = left[i]
		r = right[i]
		sum_sq += l * l + r * r
		peak = max(peak, abs(l), abs(r))

	rms = math.sqrt(sum_sq / (total * 2))
	lufs = 20.0 * math.log10(rms) + LUFS_RMS_OFFSET if rms > 1e-9 else -70.0
	ceiling = 10.0 ** (TRUE_PEAK_CEILING_DBTP / 20.0)

	if volume <= 0.0:
		gain = 0.0
	elif lufs <= -70.0 or peak <= 0.0:
		gain = 1.0
	else:
		target = TARGET_LUFS + 20.0 * math.log10(volume)
		gain = min(10.0 ** ((target - lufs) / 20.0), ceiling / peak if peak > 0 else 1.0)

	if gain != 1.0:
		for i in range(total):
			left[i] = max(-1.0, min(1.0, left[i] * gain))
			right[i] = max(-1.0, min(1.0, right[i] * gain))

	new_lufs = lufs + 20.0 * math.log10(gain) if gain > 0 else -70.0
	return dict(gain=gain, lufs=new_lufs, peak=min(1.0, peak * gain))


def write_wav(path, left, right, sr, stereo=True):
	path = Path(path)
	path.parent.mkdir(parents=True, exist_ok=True)
	frames = len(left)
	channels = 2 if stereo else 1
	data = array.array("h")
	if stereo:
		for i in range(frames):
			data.append(int(max(-1.0, min(1.0, left[i])) * 32767))
			data.append(int(max(-1.0, min(1.0, right[i])) * 32767))
	else:
		for i in range(frames):
			data.append(int(max(-1.0, min(1.0, left[i])) * 32767))

	with wave.open(str(path), "wb") as wf:
		wf.setnchannels(channels)
		wf.setsampwidth(2)
		wf.setframerate(sr)
		wf.writeframes(data.tobytes())
	return path


def encode_ogg(wav_path, ogg_path, quality=4):
	"""有 ffmpeg 时转 Ogg 容器音频，没有就跳过。

	编码器按可用性依次尝试：libvorbis（Vorbis，与 Dora 一致）→ libopus
	（Opus 封装进 Ogg，本机 ffmpeg 无 libvorbis 时的兜底）。
	"""
	attempts = [
		["-c:a", "libvorbis", "-q:a", str(quality)],
		["-c:a", "libopus", "-b:a", "128k"],
	]
	for codec_args in attempts:
		try:
			subprocess.run(
				["ffmpeg", "-y", "-loglevel", "quiet", "-i", str(wav_path),
				 *codec_args, str(ogg_path)],
				check=True,
				stderr=subprocess.DEVNULL,
			)
			return Path(ogg_path)
		except FileNotFoundError:
			return None
		except subprocess.CalledProcessError:
			continue
	return None
