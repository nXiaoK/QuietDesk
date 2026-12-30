//! Local capture always uses an explicit file choice. Authorization is checked
//! again after the picker and after encoding; the peer never supplies a path.
use super::*;
use quietdesk_core::{
    session_permissions::{SessionPermission as Grant, SessionPermissionSnapshot},
    session_recording::RecordingStatus as Rec,
    session_tools::{SessionToolCommand as Cmd, SessionToolEvent as Event},
};
use std::{
    fs::{File, OpenOptions},
    io::Read,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Operation {
    Picture,
    Video,
    Sound,
    Stop,
}
impl Operation {
    fn suffix(self) -> &'static str {
        if self == Self::Picture { "png" } else { "mp4" }
    }
}

#[derive(Default)]
pub(super) struct Capture {
    supported: bool,
    recording: Option<Rec>,
    finishing: bool,
    pub notice: String,
    busy: bool,
    encoding: bool,
}

impl Capture {
    pub fn active(&self) -> bool {
        matches!(
            self.recording,
            Some(Rec::Waiting | Rec::Approved | Rec::Writing { .. })
        )
    }
    pub fn message(&self, en: bool) -> &str {
        let t = |a, b| if en { b } else { a };
        if self.encoding {
            return t("正在保存截图…", "Saving screenshot…");
        }
        if self.busy {
            return t("请选择保存位置", "Choose where to save");
        }
        match &self.recording {
            Some(Rec::Waiting) => t("等待被控端批准录制", "Waiting for recording approval"),
            Some(Rec::Approved) => t("对方已批准，等待首帧", "Approved · Waiting for video"),
            Some(Rec::Writing { remote_audio: true }) => {
                t("正在录制画面及远端声音", "Recording video and remote sound")
            }
            Some(Rec::Writing {
                remote_audio: false,
            }) => t("正在录制画面", "Recording video"),
            Some(Rec::Stopped) if self.finishing => t("正在写入最后一段", "Finishing recording"),
            _ => &self.notice,
        }
    }

    pub fn observe(&mut self, event: &Event, en: bool) {
        if matches!(event, Event::Status(message) if message=="请确认画面和所选声音正在播放")
        {
            self.notice = if en {
                "Check that video and the selected audio are playing."
            } else {
                "请确认画面和所选声音正在播放"
            }
            .into();
        }
        if let Event::Permissions { recording, .. } = event {
            self.supported = *recording;
        }
        let Event::Recording(state) = event else {
            return;
        };
        let t = |a, b| if en { b } else { a };
        self.notice = match state {
            Rec::Denied => t("被控端未批准录制", "Recording not approved").into(),
            Rec::Stopped => t("录制已停止", "Recording stopped").into(),
            Rec::Saved { files, .. } => format!(
                "{} {} · {}",
                t("已保存片段", "Saved segments"),
                files.len(),
                files
                    .first()
                    .map(|p| p.display().to_string())
                    .unwrap_or_default()
            ),
            Rec::Failed { files, error } => format!(
                "{} · {} {} · {}",
                t("录制失败", "Recording failed"),
                t("已保存片段", "Saved segments"),
                files.len(),
                clean(error, 160)
            ),
            _ => String::new(),
        };
        match state {
            Rec::Approved | Rec::Writing { .. } => self.finishing = true,
            Rec::Saved { .. } | Rec::Failed { .. } | Rec::Denied => self.finishing = false,
            _ => {}
        }
        self.recording = Some(state.clone());
    }
}

#[derive(Clone, Copy, PartialEq)]
struct Binding {
    generation: u64,
    display: u64,
    grants: SessionPermissionSnapshot,
    application: u64,
    operation: Operation,
}
impl View {
    fn capture_binding(&self, op: Operation) -> Option<Binding> {
        let snapshot = self.access.snapshot?;
        if !self.desktop_target()
            || self.controls.paused
            || self.controls.pending.is_some()
            || self.frame.is_none()
        {
            return None;
        }
        let needed = match op {
            Operation::Picture => Grant::SCREENSHOT,
            Operation::Video | Operation::Sound
                if self.capture.supported && !self.capture.active() && !self.capture.finishing =>
            {
                if op == Operation::Sound && (!self.audio_enabled || self.audio_pending) {
                    return None;
                }
                Grant::RECORDING
            }
            _ => return None,
        };
        snapshot
            .permissions()
            .contains(Grant::VIEW | needed)
            .then_some(Binding {
                generation: self.generation,
                display: self.controls.revision,
                grants: snapshot,
                operation: op,
                application: self.applications.revision(),
            })
    }
    pub(super) fn can_save(&self, op: Operation) -> bool {
        if op == Operation::Stop {
            return self.connected && self.capture.active();
        }
        !self.capture.busy && self.capture_binding(op).is_some()
    }
}

struct Choice {
    child: Child,
    binding: Binding,
    still: Option<Arc<Frame>>,
}
impl Drop for Choice {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
impl Choice {
    fn open(view: &View, op: Operation, shown: Option<&Arc<Frame>>) -> io::Result<Self> {
        let binding = view
            .capture_binding(op)
            .ok_or(io::ErrorKind::PermissionDenied)?;
        let still = if op == Operation::Picture {
            let shot = shown
                .filter(|f| {
                    view.frame.as_ref().is_some_and(|live| {
                        live.stream == f.stream && live.width == f.width && live.height == f.height
                    })
                })
                .ok_or(io::ErrorKind::InvalidData)?;
            Some(shot.clone())
        } else {
            None
        };
        let title = if still.is_some() {
            view.text("保存远端截图", "Save remote screenshot")
        } else {
            view.text("选择录制位置", "Choose recording destination")
        };
        let file = format!("QuietDesk-{}.{}", target::unix_time(), op.suffix());
        let child = Command::new("zenity")
            .args([
                "--file-selection",
                "--save",
                "--title",
                title,
                "--filename",
                &file,
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        Ok(Self {
            child,
            binding,
            still,
        })
    }
    fn path(&mut self) -> io::Result<PathBuf> {
        let mut buffer = String::new();
        self.child
            .stdout
            .take()
            .ok_or(io::ErrorKind::InvalidData)?
            .take(8193)
            .read_to_string(&mut buffer)?;
        let file = buffer.strip_suffix('\n').unwrap_or(&buffer);
        if buffer.len() > 8192
            || file.chars().any(char::is_control)
            || !Path::new(file).is_absolute()
            || file.ends_with('/')
        {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let mut path = PathBuf::from(file);
        let suffix = self.binding.operation.suffix();
        if !path
            .extension()
            .is_some_and(|v| v.eq_ignore_ascii_case(suffix))
        {
            path.as_mut_os_string().push(format!(".{suffix}"))
        }
        if path.try_exists()? {
            return Err(io::ErrorKind::AlreadyExists.into());
        }
        Ok(path)
    }
}
#[derive(Default)]
pub(super) struct Picker(Option<Choice>);

impl Picker {
    pub fn start(
        &mut self,
        view: &mut View,
        op: Operation,
        shown: Option<&Arc<Frame>>,
    ) -> Option<ViewerCommand> {
        if !view.can_save(op) {
            return None;
        }
        if op == Operation::Stop {
            return Some(ViewerCommand::Tool(Cmd::StopRecording));
        }
        match Choice::open(view, op, shown) {
            Ok(choice) => {
                self.0 = Some(choice);
                view.capture.busy = true;
            }
            Err(_) => {
                view.capture.notice = view
                    .text(
                        "无法打开保存窗口，请检查 Zenity。",
                        "Could not open the file picker. Check Zenity.",
                    )
                    .into()
            }
        }
        None
    }
    pub fn poll(&mut self, shared: &Shared) -> Option<ViewerCommand> {
        let choice = self.0.as_mut()?;
        let token = choice.binding;
        let mut view = shared.lock().unwrap();
        if view.capture_binding(token.operation) != Some(token) {
            self.0 = None;
            view.capture.busy = false;
            view.capture.notice = view
                .text(
                    "授权或目标已变化，未保存。",
                    "Permission or target changed. Nothing saved.",
                )
                .into();
            return None;
        }
        let result = choice.child.try_wait();
        if matches!(result, Ok(None)) {
            return None;
        }
        let mut complete = self.0.take()?;
        view.capture.busy = false;
        match result {
            Ok(Some(exit)) if exit.success() => {}
            Ok(Some(exit)) if exit.code() == Some(1) => {
                view.capture.notice.clear();
                return None;
            }
            _ => {
                view.capture.notice = view
                    .text("无法选择保存位置", "File picker unavailable")
                    .into();
                return None;
            }
        }
        let path = match complete.path() {
            Ok(path) => path,
            Err(e) => {
                view.capture.notice = if e.kind() == io::ErrorKind::AlreadyExists {
                    view.text(
                        "文件已存在，请换一个文件名。",
                        "File exists. Choose another name.",
                    )
                } else {
                    view.text("保存位置无效", "Invalid destination")
                }
                .into();
                return None;
            }
        };
        if let Some(frame) = complete.still.take() {
            let active = shared.clone();
            view.capture.busy = true;
            view.capture.encoding = true;
            if thread::Builder::new()
                .name("screenshot".into())
                .spawn(move || save(active, token, path, frame))
                .is_err()
            {
                view.capture.busy = false;
                view.capture.encoding = false;
                view.capture.notice = view
                    .text("无法保存截图", "Could not save screenshot")
                    .into();
            }
            None
        } else {
            // Waiting is a protocol event. A simultaneous loss of audio may
            // reject this command before a request ever goes to the host.
            view.capture.notice.clear();
            Some(ViewerCommand::Tool(Cmd::StartRecording {
                path,
                remote_audio: token.operation == Operation::Sound,
            }))
        }
    }
}

fn png(frame: &Frame) -> io::Result<Vec<u8>> {
    let (w, h, stride) = (
        frame.width as usize,
        frame.height as usize,
        frame.stride as usize,
    );
    if frame.width < 2
        || frame.height < 2
        || w > StreamSettings::NATIVE_LONGEST_EDGE as usize
        || h > StreamSettings::NATIVE_LONGEST_EDGE as usize
        || w * h > StreamSettings::MAXIMUM_PIXELS
        || stride < w * 4
        || stride.checked_mul(h) != Some(frame.pixels.len())
    {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let mut data = Vec::new();
    let mut encoder = png::Encoder::new(&mut data, w as u32, h as u32);
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_compression(png::Compression::Fast);
    let mut png = encoder.write_header()?;
    let mut writer = png.stream_writer()?;
    for row in frame.pixels.chunks_exact(stride) {
        writer.write_all(&row[..w * 4])?
    }
    writer.finish()?;
    png.finish()?;
    Ok(data)
}

fn save(shared: Shared, token: Binding, path: PathBuf, frame: Arc<Frame>) {
    let result = (|| -> io::Result<()> {
        let data = png(&frame)?;
        let mut out: File = {
            let v = shared.lock().unwrap();
            if v.capture_binding(token.operation) != Some(token) {
                return Err(io::ErrorKind::PermissionDenied.into());
            }
            OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)?
        };
        let written = out.write_all(&data).and_then(|_| out.sync_all());
        if written.is_err() {
            use std::os::unix::fs::MetadataExt;
            if let (Ok(file), Ok(current)) = (out.metadata(), path.symlink_metadata())
                && file.dev() == current.dev()
                && file.ino() == current.ino()
            {
                let _ = std::fs::remove_file(&path);
            }
        }
        written
    })();
    let mut v = shared.lock().unwrap();
    if token.generation == v.generation {
        v.capture.busy = false;
        v.capture.encoding = false;
        v.capture.notice = match result {
            Ok(()) => format!(
                "{} · {}",
                v.text("已保存截图", "Screenshot saved"),
                path.display()
            ),
            Err(_) => v
                .text(
                    "授权已变化或文件无法写入，未保存截图。",
                    "Permission changed or the file is unavailable. Screenshot not saved.",
                )
                .into(),
        };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quietdesk_core::session_permissions::{SessionPermissionBinding, SessionPermissionGate};
    use std::os::unix::fs::PermissionsExt;

    fn granted() -> (View, SessionPermissionGate) {
        let mut v = View::new(3, String::new());
        v.connected = true;
        v.frame = Some(Arc::new(Frame {
            stream: None,
            width: 2,
            height: 2,
            stride: 12,
            pixels: [80, 90, 100, 255, 80, 90, 100, 255, 9, 9, 9, 9].repeat(2),
            decoder: "Synthetic",
        }));
        let gate = SessionPermissionGate::new(
            SessionPermissionBinding {
                session_id: uuid::Uuid::new_v4(),
                actor_id: "viewer".into(),
                target_id: "host".into(),
            },
            Grant::VIEW | Grant::SCREENSHOT | Grant::RECORDING,
            None,
        );
        v.grants(gate.snapshot());
        (v, gate)
    }

    #[test]
    fn screenshot_has_only_current_authorized_pixels_and_never_overwrites() {
        let (v, gate) = granted();
        let path = std::env::temp_dir().join(format!("qd-shot-{}.png", uuid::Uuid::new_v4()));
        let frame = v.frame.clone().unwrap();
        let token = v.capture_binding(Operation::Picture).unwrap();
        let active = Arc::new(Mutex::new(v));
        let write = || save(active.clone(), token, path.clone(), frame.clone());
        gate.set_grant(Grant::SCREENSHOT, false);
        active.lock().unwrap().grants(gate.snapshot());
        write();
        assert!(!path.exists());
        gate.set_grant(Grant::SCREENSHOT, true);
        active.lock().unwrap().grants(gate.snapshot());
        write();
        assert!(!path.exists());
        let fresh = active
            .lock()
            .unwrap()
            .capture_binding(Operation::Picture)
            .unwrap();
        save(active.clone(), fresh, path.clone(), frame.clone());
        assert_eq!(path.metadata().unwrap().permissions().mode() & 0o777, 0o600);
        let decoder = png::Decoder::new(io::BufReader::new(File::open(&path).unwrap()));
        let mut reader = decoder.read_info().unwrap();
        let mut pixels = [0u8; 16];
        let info = reader.next_frame(&mut pixels).unwrap();
        assert_eq!((info.width, info.height), (2, 2));
        assert_eq!(pixels.as_slice(), [80, 90, 100, 255].repeat(4));
        std::fs::write(&path, b"keep").unwrap();
        save(active.clone(), fresh, path.clone(), frame);
        assert_eq!(std::fs::read(&path).unwrap(), b"keep");
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn recording_requires_grant_and_negotiated_audio_and_waits_for_finalization() {
        let (mut v, gate) = granted();
        assert!(!v.can_save(Operation::Video));
        v.capture.supported = true;
        assert!(v.can_save(Operation::Video));
        assert!(!v.can_save(Operation::Sound));
        v.audio_enabled = true;
        assert!(v.can_save(Operation::Sound));
        v.audio_pending = true;
        assert!(!v.can_save(Operation::Sound));
        for state in [
            Rec::Waiting,
            Rec::Approved,
            Rec::Writing {
                remote_audio: false,
            },
        ] {
            v.capture.observe(&Event::Recording(state), true);
            assert!(v.can_save(Operation::Stop));
            assert!(!v.can_save(Operation::Video));
        }
        v.capture.observe(&Event::Recording(Rec::Stopped), true);
        assert!(!v.can_save(Operation::Video));
        v.capture.observe(
            &Event::Recording(Rec::Saved {
                files: vec!["local.mp4".into()],
                remote_audio: false,
            }),
            true,
        );
        assert!(v.can_save(Operation::Video));
        gate.set_grant(Grant::RECORDING, false);
        v.grants(gate.snapshot());
        assert!(!v.can_save(Operation::Video));
    }
}
