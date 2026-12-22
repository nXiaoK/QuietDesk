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
    saved_hint: "连接成功后，可以从这里再次连接设备。", "Connect to a device to see it here next time.";
    filtered_hint: "试试其他设备名称、地址或设备 ID。", "Try another name, address or device ID.";
    grouped_records: "记录已归入账号设备", "Saved devices are shown above";
    grouped_hint: "可从上方连接，或在“管理记录”中查看本机记录。", "Select a device above or open Manage records for the full list.";
    remove_records: "管理连接记录", "Manage connections";
    clear_pairing: "移除记录时会同时清除本机保存的配对码。", "Removing a connection also removes its saved pairing code.";
    remove_selected: "移除选中记录…", "Remove…";
    done: "完成", "Done";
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
    connection_crumb: "远程桌面", "Remote desktop";
    options_crumb: "设备记录  /  连接选项", "Devices  /  Connection options";
    external_protocol: "外部协议连接…", "Protocols…";
    manual_relay: "手动中继…", "Manual relay…";
    lan_discover: "发现局域网设备…", "Scan LAN…";
    lan_wake: "局域网唤醒…", "Wake on LAN…";
    builtin_network_hint: "自动识别 Tailscale 和 Headscale 地址。", "Detects Tailscale and Headscale addresses.";
    host_quality: "默认画质", "Quality";
    background_transfer: "后台与传输", "Background & transfers";
    device_id_code: "设备 ID 与验证码", "Device ID & code";
    sharing_on: "本机共享已开启", "Sharing is on";
    open_app: "打开 QuietDesk", "Open QuietDesk";
    quit_app: "退出 QuietDesk", "Quit QuietDesk";
    share_pin_setup: "共享密码…", "Sharing PIN…";
    share_pin_active: "已设共享密码…", "Manage PIN…";
    share_pin_title: "QuietDesk · 同账号共享密码", "QuietDesk · Same-account sharing PIN";
    share_pin_explain: "仅用于当前账号在此 Windows 用户桌面解锁后的 QuietDesk 直连。请另设六位数字，不要使用 Windows 登录 PIN。旧客户端仍需本机允许。配对码、设备 ID 和系统远程桌面沿用各自的授权。", "For direct QuietDesk connections on this account while the Windows desktop is unlocked. Choose a separate six-digit PIN. Never use your Windows PIN. Older viewers need local approval. Pairing, device ID and Remote Desktop retain their own permissions.";
    share_pin_direct_off: "同账号直连已关闭。设置密码不会开启直连。", "Same-account access is off. Setting a PIN leaves it off.";
    share_pin_confirm: "每次确认已开启。输入共享密码后仍需本机确认。", "Local approval is required even after a correct PIN.";
    share_pin_automatic: "直连无需本机确认。设置后，支持密码的设备需先验证再连接。", "Direct access is allowed. Compatible viewers must verify the PIN before connecting.";
    share_pin_new: "新密码（六位数字）", "New PIN (6 digits)";
    share_pin_repeat: "再次输入", "Confirm PIN";
    share_pin_mismatch: "请两次输入相同的六位数字。", "Enter the same six digits twice.";
    share_pin_remove: "移除密码…", "Remove PIN…";
    share_pin_save: "保存", "Save";
    share_pin_warning: "移除共享密码？同账号设备将按当前直连设置连接。如果未开启每次确认，连接时无需再输入密码或在本机批准。", "Remove this PIN? Same-account devices will follow your existing direct access settings. Without local approval, they can connect without entering a PIN.";
    boot_access: "开机无人值守…", "Unattended access…";
    boot_off: "未启用。启用后重启无人登录也能连接，需要管理员确认。", "Off. Allow connections before Windows sign-in after restart. Administrator approval required.";
    boot_on: "已启用：重启后无人登录也能连接，包括登录界面和锁屏。", "On. Connect after restart before anyone signs in, including at the sign-in and lock screens.";
    boot_unavailable: "仅在用安装包为所有用户安装到 Program Files 时可用。", "Available only when installed for all users in Program Files using the installer.";
    boot_other: "已由另一个 QuietDesk 安装启用，请在那个版本里管理。", "Enabled by another QuietDesk installation. Manage it in that version.";
    boot_unknown: "无法读取开机无人值守服务状态。", "Unable to read the unattended access service status.";
    login_start: "登录 Windows 后在后台启动", "Start in the background at Windows sign-in";
    boot_service: "开机服务在线", "Boot service online";
    boot_check: "检查开机服务", "Check boot service";
    boot_cancel: "取消等待回应", "Stop waiting";
    boot_pending: "正在检查开机服务…", "Checking boot service…";
    boot_reply: "开机服务已响应", "Boot service responded";
    boot_failed: "未确认开机服务响应", "Boot service unconfirmed";
    boot_desktop_offline: "桌面离线", "Desktop offline";
    boot_wait: "开机服务在线，桌面尚不可用。请等到桌面共享就绪再连接。", "Boot service online. Wait until the desktop is available to connect.";
    login_all: "管理员为所有用户启用了登录自启。", "An administrator enabled startup for all users.";
    login_other: "另一份 QuietDesk 已登记自启，请先在该版本中关闭。", "Turn off startup in the other copy of QuietDesk first.";
    login_unavailable: "无法读取 Windows 启动项。", "Could not read Windows startup settings.";
    login_hint: "登录时恢复上次开启的共享。关闭窗口后可从托盘打开或退出。", "Resume active sharing at sign-in. Reopen or quit from the tray.";
    sharing_account_wait: "正在等待账号就绪…", "Waiting for your account…";
    sharing_account_only: "当前仅通过账号共享。请先停止共享，再生成配对二维码。", "Stop account-only sharing before generating a pairing QR code.";
    sharing_account_ended: "账号已退出、停用或切换，请确认登录后重新开启共享。", "Account signed out, disabled or changed. Sign in and start sharing again.";
    sharing_display_wait: "正在等待上次共享的显示器，可重新选择显示器。", "Waiting for the previous display. You can select another display.";
    sharing_desktop_wait: "正在等待当前 Windows 用户桌面就绪并解锁。", "Waiting for your Windows desktop to be ready and unlocked.";
    sharing_login_changed: "自启设置或共享授权已变更，自动共享已取消。", "Startup settings or sharing permission changed. Automatic sharing was cancelled.";
    listener_interrupted: "共享监听意外中断", "The sharing listener stopped unexpectedly";
    cancel_share: "取消开启", "Cancel start";
    first_share_code: "首次共享时生成", "Created on first share";
    protect_code: "配对码和二维码仅限可信的人使用。", "Share your code or QR only with someone you trust.";
    shared_screen: "共享屏幕", "Shared display";
    choose_display: "选择要共享的屏幕", "Display to share";
    share_limit: "编码上限", "Encoding limit";
    shared_quality: "共享画质", "Sharing quality";
    quality_overview: "设置共享显示器与本机编码上限。", "Choose the shared display and the encoding limit for this PC.";
    direct_account: "允许本账号设备直接连接", "Allow my devices to connect directly";
    direct_confirm: "每次连接仍需本机确认", "Confirm each connection on this PC";
    keyboard: "键盘与快捷键", "Keyboard shortcuts";
    keyboard_summary: "按本机在远程连接中的角色设置修饰键。", "Choose how modifier keys work when connecting to or from a Mac.";
    keyboard_viewer: "作为控制端", "Controlling a Mac";
    keyboard_to_mac: "发往 Mac 的修饰键", "Keys sent to the Mac";
    keyboard_host: "被 Mac 控制时", "Controlled by a Mac";
    keyboard_to_pc: "在 Windows 中使用的修饰键", "Keys used on Windows";
    pc_standard: "Ctrl=Ctrl  Alt=Opt  Win=Cmd", "Ctrl=Ctrl  Alt=Opt  Win=Cmd";
    pc_left_control: "左 Ctrl=Cmd  右 Ctrl=Ctrl", "Left Ctrl=Cmd  Right Ctrl=Ctrl";
    mac_left_command: "左 Cmd=Ctrl  右 Cmd=Win", "Left Cmd=Ctrl  Right Cmd=Win";
    mac_standard: "Ctrl=Ctrl  Opt=Alt  Cmd=Win", "Ctrl=Ctrl  Opt=Alt  Cmd=Win";
    tab_keyboard: "键盘", "Keyboard";
    tab_defaults: "连接", "Defaults";
    tab_privacy: "隐私", "Privacy";
    tab_updates: "更新", "Updates";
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
    privacy_overview: "了解配对码存储方式和本机共享的访问设置。", "Review how pairing codes are stored and manage access to this PC.";
    local_credentials: "本机凭据", "Local credentials";
    pairing_storage: "配对码由当前 Windows 账户加密保护。", "Your Windows account encrypts the pairing code.";
    open_sharing: "打开本机共享", "Open sharing";
    anonymous_report: "匿名诊断报告…", "Diagnostic report…";
    local_incident: "最近一次异常", "Latest incident";
    clear_incident: "清除记录", "Clear record";
    boot_reports: "无人值守诊断…", "Boot reports…";
    boot_reports_failed: "未能确认设置。请检查开机无人值守服务、机器账号和服务器支持，退出远程控制后由本机管理员重试。", "Check the boot service, its machine account and server support. Try again locally as administrator after remote control ends.";
    connection_reports: "向当前账号服务器发送每次连接的诊断记录", "Send a diagnostic report for each connection";
    connection_reports_off: "默认关闭。开启后管理员可查看和导出此后每次连接的记录。", "Off by default. Admins can view and export future reports.";
    connection_reports_wait: "需登录支持逐次连接诊断的账号服务器。", "Sign in to a server that supports connection reports.";
    telemetry_busy: "请先结束本机被控会话，再决定是否发送诊断信息。", "End remote access to this PC before enabling diagnostics.";
    telemetry_local: "请在本机 Windows 桌面完成确认。", "Confirm on the local Windows desktop.";
    telemetry: "向当前账号服务器发送故障统计", "Send failure reports to this account server";
    telemetry_off: "默认关闭。开启后仅发送此后发生的故障。", "Off by default. Only future incidents are included.";
    telemetry_wait: "需登录支持故障统计的账号服务器。", "Sign in to an account server with diagnostic reporting.";
    telemetry_on: "已授权本设备。关闭后停止发送，退出账号会清除授权。", "Enabled for this device. Signing out clears consent.";
    connect: "连接", "Connect";
    device_art: "设备示意", "Illustration";
    enter_desktop: "进入桌面   →", "Open desktop   →";
    device_overview: "连接概况", "Connection overview";
    saved_endpoint: "连接端点", "Endpoint";
    requested_quality: "请求画质", "Requested quality";
    pairing_record: "配对记录", "Pairing";
    pairing_saved: "已保存", "Saved";
    pairing_missing: "未保存", "Not saved";
    ready_status: "就绪状态", "Readiness";
    display_input: "显示与输入", "Display and input";
    transport_tab: "传输", "Transport";
    open_defaults: "打开连接默认项", "Open defaults";
    defaults_hint: "在相关设置中更改连接默认项", "Edit connection defaults in Settings.";
    connect_device: "连接设备", "Connect to device";
    new_connection: "新建连接", "New connection";
    edit_connection: "编辑连接", "Edit connection";
    connection_options: "连接选项", "Options";
    connection_mode: "连接方式", "Connection method";
    connection_hint: "输入对方的地址和配对码，或粘贴连接邀请。", "Enter an address and pairing code, or paste an invitation.";
    direct: "直连", "Direct";
    home: "连接中心", "Connection center";
    remote_host: "连接远程设备", "Remote device";
    this_pc: "共享这台电脑", "Share this PC";
    id_login: "登录后用 ID 连接", "Sign in to use device ID";
    local_access: "允许键盘和鼠标", "Keyboard and mouse allowed";
    no_endpoint: "开启共享后显示连接地址", "Start sharing to see the address";
    account_access: "仅通过账号共享", "Account access only";
    no_display: "显示器不可用", "Display unavailable";
    relay_short: "账号中继", "Relay";
    relay_uuid: "中继设备标识（UUID）", "Device UUID";
    relay_hint: "仅向选定的中继发起连接。", "Uses the selected relay.";
    tailnet_address: "Tailscale 地址", "Tailscale address";
    account_hint: "设备 ID 连接将通过账号进行验证。", "Device ID connections use your account.";
    address_hint: "主机名或 IP 地址", "Host name or IP address";
    desktop_hint: "使用对方在本机共享页提供的配对码。", "Use the code on the remote sharing page.";
    account_relay: "账号中继", "Account relay";
    remote_desktop: "远程桌面", "Remote desktop";
    address: "地址", "Address";
    port: "端口", "Port";
    pairing_code: "配对码", "Pairing code";
    local_code: "本机配对码", "Local pairing code";
    sharing: "本机共享", "Sharing";
    follow_primary: "跟随主显示器", "Follow primary display";
    primary_suffix: "（主屏）", " (primary)";
    restart_as_admin: "以管理员身份重启", "Restart as admin";
    running_as_admin: "已是管理员权限", "Running as admin";
    privilege_admin_hint: "管理员权限 · 可远程操作常规窗口与管理员窗口。", "Administrator privileges · Can control standard and elevated windows.";
    privilege_standard_hint: "普通权限下无法操作管理员窗口和 UAC 提示。", "Standard access cannot control elevated windows or UAC prompts.";
    input_blocked_elevated: "远端的管理员权限窗口拦截了键盘和鼠标输入。请在被控电脑上以管理员身份运行 QuietDesk，或改用开机无人值守连接。", "An administrator window on the remote PC is blocking keyboard and mouse input. Run QuietDesk as administrator on that PC, or connect through unattended access.";
    privilege_uipi_blocked_hint: "检测到远程键盘和鼠标输入被高权限窗口拦截（UIPI），请点击右上角「以管理员身份重启」。", "Remote keyboard and mouse input was blocked by an elevated window (UIPI). Click Restart as admin.";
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
    paused: "已暂停画面传输", "Stream paused";
    bar_screen: "屏幕", "Screen";
    bar_quality: "画质", "Quality";
    bar_input: "键鼠", "Input";
    bar_clipboard: "剪贴板", "Clipboard";
    bar_sound: "远端声音", "Audio";
    bar_fullscreen: "全屏", "Full screen";
    bar_more: "控制中心", "Controls";
    bar_settings: "设置", "Settings";
    bar_leave: "断开", "Leave";
    bar_exit_fullscreen: "退出全屏", "Exit full screen";
    bar_pin: "固定", "Pin";
    bar_fullscreen_key: "全屏\tCtrl+Alt+Enter", "Full screen\tCtrl+Alt+Enter";
    bar_exit_key: "退出全屏\tCtrl+Alt+Enter", "Exit full screen\tCtrl+Alt+Enter";
    bar_mute: "关闭声音", "Mute";
    bar_unmute: "开启声音", "Unmute";
    bar_release: "Ctrl+Alt+Esc 释放", "Ctrl+Alt+Esc to release";
    bar_time: "已连接", "Connected";
    bar_resumed: "已恢复画面传输", "Stream resumed";
    clipboard_send: "发送本机剪贴板文字", "Send local clipboard text";
    clipboard_get: "获取远端剪贴板文字", "Get remote clipboard text";
    clipboard_send_off: "发送本机剪贴板文字（对方未开放）", "Send text (unavailable)";
    clipboard_get_off: "获取远端剪贴板文字（对方未开放）", "Get text (unavailable)";
    clipboard_auto: "自动同步剪贴板", "Sync clipboard automatically";
    relative_mode: "相对鼠标", "Relative mouse";
    send_gamepad: "手柄转发", "Forward gamepad";
    gamepad_off: "手柄转发（当前会话不可用）", "Forward gamepad (unavailable)";
    special_caps: "独立转发 Caps Lock（短按切输入法，长按切大写）", "Forward Caps Lock separately (tap for input source, hold for caps)";
    tcp_port_mapping: "TCP 端口映射…", "TCP port mapping…";
    session_actions: "会话工具…", "Session tools…";
    pdf_print: "PDF 打印", "Print PDF";
    save_screenshot: "保存远端截图…", "Save remote screenshot…";
    annotate: "画面标注", "Annotate";
    clear_annotations: "清除标注", "Clear annotations";
    hold_to_talk: "按住 F8 说话", "Hold F8 to talk";
    listen: "接收远端语音", "Listen to remote voice";
    type_remote: "模拟键入…", "Type text…";
    stop_typing: "取消模拟键入", "Stop typing";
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
    all_devices: "全部设备", "All devices";
    connect_id: "通过设备 ID 连接", "Connect by device ID";
    unattended_pin: "无人值守密码", "Unattended access password";
    enter_pin: "输入被控设备上设置的六位数字密码。", "Enter the six-digit password set on the remote device.";
    invalid_pin: "密码不正确，请重新输入六位数字密码。", "Incorrect password. Enter the six-digit password again.";
    pin_cancelled: "已取消无人值守连接", "Unattended connection cancelled.";
    pin_locked: "密码尝试次数过多，请稍后再试。", "Too many password attempts. Try again later.";
    secret_label: "对方的验证码或固定密码", "Remote verification code or password";
    recent_devices: "最近设备", "Recent devices";
    inbox_overflow: "界面长时间未响应，为避免遗漏权限变化，已停止本次连接。", "The session stopped because the window could not keep up with permission changes.";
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
