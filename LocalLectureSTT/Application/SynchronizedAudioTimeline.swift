import Foundation

protocol SystemAudioSourceListing: Sendable {
    func applications() async throws -> [SystemAudioApplication]
}

/// Bounded jitter buffer on one host clock. Missing input occupies its original
/// time; neither silence nor a failed source can shorten the other recording.
struct SynchronizedAudioTimeline {
    static let sampleRate = 48_000
    static let blockFrames = 960
    static let capacity = 48_000 * 3
    struct Ring {
        var values = [Float](repeating: 0, count: capacity)
        var stamps = [Int64](repeating: -1, count: capacity)
    }
    let configuration: RecordingInputConfiguration
    let generation: UInt64
    private(set) var origin: Double
    private var rings: [RecordingAudioSource: Ring]
    private(set) var nextFrame: Int64 = 0
    private var sequence: UInt64 = 0

    init(configuration: RecordingInputConfiguration, generation: UInt64, origin: Double) throws {
        try configuration.validate()
        guard origin.isFinite else { throw CaptureError(.invalidPCM) }
        self.configuration = configuration; self.generation = generation; self.origin = origin
        rings = Dictionary(uniqueKeysWithValues: configuration.mode.sources.map { ($0, Ring()) })
    }

    mutating func receive(_ samples: [Float], at hostSeconds: Double, source: RecordingAudioSource) throws {
        guard hostSeconds.isFinite, samples.count <= Self.capacity, samples.allSatisfy(\.isFinite), rings[source] != nil else {
            throw CaptureError(.invalidPCM)
        }
        // Callback arrival order is not capture order. Until the first output,
        // move the origin backwards without losing any already-buffered input.
        // After output, the published media clock must never move.
        if nextFrame == 0, hostSeconds < origin { try prependOrigin(hostSeconds) }
        let position = ((hostSeconds - origin) * Double(Self.sampleRate)).rounded()
        guard position.isFinite, abs(position) < Double(Int64.max / 2),
              samples.count <= Self.capacity, samples.allSatisfy(\.isFinite), rings[source] != nil else { throw CaptureError(.invalidPCM) }
        let first = Int64(position)
        guard first <= nextFrame + Int64(Self.capacity) else { throw CaptureError(.invalidPCM) }
        // Mutate in place: no duration-sized buffer and no copy-on-write per sample.
        for (index, value) in samples.enumerated() {
            let frame = first + Int64(index)
            guard frame >= nextFrame else { continue }
            guard frame < nextFrame + Int64(Self.capacity) else { throw CaptureError(.recordingBackpressure) }
            let slot = Int(frame % Int64(Self.capacity))
            rings[source]!.values[slot] = value
            rings[source]!.stamps[slot] = frame
        }
    }

    private mutating func prependOrigin(_ earlier: Double) throws {
        let shift = ((origin - earlier) * Double(Self.sampleRate)).rounded()
        guard shift.isFinite, shift < Double(Self.capacity) else { throw CaptureError(.recordingBackpressure) }
        let offset = Int64(shift)
        // Check before mutating so a rejected packet cannot erase a healthy input.
        guard rings.values.allSatisfy({ ring in ring.stamps.allSatisfy { $0 < 0 || $0 + offset < Int64(Self.capacity) } }) else {
            throw CaptureError(.recordingBackpressure)
        }
        for source in configuration.mode.sources {
            let old = rings[source]!
            var shifted = Ring()
            for index in old.stamps.indices where old.stamps[index] >= 0 {
                let frame = old.stamps[index] + offset
                shifted.stamps[Int(frame)] = frame; shifted.values[Int(frame)] = old.values[index]
            }
            rings[source] = shifted
        }
        origin = earlier
    }

    mutating func drain(through hostSeconds: Double, maximumBlocks: Int = 200, includePartial: Bool = false) throws -> [PCMChunk] {
        let target = ((hostSeconds - origin) * Double(Self.sampleRate)).rounded(.down)
        guard target.isFinite, target >= 0, target < Double(Int64.max / 2), maximumBlocks > 0 else { return [] }
        guard target - Double(nextFrame) <= Double(Self.capacity) else { throw CaptureError(.recordingBackpressure) }
        var output: [PCMChunk] = []
        while (includePartial ? nextFrame < Int64(target) : nextFrame + Int64(Self.blockFrames) <= Int64(target)), output.count < maximumBlocks {
            let count = Int(min(Int64(Self.blockFrames), Int64(target) - nextFrame))
            var tracks: [RecordingAudioSource: [Float]] = [:]
            var missing: [RecordingAudioSource] = []
            for source in configuration.mode.sources {
                var values = [Float](repeating: 0, count: count)
                var absent = false
                for index in 0..<count {
                    let frame = nextFrame + Int64(index), slot = Int(frame % Int64(Self.capacity))
                    if rings[source]!.stamps[slot] == frame { values[index] = rings[source]!.values[slot] }
                    else { absent = true }
                }
                tracks[source] = values
                if absent { missing.append(source) }
            }
            output.append(try .init(generation: generation, sequence: sequence,
                format: .init(sampleRate: Double(Self.sampleRate), channelCount: 1), frameCount: count,
                sourceSampleTime: nextFrame, samples: tracks[configuration.transcriptionSource]!,
                companionSamples: configuration.secondarySource.flatMap { tracks[$0] }, missingSources: missing))
            nextFrame += Int64(count); sequence += 1
        }
        return output
    }
}
