use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::messages::VideoCodec;
use quietdesk_core::video::VideoPacket;
use std::ffi::{c_char, c_void};
use std::fs::{File, OpenOptions};
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::ptr::NonNull;
use std::time::{Duration, Instant};
use uuid::Uuid;

const MP4: i32 = 0;
const SYNC_FRAME: u32 = 1;
const SEGMENT_INTERVAL: Duration = Duration::from_secs(30);
const NAL_START: &[u8] = &[0, 0, 0, 1];

#[repr(C)]
struct BufferInfo {
    offset: i32,
    size: i32,
    presentation_time_us: i64,
    flags: u32,
}

#[link(name = "mediandk")]
unsafe extern "C" {
    fn AMediaMuxer_new(fd: i32, format: i32) -> *mut c_void;
    fn AMediaMuxer_delete(muxer: *mut c_void) -> i32;
    fn AMediaMuxer_addTrack(muxer: *mut c_void, format: *const c_void) -> isize;
    fn AMediaMuxer_start(muxer: *mut c_void) -> i32;
    fn AMediaMuxer_stop(muxer: *mut c_void) -> i32;
    fn AMediaMuxer_writeSampleData(
        muxer: *mut c_void,
        track: usize,
        data: *const u8,
        info: *const BufferInfo,
    ) -> i32;
    fn AMediaFormat_new() -> *mut c_void;
    fn AMediaFormat_delete(format: *mut c_void) -> i32;
    fn AMediaFormat_setString(format: *mut c_void, name: *const c_char, value: *const c_char);
    fn AMediaFormat_setInt32(format: *mut c_void, name: *const c_char, value: i32);
    fn AMediaFormat_setBuffer(
        format: *mut c_void,
        name: *const c_char,
        data: *const c_void,
        size: usize,
    );
}

struct Muxer(NonNull<c_void>);

// ViewerSession moves between runtime workers and calls the muxer serially.
unsafe impl Send for Muxer {}

impl Drop for Muxer {
    fn drop(&mut self) {
        unsafe {
            AMediaMuxer_delete(self.0.as_ptr());
        }
    }
}

struct Segment {
    muxer: Muxer,
    track: usize,
    file: File,
    path: PathBuf,
    size: (i64, i64),
    sps: Vec<u8>,
    pps: Vec<u8>,
    first: Instant,
    last_timestamp: i64,
    last_sequence: u32,
}

impl Segment {
    fn open(
        directory: &Path,
        packet: &VideoPacket,
        size: (i64, i64),
        now: Instant,
    ) -> Result<Self> {
        let local_file_error =
            |error| DeskError::platform(format!("无法创建本机录制文件：{error}"));
        std::fs::create_dir_all(directory).map_err(local_file_error)?;
        let path = directory.join(format!("QuietDesk-{}.part", Uuid::new_v4()));
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .map_err(local_file_error)?;
        let result = Self::initialize(&file, packet, size);
        match result {
            Ok((muxer, track)) => Ok(Self {
                muxer,
                track,
                file,
                path,
                size,
                sps: packet.sps.clone(),
                pps: packet.pps.clone(),
                first: now,
                last_timestamp: -1,
                last_sequence: packet.sequence.wrapping_sub(1),
            }),
            Err(error) => {
                let _ = std::fs::remove_file(&path);
                Err(error)
            }
        }
    }

    fn initialize(file: &File, packet: &VideoPacket, size: (i64, i64)) -> Result<(Muxer, usize)> {
        let unavailable = || DeskError::platform("Android MP4 封装初始化失败");
        let raw = unsafe { AMediaMuxer_new(file.as_raw_fd(), MP4) };
        let muxer = Muxer(NonNull::new(raw).ok_or_else(unavailable)?);
        let format = NonNull::new(unsafe { AMediaFormat_new() }).ok_or_else(unavailable)?;
        let sps = [NAL_START, &packet.sps].concat();
        let pps = [NAL_START, &packet.pps].concat();
        let track = unsafe {
            let format = format.as_ptr();
            AMediaFormat_setString(format, c"mime".as_ptr(), c"video/avc".as_ptr());
            AMediaFormat_setInt32(format, c"width".as_ptr(), size.0 as i32);
            AMediaFormat_setInt32(format, c"height".as_ptr(), size.1 as i32);
            AMediaFormat_setBuffer(format, c"csd-0".as_ptr(), sps.as_ptr().cast(), sps.len());
            AMediaFormat_setBuffer(format, c"csd-1".as_ptr(), pps.as_ptr().cast(), pps.len());
            let track = AMediaMuxer_addTrack(raw, format);
            AMediaFormat_delete(format);
            track
        };
        if track < 0 || unsafe { AMediaMuxer_start(raw) } != 0 {
            return Err(unavailable());
        }
        Ok((muxer, track as usize))
    }

    fn requires_split(&self, packet: &VideoPacket, size: (i64, i64), now: Instant) -> bool {
        self.size != size
            || self.last_sequence.wrapping_add(1) != packet.sequence
            || packet.is_key_frame()
                && (self.sps != packet.sps
                    || self.pps != packet.pps
                    || now.duration_since(self.first) >= SEGMENT_INTERVAL)
    }

    fn write(&mut self, packet: &VideoPacket, now: Instant) -> Result<()> {
        let data = packet.annex_b()?;
        let configuration = if packet.is_key_frame() {
            8 + packet.sps.len() + packet.pps.len()
        } else {
            0
        };
        let sample = &data[configuration..];
        let timestamp =
            (now.duration_since(self.first).as_micros() as i64).max(self.last_timestamp + 1);
        let info = BufferInfo {
            offset: 0,
            size: sample.len() as i32,
            presentation_time_us: timestamp,
            flags: if packet.is_key_frame() { SYNC_FRAME } else { 0 },
        };
        if unsafe {
            AMediaMuxer_writeSampleData(self.muxer.0.as_ptr(), self.track, sample.as_ptr(), &info)
        } != 0
        {
            return Err(DeskError::platform("Android 无法写入录制文件"));
        }
        self.last_timestamp = timestamp;
        self.last_sequence = packet.sequence;
        Ok(())
    }

    fn finish(self) -> Result<Option<PathBuf>> {
        let stopped = unsafe { AMediaMuxer_stop(self.muxer.0.as_ptr()) } == 0;
        if stopped && self.last_timestamp <= 0 {
            let _ = std::fs::remove_file(&self.path);
            return Ok(None);
        }
        if stopped && self.file.sync_all().is_ok() {
            let completed = self.path.with_extension("mp4");
            if std::fs::rename(&self.path, &completed).is_ok() {
                return Ok(Some(completed));
            }
        }
        let _ = std::fs::remove_file(&self.path);
        Err(DeskError::platform("本段录制未能封装"))
    }
}

#[derive(Default)]
pub struct VideoRecorder {
    segment: Option<Segment>,
    completed: Vec<PathBuf>,
}

impl VideoRecorder {
    pub fn write(
        &mut self,
        directory: &Path,
        packet: &VideoPacket,
        size: (i64, i64),
        new_stream: bool,
    ) -> Result<bool> {
        if packet.codec != VideoCodec::H264 {
            return Err(DeskError::platform(
                "本机录制支持 H.264 视频，当前编码无法保存",
            ));
        }
        let now = Instant::now();
        if self
            .segment
            .as_ref()
            .is_some_and(|segment| new_stream || segment.requires_split(packet, size, now))
        {
            self.finish_segment()?;
        }
        if self.segment.is_none() && packet.is_key_frame() && !packet.pps.is_empty() {
            self.segment = Some(Segment::open(directory, packet, size, now)?);
        }
        if let Some(segment) = &mut self.segment {
            segment.write(packet, now)?;
            return Ok(true);
        }
        Ok(false)
    }

    fn finish_segment(&mut self) -> Result<()> {
        if let Some(segment) = self.segment.take()
            && let Some(path) = segment.finish()?
        {
            self.completed.push(path);
        }
        Ok(())
    }

    pub fn finish(&mut self) -> (Vec<PathBuf>, Option<String>) {
        let error = self.finish_segment().err().map(|error| error.to_string());
        (std::mem::take(&mut self.completed), error)
    }
}

impl Drop for VideoRecorder {
    fn drop(&mut self) {
        let _ = self.finish_segment();
    }
}
