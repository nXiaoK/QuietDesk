//! The sender owns the manifest, charges exactly the validated estimate,
//! and checkpoints tasks before the first file is streamed. Folder access
//! always goes through a validated native directory handle.
use crate::{
    browser::Location,
    journal::{Binding, Entry, Journal, Payload, Source, State},
    plan::Batch,
    queue::Operation,
};
use quietdesk_core::{
    error::{DeskError, Result},
    file_transfer::{DownloadTask, FileEntry, FileTransferViewer, TransferOutcome},
};
use std::sync::Arc;
use uuid::Uuid;

fn ended() -> DeskError {
    DeskError::invalid("The file transfer ended")
}

pub async fn disk<T: Send + 'static>(
    run: impl FnOnce() -> Result<T> + Send + 'static,
) -> Result<T> {
    tokio::task::spawn_blocking(run)
        .await
        .map_err(|_| ended())?
}

pub async fn manifest(
    root: Location,
    upload: bool,
    items: Vec<FileEntry>,
    remote: String,
    viewer: &mut FileTransferViewer,
    control: &Operation,
) -> Result<Option<Batch>> {
    let mut plan = Batch::new(root, upload);
    if upload {
        plan = disk(move || {
            for entry in &items {
                plan.upload(entry, &remote)?
            }
            Ok(plan)
        })
        .await?;
    } else {
        for entry in &items {
            if control.cancelled() {
                return Ok(None);
            }
            plan.download(entry, viewer).await?
        }
    }
    if control.cancelled() {
        return Ok(None);
    }

    Ok(Some(plan))
}

impl<T: Binding + Send + 'static> Journal<T> {
    pub async fn checkpoint(self) -> Result<Self> {
        disk(move || {
            self.save()?;
            Ok(self)
        })
        .await
    }
    pub async fn record(
        &mut self,
        plan: Batch,
        target: T,
        title: String,
        viewer: &mut FileTransferViewer,
        control: &Operation,
    ) -> Result<bool> {
        let upload = plan.is_upload();
        let plan = Arc::new(plan);
        for (index, step) in plan.steps().iter().enumerate() {
            if control.cancelled() {
                return Ok(false);
            }
            if step.directory && upload {
                viewer
                    .ensure_directory(step.remote_parent.clone(), step.name.clone())
                    .await?;
                continue;
            }
            let plan = plan.clone();
            let peer = target.clone();
            let label = title.clone();
            let task = disk(move || {
                let step = &plan.steps()[index];
                let local = plan.local_parent(step)?;
                if step.directory {
                    local.folder.child(&step.name, true)?;
                    return Ok(None);
                }
                if upload {
                    let source = Source {
                        file: Arc::new(local.folder.source(&step.name)?),
                        name: step.name.clone(),
                        folder: local.path,
                    };
                    let entry = Entry::upload(
                        peer,
                        label,
                        &source,
                        Some(step.remote_parent.clone()),
                        None,
                    )?;
                    if !matches!(&entry.payload,Payload::Upload{revision} if revision.matches(step.size,step.modified)) {
                        return Err(DeskError::invalid("源文件已更改"));
                    }
                    Ok(Some(entry))
                } else {
                    Ok(Some(Entry {
                        id: Uuid::new_v4(),
                        target: peer,
                        label,
                        folder: local.path,
                        name: step.name.clone(),
                        destination: None,
                        mapped_destination: None,
                        batch: None,
                        state: State::Interrupted,
                        payload: Payload::Download {
                            source: step.remote_source.clone(),
                            size: step.size,
                            modified: step.modified,
                        },
                    }))
                }
            })
            .await?;
            if let Some(item) = task {
                self.tasks.push(item)
            }
        }

        Ok(true)
    }
}

impl<T: Binding + Send + 'static> Entry<T> {
    pub async fn send(
        &self,
        viewer: &mut FileTransferViewer,
        recovering: bool,
        control: &Operation,
    ) -> Result<TransferOutcome> {
        let entry = self;

        match &entry.payload {
            Payload::Upload { .. } => {
                let saved = entry.clone();
                let source = tokio::task::spawn_blocking(move || saved.source())
                    .await
                    .map_err(|_| DeskError::invalid("无法校验本机文件"))??;
                let file = tokio::fs::File::from_std(source.file.try_clone()?);
                let destination = entry
                    .destination
                    .clone()
                    .ok_or_else(|| DeskError::invalid("接收目录未确认"))?;
                viewer
                    .upload_task(
                        file,
                        source.name,
                        destination,
                        entry.id,
                        recovering && viewer.supports_resume(),
                        |done, total| control.progress(done, total),
                    )
                    .await
            }
            Payload::Download {
                source,
                size,
                modified,
            } => {
                let mut task = DownloadTask::persistent(
                    entry.folder()?,
                    entry.name.clone(),
                    entry.id,
                    *size,
                    *modified,
                )?;
                let result = viewer
                    .download_task(source.clone(), &mut task, |done, total| {
                        control.progress(done, total)
                    })
                    .await?;
                if matches!(result, TransferOutcome::Cancelled) {
                    task.discard()?;
                }
                Ok(result)
            }
        }
    }
    pub fn discard_partial(&self) -> Result<()> {
        if let Payload::Download { size, modified, .. } = self.payload
            && self.state == State::Interrupted
        {
            DownloadTask::persistent(self.folder()?, self.name.clone(), self.id, size, modified)?
                .discard()?;
        }
        Ok(())
    }
}
