//! P0-2 验收 demo：300×300 透明置顶窗 + 实时渲染"小世界"球体。
//!
//! 它模拟的是**壳**的职责（和终态的 Windows Rust 壳同构）：
//! 建窗口、每帧调 `Core::tick`、把 `WorldDescriptor` 交给渲染器。
//! macOS/iOS 的 Swift 壳会做一模一样的事，只是通过 uniffi 绑定。

use std::sync::Arc;
use std::time::{Duration, Instant};

use da_app::{hit_test_arrow, hit_test_hover, ArrowHit, Core};
use da_types::PrecipKind;
use winit::{
    application::ApplicationHandler,
    dpi::{LogicalSize, PhysicalPosition, PhysicalSize},
    event::{ElementState, MouseButton, WindowEvent},
    event_loop::{ActiveEventLoop, ControlFlow, EventLoop},
    window::{Window, WindowLevel},
};

struct Gpu {
    surface: wgpu::Surface<'static>,
    device: wgpu::Device,
    queue: wgpu::Queue,
    config: wgpu::SurfaceConfiguration,
    renderer: da_world::Renderer,
    blitter: da_world::Blitter,
    offscreen: da_world::Offscreen,
    /// 超采样倍数：1× 屏上 300px 细节太密，默认 2× 再缩下去
    ss: u32,
}

impl Gpu {
    fn new(window: Arc<Window>) -> anyhow::Result<Self> {
        let instance = wgpu::Instance::new(wgpu::InstanceDescriptor {
            backends: wgpu::Backends::PRIMARY,
            ..Default::default()
        });

        // Arc<Window> 让 surface 拿到 'static 生命周期，避免自引用结构
        let surface = instance.create_surface(window.clone())?;

        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::LowPower,
            compatible_surface: Some(&surface),
            force_fallback_adapter: false,
        }))
        .ok_or_else(|| anyhow::anyhow!("找不到可用的 wgpu adapter"))?;

        let (device, queue) = pollster::block_on(adapter.request_device(
            &wgpu::DeviceDescriptor {
                label: Some("da-demo device"),
                required_features: wgpu::Features::empty(),
                required_limits: wgpu::Limits::downlevel_defaults(),
            },
            None,
        ))?;

        let size = window.inner_size();
        let caps = surface.get_capabilities(&adapter);
        let format = caps
            .formats
            .iter()
            .copied()
            .find(|f| f.is_srgb())
            .unwrap_or(caps.formats[0]);

        // 逐像素透明：优先 PostMultiplied（macOS/Metal 支持）
        let alpha_mode = if caps
            .alpha_modes
            .contains(&wgpu::CompositeAlphaMode::PostMultiplied)
        {
            wgpu::CompositeAlphaMode::PostMultiplied
        } else {
            caps.alpha_modes[0]
        };

        let config = wgpu::SurfaceConfiguration {
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            format,
            width: size.width.max(1),
            height: size.height.max(1),
            present_mode: wgpu::PresentMode::AutoVsync,
            alpha_mode,
            view_formats: vec![],
            desired_maximum_frame_latency: 2,
        };
        surface.configure(&device, &config);

        let renderer = da_world::Renderer::new(&device, &queue, format);
        let blitter = da_world::Blitter::new(&device, format);
        let ss = super_sample();
        let offscreen = da_world::Offscreen::new(
            &device,
            &blitter,
            format,
            config.width,
            config.height,
            ss,
        );

        log::info!(
            "surface {}×{} px @ scale {} · {}× 超采样 → alpha_mode {:?}",
            config.width,
            config.height,
            window.scale_factor(),
            ss,
            config.alpha_mode
        );

        Ok(Self {
            surface,
            device,
            queue,
            config,
            renderer,
            blitter,
            offscreen,
            ss,
        })
    }

    fn resize(&mut self, size: PhysicalSize<u32>) {
        if size.width == 0 || size.height == 0 {
            return;
        }
        self.config.width = size.width;
        self.config.height = size.height;
        self.surface.configure(&self.device, &self.config);
        self.offscreen.ensure(
            &self.device,
            &self.blitter,
            size.width,
            size.height,
            self.ss,
        );
    }

    fn render(&mut self, core: &Core) {
        self.renderer.update(&self.queue, &core.world());

        let frame = match self.surface.get_current_texture() {
            Ok(f) => f,
            Err(wgpu::SurfaceError::Lost | wgpu::SurfaceError::Outdated) => {
                self.surface.configure(&self.device, &self.config);
                return;
            }
            Err(e) => {
                log::warn!("surface error: {e}");
                return;
            }
        };
        let view = frame
            .texture
            .create_view(&wgpu::TextureViewDescriptor::default());

        // 1) 先画到 N 倍离屏，2) 再双线性缩到屏幕（球边缘与细节都靠这步去锯齿）
        self.renderer
            .draw(&self.device, &self.queue, &self.offscreen.view);
        self.blitter.draw(
            &self.device,
            &self.queue,
            &self.offscreen.bind_group,
            &view,
        );
        frame.present();
    }
}

struct App {
    window: Option<Arc<Window>>,
    gpu: Option<Gpu>,
    core: Option<Core>,
    /// 最近一次光标位置（winit 的 MouseInput 不带坐标）。
    cursor: Option<PhysicalPosition<f64>>,
    last: Instant,
    budget: Duration,
}

impl App {
    fn new() -> Self {
        Self {
            window: None,
            gpu: None,
            core: None,
            cursor: None,
            last: Instant::now(),
            budget: frame_budget(),
        }
    }

    fn frame(&mut self) {
        let (Some(gpu), Some(core)) = (self.gpu.as_mut(), self.core.as_mut()) else {
            return;
        };
        let dt = self.last.elapsed();
        self.last = Instant::now();
        core.tick(dt.as_millis() as u32);
        gpu.render(core);

        // demo 用 sleep 限帧；正式版交给壳的 display link 控制
        if let Some(rest) = self.budget.checked_sub(dt) {
            std::thread::sleep(rest);
        }
    }
}

impl ApplicationHandler for App {
    fn resumed(&mut self, event_loop: &ActiveEventLoop) {
        if self.window.is_some() {
            return;
        }

        let attrs = Window::default_attributes()
            .with_title("da-demo · 小世界")
            .with_inner_size(LogicalSize::new(window_size(), window_size()))
            .with_transparent(true)
            .with_decorations(false)
            .with_window_level(WindowLevel::AlwaysOnTop);

        let window = match event_loop.create_window(attrs) {
            Ok(w) => Arc::new(w),
            Err(e) => {
                eprintln!("建窗失败: {e}");
                event_loop.exit();
                return;
            }
        };

        let gpu = match Gpu::new(window.clone()) {
            Ok(g) => g,
            Err(e) => {
                eprintln!("GPU 初始化失败: {e:#}");
                event_loop.exit();
                return;
            }
        };

        let mut core = match Core::new() {
            Ok(c) => c,
            Err(e) => {
                eprintln!("Core 初始化失败: {e:#}");
                event_loop.exit();
                return;
            }
        };
        if let Some(w) = weather_from_env() {
            core.lock_weather(Some(w));
        }
        // `DA_HOUR=7.5` 把时钟钉在本地 7:30，方便截"日出/正午/黄昏/夜"四张图。
        if let Some(h) = std::env::var("DA_HOUR")
            .ok()
            .and_then(|v| v.parse::<f32>().ok())
        {
            core.set_fixed_hour(Some(h));
        }
        // `DA_SCENE=1` 直接切到某个景色（0 山地湖 1 沙漠 2 海洋 3 小岛 4 乡村 5 城市）。
        if let Some(i) = std::env::var("DA_SCENE")
            .ok()
            .and_then(|v| v.parse::<u8>().ok())
        {
            core.set_scene(i);
        }

        // `DA_HOVER=2` 预览箭头高亮（0 无 / 1 球内 / 2 箭头热区）。
        if let Some(v) = std::env::var("DA_HOVER")
            .ok()
            .and_then(|v| v.parse::<f32>().ok())
        {
            core.set_hover(v);
        }

        log::info!("da-demo 已启动：左右箭头可切景，窗口可拖动；其余仍为纯观感验证");
        self.window = Some(window);
        self.gpu = Some(gpu);
        self.core = Some(core);
        self.last = Instant::now();
    }

    fn window_event(
        &mut self,
        event_loop: &ActiveEventLoop,
        _window_id: winit::window::WindowId,
        event: WindowEvent,
    ) {
        match event {
            WindowEvent::CloseRequested => event_loop.exit(),
            WindowEvent::Resized(size) => {
                if let Some(gpu) = self.gpu.as_mut() {
                    gpu.resize(size);
                }
            }
            WindowEvent::ScaleFactorChanged { .. } => {
                if let (Some(gpu), Some(window)) = (self.gpu.as_mut(), self.window.as_ref()) {
                    gpu.resize(window.inner_size());
                }
            }
            WindowEvent::RedrawRequested => self.frame(),
            WindowEvent::CursorMoved { position, .. } => {
                self.cursor = Some(position);
                if let (Some(window), Some(core)) =
                    (self.window.as_ref(), self.core.as_mut())
                {
                    let (qx, qy) = cursor_q(position, window);
                    core.set_hover(hit_test_hover(qx, qy));
                }
            }
            WindowEvent::CursorLeft { .. } => {
                self.cursor = None;
                if let Some(core) = self.core.as_mut() {
                    core.set_hover(0.0);
                }
            }
            WindowEvent::MouseInput {
                state: ElementState::Pressed,
                button: MouseButton::Left,
                ..
            } => {
                let hit = match (self.window.as_ref(), self.core.as_mut(), self.cursor) {
                    (Some(window), Some(core), Some(position)) => {
                        let (qx, qy) = cursor_q(position, window);
                        let hit = hit_test_arrow(qx, qy);
                        if hit != ArrowHit::None {
                            let delta = if hit == ArrowHit::Prev { -1 } else { 1 };
                            core.step_scene(delta);
                            log::info!("箭头切景 {hit:?} → scene {}", core.scene());
                        }
                        hit
                    }
                    _ => ArrowHit::None,
                };
                // 命中箭头时不拖窗；其余区域仍可整块拖动。
                if hit == ArrowHit::None {
                    if let Some(window) = self.window.as_ref() {
                        if let Err(e) = window.drag_window() {
                            log::warn!("拖窗失败: {e}");
                        }
                    }
                }
            }
            _ => {}
        }
    }

    fn about_to_wait(&mut self, _event_loop: &ActiveEventLoop) {
        if let Some(window) = self.window.as_ref() {
            window.request_redraw();
        }
    }
}

/// 把窗口内物理像素坐标转成 shader 同口径的 q：-1..1，y 向上。
fn cursor_q(position: PhysicalPosition<f64>, window: &Window) -> (f32, f32) {
    let size = window.inner_size();
    let nx = position.x / size.width.max(1) as f64;
    let ny = position.y / size.height.max(1) as f64;
    (nx as f32 * 2.0 - 1.0, 1.0 - ny as f32 * 2.0)
}

/// 窗口边长，`DA_SIZE=760` 便于凑近看细节
fn window_size() -> f64 {
    std::env::var("DA_SIZE")
        .ok()
        .and_then(|v| v.parse::<f64>().ok())
        .filter(|v| (160.0..=1200.0).contains(v))
        .unwrap_or(300.0)
}

/// 超采样倍数，`DA_SS=1` 关掉可以在弱机上省一半带宽
fn super_sample() -> u32 {
    std::env::var("DA_SS")
        .ok()
        .and_then(|v| v.parse::<u32>().ok())
        .filter(|v| (1..=3).contains(v))
        .unwrap_or(2)
}

/// 帧率上限，`DA_FPS=15` 可看省电梯度下的观感
fn frame_budget() -> Duration {
    let fps = std::env::var("DA_FPS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(30);
    Duration::from_millis(1000 / fps)
}

/// `DA_RAIN=0.6` / `DA_SNOW=0.6`
fn weather_from_env() -> Option<(PrecipKind, f32)> {
    for (key, kind) in [("DA_RAIN", PrecipKind::Rain), ("DA_SNOW", PrecipKind::Snow)] {
        if let Ok(v) = std::env::var(key) {
            if let Ok(intensity) = v.parse::<f32>() {
                if intensity > 0.0 {
                    return Some((kind, intensity));
                }
            }
        }
    }
    None
}

fn main() -> anyhow::Result<()> {
    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info")).init();

    let event_loop = EventLoop::new()?;
    event_loop.set_control_flow(ControlFlow::Poll);

    let mut app = App::new();
    event_loop.run_app(&mut app)?;
    Ok(())
}
