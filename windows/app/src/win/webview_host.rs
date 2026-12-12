use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::{Arc, Mutex};

use webview2_com::Microsoft::Web::WebView2::Win32::{
    COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC, ICoreWebView2, ICoreWebView2Controller, ICoreWebView2CreateCoreWebView2ControllerCompletedHandler,
    ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler, ICoreWebView2Environment, ICoreWebView2WebMessageReceivedEventArgs,
};
use webview2_com::{CreateCoreWebView2ControllerCompletedHandler, CreateCoreWebView2EnvironmentCompletedHandler, WebMessageReceivedEventHandler};
use windows::Win32::Foundation::{HMODULE, HWND, LPARAM, RECT, WPARAM};
use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
use windows::Win32::System::Registry::{HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ, RRF_RT_REG_SZ, RegCloseKey, RegGetValueW, RegOpenKeyExW};
use windows::Win32::UI::Input::KeyboardAndMouse::GetActiveWindow;
use windows::Win32::UI::WindowsAndMessaging::{GetClientRect, PostMessageW, WM_APP};
use windows::core::{HRESULT, Interface, PCWSTR, PWSTR, s};

use super::util::wide;

pub const WM_WEBVIEW_READY: u32 = WM_APP + 50;
pub const WM_WEBVIEW_MESSAGE: u32 = WM_APP + 51;

const WEBVIEW_HTML: &str = include_str!("webview_ui.html");

const WEBVIEW2_CLIENT_GUID: &str = "{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";
const EDGE_STABLE_CLIENT_GUID: &str = "{56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}";

type CreateWebViewEnvironmentWithOptionsInternalFn = unsafe extern "system" fn(
    check_running_instance: bool,
    runtime_type: i32,
    user_data_folder: PCWSTR,
    environment_options: *mut core::ffi::c_void,
    environment_created_handler: *mut core::ffi::c_void,
) -> HRESULT;

struct ActiveWebView {
    controller: ICoreWebView2Controller,
    webview: ICoreWebView2,
}

pub struct WebViewHost {
    active: Rc<RefCell<Option<ActiveWebView>>>,
    visible: Cell<bool>,
    inbox: Arc<Mutex<VecDeque<String>>>,
    _dll: HMODULE,
}

impl WebViewHost {
    pub fn try_create(hwnd: HWND) -> Option<Self> {
        let (dll_path, is_webview2_runtime) = find_embedded_webview_dll()?;
        log::info!("loading WebView2 runtime from {} (evergreen={is_webview2_runtime})", dll_path.display());

        let wide_dll = wide(&dll_path.to_string_lossy());
        let module = unsafe { LoadLibraryW(PCWSTR(wide_dll.as_ptr())) }.ok()?;
        let proc = unsafe { GetProcAddress(module, s!("CreateWebViewEnvironmentWithOptionsInternal")) }?;
        let create_env: CreateWebViewEnvironmentWithOptionsInternalFn = unsafe { std::mem::transmute(proc) };

        let user_data_dir = user_data_folder();
        let _ = std::fs::create_dir_all(&user_data_dir);
        let wide_data = wide(&user_data_dir.to_string_lossy());

        let active: Rc<RefCell<Option<ActiveWebView>>> = Rc::new(RefCell::new(None));
        let inbox: Arc<Mutex<VecDeque<String>>> = Arc::new(Mutex::new(VecDeque::new()));

        let active_env = Rc::clone(&active);
        let inbox_env = Arc::clone(&inbox);

        let env_handler: ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler =
            CreateCoreWebView2EnvironmentCompletedHandler::create(Box::new(move |result: windows::core::Result<()>, env: Option<ICoreWebView2Environment>| {
                if let Err(err) = result {
                    log::warn!("WebView2 environment creation failed: {err}");
                    return Ok(());
                }
                let Some(env) = env else {
                    log::warn!("WebView2 environment returned None");
                    return Ok(());
                };

                let active_ctrl = Rc::clone(&active_env);
                let inbox_ctrl = Arc::clone(&inbox_env);
                let ctrl_handler: ICoreWebView2CreateCoreWebView2ControllerCompletedHandler = CreateCoreWebView2ControllerCompletedHandler::create(Box::new(
                    move |result: windows::core::Result<()>, controller: Option<ICoreWebView2Controller>| {
                        if let Err(err) = result {
                            log::warn!("WebView2 controller creation failed: {err}");
                            return Ok(());
                        }
                        let Some(controller) = controller else {
                            return Ok(());
                        };
                        if let Err(err) = setup_controller(hwnd, controller, &active_ctrl, &inbox_ctrl) {
                            log::warn!("WebView2 setup failed: {err}");
                        }
                        Ok(())
                    },
                ));

                if let Err(err) = unsafe { env.CreateCoreWebView2Controller(hwnd, &ctrl_handler) } {
                    log::warn!("CreateCoreWebView2Controller call failed: {err}");
                }
                Ok(())
            }));

        let (check_running, runtime_type) = if is_webview2_runtime { (true, 0) } else { (false, 1) };
        let hr = unsafe { create_env(check_running, runtime_type, PCWSTR(wide_data.as_ptr()), std::ptr::null_mut(), env_handler.as_raw()) };
        if hr.is_err() {
            log::warn!("CreateWebViewEnvironmentWithOptionsInternal failed: {:?}", hr);
            return None;
        }

        Some(Self { active, visible: Cell::new(true), inbox, _dll: module })
    }

    pub fn is_ready(&self) -> bool {
        self.active.borrow().is_some()
    }

    pub fn is_visible(&self) -> bool {
        self.visible.get() && self.is_ready()
    }

    pub fn set_visible(&self, hwnd: HWND, visible: bool) -> bool {
        let Some(controller) = self.active.borrow().as_ref().map(|active| active.controller.clone()) else {
            return false;
        };
        let previous = self.visible.replace(visible);
        if unsafe { controller.SetIsVisible(visible) }.is_err() {
            self.visible.set(previous);
            return false;
        }
        if visible {
            self.resize(hwnd);
            if unsafe { GetActiveWindow() } == hwnd {
                let _ = unsafe { controller.MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC) };
            }
        }
        true
    }

    pub fn resize(&self, hwnd: HWND) {
        let Some(controller) = self.active.borrow().as_ref().map(|active| active.controller.clone()) else {
            return;
        };
        let mut rect = RECT::default();
        if unsafe { GetClientRect(hwnd, &mut rect) }.is_ok() {
            let _ = unsafe { controller.SetBounds(rect) };
        }
    }

    pub fn post_json(&self, value: &serde_json::Value) {
        let Some(webview) = self.active.borrow().as_ref().map(|active| active.webview.clone()) else {
            return;
        };
        if let Ok(json) = serde_json::to_string(value) {
            let w = wide(&json);
            let _ = unsafe { webview.PostWebMessageAsJson(PCWSTR(w.as_ptr())) };
        }
    }

    pub fn drain_messages(&self) -> Vec<String> {
        let Ok(mut queue) = self.inbox.lock() else {
            return Vec::new();
        };
        queue.drain(..).collect()
    }

    pub fn close(&self) {
        if let Some(active) = self.active.take() {
            let _ = unsafe { active.controller.Close() };
        }
    }
}

fn setup_controller(
    hwnd: HWND,
    controller: ICoreWebView2Controller,
    active_slot: &Rc<RefCell<Option<ActiveWebView>>>,
    inbox: &Arc<Mutex<VecDeque<String>>>,
) -> windows::core::Result<()> {
    let webview = unsafe { controller.CoreWebView2() }?;

    if let Ok(settings) = unsafe { webview.Settings() } {
        let _ = unsafe { settings.SetIsStatusBarEnabled(false) };
        let _ = unsafe { settings.SetAreDefaultContextMenusEnabled(false) };
        let _ = unsafe { settings.SetAreDevToolsEnabled(false) };
        let _ = unsafe { settings.SetIsZoomControlEnabled(false) };
        let _ = unsafe { settings.SetIsBuiltInErrorPageEnabled(false) };
    }

    let mut rect = RECT::default();
    if unsafe { GetClientRect(hwnd, &mut rect) }.is_ok() {
        let _ = unsafe { controller.SetBounds(rect) };
    }
    let _ = unsafe { controller.SetIsVisible(true) };

    let inbox_msg = Arc::clone(inbox);
    let mut token = 0i64;
    let msg_handler =
        WebMessageReceivedEventHandler::create(Box::new(move |_sender: Option<ICoreWebView2>, args: Option<ICoreWebView2WebMessageReceivedEventArgs>| {
            let Some(args) = args else {
                return Ok(());
            };
            let mut raw = PWSTR::null();
            let got = unsafe { args.TryGetWebMessageAsString(&mut raw) };
            let text = if got.is_ok() && !raw.is_null() {
                let s = unsafe { raw.to_string().unwrap_or_default() };
                unsafe { CoTaskMemFree(Some(raw.0 as *const _)) };
                s
            } else {
                let mut json_raw = PWSTR::null();
                if unsafe { args.WebMessageAsJson(&mut json_raw) }.is_ok() && !json_raw.is_null() {
                    let s = unsafe { json_raw.to_string().unwrap_or_default() };
                    unsafe { CoTaskMemFree(Some(json_raw.0 as *const _)) };
                    s
                } else {
                    return Ok(());
                }
            };
            if let Ok(mut queue) = inbox_msg.lock() {
                queue.push_back(text);
            }
            let _ = unsafe { PostMessageW(Some(hwnd), WM_WEBVIEW_MESSAGE, WPARAM(0), LPARAM(0)) };
            Ok(())
        }));
    unsafe { webview.add_WebMessageReceived(&msg_handler, &mut token) }?;

    let wide_html = wide(WEBVIEW_HTML);
    unsafe { webview.NavigateToString(PCWSTR(wide_html.as_ptr())) }?;

    *active_slot.borrow_mut() = Some(ActiveWebView { controller, webview });
    let _ = unsafe { PostMessageW(Some(hwnd), WM_WEBVIEW_READY, WPARAM(0), LPARAM(0)) };
    Ok(())
}

fn user_data_folder() -> PathBuf {
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        return PathBuf::from(local).join("QuietDesk").join("WebView2");
    }
    std::env::temp_dir().join("QuietDesk-WebView2")
}

fn ebwebview_arch_dir() -> &'static str {
    #[cfg(target_arch = "aarch64")]
    {
        "arm64"
    }
    #[cfg(target_arch = "x86")]
    {
        "x86"
    }
    #[cfg(not(any(target_arch = "aarch64", target_arch = "x86")))]
    {
        "x64"
    }
}

fn find_embedded_webview_dll() -> Option<(PathBuf, bool)> {
    let arch = ebwebview_arch_dir();

    // 1. Check Edge WebView2 Runtime registry keys first, then Edge Stable.
    for (guid, product, is_webview2) in [(WEBVIEW2_CLIENT_GUID, "EdgeWebView", true), (EDGE_STABLE_CLIENT_GUID, "Edge", false)] {
        for (root, subkey) in [
            (HKEY_LOCAL_MACHINE, format!("SOFTWARE\\WOW6432Node\\Microsoft\\EdgeUpdate\\Clients\\{guid}")),
            (HKEY_LOCAL_MACHINE, format!("SOFTWARE\\Microsoft\\EdgeUpdate\\Clients\\{guid}")),
            (HKEY_CURRENT_USER, format!("Software\\Microsoft\\EdgeUpdate\\Clients\\{guid}")),
        ] {
            if let Some(version) = read_reg_sz(root, &subkey, "pv")
                && !version.is_empty()
                && version != "0.0.0.0"
                && let Some(path) = candidate_dll_for_version(product, &version, arch)
            {
                return Some((path, is_webview2));
            }
        }
    }

    // 2. Fallback: scan EdgeWebView and Edge Application directories for highest version.
    for (product, is_webview2) in [("EdgeWebView", true), ("Edge", false)] {
        for base in install_roots(product) {
            let Ok(entries) = std::fs::read_dir(&base) else {
                continue;
            };
            let mut versions: Vec<PathBuf> = entries.flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect();
            versions.sort();
            for dir in versions.into_iter().rev() {
                let dll = dir.join("EBWebView").join(arch).join("EmbeddedBrowserWebView.dll");
                if dll.is_file() {
                    return Some((dll, is_webview2));
                }
            }
        }
    }

    None
}

fn candidate_dll_for_version(product: &str, version: &str, arch: &str) -> Option<PathBuf> {
    for root in install_roots(product) {
        let dll = root.join(version).join("EBWebView").join(arch).join("EmbeddedBrowserWebView.dll");
        if dll.is_file() {
            return Some(dll);
        }
    }
    None
}

fn install_roots(product: &str) -> Vec<PathBuf> {
    let mut roots = Vec::new();
    for var in ["ProgramFiles(x86)", "ProgramFiles", "LOCALAPPDATA"] {
        if let Ok(base) = std::env::var(var) {
            roots.push(PathBuf::from(base).join("Microsoft").join(product).join("Application"));
        }
    }
    roots
}

fn read_reg_sz(root: HKEY, subkey: &str, value_name: &str) -> Option<String> {
    let subkey_w = wide(subkey);
    let value_w = wide(value_name);
    let mut key = HKEY::default();
    if unsafe { RegOpenKeyExW(root, PCWSTR(subkey_w.as_ptr()), Some(0), KEY_READ, &mut key) }.is_err() {
        return None;
    }
    let mut size: u32 = 0;
    let first = unsafe { RegGetValueW(key, PCWSTR::null(), PCWSTR(value_w.as_ptr()), RRF_RT_REG_SZ, None, None, Some(&mut size)) };
    if first.is_err() || size < 2 {
        let _ = unsafe { RegCloseKey(key) };
        return None;
    }
    let mut buf = vec![0u16; (size as usize).div_ceil(2)];
    let second = unsafe {
        RegGetValueW(key, PCWSTR::null(), PCWSTR(value_w.as_ptr()), RRF_RT_REG_SZ, None, Some(buf.as_mut_ptr() as *mut core::ffi::c_void), Some(&mut size))
    };
    let _ = unsafe { RegCloseKey(key) };
    if second.is_err() {
        return None;
    }
    let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    Some(String::from_utf16_lossy(&buf[..len]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn install_roots_contains_edge_webview_paths() {
        let roots = install_roots("EdgeWebView");
        assert!(!roots.is_empty());
        assert!(roots.iter().all(|p| p.ends_with("Microsoft\\EdgeWebView\\Application")));
    }

    #[test]
    fn user_data_folder_ends_with_webview2() {
        let path = user_data_folder();
        assert!(path.to_string_lossy().contains("WebView2"));
    }
}
