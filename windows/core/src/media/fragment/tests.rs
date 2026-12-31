use super::*;
use crate::media::FeedbackKind;
use crate::video::{EncodedFrame, VideoPacket};
use tokio::time::Instant;
use uuid::Uuid;

fn stream() -> MediaStreamId {
    MediaStreamId { session_id: Uuid::parse_str("12345678-1234-4000-8000-010203040506").unwrap(), transport_epoch: 0x01020304, codec_epoch: 0x05060708 }
}

fn frame(id: u64, bytes: usize) -> MediaFrame {
    let idr = id == 1;
    let mut avcc = (bytes as u32).to_be_bytes().to_vec();
    avcc.push(if idr { 0x65 } else { 0x41 });
    avcc.extend((1..bytes).map(|i| i as u8));
    let packet = VideoPacket::h264(
        0x11223343 + id as u32,
        EncodedFrame {
            codec: crate::messages::VideoCodec::H264,
            vps: vec![],
            sps: if idr { vec![0x67, 0x64] } else { vec![] },
            pps: if idr { vec![0x68] } else { vec![] },
            avcc,
        },
    );
    MediaFrame::new(stream(), id, packet).unwrap()
}

fn originals(c: &mut RepairCache, f: &MediaFrame, now: Instant) -> Vec<OutgoingFragment> {
    let parts = c.insert(f, now, now + Duration::from_secs(2)).unwrap();
    for p in &parts {
        c.submitted(p.header(), p.index(), now);
    }
    parts
}

#[test]
fn swift_records_match_both_directions_and_reordered_parts_make_one_frame() {
    // QuietDeskCore MediaFragment.fragment and MediaFeedback.encode produced these records.
    let records = [&include_bytes!("vectors/fragment-0.bin")[..], &include_bytes!("vectors/fragment-1.bin")[..]];
    let nack = include_bytes!("vectors/nack.bin");
    let parsed = MediaFeedback::decode(nack).unwrap();
    assert_eq!(parsed.missing_ranges(), [FragmentRange { first: 0, count: 1 }, FragmentRange { first: 4, count: 2 }]);
    assert_eq!(parsed.message().payload, nack);
    let mut rx = Receiver::new(stream());
    let now = Instant::now();
    let source = frame(1, 2048);
    let parts = originals(&mut RepairCache::new(stream()), &source, now);
    assert_eq!(parts.iter().map(OutgoingFragment::record).collect::<Vec<_>>(), records);
    assert!(rx.push(records[1], now).unwrap().is_empty());
    assert!(rx.push(records[1], now).unwrap().is_empty());
    assert!(
        matches!(&rx.push(records[0],now).unwrap()[..], [ReceiveEvent::Feedback(f),ReceiveEvent::Frame(actual)] if f.kind == FeedbackKind::Reassembled && *actual == source)
    );
    assert!(rx.decoded(source.header, now).is_empty());
    assert!(rx.poll(now + Duration::from_millis(19)).is_empty());
    assert!(matches!(&rx.poll(now+Duration::from_millis(20))[..],[ReceiveEvent::Feedback(f)] if f.kind == FeedbackKind::Decoded && f.header == source.header));
}

#[test]
fn recovery_waits_for_new_data_but_neither_duplicates_nor_unusable_parity_extend_it() {
    let now = Instant::now();
    let ms = Duration::from_millis;
    let parts = originals(&mut RepairCache::new(stream()), &frame(1, PAYLOAD * 10 - 100), now);
    assert_eq!(parts.len(), 10);
    let mut rx = Receiver::new(stream());
    assert!(!rx.recovery_stalled(now, now + ms(449), ms(0)));
    assert!(rx.recovery_stalled(now, now + ms(450), ms(0)));
    assert!(!rx.recovery_stalled(now, now + ms(1149), ms(250)));
    assert!(rx.recovery_stalled(now, now + ms(1150), ms(250)));
    rx.push(&parts[0].record(), now + ms(25)).unwrap();
    rx.push(&parts[0].record(), now + ms(390)).unwrap();
    let shard = fec::plan(&parts, fec::Protection::Block { parity_per_block: 1 }).unwrap().remove(0).encode().remove(0).datagram();
    rx.parity(shard[0], &shard[1..], now + ms(395)).unwrap();
    assert!(!rx.recovery_stalled(now, now + ms(399), ms(40)));
    assert!(rx.recovery_stalled(now, now + ms(400), ms(40)));
    assert!(!rx.recovery_stalled(now, now + ms(400), ms(200)));
    rx.push(&parts[1].record(), now + ms(401)).unwrap();
    assert!(!rx.recovery_stalled(now, now + ms(600), ms(40)));
    assert!(rx.recovery_stalled(now, now + ms(601), ms(40)));
}

#[test]
fn nearly_complete_recovery_allows_an_extra_round_trip_and_never_cancels_decode() {
    let now = Instant::now();
    let ms = Duration::from_millis;
    let parts = originals(&mut RepairCache::new(stream()), &frame(1, PAYLOAD * 10 - 100), now);
    let mut rx = Receiver::new(stream());
    for part in &parts[..9] {
        rx.push(&part.record(), now + ms(300)).unwrap();
    }
    assert!(!rx.recovery_stalled(now, now + ms(649), ms(100)));
    assert!(rx.recovery_stalled(now, now + ms(650), ms(100)));
    rx.push(&parts[9].record(), now + ms(651)).unwrap();
    assert!(!rx.recovery_stalled(now, now + ms(2200), ms(100)));
}

#[test]
fn interleaved_stripes_avoid_speculative_nacks_and_cover_a_four_packet_burst() {
    let now = Instant::now();
    let frame = frame(1, PAYLOAD * 40 - 120);
    let original = originals(&mut RepairCache::new(stream()), &frame, now);
    assert_eq!(original.len(), 40);
    let blocks = fec::plan(&original, fec::Protection::Block { parity_per_block: 1 }).unwrap();
    let mut interleaved = Receiver::new(stream());
    let mut sequential = Receiver::new(stream());
    let mut burst = Receiver::new(stream());
    let mut events = Vec::new();
    let mut ordinary = Vec::new();
    for position in 0..40 {
        let time = now + Duration::from_millis(position as u64);
        let index = position % 4 * 10 + position / 4;
        let record = original[index].record();
        assert!(interleaved.poll(time).is_empty(), "requested an unsent column at {position}");
        events.extend(interleaved.push_record(INTERLEAVED_KIND, &record, time, true).unwrap());
        if !(8..12).contains(&position) {
            burst.push_record(INTERLEAVED_KIND, &record, time, true).unwrap();
            sequential.push(&original[position].record(), time).unwrap();
        }
    }
    assert!(matches!(&events[..], [_, ReceiveEvent::Frame(decoded)] if decoded == &frame));
    let mut recovered = Vec::new();
    for block in blocks {
        let parity = block.encode_row(0).datagram();
        let at = now + Duration::from_millis(40);
        recovered.extend(burst.parity(parity[0], &parity[1..], at).unwrap());
        ordinary.extend(sequential.parity(parity[0], &parity[1..], at).unwrap());
    }
    assert!(matches!(&recovered[..], [_, ReceiveEvent::Frame(decoded)] if decoded == &frame));
    assert!(ordinary.is_empty());
    assert!(matches!(sequential.poll(now + Duration::from_millis(50)).first(), Some(ReceiveEvent::Feedback(f)) if f.kind == FeedbackKind::Nack));
    assert_eq!(burst.take_delivery(), (40, 4));
}

#[test]
fn interleaved_gaps_open_only_after_their_block_or_group_and_still_expire_when_parity_is_lost() {
    let now = Instant::now();
    let frame = frame(1, PAYLOAD * 81 - 100);
    let original = originals(&mut RepairCache::new(stream()), &frame, now);
    assert_eq!(original.len(), 81);
    let mut rx = Receiver::new(stream());
    let next = fec::next_group(0, 81).unwrap().1;
    assert_eq!(next, 36);
    for i in [0, 9, 18, 27] {
        rx.push_record(INTERLEAVED_KIND, &original[i].record(), now, true).unwrap();
    }
    assert!(rx.poll(now + REORDER_DELAY).is_empty());
    rx.push_record(INTERLEAVED_KIND, &original[next].record(), now + REORDER_DELAY, true).unwrap();
    let first = rx.poll(now + REORDER_DELAY * 2);
    let [ReceiveEvent::Feedback(nack)] = &first[..] else { panic!("previous group needs repairs") };
    assert_eq!(nack.missing_ranges(), [1, 10, 19, 28].map(|first| FragmentRange { first, count: 8 }));
    let second = rx.poll(now + REORDER_DELAY * 2 + NACK_INTERVAL);
    let [ReceiveEvent::Feedback(tail)] = &second[..] else { panic!("stalled tail needs repairs") };
    assert_eq!(tail.missing_ranges().last().unwrap().first, 37);
}

#[test]
fn original_queue_time_rejects_repairs_clock_outliers_and_legacy_numbers() {
    let now = Instant::now();
    let frame = frame(1, PAYLOAD * 4 - 100);
    let originals = originals(&mut RepairCache::new(stream()), &frame, now);
    for (timed, last_stamp, expected) in [(false, 55000, None), (true, 55000, Some(Duration::from_millis(95))), (true, u64::MAX, None)] {
        let mut rx = Receiver::new(stream());
        for (index, kind, sent, arrived) in [(0, 3, 50_000u64, 0), (0, 3, 52_000, 1), (2, 3, last_stamp, 100), (1, 3, 40_000, 103), (3, 5, 70_000, 150)] {
            let mut data = originals[index].record();
            let offset = crate::media::HEADER_BYTES;
            data[offset..offset + 8].copy_from_slice(&sent.to_be_bytes());
            rx.push_record(kind, &data, now + Duration::from_millis(arrived), timed).unwrap();
        }
        assert_eq!(rx.queue_delay(frame.header), expected);
        assert_eq!(rx.take_delivery(), (4, 1));
    }
}

#[test]
fn only_unique_delivered_repairs_affect_the_viewer_measurement() {
    let now = Instant::now();
    let mut tx = RepairCache::new(stream());
    let mut rx = Receiver::new(stream());
    let parts = originals(&mut tx, &frame(1, 2800), now);
    rx.push(&parts[1].record(), now).unwrap();
    rx.push(&parts[2].record(), now).unwrap();
    rx.poll(now + Duration::from_millis(4));
    rx.poll(now + Duration::from_millis(16));
    assert_eq!(rx.take_delivery(), (0, 0));
    rx.push(&parts[0].record(), now + Duration::from_millis(17)).unwrap();
    rx.push(&parts[0].record(), now + Duration::from_millis(18)).unwrap();
    assert_eq!(rx.take_delivery(), (3, 1));
    assert_eq!(rx.take_delivery(), (0, 0));
    let mut reordered = Receiver::new(stream());
    for part in parts.iter().rev() {
        reordered.push(&part.record(), now).unwrap();
    }
    assert_eq!(reordered.take_delivery(), (3, 0));
}

#[test]
fn exposed_holes_are_repaired_without_requesting_a_tail_that_is_still_being_sent() {
    let source = frame(1, 5100);
    let now = Instant::now();
    let mut tx = RepairCache::new(stream());
    let parts = originals(&mut tx, &source, now);
    let mut rx = Receiver::new(stream());
    rx.push(&parts[1].record(), now).unwrap();
    assert!(rx.poll(now + Duration::from_millis(2)).is_empty());
    let [ReceiveEvent::Feedback(nack)] = &rx.poll(now + Duration::from_millis(3))[..] else { panic!("missing NACK") };
    assert_eq!(nack.missing_ranges(), [FragmentRange { first: 0, count: 1 }]);
    let Some(SendEvent::Repair(repairs)) = tx.feedback(nack, now + Duration::from_millis(3), Duration::ZERO) else { panic!("missing repair") };
    assert_eq!(repairs[0].record(), parts[0].record());
    rx.push(&repairs[0].record(), now + Duration::from_millis(4)).unwrap();
    assert!(rx.poll(now + Duration::from_millis(13)).is_empty());
    let [ReceiveEvent::Feedback(tail)] = &rx.poll(now + Duration::from_millis(14))[..] else { panic!("missing tail") };
    assert_eq!(tail.missing_ranges(), [FragmentRange { first: 2, count: 3 }]);
}

#[test]
fn wholly_missing_frames_request_one_fragment_and_decode_stays_in_reference_order() {
    let (first, second, third) = (frame(1, 32), frame(2, 32), frame(3, 32));
    let now = Instant::now();
    let mut tx = RepairCache::new(stream());
    let mut rx = Receiver::new(stream());
    let a = originals(&mut tx, &first, now);
    let b = originals(&mut tx, &second, now);
    let c = originals(&mut tx, &third, now);
    assert!(matches!(&rx.push(&c[0].record(), now).unwrap()[..], [ReceiveEvent::Feedback(_)]));
    let missing = rx.poll(now + REORDER_DELAY);
    assert_eq!(missing.len(), 2);
    assert!(
        missing.iter().all(|e| matches!(e,ReceiveEvent::Feedback(f) if f.kind == FeedbackKind::Nack && f.missing_ranges() == [FragmentRange{first:0,count:1}]))
    );
    rx.push(&b[0].record(), now + REORDER_DELAY).unwrap();
    assert!(matches!(&rx.push(&a[0].record(),now+REORDER_DELAY).unwrap()[..],[_,ReceiveEvent::Frame(f)] if f.header == first.header));
    assert!(rx.decoded(second.header, now + REORDER_DELAY).is_empty());
    assert!(rx.committed(stream(), now + REORDER_DELAY).is_empty());
    assert!(rx.decoded(first.header, now + REORDER_DELAY).is_empty());
    let delivered = rx.committed(stream(), now + REORDER_DELAY);
    assert!(matches!(&delivered[..], [ReceiveEvent::Frame(a),ReceiveEvent::Frame(b)] if a.header==second.header && b.header==third.header));
    assert!(rx.decoded(third.header, now + REORDER_DELAY).is_empty());
    let repeat = rx.poll(now + REORDER_DELAY + Duration::from_millis(20));
    assert!(matches!(&repeat[..],[ReceiveEvent::Feedback(ack)] if ack.kind==FeedbackKind::Decoded && ack.header==third.header));
}

#[test]
fn bounds_conflicts_expiry_and_stale_epochs_cannot_populate_a_replacement_receiver() {
    let now = Instant::now();
    let first = frame(1, 3000);
    let p = originals(&mut RepairCache::new(stream()), &first, now)[0].record();
    let mut other = Receiver::new(MediaStreamId { codec_epoch: 0, ..stream() });
    assert!(other.push(&p, now).unwrap().is_empty());
    let mut rx = Receiver::new(stream());
    for (offset, value) in [(0, 0), (3, 3), (36, 7), (45, 0xff), (49, 0xff), (52, 0xff)] {
        let mut bad = p.clone();
        bad[offset] = value;
        if bad != p {
            assert!(rx.push(&bad, now).is_err(), "offset {offset}");
        }
    }
    let mut oversized = p.clone();
    oversized.push(1);
    assert!(rx.push(&oversized, now).is_err());
    let mut far = p.clone();
    far[28..36].copy_from_slice(&u64::MAX.to_be_bytes());
    assert!(matches!(&rx.push(&far,now).unwrap()[..],[ReceiveEvent::Feedback(f)] if f.kind == FeedbackKind::Expired));
    assert!(rx.push(&p, now).unwrap().is_empty());
    let mut rx = Receiver::new(stream());
    rx.push(&p, now).unwrap();
    let mut conflict = p.clone();
    *conflict.last_mut().unwrap() ^= 1;
    assert!(matches!(&rx.push(&conflict,now).unwrap()[..],[ReceiveEvent::Feedback(f)] if f.kind == FeedbackKind::Expired));
    let mut rx = Receiver::new(stream());
    rx.push(&p, now).unwrap();
    assert!(matches!(&rx.poll(now+DECODE_TIMEOUT)[..],[ReceiveEvent::Feedback(f)] if f.kind == FeedbackKind::Expired));
    assert!(rx.poll(now + DECODE_TIMEOUT).is_empty());
}

#[test]
fn only_originals_already_sent_are_repaired_and_feedback_cannot_reopen_the_budget() {
    let now = Instant::now();
    let rtt = Duration::from_millis(15);
    let src = frame(1, 2800);
    let mut tx = RepairCache::new(stream());
    let parts = tx.insert(&src, now, now + Duration::from_secs(1)).unwrap();
    let nack = MediaFeedback::nack(src.header, vec![FragmentRange { first: 0, count: 3 }]).unwrap();
    assert!(tx.feedback(&nack, now, rtt).is_none());
    tx.submitted(src.header, 0, now);
    let beyond_frame = MediaFeedback::nack(src.header, vec![FragmentRange { first: 0, count: 4 }]).unwrap();
    assert!(tx.feedback(&beyond_frame, now, rtt).is_none());
    assert!(tx.feedback(&nack, now, rtt).is_none());
    assert!(tx.needed_no_repair(src.header));
    let nack = MediaFeedback::nack(src.header, vec![FragmentRange { first: 0, count: 1 }]).unwrap();
    let Some(SendEvent::Repair(repair)) = tx.feedback(&nack, now, rtt) else { panic!("missing repair") };
    assert_eq!(repair.len(), 1);
    for p in &parts[1..] {
        tx.submitted(p.header(), p.index(), now);
    }
    assert!(tx.feedback(&nack, now + Duration::from_millis(14), rtt).is_none());
    for round in 1..6 {
        assert!(matches!(tx.feedback(&nack, now + rtt * round, rtt), Some(SendEvent::Repair(_))));
    }
    assert!(tx.feedback(&nack, now + rtt * 6, rtt).is_none());
    let received = MediaFeedback::new(FeedbackKind::Reassembled, src.header).unwrap();
    assert!(tx.needs_fragments(src.header));
    tx.feedback(&received, now + rtt * 7, rtt);
    assert!(!tx.needs_fragments(src.header));
    assert!(tx.poll(now + Duration::from_secs(2), rtt).is_none());
    tx.feedback(&received, now + Duration::from_secs(4), rtt);
    assert!(matches!(tx.poll(now + rtt * 7 + DECODE_TIMEOUT, rtt), Some(SendEvent::Expired(_))));
    assert!(tx.poll(now + Duration::from_secs(7), rtt).is_none());
}

#[test]
fn an_unheard_final_frame_probes_only_its_last_original_twice() {
    let mut tx = RepairCache::new(stream());
    let now = Instant::now();
    let f = frame(1, 2600);
    let parts = originals(&mut tx, &f, now);
    let tail = parts.last().unwrap().record();
    let at = |n| now + Duration::from_millis(n);
    assert!(tx.poll(at(29), Duration::ZERO).is_none());
    for ms in [30, 90] {
        let Some(SendEvent::Repair(batch)) = tx.poll(at(ms), Duration::ZERO) else { panic!("missing tail probe") };
        assert_eq!(batch.len(), 1);
        assert_eq!(batch[0].record(), tail);
    }
    assert!(tx.poll(at(999), Duration::ZERO).is_none());
    assert!(matches!(tx.poll(at(2000), Duration::ZERO), Some(SendEvent::Expired(h)) if h == f.header));
}

#[test]
fn frame_windows_release_only_credits_named_by_an_authentic_stream_and_header() {
    let mut tx = RepairCache::new(stream());
    let now = Instant::now();
    for id in 1..=6 {
        originals(&mut tx, &frame(id, 32), now);
    }
    let seventh = frame(7, 32);
    assert!(tx.insert(&seventh, now, now + DECODE_TIMEOUT).is_err());
    let h = frame(4, 32).header;
    let wrong = MediaFrameHeader { is_idr: true, ..h };
    tx.feedback(&MediaFeedback::new(FeedbackKind::Decoded, wrong).unwrap(), now, Duration::ZERO);
    assert!(tx.insert(&seventh, now, now + DECODE_TIMEOUT).is_err());
    tx.feedback(&MediaFeedback::new(FeedbackKind::Decoded, h).unwrap(), now, Duration::ZERO);
    for id in 7..=10 {
        originals(&mut tx, &frame(id, 32), now);
    }
    assert!(tx.insert(&frame(11, 32), now, now + DECODE_TIMEOUT).is_err());
}

#[test]
fn claimed_sizes_are_charged_before_receiving_a_second_fragment() {
    let now = Instant::now();
    let mut rx = Receiver::new(stream());
    let mut record = include_bytes!("vectors/fragment-0.bin").to_vec();
    let length = 12 * 1024 * 1024usize;
    record[45..49].copy_from_slice(&(length as u32).to_be_bytes());
    record[51..53].copy_from_slice(&(length.div_ceil(PAYLOAD) as u16).to_be_bytes());
    for id in 1..=3u64 {
        record[28..36].copy_from_slice(&id.to_be_bytes());
        let events = rx.push(&record, now).unwrap();
        if id < 3 {
            assert!(events.is_empty());
        } else {
            assert!(matches!(&events[..],[ReceiveEvent::Feedback(f)] if f.kind == FeedbackKind::Expired));
        }
    }
}

#[test]
fn a_decode_receipt_cannot_retire_unsent_fragments_and_the_opener_keeps_its_submission_proof() {
    let mut cache = RepairCache::new(stream());
    let now = Instant::now();
    let source = frame(1, 2600);
    let header = source.header;
    let fragments = cache.insert(&source, now, now + DECODE_TIMEOUT).unwrap();
    let (last, others) = fragments.split_last().unwrap();
    for part in others {
        cache.submitted(header, part.index(), now);
    }
    assert!(!cache.fully_submitted(header));
    for kind in [FeedbackKind::Reassembled, FeedbackKind::Decoded] {
        cache.feedback(&MediaFeedback::new(kind, header).unwrap(), now, Duration::ZERO);
        assert!(cache.needs_fragments(header));
    }
    cache.submitted(header, last.index(), now);
    assert!(cache.fully_submitted(header));
    cache.feedback(&MediaFeedback::new(FeedbackKind::Decoded, header).unwrap(), now, Duration::ZERO);
    assert!(!cache.needs_fragments(header));
    assert!(cache.fully_submitted(header));
    assert!(!cache.fully_submitted(MediaFrameHeader { is_idr: false, ..header }));
    assert!(!cache.fully_submitted(MediaFrameHeader { frame_id: 2, ..header }));
    assert!(!cache.fully_submitted(MediaFrameHeader { stream: MediaStreamId { transport_epoch: 0, ..stream() }, ..header }));
}

#[test]
fn swift_xor_repairs_every_position_including_the_short_final_fragment() {
    let now = Instant::now();
    let mut tx = RepairCache::new(stream());
    let key = frame(1, 32);
    let first = originals(&mut tx, &key, now);
    let source = frame(2, 2800);
    let parts = originals(&mut tx, &source, now);
    let protect = fec::Protection::Xor;
    let block = fec::plan(&parts, protect).unwrap().pop().unwrap();
    assert_eq!((block.after_index(), block.shard_count()), (2, 1));
    let parity = block.encode().pop().unwrap().datagram();
    assert_eq!(parity.len(), protect.wire_len());
    assert_eq!(parity[0], fec::XOR_KIND);
    assert_eq!(parity[1..], include_bytes!("vectors/xor.bin")[..]);
    for missing in 0..parts.len() {
        let mut rx = Receiver::new(stream());
        rx.push(&first[0].record(), now).unwrap();
        rx.decoded(key.header, now);
        rx.committed(stream(), now);
        assert_eq!(rx.take_delivery(), (1, 0));
        assert!(rx.parity(parity[0], &parity[1..], now).unwrap().is_empty());
        let mut events = Vec::new();
        for (i, p) in parts.iter().enumerate() {
            if i != missing {
                events.extend(rx.push(&p.record(), now).unwrap());
            }
        }
        assert_eq!(rx.take_delivery(), (parts.len() as u64, 1));
        assert!(
            matches!(&events[..], [ReceiveEvent::Feedback(ack), ReceiveEvent::Frame(actual)] if ack.kind == FeedbackKind::Reassembled && *actual == source)
        );
        assert!(rx.push(&parts[missing].record(), now).unwrap().is_empty());
    }
}

#[test]
fn swift_rs_blocks_interleave_after_their_last_original_and_repair_separate_bursts() {
    let now = Instant::now();
    let src = frame(1, 14_013);
    let parts = originals(&mut RepairCache::new(stream()), &src, now);
    let protection = fec::Protection::Block { parity_per_block: 3 };
    let blocks = fec::plan(&parts, protection).unwrap();
    assert_eq!(blocks.iter().map(|b| (b.after_index(), b.shard_count())).collect::<Vec<_>>(), [(6, 3), (13, 3)]);
    let records = [
        include_bytes!("vectors/rs-0-0.bin"),
        include_bytes!("vectors/rs-0-1.bin"),
        include_bytes!("vectors/rs-0-2.bin"),
        include_bytes!("vectors/rs-7-0.bin"),
        include_bytes!("vectors/rs-7-1.bin"),
        include_bytes!("vectors/rs-7-2.bin"),
    ];
    let shards: Vec<_> = blocks.into_iter().flat_map(fec::ParityBlock::encode).collect();
    for (shard, reference) in shards.into_iter().zip(records) {
        let datagram = shard.datagram();
        assert_eq!(datagram.len(), protection.wire_len());
        assert_eq!(datagram[0], fec::BLOCK_KIND);
        assert_eq!(datagram[1..], reference[..]);
    }
    let mut rx = Receiver::new(stream());
    let mut events = Vec::new();
    for r in records.iter().rev() {
        events.extend(rx.parity(fec::BLOCK_KIND, r.as_slice(), now).unwrap());
    }
    for (i, p) in parts.iter().enumerate().rev() {
        if ![1, 2, 3, 8, 9, 13].contains(&i) {
            events.extend(rx.push(&p.record(), now).unwrap());
        }
    }
    assert!(matches!(&events[..], [ReceiveEvent::Feedback(ack),ReceiveEvent::Frame(actual)] if ack.kind == FeedbackKind::Reassembled && *actual == src));
    rx.decoded(src.header, now);
    let ack = rx.parity(fec::BLOCK_KIND, records[0], now).unwrap();
    assert!(matches!(&ack[..], [ReceiveEvent::Feedback(f)] if f.kind == FeedbackKind::Decoded));
}

#[test]
fn larger_losses_remain_eligible_for_nack_and_one_original_completes_the_fec_repair() {
    let now = Instant::now();
    let src = frame(1, 7200);
    let parts = originals(&mut RepairCache::new(stream()), &src, now);
    let mut rx = Receiver::new(stream());
    for block in fec::plan(&parts, fec::Protection::Block { parity_per_block: 3 }).unwrap() {
        for shard in block.encode() {
            let bytes = shard.datagram();
            rx.parity(bytes[0], &bytes[1..], now).unwrap();
        }
    }
    for p in &parts[4..] {
        assert!(rx.push(&p.record(), now).unwrap().is_empty());
    }
    let events = rx.poll(now + REORDER_DELAY);
    assert!(matches!(&events[..], [ReceiveEvent::Feedback(f)] if f.missing_ranges()==[FragmentRange{first:0,count:4}]));
    let repaired = rx.push(&parts[2].record(), now + REORDER_DELAY).unwrap();
    assert!(matches!(&repaired[..],[ReceiveEvent::Feedback(_),ReceiveEvent::Frame(frame)] if *frame==src));
}

#[test]
fn inconsistent_shards_overlapping_blocks_and_corrupted_zero_padding_retire_the_epoch() {
    let now = Instant::now();
    let rs = include_bytes!("vectors/rs-0-0.bin");
    for (offset, value) in [(3, 4), (42, 1), (45, 17), (46, 3), (47, 5), (48, 1)] {
        let mut bad = rs.to_vec();
        bad[offset] = value;
        assert!(Receiver::new(stream()).parity(fec::BLOCK_KIND, &bad, now).is_err());
    }
    for offset in [44, 45, 47, 49] {
        let mut rx = Receiver::new(stream());
        rx.parity(fec::BLOCK_KIND, rs, now).unwrap();
        let mut bad = rs.to_vec();
        bad[offset] ^= 1;
        let events = rx.parity(fec::BLOCK_KIND, &bad, now).unwrap();
        assert!(matches!(&events[..],[ReceiveEvent::Feedback(f)] if f.kind==FeedbackKind::Expired));
    }
    let mut rx = Receiver::new(stream());
    let mut tx = RepairCache::new(stream());
    originals(&mut tx, &frame(1, 32), now);
    let parts = originals(&mut tx, &frame(2, 2800), now);
    for p in &parts[..2] {
        rx.push(&p.record(), now).unwrap();
    }
    let mut xor = include_bytes!("vectors/xor.bin").to_vec();
    *xor.last_mut().unwrap() ^= 1;
    let expired = rx.parity(fec::XOR_KIND, &xor, now).unwrap();
    assert!(matches!(&expired[..],[ReceiveEvent::Feedback(f)] if f.kind==FeedbackKind::Expired && f.header.frame_id==2));
}

#[test]
fn planner_obeys_current_and_legacy_frame_limits_and_balances_short_last_blocks() {
    let rs = |n, parity_per_block| fec::parity_shard_count(n, fec::Protection::Block { parity_per_block });
    assert_eq!((fec::LEGACY_PROTECTED_FRAGMENTS, fec::MAX_PROTECTED_FRAGMENTS), (256, 4096));
    assert_eq!((rs(2, 3), rs(25, 3), rs(4096, 1), rs(4097, 1)), (1, 9, 410, 0));
    assert_eq!((rs(1, 1), rs(10, 4), fec::parity_shard_count(8, fec::Protection::Xor), fec::parity_shard_count(9, fec::Protection::Xor)), (0, 0, 1, 0));
}

#[test]
fn parity_shares_the_receiver_byte_limit_and_duplicate_rows_do_not_charge_it_twice() {
    let now = Instant::now();
    let first = include_bytes!("vectors/rs-0-0.bin");
    let second = include_bytes!("vectors/rs-0-1.bin");
    let mut rx = Receiver::new(stream());
    assert!(rx.parity(fec::BLOCK_KIND, first, now).unwrap().is_empty());
    let frame_bytes = usize::try_from(u32::from_be_bytes(first[37..41].try_into().unwrap())).unwrap();
    let other_bytes = (BYTE_BUDGET - frame_bytes - PAYLOAD) / 2;
    let mut original = include_bytes!("vectors/fragment-0.bin").to_vec();
    original[45..49].copy_from_slice(&(other_bytes as u32).to_be_bytes());
    original[51..53].copy_from_slice(&(other_bytes.div_ceil(PAYLOAD) as u16).to_be_bytes());
    for id in [2u64, 3] {
        original[28..36].copy_from_slice(&id.to_be_bytes());
        assert!(rx.push(&original, now).unwrap().is_empty());
    }
    assert!(rx.parity(fec::BLOCK_KIND, first, now).unwrap().is_empty());
    let events = rx.parity(fec::BLOCK_KIND, second, now).unwrap();
    assert!(matches!(&events[..],[ReceiveEvent::Feedback(ack)] if ack.kind==FeedbackKind::Expired && ack.header.frame_id==1));
}

#[test]
fn a_decoder_needing_the_next_access_unit_can_confirm_a_continuous_stream() {
    let now = Instant::now();
    let mut tx = RepairCache::new(stream());
    let mut rx = Receiver::new(stream());
    let opening = frame(1, 32);
    let first = originals(&mut tx, &opening, now);
    assert!(matches!(&rx.push(&first[0].record(), now).unwrap()[..], [_, ReceiveEvent::Frame(_)]));
    rx.decoded(opening.header, now);
    rx.committed(stream(), now);
    tx.feedback(&MediaFeedback::new(FeedbackKind::Decoded, opening.header).unwrap(), now, Duration::ZERO);

    // This buffering transform produces P[n] only when the next access unit arrives.
    let mut buffered: Option<MediaFrameHeader> = None;
    let mut decoded = Vec::new();
    for id in 2..=12 {
        let source = frame(id, 32);
        let parts = originals(&mut tx, &source, now);
        let events = rx.push(&parts[0].record(), now).unwrap();
        let [ReceiveEvent::Feedback(arrival), ReceiveEvent::Frame(input)] = events.as_slice() else { panic!("frame {id} was not submitted to the decoder") };
        assert_eq!((arrival.kind, input.header), (FeedbackKind::Reassembled, source.header));
        if let Some(output) = buffered.replace(input.header) {
            rx.decoded(output, now);
            tx.feedback(&MediaFeedback::new(FeedbackKind::Decoded, output).unwrap(), now, Duration::ZERO);
            decoded.push(output.frame_id);
        }
    }
    assert_eq!(decoded, (2..12).collect::<Vec<_>>());
    let last = rx.poll(now + Duration::from_millis(20));
    assert!(matches!(&last[..],[ReceiveEvent::Feedback(ack)] if ack.kind==FeedbackKind::Decoded && ack.header.frame_id==11));
}

#[test]
fn submitted_frames_stay_in_the_bounded_window_until_the_matching_epoch_decodes_them() {
    for capacity in [STATIC_FRAMES, crate::media::window::MAX_DYNAMIC_FRAMES] {
        let now = Instant::now();
        let mut tx = RepairCache::new(stream());
        tx.set_capacity(capacity);
        let mut rx = Receiver::with_capacity(stream(), capacity);
        for id in 1..=capacity as u64 + 2 {
            let source = frame(id, 32);
            if id == capacity as u64 + 2 {
                assert!(tx.insert(&source, now, now + DECODE_TIMEOUT).is_err());
                tx.feedback(&MediaFeedback::new(FeedbackKind::Decoded, frame(2, 32).header).unwrap(), now, Duration::ZERO);
            }
            let parts = originals(&mut tx, &source, now);
            let events = rx.push(&parts[0].record(), now).unwrap();
            if id == capacity as u64 + 2 {
                assert!(matches!(&events[..],[ReceiveEvent::Feedback(f)] if f.kind==FeedbackKind::Expired));
                break;
            }
            assert!(matches!(&events[..],[_, ReceiveEvent::Frame(input)] if input.header==source.header));
            if id == 1 {
                rx.decoded(source.header, now);
                rx.committed(stream(), now);
                tx.feedback(&MediaFeedback::new(FeedbackKind::Decoded, source.header).unwrap(), now, Duration::ZERO);
            } else {
                rx.decoded(MediaFrameHeader { stream: MediaStreamId { codec_epoch: 0, ..stream() }, ..source.header }, now);
            }
        }
        assert!(rx.decoded(frame(2, 32).header, now).is_empty());
        assert!(rx.poll(now + DECODE_TIMEOUT).is_empty());
    }
}

#[test]
fn each_repaired_p_frame_feeds_a_decoder_that_still_holds_the_prior_picture() {
    let now = Instant::now();
    let mut tx = RepairCache::new(stream());
    let mut rx = Receiver::new(stream());
    let opening = frame(1, 32);
    let key = originals(&mut tx, &opening, now);
    rx.push(&key[0].record(), now).unwrap();
    rx.decoded(opening.header, now);
    rx.committed(stream(), now);
    let mut pending = None;
    for id in 2..=10 {
        let source = frame(id, 2200);
        let parts = originals(&mut tx, &source, now);
        let mode = if id % 2 == 0 { fec::Protection::Block { parity_per_block: 1 } } else { fec::Protection::Xor };
        let block = fec::plan(&parts, mode).unwrap().pop().unwrap();
        let parity = block.encode().pop().unwrap().datagram();
        for part in parts.iter().skip(1) {
            rx.push(&part.record(), now).unwrap();
        }
        let events = rx.parity(parity[0], &parity[1..], now).unwrap();
        assert!(matches!(&events[..],[ReceiveEvent::Feedback(ack),ReceiveEvent::Frame(f)] if ack.kind==FeedbackKind::Reassembled && *f==source));
        if let Some(output) = pending.replace(source.header) {
            rx.decoded(output, now);
            tx.feedback(&MediaFeedback::new(FeedbackKind::Decoded, output).unwrap(), now, Duration::ZERO);
        }
    }
    let last = rx.poll(now + Duration::from_millis(20));
    assert!(matches!(&last[..],[ReceiveEvent::Feedback(ack)] if ack.kind==FeedbackKind::Decoded && ack.header.frame_id==9));
}

#[test]
fn prediction_holes_have_independent_cooldowns_and_bounded_tail_credit() {
    let now = Instant::now();
    let mut tx = RepairCache::new(stream());
    originals(&mut tx, &frame(1, 50), now);
    let prediction = frame(2, PAYLOAD * 81);
    originals(&mut tx, &prediction, now);
    let rtt = Duration::from_millis(30);
    for first in [0, 12, 35, 57, 80] {
        let nack = MediaFeedback::nack(prediction.header, vec![FragmentRange { first, count: 1 }]).unwrap();
        for round in 0..if first < 35 { 4 } else { 2 } {
            let at = now + rtt * round;
            assert!(matches!(tx.feedback(&nack, at, rtt), Some(SendEvent::Repair(_))));
            assert!(tx.feedback(&nack, at, rtt).is_none());
        }
        assert!(tx.feedback(&nack, now + rtt * 5, rtt).is_none());
    }
}
