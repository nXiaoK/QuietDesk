use super::Window;
use quietdesk_assist_sdk::State;
use std::io::{self, Read, Write};
use std::sync::mpsc::{Receiver, SyncSender, TryRecvError, TrySendError, channel, sync_channel};
use windows::Win32::Foundation::{HANDLE_FLAG_INHERIT, HANDLE_FLAGS, SetHandleInformation};
use windows::Win32::Storage::FileSystem::{FILE_TYPE_PIPE, GetFileType};
use windows::Win32::System::Console::{GetStdHandle, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE};
use windows::Win32::UI::WindowsAndMessaging::SetForegroundWindow;

// A timed-out query may still be queued when the host requests End.
const MAX_QUEUED_COMMANDS: usize = 2;

#[derive(Clone, Copy)]
enum Command {
    Present,
    Status,
    End,
}

pub(super) struct HostSdk {
    commands: Receiver<Command>,
    replies: SyncSender<(State, bool)>,
    writer_done: Receiver<()>,
    ending: bool,
    end_reply_sent: bool,
}

impl HostSdk {
    pub(super) fn connect() -> Option<Self> {
        for standard in [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE] {
            unsafe {
                let handle = GetStdHandle(standard).ok()?;
                if GetFileType(handle) != FILE_TYPE_PIPE {
                    return None;
                }
                // The guest kernel and any other descendants must not retain these handles.
                SetHandleInformation(handle, HANDLE_FLAG_INHERIT.0, HANDLE_FLAGS(0)).ok()?;
            }
        }

        let (input, commands) = sync_channel(MAX_QUEUED_COMMANDS);
        let (replies, output) = sync_channel::<(State, bool)>(1);
        let (done, writer_done) = channel();
        std::thread::Builder::new()
            .name("assist-sdk-input".into())
            .spawn(move || {
                let stdin = io::stdin();
                let mut stdin = stdin.lock();
                let mut byte = [0];
                while stdin.read_exact(&mut byte).is_ok() {
                    let command = match byte[0] {
                        b'P' => Command::Present,
                        b'S' => Command::Status,
                        b'E' => Command::End,
                        _ => break,
                    };
                    if input.try_send(command).is_err() {
                        break;
                    }
                }
            })
            .ok()?;
        std::thread::Builder::new()
            .name("assist-sdk-output".into())
            .spawn(move || {
                let stdout = io::stdout();
                let mut stdout = stdout.lock();
                for (state, end) in output {
                    if serde_json::to_writer(&mut stdout, &state).is_err() || stdout.write_all(b"\n").is_err() || stdout.flush().is_err() {
                        break;
                    }
                    if end {
                        break;
                    }
                }
                let _ = done.send(());
            })
            .ok()?;

        Some(Self { commands, replies, writer_done, ending: false, end_reply_sent: false })
    }

    pub(super) fn is_ending(&self) -> bool {
        self.ending
    }

    /// Returns false when the caller should use the native window close path.
    pub(super) fn poll(&mut self, state: &mut Window) -> bool {
        if !matches!(self.writer_done.try_recv(), Err(TryRecvError::Empty)) {
            return false;
        }
        if !self.ending {
            for _ in 0..MAX_QUEUED_COMMANDS {
                match self.commands.try_recv() {
                    Ok(Command::End) => {
                        self.ending = true;
                        state.request_close();
                        break;
                    }
                    Ok(command) => {
                        if matches!(command, Command::Present) && !state.exit_requested {
                            state.show();
                            unsafe {
                                let _ = SetForegroundWindow(state.window);
                            }
                        }
                        if self.replies.try_send((state.sdk_state, false)).is_err() {
                            return false;
                        }
                    }
                    Err(TryRecvError::Empty) => break,
                    Err(TryRecvError::Disconnected) => return false,
                }
            }
        }
        if self.ending && state.session.is_none() && !self.end_reply_sent {
            match self.replies.try_send((State::Ended, true)) {
                Ok(()) => self.end_reply_sent = true,
                Err(TrySendError::Full(_)) => {}
                Err(TrySendError::Disconnected(_)) => return false,
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::win::assistance::{Session, Update, WINDOW, build_window};
    use std::time::Instant;
    use tokio::sync::{mpsc, watch};
    use windows::Win32::Foundation::{LPARAM, WPARAM};
    use windows::Win32::UI::WindowsAndMessaging::{IsWindow, SendMessageW, WM_CLOSE, WM_TIMER};

    #[test]
    #[ignore = "opens a synthetic panel on an isolated Windows or Wine desktop"]
    fn idle_end_is_queued_on_the_first_tick() {
        let mut panel = build_window().unwrap();
        let (input, commands) = sync_channel(MAX_QUEUED_COMMANDS);
        let (replies, output) = sync_channel(1);
        let (done, writer_done) = channel();
        panel.host = Some(HostSdk { commands, replies, writer_done, ending: false, end_reply_sent: false });

        input.send(Command::End).unwrap();
        panel.tick();
        assert_eq!(output.try_recv().unwrap(), (State::Ended, true));
        assert!(unsafe { IsWindow(Some(panel.window)) }.as_bool());
        done.send(()).unwrap();
        panel.tick();
        assert!(!unsafe { IsWindow(Some(panel.window)) }.as_bool());
    }

    #[test]
    #[ignore = "opens synthetic panels on an isolated Windows or Wine desktop"]
    fn queued_end_survives_native_close_or_elapsed_auto_close_until_writer_finishes() {
        for native_close in [true, false] {
            let mut panel = build_window().unwrap();
            let (input, commands) = sync_channel(MAX_QUEUED_COMMANDS);
            let (replies, output) = sync_channel(1);
            let (done, writer_done) = channel();
            panel.host = Some(HostSdk { commands, replies, writer_done, ending: false, end_reply_sent: false });
            let window = panel.window;
            if !native_close {
                panel.close_at = Some(Instant::now());
            }
            WINDOW.with(|shared| *shared.borrow_mut() = Some(panel));
            input.send(Command::Status).unwrap();
            input.send(Command::End).unwrap();
            drop(input);

            let dispatch = |message| unsafe { SendMessageW(window, message, Some(WPARAM(0)), Some(LPARAM(0))) };
            if native_close {
                dispatch(WM_CLOSE);
            }
            dispatch(WM_TIMER);
            assert!(unsafe { IsWindow(Some(window)) }.as_bool());
            dispatch(WM_TIMER);
            assert!(unsafe { IsWindow(Some(window)) }.as_bool());
            assert_eq!(output.try_recv().unwrap(), (State::Ready, false));
            dispatch(WM_TIMER);
            assert_eq!(output.try_recv().unwrap(), (State::Ended, true));
            dispatch(WM_CLOSE);
            dispatch(WM_TIMER);
            assert!(unsafe { IsWindow(Some(window)) }.as_bool());
            done.send(()).unwrap();
            dispatch(WM_TIMER);
            assert!(!unsafe { IsWindow(Some(window)) }.as_bool());
            WINDOW.with(|shared| *shared.borrow_mut() = None);
        }
    }

    #[test]
    #[ignore = "opens synthetic panels on an isolated Windows or Wine desktop"]
    fn hosted_stop_reports_stopping_and_waits_for_local_completion() {
        for explicit_end in [true, false] {
            let mut panel = build_window().unwrap();
            let (input, commands) = sync_channel(MAX_QUEUED_COMMANDS);
            let (replies, output) = sync_channel(1);
            let (done, writer_done) = channel();
            panel.host = Some(HostSdk { commands, replies, writer_done, ending: false, end_reply_sent: false });
            let (decisions, _inbox) = mpsc::unbounded_channel();
            let (stop, stopping) = watch::channel(None);
            let (ui, updates) = channel();
            panel.session = Some(Session { decisions, stop, updates });
            let window = panel.window;
            if explicit_end {
                panel.stop();
                ui.send(Update::Viewing(false)).unwrap();
                input.send(Command::Status).unwrap();
                panel.tick();
                assert_eq!(output.try_recv().unwrap(), (State::Stopping, false));
                input.send(Command::End).unwrap();
            }
            drop(input);
            panel.tick();
            assert!(stopping.borrow().is_some());
            assert_eq!(panel.sdk_state, State::Stopping);
            assert!(output.try_recv().is_err());
            assert!(unsafe { IsWindow(Some(window)) }.as_bool());
            ui.send(Update::Finished(State::Ended, "fixture".into())).unwrap();
            panel.tick();
            if explicit_end {
                assert_eq!(output.try_recv().unwrap(), (State::Ended, true));
                assert!(unsafe { IsWindow(Some(window)) }.as_bool());
                done.send(()).unwrap();
                panel.tick();
            }
            assert!(!unsafe { IsWindow(Some(window)) }.as_bool());
        }
    }
}
