//! Active, independently addressable Windows desktop outputs.

use super::util::from_wide;
pub use crate::display_modes::DisplayMode;
use crate::display_modes::{LiveMode, TemporaryMode, VideoMapping, matching_mode};
use quietdesk_core::display::{MAX_DISPLAY_DIMENSION, MAX_DISPLAYS, MIN_DISPLAY_DIMENSION, RemoteDisplayBounds, RemoteDisplayInfo};
use quietdesk_core::error::{DeskError, Result};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use windows::Win32::Devices::Display::{
    DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, DISPLAYCONFIG_DEVICE_INFO_HEADER, DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_MODE_INFO_TYPE_TARGET,
    DISPLAYCONFIG_PATH_INFO, DISPLAYCONFIG_PATH_TARGET_INFO, DISPLAYCONFIG_RATIONAL, DISPLAYCONFIG_SOURCE_DEVICE_NAME, DisplayConfigGetDeviceInfo,
    GetDisplayConfigBufferSizes, QDC_ONLY_ACTIVE_PATHS, QueryDisplayConfig,
};
use windows::Win32::Foundation::{ERROR_INSUFFICIENT_BUFFER, ERROR_SUCCESS, HWND, LPARAM, RECT};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
use windows::Win32::UI::WindowsAndMessaging::{EDD_GET_DEVICE_INTERFACE_NAME, MONITORINFOF_PRIMARY};
use windows::core::{BOOL, PCWSTR};

#[derive(Clone)]
pub(super) struct Display {
    pub info: RemoteDisplayInfo,
    pub bounds: RECT,
    monitor: isize,
    device: [u16; 32],
    interface: Arc<str>,
    dpi: Option<(u32, u32)>,
    refresh_hz: Option<i64>,
    mapping: (Option<DEVMODE_DISPLAY_ORIENTATION>, Option<DEVMODE_DISPLAY_FIXED_OUTPUT>),
    video_mapping: Arc<Mutex<VideoMapping>>,
}

impl Display {
    pub(super) fn monitor(&self) -> HMONITOR {
        HMONITOR(self.monitor as _)
    }

    pub(super) fn same_surface(&self, other: &Self) -> bool {
        self.info.id == other.info.id
            && self.bounds == other.bounds
            && self.device == other.device
            && self.interface.eq_ignore_ascii_case(&other.interface)
            && self.monitor == other.monitor
            && self.dpi == other.dpi
            && self.mapping == other.mapping
            && self.refresh_hz.zip(other.refresh_hz).is_none_or(|(before, after)| before == after)
    }

    pub(super) fn still_on_surface(&self) -> bool {
        self.surface_current(true)
    }

    pub(super) fn video_surface_current(&self) -> bool {
        self.surface_current(false)
    }

    fn surface_current(&self, require_live_mode: bool) -> bool {
        if !self.still_at_bounds() {
            return false;
        }
        // A virtual output may replace a physical one in the same GDI slot
        // with identical geometry. Invalidate the mapping on a device event,
        // even if Windows reused the monitor handle and the desktop name.
        let mode_matches = || mode_mapping(current_mode(&self.device).as_ref()) == self.mapping;
        let mut checked_mode = false;
        let current = self.video_mapping.lock().unwrap().current(Instant::now(), super::desktop_session::display_events, || {
            let active = monitor_devices(&self.device).next().map(|device| from_wide(&device.DeviceID)).unwrap_or_default();
            checked_mode = true;
            self.interface.eq_ignore_ascii_case(&active) && mode_matches()
        });
        current && (!require_live_mode || checked_mode || mode_matches())
    }

    pub(super) fn still_at_bounds(&self) -> bool {
        monitor_info(self.monitor()).is_some_and(|current| current.monitorInfo.rcMonitor == self.bounds && current.szDevice == self.device)
    }
}

fn monitor_info(monitor: HMONITOR) -> Option<MONITORINFOEXW> {
    let mut info = MONITORINFOEXW::default();
    info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
    unsafe { GetMonitorInfoW(monitor, &mut info.monitorInfo) }.as_bool().then_some(info)
}

pub(super) fn refresh_rate(window: HWND) -> Option<i64> {
    let monitor = unsafe { MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST) };
    let device = monitor_info(monitor)?.szDevice;
    let reported = mode_refresh(current_mode(&device).as_ref())?;
    Some(viewer_refresh(reported, || active_refresh(&device)))
}

fn viewer_refresh(reported: i64, precise: impl FnOnce() -> Option<DISPLAYCONFIG_RATIONAL>) -> i64 {
    if !matches!(reported, 23 | 29 | 47 | 59 | 119 | 239) {
        return reported;
    }
    let Some(rate) = precise().filter(|rate| rate.Denominator != 0) else { return reported };
    let nominal = (reported + 1) * i64::from(rate.Denominator);
    if (nominal * 999..=nominal * 1000).contains(&(i64::from(rate.Numerator) * 1000)) { reported + 1 } else { reported }
}

fn target_refresh(target: &DISPLAYCONFIG_PATH_TARGET_INFO, modes: &[DISPLAYCONFIG_MODE_INFO]) -> Option<DISPLAYCONFIG_RATIONAL> {
    if target.refreshRate.Numerator != 0 && target.refreshRate.Denominator != 0 {
        return Some(target.refreshRate);
    }
    let mode = modes.get(unsafe { target.Anonymous.modeInfoIdx } as usize)?;
    if mode.infoType != DISPLAYCONFIG_MODE_INFO_TYPE_TARGET || mode.id != target.id || mode.adapterId != target.adapterId {
        return None;
    }
    Some(unsafe { mode.Anonymous.targetMode.targetVideoSignalInfo.vSyncFreq })
}

fn active_refresh(device: &[u16; 32]) -> Option<DISPLAYCONFIG_RATIONAL> {
    let device = from_wide(device);
    for _ in 0..2 {
        let (mut path_count, mut mode_count) = (0, 0);
        if unsafe { GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut path_count, &mut mode_count) } != ERROR_SUCCESS
            || path_count == 0
            || mode_count == 0
        {
            return None;
        }
        let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
        let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
        match unsafe { QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &mut path_count, paths.as_mut_ptr(), &mut mode_count, modes.as_mut_ptr(), None) } {
            ERROR_INSUFFICIENT_BUFFER => continue,
            ERROR_SUCCESS => {}
            _ => return None,
        }
        modes.truncate(mode_count as usize);
        let mut found = None;
        for path in paths.into_iter().take(path_count as usize) {
            let mut source = DISPLAYCONFIG_SOURCE_DEVICE_NAME {
                header: DISPLAYCONFIG_DEVICE_INFO_HEADER {
                    r#type: DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME,
                    size: size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32,
                    adapterId: path.sourceInfo.adapterId,
                    id: path.sourceInfo.id,
                },
                ..Default::default()
            };
            if unsafe { DisplayConfigGetDeviceInfo(std::ptr::from_mut(&mut source).cast()) } != 0 {
                return None;
            }
            if from_wide(&source.viewGdiDeviceName).eq_ignore_ascii_case(&device) {
                let rate = target_refresh(&path.targetInfo, &modes)?;
                if found.is_some_and(|previous| previous != rate) {
                    return None;
                }
                found = Some(rate);
            }
        }
        return found;
    }
    None
}

fn current_mode(device: &[u16; 32]) -> Option<DEVMODEW> {
    read_mode(device, ENUM_CURRENT_SETTINGS)
}

fn read_mode(device: &[u16; 32], index: ENUM_DISPLAY_SETTINGS_MODE) -> Option<DEVMODEW> {
    let mut mode = DEVMODEW { dmSize: size_of::<DEVMODEW>() as u16, ..Default::default() };
    unsafe { EnumDisplaySettingsW(PCWSTR(device.as_ptr()), index, &mut mode) }.as_bool().then_some(mode)
}

fn mode_refresh(mode: Option<&DEVMODEW>) -> Option<i64> {
    mode.filter(|mode| mode.dmFields.contains(DM_DISPLAYFREQUENCY) && mode.dmDisplayFrequency > 1).map(|mode| i64::from(mode.dmDisplayFrequency))
}

fn mode_mapping(mode: Option<&DEVMODEW>) -> (Option<DEVMODE_DISPLAY_ORIENTATION>, Option<DEVMODE_DISPLAY_FIXED_OUTPUT>) {
    let Some(mode) = mode else { return (None, None) };
    (
        if mode.dmFields.contains(DM_DISPLAYORIENTATION) { Some(unsafe { mode.Anonymous1.Anonymous2.dmDisplayOrientation }) } else { None },
        if mode.dmFields.contains(DM_DISPLAYFIXEDOUTPUT) { Some(unsafe { mode.Anonymous1.Anonymous2.dmDisplayFixedOutput }) } else { None },
    )
}

// FNV-1a provides the same wire ID across launches, including after the desktop origin moves.
fn display_id(device_path: &str) -> u32 {
    device_path.bytes().fold(2_166_136_261u32, |hash, b| (hash ^ u32::from(b.to_ascii_uppercase())).wrapping_mul(16_777_619)).max(1)
}

fn monitor_devices(source: &[u16; 32]) -> impl Iterator<Item = DISPLAY_DEVICEW> + '_ {
    (0..)
        .map_while(|index| {
            let mut device = DISPLAY_DEVICEW { cb: size_of::<DISPLAY_DEVICEW>() as u32, ..Default::default() };
            unsafe { EnumDisplayDevicesW(PCWSTR(source.as_ptr()), index, &mut device, EDD_GET_DEVICE_INTERFACE_NAME) }.as_bool().then_some(device)
        })
        .filter(|device| device.StateFlags.contains(DISPLAY_DEVICE_ACTIVE))
}

fn enumerate_outputs() -> Result<Vec<Display>> {
    unsafe extern "system" fn collect(monitor: HMONITOR, _: HDC, _: *mut RECT, context: LPARAM) -> BOOL {
        let monitors = unsafe { &mut *(context.0 as *mut Vec<HMONITOR>) };
        monitors.push(monitor);
        true.into()
    }
    let mut monitors: Vec<HMONITOR> = Vec::new();
    let context = LPARAM(std::ptr::from_mut(&mut monitors) as isize);
    unsafe { EnumDisplayMonitors(None, None, Some(collect), context) }.ok().map_err(super::util::failed("枚举显示器"))?;
    let mut displays = Vec::new();
    for monitor in monitors {
        let Some(source) = monitor_info(monitor) else { continue };
        let bounds = source.monitorInfo.rcMonitor;
        let (width, height) = (bounds.right - bounds.left, bounds.bottom - bounds.top);
        if width <= 0 || height <= 0 {
            continue;
        }
        let device = monitor_devices(&source.szDevice).next().unwrap_or_default();
        let device_name = from_wide(&source.szDevice);
        let interface = from_wide(&device.DeviceID);
        let label = from_wide(&device.DeviceString);
        let id = display_id(if interface.is_empty() { &device_name } else { &interface });
        let name = if label.trim().is_empty() { device_name.trim_start_matches(r"\\.\").to_owned() } else { label };
        let mut info = RemoteDisplayInfo::new(
            id,
            &name,
            (width as u32).clamp(MIN_DISPLAY_DIMENSION, MAX_DISPLAY_DIMENSION),
            (height as u32).clamp(MIN_DISPLAY_DIMENSION, MAX_DISPLAY_DIMENSION),
            source.monitorInfo.dwFlags & MONITORINFOF_PRIMARY != 0,
        );
        if (-262_144..=262_144).contains(&bounds.left) && (-262_144..=262_144).contains(&bounds.top) && width <= 32_768 && height <= 32_768 {
            info.bounds = Some(RemoteDisplayBounds { x: bounds.left, y: bounds.top, width, height });
        }
        let mode = current_mode(&source.szDevice);
        let (mut x, mut y) = (0, 0);
        let dpi = unsafe { GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut x, &mut y) }.ok().filter(|_| x != 0 && y != 0).map(|_| (x, y));
        displays.push(Display {
            dpi,
            info,
            bounds,
            monitor: monitor.0 as isize,
            device: source.szDevice,
            interface: interface.into(),
            refresh_hz: mode_refresh(mode.as_ref()),
            mapping: mode_mapping(mode.as_ref()),
            video_mapping: Default::default(),
        });
    }
    displays.sort_by_key(|d| (!d.info.is_main, d.info.id));
    let mut ids = std::collections::BTreeSet::new();
    if displays.iter().any(|d| !ids.insert(d.info.id)) {
        return Err(DeskError::platform("显示器设备标识冲突"));
    }
    Ok(displays)
}

pub(super) fn outputs() -> Result<Vec<Display>> {
    let displays = enumerate_outputs()?;
    if displays.is_empty() {
        return Err(DeskError::platform("没有找到活动显示器"));
    }
    Ok(displays)
}

#[derive(Debug)]
pub struct DisplayModeReport {
    pub display_id: u32,
    pub effective_dpi: Option<(u32, u32)>,
    pub current: Option<DisplayMode>,
    pub supported: Vec<DisplayMode>,
    pub matching: Option<DisplayMode>,
}

/// An empty successful inventory means GDI found no active output. GDI topology enumeration errors propagate.
pub fn inspect_modes(edge: u32, fps: u32) -> Result<Vec<DisplayModeReport>> {
    let outputs = enumerate_outputs()?;
    let fixed_layout = outputs.len() > 1;
    Ok(outputs
        .into_iter()
        .map(|display| {
            let device = &display.device;
            let current = current_mode(device);
            let supported = current.as_ref().map_or_else(Vec::new, |current| {
                let mut modes: Vec<_> = eligible_modes(device, current).filter_map(|mode| describe_mode(&mode)).collect();
                modes.sort_unstable();
                modes.dedup();
                modes
            });
            let current = current.as_ref().and_then(describe_mode);
            let effective_dpi = display.dpi;
            DisplayModeReport {
                display_id: display.info.id,
                effective_dpi,
                current,
                matching: current.and_then(|mode| matching_mode(&supported, mode, edge, fps, fixed_layout)),
                supported,
            }
        })
        .collect())
}

fn eligible_modes<'a>(device: &'a [u16; 32], current: &'a DEVMODEW) -> impl Iterator<Item = DEVMODEW> + 'a {
    (0..).map_while(|index| read_mode(device, ENUM_DISPLAY_SETTINGS_MODE(index))).filter(|mode| {
        mode_mapping(Some(mode)) == mode_mapping(Some(current))
            && mode.dmBitsPerPel == current.dmBitsPerPel
            && (!mode.dmFields.contains(DM_DISPLAYFLAGS) || unsafe { mode.Anonymous2.dmDisplayFlags } & DM_INTERLACED.0 == 0)
            && set_mode(device, mode, CDS_TEST)
    })
}

#[derive(Clone, PartialEq, Eq)]
pub(super) struct ModeState {
    outputs: Vec<ModeOutput>,
}

#[derive(Clone, PartialEq, Eq)]
struct ModeOutput {
    source: [u16; 32],
    interface: String,
    origin: (i32, i32),
    primary: bool,
    timing: DisplayMode,
    mapping: (Option<DEVMODE_DISPLAY_ORIENTATION>, Option<DEVMODE_DISPLAY_FIXED_OUTPUT>),
    bits: u32,
    flags: Option<u32>,
}

pub(super) struct ModeProposal {
    pub change: TemporaryMode<ModeState>,
    source: [u16; 32],
    interface: String,
    before: DEVMODEW,
    after: DEVMODEW,
}

impl ModeProposal {
    pub fn for_capture(captured: &Display, edge: u32, fps: u32) -> Option<Self> {
        let displays = outputs().ok()?;
        let index = displays.iter().position(|output| output.same_surface(captured))?;
        let original = mode_state(&displays)?;
        let output = &original.outputs[index];
        // A restore needs a concrete refresh and the exact mode returned by the driver.
        output.timing.refresh_hz?;
        let mut before = current_mode(&output.source)?;
        if !before.dmFields.contains(DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY) {
            return None;
        }
        before.dmDriverExtra = 0;
        if !set_mode(&output.source, &before, CDS_TEST) || mode_output(captured, &before).as_ref() != Some(output) {
            return None;
        }
        let modes: Vec<_> = eligible_modes(&output.source, &before)
            .filter_map(|raw| {
                let timing = describe_mode(&raw)?;
                let flags = mode_flags(&raw).unwrap_or(0);
                (flags == output.flags.unwrap_or(0)).then_some((timing, raw))
            })
            .collect();
        let timings: Vec<_> = modes.iter().map(|(mode, _)| *mode).collect();
        let matching = matching_mode(&timings, output.timing, edge, fps, displays.len() > 1)?;
        if matching == output.timing {
            return None;
        }
        let (_, candidate) = modes.into_iter().find(|(mode, _)| *mode == matching)?;
        let mut after = before;
        after.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
        after.dmPelsWidth = candidate.dmPelsWidth;
        after.dmPelsHeight = candidate.dmPelsHeight;
        after.dmDisplayFrequency = candidate.dmDisplayFrequency;
        if !set_mode(&output.source, &after, CDS_TEST) {
            return None;
        }
        let mut target = original.clone();
        target.outputs[index].timing = matching;
        before.dmFields = after.dmFields;
        Some(Self { source: output.source, interface: output.interface.clone(), before, after, change: TemporaryMode { original, target } })
    }

    pub fn is_for(&self, id: u32) -> bool {
        display_id(&self.interface) == id
    }

    pub fn label(&self, restoring: bool) -> String {
        let mode = |state: &ModeState| {
            let format = state.outputs.iter().find(|output| output.source == self.source).unwrap().timing;
            format!("{}×{} 像素，{} Hz", format.width, format.height, format.refresh_hz.unwrap())
        };
        let (original, target) = (&self.change.original, &self.change.target);
        let (from, to) = if restoring { (target, original) } else { (original, target) };
        format!("{} → {}", mode(from), mode(to))
    }

    pub fn read(&self) -> LiveMode<ModeState> {
        let Ok(displays) = enumerate_outputs() else { return LiveMode::Unavailable };
        if !displays.iter().any(|d| monitor_devices(&d.device).any(|monitor| from_wide(&monitor.DeviceID) == self.interface)) {
            return LiveMode::Removed;
        }
        mode_state(&displays).map_or(LiveMode::Unavailable, LiveMode::Present)
    }

    pub fn write(&self, target: &ModeState) -> bool {
        let mode = if *target == self.change.target { &self.after } else { &self.before };
        set_mode(&self.source, mode, CDS_FULLSCREEN)
    }
}

fn mode_state(displays: &[Display]) -> Option<ModeState> {
    let outputs = displays.iter().map(|display| mode_output(display, &current_mode(&display.device)?)).collect::<Option<_>>()?;
    Some(ModeState { outputs })
}

fn mode_output(display: &Display, mode: &DEVMODEW) -> Option<ModeOutput> {
    let mut monitors = monitor_devices(&display.device);
    let monitor = monitors.next()?;
    let interface = from_wide(&monitor.DeviceID);
    if interface.is_empty() || monitors.next().is_some() {
        return None;
    }
    Some(ModeOutput {
        source: display.device,
        interface,
        origin: (display.bounds.left, display.bounds.top),
        primary: display.info.is_main,
        timing: describe_mode(mode)?,
        mapping: mode_mapping(Some(mode)),
        bits: mode.dmBitsPerPel,
        flags: mode_flags(mode),
    })
}

fn mode_flags(mode: &DEVMODEW) -> Option<u32> {
    if mode.dmFields.contains(DM_DISPLAYFLAGS) { Some(unsafe { mode.Anonymous2.dmDisplayFlags }) } else { None }
}

fn set_mode(device: &[u16; 32], mode: &DEVMODEW, flags: CDS_TYPE) -> bool {
    (unsafe { ChangeDisplaySettingsExW(PCWSTR(device.as_ptr()), Some(mode), None, flags, None) }) == DISP_CHANGE_SUCCESSFUL
}

fn describe_mode(mode: &DEVMODEW) -> Option<DisplayMode> {
    (mode.dmPelsWidth > 0 && mode.dmPelsHeight > 0).then(|| DisplayMode {
        width: mode.dmPelsWidth,
        height: mode.dmPelsHeight,
        refresh_hz: mode_refresh(Some(mode)).and_then(|hz| u32::try_from(hz).ok()),
    })
}

pub fn available(selected: Option<u32>) -> Result<Vec<RemoteDisplayInfo>> {
    Ok(directory(outputs()?, selected))
}

pub(super) fn directory(displays: Vec<Display>, selected: Option<u32>) -> Vec<RemoteDisplayInfo> {
    let mut infos: Vec<_> = displays.into_iter().map(|display| display.info).collect();
    if let Some(index) = infos.iter().position(|d| Some(d.id) == selected)
        && index >= MAX_DISPLAYS
    {
        infos.swap(MAX_DISPLAYS - 1, index);
    }
    infos.truncate(MAX_DISPLAYS);
    infos
}

pub(super) fn preferred(displays: &[Display], id: Option<u32>) -> &Display {
    displays.iter().find(|d| Some(d.info.id) == id).unwrap_or(&displays[0])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn external(id: u32) -> Display {
        Display {
            dpi: None,
            info: RemoteDisplayInfo::new(id, "External", 1920, 1080, false),
            bounds: RECT { left: -1920, top: 0, right: 0, bottom: 1080 },
            monitor: 1,
            device: [0; 32],
            interface: Arc::from("Monitor#Fixture#A"),
            refresh_hz: Some(60),
            mapping: (None, None),
            video_mapping: Default::default(),
        }
    }

    #[test]
    fn device_interface_ids_survive_case_changes_and_distinguish_outputs() {
        assert_eq!(display_id("Monitor#Dell#A"), display_id("MONITOR#DELL#A"));
        assert_ne!(display_id("Monitor#Dell#A"), display_id("Monitor#Dell#B"));
        assert_ne!(display_id("Monitor#Dell#A"), 0);
    }

    #[test]
    fn reused_gdi_slot_cannot_keep_a_replaced_monitor_or_its_shared_textures() {
        let before = external(7);
        let mut next = before.clone();
        next.interface = Arc::from("MONITOR#FIXTURE#A");
        assert!(before.same_surface(&next));
        // Even a wire ID collision must not transfer local surface ownership.
        next.interface = Arc::from("Monitor#Fixture#B");
        assert!(!before.same_surface(&next));
        next.interface = Arc::from("");
        assert!(!before.same_surface(&next));
    }

    #[test]
    #[ignore = "requires an isolated desktop with an active display"]
    fn isolated_display_checks_identity_before_input_and_video_without_changing_modes() {
        assert_eq!(std::env::var("QUIETDESK_ISOLATED_DESKTOP_CHECK").as_deref(), Ok("1"));
        let original = outputs().unwrap().remove(0);
        assert!(original.still_on_surface() && original.video_surface_current());
        let mut replaced = original.clone();
        replaced.video_mapping = Default::default();
        replaced.interface = Arc::from("Monitor#Replaced#Fixture");
        assert!(replaced.still_at_bounds());
        assert!(!replaced.still_on_surface());
        assert!(!replaced.video_surface_current());
        assert!(original.still_on_surface());
    }

    #[test]
    fn repositioning_a_display_invalidates_capture_even_at_the_same_pixel_size() {
        let original = external(7);
        let mut moved = original.clone();
        assert!(original.same_surface(&moved));
        moved.bounds = RECT { left: 0, top: -1080, right: 1920, bottom: 0 };
        assert!(!original.same_surface(&moved));
    }

    #[test]
    fn dpi_changes_invalidate_an_otherwise_identical_surface() {
        let mut before = external(1);
        before.dpi = Some((96, 96));
        let mut after = before.clone();
        after.dpi = Some((144, 144));
        assert!(!before.same_surface(&after));
    }

    #[test]
    fn refresh_mode_change_reopens_capture_at_the_same_resolution() {
        let standard = external(7);
        let mut high = standard.clone();
        high.refresh_hz = Some(120);
        assert!(!high.same_surface(&standard));
        high.refresh_hz = None;
        assert!(high.same_surface(&standard));
    }

    #[test]
    fn fractional_viewer_refresh_keeps_the_nominal_frame_rate_without_changing_capture() {
        for (reported, numerator, denominator) in [(29, 30_000, 1001), (29, 2997, 100), (59, 60_000, 1001), (59, 5994, 100), (119, 120_000, 1001)] {
            let mode = DEVMODEW { dmFields: DM_DISPLAYFREQUENCY, dmDisplayFrequency: reported, ..Default::default() };
            let capture = mode_refresh(Some(&mode)).unwrap();
            assert_eq!(capture, i64::from(reported));
            let viewer = viewer_refresh(capture, || Some(DISPLAYCONFIG_RATIONAL { Numerator: numerator, Denominator: denominator }));
            assert_eq!(viewer, capture + 1);
            let requested = quietdesk_core::messages::StreamSettings::new(1920, viewer, 12);
            assert_eq!(requested.limited_to(&requested).frames_per_second, viewer);
        }
    }

    #[test]
    fn viewer_refresh_keeps_real_lower_rates_and_falls_back_when_precision_is_unavailable() {
        for (reported, numerator, denominator) in [(29, 29, 1), (59, 59, 1), (59, 599, 10), (59, 0, 0), (59, 120, 1), (29, 60_000, 1001)] {
            assert_eq!(viewer_refresh(reported, || Some(DISPLAYCONFIG_RATIONAL { Numerator: numerator, Denominator: denominator })), reported);
        }
        assert_eq!(viewer_refresh(59, || None), 59);
        for reported in [24, 30, 50, 60, 75, 144] {
            assert_eq!(viewer_refresh(reported, || unreachable!()), reported);
        }
    }

    #[test]
    fn missing_path_timing_uses_only_the_matching_target_signal() {
        let mut target = DISPLAYCONFIG_PATH_TARGET_INFO { id: 7, ..Default::default() };
        let mut mode = DISPLAYCONFIG_MODE_INFO { infoType: DISPLAYCONFIG_MODE_INFO_TYPE_TARGET, id: 7, ..Default::default() };
        let timing = DISPLAYCONFIG_RATIONAL { Numerator: 60_000, Denominator: 1001 };
        mode.Anonymous.targetMode.targetVideoSignalInfo.vSyncFreq = timing;
        assert_eq!(target_refresh(&target, &[mode]), Some(timing));
        assert_eq!(target_refresh(&target, &[]), None);
        mode.id = 8;
        assert_eq!(target_refresh(&target, &[mode]), None);
        target.refreshRate = DISPLAYCONFIG_RATIONAL { Numerator: 59, Denominator: 1 };
        assert_eq!(target_refresh(&target, &[mode]), Some(target.refreshRate));
    }

    #[test]
    fn an_extra_output_does_not_displace_the_screen_already_being_shared() {
        let selected = MAX_DISPLAYS as u32 + 1;
        let advertised = directory((1..=selected).map(external).collect(), Some(selected));
        assert_eq!(advertised.len(), MAX_DISPLAYS);
        assert_eq!(advertised.first().unwrap().id, 1);
        assert_eq!(advertised.last().unwrap().id, selected);
    }
}
