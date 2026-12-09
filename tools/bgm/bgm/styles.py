"""风格参数表（7 种）。

完全照抄 `engine.rs:539-724` 的数值；`chiptune` 在原引擎里没有独立分支，
落在最后的 `_ =>` 兜底臂，这里同样处理。
"""

STYLES = {
	"adventure": dict(
		bpm=124, mode="major", progression=[0, 3, 4, 0], melody_span=2,
		melody_density=0.82, lead="strings", bass="triangle", harmony="organ",
		groove="standard", hat_stride=2, swing=0.0, jazz_voicing=False,
		melody_mix=0.28, bass_mix=0.24, harmony_mix=0.15, drum_mix=0.22, pad_mix=0.035,
		kick_weight=1.0, snare_weight=1.0, drum_drive=1.0,
		reverb=0.16, delay=0.10, chorus=0.18, distortion=0.04,
	),
	"calm": dict(
		bpm=84, mode="pentatonic", progression=[0, 4, 3, 4], melody_span=4,
		melody_density=0.72, lead="bell", bass="sub", harmony="pad",
		groove="standard", hat_stride=4, swing=0.0, jazz_voicing=False,
		melody_mix=0.30, bass_mix=0.20, harmony_mix=0.18, drum_mix=0.10, pad_mix=0.10,
		kick_weight=1.0, snare_weight=1.0, drum_drive=1.0,
		reverb=0.34, delay=0.16, chorus=0.28, distortion=0.0,
	),
	"tense": dict(
		bpm=152, mode="minor", progression=[0, 5, 6, 4], melody_span=2,
		melody_density=0.88, lead="saw", bass="saw", harmony="pulse",
		groove="standard", hat_stride=1, swing=0.0, jazz_voicing=False,
		melody_mix=0.24, bass_mix=0.29, harmony_mix=0.15, drum_mix=0.26, pad_mix=0.035,
		kick_weight=1.0, snare_weight=1.0, drum_drive=1.0,
		reverb=0.10, delay=0.08, chorus=0.10, distortion=0.20,
	),
	"victory": dict(
		bpm=148, mode="major", progression=[0, 3, 4, 0], melody_span=2,
		melody_density=0.92, lead="square", bass="triangle", harmony="organ",
		groove="standard", hat_stride=2, swing=0.0, jazz_voicing=False,
		melody_mix=0.31, bass_mix=0.22, harmony_mix=0.18, drum_mix=0.24, pad_mix=0.035,
		kick_weight=1.0, snare_weight=1.0, drum_drive=1.0,
		reverb=0.22, delay=0.12, chorus=0.16, distortion=0.04,
	),
	"hiphop": dict(
		bpm=92, mode="minor", progression=[0, 5, 3, 4], melody_span=4,
		melody_density=0.58, lead="pluck", bass="sub", harmony="pad",
		groove="hiphop", hat_stride=1, swing=0.52, jazz_voicing=False,
		melody_mix=0.22, bass_mix=0.30, harmony_mix=0.14, drum_mix=0.46, pad_mix=0.045,
		kick_weight=1.10, snare_weight=1.12, drum_drive=1.65,
		reverb=0.10, delay=0.08, chorus=0.12, distortion=0.08,
	),
	"jazz_hop": dict(
		bpm=88, mode="dorian", progression=[1, 4, 0, 5], melody_span=4,
		melody_density=0.62, lead="guitar", bass="sub", harmony="piano",
		groove="jazz_hop", hat_stride=1, swing=0.62, jazz_voicing=True,
		melody_mix=0.20, bass_mix=0.28, harmony_mix=0.22, drum_mix=0.46, pad_mix=0.085,
		kick_weight=1.18, snare_weight=1.24, drum_drive=1.85,
		reverb=0.18, delay=0.10, chorus=0.20, distortion=0.04,
	),
}

# 兜底风格：chiptune 及任何未知 style
DEFAULT_STYLE = dict(
	bpm=138, mode="major", progression=[0, 4, 5, 3], melody_span=2,
	melody_density=0.86, lead="square", bass="saw", harmony="pulse",
	groove="standard", hat_stride=2, swing=0.0, jazz_voicing=False,
	melody_mix=0.28, bass_mix=0.25, harmony_mix=0.16, drum_mix=0.22, pad_mix=0.035,
	kick_weight=1.0, snare_weight=1.0, drum_drive=1.0,
	reverb=0.10, delay=0.08, chorus=0.12, distortion=0.06,
)

STYLE_ORDER = ["chiptune", "adventure", "calm", "tense", "victory", "hiphop", "jazz_hop"]

# 风格 → 默认鼓组（engine.rs:726-733）
DEFAULT_DRUM_KIT = {
	"hiphop": "electronic",
	"jazz_hop": "lofi",
	"calm": "brush",
}

# 鼓 bus 参数（builtin.rs:443-448）
DRUM_BUS = {
	"acoustic": (0.24, 1.0),
	"electronic": (0.46, 1.65),
	"lofi": (0.46, 1.85),
	"brush": (0.20, 1.0),
}

KICK_WEIGHT = {"electronic": 1.10, "lofi": 1.18}
SNARE_WEIGHT = {"electronic": 1.12, "lofi": 1.24}


def style_config(style):
	"""取风格参数；未知风格（含 chiptune）用兜底表。"""
	return STYLES.get(style, DEFAULT_STYLE)


def default_drum_kit(style):
	return DEFAULT_DRUM_KIT.get(style, "acoustic")


# 内置音色 → GM program（builtin.rs 的 `midi_program`），--gm 时据此走 SoundFont
GM_PROGRAM_BY_BUILTIN = {
	"square": 80, "pulse": 80, "saw": 81, "triangle": 80, "sine": 80,
	"organ": 16, "piano": 0, "bell": 14, "pluck": 45, "fm": 5,
	"pad": 88, "sub": 38, "guitar": 24, "strings": 48,
}

# 鼓组 → 打击乐预设（SoundFont 的 bank 128）
GM_DRUM_BANK = 128
GM_DRUM_PROGRAM = {"acoustic": 0, "electronic": 24, "lofi": 26, "brush": 40}

# 采样鼓的默认增益：SoundFont 打击乐电平偏低，按风格补（沿用 Dora 的取值）
SF_DRUM_GAIN = {"jazz_hop": 8.0, "hiphop": 6.0}
