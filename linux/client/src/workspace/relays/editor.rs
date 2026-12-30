use super::*;
use quietdesk_core::{
    error::{DeskError, Result as NativeResult},
    relay::{RelayNodeCertificate, probe_relay_certificate},
};
use quietdesk_desktop_native::local_relay::{Candidate, check_certificate, edit};
use std::io::Read;

async fn candidate(
    endpoint: RelayEndpoint,
    import: bool,
    en: bool,
) -> NativeResult<Option<Candidate>> {
    let invalid = || DeskError::invalid("Invalid certificate");
    let certificate = if import {
        let mut sources = files::picker::sources(None, en).await?;
        if sources.is_empty() {
            return Ok(None);
        }
        if sources.len() != 1 {
            return Err(invalid());
        }
        let source = sources.remove(0);
        quietdesk_desktop_native::transfer::disk(move || {
            let mut bytes = vec![];
            source
                .file
                .as_ref()
                .take(256 * 1024 + 1)
                .read_to_end(&mut bytes)?;
            RelayNodeCertificate::from_bytes(&bytes)
        })
        .await?
    } else {
        probe_relay_certificate(&endpoint).await?
    };
    check_certificate(certificate, &endpoint)
}

impl Relays {
    pub fn change_editor(&mut self, op: Operation, en: bool) -> Ui {
        if edit(
            &mut self.editor,
            &mut self.draft,
            op,
            en,
            |endpoint, import, tx| {
                tokio::task::spawn_local(async move {
                    let _ = tx.send(candidate(endpoint, import, en).await);
                })
            },
        )? {
            self.samples.clear();
            self.changed = true;
        }
        Ok(())
    }
}
