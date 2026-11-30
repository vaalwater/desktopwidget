#ifndef DA_FFI_H
#define DA_FFI_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 不透明句柄：Core + wgpu surface。Swift 侧只持有指针。
typedef struct DaShell DaShell;

/// ABI 版本；函数签名变化时 +1。
uint32_t da_abi_version(void);

/// 用 Swift 传进来的 CAMetalLayer 指针创建壳。失败返回 NULL。
DaShell *da_shell_new(void *metal_layer, uint32_t width, uint32_t height);
void da_shell_free(DaShell *shell);

/// 每帧：推进 Core 时间，然后渲染一帧。
void da_shell_tick(DaShell *shell, uint32_t dt_ms);
/// 返回 0 = 成功；1 = surface 重建；2 = 其他 surface 错误；-1 = 空指针。
int32_t da_shell_render(DaShell *shell);

/// 窗口尺寸变化时调用（像素尺寸，不是 point）。
void da_shell_resize(DaShell *shell, uint32_t width, uint32_t height);

/// 钉住本地时钟（0–24 小数小时）；负数 = 跟随真实时间。
void da_shell_set_hour(DaShell *shell, float hour);

void da_shell_set_rain(DaShell *shell, float intensity);
void da_shell_clear_weather(DaShell *shell);
void da_shell_set_paused(DaShell *shell, bool paused);
/// 景色：0 山地湖 1 沙漠 2 海洋 3 小岛 4 乡村 5 城市。
void da_shell_set_scene(DaShell *shell, uint32_t scene);

/* 背景音效：音量滑杆（0 = 关闭）与 雨/风/水 开关（bit0 雨、bit1 风、bit2 水）。 */
void da_shell_set_ambience_volume(DaShell *shell, float volume);
float da_shell_ambience_volume(DaShell *shell);
void da_shell_set_weather(DaShell *shell, uint32_t mask);
uint32_t da_shell_weather(DaShell *shell);
/* 七路天气床（雨/风/水/雷/虫/浪/鸟）每路档位（0 / 0.35 / 0.65 / 1.0）与循环间隔秒数（0 = 无缝循环），数组各 7 项。 */
void da_shell_set_weather_levels(DaShell *shell, const float *levels, const uint32_t *intervals);

/// 指针悬停：0 无 / 1 在球内 / 2 在箭头热区（只影响箭头透明度）。
void da_shell_set_hover(DaShell *shell, float hover);
uint32_t da_shell_scene(DaShell *shell);
uint32_t da_scene_count(void);

/// 设置页：观测点与天空状态读取。
void da_shell_set_geo(DaShell *shell, float lat, float lon);
/// 恢复"按系统时区推断"。
void da_shell_set_geo_auto(DaShell *shell);
float da_shell_geo_lat(DaShell *shell);
float da_shell_geo_lon(DaShell *shell);
float da_shell_sun_alt(DaShell *shell);
float da_shell_sun_az(DaShell *shell);
float da_shell_daylight(DaShell *shell);
/// 今天日出/日落（本地小数小时），-1 表示没有（极昼/极夜）。
float da_shell_sunrise(DaShell *shell);
float da_shell_sunset(DaShell *shell);

/// Jamendo 音乐控制（ABI v6 起）。
enum {
  DA_MUSIC_FIELD_ID = 0,
  DA_MUSIC_FIELD_NAME = 1,
  DA_MUSIC_FIELD_ARTIST = 2,
  DA_MUSIC_FIELD_ALBUM = 3,
  DA_MUSIC_FIELD_CREDIT = 4,
  DA_MUSIC_FIELD_LICENSE_URL = 5,
  DA_MUSIC_FIELD_LICENSE_LABEL = 6,
  DA_MUSIC_FIELD_SHARE_URL = 7,
  DA_MUSIC_FIELD_IMAGE_URL = 8,
  DA_MUSIC_FIELD_AUDIO_URL = 9
};

void da_music_play_pause(DaShell *shell);
void da_music_next(DaShell *shell);
void da_music_prev(DaShell *shell);
void da_music_stop(DaShell *shell);
/// 天气码（WMO，如 0 晴 / 1-3 多云 / 45-48 雾 / 51-67 雨 / 71-86 雪 / 95-99 雷雨）；
/// `UINT32_MAX` 表示未知。下一次取曲目单时按「天气 + 本地时段」选关键词。
void da_music_set_weather_code(DaShell *shell, uint32_t code);
/// 用户手选播放氛围：0 自动（跟随天气/时段） 1 专注 2 放松 3 入睡。
void da_music_set_mood(DaShell *shell, uint32_t mood);
/// 丢掉当前曲目单并按最新氛围/天气立即重拉一批。
void da_music_reload(DaShell *shell);
/// 单曲循环：开启后自然播完只重播当前曲目，且不计入「自然衰老」播放统计。
void da_music_set_repeat_one(DaShell *shell, bool enabled);
bool da_music_repeat_one(DaShell *shell);
/// 音乐音量（0–1，与场景 duck 相乘）；拉到 0 即静音音乐。
void da_music_set_volume(DaShell *shell, float volume);
float da_music_volume(DaShell *shell);
/// MusicState: 0 空闲 1 加载 2 播放 3 暂停 4 错误。
uint32_t da_music_state(DaShell *shell);
/// MusicError: 0 无 1 未配置 client_id 2 API 3 网络 4 限流 5 解码。
uint32_t da_music_error(DaShell *shell);
bool da_music_playing(DaShell *shell);
bool da_music_has_client_id(DaShell *shell);
uint32_t da_music_track_duration(DaShell *shell);
/// 曲目字段写入 out（含结尾 0），成功返回 0。
int32_t da_music_track_string(DaShell *shell, uint32_t field, char *out, size_t cap);

/// 城市表（设置页下拉框用）。名字是 UTF-8，写进 out 缓冲（含结尾 0）。
uint32_t da_city_count(void);
float da_city_lat(uint32_t index);
float da_city_lon(uint32_t index);
int32_t da_city_name(uint32_t index, char *out, size_t cap);
/// 与给定坐标最近的城市的索引；-1 表示没有。
int32_t da_city_nearest(float lat, float lon);

#ifdef __cplusplus
}
#endif

#endif /* DA_FFI_H */
