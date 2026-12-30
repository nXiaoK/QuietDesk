use super::*;

impl Panels {
    pub(in crate::win::ui::desktop::panels) fn change_account(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        if matches!(&operation, Operation::AccountAction(input) if input.step == AccountStep::Retry) && self.profile.identity.is_none() {
            main.ensure_account();
            return Ok(());
        }
        let account = main.account.get().ok_or("stale")?;
        let state = account.current_snapshot().ok_or("stale")?;
        if self.profile.identity.as_ref() != Some(&LoginIdentity::from(&state)) || self.profile.pin != main.account_ui.pin {
            return Err("stale".into());
        }
        if main.account_ui.dirty || self.profile.pending.is_some() {
            return Err("busy".into());
        }

        let (name, params) = match operation {
            Operation::AccountAction(ref input) if input.step == AccountStep::DismissNotice => {
                let notice = state.notices.iter().flatten().find(|n| Some(&n.id) == input.id.as_ref()).ok_or("stale")?;
                ("account.notices.dismiss", json!({"id":notice.id}))
            }
            _ if matches!(state.phase, Phase::LoggedOut | Phase::LoggingIn) => return self.login_action(main, account, &state, operation),
            Operation::AccountAction(input) if input.step == AccountStep::Web => {
                let action = state.membership().map_or(AccountAction::Web, AccountAction::LineWeb);
                return self.submit_account(main, account, ("account.webLink", json!({})), action);
            }
            Operation::AccountAction(input) if input.step == AccountStep::Logout => ("account.logout", json!({})),
            Operation::AccountAction(input) if input.step == AccountStep::CopyId && state.device.nid > 0 => {
                return clipboard::set_text(&state.device.nid.to_string()).map_err(|_| "failed".into());
            }
            _ if state.membership().is_none() || state.membership() != self.owner => return Err("stale".into()),
            Operation::AccountAction(input) => return self.profile_action(main, &account, input),
            Operation::SetAccountDirect(input) => ("account.settings.set", json!({"accountDirect": input.enabled, "confirmAccountDirect": input.confirm})),
            Operation::AccountDevice(input) => {
                let peer = state.devices.iter().find(|p| p.device.uuid.to_string() == input.id).ok_or("stale")?;
                checked::change_device(input, peer.local || peer.device.uuid == state.device.uuid, english())?
            }
            Operation::LookupEnrollment(input) if self.profile.approval.is_none() => {
                let code = checked::enrollment_code(&input.code, english())?;
                return self.profile_request(main, move |account, _| {
                    let reply = account.request("account.enroll.lookup", json!({"userCode":code})).map_err(|error| error.message)?;
                    let device = &reply["device"];
                    let prompt = ["name", "platform", "model", "ip"]
                        .into_iter()
                        .filter_map(|key| device[key].as_str())
                        .filter(|s| !s.is_empty())
                        .collect::<Vec<_>>()
                        .join(" · ");
                    if prompt.is_empty() {
                        return Err(t("未找到设备", "Device not found").into());
                    }
                    Ok(ReplyData::Approval(code, prompt))
                });
            }
            Operation::AuthorizeEnrollment(input) => {
                let (code, _) = self.profile.approval.as_ref().filter(|(_, prompt)| prompt.id == input.id).ok_or("stale")?;
                let params = json!({"userCode":code, "approve":input.approve});
                self.profile.approval = None;
                ("account.enroll.approve", params)
            }
            Operation::SetTelemetry(input) => {
                if !telemetry(&state).iter().any(|pref| pref.kind == input.kind && pref.enabled != input.enabled) {
                    return Err("stale".into());
                }
                main.toggle_telemetry(input.kind == rpc::AccountSharing::Connections);
                return Ok(());
            }
            Operation::SessionNote(input) if Scope::from(&state).is_some() => return self.note_action(main, input),
            Operation::EditBook(input) if main.directory.available() => {
                let (id, _) = self.account_groups(main).into_iter().find(|(id, _)| Self::book_record(main, *id, true, "").key == input.key).ok_or("stale")?;
                return self.change_book(main, id, true, input);
            }
            _ => return Err("stale".into()),
        };
        self.submit_account(main, account, (name, params), AccountAction::Update)
    }

    fn submit_account(&self, main: &mut Main, account: Account, (op, params): checked::Request, action: AccountAction) -> Result<(), Failure> {
        let identity = self.profile.identity.clone().ok_or("stale")?;
        main.account_ui.begin_scoped(account, op, params, action, Some(identity));
        main.refresh_account();
        Ok(())
    }

    fn login_action(&self, main: &mut Main, account: Account, state: &Snapshot, operation: Operation) -> Result<(), Failure> {
        let login = self.login(state);
        if let Operation::AccountAction(request) = &operation {
            let page = match request.step {
                AccountStep::Verify if login.verify => Some(state.login.web_url.clone()),
                AccountStep::Register if login.register && !login.pending && login.pin.is_none() => {
                    Some(format!("{}/register", state.server.web_url.trim_end_matches('/')))
                }
                AccountStep::Forgot if login.forgot && !login.pending && login.pin.is_none() => {
                    Some(format!("{}/forgot", state.server.web_url.trim_end_matches('/')))
                }
                _ => None,
            };
            if let Some(page) = page {
                return crate::win::account_helper::open_auth(&page, state.server.web_url.trim_end_matches('/')).map_err(Failure::reason);
            }
            if request.step == AccountStep::CancelLogin && login.pending {
                return self.submit_account(main, account, ("account.login.cancel", json!({})), AccountAction::Update);
            }
            if let Some(pin) = &login.pin
                && !login.pending
            {
                match request.step {
                    AccountStep::Reject => {
                        main.account_ui.pin = None;
                        main.account_ui.message.clear();
                        return Ok(());
                    }
                    AccountStep::Trust => {
                        let params = json!({"url":pin.url,"fingerprint":pin.fingerprint});
                        main.account_ui.pin = None;
                        return self.submit_account(main, account, ("account.server.set", params), AccountAction::Probe(pin.url.clone()));
                    }
                    _ => return Err("stale".into()),
                }
            }
        }
        if login.pending || login.pin.is_some() {
            return Err("stale".into());
        }
        let command = match operation {
            Operation::SetAccountServer(input) => {
                let url = checked::server(&input.url, english())?;
                return self.submit_account(main, account, ("account.server.set", json!({"url":url})), AccountAction::Probe(url));
            }
            Operation::AccountAction(input) if input.step == AccountStep::ClearServer && login.can_clear => ("account.server.clear", json!({})),
            Operation::AccountAction(input) if input.step == AccountStep::DeviceCode && login.configured => ("account.login.deviceCode", json!({})),
            Operation::SignIn(input) if login.configured => checked::sign_in(input, english())?,
            Operation::SignInLink(input) => checked::link(&input.link, english())?,
            _ => return Err("stale".into()),
        };
        self.submit_account(main, account, command, AccountAction::Update)
    }

    fn profile_action(&mut self, main: &mut Main, account: &Account, input: rpc::AccountRequest) -> Result<(), Failure> {
        match input.step {
            AccountStep::CreateEnrollment => {
                self.profile.enrollment = None;
                self.profile.reveal = true;
                self.profile_request(main, |account, _| {
                    let reply = account.request("account.enroll.createLink", json!({})).map_err(|error| error.message)?;
                    Ok(ReplyData::Enrollment(
                        reply["link"].as_str().ok_or(t("登录链接无效", "Invalid sign-in link"))?.to_owned(),
                        reply["expiresAt"].as_i64().ok_or(t("登录链接已失效", "Expired sign-in link"))?,
                    ))
                })
            }
            AccountStep::HideEnrollment => {
                self.profile.hide_enrollment();
                Ok(())
            }
            AccountStep::CopyEnrollment => {
                let (link, _, _) =
                    self.profile.enrollment.as_ref().filter(|(_, expiry, key)| *expiry > unix_time() && Some(key) == input.id.as_ref()).ok_or("stale")?;
                clipboard::set_text(link).map_err(|_| "failed".into())
            }
            AccountStep::SyncBook => main.directory.sync_from_workspace(account).map_err(Into::into),
            _ => Err("stale".into()),
        }
    }

    fn note_action(&mut self, main: &Main, input: rpc::NoteChange) -> Result<(), Failure> {
        let entry = self.profile.notes.iter().find(|(id, _)| Some(id) == input.id.as_ref());
        let view = entry.map(|(id, note)| note.workspace(id.clone()));
        let (op, body) = checked::note_action(view.as_ref(), &input, english())?;
        let note = entry.map(|(_, note)| note.clone());
        self.profile_request(main, move |account, state| {
            let scope = Scope::from(&state).ok_or(t("未登录", "Signed out"))?;
            let mut notes = scope.request(&account, op, note.as_ref(), &body)?;
            if input.step != NoteStep::List {
                notes = scope.request(&account, "list", None, "")?;
            }
            Ok(ReplyData::Notes(notes))
        })
    }
}
