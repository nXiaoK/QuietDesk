use super::*;
use quietdesk_core::relay_choice::{Menu, Phase};
use quietdesk_desktop_native::session::relays::description;
use windows::Win32::Graphics::Gdi::ClientToScreen;

const REFRESH: usize = 1;
const FIRST: usize = 1000;

fn popup(menu: &Menu, en: bool) -> windows::core::Result<Popup> {
    unsafe {
        let result = Popup::new()?;
        let hint = if menu.options.iter().any(|option| !option.current) { L::route_switch_hint } else { L::route_no_other_nodes };
        AppendMenuW(result.0, MF_STRING | MF_GRAYED, 0, hint.wide())?;
        for (i, option) in menu.options.iter().enumerate() {
            let (label, cost) = description(option, en);
            let label = label.chars().take(72).collect::<String>().replace('&', "&&");
            let flags = if option.current { MF_STRING | MF_GRAYED | MF_CHECKED } else { MF_STRING };
            AppendMenuW(result.0, flags, FIRST + i, PCWSTR(wide(&format!("{label}    ·    {cost}")).as_ptr()))?;
        }
        AppendMenuW(result.0, MF_SEPARATOR, 0, None)?;
        AppendMenuW(result.0, MF_STRING, REFRESH, L::route_refresh_nodes.wide())?;
        Ok(result)
    }
}

// Do not hold a window borrow across the native menu. Connection, consent
// and UI identity can all change while Windows dispatches nested messages.
pub(super) unsafe fn show(window: HWND, mut at: POINT) {
    unsafe {
        let original = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
        let (mailbox, generation, picker, menu) = {
            let Some(c) = original.as_mut() else { return };
            if !c.current_generation() || !c.connected || c.closing {
                return;
            }
            let Some(picker) = c.chrome.picker.clone() else { return };
            let Some(menu) = picker.menu() else { return };
            match menu.phase {
                Phase::Loading | Phase::Preparing => {
                    picker.cancel();
                    c.draw();
                    return;
                }
                Phase::Idle | Phase::Failed => {
                    picker.refresh();
                    c.draw();
                    return;
                }
                Phase::Switching => return,
                Phase::Ready => {}
            }
            c.stop_talk();
            if c.owns_input() {
                c.release()
            }
            (c.mailbox.clone(), c.generation, picker, menu)
        };
        let Ok(popup) = popup(&menu, crate::win::localization::english()) else { return };
        let _ = ClientToScreen(window, &mut at);
        let id = TrackPopupMenu(popup.0, TPM_RETURNCMD | TPM_NONOTIFY, at.x, at.y, None, window, None).0 as usize;
        let current = GetWindowLongPtrW(window, GWLP_USERDATA) as *mut Canvas;
        if current != original || id == 0 {
            return;
        }
        let Some(c) = current.as_mut() else { return };
        if !Arc::ptr_eq(&mailbox, &c.mailbox) || c.generation != generation || !c.current_generation() || !c.connected || c.closing {
            return;
        }
        if id == REFRESH {
            picker.refresh();
        } else if let Some(item) = id.checked_sub(FIRST).and_then(|i| menu.options.get(i))
            && picker.menu().is_some_and(|v| v.options.contains(item))
        {
            picker.select(&item.key);
        }
        c.draw();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::relay_choice::{Charge, Choice};
    #[test]
    fn menu_shows_real_cost_and_disables_the_current_relay() {
        let first = Choice {
            key: "ra".into(),
            name: "Test".into(),
            region: "".into(),
            charge: Charge::Standard,
            favorite: false,
            preferred_region: false,
            current: true,
        };
        let second = Choice { key: "exchange/rb".into(), name: "Test & B".into(), charge: Charge::Mutual(27_000_000), current: false, ..first.clone() };
        let model = Menu { options: vec![first, second], phase: Phase::Ready };
        for en in [true, false] {
            let list = popup(&model, en).unwrap();
            unsafe {
                assert_ne!(GetMenuState(list.0, FIRST as u32, MF_BYCOMMAND) & MF_GRAYED.0, 0);
                assert_eq!(GetMenuState(list.0, (FIRST + 1) as u32, MF_BYCOMMAND) & MF_GRAYED.0, 0);
                let mut buffer = [0u16; 200];
                let len = GetMenuStringW(list.0, (FIRST + 1) as u32, Some(&mut buffer), MF_BYCOMMAND);
                let label = String::from_utf16_lossy(&buffer[..len as usize]);
                assert!(label.contains("Test && B") && label.contains("27.0 MB") && label.contains("1∶1") && !label.contains("exchange"));
            }
        }
    }
}
