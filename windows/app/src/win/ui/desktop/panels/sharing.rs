use super::*;
use rpc::{PairStep, ViewerStep};
mod visitor;
pub(super) use visitor::{Review, SessionTools};

fn addresses() -> Vec<String> {
    ConnectionInvitation::local_addresses(Some(&computer_name()))
}

impl Panels {
    fn pairing(&self, main: &Main) -> rpc::SharingCode {
        let port = share_qr_port(main.settings.port, &main.account_share);
        let available = main.settings.host_code.is_some() && !matches!(main.requested_share, Some(ShareAccess::Account(_))) && port.is_some();
        let endpoints = addresses()
            .into_iter()
            .map(|address| {
                let host = if address.contains(':') { format!("[{address}]") } else { address.clone() };
                let label = port.map_or(host.clone(), |p| format!("{host}:{p}"));
                rpc::ShareAddress { address, label }
            })
            .collect::<Vec<_>>();
        let mut result = rpc::SharingCode { available, can_restore: false, endpoints, qr_address: None, qr: None };
        if available
            && let Some(address) = self.qr_address.as_ref()
            && self.code_time.is_some_and(|time| time.elapsed() < Duration::from_secs(60))
            && result.endpoints.iter().any(|entry| entry.address == *address)
            && let (Some(port), Some(key)) = (port, main.saved_host_key())
            && let Ok(invite) = ConnectionInvitation::new(address, port, &key)
        {
            result.qr_address = Some(address.clone());
            result.qr = profile::qr_bits(&invite.text());
        }
        result
    }

    fn host_options(main: &Main) -> (rpc::HostOptions, Vec<rpc::OptionName>) {
        let displays = shared_display_choices(&main.displays, main.active_display, main.settings.shared_display);
        let value = |item: &SharedDisplayChoice| item.id.map_or_else(|| "primary".to_string(), |id| id.to_string());
        let display = displays.iter().find(|item| item.selected).map(value);
        let displays = displays.iter().map(|item| rpc::OptionName { id: value(item), name: item.label.clone() }).collect();
        let settings = rpc::HostOptions {
            port: if main.account_share.sharing { main.account_share.port } else { main.settings.port },
            display,
            control: main.settings.allow_control,
            lock_next: Some(main.lock_next),
            bind: None,
            session_mic: None,
        };
        (settings, displays)
    }

    fn guests(main: &Main) -> Vec<rpc::LiveVisitor> {
        let owner = main.participants.iter().find(|p| p.controls).map(|p| p.id);
        let assignment = crate::session_runtime::offer_input_assignment(
            main.settings.allow_control,
            main.host_input_pending,
            main.participants.iter().map(|p| (p.controls, p.deny_control)),
        );
        main.participants
            .iter()
            .map(|p| rpc::LiveVisitor {
                id: p.id.to_string(),
                name: p.name.clone(),
                status: if p.controls { t("控制中", "Controlling") } else { t("仅观看", "View only") }.into(),
                controls: p.controls,
                can_change: main.settings.allow_control && !main.host_input_pending && !p.deny_control && (owner.is_some() || assignment),
                tools: main.extension_tools.owner == Some(p.id),
                note: main.current_offer(p.id).is_some(),
                display: p.controls && !main.host_input_pending,
            })
            .collect()
    }

    pub(super) fn sharing(&mut self, main: &Main) -> rpc::HostState {
        let running = main.requested_share.is_some();
        let status = [main.host_status.as_str(), main.viewer_name.as_deref().unwrap_or_default(), main.session_status.as_str(), main.privilege_status()]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(" · ");
        let (settings, displays) = Self::host_options(main);
        let (trusted, alert) = match ApprovedConnections::for_account().and_then(|store| store.viewers()) {
            Ok(list) => (list.into_iter().map(|v| rpc::TrustedViewer { id: v.id.to_string(), name: v.name, approved_at: None }).collect(), None),
            Err(error) => (vec![], Some(error.to_string())),
        };
        let visitors = Self::guests(main);
        rpc::HostState {
            status,
            alert,
            settings,
            displays,
            locked: running,
            changing_display: false,
            can_stop: running,
            password_needed: false,
            lock_armed: running && main.end_lock.as_ref().is_some_and(|choice| choice.is_armed()),
            badge: self.badge(main),
            pairing: self.pairing(main),
            visitors,
            trusted,
            can_present: false,
            presenting: false,
            audience: 0,
            maximum: 0,
            endpoint: None,
            applications: None,
            tools: self.session_tools(main),
            desktop_share: None,
        }
    }

    fn configure(&mut self, main: &mut Main, input: rpc::DisplaySettings) -> Result<(), Failure> {
        let running = main.requested_share.is_some();
        let options = input.settings;
        let (live, displays) = Self::host_options(main);
        let lock = options.lock_next.ok_or("stale")?;
        if options.port == 0 {
            return Err(Failure::field("port", t("端口须为 1 到 65535。", "Use a port from 1 to 65535.")));
        }
        if running && (input.start || options.port != live.port || lock != main.lock_next) {
            return Err("stale".into());
        }
        if options.display != live.display {
            let display = options.display.as_ref().filter(|id| displays.iter().any(|d| d.id == **id)).ok_or("stale")?;
            let selected = if display == "primary" { None } else { Some(display.parse().map_err(|_| "stale")?) };
            main.select_shared_display(selected);
        }
        if !running {
            main.settings.port = options.port;
            main.lock_next = lock;
        }
        if main.settings.allow_control != options.control {
            main.set_control_enabled(options.control);
        }
        main.save();
        if input.start {
            main.toggle_sharing();
            if main.requested_share.is_none() {
                return Err("failed".into());
            }
            if let Some(id) = main.account.get().and_then(|a| a.current_snapshot()).and_then(|s| s.id_connect.clone()) {
                self.id_code = Some((id.code_issued_at, Instant::now()));
            }
        }
        Ok(())
    }

    fn pair(&mut self, main: &mut Main, input: rpc::PairRequest) -> Result<(), Failure> {
        let current = self.pairing(main);
        match input.step {
            PairStep::Generate if main.requested_share.is_none() => {
                main.new_host_key().ok_or("failed")?;
                self.hide_codes();
            }
            PairStep::Copy if current.available => {
                let key = main.saved_host_key().ok_or("failed")?;
                clipboard::set_text(&key.code()).map_err(|_| "failed")?;
                self.message = Some(t("已复制配对码。", "Pairing code copied.").into());
            }
            PairStep::HideQr => {
                self.qr_address = None;
                self.code_time = None;
            }
            PairStep::CopyInvite | PairStep::ShowQr if current.available => {
                let (address, port) = validate_invitation(&current, &input, share_qr_port(main.settings.port, &main.account_share))?;
                let key = main.saved_host_key().ok_or("stale")?;
                let invite = ConnectionInvitation::new(address, port, &key)
                    .map_err(|_| Failure::field("address", t("邀请地址无效。", "Invalid invitation address.")))?;
                if input.step == PairStep::CopyInvite {
                    clipboard::set_text(&invite.text()).map_err(|_| "failed")?;
                    self.message = Some(t("已复制连接信息（含配对码）。", "Invitation copied, including the pairing code.").into());
                } else {
                    if profile::qr_bits(&invite.text()).is_none() {
                        return Err("failed".into());
                    }
                    self.qr_address = Some(address.to_owned());
                    self.code_time = Some(Instant::now());
                }
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }

    fn visitor(&mut self, main: &mut Main, input: rpc::ViewerChange) -> Result<(), Failure> {
        let id = Uuid::parse_str(&input.id).map_err(|_| "stale")?;
        let item = Self::guests(main).into_iter().find(|p| p.id == input.id).ok_or("stale")?;
        let owner = main.participants.iter().find(|p| p.controls).map(|p| p.id);
        if input.expected_owner != owner.map(|id| id.to_string()) && matches!(input.step, ViewerStep::Withdraw | ViewerStep::Grant) {
            return Err("stale".into());
        }
        let action = match input.step {
            ViewerStep::Tools if item.tools => {
                if !self.focused || main.extension_tools.owner != Some(id) {
                    return Err("stale".into());
                }
                let review = Review::begin(id, &main.extension_tools).ok_or("stale")?;
                self.hide_codes();
                self.review = Some(review);
                return Ok(());
            }
            ViewerStep::Note if item.note => {
                main.approve_note(id);
                return Ok(());
            }
            ViewerStep::Display if item.display => HostCommand::MatchLocalDisplay,
            ViewerStep::Disconnect => HostCommand::Participant(id, ParticipantAction::Remove),
            ViewerStep::Withdraw if item.controls && item.can_change => HostCommand::Participant(id, ParticipantAction::ViewOnly),
            ViewerStep::Grant if !item.controls && item.can_change => HostCommand::Participant(id, ParticipantAction::GrantInput { expected_owner: owner }),
            _ => return Err("stale".into()),
        };
        main.sharing.as_ref().ok_or("stale")?.send(action).map_err(|_| "stale".into())
    }

    pub(super) fn change_sharing(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        if self.review.is_some() {
            return self.run_tool(main, operation);
        }
        match operation {
            Operation::IdentityCode(_) => self.change_identity(main, operation),
            Operation::ChangeViewer(input) => self.visitor(main, input),
            Operation::ConfigureHost(input) => self.configure(main, input),
            Operation::EndHost if main.requested_share.is_some() => {
                self.hide_codes();
                main.stop_sharing(L::not_sharing.text());
                Ok(())
            }
            Operation::ClearLock if main.end_lock.as_ref().is_some_and(|choice| choice.is_armed()) => {
                main.end_lock.take().ok_or("stale")?.cancel();
                main.lock_next = false;
                Ok(())
            }
            Operation::SetPairing(input) => self.pair(main, input),
            Operation::TrustRefresh => Ok(()),
            Operation::TrustRevoke(input) => {
                let id = Uuid::parse_str(&input.id).map_err(|_| "stale")?;
                let store = ApprovedConnections::for_account().map_err(|_| "failed")?;
                if !store.contains(id) {
                    return Err("stale".into());
                }
                store.revoke(id).map_err(|_| "failed".into())
            }
            _ => Err("stale".into()),
        }
    }
}

fn validate_invitation<'a>(state: &rpc::SharingCode, request: &'a rpc::PairRequest, port: Option<u16>) -> Result<(&'a str, u16), Failure> {
    let address = request.address.as_deref().filter(|&s| state.endpoints.iter().any(|item| item.address == s)).ok_or("stale")?;
    let port = port.filter(|p| Some(*p) == request.port && state.available && *p != 0).ok_or("stale")?;
    Ok((address, port))
}

#[test]
fn stale_or_unavailable_invitation_targets_are_rejected() {
    let mut state = rpc::SharingCode {
        available: true,
        can_restore: false,
        endpoints: vec![rpc::ShareAddress { address: "192.0.2.9".into(), label: "test".into() }],
        qr: None,
        qr_address: None,
    };
    let mut request = rpc::PairRequest { step: PairStep::CopyInvite, address: Some("192.0.2.9".into()), port: Some(5908), secret: None };
    assert!(validate_invitation(&state, &request, Some(5908)).is_ok());
    assert!(validate_invitation(&state, &request, Some(6000)).is_err());
    state.available = false;
    assert!(validate_invitation(&state, &request, Some(5908)).is_err());
    state.available = true;
    request.address = None;
    assert!(validate_invitation(&state, &request, Some(5908)).is_err());
}
