// 宠物剪影：一只动物一把多边形 SDF，球内与桌面共用同一份几何。
// 造型是多面体（多边形 + 平面着色），不是几团椭圆：躯干/头/翅/壳都是硬边多边形，
// 每个面按固定光向压一层明暗，桌面口径能看出块面；球内压成剪影时块面自然收掉。
// 输入只有 128B uniform（见 da-types::PetPose::to_uniform），不带纹理、不带场景依赖。

struct U {
    time: f32,
    scale_px: f32,
    mirror: f32,
    alpha: f32,
    breath: f32,
    look_x: f32,
    look_y: f32,
    squash: f32,
    kind: f32,
    daylight: f32,
    night: f32,
    warmth: f32,
    tint_r: f32,
    tint_g: f32,
    tint_b: f32,
    shadow: f32,
    glow_r: f32,
    glow_g: f32,
    glow_b: f32,
    dragging: f32,
    motion: f32,
    walk_phase: f32,
    blink: f32,
    tail_phase: f32,
    origin_x: f32,
    origin_y: f32,
    view_x: f32,
    view_y: f32,
    action: f32,
    act_p: f32,
    pad2: f32,
    pad3: f32,
};

@group(0) @binding(0) var<uniform> P: U;

// 局部坐标：原点=脚底中心，y 向上，x 以"体宽"为单位（scale_px = 1 个单位）。
// motion: 0 = 画在球画布（需要被圆盘裁掉），1 = 画在宠物窗。
// action: 0 待机 / 1 走 / 2 跑 / 3 觅食 / 4 跳 / 5 张望 / 6 跳一跳(交互) / 7 转圈(交互)

fn smin(a: f32, b: f32, k: f32) -> f32 {
    let h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
}

fn sdCircle(p: vec2<f32>, c: vec2<f32>, r: f32) -> f32 {
    return length(p - c) - r;
}

fn sdEllipse(p: vec2<f32>, c: vec2<f32>, r: vec2<f32>) -> f32 {
    let q = (p - c) / r;
    return (length(q) - 1.0) * min(r.x, r.y);
}

fn sdCapsule(p: vec2<f32>, a: vec2<f32>, b: vec2<f32>, r: f32) -> f32 {
    let pa = p - a;
    let ba = b - a;
    let h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-5), 0.0, 1.0);
    return length(pa - ba * h) - r;
}

// ---- 多面体基元 ----------------------------------------------------------

struct Poly {
    d: f32,
    // 命中面编号（0 = 没有命中面）。用编号做"每面一个固定明暗"。
    face: f32,
};

// 凸/凹简单多边形 SDF（iq 的经典做法），顺带返回最近边编号。
fn sdPoly(p: vec2<f32>, verts: array<vec2<f32>, 8>, n: i32) -> Poly {
    // 函数作用域的 var 才允许动态下标（参数只能常量下标）
    var v = verts;
    var d = dot(p - v[0], p - v[0]);
    var s = 1.0;
    var face = 0.0;
    for (var i = 0; i < n; i++) {
        let j = (i + n - 1) % n;
        let e = v[j] - v[i];
        let w = p - v[i];
        let b = w - e * clamp(dot(w, e) / max(dot(e, e), 1e-5), 0.0, 1.0);
        let dd = dot(b, b);
        if (dd < d) {
            d = dd;
            face = f32(i + 1);
        }
        let c1 = p.y >= v[i].y;
        let c2 = p.y < v[j].y;
        let c3 = e.x * w.y > e.y * w.x;
        if ((c1 && c2 && c3) || (!c1 && !c2 && !c3)) {
            s = -s;
        }
    }
    return Poly(s * sqrt(d), face);
}

fn polyD(p: vec2<f32>, v: array<vec2<f32>, 8>, n: i32) -> f32 {
    return sdPoly(p, v, n).d;
}

// 固定光向的平面着色：每个面一个亮度，块面感就出来了。
fn faceShade(face: f32) -> f32 {
    if (face < 0.5) {
        return 1.0;
    }
    let k = face * 1.7;
    return 0.62 + 0.46 * fract(k * 0.6180339);
}

// 关节肢体：髋 → 膝 → 脚，膝盖朝 `bend_dir` 顶出去。
fn limb(
    p: vec2<f32>,
    hip: vec2<f32>,
    foot: vec2<f32>,
    bend_dir: vec2<f32>,
    bend: f32,
    r_thigh: f32,
    r_shin: f32,
) -> f32 {
    let mid = mix(hip, foot, 0.46);
    let knee = mid + bend_dir * bend * length(hip - foot);
    let a = sdCapsule(p, hip, knee, r_thigh);
    let b = sdCapsule(p, knee, foot, r_shin);
    return min(a, b);
}

// 四足：给定髋点，摆幅 amp 与相位 ph，返回脚点。
fn foot_of(hip: vec2<f32>, ph: f32, amp: f32) -> vec2<f32> {
    let sw = sin(ph) * amp;
    // 抬脚：只在前进相抬，落地相压平
    let up = max(sin(ph + 1.5708), 0.0) * amp * 0.55;
    return vec2<f32>(hip.x + sw, max(hip.y - 0.44 + up, 0.015));
}

struct Anim {
    gait: f32,
    amp: f32,
    lift: f32,
    lean: f32,
    head: f32,
    flap: f32,
    tail: f32,
    look: vec2<f32>,
};

struct Parts {
    body: f32,
    eyes: f32,
    // 躯干最近面的明暗（1 = 没有面信息）
    shade: f32,
};

fn make(parts_d: f32, eyes: f32, shade: f32) -> Parts {
    return Parts(parts_d, eyes, shade);
}

// ---- 六只 ----------------------------------------------------------------

fn deer(p: vec2<f32>, a: Anim) -> Parts {
    let bob = sin(a.gait * 2.0) * 0.012 * a.amp;
    let q = vec2<f32>(p.x, p.y - bob);
    // 躯干：五边形（背线直、腹线收）
    let torso = array<vec2<f32>, 8>(
        vec2<f32>(-0.31, 0.40),
        vec2<f32>(-0.27, 0.58),
        vec2<f32>(-0.02, 0.66),
        vec2<f32>(0.18, 0.62),
        vec2<f32>(0.23, 0.47),
        vec2<f32>(0.02, 0.40),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    let torsoR = sdPoly(q, torso, 6);
    let head_down = a.head * 0.26;
    // 颈：四边形
    let neck = array<vec2<f32>, 8>(
        vec2<f32>(0.13, 0.54 - head_down * 0.4),
        vec2<f32>(0.26, 0.60 - head_down * 0.5),
        vec2<f32>(0.41, 0.91 - head_down),
        vec2<f32>(0.30, 0.95 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    // 头：五边形 + 吻部
    let head = array<vec2<f32>, 8>(
        vec2<f32>(0.29, 0.96 - head_down),
        vec2<f32>(0.43, 1.00 - head_down),
        vec2<f32>(0.55, 0.93 - head_down),
        vec2<f32>(0.53, 0.87 - head_down),
        vec2<f32>(0.36, 0.87 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    var d = torsoR.d;
    d = smin(d, polyD(q, neck, 4), 0.03);
    d = smin(d, polyD(q, head, 5), 0.03);
    // 耳（两片薄三角）
    let ear1 = array<vec2<f32>, 8>(
        vec2<f32>(0.36, 1.00 - head_down),
        vec2<f32>(0.30, 1.13 - head_down),
        vec2<f32>(0.40, 1.02 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, polyD(q, ear1, 3), 0.015);
    // 角：随 tail 轻摆
    let sway = sin(a.tail) * 0.012;
    d = smin(d, sdCapsule(q, vec2<f32>(0.42, 1.02 - head_down), vec2<f32>(0.36 + sway, 1.26 - head_down), 0.012), 0.015);
    d = smin(d, sdCapsule(q, vec2<f32>(0.41, 1.12 - head_down), vec2<f32>(0.50 + sway, 1.20 - head_down), 0.010), 0.015);
    d = smin(d, sdCapsule(q, vec2<f32>(0.44, 1.10 - head_down), vec2<f32>(0.47 + sway, 1.24 - head_down), 0.010), 0.015);
    // 尾
    d = smin(d, sdCapsule(q, vec2<f32>(-0.30, 0.56), vec2<f32>(-0.38 + sin(a.tail) * 0.02, 0.68), 0.020), 0.02);
    // 四条关节腿（对角步态：前左 / 后右 同相）
    let A = a.amp;
    d = smin(d, limb(q, vec2<f32>(-0.24, 0.48), foot_of(vec2<f32>(-0.24, 0.48), a.gait, A * 0.16), vec2<f32>(0.4, 0.9), 0.16, 0.032, 0.024), 0.02);
    d = smin(d, limb(q, vec2<f32>(-0.10, 0.48), foot_of(vec2<f32>(-0.10, 0.48), a.gait + 3.1416, A * 0.16), vec2<f32>(0.4, 0.9), 0.16, 0.030, 0.022), 0.02);
    d = smin(d, limb(q, vec2<f32>(0.15, 0.50), foot_of(vec2<f32>(0.15, 0.50), a.gait + 3.1416, A * 0.16), vec2<f32>(0.4, 0.9), 0.16, 0.032, 0.024), 0.02);
    d = smin(d, limb(q, vec2<f32>(0.03, 0.50), foot_of(vec2<f32>(0.03, 0.50), a.gait, A * 0.16), vec2<f32>(0.4, 0.9), 0.16, 0.030, 0.022), 0.02);
    let eye = sdCircle(q, vec2<f32>(0.44 + a.look.x * 0.012, 0.94 - head_down + a.look.y * 0.008), 0.016);
    return make(d, eye, faceShade(torsoR.face));
}

fn camel(p: vec2<f32>, a: Anim) -> Parts {
    let bob = sin(a.gait * 2.0) * 0.010 * a.amp;
    let q = vec2<f32>(p.x, p.y - bob);
    // 躯干：带单峰的多边形（峰是硬折点）
    let torso = array<vec2<f32>, 8>(
        vec2<f32>(-0.32, 0.40),
        vec2<f32>(-0.29, 0.60),
        vec2<f32>(-0.06, 0.76),
        vec2<f32>(0.06, 0.66),
        vec2<f32>(0.22, 0.60),
        vec2<f32>(0.24, 0.44),
        vec2<f32>(0.0, 0.36),
        vec2<f32>(0.0, 0.0),
    );
    let torsoR = sdPoly(q, torso, 7);
    let head_down = a.head * 0.22;
    let neck = array<vec2<f32>, 8>(
        vec2<f32>(0.16, 0.54 - head_down * 0.4),
        vec2<f32>(0.28, 0.60 - head_down * 0.4),
        vec2<f32>(0.40, 0.94 - head_down),
        vec2<f32>(0.30, 0.99 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    let head = array<vec2<f32>, 8>(
        vec2<f32>(0.30, 1.00 - head_down),
        vec2<f32>(0.46, 1.04 - head_down),
        vec2<f32>(0.58, 0.97 - head_down),
        vec2<f32>(0.55, 0.91 - head_down),
        vec2<f32>(0.36, 0.91 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    var d = torsoR.d;
    d = smin(d, polyD(q, neck, 4), 0.03);
    d = smin(d, polyD(q, head, 5), 0.03);
    d = smin(d, sdCapsule(q, vec2<f32>(0.40, 1.06 - head_down), vec2<f32>(0.36, 1.15 - head_down), 0.017), 0.015);
    d = smin(d, sdCapsule(q, vec2<f32>(-0.30, 0.60), vec2<f32>(-0.36 + sin(a.tail) * 0.02, 0.46), 0.016), 0.02);
    let A = a.amp;
    d = smin(d, limb(q, vec2<f32>(-0.24, 0.50), foot_of(vec2<f32>(-0.24, 0.50), a.gait, A * 0.14), vec2<f32>(0.4, 0.9), 0.14, 0.030, 0.022), 0.02);
    d = smin(d, limb(q, vec2<f32>(-0.12, 0.50), foot_of(vec2<f32>(-0.12, 0.50), a.gait + 3.1416, A * 0.14), vec2<f32>(0.4, 0.9), 0.14, 0.028, 0.020), 0.02);
    d = smin(d, limb(q, vec2<f32>(0.14, 0.52), foot_of(vec2<f32>(0.14, 0.52), a.gait + 3.1416, A * 0.14), vec2<f32>(0.4, 0.9), 0.14, 0.030, 0.022), 0.02);
    d = smin(d, limb(q, vec2<f32>(0.03, 0.52), foot_of(vec2<f32>(0.03, 0.52), a.gait, A * 0.14), vec2<f32>(0.4, 0.9), 0.14, 0.028, 0.020), 0.02);
    let eye = sdCircle(q, vec2<f32>(0.47 + a.look.x * 0.012, 1.00 - head_down + a.look.y * 0.008), 0.015);
    return make(d, eye, faceShade(torsoR.face));
}

fn dolphin(p: vec2<f32>, a: Anim) -> Parts {
    // 出水跃起的侧影：流线body + 吻突 + 背鳍 + 尾鳍 + 胸鳍
    let bob = sin(a.gait * 1.2) * 0.025 * (0.4 + a.amp);
    let q = vec2<f32>(p.x, p.y - bob);
    // 身体：八边形，背线拱起、腹线收平
    // 吻突直接做进轮廓里：额隆鼓起 → 细长喙收尖
    let body = array<vec2<f32>, 8>(
        vec2<f32>(-0.44, 0.40),
        vec2<f32>(-0.22, 0.56),
        vec2<f32>(0.04, 0.62),
        vec2<f32>(0.24, 0.62),
        vec2<f32>(0.34, 0.545),
        vec2<f32>(0.51, 0.465),
        vec2<f32>(0.28, 0.405),
        vec2<f32>(-0.18, 0.34),
    );
    let bodyR = sdPoly(q, body, 8);
    var d = bodyR.d;
    // 背鳍：后掠三角
    let fin = array<vec2<f32>, 8>(
        vec2<f32>(0.06, 0.60),
        vec2<f32>(-0.10, 0.75),
        vec2<f32>(-0.10, 0.58),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, polyD(q, fin, 3), 0.02);
    // 尾鳍：上下两片，随 tail 摆动
    let fl = sin(a.tail) * 0.05;
    let up = array<vec2<f32>, 8>(
        vec2<f32>(-0.44, 0.44),
        vec2<f32>(-0.68, 0.62 + fl),
        vec2<f32>(-0.62, 0.44 + fl),
        vec2<f32>(-0.46, 0.38),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    let dn = array<vec2<f32>, 8>(
        vec2<f32>(-0.46, 0.40),
        vec2<f32>(-0.66, 0.24 - fl),
        vec2<f32>(-0.60, 0.36 - fl),
        vec2<f32>(-0.42, 0.42),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, polyD(q, up, 4), 0.03);
    d = smin(d, polyD(q, dn, 4), 0.03);
    // 胸鳍：贴着腹部的小三角，游动时上下扇
    let pfy = a.flap * 0.06;
    let pec = array<vec2<f32>, 8>(
        vec2<f32>(0.16, 0.35),
        vec2<f32>(0.02, 0.235 - pfy),
        vec2<f32>(0.00, 0.31),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, polyD(q, pec, 3), 0.02);
    // 眼：靠吻部
    let eye = sdCircle(q, vec2<f32>(0.36 + a.look.x * 0.012, 0.53 + a.look.y * 0.008), 0.015);
    return make(d, eye, faceShade(bodyR.face));
}

fn crab(p: vec2<f32>, a: Anim) -> Parts {
    let q = p;
    // 壳：六边形，前后缘硬折
    let shell = array<vec2<f32>, 8>(
        vec2<f32>(-0.35, 0.36),
        vec2<f32>(-0.26, 0.56),
        vec2<f32>(-0.06, 0.62),
        vec2<f32>(0.16, 0.56),
        vec2<f32>(0.34, 0.38),
        vec2<f32>(0.18, 0.24),
        vec2<f32>(-0.16, 0.24),
        vec2<f32>(0.0, 0.0),
    );
    let shellR = sdPoly(q, shell, 7);
    var d = shellR.d;
    // 螯：两段 + 钳口（张合随 flap）
    let open = 0.02 + a.flap * 0.06;
    let clawR = array<vec2<f32>, 8>(
        vec2<f32>(0.48, 0.42),
        vec2<f32>(0.66, 0.36),
        vec2<f32>(0.70, 0.24),
        vec2<f32>(0.52, 0.28),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, limb(q, vec2<f32>(0.30, 0.44), vec2<f32>(0.50, 0.38), vec2<f32>(0.0, 1.0), 0.08, 0.040, 0.030), 0.03);
    d = smin(d, polyD(q, clawR, 4), 0.02);
    d = smin(d, sdCapsule(q, vec2<f32>(0.52, 0.28), vec2<f32>(0.66, 0.22 - open), 0.028), 0.02);
    let clawL = array<vec2<f32>, 8>(
        vec2<f32>(-0.48, 0.42),
        vec2<f32>(-0.66, 0.36),
        vec2<f32>(-0.70, 0.24),
        vec2<f32>(-0.52, 0.28),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, limb(q, vec2<f32>(-0.30, 0.44), vec2<f32>(-0.50, 0.38), vec2<f32>(0.0, 1.0), 0.08, 0.040, 0.030), 0.03);
    d = smin(d, polyD(q, clawL, 4), 0.02);
    d = smin(d, sdCapsule(q, vec2<f32>(-0.52, 0.28), vec2<f32>(-0.66, 0.22 - open), 0.028), 0.02);
    // 六条关节腿（横着走：左右交替）
    let A = a.amp;
    for (var i = 0; i < 3; i++) {
        let bx = -0.26 + f32(i) * 0.13;
        let ph = a.gait + f32(i) * 2.1;
        d = smin(d, limb(q, vec2<f32>(bx, 0.34), vec2<f32>(bx - 0.14, 0.02 + max(sin(ph), 0.0) * A * 0.03), vec2<f32>(-0.6, 0.8), 0.22, 0.016, 0.012), 0.02);
        let px = 0.26 - f32(i) * 0.13;
        d = smin(d, limb(q, vec2<f32>(px, 0.34), vec2<f32>(px + 0.14, 0.02 + max(-sin(ph), 0.0) * A * 0.03), vec2<f32>(0.6, 0.8), 0.22, 0.016, 0.012), 0.02);
    }
    // 眼柄
    d = smin(d, sdCapsule(q, vec2<f32>(0.09, 0.56), vec2<f32>(0.10, 0.70), 0.013), 0.015);
    d = smin(d, sdCapsule(q, vec2<f32>(-0.09, 0.56), vec2<f32>(-0.10, 0.70), 0.013), 0.015);
    let e1 = sdCircle(q, vec2<f32>(0.10 + a.look.x * 0.008, 0.71), 0.021);
    let e2 = sdCircle(q, vec2<f32>(-0.10 + a.look.x * 0.008, 0.71), 0.021);
    return make(d, min(e1, e2), faceShade(shellR.face));
}

fn goose(p: vec2<f32>, a: Anim) -> Parts {
    let bob = sin(a.gait * 2.0) * 0.010 * a.amp;
    let q = vec2<f32>(p.x, p.y - bob);
    // 身体：多边形（背高尾低）
    let body = array<vec2<f32>, 8>(
        vec2<f32>(-0.34, 0.30),
        vec2<f32>(-0.20, 0.46),
        vec2<f32>(0.06, 0.48),
        vec2<f32>(0.22, 0.40),
        vec2<f32>(0.16, 0.22),
        vec2<f32>(-0.12, 0.18),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    let bodyR = sdPoly(q, body, 6);
    let head_down = a.head * 0.34;
    // 颈：细长四边形
    let neck = array<vec2<f32>, 8>(
        vec2<f32>(0.10, 0.42 - head_down * 0.3),
        vec2<f32>(0.18, 0.46 - head_down * 0.3),
        vec2<f32>(0.26, 0.80 - head_down),
        vec2<f32>(0.18, 0.82 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    let head = array<vec2<f32>, 8>(
        vec2<f32>(0.17, 0.84 - head_down),
        vec2<f32>(0.28, 0.88 - head_down),
        vec2<f32>(0.34, 0.82 - head_down),
        vec2<f32>(0.24, 0.78 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    var d = bodyR.d;
    d = smin(d, polyD(q, neck, 4), 0.02);
    d = smin(d, polyD(q, head, 4), 0.02);
    // 喙
    let beak = array<vec2<f32>, 8>(
        vec2<f32>(0.32, 0.85 - head_down),
        vec2<f32>(0.44, 0.82 - head_down),
        vec2<f32>(0.32, 0.79 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, polyD(q, beak, 3), 0.01);
    // 翅：多边形，随 flap 张开（跳跃/扇翅时）
    let wx = a.flap * 0.10;
    let wing = array<vec2<f32>, 8>(
        vec2<f32>(-0.22, 0.44 + wx),
        vec2<f32>(0.02, 0.48 + wx),
        vec2<f32>(-0.04, 0.30 - wx * 0.4),
        vec2<f32>(-0.26, 0.28 - wx * 0.4),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, polyD(q, wing, 4), 0.02);
    // 尾
    let tailP = array<vec2<f32>, 8>(
        vec2<f32>(-0.34, 0.32),
        vec2<f32>(-0.48, 0.44),
        vec2<f32>(-0.40, 0.26),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, polyD(q, tailP, 3), 0.02);
    // 两条细腿（关节）
    let A = a.amp;
    d = smin(d, limb(q, vec2<f32>(0.02, 0.20), vec2<f32>(0.02 + sin(a.gait) * A * 0.08, 0.01), vec2<f32>(0.3, 0.9), 0.2, 0.013, 0.010), 0.012);
    d = smin(d, limb(q, vec2<f32>(0.11, 0.20), vec2<f32>(0.11 - sin(a.gait) * A * 0.08, 0.01), vec2<f32>(0.3, 0.9), 0.2, 0.013, 0.010), 0.012);
    let eye = sdCircle(q, vec2<f32>(0.27 + a.look.x * 0.010, 0.85 - head_down + a.look.y * 0.006), 0.014);
    return make(d, eye, faceShade(bodyR.face));
}

fn cat(p: vec2<f32>, a: Anim) -> Parts {
    // 侧面走动的猫：身体横长、背微拱、尾巴竖起带钩
    let bob = sin(a.gait * 2.0) * 0.008 * a.amp;
    let q = vec2<f32>(p.x, p.y - bob);
    // 躯干：七边形（背线拱、腹线平、臀略高）
    let body = array<vec2<f32>, 8>(
        vec2<f32>(-0.40, 0.30),
        vec2<f32>(-0.34, 0.50),
        vec2<f32>(-0.08, 0.58),
        vec2<f32>(0.16, 0.56),
        vec2<f32>(0.28, 0.44),
        vec2<f32>(0.24, 0.26),
        vec2<f32>(-0.12, 0.22),
        vec2<f32>(0.0, 0.0),
    );
    let bodyR = sdPoly(q, body, 7);
    let head_down = a.head * 0.16;
    // 头：右侧，六边形 + 尖吻
    let head = array<vec2<f32>, 8>(
        vec2<f32>(0.28, 0.54 - head_down),
        vec2<f32>(0.32, 0.70 - head_down),
        vec2<f32>(0.48, 0.70 - head_down),
        vec2<f32>(0.58, 0.58 - head_down),
        vec2<f32>(0.56, 0.50 - head_down),
        vec2<f32>(0.34, 0.48 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    var d = smin(bodyR.d, polyD(q, head, 6), 0.025);
    // 耳：两个三角，随 head_down 一起压
    let ear1 = array<vec2<f32>, 8>(
        vec2<f32>(0.32, 0.68 - head_down),
        vec2<f32>(0.30, 0.86 - head_down),
        vec2<f32>(0.42, 0.70 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    let ear2 = array<vec2<f32>, 8>(
        vec2<f32>(0.46, 0.70 - head_down),
        vec2<f32>(0.54, 0.85 - head_down),
        vec2<f32>(0.55, 0.66 - head_down),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
        vec2<f32>(0.0, 0.0),
    );
    d = smin(d, polyD(q, ear1, 3), 0.012);
    d = smin(d, polyD(q, ear2, 3), 0.012);
    // 四条关节腿：对角步态
    let A = a.amp;
    d = smin(d, limb(q, vec2<f32>(-0.30, 0.34), foot_of(vec2<f32>(-0.30, 0.34), a.gait, A * 0.13), vec2<f32>(0.5, 0.85), 0.20, 0.028, 0.020), 0.02);
    d = smin(d, limb(q, vec2<f32>(-0.18, 0.34), foot_of(vec2<f32>(-0.18, 0.34), a.gait + 3.1416, A * 0.13), vec2<f32>(0.5, 0.85), 0.20, 0.026, 0.018), 0.02);
    d = smin(d, limb(q, vec2<f32>(0.14, 0.36), foot_of(vec2<f32>(0.14, 0.36), a.gait + 3.1416, A * 0.13), vec2<f32>(0.5, 0.85), 0.20, 0.028, 0.020), 0.02);
    d = smin(d, limb(q, vec2<f32>(0.24, 0.36), foot_of(vec2<f32>(0.24, 0.36), a.gait, A * 0.13), vec2<f32>(0.5, 0.85), 0.20, 0.026, 0.018), 0.02);
    // 尾巴：竖起带钩，尾尖轻摆
    let sway = sin(a.tail) * 0.06;
    d = smin(d, sdCapsule(q, vec2<f32>(-0.40, 0.36), vec2<f32>(-0.52, 0.62), 0.026), 0.02);
    d = smin(d, sdCapsule(q, vec2<f32>(-0.52, 0.62), vec2<f32>(-0.44 + sway, 0.86), 0.021), 0.02);
    // 眼
    let eye = sdCircle(q, vec2<f32>(0.44 + a.look.x * 0.010, 0.60 - head_down + a.look.y * 0.006), 0.018);
    return make(d, eye, faceShade(bodyR.face));
}

fn silhouette(p: vec2<f32>, kind: i32, a: Anim) -> Parts {
    switch kind {
        case 2: {
            return dolphin(p, a);
        }
        case 3: {
            return crab(p, a);
        }
        case 4: {
            return goose(p, a);
        }
        case 5: {
            return cat(p, a);
        }
        default: {
            if (kind == 1) {
                return camel(p, a);
            }
            return deer(p, a);
        }
    }
}

struct VOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> VOut {
    var xy = array<vec2<f32>, 3>(
        vec2<f32>(-1.0, -1.0),
        vec2<f32>(3.0, -1.0),
        vec2<f32>(-1.0, 3.0),
    );
    var out: VOut;
    out.pos = vec4<f32>(xy[i], 0.0, 1.0);
    out.uv = xy[i] * 0.5 + vec2<f32>(0.5, 0.5);
    return out;
}

@fragment
fn fs_main(in: VOut) -> @location(0) vec4<f32> {
    let view = vec2<f32>(P.view_x, P.view_y);
    let alpha_scale = P.alpha;
    if (alpha_scale <= 0.01) {
        discard;
    }
    let px = in.uv * view;
    let scale = max(P.scale_px, 1.0);
    let origin = vec2<f32>(P.origin_x, P.origin_y);
    var local = (px - origin) / scale;

    // ---- 动作 → 全局动画参数 ----
    let act = i32(round(P.action));
    let ap = clamp(P.act_p, 0.0, 1.0);
    let tau = 6.2831853;
    let kind = i32(round(P.kind));
    var anim: Anim;
    anim.gait = P.walk_phase;
    anim.amp = 0.0;
    anim.lift = 0.0;
    anim.lean = 0.0;
    anim.head = 0.0;
    anim.flap = 0.0;
    anim.tail = P.tail_phase;
    anim.look = vec2<f32>(P.look_x, P.look_y);
    var spin = 1.0;
    var flip = 1.0;
    var leap = 0.0;

    switch act {
        case 1: { anim.amp = 0.55; }
        case 2: {
            anim.amp = 1.0;
            anim.lean = 0.12;
            anim.lift = abs(sin(P.walk_phase)) * 0.04;
        }
        case 3: { anim.head = 1.0; }
        case 4: {
            anim.lift = sin(3.14159 * ap) * 0.34;
            anim.flap = sin(3.14159 * ap);
            anim.head = 0.25;
        }
        case 5: { anim.head = 0.0; }
        case 6: {
            anim.lift = sin(3.14159 * ap) * 0.18;
            anim.flap = sin(3.14159 * ap);
        }
        case 7: {
            let c = cos(tau * ap);
            spin = max(abs(c), 0.16);
            flip = sign(c + 1e-4);
        }
        default: {
            if kind == 2 {
                // 海豚没有真正的“站立”姿态：idle 也保持游动，胸鳍和尾鳍不停。
                anim.amp = 0.55;
                anim.lean = 0.02;
                anim.flap = 0.5 + 0.5 * sin(P.walk_phase * 1.3);
            } else {
                anim.amp = 0.0;
            }
        }
    }
    // 起落的挤压：起跳瞬间压扁，落回拉长
    let press = 1.0 - 0.10 * sin(3.14159 * clamp(ap * 2.0, 0.0, 1.0)) * select(0.0, 1.0, act == 4 || act == 6);

    let breath = 1.0 + sin(P.breath) * 0.012;
    let squash = P.squash * press;
    local.y = local.y / (breath * squash) - anim.lift;
    local.x = local.x / (squash * spin);

    // 转圈：背身时镜像
    let mirror = P.mirror * flip;
    local.x = select(local.x, -local.x, mirror < 0.0);

    // 奔跑前倾：绕脚底略上一点转一点角度
    if (anim.lean > 0.001) {
        let c = cos(anim.lean);
        let s = sin(anim.lean);
        let piv = vec2<f32>(0.0, 0.35);
        let r = local - piv;
        local = vec2<f32>(r.x * c - r.y * s, r.x * s + r.y * c) + piv;
    }

    // 画在球里时，不允许越出圆盘（球 shader 的 discEdge 在 0.965…1.0）。
    let in_window = P.motion;
    if (in_window < 0.5) {
        let q = in.uv * 2.0 - vec2<f32>(1.0, 1.0);
        if (dot(q, q) > 0.985 * 0.985) {
            discard;
        }
    }

    let parts = silhouette(local, kind, anim);

    let px_size = 1.0 / scale;
    let aa = max(px_size * 1.2, 0.004);

    // 地面阴影：只在桌面窗里画，且贴地
    var col = vec3<f32>(0.0);
    var a = 0.0;
    let shadow_on = P.shadow;
    if (in_window > 0.5 && shadow_on > 0.01) {
        // 跳起来的瞬间影子缩小、变淡
        let shrink = 1.0 - 0.35 * clamp(anim.lift * 2.2, 0.0, 1.0);
        let sd = sdEllipse(local, vec2<f32>(0.0, 0.02), vec2<f32>(0.42, 0.055) * shrink);
        let m = smoothstep(aa, -aa, sd) * 0.22 * shadow_on * (1.0 - 0.5 * clamp(anim.lift * 2.2, 0.0, 1.0));
        col = vec3<f32>(0.02, 0.02, 0.03);
        a = m;
    }

    // 本体
    let body = smoothstep(aa, -aa, parts.body);
    if (body > 0.001) {
        let tint = vec3<f32>(P.tint_r, P.tint_g, P.tint_b);
        let day = P.daylight;
        let night = P.night;
        let glow = vec3<f32>(P.glow_r, P.glow_g, P.glow_b);
        let lit = mix(vec3<f32>(0.16, 0.18, 0.26), tint * 1.08, day);
        let shaded = mix(lit, tint * 0.42, smoothstep(0.6, 0.0, local.y));
        // 多面体：每个面按固定光向压一层明暗，块面感靠这里
        var c = shaded * mix(1.0, 0.72 + 0.55 * parts.shade, 0.85);
        // 夜色：往冷色压，保留轮廓
        c = mix(c, c * vec3<f32>(0.55, 0.62, 0.85), night * 0.75);
        // 晨昏：轮廓吃一层暖光
        c = c + glow * 0.10 * (1.0 - night) * smoothstep(0.3, 0.9, local.y);
        // 球内：背景不可控（亮浪面、白云、夜里漆黑都可能），压成深色剪影 +
        // 一圈浅色微光边，两种底色都读得出。
        if (in_window < 0.5) {
            let sil = mix(vec3<f32>(0.008, 0.010, 0.016), tint * 0.35, 0.18);
            c = sil * mix(0.85, 1.15, smoothstep(0.0, 1.2, local.y));
            // 微光边只在外轮廓上一圈，白天几乎不亮，夜里靠它托出形状
            let rim = 1.0 - smoothstep(-aa * 1.7, -aa * 0.15, parts.body);
            c = c + vec3<f32>(0.70, 0.76, 0.86) * rim * (0.05 + 0.30 * night);
        }
        let b = body * alpha_scale;
        col = mix(col, c, b / max(a + b, 1e-4));
        a = a + b - a * b;
    }

    // 眼睛：挖空一个更深的色块，眨眼时压扁
    let blink = clamp(sin(P.blink) * 1.4, 0.0, 1.0);
    let eyes = parts.eyes * (1.0 + blink * 3.0);
    let eye_m = smoothstep(aa, -aa, eyes) * alpha_scale * body;
    if (eye_m > 0.001) {
        let ec = mix(vec3<f32>(0.05, 0.05, 0.07), vec3<f32>(0.9, 0.9, 0.95), 0.25) * mix(vec3<f32>(1.0), vec3<f32>(0.6, 0.7, 0.9), P.night);
        col = mix(col, ec, eye_m);
        a = max(a, eye_m);
    }

    // 拖拽时加一点高光边
    let drag = P.dragging;
    if (drag > 0.01) {
        let edge = smoothstep(aa * 2.0, 0.0, abs(parts.body) - aa);
        col = col + vec3<f32>(0.5, 0.7, 0.9) * edge * 0.25 * drag;
    }

    return vec4<f32>(clamp(col, vec3<f32>(0.0), vec3<f32>(1.0)), clamp(a, 0.0, 1.0));
}
