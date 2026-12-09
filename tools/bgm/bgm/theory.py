"""乐理基础：调名、音阶、音级换算。

对应 Dora SSR `engine.rs`：
- `KEY_NAMES`      engine.rs:68-70
- `scale()`        engine.rs:805-815
- `scale_note()`   engine.rs:817-822
- `roman_degree()` engine.rs:824-836
"""

KEYS = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

SCALES = {
	"major": [0, 2, 4, 5, 7, 9, 11],
	"minor": [0, 2, 3, 5, 7, 8, 10],
	"pentatonic": [0, 2, 4, 7, 9],
	"harmonic_minor": [0, 2, 3, 5, 7, 8, 11],
	"dorian": [0, 2, 3, 5, 7, 9, 10],
	"phrygian": [0, 1, 3, 5, 7, 8, 10],
	"chromatic": [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11],
}

MODES = ["major", "minor", "pentatonic", "harmonic_minor", "dorian", "phrygian", "chromatic"]

ROMAN = {"I": 0, "II": 1, "III": 2, "IV": 3, "V": 4, "VI": 5, "VII": 6}


def scale(mode):
	"""取音阶；未知模式回落到大调（与 Rust 的 `_ =>` 分支一致）。"""
	return SCALES.get(mode, SCALES["major"])


def scale_note(root, notes, degree):
	"""音级 → MIDI 音高。degree 可为负或超过音阶长度，自动跨八度。"""
	length = len(notes)
	octave = degree // length
	index = degree % length
	return root + octave * 12 + notes[index]


def roman_degree(text):
	"""罗马数字 → 音级索引。开头的 b / # 会被丢弃（原引擎同样忽略）。"""
	normalized = text.strip().lstrip("b#").upper()
	return ROMAN.get(normalized)


def midi_to_name(key):
	"""MIDI → 音名，便于调试输出。"""
	names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
	octave = (key // 12) - 1
	return f"{names[key % 12]}{octave}"
