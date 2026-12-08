//! 桌面宠的 3D 渲染器（Lane 3）。
//!
//! 与 [`crate::PetRenderer`]（球内 2D 剪影）完全独立：自己一套 pipeline、深度缓冲、
//! 蒙皮 uniform。输入仍然是 [`PetPose`]，只按 `motion` 由壳决定画哪一个。
//!
//! 模型：CC0（Quaternius，poly.pizza）的 glTF 蒙皮网格，跟 crate 一起打包，不联网。
//! 动画：播放模型自带 clip（Walk / Gallop / Eating / Idle …），动作 → clip 的映射见
//! [`clip_for`]；Jump / Hop / Spin 在 clip 之上叠一点位移与旋转。

use da_types::pet::{PetAction, PetPose};
use std::collections::HashMap;

// ---------------------------------------------------------------- 数学

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct V3(pub f32, pub f32, pub f32);

impl V3 {
    const ZERO: V3 = V3(0.0, 0.0, 0.0);
    fn add(self, o: V3) -> V3 {
        V3(self.0 + o.0, self.1 + o.1, self.2 + o.2)
    }
    fn sub(self, o: V3) -> V3 {
        V3(self.0 - o.0, self.1 - o.1, self.2 - o.2)
    }
    fn mul(self, k: f32) -> V3 {
        V3(self.0 * k, self.1 * k, self.2 * k)
    }
    fn dot(self, o: V3) -> f32 {
        self.0 * o.0 + self.1 * o.1 + self.2 * o.2
    }
    fn cross(self, o: V3) -> V3 {
        V3(
            self.1 * o.2 - self.2 * o.1,
            self.2 * o.0 - self.0 * o.2,
            self.0 * o.1 - self.1 * o.0,
        )
    }
    fn len(self) -> f32 {
        self.dot(self).sqrt()
    }
    fn norm(self) -> V3 {
        let l = self.len();
        if l < 1e-8 {
            V3(0.0, 1.0, 0.0)
        } else {
            self.mul(1.0 / l)
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Q(pub [f32; 4]); // x, y, z, w

impl Q {
    const ID: Q = Q([0.0, 0.0, 0.0, 1.0]);
    fn norm(self) -> Q {
        let [x, y, z, w] = self.0;
        let l = (x * x + y * y + z * z + w * w).sqrt().max(1e-8);
        Q([x / l, y / l, z / l, w / l])
    }
    fn rot_y(rad: f32) -> Q {
        let h = rad * 0.5;
        Q([0.0, h.sin(), 0.0, h.cos()])
    }
    fn rot_x(rad: f32) -> Q {
        let h = rad * 0.5;
        Q([h.sin(), 0.0, 0.0, h.cos()])
    }
    fn mul(self, o: Q) -> Q {
        let [ax, ay, az, aw] = self.0;
        let [bx, by, bz, bw] = o.0;
        Q([
            aw * bx + ax * bw + ay * bz - az * by,
            aw * by - ax * bz + ay * bw + az * bx,
            aw * bz + ax * by - ay * bx + az * bw,
            aw * bw - ax * bx - ay * by - az * bz,
        ])
    }
    fn nlerp(self, o: Q, t: f32) -> Q {
        let mut b = o;
        let d = self.0[0] * b.0[0] + self.0[1] * b.0[1] + self.0[2] * b.0[2] + self.0[3] * b.0[3];
        if d < 0.0 {
            b = Q([-b.0[0], -b.0[1], -b.0[2], -b.0[3]]);
        }
        Q([
            self.0[0] + (b.0[0] - self.0[0]) * t,
            self.0[1] + (b.0[1] - self.0[1]) * t,
            self.0[2] + (b.0[2] - self.0[2]) * t,
            self.0[3] + (b.0[3] - self.0[3]) * t,
        ])
        .norm()
    }
    fn mat(self) -> M4 {
        let [x, y, z, w] = self.0;
        let (xx, yy, zz) = (x * x, y * y, z * z);
        let (xy, xz, yz) = (x * y, x * z, y * z);
        let (wx, wy, wz) = (w * x, w * y, w * z);
        M4([
            [1.0 - 2.0 * (yy + zz), 2.0 * (xy + wz), 2.0 * (xz - wy), 0.0],
            [2.0 * (xy - wz), 1.0 - 2.0 * (xx + zz), 2.0 * (yz + wx), 0.0],
            [2.0 * (xz + wy), 2.0 * (yz - wx), 1.0 - 2.0 * (xx + yy), 0.0],
            [0.0, 0.0, 0.0, 1.0],
        ])
    }
}

/// 列主序 4×4（与 WGSL 的 mat4x4 一致）。
#[derive(Clone, Copy, Debug)]
pub struct M4(pub [[f32; 4]; 4]);

impl M4 {
    pub const ID: M4 = M4([
        [1.0, 0.0, 0.0, 0.0],
        [0.0, 1.0, 0.0, 0.0],
        [0.0, 0.0, 1.0, 0.0],
        [0.0, 0.0, 0.0, 1.0],
    ]);

    fn mul(self, o: M4) -> M4 {
        let a = self.0;
        let b = o.0;
        let mut r = [[0.0f32; 4]; 4];
        for c in 0..4 {
            for row in 0..4 {
                r[c][row] = a[0][row] * b[c][0]
                    + a[1][row] * b[c][1]
                    + a[2][row] * b[c][2]
                    + a[3][row] * b[c][3];
            }
        }
        M4(r)
    }

    fn trs(t: V3, r: Q, s: V3) -> M4 {
        let m = r.mat();
        let mut o = m;
        for row in 0..3 {
            o.0[0][row] *= s.0;
            o.0[1][row] *= s.1;
            o.0[2][row] *= s.2;
        }
        o.0[3] = [t.0, t.1, t.2, 1.0];
        o
    }

    /// 仿射逆（只用于烘焙，非仿射输入不保证正确）。
    fn inv_affine(self) -> M4 {
        let a = self.0;
        let (m00, m01, m02) = (a[0][0], a[1][0], a[2][0]);
        let (m10, m11, m12) = (a[0][1], a[1][1], a[2][1]);
        let (m20, m21, m22) = (a[0][2], a[1][2], a[2][2]);
        let det = m00 * (m11 * m22 - m12 * m21) - m01 * (m10 * m22 - m12 * m20)
            + m02 * (m10 * m21 - m11 * m20);
        let d = if det.abs() < 1e-12 { 1e-12 } else { det };
        let i00 = (m11 * m22 - m12 * m21) / d;
        let i01 = (m02 * m21 - m01 * m22) / d;
        let i02 = (m01 * m12 - m02 * m11) / d;
        let i10 = (m12 * m20 - m10 * m22) / d;
        let i11 = (m00 * m22 - m02 * m20) / d;
        let i12 = (m02 * m10 - m00 * m12) / d;
        let i20 = (m10 * m21 - m11 * m20) / d;
        let i21 = (m01 * m20 - m00 * m21) / d;
        let i22 = (m00 * m11 - m01 * m10) / d;
        let t = [a[3][0], a[3][1], a[3][2]];
        M4([
            [i00, i10, i20, 0.0],
            [i01, i11, i21, 0.0],
            [i02, i12, i22, 0.0],
            [
                -(i00 * t[0] + i01 * t[1] + i02 * t[2]),
                -(i10 * t[0] + i11 * t[1] + i12 * t[2]),
                -(i20 * t[0] + i21 * t[1] + i22 * t[2]),
                1.0,
            ],
        ])
    }

    fn xform(self, p: V3) -> V3 {
        let x = self.0[0][0] * p.0 + self.0[1][0] * p.1 + self.0[2][0] * p.2 + self.0[3][0];
        let y = self.0[0][1] * p.0 + self.0[1][1] * p.1 + self.0[2][1] * p.2 + self.0[3][1];
        let z = self.0[0][2] * p.0 + self.0[1][2] * p.1 + self.0[2][2] * p.2 + self.0[3][2];
        V3(x, y, z)
    }

    fn perspective(fovy: f32, aspect: f32, near: f32, far: f32) -> M4 {
        let f = 1.0 / (fovy * 0.5).tan();
        M4([
            [f / aspect, 0.0, 0.0, 0.0],
            [0.0, f, 0.0, 0.0],
            [0.0, 0.0, far / (near - far), -1.0],
            [0.0, 0.0, near * far / (near - far), 0.0],
        ])
    }

    fn look_at(eye: V3, target: V3, up: V3) -> M4 {
        let f = target.sub(eye).norm();
        let s = f.cross(up).norm();
        let u = s.cross(f);
        M4([
            [s.0, u.0, -f.0, 0.0],
            [s.1, u.1, -f.1, 0.0],
            [s.2, u.2, -f.2, 0.0],
            [-s.dot(eye), -u.dot(eye), f.dot(eye), 1.0],
        ])
    }
}

// ---------------------------------------------------------------- glTF 数据

#[derive(Clone)]
struct Node {
    parent: i32,
    t: V3,
    r: Q,
    s: V3,
    children: Vec<usize>,
}

struct Channel {
    node: usize,
    /// 0 = 平移，1 = 旋转，2 = 缩放
    path: u8,
    times: Vec<f32>,
    /// 平移/缩放 3 个 f32一组；旋转 4 个一组
    values: Vec<f32>,
    step: bool,
}

struct Clip {
    name: String,
    duration: f32,
    channels: Vec<Channel>,
}

#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct Vertex {
    pos: [f32; 3],
    nrm: [f32; 3],
    joints: [u32; 4],
    weights: [f32; 4],
    col: [f32; 3],
    uv: [f32; 2],
}

/// 一只动物的 3D 网格 + 骨骼 + 动画。
pub struct Model {
    vertices: Vec<Vertex>,
    vbuf: wgpu::Buffer,
    ibuf: wgpu::Buffer,
    indices: u32,
    nodes: Vec<Node>,
    joint_nodes: Vec<usize>,
    inv_bind: Vec<M4>,
    clips: Vec<Clip>,
    by_name: HashMap<String, usize>,
    /// bind pose → 归一化（高度 1、脚底 y=0、水平居中、面朝 +Z）
    norm: M4,
    /// 这只自己的 bind group（同一份 globals/bones + 自己的贴图）
    bg: wgpu::BindGroup,
    /// 有没有贴图（片元里据此决定是否采样）
    has_tex: bool,
    /// 静态模型合成骨骼（蟹这类没绑骨的）
    static_rig: bool,
    pub kinds_ok: bool,
}

fn accessor_f32(json: &serde_json::Value, bin: &[u8], idx: usize) -> Vec<f32> {
    let acc = &json["accessors"][idx];
    let count = acc["count"].as_u64().unwrap_or(0) as usize;
    let ncomp = match acc["type"].as_str().unwrap_or("SCALAR") {
        "SCALAR" => 1,
        "VEC2" => 2,
        "VEC3" => 3,
        "VEC4" => 4,
        "MAT4" => 16,
        _ => 1,
    };
    let bv = &json["bufferViews"][acc["bufferView"].as_u64().unwrap() as usize];
    let base = bv["byteOffset"].as_u64().unwrap_or(0) as usize
        + acc["byteOffset"].as_u64().unwrap_or(0) as usize;
    let stride = bv["byteStride"]
        .as_u64()
        .map(|s| s as usize)
        .unwrap_or(ncomp * 4);
    let mut out = Vec::with_capacity(count * ncomp);
    for i in 0..count {
        let off = base + i * stride;
        for c in 0..ncomp {
            let p = off + c * 4;
            if p + 4 > bin.len() {
                out.push(0.0);
                continue;
            }
            out.push(f32::from_le_bytes([
                bin[p],
                bin[p + 1],
                bin[p + 2],
                bin[p + 3],
            ]));
        }
    }
    out
}

fn accessor_u32(json: &serde_json::Value, bin: &[u8], idx: usize) -> Vec<u32> {
    let acc = &json["accessors"][idx];
    let count = acc["count"].as_u64().unwrap_or(0) as usize;
    let ncomp = count_components(&acc["type"]);
    let ct = acc["componentType"].as_u64().unwrap_or(5125);
    let bv = &json["bufferViews"][acc["bufferView"].as_u64().unwrap() as usize];
    let base = bv["byteOffset"].as_u64().unwrap_or(0) as usize
        + acc["byteOffset"].as_u64().unwrap_or(0) as usize;
    let size = if ct == 5121 {
        1
    } else if ct == 5123 {
        2
    } else {
        4
    };
    let stride = bv["byteStride"]
        .as_u64()
        .map(|s| s as usize)
        .unwrap_or(ncomp * size);
    let mut out = Vec::with_capacity(count * ncomp);
    for i in 0..count {
        for c in 0..ncomp {
            let p = base + i * stride + c * size;
            out.push(match size {
                1 => bin[p] as u32,
                2 => u16::from_le_bytes([bin[p], bin[p + 1]]) as u32,
                _ => u32::from_le_bytes([bin[p], bin[p + 1], bin[p + 2], bin[p + 3]]),
            });
        }
    }
    out
}

/// 任意数值 accessor → f32（法线/权重可能是 u8/u16 归一化）。
fn accessor_num_f32(json: &serde_json::Value, bin: &[u8], idx: usize) -> Vec<f32> {
    let acc = &json["accessors"][idx];
    let ct = acc["componentType"].as_u64().unwrap_or(5126);
    if ct == 5126 {
        return accessor_f32(json, bin, idx);
    }
    let count = acc["count"].as_u64().unwrap_or(0) as usize;
    let ncomp = count_components(&acc["type"]);
    let bv = &json["bufferViews"][acc["bufferView"].as_u64().unwrap() as usize];
    let base = bv["byteOffset"].as_u64().unwrap_or(0) as usize
        + acc["byteOffset"].as_u64().unwrap_or(0) as usize;
    let size = if ct == 5121 {
        1
    } else if ct == 5123 {
        2
    } else {
        4
    };
    let stride = bv["byteStride"]
        .as_u64()
        .map(|s| s as usize)
        .unwrap_or(ncomp * size);
    let scale = if acc["normalized"].as_bool().unwrap_or(false) {
        if ct == 5121 {
            1.0 / 255.0
        } else if ct == 5123 {
            1.0 / 65535.0
        } else {
            1.0
        }
    } else {
        1.0
    };
    let mut out = Vec::with_capacity(count * ncomp);
    for i in 0..count {
        let p = base + i * stride;
        for c in 0..ncomp {
            let q = p + c * size;
            let v = match size {
                1 => bin[q] as f32,
                2 => u16::from_le_bytes([bin[q], bin[q + 1]]) as f32,
                _ => f32::from_le_bytes([bin[q], bin[q + 1], bin[q + 2], bin[q + 3]]),
            };
            out.push(v * scale);
        }
    }
    out
}

fn count_components(t: &serde_json::Value) -> usize {
    match t.as_str().unwrap_or("SCALAR") {
        "SCALAR" => 1,
        "VEC2" => 2,
        "VEC3" => 3,
        "VEC4" => 4,
        "MAT4" => 16,
        _ => 1,
    }
}

fn split_glb(bytes: &[u8]) -> (serde_json::Value, &[u8]) {
    let mut off = 12usize;
    let mut json = serde_json::Value::Null;
    let mut bin: &[u8] = &[];
    while off + 8 <= bytes.len() {
        let len = u32::from_le_bytes([bytes[off], bytes[off + 1], bytes[off + 2], bytes[off + 3]])
            as usize;
        let ty = u32::from_le_bytes([
            bytes[off + 4],
            bytes[off + 5],
            bytes[off + 6],
            bytes[off + 7],
        ]);
        let start = off + 8;
        let end = (start + len).min(bytes.len());
        if ty == 0x4E4F_534A {
            json = serde_json::from_slice(&bytes[start..end]).expect("glb: json chunk 解析失败");
        } else if ty == 0x004E_4942 {
            bin = &bytes[start..end];
        }
        off = start + len + ((4 - len % 4) % 4);
    }
    (json, bin)
}

/// 取模型的第一张 baseColor 贴图（GLB 内嵌 PNG），解成一张 2D 纹理。
/// 没有贴图就返回 1×1 白图，让片元分支统一。
fn load_albedo_texture(
    device: &wgpu::Device,
    queue: &wgpu::Queue,
    json: &serde_json::Value,
    bin: &[u8],
) -> (wgpu::TextureView, bool) {
    let mut pixels: Option<(u32, u32, Vec<u8>)> = None;
    // material → baseColorTexture → texture → source → image
    if let Some(mats) = json["materials"].as_array() {
        'outer: for m in mats {
            let ti = match m["pbrMetallicRoughness"]["baseColorTexture"]["index"].as_u64() {
                Some(v) => v as usize,
                None => continue,
            };
            let src = match json["textures"][ti]["source"].as_u64() {
                Some(v) => v as usize,
                None => continue,
            };
            let img = &json["images"][src];
            let bv = match img["bufferView"].as_u64() {
                Some(v) => v as usize,
                None => continue,
            };
            let view = &json["bufferViews"][bv];
            let off = view["byteOffset"].as_u64().unwrap_or(0) as usize;
            let len = view["byteLength"].as_u64().unwrap_or(0) as usize;
            if off + len > bin.len() {
                continue;
            }
            let bytes = &bin[off..off + len];
            let dec = png::Decoder::new(std::io::Cursor::new(bytes));
            let mut reader = match dec.read_info() {
                Ok(r) => r,
                Err(_) => continue,
            };
            let mut buf = vec![0u8; reader.output_buffer_size().unwrap_or(0)];
            let info = match reader.next_frame(&mut buf) {
                Ok(i) => i,
                Err(_) => continue,
            };
            let ct = info.color_type;
            let n = info.width as usize * info.height as usize;
            let mut rgba = Vec::with_capacity(n * 4);
            match ct {
                png::ColorType::Rgba => rgba.extend_from_slice(&buf[..n * 4]),
                png::ColorType::Rgb => {
                    for i in 0..n {
                        rgba.extend_from_slice(&buf[i * 3..i * 3 + 3]);
                        rgba.push(255);
                    }
                }
                png::ColorType::Grayscale => {
                    for i in 0..n {
                        let g = buf[i];
                        rgba.extend_from_slice(&[g, g, g, 255]);
                    }
                }
                png::ColorType::GrayscaleAlpha => {
                    for i in 0..n {
                        let g = buf[i * 2];
                        rgba.extend_from_slice(&[g, g, g, buf[i * 2 + 1]]);
                    }
                }
                _ => {
                    // 调色板图：按索引查表
                    let pal = reader.info().palette.clone().unwrap_or_default();
                    for i in 0..n {
                        let idx = buf[i] as usize;
                        if pal.len() >= (idx + 1) * 3 {
                            rgba.extend_from_slice(&pal[idx * 3..idx * 3 + 3]);
                        } else {
                            rgba.extend_from_slice(&[255, 255, 255]);
                        }
                        rgba.push(255);
                    }
                }
            }
            pixels = Some((info.width, info.height, rgba));
            break 'outer;
        }
    }

    let (w, h, data) = pixels.clone().unwrap_or((1, 1, vec![255, 255, 255, 255]));
    let tex = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("da-pet3d albedo"),
        size: wgpu::Extent3d {
            width: w.max(1),
            height: h.max(1),
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        // 用非 sRGB：模型色值本来就是按"直接取值"调的，走 sRGB 解码会整体偏暗
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    queue.write_texture(
        wgpu::ImageCopyTexture {
            texture: &tex,
            mip_level: 0,
            origin: wgpu::Origin3d::ZERO,
            aspect: wgpu::TextureAspect::All,
        },
        &data,
        wgpu::ImageDataLayout {
            offset: 0,
            bytes_per_row: Some(4 * w.max(1)),
            rows_per_image: Some(h.max(1)),
        },
        wgpu::Extent3d {
            width: w.max(1),
            height: h.max(1),
            depth_or_array_layers: 1,
        },
    );
    (
        tex.create_view(&wgpu::TextureViewDescriptor::default()),
        pixels.is_some(),
    )
}

impl Model {
    fn load(
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        glb: &[u8],
        skip: &'static [&'static str],
        static_rig: bool,
        globals: &wgpu::Buffer,
        bones: &wgpu::Buffer,
        bgl: &wgpu::BindGroupLayout,
    ) -> Model {
        let (json, bin) = split_glb(glb);
        // 调试用：DA_PET3D_SKIP=Black,White 临时去掉某几个材质
        let skip_env: Vec<String> = std::env::var("DA_PET3D_SKIP")
            .map(|v| {
                v.split(',')
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default();

        // 节点
        let mut nodes: Vec<Node> = Vec::new();
        if let Some(arr) = json["nodes"].as_array() {
            for _ in arr {
                nodes.push(Node {
                    parent: -1,
                    t: V3::ZERO,
                    r: Q::ID,
                    s: V3(1.0, 1.0, 1.0),
                    children: vec![],
                });
            }
            for (i, n) in arr.iter().enumerate() {
                if let Some(t) = n["translation"].as_array() {
                    nodes[i].t = V3(
                        t[0].as_f64().unwrap() as f32,
                        t[1].as_f64().unwrap() as f32,
                        t[2].as_f64().unwrap() as f32,
                    );
                }
                if let Some(r) = n["rotation"].as_array() {
                    nodes[i].r = Q([
                        r[0].as_f64().unwrap() as f32,
                        r[1].as_f64().unwrap() as f32,
                        r[2].as_f64().unwrap() as f32,
                        r[3].as_f64().unwrap() as f32,
                    ])
                    .norm();
                }
                if let Some(s) = n["scale"].as_array() {
                    nodes[i].s = V3(
                        s[0].as_f64().unwrap() as f32,
                        s[1].as_f64().unwrap() as f32,
                        s[2].as_f64().unwrap() as f32,
                    );
                }
                if let Some(ch) = n["children"].as_array() {
                    for c in ch {
                        let ci = c.as_u64().unwrap() as usize;
                        nodes[i].children.push(ci);
                        nodes[ci].parent = i as i32;
                    }
                }
            }
        }

        // 节点世界矩阵（非蒙皮部件要用它烘焙到场景空间）
        let world = |ns: &Vec<Node>| -> Vec<M4> {
            fn walk(ns: &Vec<Node>, i: usize, parent: M4, out: &mut Vec<M4>) {
                let m = parent.mul(M4::trs(ns[i].t, ns[i].r, ns[i].s));
                out[i] = m;
                for c in &ns[i].children {
                    walk(ns, *c, m, out);
                }
            }
            let mut out = vec![M4::ID; ns.len()];
            for (i, n) in ns.iter().enumerate() {
                if n.parent < 0 {
                    walk(ns, i, M4::ID, &mut out);
                }
            }
            out
        };
        let rest_world = world(&nodes);

        // 网格 + 材质色
        let mut verts: Vec<Vertex> = Vec::new();
        let mut indices: Vec<u32> = Vec::new();
        let mut inv_bind: Vec<M4> = Vec::new();
        let mut joint_nodes: Vec<usize> = Vec::new();

        if let Some(skins) = json["skins"].as_array() {
            if let Some(sk) = skins.first() {
                joint_nodes = sk["joints"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|v| v.as_u64().unwrap() as usize)
                    .collect();
                let ib = accessor_f32(
                    &json,
                    bin,
                    sk["inverseBindMatrices"].as_u64().unwrap() as usize,
                );
                for j in 0..joint_nodes.len() {
                    let m = &ib[j * 16..j * 16 + 16];
                    inv_bind.push(M4([
                        [m[0], m[1], m[2], m[3]],
                        [m[4], m[5], m[6], m[7]],
                        [m[8], m[9], m[10], m[11]],
                        [m[12], m[13], m[14], m[15]],
                    ]));
                }
            }
        }

        // 角这类非蒙皮部件：先烘到"头骨 bind 空间"，再绑头骨，跟着头动
        let head_slot: Option<usize> = json["nodes"]
            .as_array()
            .and_then(|ns| {
                ns.iter()
                    .position(|n| n["name"].as_str().map(|s| s == "Head").unwrap_or(false))
            })
            .and_then(|ni| joint_nodes.iter().position(|j| *j == ni));
        let head_bind: M4 = head_slot
            .map(|slot| {
                rest_world[joint_nodes[slot]]
                    .mul(inv_bind[slot])
                    .inv_affine()
            })
            .unwrap_or(M4::ID);

        let mut prim_counter: usize = 0;
        let only: Option<usize> = std::env::var("DA_PET3D_ONLY")
            .ok()
            .and_then(|v| v.parse().ok());
        for (node_idx, n) in json["nodes"].as_array().into_iter().flatten().enumerate() {
            let mesh_idx = match n["mesh"].as_u64() {
                Some(v) => v as usize,
                None => continue,
            };
            let prims = json["meshes"][mesh_idx]["primitives"]
                .as_array()
                .cloned()
                .unwrap_or_default();
            for p in &prims {
                let attrs = &p["attributes"];
                let pos = accessor_f32(&json, bin, attrs["POSITION"].as_u64().unwrap() as usize);
                let nrm = attrs["NORMAL"]
                    .as_u64()
                    .map(|i| accessor_num_f32(&json, bin, i as usize));
                let uv_acc = attrs["TEXCOORD_0"]
                    .as_u64()
                    .map(|i| accessor_num_f32(&json, bin, i as usize));
                let has_uv = uv_acc.is_some();
                let uv = uv_acc.unwrap_or_else(|| vec![0.0; pos.len() / 3 * 2]);
                let jnt = attrs["JOINTS_0"]
                    .as_u64()
                    .map(|i| accessor_u32(&json, bin, i as usize));
                let wgt = attrs["WEIGHTS_0"]
                    .as_u64()
                    .map(|i| accessor_num_f32(&json, bin, i as usize));
                let mat = p["material"].as_u64().map(|i| i as usize);
                if let Some(mi) = mat {
                    if let Some(name) = json["materials"].get(mi).and_then(|m| m["name"].as_str()) {
                        if skip.iter().any(|s| s.eq_ignore_ascii_case(name))
                            || skip_env.iter().any(|s| s.eq_ignore_ascii_case(name))
                        {
                            continue;
                        }
                    }
                }
                let col = mat
                    .and_then(|i| json["materials"].get(i))
                    .and_then(|m| {
                        m["pbrMetallicRoughness"]["baseColorFactor"]
                            .as_array()
                            .cloned()
                    })
                    .map(|c| {
                        // baseColorFactor 本身就是**线性**空间，整条管线全程线性、最后由
                        // sRGB 目标做编码，所以这里原样用，不做任何"拉亮"。
                        // （以前用 sqrt 近似 sRGB 编码：中间调还行，但深色会被抬成一片灰——
                        //  公牛的躯干 0.0218 被抬成 0.15，蹄子/角的色差全糊掉，看着像灰色剪影。）
                        [
                            c[0].as_f64().unwrap_or(0.6) as f32,
                            c[1].as_f64().unwrap_or(0.6) as f32,
                            c[2].as_f64().unwrap_or(0.6) as f32,
                        ]
                    })
                    .unwrap_or([0.62, 0.55, 0.48]);

                let ncount = pos.len() / 3;
                let keep = only.map(|o| o == prim_counter).unwrap_or(true);
                prim_counter += 1;
                if !keep {
                    continue;
                }
                for i in 0..ncount {
                    let mut j = [0u32; 4];
                    let mut w = [0.0f32; 4];
                    if let (Some(jt), Some(wt)) = (&jnt, &wgt) {
                        for k in 0..4 {
                            j[k] = jt[i * 4 + k];
                            w[k] = wt[i * 4 + k];
                        }
                        let s = w.iter().sum::<f32>().max(1e-6);
                        for k in 0..4 {
                            w[k] /= s;
                        }
                    } else {
                        // 非蒙皮部件（角）：烘进头骨 bind 空间，绑头骨跟着头动
                        let hs = head_slot.unwrap_or(63) as u32;
                        j = [hs, hs, hs, hs];
                        w = [1.0, 0.0, 0.0, 0.0];
                    }
                    let p0 = V3(pos[i * 3], pos[i * 3 + 1], pos[i * 3 + 2]);
                    let n0 = nrm
                        .as_ref()
                        .map(|v| V3(v[i * 3], v[i * 3 + 1], v[i * 3 + 2]))
                        .unwrap_or(V3(0.0, 1.0, 0.0));
                    let (pp, nn) = if jnt.is_some() {
                        (p0, n0)
                    } else {
                        // 角这类非蒙皮部件挂在别的节点上：先把节点世界矩阵烘进顶点
                        let nm = head_bind.mul(rest_world[node_idx]);
                        let n1 = V3(
                            nm.0[0][0] * n0.0 + nm.0[1][0] * n0.1 + nm.0[2][0] * n0.2,
                            nm.0[0][1] * n0.0 + nm.0[1][1] * n0.1 + nm.0[2][1] * n0.2,
                            nm.0[0][2] * n0.0 + nm.0[1][2] * n0.1 + nm.0[2][2] * n0.2,
                        );
                        (nm.xform(p0), n1.norm())
                    };
                    verts.push(Vertex {
                        pos: [pp.0, pp.1, pp.2],
                        nrm: [nn.0, nn.1, nn.2],
                        joints: j,
                        weights: w,
                        col,
                        uv: if has_uv {
                            [uv[i * 2], uv[i * 2 + 1]]
                        } else {
                            [0.0, 0.0]
                        },
                    });
                }
                let base = (verts.len() - ncount) as u32;
                let idx_view: Vec<u32> = match p["indices"].as_u64() {
                    Some(i) => accessor_u32(&json, bin, i as usize),
                    None => (0..ncount as u32).collect(),
                };
                indices.extend(idx_view.into_iter().map(|v| v + base));
            }
        }

        // 静态模型（没有 skin）：按 x 的正负把"外侧"顶点挂到左右两根合成骨上，
        // 中间（壳）留在根骨，走路时左右交替绕 Y 摆一点，做出横着爬的感觉。
        let mut static_rig = static_rig && joint_nodes.is_empty();
        if static_rig {
            let mut maxx: f32 = 0.0;
            for v in &verts {
                maxx = maxx.max(v.pos[0].abs());
            }
            let maxx = maxx.max(1e-4);
            for v in &mut verts {
                let side = if v.pos[0] >= 0.0 { 1u32 } else { 2u32 };
                let t = ((v.pos[0].abs() / maxx - 0.18) / 0.62).clamp(0.0, 1.0);
                let t = t * t * (3.0 - 2.0 * t) * 0.85;
                v.joints = [0, side, 0, 0];
                v.weights = [1.0 - t, t, 0.0, 0.0];
            }
            static_rig = true;
        }

        // 动画
        let mut clips = Vec::new();
        let mut by_name = HashMap::new();
        for a in json["animations"].as_array().into_iter().flatten() {
            let mut channels = Vec::new();
            let mut duration: f32 = 0.0;
            for ch in a["channels"].as_array().into_iter().flatten() {
                let samp = &a["samplers"][ch["sampler"].as_u64().unwrap() as usize];
                let input = accessor_f32(&json, bin, samp["input"].as_u64().unwrap() as usize);
                let output = accessor_f32(&json, bin, samp["output"].as_u64().unwrap() as usize);
                if let Some(t) = input.last() {
                    duration = duration.max(*t);
                }
                let path = match ch["target"]["path"].as_str().unwrap_or("") {
                    "translation" => 0u8,
                    "rotation" => 1,
                    "scale" => 2,
                    _ => continue,
                };
                channels.push(Channel {
                    node: ch["target"]["node"].as_u64().unwrap() as usize,
                    path,
                    times: input,
                    values: output,
                    step: samp["interpolation"].as_str() == Some("STEP"),
                });
            }
            let idx = clips.len();
            let name = a["name"].as_str().unwrap_or("").to_string();
            // Quaternius 的导出会带一份 `AnimalArmature|Walk` 前缀副本，取不带前缀的那份
            if !name.contains('|') {
                by_name.insert(name.clone(), idx);
            } else {
                by_name
                    .entry(name.split('|').last().unwrap().to_string())
                    .or_insert(idx);
            }
            clips.push(Clip {
                name,
                duration: duration.max(0.001),
                channels,
            });
        }

        // bind pose → 关节矩阵（没动画时用）
        let mut jm = vec![M4::ID; joint_nodes.len()];
        for (i, n) in joint_nodes.iter().enumerate() {
            jm[i] = rest_world[*n].mul(inv_bind[i]);
        }
        // 归一化用动画首帧的身高：有些模型的 bind pose 是躺着的，按它算会把体型放得过大
        let idle0 = by_name
            .get("Idle")
            .copied()
            .or(if clips.is_empty() { None } else { Some(0) });
        let by_names: Vec<&str> = by_name.keys().map(|s| s.as_str()).take(8).collect();
        let bbox_of = |mats: &Vec<M4>| {
            let (mut lo, mut hi) = (V3(1e9, 1e9, 1e9), V3(-1e9, -1e9, -1e9));
            for v in &verts {
                // 没有骨架（静态模型）时直接用顶点自身坐标
                let mut p = if mats.is_empty() {
                    V3(v.pos[0], v.pos[1], v.pos[2])
                } else {
                    V3::ZERO
                };
                for k in 0..4 {
                    if mats.is_empty() {
                        break;
                    }
                    if v.weights[k] > 0.0 && (v.joints[k] as usize) < mats.len() {
                        p = p.add(
                            mats[v.joints[k] as usize]
                                .xform(V3(v.pos[0], v.pos[1], v.pos[2]))
                                .mul(v.weights[k]),
                        );
                    }
                }
                lo = V3(lo.0.min(p.0), lo.1.min(p.1), lo.2.min(p.2));
                hi = V3(hi.0.max(p.0), hi.1.max(p.1), hi.2.max(p.2));
            }
            (lo, hi)
        };
        let (lo, hi) = match idle0 {
            Some(c) if !joint_nodes.is_empty() => {
                let m = sample_jm(&nodes, &joint_nodes, &inv_bind, &clips, Some(c), 0.0);
                bbox_of(&m.to_vec())
            }
            _ => bbox_of(&jm),
        };
        if std::env::var("DA_PET3D_DEBUG").is_ok() {
            eprintln!(
                "[pet3d] verts={} idx={} joints={} bbox lo={:?} hi={:?}",
                verts.len(),
                indices.len(),
                joint_nodes.len(),
                lo,
                hi
            );
            for i in 0..3.min(verts.len()) {
                eprintln!(
                    "  v{i} pos={:?} j={:?} w={:?}",
                    verts[i].pos, verts[i].joints, verts[i].weights
                );
            }
            eprintln!("  jm5 tx={:?}", jm.get(5).map(|m| m.0[3]));
        }
        // 按「包围盒最大边 = 1」归一化：只按身高归一会把低矮长条的动物（狐、海豚）放得过大
        let h = (hi.1 - lo.1).max(1e-4);
        let extent = h.max(hi.0 - lo.0).max(hi.2 - lo.2).max(1e-4);
        let k = 1.0 / extent;
        let cx = (lo.0 + hi.0) * 0.5;
        let cz = (lo.2 + hi.2) * 0.5;
        let norm = M4::trs(V3(-cx * k, -lo.1 * k, -cz * k), Q::ID, V3(k, k, k));
        if std::env::var("DA_PET3D_DEBUG").is_ok() {
            eprintln!(
                "  -> k={:.3} h={:.3} idle0={:?} names={:?}",
                k, h, idle0, by_names
            );
        }

        let vbuf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("da-pet3d vbuf"),
            size: (verts.len() * std::mem::size_of::<Vertex>()) as u64,
            usage: wgpu::BufferUsages::VERTEX | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let ibuf = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("da-pet3d ibuf"),
            size: (indices.len() * 4) as u64,
            usage: wgpu::BufferUsages::INDEX | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });

        queue.write_buffer(&vbuf, 0, bytemuck::cast_slice(&verts));
        queue.write_buffer(&ibuf, 0, bytemuck::cast_slice(&indices));

        // 贴图：模型只带一张 baseColor 贴图（猫这类），PNG 直接解
        let (tex_view, has_tex) = load_albedo_texture(device, queue, &json, bin);
        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("da-pet3d sampler"),
            address_mode_u: wgpu::AddressMode::ClampToEdge,
            address_mode_v: wgpu::AddressMode::ClampToEdge,
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            ..Default::default()
        });
        let bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("da-pet3d model bg"),
            layout: &bgl,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: globals.as_entire_binding(),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: bones.as_entire_binding(),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: wgpu::BindingResource::TextureView(&tex_view),
                },
                wgpu::BindGroupEntry {
                    binding: 3,
                    resource: wgpu::BindingResource::Sampler(&sampler),
                },
            ],
        });

        Model {
            bg,
            has_tex,
            static_rig,
            vertices: verts,
            vbuf,
            ibuf,
            indices: indices.len() as u32,
            nodes,
            joint_nodes,
            inv_bind,
            clips,
            by_name,
            norm,
            kinds_ok: true,
        }
    }

    fn clip(&self, name: &str) -> Option<usize> {
        self.by_name.get(name).copied()
    }

    /// 采样某个 clip 到世界矩阵，再乘 inverseBind 得到关节矩阵。
    fn joint_matrices(&self, clip: Option<usize>, t: f32) -> [M4; 128] {
        sample_jm(
            &self.nodes,
            &self.joint_nodes,
            &self.inv_bind,
            &self.clips,
            clip,
            t,
        )
    }
}

fn sample_jm(
    nodes: &Vec<Node>,
    joint_nodes: &Vec<usize>,
    inv_bind: &Vec<M4>,
    clips: &Vec<Clip>,
    clip: Option<usize>,
    t: f32,
) -> [M4; 128] {
    {
        let mut trs: Vec<(V3, Q, V3)> = nodes.iter().map(|n| (n.t, n.r, n.s)).collect();
        if let Some(ci) = clip {
            let c = &clips[ci];
            let tt = if c.duration > 0.0 {
                t % c.duration
            } else {
                0.0
            };
            for ch in &c.channels {
                if ch.times.is_empty() {
                    continue;
                }
                // 定位关键帧
                let mut hi = ch.times.len() - 1;
                for (i, v) in ch.times.iter().enumerate() {
                    if *v > tt {
                        hi = i;
                        break;
                    }
                }
                let lo = hi.saturating_sub(1);
                let span = (ch.times[hi] - ch.times[lo]).max(1e-6);
                let a = if ch.step {
                    0.0
                } else {
                    ((tt - ch.times[lo]) / span).clamp(0.0, 1.0)
                };
                match ch.path {
                    0 | 2 => {
                        let (l, h) = (lo * 3, hi * 3);
                        let v = V3(
                            ch.values[l] + (ch.values[h] - ch.values[l]) * a,
                            ch.values[l + 1] + (ch.values[h + 1] - ch.values[l + 1]) * a,
                            ch.values[l + 2] + (ch.values[h + 2] - ch.values[l + 2]) * a,
                        );
                        if ch.path == 0 {
                            trs[ch.node].0 = v;
                        } else {
                            trs[ch.node].2 = v;
                        }
                    }
                    _ => {
                        let (l, h) = (lo * 4, hi * 4);
                        let qa = Q([
                            ch.values[l],
                            ch.values[l + 1],
                            ch.values[l + 2],
                            ch.values[l + 3],
                        ])
                        .norm();
                        let qb = Q([
                            ch.values[h],
                            ch.values[h + 1],
                            ch.values[h + 2],
                            ch.values[h + 3],
                        ])
                        .norm();
                        trs[ch.node].1 = qa.nlerp(qb, a);
                    }
                }
            }
        }

        let mut world = vec![M4::ID; nodes.len()];
        fn walk(ns: &Vec<Node>, trs: &Vec<(V3, Q, V3)>, i: usize, parent: M4, out: &mut Vec<M4>) {
            let (t, r, s) = trs[i];
            let m = parent.mul(M4::trs(t, r, s));
            out[i] = m;
            for c in &ns[i].children {
                walk(ns, trs, *c, m, out);
            }
        }
        for (i, n) in nodes.iter().enumerate() {
            if n.parent < 0 {
                walk(nodes, &trs, i, M4::ID, &mut world);
            }
        }

        let mut out = [M4::ID; 128];
        for i in 0..joint_nodes.len().min(127) {
            out[i] = world[joint_nodes[i]].mul(inv_bind[i]);
        }
        out
    }
}

// ---------------------------------------------------------------- 渲染器

#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct Globals {
    view_proj: [[f32; 4]; 4],
    model: [[f32; 4]; 4],
    light: [f32; 4],
    params: [f32; 4],
    view: [f32; 4],
    tint: [f32; 4],
    mask: [f32; 4],
    extra: [f32; 4],
}

/// 一次绘制的外部条件。
#[derive(Clone, Copy)]
pub struct Pet3dOpts {
    /// 影子浓度（乘到 ground_shadow 上）
    pub shadow: f32,
    /// 圆盘裁剪：(圆心 x, 圆心 y, 半径)，像素、左上原点
    pub mask: Option<(f32, f32, f32)>,
    /// 深色剪影模式（球内）
    pub silhouette: bool,
    /// 是否先清色彩（球内叠加时不清）
    pub clear_color: bool,
}

impl Default for Pet3dOpts {
    fn default() -> Self {
        Self {
            shadow: 1.0,
            mask: None,
            silhouette: false,
            clear_color: true,
        }
    }
}

pub struct Pet3dRenderer {
    pipe: wgpu::RenderPipeline,
    shadow_pipe: wgpu::RenderPipeline,
    globals: wgpu::Buffer,
    bones: wgpu::Buffer,
    /// 延迟加载用：按需建模型时还要重建 bind group。
    bgl: wgpu::BindGroupLayout,
    models: Vec<Option<Model>>,
    models_ball: Vec<Option<Model>>,
    /// 与 `models` 一一对应：该只的模型是否已经尝试过加载（`None` 也可能是"加载过但没有"）。
    loaded: Vec<bool>,
    /// 当前常驻的 kind；切换时先卸旧的再载新的，常驻只留一只。
    resident: Option<usize>,
    depth: Option<(u32, u32, wgpu::TextureView)>,
}

/// 每只的 3D 配置：贴图资源、绕 Y 的朝向补偿、体型系数、离地高度、影子强度。
struct KindCfg {
    glb: &'static [u8],
    yaw: f32,
    size: f32,
    lift: f32,
    shadow: f32,
    /// 不画的材质名（比如卡通蟹的眼白、牙），用来去掉过头的卡通件
    skip: &'static [&'static str],
    /// 静态模型（没骨架）：载入时按左右两侧合成两根"腿骨"，走路时左右交替摆
    static_rig: bool,
    /// 球内剪影专用的另一套模型（比如猫：球内用圆头，桌面用带身体的）
    glb_ball: Option<&'static [u8]>,
}

const KINDS: [KindCfg; 6] = [
    // 0 山地湖 鹿（Quaternius Stag）
    KindCfg {
        glb: include_bytes!("../assets/pet3d/deer.glb"),
        yaw: 0.0,
        size: 1.0,
        lift: 0.0,
        shadow: 1.0,
        skip: &[],
        static_rig: false,
        glb_ball: None,
    },
    // 1 沙漠 狐（Quaternius Fox）
    KindCfg {
        glb: include_bytes!("../assets/pet3d/fox.glb"),
        yaw: 0.0,
        size: 1.0,
        lift: 0.0,
        shadow: 1.0,
        skip: &[],
        static_rig: false,
        glb_ball: None,
    },
    // 2 海洋 海豚（Quaternius Dolphin，只有 Swim 一段，悬浮）
    KindCfg {
        glb: include_bytes!("../assets/pet3d/dolphin.glb"),
        yaw: 0.35,
        size: 1.0,
        lift: 0.16,
        shadow: 0.45,
        skip: &[],
        static_rig: false,
        glb_ball: None,
    },
    // 3 小岛 蟹（dercruz926 Animated Crab：44 骨，Derecha/Izquierda/Ataque 三段真动画）
    // size 1.2：蟹是扁宽体，按包围盒最大边归一后高度只有 ~0.35，不放大在 44pt 球里看不清
    KindCfg {
        glb: include_bytes!("../assets/pet3d/crab.glb"),
        yaw: 0.55,
        size: 1.2,
        lift: 0.0,
        shadow: 0.85,
        skip: &[],
        static_rig: false,
        glb_ball: None,
    },
    // 4 乡村 牛（Quaternius Cow）
    KindCfg {
        glb: include_bytes!("../assets/pet3d/cow.glb"),
        yaw: 0.0,
        size: 1.0,
        lift: 0.0,
        shadow: 1.0,
        skip: &[],
        static_rig: false,
        glb_ball: None,
    },
    // 5 城市 猫（Bengal 网格 93 骨 + Sphynx 12 段动作重定向烘焙，带 2048 贴图）
    KindCfg {
        glb: include_bytes!("../assets/pet3d/cat.glb"),
        yaw: 1.57,
        size: 1.0,
        lift: 0.0,
        shadow: 1.0,
        skip: &[],
        static_rig: false,
        // 桌面与球内共用同一套模型（带头身，剪影一耳一尾就认得出）
        glb_ball: None,
    },
];

/// (clip 候选名, 播放倍速)。候选按顺序找，第一个存在就用。
/// 调试开关只在进程内读一次：这两处原本在 `draw` 里，等于**每帧**一次 `env::var`
///（分配 + 加锁）。见 docs/性能瓶颈分析.md P0-2。
static NO_CLIP: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
static FORCED_YAW: std::sync::OnceLock<Option<f32>> = std::sync::OnceLock::new();

fn no_clip() -> bool {
    *NO_CLIP.get_or_init(|| std::env::var("DA_PET3D_NOCLIP").is_ok())
}

fn forced_yaw() -> Option<f32> {
    *FORCED_YAW.get_or_init(|| {
        std::env::var("DA_PET3D_YAW")
            .ok()
            .and_then(|v| v.parse::<f32>().ok())
    })
}

fn clip_for(kind: usize, action: PetAction) -> (&'static [&'static str], f32) {
    const IDLE: &[&str] = &["Idle"];
    match kind {
        // 鹿、狐同属 Quaternius 的动物骨架
        0 | 1 => match action {
            PetAction::Walk => (&["Walk"], 1.0),
            PetAction::Run => (&["Gallop"], 1.0),
            PetAction::Graze => (&["Eating"], 1.0),
            PetAction::Jump => (&["Gallop_Jump"], 1.0),
            PetAction::Look => (&["Idle_Headlow", "Idle_2_HeadLow", "Idle"], 1.0),
            _ => (IDLE, 1.0),
        },
        // 海豚：只有 Swim，用倍速区分快慢
        2 => match action {
            PetAction::Walk => (&["Swim"], 0.9),
            PetAction::Run => (&["Swim"], 1.7),
            PetAction::Graze => (&["Swim"], 0.6),
            PetAction::Jump => (&["Swim"], 1.3),
            PetAction::Look => (&["Swim"], 0.8),
            PetAction::Hop => (&["Swim"], 1.5),
            PetAction::Spin => (&["Swim"], 1.2),
            _ => (&["Swim"], 0.55),
        },
        // 蟹（dercruz926 Animated Crab：只有 Derecha/Izquierda/Ataque 三段，用倍速和取段拼动作）
        3 => match action {
            PetAction::Walk => (&["Derecha"], 1.0),
            PetAction::Run => (&["Derecha"], 1.8),
            PetAction::Graze => (&["Ataque"], 0.55),
            PetAction::Jump => (&["Ataque"], 1.3),
            PetAction::Look => (&["Derecha"], 0.25),
            PetAction::Hop => (&["Ataque"], 1.5),
            PetAction::Spin => (&["Ataque"], 1.0),
            // 没有 idle 段，用最慢的横爬代替"原地待着"
            _ => (&["Derecha"], 0.22),
        },
        // 牛：和鹿、狐同一套动物骨架
        4 => match action {
            PetAction::Walk => (&["Walk"], 1.0),
            PetAction::Run => (&["Gallop"], 1.0),
            PetAction::Graze => (&["Eating"], 1.0),
            PetAction::Jump => (&["Gallop_Jump"], 1.0),
            PetAction::Look => (&["Idle_Headlow", "Idle"], 1.0),
            PetAction::Spin => (&["Idle_2", "Idle"], 1.0),
            _ => (IDLE, 1.0),
        },
        // 猫（calico 外观，原生 6 段 + Sphynx 5 段重定向烘焙）
        _ => match action {
            // calico 原生走路/小跑（自带动作质量好，走用原生 Walk）
            PetAction::Walk => (&["Cat_Walk", "Cat_Trot"], 1.0),
            PetAction::Run => (&["Cat_Run", "Cat_Gallop_Run"], 1.0),
            // 原地踱步（悬停互动）：用 sphynx 的走
            PetAction::Pace => (&["Cat_Trot", "Cat_Walk"], 1.0),
            // 舔爪子（sphynx 烘焙过来的 4s 段）就是猫的"闲下来打理自己"
            PetAction::Graze => (&["Cat_Lick_Paw", "Cat_Sit", "Cat_Idle"], 1.0),
            // 用户点名取消 Cat_Leap_Jump / Cat_Pounce_Attack（观感不自然）：
            // 跳/蹦改用原生奔跑段（倍速拉快），旋转改用张嘴叫一声
            PetAction::Jump => (&["Cat_Gallop_Run", "Cat_Run"], 1.0),
            PetAction::Look => (&["Cat_Stalk_Hunt", "Cat_Idle"], 1.0),
            PetAction::Hop => (&["Cat_Gallop_Run", "Cat_Run"], 1.35),
            PetAction::Spin => (&["Cat_Meow", "Cat_Idle"], 1.0),
            PetAction::Hiss => (&["Cat_Hiss_Defensive", "Cat_Idle"], 1.0),
            PetAction::Bite => (&["Cat_Bite_Attack", "Cat_Idle"], 1.0),
            PetAction::Climb => (&["Cat_Climb_Tree", "Cat_Idle"], 1.0),
            // 沿窗口竖边框爬：用同一段抓墙动作，跟步态时钟走
            PetAction::ClimbMove => (&["Cat_Climb_Tree", "Cat_Walk"], 1.0),
            _ => (&["Cat_Idle"], 1.0),
        },
    }
}

impl Pet3dRenderer {
    pub fn new(device: &wgpu::Device, queue: &wgpu::Queue, format: wgpu::TextureFormat) -> Self {
        let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("da-pet3d shader"),
            source: wgpu::ShaderSource::Wgsl(include_str!("pet3d.wgsl").into()),
        });

        let globals = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("da-pet3d globals"),
            size: std::mem::size_of::<Globals>() as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let bones = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("da-pet3d bones"),
            size: 128 * 64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });

        let bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("da-pet3d bgl"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
                    ty: wgpu::BindingType::Buffer {
                        ty: wgpu::BufferBindingType::Uniform,
                        has_dynamic_offset: false,
                        min_binding_size: None,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 1,
                    visibility: wgpu::ShaderStages::VERTEX,
                    ty: wgpu::BindingType::Buffer {
                        ty: wgpu::BufferBindingType::Uniform,
                        has_dynamic_offset: false,
                        min_binding_size: None,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 2,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 3,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                    count: None,
                },
            ],
        });

        let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("da-pet3d layout"),
            bind_group_layouts: &[&bgl],
            push_constant_ranges: &[],
        });

        let depth_state = |write: bool| {
            Some(wgpu::DepthStencilState {
                format: wgpu::TextureFormat::Depth32Float,
                depth_write_enabled: write,
                depth_compare: wgpu::CompareFunction::Less,
                stencil: wgpu::StencilState::default(),
                bias: wgpu::DepthBiasState::default(),
            })
        };

        let pipe = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("da-pet3d pipeline"),
            layout: Some(&layout),
            vertex: wgpu::VertexState {
                module: &shader,
                entry_point: "vs_main",
                compilation_options: Default::default(),
                buffers: &[wgpu::VertexBufferLayout {
                    array_stride: std::mem::size_of::<Vertex>() as u64,
                    step_mode: wgpu::VertexStepMode::Vertex,
                    attributes: &[
                        wgpu::VertexAttribute {
                            format: wgpu::VertexFormat::Float32x3,
                            offset: 0,
                            shader_location: 0,
                        },
                        wgpu::VertexAttribute {
                            format: wgpu::VertexFormat::Float32x3,
                            offset: 12,
                            shader_location: 1,
                        },
                        wgpu::VertexAttribute {
                            format: wgpu::VertexFormat::Uint32x4,
                            offset: 24,
                            shader_location: 2,
                        },
                        wgpu::VertexAttribute {
                            format: wgpu::VertexFormat::Float32x4,
                            offset: 40,
                            shader_location: 3,
                        },
                        wgpu::VertexAttribute {
                            format: wgpu::VertexFormat::Float32x3,
                            offset: 56,
                            shader_location: 4,
                        },
                        wgpu::VertexAttribute {
                            format: wgpu::VertexFormat::Float32x2,
                            offset: 68,
                            shader_location: 5,
                        },
                    ],
                }],
            },
            primitive: wgpu::PrimitiveState {
                topology: wgpu::PrimitiveTopology::TriangleList,
                front_face: wgpu::FrontFace::Ccw,
                // 朝左时整只是"镜像 x"，三角形绕序会翻；若再按背面剔除，
                // 正面全被剔掉，只剩内壁，看起来就是一片没有明暗的灰。
                cull_mode: None,
                ..Default::default()
            },
            depth_stencil: depth_state(true),
            multisample: wgpu::MultisampleState::default(),
            fragment: Some(wgpu::FragmentState {
                module: &shader,
                entry_point: "fs_main",
                compilation_options: Default::default(),
                targets: &[Some(wgpu::ColorTargetState {
                    format,
                    blend: Some(wgpu::BlendState::ALPHA_BLENDING),
                    write_mask: wgpu::ColorWrites::ALL,
                })],
            }),
            multiview: None,
        });

        let shadow_pipe = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("da-pet3d shadow pipeline"),
            layout: Some(&layout),
            vertex: wgpu::VertexState {
                module: &shader,
                entry_point: "vs_shadow",
                compilation_options: Default::default(),
                buffers: &[],
            },
            primitive: wgpu::PrimitiveState::default(),
            depth_stencil: depth_state(false),
            multisample: wgpu::MultisampleState::default(),
            fragment: Some(wgpu::FragmentState {
                module: &shader,
                entry_point: "fs_shadow",
                compilation_options: Default::default(),
                targets: &[Some(wgpu::ColorTargetState {
                    format,
                    blend: Some(wgpu::BlendState::ALPHA_BLENDING),
                    write_mask: wgpu::ColorWrites::ALL,
                })],
            }),
            multiview: None,
        });

        let models_ball: Vec<Option<Model>> = KINDS
            .iter()
            .map(|c| {
                c.glb_ball
                    .map(|g| Model::load(device, queue, g, &[], false, &globals, &bones, &bgl))
            })
            .collect();
        // 启动时**不**解析 6 只 GLB：每只都带一张 2K 贴图和一套几何，
        // 全量加载是常驻内存最大的一块（实测 RSS 226MB vs 预算 120MB）。
        // 改成谁上场谁加载，常驻只留一只；换一只的时候再载（见 `ensure_model`）。
        let mut models: Vec<Option<Model>> = (0..KINDS.len()).map(|_| None).collect();
        let mut loaded: Vec<bool> = vec![false; KINDS.len()];
        // 调试用：DA_PET3D_GLB=/path/x.glb 拿外部模型顶掉某一只
        if let Ok(p) = std::env::var("DA_PET3D_GLB") {
            if let Ok(bytes) = std::fs::read(&p) {
                let leak: &'static [u8] = Box::leak(bytes.into_boxed_slice());
                let k: usize = std::env::var("DA_PET3D_KIND")
                    .ok()
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(0);
                if k < models.len() {
                    models[k] = Some(Model::load(
                        device,
                        queue,
                        leak,
                        &[],
                        false,
                        &globals,
                        &bones,
                        &bgl,
                    ));
                    loaded[k] = true;
                }
            }
        }

        Pet3dRenderer {
            pipe,
            shadow_pipe,
            globals,
            bones,
            bgl,
            models,
            models_ball,
            loaded,
            resident: None,
            depth: None,
        }
    }

    /// 需要时才把这一只的 GLB 解析成 GPU 资源（贴图 + 几何 + 蒙皮）。
    /// 同时常驻的只保留一只：换一只时先把旧的放掉，避免模型随切换累积。
    fn ensure_model(&mut self, device: &wgpu::Device, queue: &wgpu::Queue, kind: usize) -> bool {
        if kind >= KINDS.len() {
            return false;
        }
        if self.loaded[kind] {
            return self.models[kind].is_some();
        }
        if self.resident != Some(kind) {
            for i in 0..self.models.len() {
                if i != kind && self.loaded[i] {
                    self.models[i] = None;
                    self.loaded[i] = false;
                }
            }
            self.resident = Some(kind);
        }
        let cfg = &KINDS[kind];
        self.models[kind] = Some(Model::load(
            device,
            queue,
            cfg.glb,
            cfg.skip,
            cfg.static_rig,
            &self.globals,
            &self.bones,
            &self.bgl,
        ));
        self.loaded[kind] = true;
        self.models[kind].is_some()
    }

    /// 这一只**能不能**有 3D 模型（模型是懒加载的，未加载不代表没有）。
    pub fn supports(&self, kind: u8) -> bool {
        KINDS
            .get(kind as usize)
            .map(|c| !c.glb.is_empty())
            .unwrap_or(false)
    }

    pub fn model_names(&self, kind: u8) -> Vec<String> {
        self.models
            .get(kind as usize)
            .and_then(|m| m.as_ref())
            .map(|m| m.clips.iter().map(|c| c.name.clone()).collect())
            .unwrap_or_default()
    }

    fn ensure_depth(&mut self, device: &wgpu::Device, w: u32, h: u32) {
        let ok = matches!(&self.depth, Some((dw, dh, _)) if *dw == w && *dh == h);
        if ok {
            return;
        }
        let tex = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("da-pet3d depth"),
            size: wgpu::Extent3d {
                width: w.max(1),
                height: h.max(1),
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Depth32Float,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            view_formats: &[],
        });
        let view = tex.create_view(&wgpu::TextureViewDescriptor::default());
        self.depth = Some((w, h, view));
    }

    /// 画一帧桌面宠。`view` 是已经建好的颜色目标（透明底）。
    pub fn draw(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        view: &wgpu::TextureView,
        width: u32,
        height: u32,
        pose: &PetPose,
        opts: Pet3dOpts,
    ) -> bool {
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("da-pet3d encoder"),
        });
        if !self.encode(&mut encoder, device, queue, view, width, height, pose, opts) {
            return false;
        }
        queue.submit(Some(encoder.finish()));
        true
    }

    /// 把宠物 pass 记进调用方给的 encoder 里（不提交）。返回是否真的画了东西。
    pub fn encode(
        &mut self,
        encoder: &mut wgpu::CommandEncoder,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        view: &wgpu::TextureView,
        width: u32,
        height: u32,
        pose: &PetPose,
        opts: Pet3dOpts,
    ) -> bool {
        let kind = pose.kind.index() as usize;
        let pick_ball = opts.silhouette
            && self
                .models_ball
                .get(kind)
                .map(|m| m.is_some())
                .unwrap_or(false);
        // 剪影用球内那套模型时不需要解析桌面模型；否则第一次上场就在这里加载。
        if !pick_ball && !self.ensure_model(device, queue, kind) {
            return false;
        }
        self.ensure_depth(device, width, height);
        let model = if pick_ball {
            self.models_ball[kind].as_ref()
        } else {
            self.models.get(kind).and_then(|m| m.as_ref())
        };
        let model = match model {
            Some(m) => m,
            None => return false,
        };

        let action = PetAction::from_code(pose.action);
        let cfg = &KINDS[kind.min(KINDS.len() - 1)];
        let (candidates, speed) = clip_for(kind, action);
        let clip = if no_clip() {
            None
        } else {
            candidates
                .iter()
                .find_map(|n| model.clip(n))
                .or_else(|| model.clip("Idle"))
                .or(Some(0))
                .filter(|_| !model.clips.is_empty())
        };
        let dur = clip.map(|c| model.clips[c].duration).unwrap_or(1.0);
        // 动作推进：动作类按 act_p 映射到整段 clip，Idle 走全局时间
        let t = match action {
            PetAction::Idle => pose.time * 0.9 * speed,
            _ => pose.act_p * dur * speed,
        };
        let mut jm = model.joint_matrices(clip, t);
        if model.static_rig {
            // 合成骨骼：左右两侧交替绕 Y 摆，做出横着爬的样子
            let amp = match action {
                PetAction::Walk => 0.13,
                PetAction::Run => 0.20,
                PetAction::Graze => 0.05,
                PetAction::Jump | PetAction::Hop => 0.08,
                PetAction::Spin => 0.16,
                _ => 0.035,
            };
            let speed = match action {
                PetAction::Walk => 7.0,
                PetAction::Run => 11.0,
                PetAction::Spin => 9.0,
                _ => 2.2,
            };
            let ph = if action == PetAction::Idle {
                pose.time as f32
            } else {
                pose.act_p * 12.0
            } * speed;
            let a = amp * (ph as f32).sin();
            let pivot = V3(0.0, 0.02, 0.0);
            let rot_about = |r: f32| {
                M4::trs(pivot, Q::rot_y(r), V3(1.0, 1.0, 1.0)).mul(M4::trs(
                    V3(-pivot.0, -pivot.1, -pivot.2),
                    Q::ID,
                    V3(1.0, 1.0, 1.0),
                ))
            };
            jm[0] = M4::ID;
            jm[1] = rot_about(a);
            jm[2] = rot_about(-a);
        }

        // 归一化 + 动作叠加（跳、转身、拖拽倾斜）
        let mut model_m = model.norm;
        let mut extra_t = V3(0.0, cfg.lift, 0.0);
        let mut extra_r = Q::ID;
        let mut extra_s = V3(1.0, 1.0, 1.0);
        match action {
            PetAction::Jump => {
                let p = pose.act_p.clamp(0.0, 1.0);
                extra_t = V3(0.0, (p * std::f32::consts::PI).sin() * 0.16, 0.0);
            }
            PetAction::Hop => {
                let p = pose.act_p.clamp(0.0, 1.0);
                extra_t = V3(0.0, (p * std::f32::consts::PI).sin() * 0.10, 0.0);
                let sq = 1.0 - (p * std::f32::consts::PI).sin() * 0.12;
                extra_s = V3(1.0 + (1.0 - sq) * 0.5, sq, 1.0 + (1.0 - sq) * 0.5);
            }
            PetAction::Spin => {
                extra_r = Q::rot_y(pose.act_p.clamp(0.0, 1.0) * std::f32::consts::TAU);
            }
            PetAction::Idle if cfg.lift > 0.0 => {
                extra_t = extra_t.add(V3(0.0, (pose.time * 1.5).sin() * 0.035, 0.0));
                extra_r = Q::rot_x((pose.time * 1.2).sin() * 0.07);
            }
            PetAction::Walk | PetAction::Run if cfg.lift > 0.0 => {
                extra_t = extra_t.add(V3(0.0, (pose.time * 3.2).sin() * 0.03, 0.0));
            }
            PetAction::Run => {
                extra_r = Q::rot_x(0.10);
            }
            _ => {}
        }
        // 默认 3/4 侧前视角：正对屏幕太"证件照"，纯侧面又看不出体积
        let mut yaw = 0.55f32 + cfg.yaw;
        if let Some(a) = forced_yaw() {
            yaw = a;
        }
        extra_r = Q::rot_y(yaw).mul(extra_r);
        if pose.dragging > 0.001 {
            extra_r = extra_r.mul(Q::rot_x(-0.32 * pose.dragging));
        }
        let size = extra_s.mul(cfg.size);
        model_m = M4::trs(extra_t, extra_r, size).mul(model_m);

        // 投影：以「单位高度 = scale_px 像素」定相机距离
        let px_per_unit = pose.scale_px.max(1.0);
        let world_h = height as f32 / px_per_unit; // 视口在世界里的高度
        let fov = 34f32.to_radians();
        let dist = (world_h * 0.5) / (fov * 0.5).tan();
        let aspect = width as f32 / height.max(1) as f32;
        let proj = M4::perspective(fov, aspect, dist * 0.2, dist * 4.0);
        let eye = V3(0.0, 0.52, dist);
        let view_m = M4::look_at(eye, V3(0.0, 0.46, 0.0), V3(0.0, 1.0, 0.0));
        let view_proj = proj.mul(view_m);

        // 脚底锚点 → NDC 偏移：先算世界原点投到哪，再补到目标像素
        let origin_clip = {
            let w = view_proj.xform(V3(0.0, 0.0, 0.0));
            // xform 返回的是 xyz/w，这里重新算一次 w 分量
            let m = view_proj.0;
            let ww = m[0][3] * 0.0 + m[1][3] * 0.0 + m[2][3] * 0.0 + m[3][3];
            let ww = if ww.abs() < 1e-6 { 1.0 } else { ww };
            (w.0 / ww, w.1 / ww)
        };
        let tx = (pose.origin_px[0] / width.max(1) as f32) * 2.0 - 1.0;
        // origin_px 与 2D 一致按"左下原点"
        let ty = (pose.origin_px[1] / height.max(1) as f32) * 2.0 - 1.0;
        let ox = tx - origin_clip.0;
        let oy = ty - origin_clip.1;

        let light_dir = if pose.daylight > 0.5 {
            V3(-0.45, 0.85, 0.35).norm()
        } else {
            V3(-0.75, 0.55, 0.45).norm()
        };

        let g = Globals {
            view_proj: view_proj.0,
            model: model_m.0,
            light: [
                light_dir.0,
                light_dir.1,
                light_dir.2,
                0.28 + 0.10 * pose.daylight,
            ],
            params: [
                ox,
                oy,
                pose.alpha.clamp(0.0, 1.0),
                if pose.mirror >= 0.0 { 1.0 } else { -1.0 },
            ],
            view: [
                px_per_unit,
                pose.daylight,
                pose.warmth,
                opts.shadow * pose.ground_shadow * cfg.shadow,
            ],
            tint: [pose.body_tint[0], pose.body_tint[1], pose.body_tint[2], 1.0],
            mask: match opts.mask {
                Some((x, y, r)) => [x, y, r, 1.0],
                None => [0.0, 0.0, 0.0, 0.0],
            },
            extra: [
                if opts.silhouette { 1.0 } else { 0.0 },
                if model.has_tex { 1.0 } else { 0.0 },
                0.0,
                0.0,
            ],
        };
        queue.write_buffer(&self.globals, 0, bytemuck::bytes_of(&g));
        let mut bone_data = [M4::ID; 128];
        let n_jm = jm.len().min(128);
        bone_data[..n_jm].copy_from_slice(&jm[..n_jm]);
        let mut flat = [[[0f32; 4]; 4]; 128];
        for (i, m) in bone_data.iter().enumerate() {
            flat[i] = m.0;
        }
        queue.write_buffer(&self.bones, 0, bytemuck::cast_slice(&flat));

        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("da-pet3d pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: if opts.clear_color {
                            wgpu::LoadOp::Clear(wgpu::Color::TRANSPARENT)
                        } else {
                            wgpu::LoadOp::Load
                        },
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                    view: &self.depth.as_ref().unwrap().2,
                    depth_ops: Some(wgpu::Operations {
                        load: wgpu::LoadOp::Clear(1.0),
                        store: wgpu::StoreOp::Store,
                    }),
                    stencil_ops: None,
                }),
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            pass.set_bind_group(0, &model.bg, &[]);
            pass.set_pipeline(&self.shadow_pipe);
            pass.draw(0..6, 0..1);
            pass.set_pipeline(&self.pipe);
            pass.set_vertex_buffer(0, model.vbuf.slice(..));
            pass.set_index_buffer(model.ibuf.slice(..), wgpu::IndexFormat::Uint32);
            pass.draw_indexed(0..model.indices, 0, 0..1);
        }
        true
    }
}
