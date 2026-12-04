// 桌面宠的 3D 管线：glTF 蒙皮网格 + 两盏光 + 接地软阴影。
// 与球内的 2D 剪影（pet.wgsl）**完全独立**，两者只在壳里按 P.motion 二选一。

struct Globals {
    view_proj: mat4x4<f32>,
    model: mat4x4<f32>,
    // xyz = 指向主光的方向（已归一），w = 环境光强度
    light: vec4<f32>,
    // x,y = 屏幕偏移（NDC），z = 整体 alpha，w = 朝向（+1 右 / -1 左）
    params: vec4<f32>,
    // x = 每单位高度的像素数，y = 日间，z = 暖度，w = 影子浓度
    view: vec4<f32>,
    tint: vec4<f32>,
    // xy = 球心（画布像素，左上原点），z = 半径像素，w = 是否启用裁剪
    mask: vec4<f32>,
    // x = 深色剪影模式（球内），yzw 预留
    extra: vec4<f32>,
};

struct Bones {
    m: array<mat4x4<f32>, 128>,
};

@group(0) @binding(0) var<uniform> g: Globals;
@group(0) @binding(1) var<uniform> bones: Bones;
@group(0) @binding(2) var albedo_tex: texture_2d<f32>;
@group(0) @binding(3) var albedo_smp: sampler;

struct VsIn {
    @location(0) pos: vec3<f32>,
    @location(1) nrm: vec3<f32>,
    @location(2) joints: vec4<u32>,
    @location(3) weights: vec4<f32>,
    @location(4) col: vec3<f32>,
    @location(5) uv: vec2<f32>,
};

struct VsOut {
    @builtin(position) clip: vec4<f32>,
    @location(0) nrm: vec3<f32>,
    @location(1) col: vec3<f32>,
    @location(2) eye: vec3<f32>,
    @location(3) uv: vec2<f32>,
};

fn skin_mat(j: vec4<u32>, w: vec4<f32>) -> mat4x4<f32> {
    var m = bones.m[j.x] * w.x;
    m = m + bones.m[j.y] * w.y;
    m = m + bones.m[j.z] * w.z;
    m = m + bones.m[j.w] * w.w;
    return m;
}

@vertex
fn vs_main(in: VsIn) -> VsOut {
    var out: VsOut;
    let sk = g.model * skin_mat(in.joints, in.weights);
    var p = sk * vec4<f32>(in.pos, 1.0);
    // 朝向：params.w = -1 时镜像 x
    p.x = p.x * g.params.w;

    var clip = g.view_proj * p;
    // 屏幕偏移在 NDC 里加，避免动投影矩阵
    clip.x = clip.x + g.params.x * clip.w;
    clip.y = clip.y + g.params.y * clip.w;
    out.clip = clip;

    let n3 = mat3x3<f32>(sk[0].xyz, sk[1].xyz, sk[2].xyz);
    var nrm = normalize(n3 * in.nrm);
    // 朝左是"镜像 x"：几何翻了，法线也得跟着翻，否则主光点乘变成背光面，
    // 整只动物会塌成一片没有明暗的灰（朝右彩色、朝左发灰就是这么来的）。
    nrm.x = nrm.x * g.params.w;
    out.nrm = nrm;
    out.col = in.col * g.tint.xyz;
    out.eye = p.xyz;
    out.uv = in.uv;
    return out;
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    // 球内：裁进圆盘（超采样后的像素坐标）
    if g.mask.w > 0.5 {
        let d = distance(in.clip.xy, g.mask.xy);
        if d > g.mask.z {
            discard;
        }
    }

    let n = normalize(in.nrm);
    let key = normalize(g.light.xyz);
    let fill = normalize(vec3<f32>(-0.55, 0.30, -0.62));
    let amb = g.light.w;

    // 主光：半兰伯特，暗面不死黑
    let d_key = clamp(dot(n, key) * 0.5 + 0.5, 0.0, 1.0);
    let d_fill = clamp(dot(n, fill) * 0.5 + 0.5, 0.0, 1.0);

    let warm = mix(vec3<f32>(0.86, 0.91, 1.02), vec3<f32>(1.05, 1.00, 0.94), g.view.z);
    let key_col = warm;
    let fill_col = vec3<f32>(0.42, 0.52, 0.68) * 0.85;

    // 三盏：环境压住暗面、主光定形、补光把背光侧提一点蓝
    let lit = key_col * (d_key * 0.62) + fill_col * (d_fill * 0.20) + vec3<f32>(amb, amb, amb) * 0.45;
    // 带贴图的模型（猫这类）：漫反射底色调掉，用贴图当基色
    var albedo = in.col;
    if g.extra.y > 0.5 {
        albedo = textureSample(albedo_tex, albedo_smp, in.uv).rgb * g.tint.xyz;
    }
    var c = albedo * (lit + vec3<f32>(0.26, 0.26, 0.26));

    // 边缘光：让轮廓从背景里"立"起来（夜间更明显，跟球内微光边一个语言）
    let vdir = normalize(vec3<f32>(0.0, 0.35, 1.0));
    let rim = pow(clamp(1.0 - dot(n, vdir), 0.0, 1.0), 3.0);
    c = c + vec3<f32>(0.60, 0.72, 0.90) * rim * (0.06 + 0.18 * (1.0 - g.view.y));

    // 轻微对比压缩，避免高光糊成一片白
    // 轻压高光，别让米色毛糊成一片白
    c = min(c, vec3<f32>(0.92, 0.92, 0.92));

    // 球内深色剪影：形状立体但压成近黑，只留一圈微光边（跟 2D 剪影同一语言）
    if g.extra.x > 0.5 {
        let base = mix(vec3<f32>(0.008, 0.010, 0.016), in.col * 0.35, 0.18);
        let glow_k = 0.10 + 0.55 * (1.0 - g.view.y);
        c = base + vec3<f32>(0.50, 0.62, 0.82) * rim * glow_k;
        return vec4<f32>(c * g.params.z, g.params.z);
    }
    return vec4<f32>(c * g.params.z, g.params.z);
}

// ---- 接地软阴影：一张 xz 平面上的圆盘，中心浓、边缘散 ----

struct ShadowOut {
    @builtin(position) clip: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_shadow(@builtin(vertex_index) vi: u32) -> ShadowOut {
    var corners = array<vec2<f32>, 6>(
        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, -1.0), vec2<f32>(1.0, 1.0),
        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, 1.0), vec2<f32>(-1.0, 1.0),
    );
    var out: ShadowOut;
    let q = corners[vi];
    var p = g.model * vec4<f32>(q.x * 0.62, 0.004, q.y * 0.42, 1.0);
    p.x = p.x * g.params.w;
    var clip = g.view_proj * p;
    clip.x = clip.x + g.params.x * clip.w;
    clip.y = clip.y + g.params.y * clip.w;
    out.clip = clip;
    out.uv = q;
    return out;
}

@fragment
fn fs_shadow(in: ShadowOut) -> @location(0) vec4<f32> {
    if g.mask.w > 0.5 {
        if distance(in.clip.xy, g.mask.xy) > g.mask.z {
            discard;
        }
    }
    let r = length(in.uv);
    let a = smoothstep(1.0, 0.15, r);
    let strength = g.view.w * 0.42 * g.params.z;
    return vec4<f32>(0.0, 0.0, 0.0, a * strength);
}
