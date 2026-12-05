@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit
import CoreMedia
import Foundation

struct ScreenCaptureAudioSources: SystemAudioSourceListing {
    func applications() async throws -> [SystemAudioApplication] {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            return content.applications.filter { $0.processID != ProcessInfo.processInfo.processIdentifier && !$0.bundleIdentifier.isEmpty }
                .map { .init(processID: $0.processID, bundleID: $0.bundleIdentifier, name: $0.applicationName) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch { throw systemCaptureFailure(error) }
    }
}

private struct GrantedSystemCapturePermission: MicrophonePermissionAuthorizing {
    func authorizationStatus() async -> MicrophonePermissionStatus { .authorized }
    func requestAuthorization() async -> MicrophonePermissionStatus { .authorized }
}

/// Configuration changes only inside the recording coordinator's start ownership.
actor SelectableAudioCapture: MicrophoneCapturing {
    private let microphone: MicrophoneCaptureController
    private let permission: any MicrophonePermissionAuthorizing
    private var selected: any MicrophoneCapturing
    init(microphone: MicrophoneCaptureController, permission: any MicrophonePermissionAuthorizing) {
        self.microphone = microphone; self.permission = permission; selected = microphone
    }
    func configure(_ inputs: RecordingInputConfiguration) async throws {
        try inputs.validate()
        switch await selected.currentLifecycle() {
        case .idle, .failed: break
        default: throw CaptureError(.alreadyRunning)
        }
        if inputs.mode == .microphone { selected = microphone }
        else {
            selected = MicrophoneCaptureController(
                permission: inputs.mode == .both ? permission : GrantedSystemCapturePermission(),
                driver: ScreenCaptureAudioDriver(configuration: inputs), monitor: InputSignalMonitor())
        }
    }
    func currentLifecycle() async -> CaptureLifecycle { await selected.currentLifecycle() }
    func start() async throws -> CaptureHandle { try await selected.start() }
    func stop() async { await selected.stop() }
    func pause() async throws -> CapturePauseBoundary { try await selected.pause() }
    func resume() async throws { try await selected.resume() }
}

/// SCStream callbacks and the bounded common-clock buffer are serialized on one
/// queue. Native objects never cross the capture/application contract.
final class ScreenCaptureAudioDriver: NSObject, MicrophoneCaptureDriving, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let configuration: RecordingInputConfiguration
    private let queue = DispatchQueue(label: "LocalLectureSTT.system-audio")
    private var stream: SCStream?
    private var packets: ScreenCaptureAudioPackets?
    private var timer: DispatchSourceTimer?
    private var onChunk: (@Sendable (PCMChunk) -> Void)?
    private var onFailure: (@Sendable (CaptureRuntimeEvent) -> Void)?
    private var live = false
    private var stopped = false
    private var generation: UInt64 = 0
    private let flushGate = AudioRecorderOperationGate()
    private var flushCutoff: Double?
    init(configuration: RecordingInputConfiguration) { self.configuration = configuration }

    func prepare(generation: UInt64, onChunk: @escaping @Sendable (PCMChunk) -> Void,
                 onRuntimeEvent: @escaping @Sendable (CaptureRuntimeEvent) -> Void) async throws -> InputDeviceSnapshot {
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
        catch { throw systemCaptureFailure(error) }
        guard let display = content.displays.first else { throw CaptureError(.systemAudioUnavailable) }
        let filter: SCContentFilter
        if let application = configuration.application {
            guard let app = content.applications.first(where: { $0.processID == application.processID && $0.bundleIdentifier == application.bundleID }) else {
                throw CaptureError(.selectedApplicationUnavailable)
            }
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        } else {
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        }
        let config = SCStreamConfiguration()
        config.capturesAudio = true; config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000; config.channelCount = 1
        config.captureMicrophone = configuration.mode == .both
        config.width = 2; config.height = 2; config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        // No screen output is registered or persisted.
        let next = SCStream(filter: filter, configuration: config, delegate: self)
        try next.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        if configuration.mode == .both { try next.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        try queue.sync {
            guard !stopped else { throw CaptureError(.startInterrupted) }
            self.generation = generation; self.onChunk = onChunk; self.onFailure = onRuntimeEvent; stream = next
        }
        return .init(identity: "system-audio", displayName: configuration.mode == .both
            ? "\(configuration.application?.name ?? "전체 시스템") + 마이크" : configuration.application?.name ?? "전체 시스템 오디오")
    }

    func start() async throws {
        let owner = try queue.sync { () throws -> SCStream in
            guard !stopped, let stream else { throw CaptureError(.startInterrupted) }
            packets = ScreenCaptureAudioPackets(configuration: configuration, generation: generation)
            live = true
            return stream
        }
        do { try await owner.startCapture() }
        catch { throw systemCaptureFailure(error) }
        try queue.sync {
            guard !stopped else { throw CaptureError(.startInterrupted) }
            // Authorization/startCapture may suspend for seconds. Begin the
            // clock at the first delivered sample, or at successful start when
            // no callback arrived, rather than manufacturing a startup overrun.
            try packets?.beginIfNeeded(at: Self.now)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20))
            timer.setEventHandler { [weak self] in self?.emit(through: Self.now - 0.25) }
            self.timer = timer; timer.resume()
        }
    }

    func stop() async {
        let owner = queue.sync { () -> SCStream? in
            guard !stopped else { return nil }
            stopped = true; live = false; timer?.cancel(); timer = nil
            let owner = stream; stream = nil; onChunk = nil; onFailure = nil
            packets = nil
            return owner
        }
        if let owner { try? await owner.stopCapture() }
        // A queue barrier joins already-delivered callbacks before releasing the driver.
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    func flushPendingInput() async {
        try? await flushPendingInput(transition: {})
    }
    func flushPendingInput(transition: @escaping @Sendable () throws -> Void) async throws {
        await flushGate.acquire()
        let cutoff = queue.sync { () -> Double in
            let time = Self.now; flushCutoff = time; return time
        }
        // Bound timer emission while waiting for late packets. Apply the intake
        // transition on the same queue as the final drain: actor scheduling or a
        // late timer cannot leak paused samples or discard the resumed prefix.
        if queue.sync(execute: { live && !stopped }) { try? await Task.sleep(for: .milliseconds(250)) }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    defer { self.flushCutoff = nil }
                    self.emit(through: cutoff, includePartial: true)
                    do { try transition(); continuation.resume() }
                    catch { continuation.resume(throwing: error) }
                }
            }
            await flushGate.release()
        } catch { await flushGate.release(); throw error }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard live, !stopped, stream === self.stream, buffer.isValid, CMSampleBufferGetNumSamples(buffer) > 0 else { return }
        let source: RecordingAudioSource
        switch type { case .audio: source = .systemAudio; case .microphone: source = .microphone; default: return }
        if source == .systemAudio, let application = configuration.application,
           kill(application.processID, 0) != 0, errno == ESRCH { return }
        do {
            try packets?.receive(buffer, source: source)
        } catch {
            // Preserve the other input. Missing frames are represented and journalled
            // on the shared clock; never switch the selected STT source.
        }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            guard let self, self.live, !self.stopped, stream === self.stream else { return }
            self.fail()
        }
    }
    private func emit(through time: Double, includePartial: Bool = false) {
        guard live, !stopped else { return }
        let boundary = flushCutoff.map { min(time, $0) } ?? time
        do { for chunk in try packets?.drain(through: boundary, includePartial: includePartial) ?? [] { onChunk?(chunk) } }
        catch { fail() }
    }
    private func fail() {
        guard live else { return }; live = false; timer?.cancel(); timer = nil
        onFailure?(.runtimeFailure)
    }
    private static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
}

/// Native packet conversion and the common clock share this queue-confined owner.
/// Tests inject CMSampleBuffers here without starting an OS stream or requesting TCC.
final class ScreenCaptureAudioPackets {
    private let configuration: RecordingInputConfiguration
    private let generation: UInt64
    private var converters: [RecordingAudioSource: CaptureSampleConverter] = [:]
    private var timeline: SynchronizedAudioTimeline?
    init(configuration: RecordingInputConfiguration, generation: UInt64) {
        self.configuration = configuration; self.generation = generation
    }
    func beginIfNeeded(at time: Double) throws {
        if timeline == nil { timeline = try .init(configuration: configuration, generation: generation, origin: time) }
    }
    func receive(_ buffer: CMSampleBuffer, source: RecordingAudioSource) throws {
        do {
            let converter = try converters[source] ?? CaptureSampleConverter(buffer)
            converters[source] = converter
            let packet = try converter.convert(buffer)
            try beginIfNeeded(at: packet.hostSeconds)
            try timeline?.receive(packet.samples, at: packet.hostSeconds, source: source)
        } catch { converters[source] = nil; throw error }
    }
    func drain(through time: Double, includePartial: Bool = false) throws -> [PCMChunk] {
        try timeline?.drain(through: time, includePartial: includePartial) ?? []
    }
}

final class CaptureSampleConverter {
    let format: AVAudioFormat
    let converter: AVAudioConverter
    private var nextHostTime: Double?
    init(_ buffer: CMSampleBuffer) throws {
        guard let description = CMSampleBufferGetFormatDescription(buffer) else { throw CaptureError(.invalidInputFormat) }
        let input = AVAudioFormat(cmAudioFormatDescription: description)
        guard input.channelCount > 0, input.channelCount <= 32, input.sampleRate >= 8_000, input.sampleRate <= 192_000,
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: input.channelCount, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output) else { throw CaptureError(.invalidInputFormat) }
        format = input; self.converter = converter; converter.primeMethod = .none
    }
    func convert(_ buffer: CMSampleBuffer) throws -> (samples: [Float], hostSeconds: Double) {
        guard let description = CMSampleBufferGetFormatDescription(buffer), AVAudioFormat(cmAudioFormatDescription: description) == format else {
            throw CaptureError(.invalidInputFormat)
        }
        let count = CMSampleBufferGetNumSamples(buffer)
        guard count > 0, count < 192_000, let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                  frameCapacity: AVAudioFrameCount(ceil(Double(count) * 48_000 / format.sampleRate) + 4096)) else { throw CaptureError(.invalidPCM) }
        input.frameLength = AVAudioFrameCount(count)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer, at: 0, frameCount: Int32(count), into: input.mutableAudioBufferList) == noErr else { throw CaptureError(.pcmCopyFailed) }
        let box = CaptureConverterInput(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if let value = box.take() { state.pointee = .haveData; return value }
            state.pointee = .noDataNow; return nil
        }
        guard error == nil, status != .error, let channels = output.floatChannelData else { throw CaptureError(.invalidPCM) }
        // AVAudioConverter's default channel map can select only channel zero.
        // Downmix explicitly after resampling, preserving every native channel.
        var mono = [Float](repeating: 0, count: Int(output.frameLength))
        for channel in 0..<Int(output.format.channelCount) {
            for frame in mono.indices { mono[frame] += channels[channel][frame] / Float(output.format.channelCount) }
        }
        let supplied = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        guard supplied.isFinite else { throw CaptureError(.invalidPCM) }
        // Preserve actual packet gaps, but keep the converter's few filter-tail
        // frames continuous rather than inventing a hole at each native buffer.
        let start = nextHostTime.flatMap { abs($0 - supplied) <= 0.002 ? $0 : nil } ?? supplied
        nextHostTime = start + Double(output.frameLength) / 48_000
        return (mono, start)
    }
}

private func systemCaptureFailure(_ error: Error) -> CaptureError {
    let value = error as NSError
    return CaptureError(value.domain == SCStreamErrorDomain && value.code == SCStreamError.Code.userDeclined.rawValue
        ? .systemAudioPermissionDenied : .systemAudioUnavailable)
}
private final class CaptureConverterInput: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AVAudioPCMBuffer?
    init(_ value: AVAudioPCMBuffer) { self.value = value }
    func take() -> AVAudioPCMBuffer? { lock.withLock { defer { value = nil }; return value } }
}
