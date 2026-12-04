//! 离屏 dump：六只宠物 × 两种口径（球内 / 桌面）各画一张 256×256，写成 PPM。
//!
//! 用法：`cargo run -p da-world --example pet_dump -- <out_dir>`
//! 产物由 `pet/shots/montage.py` 合成对照图。

use da_types::pet::{PetKind, PetPose};
use da_world::PetRenderer;
use std::io::Write;

const SIZE: u32 = 256;

fn tint(kind: PetKind) -> [f32; 3] {
    match kind {
        PetKind::Deer => [0.58, 0.40, 0.26],
        PetKind::Camel => [0.72, 0.56, 0.34],
        PetKind::Dolphin => [0.30, 0.46, 0.56],
        PetKind::Crab => [0.78, 0.34, 0.24],
        PetKind::Goose => [0.86, 0.86, 0.82],
        PetKind::Cat => [0.30, 0.29, 0.30],
    }
}

fn pose(kind: PetKind, desk: bool) -> PetPose {
    let unit = SIZE as f32 * 0.5; // 1q = 球半径
    let w = kind.ball_width_q() * unit;
    let action: f32 = std::env::var("DA_PET_ACTION")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0.0);
    let act_p: f32 = std::env::var("DA_PET_ACT_P")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0.5);
    PetPose {
        kind,
        time: 1.0,
        scale_px: if desk { 96.0 } else { w },
        view_px: [SIZE as f32, SIZE as f32],
        origin_px: if desk {
            [SIZE as f32 * 0.5, SIZE as f32 * 0.16]
        } else {
            // 球内锚点在下 1/4：脚底 y = -0.55R（R = SIZE/2）
            [SIZE as f32 * 0.5, SIZE as f32 * 0.5 + 0.55 * unit]
        },
        mirror: 1.0,
        alpha: 1.0,
        breath: 0.6,
        look: [0.0, 0.0],
        squash: 1.0,
        daylight: 1.0,
        night: 0.0,
        warmth: 0.5,
        body_tint: tint(kind),
        ground_shadow: 1.0,
        glow: [0.0, 0.0, 0.0],
        dragging: 0.0,
        motion: if desk { 1.0 } else { 0.0 },
        walk_phase: 1.2,
        blink: 3.1,
        tail_phase: 0.7,
        action,
        act_p,
    }
}

fn main() {
    let out = std::env::args().nth(1).unwrap_or_else(|| ".".into());
    std::fs::create_dir_all(&out).unwrap();

    let instance = wgpu::Instance::new(wgpu::InstanceDescriptor {
        backends: wgpu::Backends::METAL,
        ..Default::default()
    });
    let adapter =
        pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions::default()))
            .expect("无可用 GPU adapter");
    let (device, queue) = pollster::block_on(adapter.request_device(
        &wgpu::DeviceDescriptor {
            label: Some("pet-dump"),
            required_features: wgpu::Features::empty(),
            required_limits: wgpu::Limits::downlevel_defaults(),
        },
        None,
    ))
    .expect("device 创建失败");

    let format = wgpu::TextureFormat::Rgba8UnormSrgb;
    let renderer = PetRenderer::new(&device, format);

    // 探针：用壳里报出来的真实姿态渲染单张，排查"参数对但看不见"。
    if std::env::var("DA_PET_PROBE").is_ok() {
        let size = 512u32;
        let mut p = pose(PetKind::Deer, true);
        p.view_px = [size as f32, size as f32];
        p.origin_px = [275.0, 167.5];
        p.scale_px = 22.0;
        p.motion = 1.0;
        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("probe"),
            size: wgpu::Extent3d { width: size, height: size, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
        renderer.update(&queue, &p);
        renderer.draw(&device, &queue, &view, true);
        let bpr = size * 4;
        let buffer = device.create_buffer(&wgpu::BufferDescriptor {
            label: None,
            size: (bpr * size) as u64,
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });
        let mut enc = device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
        enc.copy_texture_to_buffer(
            wgpu::ImageCopyTexture { texture: &texture, mip_level: 0, origin: wgpu::Origin3d::ZERO, aspect: wgpu::TextureAspect::All },
            wgpu::ImageCopyBuffer { buffer: &buffer, layout: wgpu::ImageDataLayout { offset: 0, bytes_per_row: Some(bpr), rows_per_image: Some(size) } },
            wgpu::Extent3d { width: size, height: size, depth_or_array_layers: 1 },
        );
        queue.submit(Some(enc.finish()));
        let slice = buffer.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        device.poll(wgpu::Maintain::Wait);
        let data = slice.get_mapped_range();
        let mut rgb = Vec::with_capacity((size * size * 3) as usize);
        for y in 0..size {
            for x in 0..size {
                let o = (y * bpr + x * 4) as usize;
                let a = data[o + 3] as f32 / 255.0;
                for c in 0..3 { rgb.push((data[o + c] as f32 * a + 24.0 * (1.0 - a)) as u8); }
            }
        }
        drop(data);
        buffer.unmap();
        let mut f = std::fs::File::create(format!("{out}/probe.ppm")).unwrap();
        f.write_all(format!("P6\n{size} {size}\n255\n").as_bytes()).unwrap();
        f.write_all(&rgb).unwrap();
        println!("probe written");
        return;
    }

    for (i, kind) in PetKind::ALL.iter().enumerate() {
        for desk in [false, true] {
            let texture = device.create_texture(&wgpu::TextureDescriptor {
                label: Some("pet-dump target"),
                size: wgpu::Extent3d {
                    width: SIZE,
                    height: SIZE,
                    depth_or_array_layers: 1,
                },
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format,
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
                view_formats: &[],
            });
            let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
            renderer.update(&queue, &pose(*kind, desk));
            renderer.draw(&device, &queue, &view, true);

            let bytes_per_row = SIZE * 4;
            let buffer = device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("pet-dump readback"),
                size: (bytes_per_row * SIZE) as u64,
                usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
                mapped_at_creation: false,
            });
            let mut encoder =
                device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
            encoder.copy_texture_to_buffer(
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
                        bytes_per_row: Some(bytes_per_row),
                        rows_per_image: Some(SIZE),
                    },
                },
                wgpu::Extent3d {
                    width: SIZE,
                    height: SIZE,
                    depth_or_array_layers: 1,
                },
            );
            queue.submit(Some(encoder.finish()));

            let slice = buffer.slice(..);
            slice.map_async(wgpu::MapMode::Read, |_| {});
            device.poll(wgpu::Maintain::Wait);
            let data = slice.get_mapped_range();

            // PPM P6（RGB）；透明处压到深灰，便于肉眼检查剪影轮廓。
            let mut rgb = Vec::with_capacity((SIZE * SIZE * 3) as usize);
            for y in 0..SIZE {
                for x in 0..SIZE {
                    let o = (y * bytes_per_row + x * 4) as usize;
                    let a = data[o + 3] as f32 / 255.0;
                    for c in 0..3 {
                        rgb.push((data[o + c] as f32 * a + 24.0 * (1.0 - a)) as u8);
                    }
                }
            }
            drop(data);
            buffer.unmap();

            let name = format!(
                "{}/{:02}-{:?}-{}.ppm",
                out,
                i,
                kind,
                if desk { "desk" } else { "ball" }
            );
            let mut f = std::fs::File::create(&name).unwrap();
            f.write_all(format!("P6\n{} {}\n255\n", SIZE, SIZE).as_bytes())
                .unwrap();
            f.write_all(&rgb).unwrap();
            println!("{name}");
        }
    }
}
