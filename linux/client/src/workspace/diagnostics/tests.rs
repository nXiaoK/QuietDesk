use super::*;
fn report() -> Value {
    json!({"path":"community","samples":[
        {"elapsed":2.0,"sent":20,"received":1000,"frames":60,"sum":80.0,"count":2},
        {"elapsed":2.0,"sent":20,"received":300,"frames":6,"sum":100.0,"count":1},
        {"elapsed":2.0,"sent":10,"received":15,"frames":0,"sum":0.0,"count":0}
    ]})
}
#[test]
fn saved_reports_are_account_scoped_and_export_uses_only_the_visible_bytes() {
    let folder = std::env::temp_dir().join(token());
    DirBuilder::new().mode(0o700).create(&folder).unwrap();
    let mut history = History::load(folder.clone());
    let membership = Some(Owner {
        server: "https://owner.example".into(),
        account: "private-test-owner".into(),
        device: Uuid::new_v4(),
    });
    history.sink(membership.clone(), false).publish(report());
    assert!(history.ingest(&membership).is_ok());
    assert!(!folder.join(FILE).exists());
    let snapshot = history.preview(&membership);
    assert!(snapshot.contains("community"));
    assert!(!snapshot.contains("owner"));
    history.sink(membership.clone(), true).publish(report());
    assert!(history.ingest(&membership).is_ok());
    let history = History::load(folder.clone());
    assert!(history.view(&None, true).reports.is_empty());
    assert_eq!(history.view(&membership, true).reports.len(), 1);
    let quality = history.rows[0].detail(true);
    assert_eq!(quality.idle, 2.);
    assert_eq!(quality.drops, 1);
    assert_eq!(quality.overview.rtt, Some(60.));
    assert_eq!(quality.overview.bytes, "1365");
    assert_eq!(quality.overview.fps, Some(16.5));
    assert_eq!(quality.relayed, Some(100.));
    assert_eq!(quality.timeline.len(), 3);
    assert!(quality.timeline[2].rtt.is_none() && quality.overview.loss.is_none());
    let destination = save_as_new(folder.clone(), &snapshot).unwrap();
    assert_eq!(fs::read(&destination).unwrap(), snapshot.as_bytes());
    assert_eq!(
        fs::metadata(destination).unwrap().permissions().mode() & 0o777,
        0o600
    );
    fs::remove_dir_all(folder).unwrap();
}
#[test]
fn reject_unbounded_or_non_metric_fields() {
    let mut data = report();
    data["name"] = json!("private");
    assert!(serde_json::from_value::<Report>(data).is_err());
    let mut data = report();
    data["samples"][0]["elapsed"] = json!(-1);
    assert!(!serde_json::from_value::<Report>(data).unwrap().valid());
}
