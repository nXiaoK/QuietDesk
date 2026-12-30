use crate::State;
use std::io::{self, Read, Write};
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::AsRawHandle;
use std::path::Path;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};
use windows::Win32::Foundation::{FreeLibrary, HANDLE};
use windows::Win32::System::LibraryLoader::{FindResourceW, LOAD_LIBRARY_AS_DATAFILE, LoadLibraryExW};
use windows::Win32::System::Pipes::PeekNamedPipe;
use windows::Win32::UI::WindowsAndMessaging::AllowSetForegroundWindow;
use windows::core::{PCWSTR, w};

#[derive(Debug)]
pub enum LaunchError {
    MissingApplication,
    IncompatibleApplication,
    Spawn(io::Error),
}

impl std::fmt::Display for LaunchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::MissingApplication => f.write_str("QuietDesk Assist executable not found at the supplied absolute path"),
            Self::IncompatibleApplication => f.write_str("QuietDesk Assist executable does not declare host SDK v1"),
            Self::Spawn(error) => write!(f, "could not start QuietDesk Assist: {error}"),
        }
    }
}

impl std::error::Error for LaunchError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Spawn(error) => Some(error),
            _ => None,
        }
    }
}

/// Owns one child panel. Dropping the host closes its command pipe.
pub struct AssistanceHost {
    child: Child,
    pipes: Option<Channel<ChildStdin, ChildStdout>>,
}

impl AssistanceHost {
    pub const CONTRACT_VERSION: u32 = 1;

    /// Use the absolute executable path from a verified portable distribution.
    /// The child stays hidden until the first present call.
    pub fn new(application: &Path) -> Result<Self, LaunchError> {
        if !application.is_absolute() || !application.is_file() {
            return Err(LaunchError::MissingApplication);
        }
        let path: Vec<_> = application.as_os_str().encode_wide().chain([0]).collect();
        // Map the executable as data to check the capability before calling its entry point.
        let compatible = unsafe {
            let module = LoadLibraryExW(PCWSTR(path.as_ptr()), None, LOAD_LIBRARY_AS_DATAFILE).map_err(|_| LaunchError::IncompatibleApplication)?;
            let resource = FindResourceW(Some(module), w!("QUIETDESK_HOST_SDK_V1"), PCWSTR(10 as *const u16));
            let _ = FreeLibrary(module);
            !resource.0.is_null()
        };
        if !compatible {
            return Err(LaunchError::IncompatibleApplication);
        }

        let mut child = Command::new(application)
            .arg("--host-sdk-v1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(LaunchError::Spawn)?;
        let pipes = Some(Channel::new(child.stdin.take().expect("piped stdin"), child.stdout.take().expect("piped stdout")));
        Ok(Self { child, pipes })
    }

    /// Call in response to a user gesture. The native panel owns all consent actions.
    pub fn present(&mut self) -> State {
        if self.pipes.is_some() {
            // Windows applies foreground activation policy to the calling host.
            let _ = unsafe { AllowSetForegroundWindow(self.child.id()) };
        }
        self.exchange(b'P')
    }

    pub fn status(&mut self) -> State {
        self.exchange(b'S')
    }

    pub fn end(&mut self) -> State {
        let state = self.exchange(b'E');
        self.pipes = None;
        state
    }

    fn exchange(&mut self, command: u8) -> State {
        let Some(channel) = self.pipes.as_mut() else { return State::Closed };
        let budget = if command == b'E' { Duration::from_secs(8) } else { Duration::from_secs(4) };
        match channel.exchange(command, Instant::now() + budget) {
            Ok(Some(state)) => state,
            Ok(None) if command != b'E' => State::Unknown,
            _ => {
                self.pipes = None;
                State::Closed
            }
        }
    }
}

// The public SDK serializes calls. A slow status or presentation can leave one reply
// outstanding. Keep its bytes so a later caller cannot mistake it for another command.
struct Channel<I, O> {
    input: I,
    output: O,
    pending: Option<u8>,
    reply: Vec<u8>,
}

impl<I: Write, O: Read + AsRawHandle> Channel<I, O> {
    fn new(input: I, output: O) -> Self {
        Self { input, output, pending: None, reply: Vec::with_capacity(64) }
    }

    fn exchange(&mut self, command: u8, deadline: Instant) -> io::Result<Option<State>> {
        let end_queued = command == b'E' && self.pending.is_some_and(|previous| previous != b'E');
        if end_queued {
            // Request the stop immediately even if the prior status reply is still in flight.
            self.input.write_all(b"E")?;
        }
        if let Some(previous) = self.pending {
            let Some(state) = self.read_reply(deadline)? else { return Ok(None) };
            if previous == command {
                return Ok(Some(state));
            }
        }
        if !end_queued {
            self.input.write_all(&[command])?;
        }
        self.pending = Some(command);
        self.read_reply(deadline)
    }

    fn read_reply(&mut self, deadline: Instant) -> io::Result<Option<State>> {
        let handle = HANDLE(self.output.as_raw_handle());
        while self.reply.len() < 64 {
            if Instant::now() >= deadline {
                return Ok(None);
            }
            let mut available = 0;
            unsafe { PeekNamedPipe(handle, None, 0, None, Some(&mut available), None) }.map_err(io::Error::other)?;
            if available == 0 {
                thread::sleep(Duration::from_millis(10));
                continue;
            }
            let mut byte = [0];
            self.output.read_exact(&mut byte)?;
            if byte[0] == b'\n' {
                let state = serde_json::from_slice(&self.reply).map_err(io::Error::other)?;
                self.reply.clear();
                self.pending = None;
                return Ok(Some(state));
            }
            self.reply.push(byte[0]);
        }
        Err(io::Error::new(io::ErrorKind::InvalidData, "Oversized assistance reply"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_partial_status_survives_timeout_and_end_is_sent_before_waiting_for_old_status() {
        let (mut commands, input) = io::pipe().unwrap();
        let (output, mut replies) = io::pipe().unwrap();
        let mut client = Channel::new(input, output);
        let short = || Instant::now() + Duration::from_millis(40);
        replies.write_all(b"\"conf").unwrap();
        assert_eq!(client.exchange(b'S', short()).unwrap(), None);
        let mut first = [0];
        commands.read_exact(&mut first).unwrap();
        assert_eq!(first, *b"S");

        replies.write_all(b"irmation\"\n").unwrap();
        assert_eq!(client.exchange(b'S', Instant::now() + Duration::from_secs(2)).unwrap(), Some(State::Confirmation));
        assert_eq!(client.exchange(b'P', short()).unwrap(), None);
        let panel = thread::spawn(move || {
            let mut bytes = [0; 2];
            commands.read_exact(&mut bytes).unwrap();
            assert_eq!(bytes, *b"PE");
            replies.write_all(b"\"ready\"\n\"ended\"\n").unwrap();
        });
        assert_eq!(client.exchange(b'E', Instant::now() + Duration::from_secs(2)).unwrap(), Some(State::Ended));
        panel.join().unwrap();
    }
}
