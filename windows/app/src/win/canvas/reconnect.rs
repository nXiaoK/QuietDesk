//! The disconnected picture remains visible underneath this overlay. The
//! retry supervisor owns the clock and attempt number, never the UI timer.
use super::*;

pub(super) struct RetryPanel {
    pub(super) status: HWND,
    pub(super) detail: HWND,
    pub(super) retry: HWND,
    pub(super) cancel: HWND,
}

impl RetryPanel {
    pub(super) unsafe fn new(window: HWND, instance: HINSTANCE, chrome: &Chrome) -> windows::core::Result<Self> {
        unsafe {
            let control = |class, title, id, style| -> windows::core::Result<HWND> {
                let child =
                    CreateWindowExW(WINDOW_EX_STYLE(0), class, title, WS_CHILD | style, 0, 0, 0, 0, Some(window), Some(HMENU(id as _)), Some(instance), None)?;
                Ok(child)
            };
            let status_style = WINDOW_STYLE(0x0201 | 0x4000 | 0x0080); // SS_CENTER | SS_CENTERIMAGE | SS_ENDELLIPSIS | SS_NOPREFIX
            let button_style = WS_TABSTOP | WINDOW_STYLE(BS_OWNERDRAW as u32);
            let panel = Self {
                status: control(w!("STATIC"), w!(""), 0, status_style)?,
                detail: control(w!("STATIC"), w!(""), 0, status_style)?,
                retry: control(w!("BUTTON"), L::retry_now.wide(), RETRY_NOW, button_style)?,
                cancel: control(w!("BUTTON"), L::cancel_retry.wide(), CANCEL_RETRY, button_style)?,
            };
            panel.apply_font(chrome);
            Ok(panel)
        }
    }

    pub(super) unsafe fn apply_font(&self, chrome: &Chrome) {
        unsafe {
            for (control, role) in
                [(self.status, FontRole::SectionTitle), (self.detail, FontRole::Small), (self.retry, FontRole::Body), (self.cancel, FontRole::Body)]
            {
                let font = WPARAM(chrome.theme.font(role).0 as usize);
                SendMessageW(control, WM_SETFONT, Some(font), Some(LPARAM(1)));
            }
        }
    }

    fn bounds(viewport: RECT, chrome: &Chrome) -> RECT {
        let px = |value| chrome.theme.scale(value);
        let width = px(480).min((viewport.right - viewport.left - px(24)).max(0));
        let left = (viewport.left + viewport.right - width) / 2;
        let height = px(136);
        let top = viewport.top + ((viewport.bottom - viewport.top - height) / 2).max(0);
        RECT { left, top, right: left + width, bottom: top + height }
    }

    pub(super) unsafe fn layout(&self, viewport: RECT, chrome: &Chrome) {
        unsafe {
            let px = |value| chrome.theme.scale(value);
            let padding = px(18);
            let gap = px(8);
            let card = Self::bounds(viewport, chrome);
            let width = (card.right - card.left - 2 * padding).max(0);
            let button = px(130).min((width - gap).max(0) / 2);
            let buttons_left = (card.left + card.right - button * 2 - gap) / 2;
            let flags = SWP_NOZORDER | SWP_NOACTIVATE;
            let _ = SetWindowPos(self.status, None, card.left + padding, card.top + px(13), width, px(28), flags);
            let _ = SetWindowPos(self.detail, None, card.left + padding, card.top + px(44), width, px(24), flags);
            let _ = SetWindowPos(self.retry, None, buttons_left, card.top + px(84), button, px(34), flags);
            let _ = SetWindowPos(self.cancel, None, buttons_left + button + gap, card.top + px(84), button, px(34), flags);
        }
    }

    pub(super) unsafe fn paint(target: &ID2D1HwndRenderTarget, brush: &ID2D1SolidColorBrush, viewport: RECT, chrome: &Chrome) {
        let bounds = Self::bounds(viewport, chrome);
        let radius = chrome.theme.scale(10) as f32;
        let card = D2D1_ROUNDED_RECT {
            rect: D2D_RECT_F { left: bounds.left as f32, top: bounds.top as f32, right: bounds.right as f32, bottom: bounds.bottom as f32 },
            radiusX: radius,
            radiusY: radius,
        };
        unsafe {
            let scrim = D2D_RECT_F { left: viewport.left as f32, top: viewport.top as f32, right: viewport.right as f32, bottom: viewport.bottom as f32 };
            brush.SetColor(&D2D1_COLOR_F { r: 0.03, g: 0.06, b: 0.11, a: 0.48 });
            target.FillRectangle(&scrim, brush);
            brush.SetColor(&color_for_target(chrome.theme.surface_color(Surface::Card)));
            target.FillRoundedRectangle(&card, brush);
            brush.SetColor(&color_for_target(chrome.theme.surface_color(Surface::Hairline)));
            target.DrawRoundedRectangle(&card, brush, 1.0, None);
        }
    }

    pub(super) unsafe fn visible(&self, visible: bool) {
        unsafe {
            for control in [self.status, self.detail, self.retry, self.cancel] {
                let _ = ShowWindow(control, if visible { SW_SHOWNA } else { SW_HIDE });
            }
        }
    }
}

/// A remote reason is informational only. Keep it separate from local actions,
/// remove layout and bidi controls, and bound the text copied to Win32.
fn display_reason(reason: &str) -> String {
    super::super::localization::connection_error(reason)
        .chars()
        .take(240)
        .map(|ch| if ch.is_control() || matches!(ch, '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}') { ' ' } else { ch })
        .collect()
}

pub(super) fn caption(status: &RetryStatus, now: Instant, english: bool) -> (String, String) {
    match status {
        RetryStatus::Waiting { attempt, deadline, reason } => {
            let remaining = deadline.saturating_duration_since(now);
            let seconds = remaining.as_secs() + u64::from(remaining.subsec_nanos() != 0);
            let title = match (english, seconds) {
                (true, 0) => format!("Retry {attempt} is about to start"),
                (true, _) => format!("Retry {attempt} in {seconds} s"),
                (false, 0) => format!("第 {attempt} 次重连即将开始"),
                (false, _) => format!("第 {attempt} 次重连，{seconds} 秒后重试"),
            };
            (title, display_reason(reason))
        }
        RetryStatus::Switching { fallback } => {
            let title = match (english, fallback) {
                (true, false) => "Switching relay…",
                (true, true) => "Relay unavailable · Trying automatic routing…",
                (false, false) => "正在切换中继…",
                (false, true) => "节点不可用，正在自动选路…",
            };
            (title.into(), String::new())
        }
        RetryStatus::Connecting { attempt } => {
            let title = if english { format!("Reconnecting · Attempt {attempt}") } else { format!("正在进行第 {attempt} 次重连…") };
            let hint = if english { "Waiting for the remote device" } else { "正在等待远程设备响应" };
            (title, hint.into())
        }
        RetryStatus::Deferred { reason } => {
            let title = if english { "Return to this window to reconnect" } else { "已暂停重连，返回窗口后继续" };
            (title.into(), display_reason(reason))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_controls_stay_inside_the_picture_in_full_screen_and_windowed_modes() {
        use windows::Win32::Graphics::Gdi::MapWindowPoints;
        unsafe {
            let instance = HINSTANCE(GetModuleHandleW(None).unwrap().0);
            for dpi in [96, 120, 144, 192] {
                let parent = CreateWindowExW(WINDOW_EX_STYLE(0), w!("STATIC"), w!(""), WS_POPUP, 0, 0, 100, 100, None, None, None, None).unwrap();
                let chrome = Chrome::new(parent, instance, dpi, false).unwrap();
                let panel = RetryPanel::new(parent, instance, &chrome).unwrap();
                for full_screen in [false, true] {
                    let client = RECT { right: chrome.theme.scale(900), bottom: chrome.theme.scale(270), ..Default::default() };
                    let view = chrome.viewport(client, full_screen);
                    let card = RetryPanel::bounds(view, &chrome);
                    assert!(card.left >= view.left && card.right <= view.right && card.top >= view.top && card.bottom <= view.bottom);
                    panel.layout(view, &chrome);
                    let [title, hint, retry, cancel] = [panel.status, panel.detail, panel.retry, panel.cancel].map(|window| {
                        let mut rect = RECT::default();
                        GetWindowRect(window, &mut rect).unwrap();
                        let mut points = [POINT { x: rect.left, y: rect.top }, POINT { x: rect.right, y: rect.bottom }];
                        MapWindowPoints(None, Some(parent), &mut points);
                        assert!(points[0].x > card.left && points[0].y > card.top);
                        assert!(points[1].x < card.right && points[1].y < card.bottom);
                        points
                    });
                    assert!(title[1].y < hint[0].y && hint[1].y < retry[0].y && retry[1].x < cancel[0].x);
                }
                DestroyWindow(parent).unwrap();
            }
        }
    }

    #[test]
    fn retry_copy_uses_the_real_deadline_and_separates_untrusted_detail() {
        let now = Instant::now();
        let wait = RetryStatus::Waiting { attempt: 2, deadline: now + Duration::from_millis(1001), reason: "连接中断".into() };
        assert_eq!(caption(&wait, now, false), ("第 2 次重连，2 秒后重试".into(), "连接中断".into()));
        assert_eq!(caption(&wait, now, true).0, "Retry 2 in 2 s");
        assert_eq!(caption(&wait, now + Duration::from_secs(2), false).0, "第 2 次重连即将开始");
        assert_eq!(caption(&RetryStatus::Connecting { attempt: 2 }, now, false).0, "正在进行第 2 次重连…");
        let defer = RetryStatus::Deferred { reason: "断开\n\u{202e}abc".into() };
        assert_eq!(caption(&defer, now, false), ("已暂停重连，返回窗口后继续".into(), "断开  abc".into()));
        assert_eq!(display_reason(&"字".repeat(512)).chars().count(), 240);
    }
}
