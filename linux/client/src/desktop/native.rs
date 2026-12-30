use quietdesk_core::error::DeskError;
use std::ffi::{CStr, c_char, c_int, c_uint, c_void};

#[repr(C)]
#[derive(Default)]
pub struct Event {
    pub kind: c_int,
    pub code: c_int,
    pub down: c_int,
    pub repeat: c_int,
    pub caps: c_int,
    pub inside: c_int,
    pub x: c_int,
    pub y: c_int,
    pub nx: f64,
    pub ny: f64,
    pub dx: f64,
    pub dy: f64,
    pub text: [c_char; 32],
}

#[repr(C)]
pub struct Picture {
    pub pixels: *const u8,
    pub width: c_int,
    pub height: c_int,
    pub stride: c_int,
    pub hardware: c_int,
    pub sequence: i64,
}

unsafe extern "C" {
    pub fn qd_text_lines(
        value: *const c_char,
        width: c_int,
        offsets: *mut c_int,
        capacity: c_int,
    ) -> c_int;
    pub fn qd_window_new() -> *mut c_void;
    pub fn qd_window_activate(window: *mut c_void);
    pub fn qd_window_free(window: *mut c_void);
    pub fn qd_error() -> *const c_char;
    pub fn qd_backend() -> *const c_char;
    pub fn qd_zoom(window: *mut c_void);
    pub fn qd_window_upload(
        window: *mut c_void,
        pixels: *const u8,
        w: c_int,
        h: c_int,
        stride: c_int,
    ) -> c_int;
    pub fn qd_window_draw(
        window: *mut c_void,
        sidebar: c_int,
        list: *const super::applications::List,
        dots: *const super::annotation::Dot,
        count: c_int,
    ) -> c_int;
    pub fn qd_size(window: *mut c_void, w: *mut c_int, h: *mut c_int);
    pub fn qd_language(window: *mut c_void, english: c_int);
    pub fn qd_fullscreen(window: *mut c_void, enable: c_int) -> c_int;
    pub fn qd_toolbar(window: *mut c_void, pinned: c_int, panel_open: c_int) -> c_int;
    pub fn qd_sheet(
        window: *mut c_void,
        id: c_int,
        cells: *const super::chrome::RawCell,
        count: c_int,
    ) -> c_int;
    pub fn qd_window_clear(window: *mut c_void);
    pub fn qd_window_poll(window: *mut c_void, event: *mut Event, capabilities: c_int) -> c_int;
    pub fn qd_dialog(
        window: *mut c_void,
        title: *const c_char,
        text: *const c_char,
        action: *const c_char,
    ) -> c_int;
    pub fn qd_clipboard_read() -> *mut c_char;
    pub fn qd_clipboard_write(text: *const c_char) -> c_int;
    pub fn qd_string_free(text: *mut c_char);
    pub fn qd_audio_backend() -> *const c_char;
    pub fn qd_audio_choose(window: *mut c_void, selected: *mut c_int) -> *mut c_char;
    pub fn qd_audio_open(name: *const c_char) -> c_uint;
    pub fn qd_audio_close(device: c_uint);
    pub fn qd_audio_clear(device: c_uint);
    pub fn qd_audio_periods(device: c_uint) -> c_int;
    pub fn qd_audio_write(device: c_uint, samples: *const f32, count: c_uint) -> c_int;
    pub fn qd_decoder_available(hevc: c_int) -> c_int;
    pub fn qd_decoder_new(
        hevc: c_int,
        hardware: c_int,
        max_edge: c_int,
        max_pixels: i64,
    ) -> *mut c_void;
    pub fn qd_decoder_free(decoder: *mut c_void);
    pub fn qd_decoder_using_device(decoder: *mut c_void) -> c_int;
    pub fn qd_decoder_send(
        decoder: *mut c_void,
        bytes: *const u8,
        length: c_int,
        sequence: i64,
    ) -> c_int;
    pub fn qd_decoder_receive(decoder: *mut c_void, picture: *mut Picture) -> c_int;
}

pub fn error() -> DeskError {
    // SDL_GetError returns a nonnull string owned by the calling thread.
    DeskError::platform(unsafe { CStr::from_ptr(qd_error()) }.to_string_lossy())
}
