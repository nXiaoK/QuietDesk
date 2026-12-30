//! Private inherited-pipe adapter for an SDL window launched by the workspace.
//! No secret in argv, environment, filenames or a listening socket.
use super::{Destination, View};
use crate::account::Channel;
use quietdesk_core::PairingKey;
use quietdesk_desktop_native::assistance::Receipt;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::io::{self, BufRead, IsTerminal, Write};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use uuid::Uuid;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Launch {
    #[serde(default)]
    pub proxies: Value,
    pub target: Endpoint,
    #[serde(default)]
    pub application_only: bool,
    #[serde(default)]
    pub english: bool,
    #[serde(default)]
    pub quality: Option<super::StreamSettings>,
    pub view_only: bool,
    pub auto_reconnect: bool,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) enum Endpoint {
    Assistance(quietdesk_desktop_native::assistance::Endpoint),
    Identity(Box<super::identity::Identity>),
    Paired {
        host: String,
        port: u16,
        code: String,
    },
    Relay {
        node: Box<super::relay::Node>,
        id: Uuid,
        code: String,
        synced: bool,
    },
    Account {
        id: Uuid,
    },
}

#[derive(Default)]
pub(super) struct Signals {
    preview: std::sync::Mutex<Option<Uuid>>,
    receipt: std::sync::Mutex<Option<Receipt>>,
    focus: AtomicBool,
    close: AtomicBool,
}

impl Signals {
    fn signal(&self, value: Option<Value>) -> bool {
        if let Some(raw) = value
            .as_ref()
            .filter(|v| v.as_object().is_some_and(|m| m.len() == 1))
            .and_then(|v| v.get("receipt"))
        {
            let Ok(data) = serde_json::from_value::<Receipt>(raw.clone()) else {
                return false;
            };
            if data.session.is_nil()
                || data.name.as_ref().is_some_and(|name| {
                    name.chars().count() > 64 || name.chars().any(char::is_control)
                })
                || data
                    .usage
                    .remaining
                    .is_some_and(|n| n < data.usage.reserved)
            {
                return false;
            }
            let Ok(mut slot) = self.receipt.lock() else {
                return false;
            };
            *slot = Some(data);
            return true;
        }
        if let Some(id) = value
            .as_ref()
            .filter(|v| v.as_object().is_some_and(|m| m.len() == 1))
            .and_then(|v| v["preview"].as_str())
            .and_then(|v| v.parse::<Uuid>().ok())
            && !id.is_nil()
            && let Ok(mut pending) = self.preview.lock()
        {
            *pending = Some(id);
            return true;
        }
        match value.as_ref().and_then(Value::as_str) {
            Some("focus") => self.focus.store(true, Ordering::Release),
            Some("end") => self.close.store(true, Ordering::Release),
            None if value.is_none() => self.close.store(true, Ordering::Release),
            _ => return false,
        }
        true
    }

    pub fn refresh_balance(&self, view: &mut View) {
        if view.assist.is_some()
            && let Some(receipt) = self.receipt.lock().ok().and_then(|mut slot| slot.take())
        {
            view.link.assistance_receipt(&receipt);
        }
    }
    pub fn answer_preview(&self, connected: bool, frame: Option<&super::Frame>) {
        let Some(id) = self.preview.lock().ok().and_then(|mut p| p.take()) else {
            return;
        };
        let image = frame
            .filter(|_| connected)
            .and_then(|f| f.preview(320).ok());
        let mut output = io::stdout().lock();
        let _ = writeln!(
            output,
            "{}",
            json!({"id":0,"op":"window.preview","params":{"id":id,"image":image}})
        );
        let _ = output.flush();
    }

    pub fn close(&self) -> bool {
        self.close.load(Ordering::Acquire)
    }
    pub fn focus(&self) -> bool {
        self.focus.swap(false, Ordering::AcqRel)
    }
}

pub(super) struct Options {
    pub channel: Arc<Channel>,
    pub application_only: bool,
    pub english: bool,
    pub quality: Option<super::StreamSettings>,
    pub view_only: bool,
    pub auto_reconnect: bool,
}

fn read_launch(input: impl BufRead) -> crate::Result<Launch> {
    let mut data = Vec::new();
    input.take(8193).read_until(b'\n', &mut data)?;
    if data.pop() != Some(b'\n') {
        return Err("Missing or oversized launch request".into());
    }
    Ok(serde_json::from_slice(&data)?)
}

pub(super) fn open() -> crate::Result<()> {
    if io::stdin().is_terminal() || io::stdout().is_terminal() {
        return Err("Workspace pipe required".into());
    }
    let launch = read_launch(io::stdin().lock())?;
    if let Some(stream) = launch.quality {
        stream.validate_control_values()?;
    }
    quietdesk_core::outbound_proxy::configure(&launch.proxies);
    let destination = match launch.target {
        Endpoint::Assistance(value) if !launch.application_only => Destination::Assistance(value),
        Endpoint::Identity(info) => {
            info.validate()?;
            Destination::Identity(tokio::sync::Mutex::new(info))
        }
        Endpoint::Paired { host, port, code } => {
            Destination::paired(&host, port, PairingKey::parse(&code)?)?
        }
        Endpoint::Relay { node, id, code, .. } if !id.is_nil() => {
            node.endpoint()?;
            node.trust()?;
            Destination::Relay {
                node,
                id,
                key: PairingKey::parse(&code)?,
            }
        }
        Endpoint::Account { id } if !id.is_nil() => Destination::Account(id),
        _ => return Err("Invalid workspace target".into()),
    };
    let signals = Arc::new(Signals::default());
    let input = signals.clone();
    let channel =
        Channel::with_events(io::stdout(), io::stdin(), move |value| input.signal(value))?;
    let options = Options {
        channel: Arc::new(channel),
        view_only: launch.view_only,
        application_only: launch.application_only,
        english: launch.english,
        quality: launch.quality,
        auto_reconnect: launch.auto_reconnect,
    };
    super::present(destination, None, Some(options), Some(signals))
}

pub(super) fn open_tool(view: &View, mapping: bool) {
    if !view.controls.workspace || !view.desktop_target() || view.applications.blocks_input() {
        return;
    }
    let mut output = io::stdout().lock();
    let page = if mapping { "mappings" } else { "files" };
    let _ = writeln!(
        output,
        "{}",
        json!({"id":0,"op":"window.tools","params":{"page":page,"generation":view.generation}})
    );
    let _ = output.flush();
}

pub(super) fn diagnostic(report: super::metrics::Report) {
    let mut output = io::stdout().lock();
    let _ = writeln!(
        output,
        "{}",
        json!({"id":0,"op":"window.quality","params":report})
    );
    let _ = output.flush();
}

pub(super) fn publish(view: &View, last: &mut Option<Value>, english: bool) {
    let status = json!({
        "connected":view.connected,
        "tools":(view.desktop_target() && !view.applications.blocks_input()).then_some(view.generation),
        "viewing":view.assist.is_some_and(|v|v.viewing),
        "control":view.assist.is_some_and(|v|v.control),
        "camera":view.assist.is_some_and(|v|v.camera),
        "host":super::clean(&view.host,80),
        "route":super::clean(&view.link.summary(std::time::Instant::now(),english).name,120),
        "status":super::clean(&view.status,180)
    });
    if last.as_ref() == Some(&status) {
        return;
    }
    let mut writer = io::stdout().lock();
    let _ = writeln!(
        writer,
        "{}",
        json!({"id":0,"op":"window.state","params":status})
    );
    let _ = writer.flush();
    *last = Some(status);
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn window_activation_is_one_shot_and_losing_the_parent_ends_the_session() {
        let signals = Signals::default();
        assert!(!signals.signal(Some(json!("arbitrary"))));
        assert!(!signals.signal(Some(json!({"preview":"/tmp/path"}))));
        let id = Uuid::new_v4();
        assert!(signals.signal(Some(json!({"preview":id}))));
        assert_eq!(signals.preview.lock().unwrap().take(), Some(id));
        assert!(signals.signal(Some(json!("focus"))));
        assert!(signals.focus());
        assert!(!signals.focus());
        assert!(!signals.close());
        assert!(signals.signal(None));
        assert!(signals.close());
    }
    #[test]
    fn a_usage_update_is_private_to_the_assistance_lease() {
        use quietdesk_desktop_native::assistance::Endpoint;
        let parent = Signals::default();
        let id = Uuid::new_v4();
        let data = |session: Uuid, used: u64, remaining: u64| json!({"receipt":{"session":session,"name":"West","usage":{"platform":false,"used":used,"reserved":100,"remaining":remaining,"last_budget":true}}});
        assert!(!parent.signal(Some(data(Uuid::nil(), 10, 1000))));
        assert!(!parent.signal(Some(data(id, 10, 50))));
        let mut view = View::new(2, String::new());
        let endpoint: Endpoint = serde_json::from_value(
            json!({"session":id,"exchange":true,"allow_control":false,"port":5,"code":"test"}),
        )
        .unwrap();
        view.link.begin_assistance(&endpoint);
        view.assist = Some(Default::default());
        let current = |view: &View| view.link.summary(std::time::Instant::now(), true);
        assert!(parent.signal(Some(data(Uuid::new_v4(), 4, 4000))));
        parent.refresh_balance(&mut view);
        assert_eq!(current(&view).charge, "Checking cost");
        assert!(parent.signal(Some(data(id, 40, 4000))));
        parent.refresh_balance(&mut view);
        let measured = current(&view);
        assert!(measured.warning && measured.name.contains("West"));
        assert!(measured.charge.contains("40 B") && measured.charge.contains("4.0 KB"));
        assert!(parent.signal(Some(data(id, 10, 6000))));
        parent.refresh_balance(&mut view);
        assert_eq!(measured, current(&view));
        view.link
            .begin(quietdesk_desktop_native::session::Path::Manual.into());
        assert!(parent.signal(Some(data(id, 100, 3000))));
        parent.refresh_balance(&mut view);
        assert_eq!(current(&view).charge, "Free");
    }

    #[test]
    fn a_child_requires_a_complete_bounded_launch_packet() {
        let launch = Launch {
            proxies: Value::Null,
            quality: Some(super::super::StreamSettings::new(1280, 10, 3)),
            target: Endpoint::Account { id: Uuid::new_v4() },
            view_only: true,
            auto_reconnect: false,
            application_only: true,
            english: true,
        };
        let mut data = serde_json::to_vec(&launch).unwrap();
        assert!(read_launch(data.as_slice()).is_err());
        data.push(b'\n');
        let parsed = read_launch(data.as_slice()).unwrap();
        assert!(parsed.view_only && parsed.application_only && parsed.english);
        assert_eq!(parsed.quality, launch.quality);
        let mut prior = json!(launch);
        prior.as_object_mut().unwrap().remove("quality");
        let packet = format!("{prior}\n");
        assert!(read_launch(packet.as_bytes()).unwrap().quality.is_none());
        assert!(read_launch([b' '; 8200].as_slice()).is_err());
    }
}
