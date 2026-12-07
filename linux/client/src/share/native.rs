use std::{
    ffi::c_void,
    os::raw::{c_char, c_int},
};

unsafe extern "C" {
    pub fn qd_login_open(wayland: i32) -> *mut c_void;
    pub fn qd_login_free(login: *mut c_void);
    pub fn qd_login_status(login: *mut c_void) -> i32;
    pub fn qd_panel_open(wayland: i32) -> *mut c_void;
    pub fn qd_panel_microphone(
        panel: *mut c_void,
        label: *const c_char,
        approve: c_int,
        stop: c_int,
    );
    pub fn qd_panel_free(panel: *mut c_void);
    pub fn qd_panel_poll(panel: *mut c_void) -> i32;
    pub fn qd_panel_state(panel: *mut c_void, state: i32, details: *const c_char, control: i32);
    pub fn qd_panel_clipboard_read() -> *mut c_char;
    pub fn qd_panel_clipboard_write(text: *const c_char);
    pub fn qd_panel_string_free(text: *mut c_char);
    pub fn qd_screen_open() -> *mut c_void;
    pub fn qd_screen_target(display: *const c_char, authority: *const c_char);
    pub fn qd_seat_session(
        id: *mut c_char,
        id_size: usize,
        display: *mut c_char,
        display_size: usize,
        uid: *mut u32,
    ) -> c_int;
    pub fn qd_pid_in_session(pid: c_int, id: *const c_char) -> c_int;
    pub fn qd_screen_free(screen: *mut c_void);
    pub fn qd_screen_size(screen: *mut c_void) -> u32;
    pub fn qd_screen_control(screen: *mut c_void) -> i32;
    pub fn qd_screen_input(screen: *mut c_void, kind: u8, detail: u8, x: i16, y: i16) -> i32;
    pub fn qd_encoder_open(
        size: u32,
        width: i32,
        height: i32,
        fps: i32,
        mbps: i32,
        portal: i32,
    ) -> *mut c_void;
    pub fn qd_portal_open() -> *mut c_void;
    pub fn qd_portal_free(portal: *mut c_void);
    pub fn qd_portal_cancel(portal: *mut c_void);
    pub fn qd_portal_start(portal: *mut c_void, control: i32);
    pub fn qd_portal_poll(portal: *mut c_void) -> *const c_char;
    pub fn qd_portal_control(portal: *mut c_void) -> i32;
    pub fn qd_portal_input_enabled(portal: *mut c_void) -> i32;
    pub fn qd_portal_size(portal: *mut c_void) -> u32;
    pub fn qd_portal_input(portal: *mut c_void, kind: u8, detail: u8, x: f64, y: f64) -> i32;
    pub fn qd_portal_frame(
        portal: *mut c_void,
        encoder: *mut c_void,
        size: u32,
        key: i32,
        bytes: *mut *const u8,
    ) -> i32;
    pub fn qd_encoder_free(encoder: *mut c_void);
    pub fn qd_encoder_frame(encoder: *mut c_void, key: i32, bytes: *mut *const u8) -> i32;
}
