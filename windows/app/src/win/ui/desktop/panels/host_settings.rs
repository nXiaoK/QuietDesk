use super::*;
use crate::unattended_install::{Ownership, unattended_owner};
use crate::win::share_password::{scope, seal};
use quietdesk_core::account::AccountBridge;
use rpc::{AccessStep, BootState};

fn background(settings: &Settings, startup: Startup) -> rpc::BackgroundPrefs {
    rpc::BackgroundPrefs {
        login: startup.enabled(),
        auto_share: settings.auto_share,
        prevent_sleep: settings.prevent_sleep_on_external_power,
        minimize: None,
        bonjour: None,
        lock: Some(settings.lock_on_disconnect),
    }
}

fn uninstalled() -> BootState {
    BootState {
        enabled: false,
        can_enable: false,
        can_disable: false,
        note: t("仅在使用安装包为所有用户安装到 Program Files 后可用。", "Install for all users in Program Files to enable this service.").into(),
    }
}

fn boot_state() -> BootState {
    if crate::unattended_install::unattended_executable().is_none() {
        return uninstalled();
    }
    let details = t(
        "需要本机管理员授权。仅限同账号设备，首次连接需六位密码。",
        "Requires local administrator approval. Devices on this account must provide the PIN on first connection.",
    )
    .to_owned();
    match unattended_owner() {
        Ok(Ownership::Current) => BootState { enabled: true, can_enable: false, can_disable: true, note: details },
        Ok(Ownership::Missing) => BootState { enabled: false, can_enable: true, can_disable: false, note: details },
        Ok(Ownership::Other) => BootState { enabled: true, can_enable: false, can_disable: false, note: L::boot_other.text().into() },
        Err(_) => BootState { enabled: false, can_enable: false, can_disable: false, note: L::boot_unknown.text().into() },
    }
}

fn pin(input: &rpc::AccessChange) -> Result<&str, Failure> {
    let value = input
        .pin
        .as_deref()
        .filter(|s| s.len() == 6 && s.bytes().all(|b| b.is_ascii_digit()))
        .ok_or_else(|| Failure::field("pin", t("请输入六位数字密码。", "Enter a six-digit PIN.")))?;
    if input.confirm.as_deref() != Some(value) {
        return Err(Failure::field("confirm", t("两次密码不一致。", "The PINs do not match.")));
    }
    Ok(value)
}

impl Panels {
    pub(super) fn quality(main: &Main) -> rpc::QualityState {
        let quality = rpc::QualityPrefs { preset: main.settings.quality_limit_index().to_string(), edge: None, fps: None, bitrate: None };
        let en =
            ["Smooth (1920 / 60 fps / 20 Mbps)", "Balanced (2560 / 60 fps / 30 Mbps)", "HD (3840 / 60 fps / 60 Mbps)", "Original (Native / 60 fps / 100 Mbps)"];
        let presets =
            QUALITY_LIMITS.iter().enumerate().map(|(index, (name, _))| rpc::OptionName { id: index.to_string(), name: t(name, en[index]).into() }).collect();
        rpc::QualityState {
            quality,
            presets,
            edges: vec![],
            frame_rates: vec![],
            bitrates: vec![],
            native_edge: None,
            background: background(&main.settings, main.startup),
            editable: main.startup.editable(),
            needs_approval: false,
            hint: Some(main.startup_hint().into()),
        }
    }

    pub(super) fn change_quality(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        match operation {
            Operation::SetQuality(input) => {
                let index = input
                    .preset
                    .parse::<usize>()
                    .ok()
                    .filter(|i| *i < QUALITY_LIMITS.len())
                    .ok_or_else(|| Failure::field("preset", t("画质预设不可用。", "This quality preset is unavailable.")))?;
                main.apply_quality_limit(index);
            }
            Operation::SetBackground(input) => {
                let lock = input.lock.ok_or("stale")?;
                if input.minimize.is_some() || input.bonjour.is_some() {
                    return Err("stale".into());
                }
                if input.login != main.startup.enabled() {
                    if !main.startup.editable() {
                        return Err("stale".into());
                    }
                    main.set_startup(input.login);
                }
                for (new, old, action) in [
                    (input.auto_share, main.settings.auto_share, SettingsAction::ToggleAutoShare),
                    (input.prevent_sleep, main.settings.prevent_sleep_on_external_power, SettingsAction::TogglePreventSleep),
                    (lock, main.settings.lock_on_disconnect, SettingsAction::ToggleLockOnDisconnect),
                ] {
                    if new != old {
                        main.apply_settings_actions([action]);
                    }
                }
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }

    pub(super) fn access(&self, main: &Main) -> rpc::AccessState {
        let mut access = rpc::AccessState {
            key: None,
            configured: false,
            expired: false,
            can_expire: false,
            expires_at: None,
            blocked: true,
            note: t("账号已变化，请先重新登录。", "The account changed. Sign in again.").into(),
            warning: None,
            boot: None,
        };
        let Some(state) = main.account.get().and_then(|a| a.current_snapshot()) else {
            return access;
        };
        let Some(owner) = state.membership().filter(|m| self.owner.as_ref() == Some(m)) else {
            return access;
        };
        access.configured = main.settings.share_passwords.contains_key(&scope(&owner));
        access.blocked = main.account_ui.dirty
            || main.host_activity.connected()
            || self.access_context
                != Some((state.directory_epoch, state.helper_generation, state.settings.account_direct, state.settings.confirm_account_direct));
        access.note = if access.blocked {
            t("请结束被控会话并在本机重新打开此页面。", "End remote control and reopen locally.")
        } else if !state.settings.account_direct {
            L::share_pin_direct_off.text()
        } else if state.settings.confirm_account_direct {
            L::share_pin_confirm.text()
        } else {
            L::share_pin_automatic.text()
        }
        .into();
        access.warning = Some(L::share_pin_warning.text().into());
        let boot = boot_state();
        access.key = Some(format!("{}:{}:{}:{}", self.token, access.configured, boot.can_enable, boot.can_disable));
        access.boot = Some(boot);
        access
    }

    pub(super) fn change_access(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        let Operation::ChangeAccess(input) = operation else {
            return Err("stale".into());
        };
        let live = self.access(main);
        if live.blocked || live.key.as_ref() != Some(&input.key) || input.expires_at.is_some() {
            return Err("stale".into());
        }
        let account = main.account.get().ok_or("stale")?;
        let state = account.current_snapshot().ok_or("stale")?;
        let member = state.membership().filter(|m| self.owner.as_ref() == Some(m)).ok_or("stale")?;
        let activity = main.host_activity.clone();
        let _local = activity.begin_account_consent().ok_or("busy")?;
        let desktop = DesktopLease::acquire();
        if main.account_ui.dirty
            || desktop.initial_status().is_err()
            || self.access_context
                != Some((state.directory_epoch, state.helper_generation, state.settings.account_direct, state.settings.confirm_account_direct))
        {
            return Err("stale".into());
        }
        match input.step {
            AccessStep::Save => {
                let next = seal(pin(&input)?, &scope(&member)).ok_or("failed")?;
                main.save_share_password(&member, &state, &desktop, Some(next))?;
            }
            AccessStep::Revoke if live.configured => main.save_share_password(&member, &state, &desktop, None)?,
            AccessStep::EnableBoot if live.boot.as_ref().is_some_and(|boot| boot.can_enable) && matches!(unattended_owner(), Ok(Ownership::Missing)) => {
                let pin = pin(&input)?;
                let response = account.request("account.enroll.createLink", json!({})).map_err(|_| "failed")?;
                if desktop.check().is_err() || account.current_snapshot().and_then(|s| s.membership()).as_ref() != Some(&member) {
                    return Err("stale".into());
                }
                let link = response["link"].as_str().ok_or("failed")?;
                if !crate::win::unattended::request_enable(main.window, link, pin) {
                    return Err("failed".into());
                }
            }
            AccessStep::DisableBoot if live.boot.as_ref().is_some_and(|boot| boot.can_disable) && matches!(unattended_owner(), Ok(Ownership::Current)) => {
                if !crate::win::unattended::request_disable(main.window) {
                    return Err("failed".into());
                }
            }
            _ => return Err("stale".into()),
        }
        self.token = Uuid::new_v4().to_string();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn real_sleep_preference_and_startup_availability_are_rendered() {
        for enabled in [true, false] {
            let mut settings = Settings::default();
            settings.prevent_sleep_on_external_power = enabled;
            assert!(!Startup::Unavailable.editable());
            assert_eq!(background(&settings, Startup::Unavailable).prevent_sleep, enabled);
        }
    }

    #[test]
    fn no_unattended_setup_outside_an_installed_copy() {
        let boot = uninstalled();
        assert!(!boot.can_enable && !boot.can_disable && boot.note.contains("Program Files"));
    }

    #[test]
    fn unattended_pins_are_six_ascii_digits() {
        let mut value =
            rpc::AccessChange { key: "test".into(), step: AccessStep::Save, pin: Some("012345".into()), confirm: Some("012345".into()), expires_at: None };
        assert_eq!(pin(&value).ok(), Some("012345"));
        for invalid in ["", "12345", "1234567", "12X456", "１２３４５６"] {
            value.pin = Some(invalid.into());
            assert_eq!(pin(&value).err().unwrap().field.as_deref(), Some("pin"));
        }
        value.pin = Some("111111".into());
        assert_eq!(pin(&value).err().unwrap().field.as_deref(), Some("confirm"));
    }
}
