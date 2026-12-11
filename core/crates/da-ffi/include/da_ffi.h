#ifndef DA_FFI_H
#define DA_FFI_H

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 不透明句柄：Core + wgpu surface。Swift 侧只持有指针。
typedef struct DaShell DaShell;

/// 移动端传输会话（无渲染，iOS 使用）。与 DaShell 的 da_transfer_* 等价。
typedef struct DaTransferSession DaTransferSession;

/// ABI 版本；函数签名变化时 +1。
uint32_t da_abi_version(void);

/// 用 Swift 传进来的 CAMetalLayer 指针创建壳。失败返回 NULL。
DaShell *da_shell_new(void *metal_layer, uint32_t width, uint32_t height);
/* iOS 全屏场景：方形铺满 + 球外形象的常驻宠物。 */
DaShell *da_ios_shell_new(void *metal_layer, uint32_t width, uint32_t height);
/* iOS 舞台逻辑尺寸（pt），宠物 AI 用。 */
void da_shell_set_stage_size(DaShell *shell, float width, float height);
/// 底部导航高度（pt）：宠物只在这条线以上活动。
void da_shell_set_stage_bottom(DaShell *shell, float bottom);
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
void da_shell_set_snow(DaShell *shell, float intensity);
void da_shell_set_thunder(DaShell *shell, float intensity);
void da_shell_set_wind(DaShell *shell, float ms);

// 真实天气：WMO 4677 天气码 + 风速（km/h）；code 传 UINT32_MAX 表示清空。
void da_shell_set_weather_code(DaShell *shell, uint32_t code, float wind_kmh);
void da_shell_clear_weather(DaShell *shell);
void da_shell_set_paused(DaShell *shell, bool paused);
/// 省电档：热节流/低电量时置 true，shader 降云层 octave、粒子减到六成。
void da_shell_set_low_power(DaShell *shell, bool on);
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
void da_music_set_client_id(DaShell *shell, const char *client_id);
void da_music_set_hifi(DaShell *shell, int on);
uint64_t da_music_cache_bytes(DaShell *shell);
uint64_t da_music_clear_cache(DaShell *shell);
bool da_music_has_client_id(DaShell *shell);
uint32_t da_music_track_duration(DaShell *shell);
/// 当前曲目播放位置（秒）；无曲目时为 0。
float da_music_position(DaShell *shell);
/// 曲目字段写入 out（含结尾 0），成功返回 0。
int32_t da_music_track_string(DaShell *shell, uint32_t field, char *out, size_t cap);

/// 城市表（设置页下拉框用）。名字是 UTF-8，写进 out 缓冲（含结尾 0）。
uint32_t da_city_count(void);
float da_city_lat(uint32_t index);
float da_city_lon(uint32_t index);
int32_t da_city_name(uint32_t index, char *out, size_t cap);
/// 与给定坐标最近的城市的索引；-1 表示没有。
int32_t da_city_nearest(float lat, float lon);

/// ---- 宠物（ABI 7）----
/// 宠物画布：球画布之外的第二块 surface，共用 shell 的 device/queue。
/// `w/h` 传像素尺寸，`backing` 传 pt→px 倍率（宠物窗固定 96pt）。
/// 失败返回 NULL（降级：球内动物照常，拖出这一次回滚）。
typedef struct DaView DaView;
DaView *da_pet_view_new(DaShell *shell, void *layer, uint32_t w, uint32_t h, float backing);
/// 0 成功；1 surface lost（已自动重配）；2 其他。
int32_t da_pet_view_render(DaShell *shell, DaView *view);
void da_pet_view_resize(DaShell *shell, DaView *view, uint32_t w, uint32_t h);
/// **必须先于面板/layer 释放**。
void da_pet_view_free(DaView *view);

/// 球内命中（q 坐标，[-1,1]，y 向上）：1 = 在动物身上。
int32_t da_pet_ball_hit(DaShell *shell, float qx, float qy);
/// 桌面命中（屏幕全局 pt，左下原点）：1 = 在动物身上。
int32_t da_pet_hit(DaShell *shell, float x, float y);
/// 球内按下：1 = 吃下这次手势（壳不要再拖窗口）。
int32_t da_pet_ball_begin_drag(DaShell *shell, float qx, float qy);
/// 球内拖动：返回 1 表示越过出球阈值，该调 da_pet_detach。
int32_t da_pet_drag_ball(DaShell *shell, float qx, float qy);
/// 交接出球，x/y 为脚底锚点屏幕 pt。
void da_pet_detach(DaShell *shell, float x, float y);
/// 拖出后指针继续移动（手势仍归球窗）：更新桌面位置。1 = 已在桌面段。
int32_t da_pet_follow(DaShell *shell, float x, float y);
/// 球内拖着但没越阈值就松手：回滚到锚点。
void da_pet_cancel_drag(DaShell *shell);
int32_t da_pet_begin_drag(DaShell *shell, float x, float y);
void da_pet_drag(DaShell *shell, float x, float y);
/// canceled != 0 时只落位、不判定吸附。
void da_pet_end_drag(DaShell *shell, float x, float y, int32_t canceled);
/// 球内点一下：反应动作。
void da_pet_click(DaShell *shell);
/// 点一下舞台/桌面上的宠物：随机动作。
void da_pet_poke(DaShell *shell);
/// 指针进入 / 离开宠物（只在变化时调用）：悬停期间循环播逗猫动作。
void da_pet_hover(DaShell *shell, int32_t on);
void da_pet_go_home(DaShell *shell);
/// 「藏起来 1 小时」。
void da_pet_hide(DaShell *shell);
/// 取消藏起来，让宠物回到场（性能优先模式关闭时用）。
void da_pet_show(DaShell *shell);
/// 右键「换一只」。
void da_pet_cycle_kind(DaShell *shell);
/// 桌面宠物 bbox（屏幕 pt，写入 x y w h）；不可见返回 0。
int32_t da_pet_bbox(DaShell *shell, float *out);
/// 脚底锚点屏幕 pt（写入 x y），宠窗摆位用。
int32_t da_pet_pos(DaShell *shell, float *out);
/// 每帧告知球心与半径（屏幕 pt）。
void da_pet_set_ball(DaShell *shell, float cx, float cy, float radius);

/// 屏幕尺寸（pt）：漫游终点取"球反方向的屏幕底角"。
void da_pet_set_screen(DaShell *shell, float w, float h);

/// 球在屏幕左右半边决定入场方向：1 = 从右边入场向左走，0 = 从左入场，-1 = 随机。
void da_pet_set_side(DaShell *shell, int from_right);
/// 窗口候选：每窗口 x y w h（屏幕 pt，左下原点），n <= 64，只做拷贝。
void da_pet_set_candidates(DaShell *shell, const float *xywh, uint32_t n);
/// 桌面尺寸 48 / 64 / 80（pt）。
void da_pet_set_scale(DaShell *shell, uint32_t px);
void da_pet_set_enabled(DaShell *shell, int32_t on);
int32_t da_pet_enabled(DaShell *shell);
void da_pet_set_paused(DaShell *shell, int32_t paused);
/// PetState 编号：0 空窗 1 入场 2 球内 3 出场 4 球内拖动 5 交接出球
/// 6 桌面空闲 7 桌面拖动 8 漫游 9 停靠 10 回家 11 交接回球 12 隐藏。
uint32_t da_pet_state(DaShell *shell);
/// 动物编号：0 鹿 1 骆驼 2 海豚 3 蟹 4 鹅 5 猫。
uint32_t da_pet_kind(DaShell *shell);
/// 这一帧是否需要画宠窗（静止停帧）。
int32_t da_pet_need_frame(DaShell *shell);


// ---- 文件传输（ABI v8）----
// 快照为 UTF-8 JSON；建议 cap >= 64 KiB。命令返回 0 成功 / -1 失败。

/// 状态变化回调：core 在任意线程叫它，壳子自己切主线程。
typedef void (*DaTransferEventCallback)(void *ctx);
/// 注册状态变化回调（替代轮询）。cb 传 NULL 取消。0 成功 / -1 参数错。
int32_t da_transfer_session_set_event_callback(
    DaTransferSession *session,
    void *ctx,
    DaTransferEventCallback cb);
/// 幂等启动 UDP 发现 + TCP 接收。
int32_t da_transfer_start(DaShell *shell);
/// 修改本机对外广播的设备名。0 成功 / -1 参数错。
int32_t da_transfer_set_name(DaShell *shell, const char *name);
/// {"self_id","self_name","code","running","receive_dir","peers","jobs","notifications","event_seq","error"}
int32_t da_transfer_snapshot(DaShell *shell, char *out, size_t cap);
/// 入队发送：peer_id_hex 来自快照，code 是对方屏幕上的 4 位口令，note 可为 NULL。
int32_t da_transfer_send(DaShell *shell, const char *peer_id_hex, const char *path,
                         const char *code, const char *note);
/// 入队一条纯文本消息：peer_id_hex 来自快照，code 是对方 4 位口令。
int32_t da_transfer_send_text(DaShell *shell, const char *peer_id_hex, const char *text,
                              const char *code, const char *note);
/// 外部文件入库（微信「用其它方式打开」/ 文件 App）：复制进接收目录并登记成已收到的消息。
/// 0 成功 / -1 失败（文件不可读、不是普通文件等）。
int32_t da_transfer_ingest_file(DaShell *shell, const char *path, const char *note);
/// 刷新连接口令，返回数字（1..10000），0 = 失败。
uint32_t da_transfer_refresh_code(DaShell *shell);
/// 口令验证并添加设备：0 成功 / 1 口令错误 / 2 连接失败 / -1 参数错。
int32_t da_transfer_verify_peer(DaShell *shell, const char *peer_id_hex,
                                const char *code, const char *group);
/// 立即广播一次在线心跳。0 成功 / -1 失败。
int32_t da_transfer_announce(DaShell *shell);
/// 取消未完成任务。
int32_t da_transfer_cancel(DaShell *shell, const char *job_id_hex);
/// 删除一条消息（连同接收目录里的文件）。0 成功 / -1 失败。
int32_t da_transfer_delete_job(DaShell *shell, const char *job_id_hex);
/// 从「我的设备」移除；附近仍会发现，重新添加需再输口令。
int32_t da_transfer_forget_peer(DaShell *shell, const char *peer_id_hex);
/// 清掉已完成 / 失败 / 取消的任务。
int32_t da_transfer_clear_finished(DaShell *shell);
/// 自定义接收文件夹：0 成功，-1 参数错，-2 不可写/创建失败。
int32_t da_transfer_set_receive_dir(DaShell *shell, const char *path);

/* 收藏 / 取消收藏单条消息（ABI v16）。 */
int32_t da_transfer_set_favorite(DaShell *shell, const char *job_id_hex, int32_t favorite);

/* 消息保留天数。0 = 永久保留。 */
int32_t da_transfer_set_retention(DaShell *shell, uint32_t days);

/* 清理 N 天前的消息；返回删掉的消息条数，removed_files 回传物理删除的文件数（可为 NULL）。 */
int32_t da_transfer_prune(DaShell *shell, uint32_t days, uint32_t *removed_files);

/* ---- 移动端会话（ABI v11 起；iOS 壳使用） ---- */
DaTransferSession *da_transfer_session_new(void);
void da_transfer_session_free(DaTransferSession *session);
/// 广播设备名（通常传 UIDevice.name）。0 成功 / -1 参数错。
int32_t da_transfer_session_set_name(DaTransferSession *session, const char *name);
int32_t da_transfer_session_start(DaTransferSession *session);
/// 与 da_transfer_snapshot 同一份 JSON schema。
int32_t da_transfer_session_snapshot(DaTransferSession *session, char *out, size_t cap);
int32_t da_transfer_session_send(DaTransferSession *session, const char *peer_id_hex,
                                 const char *path, const char *code, const char *note);
/// 删除一条消息（连同接收目录里的文件）。0 成功 / -1 失败。
int32_t da_transfer_session_delete_job(DaTransferSession *session, const char *job_id_hex);
/// 外部文件入库：复制进接收目录并登记成一条已收到的消息。0 成功 / -1 失败。
int32_t da_transfer_session_ingest_file(DaTransferSession *session, const char *path,
                                        const char *note);
int32_t da_transfer_session_send_text(DaTransferSession *session, const char *peer_id_hex,
                                      const char *text, const char *code, const char *note);
/// 口令验证并添加设备：0 成功 / 1 口令错误 / 2 连接失败 / -1 参数错。
int32_t da_transfer_session_verify_peer(DaTransferSession *session, const char *peer_id_hex,
                                        const char *code, const char *group);
/// 从「我的设备」移除；附近仍会发现，重新添加需再输口令。
int32_t da_transfer_session_forget_peer(DaTransferSession *session, const char *peer_id_hex);
/// 立即广播一次在线心跳（回到前台时调用）。
int32_t da_transfer_session_announce(DaTransferSession *session);
uint32_t da_transfer_session_refresh_code(DaTransferSession *session);
int32_t da_transfer_session_cancel(DaTransferSession *session, const char *job_id_hex);
int32_t da_transfer_session_clear_finished(DaTransferSession *session);

/* 消息收藏与保留期（ABI v16，iOS 会话版）。 */
int32_t da_transfer_session_set_favorite(DaTransferSession *session, const char *job_id_hex, int32_t favorite);
int32_t da_transfer_session_set_retention(DaTransferSession *session, uint32_t days);
int32_t da_transfer_session_prune(DaTransferSession *session, uint32_t days, uint32_t *removed_files);
int32_t da_transfer_session_set_receive_dir(DaTransferSession *session, const char *path);

#ifdef __cplusplus
}
#endif

#endif /* DA_FFI_H */
