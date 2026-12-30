use super::*;
use crate::shortcuts::{ShortcutChord, ShortcutSettings, key_name_for_vk};
use crate::win::update::UpdaterState;
use quietdesk_core::update::rollout::Channel as UpdateChannel;
use rpc::UpdateStep;

fn binding(index: usize, chord: &ShortcutChord) -> rpc::Binding {
    let names = ["Cycle devices", "Connect to selection", "Toggle full screen", "Next display", "Send Ctrl+Alt+Del", "Mute or unmute", "File center"];
    let key = (0u16..=255).find(|key| key_name_for_vk(*key).is_some_and(|name| name.eq_ignore_ascii_case(&chord.key)));
    rpc::Binding {
        id: index.to_string(),
        name: t(ShortcutSettings::LABELS[index], names[index]).into(),
        chord: key.map(|key| rpc::Chord { key, ctrl: chord.ctrl, alt: chord.alt, shift: chord.shift, meta: false }),
        display: Some(chord.accelerator_text()),
    }
}

fn shortcut(settings: &ShortcutSettings, change: rpc::ShortcutChange) -> Result<(usize, ShortcutChord), Failure> {
    let index = change.id.parse::<usize>().ok().filter(|i| settings.get(*i).is_some()).ok_or("stale")?;
    let invalid = || Failure::field("chord", t("请使用 Ctrl、Alt 组合键或 F1–F12。", "Use Ctrl or Alt with a key, or F1–F12."));
    let key = change.chord.filter(|chord| !chord.meta).ok_or_else(invalid)?;
    let chord = ShortcutChord::from_vk(key.ctrl, key.alt, key.shift, key.key)
        .map_err(|message| {
            let en = match key.key {
                0x77 if !key.ctrl && !key.alt && !key.shift => "F8 is reserved for push-to-talk.",
                0x1b if key.ctrl && key.alt && !key.shift => "Ctrl+Alt+Esc is reserved for releasing remote control.",
                _ => "Use a supported key with Ctrl or Alt, or F1–F12.",
            };
            Failure::field("chord", t(message, en))
        })?
        .ok_or_else(invalid)?;
    settings.clone().set(index, chord.clone()).map_err(|e| Failure::field("chord", t(e, "That shortcut is already in use.")))?;
    Ok((index, chord))
}

impl Panels {
    pub(super) fn preferences(main: &Main) -> rpc::SettingsState {
        let settings = &main.settings;

        rpc::SettingsState {
            mac: None,
            pc: Some(rpc::PCPreferences {
                quality: settings.viewer_quality,
                control_as_command: settings.pc_modifiers != PcModifierMapping::Standard,
                command_as_control: settings.mac_modifiers == MacModifierMapping::CommandAsControl,
                prefer_lan: settings.prefer_lan_direct,
                curtain: settings.privacy_curtain,
            }),
            qualities: VIEWER_QUALITIES.iter().map(|(label, _)| label.text().into()).collect(),
            language: Some(settings.language.clone()),
            bindings: (0..ShortcutSettings::COUNT).filter_map(|i| settings.shortcuts.get(i).map(|chord| binding(i, chord))).collect(),
            exceptions: vec![],
            exception_limit: 0,
            can_clear: false,
            sessions: vec![],
            privacy: None,
        }
    }

    pub(super) fn change_preferences(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        match operation {
            Operation::OpenReceivedFiles => main.apply_settings_actions([SettingsAction::OpenReceiveDir]),
            Operation::SetLanguage(input) => {
                if !matches!(input.id.as_str(), "" | "zh-CN" | "en") {
                    return Err(Failure::field("language", t("请重新选择语言。", "Select a language.")));
                }
                let mut saved = main.settings.clone();
                saved.language = input.id;
                saved.save().map_err(|_| "failed")?;
                main.settings = saved;
                self.message = Some(L::language_restart.text().into());
            }
            Operation::SavePcPreferences(input) => {
                if input.quality >= VIEWER_QUALITIES.len() {
                    return Err(Failure::field("quality", t("请选择有效的画质档位。", "Select a quality preset.")));
                }
                let mut saved = main.settings.clone();
                saved.viewer_quality = input.quality;
                saved.pc_modifiers = if input.control_as_command { PcModifierMapping::ControlAsCommand } else { PcModifierMapping::Standard };
                saved.mac_modifiers = if input.command_as_control { MacModifierMapping::CommandAsControl } else { MacModifierMapping::Standard };
                saved.save().map_err(|_| "failed")?;
                main.settings = saved;
                if input.prefer_lan != main.settings.prefer_lan_direct {
                    main.apply_settings_actions([SettingsAction::TogglePreferLanDirect]);
                }
                if input.curtain != main.settings.privacy_curtain {
                    main.apply_settings_actions([SettingsAction::TogglePrivacyCurtain]);
                }
                self.message = Some(t("设置已保存。", "Settings saved.").into());
            }
            Operation::ResetShortcuts => main.apply_settings_actions([SettingsAction::ResetShortcuts]),
            Operation::AssignShortcut(input) => {
                let (index, chord) = shortcut(&main.settings.shortcuts, input)?;
                main.apply_settings_actions([SettingsAction::SetShortcut(index, chord)]);
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }

    pub(super) fn updates(main: &Main) -> rpc::UpdateState {
        let updater = &main.updater;
        let connected = main.host_activity.connected();
        let target = format!("{}:{:?}:{}:{connected}", updater.config.channel.name(), updater.state, updater.manifest.as_ref().map_or(0, |m| m.build));
        let mut steps = Vec::new();
        let mut details = updater.status_text.clone();
        let primary = (updater.state != UpdaterState::Installing).then(|| {
            steps.push(UpdateStep::Apply);
            updater.action_button_label(connected).to_string()
        });
        if let Some(manifest) = updater.manifest.as_ref() {
            let notes = manifest.notes.as_deref().filter(|s| !s.trim().is_empty()).unwrap_or(L::no_update_notes.text());
            details.push_str(&format!("\n{} · Build {}\n\n{notes}", manifest.published_at, manifest.build));
            steps.push(UpdateStep::OpenRelease);
            if !updater.busy() && updater.state == UpdaterState::Available {
                steps.push(UpdateStep::Skip);
            }
        }
        if !updater.busy() && updater.config.enabled() {
            steps.push(if updater.config.channel == UpdateChannel::Stable { UpdateStep::UseBeta } else { UpdateStep::UseStable });
        }
        rpc::UpdateState {
            channel: Some(updater.config.channel.name().into()),
            target,
            version: updater.manifest.as_ref().map(|manifest| manifest.version.clone()),
            details,
            connected,
            steps,
            primary,
            restarts: updater.state == UpdaterState::Ready || (updater.state == UpdaterState::Available && !connected && updater.manual_release_url.is_none()),
            automatic: rpc::AutoUpdate { check: main.settings.auto_check_updates, install: main.settings.auto_install_updates },
        }
    }

    pub(super) fn change_updates(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        match operation {
            Operation::SetAutoUpdate(input) => {
                let turn_off = main.settings.auto_check_updates && !input.check;
                if input.check != main.settings.auto_check_updates {
                    main.apply_settings_actions([SettingsAction::ToggleAutoCheckUpdates]);
                }
                if !turn_off && input.install != main.settings.auto_install_updates {
                    main.apply_settings_actions([SettingsAction::ToggleAutoInstallUpdates]);
                }
            }
            Operation::UpdateApp(input) => {
                let live = Self::updates(main);
                if live.target != input.target || !live.steps.contains(&input.step) {
                    return Err("stale".into());
                }
                match input.step {
                    UpdateStep::Apply => main.run_update_action(),
                    UpdateStep::UseBeta | UpdateStep::UseStable => {
                        let mut next = main.settings.clone();
                        next.update_channel = if input.step == UpdateStep::UseBeta { UpdateChannel::Beta } else { UpdateChannel::Stable };
                        next.last_update_check = None;
                        next.last_failed_update_check = None;
                        next.save().map_err(|_| "failed")?;
                        main.settings = next;
                        main.updater.set_channel(main.settings.update_channel);
                        main.updater.start_check(main.window, WM_UPDATE_EVENT, true);
                    }
                    UpdateStep::OpenRelease => {
                        let release = main.updater.manifest.as_ref().ok_or("stale")?;
                        crate::win::update::open_verified_release_url(&release.release_notes_url).map_err(Failure::reason)?;
                    }
                    UpdateStep::Skip => {
                        let release = main.updater.manifest.as_ref().ok_or("stale")?;
                        let mut next = main.settings.clone();
                        next.skip_version(main.updater.config.channel, release.version.clone());
                        next.save().map_err(|_| "failed")?;
                        main.settings = next;
                        main.updater.manifest = None;
                        main.updater.state = UpdaterState::Idle;
                        let version = &main.updater.config.current_version;
                        main.updater.status_text = format!("{} · QuietDesk {version}", t("已跳过该版本", "Version skipped"));
                    }
                    _ => return Err("stale".into()),
                }
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }
}

#[test]
fn recorded_combinations_are_checked_against_live_shortcuts() {
    let settings = ShortcutSettings::default();
    let change = |key, ctrl, alt| rpc::ShortcutChange { id: "0".into(), chord: Some(rpc::Chord { key, ctrl, alt, shift: false, meta: false }) };
    for invalid in [change(0x77, false, false), change(0x1b, true, true), change(0x0D, true, false)] {
        assert_eq!(shortcut(&settings, invalid).err().unwrap().field.as_deref(), Some("chord"));
    }
    let (i, chord) = shortcut(&settings, change(0x51, true, true)).ok().unwrap();
    assert_eq!(i, 0);
    assert_eq!(chord.accelerator_text(), "Ctrl+Alt+Q");
}
