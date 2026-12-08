// 小世界球体 shader（UI v2：玻璃球 + 小世界）。
//
// 一个 300px 的透明圆里看到"玻璃球里的小世界"：
// 天空渐变 + 太阳/月亮 + 柔和云层 + 三层远山 + 湖面 + 针叶树 + 雨雪雾，
// 外圈有玻璃菲涅尔边与高光。所有颜色/天气参数来自 uniform，
// 调色只改 da-types 的 from_env。

struct Uniforms {
    daylight: f32,
    cloud: f32,
    rain: f32,
    snow: f32,
    wind: f32,
    fog: f32,
    warmth: f32,
    motion: f32,
    time: f32,
    // 真实天象：太阳/月亮的地平坐标（高度角 + 方位角，单位度）
    sun_alt: f32,
    sun_az: f32,
    moon_alt: f32,
    sky_top: vec4<f32>,
    sky_bottom: vec4<f32>,
    glow: vec4<f32>,
    // 备用槽：x = 月亮方位角（度），y = 景色 id（0…5），z = hover，w = noon_alt
    extra: vec4<f32>,
    // x：iOS 方形画布（>0.5 时关圆盘裁剪/描边/球内箭头，铺满视口）
    // y：雷电强度 0–1（>0 时画折线闪电 + 闪白）
    flags: vec4<f32>,
};

@group(0) @binding(0) var<uniform> u: Uniforms;
@group(0) @binding(1) var city_tex: texture_2d<f32>;
@group(0) @binding(2) var city_samp: sampler;

/// 省电档开关（热节流 / 低电量时由壳置 1）。落在 `sky_top.w` 这个原本空着的槽位
/// （`glow.w` 已经被 iOS 的画布宽高比占用，别动它）。
fn isLowPower() -> bool {
    return u.sky_top.w > 0.5;
}

struct VOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_main(@builtin(vertex_index) vi: u32) -> VOut {
    // 两个三角形拼满视口。单三角形铺屏在 iOS Metal 上只覆盖了一半，
    // 角落会露出后面一层；用 6 顶点最稳。
    let k = vi % 6u;
    var uv: vec2<f32>;
    switch k {
        case 0u: { uv = vec2<f32>(0.0, 0.0); }
        case 1u: { uv = vec2<f32>(1.0, 0.0); }
        case 2u: { uv = vec2<f32>(0.0, 1.0); }
        case 3u: { uv = vec2<f32>(1.0, 0.0); }
        case 4u: { uv = vec2<f32>(1.0, 1.0); }
        default: { uv = vec2<f32>(0.0, 1.0); }
    }
    var out: VOut;
    out.pos = vec4<f32>(uv * 2.0 - vec2<f32>(1.0, 1.0), 0.0, 1.0);
    out.uv = uv;
    return out;
}

fn hash21(p: vec2<f32>) -> f32 {
    var p3 = fract(vec3<f32>(p.x, p.y, p.x) * 0.1031);
    p3 = p3 + vec3<f32>(dot(p3, p3.yzx + 33.33));
    return fract((p3.x + p3.y) * p3.z);
}

fn hash31(p: vec3<f32>) -> f32 {
    var p3 = fract(p * 0.1031);
    p3 = p3 + vec3<f32>(dot(p3, p3.yzx + 33.33));
    return fract((p3.x + p3.y) * p3.z);
}

fn vnoise(p: vec2<f32>) -> f32 {
    let i = floor(p);
    let f = fract(p);
    let w = f * f * (3.0 - 2.0 * f);
    let a = hash21(i);
    let b = hash21(i + vec2<f32>(1.0, 0.0));
    let c = hash21(i + vec2<f32>(0.0, 1.0));
    let d = hash21(i + vec2<f32>(1.0, 1.0));
    return mix(mix(a, b, w.x), mix(c, d, w.x), w.y);
}

fn fbm(p: vec2<f32>) -> f32 {
    var value = 0.0;
    var amplitude = 0.5;
    var q = p;
    for (var i = 0; i < 4; i = i + 1) {
        value = value + amplitude * vnoise(q);
        q = q * 2.03 + vec2<f32>(17.1, 9.7);
        amplitude = amplitude * 0.5;
    }
    return value;
}

/// procedural-clouds SKILL.md §2：GPU-friendly 3D hash（无查找表）。
fn hash3(p: vec3<f32>) -> f32 {
    let h = dot(p, vec3<f32>(127.1, 311.7, 74.7));
    return fract(sin(h) * 43758.5453);
}

/// SKILL.md §2：3D value noise，三线性插值 + smoothstep 权重。
fn noise3D(p: vec3<f32>) -> f32 {
    let i = floor(p);
    let f = fract(p);
    let w = f * f * (3.0 - 2.0 * f);
    let n000 = hash3(i + vec3<f32>(0.0, 0.0, 0.0));
    let n100 = hash3(i + vec3<f32>(1.0, 0.0, 0.0));
    let n010 = hash3(i + vec3<f32>(0.0, 1.0, 0.0));
    let n110 = hash3(i + vec3<f32>(1.0, 1.0, 0.0));
    let n001 = hash3(i + vec3<f32>(0.0, 0.0, 1.0));
    let n101 = hash3(i + vec3<f32>(1.0, 0.0, 1.0));
    let n011 = hash3(i + vec3<f32>(0.0, 1.0, 1.0));
    let n111 = hash3(i + vec3<f32>(1.0, 1.0, 1.0));
    let z0 = mix(mix(n000, n100, w.x), mix(n010, n110, w.x), w.y);
    let z1 = mix(mix(n001, n101, w.x), mix(n011, n111, w.x), w.y);
    return mix(z0, z1, w.z);
}

/// SKILL.md §2：云密度 FBM，octaves=5 / lac=2 / gain=0.5 的通用写法。
fn cloudFBM(p: vec3<f32>, octaves: i32) -> f32 {
    var sum = 0.0;
    var amp = 1.0;
    var freq = 1.0;
    var norm = 0.0;
    for (var i = 0; i < 8; i = i + 1) {
        if (i >= octaves) { break; }
        sum = sum + noise3D(p * freq) * amp;
        norm = norm + amp;
        amp = amp * 0.5;
        freq = freq * 2.0;
    }
    return sum / max(norm, 1e-5);
}

/// SKILL.md §4.1：Henyey-Greenstein 相位函数。
fn henyeyGreenstein(cosTheta: f32, g: f32) -> f32 {
    let g2 = g * g;
    return (1.0 - g2) / (4.0 * 3.14159 * pow(1.0 + g2 - 2.0 * g * cosTheta, 1.5));
}

/// 针叶树剪影：底边中心 (cx, base)，向上收成三角形。
fn treeMask(x: f32, y: f32, cx: f32, base: f32, height: f32, width: f32) -> f32 {
    if (y < base || y > base + height) {
        return 0.0;
    }
    let t = clamp((y - base) / height, 0.0, 1.0);
    let half = width * (1.0 - t) * 0.5;
    return step(abs(x - cx), half);
}

/// 剪影遮罩：`top` 是脊线高度（n.y 口径），线以下为 1。
fn ridgeMask(y: f32, top: f32) -> f32 {
    return 1.0 - smoothstep(top - 0.0035, top + 0.0035, y);
}

/// 脊线上的细高光线（给楼顶/山脊一点受光边）。
fn rimLine(y: f32, top: f32) -> f32 {
    return 1.0 - smoothstep(0.0, 0.005, abs(y - top));
}

/// 矩形遮罩（q 坐标，-1..1）。
fn rectMask(p: vec2<f32>, c: vec2<f32>, half: vec2<f32>) -> f32 {
    let d = abs(p - c) - half;
    let e = max(d.x, d.y);
    return 1.0 - smoothstep(-0.003, 0.003, e);
}

/// 圆团遮罩（树冠、棕榈叶）。
fn blobMask(p: vec2<f32>, c: vec2<f32>, r: f32) -> f32 {
    return 1.0 - smoothstep(r - 0.003, r + 0.003, length(p - c));
}

/// 点到线段距离。
fn segDist(p: vec2<f32>, a: vec2<f32>, b: vec2<f32>) -> f32 {
    let pa = p - a;
    let ba = b - a;
    let h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * h);
}

/// 细线段遮罩（树干）。
fn lineMask(p: vec2<f32>, a: vec2<f32>, b: vec2<f32>, w: f32) -> f32 {
    return 1.0 - smoothstep(w, w + 0.006, segDist(p, a, b));
}

/// 屋顶三角形：底边中心 (cx, base)，向上收尖；w 是底边全宽。
fn triMask(x: f32, y: f32, cx: f32, base: f32, h: f32, w: f32) -> f32 {
    if (y < base || y > base + h) {
        return 0.0;
    }
    let k = clamp((y - base) / h, 0.0, 1.0);
    return step(abs(x - cx), w * (1.0 - k) * 0.5);
}

/// 白色箭头（"<" 或 ">"）：q 是 -1..1 的屏幕坐标，cx 是中心，dir=1 表示指向左。
fn chevronMask(q: vec2<f32>, cx: f32, dir: f32) -> f32 {
    let p = q - vec2<f32>(cx, 0.0);
    // 圆润的胶囊笔画：两端与转角都带圆弧，不再是硬 V 形。
    let a = vec2<f32>(0.058 * dir, 0.132);
    let b = vec2<f32>(0.058 * dir, -0.132);
    let tip = vec2<f32>(-0.060 * dir, 0.0);
    let d = min(segDist(p, a, tip), segDist(p, tip, b));
    return 1.0 - smoothstep(0.026, 0.044, d);
}

/// 二维旋转（低多边形叶片/云团用）。
fn rot2(p: vec2<f32>, a: f32) -> vec2<f32> {
    let c = cos(a);
    let s = sin(a);
    return vec2<f32>(c * p.x - s * p.y, s * p.x + c * p.y);
}

/// 叶片：从 root 沿 angle 方向长出 len，向尖端收窄。
fn leafMask(p: vec2<f32>, root: vec2<f32>, angle: f32, len: f32, wide: f32) -> f32 {
    let lp = rot2(p - root, -angle);
    if (lp.x < -0.004 || lp.x > len) {
        return 0.0;
    }
    let k = clamp(lp.x / len, 0.0, 1.0);
    let half = wide * (1.0 - k) * (0.55 + 0.45 * sin(k * 3.14159));
    return 1.0 - smoothstep(-0.003, 0.003, abs(lp.y) - half);
}

/// 棕榈树：返回 vec2(树干, 叶片)。树干两段微弯，叶片六向放射。
fn palmMasks(p: vec2<f32>, foot: vec2<f32>, lean: f32, h: f32, s: f32) -> vec2<f32> {
    let top = foot + vec2<f32>(lean, h);
    let mid = foot + vec2<f32>(lean * 0.30, h * 0.55);
    var trunk = lineMask(p, foot, mid, 0.010 * s);
    trunk = max(trunk, lineMask(p, mid, top, 0.007 * s));
    var leaf = 0.0;
    leaf = max(leaf, leafMask(p, top, 2.85, 0.160 * s, 0.145 * s));
    leaf = max(leaf, leafMask(p, top, 2.25, 0.150 * s, 0.066 * s));
    leaf = max(leaf, leafMask(p, top, 1.65, 0.140 * s, 0.036 * s));
    leaf = max(leaf, leafMask(p, top, 0.95, 0.140 * s, 0.036 * s));
    leaf = max(leaf, leafMask(p, top, 0.35, 0.130 * s, 0.032 * s));
    leaf = max(leaf, leafMask(p, top, -0.25, 0.120 * s, 0.030 * s));
    return vec2<f32>(trunk, leaf);
}

/// 低多边形石块：带一点锯齿边的扁椭圆。
fn rockMask(p: vec2<f32>, c: vec2<f32>, r: vec2<f32>) -> f32 {
    let d = (p - c) / r;
    let a = atan2(d.y, d.x);
    let edge = 0.92 + 0.06 * sin(a * 5.0 + c.x * 17.0);
    return 1.0 - smoothstep(edge - 0.03, edge + 0.03, length(d));
}

/// 草丛：三片细尖叶，中间一株高出地面，两侧渐矮伏。
fn grassTuft(p: vec2<f32>, foot: vec2<f32>, h: f32) -> f32 {
    let g = h * 1.45; // 整体高度放大一圈
    var m = triMask(p.x, p.y, foot.x - 0.014, foot.y, g * 0.80, 0.051);
    m = max(m, triMask(p.x, p.y, foot.x, foot.y, g * 1.60, 0.057));
    m = max(m, triMask(p.x, p.y, foot.x + 0.015, foot.y, g * 0.70, 0.048));
    return m;
}

/// 扁平云团：四团扁椭圆拼成的低多边形白云。
fn flatCloud(p: vec2<f32>, c: vec2<f32>, s: f32) -> f32 {
    var m = blobMask(p, c, 0.145 * s);
    m = max(m, blobMask(p, c + vec2<f32>( 0.074 * s, 0.012 * s), 0.066 * s));
    m = max(m, blobMask(p, c + vec2<f32>(-0.145 * s, 0.008 * s), 0.038 * s));
    m = max(m, blobMask(p, c + vec2<f32>( 0.010 * s, 0.026 * s), 0.150 * s));
    return m;
}

/// 海鸟：两笔细 V，给热带天空一点尺度。
fn birdMask(p: vec2<f32>, c: vec2<f32>, s: f32) -> f32 {
    let l = lineMask(p, c + vec2<f32>(-0.024 * s, 0.008 * s), c, 0.0030 * s);
    let r = lineMask(p, c, c + vec2<f32>(0.024 * s, 0.008 * s), 0.0030 * s);
    return max(l, r);
}

/// 低多边形：角度吸附到 sides 等份，得到硬边多边形（返回值 <1 即在多边形内）。
fn ngonSd(p: vec2<f32>, c: vec2<f32>, r: f32, sides: f32, rot: f32) -> f32 {
    // 正多边形距离（iq 的写法）：把角度折到 [-π/n, π/n]，用 cos 投到最近一条边的法向上。
    let q = p - c;
    let an = 3.1415927 / sides;
    let bn = atan2(q.y, q.x) - rot;
    let m = bn - 2.0 * an * floor((bn + an) / (2.0 * an));
    return (length(q) * cos(m) - r * cos(an)) / r;
}

/// 椭圆正多边形距离：rx/ry 两个半轴，形状可扁可高，返回归一化距离（<0 在形内）。
fn ngonEllipseSd(p: vec2<f32>, c: vec2<f32>, rx: f32, ry: f32, sides: f32, rot: f32) -> f32 {
    let q = (p - c) / vec2<f32>(rx, ry);
    let an = 3.1415927 / sides;
    let bn = atan2(q.y, q.x) - rot;
    let m = bn - 2.0 * an * floor((bn + an) / (2.0 * an));
    return (length(q) * cos(m) - cos(an)) / cos(an);
}

/// 多边形积云：4 个硬边团叠起来，底边切平（低多边形积云的典型形状）。
fn puffCloud(p: vec2<f32>, c: vec2<f32>, r: f32, s: f32) -> f32 {
    var m = 0.0;
    m = max(m, 1.0 - smoothstep(0.97, 1.01, ngonSd(p, c, r * s, 7.0, 0.20)));
    m = max(m, 1.0 - smoothstep(0.97, 1.01,
        ngonSd(p, c + vec2<f32>(r * 0.95 * s, -r * 0.12 * s), r * 0.72 * s, 6.0, 0.55)));
    m = max(m, 1.0 - smoothstep(0.97, 1.01,
        ngonSd(p, c + vec2<f32>(-r * 0.85 * s, r * 0.02 * s), r * 0.62 * s, 5.0, 0.10)));
    m = max(m, 1.0 - smoothstep(0.97, 1.01,
        ngonSd(p, c + vec2<f32>(r * 0.10 * s, r * 0.62 * s), r * 0.58 * s, 6.0, 0.95)));
    // 云底是平的：云顶蓬松、底边一条直线。
    m = m * smoothstep(-0.010, 0.010, p.y - (c.y - r * 0.62 * s));
    return m;
}

/// 宽尖披针形棕榈叶：根尖、中段宽、端尖的低多边形宽叶，叶轴微垂。
/// 返回 vec2(遮罩, 叶轴上侧占比)，供 flat shading 分两档纯色。
fn frondFacet(p: vec2<f32>, base: vec2<f32>, ang: f32, len: f32, wid: f32, droop: f32) -> vec2<f32> {
    let dir = vec2<f32>(cos(ang), sin(ang));
    let nrm = vec2<f32>(-dir.y, dir.x);
    let qv = p - base;
    let u = dot(qv, dir);
    if (u < 0.0 || u > len) {
        return vec2<f32>(0.0, 0.0);
    }
    let k = u / len;
    // 中心线往下弯：整片叶是一条下垂的折线弧。
    let vc = -droop * k * k;
    let v = dot(qv, nrm) - vc;
    let av = abs(v);
    // 披针形包络：根部窄、中段最宽、叶尖收尖（宽钝完整宽叶，非碎齿团）
    let envelope = pow(sin(3.1416 * clamp(k, 0.0, 1.0)), 0.35);
    let w = wid * envelope;
    let m = 1.0 - smoothstep(w - 0.003, w + 0.003, av);
    let lit = smoothstep(-0.15 * w, 0.55 * w, v) * m;
    return vec2<f32>(m, lit);
}

/// 阵风包络：慢起伏决定此刻整体风力强弱（0.6~1.0）。
fn windGust(wt: f32, phase: f32) -> f32 {
    return 0.62 + 0.38 * sin(wt * 0.42 + phase * 1.3);
}

/// 单片叶的抖动：两个不同频率叠加，避免整片叶子机械地一起转。
fn windFlap(wt: f32, phase: f32, k: f32) -> f32 {
    return 0.115 * sin(wt * 3.00 + phase + k * 0.85)
         + 0.048 * sin(wt * 5.20 + phase * 1.7 + k * 1.60);
}

/// 低多边形棕榈：两段直折线段树干渐细，宽尖叶扇形放射。返回 vec3(树干, 叶全, 叶受光组)。
/// `wt` 是动画时间、`phase` 是每棵树的相位、`windAmp` 是风力系数。
fn palmFacet(
    p: vec2<f32>,
    foot: vec2<f32>,
    lean: f32,
    h: f32,
    s: f32,
    droopMul: f32,
    wt: f32,
    phase: f32,
    windAmp: f32,
) -> vec3<f32> {
    let gust = windGust(wt, phase) * windAmp;
    // 树冠整体随风偏摆：叶子跟得多，树干只跟一点点（不然整棵树像被推着走）。
    let crown = vec2<f32>(
        (0.042 * sin(wt * 1.25 + phase) + 0.018 * sin(wt * 2.60 + phase * 2.1)) * s * gust,
        (0.014 * sin(wt * 1.90 + phase * 1.4)) * s * gust
    );
    let top = foot + vec2<f32>(lean, h) + crown;
    // 两段直折线：根段斜出、顶段送出（straight angled segments），下粗上细
    let mid = foot + vec2<f32>(lean * 0.5, h * 0.55) + crown * 0.25;
    var trunk = lineMask(p, foot, mid, 0.0280 * s);
    trunk = max(trunk, lineMask(p, mid, top, 0.0170 * s));

    var leaf = 0.0;
    var leafHi = 0.0;
    // 细尖叶放射：上斜 / 平展 / 下垂分层，叶窄长；最外层平展、下垂叶弯折更多
    let f1 = frondFacet(p, top, 2.75 + windFlap(wt, phase, 0.0) * gust, 0.300 * s, 0.045 * s, 0.050 * s * droopMul);
    leaf = max(leaf, f1.x); leafHi = max(leafHi, f1.y);
    let f2 = frondFacet(p, top, 2.25 + windFlap(wt, phase, 1.0) * gust, 0.330 * s, 0.047 * s, 0.090 * s * droopMul);
    leaf = max(leaf, f2.x); leafHi = max(leafHi, f2.y);
    let f3 = frondFacet(p, top, 1.85 + windFlap(wt, phase, 2.0) * gust, 0.310 * s, 0.045 * s, 0.130 * s * droopMul);
    leaf = max(leaf, f3.x); leafHi = max(leafHi, f3.y);
    let f4 = frondFacet(p, top, 1.55 + windFlap(wt, phase, 3.0) * gust, 0.280 * s, 0.043 * s, 0.020 * s * droopMul);
    leaf = max(leaf, f4.x); leafHi = max(leafHi, f4.y);
    let f5 = frondFacet(p, top, 1.20 + windFlap(wt, phase, 4.0) * gust, 0.310 * s, 0.045 * s, 0.130 * s * droopMul);
    leaf = max(leaf, f5.x); leafHi = max(leafHi, f5.y);
    let f6 = frondFacet(p, top, 0.85 + windFlap(wt, phase, 5.0) * gust, 0.330 * s, 0.047 * s, 0.090 * s * droopMul);
    leaf = max(leaf, f6.x); leafHi = max(leafHi, f6.y);
    let f7 = frondFacet(p, top, 0.40 + windFlap(wt, phase, 6.0) * gust, 0.300 * s, 0.045 * s, 0.050 * s * droopMul);
    leaf = max(leaf, f7.x); leafHi = max(leafHi, f7.y);
    return vec3<f32>(trunk, leaf, leafHi);
}

/// 水面：远景映天、横向波纹、太阳反光带、岸线亮边与近岸暗带。
fn waterLayer(
    p: vec2<f32>,
    shoreY: f32,
    time: f32,
    day: f32,
    night: f32,
    sunX: f32,
    sunUp: f32,
    glow: vec3<f32>,
    shallow: vec3<f32>,
    deep: vec3<f32>,
    skyRef: vec3<f32>,
    rippleScale: f32,
) -> vec3<f32> {
    let g = clamp((shoreY - p.y) / (1.0 + shoreY), 0.0, 1.0);
    var water = mix(shallow, deep, smoothstep(0.05, 0.90, g));
    // 远处映天：先把反射色提饱和，否则橙 + 蓝混成中灰像一滩泥。
    let refl = mix(vec3<f32>(0.020, 0.050, 0.085), skyRef, 0.45 + 0.35 * day);
    water = mix(water, refl, smoothstep(0.0, 0.55, g) * 0.40);

    // 波纹：越靠前越密。
    let phase = p.y * 86.0 * rippleScale + sin(p.x * 4.2 + time * 0.6) * 1.0
        + (fbm(vec2<f32>(p.x * 2.4, p.y * 4.0)) - 0.5) * 3.4;
    let line = pow(0.5 + 0.5 * sin(phase), 7.0);
    water = water + vec3<f32>(0.016, 0.026, 0.030) * line * (0.06 + 0.16 * g);

    // 太阳在水面的反光带（跟着方位走）+ 细碎闪烁。
    let path = exp(-pow((p.x - sunX) * 6.0, 2.0)) * (0.25 + 0.75 * sunUp);
    // 碎闪：按格子撒亮点，不用相干正弦（正弦会被看成水面的斜划痕）。
    let gcell = floor(p * vec2<f32>(240.0, 110.0) + vec2<f32>(0.0, time * 2.0));
    let goss = step(0.82, hash21(gcell)) * (1.0 - smoothstep(0.0, 0.35, abs(hash21(gcell + 3.1) - 0.5)));
    let sparkle = goss * (0.6 + 0.4 * sin(time * 3.0 + hash21(gcell) * 6.28));
    water = water + glow * path * sparkle * 0.55 * smoothstep(0.0, 0.45, g);

    // 岸线亮边 + 近岸一条暗带。
    let shoreLine = 1.0 - smoothstep(0.0, 0.012, abs(p.y - shoreY));
    water = water + vec3<f32>(0.52, 0.72, 0.80) * shoreLine * 0.10;
    let nearShade = smoothstep(0.0, 0.018, shoreY - p.y) * (1.0 - smoothstep(0.06, 0.18, shoreY - p.y));
    water = water * mix(1.0, 0.80, nearShade);

    // 深水沉下去 + 夜里压暗。
    water = mix(water, deep * 0.4, smoothstep(0.60, 1.0, g));
    return water * (0.18 + 0.82 * day) + vec3<f32>(0.01, 0.02, 0.04) * night;
}

@fragment
fn fs_main(in: VOut) -> @location(0) vec4<f32> {
    let qRaw = in.uv * 2.0 - vec2<f32>(1.0, 1.0);
    let square = u.flags.x > 0.5; // iOS 方形画布：铺满整个视口
    // 竖屏时按宽高比压缩 x：坐标以屏幕高度为单位，太阳/月亮和各种半径才是正圆，
    // 否则 390×844 的画布会把所有圆形横向/纵向拉扁。
    let aspect = select(1.0, clamp(u.glow.w, 0.2, 1.0), square);
    let q = vec2<f32>(qRaw.x * aspect, qRaw.y);
    let r2 = dot(q, q);

    // 圆形模式：圆外全透明、边缘 1% 抗锯齿。
    // 方形模式：不裁剪、不描边，直接用 q 作为场景坐标铺满画布。
    if (!square && r2 > 1.0) {
        return vec4<f32>(0.0);
    }
    let circleEdge = 1.0 - smoothstep(0.988, 1.0, r2);
    let edge = select(circleEdge, 1.0, square);

    let circleZ = sqrt(max(1.0 - r2, 0.0001));
    let circleN = normalize(vec3<f32>(q, circleZ));
    let z = select(circleZ, 1.0, square);
    let n = select(circleN, normalize(vec3<f32>(q, 1.0)), square);

    let day = clamp(u.daylight, 0.0, 1.0);
    // 小岛景（scene 3）走热带配色：青色天空 + 多边形云
    let tropical = 1.0 - smoothstep(0.04, 0.12, abs(u.extra.y - 3.0));
    let dusk = clamp(1.0 - abs(day - 0.32) / 0.32, 0.0, 1.0);
    let t = u.time * (0.4 + u.motion * 0.6);

    // 各景色的地平线：天空渐变、地平暖光都对齐到这里（曾经以球心 n.y≈0 为界，
    // 黄昏时那条暖色分界线就浮在球心、离地面很远）。
    let sceneId = u.extra.y;
    var horizonY: f32 = -0.075;
    if (sceneId < 1.5) { horizonY = -0.130; }
    else if (sceneId < 2.5) { horizonY = -0.318; }
    else if (sceneId < 3.5) { horizonY = -0.320; }
    else if (sceneId < 4.5) { horizonY = -0.150; }
    else { horizonY = -0.240; }

    // 太阳/月亮方向来自真实天象（度数 → 弧度：0.0174533 = π/180）。
    // 方位角口径 0=北、90=东、180=南、270=西。
    // 这是一个朝南的盆景：方位角 180°（正南）= 画面中心，东（90°）在左、西（270°）在右。
    // 方位照真实走，但高度压低：盘面贴近地平线，光更暖，构图也更像"一天里的大多数时刻"。
    // 真实高度仍用于昼夜/晨昏/出盘判定（sunUp 用的是 sunAltReal），只是视觉位置下压。
    let sunAltReal = u.sun_alt * 0.0174533;
    let sunAz = (u.sun_az - 180.0) * 0.0174533;
    // 视觉高度按"今天的最大高度角"归一化：正午 = 球顶附近，日出/日落 = 贴着地平线。
    let noonAltRad = max(u.extra.w, 1.0) * 0.0174533;
    let altRel = clamp(sunAltReal / noonAltRad, 0.0, 1.0);
    // 落点按地平线归一：日出/日落时盘面贴着地平线（原来的 sin(altVis) 让日落停在球心）。
    let sunYVis = horizonY + 0.020 + altRel * (0.900 - horizonY - 0.020);
    let sunRxy = sqrt(max(1.0 - sunYVis * sunYVis, 0.0001));
    let sunDir = vec3<f32>(sunRxy * sin(sunAz), sunYVis, sunRxy * cos(sunAz));
    let moonAlt = u.moon_alt * 0.0174533;
    let moonAz = (u.extra.x - 180.0) * 0.0174533;
    let moonDir = vec3<f32>(cos(moonAlt) * sin(moonAz), sin(moonAlt), cos(moonAlt) * cos(moonAz));
    // 晨昏强度：太阳越贴近地平线越强（与 CPU 端的 twilight 同口径，σ≈9°）。
    let twilight = exp(-(sunAltReal / 0.16) * (sunAltReal / 0.16));

    // ---- 天空 ----
    // 从地平线往上 0→1：暖色压在地平线附近，不再以球心为中点。
    let up = clamp((n.y - horizonY) / max(1.0 - horizonY, 0.001), 0.0, 1.0);
    var col = mix(u.sky_bottom.rgb, u.sky_top.rgb, pow(up, 0.72));
    col = col * (0.94 + 0.06 * smoothstep(0.0, 0.7, n.y));
    // 热带青：靠地平线近白青、往上转薄荷蓝，两段色不带橙。
    let tropTop = mix(vec3<f32>(0.012, 0.060, 0.095), vec3<f32>(0.36, 0.82, 0.91), day);
    let tropBot = mix(vec3<f32>(0.020, 0.080, 0.110), vec3<f32>(0.78, 0.96, 0.95), day);
    let tropK = pow(clamp((n.y + 0.35) / 1.35, 0.0, 1.0), 0.55);
    col = mix(col, mix(tropBot, tropTop, tropK), tropical);

    // ---- 小岛夕阳暖带：贴着地平线的一条橙粉带，只在太阳贴近地平线时出现 ----
    // 热带景的白天天空是青色的，到日落如果只靠太阳光晕，暖色会被青色压掉；
    // 这里单独补一条跟着太阳方位走的暖带，天色才有"日落"的过渡。
    let duskH = normalize(vec2<f32>(sin(sunAz), cos(sunAz)) + vec2<f32>(1e-4, 0.0));
    let duskV = normalize(vec2<f32>(n.x, n.z) + vec2<f32>(1e-4, 0.0));
    let duskSide = 0.30 + 0.70 * pow(max(dot(duskH, duskV), 0.0), 2.0);
    let duskBand = exp(-pow((n.y - (horizonY + 0.035)) / 0.085, 2.0));
    let duskWarm = mix(vec3<f32>(1.0, 0.52, 0.26), vec3<f32>(1.0, 0.44, 0.52),
        clamp((n.y - horizonY) * 2.2, 0.0, 1.0));
    col = col + duskWarm * tropical * twilight * duskSide * duskBand * 0.42;

    // ---- 日月 ----
    let sunDot = max(dot(n, sunDir), 0.0);
    let moonDot = max(dot(n, moonDir), 0.0);

    // 只有升到地平线之上才出盘（太阳低于 -1° 就落下去，月亮同理）。
    let sunUp = smoothstep(-0.02, 0.10, sin(sunAltReal));
    let moonUp = smoothstep(0.0, 0.10, sin(moonAlt));
    let night = 1.0 - smoothstep(0.10, 0.55, day);
    let sunAmt = sunUp;
    let moonAmt = moonUp * night;

    // 低太阳（清晨/傍晚）盘面偏橙红，正午偏暖白 —— 和地平线染色一致。
    let lowSun = 1.0 - smoothstep(0.08, 0.40, sin(sunAltReal));
    let sunTintBase = mix(vec3<f32>(1.0, 0.94, 0.82), vec3<f32>(1.0, 0.52, 0.22), lowSun);
    // 热带景（scene 3）阳光更暖：盘面走金橙，不发白。
    let sunTint = mix(sunTintBase, vec3<f32>(1.0, 0.72, 0.34), tropical * 0.85);

    // 太阳：盘面收小、亮度压低，避免中心烧成纯白斑点。
    // 太阳/月亮：屏幕空间画圆盘。
    // 用 dot(n, sunDir) 的写法在球顶会被投影压成横椭圆，看着就像反光斑；
    // 改成在 q 平面按固定半径画圆，太阳永远是圆的一枚太阳，不论多高。
    let sunScr = vec2<f32>(sunDir.x, sunDir.y);
    let sunFront = smoothstep(-0.20, 0.06, sunDir.z);
    let sunR = 0.036 + 0.012 * tropical;
    let sunD = length(q - sunScr);
    let sunDisc = (1.0 - smoothstep(sunR - 0.004, sunR + 0.003, sunD)) * sunAmt * sunFront;
    // 盘面偏暖黄，不推到纯白。
    let sunCore = sunTint * 0.96 + vec3<f32>(0.04, 0.03, 0.0);
    let sunGlow = exp(-pow(sunD / 0.085, 2.0)) * (0.10 + 0.16 * lowSun) * (1.0 + 0.9 * tropical) * sunAmt * sunFront;
    let sunHalo = exp(-pow(sunD / 0.30, 2.0)) * (0.07 + 0.05 * tropical) * sunAmt * sunFront;
    col = mix(col, sunCore, sunDisc);
    col = col + sunTint * sunGlow;
    col = col + mix(vec3<f32>(1.0, 0.88, 0.66), sunTint, tropical) * sunHalo;

    let moonScr = vec2<f32>(moonDir.x, moonDir.y);
    let moonFront = smoothstep(-0.20, 0.06, moonDir.z);
    let moonR = 0.030;
    let moonD = length(q - moonScr);
    let moonDisc = (1.0 - smoothstep(moonR - 0.004, moonR + 0.003, moonD)) * moonAmt * moonFront;
    let moonGlow = exp(-pow(moonD / 0.10, 2.0)) * 0.14 * moonAmt * moonFront;
    col = mix(col, vec3<f32>(0.94, 0.96, 1.0), moonDisc);
    col = col + vec3<f32>(0.78, 0.88, 1.0) * moonGlow;

    // ---- 星空（夜里、上半球） ----
    // 星星按太阳高度淡出：低于 -11° 全亮、升到 -3.4° 就基本没，日出时不会还挂着星星。
    let starAmt = smoothstep(-0.06, -0.20, sin(sunAltReal));
    let starCell = floor(n * 110.0);
    let starSeed = hash31(starCell);
    let star = step(0.9975, starSeed) * smoothstep(0.05, 0.5, n.y);
    // 闪烁：每颗星自己的频率 + 相位，亮度在 0.45~1.0 之间呼吸；
    // 叠一层更快的小幅抖动，像大气扰动，而不是整片星空一起明暗。
    let twPhase = hash21(starCell.xy + vec2<f32>(3.7, 1.9)) * 6.2831;
    let twSpeed = 1.3 + hash21(starCell.xy + vec2<f32>(7.1, 4.3)) * 3.2;
    let twSlow = 0.5 + 0.5 * sin(t * twSpeed + twPhase);
    let twFast = 0.5 + 0.5 * sin(t * (twSpeed * 2.3) + twPhase * 1.7);
    let twinkle = 0.45 + 0.42 * twSlow + 0.13 * twFast;
    col = col + vec3<f32>(0.85, 0.92, 1.0) * star * starAmt * twinkle * 0.85;

    // ---- 云层：procedural-clouds SKILL.md §2 的 3D value noise + FBM 密度场 ----
    // 仍用球的天空投影，但形状/细节改由 3D 噪声采样：p.y 是"云层高度"，
    // 大尺度云形 3 octaves，细节侵蚀 5 octaves，细节风速是形状的 2 倍。
    let proj = vec2<f32>(n.x, n.z) / (0.55 + max(n.y, 0.05));
    // 云层整体漂移放慢到原来的约 1/3：风只做轻微加速，避免云片快速横移。
    let cloudSpeed = 0.055 + u.wind * 0.009;
    let windDir = normalize(vec2<f32>(1.0, 0.3));
    let drift = windDir * (cloudSpeed * t);
    let cpShape = vec3<f32>(proj.x + drift.x, n.y, proj.y + drift.y);
    let cpDetail = vec3<f32>(proj.x + drift.x * 1.45, n.y, proj.y + drift.y * 1.45);
    // altFade = smoothstep(cloudBase, cloudBase+200, p.y) * smoothstep(cloudTop, cloudTop-200, p.y)
    // 的球内归一化版本：只在中高天空长云，地平线附近留空。
    let coverage = clamp(u.cloud, 0.0, 1.0);
    // 无云时直接跳过 8 octave 的 3D FBM；这是全屏 shader 最大的一笔计算。
    if (coverage > 0.002) {
        let altFade = smoothstep(0.02, 0.10, n.y) * smoothstep(0.82, 0.66, n.y);
        // 省电档：形状 3→2、细节 4→3，7 次 3D 噪声降到 5 次。
        // 云形是低频的，少一级在手机屏上看不出结构差别，只少一点毛边。
        let octShape = select(3, 2, isLowPower());
        let octDetail = select(4, 3, isLowPower());
        let shape = cloudFBM(cpShape * vec3<f32>(1.6, 0.5, 1.6), octShape);
        let threshold = mix(0.52, 0.10, coverage);
        let shaped = clamp((shape - threshold) / max(1.0 - threshold, 1e-4), 0.0, 1.0);
        // 细节 5 → 4 octave：最后一级对可见云形贡献很小，先省 1/8 噪声。
        let detail = cloudFBM(cpDetail * vec3<f32>(9.6, 3.0, 9.6), octDetail);
        let detailStrength = 0.35;
        let density = max((shaped - detail * detailStrength) * altFade, 0.0);
        let cloudCover = smoothstep(0.015, 0.14, density);
        let cloudMask = smoothstep(-0.03, 0.22, n.y) * cloudCover * (1.0 - tropical);

        // Beer–powder 近似 + HG 双叶相位 + 银边（背光薄边更亮）。
        let cosTheta = dot(n, sunDir);
        let phase = clamp((henyeyGreenstein(cosTheta, 0.6) * 0.7
            + henyeyGreenstein(cosTheta, -0.3) * 0.3) * 2.2, 0.0, 1.2);
        let absorption = 8.0;
        let beer = exp(-density * absorption);
        let powder = 1.0 - exp(-density * absorption * 2.0);
        let lightEnergy = mix(beer, beer * powder, 0.5) * 1.8;
        let silver = max(-cosTheta, 0.0) * pow(1.0 - cloudCover, 3.0)
            * exp(-density * 0.5) * 0.3;

        // 时段配色照 SKILL.md §4.3 四档（按真实太阳高度取档）。
        var cloudSun = vec3<f32>(1.0, 0.973, 0.906);    // 0xfff8e7 midday
        var cloudAmb = vec3<f32>(0.690, 0.769, 0.871); // 0xb0c4de midday
        var cloudTint = vec3<f32>(1.0, 1.0, 1.0);
        let sunElev = sin(sunAltReal);
        if (sunElev < 0.0) {
            cloudSun = vec3<f32>(0.067, 0.133, 0.267); // 0x112244
            cloudAmb = vec3<f32>(0.039, 0.039, 0.102); // 0x0a0a1a
            cloudTint = vec3<f32>(0.102, 0.102, 0.180);
        } else if (sunElev < 0.1) {
            cloudSun = vec3<f32>(1.0, 0.400, 0.133);   // 0xff6622
            cloudAmb = vec3<f32>(0.333, 0.200, 0.133); // 0x553322
            cloudTint = vec3<f32>(1.0, 0.533, 0.267);
        } else if (sunElev < 0.3) {
            cloudSun = vec3<f32>(1.0, 0.800, 0.533);   // 0xffcc88
            cloudAmb = vec3<f32>(0.400, 0.467, 0.600); // 0x667799
            cloudTint = vec3<f32>(1.0, 0.933, 0.867);
        }
        var cloudCol = cloudSun * lightEnergy * (phase + silver) + cloudAmb * 0.15;
        cloudCol = cloudCol * mix(vec3<f32>(1.0), cloudTint, 0.35);
        cloudCol = mix(cloudCol, vec3<f32>(1.0, 0.55, 0.30), dusk * 0.35 * sunAmt);
        cloudCol = cloudCol + vec3<f32>(0.10, 0.12, 0.16) * moonAmt * 0.20;
        col = mix(col, cloudCol, cloudMask * 0.55);
    }

    // ---- 地平线暖光（宽带，不是硬线） ----
    let horizonBand = exp(-abs(n.y - horizonY) * 7.5);
    // 地平光集中在太阳那一侧：日出在东、日落在西，不是均匀一圈。
    let sunHoriz = normalize(vec2<f32>(sin(sunAz), cos(sunAz)) + vec2<f32>(1e-4, 0.0));
    let viewHoriz = normalize(vec2<f32>(n.x, n.z) + vec2<f32>(1e-4, 0.0));
    let towardSun = pow(max(dot(sunHoriz, viewHoriz), 0.0), 2.0);
    let glowAmt = (0.16 + 0.62 * twilight) * smoothstep(0.02, 0.30, day)
        * (0.35 + 0.65 * towardSun);
    col = col + u.glow.rgb * horizonBand * glowAmt * 0.55;

    // ---- 场景 ----
    // 构图：上三分之一是天空与云，中间三分之一是剪影/地平线，下三分之一是地或水。
    // 六个景色共用同一套日月/天气/玻璃，只换地表与氛围 —— 这样"跟着真实时间变天"对每个景色都成立。
    let curve = -0.10 * n.x * n.x;
    // 地表亮度系数：夜里只剩 8%，避免山/沙/草在月下不像黑。
    let terrLight = 0.08 + 0.92 * day;
    let skyRef = u.sky_bottom.rgb * (0.20 + 0.80 * day);

    if (sceneId < 0.5) {
        // ---- 0 山地湖（默认） ----
        let ridgeFar = -0.075 + curve * 0.60
            + 0.145 * (fbm(vec2<f32>(n.x * 1.8 + 2.0, 0.5)) - 0.5)
            + 0.018 * sin(n.x * 2.6 + 1.2);
        let ridgeMid = -0.170 + curve * 0.85
            + 0.105 * (fbm(vec2<f32>(n.x * 2.5 + 7.0, 1.3)) - 0.5)
            + 0.014 * sin(n.x * 4.1 + 0.4);
        let ridgeNear = -0.255 + curve
            + 0.075 * (fbm(vec2<f32>(n.x * 3.4 + 11.0, 2.1)) - 0.5);

        col = mix(col, vec3<f32>(0.14, 0.32, 0.50) * terrLight, ridgeMask(n.y, ridgeFar));
        col = mix(col, vec3<f32>(0.05, 0.17, 0.26) * terrLight, ridgeMask(n.y, ridgeMid));
        col = mix(col, vec3<f32>(0.015, 0.075, 0.085) * terrLight, ridgeMask(n.y, ridgeNear));

        // 山脊暖边 + 远山雪线。
        let rimFar = (1.0 - smoothstep(0.0, 0.006, abs(n.y - ridgeFar))) * smoothstep(0.0, 0.2, day);
        let rimMid = (1.0 - smoothstep(0.0, 0.005, abs(n.y - ridgeMid))) * smoothstep(0.0, 0.2, day);
        let capFar = (1.0 - smoothstep(0.0, 0.010, abs(n.y - ridgeFar))) * smoothstep(0.2, 0.85, day);
        col = col + u.glow.rgb * (rimFar * 0.10 + rimMid * 0.08);
        col = col + vec3<f32>(0.72, 0.84, 0.94) * capFar * 0.10;

        let shoreY = -0.345 + 0.012 * fbm(vec2<f32>(n.x * 4.5 + 5.0, 0.5)) + curve * 0.55;
        if (n.y < shoreY) {
            let water = waterLayer(
                n.xy, shoreY, t, day, night, sunDir.x, sunUp, u.glow.rgb,
                vec3<f32>(0.040, 0.150, 0.190), vec3<f32>(0.008, 0.045, 0.070),
                skyRef, 1.0
            );
            col = mix(col, water, smoothstep(0.0, 0.012, shoreY - n.y));
        }

        // 岸边针叶树（剪影，给球里一点尺度感）。
        let treeCol = mix(vec3<f32>(0.008, 0.024, 0.028), vec3<f32>(0.028, 0.075, 0.070), day);
        var tree = treeMask(n.x, n.y, -0.50, -0.336, 0.150, 0.058);
        tree = max(tree, treeMask(n.x, n.y, -0.40, -0.340, 0.115, 0.048));
        tree = max(tree, treeMask(n.x, n.y, -0.31, -0.344, 0.082, 0.036));
        tree = max(tree, treeMask(n.x, n.y, 0.14, -0.338, 0.140, 0.056));
        tree = max(tree, treeMask(n.x, n.y, 0.24, -0.342, 0.098, 0.041));
        tree = max(tree, treeMask(n.x, n.y, 0.33, -0.346, 0.068, 0.033));
        col = mix(col, treeCol, tree);
    } else if (sceneId < 1.5) {
        // ---- 1 沙漠 ----
        // 地平线只留薄薄一层热霾，不放任何"方块"：远景全靠沙丘本身的层次。
        col = col + u.glow.rgb * exp(-abs(n.y + 0.130) * 40.0) * 0.05 * day;

        // 全场只有一股风（30°），但纹路不是一条条平行灯芯绒：
        // ① 域扭曲让条纹随地形弯；② 低频频率调制让疏密变化；③ 低频补丁让它成片出现/消失。
        let wdir = normalize(vec2<f32>(0.87, 0.49));
        let warp = vec2<f32>(
            fbm(n.xy * 2.4 + vec2<f32>(7.0, 1.0)),
            fbm(n.xy * 2.4 + vec2<f32>(2.0, 9.0))
        ) - vec2<f32>(0.5);
        let wdensity = 48.0 + 26.0 * fbm(n.xy * 1.3 + vec2<f32>(3.0, 4.0));
        let wphase = dot(n.xy + warp * 0.060, wdir) * wdensity
            + (fbm(n.xy * 3.2 + vec2<f32>(8.0, 2.0)) - 0.5) * 3.0
            + (fbm(n.xy * 6.8 + vec2<f32>(1.0, 3.0)) - 0.5) * 2.6;   // 局部抖动：脊线不再笔直
        // 非对称剖面：迎风面是细亮脊、背风面是宽一点的暗坡 —— 这是沙纹的手感。
        let ws = sin(wphase);
        let crestHi = pow(max(ws, 0.0), 2.4);
        let crestLo = pow(max(-ws, 0.0), 1.2);
        // 低频补丁：这一片有纹、那一片被风抹平
        let wpatch = smoothstep(0.04, 0.44, fbm(n.xy * 2.1 + vec2<f32>(4.0, 6.0)));
        // 沙纹只留极淡的一层手感：原来的条纹对比太像灯芯绒，压到 15%（约 ±2% 明暗）
        let wtex = (crestHi * 1.0 - crestLo * 0.42) * wpatch * 0.15;

        // 中景沙丘：脊线 + 阴/阳面
        let duneMid = -0.212 + curve * 0.9 + 0.082 * sin(n.x * 2.1 + 0.6)
            + 0.018 * (fbm(vec2<f32>(n.x * 2.2 + 9.0, 1.9)) - 0.5);
        let midLit = 0.60 + 0.40 * sin(n.x * 2.1 + 2.1);
        // 中景坡面也给一层弱一点的沙纹，否则整片读成塑料面
        col = mix(col, vec3<f32>(0.90, 0.66, 0.42) * terrLight * midLit * (1.0 + 0.15 * wtex),
            ridgeMask(n.y, duneMid));

        let duneNear = -0.318 + curve + 0.066 * sin(n.x * 3.2 + 2.0)
            + 0.012 * (fbm(vec2<f32>(n.x * 3.0 + 4.0, 2.7)) - 0.5);
        let nearLit = 0.68 + 0.32 * sin(n.x * 3.2 + 3.4);
        col = mix(col, vec3<f32>(0.96, 0.74, 0.47) * terrLight * nearLit * (1.0 + 0.15 * wtex),
            ridgeMask(n.y, duneNear));

        if (n.y < duneNear) {
            let g = clamp((duneNear - n.y) / (1.0 + duneNear), 0.0, 1.0);
            var sand = mix(vec3<f32>(0.95, 0.74, 0.47), vec3<f32>(0.84, 0.58, 0.35), smoothstep(0.0, 0.55, g));
            // 风纹：整体同向，越近越深
            sand = sand * (1.0 + (0.20 - 0.05 * g) * wtex - 0.02);
            sand = sand * (0.24 + 0.76 * day);
            sand = sand + u.glow.rgb * 0.10 * smoothstep(0.0, 0.45, g) * sunUp;
            col = mix(col, sand, smoothstep(0.0, 0.010, duneNear - n.y));
        }

        // 前景大沙丘：脊上一条亮边、坡下暗面
        let duneFront = -0.470 + curve + 0.055 * sin(n.x * 2.2 + 0.4)
            + 0.012 * (fbm(vec2<f32>(n.x * 2.4 + 2.0, 4.4)) - 0.5);
        col = col + vec3<f32>(1.0, 0.90, 0.66) * rimLine(n.y, duneFront) * 0.26 * day;
        if (n.y < duneFront) {
            let g2 = clamp((duneFront - n.y) / (1.0 + duneFront), 0.0, 1.0);
            var back = mix(vec3<f32>(0.72, 0.48, 0.28), vec3<f32>(0.46, 0.29, 0.17), smoothstep(0.0, 0.45, g2));
            back = back * (1.0 + 0.18 * wtex) * (0.24 + 0.76 * day);
            col = mix(col, back, smoothstep(0.0, 0.012, duneFront - n.y));
        }

        // 枯树剪影：立在中景沙丘脊上，枝杈细、朝一侧倒
        let deadCol = mix(vec3<f32>(0.012, 0.014, 0.014), vec3<f32>(0.20, 0.15, 0.10), day);
        let tbY = duneMid - 0.010;
        var deadTree = lineMask(n.xy, vec2<f32>(-0.552, tbY), vec2<f32>(-0.516, tbY + 0.120), 0.010);
        deadTree = max(deadTree, lineMask(n.xy, vec2<f32>(-0.534, tbY + 0.062), vec2<f32>(-0.600, tbY + 0.082), 0.007));
        deadTree = max(deadTree, lineMask(n.xy, vec2<f32>(-0.524, tbY + 0.086), vec2<f32>(-0.462, tbY + 0.140), 0.007));
        deadTree = max(deadTree, lineMask(n.xy, vec2<f32>(-0.520, tbY + 0.104), vec2<f32>(-0.500, tbY + 0.156), 0.006));
        deadTree = max(deadTree, lineMask(n.xy, vec2<f32>(-0.586, tbY + 0.074), vec2<f32>(-0.612, tbY + 0.112), 0.005));
        col = mix(col, deadCol, deadTree);

        // 右边两块石头：贴地、上面一条暖顶光
        var rock = blobMask(n.xy, vec2<f32>(0.430, duneNear + 0.002), 0.040);
        rock = max(rock, blobMask(n.xy, vec2<f32>(0.487, duneNear - 0.006), 0.026));
        let rockCol = mix(vec3<f32>(0.03, 0.02, 0.02), vec3<f32>(0.54, 0.37, 0.25), day);
        col = mix(col, rockCol, rock);
        col = col + vec3<f32>(1.0, 0.86, 0.62) * smoothstep(0.010, 0.0, abs(n.y - (duneNear + 0.036))) * rock * 0.22 * day;

        // 一株仙人掌（只留一株，纯剪影）
        let cactusCol = mix(vec3<f32>(0.02, 0.05, 0.03), vec3<f32>(0.10, 0.22, 0.13), day);
        var cactus = rectMask(n.xy, vec2<f32>(-0.352, duneMid + 0.036), vec2<f32>(0.016, 0.042));
        cactus = max(cactus, rectMask(n.xy, vec2<f32>(-0.318, duneMid + 0.014), vec2<f32>(0.021, 0.010)));
        cactus = max(cactus, rectMask(n.xy, vec2<f32>(-0.298, duneMid + 0.028), vec2<f32>(0.009, 0.026)));
        cactus = max(cactus, rectMask(n.xy, vec2<f32>(-0.380, duneMid + 0.006), vec2<f32>(0.013, 0.007)));
        col = mix(col, cactusCol, cactus);
    } else if (sceneId < 2.5) {
        // ---- 2 海洋：开阔海面 + 低多边形浪带（带涌浪起伏）----
        // 涌浪：一条长浪 + 一条反向短浪 + 一条细浪，横向传播；海面与浪带都跟着它起伏。
        let swell = 0.026 * sin(n.x * 2.4 - t * 0.75)
                  + 0.012 * sin(n.x * 5.3 + t * 0.50)
                  + 0.006 * sin(n.x * 9.7 - t * 1.20);
        let seaY = -0.318 + curve * 0.30 + 0.004 * sin(n.x * 1.6) + swell * 1.30;
        if (n.y >= seaY) {
            // 海天交界留一条亮线，避免海面直接切进天空。
            let farWave = 1.0 - smoothstep(0.0, 0.016, abs(n.y - seaY));
            col = mix(col, vec3<f32>(0.42, 0.72, 0.80) * terrLight, farWave * 0.32);
        } else {
            // wdepth = 水面图案的深度坐标：随海面一起升降，再叠一点相对涌浪，
            // 让整片浪带既跟着海面起伏，又在涌浪中上下摆动。
            let wdepth = (seaY - n.y) + swell * 0.35;
            let g = clamp(wdepth / (1.0 + seaY), 0.0, 1.0);
            // 近处青绿、远处沉蓝；夜里只剩冷色。
            let seaDay = mix(vec3<f32>(0.13, 0.52, 0.62), vec3<f32>(0.035, 0.24, 0.36),
                smoothstep(0.02, 0.85, g));
            let seaNight = vec3<f32>(0.015, 0.055, 0.10);
            var sea = mix(seaNight, seaDay, day);
            sea = mix(sea, skyRef * 0.75, (1.0 - smoothstep(0.0, 0.55, g)) * 0.28 * day);

            // 低多边形浪带：横向宽条，近处更密更亮。
            // 不再按格子切块，否则白边浪线之间会留下一格格灰色方块阴影。
            let bandPhase = wdepth * (26.0 + 30.0 * g) + n.x * 1.4;
            let band = pow(0.5 + 0.5 * sin(bandPhase), 5.0);
            sea = sea + vec3<f32>(0.10, 0.18, 0.18) * band * (0.20 + 0.48 * g) * day;
            // 第二层更细的浪脊：只在近景出现，避免远处糊成噪声。
            let finePhase = wdepth * (72.0 + 22.0 * g) + sin(n.x * 16.0 + t * 0.7) * 0.9;
            let fine = pow(0.5 + 0.5 * sin(finePhase), 9.0) * smoothstep(0.22, 0.75, g);
            sea = sea + vec3<f32>(0.16, 0.25, 0.24) * fine * 0.55 * day;

            // ---- 浪脊白沫：4 条主浪线，各自随涌浪上下起落并横向传播 ----
            let bend = 0.05 * n.x * n.x;
            let l1 = 1.0 - smoothstep(0.0035, 0.010, abs(wdepth - (0.055 + bend + 0.026 * sin(n.x * 3.1 - t * 0.90))));
            let l2 = 1.0 - smoothstep(0.004, 0.011, abs(wdepth - (0.150 + bend * 1.5 + 0.030 * sin(n.x * 2.5 - t * 0.70 + 1.1))));
            let l3 = 1.0 - smoothstep(0.005, 0.013, abs(wdepth - (0.260 + bend * 1.9 + 0.034 * sin(n.x * 2.0 - t * 0.55 + 2.2))));
            let l4 = 1.0 - smoothstep(0.006, 0.015, abs(wdepth - (0.390 + bend * 2.2 + 0.038 * sin(n.x * 1.6 - t * 0.45 + 0.5))));
            var crest = max(max(l1, l2), max(l3, l4));
            crest = crest * (1.0 - smoothstep(0.74, 1.0, abs(n.x)));
            // 横向断开一点，别变成四条规整白线；断口处压得更暗，只留柔和的亮条。
            let seg = 0.15 + 0.45 * smoothstep(0.05, 0.45, sin(n.x * 8.0 + wdepth * 6.0));
            crest = crest * seg;
            sea = sea + vec3<f32>(0.56, 0.68, 0.72) * crest * (0.13 + 0.19 * g) * day;

            // 细碎浪花只在近处出现，远处不糊成噪点。
            let foamCell = floor(vec2<f32>(n.x * 90.0, wdepth * 160.0 - t * 1.5));
            let foam = step(0.94, hash21(foamCell)) * smoothstep(0.18, 0.65, g);
            sea = sea + vec3<f32>(0.65, 0.82, 0.84) * foam * 0.14 * day;
            let path = exp(-pow((n.x - sunDir.x) * 4.5, 2.0)) * (0.20 + 0.80 * sunUp);
            sea = sea + u.glow.rgb * path * (band + fine * 0.5 + crest * 0.40) * 0.16 * day;
            col = mix(col, sea, smoothstep(0.0, 0.008, seaY - n.y));
        }
        // 不再叠扁平白云：它的椭圆团会被读成太阳以外的第二个圆点。
        // 天空层次交给上面的 fbm 云层。
    } else if (sceneId < 3.5) {
        // ---- 3 小岛：低多边形热带小岛（对照参考图重做 2026-11-29） ----
        // 构图：水面占下三分之一，岛是"一圈沙洲 + 中间绿顶"，棕榈立着、石头成组躺在沙上。
        let seaY = -0.320 + curve * 0.24;
        // 风力：无风也留一点海风微摆，有风时摆幅明显变大。
        let windAmp = clamp(0.42 + u.wind * 0.10, 0.42, 1.30);

        // ---------- 小海滩（主沙滩下方那片沙洲）：向上抬，上缘直接埋进主沙滩下缘，连成一片 ----------
        // 高度仍是主岛沙滩前缘的 2/3（半高 0.050 → 0.033），中心抬到 seaY - 0.190。
        let frontC = vec2<f32>(0.0, seaY - 0.190);
        let frontHalf = vec2<f32>(0.335, 0.033);
        let frontE = (n.x / frontHalf.x) * (n.x / frontHalf.x)
            + ((n.y - frontC.y) / frontHalf.y) * ((n.y - frontC.y) / frontHalf.y);
        // 边缘也做低多边形起伏，和水面之间不是一条数学椭圆
        let frontEdgeN = 1.0 + 0.12 * (vnoise(n.xy * 17.0) - 0.5) * 2.0;
        let frontM = 1.0 - smoothstep(frontEdgeN - 0.02, frontEdgeN + 0.02, frontE);

        // ---------- 岸浪：唯一一条会扫上沙滩的浪 ----------
        // 海面的白线和小海滩的洗滩水位共用这条曲线（以 seaY 为原点的深度），
        // 白线扫到哪、沙滩就淹到哪 —— 两者永远同步，不再各算一套缓慢正弦。
        let shoreWave = 0.190
            + 0.026 * sin(n.x * 3.4 - t * 1.9)
            + 0.012 * sin(n.x * 7.3 - t * 2.7 + 1.1);
        let washY = seaY - shoreWave;

        // ---------- 水面：纯色绿松石 + 3 条水平微弯白线（无远近渐变、无太阳亮带） ----------
        if (n.y < seaY) {
            let wl = seaY - n.y;
            var water = vec3<f32>(0.16, 0.62, 0.68);
            water = mix(vec3<f32>(0.01, 0.05, 0.08), water, day);

            // 岛脚浅滩亮青绿带
            let shoal = exp(-pow((seaY - n.y) / 0.055, 2.0)) * (1.0 - smoothstep(0.42, 0.70, abs(n.x)));
            water = mix(water, vec3<f32>(0.34, 0.90, 0.86) * (0.35 + 0.65 * day), shoal * 0.55);

            // 沙洲周边的浅水晕：让那片小海滩读成浮在浅滩上的沙洲，而不是一块贴在水面的色块
            let barHalo = (1.0 - smoothstep(1.0, 1.55, frontE)) * exp(-wl / 0.22);
            water = mix(water, vec3<f32>(0.30, 0.86, 0.82) * (0.32 + 0.68 * day), barHalo * 0.30);

            // 暖阳光在水面的碎反光：越靠近太阳方位越暖、越亮
            let glint = exp(-pow((n.x - sunDir.x) * 4.5, 2.0)) * (0.25 + 0.75 * sunUp);
            water = water + vec3<f32>(0.46, 0.30, 0.08) * glint * 0.28 * day;

            // 3 条白线：第一条和第三条原地上下起伏；第二条就是那条岸浪，位置取上面的 shoreWave，
            // 所以沙滩上的洗滩白沫和海面这条白线是同一条。
            let bend = 0.055 * n.x * n.x;
            let wt = t;
            let rise1 = 0.011 * sin(n.x * 6.0) * sin(wt * 3.2);
            let rise3 = 0.017 * sin(n.x * 4.0 + 2.0) * sin(wt * 2.0 + 2.0);
            let l1 = 1.0 - smoothstep(0.004, 0.010, abs(wl - (0.060 + bend + rise1)));
            let l2 = 1.0 - smoothstep(0.005, 0.013, abs(wl - shoreWave));
            let l3 = 1.0 - smoothstep(0.005, 0.016, abs(wl - (0.260 + bend * 2.2 + rise3)));
            var lines = max(max(l1, l2), l3) * (1.0 - smoothstep(0.75, 1.0, abs(n.x)));
            let seg = 0.18 + 0.82 * smoothstep(0.05, 0.45, sin(n.x * 11.0 + wl * 6.0));
            lines = lines * seg;
            water = water + vec3<f32>(0.86, 0.99, 0.98) * lines * 0.55 * day;

            // 贴岛白沫：边缘随时间轻微呼吸
            let foam = (1.0 - smoothstep(0.004, 0.016, wl))
                * (1.0 - smoothstep(0.50, 0.66, abs(n.x)))
                * (0.80 + 0.20 * sin(wt * 2.5 + n.x * 4.0));
            water = water + vec3<f32>(0.95, 1.0, 1.0) * foam * 0.55 * day;

            col = mix(col, water, smoothstep(0.0, 0.005, wl));
        }

        // ---------- 岛体：上平下弧的低多边形平台地，边缘高频噪声扰动 ----------
        let isleW = 0.60;
        let ryTop = 0.070;   // 上半平拱（视角抬升后顶面更平直）
        let ryBot = 0.150;   // 下半前缘走弧
        let cy0 = seaY - 0.020; // 整体向下移岛高约 1/3
        let ix = abs(n.x) / isleW;
        let dome = sqrt(max(1.0 - ix * ix, 0.0));
        let dyI = n.y - cy0;
        let ryI = select(ryBot, ryTop, dyI > 0.0);
        // 上平下弧包络
        let el = (n.x / isleW) * (n.x / isleW)
            + (dyI / ryI) * (dyI / ryI);
        // 极高频噪声扰动轮廓边缘：下半前缘扰动更大更碎，上半地面边缘相对平顺
        let edgeAmp = select(0.16, 0.08, dyI > 0.0);
        let edgeN = 1.0 + edgeAmp * (vnoise(n.xy * 32.0) - 0.5) * 2.0;
        let inIsland = 1.0 - smoothstep(edgeN - 0.03, edgeN + 0.03, el);
        let isleEdge = inIsland;

        let sandTop = cy0 + 0.010 + 0.012 * dome;

        let grassCol = mix(vec3<f32>(0.008, 0.030, 0.016), vec3<f32>(0.40, 0.66, 0.22), day);
        let sandA = mix(vec3<f32>(0.032, 0.028, 0.018), vec3<f32>(1.00, 0.80, 0.46), day);
        let sandB = mix(vec3<f32>(0.028, 0.024, 0.014), vec3<f32>(0.94, 0.74, 0.40), day);
        // 沙地低多边形分块：竖向四列，相邻列一档略深黄（整片沙同一套色，无水平断带）
        let sandCell = step(0.5, fract(n.x * 4.0));
        var sandFace = mix(sandA, sandB, sandCell);
        // 朝阳一侧的沙滩更亮更暖：暖光来自太阳方位
        let sandLit = exp(-pow((n.x - sunDir.x) * 2.2, 2.0)) * sunUp * day;
        sandFace = sandFace + vec3<f32>(0.10, 0.06, 0.01) * sandLit;

        // ---------- 小海滩（沙洲）：先铺在岛体下面，上缘被主沙滩盖住，于是两者连成一片 ----------
        // 洗滩水位直接用上面那条岸浪（washY），和海面第二条白线同步：白线扫到哪，沙滩淹到哪。
        // 只在水位以上铺沙：水位以下不画，让下面的海水和浪线自然露出来（这就是"被浪盖住"）
        let dryM = frontM * smoothstep(washY - 0.006, washY + 0.004, n.y);
        col = mix(col, sandFace, dryM);
        // 湿沙：紧贴水位线的一条暗带，沙洲才有"被浪洗过"的坡面
        let dampM = frontM
            * (1.0 - smoothstep(0.002, 0.014, n.y - washY))
            * (1.0 - smoothstep(0.0, 0.004, washY - n.y));
        col = col * (1.0 - dampM * 0.16);
        // 浪缘白沫：贴着洗滩水位走，随浪来回扫过沙面
        let washFoam = frontM * (1.0 - smoothstep(0.003, 0.012, abs(n.y - washY)))
            * (1.0 - smoothstep(0.46, 0.66, abs(n.x)));
        col = col + vec3<f32>(0.90, 1.0, 1.0) * washFoam * 0.50 * day;

        col = mix(col, sandFace, inIsland);


        // 草台：岛内、沙内沿以上，边界一条跟着 dome 走的硬边弧
        let grassM = inIsland * smoothstep(sandTop - 0.006, sandTop + 0.010, n.y);
        col = mix(col, grassCol, grassM);

        // ---------- 草地：硬边三角草丛（随海风整体偏斜） ----------
        // 草越高偏得越多：把采样点横移，等价于"风把草叶吹弯"。
        let grassShear = 0.40 * windGust(t, 0.0) * windAmp * (n.y - seaY);
        let grassP = vec2<f32>(n.x - grassShear, n.y);
        var tuft = grassTuft(grassP, vec2<f32>(-0.26, seaY + 0.018), 0.070);
        tuft = max(tuft, grassTuft(grassP, vec2<f32>( 0.135, seaY + 0.026), 0.068));
        tuft = max(tuft, grassTuft(grassP, vec2<f32>( 0.19, seaY + 0.030), 0.084));
        tuft = max(tuft, grassTuft(grassP, vec2<f32>( 0.25, seaY + 0.024), 0.056));
        tuft = max(tuft, grassTuft(grassP, vec2<f32>( 0.34, seaY + 0.006), 0.052));
        tuft = max(tuft, grassTuft(grassP, vec2<f32>(-0.10, seaY + 0.048), 0.048));
        // 散落在上半地面的矮草
        tuft = max(tuft, grassTuft(grassP, vec2<f32>(-0.46, seaY + 0.012), 0.038));
        tuft = max(tuft, grassTuft(grassP, vec2<f32>(-0.33, seaY + 0.022), 0.032));
        tuft = max(tuft, grassTuft(grassP, vec2<f32>( 0.02, seaY + 0.030), 0.034));
        tuft = max(tuft, grassTuft(grassP, vec2<f32>( 0.30, seaY + 0.016), 0.026));
        tuft = max(tuft, grassTuft(grassP, vec2<f32>( 0.44, seaY + 0.014), 0.032));
        let tuftCol = mix(vec3<f32>(0.006, 0.022, 0.010), vec3<f32>(0.19, 0.42, 0.10), day);
        // 草丛根部宽松遮罩：只约束根在岛上、横向在岛宽内，叶尖允许探出上缘轮廓
        let grassRoot = smoothstep(seaY - 0.005, seaY + 0.015, n.y);
        let grassSpan = smoothstep(1.05, 0.95, ix);
        let grassMask = tuft * grassRoot * grassSpan;
        col = mix(col, tuftCol, grassMask);

        // ---------- 岩石：纯多边形 SDF（五/六边形），半平面相交切亮/暗两档纯色面 ----------
        let r1c = vec2<f32>(-0.55, seaY + 0.005);
        let r1 = ngonSd(n.xy, r1c, 0.022, 5.0, 0.60);
        let r2c = vec2<f32>(-0.40, seaY + 0.015);
        let r2 = ngonSd(n.xy, r2c, 0.115, 5.0, 0.20);
        let r3c = vec2<f32>(-0.16, seaY + 0.018);
        let r3 = ngonSd(n.xy, r3c, 0.088, 5.0, 0.50);
        let r4c = vec2<f32>(-0.08, seaY + 0.004);
        let r4 = ngonSd(n.xy, r4c, 0.024, 5.0, 0.90);
        let r5c = vec2<f32>( 0.04, seaY + 0.002);
        let r5 = ngonSd(n.xy, r5c, 0.020, 5.0, 0.30);
        let r6c = vec2<f32>( 0.18, seaY + 0.010);
        let r6 = ngonSd(n.xy, r6c, 0.028, 5.0, 0.70);
        let r7c = vec2<f32>( 0.30, seaY + 0.004);
        let r7 = ngonSd(n.xy, r7c, 0.022, 5.0, 0.10);
        let r8c = vec2<f32>( 0.38, seaY + 0.010);
        let r8 = ngonSd(n.xy, r8c, 0.030, 6.0, 0.40);
        let r9c = vec2<f32>( 0.50, seaY + 0.015);
        let r9 = ngonSd(n.xy, r9c, 0.092, 5.0, 0.15);
        let m1 = 1.0 - smoothstep(-0.020, 0.020, r1);
        let m2 = 1.0 - smoothstep(-0.020, 0.020, r2);
        let m3 = 1.0 - smoothstep(-0.020, 0.020, r3);
        let m4 = 1.0 - smoothstep(-0.020, 0.020, r4);
        let m5 = 1.0 - smoothstep(-0.020, 0.020, r5);
        let m6 = 1.0 - smoothstep(-0.020, 0.020, r6);
        let m7 = 1.0 - smoothstep(-0.020, 0.020, r7);
        let m8 = 1.0 - smoothstep(-0.020, 0.020, r8);
        let m9 = 1.0 - smoothstep(-0.020, 0.020, r9);
        let rockM = max(max(max(m1, m2), max(m3, m4)), max(max(max(m5, m6), max(m7, m8)), m9));
        // 跟踪最近一块：取局部坐标，用一条半平面切出亮面 / 暗面（固定纯色，非光照点积）
        var nearSd = 1e9;
        var nearC = r2c;
        var nearRot = 0.20;
        if (r1 < nearSd) { nearSd = r1; nearC = r1c; nearRot = 0.60; }
        if (r2 < nearSd) { nearSd = r2; nearC = r2c; nearRot = 0.20; }
        if (r3 < nearSd) { nearSd = r3; nearC = r3c; nearRot = 0.50; }
        if (r4 < nearSd) { nearSd = r4; nearC = r4c; nearRot = 0.90; }
        if (r5 < nearSd) { nearSd = r5; nearC = r5c; nearRot = 0.30; }
        if (r6 < nearSd) { nearSd = r6; nearC = r6c; nearRot = 0.70; }
        if (r7 < nearSd) { nearSd = r7; nearC = r7c; nearRot = 0.10; }
        if (r8 < nearSd) { nearSd = r8; nearC = r8c; nearRot = 0.40; }
        if (r9 < nearSd) { nearSd = r9; nearC = r9c; nearRot = 0.15; }
        let qa = nearRot + 0.70;
        let qa2 = nearRot + 0.70 + 1.20;
        let qq = n.xy - nearC;
        let hp1 = qq.x * cos(qa) + qq.y * sin(qa);
        let hp2 = qq.x * cos(qa2) + qq.y * sin(qa2);
        let rockLit  = vec3<f32>(0.80, 0.50, 0.40);
        let rockMid  = vec3<f32>(0.72, 0.42, 0.34);
        let rockDark = vec3<f32>(0.60, 0.30, 0.30);
        // 三档纯色面：hp1<0 暗面；hp1>=0 且 hp2<0 中间面；两切面都为正为亮面
        var rockFace = rockDark;
        if (hp1 >= 0.0) {
            rockFace = select(rockMid, rockLit, hp2 >= 0.0);
        }
        col = mix(col, mix(vec3<f32>(0.02, 0.012, 0.010), rockFace, day), rockM);

        // ---------- 棕榈：五棵（4 绿 1 金），高大比例；锯齿三角叶，分两档纯色 flat shading ----------
        let pA = palmFacet(n.xy, vec2<f32>(-0.50, seaY + 0.010), -0.020, 0.240, 0.82, 1.0, t, 0.0, windAmp);
        let pB = palmFacet(n.xy, vec2<f32>(-0.27, seaY + 0.028), -0.070, 0.420, 1.08, 1.0, t, 1.7, windAmp);
        let pC = palmFacet(n.xy, vec2<f32>(-0.02, seaY + 0.024),  0.010, 0.350, 0.98, 1.0, t, 3.1, windAmp);
        let pD = palmFacet(n.xy, vec2<f32>(-0.15, seaY + 0.018), -0.010, 0.200, 0.72, 1.0, t, 4.6, windAmp);
        let pE = palmFacet(n.xy, vec2<f32>( 0.40, seaY + 0.006),  0.030, 0.370, 1.04, 1.9, t, 5.9, windAmp);
        let palmBase = smoothstep(seaY + 0.004, seaY + 0.020, n.y);
        let trunkM = max(max(max(pA.x, pB.x), max(pC.x, pD.x)), pE.x) * palmBase;
        let greenAll = max(max(max(pA.y, pB.y), max(pC.y, pD.y)), 0.0) * palmBase;
        let greenHi = max(max(max(pA.z, pB.z), max(pC.z, pD.z)), 0.0) * palmBase;
        let goldAll = pE.y * palmBase;
        let goldHi = pE.z * palmBase;
        // 两档纯色面（非渐变）：背光叶深、受光叶亮；树干纯棕折线
        let trunkCol = mix(vec3<f32>(0.02, 0.015, 0.012), vec3<f32>(0.50, 0.32, 0.19), day);
        let leafDarkC = mix(vec3<f32>(0.010, 0.035, 0.018), vec3<f32>(0.18, 0.44, 0.16), day);
        let leafLitC = mix(vec3<f32>(0.012, 0.045, 0.022), vec3<f32>(0.48, 0.74, 0.26), day);
        let goldDarkC = mix(vec3<f32>(0.030, 0.024, 0.010), vec3<f32>(0.70, 0.47, 0.12), day);
        let goldLitC = mix(vec3<f32>(0.035, 0.028, 0.012), vec3<f32>(0.98, 0.70, 0.22), day);
        col = mix(col, leafDarkC, greenAll);
        col = mix(col, leafLitC, greenHi);
        col = mix(col, goldDarkC, goldAll);
        col = mix(col, goldLitC, goldHi);
        col = mix(col, trunkCol, trunkM);

        // 植物也吃光：夕照时朝阳一侧的叶面染暖，夜里只留一层月光冷边，
        // 让同一丛棕榈在清晨/正午/黄昏/深夜不是同一个色块。
        let plantM = clamp(greenAll + goldAll + trunkM + grassMask, 0.0, 1.0);
        let lowSunK = (1.0 - smoothstep(0.10, 0.45, sin(sunAltReal))) * sunUp;
        let sunSide = exp(-pow((n.x - sunDir.x) * 1.5, 2.0));
        col = col + vec3<f32>(1.0, 0.55, 0.22) * plantM * sunSide * lowSunK * 0.46;
        col = col + vec3<f32>(0.22, 0.32, 0.44) * plantM * moonAmt * 0.18;
        // 入夜后整丛植物压成剪影（只留月光冷边），和白天/黄昏拉开
        col = mix(col, vec3<f32>(0.03, 0.06, 0.08), plantM * night * 0.55);

        // ---------- 海鸟 ----------
        let birdCol = mix(vec3<f32>(0.02, 0.03, 0.04), vec3<f32>(0.10, 0.16, 0.18), day);
        var birds = birdMask(n.xy, vec2<f32>(-0.36, 0.22), 1.10);
        birds = max(birds, birdMask(n.xy, vec2<f32>( 0.14, 0.17), 0.85));
        birds = max(birds, birdMask(n.xy, vec2<f32>( 0.48, 0.28), 0.65));
        col = mix(col, birdCol, birds * 0.80 * day);
    } else if (sceneId < 4.5) {
        // ---- 4 乡村 ----
        let hillFar = -0.150 + curve * 0.60
            + 0.045 * (fbm(vec2<f32>(n.x * 2.0 + 5.0, 0.3)) - 0.5);
        let hillMid = -0.245 + curve * 0.90 + 0.035 * sin(n.x * 2.4 + 1.1)
            + 0.025 * (fbm(vec2<f32>(n.x * 3.0 + 8.0, 1.1)) - 0.5);
        let hillNear = -0.335 + curve + 0.018 * sin(n.x * 3.6);

        col = mix(col, vec3<f32>(0.34, 0.50, 0.52) * terrLight, ridgeMask(n.y, hillFar));
        col = mix(col, vec3<f32>(0.22, 0.46, 0.27) * terrLight, ridgeMask(n.y, hillMid));
        col = mix(col, vec3<f32>(0.14, 0.36, 0.19) * terrLight, ridgeMask(n.y, hillNear));

        // 田埂：顺着中景丘的等高线走，越近越宽。
        if (n.y < hillMid) {
            let g = clamp((hillMid - n.y) / (1.0 + hillMid), 0.0, 1.0);
            let furrow = pow(0.5 + 0.5 * sin((hillMid - n.y) * 34.0 + n.x * 2.0
                + (fbm(vec2<f32>(n.x * 3.0, n.y * 4.0)) - 0.5) * 3.0), 2.0);
            var grass = mix(vec3<f32>(0.20, 0.44, 0.24), vec3<f32>(0.12, 0.32, 0.17), smoothstep(0.0, 0.55, g));
            grass = grass * (1.0 + 0.18 * furrow) * (0.18 + 0.82 * day);
            // 草色的斑块（明暗起伏），避免整坡一块死绿。
            let patchN = fbm(vec2<f32>(n.x * 5.0, n.y * 3.0 + 2.0));
            grass = grass * (0.92 + 0.22 * patchN);
            col = mix(col, grass, smoothstep(0.0, 0.012, hillMid - n.y));
        }

        // 小房子：白墙 + 深屋顶 + 夜里暖窗（温暖清新风的关键小物）。
        let houseBase = -0.268;
        let wall = rectMask(n.xy, vec2<f32>(0.195, houseBase + 0.028), vec2<f32>(0.045, 0.028));
        let roofM = triMask(n.x, n.y, 0.195, houseBase + 0.056, 0.050, 0.115);
        let houseCol = mix(vec3<f32>(0.02, 0.03, 0.035), vec3<f32>(0.90, 0.88, 0.82), day);
        let roofCol = mix(vec3<f32>(0.015, 0.018, 0.022), vec3<f32>(0.62, 0.32, 0.26), day);
        col = mix(col, houseCol, wall);
        col = mix(col, roofCol, roofM);
        let win = rectMask(n.xy, vec2<f32>(0.195, houseBase + 0.026), vec2<f32>(0.014, 0.012));
        col = mix(col, vec3<f32>(1.0, 0.78, 0.42), win * (0.25 + 0.75 * night) * 0.85);

        // 小路：从房子往下走，暖灰土色，把画面拉出纵深。
        let pathM = lineMask(n.xy, vec2<f32>(0.192, -0.252), vec2<f32>(0.120, -0.380), 0.017)
            + lineMask(n.xy, vec2<f32>(0.120, -0.372), vec2<f32>(0.010, -0.520), 0.016);
        col = mix(col, mix(vec3<f32>(0.05, 0.05, 0.04), vec3<f32>(0.78, 0.68, 0.52), day), pathM);

        // 远处第二间红顶小屋（缩小、偏侧），增加居住感。
        let wall2 = rectMask(n.xy, vec2<f32>(-0.140, -0.212), vec2<f32>(0.026, 0.017));
        let roof2 = triMask(n.x, n.y, -0.140, -0.192, 0.032, 0.070);
        col = mix(col, mix(vec3<f32>(0.02, 0.03, 0.035), vec3<f32>(0.88, 0.86, 0.80), day), wall2);
        col = mix(col, mix(vec3<f32>(0.015, 0.018, 0.022), vec3<f32>(0.55, 0.28, 0.24), day), roof2);
        let win2 = rectMask(n.xy, vec2<f32>(-0.140, -0.212), vec2<f32>(0.008, 0.007));
        col = mix(col, vec3<f32>(1.0, 0.78, 0.42), win2 * (0.2 + 0.8 * night) * 0.7);

        // 阔叶树：圆团树冠 + 细树干。
        let leafCol = mix(vec3<f32>(0.010, 0.030, 0.016), vec3<f32>(0.13, 0.34, 0.18), day);
        let trunkCol = mix(vec3<f32>(0.010, 0.012, 0.012), vec3<f32>(0.24, 0.18, 0.12), day);
        var trunk = rectMask(n.xy, vec2<f32>(-0.36, -0.300), vec2<f32>(0.006, 0.026));
        trunk = max(trunk, rectMask(n.xy, vec2<f32>(0.42, -0.318), vec2<f32>(0.005, 0.022)));
        var leaf = blobMask(n.xy, vec2<f32>(-0.36, -0.262), 0.042);
        leaf = max(leaf, blobMask(n.xy, vec2<f32>(-0.325, -0.276), 0.028));
        leaf = max(leaf, blobMask(n.xy, vec2<f32>(0.42, -0.284), 0.036));
        leaf = max(leaf, blobMask(n.xy, vec2<f32>(0.455, -0.296), 0.024));
        col = mix(col, trunkCol, trunk);
        col = mix(col, leafCol, leaf);
    } else {
        // ---- 5 城市 ----
        // 手机上不用球面坐标：球面会把地面压成明显的弧，整体像在仰视。
        // 方形画布直接用屏幕坐标，地平线拉平；桌面圆盘仍保留原球面。
        let phoneCity = square;
        let cN = select(n.xy, qRaw, phoneCity);
        let cityCurve = select(curve, 0.0, phoneCity);
        let cityBottom = select(-0.375 + cityCurve * 0.85, -0.170, phoneCity);
        let cityTop = select(-0.132 + cityCurve * 0.30, 0.200, phoneCity);
        // 贴图底部还有一排白色屋顶，直接对齐街面会变成一条亮白带；
        // 把纹理底压到街面以下，让这排屋顶被前景挡住。
        let texBottom = cityBottom - 0.090;
        let texTop = cityTop + 0.004;
        let texV = 1.0 - clamp((cN.y - texBottom) / max(texTop - texBottom, 0.001), 0.0, 1.0);
        let cityUV = vec2<f32>((cN.x + 1.0) * 0.5, texV);
        let citySample = textureSample(city_tex, city_samp, cityUV);
        let cityBand = smoothstep(cityBottom - 0.008, cityBottom + 0.015, cN.y)
            * (1.0 - smoothstep(cityTop - 0.02, cityTop, cN.y));
        let cityTint = mix(vec3<f32>(0.14, 0.17, 0.24), vec3<f32>(1.0, 0.98, 0.94), day);

        var cityCol = citySample.rgb * cityTint;
        // 夜窗：按贴图 UV 撒规则小窗格，只落在楼体 alpha 上。
        // 原始贴图没有夜间自发光，这样天黑后远景楼群不会变成一块黑板。
        // 桌面圆盘只有一百多像素，手机那套细窗格会细到看不见；
        // 桌面单独用更粗的窗格并提亮，手机保持原密度。
        let winGrid = select(vec2<f32>(64.0, 20.0), vec2<f32>(260.0, 72.0), phoneCity);
        let winUV = vec2<f32>(cityUV.x * winGrid.x, texV * winGrid.y);
        let winCell = floor(winUV);
        let winF = fract(winUV);
        let winShape = step(0.16, winF.x) * step(winF.x, 0.84)
            * step(0.18, winF.y) * step(winF.y, 0.82);
        let litRnd = hash21(winCell);
        let litCut = select(0.68, 0.905, phoneCity);
        let lit = step(litCut, litRnd) * winShape * smoothstep(0.04, 0.40, citySample.a);
        let warm = step(0.72, hash21(winCell + vec2<f32>(11.3, 4.7)));
        let winCol = mix(vec3<f32>(1.0, 0.80, 0.48), vec3<f32>(0.72, 0.88, 1.0), warm);
        let winBoost = select(1.55, 1.0, phoneCity);
        cityCol += winCol * lit * night * (0.70 + 0.30 * hash21(winCell + vec2<f32>(3.1, 9.2))) * 1.35 * winBoost;

        col = mix(col, cityCol, citySample.a * cityBand * 0.98);

        // ---- 近景左楼（贴左缘）----
        let nearBase = cityBottom - 0.005;
        let nL = vec2<f32>(-0.90, nearBase + 0.185);
        let nearL = rectMask(cN, nL, vec2<f32>(0.158, 0.185));
        var lfac = mix(vec3<f32>(0.025, 0.028, 0.036), vec3<f32>(0.145, 0.135, 0.122), day);
        // 楼层横线 + 顶部檐口，别让近景楼像一块纯色板。
        lfac = lfac * (0.88 + 0.12 * smoothstep(0.45, 0.95, fract((cN.y - nearBase) * 28.0)));
        col = mix(col, lfac, nearL);
        let lx = (cN.x - nL.x + 0.158) / 0.316;
        let ly = (cN.y - nL.y + 0.185) / 0.370;
        let lGrid = vec2<f32>(floor(lx * 7.0), floor(ly * 17.0));
        let lU = fract(lx * 7.0);
        let lV = fract(ly * 17.0);
        let lwin = step(0.20, lU) * (1.0 - smoothstep(0.76, 0.84, lU))
            * step(0.18, lV) * (1.0 - smoothstep(0.70, 0.78, lV));
        let lTone = hash21(lGrid + vec2<f32>(2.7, 8.1));
        let lGlass = mix(vec3<f32>(0.018, 0.024, 0.034), vec3<f32>(0.20, 0.235, 0.265), day * (0.50 + 0.50 * lTone));
        col = mix(col, lGlass, lwin * nearL * 0.82);
        let lLit = lwin * nearL * step(0.84, hash21(lGrid + vec2<f32>(6.3, 1.9))) * night;
        col = mix(col, mix(vec3<f32>(1.0, 0.80, 0.50), vec3<f32>(0.92, 0.94, 0.84), step(0.85, lTone)), lLit * 0.92);
        // 窗台/空调板的小横线
        col = col + vec3<f32>(0.05, 0.05, 0.055) * day
            * (1.0 - smoothstep(0.0, 0.07, abs(lV - 0.80))) * nearL;

        // 雨棚
        let awn = rectMask(cN, vec2<f32>(-0.90, nearBase + 0.072), vec2<f32>(0.150, 0.016));
        let awnStripe = step(0.5, fract((cN.x + 1.0) * 9.0));
        col = mix(col, mix(vec3<f32>(0.12, 0.08, 0.08), vec3<f32>(0.78, 0.34, 0.32), day),
            awn * (0.55 + 0.45 * awnStripe));

        // 霓虹竖牌（品红）
        let neonL = rectMask(cN, vec2<f32>(-0.735, nearBase + 0.210), vec2<f32>(0.008, 0.052));
        let neonGlowL = exp(-pow((cN.x + 0.735) * 9.0, 2.0) - pow((cN.y - (nearBase + 0.210)) * 4.0, 2.0));
        col = col + vec3<f32>(1.0, 0.32, 0.55) * (neonL * 1.1 + neonGlowL * 0.18) * (0.30 + 0.70 * night);

        // 雨棚下的暖光橱窗
        let shopGlow = exp(-pow((cN.x + 0.865) * 4.5, 2.0) - pow((cN.y - (nearBase + 0.048)) * 11.0, 2.0));
        col = col + vec3<f32>(1.0, 0.76, 0.42) * shopGlow * night * 0.20;

        // ---- 近景右楼（贴右缘）----
        let nR = vec2<f32>(0.90, nearBase + 0.180);
        let nearR = rectMask(cN, nR, vec2<f32>(0.150, 0.180));
        var rfac = mix(vec3<f32>(0.018, 0.024, 0.034), vec3<f32>(0.075, 0.095, 0.125), day);
        rfac = rfac * (0.86 + 0.14 * smoothstep(0.40, 0.95, fract((cN.y - nearBase) * 32.0)));
        col = mix(col, rfac, nearR);
        let rx = (cN.x - nR.x + 0.150) / 0.300;
        let ry = (cN.y - nR.y + 0.180) / 0.360;
        let rGrid = vec2<f32>(floor(rx * 6.0), floor(ry * 20.0));
        let rU = fract(rx * 6.0);
        let rV = fract(ry * 20.0);
        let rwin = step(0.16, rU) * (1.0 - smoothstep(0.80, 0.88, rU))
            * step(0.14, rV) * (1.0 - smoothstep(0.72, 0.80, rV));
        let rTone = hash21(rGrid + vec2<f32>(4.2, 7.7));
        let rGlass = mix(vec3<f32>(0.015, 0.022, 0.034), vec3<f32>(0.13, 0.20, 0.28), day * (0.45 + 0.55 * rTone));
        col = mix(col, rGlass, rwin * nearR * 0.85);
        let rLit = rwin * nearR * step(0.86, hash21(rGrid + vec2<f32>(9.1, 3.3))) * night;
        col = mix(col, mix(vec3<f32>(0.85, 0.93, 1.0), vec3<f32>(1.0, 0.84, 0.56), step(0.80, rTone)), rLit * 0.85);

        // 屋顶天线
        col = mix(col, vec3<f32>(0.10, 0.12, 0.14) * terrLight,
            lineMask(cN, vec2<f32>(0.885, cityTop - 0.02), vec2<f32>(0.885, cityTop + 0.078), 0.005));

        // 青霓虹横牌
        let neonR = rectMask(cN, vec2<f32>(0.735, nearBase + 0.195), vec2<f32>(0.007, 0.044));
        let neonGlowR = exp(-pow((cN.x - 0.735) * 9.0, 2.0) - pow((cN.y - (nearBase + 0.195)) * 4.2, 2.0));
        col = col + vec3<f32>(0.30, 0.86, 1.0) * (neonR * 1.1 + neonGlowR * 0.18) * (0.26 + 0.74 * night);

        // ---- 前景：横向街道（楼景与绿地之间）+ 近处绿地 ----
        // 这条路不再朝镜头延伸，而是横着从画面左边穿到右边；
        // 地面只做很轻的下垂弧，保留一点地球感，但不能把楼压弯。
        let streetY = cityBottom + 0.002;
        if (cN.y < streetY) {
            let d = streetY - cN.y;
            let arc = -0.010 * cN.x * cN.x;
            let dd = d + arc;
            let walkEnd = 0.020;
            let roadTop = 0.022;
            let roadBot = 0.148;
            let curbEnd = 0.160;

            // 草地打底，横向街道下方整片都是绿地。
            let gTex = fbm(cN * vec2<f32>(7.0, 11.0));
            var green = mix(vec3<f32>(0.014, 0.038, 0.018), vec3<f32>(0.105, 0.235, 0.105), day);
            green = green * (0.72 + 0.48 * gTex);
            // 很淡的割草纹，给大片绿地一点层次。
            green = green * (0.96 + 0.04 * step(0.5, fract((cN.y - streetY) * 40.0)));

            // 沥青：横向路带的明暗更均匀，只保留细颗粒和车道磨损。
            let aTex = fbm(cN * vec2<f32>(12.0, 46.0));
            var asphalt = mix(vec3<f32>(0.022, 0.025, 0.030), vec3<f32>(0.100, 0.106, 0.118), day);
            asphalt = asphalt * (0.84 + 0.26 * aTex);
            let roadBand = smoothstep(roadTop - 0.002, roadTop + 0.002, dd)
                * (1.0 - smoothstep(roadBot - 0.002, roadBot + 0.002, dd));
            var ground = mix(green, asphalt, roadBand);
            // 靠路缘的两条深色磨损带
            let wear = exp(-pow((dd - (roadTop + 0.020)) * 34.0, 2.0))
                + exp(-pow((dd - (roadBot - 0.020)) * 34.0, 2.0));
            ground = ground * (1.0 - 0.06 * wear * roadBand);

            // 路缘石：上下两条浅灰，横贯画面。
            let curbLine = 1.0 - smoothstep(0.0025, 0.0060, abs(dd - roadTop))
                + 1.0 - smoothstep(0.0025, 0.0060, abs(dd - roadBot));
            ground = mix(ground, mix(vec3<f32>(0.08, 0.085, 0.09), vec3<f32>(0.40, 0.40, 0.39), day),
                clamp(curbLine, 0.0, 1.0) * 0.9);

            // 车道线：中间白色虚线 + 两条实线边线，都是横向走向。
            let centerY = (roadTop + roadBot) * 0.5;
            let centerDash = (1.0 - smoothstep(0.0030, 0.0060, abs(dd - centerY)))
                * step(0.55, fract(cN.x * 24.0));
            let edgeLine = (1.0 - smoothstep(0.0020, 0.0045, abs(dd - (roadTop + 0.009))))
                + (1.0 - smoothstep(0.0020, 0.0045, abs(dd - (roadBot - 0.009))));
            let paint = clamp(centerDash + edgeLine, 0.0, 1.0) * roadBand;
            ground = mix(ground, mix(vec3<f32>(0.22, 0.23, 0.25), vec3<f32>(0.86, 0.85, 0.80), day),
                paint * 0.88);

            // 靠楼一侧的人行道：浅暖灰，带砖缝；再往上是城市贴图。
            let walk = 1.0 - smoothstep(walkEnd, walkEnd + 0.003, dd);
            let tileX = step(0.5, fract((cN.x + 1.0) * 22.0));
            let tileY = step(0.5, fract(dd * 90.0));
            var walkCol = mix(vec3<f32>(0.07, 0.07, 0.075), vec3<f32>(0.20, 0.198, 0.188), day);
            walkCol = walkCol * (0.93 + 0.10 * (tileX + tileY));
            ground = mix(ground, walkCol, walk);

            // 路与绿地之间：一条低矮绿篱，横向走，压住生硬的路缘线。
            let hedgeTop = roadBot + 0.030 + 0.006 * sin(cN.x * 7.0);
            let hedge = smoothstep(roadBot + 0.006, roadBot + 0.012, dd)
                * (1.0 - smoothstep(hedgeTop, hedgeTop + 0.012, dd));
            let hedgeCol = mix(vec3<f32>(0.008, 0.025, 0.012), vec3<f32>(0.075, 0.185, 0.080), day);
            ground = mix(ground, hedgeCol * (0.85 + 0.30 * gTex), hedge * 0.9);

            // 夜间路灯光池：沿横向道路落在沥青上，暖色很淡。
            let lamp = exp(-pow((cN.x + 0.55) * 5.0, 2.0) - pow((dd - 0.080) * 12.0, 2.0))
                + exp(-pow((cN.x - 0.35) * 5.0, 2.0) - pow((dd - 0.080) * 12.0, 2.0));
            ground = ground + vec3<f32>(1.0, 0.74, 0.38) * lamp * night * 0.10 * roadBand;

            col = mix(col, ground, smoothstep(0.0, 0.008, streetY - cN.y));
        }
    }
    // ---- 白色左右箭头（切换景色：← 上一景 / 下一景 →） ----
    // 直接画在球里，不吃 AppKit 控件；点击判定在 Swift 侧按同一组坐标做命中。
    let arrowL = chevronMask(q, -0.78, 1.0);
    let arrowR = chevronMask(q, 0.78, -1.0);
    let arrowOn = select(max(arrowL, arrowR), 0.0, square); // iOS 用 SwiftUI 控件切换
    // 平时几乎看不见，指针进到球里淡出一层，指到箭头上再提亮一档。
    let hoverT = clamp(u.extra.z, 0.0, 2.0);
    let arrowA = 0.06 + 0.26 * clamp(hoverT, 0.0, 1.0) + 0.38 * clamp(hoverT - 1.0, 0.0, 1.0);
    let arrowGlow = pow(arrowOn, 2.2) * 0.10 * clamp(hoverT - 1.0, 0.0, 1.0);
    col = mix(col, vec3<f32>(1.0, 1.0, 1.0), arrowOn * arrowA);
    col = col + vec3<f32>(0.85, 0.94, 1.0) * arrowGlow;

    if (!square) {
        // ---- 平面圆盘：不做玻璃体积/反光/高光 ----
        // 这里只留最外 1px 的柔和压暗，充当"圆盘边"；球内一律平涂。
        let discEdge = smoothstep(0.965, 1.0, r2);
        col = col * (1.0 - discEdge * 0.10);
        // 中性描边：灰度居中，深/浅壁纸都咬得住，不像白边/黑边贴纸。
        let rr = sqrt(r2);
        let edgeLine = 1.0 - smoothstep(0.0020, 0.0060, abs(rr - 0.9910));
        col = mix(col, vec3<f32>(0.38, 0.39, 0.42), edgeLine * 0.38);
    }


    // ---- 天气：移植 react-weather-effects（snow 页）的粒子算法 ----
    // 原实现是 Three.js 点精灵 + 顶点 shader（src/app/snow/SnowEffect.jsx）：
    //   pos.x = mod(x0 + t + wind*speed.x, 2W) - W
    //   pos.y = mod(y0 - t*speed.y*gravity, 2H) - H
    //   pos.x += sin(t*speed.z) * sway
    //   size   = size * scale / w * 100
    // 这里把同一套式子搬进全屏 fragment：每颗粒子用 hash 初始化，
    // 在 [-1,1] 的循环区域里走，出界从另一侧接回来；尺寸 / 透明度 / 风
    // 都照搬它的 GENTLE_SETTINGS / STORM_SETTINGS，雨的几个强度用同一台引擎配。
    //
    // 显示区域（从球顶往下量的比例 vy：0=球顶、1=球底；
    // wgpu 的 uv.y=0 在屏幕下方，所以这里先翻一下）：
    //   球顶 → 1/3：逐渐"显影"到天气特效（球顶处为 0）
    //   1/3 → 2/3：全清晰
    //   2/3 → 5/6：逐渐透明，5/6 处消失
    let vy = 1.0 - in.uv.y;
    let bandLo = 1.0 / 3.0;
    let bandHi = 2.0 / 3.0;
    let bandExt = 1.0 / 6.0;
    let bandMask = smoothstep(0.0, bandLo, vy)
        * (1.0 - smoothstep(bandHi, bandHi + bandExt, vy));
    let edgeMask = 1.0 - smoothstep(0.78, 1.0, abs(q.x));
    let wzone = bandMask * edgeMask;

    // 档位（Rust 侧按降水类型 + 强度算好）：
    //   flags.z 雨：0 无 / 1 毛毛雨 / 2 雨 / 3 暴雨 / 4 倾盆
    //   flags.w 雪：0 无 / 1 小雪 / 2 暴雪
    let rainSty = u.flags.z;
    let snowSty = u.flags.w;
    let isRain = rainSty > 0.5 && u.rain > 0.001;
    let isSnow = (snowSty > 0.5) && u.snow > 0.001;
    if ((isRain || isSnow) && wzone > 0.002) {
        // 参数表：默认 = 小雪（GENTLE_SETTINGS）
        var count = 150.0;
        var spdY0 = 0.55; var spdY1 = 1.05;   // 原 speedYMin / speedYMax
        var spdX0 = 0.20; var spdX1 = 0.55;   // 原 speedXMin / speedXMax
        var grav = 20.0;                      // 原 gravity
        var size0 = 0.010; var size1 = 0.028; // 雪片直径（uv），对应 sizeMin/Max
        var aLo = 0.20; var aHi = 0.60;       // 原 colorAlphaMin / Max
        var swayA = 0.045;                    // 原 swayMax（折到 uv）
        var stretch = 1.0;                    // 雨滴竖向拉长
        var slant = 0.12;                     // 雨的倾斜（跟着风）
        if (rainSty > 0.5) {
            // 雨档：毛毛雨 / 雨 / 暴雨 / 倾盆
            if (rainSty < 1.5) {              // drizzle
                count = 175.0; spdY0 = 2.0; spdY1 = 3.0; grav = 30.0;
                size0 = 0.004; size1 = 0.010; aLo = 0.12; aHi = 0.34;
                stretch = 3.4; swayA = 0.02; slant = 0.10;
            } else if (rainSty < 2.5) {       // rain
                count = 170.0; spdY0 = 3.6; spdY1 = 5.2; grav = 40.0;
                size0 = 0.006; size1 = 0.013; aLo = 0.18; aHi = 0.45;
                stretch = 4.0; swayA = 0.02; slant = 0.16;
            } else if (rainSty < 3.5) {       // storm（配雷电）
                count = 210.0; spdY0 = 4.6; spdY1 = 6.8; grav = 50.0;
                size0 = 0.007; size1 = 0.015; aLo = 0.22; aHi = 0.55;
                stretch = 4.6; swayA = 0.03; slant = 0.22;
            } else {                          // fallout（大颗、慢落）
                count = 165.0; spdY0 = 1.8; spdY1 = 2.8; grav = 30.0;
                size0 = 0.005; size1 = 0.011; aLo = 0.20; aHi = 0.45;
                stretch = 4.8; swayA = 0.04; slant = 0.08;
            }
        } else if (snowSty > 1.5) {
            // 暴雪（STORM_SETTINGS）
            count = 210.0; spdY0 = 1.2; spdY1 = 2.0;
            spdX0 = 0.40; spdX1 = 1.00; grav = 45.0;
            size0 = 0.013; size1 = 0.038; aLo = 0.25; aHi = 0.80;
            swayA = 0.11; stretch = 1.0; slant = 0.0;
        }
        // 强度参与：越强粒子越多、越实
        let inten = select(u.snow, u.rain, isRain);
        count = floor(count * 1.40 * (0.55 + 0.65 * clamp(inten, 0.0, 1.0)));
        // 省电档：粒子数砍到六成。雨雪是纯装饰，热起来先减它不影响场景语义。
        if (isLowPower()) {
            count = floor(count * 0.6);
        }
        aLo = aLo * (0.75 + 0.35 * inten);
        aHi = aHi * (0.75 + 0.35 * inten);
        // 风：原式里 wind 直接乘 speed.x，这里换成 uv 尺度的横漂
        let windP = clamp(u.wind / 9.0, 0.0, 1.6) * 0.35 + 0.02;

        var acc = 0.0;
        for (var i = 0; i < 210; i++) {
            let fi = f32(i);
            if (fi >= count) { break; }
            // 3 次 hash 派生 5 个随机量：粒子位置/大小/相位仍互不相关，但 hash 少一半。
            let r0 = hash21(vec2<f32>(fi, 1.37));
            let r1 = hash21(vec2<f32>(fi, 7.11));
            let r2 = hash21(vec2<f32>(fi, 13.7));
            let r3 = fract(r0 * 7.13 + r2 * 3.71 + 0.17);
            let r4 = fract(r1 * 5.37 + r0 * 2.19 + 0.43);
            let r5 = fract(r2 * 9.11 + r1 * 1.73 + 0.61);
            // 循环世界：x 横漂（基础 + 风），y 按重力下落
            let drift = windP * mix(spdX0, spdX1, r1);
            let fall = mix(spdY0, spdY1, r2) * (grav / 110.0);
            let px = fract((r0 + t * (0.0175 + drift * 0.5)) ) * 2.0 - 1.0;
            let py = fract(r3 - t * fall * 0.5) * 2.0 - 1.0;
            // 摇摆：平滑三角波替代逐粒子 sin，避免每像素上百次超越函数。
            let phase = fract((t * (0.55 + r4 * 1.9) + r5) * 0.15915494);
            let wave = smoothstep(0.0, 1.0, 1.0 - abs(phase * 2.0 - 1.0));
            let sway = (wave * 2.0 - 1.0) * swayA * (0.5 + r2);
            let c = vec2<f32>(0.5 + (px + sway) * 0.5, 1.0 - (0.41667 - py * 0.41667));
            // 垂直方向拉长（雨丝）并按风斜切；用平方距离省掉 sqrt。
            let dv = in.uv - c;
            let dx = dv.x - dv.y * (slant * 3.0);
            let dy = dv.y / stretch;
            let rad = mix(size0, size1, r4) * 0.5;
            let rad2 = rad * rad;
            let dist2 = dx * dx + dy * dy;
            if (dist2 < rad2) {
                let m = 1.0 - smoothstep(rad2 * 0.1225, rad2, dist2);
                acc += m * mix(aLo, aHi, r5) * 1.4;
            }
        }
        let a = clamp(acc, 0.0, 1.0) * wzone;
        let weatherTint = select(vec3<f32>(1.0), vec3<f32>(0.86, 0.93, 1.0), isRain);
        col = mix(col, weatherTint, a);
    }

    // ---- 雷电：暴雨档的闪白（原项目用 GSAP 闪背景，这里只闪天气区）----
    if (u.flags.y > 0.001 && wzone > 0.001) {
        let period = 4.2;
        let ph = fract(t / period);
        let seed = floor(t / period);
        let at = 0.05 + hash21(vec2<f32>(seed, 3.3)) * 0.30;
        let s1 = 1.0 - smoothstep(0.0, 0.045, abs(ph - at));
        let s2 = 1.0 - smoothstep(0.0, 0.030, abs(ph - at - 0.14));
        let flash = clamp(s1 + s2 * 0.55, 0.0, 1.0);
        col += vec3<f32>(0.70, 0.80, 1.0) * 0.55 * flash * u.flags.y * wzone;
    }

    // ---- 雾 ----
    let fogColor = mix(vec3<f32>(0.50, 0.58, 0.70), vec3<f32>(0.78, 0.84, 0.92), day);
    var fogMix = u.fog * 0.55;
    if (sceneId > 4.5) {
        // 城市景：雾只留在天际线附近，前景路面和绿地保持清晰。
        let cityClear = smoothstep(-0.52, -0.08, n.y);
        fogMix = u.fog * mix(0.022, 0.105, cityClear);
    }
    col = mix(col, fogColor, fogMix);

    // ---- 调色（不加暗角/底部压暗：平面圆里任何中心-边缘渐变都会读成"球"） ----
    // 轻微提亮中间调，避免发灰。
    col = pow(max(col, vec3<f32>(0.0)), vec3<f32>(0.94));
    // 整体提一点饱和度，避免"灰蒙蒙"。
    let lum = dot(col, vec3<f32>(0.2126, 0.7152, 0.0722));
    col = mix(vec3<f32>(lum), col, 1.12);
    col = clamp(col, vec3<f32>(0.0), vec3<f32>(1.0));

    // 抖动，减轻 8bit 渐变条带。
    let dither = (hash21(in.pos.xy) - 0.5) / 255.0;
    col = col + vec3<f32>(dither);

    // 内部 alpha 必须是 1：0.97 会让底下的桌面文字透出来（水上浮着文件名），
    // 只有最外 1% 靠 edge 做抗锯齿。
    return vec4<f32>(clamp(col, vec3<f32>(0.0), vec3<f32>(1.0)), edge);
}
