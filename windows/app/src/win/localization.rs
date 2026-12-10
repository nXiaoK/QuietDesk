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
    empty_records: "暂无本机连接记录", "No saved connections";
    continue_editing: "继续编辑", "Continue editing";
    all_records: "全部记录", "All records";
    manage_records: "管理记录", "Manage records";
    sign_in_required: "需登录账号", "Sign in required";
    empty_filtered_records: "暂无匹配的连接记录", "No matching connections";
    open_selected_device: "打开选中设备", "Open selected device";
    hide: "隐藏", "Hide";
    code_unreadable: "配对码无法读取", "Could not read pairing code";
    code_pending: "待配置", "Not configured";
    network: "网络与线路", "Networks";
    account: "账号", "Account";
    no_saved_devices: "暂无已保存的设备", "No saved devices";
    about: "关于", "About";
    devices_crumb: "设备记录  /  全部设备", "Devices  /  All devices";
    manage_crumb: "设备记录  /  管理记录", "Devices  /  Manage records";
    detail_crumb: "设备记录  /  设备详情", "Devices  /  Device details";
    connection_crumb: "设备记录  /  连接设置", "Devices  /  Connection setup";
    options_crumb: "设备记录  /  连接选项", "Devices  /  Connection options";
    external_protocol: "外部协议连接…", "External protocol…";
    manual_relay: "手动中继…", "Manual relay…";
    lan_discover: "发现局域网设备…", "Find LAN devices…";
    lan_wake: "局域网唤醒…", "Wake on LAN…";
    builtin_network_hint: "两种内置网络均可自动识别。", "Both built-in networks are detected automatically.";
    host_quality: "默认画质", "Quality";
    background_transfer: "后台与传输", "Background & transfers";
    device_id_code: "设备 ID 与验证码", "Device ID & code";
    sharing_on: "本机共享已开启", "Sharing is on";
    first_share_code: "首次开始共享时生成", "Generated when you start sharing";
    keyboard: "键盘与快捷键", "Keyboard shortcuts";
    connection_defaults: "连接默认项", "Connection defaults";
    keyboard_crumb: "设置  /  键盘与快捷键", "Settings  /  Keyboard shortcuts";
    defaults_crumb: "设置  /  连接默认项", "Settings  /  Connection defaults";
    privacy_crumb: "设置  /  隐私偏好", "Settings  /  Privacy";
    updates_crumb: "设置  /  软件更新", "Settings  /  Software updates";
    tailscale_crumb: "网络与线路  /  Tailscale", "Networks  /  Tailscale";
    lines_crumb: "网络与线路  /  账号线路", "Networks  /  Account routes";
    quality_crumb: "本机共享  /  默认画质", "Sharing  /  Quality";
    transfer_crumb: "本机共享  /  后台与传输", "Sharing  /  Background & transfers";
    id_connect_crumb: "设备记录  /  通过设备 ID 连接", "Devices  /  Connect by device ID";
    id_sharing_crumb: "本机共享  /  设备 ID 与验证码", "Sharing  /  Device ID & code";
    id_security_crumb: "本机共享  /  来访与名单", "Sharing  /  Visitors & access lists";
    software_updates: "软件更新", "Software updates";
    update_overview: "查看已安装版本、更新状态和安装策略。", "View the installed version, update status, and installation policy.";
    update_notes: "更新说明", "Release notes";
    update_notes_title: "QuietDesk 更新说明", "QuietDesk release notes";
    no_update_notes: "（无详细更新说明）", "(No detailed release notes.)";
    about_title: "关于 QuietDesk", "About QuietDesk";
    update_check: "检查更新", "Check for updates";
    refresh_status: "刷新状态", "Refresh status";
    update_policy: "更新策略", "Update policy";
    update_auto_check: "自动检查更新（每天一次）", "Check for updates automatically (daily)";
    update_auto_install: "非远程控制空闲时自动下载并安装", "Download and install updates automatically when no remote session is active";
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
    language: "语言…", "Language…";
    language_title: "界面语言", "App language";
    language_restart: "语言已保存。下次启动 QuietDesk 时生效。", "Language saved. It will apply the next time you open QuietDesk.";
    language_prompt: "选择 QuietDesk 的界面语言。", "Choose the language for QuietDesk.";
    system_language: "跟随系统", "System language";
    apply: "应用", "Apply";
    cancel: "取消", "Cancel";
    settings: "设置", "Settings";
    privacy: "隐私偏好", "Privacy";
    connect: "连接", "Connect";
    connect_device: "连接设备", "Connect to device";
    new_connection: "新建连接", "New connection";
    edit_connection: "编辑连接", "Edit connection";
    connection_options: "连接选项", "Options";
    connection_mode: "连接方式", "Connection method";
    connection_hint: "先选连接方式，再填写被控端的连接信息。", "Choose a connection method, then enter the remote device details.";
    direct: "地址直连", "Direct address";
    account_relay: "账号中继", "Account relay";
    remote_desktop: "远程桌面", "Remote desktop";
    address: "地址", "Address";
    port: "端口", "Port";
    pairing_code: "配对码", "Pairing code";
    local_code: "本机配对码", "Local pairing code";
    sharing: "本机共享", "Sharing";
    restart_as_admin: "以管理员身份重启", "Restart as admin";
    running_as_admin: "已是管理员权限", "Running as admin";
    privilege_admin_hint: "管理员权限 · 可远程操作常规窗口与管理员窗口。", "Administrator privileges · Can control standard and elevated windows.";
    privilege_standard_hint: "普通权限 · 管理员窗口和 UAC 无法远程点击，可点击右上角以管理员身份重启。", "Standard privileges · Elevated windows and UAC ignore remote clicks; restart as admin.";
    privilege_uipi_blocked_hint: "检测到远程点击被高权限窗口拦截（UIPI），请点击右上角「以管理员身份重启」。", "Remote clicks were blocked by an elevated window (UIPI). Click Restart as admin.";
    start_share: "开始共享", "Start sharing";
    stop_share: "停止共享", "Stop sharing";
    not_sharing: "未共享", "Sharing is off";
    starting_share: "正在开启共享…", "Starting screen sharing…";
    preparing_share: "正在准备共享", "Preparing to share";
    permissions: "访问与权限", "Access and permissions";
    allow_control: "允许控制端操作键盘和鼠标", "Allow keyboard and mouse control";
    allow_control_help: "关闭后，已连接的控制端仍可查看画面。", "When turned off, connected devices can still view the screen.";
    lock_after: "下一次会话结束后锁定此电脑", "Lock this PC after the next session";
    connection_information: "连接信息", "Connection details";
    listen_port: "监听端口", "Listening port";
    session_tools: "会话工具", "Session tools";
    show: "显示", "Show";
    security_info: "安全说明", "Security";
    qr: "连接二维码", "Connection QR";
    authorized: "已授权设备", "Trusted devices";
    copy_code: "复制配对码", "Copy code";
    regenerate: "重新生成", "Regenerate";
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
    all_devices: "全部设备", "All devices";
    connect_id: "通过设备 ID 连接", "Connect by device ID";
    unattended_pin: "无人值守密码", "Unattended access password";
    enter_pin: "输入被控设备上设置的六位数字密码。", "Enter the six-digit password set on the remote device.";
    invalid_pin: "密码不正确，请重新输入六位数字密码。", "Incorrect password. Enter the six-digit password again.";
    pin_cancelled: "已取消无人值守连接", "Unattended connection cancelled.";
    pin_locked: "密码尝试次数过多，请稍后再试。", "Too many password attempts. Try again later.";
    secret_label: "对方的验证码或固定密码", "Remote verification code or password";
    recent_devices: "最近设备", "Recent devices";
    share_inactive: "共享未开启", "Sharing is off";
    privacy_on: "正在共享 · 本机隐私屏已开启", "Sharing · privacy screen on";
    audio_muted: "正在共享 · 默认播放设备已静音", "Sharing · local sound muted";
    controlled: "正在被控制", "Remote control active";
    viewers_ready: "控制端已连接，正在准备画面…", "Remote device connected. Preparing the screen…";
    view_revoked: "远端已停止观看许可", "The host revoked viewing permission.";
    port_invalid: "端口应为 1 到 65535 的数字", "Enter a port between 1 and 65535.";
    address_required: "请填写被控端的地址和端口", "Enter the remote address and port.";
    uuid_required: "请输入被控端的中继设备标识（UUID）。", "Enter the remote relay device ID (UUID).";
    stored_code_unreadable: "无法读取保存的配对码。请重新编辑连接并填写配对码。", "Could not read the saved pairing code. Edit the connection and re-enter the code.";
    network_refused: "对方拒绝连接，可能已关闭共享或应用，请确认共享状态、地址和端口", "Connection refused. Check sharing, the remote address, and port.";
    network_timeout: "建立连接超时，请检查地址或远端状态", "Connection timed out. Check the address and the remote device.";
    remote_disconnected: "对方已断开连接", "The remote device disconnected.";
    pairing_failed: "TLS 握手失败：配对码不一致，或对端不是 QuietDesk", "TLS handshake failed. Check the pairing code and confirm the remote device is running QuietDesk.";
}
