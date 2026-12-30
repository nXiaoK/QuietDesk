//! Presentation of real transport and billing observations in the native
//! Windows and Linux viewers. No endpoint, credential or account identifier
//! is ever needed in the link capsule.
pub mod board;
pub mod protection;
pub mod relays;
use quietdesk_core::{
    account::{AccountRelayRoute, AccountRoute},
    account_relay::RelayUsage,
    media::MediaPath,
    messages::VideoCodec,
    viewer::LinkMetrics,
};
use std::{
    net::IpAddr,
    time::{Duration, Instant},
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Path {
    Lan,
    Direct,
    Internet,
    Reverse,
    Manual,
    Owned,
    Platform,
    Community,
    PendingRelay,
}

impl Path {
    pub fn direct(ip: Option<IpAddr>) -> Self {
        match ip {
            Some(IpAddr::V4(v)) if v.is_private() || v.is_link_local() || v.is_loopback() => {
                Self::Lan
            }
            Some(IpAddr::V6(v))
                if v.is_unique_local() || v.is_unicast_link_local() || v.is_loopback() =>
            {
                Self::Lan
            }
            Some(_) => Self::Internet,
            None => Self::Direct,
        }
    }

    fn name(self, en: bool) -> &'static str {
        let (zh, english) = match self {
            Self::Lan => ("局域网", "LAN"),
            Self::Direct => ("直连", "Direct"),
            Self::Internet => ("公网直连", "Internet direct"),
            Self::Reverse => ("公网直连（回拨）", "Dial-back"),
            Self::Manual => ("手动中继", "Manual relay"),
            Self::Owned => ("自有中继", "Own relay"),
            Self::Platform => ("平台中继", "Platform relay"),
            Self::Community => ("互助", "Community"),
            Self::PendingRelay => ("中继", "Relay"),
        };
        if en { english } else { zh }
    }

    fn cost(self, en: bool) -> &'static str {
        let (zh, english) = match self {
            Self::Platform => ("平台日配额", "Daily quota"),
            Self::Community => ("互助流量 1∶1", "1:1 credits"),
            Self::PendingRelay => ("费用待确认", "Checking cost"),
            _ => ("免费", "Free"),
        };
        if en { english } else { zh }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Route {
    pub path: Path,
    node: Option<String>,
}

impl From<Path> for Route {
    fn from(path: Path) -> Self {
        Self { path, node: None }
    }
}

impl From<&AccountRelayRoute> for Route {
    fn from(route: &AccountRelayRoute) -> Self {
        if route.owned.is_some() && route.exchange.is_some() {
            return Path::PendingRelay.into();
        }
        if let Some(hint) = &route.exchange {
            return Self::metered(hint.platform, Some(&hint.name));
        }
        if route.owned.is_some() {
            Path::Owned.into()
        } else {
            Path::Platform.into()
        }
    }
}

impl From<&AccountRoute> for Route {
    fn from(route: &AccountRoute) -> Self {
        match route {
            AccountRoute::Lan { .. } => Path::Lan.into(),
            AccountRoute::PublicDirect { .. } => Path::Internet.into(),
            AccountRoute::Relay(relay) => relay.into(),
        }
    }
}

impl Route {
    pub fn metered(platform: bool, public_name: Option<&str>) -> Self {
        let path = if platform {
            Path::Platform
        } else {
            Path::Community
        };
        let node = public_name
            .filter(|s| {
                !s.trim().is_empty()
                    && s.chars().count() <= 64
                    && !s.chars().any(|c| {
                        c.is_control()
                            || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
                    })
            })
            .map(str::to_owned);
        Self { path, node }
    }

    fn allows(&self, usage: RelayUsage) -> bool {
        self.path
            == if usage.platform {
                Path::Platform
            } else {
                Path::Community
            }
            && usage.remaining.is_none_or(|n| n >= usage.reserved)
    }
}

pub fn volume(bytes: u64) -> String {
    let mut amount = bytes as f64;
    let mut unit = 0;
    let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"];
    for precision in [0, 1, 1, 2, 2, 2] {
        if amount < 1000.0 - 0.5 / 10_f64.powi(precision) {
            break;
        }
        amount /= 1000.0;
        unit += 1;
    }
    let precision = [0, 1, 1, 2, 2, 2, 2][unit];
    format!("{amount:.precision$} {}", units[unit])
}

pub fn signal(rtt: Option<f64>, repair: Option<f64>) -> u8 {
    let Some(ms) = rtt.filter(|value| value.is_finite() && *value >= 0.0) else {
        return 0;
    };
    let bars = if ms < 50. {
        4
    } else if ms < 120. {
        3
    } else if ms < 220. {
        2
    } else {
        1
    };
    match repair.filter(|v| (0.0..=1.0).contains(v)) {
        Some(v) if v >= 0.10 => 1,
        Some(v) if v >= 0.03 => bars.min(2),
        Some(v) if v >= 0.01 => bars.min(3),
        _ => bars,
    }
}

#[derive(Clone, Debug, Default)]
pub struct Link {
    route: Option<Route>,
    assistance: Option<uuid::Uuid>,
    peer_direct: bool,
    proxy: bool,
    selection: Option<quietdesk_core::route_history::Reason>,
    rtt: Option<(Instant, f64)>,
    metrics: Option<(Instant, LinkMetrics)>,
    usage: Option<RelayUsage>,
    warned: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Summary {
    pub bars: u8,
    pub latency: Option<String>,
    pub name: String,
    pub charge: String,
    pub warning: bool,
    pub reserved_estimate: bool,
    pub details: Vec<(&'static str, String)>,
}

fn latency(ms: f64) -> String {
    if ms < 10. {
        format!("{ms:.1} ms")
    } else {
        format!("{ms:.0} ms")
    }
}

impl Summary {
    pub fn caption(&self) -> String {
        [
            self.latency.as_deref(),
            Some(&self.name),
            Some(&self.charge),
        ]
        .into_iter()
        .flatten()
        .filter(|value| !value.is_empty())
        .collect::<Vec<_>>()
        .join(" · ")
    }
}

impl Link {
    /// Begin a new attempt, even if it dials the same node.
    pub fn begin(&mut self, route: Route) {
        *self = Self {
            route: Some(route),
            ..Self::default()
        };
    }

    /// Route class for local diagnostics. Never export the public name or balance.
    pub fn path(&self) -> Option<Path> {
        self.route.as_ref().map(|route| route.path)
    }

    pub fn begin_assistance(&mut self, endpoint: &crate::assistance::Endpoint) {
        self.begin(
            if endpoint.exchange {
                Path::PendingRelay
            } else if endpoint.owned {
                Path::Owned
            } else {
                Path::Platform
            }
            .into(),
        );
        if endpoint.exchange && !endpoint.session.is_nil() {
            self.assistance = Some(endpoint.session);
            if let Some(receipt) = &endpoint.receipt {
                self.assistance_receipt(receipt);
            }
        }
    }

    pub fn assistance_receipt(&mut self, receipt: &crate::assistance::Receipt) {
        if self.assistance != Some(receipt.session) {
            return;
        }
        if self
            .route
            .as_ref()
            .is_some_and(|r| r.path == Path::PendingRelay)
        {
            let route = Route::metered(receipt.usage.platform, receipt.name.as_deref());
            if !route.allows(receipt.usage) {
                return;
            }
            self.route = Some(route);
        }
        self.usage(Some(receipt.usage), false);
    }

    pub fn routing(
        &mut self,
        proxy: bool,
        selection: Option<quietdesk_core::route_history::Reason>,
    ) {
        self.proxy = proxy;
        self.selection = selection;
    }

    pub fn peer_direct(&mut self, direct: bool) {
        self.peer_direct = direct;
    }

    pub fn round_trip(&mut self, at: Instant, ms: f64) {
        if ms.is_finite() && ms >= 0. {
            self.rtt = Some((at, ms));
        }
    }

    pub fn sample(&mut self, at: Instant, sample: LinkMetrics) {
        self.metrics = Some((at, sample));
    }

    /// A one-shot warning may arrive before the first complete receipt.
    pub fn usage(&mut self, usage: Option<RelayUsage>, warning: bool) {
        let Some(route) = &self.route else { return };
        if !matches!(route.path, Path::Community | Path::Platform) {
            return;
        }
        if let Some(current) = usage {
            if !route.allows(current) || self.usage.is_some_and(|v| v.used > current.used) {
                return;
            }
            self.usage = Some(current);
            self.warned |= current.last_budget;
        }
        self.warned |= warning;
    }

    pub fn summary(&self, now: Instant, en: bool) -> Summary {
        let t = |zh: &'static str, english: &'static str| if en { english } else { zh };
        let mut out = Summary::default();
        let current = |at| {
            now.checked_duration_since(at)
                .is_some_and(|d| d < Duration::from_secs(15))
        };
        let rtt = self.rtt.filter(|v| current(v.0)).map(|v| v.1);
        let media = self.metrics.filter(|v| current(v.0)).map(|v| v.1);
        let udp = media.filter(|s| s.path == Some(MediaPath::Udp));
        let video_rtt = udp
            .and_then(|s| s.udp_rtt_ms)
            .filter(|n| n.is_finite() && *n >= 0.0);
        let loss = udp
            .and_then(|s| s.repair_ratio)
            .filter(|v| (0.0..=1.0).contains(v));
        let measured = rtt.or(video_rtt);
        out.latency = measured.map(latency);
        out.bars = signal(measured, loss);
        if let Some(route) = &self.route {
            let label = route.path.name(en);
            let base = route
                .node
                .as_ref()
                .map_or_else(|| label.to_owned(), |n| format!("{label} [{n}]"));
            out.name = if self.peer_direct && udp.is_some() {
                let punched = t("UDP 打洞", "Direct UDP");
                if matches!(
                    route.path,
                    Path::Community | Path::Platform | Path::PendingRelay
                ) {
                    format!("{punched} · {base}")
                } else {
                    punched.to_owned()
                }
            } else {
                base
            };
            out.charge = route.path.cost(en).to_owned();
            out.warning = self.warned;
            if let Some(usage) = self.usage {
                let used = volume(usage.used);
                out.charge = if en {
                    format!("Used {used}")
                } else {
                    format!("已用 {used}")
                };
                if let Some(remaining) = usage.remaining {
                    out.reserved_estimate = true;
                    let remaining = volume(remaining);
                    out.charge.push_str(&if en {
                        format!(" · ~{remaining} left")
                    } else {
                        format!(" · 余约 {remaining}")
                    });
                } else if usage.platform {
                    out.charge.push_str(" · ");
                    out.charge.push_str(route.path.cost(en));
                }
                out.details
                    .push((t("计费方式", "Cost"), route.path.cost(en).into()));
                out.details
                    .push((t("预留未用", "Reserved, unused"), volume(usage.reserved)));
            }
        }
        if self.proxy {
            out.details
                .push((t("出站代理", "Proxy"), t("代理端 DNS", "Remote DNS").into()));
        }
        if let Some(reason) = self.selection {
            use quietdesk_core::route_history::Reason::*;
            let label = if en {
                match reason {
                    ConfiguredOrder => "Configured order",
                    ControlRoundTrip => "Measured RTT",
                    ConnectionTime => "Connection time",
                    Capacity => "Other paths at capacity",
                    Offline => "Offline on other paths",
                    ConnectionFailed => "Other paths failed",
                    Interrupted => "Previous path interrupted",
                    OldPeer => "No account handshake",
                }
            } else {
                reason.label()
            };
            out.details.push((t("选路依据", "Selection"), label.into()));
        }
        if let Some(ms) = rtt {
            out.details
                .push((t("控制延迟", "Control RTT"), latency(ms)));
        }
        if let Some(ms) = video_rtt {
            out.details.push((t("媒体延迟", "Media RTT"), latency(ms)));
        }
        if let Some(sample) = media {
            if let Some(path) = sample.path {
                out.details.push((
                    t("视频传输", "Video transport"),
                    match path {
                        MediaPath::Udp => "UDP / DTLS",
                        MediaPath::Tcp => "TCP / TLS",
                        MediaPath::Shared => t("控制通道 · TLS", "Control · TLS"),
                    }
                    .into(),
                ));
            }
            let codec = match sample.codec {
                Some(VideoCodec::H264) => Some("H.264"),
                Some(VideoCodec::Hevc) => Some("HEVC"),
                Some(VideoCodec::Av1) => Some("AV1"),
                _ => None,
            };
            if let Some(codec) = codec {
                out.details.push((t("编解码", "Codec"), codec.into()));
            }
            if sample.video_mbps.is_finite() && sample.video_mbps >= 0. && sample.path.is_some() {
                out.details.push((
                    t("视频码率", "Video rate"),
                    format!("{:.2} Mbps", sample.video_mbps),
                ));
            }
            if sample.receive_mbps.is_finite() && sample.receive_mbps >= 0. {
                out.details.push((
                    t("接收吞吐", "Throughput"),
                    format!("{:.2} Mbps", sample.receive_mbps),
                ));
            }
            out.details
                .push((t("已收数据", "Received"), volume(sample.received_bytes)));
            if let Some(loss) = loss {
                out.details.push((
                    t("UDP 分片修复率", "UDP repair rate"),
                    format!("{:.2}%", loss * 100.),
                ));
            }
        }
        out
    }
}

#[cfg(test)]
mod tests;
