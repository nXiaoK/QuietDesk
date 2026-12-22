import Darwin
import Foundation
import Network
import QuietDeskCore

final class Box<T>: @unchecked Sendable {
    let lock = NSLock(); var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func update(_ body: (inout T)->Void) { lock.withLock { body(&value) } }
    func modify<Result>(_ body: (inout T) -> Result) -> Result { lock.withLock { body(&value) } }
}
struct Failure: Error { let message: String }
func require(_ value: Bool, _ message: String) throws { if !value { throw Failure(message: message) } }
func wait(_ value: DispatchSemaphore, _ message: String, seconds: Double = 8) throws {
    try require(value.wait(timeout:.now()+seconds) == .success,message)
}
func packet(_ seq: UInt32, idr: Bool, largeIDR: Bool = false, hevc: Bool = false, largePredicted: Bool = false,
            payloadBytes: Int? = nil) -> VideoPacket {
    // HEVC NAL headers are two bytes: IDR_N_LP is type 20, TRAIL_R type 1, VPS/SPS/PPS types 32/33/34.
    let header: [UInt8] = hevc ? (idr ? [0x28,0x01] : [0x02,0x01]) : [idr ? 0x65 : 0x41]
    var avcc=Data();avcc.put(UInt32(header.count+3));avcc.append(contentsOf:header);avcc.append(contentsOf:[1,2,3])
    if let payloadBytes, payloadBytes > header.count {
        let nal = Data(header) + Data(repeating: 0x7D, count: payloadBytes - header.count)
        avcc = Data(); avcc.put(UInt32(nal.count)); avcc.append(nal)
    } else if idr && largeIDR || !idr && largePredicted {
        let bytes = idr ? 512*1024 : 64*1024
        let nal=Data(header)+Data(repeating:0x7D,count:bytes-header.count)
        avcc=Data();avcc.put(UInt32(nal.count));avcc.append(nal)
    }
    if hevc {
        return VideoPacket(sequence:seq,codec:.hevc,vps:idr ? Data([0x40,0x01,0x0c]):Data(),sps:idr ? Data([0x42,0x01,0x01]):Data(),
            pps:idr ? Data([0x44,0x01,0xc1]):Data(),avcc:avcc)
    }
    return VideoPacket(sequence:seq,sps:idr ? Data([0x67,0x42,0x00,0x1f]):Data(),pps:idr ? Data([0x68,0xce,0x06]):Data(),
        avcc:avcc)
}
func reserveMediaPort() throws -> (socket: Int32, port: UInt16) {
    for _ in 0..<20 {
        let udp = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP), tcp = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard udp >= 0, tcp >= 0 else {
            if udp >= 0 { close(udp) };if tcp >= 0 { close(tcp) }
            throw Failure(message:"Could not create fixture port reservations")
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let reserved = withUnsafeMutablePointer(to:&address) { pointer in
            pointer.withMemoryRebound(to:sockaddr.self,capacity:1) { raw in
                bind(udp,raw,length) == 0 && getsockname(udp,raw,&length) == 0 && bind(tcp,raw,length) == 0
            }
        }
        close(tcp)
        if reserved { return (udp,UInt16(bigEndian:address.sin_port)) }
        close(udp)
    }
    throw Failure(message:"No paired TCP/UDP fixture port was available")
}
enum PrepareHookCheck { case unchecked, boundStream, fallback }
enum RecoveryConfigurationCheck { case none, restart, unchanged, bitrate }
func exercise(udp: Bool, auxiliary: Bool, rejectFirst: Bool, reconfigure: Bool,
              failRecoveryCandidate: Bool = false, pauseResume: Bool = false, stopCandidate: Bool = false, pathFailure: Bool = false, legacy: Bool = false, restoreUDP: Bool = false, inspectDiagnostics: Bool = false, largeIDR: Bool = false, overlapPrepare: Bool = false, prepareHook: PrepareHookCheck = .unchecked,
              delayedDecode: Bool = false, stalledDecode: Bool = false, liveBitrate: Bool = false,
              inspectRoundTrip: Bool = false, hevc: Bool = false, recoveries: Bool = false,
              deliveryHints: Bool = false, duplicateHints: Bool = false,
              recoveryConfiguration: RecoveryConfigurationCheck = .none, retryHints: Bool = false,
              schedulingStall: Bool = false, sendBacklog: Bool = false, managedIdle: Bool = false,
              applicationOnly: Bool = false, patchHost: Bool = false, patchViewer: Bool = false,
              interruptVideoBinding: Bool = false, delayedDatagramBinding: Bool = false) throws {
    let bindingReady = Box(!delayedDatagramBinding)
    let patchesAgreed = Box(false)
    let pickerRequest = DispatchSemaphore(value: 0), discarded = DispatchSemaphore(value: 0)
    let pickerTraffic = Box<[MessageKind]>([])
    let key = try PairingKey.generate(), settings = StreamSettings(longestEdge:1920,framesPerSecond:60,megabits:12)
    let queue = DispatchQueue(label:"session.loopback-listener")
    // A random TCP port can already belong to UDP. Reserve both protocols before choosing it.
    let reservation = try reserveMediaPort()
    var udpReservation = reservation.socket
    defer { if udpReservation >= 0 { close(udpReservation) } }
    let params = try MediaSecureTransport.tlsParameters(key:key,roles:MediaChannelRole.desktopRoles)
    params.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:NWEndpoint.Port(rawValue:reservation.port)!)
    let listener = try NWListener(using:params)
    let listenReady = DispatchSemaphore(value:0), committed = DispatchSemaphore(value:0), dataDone = DispatchSemaphore(value:0), pathStable = DispatchSemaphore(value:0)
    let deliverySampled = DispatchSemaphore(value:0)
    let backlogEngaged = DispatchSemaphore(value: 0), backlogReleased = DispatchSemaphore(value: 0)
    let backlogChanges = Box<[Bool]>([])
    let admission = Box<[Int]>([]), pacedSequence = Box<UInt32?>(nil)
    let pacedAck = DispatchSemaphore(value: 0)
    let hostSession = Box<MediaSession?>(nil), viewerSession = Box<MediaSession?>(nil), peers = Box<[Peer]>([])
    let videoAttempts = Box(0)
    let states=Box<[String]>([]), errors=Box<[String]>([]), decoded=Box<[UInt64]>([]), sequence=Box<UInt32>(0), prepared=Box(0), committedCount=Box(0)
    let rejectedCandidate = Box(false), candidateSeen = DispatchSemaphore(value:0)
    let lateDecode = Box<((Bool)->Void)?>(nil)
    let delayedFrameDone = DispatchSemaphore(value: 0), stalledFrameSeen = DispatchSemaphore(value: 0)
    let diagnostics = inspectDiagnostics ? PerformanceDiagnostics(enabled:true) : nil
    let sampledCompute = DispatchSemaphore(value:0)
    let reductions=Box<[MediaBottleneck]>([])
    let localRoutes=Box<[Bool]>([]), roundTripSamples=Box<[MediaPathSample]>([])
    let roundTripSampled=DispatchSemaphore(value:0)
    let reportPaths = Box<[MediaSession.DiagnosticVideoPath]>([])
    let reportRoundTrips = Box<[Double]>([]), reportFragments = Box((trial: 0, committed: 0, lost: 0))
    let reportResumeFrame = DispatchSemaphore(value: 0), reportTailFrame = DispatchSemaphore(value: 0)
    let reportPongSeen = DispatchSemaphore(value: 0)
    let hostTrace = Box<[MediaPathDiagnostic]>([])
    let legacyNotices = Box(0)
    let viewerTrace = Box<[MediaPathDiagnostic]>([])
    let pathSwitches=Box<[(String,MediaSwitchCause)]>([])
    let overlapSent=Box(false)
    let cursorID = UUID()
    let streamPreparations = Box<[MediaStreamID]>([]), streamBindings = Box<[MediaStreamID]>([])
    let streamVideos = Box<[MediaStreamID]>([]), streamCommits = Box<[MediaStreamID]>([])
    let currentStream = Box<MediaStreamID?>(nil), hostControl = Box<Peer?>(nil)
    let resumeResult = try Wire.json(.sessionPauseResult, SessionPauseResult(id: UUID(), paused: false))
    let resumeResultSeen = Box(false)
    let immediatePrepare = DispatchSemaphore(value: 0)
    let managedGate = Box<ManagedDesktopIdleLock?>(nil)
    let allowsManagedTraffic: @Sendable () -> Bool = {
        managedGate.modify { $0?.evaluate(at: .now) ?? true }
    }
    let managedStatuses = Box<[ControlStatus]>([])
    let managedStatusReceived = DispatchSemaphore(value: 0)
    let rejectedHintAttempts = Box(0), allowHintRecovery = Box(false), hintRetryRejected = DispatchSemaphore(value:0), hostResumed = DispatchSemaphore(value:0)
    let stallNextFrame = Box(false), stallDatagrams = Box(0)
    let localStallFinished = DispatchSemaphore(value:0)
    func nextPacket(_ idr: Bool) -> VideoPacket { sequence.update{$0 += 1}; return packet(sequence.get(),idr:idr,largeIDR:largeIDR,hevc:hevc,largePredicted:schedulingStall) }
    listener.newConnectionHandler = { connection in
        let peer = Peer(connection:connection); peers.update{$0.append(peer)}
        peer.onClose={ reason in if !reason.contains("test") { errors.update{$0.append(reason)} } }
        peer.onReady = { [weak peer] in
            guard let peer else { return }
            if let role=MediaSecureTransport.negotiatedRole(on:connection),role != .control {
                if role == .video {
                    let attempt = videoAttempts.modify { $0 += 1; return $0 }
                    if interruptVideoBinding && attempt == 1 {
                        // Lose the authenticated socket before the host consumes its one-use role grant.
                        peer.onMessageHandled = { [weak peer] _, _ in peer?.close("test interrupted first video bind") }
                        return
                    }
                }
                if auxiliary { hostSession.get()?.acceptAuxiliary(peer,role:role) } else { peer.close("test rejected auxiliary") }
                peers.update { $0.removeAll { $0 === peer } }
                return
            }
            do {
                let session = try MediaSession.host(control:peer,key:key,port:listener.port!.rawValue,settings:settings,relayRouting:deliveryHints,
                    applicationOnly: applicationOnly, hostAllowsSensitiveTraffic: managedIdle ? allowsManagedTraffic : nil)
                hostControl.update{$0=peer}
                hostSession.update{$0=session}
                session.diagnostics=diagnostics
                session.onFirstLegacyFrameSent = { legacyNotices.update { $0 += 1 } }
                if patchHost {
                    session.onScrollPatchesNegotiated = { patchesAgreed.update { $0 = true } }
                }
                if sendBacklog {
                    session.onReceiveFrameWindow = { limit in
                        if let limit { admission.update { $0.append(limit) } }
                    }
                    session.onVideoSendBacklog = { limited in
                        backlogChanges.update { $0.append(limited) }
                        (limited ? backlogEngaged : backlogReleased).signal()
                    }
                }
                session.onPrepareRecovery={ complete in
                    prepared.update{$0 += 1}
                    if retryHints, committedCount.get() == 1, !allowHintRecovery.get() {
                        rejectedHintAttempts.update{$0 += 1}
                        complete(false)
                        return
                    }
                    complete(!rejectFirst || prepared.get()>1)
                }
                try require(session.onPrepareStream == nil, "Optional stream preparation was enabled by default")
                if prepareHook == .boundStream {
                    session.onPrepareStream = { stream, complete in
                        streamPreparations.update { $0.append(stream) }
                        do {
                            peer.send(try CursorControl(.binding, cursorID: cursorID, epoch: 1,
                                                        enabled: true, stream: stream).message())
                            complete(true)
                        } catch { errors.update { $0.append("Prepare-stream binding failed: \(error)") }; complete(false) }
                    }
                }
                session.onProduceRecoveryFrame={ [weak session] in session?.sendVideo(nextPacket(true)) }
                session.onResumeFrames={ [weak session] in
                    if !schedulingStall { session?.sendVideo(nextPacket(false)) }
                    hostResumed.signal()
                }
                session.onPathDiagnostic = { event in hostTrace.update { $0.append(event) } }
                session.onState={ state in print("HOST",state) }
                session.onAcknowledged={ seq in
                    if applicationOnly, seq == 0 { discarded.signal() }
                    if sendBacklog, seq == pacedSequence.get() { pacedAck.signal() }
                    print("ACK",seq)
                }
                let receivedData: (Message) -> Void = { message in
                    if message.kind != .clipboardCancel || message.payload != Data([1,2,3]) {
                        errors.update{$0.append("Reliable fixture data changed bytes")}
                    }
                    dataDone.signal()
                }
                session.onReliableData=receivedData
                peer.onMessageHandled={ message,resume in
                    // Before auxiliary binding finishes, reliable data legitimately uses control TCP.
                    if !session.receive(message) { receivedData(message) }
                    if applicationOnly && message.kind == .mediaControl { pickerRequest.signal() }
                    if pauseResume, resumeResultSeen.get(), message.kind == .mediaControl,
                       (try? MediaControl.read(message.payload))?.operation == .prepare {
                        immediatePrepare.signal()
                    }
                    resume()
                }
                session.start()
                if legacy { session.sendVideo(nextPacket(true)) }
            } catch { errors.update{$0.append("host init \(error)")} }
        }
        peer.start()
    }
    listener.stateUpdateHandler={ if case .ready=$0 { listenReady.signal() } }
    listener.start(queue:queue)
    try wait(listenReady,"listener ready")
    close(udpReservation);udpReservation = -1
    let connection=NWConnection(host:"127.0.0.1",port:listener.port!,using:try MediaSecureTransport.tlsParameters(key:key,roles:[.control]))
    let client=Peer(connection:connection)
    client.onClose={ reason in errors.update{$0.append("control \(reason)")} }
    client.onReady={
        if legacy {
            client.onMessageHandled={ message,resume in
                if message.kind == .sessionPauseResult, message.payload == resumeResult.payload {
                    resumeResultSeen.update { $0 = true }
                } else if message.kind == .video {
                    do {
                        if decoded.get().count == 2, !resumeResultSeen.get() {
                            errors.update { $0.append("Legacy recovery IDR overtook the resume result") }
                        }
                        let old=try VideoPacket.decode(message.payload)
                        if old.codec != (hevc ? .hevc : .h264) { errors.update{$0.append("legacy frame changed codec")} }
                        decoded.update{$0.append(UInt64(old.sequence))};committed.signal()
                    }
                    catch { errors.update{$0.append("legacy frame invalid")} }
                }
                resume()
            }
            return
        }
        do {
            let session=try MediaSession.viewer(control:client,key:key,host:"127.0.0.1",port:listener.port!.rawValue,settings:settings,udpEnabled:udp,relayRouting:deliveryHints)
            if delayedDatagramBinding { session.initialDatagramPathReady = { bindingReady.get() } }
            session.acceptsScrollPatches = patchViewer
            viewerSession.update{$0=session}
            session.diagnostics=diagnostics
            if inspectRoundTrip {
                session.onDiagnosticVideoPath = { path in reportPaths.update { $0.append(path) } }
                session.onDiagnosticUDPRoundTrip = { milliseconds in
                    if committedCount.get() == 0 { errors.update { $0.append("A candidate UDP probe reached the report") } }
                    reportRoundTrips.update { $0.append(milliseconds) }
                    reportPongSeen.signal()
                }
                session.onDiagnosticUDPLoss = { settled, lost in
                    let path = reportPaths.get().last
                    reportFragments.update { counts in
                        switch path {
                        case .trialUDP(relayed: false): counts.trial += settled
                        case .committed(.udp, relayedUDP: false): counts.committed += settled
                        default: errors.update { $0.append("UDP fragments arrived outside their receiver's path") }
                        }
                        counts.lost += lost
                    }
                }
            }
            if schedulingStall {
                session.onBytes = { _ in
                    guard stallNextFrame.get() else { return }
                    stallDatagrams.update{$0 += 1}
                    if stallDatagrams.get() == 3 {
                        stallNextFrame.update{$0=false}
                        Thread.sleep(forTimeInterval:0.35)
                        localStallFinished.signal()
                    }
                }
            }
            session.onLocalNetwork={ local in localRoutes.update{$0.append(local)} }
            session.onReduceLoad={ cause in
                if localRoutes.get().last != false { errors.update{$0.append("Loopback reduction preceded its non-LAN classification")} }
                reductions.update{$0.append(cause)}
            }
            session.onPathDiagnostic = { event in viewerTrace.update { $0.append(event) } }
            session.onPathSwitch={ label,cause in pathSwitches.update{$0.append((label,cause))} }
            session.onSample={ sample in
                if localRoutes.get().last != false || sample.isLocalNetwork {
                    errors.update{$0.append("Loopback sample used LAN policy or preceded its route classification")}
                }
                if inspectRoundTrip { roundTripSamples.update{$0.append(sample)};roundTripSampled.signal() }
                if (sample.encodeMilliseconds ?? 0)>=45 && (sample.decodeMilliseconds ?? 0)>=2 { sampledCompute.signal() }
                if sample.deliveryMilliseconds != nil, (sample.receivedMegabits ?? 0) > 0 { deliverySampled.signal() }
            }
            session.onVideo={ frame,complete in
                if managedIdle, committedCount.get() > 0, frame.header.stream != currentStream.get(),
                   managedStatuses.get().last?.managedIdleLocked != false {
                    errors.update { $0.append("Recovery frame preceded the authorized control status") }
                }
                decoded.update{$0.append(frame.header.frameID)}
                if inspectRoundTrip, frame.header.frameID == 2 { reportResumeFrame.signal() }
                if inspectRoundTrip, frame.header.frameID == 3 { reportTailFrame.signal() }
                let expected = packet(frame.packet.sequence,idr:frame.header.isIDR,largeIDR:largeIDR,hevc:hevc,largePredicted:schedulingStall)
                if frame.packet.codec != expected.codec || frame.packet.vps != expected.vps || frame.packet.sps != expected.sps {
                    errors.update{$0.append("Media frame changed its codec or parameter sets in transit")}
                }
                if prepareHook != .unchecked, frame.header.isIDR {
                    if prepareHook == .boundStream, !streamBindings.get().contains(frame.header.stream) {
                        errors.update { $0.append("Candidate video arrived before its exact stream binding") }
                    }
                    streamVideos.update { $0.append(frame.header.stream) }
                }
                if overlapPrepare, frame.header.isIDR, !overlapSent.get() {
                    overlapSent.update{$0=true}
                    do {
                        client.send(try MediaControl(.prepare,sessionID:frame.header.stream.sessionID,transactionID:UUID(),
                            transportEpoch:frame.header.stream.transportEpoch+1,codecEpoch:frame.header.stream.codecEpoch+1,path:"udp").message())
                    } catch { errors.update{$0.append("Overlapping test prepare could not be encoded")} }
                }
                if largeIDR, frame.header.isIDR, frame.packet.avcc != packet(frame.packet.sequence,idr:true,largeIDR:true,hevc:hevc).avcc {
                    errors.update{$0.append("Large IDR payload changed across fragments")};complete(false);return
                }
                if stopCandidate { lateDecode.update{$0=complete};candidateSeen.signal();return }
                if !frame.header.isIDR, stalledDecode, lateDecode.get() == nil {
                    lateDecode.update { $0 = complete }; stalledFrameSeen.signal(); return
                }
                if !frame.header.isIDR, delayedDecode {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) {
                        complete(true); delayedFrameDone.signal()
                    }
                    return
                }
                if failRecoveryCandidate, frame.header.frameID == 1, committedCount.get() > 0, !rejectedCandidate.get() {
                    rejectedCandidate.update{$0=true};complete(false);return
                }
                complete(true)
                complete(true) // A duplicate decoder completion must not duplicate a commit or credit.
            }
            session.onCommitStream={ stream,_ in
                currentStream.update{$0=stream}
                if prepareHook != .unchecked {
                    if prepareHook == .boundStream, !streamBindings.get().contains(stream) {
                        errors.update { $0.append("Media commit preceded its exact stream binding") }
                    }
                    streamCommits.update { $0.append(stream) }
                }
                committedCount.update{$0 += 1};committed.signal()
            }
            session.onState={ state in states.update{$0.append(state)};if ["UDP 视频","TCP 视频","TCP 兼容模式"].contains(state) { pathStable.signal() };print("VIEWER",state) }
            client.onMessageHandled={ message,resume in
                if applicationOnly { pickerTraffic.update { $0.append(message.kind) } }
                if pauseResume, message.kind == .sessionPauseResult, message.payload == resumeResult.payload {
                    resumeResultSeen.update { $0 = true }
                    session.setPaused(false)
                } else if managedIdle, message.kind == .controlStatus {
                    do {
                        let status = try Wire.readJSON(ControlStatus.self, message.payload)
                        managedStatuses.update { $0.append(status) }
                        session.setPaused(status.managedIdleLocked == true)
                        managedStatusReceived.signal()
                    } catch { errors.update { $0.append("Invalid managed status: \(error)") } }
                } else if retryHints, message.kind == .mediaControl, let value = try? MediaControl.read(message.payload), value.operation == .abort {
                    _=session.receive(message)
                    hintRetryRejected.signal()
                } else if message.kind == .cursorControl, prepareHook != .unchecked {
                    do {
                        let binding = try CursorControl.read(message.payload)
                        guard binding.operation == .binding, binding.cursorID == cursorID, binding.epoch == 1,
                              binding.enabled, let stream = binding.stream?.stream else {
                            throw Failure(message: "Prepare-stream binding identity changed")
                        }
                        streamBindings.update { $0.append(stream) }
                    } catch { errors.update { $0.append("Invalid prepare-stream binding: \(error)") } }
                } else { _=session.receive(message) }
                resume()
            }
            session.start()
        } catch { errors.update{$0.append("viewer init \(error)")} }
    }
    defer { viewerSession.get()?.stop();hostSession.get()?.stop();client.close("test done");peers.get().forEach{$0.close("test done")};listener.cancel() }
    client.start()
    if applicationOnly {
        try wait(pickerRequest, "Viewer did not request media while choosing an app")
        guard let host = hostSession.get() else { throw Failure(message: "Missing picker host") }
        host.sendVideo(packet(0, idr: true))
        try wait(discarded, "Pre-selection frame was not discarded")
        try require(committed.wait(timeout: .now() + .milliseconds(250)) == .timedOut &&
                    prepared.get() == 0 && pickerTraffic.get().isEmpty,
                    "Negotiation or unbound video escaped the app picker")
        host.applicationSelected()
        host.applicationSelected()
    }
    if legacy {
        try wait(committed,"Legacy first frame was not delivered")
        let suspended=DispatchSemaphore(value:0)
        hostSession.get()?.suspendForConfiguration { suspended.signal() }
        try wait(suspended,"Legacy configuration suspend did not complete")
        try require(prepared.get()==0,"Legacy configuration entered the new media hold")
        hostSession.get()?.updateSettings(StreamSettings(longestEdge:1920,framesPerSecond:30,megabits:8))
        hostSession.get()?.resumeAfterConfiguration()
        hostSession.get()?.sendVideo(nextPacket(true))
        try wait(committed,"Legacy video froze after configuration")
        hostSession.get()?.setPaused(true)
        hostSession.get()?.setPaused(false)
        let resumedPacket = nextPacket(true)
        if let host = hostSession.get() {
            Task {
                await host.resumeAfterConfiguration(sending: resumeResult) {
                    host.sendVideo(resumedPacket)
                }
            }
        }
        try wait(committed,"Legacy video froze after pause and resume")
        try require(prepared.get()==0 && decoded.get().count==3,"Legacy path invoked media recovery or lost frames")
        try require(legacyNotices.get() == 1, "Legacy video must emit a single first-send notice")
        try require(resumeResultSeen.get() && errors.get().isEmpty, "Legacy resume order failed: \(errors.get())")
        return
    }
    if stopCandidate {
        try wait(candidateSeen,"Candidate IDR never reached decoder")
        viewerSession.get()?.stop();hostSession.get()?.stop()
        lateDecode.get()?(true)
        let checked=DispatchSemaphore(value:0)
        DispatchQueue.global().asyncAfter(deadline:.now()+0.2) { checked.signal() }
        try wait(checked,"Cancellation fence did not settle")
        try require(committedCount.get()==0,"A late decoder callback committed after stop")
        try require(viewerTrace.get().last?.failure == .cancelled, "Stop lost the outstanding candidate")
        return
    }
    try wait(committed,"No committed media stream; states \(states.get()), errors \(errors.get())",seconds:10)
    try wait(pathStable,"Committed path state was not published")
    try wait(hostResumed,"Initial host commit did not resume")
    func requireMatchedCommit() throws {
        guard let a = viewerTrace.get().last(where: { $0.phase == .committed }),
              let b = hostTrace.get().last(where: { $0.phase == .committed }) else {
            throw Failure(message: "Missing committed path diagnostics")
        }
        try require(a.connectionID == b.connectionID && a.epoch == b.epoch && a.cause != nil && a.cause == b.cause
                    && a.path == b.path && a.decodeAge != nil && a.videoAge != nil,
                    "Media endpoints disagree on committed transition or progress: \(a), \(b)")
    }
    try requireMatchedCommit()
    if delayedDatagramBinding {
        try require(states.get().last == "TCP 视频" && pathSwitches.get().count == 1,
                    "Video did not start on TCP while the UDP binding was pending")
        bindingReady.update { $0 = true }
        try wait(committed, "A late UDP binding did not promote video", seconds: 5)
        try wait(pathStable, "Late UDP selection never committed")
        try wait(hostResumed, "Host did not resume after promotion")
        try require(states.get().last == "UDP 视频" && pathSwitches.get().count == 2,
                    "A late UDP binding interrupted video or failed to switch")
    }
    try require(patchesAgreed.get() == (patchHost && patchViewer), "Scroll patch negotiation did not match both endpoints")
    Thread.sleep(forTimeInterval:0.1)
    let expected = udp ? "UDP 视频" : auxiliary ? "TCP 视频" : "TCP 兼容模式"
    try require(states.get().contains(expected),
                "wrong selected path \(states.get()), switches \(pathSwitches.get()), video attempts \(videoAttempts.get()), errors \(errors.get())")
    if interruptVideoBinding {
        try require(videoAttempts.get() == 2 && pathSwitches.get().count == 1,
                    "Interrupted video binding did not recover in exactly one retry")
    }
    if !auxiliary { try require(videoAttempts.get() <= 2, "Unavailable video channel retried more than once") }
    let firstCause: MediaSwitchCause = udp ? .policy(.initialProbe) : .initial
    try require(pathSwitches.get().contains{ $0.0 == expected && $0.1 == firstCause },"Initial path switch did not report its cause \(pathSwitches.get())")
    try require(!decoded.get().isEmpty,"No decoded media frame")
    try require(localRoutes.get() == [false] && !client.isLocalNetwork,
                "A connected loopback route was not explicitly classified as non-LAN: \(localRoutes.get())")
    if inspectRoundTrip {
        if udp {
            let deadline = SessionClock.now + 4
            while !roundTripSamples.get().contains(where: { $0.roundTripMilliseconds.map { $0.isFinite && $0 > 0 && $0 < 1_000 } == true }),
                  SessionClock.now < deadline {
                try wait(roundTripSampled, "Media route did not publish its first RTT sample", seconds: 2)
            }
            try require(roundTripSamples.get().contains { $0.roundTripMilliseconds.map { $0.isFinite && $0 > 0 && $0 < 1_000 } == true },
                        "Authenticated UDP pongs did not provide measured RTT")
        } else {
            try wait(roundTripSampled,"Media route did not publish its first RTT sample",seconds:3)
            try require(roundTripSamples.get().allSatisfy { $0.roundTripMilliseconds == nil },
                        "Initial TCP RTT used an unmeasured default estimate")
            let before=roundTripSamples.get().count
            viewerSession.get()?.recordControlRoundTrip(milliseconds:200)
            for invalid in [-1.0, .nan, .infinity, 60_001] { viewerSession.get()?.recordControlRoundTrip(milliseconds:invalid) }
            func counted() -> Int? { roundTripSamples.get().indices.first { $0 >= before && roundTripSamples.get()[$0].roundTripMilliseconds == 200 } }
            let deadline=SessionClock.now+5
            while counted().map({ roundTripSamples.get().count <= $0+1 }) ?? true, SessionClock.now<deadline {
                try wait(roundTripSampled,"RTT observation stopped before the window after the control RTT",seconds:2)
            }
            let samples=roundTripSamples.get()
            guard let index=counted() else { throw Failure(message:"Valid control RTT was lost or overwritten by an invalid observation") }
            try require(samples[before..<index].allSatisfy { $0.roundTripMilliseconds == nil },
                        "An invalid control RTT reached the media sample")
            try require(samples.count>index+1 && samples[index+1].roundTripMilliseconds == nil,
                        "One control RTT counted in more than the sample window it arrived in")
        }
    }
    if delayedDecode {
        try wait(delayedFrameDone, "A delayed complete frame did not finish decoding")
        Thread.sleep(forTimeInterval: 0.3)
        try require(committedCount.get() == 1 && !states.get().contains("正在恢复画面"),
                    "A 350 ms complete-frame decode restarted the media stream: \(states.get())")
    }
    if stalledDecode {
        try wait(stalledFrameSeen, "The stalled P-frame never reached the decoder")
        try require(committed.wait(timeout: .now() + 0.5) == .timedOut,
                    "A stalled complete frame still used the short delivery deadline")
        try wait(committed, "A stalled decoder disabled finite recovery", seconds: 7)
        try wait(pathStable, "Recovered TCP state was not published")
        lateDecode.get()?(true)
        Thread.sleep(forTimeInterval: 0.2)
        try require(committedCount.get() == 2 && states.get().last == expected,
                    "Stall recovery or a late decode caused repeated stream commits")
        try require(pathSwitches.get().count == 1, "A same-path recovery was reported as a route change \(pathSwitches.get())")
    }
    if prepareHook == .boundStream {
        try require(prepared.get() == 0 && streamPreparations.get().count == 1,
                    "The optional stream hook did not replace default candidate preparation")
    }
    if overlapPrepare { try require(overlapSent.get() && prepared.get()==1 && committedCount.get()==1,"Overlapping prepare replaced the current transaction") }
    if rejectFirst { try require(prepared.get()>=2,"transient capture readiness did not retry") }
    if auxiliary {
        viewerSession.get()?.sendReliableData(Message(.clipboardCancel,Data([1,2,3])))
        try wait(dataDone,"Bound bulk data was not delivered")
    }
    if managedIdle {
        guard let host = hostSession.get(), let control = hostControl.get(), let original = currentStream.get() else {
            throw Failure(message: "Missing managed desktop session")
        }
        let now = ContinuousClock.now
        let proofRoot = ProcessInfo.processInfo.environment["QUIETDESK_IDLE_PROOF_ROOT"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        func peerProof(_ name: String) throws -> Data {
            guard let proofRoot else { throw Failure(message: "Missing proof coordination directory") }
            let file = proofRoot.appendingPathComponent(name)
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                if let contents = try? Data(contentsOf: file) { return contents }
                Thread.sleep(forTimeInterval: 0.02)
            }
            throw Failure(message: "Timed out waiting for \(name)")
        }
        let lock = ManagedDesktopIdleLock(seconds: 15, now: now)
        managedGate.update { $0 = lock }
        Thread.sleep(forTimeInterval: 15)
        let challenge = managedGate.modify { gate -> UUID? in
            gate?.evaluate(at: .now)
            return gate?.challenge
        }
        guard let challenge else { throw Failure(message: "Idle deadline did not create a challenge") }
        let captured = decoded.get().count
        host.sendVideo(nextPacket(false))
        try require(managedStatusReceived.wait(timeout: .now() + 0.2) == .timedOut && decoded.get().count == captured,
                    "Host sent a new frame after the deadline before the lock message")
        host.setPaused(true)
        control.send(try Wire.json(.controlStatus, ControlStatus(canControl: false, managedIdleLocked: true)))
        try wait(managedStatusReceived, "Viewer did not receive the managed lock")
        try require(managedStatuses.get().last?.managedIdleLocked == true, "Viewer did not stay locked")
        if let proofRoot {
            try Data(challenge.uuidString.lowercased().utf8).write(to: proofRoot.appendingPathComponent("challenge"), options: .atomic)
            let recovery = try JSONDecoder().decode(ManagedDesktopRecovery.self, from: peerProof("recovery"))
            try require(recovery.challenge == challenge, "Service returned a different recovery challenge")
            control.send(try Wire.json(.controlStatus, ControlStatus(canControl: false, managedIdleLocked: true, managedRecovery: recovery)))
            try wait(managedStatusReceived, "Viewer did not receive the recovery route")
            try require(managedStatuses.get().last?.managedRecovery == recovery &&
                        managedStatuses.get().last?.managedIdleLocked == true,
                        "Viewer did not stay locked with the same recovery route")
            try exercise(udp: false, auxiliary: true, rejectFirst: false, reconfigure: false)
            try require(managedStatuses.get().last?.managedIdleLocked == true,
                        "Personal desktop media changed the managed desktop's lock")
            print("PASS personal desktop media while the managed desktop was locked")
            try Data().write(to: proofRoot.appendingPathComponent("recovery-received"), options: .atomic)
            let verified = try peerProof("verified")
            let verifiedGrant = try JSONDecoder().decode(UUID.self, from: verified)
            try require(verifiedGrant == recovery.grantId,
                        "Verification was not for the grant announced to the viewer")
        }
        let resumed = managedGate.modify { $0?.resume(challenge: challenge, at: .now) == true }
        try require(resumed, "Host gate rejected the matching synthetic proof")
        control.send(try Wire.json(.controlStatus, ControlStatus(canControl: true, managedIdleLocked: false, managedInputEpoch: challenge)))
        host.setPaused(false)
        try wait(managedStatusReceived, "Viewer did not receive the managed recovery")
        try require(managedStatuses.get().last?.managedInputEpoch == challenge, "Viewer received the wrong input epoch")
        try wait(committed, "Managed recovery did not commit a new stream")
        try require(currentStream.get() != original, "Managed recovery reused the pre-lock stream")
    }
    if pauseResume {
        viewerSession.get()?.setPaused(true)
        let suspended=DispatchSemaphore(value:0)
        hostSession.get()?.suspendForConfiguration { suspended.signal() }
        try wait(suspended,"Pause did not suspend")
        hostSession.get()?.setPaused(true)
        let checked=DispatchSemaphore(value:0)
        DispatchQueue.global().asyncAfter(deadline:.now()+1.2) { checked.signal() }
        try wait(checked,"Pause observation did not settle")
        try require(committedCount.get()==1,"Paused media switched paths or committed a candidate")
        guard let host = hostSession.get(), let before = currentStream.get() else {
            throw Failure(message: "Missing paused host or committed stream")
        }
        host.setPaused(false)
        Task {
            await host.resumeAfterConfiguration(sending: resumeResult) {
                // Hold this queue turn until the peer has submitted the viewer's response.
                if immediatePrepare.wait(timeout: .now() + 2) != .success {
                    errors.update { $0.append("Viewer did not prepare immediately after the resume result") }
                }
            }
        }
        try wait(committed,"Resume did not recover with a fresh IDR")
        try wait(pathStable,"Resumed path state was not published")
        try wait(hostResumed,"Resumed host commit did not resume")
        try require(currentStream.get()?.transportEpoch == before.transportEpoch + 1,
                    "The first recovery transaction was rejected and retried")
        try require(states.get().last=="UDP 视频","Pause caused a false TCP fallback")
    }
    if pathFailure {
        viewerSession.get()?.networkPathChanged()
        try wait(committed,"UDP path failure did not commit TCP",seconds:4)
        try wait(pathStable,"Fallback path state was not published")
        try require(states.get().last=="TCP 视频","UDP path failure selected the wrong fallback")
        try require(pathSwitches.get().last?.0=="TCP 视频","UDP fallback did not report its route change \(pathSwitches.get())")
        try wait(hostResumed, "Missing host commit on fallback")
        try requireMatchedCommit()
        try require(viewerTrace.get().contains { $0.phase == .retryScheduled && $0.cause == .policy(.noPong)
                    && $0.retryMilliseconds == 30_000 && $0.pongAge != nil && $0.videoAge != nil && $0.decodeAge != nil },
                    "Fallback lost the cause, last media progress or cooldown")
        if restoreUDP {
            let fallbackTime=SessionClock.now
            try wait(committed,"Healthy UDP did not recover after cooldown",seconds:37)
            try wait(pathStable,"Recovered UDP state was not published")
            try require(states.get().last=="UDP 视频","Recovered path was not UDP")
            try require(pathSwitches.get().last.map{ $0.0=="UDP 视频" && $0.1 == .policy(.recoveryProbe) } == true,"UDP recovery did not report its probe cause \(pathSwitches.get())")
            try require(SessionClock.now-fallbackTime>=29,"UDP recovery ignored its cooldown")
        }
    }
    if sendBacklog {
        try require(backlogChanges.get().isEmpty, "The startup IDR engaged the brake by itself")
        let startedAt = SessionClock.now
        sequence.update { $0 += 1 }
        hostSession.get()?.sendVideo(packet(sequence.get(), idr: false, payloadBytes: 512 * 1024))
        hostSession.get()?.sendVideo(nextPacket(false))
        try wait(backlogEngaged, "Queued prediction frames did not engage the brake within a second", seconds: 0.8)
        try wait(backlogReleased, "The drained send queue did not release the brake", seconds: 3)
        try require(SessionClock.now - startedAt >= 1 && backlogChanges.get() == [true, false]
                    && committedCount.get() == 1 && decoded.get().last == UInt64(sequence.get()),
                    "The send queue did not drain on the same stream or the brake oscillated")
        try require(!admission.get().contains(1), "Fast stream inherited the low-rate window")
        let low = StreamSettings(longestEdge: 1920, framesPerSecond: 60, megabits: 2)
        hostSession.get()?.updateSettings(low, restartsStream: false)
        viewerSession.get()?.updateSettings(low, restartsStream: false)
        let number = sequence.modify { $0 += 1; return $0 }
        pacedSequence.update { $0 = number }
        hostSession.get()?.sendVideo(packet(number, idr: false, payloadBytes: 64 * 1024))
        try wait(pacedAck, "A paced prediction did not return its credit", seconds: 2)
        let windows = admission.get()
        try require(windows.filter { $0 == 1 }.count == 1 && (windows.last ?? 0) > 1
                    && decoded.get().last == UInt64(number) && committedCount.get() == 1,
                    "Pacer did not limit and reopen the capture window on the same stream: \(windows)")

        // Queue the drop directly after the sends. Serial submission leaves
        // most of this prediction and the next small one behind the pacer.
        let before = prepared.get()
        hostSession.get()?.updateSettings(settings, restartsStream: false)
        viewerSession.get()?.updateSettings(settings, restartsStream: false)
        let large = sequence.modify { $0 += 1; return $0 }
        let tail = sequence.modify { $0 += 1; return $0 }
        pacedSequence.update { $0 = tail }
        hostSession.get()?.sendVideo(packet(large, idr: false, payloadBytes: 300_000))
        hostSession.get()?.sendVideo(packet(tail, idr: false))
        let slower = StreamSettings(longestEdge: 1920, framesPerSecond: 60, megabits: 4)
        hostSession.get()?.updateSettings(slower, restartsStream: false)
        viewerSession.get()?.updateSettings(slower, restartsStream: false)
        try wait(pacedAck, "Rate change stranded the queued tail", seconds: 3)
        try require(Array(decoded.get().suffix(2)) == [UInt64(large), UInt64(tail)]
                    && committedCount.get() == 1 && prepared.get() == before,
                    "A live slowdown expired the partially sent prediction or its successor")
    }
    if liveBitrate {
        let commitsBefore=committedCount.get(), preparedBefore=prepared.get(), decodedBefore=decoded.get().count
        let lower=StreamSettings(longestEdge:1920,framesPerSecond:60,megabits:6)
        hostSession.get()?.updateSettings(lower,restartsStream:false)
        viewerSession.get()?.updateSettings(lower,restartsStream:false)
        for _ in 0..<40 {
            hostSession.get()?.recordComputeTiming(encodeMilliseconds:3)
            hostSession.get()?.sendVideo(nextPacket(false))
            Thread.sleep(forTimeInterval:0.05)
        }
        let deliveryDeadline = SessionClock.now + 4
        while true {
            if deliverySampled.wait(timeout: .now() + 0.05) == .success { break }
            guard SessionClock.now < deliveryDeadline else {
                throw Failure(message: "Host frame delivery timing did not reach a viewer sample")
            }
            hostSession.get()?.recordComputeTiming(encodeMilliseconds: 3)
            hostSession.get()?.sendVideo(nextPacket(false))
        }
        try require(committedCount.get()==commitsBefore && prepared.get()==preparedBefore,"A bitrate-only change restarted the stream")
        try require(decoded.get().count>=decodedBefore+30,"Predicted frames stopped after a live bitrate change")
        try require(errors.get().isEmpty,"Live bitrate change failed: \(errors.get())")
    }
    if reconfigure {
        let suspended=DispatchSemaphore(value:0)
        hostSession.get()?.suspendForConfiguration { suspended.signal() }
        try wait(suspended,"Configuration did not suspend")
        hostSession.get()?.sendVideo(nextPacket(false))
        hostSession.get()?.updateSettings(StreamSettings(longestEdge:1920,framesPerSecond:30,megabits:8))
        hostSession.get()?.resumeAfterConfiguration()
        try wait(committed,"Configuration did not commit a fresh epoch")
        try wait(pathStable,"Reconfigured path state was not published")
        try wait(hostResumed,"Reconfigured host commit did not resume")
        try require(committedCount.get()>=2,"Configuration reused the old epoch")
        if failRecoveryCandidate {
            try require(rejectedCandidate.get() && prepared.get()>=4,"A failed post-IDR candidate did not recover through a fresh preparation")
            try require(reductions.get().filter{$0 == .decoder}.count==1 && !reductions.get().contains(.network),"Decoder rejection was misclassified as network failure or counted twice")
            try require(states.get().last=="UDP 视频","Decoder rejection incorrectly forced TCP")
        }
    }
    if schedulingStall {
        guard let host = hostSession.get(), let control = hostControl.get() else { throw Failure(message:"Missing scheduling fixture host") }
        Thread.sleep(forTimeInterval:0.3)
        stallDatagrams.update{$0=0};stallNextFrame.update{$0=true}
        host.sendVideo(nextPacket(false))
        try wait(localStallFinished,"No queued fragment exercised the local scheduling stall")
        try wait(committed,"Local stall did not establish a fresh reference chain")
        try wait(pathStable,"Local-stall recovery did not publish its path")
        try wait(hostResumed,"Local-stall recovery did not resume the host")
        Thread.sleep(forTimeInterval:1.1)
        for _ in 0..<2 {
            guard let stream = currentStream.get() else { throw Failure(message:"Missing post-stall stream") }
            control.send(try MediaControl(.recover,sessionID:stream.sessionID,transportEpoch:stream.transportEpoch,
                                         codecEpoch:stream.codecEpoch,mediaFailure:true).message())
            try wait(committed,"Post-stall delivery recovery did not commit")
            try wait(pathStable,"Post-stall path did not settle")
            try wait(hostResumed,"Post-stall host did not resume")
            Thread.sleep(forTimeInterval:0.3)
        }
        try require(states.get().last == "UDP 视频" && pathSwitches.get().count == 1 && committedCount.get() == 4,
                    "Local scheduling stall was counted as a network interruption: \(states.get())")
    }
    if retryHints {
        guard let control = hostControl.get(), let original = currentStream.get() else { throw Failure(message:"Missing interrupted stream") }
        for copy in 0..<3 {
            Thread.sleep(forTimeInterval:0.3)
            while hintRetryRejected.wait(timeout: .now()) == .success {}
            control.send(try MediaControl(.recover,sessionID:original.sessionID,transportEpoch:original.transportEpoch,
                                         codecEpoch:original.codecEpoch,mediaFailure:true).message())
            try wait(hintRetryRejected,"Duplicate hint did not reach a rejected recovery prepare")
            if copy > 0 { try require(currentStream.get() == original,"Rejected prepare changed the active stream") }
        }
        allowHintRecovery.update { $0 = true }
        try wait(committed,"Recovery did not resume after rejected prepares")
        try wait(pathStable,"Recovered path was not published")
        try wait(hostResumed,"Recovered host did not resume after rejected prepares")
        try require(states.get().last == "UDP 视频" && pathSwitches.get().count == 1 && committedCount.get() == 2,
                    "Hints for one active stream exhausted the playback failure budget: \(states.get())")
    }
    if recoveries {
        guard let control = hostControl.get() else { throw Failure(message:"Missing fixture host control") }
        for round in 1...4 {
            guard let stream = currentStream.get() else { throw Failure(message:"Missing committed stream") }
            Thread.sleep(forTimeInterval:0.3)
            for copy in 0..<(duplicateHints && round == 1 ? 3 : 1) {
                if copy > 0 { Thread.sleep(forTimeInterval:0.3) }
                control.send(try MediaControl(.recover,sessionID:stream.sessionID,transportEpoch:stream.transportEpoch,
                                             codecEpoch:stream.codecEpoch,mediaFailure:deliveryHints && (!duplicateHints || round <= 2) ? true : nil).message())
            }
            try wait(committed,"Repeated recovery did not commit round \(round)")
            try wait(pathStable,"Repeated recovery did not publish its path")
            try wait(hostResumed,"Repeated recovery did not resume the host")
            let expectedPath = deliveryHints && !duplicateHints && recoveryConfiguration != .restart && round >= 3 ? "TCP 视频" : "UDP 视频"
            try require(states.get().last == expectedPath,"Recovery misclassified normal reconfiguration, duplicate hints or failed playback: \(states.get())")
            if round == 2, recoveryConfiguration != .none {
                guard let host = hostSession.get(), let viewer = viewerSession.get() else { throw Failure(message:"Missing configuration sessions") }
                let updated = StreamSettings(longestEdge:1920,framesPerSecond:recoveryConfiguration == .restart ? 30 : 60,
                                             megabits:recoveryConfiguration == .unchanged ? 12 : 8)
                if recoveryConfiguration == .restart {
                    Thread.sleep(forTimeInterval:0.3)
                    let suspended = DispatchSemaphore(value:0)
                    host.suspendForConfiguration { suspended.signal() }
                    try wait(suspended,"Host configuration did not suspend")
                    host.updateSettings(updated)
                    viewer.updateSettings(updated)
                    host.resumeAfterConfiguration()
                    try wait(committed,"Configuration after interrupted playback did not commit")
                    try wait(pathStable,"Configuration path was not published")
                    try wait(hostResumed,"Configuration did not resume the host")
                } else {
                    host.updateSettings(updated,restartsStream:false)
                    viewer.updateSettings(updated,restartsStream:false)
                }
            }
        }
        try require(committedCount.get() == (recoveryConfiguration == .restart ? 6 : 5),"Repeated or stale delivery hints created extra stream commits")
        let switches = pathSwitches.get()
        let fallsBack = deliveryHints && !duplicateHints && recoveryConfiguration != .restart
        try require(switches.count == (fallsBack ? 2 : 1),"Normal or duplicated recovery hints exhausted the UDP interruption budget")
        if fallsBack {
            try require(switches.last?.1 == .policy(.networkDegraded),"Repeated delivery failures omitted their fallback reason")
        }
    }
    if inspectDiagnostics {
        hostSession.get()?.recordComputeTiming(encodeMilliseconds:45)
        viewerSession.get()?.recordComputeTiming(decodeMilliseconds:2)
        // Keep the local decode observation present in whichever viewer window receives the host statistic.
        let computeDeadline = SessionClock.now + 4
        while true {
            if sampledCompute.wait(timeout: .now() + 0.2) == .success { break }
            guard SessionClock.now < computeDeadline else {
                throw Failure(message: "Authenticated host encode timing did not reach the viewer sample")
            }
            viewerSession.get()?.recordComputeTiming(decodeMilliseconds: 2)
        }
        let summaries=diagnostics!.drain()
        let metrics=Set(summaries.map{$0.metric})
        if largeIDR {
            for summary in summaries where [.mediaExpired,.mediaRecovery,.mediaReassembly,.mediaSwitch].contains(summary.metric) {
                print("LARGE",summary.metric.rawValue,"count",summary.count,"max",summary.maximum,"frame",summary.worstIdentifier ?? 0)
            }
        }
        for expected: PerformanceMetric in [.mediaRoundTrip,.mediaSwitch,.mediaTransport,.mediaDatagramSentBytes,.mediaDatagramReceivedBytes,.mediaReassembly] {
            try require(metrics.contains(expected),"Missing observable media diagnostic \(expected)")
        }
    }
    if largeIDR { try require(committedCount.get()==1 && prepared.get()==1,"A decoded large IDR unnecessarily restarted its reference chain") }
    if prepareHook != .unchecked {
        let committedStreams = streamCommits.get()
        try require(committedStreams.count == 2 && streamVideos.get() == committedStreams,
                    "Configuration did not decode and commit one IDR for each media generation")
        try require(committedStreams[0].sessionID == committedStreams[1].sessionID
                    && committedStreams[1].transportEpoch > committedStreams[0].transportEpoch
                    && committedStreams[1].codecEpoch > committedStreams[0].codecEpoch,
                    "Configuration reused the first prepared stream identity")
        if prepareHook == .boundStream {
            try require(streamPreparations.get() == committedStreams && streamBindings.get() == committedStreams,
                        "Prepared, bound, decoded and committed stream identities diverged")
            try require(prepared.get() == 1, "Configuration hold bypassed default recovery or stream preparation ran twice")
        } else {
            try require(prepared.get() == 3 && streamPreparations.get().isEmpty && streamBindings.get().isEmpty,
                        "Absent optional stream hook changed default candidate/configuration recovery behavior")
        }
    }
    if inspectRoundTrip {
        let paths = reportPaths.get()
        let expected: MediaSession.Path = udp ? .udp : auxiliary ? .tcp : .shared
        try require(paths.first == .preparing && paths.last == .committed(expected, relayedUDP: false),
                    "Report did not distinguish preparation and the committed media path: \(paths)")
        if udp {
            try wait(reportResumeFrame, "Initial post-commit UDP P-frame did not reach the viewer")
            try require(reportFragments.get().trial == 1 && reportFragments.get().committed == 1,
                        "Initial IDR and P-frame were not attributed to the trial and committed paths")
            hostSession.get()?.sendVideo(nextPacket(false))
            try wait(reportTailFrame, "Final UDP frame did not reach the viewer")
            let final = reportFragments.get()
            try require(final.trial == 1 && final.committed == 2 && final.lost == 0,
                        "Final UDP fragment was missing from the report at frame delivery")
            try wait(reportPongSeen, "Report missed authenticated post-commit UDP pongs", seconds: 3)
            let measured = reportRoundTrips.get()
            try require(!measured.isEmpty && measured.allSatisfy { (0..<1_000).contains($0) },
                        "Report missed authenticated post-commit UDP pongs")
        } else {
            try require(reportRoundTrips.get().isEmpty && reportFragments.get().trial + reportFragments.get().committed == 0,
                        "TCP exposed UDP RTT or fragment counts")
        }
    }
    try require(errors.get().isEmpty,"Session reported errors: \(errors.get())")
}
@main struct MediaSessionChecks {
 static func main() {
  var passed=0,failed=0
  func run(_ name: String, _ body: () throws -> Void) {
   if let index = CommandLine.arguments.firstIndex(of:"--match"), index+1 < CommandLine.arguments.count,
      !name.contains(CommandLine.arguments[index+1]) { return }
   if CommandLine.arguments.contains("--recovery-only") && !name.contains("Recovery accounting") { return }
   if CommandLine.arguments.contains("--large-only") && !name.contains("512 KiB") { return }
   if CommandLine.arguments.contains("--prepare-only") && !name.contains("onPrepare") { return }
   if CommandLine.arguments.contains("--local-network-only") && !name.contains("Local-network") { return }
   do { try body();passed += 1;print("PASS",name) }
   catch { failed += 1;print("FAIL",name,error) }
  }
  run("Malformed media session factories reject before networking") {
    let key=try PairingKey.generate()
    let peer=Peer(connection:NWConnection(host:"127.0.0.1",port:1,using:SecureTransport.parameters(key:key)))
    defer { peer.close("test unused") }
    do { _=try MediaSession.host(control:peer,key:key,port:0,settings:StreamSettings()) }
    catch {
      do { _=try MediaSession.viewer(control:peer,key:key,host:"",port:1,settings:StreamSettings()) }
      catch { return }
      throw Failure(message:"Empty media destination was accepted")
    }
    throw Failure(message:"Zero media port was accepted")
  }
  run("Stopped media settles only its own display reconfiguration waiters") {
    let key = try PairingKey.generate()
    func makeHost() throws -> (MediaSession, Peer) {
        let control = Peer(connection: NWConnection(host: "127.0.0.1", port: 1, using: .tcp))
        return (try MediaSession.host(control: control, key: key, port: 1, settings: .init(), udpEnabled: false), control)
    }
    var (old, oldControl): (MediaSession?, Peer) = try makeHost()
    let (other, otherControl) = try makeHost()
    defer { old?.stop(); other.stop(); oldControl.close(); otherControl.close() }
    let request = try MediaControl(.request).message()
    let preparing = DispatchSemaphore(value: 0)
    let oldPreparation = Box<((Bool) -> Void)?>(nil)
    let otherPreparation = Box<((Bool) -> Void)?>(nil)
    let oldCompleted = DispatchSemaphore(value: 0)
    let otherCompleted = DispatchSemaphore(value: 0)
    let oldRetired = DispatchSemaphore(value: 0)
    old?.onDatagramPathRetired = { oldRetired.signal() }
    old?.onPrepareRecovery = { let complete = $0; oldPreparation.update { $0 = complete }; preparing.signal() }
    other.onPrepareRecovery = { let complete = $0; otherPreparation.update { $0 = complete }; preparing.signal() }
    _ = old?.receive(request)
    _ = other.receive(request)
    old?.suspendForConfiguration { oldCompleted.signal() }
    other.suspendForConfiguration { otherCompleted.signal() }
    try wait(preparing, "First suspension never reached the capture boundary")
    try wait(preparing, "Second suspension never reached the capture boundary")

    old?.stop()
    old = nil
    try wait(oldRetired, "Releasing the owner skipped the media stop")
    try wait(oldCompleted, "Stopping left a display reconfiguration suspended")
    oldPreparation.get()?(true)
    oldPreparation.get()?(false)
    try require(otherCompleted.wait(timeout: .now()) == .timedOut, "Old completion affected the live session")
    try require(oldCompleted.wait(timeout: .now()) == .timedOut, "Late completion ran a second time")
    otherPreparation.get()?(true)
    try wait(otherCompleted, "The live session did not finish its own display change")
  }
  run("Stopped media forwards late auxiliary traffic exactly once") {
    let key=try PairingKey.generate()
    for role in [MediaChannelRole.video, .bulk] {
        let parent: TrafficMeter, meter: TrafficMeter, initial: TrafficSnapshot
        do {
            // Never start these connections: live control/UDP completions would also change the parent
            // between snapshots, even after the media queue has stopped. Install the real relay instead.
            let control=Peer(connection:NWConnection(host:"127.0.0.1",port:1,using:SecureTransport.parameters(key:key)))
            let auxiliary=Peer(connection:NWConnection(host:"127.0.0.1",port:1,using:SecureTransport.parameters(key:key)))
            let session=try MediaSession.host(control:control,key:key,port:1,settings:StreamSettings())
            defer { session.stop();auxiliary.close("test done");control.close("test done") }
            parent=control.trafficMeter;meter=auxiliary.trafficMeter
            parent.record(sentBytes:100,receivedBytes:200)
            meter.record(sentBytes:5,receivedBytes:9)
            initial=meter.snapshot()
            session.acceptAuxiliary(auxiliary,role:role)
            try require(parent.snapshot().totals == TrafficTotals(sentBytes:105,receivedBytes:209),
                        "Existing auxiliary traffic was not relayed exactly once")
            let stopped=DispatchSemaphore(value:0)
            session.stop()
            session.suspendForConfiguration { stopped.signal() }
            try wait(stopped,"Stopped host media did not settle")
            auxiliary.queue.sync {}
        }
        meter.record(sentBytes:7,receivedBytes:11)
        let after=parent.snapshot().totals
        try require(after == TrafficTotals(sentBytes:112,receivedBytes:220),
                    "Late auxiliary completion was lost or double-counted in parent traffic: \(after)")
        guard let replay=meter.onUpdate else { throw Failure(message:"Stopped auxiliary meter lost its traffic relay") }
        replay(meter.snapshot())
        replay(initial)
        try require(parent.snapshot().totals == after,"Repeated or older auxiliary snapshots changed parent traffic")
        meter.record(sentBytes:13,receivedBytes:17)
        try require(parent.snapshot().totals == TrafficTotals(sentBytes:125,receivedBytes:237),
                    "Replaying an old snapshot changed the next late auxiliary delta")
    }
  }
  if !CommandLine.arguments.contains("--skip-network") {
   run("Late dial-back binding starts on TCP and commits verified UDP without reconnecting") {
       try exercise(udp: true, auxiliary: true, rejectFirst: false, reconfigure: false, delayedDatagramBinding: true)
   }
   run("Local-network classification excludes loopback UDP and reports authenticated RTT") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,inspectRoundTrip:true) }
   run("Local-network classification excludes loopback TCP and counts a control RTT only in its own window") { try exercise(udp:false,auxiliary:true,rejectFirst:false,reconfigure:false,inspectRoundTrip:true) }
   run("Local-network classification excludes framed shared loopback TCP and samples fresh control RTT") { try exercise(udp:false,auxiliary:false,rejectFirst:false,reconfigure:false,inspectRoundTrip:true) }
   run("Apps-only defers media, drops legacy frames and binds the first app stream") {
       try exercise(udp: false, auxiliary: true, rejectFirst: false, reconfigure: true,
                    prepareHook: .boundStream, applicationOnly: true)
   }
   run("Optional onPrepareStream binds each exact generation before candidate video and commit") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:true,prepareHook:.boundStream) }
   run("Absent onPrepareStream preserves default onPrepareRecovery for candidates and configuration hold") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:true,prepareHook:.fallback) }
   run("Legacy peers keep configuration and pause recovery unchanged") { try exercise(udp:false,auxiliary:false,rejectFirst:false,reconfigure:false,legacy:true) }
   run("Recovery accounting keeps repeated legacy reconfiguration on UDP") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,recoveries:true) }
   run("Recovery accounting falls back after three negotiated playback delivery failures") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,recoveries:true,deliveryHints:true) }
   run("Recovery accounting counts repeated and stale hints only once per committed stream") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,recoveries:true,deliveryHints:true,duplicateHints:true) }
   run("Recovery accounting clears pre-configuration interruptions at the viewer's applied restart") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,recoveries:true,deliveryHints:true,recoveryConfiguration:.restart) }
   run("Recovery accounting preserves delivery failures across unchanged settings") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,recoveries:true,deliveryHints:true,recoveryConfiguration:.unchanged) }
   run("Recovery accounting preserves delivery failures across a live bitrate change") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,recoveries:true,deliveryHints:true,recoveryConfiguration:.bitrate) }
   run("Recovery accounting deduplicates an active stream while rejected candidates wait to retry") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,deliveryHints:true,retryHints:true) }
   run("Recovery accounting excludes old deadlines after a local scheduling stall") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,deliveryHints:true,schedulingStall:true) }
   run("UDP first choice, bulk binding and configuration cutover") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:true) }
   run("TCP-only choice uses its independent media connection") { try exercise(udp:false,auxiliary:true,rejectFirst:false,reconfigure:false) }
   run("Independent TCP tolerates a 350 ms complete-frame decode without recovery") { try exercise(udp:false,auxiliary:true,rejectFirst:false,reconfigure:false,delayedDecode:true) }
   run("Shared TCP tolerates a 350 ms complete-frame decode without recovery") { try exercise(udp:false,auxiliary:false,rejectFirst:false,reconfigure:false,delayedDecode:true) }
   run("Reassembled UDP tolerates a 350 ms complete-frame decode without recovery") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,delayedDecode:true) }
   run("Stalled TCP decode still recovers once and fences its late callback") { try exercise(udp:false,auxiliary:true,rejectFirst:false,reconfigure:false,stalledDecode:true) }
   run("Auxiliary refusal falls back to framed shared TCP") { try exercise(udp:false,auxiliary:false,rejectFirst:false,reconfigure:false) }
   run("Transient capture readiness retries UDP") { try exercise(udp:true,auxiliary:true,rejectFirst:true,reconfigure:false) }
   run("Aborting after candidate IDR requires a fresh epoch and IDR") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:true,failRecoveryCandidate:true) }
   run("Pause and resume preserve UDP and establish a fresh epoch") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,pauseResume:true) }
   run("Managed idle control status precedes media recovery") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,managedIdle:true) }
   run("Running UDP path failure commits TCP and returns after cooldown") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,pathFailure:true,restoreUDP:true) }
   run("Overlapping prepare preserves current transaction and future epochs") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:true,overlapPrepare:true) }
   run("512 KiB IDR is paced, reassembled and committed byte-for-byte") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,inspectDiagnostics:true,largeIDR:true) }
   run("Observable diagnostics and authenticated compute samples") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,inspectDiagnostics:true) }
   run("A bitrate-only change keeps the UDP stream and reports host frame delivery") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,liveBitrate:true) }
   run("A bitrate-only change keeps the TCP stream and reports host frame delivery") { try exercise(udp:false,auxiliary:true,rejectFirst:false,reconfigure:false,liveBitrate:true) }
   run("Persistent UDP send backlog brakes within a second and drains on the same stream") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,largeIDR:true,sendBacklog:true) }
   run("Stopped candidates reject late decode completion") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,stopCandidate:true) }
   run("HEVC frames cross UDP fragments, a configuration cutover and the decode window") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:true,hevc:true,patchHost:true,patchViewer:true) }
   run("A 512 KiB HEVC IDR is paced, reassembled and committed byte-for-byte") { try exercise(udp:true,auxiliary:true,rejectFirst:false,reconfigure:false,largeIDR:true,hevc:true) }
   run("HEVC frames cross the independent TCP media connection") { try exercise(udp:false,auxiliary:true,rejectFirst:false,reconfigure:false,hevc:true,patchHost:true) }
   run("HEVC frames recover an interrupted independent TCP video binding") {
       try exercise(udp:false,auxiliary:true,rejectFirst:false,reconfigure:false,hevc:true,patchHost:true,interruptVideoBinding:true)
   }
   run("HEVC frames cross framed shared TCP") { try exercise(udp:false,auxiliary:false,rejectFirst:false,reconfigure:false,hevc:true,patchViewer:true) }
   run("HEVC packets keep their codec on the legacy video message") { try exercise(udp:false,auxiliary:false,rejectFirst:false,reconfigure:false,legacy:true,hevc:true) }
   run("Authenticated UDP interactive fast lane delivers cursor positions and sequenced pointer moves with TCP fallback") {
       let key = try PairingKey.generate()
       let queue = DispatchQueue(label: "checks.interactive-fast-lane")
       let reservation = try reserveMediaPort()
       let port = reservation.port
       var udpReservation = reservation.socket
       defer { if udpReservation >= 0 { close(udpReservation) } }
       let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: MediaChannelRole.desktopRoles)
       parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
       let listener = try NWListener(using: parameters)
       defer { listener.cancel() }
       let listenReady = DispatchSemaphore(value: 0)
       let listenError = Box<NWError?>(nil)
       let committed = DispatchSemaphore(value: 0)
       let cursorDone = DispatchSemaphore(value: 0)
       let inputDone = DispatchSemaphore(value: 0)
       let hostBox = Box<MediaSession?>(nil)
       let viewerBox = Box<MediaSession?>(nil)
       let peers = Box<[Peer]>([])
       let receivedCursor = Box<CursorPosition?>(nil)
       let receivedInput = Box<RemoteInput?>(nil)
       let reliableDone = DispatchSemaphore(value: 0)
       let reliableKeys = Box<[UInt16]>([])
       let controlInputs = Box<Int>(0)
       let cursorID = UUID()
       listener.newConnectionHandler = { incoming in
           let peer = Peer(connection: incoming)
           peers.update { $0.append(peer) }
           peer.onReady = {
               if let role = MediaSecureTransport.negotiatedRole(on: incoming), role != .control {
                   hostBox.get()?.acceptAuxiliary(peer, role: role)
                   return
               }
               guard let host = try? MediaSession.host(control: peer, key: key, port: port, settings: StreamSettings()) else { return }
               hostBox.update { $0 = host }
               host.onPrepareRecovery = { $0(true) }
               host.onProduceRecoveryFrame = { host.sendVideo(packet(1, idr: true)) }
               host.onInteractiveInput = { input in receivedInput.update { $0 = input }; inputDone.signal() }
               host.onReliableInput = { input in reliableKeys.update { $0.append(input.keyCode) }; reliableDone.signal() }
               peer.onMessageHandled = { message, resume in
                   if message.kind == .input, let input = try? Wire.readJSON(RemoteInput.self, message.payload),
                      input.reliableSequence != nil {
                       controlInputs.update { $0 += 1 }
                       host.reliableInputReceiver.accept(input) { host.onReliableInput?($0) }
                   } else { _ = host.receive(message) }
                   resume()
               }
               host.start()
           }
           peer.start()
       }
       listener.stateUpdateHandler = { state in
           switch state {
           case .ready:
               listenReady.signal()
           case .failed(let error):
               listenError.update { $0 = error }
               listenReady.signal()
           default:
               break
           }
       }
       listener.start(queue: queue)
       try wait(listenReady, "Interactive listener ready")
       if let error = listenError.get() { throw error }
       close(udpReservation); udpReservation = -1
       let client = Peer(connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                                  using: try MediaSecureTransport.tlsParameters(key: key, roles: [.control])))
       client.onReady = {
           guard let viewer = try? MediaSession.viewer(control: client, key: key, host: "127.0.0.1", port: port,
                                                       settings: StreamSettings(), udpEnabled: true) else { return }
           viewerBox.update { $0 = viewer }
           viewer.onVideo = { _, complete in complete(true) }
           viewer.onCommitStream = { _, _ in committed.signal() }
           viewer.onCursorPosition = { pos in receivedCursor.update { $0 = pos }; cursorDone.signal() }
           client.onMessageHandled = { message, resume in _ = viewer.receive(message); resume() }
           viewer.start()
       }
       defer {
           viewerBox.get()?.stop(); hostBox.get()?.stop()
           client.close("done"); peers.get().forEach { $0.close("done") }
       }
       client.start()
       try wait(committed, "Interactive UDP stream did not commit", seconds: 8)
       Thread.sleep(forTimeInterval: 0.05)
       guard let host = hostBox.get(), let viewer = viewerBox.get() else { throw Failure(message: "Missing interactive media sessions") }
       let pos = try CursorPosition(cursorID: cursorID, epoch: 1, sequence: 7, insideDisplay: true, x: 0.25, y: 0.75)
       try require(host.sendCursorPosition(pos), "Committed UDP host rejected cursor datagram fast lane")
       try wait(cursorDone, "Viewer did not receive UDP cursor position")
       try require(receivedCursor.get()?.sequence == 7 && receivedCursor.get()?.x == 0.25, "UDP cursor position payload changed")

       var move = RemoteInput(kind: .move); move.x = 0.4; move.y = 0.6; move.pointerSequence = 99
       try require(viewer.sendInteractiveInput(move), "Committed UDP viewer rejected pointer datagram fast lane")
       try wait(inputDone, "Host did not receive UDP interactive pointer move")
       try require(receivedInput.get()?.pointerSequence == 99 && receivedInput.get()?.x == 0.4, "UDP pointer move payload changed")

       var click = RemoteInput(kind: .down); click.x = 0.4; click.y = 0.6; click.pointerSequence = 100
       try require(!viewer.sendInteractiveInput(click), "Button down unexpectedly used unreliable UDP fast lane")
       for code in 1...20 as ClosedRange<UInt16> {
           var key = RemoteInput(kind: .keyDown); key.keyCode = code
           try require(viewer.sendReliableInput(key), "Negotiated viewer refused a reliable key")
       }
       for _ in 1...20 { try wait(reliableDone, "Host did not receive reliable keys over UDP") }
       try require(reliableKeys.get() == Array(1...20) && controlInputs.get() == 0,
                   "Reliable keys over UDP were reordered or used the control connection: \(reliableKeys.get()) \(controlInputs.get())")
       viewer.setPaused(true)
       Thread.sleep(forTimeInterval: 0.05)
       for code in 21...30 as ClosedRange<UInt16> {
           var key = RemoteInput(kind: .keyDown); key.keyCode = code
           try require(viewer.sendReliableInput(key), "Paused viewer refused a reliable key")
       }
       for _ in 21...30 { try wait(reliableDone, "Host did not receive reliable keys over the control connection") }
       try require(reliableKeys.get() == Array(1...30) && controlInputs.get() == 10,
                   "Reliable keys did not continue in order on the control connection: \(reliableKeys.get()) \(controlInputs.get())")
       try require(!viewer.sendInteractiveInput(move), "Paused session did not fall back from UDP fast lane")
   }
   run("Negotiated dynamic BDP frame window and parity FEC scale with RTT and deliver multi-fragment frames over UDP") {
       let key = try PairingKey.generate()
       let queue = DispatchQueue(label: "checks.dynamic-window-fec")
       let reservation = try reserveMediaPort()
       var udpReservation = reservation.socket
       defer { if udpReservation >= 0 { close(udpReservation) } }
       let port = reservation.port
       let highFPS = StreamSettings(longestEdge: 2560, framesPerSecond: 120, megabits: 60)
       let listener = try NWListener(using: MediaSecureTransport.tlsParameters(key: key, roles: MediaChannelRole.desktopRoles),
                                     on: NWEndpoint.Port(rawValue: port)!)
       let listenReady = DispatchSemaphore(value: 0)
       let committed = DispatchSemaphore(value: 0)
       let hostResumed = DispatchSemaphore(value: 0)
       let windowExpanded = DispatchSemaphore(value: 0)
       let multiFragmentDelivered = DispatchSemaphore(value: 0)
       let decodeHeld = DispatchSemaphore(value: 0)
       let resumeDecode = Box<((Bool) -> Void)?>(nil)
       let framesSent = Box(0)
       let keyframes = Box(0)
       let tailQueued = DispatchSemaphore(value: 0)
       let tailDelivered = DispatchSemaphore(value: 0)
       let predictions = Box<[UInt32]>([])
       let hostBox = Box<MediaSession?>(nil)
       let viewerBox = Box<MediaSession?>(nil)
       let peers = Box<[Peer]>([])
       let windows = Box<[Int]>([])
       let receivedFrames = Box<Int>(0)
       listener.newConnectionHandler = { incoming in
           let peer = Peer(connection: incoming)
           peers.update { $0.append(peer) }
           peer.onReady = {
               if let role = MediaSecureTransport.negotiatedRole(on: incoming), role != .control {
                   hostBox.get()?.acceptAuxiliary(peer, role: role)
                   return
               }
               guard let host = try? MediaSession.host(control: peer, key: key, port: port, settings: highFPS) else { return }
               hostBox.update { $0 = host }
               host.onFrameSent = {
                   if framesSent.modify({ $0 += 1; return $0 }) == 17 { tailQueued.signal() }
               }
               host.onReceiveFrameWindow = { limit in
                   if let limit {
                       windows.update { $0.append(limit) }
                       if (18...24).contains(limit) { windowExpanded.signal() }
                   }
               }
               host.onPrepareRecovery = { $0(true) }
               host.onProduceRecoveryFrame = {
                   keyframes.update { $0 += 1 }
                   host.sendVideo(packet(1, idr: true, payloadBytes: 3_600))
               }
               host.onResumeFrames = { hostResumed.signal() }
               peer.onMessageHandled = { message, resume in _ = host.receive(message); resume() }
               host.start()
           }
           peer.start()
       }
       listener.stateUpdateHandler = { if case .ready = $0 { listenReady.signal() } }
       listener.start(queue: queue)
       try wait(listenReady, "Dynamic window listener ready")
       close(udpReservation); udpReservation = -1
       let client = Peer(connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                                  using: try MediaSecureTransport.tlsParameters(key: key, roles: [.control])))
       client.onReady = {
           guard let viewer = try? MediaSession.viewer(control: client, key: key, host: "127.0.0.1", port: port,
                                                       settings: highFPS, udpEnabled: true) else { return }
           viewerBox.update { $0 = viewer }
           viewer.onVideo = { frame, complete in
               if frame.packet.sequence >= 3 {
                   predictions.update { $0.append(frame.packet.sequence) }
                   if frame.packet.sequence == 3 {
                       resumeDecode.update { $0 = complete }
                       decodeHeld.signal()
                       return
                   }
                   if frame.packet.sequence == 17 { tailDelivered.signal() }
               }
               complete(true)
               if frame.packet.sequence == 2 {
                   receivedFrames.update { $0 += 1 }
                   multiFragmentDelivered.signal()
               }
           }
           viewer.onCommitStream = { _, _ in committed.signal() }
           client.onMessageHandled = { message, resume in _ = viewer.receive(message); resume() }
           viewer.start()
       }
       defer {
           viewerBox.get()?.stop(); hostBox.get()?.stop()
           client.close("done"); peers.get().forEach { $0.close("done") }; listener.cancel()
       }
       client.start()
       try wait(committed, "Dynamic window UDP stream did not commit", seconds: 8)
       try wait(hostResumed, "Dynamic window host commit did not resume")
       guard let host = hostBox.get() else { throw Failure(message: "Missing host media session") }
       host.recordControlRoundTrip(milliseconds: 80)
       try wait(windowExpanded, "Host did not expand dynamic frame window for 120 fps @ 80 ms RTT", seconds: 3)
       let observedWindows = windows.get()
       try require(observedWindows.contains(where: { $0 >= 18 && $0 <= 24 }),
                   "Host did not expand dynamic frame window for 120 fps @ 80 ms RTT: \(observedWindows)")
       host.sendVideo(packet(2, idr: false, payloadBytes: 3_200))
       try wait(multiFragmentDelivered, "Multi-fragment parity-protected P-frame did not arrive")
       try require(receivedFrames.get() == 1, "Multi-fragment P-frame delivered duplicate copies")

       // Keep previously granted frames unacknowledged while the RTT estimate
       // drops. The encoder may already be finishing the next prediction.
       host.sendVideo(packet(3, idr: false))
       try wait(decodeHeld, "Could not hold the first in-flight prediction")
       defer { resumeDecode.get()?(false) }
       for sequence in UInt32(4)...16 { host.sendVideo(packet(sequence, idr: false)) }
       host.recordControlRoundTrip(milliseconds: 1)
       host.sendVideo(packet(17, idr: false))
       try wait(tailQueued, "The new window invalidated a frame admitted under the old limit", seconds: 2)
       try require(keyframes.get() == 1, "Shrinking the window triggered a replacement IDR")
       resumeDecode.get()?(true)
       resumeDecode.update { $0 = nil }
       try wait(tailDelivered, "A shrinking UDP window discarded a previously admitted prediction", seconds: 2)
       try require(windows.get().drop(while: { $0 < 18 }).contains(where: { $0 <= 14 }),
                   "The RTT drop did not shrink capture admission")
       try require(predictions.get() == Array(UInt32(3)...17), "The in-flight prediction chain was interrupted")
   }
   run("Host holds early UDP prepare until authenticated pong and aborts unverified UDP") {
       func runEarlyPrepareCase(sendPong: Bool) throws {
           let key = try PairingKey.generate()
           let queue = DispatchQueue(label: "checks.early-udp-prepare")
           let reservation = try reserveMediaPort()
           var udpReservation = reservation.socket
           defer { if udpReservation >= 0 { close(udpReservation) } }
           let port = reservation.port
           let listener = try NWListener(using: MediaSecureTransport.tlsParameters(key: key, roles: MediaChannelRole.desktopRoles),
                                         on: NWEndpoint.Port(rawValue: port)!)
           let listenReady = DispatchSemaphore(value: 0)
           let offerReceived = DispatchSemaphore(value: 0)
           let hostPingSeen = DispatchSemaphore(value: 0)
           let transactionSettled = DispatchSemaphore(value: 0)
           let hostBox = Box<MediaSession?>(nil)
           let peers = Box<[Peer]>([])
           let offerBox = Box<MediaControl?>(nil)
           let hostPingBox = Box<Data?>(nil)
           let preparedCount = Box(0)
           let outcomeBox = Box<MediaControl.Operation?>(nil)
           let txID = UUID()
           listener.newConnectionHandler = { incoming in
               let peer = Peer(connection: incoming)
               peers.update { $0.append(peer) }
               peer.onReady = {
                   guard let host = try? MediaSession.host(control: peer, key: key, port: port, settings: StreamSettings()) else { return }
                   hostBox.update { $0 = host }
                   host.onPrepareRecovery = { complete in
                       preparedCount.update { $0 += 1 }
                       complete(true)
                   }
                   peer.onMessageHandled = { message, resume in _ = host.receive(message); resume() }
                   host.start()
               }
               peer.start()
           }
           listener.stateUpdateHandler = { if case .ready = $0 { listenReady.signal() } }
           listener.start(queue: queue)
           try wait(listenReady, "Early UDP prepare listener ready")
           close(udpReservation); udpReservation = -1
           let client = Peer(connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                                      using: try MediaSecureTransport.tlsParameters(key: key, roles: [.control])))
           client.onMessageHandled = { message, resume in
               if message.kind == .mediaControl, let control = try? MediaControl.read(message.payload) {
                   if control.operation == .offer {
                       offerBox.update { $0 = control }
                       offerReceived.signal()
                   } else if control.transactionID == txID, control.operation == .ready || control.operation == .abort {
                       outcomeBox.update { $0 = control.operation }
                       transactionSettled.signal()
                   }
               }
               resume()
           }
           client.onReady = {
               if let req = try? MediaControl(.request).message() { client.send(req) }
           }
           var udpClient: BoundedDatagramPeer?
           defer {
               udpClient?.close("test done")
               hostBox.get()?.stop()
               client.close("test done")
               peers.get().forEach { $0.close("test done") }
               listener.cancel()
           }
           client.start()
           try wait(offerReceived, "Host did not send media offer")
           guard let offer = offerBox.get(), let sessionID = offer.sessionID, let datagramKey = offer.datagramKey else {
               throw Failure(message: "Offer lacked session credentials")
           }
           let dtlsConn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                       using: try MediaSecureTransport.dtlsParameters(sessionKey: datagramKey,
                                                                                      identity: Data(sessionID.uuidString.utf8)))
           let datagramPeer = try BoundedDatagramPeer(connection: dtlsConn,
                                                      maximumDatagramBytes: MediaFragment.maximumDatagramBytes + 1,
                                                      handshakeTimeout: 3)
           udpClient = datagramPeer
           datagramPeer.onDatagram = { data in
               if data.first == 1, data.count == 1024, hostPingBox.get() == nil {
                   hostPingBox.update { $0 = data }
                   hostPingSeen.signal()
               }
           }
           datagramPeer.start()
           try wait(hostPingSeen, "Host DTLS ping did not arrive")
           // Send TCP prepare before replying to the host's UDP challenge.
           client.send(try MediaControl(.prepare, sessionID: sessionID, transactionID: txID,
                                        transportEpoch: 1, codecEpoch: 1, path: "udp").message())
           Thread.sleep(forTimeInterval: 0.04)
           try require(preparedCount.get() == 0 && outcomeBox.get() == nil,
                       "Host prepared or aborted UDP before challenge verification settled")
           if sendPong, var pong = hostPingBox.get() {
               pong[pong.startIndex] = 2
               var viewerPing = Data([1])
               viewerPing.append(contentsOf: repeatElement(UInt8(0x5A), count: 16))
               viewerPing.append(Data(count: 1024 - viewerPing.count))
               try require(datagramPeer.send(viewerPing) && datagramPeer.send(pong), "Could not send UDP verification datagrams")
               try wait(transactionSettled, "Early UDP prepare did not become ready after pong", seconds: 3)
               try require(outcomeBox.get() == .ready && preparedCount.get() == 1,
                           "Verified UDP prepare did not transition to ready once: \(String(describing: outcomeBox.get())), prepared \(preparedCount.get())")
           } else {
               try wait(transactionSettled, "Unverified UDP prepare did not time out cleanly", seconds: 3)
               try require(outcomeBox.get() == .abort && preparedCount.get() == 0,
                           "Unverified UDP prepare bypassed authentication or failed to abort")
           }
       }
       try runEarlyPrepareCase(sendPong: true)
       try runEarlyPrepareCase(sendPong: false)
   }
  }
  print("Media session checks: \(passed) passed, \(failed) failed")
  if failed>0 {exit(1)}
 }
}
