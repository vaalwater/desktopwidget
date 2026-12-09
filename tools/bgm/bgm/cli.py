"""命令行入口：python3 -m bgm --style jazz_hop --duration 24 --out ../outputs/x.wav"""

import argparse
import sys

from . import generate


def build_definition(args):
	if args.score:
		raise SystemExit("--score 需要 JSON 文件，请用 examples/score_cue.py 的写法")

	composition = {
		"style": args.style,
		"seed": args.seed,
		"duration": args.duration,
	 "tempo": args.tempo,
		"key": args.key,
		"mode": args.mode,
		"progression": args.progression.split(",") if args.progression else None,
		"structure": args.structure.split(",") if args.structure else None,
	}
	composition = {k: v for k, v in composition.items() if v is not None}

	definition = {
		"output": args.out,
		"synth": {"gm": bool(args.gm)},
		"composition": composition,
		"arrangement": {
			"intensity": args.intensity,
			"barsPerSection": args.bars_per_section,
			"melodyComplexity": args.melody_complexity,
			"rhythmComplexity": args.rhythm_complexity,
			"variation": args.variation,
			"drumGain": args.drum_gain,
		},
		"instruments": {
			"lead": args.lead, "bass": args.bass,
			"harmony": args.harmony, "drums": args.drums,
		},
		"effects": {
			"volume": args.volume,
			"reverb": args.reverb,
			"delay": args.delay,
			"chorus": args.chorus,
			"lowPass": args.lowpass,
			"bitCrush": args.bitcrush,
			"stereo": not args.mono,
		},
	}
	definition["instruments"] = {k: v for k, v in definition["instruments"].items() if v}
	if args.drum_gain is None:
		definition["arrangement"].pop("drumGain", None)
	return definition


def main(argv=None):
	parser = argparse.ArgumentParser(prog="bgm", description="程序化 BGM 生成（Dora SSR 算法的 Python 移植）")
	parser.add_argument("--style", default="jazz_hop",
						help="chiptune / adventure / calm / tense / victory / hiphop / jazz_hop / random")
	parser.add_argument("--seed", type=int, default=2407)
	parser.add_argument("--duration", type=float, default=24.0, help="秒，会被量化到整小节")
	parser.add_argument("--tempo", type=float, default=None, help="60–200，缺省用风格默认")
	parser.add_argument("--key", default="C", help="C C# D … B，或 random")
	parser.add_argument("--mode", default="auto",
						help="auto / major / minor / pentatonic / harmonic_minor / dorian / phrygian / chromatic")
	parser.add_argument("--progression", default=None, help="罗马数字，逗号分隔，如 ii,V,I,vi")
	parser.add_argument("--structure", default=None, help="段落，逗号分隔，如 A,A,B,A")
	parser.add_argument("--intensity", type=float, default=0.72)
	parser.add_argument("--bars-per-section", type=int, default=2)
	parser.add_argument("--melody-complexity", type=float, default=0.5)
	parser.add_argument("--rhythm-complexity", type=float, default=0.55)
	parser.add_argument("--variation", type=float, default=0.35)
	parser.add_argument("--drum-gain", type=float, default=None, help="缺省：内置 1.0 / 采样鼓按风格补")
	parser.add_argument("--lead", default=None)
	parser.add_argument("--bass", default=None)
	parser.add_argument("--harmony", default=None)
	parser.add_argument("--drums", default=None, help="acoustic / electronic / lofi / brush")
	parser.add_argument("--volume", type=float, default=1.0)
	parser.add_argument("--reverb", type=float, default=None)
	parser.add_argument("--delay", type=float, default=None)
	parser.add_argument("--chorus", type=float, default=None)
	parser.add_argument("--lowpass", type=float, default=0.0)
	parser.add_argument("--bitcrush", type=float, default=0.0)
	parser.add_argument("--mono", action="store_true")
	parser.add_argument("--sr", type=int, default=44100)
	parser.add_argument("--ogg", action="store_true", help="额外用 ffmpeg 转 Ogg")
	parser.add_argument("--soundfont", default=None,
						help="音色库路径（.sf2 / .sf3），配合 --lead 0:24 这类 preset 写法")
	parser.add_argument("--gm", action="store_true",
						help="把内置音色按 GM program 映射到音色库（需要 --soundfont）")
	parser.add_argument("--presets", nargs="?", const="", default=None, metavar="KEYWORD",
						help="列出音色库里的预设（可带关键词过滤），需要 --soundfont")
	parser.add_argument("--out", default="../../outputs/bgm.wav")
	parser.add_argument("--score", action="store_true", help=argparse.SUPPRESS)

	args = parser.parse_args(argv)
	if args.presets is not None:
		if not args.soundfont:
			raise SystemExit("--presets 需要配合 --soundfont")
		from .soundfont import SoundFont
		sf = SoundFont(args.soundfont)
		rows = sf.preset_names()
		if args.presets:
			rows = [r for r in rows if args.presets.lower() in r[2].lower()]
		for bank, program, name in rows:
			print(f"{bank}:{program:<4} {name}")
		print(f"-- 共 {len(rows)} 个预设")
		return 0
	if args.reverb is None or args.delay is None or args.chorus is None:
		from .styles import style_config
		config = style_config(args.style)
		args.reverb = config["reverb"] if args.reverb is None else args.reverb
		args.delay = config["delay"] if args.delay is None else args.delay
		args.chorus = config["chorus"] if args.chorus is None else args.chorus

	definition = build_definition(args)
	stats = generate(definition, sr=args.sr, ogg=args.ogg or None,
					 soundfont=args.soundfont)
	return 0 if stats["success"] else 1


if __name__ == "__main__":
	sys.exit(main())
