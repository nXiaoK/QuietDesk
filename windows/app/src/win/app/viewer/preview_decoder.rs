//! Private test adapter around the real decoder thread and publication queue.
//! There is no player or network connection behind this test sink.
use super::*;
use std::thread::{self, JoinHandle};
use std::time::Duration;
use tokio::runtime::Runtime;
use tokio::time::timeout;

struct Sink(mpsc::UnboundedSender<MediaStreamId>, bool);

impl ViewerSink for Sink {
    fn accepts_gpu_frames(&self) -> bool {
        self.1
    }

    fn event(&self, event: ViewerEvent) {
        if let ViewerEvent::MediaCommitted(stream) = event {
            self.0.send(stream).unwrap();
        }
    }

    fn frame_ready(&self, _: Option<MediaStreamId>) {}
    fn retry(&self, _: RetryStatus) {
        panic!("unexpected reconnect")
    }
}

pub(in crate::win) struct PreviewDecoder {
    packets: Arc<DecodeQueue>,
    decoded: mpsc::UnboundedReceiver<DecodeReceipt>,
    published: mpsc::UnboundedReceiver<MediaStreamId>,
    worker: Option<JoinHandle<Result<()>>>,
}

impl PreviewDecoder {
    pub(in crate::win) fn new(runtime: &Runtime, visible: Arc<Mutex<Frame>>, prefer_gpu: bool) -> Self {
        let packets = Arc::new(DecodeQueue::new(window::MAX_BUFFERED_BYTES));
        let (ack, decoded) = mpsc::unbounded_channel();
        let (notify, published) = mpsc::unbounded_channel();
        let (ready, started) = oneshot::channel();
        let queue = packets.clone();
        let worker = thread::spawn(move || decoder::run(&queue, ack, visible, Arc::new(Sink(notify, prefer_gpu)), ready));
        let decoder = Self { packets, decoded, published, worker: Some(worker) };
        runtime.block_on(async { timeout(Duration::from_secs(15), started).await.unwrap().unwrap() });
        decoder
    }

    pub(in crate::win) fn decode(&mut self, runtime: &Runtime, packet: VideoPacket, stream: MediaStreamId) -> DecodeReceipt {
        let receipt = DecodeReceipt::Media(stream, packet.sequence);
        self.packets.receiving(Some(stream));
        self.packets.send(DecodeCommand::Packet { packet, receipt, first: true, display: None, queued: WallInstant::now(), depth: 0 }).unwrap();
        let received = runtime.block_on(async { timeout(Duration::from_secs(5), self.decoded.recv()).await.unwrap().unwrap() });
        assert_eq!(received, receipt);
        received
    }

    pub(in crate::win) fn commit(&mut self, runtime: &Runtime, stream: MediaStreamId) {
        self.packets.send(DecodeCommand::Commit(stream)).unwrap();
        let published = runtime.block_on(async { timeout(Duration::from_secs(5), self.published.recv()).await.unwrap().unwrap() });
        assert_eq!(published, stream);
    }

    pub(in crate::win) fn close(&mut self) {
        self.packets.close();
        self.worker.take().unwrap().join().unwrap().unwrap();
    }
}

impl Drop for PreviewDecoder {
    fn drop(&mut self) {
        self.packets.close();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}
