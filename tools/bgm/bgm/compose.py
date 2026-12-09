"""编排：16 步网格 → 四轨音符事件。

对应 `engine.rs`：
- `section_seed()` + 段落轮转   :838-843 / :1608-1626
- `build_legacy_arrangement()`  :1588-1706
- `drum_velocity()`             :1125-1233
- `build_procedural_song()`     :1756-1985
"""

from .definition import Note, Rng, section_seed
from .theory import scale, scale_note

STEPS_PER_BAR = 16

CHORD_CHOICES = [0, 2, 4, 7]
ARP_TONES = [0, 2, 4, 2]  # 根 → 二度 → 四度 → 回落

# ---- 鼓组 16 步权重表（engine.rs:1133-1152）----
HIP_KICK = [1.0, 0, 0, 0.32, 0, 0, 0.72, 0, 0.92, 0, 0, 0.35, 0, 0.58, 0, 0]
HIP_SNARE = [0, 0, 0, 0.12, 1.0, 0, 0, 0, 0, 0, 0.14, 0, 0.94, 0, 0, 0.10]
HIP_HAT = [0.72, 0.32, 0.58, 0.28, 0.68, 0.34, 0.54, 0.30,
		   0.74, 0.32, 0.60, 0.28, 0.70, 0.36, 0.52, 0.30]
JAZZ_KICK = [0.98, 0, 0, 0.38, 0, 0.20, 0.66, 0, 0.82, 0, 0.32, 0, 0, 0.54, 0, 0]
JAZZ_SNARE = [0, 0, 0.14, 0, 1.0, 0, 0, 0.18, 0, 0.10, 0, 0, 0.96, 0, 0.15, 0]
JAZZ_HAT = [0.64, 0.24, 0.52, 0.22, 0.60, 0.26, 0.48, 0.24,
			0.66, 0.24, 0.54, 0.22, 0.62, 0.28, 0.50, 0.24]

# 四声部 → MIDI 键（名字是反的：Bass 敲 kick，Melody 敲 snare）
DRUM_MAP = {
	"bass": (36, 2),
	"melody": (38, 2),
	"harmony": (42, 1),
	"drums": (46, 3),
}
DRUM_VELOCITY_SCALE = {"bass": 110.0, "melody": 105.0, "harmony": 86.0, "drums": 90.0}


def _clamp01(value):
	return min(1.0, max(0.0, value))


def _beat_key(step_seconds, config, step):
	"""槽位 → 起始秒，奇数槽带 swing（engine.rs:1110-1115）。"""
	swing = step_seconds * config["swing"] * 0.46 if step % 2 == 1 else 0.0
	return step * step_seconds + swing


def drum_velocity(config, voice, step, bar, intensity, rhythm_complexity):
	"""鼓力度（engine.rs:1125-1233）。"""
	groove = config["groove"]
	if groove == "standard":
		if voice == "bass":
			if step in (0, 8):
				base = 1.0
			elif intensity > 0.78 and step in (4, 12):
				base = 0.72
			else:
				base = 0.0
		elif voice == "melody":
			base = 1.0 if step in (4, 12) else 0.0
		elif voice == "harmony":
			stride = 1 if rhythm_complexity > 0.70 else config["hat_stride"]
			if step % stride == 0:
				base = 0.72 if step % 4 == 0 else 0.48
			else:
				base = 0.0
		else:  # drums
			base = 0.7 if (step == 14 and intensity > 0.48) else 0.0
		return base * (0.72 + intensity * 0.36)

	tables = {
		("hiphop", "bass"): HIP_KICK,
		("hiphop", "melody"): HIP_SNARE,
		("hiphop", "harmony"): HIP_HAT,
		("jazz_hop", "bass"): JAZZ_KICK,
		("jazz_hop", "melody"): JAZZ_SNARE,
		("jazz_hop", "harmony"): JAZZ_HAT,
	}
	if voice == "drums":
		if groove == "hiphop":
			base = 0.52 if step == 14 else 0.0
		else:  # jazz_hop
			base = 0.42 if (step == 14 and bar % 2 == 1) else 0.0
	else:
		base = tables.get((groove, voice), [0.0] * 16)[step]

	# 三处人工补丁
	if voice == "bass" and step == 15 and bar % 4 == 3:
		base = 0.42 if groove == "hiphop" else 0.34
	if groove == "hiphop" and voice == "harmony" and step == 15 and bar % 2 == 1:
		base = 0.58
	if groove == "jazz_hop" and voice == "melody" and step == 7 and bar % 2 == 1:
		base = 0.12
	return base * (0.72 + intensity * 0.36)


def _arrangement(options):
	"""逐小节填 16 步网格（build_legacy_arrangement）。"""
	total_steps = options.bars * STEPS_PER_BAR
	root_note = 48 + options.root
	notes_in_scale = scale(options.mode)
	config = options.config

	melody_span = 1 if options.rhythm_complexity > 0.72 else config["melody_span"]
	density = _clamp01(config["melody_density"] * (0.55 + options.melody_complexity * 0.65))

	melody = [-1] * total_steps
	melody_age = [0] * total_steps
	bass = [-1] * total_steps
	bass_age = [0] * total_steps
	arp = [-1] * total_steps
	chord_roots = [root_note] * total_steps

	for bar in range(options.bars):
		section_index = (bar // options.bars_per_section) % len(options.structure)
		section = options.structure[section_index]
		bar_in_section = bar % options.bars_per_section
		rng = Rng(section_seed(options.seed, section, bar_in_section, options.variation))

		# 段落字母 → 和弦轮转偏移（A=0, B=1 ...）
		section_offset = max(0, ord(section[:1] or "A") - ord("A"))
		prog_len = len(options.progression)
		chord_degree = options.progression[(bar_in_section + section_offset) % prog_len]
		chord_root = scale_note(root_note, notes_in_scale, chord_degree)
		bar_start = bar * STEPS_PER_BAR

		# 琶音 / 和声
		for local_step in range(STEPS_PER_BAR):
			if config["groove"] == "jazz_hop":
				place = local_step in (0, 3, 6, 10, 14)
			else:
				place = options.intensity > 0.25 or local_step % 2 == 0
			step = bar_start + local_step
			chord_roots[step] = chord_root
			if place:
				arp[step] = scale_note(
					root_note + 12, notes_in_scale, chord_degree + ARP_TONES[local_step % 4]
				)

		# 贝斯
		if config["groove"] == "standard":
			for local_step in range(0, STEPS_PER_BAR, 4):
				moving = options.intensity > 0.58 and local_step == 12
				degree = chord_degree + (4 if moving else 0)
				note = scale_note(root_note - 12, notes_in_scale, degree)
				_fill(bass, bass_age, bar_start + local_step, 4, note)
		else:
			starts = [0, 6, 10, 14] if config["groove"] == "hiphop" else [0, 5, 10, 14]
			spans = [3, 2, 2, 2]
			offsets = [0, 4, 0, 1]
			for index, local_step in enumerate(starts):
				degree = chord_degree + offsets[index]
				note = scale_note(root_note - 12, notes_in_scale, degree)
				_fill(bass, bass_age, bar_start + local_step, spans[index], note)

		# 旋律：唯一真正"随机"的轨道
		for local_step in range(0, STEPS_PER_BAR, melody_span):
			if rng.next() > density:
				continue
			choice = CHORD_CHOICES[int(rng.next() * len(CHORD_CHOICES))]
			if options.melody_complexity > 0.65 and rng.next() < options.melody_complexity * 0.35:
				choice += 1
			note = scale_note(root_note + 12, notes_in_scale, chord_degree + choice)
			if rng.next() < options.melody_complexity * 0.30:
				note += 12
			if options.variation > 0.0 and section != "A" and rng.next() < options.variation * 0.5:
				note += notes_in_scale[1]
			_fill(melody, melody_age, bar_start + local_step, melody_span, note)

	return dict(melody=melody, melody_age=melody_age, bass=bass,
				bass_age=bass_age, arp=arp, chord_roots=chord_roots)


def _fill(notes, ages, start, span, note):
	end = min(start + span, len(notes))
	for index in range(start, end):
		notes[index] = note
		ages[index] = index - start


def _push_sustained(target, notes, ages, step_seconds, velocity, total_duration):
	"""连续相同音高 + age 递增 → 合并成一条长音（engine.rs:1724-1752）。"""
	for step in range(len(notes)):
		if notes[step] < 0 or ages[step] != 0:
			continue
		span = 1
		while (step + span < len(notes)
			   and notes[step + span] == notes[step]
			   and ages[step + span] == span):
			span += 1
		start = step * step_seconds
		target.append(Note(notes[step], velocity, start, min(start + span * step_seconds, total_duration)))


def build_song(options):
	"""把 Composition 变成四轨 Song（build_procedural_song）。"""
	config = options.config
	step_seconds = options.step_seconds
	duration = options.bars * STEPS_PER_BAR * step_seconds
	arr = _arrangement(options)
	notes_in_scale = scale(options.mode)

	melody, bass, harmony, drums = [], [], [], []

	_push_sustained(melody, arr["melody"], arr["melody_age"], step_seconds, 92, duration)
	_push_sustained(bass, arr["bass"], arr["bass_age"], step_seconds, 84, duration)

	# 琶音：断奏 0.72 步
	for step, note in enumerate(arr["arp"]):
		if note >= 0:
			start = step * step_seconds
			harmony.append(Note(note, 66, start, min(start + step_seconds * 0.72, duration)))

	# 和弦垫：整小节，留 4% 空隙；jazz_voicing 额外叠三音/七音
	for bar in range(options.bars):
		step = bar * STEPS_PER_BAR
		root = arr["chord_roots"][step] + 12
		span = STEPS_PER_BAR * step_seconds * 0.96
		start = step * step_seconds
		harmony.append(Note(root, 54, start, min(start + span, duration)))
		if config["jazz_voicing"]:
			third = 4 if options.mode == "major" else 3
			seventh = 11 if options.mode == "major" else 10
			harmony.append(Note(root + third, 44, start, min(start + span, duration)))
			harmony.append(Note(root + seventh, 38, start, min(start + span, duration)))

	# 鼓
	for step in range(options.bars * STEPS_PER_BAR):
		local_step = step % STEPS_PER_BAR
		bar = step // STEPS_PER_BAR
		start = _beat_key(step_seconds, config, step)
		for role, (key, span) in DRUM_MAP.items():
			velocity = drum_velocity(config, role, local_step, bar,
									 options.intensity, options.rhythm_complexity)
			if velocity <= 0:
				continue
			vel = int(velocity * DRUM_VELOCITY_SCALE[role])
			drums.append(Note(key, max(1, vel), start, min(start + span * step_seconds, duration)))
			# 军鼓重音叠一层 clap
			if (role == "melody" and config["groove"] in ("hiphop", "jazz_hop")
					and velocity > 0.7 and options.intensity > 0.62):
				drums.append(Note(39, 62, start, min(start + step_seconds * 0.375, duration)))
		if config["groove"] == "standard":
			if local_step % 4 == 2 and options.intensity > 0.82:
				drums.append(Note(51, 48, start, min(start + step_seconds * 0.5, duration)))
			if local_step >= 13 and options.rhythm_complexity > 0.68:
				drums.append(Note(45 - (local_step - 13) * 2, 70, start,
								  min(start + step_seconds * 70.0 / 120.0, duration)))
			if step % (options.bars_per_section * STEPS_PER_BAR) == 0 and options.intensity > 0.72:
				drums.append(Note(49, 72, start, min(start + step_seconds, duration)))

	# 轨道音量：内置轨 = mix * 2（engine.rs:1905-1972）
	mix_scale = 1.0
	def voice(selection, drum=False):
		"""内置音色 → instrument；SoundFont 预设 → voice=preset + bank/program。"""
		if isinstance(selection, tuple) and selection[0] == "preset":
			return dict(voice="preset", bank=selection[1], program=selection[2],
						instrument="soundfont")
		if drum:
			return dict(voice="builtin", instrument="drums", kit=selection)
		return dict(voice="builtin", instrument=selection)

	tracks = [
		dict(role="melody", **voice(options.lead),
			 volume=config["melody_mix"] * 2.0 * mix_scale, pan=0.18, chorus_direction=1.0,
			 notes=melody, drum_level=1.0),
		dict(role="bass", **voice(options.bass),
			 volume=config["bass_mix"] * 2.0 * mix_scale, pan=0.0, chorus_direction=0.0,
			 notes=bass, drum_level=1.0),
		dict(role="harmony", **voice(options.harmony),
			 volume=config["harmony_mix"] * 2.0 * mix_scale, pan=-0.18, chorus_direction=-1.0,
			 notes=harmony, drum_level=1.0),
		dict(role="drums", **voice(options.drum_preset if options.drum_preset else options.drum_kit,
								   drum=True),
			 volume=2.0 * mix_scale, pan=-0.02, chorus_direction=0.0,
			 notes=drums,
			 drum_level=0.32 + options.intensity * 0.85,
			 render_gain=options.drum_gain),
	]
	return dict(bpm=options.bpm, bars=options.bars, duration=duration,
				master_gain=0.72, tracks=tracks, notes_in_scale=notes_in_scale)
