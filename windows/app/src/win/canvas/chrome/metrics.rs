use super::*;

impl Chrome {
    fn signal_tone(&self) -> TextTone {
        if self.measured.warning {
            return TextTone::Amber;
        }
        match self.measured.bars {
            0 => TextTone::Muted,
            1 | 2 => TextTone::Amber,
            _ => TextTone::Emerald,
        }
    }

    pub(super) fn draw_capsule(&self, dc: HDC, pill: RECT) {
        let px = |n| self.theme.scale(n);
        let base = self.theme.surface_color(if self.network_popover_open { Surface::Selection } else { Surface::Card });
        fill_round_rect(dc, &pill, px(13), base, self.theme.surface_color(Surface::Hairline));
        let mid = (pill.top + pill.bottom) / 2;
        self.theme.draw_signal_bars(dc, pill.left + px(9), mid - px(7), usize::from(self.measured.bars), self.theme.color(self.signal_tone()));
        let rect = RECT { left: pill.left + px(29), right: pill.right - px(7), ..pill };
        let mut caption = self.measured.caption();
        if self.measured.warning {
            caption.insert_str(0, "!  ");
        }
        let text = if caption.is_empty() { self.mode.label() } else { &caption };
        let flags = DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX;
        let tone = if self.measured.warning { TextTone::Amber } else { TextTone::Ink };
        draw_text_str(dc, &self.theme, text, &rect, FontRole::Small, tone, flags);
    }

    pub(super) fn metric_rows(&self) -> Vec<(&'static str, &str)> {
        let mut rows: Vec<_> = self.measured.details.iter().map(|(k, v)| (*k, v.as_str())).collect();
        if !self.resolution.is_empty() {
            rows.push((L::route_picture.text(), &self.resolution));
        }
        if let Some(fps) = &self.frame_rate {
            rows.push((L::route_fps.text(), fps));
        }
        rows
    }

    pub(super) fn popover_rect(&self, client: RECT, viewport: RECT) -> RECT {
        let px = |v| self.theme.scale(v);
        let pill = self.bar.link.get();
        let edge = client.right.min(viewport.right);
        let w = px(380).min(edge - px(12)).max(0);
        let rows = self.metric_rows().len().div_ceil(2);
        let h = px(105
            + i32::from(self.shows_relay_picker()) * 34
            + 39 * rows as i32
            + i32::from(self.measured.warning) * 21
            + i32::from(self.measured.reserved_estimate) * 24);
        let left = (pill.right - w).clamp(px(6), (edge - w - px(6)).max(px(6)));
        let top = viewport.top.max(pill.bottom) + px(5);
        RECT { left, top, right: left + w, bottom: (top + h).min(viewport.bottom - px(6)).max(top) }
    }

    /// A pinned readout folds away while its one expanded card is visible.
    pub(in crate::win::canvas) unsafe fn paint_link_card(&self, target: &ID2D1HwndRenderTarget, client: RECT, viewport: RECT, painted: bool) {
        let px = |n| self.theme.scale(n);
        let open = self.network_popover_open;
        if !open && !(painted && self.hud_visible) {
            return;
        }
        let card = if open {
            self.popover_rect(client, viewport)
        } else {
            let right = viewport.right - px(10);
            let bottom = viewport.bottom - px(12);
            RECT { right, bottom, left: (right - px(294)).max(viewport.left + px(8)), top: bottom - px(32) }
        };
        if card.right - card.left < px(72) || card.bottom - card.top < px(24) || card.top < viewport.top {
            return;
        }
        unsafe {
            if let Ok(interop) = target.cast::<ID2D1GdiInteropRenderTarget>()
                && let Ok(dc) = interop.GetDC(D2D1_DC_INITIALIZE_MODE_COPY)
            {
                if open {
                    self.draw_details(dc, card);
                } else {
                    self.draw_pinned_metrics(dc, card);
                }
                let _ = interop.ReleaseDC(None);
            }
        }
    }

    fn draw_pinned_metrics(&self, dc: HDC, card: RECT) {
        let px = |v| self.theme.scale(v);
        let values = [self.frame_rate.as_deref(), Some(self.resolution.as_str()).filter(|s| !s.is_empty()), self.connected_for.as_deref()];
        let text = values.into_iter().flatten().collect::<Vec<_>>().join("  ·  ");
        if text.is_empty() {
            return;
        }
        fill_round_rect(dc, &card, px(10), self.theme.surface_color(Surface::Card), self.theme.surface_color(Surface::Hairline));
        draw_text_str(
            dc,
            &self.theme,
            &text,
            &RECT { left: card.left + px(10), right: card.right - px(10), ..card },
            FontRole::Small,
            TextTone::Ink,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
        );
    }

    pub(super) fn switch_button(&self, card: RECT) -> Option<RECT> {
        let px = |v| self.theme.scale(v);
        let top = card.bottom - px(76);
        (top >= card.top + px(57 + 21 * i32::from(self.measured.warning)) && card.right - card.left >= px(98)).then(|| RECT {
            left: card.left + px(12),
            right: card.right - px(12),
            top,
            bottom: top + px(29),
        })
    }

    fn draw_details(&self, dc: HDC, card: RECT) {
        let px = |n| self.theme.scale(n);
        let text = |r: RECT, s: &str, role: FontRole, tone: TextTone| {
            draw_text_str(dc, &self.theme, s, &r, role, tone, DT_NOPREFIX | DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
        };
        fill_round_rect(dc, &card, px(13), self.theme.surface_color(Surface::Card), self.theme.surface_color(Surface::Hairline));
        let left = card.left + px(12);
        let right = card.right - px(12);
        let mut y = card.top + px(8);
        let line = |top| RECT { left, right, top, bottom: top + px(20) };
        let title = if self.measured.name.is_empty() { L::route_detail.text() } else { &self.measured.name };
        let width = self.connected_for.as_ref().map_or(0, |_| px(130));
        text(RECT { right: right - width, ..line(y) }, title, FontRole::Emphasis, TextTone::Ink);
        if let Some(duration) = &self.connected_for {
            text(RECT { left: right - width, ..line(y) }, duration, FontRole::Small, TextTone::Secondary);
        }
        y += px(22);
        text(line(y), &self.measured.charge, FontRole::Body, self.signal_tone());
        y += px(22);
        if self.measured.warning {
            text(line(y), L::route_last.text(), FontRole::Emphasis, TextTone::Amber);
            y += px(21);
        }
        let values = self.metric_rows();
        let rows = values.len().div_ceil(2) as i32;
        let mut footer = card.bottom - px(46);
        if let Some(picker) = &self.picker
            && let Some(button) = self.switch_button(card)
            && let Some(phase) = picker.phase()
        {
            let caption = quietdesk_desktop_native::session::relays::action(phase, crate::win::localization::english());
            fill_round_rect(dc, &button, px(7), self.theme.surface_color(Surface::Selection), self.theme.surface_color(Surface::Hairline));
            text(RECT { left: button.left + px(9), right: button.right - px(6), ..button }, caption, FontRole::Small, TextTone::Ink);
            footer = button.top - px(3);
        }
        let room = (footer - y).max(0);
        let compact = room < px(39) * rows;
        let pitch = if compact { (room / rows.max(1)).min(px(28)) } else { px(39) };
        let span = (right - left) / 2;
        for (i, (label, value)) in values.iter().enumerate() {
            let x = left + (i as i32 % 2) * span;
            let top = y + (i as i32 / 2) * pitch;
            if pitch < px(15) {
                break;
            }
            let cell = RECT { left: x + px(4), right: x + span - px(5), top, bottom: top + pitch };
            if compact {
                text(cell, &format!("{label}  {value}"), FontRole::Small, TextTone::Ink);
            } else {
                text(RECT { bottom: top + px(17), ..cell }, label, FontRole::Small, TextTone::Secondary);
                text(RECT { top: top + px(16), bottom: top + pitch - px(2), ..cell }, value, FontRole::Code, TextTone::Ink);
            }
        }
        y += rows * pitch;
        if y + px(18) <= footer && self.measured.reserved_estimate {
            text(line(y), L::route_estimate.text(), FontRole::Small, TextTone::Secondary);
        }
        let top = card.bottom - px(36);
        if top >= card.top + px(42) {
            text(RECT { right: right - px(46), ..line(top) }, L::route_pinned.text(), FontRole::Small, TextTone::Ink);
            self.theme.draw_toggle_switch(dc, &RECT { left: right - px(36), right, top, bottom: top + px(20) }, self.hud_visible, true);
        }
    }
}
