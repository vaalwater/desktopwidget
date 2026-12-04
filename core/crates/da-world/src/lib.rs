//! 渲染器（DESIGN §5）。
//!
//! 职责边界：**只接收 `WorldDescriptor`，只管画**。不解码天气、不做插值、不碰窗口。
//! 上屏方式由壳决定（MetalLayer 直接 present / Windows 离屏 readback）。

use da_types::world::{WorldDescriptor, UNIFORM_BYTES};

const SHADER: &str = include_str!("shader.wgsl");

pub struct Renderer {
    pipeline: wgpu::RenderPipeline,
    bind_group: wgpu::BindGroup,
    uniform: wgpu::Buffer,
}

impl Renderer {
    pub fn new(device: &wgpu::Device, format: wgpu::TextureFormat) -> Self {
        let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("da-world shader"),
            source: wgpu::ShaderSource::Wgsl(SHADER.into()),
        });

        let uniform = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("da-world uniform"),
            size: UNIFORM_BYTES as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });

        let bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("da-world bgl"),
            entries: &[wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: wgpu::BufferSize::new(UNIFORM_BYTES as u64),
                },
                count: None,
            }],
        });

        let bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("da-world bind group"),
            layout: &bgl,
            entries: &[wgpu::BindGroupEntry {
                binding: 0,
                resource: uniform.as_entire_binding(),
            }],
        });

        let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("da-world layout"),
            bind_group_layouts: &[&bgl],
            push_constant_ranges: &[],
        });

        let pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("da-world pipeline"),
            layout: Some(&layout),
            vertex: wgpu::VertexState {
                module: &shader,
                entry_point: "vs_main",
                compilation_options: Default::default(),
                buffers: &[],
            },
            primitive: wgpu::PrimitiveState::default(),
            depth_stencil: None,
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

        Self {
            pipeline,
            bind_group,
            uniform,
        }
    }

    /// 每帧一次 uniform 上传（`[f32; 32]`，128 字节）。
    pub fn update(&self, queue: &wgpu::Queue, descriptor: &WorldDescriptor) {
        self.update_uniform(queue, &descriptor.to_uniform());
    }

    /// 直接上传 32 个 f32，供 iOS 方形画布设置 `flags.x = 1`。
    /// 布局必须与 `WorldDescriptor::to_uniform()` 完全一致。
    pub fn update_uniform(&self, queue: &wgpu::Queue, data: &[f32; 32]) {
        queue.write_buffer(&self.uniform, 0, bytemuck::cast_slice(&data[..]));
    }

    /// 画一帧。调用前必须已 `update`。
    pub fn draw(&self, device: &wgpu::Device, queue: &wgpu::Queue, view: &wgpu::TextureView) {
        let mut encoder =
            device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("da-world encoder") });
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("da-world pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        // 透明背景是硬件合成的关键：清成全透明
                        load: wgpu::LoadOp::Clear(wgpu::Color::TRANSPARENT),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            pass.set_pipeline(&self.pipeline);
            pass.set_bind_group(0, &self.bind_group, &[]);
            pass.draw(0..3, 0..1);
        }
        queue.submit(Some(encoder.finish()));
    }
}

#[cfg(feature = "blit")]
pub mod blit;
#[cfg(feature = "pet2d")]
pub mod pet;
#[cfg(feature = "pet3d")]
pub mod pet3d;

#[cfg(feature = "blit")]
pub use blit::{Blitter, Offscreen};
#[cfg(feature = "pet2d")]
pub use pet::PetRenderer;
#[cfg(feature = "pet3d")]
pub use pet3d::Pet3dRenderer;
