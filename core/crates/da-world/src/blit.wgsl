// 上屏用的双线性缩放 pass（2× 超采样 → 1× 屏幕）。
// 只做一次 textureSample，避免在 shader 里叠更多像素级噪点。

struct VOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var samp: sampler;

@vertex
fn vs_main(@builtin(vertex_index) vi: u32) -> VOut {
    let uv = vec2<f32>(f32(vi & 1u) * 2.0, f32((vi >> 1u) & 1u) * 2.0);
    var out: VOut;
    out.pos = vec4<f32>(uv * 2.0 - vec2<f32>(1.0, 1.0), 0.0, 1.0);
    out.uv = uv;
    return out;
}

@fragment
fn fs_main(in: VOut) -> @location(0) vec4<f32> {
    // 源图已是预乘 alpha：直接采样 + ALPHA_BLENDING 输出即正确。
    // wgpu 的 NDC y 朝上而纹理 v 朝下，这里必须翻一次 v，否则整幅画面上下颠倒。
    return textureSample(src, samp, vec2<f32>(in.uv.x, 1.0 - in.uv.y));
}
