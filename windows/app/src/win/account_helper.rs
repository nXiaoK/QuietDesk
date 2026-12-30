//! Embedded Go account helper binary staging, safe browser launch, and viewer endpoint dispatch.
use super::util::wide;
use quietdesk_core::PairingKey;
use quietdesk_core::error::{DeskError, Result as DeskResult};
use quietdesk_core::tls::{self, SecureStream};
use quietdesk_core::wire::Message;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use uuid::Uuid;
use windows::Win32::Storage::FileSystem::{FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_READ};
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
use windows::core::{PCWSTR, w};

type Answer<T> = std::result::Result<T, String>;

const HELPER_NAME: &str = "QuietDeskAccountHelper.exe";
const HELPER_IMAGE: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/QuietDeskAccountHelper.exe"));

pub(super) fn helper_root() -> io::Result<PathBuf> {
    std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|p| p.join("QuietDesk"))
        .ok_or_else(|| io::Error::other("缺少本地用户目录"))
}

// Keep this handle open through CreateProcess so a verified image cannot be rewritten or replaced during launch.
fn verified_helper(path: &Path, image: &[u8]) -> io::Result<Option<File>> {
    let mut file = match File::options().read(true).share_mode(FILE_SHARE_READ.0).custom_flags(FILE_FLAG_OPEN_REPARSE_POINT.0).open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    let metadata = file.metadata()?;
    if !metadata.is_file() || metadata.len() != image.len() as u64 {
        return Ok(None);
    }
    let mut buffer = [0; 64 * 1024];
    for expected in image.chunks(buffer.len()) {
        let chunk = &mut buffer[..expected.len()];
        file.read_exact(chunk)?;
        if chunk != expected {
            return Ok(None);
        }
    }
    Ok(Some(file))
}

pub(super) fn prepare_image(path: &Path, image: &[u8]) -> io::Result<File> {
    if let Some(file) = verified_helper(path, image)? {
        return Ok(file);
    }
    let temporary = path.with_extension(format!("{}.tmp", Uuid::new_v4()));
    let mut output = File::create_new(&temporary)?;
    let written = output.write_all(image);
    drop(output);
    let published = written.and_then(|_| fs::rename(&temporary, path));
    if published.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    if let Some(file) = verified_helper(path, image)? {
        return Ok(file);
    }
    published?;
    Err(io::Error::other("内置辅助程序校验失败"))
}

pub(super) fn spawn_helper(root: &Path, configure: impl FnOnce(&mut Command)) -> io::Result<Child> {
    fs::create_dir_all(root)?;
    // Windows Firewall associates the user's choice with the executable path, including across restarts.
    let path = root.join(HELPER_NAME);
    let _image = prepare_image(&path, HELPER_IMAGE)?;
    let mut command = Command::new(path);
    configure(&mut command);
    command
        .creation_flags(0x0800_0000) // CREATE_NO_WINDOW
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
}

pub(super) struct ViewerConnection {
    pub stream: SecureStream,
    pub initial_hello: Option<Message>,
    pub route: ViewerRoute,
}

use quietdesk_desktop_native::assistance::{Endpoint as AssistEndpoint, Media};
use std::sync::{Arc, Mutex};

pub(super) struct AssistLink {
    pub offer: AssistEndpoint,
    pub media: Arc<Mutex<Media>>,
}

pub(super) enum ViewerRoute {
    Assistance(Arc<AssistLink>),
    Direct,
    Account(Box<super::account_routes::ViewerRoute>),
    SelfHostedRelay(Box<super::account_synced_relay::Connection>),
}

/// Preserve the entered host for history and allocate transport connections for each attempt.
pub struct ViewerTarget(Endpoint);

enum Endpoint {
    Assistance(Arc<AssistLink>),
    Direct(String, u16, bool),
    Account(Box<super::account_routes::ViewerTarget>),
    SelfHostedRelay(Box<super::account_synced_relay::Target>),
}

impl From<(String, u16)> for ViewerTarget {
    fn from((address, port): (String, u16)) -> Self {
        Self(Endpoint::Direct(address, port, false))
    }
}

impl ViewerTarget {
    pub(super) fn assistance(offer: AssistEndpoint, media: Arc<Mutex<Media>>) -> Self {
        Self(Endpoint::Assistance(Arc::new(AssistLink { offer, media })))
    }
    pub(super) fn for_scope(mut self, only: bool) -> Self {
        match &mut self.0 {
            Endpoint::Direct(_, _, scope) => *scope = only,
            Endpoint::Account(target) => target.application_only = only,
            Endpoint::SelfHostedRelay(target) => target.application_only = only,
            Endpoint::Assistance(_) => {}
        }
        self
    }
    pub(super) fn application_only(&self) -> bool {
        match &self.0 {
            Endpoint::Direct(_, _, scope) => *scope,
            Endpoint::Account(target) => target.application_only,
            Endpoint::SelfHostedRelay(target) => target.application_only,
            Endpoint::Assistance(_) => false,
        }
    }
    pub(super) fn temporary(&self) -> bool {
        matches!(&self.0, Endpoint::Assistance(_))
    }
    pub(super) fn for_display_window(&self) -> Self {
        Self(match &self.0 {
            Endpoint::Assistance(link) => Endpoint::Assistance(link.clone()),
            Endpoint::Direct(address, port, only) => Endpoint::Direct(address.clone(), *port, *only),
            Endpoint::Account(target) => Endpoint::Account(Box::new(target.for_display_window())),
            Endpoint::SelfHostedRelay(target) => Endpoint::SelfHostedRelay(target.clone()),
        })
    }

    pub(super) fn account(target: super::account_routes::ViewerTarget) -> Self {
        Self(Endpoint::Account(Box::new(target)))
    }

    pub(super) fn relayed(target: super::account_synced_relay::Target) -> Self {
        Self(Endpoint::SelfHostedRelay(Box::new(target)))
    }

    pub(super) fn address_label(&self) -> String {
        match &self.0 {
            Endpoint::Assistance(_) => if super::localization::english() { "Temporary assistance" } else { "临时协助" }.into(),
            Endpoint::Direct(host, ..) => host.clone(),
            Endpoint::Account(target) => target.address(),
            Endpoint::SelfHostedRelay(target) => target.label(),
        }
    }

    pub(super) fn take_secret_required(&self) -> bool {
        if let Endpoint::Account(target) = &self.0 { target.take_secret_required() } else { false }
    }

    pub(super) async fn connect_selected(
        &self,
        selection: quietdesk_core::relay_choice::Selection,
        prompt: super::account_routes::PinPrompt<'_>,
    ) -> DeskResult<ViewerConnection> {
        let Endpoint::Account(target) = &self.0 else { return Err(DeskError::invalid("当前连接不支持选择中继")) };
        let (stream, hello, account) = target.connect_selected(selection, prompt).await?;
        Ok(ViewerConnection { stream, initial_hello: Some(hello), route: ViewerRoute::Account(Box::new(account)) })
    }

    pub(super) async fn connect_prepared(
        &self,
        key: Option<&PairingKey>,
        prompt: Option<super::account_routes::PinPrompt<'_>>,
    ) -> DeskResult<ViewerConnection> {
        if let Endpoint::Account(target) = &self.0 {
            let (stream, hello, account) = target.connect(prompt).await?;
            return Ok(ViewerConnection { stream, initial_hello: Some(hello), route: ViewerRoute::Account(Box::new(account)) });
        }
        if let Endpoint::Assistance(link) = &self.0 {
            let (stream, hello) = link.offer.connect().await?;
            return Ok(ViewerConnection { stream, initial_hello: Some(hello), route: ViewerRoute::Assistance(link.clone()) });
        }
        let key = key.ok_or_else(|| DeskError::invalid("连接需要配对码"))?;
        match &self.0 {
            Endpoint::Direct(host, port, true) => {
                let (stream, hello) = quietdesk_desktop_native::applications::direct(host, *port, key).await?;
                Ok(ViewerConnection { stream, initial_hello: Some(hello), route: ViewerRoute::Direct })
            }
            Endpoint::Direct(host, port, false) => {
                Ok(ViewerConnection { stream: tls::dial_device(host, *port, key, None).await?, initial_hello: None, route: ViewerRoute::Direct })
            }
            Endpoint::SelfHostedRelay(target) => {
                let (stream, hello, route) = target.connect(key).await?;
                Ok(ViewerConnection { stream, initial_hello: Some(hello), route: ViewerRoute::SelfHostedRelay(Box::new(route)) })
            }
            Endpoint::Account(_) | Endpoint::Assistance(_) => unreachable!("handled above"),
        }
    }
}

fn valid_web_url(raw: &str, base_url: &str) -> Answer<String> {
    let url = raw.trim();
    let base = base_url.trim().trim_end_matches('/');
    if url.is_empty() || url.len() > 2048 || url.bytes().any(|b| b.is_ascii_control() || b.is_ascii_whitespace()) {
        return Err("网页地址无效".into());
    }
    let allowed_scheme = url.starts_with("https://") || url.starts_with("http://127.0.0.1:") || url.starts_with("http://localhost:");
    if !allowed_scheme {
        return Err("仅允许打开 HTTPS 账号服务页面".into());
    }
    let after_scheme = url.split_once("://").map(|(_, rest)| rest).unwrap_or("");
    let authority = after_scheme.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return Err("网页地址格式无效".into());
    }
    if !base.is_empty() {
        let base_origin =
            base.split_once("://").map(|(scheme, rest)| format!("{scheme}://{}", rest.split(['/', '?', '#']).next().unwrap_or(""))).unwrap_or_default();
        let same_origin =
            url == base_origin || url.strip_prefix(&base_origin).is_some_and(|rest| rest.starts_with('/') || rest.starts_with('?') || rest.starts_with('#'));
        if !same_origin {
            return Err("网页地址与当前账号服务器不一致".into());
        }
    }
    Ok(url.to_owned())
}

pub(super) fn open_auth(raw: &str, base_url: &str) -> Answer<()> {
    let url = valid_web_url(raw, base_url)?;
    let result = unsafe { ShellExecuteW(None, w!("open"), PCWSTR(wide(&url).as_ptr()), PCWSTR::null(), PCWSTR::null(), SW_SHOWNORMAL) };
    if (result.0 as isize) <= 32 {
        return Err("无法打开浏览器页面".into());
    }
    Ok(())
}
