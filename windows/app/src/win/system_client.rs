mod endpoint;

use self::endpoint::{Service, Target};
use super::util::wide;
use std::ffi::OsString;
use std::os::windows::{ffi::OsStringExt, process::CommandExt};
use std::path::PathBuf;
use std::process::Command;
use windows::Win32::Foundation::HWND;
use windows::Win32::System::SystemInformation::GetSystemDirectoryW;
use windows::Win32::System::Threading::CREATE_NEW_CONSOLE;
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{PCWSTR, w};

pub(super) fn open_workspace(parent: HWND, service: &str, host: &str, port: &str, user: &str) -> Result<(), &'static str> {
    let service = match service {
        "RDP" => Service::Rdp,
        "VNC" => Service::Vnc,
        "SSH" => Service::Ssh,
        _ => return Err("invalid"),
    };
    open(parent, &Target::parse(service, host, port, user)?)
}

fn open(parent: HWND, target: &Target) -> Result<(), &'static str> {
    match target.service {
        Service::Vnc => {
            let url = wide(&format!("vnc://{}", target.authority()));
            let result = unsafe { ShellExecuteW(Some(parent), w!("open"), PCWSTR(url.as_ptr()), PCWSTR::null(), PCWSTR::null(), SW_SHOWNORMAL) };
            if result.0 as isize > 32 { Ok(()) } else { Err("无法打开 VNC 客户端。请确认已安装支持 vnc:// 的客户端。") }
        }
        Service::Rdp => {
            let path = system_program("mstsc.exe")?;
            Command::new(path).arg(format!("/v:{}", target.authority())).arg("/public").spawn().map(|_| ()).map_err(|_| "无法打开 Windows 远程桌面连接。")
        }
        Service::Ssh => {
            let path = system_program(r"OpenSSH\ssh.exe")?;
            let mut command = Command::new(path);
            command
                .creation_flags(CREATE_NEW_CONSOLE.0)
                .args(["-o", "StrictHostKeyChecking=ask", "-o", "PermitLocalCommand=no", "-o", "RemoteCommand=none", "-p"])
                .arg(target.port.to_string());
            if let Some(user) = &target.user {
                command.arg("-l").arg(user);
            }
            command.arg("--").arg(&target.host).spawn().map(|_| ()).map_err(|_| "无法打开 OpenSSH。请确认已安装 Windows OpenSSH 客户端。")
        }
    }
}

fn system_program(relative: &str) -> Result<PathBuf, &'static str> {
    let mut buffer = [0u16; 260];
    let len = unsafe { GetSystemDirectoryW(Some(&mut buffer)) } as usize;
    if len == 0 || len >= buffer.len() {
        return Err("无法定位 Windows 系统目录。");
    }
    Ok(PathBuf::from(OsString::from_wide(&buffer[..len])).join(relative))
}
