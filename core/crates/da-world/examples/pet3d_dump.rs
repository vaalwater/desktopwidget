//! 3D 宠物离屏 dump：单只、单动作、单相位 → PPM，便于在终端外快速看造型。
//!
//! `cargo run -p da-world --example pet3d_dump -- <out.ppm>`
//! 环境变量：`DA_PET3D_ACTION`（0 Idle / 1 Walk / 2 Run / 3 Graze / 4 Jump / 5 Look / 6 Hop / 7 Spin）、
//! `DA_PET3D_P`（0–1）、`DA_PET3D_SIZE`（默认 320）、`DA_PET3D_KIND`（默认 0 = 鹿）。

use da_types::pet::{PetKind, PetPose};
use da_world::pet3d::Pet3dOpts;
use da_world::Pet3dRenderer;
use std::io::Write;

fn main() {
    let out = std::env::args().nth(1).unwrap_or_else(|| "/tmp/pet3d.ppm".into());
    let size: u32 = std::env::var("DA_PET3D_SIZE").ok().and_then(|v| v.parse().ok()).unwrap_or(320);
    let action: f32 = std::env::var("DA_PET3D_ACTION").ok().and_then(|v| v.parse().ok()).unwrap_or(0.0);
    let act_p: f32 = std::env::var("DA_PET3D_P").ok().and_then(|v| v.parse().ok()).unwrap_or(0.3);
    let kind_idx: u8 = std::env::var("DA_PET3D_KIND").ok().and_then(|v| v.parse().ok()).unwrap_or(0);

    let instance = wgpu::Instance::new(wgpu::InstanceDescriptor {
        backends: wgpu::Backends::METAL,
        ..Default::default()
    });
    let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions::default()))
        .expect("无可用 GPU adapter");
    let (device, queue) = pollster::block_on(adapter.request_device(
        &wgpu::DeviceDescriptor {
            label: Some("pet3d-dump"),
            required_features: wgpu::Features::empty(),
            required_limits: wgpu::Limits::downlevel_defaults(),
        },
        None,
    ))
    .expect("device 创建失败");

    let format = wgpu::TextureFormat::Rgba8UnormSrgb;
    let mut renderer = Pet3dRenderer::new(&device, &queue, format);
    println!("clips: {:?}", renderer.model_names(kind_idx));

    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("dump"),
        size: wgpu::Extent3d { width: size, height: size, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let view = texture.create_view(&wgpu::TextureViewDescriptor::default());

    let pose = PetPose {
        kind: PetKind::ALL[kind_idx as usize % 6],
        time: 2.3,
        scale_px: size as f32 * 0.78,
        view_px: [size as f32, size as f32],
        origin_px: [size as f32 * 0.5, size as f32 * 0.14],
        mirror: std::env::var("DA_PET3D_MIRROR").ok().and_then(|v| v.parse().ok()).unwrap_or(1.0),
        alpha: 1.0,
        breath: 0.6,
        look: [0.0, 0.0],
        squash: 1.0,
        daylight: 1.0,
        night: 0.0,
        warmth: 0.5,
        body_tint: [0.92, 0.86, 0.80],
        ground_shadow: std::env::var("DA_PET3D_SHADOW")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(1.0),
        glow: [0.0, 0.0, 0.0],
        dragging: 0.0,
        motion: 1.0,
        walk_phase: 1.2,
        blink: 3.1,
        tail_phase: 0.7,
        action,
        act_p,
    };

    let sil = std::env::var("DA_PET3D_SIL").is_ok();
    let ok = renderer.draw(
        &device,
        &queue,
        &view,
        size,
        size,
        &pose,
        Pet3dOpts { silhouette: sil, ..Default::default() },
    );
    println!("draw = {ok}");

    let bpr = size * 4;
    let buffer = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: (bpr * size) as u64,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    let mut enc = device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
    enc.copy_texture_to_buffer(
        wgpu::ImageCopyTexture {
            texture: &texture,
            mip_level: 0,
            origin: wgpu::Origin3d::ZERO,
            aspect: wgpu::TextureAspect::All,
        },
        wgpu::ImageCopyBuffer {
            buffer: &buffer,
            layout: wgpu::ImageDataLayout {
                offset: 0,
                bytes_per_row: Some(bpr),
                rows_per_image: Some(size),
            },
        },
        wgpu::Extent3d { width: size, height: size, depth_or_array_layers: 1 },
    );
    queue.submit(Some(enc.finish()));

    buffer.slice(..).map_async(wgpu::MapMode::Read, |r| r.unwrap());
    device.poll(wgpu::Maintain::Wait);
    let data = buffer.slice(..).get_mapped_range();

    // 转成灰底 PPM（透明处铺一层浅灰，方便看轮廓）
    let mut f = std::fs::File::create(&out).unwrap();
    write!(f, "P6\n{size} {size}\n255\n").unwrap();
    let mut rgb = Vec::with_capacity((size * size * 3) as usize);
    for y in 0..size {
        for x in 0..size {
            let i = (y * bpr + x * 4) as usize;
            let a = data[i + 3] as f32 / 255.0;
            let bg = 0.86;
            for c in 0..3 {
                let v = data[i + c] as f32 / 255.0 * a + bg * (1.0 - a);
                rgb.push((v.clamp(0.0, 1.0) * 255.0) as u8);
            }
        }
    }
    f.write_all(&rgb).unwrap();
    println!("wrote {out}");
}
