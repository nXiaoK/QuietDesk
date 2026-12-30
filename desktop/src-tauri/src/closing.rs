//! Only a matching, unconsumed native close request may hide the workspace
//! or forward Quit. The renderer cannot manufacture a quit operation.
use super::{Bridge, Event, notify};
use std::time::{Duration, Instant};
use tauri::Manager;

#[derive(Copy, Clone, PartialEq, Debug)]
pub(super) enum Intent {
    Hide,
    Quit,
}

#[derive(Default)]
pub(super) struct Requests {
    channel: Option<tauri::ipc::Channel<u64>>,
    counter: u64,
    pending: Option<(u64, Intent, Instant)>,
}

impl Requests {
    pub(super) fn attach(&mut self, channel: tauri::ipc::Channel<u64>) {
        self.channel = Some(channel);
        self.pending = None;
    }

    fn issue(&mut self, intent: Intent, now: Instant) -> Option<u64> {
        if self
            .pending
            .is_some_and(|(_, _, sent)| now.duration_since(sent) < Duration::from_secs(90))
        {
            return None;
        }
        self.counter = self.counter.wrapping_add(1);
        self.pending = Some((self.counter, intent, now));
        Some(self.counter)
    }

    fn answer(&mut self, id: u64, accept: bool) -> Option<Intent> {
        let (key, intent, _) = self.pending?;
        if key != id {
            return None;
        }
        self.pending = None;
        accept.then_some(intent)
    }
}

pub(super) fn request(app: &tauri::AppHandle, intent: Intent) {
    let state = app.state::<Bridge>();
    let Ok(mut guard) = state.closing.lock() else {
        return;
    };
    let Some(channel) = guard.channel.clone() else {
        return;
    };
    let Some(id) = guard.issue(intent, Instant::now()) else {
        return;
    };
    drop(guard);
    if channel.send(id).is_err()
        && let Ok(mut guard) = state.closing.lock()
    {
        guard.answer(id, false);
    }
}

#[tauri::command]
pub(super) fn answer_close(
    window: tauri::WebviewWindow,
    bridge: tauri::State<'_, Bridge>,
    id: u64,
    accept: bool,
) {
    if window.label() != "main" {
        return;
    }
    let intent = bridge
        .closing
        .lock()
        .ok()
        .and_then(|mut guard| guard.answer(id, accept));
    match intent {
        Some(Intent::Hide) if window.hide().is_ok() => notify(Event::Close),
        Some(Intent::Quit) => notify(Event::Quit),
        _ => {}
    }
}

#[test]
fn close_is_one_shot_and_never_promotes_a_hide_to_quit() {
    let mut requests = Requests::default();
    let now = Instant::now();
    let first = requests.issue(Intent::Hide, now).unwrap();
    assert!(requests.issue(Intent::Quit, now).is_none());
    assert_eq!(requests.answer(first + 1, true), None);
    assert_eq!(requests.answer(first, true), Some(Intent::Hide));
    assert_eq!(requests.answer(first, true), None);
    let quit = requests.issue(Intent::Quit, now).unwrap();
    assert_eq!(requests.answer(quit, false), None);
    assert_eq!(requests.answer(quit, true), None);
    let old = requests.issue(Intent::Quit, now).unwrap();
    let new = requests
        .issue(Intent::Hide, now + Duration::from_secs(91))
        .unwrap();
    assert_eq!(requests.answer(old, true), None);
    assert_eq!(requests.answer(new, true), Some(Intent::Hide));
}
