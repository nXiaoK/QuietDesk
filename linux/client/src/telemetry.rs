use crate::Result;
use quietdesk_core::account::AccountBridge;
use quietdesk_core::connection_report::valid_revision;
use serde_json::{Value, json};

fn consent_origin(url: &str) -> bool {
    #[cfg(test)]
    if url
        .strip_prefix("https://127.0.0.1:")
        .is_some_and(|p| p.parse::<u16>().is_ok_and(|p| p > 0))
    {
        return true;
    }
    quietdesk_core::account::official_origin(url)
}

pub(super) fn command(args: &[&str], bridge: &dyn AccountBridge) -> Result<Option<bool>> {
    let (connections, args) = match args {
        ["connections", rest @ ..] => (true, rest),
        _ => (false, args),
    };
    let (field, feature, operation) = if connections {
        (
            "connectionReportRevision",
            "connectionReports",
            "account.connectionReports.set",
        )
    } else {
        (
            "telemetryRevision",
            "clientIncidents",
            "account.telemetry.set",
        )
    };
    let state = bridge.request("account.state", json!({}))?;
    let server = &state["server"];
    let origin = server["url"]
        .as_str()
        .filter(|v| consent_origin(v))
        .ok_or("账号来源无效，请重新登录")?;
    let account = &state["account"]["id"];
    let device = &state["device"]["uuid"];
    if state["phase"] != "loggedIn" || !account.is_string() || !device.is_string() {
        return Err("请先登录账号".into());
    }
    let revision = match state.get(field) {
        None => "",
        Some(Value::String(v)) if valid_revision(v) => v,
        _ => return Err("无法确认本机授权状态".into()),
    };
    let supported = server["features"][feature] == true;
    let enabled = !revision.is_empty();
    let next = match args {
        [] | ["status"] => {
            println!(
                "{}",
                json!({"server":origin, "enabled":enabled, "supported":supported})
            );
            if connections {
                println!(
                    "逐次连接诊断默认关闭。开启后，管理员可按账号和设备查看并导出此后的连接记录，最多保留 14 天。"
                );
                println!(
                    "记录成功和失败的尝试、版本、时间、角色、线路切换、打洞探测、画面质量和错误分类。"
                );
                println!("关闭后停止上报并删除待发记录。");
            } else {
                println!("故障统计默认关闭。开启后，设备签名会向当前账号服务器标识本机。");
                println!("仅上报版本、平台、架构、角色、阶段和故障分类，按天汇总保留 14 天。");
            }
            println!("不发送画面、输入、剪贴板、连接地址或原始日志。");
            return Ok(None);
        }
        ["on", expected] if *expected != origin => {
            return Err("账号服务器地址已变化，请重新核对".into());
        }
        ["on", _] if !supported => return Err("当前账号服务器未提供此诊断功能".into()),
        ["on", _] => true,
        ["off"] => false,
        _ => return Err(crate::INVALID.into()),
    };
    if enabled != next {
        let reply = bridge.request(
            operation,
            json!({
                "enabled":next, "server":origin, "accountID":account,
                "deviceUUID":device, "revision":revision
            }),
        )?;
        let confirmed = match reply.get("revision") {
            None => !next && reply.is_object(),
            Some(Value::String(v)) => {
                if next {
                    valid_revision(v)
                } else {
                    v.is_empty()
                }
            }
            _ => false,
        };
        if !confirmed {
            return Err("未能确认诊断设置，请重新检查".into());
        }
    }
    println!("{}", json!({"enabled":next}));
    Ok(connections.then_some(next))
}

// A busy account helper must never block a remote desktop. Capture the
// consent at the start of the attempt; the kernel checks it again on submit.
#[cfg(feature = "desktop")]
pub(super) async fn begin(
    existing: Option<std::sync::Arc<dyn AccountBridge>>,
    role: quietdesk_core::connection_report::Role,
    entry: quietdesk_core::connection_report::Entry,
) -> quietdesk_core::connection_report::ConnectionAttempt {
    use quietdesk_core::connection_report::ConnectionAttempt;
    use std::{sync::Arc, time::Duration};
    let read = tokio::task::spawn_blocking(move || {
        let bridge = existing.or_else(|| {
            crate::account::Bridge::for_manual_report()
                .map(|b| Arc::new(b) as Arc<dyn AccountBridge>)
        })?;
        let state = bridge.request("account.state", json!({})).ok()?;
        if state["phase"] != "loggedIn" || state["server"]["features"]["connectionReports"] != true
        {
            return None;
        }
        let revision = state["connectionReportRevision"].as_str()?.to_owned();
        Some((bridge, revision))
    });
    let Ok(Ok(Some((bridge, revision)))) =
        tokio::time::timeout(Duration::from_millis(250), read).await
    else {
        return ConnectionAttempt::default();
    };
    ConnectionAttempt::start(bridge, &revision, role, entry)
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::account::AccountBridgeError;
    use std::sync::Mutex;

    struct Fixture {
        state: Value,
        writes: Mutex<Vec<Value>>,
        reply: Value,
    }

    impl AccountBridge for Fixture {
        fn request(
            &self,
            operation: &str,
            params: Value,
        ) -> std::result::Result<Value, AccountBridgeError> {
            match operation {
                "account.state" => Ok(self.state.clone()),
                "account.connectionReports.set" => {
                    self.writes
                        .lock()
                        .unwrap()
                        .push(json!({"operation":operation, "params":params}));
                    Ok(self.reply.clone())
                }
                "account.telemetry.set" => {
                    self.writes.lock().unwrap().push(params);
                    Ok(self.reply.clone())
                }
                _ => panic!("unexpected operation"),
            }
        }
    }

    #[test]
    fn connections_require_distinct_server_support_and_account_consent() {
        let origin = quietdesk_core::account::OFFICIAL_ORIGIN;
        let marker = "b".repeat(32);
        let mut fixture = Fixture {
            state: json!({"phase":"loggedIn","account":{"id":"owner"},"device":{"uuid":"viewer"},
                "telemetryRevision":"a".repeat(32), "server":{"url":origin,"features":{"clientIncidents":true}}}),
            writes: Mutex::default(),
            reply: json!({"revision":marker}),
        };
        assert!(command(&["connections", "on", origin], &fixture).is_err());
        fixture.state["server"]["features"]["connectionReports"] = json!(true);
        assert!(command(&["connections", "on", "https://other.example"], &fixture).is_err());
        assert_eq!(command(&["connections", "status"], &fixture).unwrap(), None);
        assert!(fixture.writes.lock().unwrap().is_empty());
        assert_eq!(
            command(&["connections", "on", origin], &fixture).unwrap(),
            Some(true)
        );
        assert_eq!(
            fixture.writes.lock().unwrap()[0],
            json!({
                "operation":"account.connectionReports.set",
                "params":{"server":origin,"accountID":"owner","deviceUUID":"viewer","revision":"","enabled":true}
            })
        );
        fixture.state["connectionReportRevision"] = json!(marker);
        fixture.state["server"]["features"] = json!({});
        fixture.reply = json!({});
        assert_eq!(
            command(&["connections", "off"], &fixture).unwrap(),
            Some(false)
        );
        assert_eq!(
            fixture.writes.lock().unwrap()[1]["params"]["revision"],
            marker
        );
    }

    #[test]
    fn telemetry_only_writes_for_the_reviewed_server_and_current_local_preference() {
        let origin = quietdesk_core::account::OFFICIAL_ORIGIN;
        let marker = "a".repeat(32);
        let mut fixture = Fixture {
            state: json!({"phase":"loggedIn","account":{"id":"owner"},"device":{"uuid":"viewer"},
                "server":{"url":origin,"features":{"clientIncidents":true}}}),
            writes: Mutex::default(),
            reply: json!({"revision":marker}),
        };
        fixture.state["server"]["url"] = json!("https://other.example");
        assert!(command(&["on", "https://other.example"], &fixture).is_err());
        fixture.state["server"]["url"] = json!(origin);
        command(&[], &fixture).unwrap();
        command(&["off"], &fixture).unwrap();
        assert!(command(&["on"], &fixture).is_err());
        assert!(command(&["on", "https://other.example"], &fixture).is_err());
        assert!(fixture.writes.lock().unwrap().is_empty());
        command(&["on", origin], &fixture).unwrap();
        assert_eq!(
            fixture.writes.lock().unwrap()[0],
            json!({"server":origin,"accountID":"owner","deviceUUID":"viewer","revision":"","enabled":true})
        );
        fixture.state["server"]["features"] = json!({});
        assert!(command(&["on", origin], &fixture).is_err());
        fixture.state["telemetryRevision"] = json!(marker);
        assert!(command(&["off"], &fixture).is_err());
        fixture.reply = json!({});
        command(&["off"], &fixture).unwrap();
        assert_eq!(
            fixture.writes.lock().unwrap().last().unwrap()["revision"],
            marker
        );
        fixture.state["phase"] = json!("loggedOut");
        assert!(command(&["off"], &fixture).is_err());
    }
}
