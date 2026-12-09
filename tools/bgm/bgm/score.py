"""score 模式：显式音符（移植 `resolve_score` 的核心规则，engine.rs:2492-2873）。"""

import re

from .definition import Note

NOTE_RE = re.compile(r"^([A-Ga-g])([#b]?)(-?\d+)$")
SEMITONE = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}


def pitch_to_midi(pitch):
	"""MIDI 数字或科学记谱（C4 / F#4 / Bb3）。"""
	if isinstance(pitch, (int, float)):
		return int(pitch)
	text = str(pitch).strip()
	if text.isdigit():
		return int(text)
	match = NOTE_RE.match(text)
	if not match:
		raise ValueError(f"无法解析音高：'{pitch}'")
	letter, accidental, octave = match.groups()
	value = SEMITONE[letter.upper()] + (-1 if accidental == "b" else 1 if accidental == "#" else 0)
	return (int(octave) + 1) * 12 + value


def resolve_score(definition):
	score = definition.get("score")
	if not score:
		raise ValueError("缺少 score 段")

	bpm = float(score.get("bpm", 120.0))
	if not (30.0 <= bpm <= 300.0):
		raise ValueError("score.bpm 必须在 30–300 之间")

	beat_unit = int(score.get("beatUnit", 4))
	if beat_unit not in (2, 4, 8, 16):
		raise ValueError("score.beatUnit 只能是 2 / 4 / 8 / 16")

	second_per_beat = 60.0 / bpm * (4.0 / beat_unit)

	tracks_in = score.get("tracks") or []
	if not tracks_in:
		raise ValueError("score.tracks 不能为空")

	tracks = []
	duration = 0.0
	for index, source in enumerate(tracks_in):
		instrument = source.get("instrument")
		if not instrument:
			raise NotImplementedError(
				"Python 版 score 模式只支持内置 instrument；SoundFont preset 未移植"
			)
		instrument = str(instrument).strip().lower()
		if instrument not in ("square", "pulse", "saw", "triangle", "sine", "organ", "piano",
							  "bell", "pluck", "fm", "pad", "sub", "guitar", "strings",
							  "noise", "drums"):
			raise ValueError(f"未知 instrument：'{instrument}'")

		notes = []
		for note in source.get("notes") or []:
			start = float(note["start"]) * second_per_beat
			length = float(note["duration"]) * second_per_beat
			velocity = float(note.get("velocity", 0.8))
			notes.append(Note(pitch_to_midi(note["pitch"]), max(1, int(velocity * 127)),
							  start, start + length))
			duration = max(duration, start + length)

		# 踏板：把与踏板区间重叠的音延长到区间末尾（近似 sustain）
		for pedal in source.get("pedal") or []:
			p_start = float(pedal["start"]) * second_per_beat
			p_end = p_start + float(pedal["duration"]) * second_per_beat
			for item in notes:
				if item.start < p_end and item.end > p_start:
					item.end = max(item.end, min(p_end, item.end + second_per_beat * 0.05))

		track = {
			"role": source.get("role", ["melody", "bass", "harmony", "drums"][min(index, 3)]),
			"instrument": instrument,
			"volume": float(source.get("volume", 1.0)),
			"pan": float(source.get("pan", 0.0)),
			"chorus_direction": 0.0,
			"notes": notes,
			"drum_level": 1.0,
		}
		if instrument == "drums":
			kit = str(source.get("drumKit", "acoustic")).strip().lower()
			if kit not in ("acoustic", "electronic", "lofi", "brush"):
				raise ValueError(f"未知 drumKit：'{kit}'")
			track["kit"] = kit
		tracks.append(track)

	if duration < 1.0:
		raise ValueError("score 至少要 1 秒长")
	return dict(bpm=bpm, bars=int(score.get("bars", 1)), duration=duration,
				master_gain=1.0, tracks=tracks)
