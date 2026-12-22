//! QuietDesk wire protocol, pairing transport and session logic.
//!
//! This crate speaks the protocol of the macOS application (`Sources/QuietDeskCore`) for the capabilities
//! the Windows client announces: TLS 1.2 with a pre-shared pairing key, length-prefixed messages, the
//! media session over TCP and over DTLS datagrams with repair and forward error correction, the
//! independent cursor, clipboard and file transfer, remote audio and display switching. The protocol
//! also runs on Linux, Android, and in the interoperability checks on macOS. Storage and trust
//! select their platform implementations at build time.

pub mod account;
pub mod account_exchange;
#[cfg(feature = "assist-brand")]
pub mod assist_brand;
pub mod audio;
pub mod audio_session;
mod auxiliary;
pub mod capabilities;
pub mod clipboard;
pub mod clipboard_session;
pub mod collaboration;
pub mod connection_report;
pub mod cursor;
pub mod cursor_pixels;
mod datagram_frames;
mod datagram_path;
pub mod datagram_transport;
pub mod desktop_handoff;
pub mod display;
pub mod error;
pub mod file_transfer;
pub mod gamepad;
pub mod host;
pub mod input;
pub mod invitation;
pub mod keymap;
pub mod media;
pub mod messages;
pub mod organization_session;
pub mod outbound_proxy;
pub mod pairing;
pub mod pairing_approval;
pub mod peer;
pub mod pixel;
pub mod port_mapping;
pub mod qr;
pub mod qr_decode;
pub mod recording_consent;
pub mod relay;
pub mod reliability;
pub mod remote_application;
pub mod route_history;
pub mod session_chat;
pub mod session_permissions;
pub mod session_recording;
pub mod session_system_summary;
pub mod session_tools;
pub mod standalone_host;
pub mod tailnet;
pub mod temporary_assistance;
pub mod tls;
pub mod unattended_password;
pub mod update;
pub mod video;
mod video_pacing;
pub mod viewer;
pub mod wire;

pub use error::DeskError;
pub use pairing::PairingKey;
