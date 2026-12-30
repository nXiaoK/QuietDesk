//! Only the native picker can grant a new local root. The WebView
//! identifies an existing listing and never supplies a local path.
use super::*;
use quietdesk_desktop_native::journal::Source;
use std::{
    io::Read,
    process::{Child, Command, Stdio},
};

struct Dialog(Child);
impl Drop for Dialog {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
async fn choose(directory: bool, en: bool) -> CoreResult<Vec<PathBuf>> {
    let separator = format!("-{}-", token());
    let mut command = Command::new("zenity");
    let title = if directory {
        message(en, "选择本机目录", "Choose a local folder")
    } else {
        message(en, "选择要发送的文件", "Select files to send")
    };
    command.args([
        "--file-selection",
        "--title",
        &format!("QuietDesk · {title}"),
    ]);
    if directory {
        command.arg("--directory");
    } else {
        command.args(["--multiple", "--separator", &separator]);
    }
    let mut dialog = Dialog(
        command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .spawn()?,
    );
    let stdout = dialog.0.stdout.take().ok_or_else(ended)?;
    let reader = tokio::task::spawn_blocking(move || {
        let mut buffer = String::new();
        stdout
            .take(4 * 1024 * 1024 + 1)
            .read_to_string(&mut buffer)?;
        Ok::<_, std::io::Error>(buffer)
    });
    let status = loop {
        if let Some(status) = dialog.0.try_wait()? {
            break status;
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    };
    if status.code() == Some(1) {
        return Ok(vec![]);
    }
    let buffer = reader.await.map_err(|_| ended())??;
    if !status.success() || buffer.len() > 4 * 1024 * 1024 {
        return Err(ended());
    }
    let result = buffer.strip_suffix('\n').unwrap_or(&buffer);
    let paths = result
        .split(&separator)
        .map(PathBuf::from)
        .collect::<Vec<_>>();
    if paths.len() > 1000 || directory && paths.len() != 1 || paths.iter().any(|p| !p.is_absolute())
    {
        return Err(DeskError::invalid(message(
            en,
            "请选择最多 1,000 个本机文件。",
            "Choose up to 1,000 local files.",
        )));
    }
    Ok(paths)
}
pub(in crate::workspace) async fn folder(en: bool) -> CoreResult<Option<PathBuf>> {
    Ok(choose(true, en).await?.pop())
}
pub(in crate::workspace) async fn sources(
    mapped: Option<PathBuf>,
    en: bool,
) -> CoreResult<Vec<Source>> {
    let paths = choose(false, en).await?;
    disk(move || {
        paths
            .into_iter()
            .map(|path| {
                let parent = path.parent().ok_or_else(ended)?;
                if mapped.as_deref().is_some_and(|m| m != parent) {
                    return Err(DeskError::invalid(message(
                        en,
                        "请选择映射目录内的文件。",
                        "Select files inside the mapped folder.",
                    )));
                }
                let name = path
                    .file_name()
                    .and_then(|v| v.to_str())
                    .ok_or_else(ended)?
                    .to_owned();
                let file = Arc::new(LocalFolder::local(parent)?.source(&name)?);
                Ok(Source {
                    file,
                    name,
                    folder: parent.to_owned(),
                })
            })
            .collect()
    })
    .await
}
