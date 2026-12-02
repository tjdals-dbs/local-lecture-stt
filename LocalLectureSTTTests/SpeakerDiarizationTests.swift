import AVFoundation
import Darwin
import XCTest
@testable import LocalLectureSTT

final class SpeakerDiarizationTests: XCTestCase {
    private func descriptor() throws -> ModelPackageDescriptor {
        try XCTUnwrap(BundledModelCatalogLoader().load().entries.first { FluidSpeakerProfile.supports($0) })
    }
    private func fixture() async throws -> DetailFixture {
        let value = try await DetailFixture.make()
        addTeardownBlock { try await value.database.close(); chmod(value.audio.root.path, 0o755); value.audio.clean() }
        return value
    }
    private func service(_ f: DetailFixture, _ backend: any SpeakerAudioBackend = SpeakerTestBackend()) -> FileSpeakerDiarizationService {
        .init(roots: f.audio.roots, activity: f.activity, backend: backend)
    }
    private func segment(_ start: Int64, _ end: Int64, id: TranscriptSegmentID = .init()) throws -> TranscriptSegment {
        try .init(id: id, sequence: .init(0), startMs: .init(start), endMs: .init(end), originalText: "수정 전", text: "수정한 문장", language: .init("ko"))
    }
    private func analysis(_ f: DetailFixture) throws -> SpeakerAnalysis {
        let d = try descriptor()
        return .init(schemaVersion: 1, id: UUID(), sessionID: f.audio.location.sessionID, createdAt: Date(),
            engine: d.engine, model: d.model, sourceSHA256: String(repeating: "a", count: 64), durationMs: 2000,
            state: .processing, speakers: [], turns: [], overrides: [], revision: 0)
    }
    func testLabelsAreStableByFirstAppearanceAndMixedUnknownCoverageIsConservative() async throws {
        let f = try await fixture(); var value = try analysis(f)
        try value.complete(with: [.init(speaker: "z", startMs: 1000, endMs: 2000), .init(speaker: "x", startMs: 0, endMs: 900)])
        XCTAssertEqual(value.speakers.map(\.id), ["A", "B"])
        XCTAssertEqual(value.label(for: try segment(0, 900)), .speaker("A"))
        XCTAssertEqual(value.label(for: try segment(800, 1100)), .multiple)
        XCTAssertEqual(value.label(for: try segment(900, 1000)), .unknown)
        XCTAssertEqual(value.label(for: try segment(900, 900)), .unknown)
        XCTAssertEqual(value.label(for: try segment(800, 1000)), .speaker("A"))
        XCTAssertEqual(value.label(for: try segment(801, 1000)), .unknown)
        XCTAssertEqual(SpeakerAnalysis.identifier(25), "Z"); XCTAssertEqual(SpeakerAnalysis.identifier(26), "AA")
        try value.validate(at: f.audio.location, name: value.filename)
        XCTAssertEqual(try JSONDecoder().decode(SpeakerAnalysis.self, from: JSONEncoder().encode(value)), value)
    }
    func testOverlappingSameSpeakerTurnsDoNotFabricateCoverage() async throws {
        let f = try await fixture(); var value = try analysis(f)
        try value.complete(with: [.init(speaker: "x", startMs: 0, endMs: 300), .init(speaker: "x", startMs: 100, endMs: 350)])
        XCTAssertEqual(value.label(for: try segment(0, 1000)), .unknown)
    }
    func testInvalidTurnsAndNamesAreRejectedWithoutPublishingComplete() async throws {
        let f = try await fixture(); var value = try analysis(f)
        for turn in [SpeakerTurn(speaker: "", startMs: 0, endMs: 2), .init(speaker: "a", startMs: -1, endMs: 2),
                     .init(speaker: "a", startMs: 0, endMs: 2001), .init(speaker: "a", startMs: 1, endMs: 1)] {
            XCTAssertThrowsError(try value.complete(with: [turn]))
            XCTAssertEqual(value.state, .processing)
        }
        XCTAssertFalse(SpeakerAnalysis.validName(" \n")); XCTAssertFalse(SpeakerAnalysis.validName("a\0"))
        XCTAssertFalse(SpeakerAnalysis.validName(String(repeating: "한", count: 81)))
    }
    func testRealFilesAndAudioDecodePreservedThroughAnalysisRenameAssignmentAndRerun() async throws {
        let f = try await fixture(), source = try f.bytes(), worker = service(f)
        let first = try await worker.analyze(at: f.audio.location, model: descriptor())
        XCTAssertEqual(first.state, .complete); XCTAssertEqual(first.speakers.count, 2)
        let loaded = try await f.store.load(f.audio.location), segment = try XCTUnwrap(loaded.transcript?.segments.first)
        let renamed = try await worker.edit(at: f.audio.location, expected: first, change: .rename(id: "A", name: "교수님"))
        let assigned = try await worker.edit(at: f.audio.location, expected: renamed, change: .assign(segment: segment, speakerID: "B"))
        XCTAssertEqual(assigned.label(for: segment), .speaker("B"))
        let second = try await worker.analyze(at: f.audio.location, model: descriptor())
        XCTAssertNotEqual(second.id, first.id)
        let history = try await worker.history(at: f.audio.location)
        XCTAssertEqual(history.analyses.count, 2); XCTAssertTrue(history.analyses.contains(assigned))
        XCTAssertEqual(try f.bytes(), source)
        let auto = try await worker.edit(at: f.audio.location, expected: assigned, change: .automatic(segment: segment))
        XCTAssertTrue(auto.overrides.isEmpty); XCTAssertEqual(auto.speakers[0].name, "교수님")
        let canonical = try XCTUnwrap(realpath(f.audio.root.path, nil)); defer { free(canonical) }
        let references = try SessionModelReferenceChecker.scan(URL(fileURLWithPath: String(cString: canonical)), rootID: f.audio.location.rootID, descriptor: descriptor())
        XCTAssertEqual(references.sessions.map(\.sessionID), [f.audio.location.sessionID])
        XCTAssertTrue(references.sessions[0].checksumMatches)
    }
    func testManualSpeakerSurvivesTextEditButNeverTransfersToReplacementIDOrTime() async throws {
        let f = try await fixture(), worker = service(f)
        let first = try await worker.analyze(at: f.audio.location, model: descriptor())
        let loaded = try await f.store.load(f.audio.location), original = try XCTUnwrap(loaded.transcript?.segments.first)
        let edited = try await worker.edit(at: f.audio.location, expected: first, change: .assign(segment: original, speakerID: nil))
        try await f.store.updateText(f.audio.location, segment: original.id, expected: original.text, text: "사용자가 편집")
        let changed = try await f.store.load(f.audio.location), current = try XCTUnwrap(changed.transcript?.segments.first)
        XCTAssertEqual(edited.label(for: current), .unknown)
        XCTAssertEqual(edited.label(for: try segment(0, 1000)), .speaker("A"))
        XCTAssertEqual(edited.label(for: try segment(0, 900, id: original.id)), .speaker("A"))
        do { _ = try await worker.edit(at: f.audio.location, expected: edited, change: .assign(segment: original, speakerID: "B")); XCTFail("stale transcript") }
        catch { XCTAssertEqual(error as? DiarizationFailure, .conflict) }
    }
    func testStaleAnalysisAndUnknownSpeakerEditsCannotOverwriteSavedNames() async throws {
        let f = try await fixture(), worker = service(f)
        let first = try await worker.analyze(at: f.audio.location, model: descriptor())
        let latest = try await worker.edit(at: f.audio.location, expected: first, change: .rename(id: "A", name: "저장된 이름"))
        do { _ = try await worker.edit(at: f.audio.location, expected: first, change: .rename(id: "A", name: "옛 화면")); XCTFail() }
        catch { XCTAssertEqual(error as? DiarizationFailure, .conflict) }
        do { _ = try await worker.edit(at: f.audio.location, expected: latest, change: .rename(id: "X", name: "없는 화자")); XCTFail() }
        catch { XCTAssertEqual(error as? DiarizationFailure, .invalidResult) }
        let h = try await worker.history(at: f.audio.location); XCTAssertEqual(h.analyses, [latest])
    }
    func testFailureAndCancellationPreservePriorResultAndAllCanonicalBytes() async throws {
        let f = try await fixture(), before = try f.bytes()
        let original = try await service(f).analyze(at: f.audio.location, model: descriptor())
        for cancel in [false, true] {
            let worker = service(f, SpeakerTestBackend(failure: cancel ? CancellationError() : DiarizationFailure.inference))
            let result = try await worker.analyze(at: f.audio.location, model: descriptor())
            XCTAssertEqual(result.state, cancel ? .cancelled : .failed)
            XCTAssertTrue(result.turns.isEmpty)
        }
        let history = try await service(f).history(at: f.audio.location)
        XCTAssertEqual(history.analyses.count, 3); XCTAssertTrue(history.analyses.contains(original))
        XCTAssertEqual(try f.bytes(), before)
        let counts = await f.audio.bookmarks.counts(); XCTAssertEqual(counts[0], counts[1])
    }
    func testCancellationHoldsOwnershipUntilBackendActuallyJoins() async throws {
        let f = try await fixture(), gate = T14Gate(), worker = service(f, SpeakerTestBackend(gate: gate))
        let model = try descriptor(), before = try f.bytes()
        let work = Task { try await worker.analyze(at: f.audio.location, model: model) }
        try await gate.wait(); work.cancel()
        let blocked = await f.activity.claimRecovery(at: f.audio.location); XCTAssertNil(blocked)
        let edit = await f.activity.claimUserOperation(at: f.audio.location); XCTAssertNil(edit)
        do { _ = try await f.activity.reserveRecordingCreation(rootID: f.audio.location.rootID); XCTFail() } catch { }
        do { _ = try await worker.analyze(at: f.audio.location, model: model); XCTFail() }
        catch { XCTAssertEqual(error as? SessionDetailFailure, .busy) }
        await gate.release(); let result = try await work.value
        XCTAssertEqual(result.state, .cancelled); XCTAssertEqual(try f.bytes(), before)
        let claim = await f.activity.claimRecovery(at: f.audio.location); XCTAssertNotNil(claim)
        if let claim { await f.activity.release(claim) }
    }
    func testWriteFailureIsNotSuccessfulCompletionAndDoesNotOverwriteOldResult() async throws {
        let f = try await fixture(), before = try f.bytes()
        let old = try await service(f).analyze(at: f.audio.location, model: descriptor())
        let worker = FileSpeakerDiarizationService(roots: f.audio.roots, activity: f.activity, backend: SpeakerTestBackend(), beforeWrite: {
            if $0.state == .complete { throw DiarizationFailure.persistence }
        })
        do { _ = try await worker.analyze(at: f.audio.location, model: descriptor()); XCTFail() }
        catch { XCTAssertEqual(error as? DiarizationFailure, .persistence) }
        let h = try await worker.history(at: f.audio.location)
        XCTAssertTrue(h.analyses.contains(old)); XCTAssertTrue(h.analyses.contains { $0.state == .processing })
        XCTAssertEqual(try f.bytes(), before)
        let counts = await f.audio.bookmarks.counts(); XCTAssertEqual(counts[0], counts[1])
    }
    func testCorruptFutureSchemaSymlinkAndMismatchedAudioArePreservedAndReported() async throws {
        let f = try await fixture(), worker = service(f)
        let good = try await worker.analyze(at: f.audio.location, model: descriptor())
        let malformed = "speakers-\(UUID().uuidString.lowercased()).json"
        try Data("bad json".utf8).write(to: f.audio.url(malformed))
        let future = "speakers-\(UUID().uuidString.lowercased()).json"
        try Data("{\"schemaVersion\":999}".utf8).write(to: f.audio.url(future))
        let link = "speakers-\(UUID().uuidString.lowercased()).json"
        try FileManager.default.createSymbolicLink(at: f.audio.url(link), withDestinationURL: f.audio.url(good.filename))
        let before = try f.bytes(), history = try await worker.history(at: f.audio.location)
        XCTAssertEqual(history.analyses, [good]); XCTAssertEqual(Set(history.unreadable), Set([malformed, future, link]))
        XCTAssertEqual(try f.bytes(), before)
        var audio = try Data(contentsOf: f.audio.url("audio.m4a")); audio.append(0)
        try audio.write(to: f.audio.url("audio.m4a"))
        let changed = try await worker.history(at: f.audio.location)
        XCTAssertTrue(changed.analyses.isEmpty); XCTAssertEqual(changed.unreadable.count, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.audio.url(good.filename).path))
    }
    func testLegacyReadAndReadOnlyHistoryDoNotNeedMigrationOrModel() async throws {
        let f = try await fixture(), worker = service(f), before = try f.bytes()
        let empty = try await worker.history(at: f.audio.location); XCTAssertTrue(empty.analyses.isEmpty)
        let saved = try await worker.analyze(at: f.audio.location, model: descriptor())
        XCTAssertEqual(chmod(f.audio.root.path, 0o555), 0)
        let loaded = try await worker.history(at: f.audio.location); XCTAssertEqual(loaded.analyses, [saved])
        do { _ = try await worker.analyze(at: f.audio.location, model: descriptor()); XCTFail() } catch { }
        XCTAssertEqual(try f.bytes(), before)
    }
    func testSourceReplacementDuringInferenceDoesNotPublishStaleLabels() async throws {
        let f = try await fixture(), gate = T14Gate(), worker = service(f, SpeakerTestBackend(gate: gate)), model = try descriptor()
        let work = Task { try await worker.analyze(at: f.audio.location, model: model) }
        try await gate.wait()
        var bytes = try Data(contentsOf: f.audio.url("audio.m4a")); bytes.append(0)
        try bytes.write(to: f.audio.url("audio.m4a"), options: .atomic)
        await gate.release()
        do { _ = try await work.value; XCTFail() } catch { }
        let history = try await worker.history(at: f.audio.location)
        XCTAssertTrue(history.analyses.isEmpty); XCTAssertEqual(history.unreadable.count, 1)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("audio.m4a")), bytes)
    }
    func testCatalogPinsCompleteOfflinePayloadAndModelValidatorRejectsWrongIdentity() throws {
        let d = try descriptor(), catalog = try BundledModelCatalogLoader().load()
        XCTAssertEqual(d.files.count, 24); XCTAssertEqual(d.files.reduce(Int64(0)) { $0 + $1.byteCount }, 21_626_800)
        XCTAssertEqual(catalog.deliveries.first { $0.key == d.key }?.locations.count, 24)
        XCTAssertTrue(d.files.contains { $0.path == "NOTICE.md" })
        XCTAssertThrowsError(try FluidSpeakerProfile.psi(Data("{}".utf8)))
        XCTAssertFalse(FluidSpeakerProfile.supports(catalog.entries[0]))
    }
    func testPublicationRechecksSourceAfterWriteHookAndRetainsInterruptedAnalysis() async throws {
        let f = try await fixture(), before = try f.bytes()
        let worker = FileSpeakerDiarizationService(roots: f.audio.roots, activity: f.activity, backend: SpeakerTestBackend(), beforeWrite: { value in
            if value.state == .complete {
                // Simulates an external metadata change at the final publication boundary.
                let bytes = try Data(contentsOf: f.audio.url("metadata.json"))
                try bytes.write(to: f.audio.url("metadata.json"), options: .atomic)
            }
        })
        do { _ = try await worker.analyze(at: f.audio.location, model: descriptor()); XCTFail("stale source published") } catch { }
        let h = try await worker.history(at: f.audio.location)
        XCTAssertEqual(h.analyses.count, 1); XCTAssertEqual(h.analyses[0].state, .processing)
        XCTAssertEqual(try f.bytes(), before)
    }
    func testFinalizationAndLiveSessionOwnershipBlockAnalysisBeforeFileCreation() async throws {
        let f = try await fixture(), before = try f.bytes(), worker = service(f)
        let owner = try await f.activity.reserveRecordingCreation(rootID: f.audio.location.rootID)
        do { _ = try await worker.analyze(at: f.audio.location, model: descriptor()); XCTFail() }
        catch { XCTAssertEqual(error as? SessionDetailFailure, .busy) }
        await f.activity.release(owner)
        let checkpoint = f.audio.url(FinalizationFileAccess.checkpoint)
        let checkpointBytes = try Data(contentsOf: checkpoint)
        try Data("{}".utf8).write(to: checkpoint)
        do { _ = try await worker.analyze(at: f.audio.location, model: descriptor()); XCTFail("unfinished session admitted") } catch { }
        try checkpointBytes.write(to: checkpoint)
        let h = try await worker.history(at: f.audio.location); XCTAssertTrue(h.analyses.isEmpty)
        XCTAssertEqual(try f.bytes(), before)
    }
    func testInvalidModelOutputCannotPublishLabelsAndSilenceIsACompleteEmptyResult() async throws {
        let f = try await fixture(), before = try f.bytes()
        let broken = service(f, SpeakerTestBackend(turns: [.init(speaker: "bad", startMs: 0, endMs: 2001)]))
        let failed = try await broken.analyze(at: f.audio.location, model: descriptor())
        XCTAssertEqual(failed.state, .failed); XCTAssertEqual(failed.failure, .invalidResult)
        let silent = try await service(f, SpeakerTestBackend(turns: [])).analyze(at: f.audio.location, model: descriptor())
        XCTAssertEqual(silent.state, .complete); XCTAssertTrue(silent.speakers.isEmpty)
        XCTAssertEqual(try f.bytes(), before)
    }
}

struct SpeakerTestBackend: SpeakerAudioBackend {
    var gate: T14Gate?
    var failure: (any Error)?
    var turns: [SpeakerTurn]?
    func analyze(audio: URL, durationMs: Int64, model: ModelPackageDescriptor) async throws -> [SpeakerTurn] {
        // Actual AAC decode from the private snapshot; fake only the recognition result.
        let file = try AVAudioFile(forReading: audio)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024) else { throw DiarizationFailure.inference }
        try file.read(into: buffer); guard buffer.frameLength > 0 else { throw DiarizationFailure.inference }
        if let gate { await gate.hold() }
        if let failure { throw failure }
        return turns ?? [.init(speaker: "teacher", startMs: 0, endMs: 1000), .init(speaker: "student", startMs: 1000, endMs: min(2000, durationMs))]
    }
}

extension SpeakerDiarizationTests {
    @MainActor func testDetailUIUsesRealStoreForAnalysisNamesSpeakerEditsAndReload() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let repo = try UIModelRepository(descriptor: descriptor()); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: ProductionSpeechModel.supports)
        await models.refresh()
        XCTAssertTrue(models.choices.isEmpty); XCTAssertEqual(models.speakerChoices.count, 1)
        let worker = service(f), vm = SessionDetailViewModel(store: f.store, player: SpeakerPlayback(), models: models, diarizer: worker)
        let item = try await f.catalog.orderedItems()[0]
        _ = await vm.select(item); XCTAssertTrue(vm.canDiarize)
        let before = try f.bytes()
        await vm.startDiarization()
        XCTAssertEqual(vm.speakerAnalysis?.state, .complete); XCTAssertFalse(vm.currentWork().active)
        XCTAssertFalse(vm.currentWork().requiresAttention)
        let row = try XCTUnwrap(vm.displayedSegments.first)
        XCTAssertEqual(vm.speakerLabel(row), "화자 A")
        await vm.changeSpeaker(.rename(id: "A", name: "교수님")); XCTAssertEqual(vm.speakerLabel(row), "교수님")
        await vm.changeSpeaker(.assign(segment: row, speakerID: "B")); XCTAssertEqual(vm.speakerLabel(row), "화자 B")
        await vm.refresh(); XCTAssertEqual(vm.speakerLabel(row), "화자 B")
        XCTAssertEqual(try f.bytes(), before)
        vm.edit(row); vm.draft = "원문 수동 수정 가능"; await vm.save()
        XCTAssertEqual(vm.displayedSegments.first?.text, "원문 수동 수정 가능")
        XCTAssertEqual(vm.speakerLabel(vm.displayedSegments[0]), "화자 B")
    }
    @MainActor func testDetailQuiesceJoinsAnalysisAndCancellationDoesNotRequestAttention() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let repo = try UIModelRepository(descriptor: descriptor()); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: ProductionSpeechModel.supports); await models.refresh()
        let gate = T14Gate(), worker = service(f, SpeakerTestBackend(gate: gate))
        let vm = SessionDetailViewModel(store: f.store, player: SpeakerPlayback(), models: models, diarizer: worker)
        _ = await vm.select(try await f.catalog.orderedItems()[0])
        let work = Task { await vm.startDiarization() }
        try await gate.wait()
        XCTAssertTrue(vm.diarizing); XCTAssertTrue(vm.currentWork().active); XCTAssertFalse(vm.canEdit)
        let shutdown = Task { await vm.quiesce() }
        // quiesce joins the same worker; explicitly request cancellation before releasing its gate.
        vm.cancelDiarization(); await gate.release(); await shutdown.value; await work.value
        XCTAssertFalse(vm.busy); XCTAssertFalse(vm.currentWork().active); XCTAssertFalse(vm.currentWork().requiresAttention)
        let history = try await worker.history(at: f.audio.location)
        XCTAssertEqual(history.analyses.first?.state, .cancelled)
    }
    @MainActor func testDetailFailureSurvivesWindowCleanupAndKeepsPreviousSelection() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let old = try await service(f).analyze(at: f.audio.location, model: descriptor())
        let repo = try UIModelRepository(descriptor: descriptor()); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: ProductionSpeechModel.supports); await models.refresh()
        let vm = SessionDetailViewModel(store: f.store, player: SpeakerPlayback(), models: models,
            diarizer: service(f, SpeakerTestBackend(failure: DiarizationFailure.inference)))
        _ = await vm.select(try await f.catalog.orderedItems()[0]); await vm.startDiarization()
        XCTAssertEqual(vm.speakerAnalysis?.id, old.id); XCTAssertTrue(vm.currentWork().requiresAttention)
        await vm.stopPlayback(); XCTAssertTrue(vm.currentWork().requiresAttention); XCTAssertFalse(vm.currentWork().active)
    }
    @MainActor func testUnavailableModelAndActiveDraftBlockAnalysisAdmission() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let repo = try UIModelRepository(descriptor: descriptor())
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: ProductionSpeechModel.supports); await models.refresh()
        let vm = SessionDetailViewModel(store: f.store, player: SpeakerPlayback(), models: models, diarizer: service(f))
        _ = await vm.select(try await f.catalog.orderedItems()[0]); XCTAssertFalse(vm.canDiarize)
        await repo.setState(.usable); await models.refresh(); XCTAssertTrue(vm.canDiarize)
        vm.edit(vm.displayedSegments[0]); XCTAssertFalse(vm.canDiarize)
        await vm.startDiarization(); XCTAssertTrue(vm.speakerHistory.analyses.isEmpty)
    }
}

@MainActor private final class SpeakerPlayback: SessionPlaybackControlling {
    func snapshots() -> AsyncStream<SessionPlaybackSnapshot> { AsyncStream { $0.yield(.init()); $0.finish() } }
    func open(_ location: SessionLocation) async throws {}
    func play() async throws {}
    func pause() {}
    func seek(to milliseconds: Int64) async throws {}
    func close() async {}
}
