//! C ABI 导出层（P0-3）。
//!
//! Swift/AppKit 壳只通过这里与 core 打交道：建一个 `DaShell`（Core + wgpu surface），
//! 每帧 `tick + render`，其余能力（天气锁定、暂停、调整尺寸）都是薄包装。
//!
//! 这层是**临时桥**：P0-5 会把同一组能力换成 uniffi 生成绑定，
//! 届时 Swift 侧只换 import，不换窗口/生命周期设计。

use std::ffi::{c_char, c_int, c_void, CStr};

use da_types::pet::PetPose;
use da_types::PrecipKind;

/// 画布种类。决定用哪条管线、画什么。
#[derive(Clone, Copy, PartialEq, Eq)]
enum ViewKind {
    /// 球：场景 shader + 球内动物。
    Ball,
    /// 宠物窗：只有宠物。
    Pet,
}

/// 一块画布。球与宠物窗各一个，共享 shell 的 device/queue。
pub struct DaView {
    kind: ViewKind,
    surface: wgpu::Surface<'static>,
    config: wgpu::SurfaceConfiguration,
    /// 球用场景渲染器；宠物窗用自己的 PetRenderer（独立 uniform，避免同帧相互覆盖）。
    ball_renderer: Option<da_world::Renderer>,
    pet_renderer: Option<da_world::PetRenderer>,
    blitter: da_world::Blitter,
    offscreen: da_world::Offscreen,
    ss: u32,
    size_px: (u32, u32),
    /// 宠物窗的 pt→px 倍率（球画布不用）。
    backing: f32,
}

/// 壳持有的全部状态。Swift 侧只拿不透明指针。
pub struct DaShell {
    pub(crate) core: da_app::Core,
    /// 环境床。设备初始化失败时降级为静音，不影响窗口与渲染。
    #[cfg(feature = "audio")]
    audio: Option<da_audio::AmbientEngine>,
    _instance: wgpu::Instance,
    adapter: wgpu::Adapter,
    device: wgpu::Device,
    queue: wgpu::Queue,
    /// 球画布。保留 `da_shell_render/resize` 语义，Swift 启动流程不变。
    ball: Box<DaView>,
    /// 球内动物（叠在场景之上）。与宠窗各自一份 uniform。
    pet_renderer: da_world::PetRenderer,
    /// 桌面段的真 3D 渲染器（Lane 3）。
    pet3d: da_world::Pet3dRenderer,
    /// `DA_PET_LOG=1` 时每秒打一行状态。
    log_frames: u32,
    /// 省电档：热节流 / 低电量时置位，shader 减云层 octave、粒子减到六成。
    low_power: bool,
    /// iOS 全屏场景：方形铺满、无球体裁剪、宠物用球外形象站在画面里。
    stage: bool,
    /// 舞台的逻辑尺寸（pt），用于把桌面宠物 AI 的坐标投到全屏画布。
    stage_pt: Option<(f32, f32)>,
    /// 底部导航占位（pt）：宠物只在这条线以上活动，不会被 tab bar 压住。
    stage_bottom_pt: f32,
    /// 宠物回到球里后，隔一会儿再把它放出来。
    stage_roam_retry: f32,
}

impl DaView {
    fn new(
        instance: &wgpu::Instance,
        adapter: &wgpu::Adapter,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        kind: ViewKind,
        layer: *mut c_void,
        width: u32,
        height: u32,
        backing: f32,
    ) -> anyhow::Result<Self> {
        use anyhow::Context as _;

        anyhow::ensure!(!layer.is_null(), "CAMetalLayer 指针为空");
        anyhow::ensure!(width > 0 && height > 0, "尺寸非法: {width}x{height}");

        // Safety: Swift 保证指针是活的 CAMetalLayer；wgpu 会 retain 它，
        // 且 surface 的生命周期不超过本 view（宠窗在面板释放前先 free）。
        let surface: wgpu::Surface<'static> = unsafe {
            instance.create_surface_unsafe(wgpu::SurfaceTargetUnsafe::CoreAnimationLayer(layer))
        }
        .context("CAMetalLayer 创建 wgpu surface 失败")?;

        let (format, alpha_mode) = pick_surface_format(&surface.get_capabilities(adapter));
        let config = wgpu::SurfaceConfiguration {
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            format,
            width,
            height,
            present_mode: wgpu::PresentMode::AutoVsync,
            alpha_mode,
            view_formats: vec![],
            desired_maximum_frame_latency: 2,
        };
        surface.configure(device, &config);

        let blitter = da_world::Blitter::new(device, format);
        let ss = super_sample();
        let offscreen = da_world::Offscreen::new(device, &blitter, format, width, height, ss);
        let (ball_renderer, pet_renderer) = match kind {
            ViewKind::Ball => (Some(da_world::Renderer::new(device, queue, format)), None),
            ViewKind::Pet => (None, Some(da_world::PetRenderer::new(device, format))),
        };

        Ok(Self {
            kind,
            surface,
            config,
            ball_renderer,
            pet_renderer,
            blitter,
            offscreen,
            ss,
            size_px: (width, height),
            backing,
        })
    }

    fn render_ball(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        world: &da_types::WorldDescriptor,
        // 球内动物用 **shell 那一份** PetRenderer（球画布自己没有）。
        pet: Option<(&da_world::PetRenderer, &PetPose)>,
        pet3d: Option<&mut da_world::Pet3dRenderer>,
        uniform: Option<&[f32; 32]>,
    ) -> i32 {
        if let Some(renderer) = self.ball_renderer.as_ref() {
            match uniform {
                Some(data) => renderer.update_uniform(queue, data),
                None => renderer.update(queue, world),
            }
        }

        let frame = match self.surface.get_current_texture() {
            Ok(frame) => frame,
            Err(wgpu::SurfaceError::Lost | wgpu::SurfaceError::Outdated) => {
                self.surface.configure(device, &self.config);
                return 1;
            }
            Err(err) => {
                eprintln!("da_shell: surface error: {err}");
                return 2;
            }
        };

        let view = frame
            .texture
            .create_view(&wgpu::TextureViewDescriptor::default());
        // 一帧只建一个 encoder、只 submit 一次：球 / 宠物 / 上屏三层记进同一条命令缓冲。
        // 三次 submit 会各带一次 GPU 前端同步，30fps 下是白花的固定开销。
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("da-shell frame"),
        });
        if let Some(renderer) = self.ball_renderer.as_ref() {
            renderer.encode(&mut encoder, &self.offscreen.view);
        }
        // 球内动物：叠在场景之上、blit 之前，所以和球一起被超采样。
        if let Some((renderer, pose)) = pet {
            if pose.alpha > 0.004 {
                let (ow, oh) = self.offscreen.size();
                let mut painted = false;
                if pose.motion <= 0.5 {
                    if let Some(r3) = pet3d {
                        // 球内：真 3D 但压成深色剪影，并裁进圆盘
                        let r = ow as f32 * 0.5 * 0.985;
                        painted = r3.encode(
                            &mut encoder,
                            device,
                            queue,
                            &self.offscreen.view,
                            ow,
                            oh,
                            pose,
                            da_world::pet3d::Pet3dOpts {
                                shadow: 0.9,
                                mask: Some((ow as f32 * 0.5, oh as f32 * 0.5, r)),
                                silhouette: true,
                                clear_color: false,
                            },
                        );
                    }
                } else if let Some(r3) = pet3d {
                    // iOS 全屏：站着的桌面宠物，保留本色，不裁圆盘、不画地面阴影。
                    painted = r3.encode(
                        &mut encoder,
                        device,
                        queue,
                        &self.offscreen.view,
                        ow,
                        oh,
                        pose,
                        da_world::pet3d::Pet3dOpts {
                            shadow: 0.0,
                            mask: None,
                            silhouette: false,
                            clear_color: false,
                        },
                    );
                }
                if !painted {
                    renderer.update(queue, pose);
                    renderer.encode(&mut encoder, &self.offscreen.view, false);
                }
            }
        }
        self.blitter
            .encode(&mut encoder, &self.offscreen.bind_group, &view);
        queue.submit(Some(encoder.finish()));
        frame.present();
        0
    }

    fn render_pet(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        pose: &PetPose,
        pet3d: Option<&mut da_world::Pet3dRenderer>,
    ) -> i32 {
        let frame = match self.surface.get_current_texture() {
            Ok(frame) => frame,
            Err(wgpu::SurfaceError::Lost | wgpu::SurfaceError::Outdated) => {
                self.surface.configure(device, &self.config);
                return 1;
            }
            Err(err) => {
                eprintln!("da_pet_view: surface error: {err}");
                return 2;
            }
        };
        let view = frame
            .texture
            .create_view(&wgpu::TextureViewDescriptor::default());
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("da-pet frame"),
        });
        let (ow, oh) = self.offscreen.size();
        let mut painted = false;
        if pose.motion > 0.5 {
            if let Some(r3) = pet3d {
                painted = r3.encode(
                    &mut encoder,
                    device,
                    queue,
                    &self.offscreen.view,
                    ow,
                    oh,
                    pose,
                    da_world::pet3d::Pet3dOpts::default(),
                );
            }
        }
        if pet3d_log_enabled() {
            eprintln!(
                "pet3d: motion={:.2} kind={} alpha={:.2} act={} p={:.2} scale={:.1} origin={:?} off={}x{} painted={}",
                pose.motion, pose.kind.index(), pose.alpha, pose.action, pose.act_p, pose.scale_px, pose.origin_px, ow, oh, painted
            );
        }
        if !painted {
            if let Some(renderer) = self.pet_renderer.as_ref() {
                renderer.update(queue, pose);
                renderer.encode(&mut encoder, &self.offscreen.view, true);
            }
        }
        self.blitter
            .encode(&mut encoder, &self.offscreen.bind_group, &view);
        queue.submit(Some(encoder.finish()));
        frame.present();
        0
    }

    fn resize(&mut self, device: &wgpu::Device, width: u32, height: u32) {
        if width == 0 || height == 0 {
            return;
        }
        self.config.width = width;
        self.config.height = height;
        self.surface.configure(device, &self.config);
        self.offscreen
            .ensure(device, &self.blitter, width, height, self.ss);
        self.size_px = (width, height);
    }
}

/// 两个窗口都要逐像素透明，所以统一走 PostMultiplied；不支持时退回第一个可选值。
fn pick_surface_format(
    caps: &wgpu::SurfaceCapabilities,
) -> (wgpu::TextureFormat, wgpu::CompositeAlphaMode) {
    let format = caps
        .formats
        .iter()
        .copied()
        .find(|f| f.is_srgb())
        .unwrap_or(caps.formats[0]);
    let alpha_mode = if caps
        .alpha_modes
        .contains(&wgpu::CompositeAlphaMode::PostMultiplied)
    {
        wgpu::CompositeAlphaMode::PostMultiplied
    } else {
        caps.alpha_modes[0]
    };
    (format, alpha_mode)
}

impl DaShell {
    fn new(layer: *mut c_void, width: u32, height: u32) -> anyhow::Result<Self> {
        Self::new_with(layer, width, height, false)
    }

    fn new_with(layer: *mut c_void, width: u32, height: u32, stage: bool) -> anyhow::Result<Self> {
        use anyhow::Context as _;

        anyhow::ensure!(!layer.is_null(), "CAMetalLayer 指针为空");
        anyhow::ensure!(width > 0 && height > 0, "尺寸非法: {width}x{height}");

        let mut core = da_app::Core::new().context("Core 初始化失败")?;

        #[cfg(feature = "audio")]
        let audio = match da_audio::AmbientEngine::new() {
            Ok(engine) => Some(engine),
            Err(err) => {
                eprintln!("da_shell: 环境音不可用，已降级为静音: {err:#}");
                None
            }
        };

        let instance = wgpu::Instance::new(wgpu::InstanceDescriptor {
            backends: wgpu::Backends::METAL,
            ..Default::default()
        });

        // adapter 为了兼容球 surface 而选；宠窗复用同一个 adapter 查 caps（不重复请求）。
        let probe: wgpu::Surface<'static> = unsafe {
            instance.create_surface_unsafe(wgpu::SurfaceTargetUnsafe::CoreAnimationLayer(layer))
        }
        .context("CAMetalLayer 创建 wgpu surface 失败")?;
        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::LowPower,
            compatible_surface: Some(&probe),
            force_fallback_adapter: false,
        }))
        .context("没有可用的 Metal adapter")?;
        drop(probe);

        // 全屏场景的 surface 会到 1170×2532，downlevel 的 2048 上限不够；
        // 桌面球只有小窗口，保留 downlevel 更稳。
        let required_limits = if stage {
            wgpu::Limits::default()
        } else {
            wgpu::Limits::downlevel_defaults()
        };
        let (device, queue) = pollster::block_on(adapter.request_device(
            &wgpu::DeviceDescriptor {
                label: Some("da-shell device"),
                required_features: wgpu::Features::empty(),
                required_limits,
            },
            None,
        ))
        .context("请求 Metal device 失败")?;

        let ball = DaView::new(
            &instance,
            &adapter,
            &device,
            &queue,
            ViewKind::Ball,
            layer,
            width,
            height,
            1.0,
        )
        .context("球画布创建失败")?;
        let ball_format = ball.config.format;
        let pet_renderer = da_world::PetRenderer::new(&device, ball_format);
        let pet3d = da_world::Pet3dRenderer::new(&device, &queue, ball_format);

        if stage {
            core.pet_mut().set_enabled(true);
        }

        Ok(Self {
            core,
            #[cfg(feature = "audio")]
            audio,
            _instance: instance,
            adapter,
            device,
            queue,
            ball: Box::new(ball),
            pet_renderer,
            pet3d,
            log_frames: 0,
            low_power: false,
            stage,
            stage_pt: None,
            stage_bottom_pt: 0.0,
            stage_roam_retry: 0.0,
        })
    }

    /// 球内动物的姿态：只在可见时构造，`alpha = 0` 时返回 `None`（零合成开销）。
    fn ball_pet_pose(&self) -> Option<PetPose> {
        let pet = self.core.pet();
        if pet.ball_alpha() <= 0.004 {
            return None;
        }
        // 离屏是 ss 倍尺寸，姿态必须按离屏像素算，否则会画小一半并偏向左下。
        let (w, _h) = self.ball.size_px;
        Some(pet.pose_ball(w * self.ball.ss))
    }

    /// 全屏场景里的宠物：站在画面下方 1/5 处，按屏高放大，走球外的 3D 形象。
    fn configure_stage(&mut self) {
        let Some((w, h)) = self.stage_pt else { return };
        let bottom = self.stage_bottom_pt.clamp(0.0, h * 0.4);
        // 宠物的“屏幕”只算导航栏以上的部分，脚下再加回导航高度偏移。
        let eh = (h - bottom).max(1.0);
        let pet = self.core.pet_mut();
        pet.set_screen(w, eh);
        pet.set_scale_pt(64.0);
        pet.set_ball((w * 0.88, eh * 0.18), 26.0);
        // 导航栏上方一条看不见的“屋顶”。宠物按桌面版状态机在这条线上走动、
        // 停留、做随机动作；不做球内停留，所以一直以球外形象出现。
        let top = eh * 0.12;
        let rect = da_app::pet::Rect::new(w * 0.02, top - eh * 0.03, w * 0.96, eh * 0.03);
        pet.set_candidates(&[rect]);
        pet.force_stage_roam();
    }

    fn stage_pet_pose(&self) -> Option<PetPose> {
        let (vw, vh) = self.stage_pt?;
        let (pw, ph) = self.ball.size_px;
        let ss = self.ball.ss;
        let render_h = (ph * ss) as f32;
        let ratio = render_h / vh.max(1.0);
        let pet = self.core.pet();
        if !pet.enabled() || pet.pet_alpha() < 0.05 {
            return None;
        }
        let bbox = pet.bbox();
        if bbox.w <= 0.5 {
            return None;
        }
        let desk = pet.desk_pos();
        let mut pose = pet.pose_window((vw, vh), ratio, 1.0);
        pose.view_px = [(pw * ss) as f32, render_h];
        // Pet3d 的离屏画布也是 y 向上（脚底原点），和 PetSim 屏幕坐标一致，不再翻转。
        let bottom = self.stage_bottom_pt.clamp(0.0, vh * 0.4);
        // 漫游终点是屏幕角，直接画会让半只动物出界；渲染时把身体夹在画面内。
        let half = (bbox.w * 0.5 + 2.0).min(vw * 0.4);
        let x = desk.0.clamp(half, (vw - half).max(half));
        let stage_h = (vh - bottom).max(1.0);
        let y = desk.1.clamp(2.0, (stage_h - bbox.h * 0.15).max(2.0));
        pose.origin_px = [x * ratio, y * ratio + bottom * ratio];
        pose.scale_px = bbox.w * ratio;
        pose.alpha = pet.pet_alpha();
        pose.motion = 1.0;
        pose.ground_shadow = 0.0;
        Some(pose)
    }

    fn render(&mut self) -> i32 {
        let world = self.core.world();
        let pose = if self.stage {
            self.stage_pet_pose()
        } else {
            self.ball_pet_pose()
        };
        if pet_log_enabled() {
            self.log_frames += 1;
            if self.log_frames % 30 == 0 {
                let pet = self.core.pet();
                eprintln!(
                    "pet: state={:?} act={:?} ball_alpha={:.2} pos={:?} desk={:?} pose={}",
                    pet.state(),
                    pet.action(),
                    pet.ball_alpha(),
                    pet.ball_pos(),
                    pet.desk_pos(),
                    pose.as_ref()
                        .map(|p| format!(
                            "o={:?} s={:.1} a={:.2}",
                            p.origin_px, p.scale_px, p.alpha
                        ))
                        .unwrap_or_default()
                );
            }
        }
        let stage = self.stage;
        let mut uniform = world.to_uniform();
        if self.low_power {
            // sky_top.w 是空槽位：0 = 全质量、1 = 省电档（见 shader 的 isLowPower）。
            uniform[15] = 1.0;
        }
        if stage {
            // 关闭圆盘裁剪 / 描边 / 球内箭头，场景铺满整个视口。
            uniform[28] = 1.0;
            // 竖屏画布：q.x 按宽高比压缩，太阳/月亮才不会拉成椭圆。
            let (w, h) = self.ball.size_px;
            uniform[23] = (w as f32 / h.max(1) as f32).clamp(0.2, 1.0);
        }
        let DaShell {
            device,
            queue,
            ball,
            pet_renderer,
            pet3d,
            ..
        } = self;
        let pet = pose.as_ref().map(|p| (&*pet_renderer, p));
        ball.render_ball(
            device,
            queue,
            &world,
            pet,
            Some(pet3d),
            if stage { Some(&uniform) } else { None },
        )
    }

    fn resize(&mut self, width: u32, height: u32) {
        let DaShell { device, ball, .. } = self;
        ball.resize(device, width, height);
    }
}

/// 调试开关只在进程内读一次：`std::env::var` 每次都要分配并加锁，
/// 而这几处原本是**每帧**调用（见 docs/性能瓶颈分析.md P0-2）。
static PET_LOG: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
static PET3D_LOG: std::sync::OnceLock<bool> = std::sync::OnceLock::new();

fn pet_log_enabled() -> bool {
    *PET_LOG.get_or_init(|| std::env::var("DA_PET_LOG").is_ok())
}

fn pet3d_log_enabled() -> bool {
    *PET3D_LOG.get_or_init(|| std::env::var("DA_PET3D_LOG").is_ok())
}

/// 超采样倍数：默认 1。Retina 的 backing scale 已经提供原生像素密度，
/// 再超采样会把 fragment 工作量放大 4 倍；需要更细的边缘时可用 `DA_SS=2`。
fn super_sample() -> u32 {
    let default_ss = 1;

    std::env::var("DA_SS")
        .ok()
        .and_then(|v| v.parse::<u32>().ok())
        .filter(|v| (1..=3).contains(v))
        .unwrap_or(default_ss)
}

/// ABI 版本，Swift 侧可断言；改动函数签名时 +1。
#[no_mangle]
pub extern "C" fn da_abi_version() -> u32 {
    da_game::ABI_VERSION
}

/// 创建壳。失败返回空指针，并往 stderr 打原因。
#[no_mangle]
pub extern "C" fn da_shell_new(layer: *mut c_void, width: u32, height: u32) -> *mut DaShell {
    match DaShell::new(layer, width, height) {
        Ok(shell) => Box::into_raw(Box::new(shell)),
        Err(err) => {
            eprintln!("da_shell_new 失败: {err:#}");
            std::ptr::null_mut()
        }
    }
}

/// 告诉全屏壳当前的逻辑尺寸（pt），用于宠物 AI 的屏幕坐标。
#[no_mangle]
pub extern "C" fn da_shell_set_stage_size(shell: *mut DaShell, width: f32, height: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if !shell.stage || width < 1.0 || height < 1.0 {
            return;
        }
        if let Some((ow, oh)) = shell.stage_pt {
            if (ow - width).abs() < 1.0 && (oh - height).abs() < 1.0 {
                return;
            }
        }
        shell.stage_pt = Some((width, height));
        shell.configure_stage();
    }
}

/// 设置底部导航高度（pt）。宠物活动区域会限制在这条线以上。
#[no_mangle]
pub extern "C" fn da_shell_set_stage_bottom(shell: *mut DaShell, bottom: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if !shell.stage || bottom < 0.0 {
            return;
        }
        if (shell.stage_bottom_pt - bottom).abs() < 0.5 {
            return;
        }
        shell.stage_bottom_pt = bottom;
        shell.configure_stage();
    }
}

/// 创建 iOS 全屏场景壳：方形铺满、宠物用球外形象。
#[no_mangle]
pub extern "C" fn da_ios_shell_new(
    layer: *mut c_void,
    width: u32,
    height: u32,
) -> *mut DaShell {
    match DaShell::new_with(layer, width, height, true) {
        Ok(shell) => Box::into_raw(Box::new(shell)),
        Err(err) => {
            eprintln!("da_ios_shell_new 失败: {err:#}");
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn da_shell_free(shell: *mut DaShell) {
    if !shell.is_null() {
        // Safety: 指针来自 da_shell_new 的 Box::into_raw，且只释放一次。
        let mut shell = unsafe { Box::from_raw(shell) };
        #[cfg(feature = "audio")]
        if let Some(audio) = shell.audio.as_mut() {
            audio.fade_out();
        }
        drop(shell);
    }
}

#[no_mangle]
pub extern "C" fn da_shell_tick(shell: *mut DaShell, dt_ms: u32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if shell.stage {
            shell.stage_roam_retry -= dt_ms as f32 / 1000.0;
            if shell.stage_roam_retry <= 0.0 {
                let pet = shell.core.pet();
                // 跑完一段回到球里/透明后继续放回舞台，形成持续的随机漫游；
                // bbox 为空是旧的兜底条件，保留。
                let need = pet.stage_needs_roam() || pet.bbox().w <= 0.5;
                if need {
                    shell.core.pet_mut().force_stage_roam();
                    shell.stage_roam_retry = 2.5;
                }
            }
        }
        shell.core.tick(dt_ms);

        #[cfg(feature = "audio")]
        if let Some(audio) = shell.audio.as_mut() {
            let dt = dt_ms as f32 / 1000.0;
            // 音乐播放时进入 Scene::Playing：环境床 duck，bus C 打开。
            let scene = if audio.music_playing() {
                da_audio::Scene::Playing
            } else {
                da_audio::Scene::AmbientOnly
            };
            // 背景白噪音按当前景色切床：湖=溪流、沙漠=风沙、海洋=海浪、小岛=林风、乡村=田野虫鸣、城市=街道。
            audio.set_visual_scene(shell.core.scene());
            audio.update(dt, &shell.core.state(), scene);
        }
    }
}

#[no_mangle]
pub extern "C" fn da_shell_render(shell: *mut DaShell) -> i32 {
    match unsafe { shell.as_mut() } {
        Some(shell) => shell.render(),
        None => -1,
    }
}

#[no_mangle]
pub extern "C" fn da_shell_resize(shell: *mut DaShell, width: u32, height: u32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.resize(width, height);
    }
}

/// 钉住本地时钟（0–24 小时）；传负数回到真实时间。
#[no_mangle]
pub extern "C" fn da_shell_set_hour(shell: *mut DaShell, hour: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        let fixed = if (0.0..24.0).contains(&hour) {
            Some(hour)
        } else {
            None
        };
        shell.core.set_fixed_hour(fixed);
    }
}

/// 指针悬停强度：0 无 / 1 在球内 / 2 在箭头热区（只影响箭头透明度）。
#[no_mangle]
pub extern "C" fn da_shell_set_hover(shell: *mut DaShell, hover: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.set_hover(hover);
    }
}

/// 背景音效音量（0 = 关闭，1 = 满）。菜单里的「音效大小」滑杆直接调这里。
#[no_mangle]
pub extern "C" fn da_shell_set_ambience_volume(shell: *mut DaShell, volume: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        #[cfg(feature = "audio")]
        if let Some(audio) = shell.audio.as_mut() {
            audio.set_ambience_volume(volume);
        }
        #[cfg(not(feature = "audio"))]
        let _ = volume;
    }
}

#[no_mangle]
pub extern "C" fn da_shell_ambience_volume(shell: *mut DaShell) -> f32 {
    #[cfg(feature = "audio")]
    if let Some(audio) = unsafe { shell.as_ref() }.and_then(|s| s.audio.as_ref()) {
        return audio.ambience_volume();
    }
    1.0
}

/// 雨/风/水天气床开关（bit0 雨、bit1 风、bit2 水）。打开任一，场景床自动让位。
#[no_mangle]
pub extern "C" fn da_shell_set_weather(shell: *mut DaShell, mask: u32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        #[cfg(feature = "audio")]
        if let Some(audio) = shell.audio.as_mut() {
            audio.set_weather_mask(mask);
        }
        #[cfg(not(feature = "audio"))]
        let _ = mask;
    }
}

/// 七路天气床每路档位与循环间隔（0 = 无缝循环）。两个指针都必须指向 7 个元素。
#[no_mangle]
pub unsafe extern "C" fn da_shell_set_weather_levels(
    shell: *mut DaShell,
    levels: *const f32,
    intervals: *const u32,
) {
    if levels.is_null() || intervals.is_null() {
        return;
    }
    let levels = std::slice::from_raw_parts(levels, 7);
    let intervals = std::slice::from_raw_parts(intervals, 7);
    if let Some(shell) = unsafe { shell.as_mut() } {
        #[cfg(feature = "audio")]
        if let Some(audio) = shell.audio.as_mut() {
            audio.set_weather_levels(
                [
                    levels[0], levels[1], levels[2], levels[3], levels[4], levels[5], levels[6],
                ],
                [
                    intervals[0],
                    intervals[1],
                    intervals[2],
                    intervals[3],
                    intervals[4],
                    intervals[5],
                    intervals[6],
                ],
            );
        }
        #[cfg(not(feature = "audio"))]
        let _ = (levels, intervals);
    }
}

#[no_mangle]
pub extern "C" fn da_shell_weather(shell: *mut DaShell) -> u32 {
    #[cfg(feature = "audio")]
    if let Some(audio) = unsafe { shell.as_ref() }.and_then(|s| s.audio.as_ref()) {
        return audio.weather_mask();
    }
    0
}

/// 切景色：0 山地湖 1 沙漠 2 海洋 3 小岛 4 乡村 5 城市。
#[no_mangle]
pub extern "C" fn da_shell_set_scene(shell: *mut DaShell, scene: u32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        let scene = (scene % da_app::SCENE_COUNT as u32) as u8;
        shell.core.set_scene(scene);
        #[cfg(feature = "audio")]
        if let Some(audio) = shell.audio.as_mut() {
            audio.set_visual_scene(scene);
        }
    }
}

/// 当前景色 id。
#[no_mangle]
pub extern "C" fn da_shell_scene(shell: *mut DaShell) -> u32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.scene() as u32)
        .unwrap_or(0)
}

/// 景色总数（壳侧画箭头/设上限用）。
#[no_mangle]
pub extern "C" fn da_scene_count() -> u32 {
    da_app::SCENE_COUNT as u32
}

/// 设置页选城市后调用（经纬度，度）。
#[no_mangle]
pub extern "C" fn da_shell_set_geo(shell: *mut DaShell, lat: f32, lon: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if lat.is_finite() && lon.is_finite() {
            shell.core.set_geo(lat, lon);
        }
    }
}

/// 设置页选"自动"：按系统时区重新推断观测点。
#[no_mangle]
pub extern "C" fn da_shell_set_geo_auto(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.reset_geo();
    }
}

/// 当前观测点纬度（面板显示用）。
#[no_mangle]
pub extern "C" fn da_shell_geo_lat(shell: *mut DaShell) -> f32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.geo().lat)
        .unwrap_or(f32::NAN)
}

#[no_mangle]
pub extern "C" fn da_shell_geo_lon(shell: *mut DaShell) -> f32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.geo().lon)
        .unwrap_or(f32::NAN)
}

/// 太阳高度角（度）：面板上显示"太阳 -8°"这类状态。
#[no_mangle]
pub extern "C" fn da_shell_sun_alt(shell: *mut DaShell) -> f32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.state().sun_altitude)
        .unwrap_or(f32::NAN)
}

#[no_mangle]
pub extern "C" fn da_shell_sun_az(shell: *mut DaShell) -> f32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.state().sun_azimuth)
        .unwrap_or(f32::NAN)
}

#[no_mangle]
pub extern "C" fn da_shell_daylight(shell: *mut DaShell) -> f32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.state().daylight)
        .unwrap_or(f32::NAN)
}

/// 今天的日出（本地小数小时）；无日出（极昼）返回 -1。
#[no_mangle]
pub extern "C" fn da_shell_sunrise(shell: *mut DaShell) -> f32 {
    unsafe { shell.as_ref() }
        .and_then(|s| s.core.sun_times_today().0)
        .unwrap_or(-1.0)
}

/// 今天的日落（本地小数小时）；无日落（极昼）返回 -1。
#[no_mangle]
pub extern "C" fn da_shell_sunset(shell: *mut DaShell) -> f32 {
    unsafe { shell.as_ref() }
        .and_then(|s| s.core.sun_times_today().1)
        .unwrap_or(-1.0)
}

#[no_mangle]
pub extern "C" fn da_shell_set_rain(shell: *mut DaShell, intensity: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell
            .core
            .lock_weather(Some((PrecipKind::Rain, intensity.clamp(0.0, 1.0))));
    }
}

/// 调试 / 预览：锁定降雪（0–1）。
#[no_mangle]
pub extern "C" fn da_shell_set_snow(shell: *mut DaShell, intensity: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell
            .core
            .lock_weather(Some((PrecipKind::Snow, intensity.clamp(0.0, 1.0))));
    }
}

/// 调试 / 预览：锁定雷雨（0–1），shader 里出折线闪电 + 闪白。
#[no_mangle]
pub extern "C" fn da_shell_set_thunder(shell: *mut DaShell, intensity: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell
            .core
            .lock_weather(Some((PrecipKind::Thunder, intensity.clamp(0.0, 1.0))));
    }
}

/// 真实天气：WMO 4677 天气码 + 10 米风速（km/h）→ 球内特效。
/// 壳在天气刷新后调用；`code == u32::MAX` 表示当前拿不到数据（清空）。
#[no_mangle]
pub extern "C" fn da_shell_set_weather_code(shell: *mut DaShell, code: u32, wind_kmh: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if code == u32::MAX {
            shell.core.clear_weather();
        } else {
            shell.core.set_weather_code(code, wind_kmh);
        }
    }
}

/// 调试 / 预览：锁定风速（m/s）。雨雪倾斜角度、风线密度都跟着它走。
#[no_mangle]
pub extern "C" fn da_shell_set_wind(shell: *mut DaShell, ms: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.lock_wind(Some(ms));
    }
}

#[no_mangle]
pub extern "C" fn da_shell_clear_weather(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.lock_weather(None);
    }
}

#[no_mangle]
pub extern "C" fn da_shell_set_paused(shell: *mut DaShell, paused: bool) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.set_paused(paused);
        #[cfg(feature = "audio")]
        if let Some(audio) = shell.audio.as_mut() {
            audio.set_paused(paused);
        }
    }
}

/// 省电档（ABI v15）：热节流 / 低电量时由壳置 1，shader 降云层 octave、粒子减到六成。
/// 视觉上是"云少一点毛边、雨雪稀一点"，不改场景语义。
#[no_mangle]
pub extern "C" fn da_shell_set_low_power(shell: *mut DaShell, on: bool) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.low_power = on;
    }
}

/// ---- Jamendo 音乐控制（C ABI v6）----

#[cfg(feature = "audio")]
#[repr(u32)]
enum DaMusicField {
    Id = 0,
    Name = 1,
    Artist = 2,
    Album = 3,
    Credit = 4,
    LicenseUrl = 5,
    LicenseLabel = 6,
    ShareUrl = 7,
    ImageUrl = 8,
    AudioUrl = 9,
}

#[cfg(feature = "audio")]
impl DaMusicField {
    fn from_u32(value: u32) -> Option<Self> {
        Some(match value {
            0 => Self::Id,
            1 => Self::Name,
            2 => Self::Artist,
            3 => Self::Album,
            4 => Self::Credit,
            5 => Self::LicenseUrl,
            6 => Self::LicenseLabel,
            7 => Self::ShareUrl,
            8 => Self::ImageUrl,
            9 => Self::AudioUrl,
            _ => return None,
        })
    }
}

fn write_c_string(text: &str, out: *mut c_char, cap: usize) -> i32 {
    if out.is_null() || cap < 2 {
        return -1;
    }
    let bytes = text.as_bytes();
    let n = bytes.len().min(cap - 1);
    unsafe {
        for (i, byte) in bytes[..n].iter().enumerate() {
            *out.add(i) = *byte as c_char;
        }
        *out.add(n) = 0;
    }
    0
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_play_pause(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if let Some(audio) = shell.audio.as_mut() {
            audio.play_pause();
        }
    }
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_next(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if let Some(audio) = shell.audio.as_mut() {
            audio.next_track();
        }
    }
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_prev(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if let Some(audio) = shell.audio.as_mut() {
            audio.prev_track();
        }
    }
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_stop(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if let Some(audio) = shell.audio.as_mut() {
            audio.stop_music();
        }
    }
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_set_weather_code(shell: *mut DaShell, code: u32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if let Some(audio) = shell.audio.as_mut() {
            audio.set_music_weather(code);
        }
    }
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_reload(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if let Some(audio) = shell.audio.as_mut() {
            audio.reload_music();
        }
    }
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_set_repeat_one(shell: *mut DaShell, enabled: bool) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if let Some(audio) = shell.audio.as_mut() {
            audio.set_repeat_one(enabled);
        }
    }
}

#[cfg(not(feature = "audio"))]
#[no_mangle]
pub extern "C" fn da_music_set_repeat_one(_shell: *mut DaShell, _enabled: bool) {}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_repeat_one(shell: *mut DaShell) -> bool {
    if let Some(shell) = unsafe { shell.as_ref() } {
        if let Some(audio) = shell.audio.as_ref() {
            return audio.repeat_one();
        }
    }
    false
}

#[cfg(not(feature = "audio"))]
#[no_mangle]
pub extern "C" fn da_music_repeat_one(_shell: *mut DaShell) -> bool {
    false
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_set_volume(shell: *mut DaShell, volume: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if let Some(audio) = shell.audio.as_mut() {
            audio.set_music_volume(volume);
        }
    }
}

#[cfg(not(feature = "audio"))]
#[no_mangle]
pub extern "C" fn da_music_set_volume(_shell: *mut DaShell, _volume: f32) {}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_volume(shell: *mut DaShell) -> f32 {
    if let Some(shell) = unsafe { shell.as_ref() } {
        if let Some(audio) = shell.audio.as_ref() {
            return audio.music_volume();
        }
    }
    1.0
}

#[cfg(not(feature = "audio"))]
#[no_mangle]
pub extern "C" fn da_music_volume(_shell: *mut DaShell) -> f32 {
    1.0
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_set_mood(shell: *mut DaShell, mood: u32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if let Some(audio) = shell.audio.as_mut() {
            audio.set_music_mood(mood);
        }
    }
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_state(shell: *mut DaShell) -> u32 {
    unsafe { shell.as_ref() }
        .and_then(|s| s.audio.as_ref())
        .map(|audio| audio.music_state() as u32)
        .unwrap_or(0)
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_error(shell: *mut DaShell) -> u32 {
    unsafe { shell.as_ref() }
        .and_then(|s| s.audio.as_ref())
        .map(|audio| audio.music_error() as u32)
        .unwrap_or(0)
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_playing(shell: *mut DaShell) -> bool {
    unsafe { shell.as_ref() }
        .and_then(|s| s.audio.as_ref())
        .map(|audio| audio.music_playing())
        .unwrap_or(false)
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_set_client_id(shell: *mut DaShell, client_id: *const c_char) {
    let Some(shell) = (unsafe { shell.as_mut() }) else { return };
    if client_id.is_null() {
        return;
    }
    let Ok(raw) = unsafe { CStr::from_ptr(client_id) }.to_str() else { return };
    if raw.trim().is_empty() {
        return;
    }
    if let Some(audio) = shell.audio.as_mut() {
        audio.set_music_client_id(raw.trim());
    }
}

#[cfg(not(feature = "audio"))]
#[no_mangle]
pub extern "C" fn da_music_set_client_id(_shell: *mut DaShell, _client_id: *const c_char) {}

/// 高清音质开关：1 = 192kbps，0 = 96kbps。下一首曲目生效。
#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_set_hifi(shell: *mut DaShell, on: c_int) {
    let Some(shell) = (unsafe { shell.as_mut() }) else { return };
    if let Some(audio) = shell.audio.as_mut() {
        audio.set_music_hifi(on != 0);
    }
}

#[cfg(not(feature = "audio"))]
#[no_mangle]
pub extern "C" fn da_music_set_hifi(_shell: *mut DaShell, _on: c_int) {}

/// 音乐缓存占用字节数（设置页展示用）。
#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_cache_bytes(shell: *mut DaShell) -> u64 {
    unsafe { shell.as_ref() }
        .and_then(|s| s.audio.as_ref())
        .map(|audio| audio.music_cache_bytes())
        .unwrap_or(0)
}

#[cfg(not(feature = "audio"))]
#[no_mangle]
pub extern "C" fn da_music_cache_bytes(_shell: *mut DaShell) -> u64 {
    0
}

/// 清空已下载曲目缓存，返回释放的字节数。
#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_clear_cache(shell: *mut DaShell) -> u64 {
    unsafe { shell.as_mut() }
        .and_then(|s| s.audio.as_mut())
        .map(|audio| audio.clear_music_cache())
        .unwrap_or(0)
}

#[cfg(not(feature = "audio"))]
#[no_mangle]
pub extern "C" fn da_music_clear_cache(_shell: *mut DaShell) -> u64 {
    0
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_has_client_id(shell: *mut DaShell) -> bool {
    unsafe { shell.as_ref() }
        .and_then(|s| s.audio.as_ref())
        .map(|audio| audio.has_client_id())
        .unwrap_or(false)
}

#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_track_duration(shell: *mut DaShell) -> u32 {
    unsafe { shell.as_ref() }
        .and_then(|s| s.audio.as_ref())
        .and_then(|audio| audio.current_track())
        .map(|track| track.duration_secs)
        .unwrap_or(0)
}

/// 当前曲目播放位置（秒）；无曲目时为 0。
#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_position(shell: *mut DaShell) -> f32 {
    unsafe { shell.as_ref() }
        .and_then(|s| s.audio.as_ref())
        .map(|audio| audio.music_position())
        .unwrap_or(0.0)
}

#[cfg(not(feature = "audio"))]
#[no_mangle]
pub extern "C" fn da_music_position(_shell: *mut DaShell) -> f32 {
    0.0
}

/// 曲目 UTF-8 字段写入 `out`（含结尾 0）。字段编号见 da_ffi.h，成功返回 0。
#[cfg(feature = "audio")]
#[no_mangle]
pub extern "C" fn da_music_track_string(
    shell: *mut DaShell,
    field: u32,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_ref() }) else {
        return -1;
    };
    let Some(audio) = shell.audio.as_ref() else {
        return -1;
    };
    let Some(track) = audio.current_track() else {
        return -1;
    };
    let Some(field) = DaMusicField::from_u32(field) else {
        return -1;
    };

    let credit: String;
    let text: &str = match field {
        DaMusicField::Id => &track.id,
        DaMusicField::Name => &track.name,
        DaMusicField::Artist => &track.artist_name,
        DaMusicField::Album => &track.album_name,
        DaMusicField::Credit => {
            credit = track.credit();
            &credit
        }
        DaMusicField::LicenseUrl => &track.license_url,
        DaMusicField::LicenseLabel => track.license_label(),
        DaMusicField::ShareUrl => &track.share_url,
        DaMusicField::ImageUrl => &track.image_url,
        DaMusicField::AudioUrl => &track.audio_url,
    };
    write_c_string(text, out, cap)
}

/// 鼠标进入/离开球体：core 内部按 90ms 时间常数过渡，壳只需给出布尔值。
/// ---- 宠物（C ABI v7）----
///
/// 分工：core 只管状态机与姿态；窗口创建、命中轮询、坐标换算、菜单都在壳里。
/// 坐标约定：`q` 是球内归一化（[-1,1]，y 向上）；`x/y` 是 AppKit 全局 pt（左下原点）。

/// 建宠物画布。`w/h` 是像素尺寸，`backing` 是 pt→px 倍率（宠物窗固定 96pt）。
#[no_mangle]
pub extern "C" fn da_pet_view_new(
    shell: *mut DaShell,
    layer: *mut c_void,
    width: u32,
    height: u32,
    backing: f32,
) -> *mut DaView {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return std::ptr::null_mut();
    };
    let backing = if backing.is_finite() && backing > 0.0 {
        backing.clamp(1.0, 3.0)
    } else {
        1.0
    };
    match DaView::new(
        &shell._instance,
        &shell.adapter,
        &shell.device,
        &shell.queue,
        ViewKind::Pet,
        layer,
        width,
        height,
        backing,
    ) {
        Ok(view) => Box::into_raw(Box::new(view)),
        Err(err) => {
            eprintln!("da_pet_view_new 失败: {err:#}");
            std::ptr::null_mut()
        }
    }
}

/// 画一帧宠物窗。0 成功 / 1 lost（已自动重配）/ 2 其他。
#[no_mangle]
pub extern "C" fn da_pet_view_render(shell: *mut DaShell, view: *mut DaView) -> i32 {
    let (Some(shell), Some(view)) = (unsafe { shell.as_mut() }, unsafe { view.as_mut() }) else {
        return -1;
    };
    let backing = view.backing;
    let (w, h) = view.size_px;
    let pose = shell.core.pet().pose_window(
        (w as f32 / backing, h as f32 / backing),
        backing,
        view.ss as f32,
    );
    let DaShell { device, queue, .. } = shell;
    view.render_pet(device, queue, &pose, Some(&mut shell.pet3d))
}

#[no_mangle]
pub extern "C" fn da_pet_view_resize(
    shell: *mut DaShell,
    view: *mut DaView,
    width: u32,
    height: u32,
) {
    let (Some(shell), Some(view)) = (unsafe { shell.as_mut() }, unsafe { view.as_mut() }) else {
        return;
    };
    let DaShell { device, .. } = shell;
    view.resize(device, width, height);
}

/// 释放宠物画布。**必须先于面板/layer 释放**，否则 wgpu 会拿到悬垂 layer。
#[no_mangle]
pub extern "C" fn da_pet_view_free(view: *mut DaView) {
    if !view.is_null() {
        // Safety: 指针来自 da_pet_view_new 的 Box::into_raw，且只释放一次。
        drop(unsafe { Box::from_raw(view) });
    }
}

/// 球内命中：1 = 在动物身上。
#[no_mangle]
pub extern "C" fn da_pet_ball_hit(shell: *mut DaShell, qx: f32, qy: f32) -> i32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.pet().hit_ball(qx, qy) as i32)
        .unwrap_or(0)
}

/// 桌面命中（屏幕全局 pt）：1 = 在动物身上。
#[no_mangle]
pub extern "C" fn da_pet_hit(shell: *mut DaShell, x: f32, y: f32) -> i32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.pet().hit_desk(x, y) as i32)
        .unwrap_or(0)
}

/// 球内开始拖动物：1 = 吃下这次手势（壳不应再拖窗口）。
#[no_mangle]
pub extern "C" fn da_pet_ball_begin_drag(shell: *mut DaShell, qx: f32, qy: f32) -> i32 {
    unsafe { shell.as_mut() }
        .map(|s| s.core.pet_mut().begin_ball_drag(qx, qy) as i32)
        .unwrap_or(0)
}

/// 球内拖动中：返回 1 表示已越过出球阈值，壳该调 `da_pet_detach`。
#[no_mangle]
pub extern "C" fn da_pet_drag_ball(shell: *mut DaShell, qx: f32, qy: f32) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return 0;
    };
    let pet = shell.core.pet_mut();
    pet.drag_ball(qx, qy);
    pet.should_detach() as i32
}

/// 交接出球：`x/y` 是脚底锚点的屏幕 pt。之后 `da_pet_view_new` 由壳按需调用。
#[no_mangle]
pub extern "C" fn da_pet_detach(shell: *mut DaShell, x: f32, y: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().detach_to((x, y));
    }
}

/// 拖出后指针仍在动（手势还归球窗）：更新桌面位置。1 = 已进入桌面段。
#[no_mangle]
pub extern "C" fn da_pet_follow(shell: *mut DaShell, x: f32, y: f32) -> i32 {
    unsafe { shell.as_mut() }
        .map(|s| s.core.pet_mut().follow_desk(x, y) as i32)
        .unwrap_or(0)
}

/// 球内拖着但没越阈值就松手：回滚。
#[no_mangle]
pub extern "C" fn da_pet_cancel_drag(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().cancel_ball_drag();
    }
}

/// 桌面拖动开始：1 = 吃下。
#[no_mangle]
pub extern "C" fn da_pet_begin_drag(shell: *mut DaShell, x: f32, y: f32) -> i32 {
    unsafe { shell.as_mut() }
        .map(|s| s.core.pet_mut().begin_desk_drag(x, y) as i32)
        .unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn da_pet_drag(shell: *mut DaShell, x: f32, y: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().drag_desk(x, y);
        shell.core.pet_mut().follow_desk(x, y);
    }
}

#[no_mangle]
pub extern "C" fn da_pet_end_drag(shell: *mut DaShell, x: f32, y: f32, canceled: i32) {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return;
    };
    if canceled != 0 {
        if shell.stage {
            shell.core.pet_mut().end_stage_drag();
        } else {
            shell.core.pet_mut().follow_desk(x, y);
        }
        return;
    }
    if shell.stage {
        shell.core.pet_mut().end_stage_drag();
    } else {
        shell.core.pet_mut().end_desk_drag(x, y);
    }
}

#[no_mangle]
pub extern "C" fn da_pet_click(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().click();
    }
}

/// 指针进入 / 离开宠物（壳每帧按 `da_pet_hit` 的结果上报，只在变化时调用）。
/// 点一下舞台/桌面上的宠物：触发一个随机动作。
#[no_mangle]
pub extern "C" fn da_pet_poke(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().poke();
    }
}

#[no_mangle]
pub extern "C" fn da_pet_hover(shell: *mut DaShell, on: i32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().set_hover(on != 0);
    }
}

#[no_mangle]
pub extern "C" fn da_pet_go_home(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().go_home();
    }
}

#[no_mangle]
pub extern "C" fn da_pet_hide(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().hide();
    }
}

/// 取消「藏起来」，让宠物按正常节奏回到场（性能优先模式关掉时用）。
#[no_mangle]
pub extern "C" fn da_pet_show(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().cancel_hide();
    }
}

/// 右键「换一只」。
#[no_mangle]
pub extern "C" fn da_pet_cycle_kind(shell: *mut DaShell) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().cycle_kind();
    }
}

/// 桌面宠物 bbox（屏幕 pt，`x y w h`）；不可见时返回 0。
#[no_mangle]
pub unsafe extern "C" fn da_pet_bbox(shell: *mut DaShell, out: *mut f32) -> i32 {
    if out.is_null() {
        return 0;
    }
    let Some(shell) = (unsafe { shell.as_ref() }) else {
        return 0;
    };
    let b = shell.core.pet().bbox();
    unsafe {
        *out.add(0) = b.x;
        *out.add(1) = b.y;
        *out.add(2) = b.w;
        *out.add(3) = b.h;
    }
    (b.w > 0.0) as i32
}

/// 脚底锚点的屏幕 pt（宠窗摆位用）。
#[no_mangle]
pub unsafe extern "C" fn da_pet_pos(shell: *mut DaShell, out: *mut f32) -> i32 {
    if out.is_null() {
        return 0;
    }
    let Some(shell) = (unsafe { shell.as_ref() }) else {
        return 0;
    };
    let p = shell.core.pet().desk_pos();
    unsafe {
        *out.add(0) = p.0;
        *out.add(1) = p.1;
    }
    1
}

/// 壳每帧告知球心与半径（屏幕 pt）：吸附回家、漫游目标都靠它。
#[no_mangle]
pub extern "C" fn da_pet_set_ball(shell: *mut DaShell, cx: f32, cy: f32, radius: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        if cx.is_finite() && cy.is_finite() && radius.is_finite() && radius > 1.0 {
            shell.core.pet_mut().set_ball((cx, cy), radius);
        }
    }
}

/// 壳告知屏幕尺寸（pt）：漫游终点是"球反方向的屏幕底角"，需要知道屏幕多大。
#[no_mangle]
pub extern "C" fn da_pet_set_screen(shell: *mut DaShell, w: f32, h: f32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().set_screen(w, h);
    }
}

/// 球的左右偏好：`from_right != 0` 表示球在屏幕右半边，动物从右边入场向左走。
/// 传 0 之外的负值（-1）表示回到随机。
#[no_mangle]
pub unsafe extern "C" fn da_pet_set_side(shell: *mut DaShell, from_right: i32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        let pref = match from_right {
            0 => Some(false),
            1 => Some(true),
            _ => None,
        };
        shell.core.pet_mut().set_side_pref(pref);
    }
}

/// 窗口候选（每窗口 `x y w h`，屏幕 pt，左下原点），n ≤ 64。
#[no_mangle]
pub unsafe extern "C" fn da_pet_set_candidates(shell: *mut DaShell, xywh: *const f32, n: u32) {
    if xywh.is_null() || n == 0 {
        if let Some(shell) = unsafe { shell.as_mut() } {
            shell.core.pet_mut().set_candidates(&[]);
        }
        return;
    }
    let n = (n as usize).min(64);
    let raw = unsafe { std::slice::from_raw_parts(xywh, n * 4) };
    let list: Vec<da_app::Rect> = raw
        .chunks_exact(4)
        .filter(|c| c.iter().all(|v| v.is_finite()))
        .map(|c| da_app::Rect::new(c[0], c[1], c[2], c[3]))
        .collect();
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().set_candidates(&list);
    }
}

#[no_mangle]
pub extern "C" fn da_pet_set_scale(shell: *mut DaShell, px: u32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().set_scale_pt(px as f32);
    }
}

#[no_mangle]
pub extern "C" fn da_pet_set_enabled(shell: *mut DaShell, on: i32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().set_enabled(on != 0);
    }
}

#[no_mangle]
pub extern "C" fn da_pet_enabled(shell: *mut DaShell) -> i32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.pet().enabled() as i32)
        .unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn da_pet_set_paused(shell: *mut DaShell, paused: i32) {
    if let Some(shell) = unsafe { shell.as_mut() } {
        shell.core.pet_mut().set_paused(paused != 0);
    }
}

/// 当前状态编号（见 `PetState::code`），壳据此决定宠窗显隐。
#[no_mangle]
pub extern "C" fn da_pet_state(shell: *mut DaShell) -> u32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.pet().state().code())
        .unwrap_or(0)
}

/// 当前动物编号（0 鹿 … 5 猫）。
#[no_mangle]
pub extern "C" fn da_pet_kind(shell: *mut DaShell) -> u32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.pet().kind().index())
        .unwrap_or(0)
}

/// 这一帧需不需要画宠物窗（静止停帧）。
#[no_mangle]
pub extern "C" fn da_pet_need_frame(shell: *mut DaShell) -> i32 {
    unsafe { shell.as_ref() }
        .map(|s| s.core.pet().wants_frame() as i32)
        .unwrap_or(0)
}

// ---- 文件传输（C ABI v8）----
//
// UI 只读 JSON 快照，避免为每个字段加 C 结构体；命令仍是窄接口。
// 所有字符串均为 UTF-8、以 NUL 结尾；快照容量建议 64 KiB。

unsafe fn ffi_str<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        None
    } else {
        unsafe { CStr::from_ptr(p) }.to_str().ok()
    }
}

/// 幂等启动 UDP 发现 + TCP 接收。0 成功，-1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_start(shell: *mut DaShell) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    match shell.core.start_transfer() {
        Ok(()) => 0,
        Err(e) => {
            log::warn!("da_transfer_start failed: {e}");
            -1
        }
    }
}

/// 修改本机对外广播的设备名。0 成功，-1 参数错误。
#[no_mangle]
pub extern "C" fn da_transfer_set_name(shell: *mut DaShell, name: *const c_char) -> i32 {
    let (Some(shell), Some(name)) = (unsafe { shell.as_mut() }, unsafe { ffi_str(name) }) else {
        return -1;
    };
    if name.trim().is_empty() {
        return -1;
    }
    shell.core.set_transfer_name(name);
    0
}

/// 当前设备 / 任务 / 通知的 JSON 快照。0 成功，-1 参数错误。
#[no_mangle]
pub extern "C" fn da_transfer_snapshot(
    shell: *mut DaShell,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let snap = shell.core.transfer_snapshot();
    let json = serde_json::to_string(&snap).unwrap_or_else(|e| {
        format!(
            "{{\"error\":\"snapshot encode failed: {}\"}}",
            e.to_string().replace('"', "'")
        )
    });
    write_c_string(&json, out, cap)
}

/// 最近一次发送失败的原文，供界面显示具体原因（读不了、口令不对…）。
/// 只给 `da_transfer_send*` 用：它们只返回 i32，光看 -1 没法告诉用户为什么失败。
pub(crate) static TRANSFER_LAST_ERR: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

pub(crate) fn set_last_transfer_err(msg: Option<String>) {
    if let Ok(mut g) = TRANSFER_LAST_ERR.lock() {
        *g = msg;
    }
}

/// 取最近一次发送失败的原因。没有失败时写空串。
#[no_mangle]
pub extern "C" fn da_transfer_last_error(out: *mut c_char, cap: usize) -> i32 {
    let msg = TRANSFER_LAST_ERR
        .lock()
        .ok()
        .and_then(|g| g.clone())
        .unwrap_or_default();
    write_c_string(&msg, out, cap)
}

/// 入队发送。`peer_id_hex` 来自快照；`code` 是对方屏幕上的 4 位口令。
#[no_mangle]
pub extern "C" fn da_transfer_send(
    shell: *mut DaShell,
    peer_id_hex: *const c_char,
    path: *const c_char,
    code: *const c_char,
    note: *const c_char,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let (Some(peer), Some(path), Some(code)) = (
        unsafe { ffi_str(peer_id_hex) },
        unsafe { ffi_str(path) },
        unsafe { ffi_str(code) },
    ) else {
        return -1;
    };
    let note = unsafe { ffi_str(note) }
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    match shell
        .core
        .transfer_send(peer, std::path::Path::new(path), code, note)
    {
        Ok(_) => {
            set_last_transfer_err(None);
            0
        }
        Err(e) => {
            log::warn!("da_transfer_send failed: {e}");
            set_last_transfer_err(Some(format!("{e:#}")));
            -1
        }
    }
}

/// 入队一条纯文本消息。`peer_id_hex` 来自快照；`code` 是对方 4 位口令。
#[no_mangle]
pub extern "C" fn da_transfer_send_text(
    shell: *mut DaShell,
    peer_id_hex: *const c_char,
    text: *const c_char,
    code: *const c_char,
    note: *const c_char,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let (Some(peer), Some(text), Some(code)) = (
        unsafe { ffi_str(peer_id_hex) },
        unsafe { ffi_str(text) },
        unsafe { ffi_str(code) },
    ) else {
        return -1;
    };
    let note = unsafe { ffi_str(note) }
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    match shell.core.transfer_send_text(peer, text, code, note) {
        Ok(_) => {
            set_last_transfer_err(None);
            0
        }
        Err(e) => {
            log::warn!("da_transfer_send_text failed: {e}");
            set_last_transfer_err(Some(format!("{e:#}")));
            -1
        }
    }
}

/// 外部文件入库：复制进接收目录，变成一条「已收到」的消息。0 成功，-1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_ingest_file(
    shell: *mut DaShell,
    path: *const c_char,
    note: *const c_char,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(path) = (unsafe { ffi_str(path) }) else {
        return -1;
    };
    let note = unsafe { ffi_str(note) }
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    match shell
        .core
        .transfer_ingest_file(std::path::Path::new(path), note)
    {
        Ok(_) => 0,
        Err(e) => {
            log::warn!("da_transfer_ingest_file failed: {e}");
            -1
        }
    }
}

/// 换一个 4 位口令，返回数字（1..10000）；0 表示失败。
#[no_mangle]
pub extern "C" fn da_transfer_refresh_code(shell: *mut DaShell) -> u32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return 0;
    };
    match shell.core.transfer_refresh_code() {
        Ok(code) => code.parse::<u32>().map(|n| n.max(1)).unwrap_or(1),
        Err(_) => 0,
    }
}

/// 用口令验证并添加设备：0 成功 / 1 口令错误 / 2 连接失败 / -1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_verify_peer(
    shell: *mut DaShell,
    peer_id_hex: *const c_char,
    code: *const c_char,
    group: *const c_char,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let (Some(peer), Some(code)) = (
        unsafe { ffi_str(peer_id_hex) },
        unsafe { ffi_str(code) },
    ) else {
        return -1;
    };
    let group = unsafe { ffi_str(group) }
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "未分组".to_string());
    match shell.core.transfer_verify_peer(peer, code, &group) {
        Ok(true) => 0,
        Ok(false) => 1,
        Err(e) => {
            let msg = e.to_string();
            log::warn!("da_transfer_verify_peer failed: {msg}");
            if msg.contains("口令") || msg.contains("拒绝") {
                1
            } else {
                2
            }
        }
    }
}

/// 立即广播一次在线心跳。0 成功 / -1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_announce(shell: *mut DaShell) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    if let Err(e) = shell.core.start_transfer() {
        log::warn!("da_transfer_announce failed to start transfer: {e}");
        return -1;
    }
    shell.core.transfer_announce();
    0
}

#[no_mangle]
pub extern "C" fn da_transfer_cancel(shell: *mut DaShell, job_id_hex: *const c_char) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(job) = (unsafe { ffi_str(job_id_hex) }) else {
        return -1;
    };
    shell.core.transfer_cancel(job);
    0
}

/// 删除一条消息（连同接收目录里的文件）。0 成功 / -1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_delete_job(shell: *mut DaShell, job_id_hex: *const c_char) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(job) = (unsafe { ffi_str(job_id_hex) }) else {
        return -1;
    };
    if shell.core.transfer_delete_job(job) {
        0
    } else {
        -1
    }
}

/// 重发一条失败的消息（沿用这条记录，不新增）。0 成功 / -1 失败（原因见 da_transfer_last_error）。
#[no_mangle]
pub extern "C" fn da_transfer_retry(shell: *mut DaShell, job_id_hex: *const c_char) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(job) = (unsafe { ffi_str(job_id_hex) }) else {
        return -1;
    };
    match shell.core.transfer_retry(job) {
        Ok(_) => {
            set_last_transfer_err(None);
            0
        }
        Err(e) => {
            log::warn!("da_transfer_retry failed: {e}");
            set_last_transfer_err(Some(format!("{e:#}")));
            -1
        }
    }
}

/// 「删除文件」：只删这一条的文件（文件列表里隐藏，聊天里显示「文件已删除」），
/// 消息记录保留。0 成功 / -1 失败。
#[no_mangle]
pub extern "C" fn da_transfer_clear_job_file(shell: *mut DaShell, job_id_hex: *const c_char) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(job) = (unsafe { ffi_str(job_id_hex) }) else {
        return -1;
    };
    if shell.core.transfer_clear_job_file(job) {
        0
    } else {
        -1
    }
}

/// 从「我的设备」移除；附近仍会发现，重新添加需再输口令。0 成功 / -1 参数错。
#[no_mangle]
pub extern "C" fn da_transfer_forget_peer(shell: *mut DaShell, peer_id_hex: *const c_char) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { ffi_str(peer_id_hex) }) else {
        return -1;
    };
    shell.core.transfer_forget_peer(peer);
    0
}

/// 改设备分组：0 成功 / -1 参数错或设备没配对。空字符串 = 移回「未分组」。
#[no_mangle]
pub extern "C" fn da_transfer_set_peer_group(
    shell: *mut DaShell,
    peer_id_hex: *const c_char,
    group: *const c_char,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { ffi_str(peer_id_hex) }) else {
        return -1;
    };
    let group = unsafe { ffi_str(group) }.unwrap_or("");
    match shell.core.transfer_set_peer_group(peer, group) {
        Ok(()) => 0,
        Err(e) => {
            log::warn!("改分组失败: {e}");
            -1
        }
    }
}

/// 改设备备注：0 成功 / -1 参数错或设备没配对。空字符串 = 清掉备注。
#[no_mangle]
pub extern "C" fn da_transfer_set_peer_note(
    shell: *mut DaShell,
    peer_id_hex: *const c_char,
    note: *const c_char,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(peer) = (unsafe { ffi_str(peer_id_hex) }) else {
        return -1;
    };
    let note = unsafe { ffi_str(note) }.unwrap_or("");
    match shell.core.transfer_set_peer_note(peer, note) {
        Ok(()) => 0,
        Err(e) => {
            log::warn!("改备注失败: {e}");
            -1
        }
    }
}

/// 清掉已完成/失败/取消的任务，进行中的保留。
#[no_mangle]
pub extern "C" fn da_transfer_clear_finished(shell: *mut DaShell) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    shell.core.transfer_clear_finished();
    0
}

/// 收藏 / 取消收藏单条消息。`favorite` 非 0 即收藏。
#[no_mangle]
pub extern "C" fn da_transfer_set_favorite(
    shell: *mut DaShell,
    job_id_hex: *const c_char,
    favorite: i32,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(job) = (unsafe { ffi_str(job_id_hex) }) else {
        return -1;
    };
    if shell.core.transfer_set_favorite(job, favorite != 0) {
        0
    } else {
        -2
    }
}

/// 改消息保留天数（0 = 永久保留）。
#[no_mangle]
pub extern "C" fn da_transfer_set_retention(shell: *mut DaShell, days: u32) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    shell.core.transfer_set_retention(days);
    0
}

unsafe fn str_arg<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    std::ffi::CStr::from_ptr(p).to_str().ok()
}

/// 设置设备 id（由本机身份公钥派生，32 位十六进制）。须在传输服务启动前调用。
/// 0 成功，-1 参数或格式错。
#[no_mangle]
pub extern "C" fn da_shell_set_device_id(shell: *mut DaShell, id: *const c_char) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(id) = (unsafe { str_arg(id) }) else {
        return -1;
    };
    shell.core.set_transfer_device_id(id)
}

/// 本机设备 id（hex）。
#[no_mangle]
pub extern "C" fn da_shell_self_id(shell: *mut DaShell, out: *mut c_char, cap: usize) -> i32 {
    if shell.is_null() {
        return -1;
    }
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(service) = shell.core.transfer() else {
        return -1;
    };
    let id = service.id();
    let bytes = id.as_bytes();
    if out.is_null() || cap < bytes.len() + 1 {
        return -1;
    }
    unsafe {
        for (i, b) in bytes.iter().enumerate() {
            *out.add(i) = *b as c_char;
        }
        *out.add(bytes.len()) = 0;
    }
    0
}

/// 注入一条入站直连通道（AWDL / MultipeerConnectivity）。0 成功，-1 参数错。
#[no_mangle]
pub extern "C" fn da_shell_serve_direct(
    shell: *mut DaShell,
    stream: *mut c_void,
    read_fn: crate::direct::DaDirectReadFn,
    write_fn: crate::direct::DaDirectWriteFn,
    close_fn: crate::direct::DaDirectCloseFn,
    free_fn: crate::direct::DaDirectFreeFn,
) -> i32 {
    if shell.is_null() || stream.is_null() {
        return -1;
    }
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(service) = shell.core.transfer() else {
        return -1;
    };
    crate::direct::serve(service, stream, read_fn, write_fn, close_fn, free_fn);
    0
}

/// 装上出站工厂：发给某台设备时先经直连开通道，失败自动回落 TCP。
#[no_mangle]
pub extern "C" fn da_shell_set_direct_connector(
    shell: *mut DaShell,
    ctx: *mut c_void,
    open_fn: crate::direct::DaDirectOpenFn,
    read_fn: crate::direct::DaDirectReadFn,
    write_fn: crate::direct::DaDirectWriteFn,
    close_fn: crate::direct::DaDirectCloseFn,
    free_fn: crate::direct::DaDirectFreeFn,
) -> i32 {
    if shell.is_null() {
        return -1;
    }
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(service) = shell.core.transfer() else {
        return -1;
    };
    crate::direct::connect_via(service, ctx, open_fn, read_fn, write_fn, close_fn, free_fn);
    0
}

/// 直连扫到的设备先登记，它才会出现在设备列表里。
#[no_mangle]
pub extern "C" fn da_shell_register_direct_peer(
    shell: *mut DaShell,
    id: *const c_char,
    name: *const c_char,
    platform: *const c_char,
) -> i32 {
    if shell.is_null() {
        return -1;
    }
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let str_of = |p: *const c_char| -> Option<String> {
        if p.is_null() {
            None
        } else {
            unsafe { std::ffi::CStr::from_ptr(p) }
                .to_str()
                .ok()
                .map(|s| s.to_string())
        }
    };
    let (Some(id), Some(name)) = (str_of(id), str_of(name)) else {
        return -1;
    };
    let plat = str_of(platform)
        .map(|p| da_types::Platform::from_wire(&p))
        .unwrap_or(da_types::Platform::Macos);
    let Some(service) = shell.core.transfer() else {
        return -1;
    };
    service.register_direct_peer(&id, &name, plat);
    0
}

/// 清理 N 天前的消息，返回删掉的消息条数；-1 表示 shell 无效。
/// 物理删掉的文件数通过 out 指针回传（可为空）。
#[no_mangle]
pub extern "C" fn da_transfer_prune(
    shell: *mut DaShell,
    days: u32,
    removed_files: *mut u32,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let (msgs, files) = shell.core.transfer_prune(days);
    if let Some(out) = unsafe { removed_files.as_mut() } {
        *out = files as u32;
    }
    msgs as i32
}

/// 自定义接收文件夹：创建/校验可写后热更新，并持久化到应用支持目录。
#[no_mangle]
pub extern "C" fn da_transfer_set_receive_dir(
    shell: *mut DaShell,
    path: *const c_char,
) -> i32 {
    let Some(shell) = (unsafe { shell.as_mut() }) else {
        return -1;
    };
    let Some(path) = (unsafe { ffi_str(path) }) else {
        return -1;
    };
    match shell
        .core
        .set_transfer_receive_dir(std::path::PathBuf::from(path))
    {
        Ok(()) => 0,
        Err(e) => {
            log::warn!("da_transfer_set_receive_dir failed: {e}");
            -2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn abi_version_is_current() {
        assert_eq!(da_abi_version(), 22);
    }

    #[test]
    fn null_shell_calls_are_safe() {
        let null: *mut DaShell = std::ptr::null_mut();
        da_shell_tick(null, 16);
        assert_eq!(da_shell_render(null), -1);
        da_shell_resize(null, 1, 1);
        da_shell_set_rain(null, 0.5);
        da_shell_clear_weather(null);
        da_shell_set_paused(null, true);
        da_shell_free(null);

        // 宠物导出：空指针一律 no-op / 0，绝不 panic 跨 FFI。
        assert!(da_pet_view_new(null, std::ptr::null_mut(), 96, 96, 2.0).is_null());
        assert_eq!(da_pet_view_render(null, std::ptr::null_mut()), -1);
        da_pet_view_resize(null, std::ptr::null_mut(), 1, 1);
        da_pet_view_free(std::ptr::null_mut());
        assert_eq!(da_pet_ball_hit(null, 0.0, 0.0), 0);
        assert_eq!(da_pet_hit(null, 0.0, 0.0), 0);
        assert_eq!(da_pet_ball_begin_drag(null, 0.0, 0.0), 0);
        assert_eq!(da_pet_drag_ball(null, 0.0, 0.0), 0);
        da_pet_detach(null, 0.0, 0.0);
        assert_eq!(da_pet_follow(null, 0.0, 0.0), 0);
        da_pet_cancel_drag(null);
        assert_eq!(da_pet_begin_drag(null, 0.0, 0.0), 0);
        da_pet_drag(null, 0.0, 0.0);
        da_pet_end_drag(null, 0.0, 0.0, 0);
        da_pet_click(null);
        da_pet_go_home(null);
        da_pet_hide(null);
        da_pet_show(null);
        da_pet_cycle_kind(null);
        da_pet_set_ball(null, 0.0, 0.0, 0.0);
        unsafe { da_pet_set_side(null, 1) };
        unsafe { da_pet_set_candidates(null, std::ptr::null(), 0) };
        da_pet_set_scale(null, 64);
        da_pet_set_enabled(null, 1);
        assert_eq!(da_pet_enabled(null), 0);
        da_pet_set_paused(null, 1);
        assert_eq!(da_pet_state(null), 0);
        assert_eq!(da_pet_kind(null), 0);
        assert_eq!(da_pet_need_frame(null), 0);

        assert_eq!(da_transfer_start(null), -1);
        let mut buf = [0 as c_char; 8];
        assert_eq!(da_transfer_snapshot(null, buf.as_mut_ptr(), buf.len()), -1);
        assert_eq!(da_transfer_send(null, std::ptr::null(), std::ptr::null(), std::ptr::null(), std::ptr::null()), -1);
        assert_eq!(da_transfer_send_text(null, std::ptr::null(), std::ptr::null(), std::ptr::null(), std::ptr::null()), -1);
        assert_eq!(da_transfer_ingest_file(null, std::ptr::null(), std::ptr::null()), -1);
        assert_eq!(da_transfer_refresh_code(null), 0);
        assert_eq!(da_transfer_verify_peer(null, std::ptr::null(), std::ptr::null(), std::ptr::null()), -1);
        assert_eq!(da_transfer_announce(null), -1);
        assert_eq!(da_transfer_cancel(null, std::ptr::null()), -1);
        assert_eq!(da_transfer_delete_job(null, std::ptr::null()), -1);
        assert_eq!(da_transfer_forget_peer(null, std::ptr::null()), -1);
        assert_eq!(da_transfer_clear_finished(null), -1);
        assert_eq!(da_transfer_set_receive_dir(null, std::ptr::null()), -1);
        assert_eq!(da_transfer_set_favorite(null, std::ptr::null(), 1), -1);
        assert_eq!(da_transfer_set_retention(null, 90), -1);
        assert_eq!(da_transfer_prune(null, 30, std::ptr::null_mut()), -1);

        #[cfg(feature = "audio")]
        {
            let mut buf = [0 as c_char; 16];
            da_music_play_pause(null);
            da_music_next(null);
            da_music_prev(null);
            da_music_stop(null);
            assert_eq!(da_music_state(null), 0);
            assert_eq!(da_music_error(null), 0);
            assert!(!da_music_playing(null));
            assert!(!da_music_has_client_id(null));
            assert_eq!(da_music_track_duration(null), 0);
            assert_eq!(
                da_music_track_string(null, 0, buf.as_mut_ptr(), buf.len()),
                -1
            );
        }
    }
}

// ---------------------------------------------------------------- 共享台账
//
// macOS 壳走的是 `DaShell`，函数体与 iOS 的 `da_ledger_*` 一一对应：
// 两边都只是把 `Core` 的台账方法包成「传字符串、回 JSON」。

fn ledger_arg<'a>(p: *const c_char) -> &'a str {
    if p.is_null() {
        ""
    } else {
        unsafe { CStr::from_ptr(p) }.to_str().unwrap_or("")
    }
}

fn ledger_out(text: &str, out: *mut c_char, cap: usize) -> i32 {
    if out.is_null() || cap < 2 {
        return -1;
    }
    let bytes = text.as_bytes();
    let need = bytes.len() + 1;
    if cap < need {
        // 同 `ledger::write_out`：不够就说需要多少，不写半截 JSON。
        return need.min(i32::MAX as usize) as i32;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, bytes.len());
        *out.add(bytes.len()) = 0;
    }
    0
}
/// 台账列表 + 回收站。返回 JSON。
#[no_mangle]
pub extern "C" fn da_shell_ledger_list(
    session: *mut DaShell,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    ledger_out(&session.core.ledger_list_json(), out, cap)
}

/// 一本台账的完整视图。返回 JSON。
#[no_mangle]
pub extern "C" fn da_shell_ledger_detail(
    session: *mut DaShell,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    ledger_out(
        &session.core.ledger_detail_json(unsafe { ledger_arg(ledger_id) }),
        out,
        cap,
    )
}

/// 分享弹层的设备列表（全部连接过的设备，带在线标记）。返回 JSON。
#[no_mangle]
pub extern "C" fn da_shell_ledger_peers(
    session: *mut DaShell,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    ledger_out(
        &session.core.ledger_peers_json(unsafe { ledger_arg(ledger_id) }),
        out,
        cap,
    )
}

#[no_mangle]
pub extern "C" fn da_shell_ledger_create(
    session: *mut DaShell,
    title: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    ledger_out(&session.core.ledger_create(unsafe { ledger_arg(title) }), out, cap)
}

#[no_mangle]
pub extern "C" fn da_shell_ledger_add_row(
    session: *mut DaShell,
    ledger_id: *const c_char,
    text: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session
        .core
        .ledger_add_row(unsafe { ledger_arg(ledger_id) }, unsafe { ledger_arg(text) });
    ledger_out(&json, out, cap)
}

#[no_mangle]
pub extern "C" fn da_shell_ledger_set_row(
    session: *mut DaShell,
    ledger_id: *const c_char,
    row_id: *const c_char,
    text: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session.core.ledger_set_row(
        unsafe { ledger_arg(ledger_id) },
        unsafe { ledger_arg(row_id) },
        unsafe { ledger_arg(text) },
    );
    ledger_out(&json, out, cap)
}

/// `color` 传空串取消高亮。
#[no_mangle]
pub extern "C" fn da_shell_ledger_set_row_color(
    session: *mut DaShell,
    ledger_id: *const c_char,
    row_id: *const c_char,
    color: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session.core.ledger_set_row_color(
        unsafe { ledger_arg(ledger_id) },
        unsafe { ledger_arg(row_id) },
        unsafe { ledger_arg(color) },
    );
    ledger_out(&json, out, cap)
}

#[no_mangle]
pub extern "C" fn da_shell_ledger_remove_row(
    session: *mut DaShell,
    ledger_id: *const c_char,
    row_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session
        .core
        .ledger_remove_row(unsafe { ledger_arg(ledger_id) }, unsafe { ledger_arg(row_id) });
    ledger_out(&json, out, cap)
}

#[no_mangle]
pub extern "C" fn da_shell_ledger_restore_row(
    session: *mut DaShell,
    ledger_id: *const c_char,
    row_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session
        .core
        .ledger_restore_row(unsafe { ledger_arg(ledger_id) }, unsafe { ledger_arg(row_id) });
    ledger_out(&json, out, cap)
}

/// 邀请共享。`peer_ids` 是逗号分隔的设备 id。
#[no_mangle]
pub extern "C" fn da_shell_ledger_share(
    session: *mut DaShell,
    ledger_id: *const c_char,
    peer_ids: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let ledger_id = unsafe { ledger_arg(ledger_id) }.to_string();
    let ids: Vec<String> = unsafe { ledger_arg(peer_ids) }
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    // 名字从当前网上邻居里取；取不到就用 id 顶上，不影响功能。
    let names: std::collections::HashMap<String, String> = session
        .core
        .transfer_snapshot()
        .peers
        .iter()
        .map(|p| (p.id.clone(), p.name.clone()))
        .collect();
    let name_of = |id: &str| names.get(id).cloned().unwrap_or_else(|| id.to_string());
    let json = session.core.ledger_share(&ledger_id, &ids, &name_of);
    ledger_out(&json, out, cap)
}

#[no_mangle]
pub extern "C" fn da_shell_ledger_unshare(
    session: *mut DaShell,
    ledger_id: *const c_char,
    peer_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session
        .core
        .ledger_unshare(unsafe { ledger_arg(ledger_id) }, unsafe { ledger_arg(peer_id) });
    ledger_out(&json, out, cap)
}

/// 删除台账：本机进回收站 7 天，对端物理删除。
#[no_mangle]
pub extern "C" fn da_shell_ledger_delete(
    session: *mut DaShell,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    ledger_out(
        &session.core.ledger_delete(unsafe { ledger_arg(ledger_id) }),
        out,
        cap,
    )
}

/// 从回收站捞回一本台账。
#[no_mangle]
pub extern "C" fn da_shell_ledger_restore_ledger(
    session: *mut DaShell,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    ledger_out(
        &session
            .core
            .ledger_restore_ledger(unsafe { ledger_arg(ledger_id) }),
        out,
        cap,
    )
}

/// 手动同步这一本。返回 `{"ok":bool,"peers":n}`。
#[no_mangle]
pub extern "C" fn da_shell_ledger_sync_now(
    session: *mut DaShell,
    ledger_id: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    ledger_out(&session.core.ledger_sync_now(unsafe { ledger_arg(ledger_id) }), out, cap)
}

/// 处置冲突。`choice` = `mine` / `theirs` / `both`。
#[no_mangle]
pub extern "C" fn da_shell_ledger_resolve(
    session: *mut DaShell,
    ledger_id: *const c_char,
    conflict_id: *const c_char,
    choice: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let json = session.core.ledger_resolve(
        unsafe { ledger_arg(ledger_id) },
        unsafe { ledger_arg(conflict_id) },
        unsafe { ledger_arg(choice) },
    );
    ledger_out(&json, out, cap)
}

/// 对一次表（台账页进前台时调）。返回有变化的台账 id 的 JSON 数组。
#[no_mangle]
pub extern "C" fn da_shell_ledger_tick(
    session: *mut DaShell,
    out: *mut c_char,
    cap: usize,
) -> i32 {
    let Some(session) = (unsafe { session.as_mut() }) else {
        return -1;
    };
    let touched = session.core.ledger_tick();
    match serde_json::to_string(&touched) {
        Ok(json) => ledger_out(&json, out, cap),
        Err(_) => -1,
    }
}
