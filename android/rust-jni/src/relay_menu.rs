//! Android only sees the presentation of a supervised choice. Every published
//! list has a fresh scope so an old button cannot spend against a refreshed list.
use quietdesk_core::relay_choice::{Charge, Choice, Menu, Phase, Picker};
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Action {
    Refresh,
    Select(String),
    Cancel,
}

#[derive(Default)]
pub struct RelayMenu {
    picker: Option<Picker>,
    scope: Uuid,
    published: Option<Phase>,
    dirty: bool,
}

impl RelayMenu {
    pub fn bind(&mut self, picker: Option<Picker>) {
        self.picker = picker;
        self.scope = Uuid::nil();
        self.dirty = self.published.is_some();
    }

    pub fn event(&mut self) -> Option<Value> {
        let phase = self.picker.as_ref().and_then(Picker::phase);
        if !self.dirty && phase == self.published {
            return None;
        }
        self.dirty = false;
        let menu = self.picker.as_ref().and_then(Picker::menu);
        self.published = menu.as_ref().map(|v| v.phase);
        if self.scope.is_nil() || !matches!(self.published, Some(Phase::Loading | Phase::Preparing))
        {
            self.scope = Uuid::new_v4();
        }
        Some(json!({"event":"relayMenu","menu":menu.map(|m|present(self.scope, m))}))
    }

    pub fn perform(&mut self, scope: Uuid, command: Action) -> i32 {
        let Some(picker) = &self.picker else {
            return -3;
        };
        if scope.is_nil() || scope != self.scope || self.dirty && !matches!(command, Action::Cancel)
        {
            return -3;
        }
        let accepted = match command {
            Action::Refresh => picker.refresh(),
            Action::Select(key) => picker.select(&key),
            Action::Cancel => picker.cancel(),
        };
        self.dirty = true;
        if accepted { 0 } else { -3 }
    }
}

fn option(c: Choice) -> Value {
    let (billing, available) = match c.charge {
        Charge::Standard => ("standard", None),
        Charge::Owned => ("owned", None),
        Charge::Platform => ("platform", None),
        Charge::Mutual(bytes) => ("mutual", Some(bytes.to_string())),
    };
    json!({"key":c.key, "name":c.name, "region":c.region, "billing":billing, "available":available,
           "favorite":c.favorite, "preferred":c.preferred_region, "current":c.current})
}

fn present(scope: Uuid, menu: Menu) -> Value {
    let phase = match menu.phase {
        Phase::Idle => "idle",
        Phase::Loading => "loading",
        Phase::Ready => "ready",
        Phase::Preparing => "preparing",
        Phase::Switching => "switching",
        Phase::Failed => "failed",
    };
    json!({"scope":scope,"phase":phase,"nodes":menu.options.into_iter().map(option).collect::<Vec<_>>()})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn public_choices_keep_distinct_billing_and_lossless_counters() {
        let scope = Uuid::new_v4();
        let options = [
            Charge::Owned,
            Charge::Standard,
            Charge::Platform,
            Charge::Mutual(i64::MAX as u64),
        ]
        .into_iter()
        .enumerate()
        .map(|(i, charge)| Choice {
            key: format!("r{i}"),
            name: "Edge".into(),
            region: "West".into(),
            charge,
            favorite: i == 3,
            preferred_region: i == 2,
            current: i == 0,
        })
        .collect();
        let menu = present(
            scope,
            Menu {
                phase: Phase::Ready,
                options,
            },
        );
        assert_eq!(menu["scope"], scope.to_string());
        for (i, name) in ["owned", "standard", "platform", "mutual"]
            .iter()
            .enumerate()
        {
            let item = &menu["nodes"][i];
            assert_eq!(item["billing"], *name);
            assert_eq!(item["current"], i == 0);
            assert_eq!(item["available"].is_null(), i != 3);
        }
        assert_eq!(menu["nodes"][3]["available"], i64::MAX.to_string());
        let mut unbound = RelayMenu::default();
        assert_eq!(unbound.perform(scope, Action::Select("r1".into())), -3);
        assert!(unbound.event().is_none());
    }
}
