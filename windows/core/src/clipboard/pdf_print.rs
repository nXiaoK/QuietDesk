//! The PDF lane shares clipboard framing, with its own approval and in-memory
//! destination. It does not publish a file or a clipboard item.
use super::{
    CHUNK, Kind, Revision,
    transfer::{Begin, Entry, Receipt},
    validate_filename,
};
use crate::{
    error::{DeskError, Result},
    wire::{Message, MessageKind as M},
};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    sync::{Arc, Weak},
    time::Duration,
};
use tokio::{sync::oneshot, time::Instant};
use uuid::Uuid;

const MAX_BYTES: u64 = 64 * 1024 * 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Outcome {
    Submitted,
    Cancelled,
    Failed,
}

impl Outcome {
    pub fn status(self) -> &'static str {
        match self {
            Self::Submitted => "系统已将作业提交到打印队列 · 出纸状态未知",
            Self::Cancelled => "PDF 打印任务已取消",
            Self::Failed => "PDF 打印任务未完成 · 重试前请核对打印队列",
        }
    }
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "action", rename_all = "lowercase")]
enum Control {
    Offer {
        id: Uuid,
        #[serde(rename = "fromQueue")]
        from_queue: Option<bool>,
    },
    Outcome {
        id: Uuid,
        outcome: Outcome,
    },
}

pub enum Event {
    Offer { name: String, bytes: u64, active: Weak<()>, decision: oneshot::Sender<Decision> },
    Preview { name: String, pdf: Vec<u8>, active: Weak<()>, decision: oneshot::Sender<Decision> },
    Receiving { id: Uuid },
    Closed(Outcome),
}

// Approval is distinct from the final outcome.
pub enum Decision {
    Accept,
    End(Outcome),
}

type Reply = oneshot::Receiver<Decision>;

struct Job {
    id: Uuid,
    active: Arc<()>,
    deadline: Instant,
    stage: Stage,
}

enum Stage {
    Offered,
    Waiting(Begin, Reply),
    Receiving { begin: Begin, sequence: u64, pdf: Vec<u8> },
    Preview(Reply),
}

#[derive(Default)]
pub(crate) struct Receiver {
    job: Option<Job>,
    seen: HashSet<Uuid>,
}

#[derive(Default)]
pub(crate) struct Effects {
    pub messages: Vec<Message>,
    pub event: Option<Event>,
}

fn invalid() -> DeskError {
    DeskError::invalid("打印文档与已批准的 PDF 不符")
}

fn envelope(id: Uuid, message: Message) -> Message {
    let mut payload = Vec::with_capacity(17 + message.payload.len());
    payload.extend_from_slice(id.as_bytes());
    payload.push(message.kind as u8);
    payload.extend(message.payload);
    Message::new(M::PdfPrintFile, payload)
}

fn outcome(id: Uuid, outcome: Outcome) -> Message {
    Message::json(M::PdfPrintControl, &Control::Outcome { id, outcome }).expect("fixed PDF outcome")
}

fn receipt(id: Uuid, revision: Revision, sequence: u64) -> Message {
    envelope(id, Message::json(M::ClipboardReceipt, &Receipt::ok(revision, sequence)).expect("fixed PDF receipt"))
}

impl Receiver {
    pub fn deadline(&self) -> Option<Instant> {
        self.job.as_ref().map(|job| job.deadline)
    }

    pub async fn next(&mut self) -> Decision {
        let reply = match self.job.as_mut().map(|job| &mut job.stage) {
            Some(Stage::Waiting(_, reply) | Stage::Preview(reply)) => reply,
            _ => return std::future::pending().await,
        };
        reply.await.unwrap_or(Decision::End(Outcome::Cancelled))
    }

    pub fn close(&mut self, result: Outcome, report: bool) -> Effects {
        let Some(job) = self.job.take() else { return Effects::default() };
        Effects { messages: report.then(|| outcome(job.id, result)).into_iter().collect(), event: Some(Event::Closed(result)) }
    }

    pub fn cancel(&mut self, id: Uuid) -> Effects {
        if self.job.as_ref().is_some_and(|job| job.id == id) {
            return self.close(Outcome::Cancelled, true);
        }
        Effects::default()
    }

    pub fn decide(&mut self, decision: Decision) -> Effects {
        if let Decision::End(result) = decision {
            return self.close(result, true);
        }
        let Some(job) = self.job.as_mut() else { return Effects::default() };
        let Stage::Waiting(begin, _) = &job.stage else { return self.close(Outcome::Failed, true) };
        let message = receipt(job.id, begin.revision, 0);
        job.stage = Stage::Receiving { begin: begin.clone(), sequence: 0, pdf: Vec::new() };
        Effects { messages: vec![message], event: Some(Event::Receiving { id: job.id }) }
    }

    pub fn receive(&mut self, message: Message, allowed: bool, queue: bool) -> Effects {
        if message.kind == M::PdfPrintControl {
            if message.payload.len() > 256 {
                return Effects::default();
            }
            return match message.read_json::<Control>() {
                Ok(Control::Offer { id, from_queue }) => {
                    if self.seen.contains(&id) {
                        return Effects::default();
                    }
                    if self.seen.len() >= 1024 {
                        return Effects { messages: vec![outcome(id, Outcome::Cancelled)], event: None };
                    }
                    self.seen.insert(id);
                    if !allowed || (from_queue == Some(true) && !queue) || self.job.is_some() {
                        return Effects { messages: vec![outcome(id, Outcome::Cancelled)], event: None };
                    }
                    self.job = Some(Job { id, active: Arc::new(()), deadline: Instant::now() + Duration::from_secs(300), stage: Stage::Offered });
                    Effects::default()
                }
                Ok(Control::Outcome { id, outcome: result @ (Outcome::Cancelled | Outcome::Failed) }) if self.job.as_ref().is_some_and(|job| job.id == id) => {
                    self.close(result, false)
                }
                _ => Effects::default(),
            };
        }

        let Some(job) = self.job.as_mut() else { return Effects::default() };
        let bytes = &message.payload;
        if bytes.len() < 17 || bytes[..16] != *job.id.as_bytes() {
            return Effects::default();
        }
        if !allowed {
            return self.close(Outcome::Cancelled, true);
        }
        if bytes.len() > 17 + 32 + CHUNK {
            return self.close(Outcome::Failed, true);
        }
        let Some(kind) = M::from_number(bytes[16]) else { return self.close(Outcome::Failed, true) };
        match job.file(Message::new(kind, bytes[17..].to_vec())) {
            Ok(effects) => effects,
            Err(_) => self.close(Outcome::Failed, true),
        }
    }
}

impl Job {
    fn file(&mut self, message: Message) -> Result<Effects> {
        if message.kind == M::ClipboardCancel {
            let reply: Receipt = message.read_json()?;
            if matches!(&self.stage, Stage::Waiting(begin, _) | Stage::Receiving { begin, .. } if begin.revision == reply.revision) {
                return Err(invalid());
            }
            return Ok(Effects::default());
        }
        match (&mut self.stage, message.kind) {
            (Stage::Offered, M::ClipboardBegin) => {
                let begin: Begin = message.read_json()?;
                begin.validate_stop_and_wait()?;
                let name = begin
                    .names
                    .as_deref()
                    .and_then(|names| match names {
                        [name] if name.len() <= 120 && name.to_ascii_lowercase().ends_with(".pdf") => Some(name.clone()),
                        _ => None,
                    })
                    .ok_or_else(invalid)?;
                validate_filename(&name)?;
                if begin.kind != Kind::Files || begin.count != 1 || !(1..=MAX_BYTES).contains(&begin.bytes) || begin.pull_request_id.is_some() {
                    return Err(invalid());
                }
                let (decision, reply) = oneshot::channel();
                let event = Event::Offer { name, bytes: begin.bytes, active: Arc::downgrade(&self.active), decision };
                self.stage = Stage::Waiting(begin, reply);
                Ok(Effects { event: Some(event), ..Effects::default() })
            }
            (Stage::Receiving { begin, sequence, .. }, M::ClipboardEntry) => {
                let entry: Entry = message.read_json()?;
                if *sequence != 0
                    || entry.sequence != 1
                    || entry.revision != begin.revision
                    || entry.directory
                    || entry.bytes != begin.bytes
                    || entry.path != begin.names.as_ref().unwrap()[0]
                {
                    return Err(invalid());
                }
                *sequence = entry.sequence;
                Ok(Effects { messages: vec![receipt(self.id, begin.revision, *sequence)], event: None })
            }
            (Stage::Receiving { begin, sequence, pdf }, M::ClipboardChunk) => {
                let (revision, next, data) = super::file_chunk_header(&message.payload)?;
                if data.is_empty()
                    || *sequence == 0
                    || sequence.checked_add(1) != Some(next)
                    || revision != begin.revision
                    || (pdf.len() + data.len()) as u64 > begin.bytes
                {
                    return Err(invalid());
                }
                pdf.extend_from_slice(data);
                *sequence = next;
                Ok(Effects { messages: vec![receipt(self.id, revision, next)], event: None })
            }
            (Stage::Receiving { begin, sequence, pdf }, M::ClipboardEnd) => {
                let end: Receipt = message.read_json()?;
                if sequence.checked_add(1) != Some(end.sequence)
                    || end.revision != begin.revision
                    || end.reason.is_some()
                    || pdf.len() as u64 != begin.bytes
                    || !pdf.starts_with(b"%PDF-")
                {
                    return Err(invalid());
                }
                let (decision, reply) = oneshot::channel();
                let event =
                    Event::Preview { name: begin.names.as_ref().unwrap()[0].clone(), pdf: std::mem::take(pdf), active: Arc::downgrade(&self.active), decision };
                self.stage = Stage::Preview(reply);
                Ok(Effects { messages: vec![receipt(self.id, end.revision, end.sequence)], event: Some(event) })
            }
            _ => Err(invalid()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    #[ignore = "run via scripts/run-windows-pdf-print-checks.sh with the Mac loopback fixture"]
    async fn mac_ipp_job_receives_one_approval_and_releases_on_cancel() {
        let path = std::env::var_os("QUIETDESK_WINDOWS_PDF_FIXTURE").expect("Mac PDF fixture path");
        let data = std::fs::read(path).unwrap();
        let mut reader = data.as_slice();
        let offer = crate::wire::read_message(&mut reader).await.unwrap().unwrap();
        let begin = crate::wire::read_message(&mut reader).await.unwrap().unwrap();
        let Control::Offer { id, from_queue: Some(true) } = offer.read_json().unwrap() else { panic!("not an IPP job") };
        assert_eq!(begin.payload[16], M::ClipboardBegin as u8);
        let entry = crate::wire::read_message(&mut reader).await.unwrap().unwrap();
        assert_eq!(entry.payload[16], M::ClipboardEntry as u8);

        for (allowed, queue) in [(false, true), (true, false)] {
            let mut receive = Receiver::default();
            assert_eq!(receive.receive(offer.clone(), allowed, queue).messages[0].payload, outcome(id, Outcome::Cancelled).payload);
            assert!(receive.receive(offer.clone(), true, true).event.is_none());
            assert!(receive.job.is_none());
        }

        let mut receive = Receiver::default();
        assert!(receive.receive(offer.clone(), true, true).messages.is_empty());
        let result = receive.receive(begin.clone(), true, true);
        assert!(result.messages.is_empty());
        let Some(Event::Offer { name, bytes, active, decision }) = result.event else { panic!("no approval prompt") };
        assert_eq!(name, "Print Job.pdf");
        assert!(bytes > 0);
        assert!(matches!(receive.receive(entry.clone(), true, true).event, Some(Event::Closed(Outcome::Failed))));
        assert_eq!(active.strong_count(), 0);
        assert!(decision.is_closed());

        let mut receive = Receiver::default();
        receive.receive(offer.clone(), true, true);
        let Some(Event::Offer { decision, .. }) = receive.receive(begin.clone(), true, true).event else { panic!("no approval prompt") };
        decision.send(Decision::Accept).ok().unwrap();
        let decision = receive.next().await;
        let result = receive.decide(decision);
        assert!(matches!(result.event, Some(Event::Receiving { .. })));
        let revision: Begin = serde_json::from_slice(&begin.payload[17..]).unwrap();
        assert_eq!(result.messages[0].payload, receipt(id, revision.revision, 0).payload);
        assert!(receive.receive(entry, true, true).event.is_none());

        let mut expected_sequence = 2;
        let (active, decision) = loop {
            let message = crate::wire::read_message(&mut reader).await.unwrap().expect("Mac file end");
            let result = receive.receive(message, true, true);
            assert_eq!(result.messages[0].payload, receipt(id, revision.revision, expected_sequence).payload);
            expected_sequence += 1;
            if let Some(Event::Preview { name: preview_name, pdf, active, decision }) = result.event {
                assert_eq!(preview_name, name);
                assert_eq!(pdf.len() as u64, bytes);
                assert!(pdf.starts_with(b"%PDF-"));
                break (active, decision);
            }
            assert!(result.event.is_none());
        };
        assert!(reader.is_empty());
        assert!(matches!(receive.cancel(id).event, Some(Event::Closed(Outcome::Cancelled))));
        assert_eq!(active.strong_count(), 0);
        assert!(decision.is_closed());
        assert!(receive.receive(offer, true, true).event.is_none());
        assert!(receive.job.is_none());
    }
}
