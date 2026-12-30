use crate::audio::AudioPacket;
use crate::error::{DeskError, Result};
use crate::messages::VideoStreamState;
use crate::recording_consent::RecordingTicket;
use crate::video::VideoPacket;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Instant;
use tokio::sync::mpsc;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RecordingStatus {
    Requested { ticket: RecordingTicket, remote_audio: bool },
    Waiting,
    Denied,
    Approved,
    Writing { remote_audio: bool },
    Stopped,
    Saved { files: Vec<PathBuf>, remote_audio: bool },
    Failed { files: Vec<PathBuf>, error: String },
}

pub struct RecordingTrack {
    pub path: PathBuf,
    pub remote_audio: bool,
    pub ticket: RecordingTicket,
}

pub enum RecordingSample {
    Video { time: Instant, format: VideoStreamState, packet: VideoPacket, opening: bool },
    Audio { time: Instant, packet: AudioPacket },
}

pub struct RecordingWriter {
    ticket: RecordingTicket,
    current: Arc<Mutex<Option<RecordingTicket>>>,
    queue: Option<mpsc::Sender<(RecordingTicket, RecordingSample)>>,
    pub(crate) notices: mpsc::UnboundedReceiver<RecordingStatus>,
}

pub struct RecordingWorker {
    current: Arc<Mutex<Option<RecordingTicket>>>,
    queue: mpsc::Receiver<(RecordingTicket, RecordingSample)>,
    pub notices: mpsc::UnboundedSender<RecordingStatus>,
}

impl RecordingWriter {
    pub fn channel(ticket: RecordingTicket) -> (Self, RecordingWorker) {
        let (send, queue) = mpsc::channel(8);
        let (notice, notices) = mpsc::unbounded_channel();
        let current = Arc::new(Mutex::new(Some(ticket)));
        (Self { ticket, current: current.clone(), queue: Some(send), notices }, RecordingWorker { current, queue, notices: notice })
    }

    pub(crate) fn submit(&self, sample: RecordingSample) -> Result<()> {
        self.queue.as_ref().ok_or_else(|| DeskError::platform("录制已经停止"))?.try_send((self.ticket, sample)).map_err(|error| match error {
            mpsc::error::TrySendError::Full(_) => DeskError::platform("录制写入跟不上，已停止录制"),
            mpsc::error::TrySendError::Closed(_) => DeskError::platform("录制写入已停止"),
        })
    }

    pub(crate) fn stop(&mut self) {
        self.current.lock().unwrap().take();
        self.queue.take();
    }
}

impl Drop for RecordingWriter {
    fn drop(&mut self) {
        self.stop();
    }
}

impl Iterator for RecordingWorker {
    type Item = RecordingSample;

    fn next(&mut self) -> Option<Self::Item> {
        let (ticket, sample) = self.queue.blocking_recv()?;
        // Claim one sample before I/O. Withdrawal can retire the queue while this claim finishes.
        (*self.current.lock().unwrap() == Some(ticket)).then_some(sample)
    }
}
