//! C ABI 导出层（P0-3）。
//!
//! Swift/AppKit 壳只通过这里与 core 打交道：建一个 `DaShell`（Core + wgpu surface），
//! 每帧 `tick + render`，其余能力（天气锁定、暂停、调整尺寸）都是薄包装。
//!
//! 这层是**临时桥**：P0-5 会把同一组能力换成 uniffi 生成绑定，
//! 届时 Swift 侧只换 import，不换窗口/生命周期设计。

use std::ffi::{c_char, c_void};

use da_types::PrecipKind;

/// 壳持有的全部状态。Swift 侧只拿不透明指针。
pub struct DaShell {
    core: da_app::Core,
    /// 环境床。设备初始化失败时降级为静音，不影响窗口与渲染。
    #[cfg(feature = "audio")]
    audio: Option<da_audio::AmbientEngine>,
    _instance: wgpu::Instance,
    surface: wgpu::Surface<'static>,
    device: wgpu::Device,
    queue: wgpu::Queue,
    config: wgpu::SurfaceConfiguration,
    renderer: da_world::Renderer,
    /// 超采样上屏：250pt@1x 只有 250px，细节会闪；先画 2× 再线性缩下来。
    blitter: da_world::Blitter,
    offscreen: da_world::Offscreen,
    ss: u32,
}

impl DaShell {
    fn new(layer: *mut c_void, width: u32, height: u32) -> anyhow::Result<Self> {
        use anyhow::Context as _;

        anyhow::ensure!(!layer.is_null(), "CAMetalLayer 指针为空");
        anyhow::ensure!(width > 0 && height > 0, "尺寸非法: {width}x{height}");

        let core = da_app::Core::new().context("Core 初始化失败")?;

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

        // Safety: Swift 保证指针是活的 CAMetalLayer；wgpu 会 retain 它，
        // 且 surface 的生命周期不超过壳（壳在 AppDelegate 里持有到退出）。
        let surface: wgpu::Surface<'static> = unsafe {
            instance.create_surface_unsafe(wgpu::SurfaceTargetUnsafe::CoreAnimationLayer(layer))
        }
        .context("CAMetalLayer 创建 wgpu surface 失败")?;

        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::LowPower,
            compatible_surface: Some(&surface),
            force_fallback_adapter: false,
        }))
        .context("没有可用的 Metal adapter")?;

        let (device, queue) = pollster::block_on(adapter.request_device(
            &wgpu::DeviceDescriptor {
                label: Some("da-shell device"),
                required_features: wgpu::Features::empty(),
                required_limits: wgpu::Limits::downlevel_defaults(),
            },
            None,
        ))
        .context("请求 Metal device 失败")?;

        let caps = surface.get_capabilities(&adapter);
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
        surface.configure(&device, &config);

        let renderer = da_world::Renderer::new(&device, format);
        let blitter = da_world::Blitter::new(&device, format);
        let ss = super_sample();
        let offscreen = da_world::Offscreen::new(&device, &blitter, format, width, height, ss);

        Ok(Self {
            core,
            #[cfg(feature = "audio")]
            audio,
            _instance: instance,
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

    fn render(&mut self) -> i32 {
        self.renderer.update(&self.queue, &self.core.world());

        let frame = match self.surface.get_current_texture() {
            Ok(frame) => frame,
            Err(wgpu::SurfaceError::Lost | wgpu::SurfaceError::Outdated) => {
                self.surface.configure(&self.device, &self.config);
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
        // 1) 画到 N 倍离屏  2) 双线性缩到 CAMetalLayer
        self.renderer
            .draw(&self.device, &self.queue, &self.offscreen.view);
        self.blitter.draw(
            &self.device,
            &self.queue,
            &self.offscreen.bind_group,
            &view,
        );
        frame.present();
        0
    }

    fn resize(&mut self, width: u32, height: u32) {
        if width == 0 || height == 0 {
            return;
        }
        self.config.width = width;
        self.config.height = height;
        self.surface.configure(&self.device, &self.config);
        self.offscreen
            .ensure(&self.device, &self.blitter, width, height, self.ss);
    }
}

/// 超采样倍数：默认 2；弱机或 2× 屏上可设 `DA_SS=1` 省带宽。
fn super_sample() -> u32 {
    std::env::var("DA_SS")
        .ok()
        .and_then(|v| v.parse::<u32>().ok())
        .filter(|v| (1..=3).contains(v))
        .unwrap_or(2)
}

/// ABI 版本，Swift 侧可断言；改动函数签名时 +1。
#[no_mangle]
pub extern "C" fn da_abi_version() -> u32 {
    6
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
                    levels[0], levels[1], levels[2], levels[3],
                    levels[4], levels[5], levels[6],
                ],
                [
                    intervals[0], intervals[1], intervals[2], intervals[3],
                    intervals[4], intervals[5], intervals[6],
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
        shell.core.set_scene((scene % da_app::SCENE_COUNT as u32) as u8);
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

#[cfg(feature = "audio")]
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
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn abi_version_is_six() {
        assert_eq!(da_abi_version(), 6);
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
            assert_eq!(da_music_track_string(null, 0, buf.as_mut_ptr(), buf.len()), -1);
        }
    }
}
