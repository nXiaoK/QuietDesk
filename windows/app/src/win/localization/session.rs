//! Session messages with typed formatting. The application chooses the language once at startup.
use super::{Message, english};
use std::fmt::Display;

macro_rules! session_messages {
    ($($method:ident ($($arg:ident),+): $zh:literal, $en:literal;)*) => {
        impl Message {
            $(pub(in crate::win) fn $method($($arg: impl Display),+) -> String {
                if english() {format!($en)} else {format!($zh)}
            })*
        }
    }
}

session_messages! {
    open_another(name): "在新窗口打开 {name}", "Open {name} in a new window";
    negotiated_limit(encoding): "协商后画质上限 · {encoding}", "Negotiated limit · {encoding}";
    picture_info(width,height,codec,color): "最近解码  {width} × {height} · {codec} · 4:2:0 · {color}", "Last decoded  {width} × {height} · {codec} · 4:2:0 · {color}";
    encode_limit(fps,rate): "编码上限 {fps} fps · 目标 {rate} Mbps", "Encoder limit {fps} fps · Target {rate} Mbps";
    refresh_info(hz): " · 本机屏幕 {hz} Hz", " · Local display {hz} Hz";
    pref_scenario(title): "预设偏好 · {title}", "Preference · {title}";
    mouse_lock_failed(error): "无法锁定相对鼠标：{error}", "Failed to lock the mouse · {error}";
    quality_failed(error): "画质调整失败：{error}", "Quality change failed · {error}";
    display_number(number): "显示屏 {number}", "Display {number}";
    display_failed(error): "显示器切换失败：{error}", "Display switch failed · {error}";
    display_viewing(name): "正在查看 {name}", "Viewing {name}";
    remote_audio_error(error): "远端声音未开启：{error}", "Could not enable remote sound · {error}";
    effects_failed(error): "被控端效果设置失败：{error}", "Could not apply host settings · {error}";
    scenario_applied(title): "已选择{title} · 实际格式见画质菜单", "Selected {title} · Check Quality for the actual format";
    no_confirmation(reason,tool): "{reason}\n\n{tool}：连接断开前未收到被控端回执，执行结果未知。", "{reason}\n\n{tool} · The connection ended before the host confirmed the result.";
    display_open_failed(error): "无法打开多屏观看：{error}", "Could not open multiple displays · {error}";
    screenshot_done(path): "截图已保存到\n{path}", "Screenshot saved to\n{path}";
    screenshot_failed(path,error): "无法将截图保存到 {path}\n{error}", "Could not save screenshot to {path}\n{error}";
    screenshot_picker_failed(error): "无法选择截图保存位置\n{error}", "Could not choose the screenshot location\n{error}";
    type_error(error): "模拟键入：{error}", "Typing failed · {error}";
    type_partial(count,error): "模拟键入未完成，已键入 {count} 字符：{error}", "Typing incomplete after {count} characters · {error}";
    type_cancelled(count): "模拟键入已取消，已键入 {count} 字符", "Typing cancelled after {count} characters";
    type_done(count): "远端已键入 {count} 字符", "Typed {count} characters on the remote device";
    action_error(label,error): "{label}：{error}", "{label} · {error}";
    power_submitted(label): "{label}：被控端已确认提交", "{label} · Host confirmed submission";
    action_done(label): "{label}：被控端已确认", "{label} · Host confirmed";
    action_unavailable(error): "无法打开操作窗口：{error}", "Could not open dialog · {error}";
    power_question(name,label,warning): "要对「{name}」执行“{label}”吗？{warning}", "Apply “{label}” to “{name}”? {warning}";
    saved_recording(count,kind): "已保存 {count} 段{kind}录制", "Saved {count} clips · {kind}";
    saved_partial(error,count): "{error} · 已保存 {count} 段", "{error} · Saved {count} clips";
    cpu_info(count): "{count} 个逻辑处理器", "{count} logical processors";
    ram_info(mib): "{mib} MiB 内存", "{mib} MiB of memory";
}

impl Message {
    pub(in crate::win) fn stream_limits(settings: quietdesk_core::messages::StreamSettings) -> String {
        if english() && settings.longest_edge == quietdesk_core::messages::StreamSettings::NATIVE_LONGEST_EDGE {
            format!("Native / {} fps / {} Mbps", settings.frames_per_second, settings.megabits)
        } else {
            settings.summary()
        }
    }
}
