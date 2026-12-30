use super::menus::Menu;
use super::*;

impl Chrome {
    pub(super) fn compose(&mut self, view: &View, device: &Device<'_>, w: i32, h: i32) -> Scene {
        let en = view.controls.english;
        let t = |zh, english| if en { english } else { zh };
        let mut scene = Scene::default();
        let state = &view.controls;
        let mic = view.microphone.lock().unwrap().status;
        self.flags = i32::from(view.connected && view.remote_audio)
            | (i32::from(view.clipboard_allowed(true) || view.clipboard_allowed(false)) << 1)
            | (i32::from(view.connected && mic != MicStatus::Unavailable) << 2)
            | (i32::from(view.connected && matches!(mic, MicStatus::Live | MicStatus::Muted)) << 3)
            | (i32::from(view.applications.available()) << 4)
            | (i32::from(self.showing()) << 5)
            | (i32::from(self.edit.is_some()) << 6)
            | (i32::from(view.board.marking) << 7);
        let summary = view.link.summary(Instant::now(), en);
        scene.add(0, Cell::new(Rect(0, 0, w, HEADER), "").fill(BAR));
        scene.add(0, Cell::new(Rect(0, HEADER - 1, w, 1), "").fill(LINE));
        let multi = state.displays.len() > 1
            && !view.applications.only()
            && view.applications.selection().is_none();
        let compact = w < 980;
        let device_width = if w < 700 { 86 } else { (w / 5).clamp(150, 262) };
        let audio_width = if w < 840 {
            40
        } else if compact {
            100
        } else if en {
            162
        } else {
            122
        };
        let tools_width = if w < 800 { 40 } else { 88 };
        let leave_width = if compact { 40 } else { 84 };
        let leave_x = w - leave_width - 6;
        let tools_x = leave_x - tools_width - 4;
        let sound_x = tools_x - audio_width - 4;
        let mut button = |x: i32, width: i32, label: &str, icon: i32, panel: Panel, tone: i32| {
            let active = self.panel == Some(panel);
            scene.add(
                0,
                Cell::new(Rect(x, 6, width, HEADER - 12), label)
                    .style(
                        ROUND
                            | if panel == Panel::Security {
                                MIDDLE
                            } else {
                                SMALL
                            },
                    )
                    .fill(if active {
                        TINT
                    } else if panel == Panel::Route {
                        WHITE
                    } else {
                        0
                    })
                    .ink(if active { BLUE } else { tone })
                    .icon(icon)
                    .action(Action::Toggle(panel)),
            );
        };
        let (shield, ink) = match state.protection.shield() {
            Shield::Disconnected => (1, MUTED),
            Shield::Encrypted => (2, INK),
            Shield::Pending => (3, WARNING),
            Shield::Private | Shield::Dimmed => (4, BLUE),
        };
        let heading = if view.host.is_empty() {
            t("远程桌面", "Remote desktop").to_owned()
        } else {
            format!(
                "{}{}{}",
                clean(&view.host, 60),
                view.application_title(en),
                if !view.can_control || state.watch {
                    t(" · 仅观看", " · View only")
                } else {
                    ""
                }
            )
        };
        button(5, device_width, &heading, shield, Panel::Security, ink);
        button(
            sound_x,
            audio_width,
            if audio_width == 40 {
                ""
            } else if compact {
                t("声音", "Sound")
            } else {
                t("声音与控制", "Sound & control")
            },
            5,
            Panel::Sound,
            INK,
        );
        button(
            tools_x,
            tools_width,
            if tools_width == 40 {
                ""
            } else {
                if view.tools.chat.unread {
                    t("新消息", "New")
                } else {
                    t("工具", "Tools")
                }
            },
            7,
            Panel::Tools,
            if view.tools.chat.unread { BLUE } else { INK },
        );
        let mut route_x = 10 + device_width;
        if multi {
            let selected = state
                .displays
                .iter()
                .position(|d| Some(d.id) == state.selected);
            let count = state.displays.len();
            let inline = count <= 3 && w >= 1030;
            if !inline {
                let width = if w < 780 { 40 } else { 82 };
                let label = if width == 40 {
                    String::new()
                } else {
                    selected.map_or_else(|| count.to_string(), |i| format!("{} / {count}", i + 1))
                };
                button(route_x, width, &label, 15, Panel::Displays, INK);
                route_x += width + 5;
            } else {
                for (i, display) in state.displays.iter().enumerate() {
                    let selected = Some(i) == selected;
                    let action = if state.pending.is_none() {
                        Action::Display(display.id, state.revision)
                    } else {
                        Action::Nothing
                    };
                    scene.add(
                        0,
                        Cell::new(Rect(route_x, 7, 34, 36), &(i + 1).to_string())
                            .style(ROUND | CENTER | BOLD)
                            .fill(if selected { TINT } else { WHITE })
                            .ink(if selected { BLUE } else { MUTED })
                            .action(action),
                    );
                    route_x += 37;
                }
                route_x += 4;
            }
        }
        let route = if !view.connected {
            clean(&view.status, 96)
        } else if summary.warning {
            format!("!  {}", summary.caption())
        } else {
            summary.caption()
        };
        let tone = if summary.warning {
            WARNING
        } else if summary.bars == 0 {
            MUTED
        } else {
            INK
        };
        let route_w = (sound_x - route_x - 8).min(510);
        let chip_x = route_x + (sound_x - 8 - route_x - route_w) / 2;
        scene.add(
            0,
            Cell::new(Rect(chip_x, 6, route_w, 38), &route)
                .style(ROUND | SMALL | TWO)
                .fill(if summary.warning {
                    0xfff1dc
                } else if self.panel == Some(Panel::Route) {
                    TINT
                } else {
                    WHITE
                })
                .ink(tone)
                .icon(10 + i32::from(summary.bars))
                .action(Action::Toggle(Panel::Route)),
        );
        scene.add(
            0,
            Cell::new(
                Rect(leave_x, 6, leave_width, 38),
                if compact { "" } else { t("断开", "Leave") },
            )
            .icon(8)
            .style(SMALL | ROUND)
            .fill(0xffedef)
            .ink(0xaf2534)
            .action(Action::Shortcut(9)),
        );

        if let Some(panel) = self.panel {
            let rows = self.menu(panel, view, device, &summary);
            let center = match panel {
                Panel::Route => chip_x + route_w / 2,
                Panel::Security => 8,
                Panel::Displays => device_width + 48,
                _ => w - 12,
            };
            self.card(&mut scene, rows, panel, center, (w, h), view);
        }
        let budget = view.budget_until.is_some_and(|end| Instant::now() < end);
        if view.connected
            && (budget || !view.status.is_empty() || view.capture.active() || view.board.marking)
            && self.panel.is_none()
            && !view.applications.visible()
        {
            let width = (w - 36).min(590);
            scene.add(
                1,
                Cell::new(
                    Rect((w - width) / 2, h - 57, width, 40),
                    &clean(
                        if budget {
                            t(
                                "已进入最后一段额度，耗尽后中继将断开。",
                                "Last quota segment. The relay will disconnect when it runs out.",
                            )
                        } else if view.board.marking {
                            t("拖动画面标注 · Esc 退出", "Drag to annotate · Esc to exit")
                        } else if view.capture.active() {
                            view.capture.message(en)
                        } else {
                            &view.status
                        },
                        144,
                    ),
                )
                .style(CENTER | ROUND | TWO | SMALL)
                .fill(0x253149)
                .ink(WHITE),
            );
        }
        scene
    }

    pub(super) fn card(
        &mut self,
        scene: &mut Scene,
        menu: Menu,
        panel: Panel,
        center: i32,
        (w, h): (i32, i32),
        view: &View,
    ) {
        let drawer = panel == Panel::Tools;
        let width = if drawer {
            SIDEBAR.min(w)
        } else {
            (w - 14).clamp(1, 412)
        };
        let x = if drawer {
            w - width
        } else {
            (center - width / 2).clamp(6, (w - width - 6).max(6))
        };
        let y = HEADER + if drawer { 0 } else { 4 };
        let row_height = if panel == Panel::Route { 30 } else { 36 };
        let start = if drawer { 83 } else { 47 };
        let input = drawer && self.composer().is_some();
        let extra = if input { 56 } else { 12 };
        let capacity = ((h - y - start - extra) / row_height).max(1) as usize;
        let count = menu.rows.len();
        let visible = capacity.min(count);
        let height = if drawer {
            h - y
        } else {
            55 + visible as i32 * row_height
        };
        if drawer {
            scene.sidebar = width;
        }
        if self
            .cursor
            .is_some_and(|i| i >= count + if input { 2 } else { 0 })
        {
            self.cursor = None;
        }
        if let Some(cursor) = self.cursor {
            self.first = self
                .first
                .min(cursor)
                .max((cursor + 1).saturating_sub(visible));
        }
        self.first = self.first.min(count.saturating_sub(visible));
        let layer = if drawer { 2 } else { 3 };
        let style = if drawer { 0 } else { ROUND };
        scene.add(
            layer,
            Cell::new(Rect(x, y, width, height), "")
                .fill(LINE)
                .style(style),
        );
        scene.add(
            layer,
            Cell::new(Rect(x + 1, y + 1, width - 2, height - 2), "")
                .fill(WHITE)
                .style(style),
        );
        if drawer {
            self.draw_tabs(scene, view, x, width)
        } else {
            scene.add(
                layer,
                Cell::new(Rect(x + 8, y + 5, width - 54, 34), &menu.title).style(TITLE),
            );
            scene.add(
                layer,
                Cell::new(Rect(x + width - 43, y + 5, 36, 34), "")
                    .icon(8)
                    .ink(MUTED)
                    .action(Action::Dismiss),
            );
            scene.add(
                layer,
                Cell::new(Rect(x + 12, y + 42, width - 24, 1), "").fill(LINE),
            );
        }
        scene.keyboard = menu
            .rows
            .iter()
            .map(|row| {
                if row.enabled {
                    row.action
                } else {
                    Action::Nothing
                }
            })
            .collect();
        for (index, row) in menu.rows.iter().enumerate().skip(self.first).take(visible) {
            let top = y + start + (index - self.first) as i32 * row_height;
            let chosen = self.cursor == Some(index);
            let highlighted = row.enabled && (chosen || row.icon == 9);
            let text = if !row.enabled {
                0x8993a1
            } else if highlighted {
                BLUE
            } else if row.strong {
                WARNING
            } else {
                INK
            };
            let detail = !row.detail.is_empty();
            let bg = if highlighted {
                TINT
            } else if row.strong {
                0xfff3df
            } else if chosen || detail && index % 2 == 0 {
                BAR
            } else {
                0
            };
            let mut cell = Cell::new(Rect(x + 9, top, width - 20, row_height - 2), &row.label)
                .ink(text)
                .fill(bg)
                .style(ROUND | if detail || row.strong { SMALL } else { 0 })
                .icon(row.icon)
                .action(scene.keyboard[index]);
            if detail {
                cell.rect.2 = 124;
                cell.ink = MUTED;
                scene.add(
                    layer,
                    Cell::new(Rect(x + 125, top, width - 137, row_height - 2), &row.detail)
                        .ink(INK)
                        .style(SMALL | END)
                        .action(scene.keyboard[index])
                        .fill(bg),
                );
            }
            scene.add(layer, cell);
        }
        if input {
            self.draw_composer(
                scene,
                view,
                Rect(x, y + start + visible as i32 * row_height, width, h),
            )
        }
        if count > visible {
            let track = visible as i32 * row_height;
            let length = (track * visible as i32 / count as i32).max(12);
            let offset = self.first as i32 * (track - length) / (count - visible) as i32;
            scene.add(
                layer,
                Cell::new(Rect(x + width - 7, y + start + offset, 3, length), "").fill(0xb4c3d9),
            );
        }
    }
}
