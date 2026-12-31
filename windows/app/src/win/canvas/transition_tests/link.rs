//! One authenticated loopback socket. Close the listener at acceptance so a
//! successful second picture cannot have come from an implicit reconnect.
use super::*;
use crate::win::app::PreviewDecoder;
use crate::win::codec::{H264Encoder, MediaFoundation};
use crate::win::util::Com;
use quietdesk_core::media::{Gate, HostFrame, HostMedia, HostMediaEvent, MediaControl, MediaFeedback, MediaFrame, ViewerMedia, ViewerMediaEvent};
use quietdesk_core::tls::{self, SecureStream};
use quietdesk_core::video::EncodedFrame;
use quietdesk_core::wire::{Message, MessageKind, read_message};
use tokio::io::AsyncWriteExt;
use tokio::net::TcpListener;
use tokio::runtime::Runtime;
use tokio::time::{Instant as Time, timeout};

pub(super) const WIDTH: usize = 320;
pub(super) const HEIGHT: usize = 192;

/// Synthetic one-frame Annex B clips. Each is baseline H.264, 320x192,
/// Y=32 or Y=208, U=V=128. No desktop pixels or encoder metadata.
pub(super) fn synthetic(luma: u8) -> EncodedFrame {
    let bytes = match luma {
        32 => &include_bytes!("synthetic-y32.h264")[..],
        208 => &include_bytes!("synthetic-y208.h264")[..],
        _ => panic!("unknown synthetic chart"),
    };
    let frame = quietdesk_core::video::FrameAssembler::default().assemble(bytes).unwrap().unwrap();
    assert!(frame.is_key_frame());
    frame
}

pub(super) fn encode(luma: u8) -> EncodedFrame {
    std::thread::spawn(move || {
        let _com = Com::enter();
        let _platform = MediaFoundation::start().unwrap();
        let mut encoder = H264Encoder::new(WIDTH as u32, HEIGHT as u32, StreamSettings::new(1280, 30, 3)).unwrap();
        let mut nv12 = vec![128; WIDTH * HEIGHT * 3 / 2];
        nv12[..WIDTH * HEIGHT].fill(luma);
        let mut frames = vec![];
        for _ in 0..32 {
            encoder.encode(&nv12, &mut frames).unwrap();
            if let Some(keyframe) = frames.drain(..).find(EncodedFrame::is_key_frame) {
                return keyframe;
            }
        }
        panic!("Media Foundation did not produce an IDR")
    })
    .join()
    .unwrap()
}

pub(super) struct Link {
    host: SecureStream,
    viewer: SecureStream,
    runtime: Runtime,
    sender: HostMedia,
    receiver: ViewerMedia,
    decoder: Option<PreviewDecoder>,
    published: Option<MediaStreamId>,
}

impl Link {
    pub(super) fn connect() -> Self {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let (host, viewer) = runtime.block_on(async {
            timeout(Duration::from_secs(10), async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let port = listener.local_addr().unwrap().port();
                let key = PairingKey::generate().unwrap();
                let acceptor = tls::Acceptor::new(&key).unwrap();
                let (host, viewer) = tokio::join!(async { acceptor.accept(listener.accept().await.unwrap().0).await }, tls::connect("127.0.0.1", port, &key));
                drop(listener);
                (host.unwrap(), viewer.unwrap())
            })
            .await
            .unwrap()
        });
        Self { host, viewer, runtime, sender: HostMedia::default(), receiver: ViewerMedia::default(), decoder: None, published: None }
    }

    pub(super) fn transfer(&mut self, to_host: bool, message: Message) -> Message {
        let (from, to) = if to_host { (&mut self.viewer, &mut self.host) } else { (&mut self.host, &mut self.viewer) };
        self.runtime.block_on(async {
            timeout(Duration::from_secs(5), async {
                let bytes = message.framed().unwrap();
                let (sent, read) = tokio::join!(from.write_all(&bytes), read_message(to));
                sent.unwrap();
                let incoming = read.unwrap().unwrap();
                assert_eq!(incoming.kind, message.kind);
                incoming
            })
            .await
            .unwrap()
        })
    }

    pub(super) fn prepare(&mut self, visible: Arc<Mutex<Frame>>, recovery: Option<MediaControl>, prefer_gpu: bool) -> MediaStreamId {
        assert!(self.decoder.is_none() && self.published.is_none());
        self.decoder = Some(PreviewDecoder::new(&self.runtime, visible, prefer_gpu));
        match recovery {
            None => self.exchange(true, ViewerMedia::request().message().unwrap()),
            Some(offer) => self.exchange(false, offer.message().unwrap()),
        }
        self.sender.preparing().unwrap()
    }

    pub(super) fn opening(&mut self, frame: EncodedFrame) -> (Message, MediaFrameHeader) {
        let ready = self.sender.prepared().unwrap();
        self.exchange(false, ready.message().unwrap());
        assert_eq!(self.sender.gate(), Gate::One);
        let HostFrame::Media(message) = self.sender.frame(1, frame).unwrap() else { panic!("not negotiated") };
        let header = MediaFrame::decode(&message.payload).unwrap().header;
        (message, header)
    }

    pub(super) fn deliver(&mut self, message: Message) -> MediaFrameHeader {
        let incoming = self.transfer(false, message);
        let header = MediaFrame::decode(&incoming.payload).unwrap().header;
        let mut decoded = None;
        for event in self.receiver.frame(&incoming.payload, Time::now()).unwrap() {
            match event {
                ViewerMediaEvent::Video(packet, id, true) => {
                    assert_eq!(id, header.stream);
                    decoded = Some(self.decoder.as_mut().unwrap().decode(&self.runtime, packet, id));
                }
                ViewerMediaEvent::Send(reply) => self.exchange(true, reply),
                _ => panic!("unexpected opening event"),
            }
        }
        for event in self.receiver.decoded(decoded.unwrap()).unwrap() {
            let ViewerMediaEvent::Send(reply) = event else { panic!("unexpected decode response") };
            self.exchange(true, reply);
        }
        assert_eq!(self.sender.gate(), Gate::Open);
        assert_eq!(self.receiver.active(), Some(header.stream));
        assert_eq!(self.published, Some(header.stream));
        header
    }

    pub(super) fn retire(&mut self) {
        self.decoder.take().unwrap().close();
        self.published = None;
    }

    pub(super) fn switch(&mut self) -> MediaControl {
        self.retire();
        let (_, mut offers) = self.sender.interrupted();
        assert_eq!(offers.len(), 1);
        offers.remove(0)
    }

    fn exchange(&mut self, to_host: bool, message: Message) {
        let mut pending = VecDeque::from([(to_host, message)]);
        while let Some((to_host, message)) = pending.pop_front() {
            let incoming = self.transfer(to_host, message);
            if to_host {
                if incoming.kind == MessageKind::MediaFeedback {
                    let (_, replies) = self.sender.feedback(&MediaFeedback::decode(&incoming.payload).unwrap());
                    assert!(replies.is_empty());
                    continue;
                }
                let control = MediaControl::read(&incoming).unwrap();
                for event in self.sender.control(&control, false).unwrap() {
                    if let HostMediaEvent::Send(reply) = event {
                        pending.push_back((false, reply.message().unwrap()));
                    }
                }
            } else {
                let control = MediaControl::read(&incoming).unwrap();
                for event in self.receiver.control(&control, Time::now()).unwrap() {
                    match event {
                        ViewerMediaEvent::Send(reply) => pending.push_back((true, reply)),
                        ViewerMediaEvent::Committed(id) => {
                            assert!(self.published.is_none());
                            self.decoder.as_mut().unwrap().commit(&self.runtime, id);
                            self.published = Some(id);
                        }
                        _ => panic!("unexpected control event"),
                    }
                }
            }
        }
    }
}
