//! Each tick first drains the asynchronous encoder even when the remote
//! window is full. Only an available credit and a due slot trigger capture.
use super::*;
use crate::capture_policy::Progress;

pub(super) enum Sample {
    Idle,
    Picture { changed: bool },
    LostHdr,
}

impl Stream {
    pub(super) fn poll(&mut self, frames: &mut Vec<EncodedFrame>, hardware: &mut bool) -> Result<bool> {
        let Encoder::Hardware(driver) = &mut self.encoder else { return Ok(true) };
        if let Err(error) = driver.encoder.poll(frames) {
            frames.clear();
            *hardware = false;
            self.use_software(&error)?;
            return Ok(true);
        }
        if let Some(elapsed) = driver.encoder.take_encode_elapsed() {
            self.sink.record_encode_time(elapsed);
        }
        self.deliver(frames, hardware)
    }

    fn deliver(&mut self, frames: &mut Vec<EncodedFrame>, hardware: &mut bool) -> Result<bool> {
        match self.output(frames) {
            FrameSubmission::Queued => Ok(true),
            FrameSubmission::Closed => Ok(false),
            FrameSubmission::Dropped => {
                self.request_key_frame(true, hardware)?;
                Ok(true)
            }
        }
    }

    pub(super) fn refine(&mut self) -> Sample {
        let idle = self.sink.outstanding() == 0
            && match &self.encoder {
                Encoder::Hardware(hw) => hw.encoder.pending() == 0,
                Encoder::Software(sw) => sw.pending() == 0,
            };
        if self.picture.has_picture && self.refinement.poll_due(Instant::now(), idle) { Sample::Picture { changed: false } } else { Sample::Idle }
    }

    pub(super) fn sample(
        &mut self,
        slot: Instant,
        screen: &mut ScreenCapture,
        subscription: &mut Option<CaptureSubscription>,
        independent: bool,
        assist: Option<&AssistScope>,
    ) -> Result<Sample> {
        // A cursor mode change can reopen a GDI source on a new DXGI device.
        // D3D11 CopyResource requires both textures to be on the same device.
        let direct_gpu_input = matches!(&self.encoder, Encoder::Hardware(driver) if screen.gpu_device() == Some(&driver.device));
        let pq = self.main10_pq();
        let multiple = assist.is_none() && subscription.as_ref().is_some_and(|sub| Arc::strong_count(&sub.surface) > 1);
        let shared_gpu = multiple
            && subscription.as_ref().is_some_and(|sub| {
                sub.accepts_device(
                    independent
                        && direct_gpu_input
                        && !self.picture.gpu_unavailable
                        && !crate::win::unattended::active()
                        && std::env::var_os("QUIETDESK_DISABLE_GPU_SHARING").is_none(),
                )
            });
        if multiple && !shared_gpu {
            if self.picture.gpu_picture {
                self.refinement.reset();
            }
            self.picture.clear_device();
            screen.disable_gpu_capture()?;
        } else {
            self.picture.prepare(screen, pq, direct_gpu_input)?;
        }
        let mut wait_ms = if self.fresh || self.flush > 0 || screen.is_plain_gdi() || assist.is_some() {
            0
        } else {
            self.limit_encoder_wait(self.cadence.frame_wait()).min(self.refinement.next_wait(Instant::now()).unwrap_or(Duration::MAX)).as_millis() as u32
        };
        let stats = self.stats.as_mut().ok_or_else(stopped)?;
        let mut waited = Duration::ZERO;
        let start = Instant::now();
        let captured = match (assist, subscription.as_mut()) {
            (Some(scope), _) => {
                scope.perform(SessionPermission::VIEW, || screen.grab_timed(0, &mut waited)).ok_or_else(stopped)?.map(|changed| (None, changed))
            }
            (None, Some(sub)) if multiple => {
                // Never wait for a desktop update under the shared capture lock.
                wait_ms = 0;
                sub.sample_shared(
                    screen,
                    &mut waited,
                    Duration::from_secs_f64(1.0 / self.settings.frames_per_second as f64),
                    shared_gpu,
                    self.fresh || !self.picture.has_picture,
                )
            }
            (None, sub) => {
                let refresh = sub.is_some_and(|sub| {
                    *sub.surface.latest.lock().unwrap() = CaptureLatest::default();
                    sub.imports.clear();
                    sub.seen.take().is_some()
                });
                if refresh {
                    wait_ms = 0;
                    screen.refresh_local_picture(&mut waited)
                } else {
                    screen.grab_timed(wait_ms, &mut waited)
                }
                .map(|changed| (None, changed))
            }
        };
        stats.captured(screen.backend(), start.elapsed(), waited, matches!(captured, Ok((_, true))));
        stats.desktop_updates(screen.accumulated_frames());
        let (shared, mut changed) = captured?;
        if wait_ms == 0 {
            self.cadence.take_slot(slot);
        } else {
            let timeout = screen.acquisition_timed_out();
            if timeout {
                stats.timed_out(Duration::from_millis(u64::from(wait_ms)), waited);
            }
            if changed {
                // Use the acquisition time, excluding texture readback and conversion.
                self.cadence.take_slot(start + waited);
            } else if !timeout {
                self.cadence.defer_retry(Instant::now());
            }
        }
        let start = Instant::now();
        let size = (screen.width(), screen.height());
        if let Some(CapturedPixels::Cpu { bgra, scrgb }) = shared.as_deref() {
            let sub = subscription.as_mut().ok_or_else(stopped)?;
            let pointer = if independent {
                None
            } else {
                let (pointer, moved) = sub.cursor.sample(screen.display.bounds);
                changed |= moved;
                pointer
            };
            if !changed && !self.fresh && self.picture.has_picture {
                return Ok(self.refine());
            }
            if pointer.is_some() {
                sub.pixels.clone_from(bgra);
            }
            if pq {
                if scrgb.is_empty() {
                    return Ok(Sample::LostHdr);
                }
                self.picture.convert_main10(&mut sub.pixels, scrgb, size, pointer);
            } else if pointer.is_some() {
                self.picture.convert_pixels(&mut sub.pixels, size, pointer);
            } else {
                self.picture.gpu_picture = false;
                self.picture.cpu.convert(bgra, size.0 * 4, &mut self.picture.nv12);
                self.picture.has_picture = true;
            }
        } else {
            if !screen.has_frame() {
                self.refinement.reset();
                return Ok(Sample::Idle);
            }
            if !changed && !self.fresh && self.picture.has_picture {
                return Ok(self.refine());
            }
            if !self.picture.convert_on_device(screen, direct_gpu_input)? {
                let pointer = screen.pointer();
                if pq {
                    if screen.scrgb.is_empty() {
                        return Ok(Sample::LostHdr);
                    }
                    self.picture.convert_main10(&mut screen.frame, &screen.scrgb, size, pointer.as_ref());
                } else {
                    self.picture.convert_pixels(&mut screen.frame, size, pointer.as_ref());
                }
            }
        }
        stats.convert.record(start.elapsed());
        self.refinement.note_change(Instant::now());
        Ok(Sample::Picture { changed })
    }

    pub(super) fn submit(&mut self, sample: Sample, frames: &mut Vec<EncodedFrame>, hardware: &mut bool) -> Result<bool> {
        let (converted, changed) = match sample {
            Sample::LostHdr => {
                self.use_software(&DeskError::platform("桌面采集回退为 SDR"))?;
                return Ok(true);
            }
            Sample::Idle if self.flush == 0 => return Ok(true),
            Sample::Idle => (false, false),
            Sample::Picture { changed } => (true, changed),
        };
        let stats = self.stats.as_mut().ok_or_else(stopped)?;
        let start = Instant::now();
        let Encoder::Software(software) = &mut self.encoder else {
            if let Encoder::Hardware(driver) = &mut self.encoder {
                match driver.submit(&self.picture) {
                    Ok(true) => {
                        stats.encoded(start.elapsed(), !changed, self.picture.gpu_picture);
                        self.fed += 1;
                        return self.poll(frames, hardware);
                    }
                    Ok(false) => {}
                    Err(error) => {
                        *hardware = false;
                        self.use_software(&error)?;
                    }
                }
            }
            return Ok(true);
        };
        software.encode(&self.picture.nv12, frames)?;
        let elapsed = start.elapsed();
        stats.encoded(elapsed, !changed, false);
        self.sink.record_encode_time(elapsed);
        self.fed += 1;
        self.flush = if converted { software.pending() } else { self.flush - 1 };
        let produced = !frames.is_empty();
        if !self.deliver(frames, hardware)? {
            return Ok(false);
        }
        match self.progress.submitted(produced && !self.fresh, self.refused_key_frames) {
            Progress::Continue => {}
            Progress::Restart => {
                log::warn!("no usable software video output, restarting H.264");
                if let Encoder::Software(software) = &mut self.encoder {
                    software.restart()?;
                }
                self.restart_from_key_frame(false)?;
            }
            Progress::Stop => return Err(DeskError::platform("软件编码器重启后仍无可用画面")),
        }
        Ok(true)
    }
}
