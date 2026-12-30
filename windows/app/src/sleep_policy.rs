// ACLineStatus can be unknown (255) on a desktop without a battery.
pub(crate) fn prevent_idle_sleep(sharing: bool, enabled: bool, ac_line_status: u8) -> bool {
    sharing && enabled && matches!(ac_line_status, 1 | 255)
}

#[test]
fn only_enabled_sharing_on_external_or_unknown_power_prevents_sleep() {
    for sharing in [false, true] {
        for enabled in [false, true] {
            assert!(!prevent_idle_sleep(sharing, enabled, 0));
            assert_eq!(prevent_idle_sleep(sharing, enabled, 1), sharing && enabled);
            assert_eq!(prevent_idle_sleep(sharing, enabled, 255), sharing && enabled);
        }
    }
}
