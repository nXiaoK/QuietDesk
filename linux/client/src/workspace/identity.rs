//! Keep the temporary ID code, list targets, and the real session IDs in
//! the native account scope. Webview buttons address current rows only.
use super::*;
use quietdesk_core::account::{DeviceId, SessionId};
use rpc::{CodeStep, Operation, RosterMode, RosterName};
use std::collections::HashMap;

#[derive(Default)]
pub(super) struct Policy {
    reveal: Option<(String, Instant)>,
    mode: Option<RosterMode>,
    entries: Vec<(rpc::RosterEntry, Value)>,
    visits: HashMap<SessionId, String>,
}

fn principal(text: &str) -> Option<Value> {
    let text = text.trim();
    if let Ok(id) = DeviceId::parse(text) {
        Some(json!({"kind":"device","deviceID":id}))
    } else {
        let id = Uuid::parse_str(text).ok()?;
        (!id.is_nil()).then(|| json!({"kind":"account","accountID":id}))
    }
}
fn target(row: &Value) -> Option<(String, Value)> {
    let name = match row["kind"].as_str()? {
        "device" => serde_json::from_value::<DeviceId>(row["deviceID"].clone())
            .ok()?
            .grouped(),
        "account" => Uuid::parse_str(row["accountID"].as_str()?)
            .ok()?
            .to_string(),
        _ => return None,
    };
    Some((name.clone(), principal(&name)?))
}
fn restrictions(id: &Value) -> Vec<rpc::PolicyRestriction> {
    id["restrictions"]
        .as_array()
        .into_iter()
        .flatten()
        .take(64)
        .filter_map(|v| serde_json::from_value(v.clone()).ok())
        .collect()
}

fn patch(id: &Value, input: rpc::IdentityRules, bad: &str) -> Result<Value, Failure> {
    if input.lock_after_session.is_some() {
        return Err("stale".into());
    }
    let blocked = restrictions(id);
    let mut params = json!({});
    for (field, value, allowed) in [
        (
            "permission",
            input.permission,
            &["all", "confirm", "accountOnly", "none"][..],
        ),
        ("verify", input.verify, &["temp", "fixed", "both"][..]),
        (
            "codeStyle",
            input.code_style,
            &["digits6", "alnum6", "alnum8"][..],
        ),
        (
            "rotate",
            input.rotate,
            &["manual", "afterSession", "hourly", "12h", "daily"][..],
        ),
    ] {
        if id[field] == value {
            continue;
        }
        if !allowed.contains(&value.as_str()) {
            return Err(Failure::field(field, bad));
        }
        if let Some(rule) = blocked
            .iter()
            .find(|r| r.field == field && r.value == value)
        {
            return Err(Failure::field(field, &rule.reason));
        }
        params[field] = json!(value);
    }
    Ok(params)
}

impl Policy {
    pub fn blur(&mut self) {
        self.reveal = None;
    }
    pub fn load(&mut self, data: &Value) -> bool {
        let Ok(mode) = serde_json::from_value(data["mode"].clone()) else {
            return false;
        };
        let mut entries = vec![];
        for (key, list) in [
            ("blacklist", RosterName::Blacklist),
            ("whitelist", RosterName::Whitelist),
        ] {
            let Some(rows) = data[key].as_array().filter(|a| a.len() <= 200) else {
                return false;
            };
            for row in rows {
                let Some((name, mut value)) = target(row) else {
                    return false;
                };
                value["list"] = json!(list);
                entries.push((
                    rpc::RosterEntry {
                        id: token(),
                        list,
                        name,
                        note: clean(&row["label"]),
                        added_at: row["addedAt"].as_i64().unwrap_or_default(),
                    },
                    value,
                ));
            }
        }
        self.mode = Some(mode);
        self.entries = entries;
        true
    }
    fn remove(&self, input: &rpc::RemovePrincipal) -> Result<Value, Failure> {
        self.entries
            .iter()
            .find(|(entry, _)| entry.list == input.list && entry.id == input.id)
            .map(|(_, target)| target.clone())
            .ok_or_else(|| "stale".into())
    }
    fn visitors(&mut self, id: &Value) -> Vec<rpc::Visit> {
        let previous = std::mem::take(&mut self.visits);
        id["recentVisitors"]
            .as_array()
            .into_iter()
            .flatten()
            .take(20)
            .filter_map(|row| {
                let session: SessionId = serde_json::from_value(row["id"].clone()).ok()?;
                let device: DeviceId = serde_json::from_value(row["deviceID"].clone()).ok()?;
                let time = row["at"].as_i64()?;
                let id = previous.get(&session).cloned().unwrap_or_else(token);
                self.visits.insert(session, id.clone());
                Some(rpc::Visit {
                    id,
                    account: clean(&row["accountName"]),
                    device: clean(&row["deviceName"]),
                    nid: device.grouped(),
                    time,
                    result: clean(&row["result"]),
                })
            })
            .collect()
    }
}
fn minimum(id: &Value) -> usize {
    id["minFixedPassword"].as_u64().unwrap_or(8).max(8) as usize
}

impl Desk {
    pub fn id_badge(&self) -> Option<rpc::IdentityBadge> {
        self.account.context.owner.as_ref()?;
        let state = &self.account.state;
        let nid = device_id(&state["device"])?;
        let id = &state["idConnect"];
        let issued = id["codeIssuedAt"].as_i64()?;
        let key = format!("{}:{issued}", self.scope);
        let locked_until = id["lockedUntil"].as_i64().unwrap_or_default();
        let code = id["code"].as_str().filter(|s| !s.is_empty());
        let can_reveal = id["available"] == true
            && id["verify"] != "fixed"
            && code.is_some()
            && locked_until <= now()
            && self.host.live.read().active();
        let visible = self.focused
            && can_reveal
            && self
                .profile
                .identity
                .reveal
                .as_ref()
                .is_some_and(|(shown, start)| {
                    shown == &key && start.elapsed() < Duration::from_secs(60)
                });
        let reason = if self.prefs.english() {
            match id["reason"].as_str().unwrap_or_default() {
                "" => "",
                "请先开启本机共享" => "Turn on sharing to receive connections.",
                "请先设置固定密码" => "Set a fixed password first.",
                "本机设置不接受设备 ID 连接" => {
                    "ID connections are disabled in local settings."
                }
                "未能应用服务器的 ID 连接安全策略" => {
                    "Could not apply the server's security policy."
                }
                _ => "This account cannot receive ID connections.",
            }
            .to_string()
        } else {
            clean(&id["reason"])
        };
        Some(rpc::IdentityBadge {
            key,
            nid,
            can_reveal,
            code: code.filter(|_| visible).map(str::to_owned),
            reason,
            locked_until,
            busy: self.pending.is_some(),
        })
    }

    pub fn identity_view(&mut self) -> rpc::IdentityState {
        let badge = self.id_badge();
        let id = &self.account.state["idConnect"];
        let rules = badge.as_ref().map(|_| rpc::IdentityRules {
            permission: clean(&id["permission"]),
            verify: clean(&id["verify"]),
            code_style: clean(&id["codeStyle"]),
            rotate: clean(&id["rotate"]),
            lock_after_session: None,
        });
        let note = if badge.is_some() {
            self.t(
                "Linux 有人值守共享始终需要本机批准每次来访。",
                "Linux attended sharing always requires local approval for each visit.",
            )
        } else {
            self.t("请先登录账号。", "Sign in to manage ID access.")
        };
        let policy = &mut self.profile.identity;
        rpc::IdentityState {
            badge,
            rules,
            restrictions: restrictions(id),
            password_set: id["hasPassword"] == true,
            can_set: id["allowsFixedPassword"] != false,
            minimum: minimum(id),
            mode: policy
                .mode
                .or_else(|| serde_json::from_value(id["listMode"].clone()).ok()),
            entries: policy.entries.iter().map(|(row, _)| row.clone()).collect(),
            loaded: policy.mode.is_some(),
            visits: policy.visitors(id),
            reports: self.account.state["server"]["features"]["reports"] == true,
            status: Some(note.into()),
        }
    }

    pub fn change_identity(&mut self, operation: Operation) -> Result<(), Failure> {
        let badge = self.id_badge().ok_or("stale")?;
        if !self.focused {
            return Err("stale".into());
        }
        if badge.busy
            && !matches!(
                operation,
                Operation::IdentityCode(rpc::CodeChange {
                    step: CodeStep::Hide,
                    ..
                })
            )
        {
            return Err("busy".into());
        }
        let id = &self.account.state["idConnect"];
        let lists = id["listMode"].is_string();
        let policy = &self.profile.identity;
        let report = matches!(operation, Operation::ReportVisitor(_));
        let (op, params, task) = match operation {
            Operation::IdentityCode(input) if input.key == badge.key => match input.step {
                CodeStep::Hide => {
                    self.profile.identity.blur();
                    return Ok(());
                }
                CodeStep::Show if badge.can_reveal => {
                    self.profile.identity.reveal = Some((badge.key, Instant::now()));
                    return Ok(());
                }
                CodeStep::CopyId => return self.copy(&badge.nid.replace(' ', "")),
                CodeStep::CopyCode if badge.can_reveal => return self.copy(&clean(&id["code"])),
                CodeStep::Rotate if badge.can_reveal => {
                    self.profile.identity.blur();
                    ("idconnect.refreshCode", json!({}), Task::Update)
                }
                _ => return Err("stale".into()),
            },
            Operation::UpdatePolicy(input) if input.key == badge.key => (
                "idconnect.set",
                patch(
                    id,
                    input.rules,
                    self.t("请重新选择。", "Choose a valid option."),
                )?,
                Task::Update,
            ),
            Operation::ClearIdentityPassword(input)
                if input.id == badge.key && id["hasPassword"] == true =>
            {
                (
                    "idconnect.setPassword",
                    json!({"password":""}),
                    Task::Update,
                )
            }
            Operation::SetIdentityPassword(input)
                if input.key == badge.key && id["allowsFixedPassword"] != false =>
            {
                let min = minimum(id);
                if input.password.trim().chars().count() < min
                    || input.password.contains(char::is_control)
                {
                    return Err(Failure::field(
                        "password",
                        if self.prefs.english() {
                            format!("Use at least {min} characters without control characters.")
                        } else {
                            format!("请使用至少 {min} 个字符，不含控制字符。")
                        },
                    ));
                }
                (
                    "idconnect.setPassword",
                    json!({"password":input.password}),
                    Task::Update,
                )
            }
            Operation::LoadRoster(input) if input.id == badge.key && lists => {
                ("idconnect.lists", json!({}), Task::Roster)
            }
            Operation::SetRosterMode(input) if input.key == badge.key && lists => (
                "idconnect.list.mode",
                json!({"mode":input.mode}),
                Task::Roster,
            ),
            Operation::AddPrincipal(input)
                if input.key == badge.key && lists && policy.mode.is_some() =>
            {
                let mut target = principal(&input.target).ok_or_else(|| {
                    Failure::field(
                        "target",
                        self.t(
                            "请输入 9 位设备 ID 或账号 UUID。",
                            "Enter a nine-digit device ID or account UUID.",
                        ),
                    )
                })?;
                target["list"] = json!(input.list);
                target["label"] = json!(input.note);
                ("idconnect.list.add", target, Task::Roster)
            }
            Operation::RemovePrincipal(input) if input.key == badge.key && lists => (
                "idconnect.list.remove",
                policy.remove(&input)?,
                Task::Roster,
            ),
            Operation::ReportVisitor(input) | Operation::BlockVisitor(input)
                if input.key == badge.key && lists =>
            {
                let (session, _) = policy
                    .visits
                    .iter()
                    .find(|(_, key)| **key == input.id)
                    .ok_or("stale")?;
                if !id["recentVisitors"]
                    .as_array()
                    .is_some_and(|rows| rows.iter().any(|v| v["id"] == session.as_str()))
                {
                    return Err("stale".into());
                }
                if report {
                    if self.account.state["server"]["features"]["reports"] != true {
                        return Err("stale".into());
                    }
                    (
                        "report.submit",
                        json!({"session":session,"reason":input.reason.ok_or("stale")?}),
                        Task::Report,
                    )
                } else {
                    (
                        "idconnect.list.blockVisit",
                        json!({"id":session}),
                        Task::Roster,
                    )
                }
            }
            _ => return Err("stale".into()),
        };
        self.submit((op, params), task)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn entry_buttons_do_not_transfer_across_lists_or_reload() {
        let mut state = Policy::default();
        let target = principal("123-456-789").unwrap();
        assert!(principal("100").is_none());
        let data = json!({"mode":"none","blacklist":[target],"whitelist":[]});
        assert!(state.load(&data));
        let mut remove = rpc::RemovePrincipal {
            key: token(),
            id: state.entries[0].0.id.clone(),
            list: RosterName::Whitelist,
        };
        assert!(state.remove(&remove).is_err());
        remove.list = RosterName::Blacklist;
        assert!(
            state
                .remove(&remove)
                .is_ok_and(|v| v["deviceID"] == 123456789 && v["list"] == "blacklist")
        );
        assert!(state.load(&data));
        assert!(state.remove(&remove).is_err());
    }
    #[test]
    fn visit_rows_redact_account_and_session_ids_and_invalidate_retired_keys() {
        let session = "s_012345678901234567890A";
        let account = Uuid::new_v4().to_string();
        let id = json!({"recentVisitors":[{"id":session,"accountID":account,"deviceID":123456789,"at":10,"accountName":"Guest","deviceName":"Windows","result":"approved"}]});
        let mut policy = Policy::default();
        let first = policy.visitors(&id);
        let serialized = serde_json::to_string(&first).unwrap();
        assert!(!serialized.contains(session) && !serialized.contains(&account));
        assert_eq!(first[0].id, policy.visitors(&id)[0].id);
        assert!(policy.visitors(&Value::Null).is_empty() && policy.visits.is_empty());
        assert_ne!(first[0].id, policy.visitors(&id)[0].id);
    }
    #[test]
    fn fixed_password_policy_disallows_unsupported_settings() {
        let id = json!({"permission":"confirm","verify":"temp","codeStyle":"alnum8","rotate":"daily","restrictions":[{"field":"verify","value":"fixed","reason":"policy"}]});
        let mut rules = rpc::IdentityRules {
            permission: "confirm".into(),
            verify: "fixed".into(),
            code_style: "alnum8".into(),
            rotate: "daily".into(),
            lock_after_session: None,
        };
        assert!(
            patch(&id, rules.clone(), "invalid")
                .is_err_and(|err| err.field.as_deref() == Some("verify"))
        );
        rules.verify = "temp".into();
        rules.rotate = "afterSession".into();
        assert!(
            patch(&id, rules.clone(), "invalid")
                .is_ok_and(|v| v == json!({"rotate":"afterSession"}))
        );
        rules.lock_after_session = Some(true);
        assert!(patch(&id, rules, "invalid").is_err());
    }
}
