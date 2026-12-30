use super::*;
use crate::win::account::IdConnect;
use crate::win::account_ui::Action as AccountAction;
use rpc::{CodeStep, RosterMode, RosterName};

fn rules_patch(id: &IdConnect, input: &rpc::IdentityRules) -> Result<Value, Failure> {
    let mut data = json!({});
    if let Some(lock) = input.lock_after_session {
        data["lockAfterSession"] = lock.into();
    }
    for (name, options) in ID_CHOICES {
        let (old, requested) = match name {
            "permission" => (&id.permission, &input.permission),
            "verify" => (&id.verify, &input.verify),
            "codeStyle" => (&id.code_style, &input.code_style),
            _ => (&id.rotate, &input.rotate),
        };
        if requested == old {
            continue;
        }
        if !options.iter().any(|(value, _)| value == requested) {
            return Err(Failure::field(name, t("请重新选择。", "Choose a current option.")));
        }
        if let Some(reason) = id.restriction(name, requested) {
            return Err(Failure::field(name, reason));
        }
        data[name] = json!(requested);
    }
    Ok(data)
}

fn list_name(name: RosterName) -> ListName {
    match name {
        RosterName::Blacklist => ListName::Blacklist,
        RosterName::Whitelist => ListName::Whitelist,
    }
}

impl Panels {
    fn roster_id(&mut self, key: RosterKey) -> String {
        self.roster
            .iter()
            .position(|item| *item == key)
            .unwrap_or_else(|| {
                self.roster.push(key);
                self.roster.len() - 1
            })
            .to_string()
    }

    fn roster_entry(&self, key: &str) -> Option<&RosterKey> {
        self.roster.get(key.parse::<usize>().ok()?)
    }

    pub(super) fn badge(&self, main: &Main) -> Option<rpc::IdentityBadge> {
        let state = main.account.get()?.current_snapshot()?;
        if self.owner.is_none() || state.membership() != self.owner {
            return None;
        }
        let id = state.id_connect.as_ref()?;
        let nid = DeviceId::try_from(state.device.nid).ok()?.grouped();
        let shown = self.id_code.is_some_and(|(issued_at, start)| issued_at == id.code_issued_at && start.elapsed() < Duration::from_secs(60));
        let can_reveal = id.available && !id.code.is_empty() && id.verify != "fixed" && id.locked_until <= unix_time();
        Some(rpc::IdentityBadge {
            key: format!("{}:{}", self.token, id.code_issued_at),
            nid,
            can_reveal,
            code: (shown && can_reveal).then(|| id.code.clone()),
            reason: id.reason.clone(),
            locked_until: id.locked_until,
            busy: main.account_ui.dirty,
        })
    }

    pub(super) fn identity(&mut self, main: &Main) -> rpc::IdentityState {
        let mut view = rpc::IdentityState {
            badge: self.badge(main),
            rules: None,
            restrictions: vec![],
            password_set: false,
            can_set: false,
            minimum: 8,
            mode: None,
            entries: vec![],
            loaded: false,
            visits: vec![],
            reports: false,
            status: None,
        };
        let Some(state) = main.account.get().and_then(|a| a.current_snapshot()).filter(|s| view.badge.is_some() && s.membership() == self.owner) else {
            return view;
        };
        let Some(id) = &state.id_connect else { return view };
        view.rules = Some(rpc::IdentityRules {
            permission: id.permission.clone(),
            verify: id.verify.clone(),
            code_style: id.code_style.clone(),
            rotate: id.rotate.clone(),
            lock_after_session: Some(id.lock_after_session),
        });
        view.restrictions =
            id.restrictions.iter().map(|r| rpc::PolicyRestriction { field: r.field.clone(), value: r.value.clone(), reason: r.reason.clone() }).collect();
        view.password_set = id.has_password;
        view.can_set = id.allows_fixed_password != Some(false);
        view.minimum = id.min_fixed_password.unwrap_or(8);
        view.status = Some(main.account_ui.id_message.clone());
        let Some(default_mode) = id.list_mode else {
            return view;
        };
        let lists = main.account_ui.id_lists.as_ref().filter(|(scope, _)| Some(scope) == self.owner.as_ref()).map(|(_, lists)| lists);
        view.mode = Some(match lists.map_or(default_mode, |v| v.mode) {
            ListMode::None => RosterMode::None,
            ListMode::Blacklist => RosterMode::Blacklist,
            ListMode::Whitelist => RosterMode::Whitelist,
        });
        if let Some(lists) = lists {
            view.loaded = true;
            for list in [RosterName::Blacklist, RosterName::Whitelist] {
                for item in lists.entries(list_name(list)) {
                    let name = match &item.principal {
                        Principal::Account { id } => id.to_string(),
                        Principal::Device { id } => id.grouped(),
                    };
                    view.entries.push(rpc::RosterEntry {
                        id: self.roster_id(RosterKey::Entry(item.principal.clone())),
                        list,
                        name,
                        note: item.label.clone(),
                        added_at: item.added_at,
                    });
                }
            }
        }
        view.reports = state.server.features.reports;
        view.visits = id
            .recent_visitors
            .iter()
            .map(|visit| rpc::Visit {
                id: self.roster_id(RosterKey::Visit(visit.id.clone())),
                account: visit.account_name.clone(),
                device: visit.device_name.clone(),
                nid: visit.device_id.grouped(),
                time: visit.at,
                result: visit.result.clone(),
            })
            .collect();
        view
    }

    pub(super) fn change_identity(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        let account = main.account.get().ok_or("stale")?;
        let state = account.current_snapshot().ok_or("stale")?;
        let owner = state.membership().filter(|owner| self.owner.as_ref() == Some(owner)).ok_or("stale")?;
        let id = state.id_connect.as_ref().ok_or("stale")?;
        let badge = self.badge(main).ok_or("stale")?;
        if main.account_ui.dirty && !matches!(operation, Operation::IdentityCode(rpc::CodeChange { step: CodeStep::Hide, .. })) {
            return Err("busy".into());
        }
        let list = AccountAction::IdLists { owner: owner.clone(), updated: true };
        let lists = main.account_ui.id_lists.as_ref().filter(|(member, _)| member == &owner && id.list_mode.is_some()).map(|(_, value)| value);
        let report = matches!(operation, Operation::ReportVisitor(_));
        let (op, params, action) = match operation {
            Operation::IdentityCode(input) if input.key == badge.key => match input.step {
                CodeStep::CopyId => return clipboard::set_text(&state.device.nid.to_string()).map_err(|_| "failed".into()),
                CodeStep::Hide => {
                    self.id_code = None;
                    return Ok(());
                }
                CodeStep::Show if badge.can_reveal => {
                    self.id_code = Some((id.code_issued_at, Instant::now()));
                    return Ok(());
                }
                CodeStep::CopyCode if badge.can_reveal => return clipboard::set_text(&id.code).map_err(|_| "failed".into()),
                CodeStep::Rotate if badge.can_reveal => {
                    self.id_code = None;
                    ("idconnect.refreshCode", json!({}), AccountAction::IdSetting)
                }
                _ => return Err("stale".into()),
            },
            Operation::UpdatePolicy(input) if input.key == badge.key => ("idconnect.set", rules_patch(id, &input.rules)?, AccountAction::IdSetting),
            Operation::ClearIdentityPassword(target) if target.id == badge.key && id.has_password => {
                ("idconnect.setPassword", json!({"password":""}), AccountAction::IdSetting)
            }
            Operation::SetIdentityPassword(input) if input.key == badge.key && id.allows_fixed_password != Some(false) => {
                let min = id.min_fixed_password.unwrap_or(8);
                if input.password.trim().chars().count() < min || input.password.contains(char::is_control) {
                    return Err(Failure::field(
                        "password",
                        if english() {
                            format!("Use at least {min} characters and no control characters.")
                        } else {
                            format!("请使用至少 {min} 个字符，不含控制字符。")
                        },
                    ));
                }
                ("idconnect.setPassword", json!({"password":input.password}), AccountAction::IdSetting)
            }
            Operation::LoadRoster(target) if target.id == badge.key && id.list_mode.is_some() => {
                ("idconnect.lists", json!({}), AccountAction::IdLists { owner, updated: false })
            }
            Operation::SetRosterMode(input) if input.key == badge.key && id.list_mode.is_some() => ("idconnect.list.mode", json!({"mode":input.mode}), list),
            Operation::AddPrincipal(input) if input.key == badge.key && lists.is_some() => {
                let principal = Principal::parse(&input.target)
                    .ok_or_else(|| Failure::field("target", t("请输入 9 位设备 ID 或账号 UUID。", "Enter a nine-digit device ID or account UUID.")))?;
                ("idconnect.list.add", json!(ListChange { list: list_name(input.list), principal: &principal, label: Some(&input.note) }), list)
            }
            Operation::RemovePrincipal(input) if input.key == badge.key => {
                let Some(RosterKey::Entry(principal)) = self.roster_entry(&input.id) else {
                    return Err("stale".into());
                };
                let target = list_name(input.list);
                if !lists.is_some_and(|current| current.entries(target).iter().any(|e| &e.principal == principal)) {
                    return Err("stale".into());
                }
                ("idconnect.list.remove", json!(ListChange { list: target, principal, label: None }), list)
            }
            Operation::BlockVisitor(input) | Operation::ReportVisitor(input) if input.key == badge.key && id.list_mode.is_some() => {
                let Some(RosterKey::Visit(session)) = self.roster_entry(&input.id) else {
                    return Err("stale".into());
                };
                if !id.recent_visitors.iter().any(|v| &v.id == session) {
                    return Err("stale".into());
                }
                if report {
                    if !state.server.features.reports {
                        return Err("stale".into());
                    }
                    ("report.submit", json!({"session":session,"reason":input.reason.ok_or("stale")?}), AccountAction::IdReport(owner))
                } else {
                    ("idconnect.list.blockVisit", account_id_ui::block_visit(session), list)
                }
            }
            _ => return Err("stale".into()),
        };
        main.account_ui.begin(account, op, params, action);
        Ok(())
    }
}
