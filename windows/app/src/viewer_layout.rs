//! Shared windowed / full-screen control geometry. The only variable group
//! is the display strip. Keep the active display in view at any DPI.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct LayoutRect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

pub fn scale_px(dpi: u32, value: i32) -> i32 {
    (value as f32 * dpi as f32 / 96.0).round() as i32
}

#[derive(Clone, Debug)]
pub struct ViewerTopBarLayout {
    pub height: i32,
    pub identity: LayoutRect,
    pub tabs: Vec<(usize, LayoutRect)>,
    pub display_menu: Option<LayoutRect>,
    pub all_display_tabs_visible: bool,
    pub link: LayoutRect,
    pub controls: LayoutRect,
    pub drawer: LayoutRect,
    pub disconnect: LayoutRect,
}

pub fn compute_viewer_topbar(client_width: i32, dpi: u32, displays: usize, active: usize) -> ViewerTopBarLayout {
    let px = |v| scale_px(dpi, v);
    let margin = px(8);
    let gap = px(5);
    let multi = displays > 1;
    let wrapped = client_width < px(if multi { 800 } else { 670 });
    let compact = client_width
        < px(if wrapped {
            500
        } else if displays >= 4 {
            1190
        } else {
            935
        });
    let row = px(44);
    let item = |x: i32, w: i32, y: i32| LayoutRect { left: x, top: y + px(6), right: x + w, bottom: y + row - px(6) };
    let leave_w = px(if compact { 32 } else { 74 });
    let drawer_w = px(if compact { 36 } else { 78 });
    let controls_w = px(if compact { 47 } else { 156 });
    let disconnect = item(client_width - margin - leave_w, leave_w, 0);
    let drawer = item(disconnect.left - gap - drawer_w, drawer_w, 0);
    let controls = item(drawer.left - gap - controls_w, controls_w, 0);
    let identity_w = if wrapped { controls.left - margin - gap } else { (client_width / 6).clamp(px(94), px(208)) };
    let identity = item(margin, identity_w.max(0), 0);
    let y = if wrapped { row } else { 0 };
    let start = if wrapped { margin } else { identity.right + gap };
    let limit = if wrapped { client_width - margin } else { controls.left - gap };
    let space = (limit - start).max(0);
    let tab_w = px(42);
    let menu_w = px(35);
    let wide = client_width >= px(960);
    let slots = if wide { displays.min(6) as i32 } else { 1 };
    let min_displays = if multi { (tab_w + gap) * slots + menu_w + gap } else { 0 };
    let link_w = if multi { (space / 2).clamp(px(272), px(416)).min((space - min_displays).max(0)) } else { space.min(px(416)) };
    let link_left = if multi { limit - link_w } else { start + (space - link_w) / 2 };
    let link = item(link_left, link_w, y);
    let mut tabs = Vec::new();
    let display_menu = if multi {
        let available = link.left - start - menu_w - gap;
        let n = displays.min((available / (tab_w + gap)).max(1) as usize);
        let first = active.min(displays - 1).saturating_sub(n / 2).min(displays - n);
        let width = (available / (n as i32) - gap).min(px(108));
        let mut x = start;
        for index in first..first + n {
            tabs.push((index, item(x, width, y)));
            x += width + gap;
        }
        Some(item(x, menu_w, y))
    } else {
        None
    };
    let all_display_tabs_visible = wide && (2..=6).contains(&displays) && tabs.len() == displays;
    ViewerTopBarLayout {
        height: if wrapped { 2 * row } else { row },
        identity,
        tabs,
        display_menu,
        all_display_tabs_visible,
        link,
        controls,
        drawer,
        disconnect,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn all_groups_are_reachable_and_disjoint_even_with_many_displays() {
        for dpi in [84, 96, 108, 120, 144, 192, 240] {
            for width in [320, 360, 480, 499, 500, 540, 600, 640, 669, 670, 799, 800, 934, 935, 960, 1100, 1280, 1920] {
                let screen = scale_px(dpi, width);
                for n in [0, 1, 2, 6, 16] {
                    for active in 0..n.max(1) {
                        let bar = compute_viewer_topbar(screen, dpi, n, active);
                        let mut controls = vec![bar.identity, bar.link, bar.controls, bar.drawer, bar.disconnect];
                        controls.extend(bar.display_menu);
                        controls.extend(bar.tabs.iter().map(|v| v.1));
                        assert_eq!(bar.display_menu.is_some(), n > 1);
                        assert_eq!(bar.all_display_tabs_visible, (2..=6).contains(&n) && width >= 960);
                        assert_eq!(bar.tabs.iter().any(|&(i, _)| i == active), n > 1);
                        if n == 6 && width >= 960 {
                            assert_eq!(bar.tabs.len(), n);
                        }
                        for (i, r) in controls.iter().enumerate() {
                            assert!(
                                r.left >= 0 && r.right <= screen && r.bottom <= bar.height && r.bottom > r.top && r.right > r.left,
                                "dpi={dpi}, width={width}, {r:?}"
                            );
                            for s in &controls[i + 1..] {
                                assert!(
                                    r.left >= s.right || r.right <= s.left || r.top >= s.bottom || r.bottom <= s.top,
                                    "overlay at dpi {dpi} width {width}: {r:?}, {s:?}"
                                );
                            }
                        }
                    }
                }
            }
        }
    }
}
