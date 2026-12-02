@preconcurrency import CoreML
import FluidAudio
import Foundation
import Darwin

enum FluidSpeakerProfile {
    static let identity = try! EngineIdentity(id: EngineID("fluidaudio-offline"), version: "5be40c5efd544dfa8dcc6feea22c8068e5a10763+local-offline.2")
    static let checksum = "bd24d36e2aefd9d7949a8d753632a1667dd35605283a9dc9824a7449a0c596b1"
    static func supports(_ d: ModelPackageDescriptor) -> Bool {
        d.engine == identity && d.model.id.rawValue == "FluidInference/speaker-diarization-coreml" &&
        d.model.revision == "7eab74f3463c736418d0eb10296261ae581146c9" && d.model.checksum == checksum &&
        d.format == "coreml-community-1-v1" && d.variant == "community-1-offline" &&
        d.quantization == "upstream-mixed-precision" && d.compute == "CoreML.all;FBank.cpuOnly;VBx.default"
    }
    static func psi(_ data: Data) throws -> [Double] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tensors = root["tensors"] as? [String: Any], let psi = tensors["psi"] as? [String: Any],
              let encoded = psi["data_base64"] as? String, let bytes = Data(base64Encoded: encoded), bytes.count == 128 * 4 else {
            throw ModelRepositoryCode.incompatible
        }
        let values = stride(from: 0, to: bytes.count, by: 4).map { offset -> Double in
            let bits = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            return Double(Float(bitPattern: UInt32(littleEndian: bits)))
        }
        guard values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw ModelRepositoryCode.incompatible }
        return values
    }
}

/// Repository verification hashes every pinned file before invoking this validator.
struct ProductModelValidator: OfflineModelFormatValidating {
    func validate(_ descriptor: ModelPackageDescriptor, directory: ModelPackageDirectory) async throws {
        if descriptor.engine.id == WhisperCppProfile.identity.id {
            try await WhisperCppModelValidator().validate(descriptor, directory: directory)
        } else {
            guard FluidSpeakerProfile.supports(descriptor) else { throw ModelRepositoryCode.incompatible }
            _ = try FluidSpeakerProfile.psi(directory.readMetadata("plda-parameters.json"))
        }
    }
}

/// Infrastructure-only seam. Returning/throwing means all backend work has joined.
protocol SpeakerAudioBackend: Sendable {
    func analyze(audio: URL, durationMs: Int64, model: ModelPackageDescriptor) async throws -> [SpeakerTurn]
}

struct FluidSpeakerBackend: SpeakerAudioBackend {
    let models: FileModelRepository
    func analyze(audio: URL, durationMs: Int64, model: ModelPackageDescriptor) async throws -> [SpeakerTurn] {
        guard FluidSpeakerProfile.supports(model) else { throw DiarizationFailure.modelUnavailable }
        let lease = try await models.acquireUseLease(model.key)
        defer { lease.release() }
        guard lease.descriptor == model else { throw DiarizationFailure.conflict }
        guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw ModelRepositoryCode.storageUnavailable }
        let base = URL(fileURLWithPath: String(cString: resolved)); free(resolved)
        let directory = base.appendingPathComponent("stt-speaker-model-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Load only private verified copies. Never give a mutable installation tree to Core ML.
        do {
            let snapshot = try ModelPackageDirectory(url: directory)
            for file in model.files {
                try await lease.directory.copy(file.path, to: snapshot, chunk: { try lease.check() })
                let (size, digest) = try await snapshot.hash(file.path, chunk: { try Task.checkCancellation() })
                guard size == file.byteCount, digest == file.sha256 else { throw ModelRepositoryCode.integrityMismatch }
            }
            try lease.check()
            let worker = Task.detached(priority: .userInitiated) {
                try await Self.process(audio: audio, modelDirectory: directory, durationMs: durationMs)
            }
            let turns = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            try Task.checkCancellation(); try lease.check()
            try FileManager.default.removeItem(at: directory)
            return turns
        } catch {
            // Cleanup errors are actionable; a normal cancellation cannot hide them.
            do { try FileManager.default.removeItem(at: directory) }
            catch { throw ModelRepositoryCode.cleanupFailed }
            throw error
        }
    }

    /// Intentionally never calls prepareModels(), load(), ModelHub or download APIs.
    static func process(audio: URL, modelDirectory: URL, durationMs: Int64) async throws -> [SpeakerTurn] {
        AppLogger.mirrorsToConsole = false
        AppLogger.minimumLevel = .warning
        func load(_ name: String, cpu: Bool = false) throws -> MLModel {
            try Task.checkCancellation()
            let configuration = MLModelConfiguration(); configuration.computeUnits = cpu ? .cpuOnly : .all
            return try MLModel(contentsOf: modelDirectory.appendingPathComponent(name + ".mlmodelc"), configuration: configuration)
        }
        let models = try OfflineDiarizerModels(segmentationModel: load("Segmentation"), fbankModel: load("FBank", cpu: true),
            embeddingModel: load("Embedding"), pldaRhoModel: load("PldaRho"),
            pldaPsi: FluidSpeakerProfile.psi(Data(contentsOf: modelDirectory.appendingPathComponent("plda-parameters.json"))), compilationDuration: 0)
        let manager = OfflineDiarizerManager(config: .default)
        manager.initialize(models: models)
        try Task.checkCancellation()
        // Own the decoder's PCM file alongside the verified model snapshot. A
        // cancellation is checked between conversion chunks, not only at inference.
        let (source, loadDuration) = try AudioSourceFactory().makeDiskBackedSource(
            from: audio, targetSampleRate: 16_000, temporaryDirectory: modelDirectory)
        defer { source.cleanup() }
        let result: DiarizationResult
        do { result = try await manager.process(audioSource: source, audioLoadingSeconds: loadDuration) }
        catch OfflineDiarizationError.noSpeechDetected { try Task.checkCancellation(); return [] }
        try Task.checkCancellation()
        return try result.segments.map { value in
            let start = Double(value.startTimeSeconds) * 1000, end = Double(value.endTimeSeconds) * 1000
            guard start.isFinite, end.isFinite, start >= 0, end > start,
                  start < Double(durationMs), end <= Double(durationMs) + 100 else { throw DiarizationFailure.invalidResult }
            // Frame reconstruction may extend one frame beyond the AAC duration.
            let from = Int64(start.rounded()), to = min(durationMs, Int64(end.rounded()))
            guard to > from else { throw DiarizationFailure.invalidResult }
            return .init(speaker: value.speakerId, startMs: from, endMs: to)
        }
    }
}
