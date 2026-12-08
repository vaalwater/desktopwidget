//! 超采样上屏（DESIGN §5.4 降级档）。
//!
//! 300px 的球在 1× 屏上细节太密（雨丝、波纹、星点都会闪），
//! 所以先渲染到 N 倍离屏纹理，再双线性缩到屏幕——这是最便宜的"消除马赛克/闪烁"手段，
//! 也让 Windows 壳的 `UpdateLayeredWindow` 拿到更平滑的位图。

const SHADER: &str = include_str!("blit.wgsl");

pub struct Blitter {
    pipeline: wgpu::RenderPipeline,
    layout: wgpu::BindGroupLayout,
    sampler: wgpu::Sampler,
}

impl Blitter {
    pub fn new(device: &wgpu::Device, format: wgpu::TextureFormat) -> Self {
        let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("da-world blit shader"),
            source: wgpu::ShaderSource::Wgsl(SHADER.into()),
        });

        let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("da-world blit bgl"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 1,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                    count: None,
                },
            ],
        });

        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("da-world blit sampler"),
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            address_mode_u: wgpu::AddressMode::ClampToEdge,
            address_mode_v: wgpu::AddressMode::ClampToEdge,
            ..Default::default()
        });

        let pipe_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("da-world blit layout"),
            bind_group_layouts: &[&layout],
            push_constant_ranges: &[],
        });

        let pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("da-world blit pipeline"),
            layout: Some(&pipe_layout),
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
            layout,
            sampler,
        }
    }

    /// 一次性绑定源纹理；纹理重建（窗口 resize）时必须重新调用。
    pub fn bind(&self, device: &wgpu::Device, source: &wgpu::TextureView) -> wgpu::BindGroup {
        device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("da-world blit bind group"),
            layout: &self.layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(source),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::Sampler(&self.sampler),
                },
            ],
        })
    }

    pub fn draw(
        &self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        bind_group: &wgpu::BindGroup,
        view: &wgpu::TextureView,
    ) {
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("da-world blit"),
        });
        self.encode(&mut encoder, bind_group, view);
        queue.submit(Some(encoder.finish()));
    }

    /// 把上屏 pass 记进调用方给的 encoder 里（不提交）。
    pub fn encode(
        &self,
        encoder: &mut wgpu::CommandEncoder,
        bind_group: &wgpu::BindGroup,
        view: &wgpu::TextureView,
    ) {
        let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("da-world blit pass"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color::TRANSPARENT),
                    store: wgpu::StoreOp::Store,
                },
            })],
            depth_stencil_attachment: None,
            timestamp_writes: None,
            occlusion_query_set: None,
        });
        pass.set_pipeline(&self.pipeline);
        pass.set_bind_group(0, bind_group, &[]);
        pass.draw(0..6, 0..1);
    }
}

/// 离屏渲染目标。`scale` 为超采样倍数；只在尺寸/倍数变化时重建。
pub struct Offscreen {
    pub view: wgpu::TextureView,
    pub bind_group: wgpu::BindGroup,
    format: wgpu::TextureFormat,
    scale: u32,
    size: (u32, u32),
}

impl Offscreen {
    pub fn size(&self) -> (u32, u32) {
        self.size
    }

    pub fn new(
        device: &wgpu::Device,
        blitter: &Blitter,
        format: wgpu::TextureFormat,
        width: u32,
        height: u32,
        scale: u32,
    ) -> Self {
        let size = (width.max(1) * scale, height.max(1) * scale);
        let texture = Self::make_texture(device, format, size);
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
        let bind_group = blitter.bind(device, &view);
        Self {
            view,
            bind_group,
            format,
            scale,
            size,
        }
    }

    /// 尺寸变了就重建（resize / 换屏时调一次，不要放在每帧里）。
    pub fn ensure(
        &mut self,
        device: &wgpu::Device,
        blitter: &Blitter,
        width: u32,
        height: u32,
        scale: u32,
    ) {
        let size = (width.max(1) * scale, height.max(1) * scale);
        if self.size == size && self.scale == scale {
            return;
        }
        let texture = Self::make_texture(device, self.format, size);
        self.view = texture.create_view(&wgpu::TextureViewDescriptor::default());
        self.bind_group = blitter.bind(device, &self.view);
        self.size = size;
        self.scale = scale;
    }

    fn make_texture(
        device: &wgpu::Device,
        format: wgpu::TextureFormat,
        size: (u32, u32),
    ) -> wgpu::Texture {
        device.create_texture(&wgpu::TextureDescriptor {
            label: Some("da-world offscreen"),
            size: wgpu::Extent3d {
                width: size.0,
                height: size.1,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            // COPY_SRC 只为离屏 dump（`DA_PET_DUMP` / 回归截图）而加，不参与上屏。
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT
                | wgpu::TextureUsages::TEXTURE_BINDING
                | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        })
    }
}
