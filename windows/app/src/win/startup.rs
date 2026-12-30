//! Read the same Run entry as the installer. Only a registration for this copy can be changed here.
use super::account::{AccountSlot, Membership};
use super::desktop_session::DesktopLease;
use super::localization::Message;
use super::settings::{LoginSharing, Settings, existing_device_id};
use super::util::{from_wide, wide};
use std::io;
use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND};
use windows::Win32::System::Registry::{HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, REG_SZ, RRF_RT_REG_SZ, RegDeleteKeyValueW, RegGetValueW, RegSetKeyValueW};
use windows::core::{PCWSTR, w};

const RUN: PCWSTR = w!("Software\\Microsoft\\Windows\\CurrentVersion\\Run");
const NAME: PCWSTR = w!("QuietDesk");
pub(super) const BACKGROUND: &str = "--background";

/// Applies only to the first listener restored by Windows at user sign-in.
/// The service heartbeat and ordinary manual listeners never create one.
#[derive(Clone)]
pub(super) struct LoginRestore {
    consent: LoginSharing,
    protected_code: Option<String>,
    desktop: Option<DesktopLease>,
}

impl LoginRestore {
    pub(super) fn new(consent: &LoginSharing, settings: &Settings) -> Self {
        let protected_code = if consent.account.is_none() { settings.host_code.clone() } else { None };
        Self { consent: consent.clone(), protected_code, desktop: None }
    }

    pub(super) fn prepare(&mut self, account: &AccountSlot) -> Result<(), Message> {
        self.desktop = Some(DesktopLease::acquire());
        self.check(account)
    }

    pub(super) fn check(&self, account: &AccountSlot) -> Result<(), Message> {
        self.check_startup(Startup::current(), account)
    }

    fn check_startup(&self, startup: Startup, account: &AccountSlot) -> Result<(), Message> {
        if !startup.enabled() {
            return Err(if startup == Startup::Unavailable { Message::login_unavailable } else { Message::sharing_login_changed });
        }
        let desktop = self.desktop.as_ref().ok_or(Message::sharing_desktop_wait)?;
        desktop.check().map_err(|_| Message::sharing_desktop_wait)?;
        let member = self.consent.account.as_ref().and_then(|_| account.get()?.current_snapshot()?.membership());
        self.validate(&Settings::load(), existing_device_id(), member.as_ref())?;
        // Reading preferences, membership and identity may span a desktop switch.
        desktop.check().map_err(|_| Message::sharing_desktop_wait)
    }

    fn validate(&self, settings: &Settings, device: Option<uuid::Uuid>, member: Option<&Membership>) -> Result<(), Message> {
        let current = &settings.login_sharing;
        if device != Some(self.consent.device) || current.as_ref() != Some(&self.consent) {
            return Err(Message::sharing_login_changed);
        }
        if let Some(expected) = &self.consent.account {
            if member != Some(expected) {
                return Err(Message::sharing_account_ended);
            }
        } else if self.protected_code.is_none() || settings.host_code != self.protected_code {
            return Err(Message::sharing_login_changed);
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Startup {
    Off,
    User,
    AllUsers,
    OtherCopy,
    Unavailable,
}

impl Startup {
    pub fn enabled(self) -> bool {
        matches!(self, Self::User | Self::AllUsers)
    }

    pub fn editable(self) -> bool {
        matches!(self, Self::User | Self::Off)
    }

    pub fn current() -> Self {
        registration().map(|(state, _)| state).unwrap_or(Self::Unavailable)
    }
}

fn read(root: HKEY) -> io::Result<Option<String>> {
    let mut data = [0u16; 1024];
    let mut size = size_of_val(&data) as u32;
    let status = unsafe { RegGetValueW(root, RUN, NAME, RRF_RT_REG_SZ, None, Some(data.as_mut_ptr().cast()), Some(&mut size)) };
    if matches!(status, ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND) {
        return Ok(None);
    }
    status.ok()?;
    Ok(Some(from_wide(&data)))
}

fn classify(exe: &str, user: Option<&str>, machine: Option<&str>) -> Startup {
    let quoted = format!("\"{exe}\"");
    let background = format!("{quoted} {BACKGROUND}");
    let ours = |value: &str| [exe, &quoted, &background].iter().any(|cmd| cmd.eq_ignore_ascii_case(value.trim()));
    if machine.is_some_and(ours) {
        Startup::AllUsers
    } else if user.is_some_and(ours) {
        Startup::User
    } else if user.is_some() || machine.is_some() {
        Startup::OtherCopy
    } else {
        Startup::Off
    }
}

fn registration() -> io::Result<(Startup, String)> {
    let exe = std::env::current_exe()?;
    let exe = exe.to_str().ok_or_else(|| io::Error::other("无效的程序路径"))?;
    let state = classify(exe, read(HKEY_CURRENT_USER)?.as_deref(), read(HKEY_LOCAL_MACHINE)?.as_deref());
    Ok((state, format!("\"{exe}\" {BACKGROUND}")))
}

pub(super) fn set(enabled: bool) -> io::Result<()> {
    let (state, command) = registration()?;
    if !state.editable() {
        return Err(io::Error::other("自启动项由其他安装管理"));
    }
    if enabled {
        let command = wide(&command);
        if command.len() > 260 {
            return Err(io::Error::other("程序路径超过 Windows 自启动长度限制"));
        }
        unsafe { RegSetKeyValueW(HKEY_CURRENT_USER, RUN, NAME, REG_SZ.0, Some(command.as_ptr().cast()), size_of_val(command.as_slice()) as u32) }.ok()?;
    } else if state == Startup::User {
        unsafe { RegDeleteKeyValueW(HKEY_CURRENT_USER, RUN, NAME) }.ok()?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    fn pairing() -> (Settings, LoginSharing) {
        let consent = LoginSharing { device: Uuid::new_v4(), account: None };
        let mut settings = Settings::default();
        settings.login_sharing = Some(consent.clone());
        settings.host_code = Some("protected-test-value".to_string());
        (settings, consent)
    }

    #[test]
    fn login_restore_without_a_desktop_or_our_startup_entry_stays_closed() {
        let (settings, consent) = pairing();
        let pending = LoginRestore::new(&consent, &settings);
        let account = AccountSlot::default();
        for startup in [Startup::Off, Startup::OtherCopy] {
            assert!(matches!(pending.check_startup(startup, &account), Err(Message::sharing_login_changed)));
        }
        assert!(matches!(pending.check_startup(Startup::Unavailable, &account), Err(Message::login_unavailable)));
        for startup in [Startup::AllUsers, Startup::User] {
            assert!(matches!(pending.check_startup(startup, &account), Err(Message::sharing_desktop_wait)));
        }
    }

    #[test]
    fn login_restore_rechecks_identity_and_the_original_pairing_authorization() {
        let (mut settings, consent) = pairing();
        let device = Some(consent.device);
        let ordinary = LoginRestore::new(&consent, &settings);
        assert!(ordinary.validate(&settings, device, None).is_ok());
        assert!(ordinary.validate(&settings, None, None).is_err());
        assert!(ordinary.validate(&settings, Some(Uuid::new_v4()), None).is_err());
        settings.host_code = Some("another-protected-test-value".to_string());
        assert!(ordinary.validate(&settings, device, None).is_err());
        settings.host_code = None;
        let missing = LoginRestore::new(&consent, &settings);
        assert!(missing.validate(&settings, device, None).is_err());
    }

    #[test]
    fn login_restore_never_uses_a_pairing_code_when_the_original_account_changes() {
        let (mut settings, mut consent) = pairing();
        let device = Some(consent.device);
        let mut snapshot = super::super::account::Snapshot::default();
        snapshot.phase = super::super::account::Phase::LoggedIn;
        snapshot.account = Some(super::super::account::Profile { id: Uuid::new_v4(), username: "user".into(), name: "User".into() });
        consent.account = snapshot.membership();
        settings.login_sharing = Some(consent.clone());
        let pending = LoginRestore::new(&consent, &settings);
        assert!(pending.validate(&settings, device, snapshot.membership().as_ref()).is_ok());
        assert!(matches!(pending.validate(&settings, device, None), Err(Message::sharing_account_ended)));
        snapshot.account.as_mut().unwrap().id = Uuid::new_v4();
        assert!(matches!(pending.validate(&settings, device, snapshot.membership().as_ref()), Err(Message::sharing_account_ended)));
        settings.login_sharing = None;
        assert!(matches!(pending.validate(&settings, device, consent.account.as_ref()), Err(Message::sharing_login_changed)));
    }

    #[test]
    fn recognizes_only_this_copy_with_the_installer_or_legacy_command() {
        let exe = r"C:\Program Files\QuietDesk\QuietDesk.exe";
        let legacy = format!("\"{exe}\"");
        let background = format!("{legacy} --background");
        assert_eq!(classify(exe, None, None), Startup::Off);
        assert_eq!(classify(exe, Some(&legacy), None), Startup::User);
        assert_eq!(classify(exe, Some(&background.to_lowercase()), None), Startup::User);
        assert_eq!(classify(exe, None, Some(&background)), Startup::AllUsers);
        assert!(!Startup::AllUsers.editable());
        for other in [r"D:\QuietDesk.exe", &format!("{legacy} --unexpected"), &format!("{exe}.bak")] {
            assert_eq!(classify(exe, Some(other), None), Startup::OtherCopy);
            assert!(!classify(exe, Some(other), None).editable());
        }
    }
}
