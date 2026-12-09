"""参数解析与随机数（对应 `engine.rs:507-1094`）。"""

import time

from .styles import (DEFAULT_STYLE, STYLE_ORDER, default_drum_kit,
					 GM_DRUM_BANK, GM_DRUM_PROGRAM, GM_PROGRAM_BY_BUILTIN,
					 SF_DRUM_GAIN, style_config)
from .theory import KEYS, MODES, roman_degree, scale

MIN_SECONDS = 4.0
MIN_BARS = 1
MAX_BARS = 512
MAX_TEMPO = 200.0
MIN_TEMPO = 60.0

BUILTIN_INSTRUMENTS = [
	"square", "pulse", "saw", "triangle", "sine", "organ", "piano",
	"bell", "pluck", "fm", "pad", "sub", "guitar", "strings",
]


class Rng:
	"""Park–Miller LCG：state = state*16807 % 2147483647（engine.rs:507-524）。

	用自研固定 LCG 而不是 Python 的 random，是为了跨语言/跨版本完全可复现。
	"""

	__slots__ = ("state",)

	def __init__(self, seed):
		state = abs(int(seed)) % 2_147_483_647
		self.state = state if state > 0 else 1

	def next(self):
		self.state = self.state * 16_807 % 2_147_483_647
		return (self.state - 1) / 2_147_483_646.0


def section_seed(seed, label, bar, variation):
	"""按 [seed, 段落名, 小节内序号, variation] 派生小节级 seed（engine.rs:838-843）。"""
	h = 0
	for byte in label.encode("ascii", "ignore"):
		h = (h * 31 + byte) % 2_147_483_647
	return seed + h * 131 + bar * 104_729 + int(variation * 10_000) * 8_191


def automatic_seed():
	return int(time.time()) % 1_000_000_000


def _clamp01(value):
	return min(1.0, max(0.0, float(value)))


def _clamp(value, lo, hi):
	return min(hi, max(lo, value))


def parse_preset_text(text, role, drum=False):
	'''解析 'bank:program' 形式的预设写法。'''
	bank_s, _, program_s = str(text).partition(":")
	try:
		bank, program = int(bank_s), int(program_s)
	except ValueError:
		raise ValueError(f"instruments.{role} 的 preset 写法应为 'bank:program'")
	if drum:
		if not (128 <= bank <= 255 and 0 <= program <= 127):
			raise ValueError("打击乐 preset 的 bank 需在 128–255，program 在 0–127")
	elif not (0 <= bank <= 127 and 0 <= program <= 127):
		raise ValueError(f"instruments.{role} 的 bank/program 需在 0–127")
	return ("preset", bank, program)


class Composition:
	"""解析后的 composition，字段语义与 Rust `ResolvedComposition` 对齐。"""

	def __init__(self, **kwargs):
		self.__dict__.update(kwargs)

	def describe(self):
		return (
			f"{self.style} · {self.key} {self.mode} · {self.bpm:g} BPM · "
			f"{self.bars} 小节 / {self.duration:.2f}s · seed {self.seed}"
		)


class Note:
	__slots__ = ("key", "velocity", "start", "end")

	def __init__(self, key, velocity, start, end):
		self.key = max(0, min(127, int(key)))
		self.velocity = max(1, min(127, int(velocity)))
		self.start = start
		self.end = end

	def __repr__(self):
		return f"Note(k={self.key}, v={self.velocity}, {self.start:.3f}-{self.end:.3f})"


def resolve_composition(definition):
	"""校验 + 填默认值。抛 ValueError 表示参数非法（对应 engine.rs 的 Err 分支）。"""
	composition = definition.get("composition")
	if not composition:
		raise ValueError("缺少 composition 段")

	style_in = str(composition.get("style", "")).strip().lower()
	if style_in not in STYLE_ORDER and style_in != "random":
		raise ValueError(f"未知 style：'{style_in}'")

	seed = composition.get("seed")
	if seed is None or not isinstance(seed, (int, float)) or abs(seed) >= 2_147_483_647:
		seed = automatic_seed()
	seed = int(seed)

	# style=random 时用 seed 抽一个（engine.rs:903）
	if style_in == "random":
		rng = Rng(seed)
		style = STYLE_ORDER[int(rng.next() * len(STYLE_ORDER))]
	else:
		style = style_in

	config = style_config(style)

	tempo = composition.get("tempo")
	bpm = _clamp(float(tempo) if tempo is not None else config["bpm"], MIN_TEMPO, MAX_TEMPO)

	duration_req = float(composition.get("duration", 16.0))
	if duration_req < MIN_SECONDS:
		raise ValueError(f"composition.duration 至少 {MIN_SECONDS:g} 秒")

	bar_seconds = 240.0 / bpm
	min_bars = max(1, int(-(-MIN_SECONDS // bar_seconds)))
	bars = max(int(round(duration_req / bar_seconds)), min_bars)
	if bars > MAX_BARS:
		raise ValueError(f"duration 需要的小节数超过上限 {MAX_BARS}")

	key_in = str(composition.get("key", "random")).strip().upper()
	rng_key = Rng(seed)
	if key_in == "RANDOM" or key_in == "RANDOM":
		root = int(rng_key.next() * len(KEYS))
	elif key_in in KEYS:
		root = KEYS.index(key_in)
	else:
		raise ValueError(f"未知 composition.key：'{key_in}'")

	mode_in = str(composition.get("mode", "auto")).strip().lower()
	if mode_in == "auto":
		mode = config["mode"]
	elif mode_in in MODES:
		mode = mode_in
	else:
		raise ValueError(f"未知 composition.mode：'{mode_in}'")

	progression_in = composition.get("progression")
	if progression_in is not None:
		values = []
		for i, item in enumerate(progression_in):
			degree = roman_degree(str(item))
			if degree is None:
				raise ValueError(f"未知 progression[{i}] 和弦：'{item}'")
			values.append(degree)
		if not values:
			raise ValueError("composition.progression 不能为空")
		progression = values
	else:
		progression = list(config["progression"])

	structure_in = composition.get("structure") or ["A", "A", "B", "A"]
	structure = [str(item).strip().upper() for item in structure_in]
	if not structure or any(not item for item in structure):
		raise ValueError("composition.structure 不能为空")

	arrangement = definition.get("arrangement") or {}
	bars_per_section = int(_clamp(float(arrangement.get("barsPerSection", 2)), 1, 8))
	complexity = _clamp01(arrangement.get("melodyComplexity", 0.55))
	rhythm = _clamp01(arrangement.get("rhythmComplexity", 0.45))
	variation = _clamp01(arrangement.get("variation", 0.25))
	intensity = _clamp01(arrangement.get("intensity", 0.6))
	drum_gain_given = "drumGain" in arrangement
	drum_gain = float(arrangement.get("drumGain", 1.0))

	effects_in = definition.get("effects") or definition.get("audio") or {}
	effects = {
		"volume": float(effects_in.get("volume", 1.0)),
		"stereo": bool(effects_in.get("stereo", True)),
		"reverb": _clamp01(effects_in.get("reverb", config["reverb"])),
		"delay": _clamp01(effects_in.get("delay", config["delay"])),
		"chorus": _clamp01(effects_in.get("chorus", config["chorus"])),
		"distortion": _clamp01(effects_in.get("distortion", config["distortion"])),
		"bitCrush": _clamp01(effects_in.get("bitCrush", 0.0)),
		"lowPass": _clamp01(effects_in.get("lowPass", 0.0)),
	}

	instruments = definition.get("instruments") or {}
	synth_cfg = definition.get("synth") or {}
	gm_mode = bool(synth_cfg.get("gm"))

	def pick(role, fallback):
		value = instruments.get(role)
		if value is None:
			return fallback
		if isinstance(value, dict):
			# SoundFont 预设：{bank, program}
			bank = value.get("bank")
			program = value.get("program")
			if bank is None or program is None:
				raise ValueError(f"instruments.{role} 的 preset 需要同时给 bank 与 program")
			bank, program = int(bank), int(program)
			if not (0 <= bank <= 127 and 0 <= program <= 127):
				raise ValueError(f"instruments.{role} 的 bank/program 需在 0–127")
			return ("preset", bank, program)
		name = str(value).strip().lower()
		if name == "auto":
			return fallback
		if ":" in name:
			return parse_preset_text(name, role)
		if name not in BUILTIN_INSTRUMENTS:
			raise ValueError(f"未知 instruments.{role}：'{name}'")
		return name

	lead = pick("lead", config["lead"])
	bass = pick("bass", config["bass"])
	harmony = pick("harmony", config["harmony"])
	drums_in = instruments.get("drums")
	drum_preset = None
	if isinstance(drums_in, dict):
		bank = drums_in.get("bank")
		program = drums_in.get("program")
		if bank is None or program is None:
			raise ValueError("instruments.drums 的 preset 需要同时给 bank 与 program")
		bank, program = int(bank), int(program)
		if not (128 <= bank <= 255 and 0 <= program <= 127):
			raise ValueError("打击乐 preset 的 bank 需在 128–255，program 在 0–127")
		drum_preset = ("preset", bank, program)
		drum_kit = None
	elif isinstance(drums_in, str) and ":" in drums_in:
		drum_preset = parse_preset_text(drums_in, "drums", drum=True)
		drum_kit = None
	elif drums_in is None or str(drums_in).strip().lower() == "auto":
		drum_kit = default_drum_kit(style)
	else:
		kit = str(drums_in).strip().lower()
		if kit not in ("acoustic", "electronic", "lofi", "brush"):
			raise ValueError(f"未知鼓组：'{kit}'")
		drum_kit = kit

	# synth.gm = true：把内置音色名按 GM program 换成 SoundFont 预设（--gm）
	if gm_mode:
		lead = ("preset", 0, GM_PROGRAM_BY_BUILTIN.get(lead, 80)) if isinstance(lead, str) else lead
		bass = ("preset", 0, GM_PROGRAM_BY_BUILTIN.get(bass, 80)) if isinstance(bass, str) else bass
		harmony = ("preset", 0, GM_PROGRAM_BY_BUILTIN.get(harmony, 80)) if isinstance(harmony, str) else harmony
		if drum_preset is None:
			drum_preset = ("preset", GM_DRUM_BANK, GM_DRUM_PROGRAM.get(drum_kit, 0))
			drum_kit = None

	# 采样鼓在 SoundFont 里电平偏低：用户没显式给 drumGain 时按风格补
	if drum_preset is not None and not drum_gain_given:
		drum_gain = SF_DRUM_GAIN.get(style, 1.0)

	return Composition(
		style=style,
		seed=seed,
		bpm=bpm,
		bars=bars,
		key=KEYS[root],
		root=root,
		mode=mode,
		progression=progression,
		structure=structure,
		bars_per_section=bars_per_section,
		melody_complexity=complexity,
		rhythm_complexity=rhythm,
		variation=variation,
		intensity=intensity,
		drum_gain=drum_gain,
		lead=lead,
		bass=bass,
		harmony=harmony,
		drum_kit=drum_kit,
		drum_preset=drum_preset,
		effects=effects,
		config=config,
		duration=bars * 240.0 / bpm,
		step_seconds=60.0 / bpm / 4.0,
	)
