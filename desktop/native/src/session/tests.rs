use super::*;

fn metrics(path: MediaPath) -> LinkMetrics {
    LinkMetrics {
        path: Some(path),
        codec: Some(VideoCodec::Hevc),
        received_bytes: 18_000_000,
        receive_mbps: 16.,
        video_mbps: 15.33,
        udp_rtt_ms: Some(4.4),
        repair_ratio: Some(0.03),
    }
}

fn charge(platform: bool) -> RelayUsage {
    RelayUsage {
        platform,
        used: 18_000_000,
        reserved: 125_000_000,
        remaining: Some(12_400_000_000),
        last_budget: false,
    }
}

#[test]
fn signal_is_blank_without_a_recent_measurement() {
    assert_eq!(signal(None, None), 0);
    assert_eq!(signal(Some(f64::NAN), Some(0.0)), 0);
    assert_eq!(signal(Some(-1.), None), 0);
    for (ms, expected) in [(0., 4), (49.99, 4), (50., 3), (120., 2), (220., 1)] {
        assert_eq!(signal(Some(ms), None), expected);
    }
    for (loss, expected) in [(0.01, 3), (0.03, 2), (0.10, 1)] {
        assert_eq!(signal(Some(1.), Some(loss)), expected);
    }
    let mut link = Link::default();
    let now = Instant::now();
    link.begin(Path::Lan.into());
    link.round_trip(now, 35.);
    link.sample(now, metrics(MediaPath::Tcp));
    let old = link.summary(now + Duration::from_secs(15), true);
    assert_eq!(old.bars, 0);
    assert_eq!(old.caption(), "LAN · Free");
    assert!(old.details.is_empty());
}

#[test]
fn probing_and_tcp_fallback_never_claim_a_direct_datagram_path() {
    let mut link = Link::default();
    let now = Instant::now();
    link.begin(Route::metered(false, Some("Tokyo")));
    link.usage(Some(charge(false)), false);
    link.round_trip(now, 20.);
    link.peer_direct(true);
    for path in [MediaPath::Tcp, MediaPath::Shared] {
        link.sample(now, metrics(path));
        let state = link.summary(now, true);
        assert!(!state.name.contains("UDP"));
        assert_eq!(state.bars, 4);
        assert!(!state.details.iter().any(|(k, _)| k.contains("UDP")));
    }
    link.sample(now, metrics(MediaPath::Udp));
    let state = link.summary(now, true);
    assert_eq!(state.bars, 2);
    assert_eq!(
        state.caption(),
        "20 ms · Direct UDP · Community [Tokyo] · Used 18.0 MB · ~12.40 GB left"
    );
    assert!(state.details.contains(&("UDP repair rate", "3.00%".into())));
    assert!(state.details.contains(&("Throughput", "16.00 Mbps".into())));
    assert!(state.details.contains(&("Video rate", "15.33 Mbps".into())));
    assert!(state.details.contains(&("Codec", "HEVC".into())));
    assert!(
        state
            .details
            .iter()
            .all(|(a, b)| a.is_ascii() && !b.contains("--"))
    );
    let zh = link.summary(now, false);
    assert!(
        zh.caption()
            .contains("互助 [Tokyo] · 已用 18.0 MB · 余约 12.40 GB")
    );
    link.begin(Path::Owned.into());
    let cleared = link.summary(now, false);
    assert_eq!(cleared.caption(), "自有中继 · 免费");
    assert_eq!(cleared.bars, 0);
    assert!(cleared.details.is_empty());
}

#[test]
fn relay_updates_are_scoped_to_billing_class_and_current_attempt() {
    let mut link = Link::default();
    let now = Instant::now();
    link.begin(Route::metered(true, Some("test\nnode")));
    link.usage(Some(charge(false)), true);
    assert_eq!(
        link.summary(now, true).caption(),
        "Platform relay · Daily quota"
    );
    assert!(!link.summary(now, true).warning);
    link.usage(None, true);
    link.usage(Some(charge(true)), false);
    let good = link.summary(now, true);
    assert!(good.warning && good.charge.contains("18.0 MB"));
    link.usage(
        Some(RelayUsage {
            used: 5,
            ..charge(true)
        }),
        false,
    );
    link.usage(
        Some(RelayUsage {
            remaining: Some(7),
            ..charge(true)
        }),
        false,
    );
    assert_eq!(link.summary(now, true), good);
    link.begin(Path::Manual.into());
    link.usage(Some(charge(true)), true);
    let free = link.summary(now, true);
    assert_eq!(free.caption(), "Manual relay · Free");
    assert!(!free.warning);
    link.begin(Path::PendingRelay.into());
    assert!(!link.summary(now, true).caption().contains("Free"));
}

#[test]
fn decimal_volume_and_local_address_detection() {
    for (input, expected) in [
        (0, "0 B"),
        (999, "999 B"),
        (1000, "1.0 KB"),
        (999_999, "1.0 MB"),
        (1_000_000_000, "1.00 GB"),
        (u64::MAX, "18.45 EB"),
    ] {
        assert_eq!(volume(input), expected);
    }
    for ip in ["192.168.1.12", "172.16.1.4", "fe80::27", "fd03::4"] {
        assert_eq!(Path::direct(ip.parse().ok()), Path::Lan);
    }
    assert_eq!(Path::direct(None), Path::Direct);
    assert_eq!(Path::direct("192.0.2.20".parse().ok()), Path::Internet);
}

#[test]
fn assisted_receipts_from_other_sessions_and_unmetered_routes_are_rejected() {
    use crate::assistance::{Endpoint, Receipt};
    let session = uuid::Uuid::new_v4();
    let endpoint = |exchange: bool| -> Endpoint {
        serde_json::from_value(serde_json::json!({"session":session,"allow_control":false,
            "exchange":exchange,"owned":!exchange,"port":5005,"code":"fixture"}))
        .unwrap()
    };
    let mut link = Link::default();
    link.begin_assistance(&endpoint(true));
    let mut receipt = Receipt {
        session: uuid::Uuid::new_v4(),
        name: Some("Tokyo".into()),
        usage: charge(false),
    };
    link.assistance_receipt(&receipt);
    let now = Instant::now();
    assert_eq!(link.summary(now, true).charge, "Checking cost");
    receipt.session = session;
    link.assistance_receipt(&receipt);
    assert_eq!(link.summary(now, true).name, "Community [Tokyo]");
    link.begin_assistance(&endpoint(false));
    link.assistance_receipt(&receipt);
    assert_eq!(link.summary(now, true).caption(), "Own relay · Free");
}
