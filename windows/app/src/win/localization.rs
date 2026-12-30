mod session;
use std::sync::OnceLock;

use windows::Win32::Globalization::GetUserDefaultUILanguage;
use windows::core::{PCWSTR, w};

static ENGLISH: OnceLock<bool> = OnceLock::new();

pub(super) fn initialize(choice: &str) {
    let _ = ENGLISH.set(match choice {
        "en" => true,
        "zh-CN" => false,
        _ => system_english(),
    });
}

fn system_english() -> bool {
    (unsafe { GetUserDefaultUILanguage() }) & 0x03ff == 0x09
}

pub(super) fn english() -> bool {
    ENGLISH.get().copied().unwrap_or_else(system_english)
}

pub(super) fn connection_error(reason: &str) -> &str {
    match reason {
        "对方拒绝连接，可能已关闭共享或应用，请确认共享状态、地址和端口" => Message::network_refused.text(),
        "建立连接超时，请检查地址或远端状态" => Message::network_timeout.text(),
        "远端已停止观看许可" => Message::view_revoked.text(),
        "对方已断开连接" => Message::remote_disconnected.text(),
        "TLS 握手失败：配对码不一致，或对端不是 QuietDesk" => Message::pairing_failed.text(),
        _ => reason,
    }
}

macro_rules! messages {
    ($($key:ident: $zh:literal, $en:literal;)*) => {
        #[allow(non_camel_case_types)]
        #[derive(Clone, Copy)]
        pub(super) enum Message { $($key),* }

        impl Message {
            pub(super) fn text(self) -> &'static str {
                match self {
                    $(Self::$key => if english() { $en } else { $zh }),*
                }
            }

            pub(super) fn wide(self) -> PCWSTR {
                match self {
                    $(Self::$key => if english() { w!($en) } else { w!($zh) }),*
                }
            }
        }
    };
}

messages! {
    route_switch_hint: "仅本次会话生效，切换时画面会短暂中断。", "This session only. Video will pause briefly.";
    route_refresh_nodes: "刷新可用节点", "Refresh available relays";
    route_no_other_nodes: "暂无其他可用节点", "No other relays available";
    peer_chat_on: "对端已开启聊天", "Peer enabled chat";
    peer_chat_off: "对端已关闭聊天", "Peer turned off chat";
    chat_arrived: "收到聊天消息 · 打开会话工具查看", "New message · Open chat to read it";
    summary_timeout: "系统摘要请求超时", "System summary request timed out";
    summary_rejected: "被控端未批准系统摘要", "Host declined the system summary";
    summary_unavailable: "被控端无法读取系统摘要", "Host could not read the system summary";
    record_requested_audio: "对方请求录制画面和远端声音", "Viewer requests video and system sound recording";
    record_requested: "对方请求录制画面", "Viewer requests video recording";
    record_waiting: "等待被控端批准录制", "Waiting for the host to approve recording";
    record_declined: "被控端未批准录制", "Host declined recording";
    record_accepted: "录制已获批准", "Recording approved";
    recording_both: "正在录制画面和远端声音", "Recording video and system sound";
    recording_picture: "正在录制画面", "Recording video";
    record_ended: "录制已停止", "Recording stopped";
    record_type_both: "音画", "video with sound";
    record_type_picture: "画面", "video";
    record_pending: "录制申请待确认", "Review recording request";
    record_allowed: "已批准对方录制", "Viewer may record";
    allow_files: "允许持配对码的设备在本次会话传输文件", "Allow this paired device to transfer files for this session";
    revoke_files: "收回文件传输权限", "Revoke file transfer";
    revoke_annotation: "收回画面标注权限", "Revoke annotations";
    allow_annotation: "允许观看者标注画面", "Allow viewer annotations";
    revoke_pen: "收回压感笔权限", "Revoke pressure pen";
    allow_pen: "允许压感笔输入", "Allow pressure pen";
    revoke_touch: "收回多点触控权限", "Revoke multitouch";
    allow_touch: "允许多点触控输入", "Allow multitouch";
    revoke_speech: "停止接收对方语音", "Stop receiving voice";
    allow_speech: "允许对方按住 F8 说话", "Let the viewer hold F8 to talk";
    revoke_talk: "关闭本机通话麦克风", "Disable local microphone";
    allow_talk: "允许本机按住 F8 说话", "Allow local push-to-talk with F8";
    revoke_summary: "收回系统摘要权限", "Revoke system summary";
    allow_summary: "允许对方请求系统摘要", "Allow system summary requests";
    revoke_shots: "收回截图权限", "Revoke screenshots";
    allow_shots: "允许对方在本次会话保存截图", "Allow screenshots for this session";
    revoke_recording: "收回录制权限", "Revoke recording";
    allow_recording: "允许对方申请录制", "Allow recording requests";
    agree_record: "同意本次录制", "Approve this recording";
    deny_record: "拒绝本次录制", "Decline this recording";
    end_record: "停止对方录制", "Stop viewer recording";
    send_chat_text: "发送聊天消息…", "Send a message…";
    typing_hint: "先在远端选中输入位置。输入文字（最多 512 字符）：", "Select a remote field first. Enter up to 512 characters.";
    type_empty: "要模拟键入的文字不能为空", "Enter text to type.";
    type_large: "模拟键入单次最多支持 512 个字符（不超过 2048 字节）", "Enter up to 512 characters (2,048 bytes).";
    type_invalid: "模拟键入内容包含不允许的控制字符或不可见格式符", "Remove control characters and invisible formatting.";
    desktop_previous: "上一个远端桌面", "Previous desktop";
    desktop_next: "下一个远端桌面", "Next desktop";
    desktop_windows: "查看远端窗口", "Show all windows";
    desktop_reveal: "显示远端桌面", "Show desktop";
    desktop_lock: "锁定远端桌面", "Lock remote desktop";
    desktop_restart: "重启远端设备", "Restart remote device";
    desktop_shutdown: "关闭远端设备", "Shut down remote device";
    type_remote: "模拟键入", "Type remote text";
    needs_connection: "会话未连接", "Session disconnected";
    tool_view_only: "当前会话为仅观看模式", "This session is view only";
    tool_paused: "会话已暂停或正在切换暂停状态", "Session paused or changing pause state";
    unsupported_tool: "被控端不支持", "The host does not support this action";
    pending_typing: "正在等待键入结果", "Waiting for the typing result";
    pending_action: "正在等待动作结果", "Waiting for the action result";
    mapping_missing: "当前线路未提供映射", "Mapping unavailable on this route";
    tool_map: "TCP 端口映射…", "TCP port mapping…";
    cancel_requested: "已请求取消", "Cancellation requested";
    no_pending_text: "没有待完成的键入", "No pending text";
    cancel_text: "取消模拟键入", "Cancel typing";
    wait_cancel: "已请求取消模拟键入，等待被控端确认", "Waiting for the host to cancel typing";
    wait_action: "正在等待远端动作回执…", "Waiting for host confirmation…";
    wait_type: "正在等待模拟键入回执…", "Waiting for the typing result…";
    tool_cancelled: "操作已取消", "Action cancelled";
    power_warning: "会话会断开，远端电脑上未保存的内容可能丢失。被控端是 Windows 时，阻止关机的程序会被强制关闭。", "This disconnects the session. Unsaved work on the remote computer may be lost. Windows hosts will force close apps that prevent shutdown.";
    lock_warning: "会话可能断开，远端未保存的工作可能受到影响。", "This may disconnect the session and affect unsaved work on the remote computer.";
    power_title: "确认远端电源操作", "Confirm remote power action";
    overview_stitched: "QuietDesk · 拼接观看", "QuietDesk · Combined view";
    overview_thumbnails: "QuietDesk · 显示器缩略图", "QuietDesk · Display thumbnails";
    no_picture: "未取得画面", "No picture yet";
    layout_fallback: "远端布局不可用，已改用缩略图排列。", "Host layout unavailable. Showing thumbnails.";
    overview_hint: "仅观看 · 可从会话的屏幕菜单打开其他屏幕 · Esc 返回", "View only · Open more screens from the display menu · Esc to go back";
    preview_displays: "缩略图…", "Thumbnails…";
    stitched_displays: "拼接观看…", "Combined view…";
    waiting_picture: "等待解码画面", "Waiting for decoded video";
    pq_to_sdr: "10 位 PQ → SDR", "10-bit PQ → SDR";
    waiting_limits: "等待编码参数", "Waiting for encoder limits";
    track_changing: "音轨切换中…", "Switching audio track…";
    track_paused: "音轨已暂停", "Audio track paused";
    track_stereo: "音轨 · 48 kHz 立体声", "Audio · 48 kHz stereo";
    track_surround51: "音轨 · Opus 48 kHz 5.1 环绕声", "Audio · Opus 48 kHz 5.1 surround";
    track_surround71: "音轨 · Opus 48 kHz 7.1 环绕声", "Audio · Opus 48 kHz 7.1 surround";
    track_disabled: "音轨未启用", "Audio track off";
    track_unavailable: "此会话不支持远端声音", "Remote sound is unavailable in this session";
    quality_unsupported: "对端不支持会话内调整画质", "The host cannot change quality during a session";
    quality_pending: "正在等待对端确认画质…", "Waiting for the host to confirm quality…";
    quality_standard: "预设偏好 · 普通画质", "Preference · Standard quality";
    gamepad_unavailable: "本机手柄接口不可用", "Gamepad interface unavailable on this PC";
    mouse_locked: "相对鼠标已锁定，Ctrl+Alt+Esc 释放", "Relative mouse locked. Press Ctrl+Alt+Esc to release.";
    caps_hook_missing: "键盘监听未就绪，Caps Lock 独立转发未启用", "Keyboard hook unavailable. Separate Caps Lock forwarding is off.";
    click_resume: "点击画面继续", "Click the picture to resume";
    cad_sent: "已发送远端 Ctrl+Alt+Del", "Sent Ctrl+Alt+Del to host";
    no_control: "被控端未开放控制", "Host has not granted control";
    view_hint: "仅观看模式 · 可在键鼠菜单开启控制", "View only · Enable control under Sound & control";
    click_control: "点击画面开始操作", "Click the picture to control";
    display_switching: "正在切换显示器…", "Switching displays…";
    keyboard_retry: "未能确认远端键盘状态，请点击远端输入位置后重试", "Could not verify the remote keyboard. Click the remote input field and try again.";
    remote_audio_starting: "正在开启远端声音…", "Starting remote sound…";
    remote_audio_ending: "正在关闭远端声音…", "Stopping remote sound…";
    remote_audio_on: "远端系统声音已开启", "Remote system sound on";
    remote_audio_off: "远端系统声音已关闭", "Remote system sound off";
    clipboard_received: "已接收远端剪贴板文字", "Received remote clipboard text";
    talk_key: "在画面窗口内按住 F8 说话", "Hold F8 in the viewer to talk";
    muted_here: "本机麦克风已关闭", "Local microphone off";
    listening_on: "已开启接收远端语音", "Remote voice on";
    listening_off: "已关闭接收远端语音", "Remote voice off";
    handoff_wait: "等待主持人批准控制交接", "Waiting for the host to grant control";
    handoff_withdrawn: "已撤回控制申请或交还键鼠控制", "Control request withdrawn or input returned";
    marking_hint: "标注模式 · 在画面上按住左键标记", "Annotate · Drag with the left mouse button to mark the picture";
    marking_done: "已退出标注模式", "Annotation mode off";
    quality_confirmed: "画质设置已确认", "Quality settings confirmed";
    quality_kept: "画质切换失败 · 预设偏好已保留", "Change failed · Kept your quality preference";
    mouse_lock_hint: "点击远端画面锁定相对鼠标，Ctrl+Alt+Esc 释放", "Click the picture to lock the mouse. Press Ctrl+Alt+Esc to release.";
    view_changed: "已切换为仅观看模式", "Switched to view only";
    clipboard_empty: "本机剪贴板中没有文字", "The local clipboard contains no text";
    screenshot_unavailable: "当前会话未获截图许可，或会话窗口不可用", "Screenshot permission or a session window is required";
    screenshot_stale: "尚未确认新的远端画面，请稍后重试", "Waiting for a new remote picture. Try again shortly.";
    save_screenshot: "保存远端截图", "Save remote screenshot";
    screenshot_changed: "截图未保存。会话、授权或画面已改变，请返回会话后重试。", "Screenshot not saved. The session, permission or picture changed. Return to the session and try again.";
    screenshot_cancelled: "已取消保存截图", "Screenshot cancelled";
    quality_economy: "省流（1280 / 30 fps / 3 Mbps）", "Economy (1280 / 30 fps / 3 Mbps)";
    quality_smooth: "流畅（1920 / 30 fps / 8 Mbps）", "Smooth (1920 / 30 fps / 8 Mbps)";
    quality_balanced: "均衡（1920 / 60 fps / 12 Mbps）", "Balanced (1920 / 60 fps / 12 Mbps)";
    quality_hd: "高清（2560 / 60 fps / 20 Mbps）", "HD (2560 / 60 fps / 20 Mbps)";
    quality_office: "清晰办公（2560 / 30 fps / 12 Mbps）", "Office (2560 / 30 fps / 12 Mbps)";
    quality_refresh: "高刷流畅（1920 / 目标 120 fps / 30 Mbps，Windows 解码上限 60 fps）", "High refresh (1920 / target 120 fps / 30 Mbps, Windows decodes up to 60 fps)";
    quality_original: "原画（原始分辨率 / 60 fps / 80 Mbps）", "Original (native resolution / 60 fps / 80 Mbps)";
    scenario_office: "办公细字", "Fine text";
    scenario_motion: "快速运动", "Fast motion";
    scenario_gradient: "设计渐变", "Gradients";
    tool_scope: "目标或会话授权已变更，请重新选择操作。", "The target or session permission changed. Select the action again.";
    tool_grant: "当前目标或授权不允许此操作", "This action is unavailable for the current target or permissions";
    print_ready: "预览收到的 PDF…", "Preview PDF…";
    print_prompt: "请在「外设与终端」确认接收 PDF。", "Review the PDF request in Devices & terminal.";
    print_received: "PDF 已接收，可在「外设与终端」预览。", "PDF received. Review it in Devices & terminal.";
    print_receiving: "正在接收 PDF", "Receiving PDF";
    rec_wait: "等待被控端同意录制", "Waiting for recording approval";
    rec_allowed: "录制已批准，等待首帧", "Approved, waiting for the first picture";
    rec_writing: "正在录制", "Recording";
    rec_ending: "正在完成录制", "Finishing recording";
    drawer_tab_chat: "聊天", "Chat";
    drawer_tab_files: "文件", "Files";
    drawer_tab_capture: "录制", "Capture";
    drawer_tab_devices: "外设", "Devices";
    drawer_mark: "标注画面", "Annotate";
    drawer_clear_marks: "清除标注", "Clear marks";
    drawer_copy_send: "发送剪贴板文字", "Send text";
    drawer_copy_get: "获取剪贴板文字", "Get text";
    drawer_copy_auto: "同步剪贴板", "Sync clipboard";
    drawer_file_center: "文件中心", "File center";
    drawer_capture_now: "保存截图…", "Save screenshot…";
    drawer_record_now: "录制画面…", "Record video…";
    drawer_record_audio_now: "录制画面与声音…", "Video + audio…";
    drawer_playback: "收听对讲", "Hear voice";
    drawer_typing: "模拟键入…", "Type text…";
    drawer_halt_type: "停止键入", "Stop typing";
    drawer_sys: "系统与电源…", "System & power…";
    drawer_approval: "录制需对方同意。声音仅含远端播放，不采集本机麦克风。", "Host approval required. Only remote playback is included. Your microphone is excluded.";
    drawer_rejoin: "请先连接设备", "Connect a device first";
    drawer_chat: "聊天与标注", "Chat & annotate";
    drawer_files: "文件与剪贴板", "Files & clipboard";
    drawer_capture: "录制与截图", "Record & capture";
    drawer_devices: "外设与终端", "Devices & terminal";
    drawer_empty: "当前会话未开放此项工具", "Unavailable in this session";
    chat_start: "开启聊天", "Enable chat";
    chat_stop: "关闭聊天", "Turn off chat";
    chat_send: "发送", "Send";
    chat_hint: "消息仅在本次会话中显示", "Messages stay in this session";
    chat_waiting: "等待对方开启聊天", "Waiting for the other side";
    chat_closed: "双方开启聊天后可互发消息", "Both sides need to enable chat";
    chat_size: "消息须为 1 至 1024 字节的有效文本", "Enter a message of 1 to 1,024 UTF-8 bytes";
    chat_me: "我", "Me";
    chat_peer: "对方", "Peer";
    drawer_files_help: "传输前确认文件和目标位置。互助线路可能消耗余额。", "Confirm files and destinations before transfer. Community relays can use your balance.";
    drawer_stop_record: "停止录制", "Stop recording";
    drawer_cancel_record: "撤回录制申请", "Cancel request";
    drawer_record_title: "选择录制文件位置", "Save recording";
    drawer_record_error: "无法打开系统文件选择器。", "Could not open the file picker.";
    drawer_summary: "请求系统摘要", "System summary";
    drawer_apps: "切换远程应用", "Switch apps";
    drawer_apps_back: "返回工具", "Back to tools";
    drawer_granted: "已获对方授权的工具可用", "Available tools depend on host permission";
    drawer_pdf_cancel: "取消 PDF 接收", "Cancel PDF transfer";
    drawer_pdf_open: "检查待打印 PDF", "Review PDF print job";
    drawer_apps_only: "仅应用模式", "App-only session";
    drawer_new_chat: "有新消息", "New message";
    sound_and_input: "声音与控制", "Sound & control";
    session_drawer: "工具", "Tools";
    screen_menu: "显示器选项", "Display options";
    pin_session_bar: "固定全屏工具栏", "Pin full-screen toolbar";
    playback_audio: "播放远端声音", "Play remote audio";
    privacy_failed: "未能应用隐私设置，请检查对方的权限和批准状态。", "Privacy change declined or unavailable. Check host permissions.";
    lock_remote: "立即锁定被控端…", "Lock host now…";
    route_last: "共享线路已进入最后一段可用额度", "Last relay allocation in use";
    route_pinned: "在画面角落固定指标", "Pin stats over the picture";
    route_detail: "网络与流量", "Connection and usage";
    route_picture: "分辨率", "Resolution";
    route_fps: "显示帧率", "Displayed FPS";
    route_estimate: "余额含本段未用预留，最终以账单为准。", "Balance includes unused reserves. See bill for totals.";
    code_unreadable: "配对码无法读取", "Could not read pairing code";
    sharing_on: "本机共享已开启", "Sharing is on";
    quit_app: "退出 QuietDesk", "Quit QuietDesk";
    share_pin_direct_off: "同账号直连已关闭。设置密码不会开启直连。", "Same-account access is off. Setting a PIN leaves it off.";
    share_pin_confirm: "每次确认已开启。已验证的设备仍需本机确认。", "Local approval is required even after a correct PIN.";
    share_pin_automatic: "直连无需本机确认。每台设备首次连接时需验证密码。", "Direct access is allowed. Compatible viewers verify the PIN on first use.";
    share_pin_warning: "移除共享密码？同账号设备将按当前直连设置连接。如果未开启每次确认，连接时无需再输入密码或在本机批准。", "Remove this PIN? Same-account devices will follow your existing direct access settings. Without local approval, they can connect without entering a PIN.";
    boot_other: "已由另一个 QuietDesk 安装启用，请在那个版本里管理。", "Enabled by another QuietDesk installation. Manage it in that version.";
    boot_unknown: "无法读取开机无人值守服务状态。", "Unable to read the unattended access service status.";
    login_all: "管理员为所有用户启用了登录自启。", "An administrator enabled startup for all users.";
    login_other: "另一份 QuietDesk 已登记自启，请先在该版本中关闭。", "Turn off startup in the other copy of QuietDesk first.";
    login_unavailable: "无法读取 Windows 启动项。", "Could not read Windows startup settings.";
    login_hint: "登录时恢复上次开启的共享。关闭窗口后可从托盘打开或退出。", "Resume active sharing at sign-in. Reopen or quit from the tray.";
    sharing_account_wait: "正在等待账号就绪…", "Waiting for your account…";
    sharing_account_ended: "账号已退出、停用或切换，请确认登录后重新开启共享。", "Account signed out, disabled or changed. Sign in and start sharing again.";
    sharing_display_wait: "正在等待上次共享的显示器，可重新选择显示器。", "Waiting for the previous display. You can select another display.";
    sharing_desktop_wait: "正在等待当前 Windows 用户桌面就绪并解锁。", "Waiting for your Windows desktop to be ready and unlocked.";
    sharing_login_changed: "自启设置或共享授权已变更，自动共享已取消。", "Startup settings or sharing permission changed. Automatic sharing was cancelled.";
    listener_interrupted: "共享监听意外中断", "The sharing listener stopped unexpectedly";
    no_update_notes: "（无详细更新说明）", "(No detailed release notes.)";
    update_check: "检查更新", "Check for updates";
    updating: "正在更新…", "Updating…";
    authorize_install: "授权安装", "Authorize install";
    install_restart: "安装并重启", "Install and restart";
    download_page: "前往下载", "Open download";
    download_update: "先下载更新", "Download update";
    update_now: "立即更新", "Update now";
    update_checking: "正在检查更新…", "Checking for updates…";
    update_cancelled: "已取消当前更新操作", "Update cancelled.";
    update_manual: "新版本需要前往 GitHub 手动下载升级", "Download the new version manually from GitHub.";
    update_version_mismatch: "更新版本与构建号校验不一致，请稍后重试", "The update version and build do not match. Try again later.";
    update_verifying: "正在校验签名包与程序完整性…", "Verifying the update signature and files…";
    update_paused: "检测到远程连接，已暂停后台下载，会话结束后自动继续", "Background download paused until the remote session ends.";
    update_missing_exe: "无法定位当前程序路径", "Could not locate the current executable.";
    update_host_blocked: "这台电脑正被远程控制，请先停止共享或等待对方断开后再安装更新", "This PC is being controlled remotely. Stop sharing or wait for the session to end before installing the update.";
    update_install_deferred: "检测到活动被控会话，安装更新已推迟", "Update installation postponed while a remote session is active.";
    language_restart: "语言已保存。下次启动 QuietDesk 时生效。", "Language saved. It will apply the next time you open QuietDesk.";
    cancel: "取消", "Cancel";
    boot_reports_failed: "未能确认设置。请检查开机无人值守服务、机器账号和服务器支持，退出远程控制后由本机管理员重试。", "Check the boot service, its machine account and server support. Try again locally as administrator after remote control ends.";
    telemetry_busy: "请先结束本机被控会话，再决定是否发送诊断信息。", "End remote access to this PC before enabling diagnostics.";
    telemetry_local: "请在本机 Windows 桌面完成确认。", "Confirm on the local Windows desktop.";
    connect: "连接", "Connect";
    remote_desktop: "远程桌面", "Remote desktop";
    follow_primary: "跟随主显示器", "Follow primary display";
    primary_suffix: "（主屏）", " (primary)";
    privilege_admin_hint: "管理员权限 · 可远程操作常规窗口与管理员窗口。", "Administrator privileges · Can control standard and elevated windows.";
    privilege_standard_hint: "普通权限下无法操作管理员窗口和 UAC 提示。", "Standard access cannot control elevated windows or UAC prompts.";
    input_blocked_elevated: "远端的管理员权限窗口拦截了键盘和鼠标输入。请在被控电脑上以管理员身份运行 QuietDesk，或改用开机无人值守连接。", "An administrator window on the remote PC is blocking keyboard and mouse input. Run QuietDesk as administrator on that PC, or connect through unattended access.";
    privilege_uipi_blocked_hint: "高权限窗口已拦截远程键鼠输入。请在本机操作管理员窗口或 UAC 提示。", "Windows blocked remote input. Use local input for elevated windows and UAC prompts.";
    not_sharing: "未共享", "Sharing is off";
    starting_share: "正在开启共享…", "Starting screen sharing…";
    input_change_failed: "未完成控制权限变更，请核对当前会话后重试", "Could not change control permissions. Check the current session and try again.";
    account_connection: "QuietDesk · 账号连接", "QuietDesk · Account connection";
    connection_request: "QuietDesk · 连接请求", "QuietDesk · Connection request";
    approve_prompt: "允许这台设备连接吗？", "Allow this device to connect?";
    unknown_source: "未知来源", "Unknown source";
    approve: "同意", "Approve";
    approve_trust: "同意并信任", "Approve and trust";
    deny: "拒绝", "Decline";
    block: "加入黑名单", "Block";
    report: "举报…", "Report…";
    view_only: "仅观看", "Viewing only";
    connecting: "正在连接", "Connecting";
    reconnecting: "正在重连", "Reconnecting";
    paused: "已暂停画面传输", "Stream paused";
    bar_screen: "屏幕", "Screen";
    bar_quality: "画质", "Quality";
    bar_input: "键鼠", "Input";
    bar_leave: "断开", "Leave";
    bar_fullscreen_key: "全屏\tCtrl+Alt+Enter", "Full screen\tCtrl+Alt+Enter";
    bar_exit_key: "退出全屏\tCtrl+Alt+Enter", "Exit full screen\tCtrl+Alt+Enter";
    bar_mute: "关闭声音", "Mute";
    bar_unmute: "开启声音", "Unmute";
    bar_release: "Ctrl+Alt+Esc 释放", "Ctrl+Alt+Esc to release";
    bar_time: "已连接", "Connected";
    bar_resumed: "已恢复画面传输", "Stream resumed";
    relative_mode: "相对鼠标", "Relative mouse";
    send_gamepad: "手柄转发", "Forward gamepad";
    gamepad_off: "手柄转发（当前会话不可用）", "Forward gamepad (unavailable)";
    special_caps: "独立转发 Caps Lock（短按切输入法，长按切大写）", "Forward Caps Lock separately (tap for input source, hold for caps)";
    tcp_port_mapping: "TCP 端口映射…", "TCP port mapping…";
    pdf_print: "PDF 打印", "Print PDF";
    hold_to_talk: "按住 F8 说话", "Hold F8 to talk";
    retry_now: "立即重试", "Retry now";
    cancel_retry: "取消重连", "Cancel retry";
    released: "已释放控制", "Control released";
    controlling: "控制中", "Controlling";
    relative_lock: "相对鼠标锁定", "Relative mouse locked";
    disconnecting: "正在断开", "Disconnecting";
    disconnect: "断开远程连接", "Disconnect remote session";
    release_shortcut: "释放控制\tCtrl+Alt+Esc", "Release control\tCtrl+Alt+Esc";
    request_control: "申请对方键鼠控制", "Request keyboard and mouse control";
    withdraw_control: "撤回申请或交还控制", "Withdraw request or return control";
    control_allowed: "被控端允许控制", "Host allowed remote control";
    control_disabled: "被控端已关闭控制", "Host disabled remote control";
    host_ended: "被控端已结束本次连接", "The host ended the session.";
    connection_denied: "被控端拒绝了连接请求", "The remote device declined the connection request.";
    bad_secret: "验证码不正确，请向对方确认后重试。", "The verification code is incorrect. Check it with the remote device and try again.";
    unattended_pin: "无人值守密码", "Unattended access password";
    enter_pin: "输入被控设备上设置的六位数字密码。", "Enter the six-digit password set on the remote device.";
    invalid_pin: "密码不正确，请重新输入六位数字密码。", "Incorrect password. Enter the six-digit password again.";
    pin_cancelled: "已取消无人值守连接", "Unattended connection cancelled.";
    pin_locked: "密码尝试次数过多，请稍后再试。", "Too many password attempts. Try again later.";
    inbox_overflow: "界面长时间未响应，为避免遗漏权限变化，已停止本次连接。", "The session stopped because the window could not keep up with permission changes.";
    share_inactive: "共享未开启", "Sharing is off";
    viewers_ready: "控制端已连接，正在准备画面…", "Remote device connected. Preparing the screen…";
    view_revoked: "远端已停止观看许可", "The host revoked viewing permission.";
    port_invalid: "端口应为 1 到 65535 的数字", "Enter a port between 1 and 65535.";
    address_required: "请填写被控端的地址和端口", "Enter the remote address and port.";
    network_refused: "对方拒绝连接，可能已关闭共享或应用，请确认共享状态、地址和端口", "Connection refused. Check sharing, the remote address, and port.";
    network_timeout: "建立连接超时，请检查地址或远端状态", "Connection timed out. Check the address and the remote device.";
    remote_disconnected: "对方已断开连接", "The remote device disconnected.";
    pairing_failed: "TLS 握手失败：配对码不一致，或对端不是 QuietDesk", "TLS handshake failed. Check the pairing code and confirm the remote device is running QuietDesk.";
}
