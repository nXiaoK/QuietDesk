use super::{Duration, PairingKey, isolated, window::WindowHost};
use crate::win::ui;
use std::thread::sleep;
use std::time::{SystemTime, UNIX_EPOCH};

fn phase(name: &str) {
    println!("QD_POWER phase={name} unix_ms={}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis());
}

#[test]
#[ignore]
fn sharing_holds_a_system_power_request() {
    isolated();
    let mut host = WindowHost::launch(&PairingKey::generate().unwrap());
    phase("sharing");
    sleep(Duration::from_secs(25));
    host.send(ui::TEST_TOGGLE_SHARE, 0);
    phase("stopped");
    sleep(Duration::from_secs(15));
    host.quit();
    phase("quit");
    let lines = host.log_lines("host system power request ");
    assert_eq!(lines.len(), 2, "{lines:?}");
    assert!(lines[0].contains("request held sharing=true") && lines[1].contains("request cleared sharing=false"), "{lines:?}");
}
