use super::*;

#[test]
fn uploads_require_continuous_consent_and_never_include_the_revision() {
    let first = consent_words("abcdef01234567890123456789012345");
    let second = consent_words("abcdef01234567890123456789012346");
    let mut state = Journal::default();
    state.begin(today());
    state.begin(today());
    assert!(state.recent.claim(first).is_none());
    state.current.arm(first);
    state.current.failure(PANIC, 1, 0, 123);
    state.current.arm(second);
    state.begin(today());
    for id in [second, [0; 4], consent_words("a"), consent_words("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz")] {
        assert!(state.recent.claim(id).is_none());
    }
    let e = state.recent.claim(first).unwrap();
    assert!(!serde_json::to_string(&e).unwrap().contains("abcdef"));
    assert!(state.recent.claim(first).is_none());
    assert!(state.recent.read(today()).is_some());
}

#[test]
fn stages_restore_and_are_isolated_to_the_worker() {
    assert_eq!(current_stage(), 0);
    {
        let _input = Stage::Input.enter();
        assert_eq!(std::thread::spawn(current_stage).join().unwrap(), 0);
        {
            let _encoding = Stage::Encode.enter();
            assert_eq!(current_stage(), 3);
        }
        assert_eq!(current_stage(), 1);
    }
    assert_eq!(current_stage(), 0);
}

#[test]
fn long_running_host_keeps_new_failures_and_expires_old_records_without_a_restart() {
    let mut state = Journal::default();
    state.begin(100);
    state.current.arm([1, 2, 3, 4]);
    state.begin(101);
    state.tick(113);
    assert!(state.recent.read(113).is_some());
    state.tick(114);
    assert_eq!(state.recent.status.load(Relaxed), 0);
    assert_eq!(state.recent.consent(), [0; 4]);
    state.tick(132);
    state.current.hosts.store(1, Relaxed);
    state.current.failure(PANIC, Stage::Input as u32, 0, 9);
    state.tick(133);
    state.begin(134);
    let report = state.recent.read(134).unwrap();
    assert_eq!((report.role, report.stage, report.kind), ("host", "input", "panic"));
    assert!(state.recent.read(146).is_none());
}

#[test]
fn expiry_unknown_data_and_first_failure() {
    let mut state = Journal::default();
    state.begin(100);
    assert!(state.recent.read(100).is_none());
    state.current.hosts.store(2, Relaxed);
    state.current.failure(EXCEPTION, Stage::Capture as u32, native_reason(0xc0000005), 0);
    state.current.hosts.store(0, Relaxed);
    state.current.failure(PANIC, Stage::Input as u32, 0, 12);
    state.begin(101);
    let report = state.recent.read(101).unwrap();
    assert_eq!((report.role, report.stage, report.kind, report.reason), ("host", "capture", "nativeCrash", "accessViolation"));
    assert!(report.site.is_none());
    assert!(state.recent.read(99).is_none());
    assert!(state.recent.read(113).is_some());
    assert!(state.recent.read(114).is_none());
    state.recent.arch.store(1000, Relaxed);
    assert!(state.recent.read(101).is_none());
    state.magic.store(0, Relaxed);
    state.begin(102);
    assert!(state.recent.read(102).is_none());
    assert_eq!(site_id(r"C:\Private\code.rs", 44), site_id("/other/src/code.rs", 44));
    // Same fixture as scripts/tests/test_windows_panic.py.
    assert_eq!(site_id("code.rs", 44), 0xaa2a1d59);
    assert_eq!(site_id(r"C:\private\app\src\code.rs", 44), 0x59dd14a8);
    assert_eq!(site_id("/build/quietdesk/windows/core/src/demo/code.rs", 44), 0xd40a66ca);
    assert_eq!(site_id("otherapp/src/code.rs", 44), 0xaa2a1d59);
    assert_eq!(site_id(file!(), 44), 0xbf138956);
    assert_ne!(site_id("code.rs", 44), site_id("code.rs", 48));
    assert_eq!(native_reason(0x12345678), 0);
}

#[test]
fn exit_marker_round_trip() {
    // Exercise actual mapping, process lifetime and panic hook in a child
    // without replacing the parent test runner's logging/exception hooks.
    const MODE: &str = "QUIETDESK_EXIT_JOURNAL_FIXTURE";
    if let Ok(mode) = std::env::var(MODE) {
        let local = std::path::PathBuf::from(std::env::var_os("LOCALAPPDATA").unwrap());
        assert_eq!(local.parent(), Some(std::env::temp_dir().as_path()));
        assert!(local.file_name().unwrap().to_string_lossy().starts_with("qd-exit-fixture-"));
        install();
        assert!(JOURNAL.get().is_some());
        match mode.as_str() {
            "first" => {
                assert!(recent().is_none());
                normal_exit();
            }
            "unfinished" => {
                assert!(recent().is_none());
                let guard = viewing();
                std::mem::forget(guard);
            }
            "thread" => {
                let r = recent().unwrap();
                assert_eq!((r.role, r.kind), ("viewer", "uncleanExit"));
                let _ = std::panic::catch_unwind(|| {
                    let _role = hosting();
                    let _input = Stage::Input.enter();
                    panic!("private_test_payload");
                });
                normal_exit();
            }
            "review" => {
                let r = recent().unwrap();
                assert_eq!((r.role, r.stage, r.kind), ("host", "input", "panic"));
                assert!(r.site.is_some());
                let text = serde_json::to_string(&r).unwrap();
                for field in ["private_test_payload", "tests.rs", "qd-exit-fixture", "personal", "message", "address"] {
                    assert!(!text.contains(field));
                }
                clear();
                assert!(recent().is_none());
                normal_exit();
            }
            _ => unreachable!(),
        }
        return;
    }
    let root = std::env::temp_dir().join(format!("qd-exit-fixture-{}", uuid::Uuid::new_v4()));
    for mode in ["first", "unfinished", "thread", "review", "first"] {
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "win::crash_report::tests::exit_marker_round_trip", "--test-threads=1"])
            .env("LOCALAPPDATA", &root)
            .env(MODE, mode)
            .output()
            .unwrap();
        assert!(output.status.success() && String::from_utf8_lossy(&output.stdout).contains("1 passed"), "unexpected child result at {mode}: {output:?}");
    }
    std::fs::remove_dir_all(root).unwrap();
}
