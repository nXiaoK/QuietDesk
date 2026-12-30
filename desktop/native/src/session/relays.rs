//! Shared captions for native per-session node menus.
use super::volume;
use quietdesk_core::relay_choice::{Charge, Choice, Phase};

pub fn action(phase: Phase, en: bool) -> &'static str {
    let (zh, english) = match phase {
        Phase::Idle | Phase::Ready => ("切换中继节点…", "Switch relay…"),
        Phase::Loading => ("正在获取节点 · 取消", "Loading relays · Cancel"),
        Phase::Preparing => ("正在准备线路 · 取消", "Preparing route · Cancel"),
        Phase::Switching => ("正在切换线路…", "Switching relay…"),
        Phase::Failed => ("未切换，保留原线路 · 重试", "Route unchanged · Retry"),
    };
    if en { english } else { zh }
}

pub fn description(c: &Choice, en: bool) -> (String, String) {
    let mut title = if c.favorite {
        "★ ".to_owned()
    } else {
        String::new()
    };
    let fallback = if en { "Relay" } else { "中继" };
    title.push_str(if c.name.trim().is_empty() {
        fallback
    } else {
        c.name.trim()
    });
    if !c.region.trim().is_empty() {
        title.push_str(" · ");
        title.push_str(c.region.trim())
    }
    if c.preferred_region {
        title.push_str(if en {
            " · Preferred region"
        } else {
            " · 优先地区"
        })
    }
    let cost = match c.charge {
        Charge::Owned => if en {
            "Own relay · Free"
        } else {
            "自有中继 · 免费"
        }
        .into(),
        Charge::Mutual(bytes) => {
            if en {
                format!("Mutual 1∶1 · {} available", volume(bytes))
            } else {
                format!("互助 1∶1 · 可用 {}", volume(bytes))
            }
        }
        Charge::Platform => if en {
            "Daily platform quota"
        } else {
            "平台日配额"
        }
        .into(),
        Charge::Standard => if en { "Platform relay" } else { "平台中继" }.into(),
    };
    (title, cost)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn labels_show_the_real_charge_without_exposing_the_helper_key() {
        let mut c = Choice {
            key: "exchange/r1234".into(),
            name: "Test".into(),
            region: "Tokyo".into(),
            charge: Charge::Mutual(2_500_000_000),
            favorite: true,
            preferred_region: true,
            current: false,
        };
        let (label, cost) = description(&c, true);
        assert!(
            label.contains("★ Test")
                && label.contains("Tokyo")
                && label.contains("Preferred region")
                && !label.contains("r1234")
        );
        assert!(cost.contains("2.50 GB") && cost.contains("1∶1"));
        c.charge = Charge::Owned;
        assert!(description(&c, false).1.contains("免费"));
        c.charge = Charge::Platform;
        assert!(description(&c, false).1.contains("配额"));
        assert!(action(Phase::Preparing, true).contains("Cancel"))
    }
}
