//! Two fixed-size local slots. The exception path only touches preallocated
//! integers. Never copy panic payloads, exception parameters, memory or paths.
use serde::Serialize;
use std::fs::OpenOptions;
use std::os::windows::{fs::OpenOptionsExt, io::AsRawHandle};
use std::sync::{
    OnceLock,
    atomic::{AtomicU32, Ordering::*},
};
use std::time::{SystemTime, UNIX_EPOCH};
use windows::Win32::Foundation::{CloseHandle, HANDLE};
use windows::Win32::Storage::FileSystem::FILE_FLAG_OPEN_REPARSE_POINT;
use windows::Win32::System::Diagnostics::Debug::{EXCEPTION_POINTERS, LPTOP_LEVEL_EXCEPTION_FILTER, SetUnhandledExceptionFilter};
use windows::Win32::System::Memory::{CreateFileMappingW, FILE_MAP_WRITE, MapViewOfFile, PAGE_READWRITE};
use windows::core::PCWSTR;

#[cfg(test)]
mod tests;

const RUNNING: u32 = 1;
const PANIC: u32 = 2;
const EXCEPTION: u32 = 3;
const MAGIC: u32 = 0x51444301;

#[derive(Default)]
#[repr(C)]
struct Record {
    status: AtomicU32,
    day: AtomicU32,
    version: [AtomicU32; 3],
    build: AtomicU32,
    arch: AtomicU32,
    hosts: AtomicU32,
    viewers: AtomicU32,
    failure_role: AtomicU32,
    stage: AtomicU32,
    reason: AtomicU32,
    site: AtomicU32,
    // Local opt-in at event time. Never serialized with a report.
    consent: [AtomicU32; 4],
    attempted: AtomicU32,
}

#[derive(Default)]
#[repr(C)]
struct Journal {
    magic: AtomicU32,
    current: Record,
    recent: Record,
}

#[derive(Debug, Serialize, Clone, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(super) struct Report {
    pub version: String,
    pub build: u32,
    pub arch: &'static str,
    pub role: &'static str,
    pub stage: &'static str,
    pub kind: &'static str,
    pub reason: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub site: Option<u32>,
}

fn today() -> u32 {
    (SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() / 86400) as u32
}

impl Record {
    fn erase(&self) {
        self.status.store(0, Release);
        for field in [&self.day, &self.arch, &self.build, &self.hosts, &self.viewers, &self.failure_role, &self.stage, &self.reason, &self.site]
            .into_iter()
            .chain(&self.version)
            .chain(&self.consent)
            .chain([&self.attempted])
        {
            field.store(0, Relaxed);
        }
    }

    fn consent(&self) -> [u32; 4] {
        self.consent.each_ref().map(|part| part.load(Acquire))
    }

    fn arm(&self, consent: [u32; 4]) {
        if self.status.load(Acquire) != RUNNING || self.consent() == consent {
            return;
        }
        for (slot, part) in self.consent.iter().zip(consent) {
            slot.store(part, Release);
        }
    }

    fn claim(&self, consent: [u32; 4]) -> Option<Report> {
        if consent == [0; 4] || self.consent() != consent || self.attempted.load(Acquire) != 0 {
            return None;
        }
        let report = self.read(today())?;
        self.attempted.compare_exchange(0, 1, AcqRel, Relaxed).ok().map(|_| report)
    }

    fn read(&self, day: u32) -> Option<Report> {
        let status = self.status.load(Acquire);
        let kind = match status {
            RUNNING => "uncleanExit",
            PANIC => "panic",
            EXCEPTION => "nativeCrash",
            _ => return None,
        };
        let [major, minor, patch] = self.version.each_ref().map(|n| n.load(Relaxed));
        let build = self.build.load(Relaxed);
        if major > 999 || minor > 9999 || patch > 999999 || build > 99999999 || day.checked_sub(self.day.load(Relaxed))? >= 14 {
            return None;
        }
        let arch = match self.arch.load(Relaxed) {
            1 => "arm64",
            2 => "x64",
            _ => return None,
        };
        let role = match if status == RUNNING { self.role() } else { self.failure_role.load(Relaxed) } {
            1 => "host",
            2 => "viewer",
            3 => "both",
            _ => "app",
        };
        let stage = match self.stage.load(Relaxed) {
            1 => "input",
            2 => "capture",
            3 => "encode",
            4 => "decode",
            5 => "clipboard",
            6 => "cursor",
            _ if role == "app" => "app",
            _ => "session",
        };
        let reason = match (status, self.reason.load(Relaxed)) {
            (EXCEPTION, 1) => "accessViolation",
            (EXCEPTION, 2) => "stackOverflow",
            (EXCEPTION, 3) => "illegalInstruction",
            (EXCEPTION, 4) => "divideByZero",
            _ => "unknown",
        };
        let site = (status == PANIC).then(|| self.site.load(Relaxed)).filter(|s| *s != 0);
        Some(Report { version: format!("{major}.{minor}.{patch}"), build, arch, role, stage, kind, reason, site })
    }

    fn role(&self) -> u32 {
        u32::from(self.hosts.load(Relaxed) > 0) | (u32::from(self.viewers.load(Relaxed) > 0) << 1)
    }

    fn failure(&self, status: u32, stage: u32, reason: u32, site: u32) {
        // Only the first failing thread may publish this record.
        if self.status.compare_exchange(RUNNING, 4, AcqRel, Relaxed).is_err() {
            return;
        }
        self.failure_role.store(self.role(), Relaxed);
        self.stage.store(stage, Relaxed);
        self.reason.store(reason, Relaxed);
        self.site.store(site, Relaxed);
        self.status.store(status, Release);
    }
}

impl Journal {
    // The tray process may outlive the retention period. Advance only the
    // running marker, never the day of an already captured incident.
    fn tick(&self, day: u32) {
        if self.current.status.load(Acquire) == RUNNING && self.current.day.load(Relaxed) != day {
            self.current.day.store(day, Relaxed);
        }
        if self.recent.status.load(Acquire) != 0 && day.checked_sub(self.recent.day.load(Relaxed)).is_none_or(|age| age >= 14) {
            self.recent.erase();
        }
    }

    // Called exactly once, before publishing the mapping to other threads.
    fn begin(&mut self, day: u32) {
        if self.magic.load(Relaxed) != MAGIC {
            *self = Self::default();
            self.magic.store(MAGIC, Relaxed);
        }
        if self.current.read(day).is_some() {
            self.recent = std::mem::take(&mut self.current);
        } else {
            self.current = Record::default();
            if self.recent.read(day).is_none() {
                self.recent = Record::default();
            }
        }
        let r = &self.current;
        for (part, n) in env!("QUIETDESK_VERSION").split('.').zip(&r.version) {
            n.store(part.parse().unwrap_or_default(), Relaxed);
        }
        r.arch.store(if cfg!(target_arch = "aarch64") { 1 } else { 2 }, Relaxed);
        r.build.store(env!("QUIETDESK_BUILD_NUMBER").parse().unwrap_or_default(), Relaxed);
        r.day.store(day, Relaxed);
        r.status.store(RUNNING, Release);
    }
}

static JOURNAL: OnceLock<&'static Journal> = OnceLock::new();
static PREVIOUS: OnceLock<LPTOP_LEVEL_EXCEPTION_FILTER> = OnceLock::new();

fn map_journal() -> Option<&'static Journal> {
    let path = std::path::PathBuf::from(std::env::var_os("LOCALAPPDATA")?).join("QuietDesk").join("diagnostics");
    if !path.is_absolute() {
        return None;
    }
    std::fs::create_dir_all(&path).ok()?;
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .share_mode(0)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT.0)
        .open(path.join(concat!(env!("QUIETDESK_WINDOWS_APP_ID"), ".exit")))
        .ok()?;
    let bytes = size_of::<Journal>();
    let meta = file.metadata().ok()?;
    if !meta.is_file() || (meta.len() != 0 && meta.len() != bytes as u64) {
        return None;
    }
    // The unnamed, exclusive mapping lives until process exit. A faulting
    // worker can still observe it after the main window has shut down.
    unsafe {
        let mapping = CreateFileMappingW(HANDLE(file.as_raw_handle()), None, PAGE_READWRITE, 0, bytes as u32, PCWSTR::null()).ok()?;
        let view = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, bytes);
        let _ = CloseHandle(mapping);
        let journal = view.Value.cast::<Journal>().as_mut()?;
        journal.begin(today());
        // Keep the exclusive handle too, including during Windows user switching.
        std::mem::forget(file);
        Some(journal)
    }
}

pub(super) fn install() {
    if let Some(journal) = map_journal() {
        let _ = JOURNAL.set(journal);
        let _ = PREVIOUS.set(unsafe { SetUnhandledExceptionFilter(Some(unhandled)) });
    }
    std::panic::set_hook(Box::new(|panic| {
        let site = panic.location().map_or(0, |location| site_id(location.file(), location.line()));
        if let Some(journal) = JOURNAL.get() {
            journal.current.failure(PANIC, current_stage(), 0, site);
        }
        log::error!("unexpected Rust failure, site {site:08x}");
    }));
}

fn site_id(file: &str, line: u32) -> u32 {
    // Retain only a project-relative suffix to distinguish the many mod.rs
    // files. An external crate may contain the build user's absolute path.
    // Do not allocate in the panic hook.
    let name = ["app/src/", "app\\src\\", "core/src/", "core\\src\\"]
        .into_iter()
        .filter_map(|prefix| file.rfind(prefix))
        .filter(|&i| i == 0 || matches!(file.as_bytes()[i - 1], b'/' | b'\\'))
        .max()
        .map_or_else(|| file.rsplit(['/', '\\']).next().unwrap_or(""), |i| &file[i..]);
    name.bytes().map(|b| if b == b'\\' { b'/' } else { b }).chain(line.to_le_bytes()).fold(2166136261, |hash, b| (hash ^ u32::from(b)).wrapping_mul(16777619))
}

fn native_reason(code: u32) -> u32 {
    match code {
        0xc0000005 => 1,
        0xc00000fd => 2,
        0xc000001d => 3,
        0xc0000094 => 4,
        _ => 0,
    }
}

unsafe extern "system" fn unhandled(info: *const EXCEPTION_POINTERS) -> i32 {
    if let Some(journal) = JOURNAL.get()
        && let Some(info) = unsafe { info.as_ref() }
        && let Some(record) = unsafe { info.ExceptionRecord.as_ref() }
    {
        journal.current.failure(EXCEPTION, current_stage(), native_reason(record.ExceptionCode.0 as u32), 0);
    }
    match PREVIOUS.get() {
        Some(Some(previous)) => unsafe { previous(info) },
        _ => 0, // EXCEPTION_CONTINUE_SEARCH, keep Windows error reporting.
    }
}

pub(super) fn normal_exit() {
    if let Some(journal) = JOURNAL.get() {
        let _ = journal.current.status.compare_exchange(RUNNING, 0, AcqRel, Relaxed);
    }
}

#[cfg(test)]
pub(super) fn clean_test_exit() -> bool {
    JOURNAL.get().is_some_and(|journal| journal.current.status.load(Acquire) == 0 && journal.recent.status.load(Acquire) == 0)
}

pub(super) fn recent() -> Option<Report> {
    JOURNAL.get()?.recent.read(today())
}

pub(super) fn observe_consent(revision: &str, online: bool) -> Option<Report> {
    let journal = JOURNAL.get()?;
    journal.tick(today());
    let consent = consent_words(revision);
    journal.current.arm(consent);
    if online { journal.recent.claim(consent) } else { None }
}

fn consent_words(revision: &str) -> [u32; 4] {
    if revision.len() != 32 || !revision.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()) {
        return [0; 4];
    }
    std::array::from_fn(|i| u32::from_str_radix(&revision[i * 8..][..8], 16).unwrap_or_default())
}

pub(super) fn clear() {
    if let Some(journal) = JOURNAL.get() {
        journal.recent.erase();
    }
}

pub(super) fn summary() -> String {
    let en = super::localization::english();
    if JOURNAL.get().is_none() {
        return if en { "Local exit diagnostics unavailable" } else { "本机异常记录不可用" }.into();
    }
    let Some(r) = recent() else {
        return if en { "No recent incidents · Local storage lasts up to 14 days" } else { "暂无异常记录 · 本机保留最近一条，最多 14 天" }.into();
    };
    if en {
        return format!("{} · {} · {} / {} · {}", r.version, r.arch, r.role, r.stage, r.kind);
    }
    let kind = match r.kind {
        "panic" => "Rust 线程异常",
        "nativeCrash" => "系统异常",
        _ => "上次未正常退出",
    };
    let role = match r.role {
        "host" => "被控端",
        "viewer" => "控制端",
        "both" => "双角色",
        _ => "应用",
    };
    let stage = match r.stage {
        "input" => "输入",
        "capture" => "采集",
        "encode" => "编码",
        "decode" => "解码",
        "clipboard" => "剪贴板",
        "cursor" => "光标",
        "session" => "会话",
        _ => "主程序",
    };
    format!("{} · {} · {role} / {stage} · {kind}", r.version, r.arch)
}

// Never persist thread IDs. These scopes are synchronous, excluding await
// points, so a panic on another worker cannot be attributed to a busy encoder.
thread_local! { static STAGE: std::cell::Cell<u32> = const { std::cell::Cell::new(0) }; }

fn current_stage() -> u32 {
    STAGE.try_with(std::cell::Cell::get).unwrap_or_default()
}

#[repr(u32)]
pub(super) enum Stage {
    Input = 1,
    Capture,
    Encode,
    Decode,
    Clipboard,
    Cursor,
}

#[must_use]
pub(super) struct Scope(u32, std::marker::PhantomData<*const ()>);

impl Stage {
    pub(super) fn enter(self) -> Scope {
        Scope(STAGE.replace(self as u32), std::marker::PhantomData)
    }
}
impl Drop for Scope {
    fn drop(&mut self) {
        STAGE.set(self.0);
    }
}

pub(super) struct Activity(Option<&'static AtomicU32>);
impl Activity {
    fn new(counter: Option<&'static AtomicU32>) -> Self {
        if let Some(counter) = counter {
            counter.fetch_add(1, Relaxed);
        }
        Self(counter)
    }
}
impl Drop for Activity {
    fn drop(&mut self) {
        if let Some(counter) = self.0 {
            counter.fetch_sub(1, Relaxed);
        }
    }
}
pub(super) fn hosting() -> Activity {
    Activity::new(JOURNAL.get().map(|j| &j.current.hosts))
}
pub(super) fn viewing() -> Activity {
    Activity::new(JOURNAL.get().map(|j| &j.current.viewers))
}
