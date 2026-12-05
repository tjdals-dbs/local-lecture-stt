import AVFoundation
import Foundation
import XCTest
@testable import LocalLectureSTT

final class SeparatedAudioTests: XCTestCase {
    let both = RecordingInputConfiguration(mode: .both, transcriptionSource: .systemAudio)

    func testConfigurationRoundTripAndWrongSourceRejected() throws {
        for mode in RecordingInputMode.allCases {
            for source in mode.sources {
                let value = RecordingInputConfiguration(mode: mode, transcriptionSource: source)
                try value.validate()
                XCTAssertEqual(try JSONDecoder().decode(RecordingInputConfiguration.self, from: JSONEncoder().encode(value)), value)
                XCTAssertEqual(try value.path(for: source), "audio.m4a")
            }
        }
        XCTAssertThrowsError(try RecordingInputConfiguration(mode: .systemAudio, transcriptionSource: .microphone).validate())
        XCTAssertThrowsError(try RecordingInputConfiguration(mode: .microphone,
            application: .init(processID: 1, bundleID: "app", name: "app")).validate())
    }

    func testCommonClockPreservesOffsetsMissingInputAndNeverMixesTracks() throws {
        var timeline = try SynchronizedAudioTimeline(configuration: both, generation: 7, origin: 100)
        try timeline.receive(Array(repeating: 0.2, count: 1920), at: 100, source: .systemAudio)
        try timeline.receive(Array(repeating: -0.6, count: 960), at: 100.02, source: .microphone)
        let chunks = try timeline.drain(through: 100.040001)
        XCTAssertEqual(chunks.count, 2); XCTAssertEqual(chunks.map(\.sourceSampleTime), [0, 960])
        XCTAssertEqual(chunks[0].samples, Array(repeating: 0.2, count: 960))
        XCTAssertEqual(chunks[0].companionSamples, Array(repeating: 0, count: 960))
        XCTAssertEqual(chunks[0].missingSources, [.microphone])
        XCTAssertEqual(chunks[1].companionSamples, Array(repeating: -0.6, count: 960))
        XCTAssertTrue(chunks[1].missingSources.isEmpty)
        try timeline.receive(Array(repeating: 0.4, count: 960), at: 100.04, source: .microphone)
        let missing = try timeline.drain(through: 100.060001)
        XCTAssertEqual(missing[0].missingSources, [.systemAudio])
        XCTAssertEqual(missing[0].samples, Array(repeating: 0, count: 960))
        XCTAssertEqual(missing[0].companionSamples, Array(repeating: 0.4, count: 960))
        // Late callbacks cannot move already-emitted time or replace its samples.
        try timeline.receive(Array(repeating: 1, count: 960), at: 100, source: .systemAudio)
        XCTAssertTrue(try timeline.drain(through: 100.060001).isEmpty)
        XCTAssertThrowsError(try timeline.drain(through: 200))
    }

    func testMicrophoneSelectedStillKeepsSystemAsIndependentCompanionAndTailFlush() throws {
        var timeline = try SynchronizedAudioTimeline(configuration: .init(mode: .both, transcriptionSource: .microphone), generation: 1, origin: 0)
        try timeline.receive(Array(repeating: 0.25, count: 1000), at: 0, source: .microphone)
        try timeline.receive(Array(repeating: -0.5, count: 1000), at: 0, source: .systemAudio)
        let chunks = try timeline.drain(through: 1000.0001 / 48_000, includePartial: true)
        XCTAssertEqual(chunks.map(\.frameCount), [960, 40])
        XCTAssertTrue(chunks.allSatisfy { $0.samples.allSatisfy { $0 == 0.25 } && $0.companionSamples!.allSatisfy { $0 == -0.5 } })
    }

    func testPauseAndStopDrainPendingFramesAndPreserveCompanionClock() async throws {
        let driver = T32CaptureDriver()
        let capture = MicrophoneCaptureController(permission: T32Permission(), driver: driver, monitor: InputSignalMonitor())
        let handle = try await capture.start()
        try await driver.emit(frame: 0, sequence: 0, primary: 0.1, secondary: 0.2)
        let boundary = try await capture.pause()
        XCTAssertEqual(boundary.mediaMilliseconds, 20, "pause flushes the second queued 10 ms block")
        try await driver.emit(frame: 960, sequence: 2, primary: 9, secondary: 9)
        try await capture.resume()
        try await driver.emit(frame: 48_000, sequence: 3, primary: 0.3, secondary: 0.4)
        await capture.stop()
        var chunks: [PCMChunk] = []
        for try await chunk in handle.recordingPCM { chunks.append(chunk) }
        XCTAssertEqual(chunks.map(\.sourceSampleTime), [0, 480, 960])
        XCTAssertEqual(chunks.map(\.sequence), [0, 1, 2])
        XCTAssertEqual(chunks.map { $0.companionSamples![0] }, [0.2, 0.7, 0.4])
        XCTAssertEqual(chunks.map { $0.samples[0] }, [0.1, 0.6, 0.3])
        let flushes = await driver.flushes; XCTAssertEqual(flushes, 3)
    }

    func testOldPauseFlushCannotPauseAReplacementCapture() async throws {
        let gate = FinalizationGate()
        // Hold the first pause flush across stop/restart.
        let blocked = T32CaptureDriver(pauseGate: gate)
        let capture = MicrophoneCaptureController(permission: T32Permission(), driver: blocked, monitor: InputSignalMonitor())
        _ = try await capture.start()
        try await blocked.emit(frame: 0, sequence: 0, primary: 0.1, secondary: 0.2)
        let oldPause = Task { try await capture.pause() }
        await gate.waitEntered()
        await capture.stop()
        let handle = try await capture.start()
        try await blocked.emit(frame: 0, sequence: 0, primary: 0.3, secondary: 0.4)
        await gate.open()
        do { _ = try await oldPause.value; XCTFail() }
        catch { XCTAssertEqual((error as? CaptureError)?.code, .startInterrupted) }
        try await blocked.emit(frame: 480, sequence: 1, primary: 0.5, secondary: 0.6)
        await capture.stop()
        var values: [PCMChunk] = []
        for try await value in handle.recordingPCM { values.append(value) }
        XCTAssertEqual(values.map { $0.samples[0] }, [0.3, 0.5])
    }

    func testRealSeparatedWritersDecodeDifferentSignalsAndRecoverIdempotently() async throws {
        let f = try await T32Fixture.make(); defer { f.base.clean() }
        let writer = SeparatedAudioRecorderFactory(roots: f.base.roots).makeRecorder(inputs: both)
        try await writer.start(at: f.location, expectedCaptureGeneration: 1)
        for index in 0..<1100 {
            let first = Int64(index * 960)
            let system = (0..<960).map { Float(0.3 * sin(Double(first + Int64($0)) * 2 * .pi * 440 / 48_000)) }
            let mic = (0..<960).map { Float(0.2 * sin(Double(first + Int64($0)) * 2 * .pi * 1320 / 48_000)) }
            try await writer.append(.init(generation: 1, sequence: UInt64(index), format: .init(sampleRate: 48_000, channelCount: 1),
                frameCount: 960, sourceSampleTime: first, samples: system, companionSamples: mic,
                missingSources: index < 2 ? [.microphone] : []))
        }
        try await writer.flush()
        // Immutable snapshots of both active writers, before either finish call.
        for path in [FinalizationFileAccess.source, "recovery/audio.microphone.mov"] {
            var decoded: AudioMediaReport?
            for attempt in 0..<100 {
                let bytes = try Data(contentsOf: f.url(path))
                let snapshot = f.base.base.appendingPathComponent("snapshot-\(URL(fileURLWithPath: path).lastPathComponent)-\(attempt).mov")
                try bytes.write(to: snapshot)
                if T32MoofCount(bytes) >= 2,
                   let report = try? await AVFoundationFinalizationMedia().inspect(snapshot, requiresM4A: false, control: .init()),
                   report.durationSeconds > 10 { decoded = report; break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNotNil(decoded, "both live fragmented MOVs must decode independently")
        }
        let summary = try await writer.stop(); XCTAssertEqual(summary.writtenFrameCount, 48_000 * 22)
        try await f.settle(milliseconds: 22_000)
        let files = try FinalizationFileAccess(root: f.base.root, location: f.location)
        let manifest = try XCTUnwrap(FileAudioTracks.read(files))
        XCTAssertEqual(manifest.securedFrames, 48_000 * 22)
        XCTAssertEqual(manifest.gaps, [.init(source: .microphone, startFrame: 0, endFrame: 1920, reason: "inputUnavailable")])
        let primaryBytes = try Data(contentsOf: f.url(FinalizationFileAccess.source))
        let secondaryBytes = try Data(contentsOf: f.url("recovery/audio.microphone.mov"))
        let finalizer = FileSeparatedAudioFinalizer(roots: f.base.roots)
        try await finalizer.finalize(at: f.location, control: .init())
        let firstManifest = try Data(contentsOf: f.url(SessionAudioTracks.path))
        let firstOutput = try Data(contentsOf: f.url("audio.microphone.m4a"))
        try await finalizer.finalize(at: f.location, control: .init())
        XCTAssertEqual(try Data(contentsOf: f.url(SessionAudioTracks.path)), firstManifest)
        XCTAssertEqual(try Data(contentsOf: f.url("audio.microphone.m4a")), firstOutput)
        XCTAssertEqual(try Data(contentsOf: f.url(FinalizationFileAccess.source)), primaryBytes)
        XCTAssertEqual(try Data(contentsOf: f.url("recovery/audio.microphone.mov")), secondaryBytes)
        let primaryRaw = try await AVFoundationFinalizationMedia().inspect(f.url(FinalizationFileAccess.source), requiresM4A: false, control: .init())
        let microphoneRaw = try await AVFoundationFinalizationMedia().inspect(f.url("recovery/audio.microphone.mov"), requiresM4A: false, control: .init())
        let primaryFinal = await FileAudioFinalizer(roots: f.base.roots, catalog: FinalizationCatalog())
            .finalize(.init(location: f.location), control: .init(), progress: { _ in })
        XCTAssertNil(primaryFinal.failure)
        let primaryReport = try await AVFoundationFinalizationMedia().inspect(f.url("audio.m4a"), requiresM4A: true, control: .init())
        let micReport = try await AVFoundationFinalizationMedia().inspect(f.url("audio.microphone.m4a"), requiresM4A: true, control: .init())
        // Both files contain the exact synchronized PCM frame count (checked by
        // the recorder). Container edit/priming duration differs across Apple
        // AAC implementations, so compare final containers under the existing
        // codec tolerance and independently require lossless packet preservation.
        XCTAssertEqual(primaryReport.durationSeconds, micReport.durationSeconds, accuracy: AudioFinalizationPolicy.durationToleranceSeconds)
        XCTAssertEqual(primaryRaw.payloadSHA256, primaryReport.payloadSHA256)
        XCTAssertEqual(primaryRaw.packetCount, primaryReport.packetCount)
        XCTAssertEqual(microphoneRaw.payloadSHA256, micReport.payloadSHA256)
        XCTAssertEqual(microphoneRaw.packetCount, micReport.packetCount)
        XCTAssertGreaterThan(micReport.first.zeroCrossings, primaryReport.first.zeroCrossings * 2)
        XCTAssertGreaterThan(micReport.last.zeroCrossings, primaryReport.last.zeroCrossings * 2)
        XCTAssertEqual(micReport.durationSeconds, 22, accuracy: 0.15)
        XCTAssertEqual(micReport.sampleRate, 48_000); XCTAssertEqual(micReport.channels, 1)
        let counts = await f.base.bookmarks.counts(); XCTAssertEqual(counts[0], counts[1])
    }

    func testFutureManifestCollisionAndStartFailurePreserveExistingFiles() async throws {
        let f = try await T32Fixture.make(); defer { f.base.clean() }
        let foreign = Data("{\"schemaVersion\":99}".utf8)
        try foreign.write(to: f.url(SessionAudioTracks.path))
        let writer = SeparatedAudioRecorderFactory(roots: f.base.roots).makeRecorder(inputs: both)
        do { try await writer.start(at: f.location, expectedCaptureGeneration: 1); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: f.url(SessionAudioTracks.path)), foreign)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.url(FinalizationFileAccess.source).path))
        let before = try Data(contentsOf: f.base.url(FinalizationFileAccess.source))
        let other = SeparatedAudioRecorderFactory(roots: f.base.roots).makeRecorder(inputs: both)
        do { try await other.start(at: f.base.location, expectedCaptureGeneration: 1); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: f.base.url(FinalizationFileAccess.source)), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.base.url(SessionAudioTracks.path).path))
        let counts = await f.base.bookmarks.counts(); XCTAssertEqual(counts[0], counts[1])
    }

    func testFinalizationFailurePreservesPartialOutputAndRetriesWithoutClobber() async throws {
        let f = try await FinalizationFixture.make(); defer { f.clean() }
        let source = try Data(contentsOf: f.url(FinalizationFileAccess.source))
        try source.write(to: f.url("recovery/audio.microphone.mov"))
        let doc = SessionAudioTracks(sessionID: f.location.sessionID, configuration: both, securedFrames: 96_000)
        try JSONEncoder().encode(doc).write(to: f.url(SessionAudioTracks.path))
        let worker = FileSeparatedAudioFinalizer(roots: f.roots, media: AVFoundationFinalizationMedia(fault: { point, _ in
            if case .write = point { throw AudioFinalizationCode.exportWrite }
        }))
        do { try await worker.finalize(at: f.location, control: .init()); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: f.url("recovery/audio.microphone.mov")), source)
        let names = try FileManager.default.contentsOfDirectory(atPath: f.url("").path).filter { $0.hasSuffix(".finalizing.m4a") }
        let preserved = try Dictionary(uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: f.url($0))) })
        try await FileSeparatedAudioFinalizer(roots: f.roots).finalize(at: f.location, control: .init())
        for (name, data) in preserved { XCTAssertEqual(try Data(contentsOf: f.url(name)), data) }
        XCTAssertEqual(try Data(contentsOf: f.url(FinalizationFileAccess.source)), source)
    }

    func testEitherWriterFaultClosesBothOnceAndRetainsOneLateTerminalEvent() async throws {
        for failedPrimary in [false, true] {
            for stage in ["start", "append", "flush", "stop"] {
                let f = try await T32Fixture.make(); defer { f.base.clean() }
                let first = T32Writer(failure: failedPrimary ? stage : nil)
                let second = T32Writer(failure: failedPrimary ? nil : stage)
                let writer = SeparatedAudioRecorder(roots: f.base.roots, inputs: both, primary: first, secondary: second)
                do {
                    try await writer.start(at: f.location, expectedCaptureGeneration: 1)
                    try await writer.append(.init(generation: 1, sequence: 0, format: .init(sampleRate: 48_000, channelCount: 1),
                        frameCount: 480, sourceSampleTime: 0, samples: Array(repeating: 0.1, count: 480), companionSamples: Array(repeating: 0.2, count: 480)))
                    try await writer.flush(); _ = try await writer.stop()
                    XCTFail("expected \(stage) failure")
                } catch { XCTAssertEqual((error as? AudioRecorderError)?.code, .diskFull) }
                _ = try? await writer.stop()
                var terminal: [AudioRecorderEvent] = []
                for await event in await writer.events() { terminal.append(event) }
                XCTAssertEqual(terminal.count, 1)
                let a = await first.stops, b = await second.stops
                XCTAssertEqual(a, failedPrimary && stage == "start" ? 0 : 1)
                XCTAssertEqual(b, stage == "start" ? 0 : 1)
                let counts = await f.base.bookmarks.counts(); XCTAssertEqual(counts[0], counts[1])
            }
        }
    }

    func testConcurrentStartCannotCloseAcceptedRecordingAndStopIsIdempotent() async throws {
        let f = try await T32Fixture.make(); defer { f.base.clean() }
        let first = T32Writer(), second = T32Writer()
        let writer = SeparatedAudioRecorder(roots: f.base.roots, inputs: both, primary: first, secondary: second)
        async let one: Void = writer.start(at: f.location, expectedCaptureGeneration: 1)
        async let two: Void = writer.start(at: f.location, expectedCaptureGeneration: 1)
        var failures = 0
        do { try await one } catch { failures += 1; XCTAssertEqual((error as? AudioRecorderError)?.code, .alreadyStarted) }
        do { try await two } catch { failures += 1; XCTAssertEqual((error as? AudioRecorderError)?.code, .alreadyStarted) }
        XCTAssertEqual(failures, 1)
        let firstResult = try await writer.stop(), secondResult = try await writer.stop()
        XCTAssertEqual(firstResult, secondResult)
        let a = await first.stops, b = await second.stops; XCTAssertEqual(a, 1); XCTAssertEqual(b, 1)
        let counts = await f.base.bookmarks.counts(); XCTAssertEqual(counts[0], counts[1])
    }

    func testCancelledFinalizationAndReadOnlyRevalidationDoNotMutateFiles() async throws {
        let f = try await FinalizationFixture.make(); defer { chmod(f.root.path, 0o755); f.clean() }
        let original = try Data(contentsOf: f.url(FinalizationFileAccess.source))
        try original.write(to: f.url("recovery/audio.microphone.mov"))
        try JSONEncoder().encode(SessionAudioTracks(sessionID: f.location.sessionID, configuration: both))
            .write(to: f.url(SessionAudioTracks.path))
        let before = try Data(contentsOf: f.url(SessionAudioTracks.path))
        let control = AudioFinalizationControl(); control.cancel()
        do { try await FileSeparatedAudioFinalizer(roots: f.roots).finalize(at: f.location, control: control); XCTFail() }
        catch { XCTAssertEqual(error as? AudioFinalizationCode, .cancelled) }
        XCTAssertEqual(try Data(contentsOf: f.url(SessionAudioTracks.path)), before)
        try await FileSeparatedAudioFinalizer(roots: f.roots).finalize(at: f.location, control: .init())
        let saved = try Data(contentsOf: f.url(SessionAudioTracks.path))
        chmod(f.root.path, 0o555)
        try await FileSeparatedAudioFinalizer(roots: f.roots).finalize(at: f.location, control: .init())
        XCTAssertEqual(try Data(contentsOf: f.url(SessionAudioTracks.path)), saved)
        XCTAssertEqual(try Data(contentsOf: f.url("recovery/audio.microphone.mov")), original)
    }

    func testNativePCMConverterResamplesStereoAndKeepsContinuousPacketTime() throws {
        for rate in [44_100.0, 48_000.0] {
            let frames = Int(rate / 100)
            let first = try T32NativeBuffer(rate: rate, frames: frames, time: 50)
            let converter = try CaptureSampleConverter(first)
            var packets: [(samples: [Float], hostSeconds: Double)] = []
            for index in 0..<100 {
                packets.append(try converter.convert(T32NativeBuffer(rate: rate, frames: frames, time: 50 + Double(index) / 100)))
            }
            XCTAssertEqual(Double(packets.reduce(0) { $0 + $1.samples.count }), 48_000, accuracy: 100)
            for pair in zip(packets, packets.dropFirst()) {
                XCTAssertEqual(pair.0.hostSeconds + Double(pair.0.samples.count) / 48_000, pair.1.hostSeconds, accuracy: 0.00003)
            }
            let samples = packets.flatMap(\.samples).dropFirst(100)
            let mean = samples.reduce(0.0) { $0 + Double($1) } / Double(samples.count)
            XCTAssertEqual(mean, 0.2, accuracy: 0.015, "same-phase 0.1/0.3 stereo must downmix without cancellation")
            let afterGap = try converter.convert(T32NativeBuffer(rate: rate, frames: frames, time: 52))
            XCTAssertEqual(afterGap.hostSeconds, 52, accuracy: 0.00003)
        }
    }

    func testStartupScannerFinalizesBothAndCorruptSecondaryBlocksWholeSession() async throws {
        for corrupt in [false, true] {
            let f = try await FinalizationFixture.make(); defer { f.clean() }
            let original = try Data(contentsOf: f.url(FinalizationFileAccess.source))
            let secondary = corrupt ? Data("damaged".utf8) : original
            try secondary.write(to: f.url("recovery/audio.microphone.mov"))
            try JSONEncoder().encode(SessionAudioTracks(sessionID: f.location.sessionID, configuration: both))
                .write(to: f.url(SessionAudioTracks.path))
            let store = try SQLiteSessionCatalogStore(applicationSupportDirectory: f.base.appendingPathComponent("catalog"))
            let catalog = SessionCatalogReconciler(scanner: SessionFileScanner(roots: f.roots), store: store)
            let queue = AudioFinalizationCoordinator(worker: SessionFinalizationWorker(
                audio: FileAudioFinalizer(roots: f.roots, catalog: catalog),
                transcripts: FileTranscriptRepository(roots: f.roots, catalog: catalog), tracks: FileSeparatedAudioFinalizer(roots: f.roots)))
            let recovery = SessionRecoveryCoordinator(scanner: SessionFileScanner(roots: f.roots), persistence: f.repository,
                finalization: queue, catalog: catalog)
            await recovery.start(); await recovery.waitForCurrentPassSettlement()
            let value = await queue.waitForResult(at: f.location)
            let result = try XCTUnwrap(value)
            if corrupt {
                XCTAssertNotNil(result.failure)
                XCTAssertFalse(FileManager.default.fileExists(atPath: f.url("audio.m4a").path))
            } else {
                XCTAssertNil(result.failure); XCTAssertEqual(result.phase, .sessionReady)
                XCTAssertTrue(FileManager.default.fileExists(atPath: f.url("audio.microphone.m4a").path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: f.url("transcript.json").path))
            }
            XCTAssertEqual(try Data(contentsOf: f.url("recovery/audio.microphone.mov")), secondary)
            if FileManager.default.fileExists(atPath: f.url(FinalizationFileAccess.source).path) {
                XCTAssertEqual(try Data(contentsOf: f.url(FinalizationFileAccess.source)), original)
            }
            try await store.close()
        }
    }

    func testChangedManifestDuringExportAndUnequalTrackTailsPreserveAllSources() async throws {
        for unequal in [false, true] {
            let f = try await FinalizationFixture.make(), other = try await FinalizationFixture.make(seconds: 1)
            defer { f.clean(); other.clean() }
            let source = try Data(contentsOf: (unequal ? other : f).url(FinalizationFileAccess.source))
            try source.write(to: f.url("recovery/audio.microphone.mov"))
            let original = try JSONEncoder().encode(SessionAudioTracks(sessionID: f.location.sessionID, configuration: both))
            try original.write(to: f.url(SessionAudioTracks.path))
            let media = AVFoundationFinalizationMedia(suspension: { point in
                if !unequal, case .finished = point { try Data("foreign edit".utf8).write(to: f.url(SessionAudioTracks.path)) }
            })
            do { try await FileSeparatedAudioFinalizer(roots: f.roots, media: media).finalize(at: f.location, control: .init()); XCTFail() }
            catch {}
            XCTAssertEqual(try Data(contentsOf: f.url("recovery/audio.microphone.mov")), source)
            XCTAssertEqual(try Data(contentsOf: f.url(SessionAudioTracks.path)), unequal ? original : Data("foreign edit".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.url("audio.microphone.m4a").path))
        }
    }
}

private func T32MoofCount(_ data: Data) -> Int {
    var offset = 0, count = 0
    while offset + 8 <= data.count {
        let size = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
        guard size >= 8, offset + size <= data.count else { break }
        if String(decoding: data[offset + 4..<offset + 8], as: UTF8.self) == "moof" { count += 1 }
        offset += size
    }
    return count
}

private func T32NativeBuffer(rate: Double, frames: Int, time: Double) throws -> CMSampleBuffer {
    let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true))
    let values = (0..<frames * 2).map { Float($0 % 2 == 0 ? 0.1 : 0.3) }
    var block: CMBlockBuffer?
    XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
        blockLength: values.count * 4, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
        offsetToData: 0, dataLength: values.count * 4, flags: 0, blockBufferOut: &block), noErr)
    let bytes = try XCTUnwrap(block)
    XCTAssertEqual(values.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bytes, offsetIntoDestination: 0, dataLength: $0.count) }, noErr)
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(rate)),
        presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 1_000_000_000), decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: bytes,
        formatDescription: format.formatDescription, sampleCount: frames, sampleTimingEntryCount: 1,
        sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample), noErr)
    return try XCTUnwrap(sample)
}

struct T32Fixture {
    let base: FinalizationFixture
    let location: SessionLocation
    func url(_ path: String) -> URL { base.root.appendingPathComponent(location.folderName.rawValue).appendingPathComponent(path) }
    static func make() async throws -> Self {
        let base = try await FinalizationFixture.make()
        let location = try await base.repository.createSession(sessionID: .init(), createdAt: .init(Date()), timeZone: .gmt)
        return .init(base: base, location: location)
    }
    func settle(milliseconds: Int64) async throws {
        let now = AbsoluteTime(Date())
        try await base.repository.writeMetadata(.init(sessionId: location.sessionID, title: "T32 synthetic", status: .securing,
            captureOutcome: .completed, createdAt: now, recordingStartedAt: now, recordingEndedAt: now,
            activeDurationMs: .init(milliseconds), languageMode: .korean, transcript: .init(segmentCount: .init(0)),
            appVersion: "test", osVersion: "test", lastUpdatedAt: now), at: location)
    }
}
private struct T32Permission: MicrophonePermissionAuthorizing {
    func authorizationStatus() async -> MicrophonePermissionStatus { .authorized }
    func requestAuthorization() async -> MicrophonePermissionStatus { .authorized }
}
private actor T32CaptureDriver: MicrophoneCaptureDriving {
    let pauseGate: FinalizationGate?
    let gatedFlush: Int
    init(pauseGate: FinalizationGate? = nil, gatedFlush: Int = 1) { self.pauseGate = pauseGate; self.gatedFlush = gatedFlush }
    var callback: (@Sendable (PCMChunk) -> Void)?
    var flushes = 0
    var generation: UInt64 = 0
    func prepare(generation: UInt64, onChunk: @escaping @Sendable (PCMChunk) -> Void,
                 onRuntimeEvent: @escaping @Sendable (CaptureRuntimeEvent) -> Void) -> InputDeviceSnapshot {
        self.generation = generation; callback = onChunk; return .init(identity: "test", displayName: "test")
    }
    func start() {}
    func stop() { callback = nil }
    func emit(frame: Int64, sequence: UInt64, primary: Float, secondary: Float) throws {
        callback?(try .init(generation: generation, sequence: sequence, format: .init(sampleRate: 48_000, channelCount: 1),
            frameCount: 480, sourceSampleTime: frame, samples: Array(repeating: primary, count: 480),
            companionSamples: Array(repeating: secondary, count: 480)))
    }
    func flushPendingInput() async {
        flushes += 1
        if let pauseGate, flushes == gatedFlush { await pauseGate.blockOnce() }
        else if flushes == 1, pauseGate == nil { try? emit(frame: 480, sequence: 1, primary: 0.6, secondary: 0.7) }
    }
}

private actor T32Writer: AudioRecorder {
    let failure: String?
    var location: SessionLocation?
    var stops = 0
    init(failure: String? = nil) { self.failure = failure }
    func start(at location: SessionLocation, expectedCaptureGeneration: UInt64) throws {
        if failure == "start" { throw AudioRecorderError(.diskFull) }; self.location = location
    }
    func append(_ chunk: PCMChunk) throws { if failure == "append" { throw AudioRecorderError(.diskFull) } }
    func flush() throws { if failure == "flush" { throw AudioRecorderError(.diskFull) } }
    func stop() throws -> AudioRecorderSummary {
        stops += 1
        if failure == "stop" { throw AudioRecorderError(.diskFull) }
        return .init(location: location!, artifact: .recoveryAudio, writtenFrameCount: 480,
            mediaDurationMilliseconds: 10, outputFormat: .recoveryAAC)
    }
    func currentState() -> AudioRecorderState { .recording }
    func events() -> AsyncStream<AudioRecorderEvent> { AsyncStream { $0.finish() } }
}

extension SeparatedAudioTests {
    func testT32ResumeMustExcludeAlreadyBufferedPausedAudio() async throws {
        let driver = T32BufferedDriver()
        let capture = MicrophoneCaptureController(permission: T32Permission(), driver: driver, monitor: InputSignalMonitor())
        let handle = try await capture.start()
        try await driver.advance(to: 0.5, value: 0.1)
        let boundary = try await capture.pause()
        XCTAssertEqual(boundary.mediaMilliseconds, 500)
        try await driver.advance(to: 0.8, value: 9)
        try await driver.advance(to: 1.0, value: 9)
        try await capture.resume()
        try await driver.advance(to: 1.3, value: 0.2)
        await capture.stop()
        var frames = 0, leaked = 0, companionLeaked = 0
        for try await chunk in handle.recordingPCM {
            frames += chunk.frameCount
            leaked += chunk.samples.filter { $0 == 9 }.count
            companionLeaked += (chunk.companionSamples ?? []).filter { $0 == -9 }.count
        }
        XCTAssertEqual(leaked, 0, "Frames recorded during pause must not reappear on resume")
        XCTAssertEqual(companionLeaked, 0)
        XCTAssertEqual(frames, 38_400)
    }

    func testT32SecondaryChangeDuringSpeechSettlementCannotCompleteSession() async throws {
        let f = try await FinalizationFixture.make(); defer { f.clean() }
        let original = try Data(contentsOf: f.url(FinalizationFileAccess.source))
        try original.write(to: f.url("recovery/audio.microphone.mov"))
        try JSONEncoder().encode(SessionAudioTracks(sessionID: f.location.sessionID, configuration: both, securedFrames: 96_000))
            .write(to: f.url(SessionAudioTracks.path))
        let store = try SQLiteSessionCatalogStore(applicationSupportDirectory: f.base.appendingPathComponent("review-catalog"))
        let catalog = SessionCatalogReconciler(scanner: SessionFileScanner(roots: f.roots), store: store)
        let worker = SessionFinalizationWorker(
            audio: FileAudioFinalizer(roots: f.roots, catalog: catalog),
            transcripts: FileTranscriptRepository(roots: f.roots, catalog: catalog),
            tracks: FileSeparatedAudioFinalizer(roots: f.roots),
            settleSpeech: { _, _ in try Data("damaged after initial validation".utf8).write(to: f.url("audio.microphone.m4a")) })
        let result = await worker.finalize(.init(location: f.location), control: .init(), progress: { _ in })
        let metadata = try JSONDecoder().decode(SessionMetadataDocument.self, from: Data(contentsOf: f.url("metadata.json")))
        XCTAssertNotNil(result.failure)
        XCTAssertNotEqual(result.phase, .sessionReady)
        XCTAssertNotEqual(metadata.status, .completed)
        XCTAssertEqual(try Data(contentsOf: f.url("recovery/audio.microphone.mov")), original)
        try await store.close()
    }
}

/// Reuses the production common timeline, callback and controller. Only host time
/// and the two native PCM inputs are controlled. Timer emission uses the same
/// 250ms watermark as ScreenCaptureAudioDriver; flush emits through current time.
private actor T32BufferedDriver: MicrophoneCaptureDriving {
    var now = 0.0
    var nextInputFrame: Int64 = 0
    var timeline: SynchronizedAudioTimeline?
    var callback: (@Sendable (PCMChunk) -> Void)?
    func prepare(generation: UInt64, onChunk: @escaping @Sendable (PCMChunk) -> Void,
                 onRuntimeEvent: @escaping @Sendable (CaptureRuntimeEvent) -> Void) throws -> InputDeviceSnapshot {
        timeline = try SynchronizedAudioTimeline(configuration: .init(mode: .both, transcriptionSource: .systemAudio), generation: generation, origin: 0)
        callback = onChunk
        return .init(identity: "review", displayName: "review")
    }
    func start() {}
    func stop() { callback = nil }
    func advance(to time: Double, value: Float) throws {
        let end = Int64((time * 48_000).rounded())
        let count = Int(end - nextInputFrame)
        try timeline?.receive(Array(repeating: value, count: count), at: Double(nextInputFrame) / 48_000, source: .systemAudio)
        try timeline?.receive(Array(repeating: -value, count: count), at: Double(nextInputFrame) / 48_000, source: .microphone)
        nextInputFrame = end; now = time
        for chunk in try timeline?.drain(through: now - 0.25) ?? [] { callback?(chunk) }
    }
    func flushPendingInput() async {
        for chunk in (try? timeline?.drain(through: now, includePartial: true)) ?? [] { callback?(chunk) }
    }
}


extension SeparatedAudioTests {
    func testT32ReorderedInitialCallbacksPreserveEarlierTrackPrefix() throws {
        for earlier in RecordingAudioSource.allCases {
            for fallbackOrigin in [false, true] {
                let packets = ScreenCaptureAudioPackets(configuration: both, generation: 1)
                if fallbackOrigin { try packets.beginIfNeeded(at: 50.03) }
                let later: RecordingAudioSource = earlier == .microphone ? .systemAudio : .microphone
                try packets.receive(T32NativeBuffer(rate: 48_000, frames: 960, time: 50.02), source: later)
                try packets.receive(T32NativeBuffer(rate: 48_000, frames: 1920, time: 50), source: earlier)
                let chunks = try packets.drain(through: 50.040001, includePartial: true)
                XCTAssertEqual(chunks.reduce(0) {$0 + $1.frameCount}, 1920)
                let first = try XCTUnwrap(chunks.first)
                let silent = later == .systemAudio ? first.samples : first.companionSamples!
                let present = earlier == .systemAudio ? first.samples : first.companionSamples!
                XCTAssertTrue(silent.allSatisfy { $0 == 0 })
                XCTAssertEqual(present.reduce(0, +) / Float(present.count), 0.2, accuracy: 0.001)
                XCTAssertEqual(first.missingSources, [later])
                // After publication, old input cannot move the established clock.
                try packets.receive(T32NativeBuffer(rate: 48_000, frames: 960, time: 49.98), source: earlier)
                XCTAssertTrue(try packets.drain(through: 50.040001).isEmpty)
            }
        }
    }

    func testT32InitialRebaseCapacityFailurePreservesBufferedInput() throws {
        var timeline = try SynchronizedAudioTimeline(configuration: both, generation: 1, origin: 10)
        try timeline.receive(Array(repeating: 0.3, count: 960), at: 10, source: .systemAudio)
        XCTAssertThrowsError(try timeline.receive([0.8], at: 6, source: .microphone))
        XCTAssertEqual(timeline.origin, 10)
        let output = try timeline.drain(through: 10.020001)
        XCTAssertEqual(output.first?.samples, Array(repeating: 0.3, count: 960))
    }

    func testT32TracksEvidenceIsCheckedAtTranscriptWriteBoundaries() async throws {
        for point in [TranscriptWritePoint.opened, .beforeMetadata] {
            for changed in [SessionAudioTracks.path, "audio.microphone.m4a"] {
                let f = try await FinalizationFixture.make(); defer { f.clean() }
                let original = try Data(contentsOf: f.url(FinalizationFileAccess.source))
                try original.write(to: f.url("recovery/audio.microphone.mov"))
                try JSONEncoder().encode(SessionAudioTracks(sessionID: f.location.sessionID, configuration: both))
                    .write(to: f.url(SessionAudioTracks.path))
                let store = try SQLiteSessionCatalogStore(applicationSupportDirectory: f.base.appendingPathComponent("catalog"))
                let catalog = SessionCatalogReconciler(scanner: SessionFileScanner(roots: f.roots), store: store)
                let worker = SessionFinalizationWorker(audio: FileAudioFinalizer(roots: f.roots, catalog: catalog),
                    transcripts: FileTranscriptRepository(roots: f.roots, catalog: catalog, hook: {
                        if $0 == point { try Data("external change".utf8).write(to: f.url(changed)) }
                    }), tracks: FileSeparatedAudioFinalizer(roots: f.roots))
                let result = await worker.finalize(.init(location: f.location), control: .init(), progress: { _ in })
                XCTAssertNotNil(result.failure); XCTAssertNotEqual(result.phase, .sessionReady)
                let m = try JSONDecoder().decode(SessionMetadataDocument.self, from: Data(contentsOf: f.url("metadata.json")))
                XCTAssertNotEqual(m.status, .completed)
                XCTAssertEqual(try Data(contentsOf: f.url(changed)), Data("external change".utf8))
                XCTAssertEqual(try Data(contentsOf: f.url(FinalizationFileAccess.source)), original)
                XCTAssertEqual(try Data(contentsOf: f.url("recovery/audio.microphone.mov")), original)
                try await store.close()
            }
        }
    }
}


extension SeparatedAudioTests {
    func testT32OldResumeFlushCannotResumeReplacementCapture() async throws {
        let gate = FinalizationGate()
        let blocked = T32CaptureDriver(pauseGate: gate, gatedFlush: 2)
        let capture = MicrophoneCaptureController(permission: T32Permission(), driver: blocked, monitor: InputSignalMonitor())
        _ = try await capture.start()
        try await blocked.emit(frame: 0, sequence: 0, primary: 0.1, secondary: 0.2)
        _ = try await capture.pause()
        let oldResume = Task { try await capture.resume() }
        await gate.waitEntered()
        await capture.stop()
        let handle = try await capture.start()
        try await blocked.emit(frame: 0, sequence: 0, primary: 0.3, secondary: 0.4)
        _ = try await capture.pause()
        await gate.open()
        do { try await oldResume.value; XCTFail() }
        catch { XCTAssertEqual((error as? CaptureError)?.code, .startInterrupted) }
        try await blocked.emit(frame: 480, sequence: 1, primary: 9, secondary: 9)
        try await capture.resume()
        try await blocked.emit(frame: 960, sequence: 2, primary: 0.5, secondary: 0.6)
        await capture.stop()
        var chunks: [PCMChunk] = []
        for try await value in handle.recordingPCM { chunks.append(value) }
        XCTAssertEqual(chunks.map { $0.samples[0] }, [0.3, 0.5])
        XCTAssertEqual(chunks.map { $0.companionSamples![0] }, [0.4, 0.6])
    }
}
