"""Python 版程序化 BGM 引擎（Dora SSR music-generation 的独立移植）。

用法：
	from bgm import generate
	stat = generate({"output": "out.wav", "composition": {...}}, sr=44100)
"""

import time
from pathlib import Path

from .compose import build_song
from .definition import resolve_composition
from .render import encode_ogg, mix_song, normalize, write_wav
from .score import resolve_score

__all__ = ["generate", "build_song", "resolve_composition", "resolve_score"]


def _soundfont_path(definition, soundfont):
	if soundfont:
		return soundfont
	path = definition.get("soundfont")
	if path:
		return path
	synth = definition.get("synth") or {}
	return synth.get("file") or synth.get("soundfont")


def _attach_soundfont(song, definition, soundfont, verbose):
	"""有预设轨时加载音色库，并核对每个预设是否存在。"""
	presets = [t for t in song["tracks"] if t.get("voice") == "preset"]
	if not presets:
		return None
	path = _soundfont_path(definition, soundfont)
	if not path:
		raise ValueError(
			"使用了 SoundFont 预设音色，但没有指定音色库：请设置 definition.synth.file、"
			"definition.soundfont，或调用 generate(..., soundfont='/path/to/x.sf2')"
		)
	if verbose:
		print(f"[sf]      加载音色库 {path}")
	from .soundfont import SoundFont

	sf = SoundFont(path)
	for track in presets:
		if not sf.has_preset(track["bank"], track["program"]):
			raise ValueError(
				f"音色库里没有 preset bank={track['bank']} program={track['program']}"
				f"（轨 {track['role']}）"
			)
	if verbose:
		print(f"[sf]      {len(sf.presets)} 个预设 / {len(sf.samples)} 个采样")
	return sf


def generate(definition, sr=44100, ogg=None, verbose=True, soundfont=None):
	"""按 MusicDefinition 生成音频文件。

	参数：
	  definition : 与 Dora `MusicDefinition` 同构的 dict（score 或 composition 二选一）
	  sr         : 采样率，默认 44100（Python 慢时可降到 22050）
	  ogg        : True 时额外用 ffmpeg 转 Ogg；None 表示按 output 扩展名判断
	返回：dict(路径、时长、peak、lufs、耗时…)
"""
	output = definition.get("output")
	if not output:
		raise ValueError("definition.output 不能为空")
	out_path = Path(output)

	start = time.time()
	if definition.get("score") and definition.get("composition"):
		raise ValueError("score 与 composition 只能二选一")

	if definition.get("score"):
		song = resolve_score(definition)
		describe = f"score · {song['duration']:.2f}s · {song['bpm']:g} BPM"
		effects = dict(definition.get("effects") or definition.get("audio") or {})
		for key, default in (("volume", 1.0), ("reverb", 0.12), ("delay", 0.0),
							 ("chorus", 0.0), ("distortion", 0.0), ("bitCrush", 0.0),
							 ("lowPass", 0.0), ("stereo", True)):
			effects.setdefault(key, default)
	else:
		options = resolve_composition(definition)
		song = build_song(options)
		describe = options.describe()
		effects = dict(options.effects)

	if verbose:
		print(f"[compose] {describe}")
		track_info = " · ".join(
			f"{t['role']}:" + (f"sf {t['bank']}:{t['program']}" if t.get("voice") == "preset"
							   else str(t["instrument"]))
			+ f"({len(t['notes'])} 音)"
			for t in song["tracks"]
		)
		print(f"[tracks]  {track_info}")

	sf = _attach_soundfont(song, definition, soundfont, verbose)

	# 效果参数需要与 options 解耦：mix_song 只读 effects 字典
	class _Opts:
		pass

	opts = _Opts()
	opts.effects = effects
	opts.soundfont = sf

	left, right, raw = mix_song(song, opts, sr)
	if verbose:
		print(f"[synth]   {len(left)} 帧 / {len(left) / sr:.2f}s，原始峰值 {raw['peak']:.3f}"
				f"，过载样本 {raw['clipping']}")

	norm = normalize(left, right, effects["volume"])
	stereo = bool(effects.get("stereo", True))
	write_wav(out_path, left, right, sr, stereo=stereo)

	files = [str(out_path)]
	want_ogg = ogg
	if want_ogg is None:
		want_ogg = out_path.suffix.lower() == ".ogg"
	if want_ogg:
		ogg_path = out_path.with_suffix(".ogg")
		ogg_file = encode_ogg(out_path, ogg_path)
		if ogg_file:
			files.append(str(ogg_file))
		elif verbose:
			print("[ogg]     未找到可用 ogg 编码器，保留 WAV")

	elapsed = time.time() - start
	stats = dict(
		success=True,
		files=files,
		duration=song["duration"],
		sample_rate=sr,
		lufs=norm["lufs"],
		peak=norm["peak"],
		gain=norm["gain"],
		clipping=raw["clipping"],
		elapsed=elapsed,
		describe=describe,
	)
	if verbose:
		print(f"[done]    {files[0]}")
		print(f"[level]   {norm['lufs']:.1f} LUFS(近似) / 峰值 {norm['peak']:.3f} / "
				f"归一增益 {norm['gain']:.2f}× / 耗时 {elapsed:.1f}s")
	return stats
