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
/// 重发一条失败的消息（沿用这条记录）。0 成功 / -1 失败。
int32_t da_transfer_retry(DaShell *shell, const char *job_id_hex);
/// 最近一次 da_transfer_send / da_transfer_send_text 失败的原因（没失败时为空串）。
int32_t da_transfer_last_error(char *out, size_t cap);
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
/// 删除文件：只删这一条的文件并从文件列表隐藏，消息记录保留（聊天里显示「文件已删除」）。
int32_t da_transfer_clear_job_file(DaShell *shell, const char *job_id_hex);
/// 从「我的设备」移除；附近仍会发现，重新添加需再输口令。
int32_t da_transfer_forget_peer(DaShell *shell, const char *peer_id_hex);
/// 改设备分组：0 成功 / -1 参数错或设备没配对。空字符串 = 移回「未分组」。
int32_t da_transfer_set_peer_group(DaShell *shell, const char *peer_id_hex, const char *group);
/// 改设备备注：0 成功 / -1 参数错或设备没配对。空字符串 = 清掉备注。
int32_t da_transfer_set_peer_note(DaShell *shell, const char *peer_id_hex, const char *note);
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
/// 删除文件：只删这一条的文件并从文件列表隐藏，消息记录保留（聊天里显示「文件已删除」）。
int32_t da_transfer_session_clear_job_file(DaTransferSession *session, const char *job_id_hex);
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
/// 改设备分组：0 成功 / -1 参数错或设备没配对。空字符串 = 移回「未分组」。
int32_t da_transfer_session_set_peer_group(DaTransferSession *session, const char *peer_id_hex,
                                           const char *group);
/// 改设备备注：0 成功 / -1 参数错或设备没配对。空字符串 = 清掉备注。
int32_t da_transfer_session_set_peer_note(DaTransferSession *session, const char *peer_id_hex,
                                          const char *note);
/// 立即广播一次在线心跳（回到前台时调用）。
int32_t da_transfer_session_announce(DaTransferSession *session);

/// 告诉发现服务本机聚会（房间）端口：开房后设实际端口，散房设 0（ABI v20）。
/// 端口会随下一次广播发给同网段设备，客人就不用再猜 47901。
int32_t da_transfer_session_set_game_port(DaTransferSession *session, uint16_t port);
uint32_t da_transfer_session_refresh_code(DaTransferSession *session);
/* 配对时存下的对方口令；没有返回 -1。 */
int32_t da_transfer_session_peer_code(DaTransferSession *session, const char *peer_id, char *out, size_t cap);
int32_t da_transfer_session_retry(DaTransferSession *session, const char *job_id_hex);
int32_t da_transfer_session_cancel(DaTransferSession *session, const char *job_id_hex);
int32_t da_transfer_session_clear_finished(DaTransferSession *session);

/* 消息收藏与保留期（ABI v16，iOS 会话版）。 */
int32_t da_transfer_session_set_favorite(DaTransferSession *session, const char *job_id_hex, int32_t favorite);
int32_t da_transfer_session_set_retention(DaTransferSession *session, uint32_t days);
int32_t da_transfer_session_prune(DaTransferSession *session, uint32_t days, uint32_t *removed_files);
int32_t da_transfer_session_set_receive_dir(DaTransferSession *session, const char *path);

// ---- 本机设备 id（直连广播里带出去，用于认人） ----
/// 设置设备 id（身份公钥派生，32 位十六进制），须在 start 之前。0 成功。
int32_t da_transfer_session_set_device_id(DaTransferSession *session, const char *id);

int32_t da_transfer_session_self_id(DaTransferSession *session, char *out, size_t cap);
/// 设置设备 id（身份公钥派生，32 位十六进制），须在传输启动之前。0 成功。
int32_t da_shell_set_device_id(DaShell *shell, const char *id);

int32_t da_shell_self_id(DaShell *shell, char *out, size_t cap);

// ---- 无路由器直连（AWDL / MultipeerConnectivity） ----
// 通道由壳子实现：Rust 不碰 MCSession，只按字节读写，握手与分块复用原协议。
// 读回调：>0 字节数，0 对端关闭，-1 暂无数据（超时），-2 出错。
typedef int32_t (*da_direct_read_fn)(void *stream, uint8_t *buf, int32_t cap);
// 写回调：>=0 实际写入字节数，<0 出错。
typedef int32_t (*da_direct_write_fn)(void *stream, const uint8_t *buf, int32_t len);
typedef void (*da_direct_close_fn)(void *stream);
// 释放通道对象（Swift 侧 Unmanaged 的 release）。
typedef void (*da_direct_free_fn)(void *stream);
// 按 peer 开一条新通道：返回通道句柄，打不开返回 NULL。
typedef void *(*da_direct_open_fn)(void *ctx, const char *peer_id);

/// 注入一条入站直连通道（对方经 AWDL 连到我）。0 成功，-1 参数错。
int32_t da_transfer_serve_direct(DaTransferSession *session, void *stream,
                                 da_direct_read_fn read_fn, da_direct_write_fn write_fn,
                                 da_direct_close_fn close_fn, da_direct_free_fn free_fn);

/// 注入出站工厂：发给某台设备时先经 AWDL 开通道，失败自动回落 TCP。
int32_t da_transfer_set_direct_connector(DaTransferSession *session, void *ctx,
                                         da_direct_open_fn open_fn,
                                         da_direct_read_fn read_fn,
                                         da_direct_write_fn write_fn,
                                         da_direct_close_fn close_fn,
                                         da_direct_free_fn free_fn);

/// 直连扫到的设备先登记，它才会出现在设备列表里。0 成功，-1 参数错。
int32_t da_transfer_register_direct_peer(DaTransferSession *session, const char *id,
                                         const char *name, const char *platform);

// macOS 壳的同名接口（DaShell）。
int32_t da_shell_serve_direct(DaShell *shell, void *stream,
                              da_direct_read_fn read_fn, da_direct_write_fn write_fn,
                              da_direct_close_fn close_fn, da_direct_free_fn free_fn);
int32_t da_shell_set_direct_connector(DaShell *shell, void *ctx,
                                      da_direct_open_fn open_fn,
                                      da_direct_read_fn read_fn,
                                      da_direct_write_fn write_fn,
                                      da_direct_close_fn close_fn,
                                      da_direct_free_fn free_fn);
int32_t da_shell_register_direct_peer(DaShell *shell, const char *id,
                                      const char *name, const char *platform);


/* ---- 玩法配置下发（ABI v20）----
 * 下载由壳子负责（iOS URLSession），这里只判断"能不能信、能不能用"。
 * 安装失败（哈希不符、校验不过）不会覆盖现有版本，房间继续用旧版或内置版。 */

/// 设置配置缓存根目录。0 成功，-1 参数错。
int32_t da_game_config_set_root(const char *path);
/// 安装一份配置。0 成功；-1 参数错；-2 App 太老；-3 已下架；-4 哈希不符；
/// -5 校验不过；-6 落盘失败；-7 没设缓存目录。
/// show: 1 上桌 / 0 只装不显示（清单说 `show:false`）/ -1 听正文自己的 show。
int32_t da_game_config_install(const char *id, const char *sha256, const char *name,
                               uint16_t min_abi, int32_t show,
                               const uint8_t *bytes, size_t len);
/// 回滚到上一份：1 成功，0 没有上一份，-1 失败。
int32_t da_game_config_rollback(const char *id);
/// 清单里已经没有的 id：缓存目录整个删掉。`ids_json` 传当前清单全部 id 的 JSON 数组。
/// 返回删掉的个数；-1 参数错；-7 没设缓存目录。
int32_t da_game_config_prune(const char *ids_json);
/// 当前来源写 "cache" 或 "builtin"。
int32_t da_game_config_source(const char *id, char *out, size_t cap);
/// 已安装版本前 8 位哈希；没有缓存写空串。
int32_t da_game_config_sha8(const char *id, char *out, size_t cap);

/* ---- 局域网卡牌游戏（ABI v18）：房主 + 参与者两个句柄，状态全走 JSON 字符串 ---- */
typedef struct DaGameHost DaGameHost;
typedef struct DaGameClient DaGameClient;

/// 本机已安装的玩法清单 `[{"id","name","subtitle","min","max","playable","intro":{"one_line","steps","tips"}}]`；
/// `playable=false` 表示能选、能看说明，但还不能开局。out 不够大时返回所需字节数（负值）。
int32_t da_game_games(char *out, size_t cap);
/// 开房：绑 0.0.0.0:port。port 传 0 由系统分配（默认端口被占时用）。返回 NULL 表示失败。
DaGameHost *da_game_host_new(const char *name, uint16_t port);
/// 纯直连开房：不绑 TCP（无路由器直连时没有 IP），客人由 da_game_host_serve_direct 推进来；
/// da_game_host_port 返回 0。NULL 表示失败。
DaGameHost *da_game_host_new_direct(const char *name);
/// 把房间快照写到 path（房主 app 被杀后靠它恢复）。0 成功，-1 参数错。
int32_t da_game_host_save(DaGameHost *host, const char *path);
/// 从快照恢复房间并在同一 port 上继续（房间码照搬）。NULL 表示没法恢复。
DaGameHost *da_game_host_restore(const char *name, uint16_t port, const char *path);
/// 同上，但不绑 TCP：留给无路由器直连开出来的那一局接着打。NULL 表示没法恢复。
DaGameHost *da_game_host_restore_direct(const char *name, const char *path);
void da_game_host_free(DaGameHost *host);
/// 把一条入站直连通道交给房主，和 TCP 连进来同等对待。0 成功，-1 参数错。
int32_t da_game_host_serve_direct(DaGameHost *host, void *stream,
                                  da_direct_read_fn read_fn, da_direct_write_fn write_fn,
                                  da_direct_close_fn close_fn, da_direct_free_fn free_fn);
/// 实际监听端口（发现包用）。
uint16_t da_game_host_port(DaGameHost *host);
/// 每局底分：输家每人付这么多给赢家。0 = 不计分。大厅阶段设置。
void da_game_host_set_credits(DaGameHost *host, int64_t total);
/// 每人初始积分：开局按这个发，之后按底分流动。大厅阶段设置。
void da_game_host_set_start_credits(DaGameHost *host, int64_t credits);

/// 按配置目录刷新房主的玩法表（装完/回滚后调）。返回本机玩法数量，-1 参数错。
int32_t da_game_host_load_games(DaGameHost *host);
/// 大厅里换玩法（id 来自 da_game_games）。0 成功，-1 参数错；局中或未知玩法会记到 snapshot.errors。
int32_t da_game_host_select_game(DaGameHost *host, const char *id);
int32_t da_game_host_code(DaGameHost *host, char *out, size_t cap);
int32_t da_game_host_ready(DaGameHost *host, bool ready);
int32_t da_game_host_start(DaGameHost *host);
/// 结算后回大厅，准备下一局。
int32_t da_game_host_reset(DaGameHost *host);
/// 房主自己的动作 JSON，例如 {"act":"seen"}。
int32_t da_game_host_action(DaGameHost *host, const char *act_json);
/// 整房快照 `{role,code,port,phase,seats,view,outcome,errors}`。
int32_t da_game_host_snapshot(DaGameHost *host, char *out, size_t cap);

/// 连房主：addr 形如 "192.168.1.7:47121"。失败返回 NULL。
DaGameClient *da_game_client_join(const char *addr, const char *code, const char *name);
/// 同上，握手超时可控（扫网段用 600–900ms）。
DaGameClient *da_game_client_join_timeout(const char *addr, const char *code,
                                          const char *name, uint32_t timeout_ms);
/// 按设备 id 加入（直连）：通道由 da_game_set_direct_connector 装上的工厂开。
DaGameClient *da_game_client_join_peer(const char *peer_id, const char *code,
                                       const char *name, uint32_t timeout_ms);
/// 本机设备 id（身份公钥派生），须在加入房间之前设置；随 HELLO 发出去做去重。0 成功。
int32_t da_game_set_self_id(const char *id);

/// 让核心日志（log crate）同时写进这个文件，追加模式。壳子启动时调一次；
/// 真机排查时从 app 容器里把这个文件拷出来看。
/// 返回 0 成功，-1 路径无效或打不开。
int32_t da_log_set_file(const char *path);

/// 日志时间戳的时区偏移（秒，东八区 28800）。在 da_log_set_file 之前调，
/// 这样文件里第一行就是本地时间。不调按 UTC 记。
int32_t da_log_set_timezone_offset(int32_t seconds);

/// 装上「按设备 id 开通道」的工厂，直连服务起来后调一次。0 成功。
int32_t da_game_set_direct_connector(void *ctx, da_direct_open_fn open_fn,
                                     da_direct_read_fn read_fn, da_direct_write_fn write_fn,
                                     da_direct_close_fn close_fn, da_direct_free_fn free_fn);
void da_game_client_free(DaGameClient *client);
int32_t da_game_client_seat(DaGameClient *client);
/// 房主下发的规则配置原文（客户端本地判定用同一份）。
int32_t da_game_client_config(DaGameClient *client, char *out, size_t cap);
/// 0 = 有新视图（写进 out）/ 1 = 暂无 / 2 = 断开 / -1 参数错。
int32_t da_game_client_poll(DaGameClient *client, char *out, size_t cap);
int32_t da_game_client_send(DaGameClient *client, const char *act_json);

/* ------------------------------------------------------------------
 * 共享台账（da-ledger）
 *
 * 两个前缀一一对应：`da_shell_ledger_*` 给 macOS（DaShell），
 * `da_ledger_*` 给 iOS（DaTransferSession）。返回值都是 JSON。
 * ------------------------------------------------------------------ */

/* 台账列表 + 回收站 JSON */
int32_t da_shell_ledger_list(void *handle, char *out, size_t cap);
/* 一本台账的完整视图 JSON */
int32_t da_shell_ledger_detail(void *handle, const char *ledger_id, char *out, size_t cap);
/* 分享弹层设备列表 JSON */
int32_t da_shell_ledger_peers(void *handle, const char *ledger_id, char *out, size_t cap);
/* 新建台账 */
int32_t da_shell_ledger_create(void *handle, const char *title, char *out, size_t cap);
/* 加一行 */
int32_t da_shell_ledger_add_row(void *handle, const char *ledger_id, const char *text, char *out, size_t cap);
/* 改一行文字 */
int32_t da_shell_ledger_set_row(void *handle, const char *ledger_id, const char *row_id, const char *text, char *out, size_t cap);
/* 改行高亮色，空串取消 */
int32_t da_shell_ledger_set_row_color(void *handle, const char *ledger_id, const char *row_id, const char *color, char *out, size_t cap);
/* 删一行 */
int32_t da_shell_ledger_remove_row(void *handle, const char *ledger_id, const char *row_id, char *out, size_t cap);
/* 撤销删行 */
int32_t da_shell_ledger_restore_row(void *handle, const char *ledger_id, const char *row_id, char *out, size_t cap);
/* 邀请共享，逗号分隔设备 id */
int32_t da_shell_ledger_share(void *handle, const char *ledger_id, const char *peer_ids_csv, char *out, size_t cap);
/* 停止共享 */
int32_t da_shell_ledger_unshare(void *handle, const char *ledger_id, const char *peer_id, char *out, size_t cap);
/* 删除台账 */
int32_t da_shell_ledger_delete(void *handle, const char *ledger_id, char *out, size_t cap);
/* 从回收站捞回 */
int32_t da_shell_ledger_restore_ledger(void *handle, const char *ledger_id, char *out, size_t cap);
/* 处置冲突：mine/theirs/both */
/* 手动同步这一本（只对在线共同所有人） */
int32_t da_shell_ledger_sync_now(void *handle, const char *ledger_id, char *out, size_t cap);
int32_t da_shell_ledger_resolve(void *handle, const char *ledger_id, const char *conflict_id, const char *choice, char *out, size_t cap);
/* 对一次表，返回有变化的台账 id JSON */
int32_t da_shell_ledger_tick(void *handle, char *out, size_t cap);
/* 台账列表 + 回收站 JSON */
int32_t da_ledger_list(void *handle, char *out, size_t cap);
/* 一本台账的完整视图 JSON */
int32_t da_ledger_detail(void *handle, const char *ledger_id, char *out, size_t cap);
/* 分享弹层设备列表 JSON */
int32_t da_ledger_peers(void *handle, const char *ledger_id, char *out, size_t cap);
/* 新建台账 */
int32_t da_ledger_create(void *handle, const char *title, char *out, size_t cap);
/* 加一行 */
int32_t da_ledger_add_row(void *handle, const char *ledger_id, const char *text, char *out, size_t cap);
/* 改一行文字 */
int32_t da_ledger_set_row(void *handle, const char *ledger_id, const char *row_id, const char *text, char *out, size_t cap);
/* 改行高亮色，空串取消 */
int32_t da_ledger_set_row_color(void *handle, const char *ledger_id, const char *row_id, const char *color, char *out, size_t cap);
/* 删一行 */
int32_t da_ledger_remove_row(void *handle, const char *ledger_id, const char *row_id, char *out, size_t cap);
/* 撤销删行 */
int32_t da_ledger_restore_row(void *handle, const char *ledger_id, const char *row_id, char *out, size_t cap);
/* 邀请共享，逗号分隔设备 id */
int32_t da_ledger_share(void *handle, const char *ledger_id, const char *peer_ids_csv, char *out, size_t cap);
/* 停止共享 */
int32_t da_ledger_unshare(void *handle, const char *ledger_id, const char *peer_id, char *out, size_t cap);
/* 删除台账 */
int32_t da_ledger_delete(void *handle, const char *ledger_id, char *out, size_t cap);
/* 从回收站捞回 */
int32_t da_ledger_restore_ledger(void *handle, const char *ledger_id, char *out, size_t cap);
/* 处置冲突：mine/theirs/both */
/* 手动同步这一本（只对在线共同所有人） */
int32_t da_ledger_sync_now(void *handle, const char *ledger_id, char *out, size_t cap);
int32_t da_ledger_resolve(void *handle, const char *ledger_id, const char *conflict_id, const char *choice, char *out, size_t cap);
/* 对一次表，返回有变化的台账 id JSON */
int32_t da_ledger_tick(void *handle, char *out, size_t cap);

#ifdef __cplusplus
}
#endif

#endif /* DA_FFI_H */
