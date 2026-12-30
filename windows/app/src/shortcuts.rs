//! Customizable keyboard shortcuts shared by the main workspace, viewer canvas, and Settings UI.

#[derive(Clone, PartialEq, Eq, Debug)]
#[cfg_attr(windows, derive(serde::Serialize, serde::Deserialize))]
#[cfg_attr(windows, serde(rename_all = "camelCase"))]
pub struct ShortcutChord {
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
    pub key: String,
}

impl ShortcutChord {
    pub fn new(ctrl: bool, alt: bool, shift: bool, key: &str) -> Self {
        Self { ctrl, alt, shift, key: key.to_string() }
    }

    pub fn keycaps(&self) -> Vec<String> {
        let mut out = Vec::with_capacity(4);
        if self.ctrl {
            out.push("Ctrl".to_string());
        }
        if self.alt {
            out.push("Alt".to_string());
        }
        if self.shift {
            out.push("Shift".to_string());
        }
        out.push(self.key.clone());
        out
    }

    pub fn accelerator_text(&self) -> String {
        self.keycaps().join("+")
    }

    pub fn matches_vk(&self, ctrl: bool, alt: bool, shift: bool, vk: u16) -> bool {
        if self.ctrl != ctrl || self.alt != alt || self.shift != shift {
            return false;
        }
        key_name_for_vk(vk).is_some_and(|name| name.eq_ignore_ascii_case(&self.key))
    }

    pub fn from_vk(ctrl: bool, alt: bool, shift: bool, vk: u16) -> Result<Option<Self>, &'static str> {
        if is_modifier_vk(vk) {
            return Ok(None);
        }
        let Some(key) = key_name_for_vk(vk) else {
            return Err("不支持该按键，请使用字母、数字、方向键或功能键");
        };
        let is_fn_key = (0x70..=0x7B).contains(&vk);
        if !ctrl && !alt && !is_fn_key {
            return Err("快捷键至少需要包含 Ctrl 或 Alt 修饰键");
        }
        if !ctrl && !alt && !shift && vk == 0x77 {
            return Err("F8 已保留用于按住说话");
        }
        if ctrl && alt && !shift && vk == 0x1B {
            return Err("Ctrl+Alt+Esc 已保留用于释放远程键鼠控制");
        }
        Ok(Some(Self { ctrl, alt, shift, key: key.to_string() }))
    }
}

#[derive(Clone, PartialEq, Eq, Debug)]
#[cfg_attr(windows, derive(serde::Serialize, serde::Deserialize))]
#[cfg_attr(windows, serde(rename_all = "camelCase", default))]
pub struct ShortcutSettings {
    pub switch_device: ShortcutChord,
    pub connect_selected: ShortcutChord,
    pub toggle_fullscreen: ShortcutChord,
    pub next_display: ShortcutChord,
    pub send_ctrl_alt_del: ShortcutChord,
    pub toggle_mute: ShortcutChord,
    pub open_file_transfer: ShortcutChord,
}

impl Default for ShortcutSettings {
    fn default() -> Self {
        Self {
            switch_device: ShortcutChord::new(true, true, false, "Tab"),
            connect_selected: ShortcutChord::new(true, false, false, "Enter"),
            toggle_fullscreen: ShortcutChord::new(true, true, false, "Enter"),
            next_display: ShortcutChord::new(true, true, false, "N"),
            send_ctrl_alt_del: ShortcutChord::new(true, true, false, "End"),
            toggle_mute: ShortcutChord::new(true, true, false, "M"),
            open_file_transfer: ShortcutChord::new(true, true, false, "T"),
        }
    }
}

impl ShortcutSettings {
    pub const COUNT: usize = 7;

    pub const LABELS: [&'static str; Self::COUNT] =
        ["主窗口切换设备", "快速进入当前设备", "退出全屏 / 切换全屏", "切换下一个显示器", "发送远端 Ctrl+Alt+Del", "快速静音 / 取消静音", "打开文件传输中心"];

    pub fn get(&self, index: usize) -> Option<&ShortcutChord> {
        match index {
            0 => Some(&self.switch_device),
            1 => Some(&self.connect_selected),
            2 => Some(&self.toggle_fullscreen),
            3 => Some(&self.next_display),
            4 => Some(&self.send_ctrl_alt_del),
            5 => Some(&self.toggle_mute),
            6 => Some(&self.open_file_transfer),
            _ => None,
        }
    }

    pub fn set(&mut self, index: usize, chord: ShortcutChord) -> Result<(), &'static str> {
        for other in 0..Self::COUNT {
            if other != index && self.get(other) == Some(&chord) {
                return Err("该快捷键已分配给其他操作");
            }
        }
        match index {
            0 => self.switch_device = chord,
            1 => self.connect_selected = chord,
            2 => self.toggle_fullscreen = chord,
            3 => self.next_display = chord,
            4 => self.send_ctrl_alt_del = chord,
            5 => self.toggle_mute = chord,
            6 => self.open_file_transfer = chord,
            _ => return Err("无效的快捷键项"),
        }
        Ok(())
    }
}

pub fn is_modifier_vk(vk: u16) -> bool {
    matches!(vk, 0x10..=0x12 | 0x5B | 0x5C | 0xA0..=0xA5)
}

pub fn key_name_for_vk(vk: u16) -> Option<&'static str> {
    match vk {
        0x09 => Some("Tab"),
        0x0D => Some("Enter"),
        0x1B => Some("Esc"),
        0x20 => Some("Space"),
        0x21 => Some("PgUp"),
        0x22 => Some("PgDn"),
        0x23 => Some("End"),
        0x24 => Some("Home"),
        0x25 => Some("Left"),
        0x26 => Some("Up"),
        0x27 => Some("Right"),
        0x28 => Some("Down"),
        0x2D => Some("Ins"),
        0x2E => Some("Del"),
        0x30 => Some("0"),
        0x31 => Some("1"),
        0x32 => Some("2"),
        0x33 => Some("3"),
        0x34 => Some("4"),
        0x35 => Some("5"),
        0x36 => Some("6"),
        0x37 => Some("7"),
        0x38 => Some("8"),
        0x39 => Some("9"),
        0x41 => Some("A"),
        0x42 => Some("B"),
        0x43 => Some("C"),
        0x44 => Some("D"),
        0x45 => Some("E"),
        0x46 => Some("F"),
        0x47 => Some("G"),
        0x48 => Some("H"),
        0x49 => Some("I"),
        0x4A => Some("J"),
        0x4B => Some("K"),
        0x4C => Some("L"),
        0x4D => Some("M"),
        0x4E => Some("N"),
        0x4F => Some("O"),
        0x50 => Some("P"),
        0x51 => Some("Q"),
        0x52 => Some("R"),
        0x53 => Some("S"),
        0x54 => Some("T"),
        0x55 => Some("U"),
        0x56 => Some("V"),
        0x57 => Some("W"),
        0x58 => Some("X"),
        0x59 => Some("Y"),
        0x5A => Some("Z"),
        0x70 => Some("F1"),
        0x71 => Some("F2"),
        0x72 => Some("F3"),
        0x73 => Some("F4"),
        0x74 => Some("F5"),
        0x75 => Some("F6"),
        0x76 => Some("F7"),
        0x77 => Some("F8"),
        0x78 => Some("F9"),
        0x79 => Some("F10"),
        0x7A => Some("F11"),
        0x7B => Some("F12"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_use_ctrl_alt_enter_for_fullscreen_and_support_round_trip_edits() {
        let mut shortcuts = ShortcutSettings::default();
        assert_eq!(shortcuts.toggle_fullscreen.accelerator_text(), "Ctrl+Alt+Enter");
        assert!(shortcuts.toggle_fullscreen.matches_vk(true, true, false, 0x0D));
        assert!(!shortcuts.toggle_fullscreen.matches_vk(true, true, false, 0x46));

        let custom = ShortcutChord::from_vk(true, true, false, 0x46).unwrap().unwrap();
        assert_eq!(custom.accelerator_text(), "Ctrl+Alt+F");
        shortcuts.set(2, custom).unwrap();
        assert!(shortcuts.toggle_fullscreen.matches_vk(true, true, false, 0x46));

        // Duplicate chord rejected.
        let dup = ShortcutChord::from_vk(true, true, false, 0x4E).unwrap().unwrap();
        assert!(shortcuts.set(2, dup).is_err());

        // Reserved chords rejected.
        assert!(ShortcutChord::from_vk(true, true, false, 0x1B).is_err());
        assert!(ShortcutChord::from_vk(false, false, false, 0x77).is_err());
        assert!(ShortcutChord::from_vk(false, false, false, 0x41).is_err());
    }
}
