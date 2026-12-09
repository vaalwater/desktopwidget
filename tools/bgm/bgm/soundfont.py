"""SoundFont 加载（.sf2 原生 PCM / .sf3 Ogg 压缩采样）。

对应 `reference/dora-ssr` 的 `soundfont.rs`：Dora 用 `rustysynth` + 自写的
"sf3 → sf2 内存转换"；这里用纯 Python 解析 RIFF 结构，采样数据沿两条路：

- **sf2**：`smpl` 里就是 16-bit PCM，直接切片，零额外依赖。
- **sf3**：`smpl` 里是逐样本的 Ogg Vorbis 流；借用系统 `ffmpeg` 解码成 PCM，
  首次解码后写入缓存（`~/.cache/bgm/`），之后加载只需读缓存。

采样头（`shdr`）里的 loop 点是**解码后的帧号**（不是压缩字节偏移），
这一点已用 GeneralUser GS 实测确认（loop 13691..13839 落在 13952 帧内）。
"""

import array
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
from pathlib import Path

# ---------------------------------------------------------------- RIFF 基础


def _chunks(data, start, end):
	"""遍历 [start, end) 里的 RIFF chunk，产出 (id, body_start, body_len)。"""
	pos = start
	while pos + 8 <= end:
		cid = data[pos:pos + 4]
		size = struct.unpack_from("<I", data, pos + 4)[0]
		body = pos + 8
		if body + size > end:
			break
		yield cid, body, size
		pos = body + size + (size & 1)


def _list_children(data, body, size):
	"""LIST chunk：跳过 4 字节 subtype。"""
	return _chunks(data, body + 4, body + size)


def _find(data, root, subtype, target):
	"""在 RIFF 顶层 LIST 里找目标 chunk（root 参数保留用于可读性）。"""
	for cid, body, size in _chunks(data, 12, len(data)):
		if cid != b"LIST" or data[body:body + 4] != subtype:
			continue
		for cid2, body2, size2 in _list_children(data, body, size):
			if cid2 == target:
				return body2, size2
	return None


def _read_gen(data, offset):
	"""生成器记录：4 字节 = sfGenOper(WORD) + genAmount(WORD/短整型)。"""
	oper, amount = struct.unpack_from("<HH", data, offset)
	if oper in _SIGNED_GENS and amount >= 0x8000:
		amount -= 0x10000
	return oper, amount


# 这些生成器的 amount 按有符号解释（其余按无符号；keyRange/velRange 是打包的双字节）
_SIGNED_GENS = {17, 48, 51, 52, 58, 33, 34, 35, 36, 37, 38, 39, 40, 41}

# ------------------------------------------------------------------ 常量

GEN_KEY_RANGE = 43
GEN_VEL_RANGE = 44
GEN_INSTRUMENT = 41
GEN_SAMPLE_ID = 53
GEN_SAMPLE_MODES = 54
GEN_COARSE_TUNE = 51
GEN_FINE_TUNE = 52
GEN_ROOT_KEY = 58
GEN_ATTENUATION = 48
GEN_PAN = 17
GEN_DELAY_ENV = 33
GEN_ATTACK_ENV = 34
GEN_HOLD_ENV = 38
GEN_DECAY_ENV = 36
GEN_SUSTAIN_ENV = 37
GEN_RELEASE_ENV = 41

DEFAULT_ENV = {
	"delay": -12000.0,
	"attack": -12000.0,
	"hold": -12000.0,
	"decay": -12000.0,
	"release": -12000.0,
	"sustain": 0.0,
}


def _timecents(value):
	"""timecents → 秒。"""
	if value <= -12000:
		return 0.0005
	return 2.0 ** (float(value) / 1200.0)


class Sample:
	__slots__ = ("index", "name", "rate", "loop_start", "loop_end",
				 "root_key", "correction", "kind", "_pcm", "_f32", "frames")

	def __init__(self, index, name, rate, loop_start, loop_end,
				 root_key, correction, kind, pcm):
		self.index = index
		self.name = name
		self.rate = max(1000, int(rate))
		self.loop_start = loop_start
		self.loop_end = loop_end
		self.root_key = root_key
		self.correction = correction
		self.kind = kind
		self._pcm = pcm  # array('h')，单声道
		self._f32 = None
		self.frames = len(pcm)

	@property
	def loopable(self):
		return 0 <= self.loop_start < self.loop_end <= self.frames and self.loop_end - self.loop_start > 8

	def float_samples(self):
		"""懒加载：int16 → float32 数组（numpy 可用时返回 ndarray）。"""
		if self._f32 is None:
			try:
				import numpy as np
			except ImportError:
				np = None
			if np is not None:
				self._f32 = np.frombuffer(self._pcm.tobytes(), dtype="<i2").astype("float32") / 32768.0
			else:
				self._f32 = [v / 32768.0 for v in self._pcm]
		return self._f32


class Zone:
	"""一个采样区：按键域/力度域命中，叠加生成器参数。"""

	__slots__ = ("key_lo", "key_hi", "vel_lo", "vel_hi", "gens", "sample_id")

	def __init__(self):
		self.key_lo, self.key_hi = 0, 127
		self.vel_lo, self.vel_hi = 0, 127
		self.gens = {}
		self.sample_id = -1


class Preset:
	__slots__ = ("name", "bank", "program", "zones")

	def __init__(self, name, bank, program):
		self.name = name
		self.bank = bank
		self.program = program
		self.zones = []  # 每个元素 (gens 字典, [Zone, ...])

	def __repr__(self):
		return f"Preset(bank={self.bank}, program={self.program}, {self.name!r}, {len(self.zones)} zones)"


class SoundFont:
	"""解析后的音色库：预设表 + 采样表。"""

	def __init__(self, path):
		self.path = Path(path)
		self.presets = {}
		self.samples = []
		self._load()

	# -------------------------------------------------------------- 加载

	def _load(self):
		data = self.path.read_bytes()
		if data[:4] != b"RIFF" or data[8:12] != b"sfbk":
			raise ValueError(f"不是 SoundFont 文件：{self.path}")

		sdta = _find(data, b"sfbk", b"sdta", b"smpl")
		if sdta is None:
			raise ValueError("SoundFont 缺少 sdta/smpl")
		smpl_start, smpl_size = sdta
		smpl = data[smpl_start:smpl_start + smpl_size]

		self._read_samples(data, smpl)
		self._read_presets(data)

	# ------------------------------------------------------------ 采样表

	def _read_samples(self, data, smpl):
		shdr = _find(data, b"sfbk", b"pdta", b"shdr")
		if shdr is None:
			raise ValueError("SoundFont 缺少 pdta/shdr")
		shdr_start, shdr_size = shdr
		count = shdr_size // 46 - 1  # 最后一条是 EOS 哨兵

		compressed = smpl[:4] == b"OggS"
		if compressed:
			pcm_blobs = self._decode_sf3(data, smpl, shdr_start, count)
		else:
			pcm_blobs = None

		for i in range(count):
			rec = shdr_start + i * 46
			name = data[rec:rec + 20].split(b"\x00")[0].decode("latin1", "ignore").strip()
			start, end, loop_start, loop_end, rate = struct.unpack_from("<5I", data, rec + 20)
			root = data[rec + 40]
			correction = struct.unpack_from("<b", data, rec + 41)[0]
			kind = struct.unpack_from("<H", data, rec + 44)[0]

			if compressed:
				pcm = pcm_blobs[i]
			else:
				# sf2：start/end 是帧号，直接在整块 16-bit PCM 上切片
				pcm = array.array("h")
				raw = smpl[start * 2:end * 2]
				pcm.frombytes(raw[: len(raw) - (len(raw) % 2)])

			self.samples.append(Sample(
				index=i, name=name, rate=rate,
				loop_start=loop_start, loop_end=loop_end,
				root_key=root, correction=correction, kind=kind,
				pcm=pcm,
			))

	# ------------------------------------------------------ sf3 解码 / 缓存

	def _cache_paths(self, smpl):
		key = hashlib.sha1(
			f"{self.path.resolve()}|{self.path.stat().st_size}|{len(smpl)}".encode()
		).hexdigest()[:16]
		base = Path(os.environ.get("XDG_CACHE_HOME") or (Path.home() / ".cache")) / "bgm"
		base.mkdir(parents=True, exist_ok=True)
		return base / f"sf3-{key}.pcm", base / f"sf3-{key}.json"

	@staticmethod
	def _ffmpeg():
		return shutil.which("ffmpeg")

	def _decode_sf3(self, data, smpl, shdr_start, count):
		"""把每个样本的 Ogg 段解成 PCM；结果落盘缓存，二次加载直接读。"""
		pcm_path, meta_path = self._cache_paths(smpl)
		meta = None
		if pcm_path.exists() and meta_path.exists():
			try:
				meta = json.loads(meta_path.read_text())
			except (OSError, ValueError):
				meta = None

		if meta and meta.get("samples") and len(meta["samples"]) == count:
			return self._load_cache(shdr_start, count, pcm_path, meta)

		ffmpeg = self._ffmpeg()
		if ffmpeg is None:
			raise RuntimeError(
				"读取 .sf3 需要 ffmpeg（解码 Ogg Vorbis 采样）；"
				"请安装 ffmpeg，或改用未压缩的 .sf2 音色库"
			)

		blobs = []
		offsets = []
		entries = []
		total = 0
		print("[sf]      首次解码 sf3 采样（一次后走缓存）…", file=sys.stderr)

		with open(pcm_path, "wb") as out:
			for i in range(count):
				rec = shdr_start + i * 46
				start, end = struct.unpack_from("<2I", data, rec + 20)
				if end <= start:
					blobs.append(array.array("h"))
					entries.append(dict(offset=total, frames=0, rate=44100))
					offsets.append(total)
					continue
				proc = subprocess.run(
					[ffmpeg, "-hide_banner", "-loglevel", "quiet", "-i", "pipe:0",
					 "-f", "s16le", "-ac", "1", "-"],
					input=smpl[start:end], capture_output=True,
				)
				raw = proc.stdout
				if proc.returncode != 0 or not raw:
					blobs.append(array.array("h"))
					entries.append(dict(offset=total, frames=0, rate=44100))
					continue
				raw = raw[: len(raw) - (len(raw) % 2)]
				pcm = array.array("h")
				pcm.frombytes(raw)
				entry = dict(offset=total, frames=len(pcm), rate=44100)
				entries.append(entry)
				total += len(pcm)
				offsets.append(total)
				out.write(pcm.tobytes())
				blobs.append(pcm)

		meta_path.write_text(json.dumps({"samples": entries}))
		return blobs

	def _load_cache(self, shdr_start, count, pcm_path, meta):
		entries = meta["samples"]
		blob = pcm_path.read_bytes()
		pcm_all = array.array("h")
		pcm_all.frombytes(blob)
		result = []
		for entry in entries:
			off, frames = entry["offset"], entry["frames"]
			chunk = array.array("h", pcm_all[off:off + frames])
			result.append(chunk)
		return result

	# ------------------------------------------------------------ 预设表

	def _read_presets(self, data):
		phdr = _find(data, b"sfbk", b"pdta", b"phdr")
		pbag = _find(data, b"sfbk", b"pdta", b"pbag")
		pgen = _find(data, b"sfbk", b"pdta", b"pgen")
		inst = _find(data, b"sfbk", b"pdta", b"inst")
		ibag = _find(data, b"sfbk", b"pdta", b"ibag")
		igen = _find(data, b"sfbk", b"pdta", b"igen")
		if not all((phdr, pbag, pgen, inst, ibag, igen)):
			raise ValueError("SoundFont 缺少 pdta 的 preset/instrument 层次")

		phdr_s, phdr_n = phdr
		pbag_s, pbag_n = pbag
		pgen_s, pgen_n = pgen
		inst_s, inst_n = inst
		ibag_s, ibag_n = ibag
		igen_s, igen_n = igen

		pbag_count = pbag_n // 4
		ibag_count = ibag_n // 4
		pgen_count = pgen_n // 4
		igen_count = igen_n // 4

		def bag_gens(bag_start, bag_count, total_gens, index):
			"""bag 记录 4 字节：genNdx + modNdx；gen 范围由相邻两条 bag 决定。"""
			a = struct.unpack_from("<H", data, bag_start + index * 4)[0]
			if index + 1 < bag_count:
				b = struct.unpack_from("<H", data, bag_start + (index + 1) * 4)[0]
			else:
				b = total_gens
			return a, b

		def gens(a, b, blob_start):
			return [_read_gen(data, blob_start + k * 4) for k in range(a, min(b, 0x7FFF))]

		def zone_from(a, b, blob_start, instrument_only):
			zone = Zone()
			for oper, amount in gens(a, b, blob_start):
				if oper == GEN_KEY_RANGE:
					zone.key_lo, zone.key_hi = amount & 0xFF, (amount >> 8) & 0xFF
				elif oper == GEN_VEL_RANGE:
					zone.vel_lo, zone.vel_hi = amount & 0xFF, (amount >> 8) & 0xFF
				elif oper == GEN_SAMPLE_ID and instrument_only:
					zone.sample_id = amount
				elif oper == GEN_INSTRUMENT and not instrument_only:
					zone.sample_id = amount  # 预设区里这一位存的是 instrument 索引
				else:
					zone.gens[oper] = amount
			if not instrument_only:
				zone.key_lo, zone.key_hi = _relax_key(zone.key_lo, zone.key_hi)
				zone.vel_lo, zone.vel_hi = _relax_key(zone.vel_lo, zone.vel_hi)
			if zone.key_lo > zone.key_hi:
				zone.key_lo, zone.key_hi = zone.key_hi, zone.key_lo
			if zone.vel_lo > zone.vel_hi:
				zone.vel_lo, zone.vel_hi = zone.vel_hi, zone.vel_lo
			return zone

		preset_count = phdr_n // 38 - 1
		inst_count = inst_n // 22

		# instrument：bag 索引 → 采样区
		inst_zone_cache = {}
		for i in range(inst_count):
			bag_ndx = struct.unpack_from("<H", data, inst_s + i * 22 + 20)[0]
			if i + 1 < inst_count:
				bag_end = struct.unpack_from("<H", data, inst_s + (i + 1) * 22 + 20)[0]
			else:
				bag_end = ibag_count
			zones = []
			for j in range(bag_ndx, min(bag_end, ibag_count)):
				a, b = bag_gens(ibag_s, ibag_count, igen_count, j)
				zone = zone_from(a, b, igen_s, instrument_only=True)
				if zone.sample_id >= 0:
					zones.append(zone)
			inst_zone_cache[i] = zones

		# preset：bag 索引 → instrument
		for i in range(preset_count):
			rec = phdr_s + i * 38
			name = data[rec:rec + 20].split(b"\x00")[0].decode("latin1", "ignore").strip()
			program, bank, bag_ndx = struct.unpack_from("<3H", data, rec + 20)
			preset = Preset(name, bank, program)

			if i + 1 < preset_count:
				bag_end = struct.unpack_from("<H", data, phdr_s + (i + 1) * 38 + 20 + 4)[0]
			else:
				bag_end = pbag_count
			for j in range(bag_ndx, min(bag_end, pbag_count)):
				a, b = bag_gens(pbag_s, pbag_count, pgen_count, j)
				pzone = zone_from(a, b, pgen_s, instrument_only=False)
				inst_index = pzone.sample_id
				if inst_index < 0 or inst_index >= inst_count:
					continue
				preset.zones.append((
					pzone.gens, pzone.key_lo, pzone.key_hi,
					pzone.vel_lo, pzone.vel_hi,
					inst_zone_cache.get(inst_index, []),
				))
			self.presets[(bank, program)] = preset

	# --------------------------------------------------------------- 查询

	def preset(self, bank, program):
		return self.presets.get((bank, program))

	def has_preset(self, bank, program):
		return (bank, program) in self.presets

	def preset_names(self):
		return [(b, p, x.name) for (b, p), x in sorted(self.presets.items())]

	def find_preset(self, keyword):
		"""按名字模糊搜（大小写不敏感），返回 [(bank, program, name)]。"""
		k = keyword.lower()
		return [(b, p, x.name) for (b, p), x in sorted(self.presets.items()) if k in x.name.lower()]


def _relax_key(lo, hi):
	"""预设区缺省 keyRange 时按 SF2 约定为全键盘。"""
	if lo == 0 and hi == 0:
		return 0, 127
	return lo, hi
