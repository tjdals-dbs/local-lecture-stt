import Darwin
import XCTest
@testable import LocalLectureSTT

final class TranscriptionQualityTests: XCTestCase {
    func testLegacyOptionsAndVocabularyBudget() throws {
        let data = Data(#"{"partialResults":true,"timestamps":true,"temperature":0,"computeMode":"default"}"#.utf8)
        let legacy = try JSONDecoder().decode(STTInferenceOptions.self, from: data)
        XCTAssertEqual(legacy.quality, .standard)
        let terms = String(repeating: "한", count: 60)
        let prefs = try SpeechQualityPreferences(strategy: .accuracy, vocabulary: terms)
        let hints = try XCTUnwrap(prefs.hints(context: String(repeating: "문맥", count: 100)))
        XCTAssertTrue(hints.promptText.hasPrefix(terms)); XCTAssertLessThanOrEqual(hints.promptText.utf8.count, 223)
        XCTAssertThrowsError(try SpeechQualityPreferences(vocabulary: terms + "한"))
        XCTAssertThrowsError(try SpeechQualityPreferences(vocabulary: "NUL\0"))
        XCTAssertEqual(try JSONDecoder().decode(SpeechQualityPreferences.self, from: JSONEncoder().encode(prefs)), prefs)
    }
}

extension TranscriptionQualityTests {
    private func rangedDocument(_ session: SessionID) throws -> TranscriptDocument {
        try .init(sessionId: session, segments: [(0, 500, "앞 문장"), (600, 1000, "수정할 문장"), (1200, 1800, "뒤 문장")].enumerated().map { i, v in
            try .init(id: .init(), sequence: .init(Int64(i)), startMs: .init(Int64(v.0)), endMs: .init(Int64(v.1)),
                      originalText: v.2, text: v.2, language: .init("ko"))
        })
    }

    func testRangeExpansionClosesOverOverlappingAndNonMonotonicDisplayOrder() throws {
        let session = SessionID(), doc = try rangedDocument(session)
        let range = try RetranscriptionSelection.resolve(.init(650, 900), in: doc, duration: 2000)
        XCTAssertEqual(range.effective, try .init(600, 1000)); XCTAssertEqual(range.segmentIDs, [doc.segments[1].id])
        let between = try RetranscriptionSelection.resolve(.init(200, 1300), in: doc, duration: 2000)
        XCTAssertEqual(between.effective, try .init(0, 1800)); XCTAssertEqual(between.segmentIDs, doc.segments.map(\.id))
        let weird = try TranscriptDocument(sessionId: session, segments: [(0, 1000), (2000, 2500), (500, 1500), (2400, 2800)].enumerated().map { i, t in
            try .init(id: .init(), sequence: .init(Int64(i)), startMs: .init(Int64(t.0)), endMs: .init(Int64(t.1)), originalText: "문장", text: "문장", language: .init("ko"))
        })
        let expanded = try RetranscriptionSelection.resolve(.init(800, 900), in: weird, duration: 3000)
        XCTAssertEqual(expanded.effective, try .init(0, 2800)); XCTAssertEqual(expanded.segmentIDs, weird.segments.map(\.id))
        XCTAssertThrowsError(try RetranscriptionSelection.resolve(.init(0, 2001), in: doc, duration: 2000))
        let gap = try RetranscriptionSelection.resolve(.init(1050, 1100), in: doc, duration: 2000)
        XCTAssertTrue(gap.segmentIDs.isEmpty); XCTAssertEqual(gap.effective, gap.requested)
    }

    func testPartialDecodeWaitsForApplyPreservesOutsideAndAllowsManualEditing() async throws {
        let f = try await qualityFixture(seconds: 2)
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let original = try rangedDocument(f.audio.location.sessionID)
        try JSONEncoder().encode(original).write(to: f.audio.url("transcript.json"))
        try await f.store.regenerate(f.audio.location)
        let before = try f.bytes(), engine = try QualityEngine()
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let selection = try RetranscriptionSelection.resolve(.init(650, 900), in: original, duration: 2000)
        let run = try await service.run(at: f.audio.location, model: qualityModel(engine), language: .korean, selection: selection, progress: { _ in })
        XCTAssertEqual(run.state, .complete); XCTAssertEqual(run.processedMs, 400)
        let requests = await engine.requests
        XCTAssertEqual(requests.map(\.context.mediaStart.rawValue), [600]); XCTAssertEqual(requests.map(\.context.mediaEnd.rawValue), [1000])
        XCTAssertEqual(try f.bytes(), before, "partial completion is not consent to apply")
        try await service.apply(run, at: f.audio.location)
        let loaded = try await f.store.load(f.audio.location), applied = try XCTUnwrap(loaded.transcript)
        XCTAssertEqual(applied.segments.map(\.text), ["앞 문장", "새 전사 0", "뒤 문장"])
        XCTAssertEqual(applied.segments[0], original.segments[0]); XCTAssertEqual(applied.segments[2], original.segments[2])
        XCTAssertEqual(applied.segments[1].startMs.rawValue, 600); XCTAssertEqual(applied.segments[1].endMs.rawValue, 1000)
        XCTAssertEqual(Set(applied.segments.map(\.id)).count, 3)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("transcript-before-\(run.id.uuidString.lowercased()).json")), before["transcript.json"])
        let text = applied.segments[1]
        try await f.store.updateText(f.audio.location, segment: text.id, expected: text.text, text: "사용자 교정")
        let edited = try await f.store.load(f.audio.location)
        XCTAssertEqual(edited.transcript?.segments[1].originalText, "새 전사 0")
        XCTAssertEqual(edited.transcript?.segments[1].text, "사용자 교정")
        XCTAssertEqual(edited.transcript?.replacements, applied.replacements)
        try await service.apply(run, at: f.audio.location)
        let retried = try await f.store.load(f.audio.location)
        XCTAssertEqual(retried.transcript, edited.transcript, "idempotent retry cannot undo edits")
        let ready = await f.audio.worker().finalize(.init(location: f.audio.location), control: .init(), progress: { _ in })
        _ = try await f.transcripts.finalize(at: f.audio.location, audio: ready, control: .init())
        let recovered = try await f.store.load(f.audio.location)
        XCTAssertEqual(recovered.transcript, edited.transcript)
        XCTAssertEqual(try f.bytes()["audio.m4a"], before["audio.m4a"])
    }

    func testPartialApplyRejectsInterveningManualEditAndChangedAudio() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let source = try await f.store.load(f.audio.location)
        let original = try XCTUnwrap(source.transcript)
        let selection = try RetranscriptionSelection.resolve(.init(100, 300), in: original, duration: 2000)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let run = try await service.run(at: f.audio.location, model: qualityModel(QualityEngine()), language: .korean, selection: selection, progress: { _ in })
        try await f.store.updateText(f.audio.location, segment: original.segments[0].id, expected: original.segments[0].text, text: "나중 수정")
        let before = try f.bytes()
        do { try await service.apply(run, at: f.audio.location); XCTFail("stale overwrite") }
        catch { XCTAssertEqual((error as? TranscriptFailure)?.code, .editConflict) }
        XCTAssertEqual(try f.bytes(), before)
        let newSource = try await f.store.load(f.audio.location)
        let newOriginal = try XCTUnwrap(newSource.transcript)
        let newRun = try await service.run(at: f.audio.location, model: qualityModel(QualityEngine()), language: .korean,
            selection: .resolve(.init(100, 300), in: newOriginal, duration: 2000), progress: { _ in })
        var audio = try Data(contentsOf: f.audio.url("audio.m4a")); audio.append(0)
        try audio.write(to: f.audio.url("audio.m4a"))
        do { try await service.apply(newRun, at: f.audio.location); XCTFail("changed audio") }
        catch { XCTAssertEqual((error as? TranscriptFailure)?.code, .editConflict) }
        XCTAssertEqual(try Data(contentsOf: f.audio.url("transcript.json")), before["transcript.json"])
    }

    func testApplyFailureBoundariesPreserveBackupAndFreshRepositoryRepairsWithoutInference() async throws {
        for point: TranscriptWritePoint in [.beforeBackup, .afterBackup, .beforeCanonical, .afterCanonical,
                                            .beforeText, .afterText, .beforeMarkdown, .afterMarkdown, .beforeMetadata,
                                            .afterMetadata, .beforeCatalog, .afterCatalog] {
            let f = try await DetailFixture.make()
            addTeardownBlock { try await f.database.close(); f.audio.clean() }
            let source = try await f.store.load(f.audio.location)
        let original = try XCTUnwrap(source.transcript)
            let engine = try QualityEngine()
            let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
            let run = try await service.run(at: f.audio.location, model: qualityModel(engine), language: .korean,
                selection: .resolve(.init(100, 300), in: original, duration: 2000), progress: { _ in })
            let before = try f.bytes()
            let faulty = FileTranscriptRepository(roots: f.audio.roots, catalog: f.catalog,
                hook: { if $0 == point { throw AudioFinalizationCode.diskFull } })
            do { _ = try await faulty.applyRetranscription(run.id, at: f.audio.location); XCTFail("\(point)") }
            catch { XCTAssertEqual(error as? AudioFinalizationCode, .diskFull, "\(point)") }
            XCTAssertEqual(try f.bytes()["audio.m4a"], before["audio.m4a"])
            if point != .beforeBackup {
                XCTAssertEqual(try Data(contentsOf: f.audio.url("transcript-before-\(run.id.uuidString.lowercased()).json")), before["transcript.json"])
            }
            let fresh = FileTranscriptRepository(roots: f.audio.roots, catalog: f.catalog)
            _ = try await fresh.applyRetranscription(run.id, at: f.audio.location)
            let applied = try await f.store.load(f.audio.location)
            XCTAssertEqual(applied.transcript?.segments, run.segments, "\(point)")
            XCTAssertEqual(applied.transcript?.replacements?.count, 1)
            XCTAssertTrue(String(decoding: try Data(contentsOf: f.audio.url("transcript.md")), as: UTF8.self).contains("transcriptReplacements:"))
            let requests = await engine.requests; XCTAssertEqual(requests.count, 1)
            let scopes = await f.audio.bookmarks.counts(); XCTAssertEqual(scopes[0], scopes[1])
        }
    }

    func testFullReplacementSurvivesJournalReplayAndReadOnlyFinalization() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let journalURL = f.audio.url(SessionArtifact.transcriptJournal.relativePath)
        let journal = try Data(contentsOf: journalURL)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let run = try await service.run(at: f.audio.location, model: qualityModel(QualityEngine()), language: .korean, progress: { _ in })
        let ready = await f.audio.worker().finalize(.init(location: f.audio.location), control: .init(), progress: { _ in })
        let before = try f.bytes()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.audio.root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.audio.root.path) }
        _ = try await f.transcripts.finalize(at: f.audio.location, audio: ready, control: .init())
        XCTAssertEqual(try f.bytes(), before)
        XCTAssertEqual(try Data(contentsOf: journalURL), journal)
        let loaded = try await f.store.load(f.audio.location)
        XCTAssertEqual(loaded.transcript?.segments, run.segments)
        let legacy = try TranscriptDocument(sessionId: f.audio.location.sessionID, segments: [])
        XCTAssertNil(try JSONDecoder().decode(TranscriptDocument.self, from: JSONEncoder().encode(legacy)).replacements)
        var recovery = SpeechRecoveryDocument(session: run.session, language: try .init("ko"))
        recovery.captureEnded = true
        let applied = try XCTUnwrap(loaded.transcript)
        let beforeRecovery = recovery
        let replay = try recovery.canonical(existing: applied, journal: [], duration: .init(2000))
        XCTAssertEqual(replay, applied); XCTAssertEqual(recovery, beforeRecovery)
    }

    func testPartialMultiWindowUsesAbsoluteTimesAndNeverAutoApplies() async throws {
        let f = try await qualityFixture(seconds: 42)
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let source = try await f.store.load(f.audio.location), before = try f.bytes(), engine = try QualityEngine()
        let original = try XCTUnwrap(source.transcript)
        let selection = try RetranscriptionSelection.resolve(.init(5000, 41000), in: original, duration: 42000)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let run = try await service.run(at: f.audio.location, model: qualityModel(engine), language: .korean, selection: selection, progress: { _ in })
        XCTAssertEqual(run.state, .complete); XCTAssertEqual(run.processedMs, 36000)
        let requests = await engine.requests
        XCTAssertEqual(requests.map(\.context.mediaStart.rawValue), [5000, 24000])
        XCTAssertEqual(requests.map(\.context.mediaEnd.rawValue), [25000, 41000])
        XCTAssertEqual(try f.bytes(), before)
        try await service.apply(run, at: f.audio.location)
        let loaded = try await f.store.load(f.audio.location)
        XCTAssertEqual(loaded.transcript?.segments, run.segments)
    }

    func testBackupSymlinkBlocksApplyAndFailedVersionCannotBeApplied() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let source = try await f.store.load(f.audio.location), before = try f.bytes()
        let original = try XCTUnwrap(source.transcript)
        let selection = try RetranscriptionSelection.resolve(.init(10, 100), in: original, duration: 2000)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let run = try await service.run(at: f.audio.location, model: qualityModel(QualityEngine()), language: .korean, selection: selection, progress: { _ in })
        let backup = f.audio.url("transcript-before-\(run.id.uuidString.lowercased()).json")
        try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: f.audio.url("transcript.json"))
        do { try await service.apply(run, at: f.audio.location); XCTFail("symlink backup") }
        catch { XCTAssertEqual(error as? AudioFinalizationCode, .unsafeLayout) }
        XCTAssertEqual(try f.bytes(), before)
        let failed = try await service.run(at: f.audio.location, model: qualityModel(QualityEngine(failureAt: 0)), language: .korean, selection: selection, progress: { _ in })
        XCTAssertEqual(failed.state, .failed)
        do { try await service.apply(failed, at: f.audio.location); XCTFail("failed version") }
        catch { XCTAssertEqual((error as? TranscriptFailure)?.code, .editConflict) }
        XCTAssertEqual(try f.bytes(), before)
        let history = try await service.history(at: f.audio.location)
        XCTAssertTrue(history.unreadable.contains(backup.lastPathComponent))
    }

    @MainActor func testRangeUIApplyAndFullAutoApplyUseRealStoreAndRemainEditable() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let repo = try UIModelRepository(); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
        await models.refresh()
        let engine = try QualityEngine(), pinned = try qualityModel(engine)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let bookmarks = BookmarkViewModel(store: FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity), access: .savedSession)
        let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), models: models, retranscriber: service, bookmarks: bookmarks, makeModel: { _ in pinned })
        _ = await vm.select(try await f.catalog.orderedItems()[0])
        await vm.addBookmark()
        let bookmark = try XCTUnwrap(bookmarks.entries.first)
        bookmarks.edit(bookmark); bookmarks.kind = .question; bookmarks.note = "부분/전체 전사 후에도 보존"
        await bookmarks.save()
        let bookmarkBytes = try Data(contentsOf: f.audio.url("bookmarks.json"))
        vm.retranscriptionLanguage = .korean
        vm.toggleSegment(vm.displayedSegments[0]); vm.toggleSegment(vm.displayedSegments[1])
        XCTAssertTrue(vm.partialRetranscription); XCTAssertEqual(vm.requestedSelection?.effective, try .init(0, 1500))
        vm.rangeStart = "00:00.200"; vm.rangeEnd = "00:00.300"
        XCTAssertEqual(vm.requestedSelection?.effective, try .init(0, 1500))
        XCTAssertNil(SessionDetailViewModel.parseTime("nan")); XCTAssertNil(SessionDetailViewModel.parseTime("00:60"))
        XCTAssertNil(SessionDetailViewModel.parseTime("-1")); XCTAssertEqual(SessionDetailViewModel.parseTime("1:02:03.456"), 3_723_456)
        let before = try f.bytes()
        await vm.startRetranscription()
        XCTAssertEqual(try f.bytes(), before); XCTAssertEqual(vm.selectedRun?.state, .complete, vm.message ?? "no message"); XCTAssertTrue(vm.canApply, vm.message ?? "no message")
        await vm.applyRetranscription()
        XCTAssertNil(vm.selectedRunID); XCTAssertTrue(vm.canEdit); XCTAssertEqual(vm.backups.count, 1)
        let segment = try XCTUnwrap(vm.displayedSegments.first)
        vm.edit(segment); vm.draft = "수동 편집"; await vm.save()
        XCTAssertEqual(vm.displayedSegments.first?.text, "수동 편집")
        vm.partialRetranscription = false
        await vm.startRetranscription()
        XCTAssertNil(vm.selectedRunID); XCTAssertTrue(vm.canEdit); XCTAssertEqual(vm.backups.count, 2)
        XCTAssertTrue(vm.message?.contains("자동") == true || vm.message?.contains("적용") == true)
        XCTAssertTrue(vm.backups.contains { $0.document.segments.first?.text == "수동 편집" })
        vm.selectedBackupID = vm.backups.first?.id; XCTAssertFalse(vm.canEdit)
        vm.selectedBackupID = nil; XCTAssertTrue(vm.canEdit)
        let reopened = SessionDetailViewModel(store: f.store, player: QualityPlayback(), retranscriber: service)
        _ = await reopened.select(try await f.catalog.orderedItems()[0])
        XCTAssertEqual(try Data(contentsOf: f.audio.url("bookmarks.json")), bookmarkBytes)
        let reread = try await FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity).load(at: f.audio.location)
        XCTAssertEqual(reread.entries, bookmarks.entries)
        XCTAssertEqual(reopened.backups.count, 2); XCTAssertEqual(reopened.document?.transcript, vm.document?.transcript)
    }

    @MainActor func testQuitDuringFullApplicationJoinsMandatorySaveAndPreservesBackup() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let gate = T14Gate()
        let transcripts = FileTranscriptRepository(roots: f.audio.roots, catalog: f.catalog,
            hook: { if $0 == .beforeCanonical { await gate.hold() } })
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: transcripts)
        let repo = try UIModelRepository(); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
        await models.refresh()
        let engine = try QualityEngine(), pinned = try qualityModel(engine)
        let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), models: models, retranscriber: service, makeModel: { _ in pinned })
        _ = await vm.select(try await f.catalog.orderedItems()[0]); vm.retranscriptionLanguage = .korean
        let before = try f.bytes()
        let work = Task { await vm.startRetranscription() }
        try await gate.wait()
        let stop = Task { await vm.quiesce() }
        await Task.yield()
        XCTAssertTrue(vm.busy); XCTAssertTrue(vm.currentWork().active)
        let claim = await f.activity.claimUserOperation(at: f.audio.location); XCTAssertNil(claim)
        await gate.release(); await work.value; await stop.value
        XCTAssertFalse(vm.busy); XCTAssertFalse(vm.currentWork().requiresAttention, vm.message ?? "no message")
        XCTAssertEqual(vm.document?.transcript?.replacements?.count, 1)
        XCTAssertEqual(try f.bytes()["audio.m4a"], before["audio.m4a"])
        let history = try await service.history(at: f.audio.location)
        XCTAssertEqual(history.backups.count, 1)
        let scopes = await f.audio.bookmarks.counts(); XCTAssertEqual(scopes[0], scopes[1])
    }

    func testLegacyRunRemainsReadableButCannotOverwriteCanonical() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let source = try await f.store.load(f.audio.location)
        let original = try XCTUnwrap(source.transcript)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        var run = try await service.run(at: f.audio.location, model: qualityModel(QualityEngine()), language: .korean,
            selection: .resolve(.init(1600, 2000), in: original, duration: 2000), progress: { _ in })
        run.selection = nil; run.baseTranscriptSHA256 = nil; run.processedMs = run.durationMs
        let bytes = try JSONEncoder().encode(run)
        let legacy = try JSONDecoder().decode(RetranscriptionRun.self, from: bytes)
        XCTAssertNil(legacy.selection); XCTAssertNil(legacy.baseTranscriptSHA256)
        try bytes.write(to: f.audio.url(run.stem + ".json"))
        let before = try f.bytes()
        let history = try await service.history(at: f.audio.location)
        XCTAssertEqual(history.runs, [legacy]); XCTAssertTrue(history.unreadable.isEmpty)
        do { try await service.apply(legacy, at: f.audio.location); XCTFail("legacy unsafe apply") }
        catch { XCTAssertEqual((error as? TranscriptFailure)?.code, .editConflict) }
        XCTAssertEqual(try f.bytes(), before)
    }

    @MainActor func testFullApplyFailureUISeparatesUnappliedResultFromCommittedCanonical() async throws {
        for point: TranscriptWritePoint in [.beforeBackup, .afterCanonical] {
            let f = try await DetailFixture.make()
            addTeardownBlock { try await f.database.close(); f.audio.clean() }
            let transcripts = FileTranscriptRepository(roots: f.audio.roots, catalog: f.catalog,
                hook: { if $0 == point { throw AudioFinalizationCode.diskFull } })
            let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: transcripts)
            let repo = try UIModelRepository(); await repo.setState(.usable)
            let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
            await models.refresh()
            let engine = try QualityEngine(), pinned = try qualityModel(engine)
            let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), models: models, retranscriber: service, makeModel: { _ in pinned })
            _ = await vm.select(try await f.catalog.orderedItems()[0]); vm.retranscriptionLanguage = .korean
            let before = try f.bytes()
            await vm.startRetranscription()
            XCTAssertFalse(vm.busy); XCTAssertTrue(vm.currentWork().requiresAttention)
            XCTAssertEqual(vm.runs.first?.state, .complete)
            XCTAssertEqual(try f.bytes()["audio.m4a"], before["audio.m4a"])
            if point == .beforeBackup {
                XCTAssertEqual(try f.bytes(), before); XCTAssertTrue(vm.canApply)
            } else {
                XCTAssertNil(vm.selectedRunID); XCTAssertTrue(vm.canEdit)
                XCTAssertTrue(vm.message?.contains("문서 다시 생성") == true)
                XCTAssertEqual(vm.backups.count, 1)
                await vm.regenerate()
                XCTAssertFalse(vm.currentWork().requiresAttention)
                XCTAssertEqual(vm.document?.transcript?.segments, vm.runs.first?.segments)
            }
        }
    }

    func testWholeAudioAutomaticallyAppliesWithEditedOriginalBackupAndModelReferences() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let doc = try await f.store.load(f.audio.location)
        let segment = try XCTUnwrap(doc.transcript?.segments.first)
        try await f.store.updateText(f.audio.location, segment: segment.id, expected: segment.text, text: "사용자 수정 보존")
        let before = try f.bytes()
        let engine = try QualityEngine()
        let descriptor = try BundledModelCatalogLoader().load().entries.first { ProductionSpeechModel.supports($0) }!
        let options = try STTInferenceOptions(computeMode: descriptor.compute, quality: .init(strategy: .accuracy, vocabulary: "고유값, eigenvalue"))
        let model = RecordingSpeechModel(engine: engine, configuration: .init(engine: descriptor.engine, model: descriptor.model, options: options),
            settings: .init(weightSHA256: descriptor.files[0].sha256, quantization: descriptor.quantization, inference: options, decodingStrategy: "beam-search-5"))
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts, actions: f.actions)
        for _ in 0..<2 {
            let previous = try Data(contentsOf: f.audio.url("transcript.json"))
            let run = try await service.run(at: f.audio.location, model: model, language: .korean, progress: { _ in })
            XCTAssertEqual(run.state, .complete); XCTAssertEqual(run.processedMs, 2000)
            XCTAssertEqual(run.segments.map(\.text), ["새 전사 0"])
            XCTAssertEqual(run.modelSettings, model.settings)
            XCTAssertEqual(try Data(contentsOf: f.audio.url("transcript-before-\(run.id.uuidString.lowercased()).json")), previous)
            let applied = try await f.store.load(f.audio.location)
            XCTAssertEqual(applied.transcript?.segments, run.segments)
            XCTAssertEqual(try f.bytes()["audio.m4a"], before["audio.m4a"])
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.audio.url(run.stem + ".md").path))
            try await service.reveal(run, at: f.audio.location)
        }
        let history = try await service.history(at: f.audio.location)
        XCTAssertEqual(history.runs.count, 2); XCTAssertEqual(history.backups.count, 2); XCTAssertTrue(history.unreadable.isEmpty)
        XCTAssertNotEqual(history.runs[0].id, history.runs[1].id)
        let canonical = try XCTUnwrap(realpath(f.audio.root.path, nil)); defer { free(canonical) }
        let references = try SessionModelReferenceChecker.scan(URL(fileURLWithPath: String(cString: canonical)), rootID: f.audio.location.rootID, descriptor: descriptor)
        XCTAssertEqual(references.sessions.count, 1); XCTAssertTrue(references.sessions[0].checksumMatches)
        let requests = await engine.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.decodingHints?.promptText, "고유값, eigenvalue")
        XCTAssertEqual(requests.first?.audio.frameCount, 32_000)
        let scopes = await f.audio.bookmarks.counts(); XCTAssertEqual(scopes[0], scopes[1])
    }

    func testFullWindowsAndFailurePublishPartialWithoutChangingSource() async throws {
        let f = try await qualityFixture(seconds: 42)
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let original = try f.bytes()
        let engine = try QualityEngine(failureAt: 1)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let run = try await service.run(at: f.audio.location, model: qualityModel(engine), language: .korean, progress: { _ in })
        XCTAssertEqual(run.state, .failed); XCTAssertEqual(run.processedMs, 20_000)
        XCTAssertEqual(run.segments.map(\.text), ["새 전사 0"])
        XCTAssertEqual(run.failure, "inferenceFailed")
        XCTAssertEqual(try f.bytes(), original)
        let requests = await engine.requests
        XCTAssertEqual(requests.map(\.context.mediaStart.rawValue), [0, 19_000])
        XCTAssertEqual(requests.map(\.audio.frameCount), [320_000, 320_000])
        let counts = await engine.unloads; XCTAssertEqual(counts, 1)
        let history = try await service.history(at: f.audio.location)
        XCTAssertEqual(history.runs, [run])
    }

    func testCancellationJoinsEngineBeforeScopeAndActivityRelease() async throws {
        let f = try await qualityFixture(seconds: 22)
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let before = try f.bytes()
        let admission = T14Gate(), cleanup = T14Gate()
        let engine = try QualityEngine(gateAt: 1, admission: admission, cleanup: cleanup)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let model = try qualityModel(engine)
        let task = Task { try await service.run(at: f.audio.location, model: model, language: .korean, progress: { _ in }) }
        try await admission.wait()
        do { _ = try await service.run(at: f.audio.location, model: model, language: .english, progress: { _ in }); XCTFail("concurrent run") }
        catch { XCTAssertEqual(error as? SessionDetailFailure, .busy) }
        task.cancel(); await admission.release(); try await cleanup.wait()
        let claim = await f.activity.claimUserOperation(at: f.audio.location); XCTAssertNil(claim)
        do { _ = try await f.activity.reserveRecordingCreation(rootID: f.audio.location.rootID); XCTFail("capture during cleanup") }
        catch { XCTAssertEqual(error as? SessionDetailFailure, .busy) }
        let held = await f.audio.bookmarks.counts(); XCTAssertGreaterThan(held[0], held[1])
        await cleanup.release()
        let run = try await task.value
        XCTAssertEqual(run.state, .cancelled); XCTAssertEqual(run.processedMs, 20_000)
        XCTAssertEqual(run.segments.count, 1); XCTAssertEqual(try f.bytes(), before)
        let scopes = await f.audio.bookmarks.counts(); XCTAssertEqual(scopes[0], scopes[1])
        let next = try await f.activity.reserveRecordingCreation(rootID: f.audio.location.rootID); await f.activity.release(next)
    }

    func testCorruptVersionAndSymlinkAreReportedAndPreserved() async throws {
        let f = try await DetailFixture.make(); addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let name = "retranscript-\(UUID().uuidString.lowercased()).json"
        try Data("damaged".utf8).write(to: f.audio.url(name))
        let symlink = "retranscript-\(UUID().uuidString.lowercased()).json"
        try FileManager.default.createSymbolicLink(at: f.audio.url(symlink), withDestinationURL: f.audio.url("transcript.json"))
        let before = try f.bytes()
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let history = try await service.history(at: f.audio.location)
        XCTAssertEqual(Set(history.unreadable), Set([name, symlink])); XCTAssertTrue(history.runs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.audio.url(name)), Data("damaged".utf8))
        XCTAssertEqual(try f.bytes(), before)
    }

    func testOutputReplacementFailsWithoutFollowingSymlinkOrDeletingPartial() async throws {
        let f = try await DetailFixture.make(); addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let before = try f.bytes()
        let engine = try QualityEngine()
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        do {
            _ = try await service.run(at: f.audio.location, model: qualityModel(engine), language: .korean) { run in
                if run.processedMs == 0 {
                    let output = f.audio.url(run.stem + ".json")
                    try? FileManager.default.moveItem(at: output, to: f.audio.url(run.stem + ".preserved"))
                    try? FileManager.default.createSymbolicLink(at: output, withDestinationURL: f.audio.url("transcript.json"))
                }
            }
            XCTFail("foreign output accepted")
        } catch { XCTAssertEqual(error as? AudioFinalizationCode, .unsafeLayout) }
        XCTAssertEqual(try f.bytes(), before)
        let files = try FileManager.default.contentsOfDirectory(atPath: f.audio.url("").path)
        XCTAssertTrue(files.contains { $0.hasSuffix(".preserved") })
        let scopes = await f.audio.bookmarks.counts(); XCTAssertEqual(scopes[0], scopes[1])
    }

    func testComplete42SecondsDecodesAllWindowsAndReconcilesOverlap() async throws {
        let f = try await qualityFixture(seconds: 42)
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let before = try f.bytes(), engine = try QualityEngine(overlapFixture: true)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let run = try await service.run(at: f.audio.location, model: qualityModel(engine), language: .korean, progress: { _ in })
        XCTAssertEqual(run.state, .complete); XCTAssertEqual(run.processedMs, 42_000)
        XCTAssertEqual(run.segments.map(\.text), ["경계 문장", "다음 문장", "끝 문장"])
        let requests = await engine.requests
        XCTAssertEqual(requests.map(\.context.mediaStart.rawValue), [0, 19_000, 38_000])
        XCTAssertEqual(requests.map(\.audio.duration.rawValue), [20_000, 20_000, 4_000])
        XCTAssertEqual(requests.last?.context.mediaEnd.rawValue, 42_000)
        XCTAssertEqual(try f.bytes()["audio.m4a"], before["audio.m4a"])
        let applied = try await f.store.load(f.audio.location)
        XCTAssertEqual(applied.transcript?.segments, run.segments)
    }

    func testDiskFullKeepsLastDurablePartialAndReleasesOwnership() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let before = try f.bytes(), engine = try QualityEngine()
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts, beforeCheckpoint: { value in
            if value.processedMs > 0 { throw AudioFinalizationCode.diskFull }
        })
        do {
            _ = try await service.run(at: f.audio.location, model: qualityModel(engine), language: .korean, progress: { _ in })
            XCTFail("checkpoint failure reported success")
        } catch { XCTAssertEqual(error as? AudioFinalizationCode, .diskFull) }
        let reopened = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let history = try await reopened.history(at: f.audio.location)
        XCTAssertEqual(history.runs.count, 1)
        XCTAssertEqual(history.runs.first?.state, .processing)
        XCTAssertEqual(history.runs.first?.processedMs, 0)
        XCTAssertEqual(try f.bytes(), before)
        let scope = await f.audio.bookmarks.counts(); XCTAssertEqual(scope[0], scope[1])
        let claim = await f.activity.claimUserOperation(at: f.audio.location)
        XCTAssertNotNil(claim); if let claim { await f.activity.release(claim) }
    }

    func testFinalPublicationFailureDoesNotUnloadTwiceOrMarkComplete() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let before = try f.bytes(), engine = try QualityEngine()
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts, beforeCheckpoint: { value in
            if value.state == .complete { throw AudioFinalizationCode.diskFull }
        })
        let run = try await service.run(at: f.audio.location, model: qualityModel(engine), language: .korean, progress: { _ in })
        XCTAssertEqual(run.state, .failed); XCTAssertEqual(run.failure, "diskFull")
        XCTAssertEqual(run.processedMs, 2000)
        let unloads = await engine.unloads; XCTAssertEqual(unloads, 1)
        let history = try await service.history(at: f.audio.location); XCTAssertEqual(history.runs, [run])
        XCTAssertEqual(try f.bytes(), before)
    }

    @MainActor func testRetranscriptionFailureRequiresAttentionWithoutHoldingWork() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let repo = try UIModelRepository(); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
        await models.refresh()
        let engine = try QualityEngine(failureAt: 0), pinned = try qualityModel(engine)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), models: models,
                                       retranscriber: service, makeModel: { _ in pinned })
        _ = await vm.select(try await f.catalog.orderedItems()[0])
        await vm.startRetranscription()
        XCTAssertFalse(vm.busy); XCTAssertFalse(vm.currentWork().active)
        XCTAssertTrue(vm.currentWork().requiresAttention)
        XCTAssertEqual(vm.selectedRun?.state, .failed)
        XCTAssertTrue(vm.message?.contains("inferenceFailed") == true)
    }

    @MainActor func testQuiesceBeforeEngineAdmissionIsNormalCancellationWithoutInference() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let repo = try UIModelRepository(); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
        await models.refresh()
        let engine = try QualityEngine(), pinned = try qualityModel(engine)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let signal = QualityCancellationSignal(), player = QualityPlayback(cancelled: { signal.mark() })
        let vm = SessionDetailViewModel(store: f.store, player: player, models: models,
                                       retranscriber: service, makeModel: { _ in pinned })
        _ = await vm.select(try await f.catalog.orderedItems()[0])
        let before = try f.bytes(), admission = T14Gate()
        player.closeGate = admission
        let work = Task { await vm.startRetranscription() }
        try await admission.wait()
        let stop = Task { await vm.quiesce() }
        for _ in 0..<1000 { if signal.value { break }; await Task.yield() }
        XCTAssertTrue(signal.value)
        await admission.release(); await stop.value; await work.value
        XCTAssertFalse(vm.busy); XCTAssertFalse(vm.currentWork().active)
        XCTAssertFalse(vm.currentWork().requiresAttention)
        XCTAssertTrue(vm.message?.contains("취소") == true)
        let requests = await engine.requests; XCTAssertTrue(requests.isEmpty)
        let history = try await service.history(at: f.audio.location); XCTAssertTrue(history.runs.isEmpty)
        XCTAssertEqual(try f.bytes(), before)
    }

    func testT32SecondaryAudioFullAndPartialRetranscriptionKeepSourcesAndBackups() async throws {
        for partial in [false, true] {
            let f = try await DetailFixture.make(), other = try await FinalizationFixture.make(frequency: 1320)
            addTeardownBlock { try await f.database.close(); f.audio.clean(); other.clean() }
            let configuration = RecordingInputConfiguration(mode: .both, transcriptionSource: .systemAudio)
            try Data(contentsOf: other.url(FinalizationFileAccess.source)).write(to: f.audio.url("recovery/audio.microphone.mov"))
            try JSONEncoder().encode(SessionAudioTracks(sessionID: f.audio.location.sessionID, configuration: configuration))
                .write(to: f.audio.url(SessionAudioTracks.path))
            try await FileSeparatedAudioFinalizer(roots: f.audio.roots).finalize(at: f.audio.location, control: .init())
            let files = try FinalizationFileAccess(root: f.audio.root, location: f.audio.location)
            let secondary = try files.fingerprint("audio.microphone.m4a")
            let before = try f.bytes(), sidecar = try Data(contentsOf: f.audio.url(SessionAudioTracks.path))
            let original = try files.readJSON(TranscriptDocument.self, "transcript.json")
            let selection = partial ? try RetranscriptionSelection.resolve(.init(100, 300), in: original, duration: 2000) : nil
            let engine = try QualityEngine()
            let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
            let result = try await service.run(at: f.audio.location, model: qualityModel(engine), language: .korean,
                selection: selection, audioSource: .microphone, progress: { _ in })
            XCTAssertEqual(result.state, .complete); XCTAssertEqual(result.audioSource, .microphone)
            XCTAssertEqual(result.sourceSHA256, secondary.sha256)
            XCTAssertNotEqual(result.sourceSHA256, try files.fingerprint("audio.m4a").sha256)
            if partial { XCTAssertEqual(try f.bytes(), before); try await service.apply(result, at: f.audio.location) }
            let current = try files.readJSON(TranscriptDocument.self, "transcript.json")
            XCTAssertEqual(current.replacements?.last?.audioSource, .microphone)
            XCTAssertEqual(try Data(contentsOf: f.audio.url("transcript-before-\(result.id.uuidString.lowercased()).json")), before["transcript.json"])
            XCTAssertEqual(try files.fingerprint("audio.microphone.m4a"), secondary)
            XCTAssertEqual(try Data(contentsOf: f.audio.url("audio.m4a")), before["audio.m4a"])
            XCTAssertEqual(try Data(contentsOf: f.audio.url(SessionAudioTracks.path)), sidecar)
            let requests = await engine.requests; XCTAssertFalse(requests.isEmpty)
            let reloaded = try await f.store.load(f.audio.location)
            XCTAssertEqual(reloaded.audioTracks?.configuration, configuration); XCTAssertTrue(reloaded.editable)
        }
    }

    private func qualityModel(_ engine: any STTEngine) throws -> RecordingSpeechModel {
        let options = try STTInferenceOptions(quality: .init(strategy: .accuracy, vocabulary: "고유값"))
        return .init(engine: engine, configuration: try STTTestFixture.model(options: options),
            settings: .init(weightSHA256: String(repeating: "0", count: 64), quantization: "none", inference: options, decodingStrategy: "beam-search-5"))
    }
    private func qualityFixture(seconds: Double) async throws -> DetailFixture {
        let audio = try await FinalizationFixture.make(seconds: seconds)
        let db = try SQLiteSessionCatalogStore(applicationSupportDirectory: audio.base.appendingPathComponent("catalog"))
        let catalog = SessionCatalogReconciler(scanner: SessionFileScanner(roots: audio.roots), store: db)
        let transcripts = FileTranscriptRepository(roots: audio.roots, catalog: catalog)
        let ready = await audio.worker().finalize(.init(location: audio.location), control: .init(), progress: { _ in })
        _ = try await transcripts.finalize(at: audio.location, audio: ready, control: .init())
        let activity = SessionActivityRegistry(), actions = DetailFileActions(destination: audio.base.appendingPathComponent("trash"))
        return .init(database: db, audio: audio, catalog: catalog, transcripts: transcripts,
            store: .init(roots: audio.roots, transcripts: transcripts, catalog: catalog, activity: activity, actions: actions), activity: activity, actions: actions)
    }
}

private actor QualityEngine: STTEngine {
    nonisolated let capabilities: STTCapabilities
    var requests: [STTInferenceRequest] = []
    var unloads = 0
    var cancels = 0
    let overlapFixture: Bool
    let failureAt: Int?, gateAt: Int?, admission: T14Gate?, cleanup: T14Gate?
    init(overlapFixture: Bool = false, failureAt: Int? = nil, gateAt: Int? = nil, admission: T14Gate? = nil, cleanup: T14Gate? = nil) throws {
        self.overlapFixture = overlapFixture
        capabilities = try STTTestFixture.capabilities()
        self.failureAt = failureAt; self.gateAt = gateAt; self.admission = admission; self.cleanup = cleanup
    }
    func load(_ model: STTModelConfiguration) {}
    func start(_ session: STTSessionConfiguration) {}
    func infer(_ request: STTInferenceRequest) async throws -> STTEventFeed {
        let index = requests.count; requests.append(request)
        if index == gateAt { await admission?.hold() }
        try Task.checkCancellation()
        let feed = STTEventFeed(withdraw: {})
        if index == failureAt { feed.publish(try .init(context: request.context, revision: 1, kind: .failed, failure: .init(.inferenceFailed))) }
        else if overlapFixture {
            var segments: [STTHypothesisSegment] = []
            if index <= 1 { segments.append(try .init(start: .init(19_000), end: .init(20_000), text: "경계 문장")) }
            if index == 1 { segments.append(try .init(start: .init(20_000), end: .init(21_000), text: "다음 문장")) }
            if index == 2 { segments.append(try .init(start: .init(38_000), end: .init(39_000), text: "끝 문장")) }
            feed.publish(try .init(context: request.context, revision: 1, kind: .final, segments: segments, detectedLanguage: .init("ko")))
        }
        else { feed.publish(try .init(context: request.context, revision: 1, kind: .final, segments: [
            .init(start: request.context.mediaStart, end: request.context.mediaEnd, text: "새 전사 \(request.context.sequence)")], detectedLanguage: .init("ko"))) }
        return feed
    }
    func end() {}
    func cancel() { cancels += 1 }
    func unload() async { unloads += 1; await cleanup?.hold() }
}

extension TranscriptionQualityTests {
    @MainActor func testDetailUIRunsRealStoreSwitchesVersionsAndQuiescesCancellation() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let repo = try UIModelRepository(); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
        await models.refresh()
        let gate = T14Gate(), cleanup = T14Gate()
        let engine = try QualityEngine(gateAt: 0, admission: gate, cleanup: cleanup)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts, actions: f.actions)
        let model = try qualityModel(engine)
        let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), models: models,
                                       retranscriber: service, makeModel: { _ in model })
        let item = try await f.catalog.orderedItems()[0]
        let selected = await vm.select(item); XCTAssertTrue(selected)
        let before = try f.bytes()
        vm.vocabulary = "새 힌트"; vm.decodingStrategy = .standard
        XCTAssertTrue(vm.canRetranscribe)
        let task = Task { await vm.startRetranscription() }
        try await gate.wait()
        XCTAssertTrue(vm.busy); XCTAssertFalse(vm.canEdit); XCTAssertFalse(vm.canRetranscribe)
        XCTAssertTrue(vm.currentWork().active)
        let stop = Task { await vm.quiesce() }
        for _ in 0..<1000 {
            if await engine.cancels > 0 { break }
            await Task.yield()
        }
        let cancelled = await engine.cancels; XCTAssertGreaterThan(cancelled, 0)
        await gate.release(); try await cleanup.wait()
        XCTAssertTrue(vm.currentWork().active)
        await cleanup.release(); await stop.value; await task.value
        XCTAssertFalse(vm.busy); XCTAssertFalse(vm.currentWork().active)
        XCTAssertFalse(vm.currentWork().requiresAttention)
        XCTAssertEqual(vm.runs.first?.state, .cancelled)
        XCTAssertEqual(vm.selectedRun?.session.model.options.quality.vocabulary, "새 힌트")
        XCTAssertEqual(vm.selectedRun?.session.model.options.quality.strategy, .standard)
        XCTAssertFalse(vm.canEdit)
        vm.selectedRunID = nil; XCTAssertTrue(vm.canEdit)
        XCTAssertEqual(try f.bytes(), before)
        let reopened = SessionDetailViewModel(store: f.store, player: QualityPlayback(), retranscriber: service)
        _ = await reopened.select(item)
        XCTAssertEqual(reopened.runs, vm.runs)
    }
}

private final class QualityCancellationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var value: Bool { lock.withLock { cancelled } }
    func mark() { lock.withLock { cancelled = true } }
}

@MainActor private final class QualityPlayback: SessionPlaybackControlling {
    var closeGate: T14Gate?
    let cancelled: @Sendable () -> Void
    init(cancelled: @escaping @Sendable () -> Void = {}) { self.cancelled = cancelled }
    func snapshots() -> AsyncStream<SessionPlaybackSnapshot> { AsyncStream { $0.yield(.init()); $0.finish() } }
    func open(_ location: SessionLocation) async throws {}
    func play() async throws {}
    func pause() {}
    func seek(to milliseconds: Int64) async throws {}
    func close() async {
        let gate = closeGate, cancelled = cancelled
        await withTaskCancellationHandler { await gate?.hold() } onCancel: { cancelled() }
    }
}

extension TranscriptionQualityTests {
    @MainActor func testWindowClosePreservesRetranscriptionFailureAttention() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let repo = try UIModelRepository(); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
        await models.refresh()
        let gate = T14Gate()
        let engine = try QualityEngine(failureAt: 0, gateAt: 0, admission: gate)
        let model = try qualityModel(engine)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), models: models,
                                       retranscriber: service, makeModel: { _ in model })
        _ = await vm.select(try await f.catalog.orderedItems()[0])
        let before = try f.bytes()
        let work = Task { await vm.startRetranscription() }
        try await gate.wait()
        // This is exactly SessionDetailView.onDisappear's app-owned cleanup.
        let close = Task { await vm.stopPlayback() }
        await Task.yield(); await gate.release()
        await work.value; await close.value
        XCTAssertEqual(vm.selectedRun?.state, .failed)
        XCTAssertEqual(vm.selectedRun?.failure, "inferenceFailed")
        XCTAssertEqual(try f.bytes(), before)
        XCTAssertFalse(vm.currentWork().active)
        XCTAssertTrue(vm.currentWork().requiresAttention,
                      "Window close must not clear failed retranscription attention and enable automatic exit")
        XCTAssertNotNil(vm.message, "Failure guidance must survive background playback cleanup")
        let message = vm.message
        await vm.stopPlayback(); await vm.quiesce()
        XCTAssertEqual(vm.message, message)
        XCTAssertTrue(vm.currentWork().requiresAttention)
        XCTAssertFalse(vm.currentWork().active, "Attention alone must not block essential-save explicit quit")
    }

    @MainActor func testExplicitSelectionIncludesZeroLengthFinalSegment() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let first = try TranscriptSegment(id: .init(), sequence: .init(0), startMs: .init(0), endMs: .init(1000),
            originalText: "첫 문장", text: "첫 문장", language: .init("ko"))
        let zero = try TranscriptSegment(id: .init(), sequence: .init(1), startMs: .init(1000), endMs: .init(1000),
            originalText: "다음", text: "다음", language: .init("ko"))
        let last = try TranscriptSegment(id: .init(), sequence: .init(2), startMs: .init(1500), endMs: .init(1900),
            originalText: "뒤 문장", text: "수동 수정한 뒤 문장", language: .init("ko"))
        let original = try TranscriptDocument(sessionId: f.audio.location.sessionID, segments: [first, zero, last])
        try JSONEncoder().encode(original).write(to: f.audio.url("transcript.json"))
        try await f.store.regenerate(f.audio.location)
        let repo = try UIModelRepository(); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
        await models.refresh()
        let engine = try QualityEngine(), model = try qualityModel(engine)
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), models: models,
                                       retranscriber: service, makeModel: { _ in model })
        _ = await vm.select(try await f.catalog.orderedItems()[0]); vm.retranscriptionLanguage = .korean
        vm.toggleSegment(first); vm.toggleSegment(zero)
        XCTAssertEqual(vm.selectedSegments, Set([first.id, zero.id]))
        XCTAssertTrue(vm.requestedSelection?.segmentIDs.contains(zero.id) == true,
                      "Explicitly checked segment must belong to the effective selection")
        vm.rangeEnd = "00:01.000"
        XCTAssertTrue(vm.selectedSegments.isEmpty, "Time editing must discard checkbox seeds")
        XCTAssertEqual(vm.requestedSelection?.segmentIDs, [first.id], "Time input keeps its half-open end")
        vm.toggleSegment(first); vm.toggleSegment(zero)
        vm.rangeStart = "00:01.500"; vm.rangeEnd = "00:01.900"
        XCTAssertEqual(vm.requestedSelection?.segmentIDs, [last.id], "Old checks cannot expand a newly typed range")
        vm.toggleSegment(first); vm.toggleSegment(zero)
        let before = try f.bytes()
        await vm.startRetranscription(); XCTAssertTrue(vm.canApply, vm.message ?? "no message")
        XCTAssertEqual(try f.bytes(), before, "Explicit row selection still needs separate apply consent")
        let run = try XCTUnwrap(vm.selectedRun)
        XCTAssertEqual(run.selection?.explicitlySelectedSegmentIDs, [first.id, zero.id])
        XCTAssertEqual(run.selection?.effective, try .init(0, 1000))
        await vm.applyRetranscription()
        XCTAssertFalse(vm.displayedSegments.contains { $0.id == zero.id }, "Selected zero-length text must be replaced too")
        XCTAssertEqual(vm.displayedSegments.map(\.text), ["새 전사 0", "수동 수정한 뒤 문장"])
        let retained = try XCTUnwrap(vm.displayedSegments.last)
        XCTAssertEqual(retained.id, last.id); XCTAssertEqual(retained.originalText, last.originalText)
        XCTAssertEqual(retained.startMs, last.startMs); XCTAssertEqual(retained.endMs, last.endMs)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("transcript-before-\(run.id.uuidString.lowercased()).json")), before["transcript.json"])
        XCTAssertEqual(try f.bytes()["audio.m4a"], before["audio.m4a"])
    }
}

extension TranscriptionQualityTests {
    func testExplicitEndpointSeedsPreserveTimeBoundariesAndLegacySelection() throws {
        let doc = try TranscriptDocument(sessionId: .init(), segments: [(0, 1000), (1000, 1000), (1000, 1500), (2000, 2000)].enumerated().map { i, t in
            try .init(id: .init(), sequence: .init(Int64(i)), startMs: .init(Int64(t.0)), endMs: .init(Int64(t.1)),
                      originalText: "문장 \(i)", text: "문장 \(i)", language: .init("ko"))
        })
        let ids = doc.segments.map(\.id), range = try SpeechRecoveryRange(0, 1000)
        let time = try RetranscriptionSelection.resolve(range, in: doc, duration: 2000)
        XCTAssertEqual(time.segmentIDs, [ids[0]]); XCTAssertNil(time.explicitlySelectedSegmentIDs)
        let checked = try RetranscriptionSelection.resolve(range, in: doc, duration: 2000, explicitlySelectedSegmentIDs: [ids[1], ids[0]])
        XCTAssertEqual(checked.segmentIDs, [ids[0], ids[1]])
        XCTAssertEqual(checked.explicitlySelectedSegmentIDs, [ids[0], ids[1]])
        XCTAssertEqual(checked.effective, range, "No extra millisecond may pull the unselected adjacent sentence into the range")
        XCTAssertEqual(try JSONDecoder().decode(RetranscriptionSelection.self, from: JSONEncoder().encode(checked)), checked)
        let legacyBytes = try JSONEncoder().encode(time)
        XCTAssertFalse(String(decoding: legacyBytes, as: UTF8.self).contains("explicitlySelectedSegmentIDs"))
        XCTAssertEqual(try JSONDecoder().decode(RetranscriptionSelection.self, from: legacyBytes), time)
        let end = try RetranscriptionSelection.resolve(.init(1999, 2000), in: doc, duration: 2000, explicitlySelectedSegmentIDs: [ids[3]])
        XCTAssertEqual(end.segmentIDs, [ids[3]])
        let timeEnd = try RetranscriptionSelection.resolve(.init(1999, 2000), in: doc, duration: 2000)
        XCTAssertEqual(timeEnd.segmentIDs, [ids[3]], "Time input at the recording end remains inclusive")
        XCTAssertThrowsError(try RetranscriptionSelection.resolve(range, in: doc, duration: 2000, explicitlySelectedSegmentIDs: [.init()]))
        XCTAssertThrowsError(try RetranscriptionSelection.resolve(range, in: doc, duration: 2000, explicitlySelectedSegmentIDs: [ids[0], ids[0]]))
        XCTAssertThrowsError(try RetranscriptionSelection.resolve(range, in: doc, duration: 2000, explicitlySelectedSegmentIDs: [ids[2]]))
    }

    func testExplicitRowsCloseOverInterveningAndNonMonotonicSentences() throws {
        let doc = try TranscriptDocument(sessionId: .init(), segments: [(0, 1000), (2000, 2500), (1000, 1000), (2400, 2800)].enumerated().map { i, t in
            try .init(id: .init(), sequence: .init(Int64(i)), startMs: .init(Int64(t.0)), endMs: .init(Int64(t.1)),
                      originalText: "문장 \(i)", text: "문장 \(i)", language: .init("ko"))
        })
        let result = try RetranscriptionSelection.resolve(.init(0, 1000), in: doc, duration: 3000,
            explicitlySelectedSegmentIDs: [doc.segments[0].id, doc.segments[2].id])
        XCTAssertEqual(result.segmentIDs, doc.segments.map(\.id))
        XCTAssertEqual(result.effective, try .init(0, 2800))
        XCTAssertEqual(result.explicitlySelectedSegmentIDs, [doc.segments[0].id, doc.segments[2].id])
    }

    @MainActor func testWindowCloseAfterSuccessOrCancellationReleasesWorkWithoutAttention() async throws {
        for cancel in [false, true] {
            let f = try await DetailFixture.make()
            addTeardownBlock { try await f.database.close(); f.audio.clean() }
            let repo = try UIModelRepository(); await repo.setState(.usable)
            let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
            await models.refresh()
            let gate = T14Gate(), cleanup = T14Gate()
            let engine = try QualityEngine(gateAt: 0, admission: gate), pinned = try qualityModel(engine)
            let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
            let authority = LifecycleWorkAuthority(), player = QualityPlayback()
            let vm = SessionDetailViewModel(store: f.store, player: player, authority: authority, models: models,
                                           retranscriber: service, makeModel: { _ in pinned })
            _ = await vm.select(try await f.catalog.orderedItems()[0]); vm.retranscriptionLanguage = .korean
            let before = try f.bytes()
            let work = Task { await vm.startRetranscription() }
            try await gate.wait()
            player.closeGate = cleanup
            let close = Task { await vm.stopPlayback() }
            if cancel { vm.cancelRetranscription() }
            await gate.release(); try await cleanup.wait()
            XCTAssertTrue(vm.currentWork().active); XCTAssertTrue(authority.state().active)
            await cleanup.release(); await close.value; await work.value
            XCTAssertEqual(vm.runs.first?.state, cancel ? .cancelled : .complete, vm.message ?? "no message")
            XCTAssertFalse(vm.currentWork().active); XCTAssertFalse(authority.state().active)
            XCTAssertFalse(vm.currentWork().requiresAttention)
            XCTAssertTrue(vm.message?.contains(cancel ? "취소" : "적용") == true)
            if cancel { XCTAssertEqual(try f.bytes(), before) }
            else { XCTAssertEqual(vm.document?.transcript?.replacements?.count, 1) }
            XCTAssertEqual(try f.bytes()["audio.m4a"], before["audio.m4a"])
            let scopes = await f.audio.bookmarks.counts(); XCTAssertEqual(scopes[0], scopes[1])
        }
    }
}

extension TranscriptionQualityTests {
    @MainActor func testWindowClosePreservesPostCommitFailureAttention() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        let repo = try UIModelRepository(); await repo.setState(.usable)
        let models = ModelManagementViewModel(repository: repo, downloader: UIDownloader(), supports: { _ in true })
        await models.refresh()
        let gate = T14Gate()
        let engine = try QualityEngine(gateAt: 0, admission: gate), model = try qualityModel(engine)
        let transcripts = FileTranscriptRepository(roots: f.audio.roots, catalog: f.catalog,
            hook: { if $0 == .afterCanonical { throw AudioFinalizationCode.diskFull } })
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: transcripts)
        let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), models: models,
                                       retranscriber: service, makeModel: { _ in model })
        _ = await vm.select(try await f.catalog.orderedItems()[0]); vm.retranscriptionLanguage = .korean
        let before = try f.bytes()
        let work = Task { await vm.startRetranscription() }
        try await gate.wait()
        let close = Task { await vm.stopPlayback() }
        await Task.yield(); await gate.release()
        await work.value; await close.value
        XCTAssertEqual(vm.document?.transcript?.replacements?.count, 1)
        XCTAssertEqual(vm.backups.count, 1)
        XCTAssertEqual(try f.bytes()["audio.m4a"], before["audio.m4a"])
        XCTAssertFalse(vm.currentWork().active)
        XCTAssertTrue(vm.currentWork().requiresAttention, "Post-commit publication failure must continue to block unattended exit")
        XCTAssertTrue(vm.message?.contains("문서 다시 생성") == true, "The recovery action must remain visible after window cleanup")
        let committed = try f.bytes()["transcript.json"]
        await vm.regenerate(); await vm.stopPlayback()
        XCTAssertFalse(vm.currentWork().requiresAttention)
        XCTAssertFalse(vm.currentWork().active)
        XCTAssertEqual(try f.bytes()["transcript.json"], committed)
        let run = try XCTUnwrap(vm.runs.first)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("transcript-before-\(run.id.uuidString.lowercased()).json")), before["transcript.json"])
        let rendered = try TranscriptRenderer.render(XCTUnwrap(vm.document?.transcript), metadata: XCTUnwrap(vm.document?.metadata))
        XCTAssertEqual(try f.bytes()["transcript.md"], rendered.markdown)
    }
}

extension TranscriptionQualityTests {
    @MainActor func testT32SecondaryRetranscriptMustNotInheritPrimarySpeakerLabels() async throws {
        try await checkSecondarySpeakerProvenance(damageManifest: false)
    }

    @MainActor func testT32DamagedManifestCannotRestorePrimarySpeakerLabelsForOtherInput() async throws {
        try await checkSecondarySpeakerProvenance(damageManifest: true)
    }

    @MainActor private func checkSecondarySpeakerProvenance(damageManifest: Bool) async throws {
        for partial in [false, true] {
            let f = try await DetailFixture.make(), other = try await FinalizationFixture.make(frequency: 1320)
            addTeardownBlock { try await f.database.close(); f.audio.clean(); other.clean() }
            let configuration = RecordingInputConfiguration(mode: .both, transcriptionSource: .systemAudio)
            try Data(contentsOf: other.url(FinalizationFileAccess.source)).write(to: f.audio.url("recovery/audio.microphone.mov"))
            try JSONEncoder().encode(SessionAudioTracks(sessionID: f.audio.location.sessionID, configuration: configuration))
                .write(to: f.audio.url(SessionAudioTracks.path))
            try await FileSeparatedAudioFinalizer(roots: f.audio.roots).finalize(at: f.audio.location, control: .init())
            let original = try rangedDocument(f.audio.location.sessionID)
            try JSONEncoder().encode(original).write(to: f.audio.url("transcript.json"))
            try await f.store.regenerate(f.audio.location)
            let diarizer = FileSpeakerDiarizationService(roots: f.audio.roots, activity: f.activity,
                backend: SpeakerTestBackend(turns: [.init(speaker: "system-speaker", startMs: 0, endMs: 2000)]))
            let descriptor = try XCTUnwrap(BundledModelCatalogLoader().load().entries.first { FluidSpeakerProfile.supports($0) })
            let analysis = try await diarizer.analyze(at: f.audio.location, model: descriptor)
            var named = try await diarizer.edit(at: f.audio.location, expected: analysis, change: .rename(id: "A", name: "시스템 강사"))
            named = try await diarizer.edit(at: f.audio.location, expected: named,
                change: .assign(segment: original.segments[0], speakerID: "A"))
            let before = try f.bytes(), speakerBytes = try Data(contentsOf: f.audio.url(named.filename))
            let secondaryBytes = try Data(contentsOf: f.audio.url("audio.microphone.m4a"))
            let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
            let selection = partial ? try RetranscriptionSelection.resolve(.init(650, 900), in: original, duration: 2000) : nil
            let run = try await service.run(at: f.audio.location, model: qualityModel(QualityEngine()), language: .korean,
                selection: selection, audioSource: .microphone, progress: { _ in })
            XCTAssertEqual(run.state, .complete)
            if partial { XCTAssertEqual(try f.bytes(), before); try await service.apply(run, at: f.audio.location) }
            let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), retranscriber: service, diarizer: diarizer)
            _ = await vm.select(try await f.catalog.orderedItems()[0])
            let segment = try XCTUnwrap(vm.displayedSegments.first { $0.id == run.segments.first?.id })
            XCTAssertEqual(vm.document?.transcript?.replacements?.last?.audioSource, .microphone)
            XCTAssertEqual(vm.document?.transcript?.replacements?.last?.segmentIDs, run.segments.map(\.id))
            XCTAssertEqual(vm.speakerLabel(segment), "미확인"); XCTAssertFalse(vm.speakerSourceMatches(segment))
            if damageManifest {
                let manifestURL = f.audio.url(SessionAudioTracks.path), manifest = try Data(contentsOf: manifestURL)
                let preserved = try f.bytes()
                let damaged = Data("{".utf8)
                try damaged.write(to: manifestURL)
                await vm.refresh()
                XCTAssertEqual(vm.document?.editable, false)
                XCTAssertTrue(vm.document?.issues.contains { $0.artifact == SessionAudioTracks.path } == true)
                XCTAssertNil(vm.speakerRecordingSource)
                XCTAssertTrue(vm.showsSpeakers)
                let current = try XCTUnwrap(vm.displayedSegments.first { $0.id == segment.id })
                XCTAssertEqual(vm.speakerLabel(current), "미확인", "partial=\(partial)")
                XCTAssertFalse(vm.speakerSourceMatches(current))
                // Read-only presentation and rejected edits do not repair or
                // replace any source, transcript, speaker or damaged sidecar.
                do {
                    _ = try await diarizer.edit(at: f.audio.location, expected: named,
                        change: .assign(segment: current, speakerID: "A"))
                    XCTFail("A damaged manifest must not authorize a speaker edit")
                } catch {}
                XCTAssertEqual(try f.bytes(), preserved)
                XCTAssertEqual(try Data(contentsOf: manifestURL), damaged)
                XCTAssertEqual(try Data(contentsOf: f.audio.url(named.filename)), speakerBytes)
                XCTAssertEqual(try Data(contentsOf: f.audio.url("audio.microphone.m4a")), secondaryBytes)
                // Restore only the synthetic fault and confirm the same analysis
                // and its earlier manual assignment are available unchanged.
                try manifest.write(to: manifestURL)
                await vm.refresh()
                XCTAssertEqual(vm.speakerRecordingSource, .systemAudio)
                XCTAssertEqual(vm.speakerAnalysis, named)
            }
            if partial {
                XCTAssertEqual(vm.speakerLabel(try XCTUnwrap(vm.displayedSegments.first)), "시스템 강사")
                XCTAssertEqual(vm.displayedSegments.first, original.segments.first)
                XCTAssertEqual(vm.displayedSegments.last?.id, original.segments.last?.id)
            }
            // A direct API call cannot bypass the UI's input-source guard.
            do { _ = try await diarizer.edit(at: f.audio.location, expected: named, change: .assign(segment: segment, speakerID: "A")); XCTFail() }
            catch { XCTAssertEqual(error as? DiarizationFailure, .conflict) }
            try await f.store.updateText(f.audio.location, segment: segment.id, expected: segment.text, text: "마이크 수동 수정")
            await vm.refresh()
            let edited = try XCTUnwrap(vm.displayedSegments.first { $0.id == segment.id })
            XCTAssertEqual(vm.speakerLabel(edited), "미확인")
            XCTAssertEqual(try Data(contentsOf: f.audio.url(named.filename)), speakerBytes)
            XCTAssertEqual(try Data(contentsOf: f.audio.url("audio.m4a")), before["audio.m4a"])
            XCTAssertEqual(try Data(contentsOf: f.audio.url("audio.microphone.m4a")), secondaryBytes)
            XCTAssertEqual(try Data(contentsOf: f.audio.url("transcript-before-\(run.id.uuidString.lowercased()).json")), before["transcript.json"])
            // A later replacement from the original input may use its speaker
            // analysis again; older microphone replacements must not mask it.
            let back = try await service.run(at: f.audio.location, model: qualityModel(QualityEngine()), language: .korean,
                selection: nil, audioSource: .systemAudio, progress: { _ in })
            XCTAssertEqual(back.state, .complete)
            await vm.refresh()
            XCTAssertEqual(vm.speakerLabel(try XCTUnwrap(vm.displayedSegments.first)), "시스템 강사")
            XCTAssertEqual(try Data(contentsOf: f.audio.url(named.filename)), speakerBytes)
        }
    }

    func testT32ReplacementIDsPreserveOverlappingAndZeroDurationProvenance() throws {
        let session = SessionID(), model = try qualityModel(QualityEngine())
        let rows = try [(0, 1000), (0, 1000), (1000, 1000)].enumerated().map { i, bounds in
            try TranscriptSegment(id: .init(), sequence: .init(Int64(i)), startMs: .init(Int64(bounds.0)),
                endMs: .init(Int64(bounds.1)), originalText: "row", text: "row", language: .init("ko"))
        }
        var replacement = TranscriptReplacement(runID: UUID(), range: try .init(0, 1000), model: model.configuration,
            languageMode: .korean, appliedAt: Date(), audioSource: .microphone, segmentIDs: [rows[0].id, rows[2].id])
        let document = try TranscriptDocument(sessionId: session, segments: rows, replacements: [replacement])
        XCTAssertEqual(rows.map { document.usesRecordingSource(for: $0, recordingSource: .systemAudio) }, [false, true, false])
        XCTAssertEqual(try JSONDecoder().decode(TranscriptDocument.self, from: JSONEncoder().encode(document)), document)
        replacement.segmentIDs = nil
        let legacy = try TranscriptDocument(sessionId: session, segments: rows, replacements: [replacement])
        XCTAssertTrue(rows.allSatisfy { !legacy.usesRecordingSource(for: $0, recordingSource: .systemAudio) })
    }

    @MainActor func testT32LegacyPartialEndPointCannotAcquirePrimarySpeakerAssignment() async throws {
        let f = try await DetailFixture.make(), other = try await FinalizationFixture.make(frequency: 1320)
        addTeardownBlock { try await f.database.close(); f.audio.clean(); other.clean() }
        try Data(contentsOf: other.url(FinalizationFileAccess.source)).write(to: f.audio.url("recovery/audio.microphone.mov"))
        try JSONEncoder().encode(SessionAudioTracks(sessionID: f.audio.location.sessionID,
            configuration: .init(mode: .both, transcriptionSource: .systemAudio))).write(to: f.audio.url(SessionAudioTracks.path))
        try await FileSeparatedAudioFinalizer(roots: f.audio.roots).finalize(at: f.audio.location, control: .init())
        let diarizer = FileSpeakerDiarizationService(roots: f.audio.roots, activity: f.activity,
            backend: SpeakerTestBackend(turns: [.init(speaker: "system-speaker", startMs: 0, endMs: 2000)]))
        let descriptor = try XCTUnwrap(BundledModelCatalogLoader().load().entries.first { FluidSpeakerProfile.supports($0) })
        let analysis = try await diarizer.analyze(at: f.audio.location, model: descriptor)
        let named = try await diarizer.edit(at: f.audio.location, expected: analysis, change: .rename(id: "A", name: "시스템 강사"))
        let model = try qualityModel(QualityEngine())
        let rows = try [(0, 1000), (1000, 1000), (1200, 1800)].enumerated().map { i, bounds in
            try TranscriptSegment(id: .init(), sequence: .init(Int64(i)), startMs: .init(Int64(bounds.0)),
                endMs: .init(Int64(bounds.1)), originalText: "마이크 원문", text: "마이크 수동 수정", language: .init("ko"))
        }
        let full = TranscriptReplacement(runID: UUID(), range: nil, model: model.configuration,
            languageMode: .korean, appliedAt: Date(), audioSource: .microphone)
        let original = try TranscriptDocument(sessionId: f.audio.location.sessionID, segments: rows, replacements: [full])
        let originalBytes = try JSONEncoder().encode(original)
        try originalBytes.write(to: f.audio.url("transcript.json"))
        try await f.store.regenerate(f.audio.location)
        let selection = try RetranscriptionSelection.resolve(.init(0, 1000), in: original, duration: 2000)
        XCTAssertEqual(selection.segmentIDs, [rows[0].id])
        XCTAssertFalse(selection.segmentIDs.contains(rows[1].id))
        let service = FileRetranscriptionService(roots: f.audio.roots, activity: f.activity, transcripts: f.transcripts)
        let run = try await service.run(at: f.audio.location, model: model, language: .korean,
            selection: selection, audioSource: .systemAudio, progress: { _ in })
        XCTAssertEqual(run.state, .complete)
        try await service.apply(run, at: f.audio.location)
        let applied = try JSONDecoder().decode(TranscriptDocument.self, from: Data(contentsOf: f.audio.url("transcript.json")))
        XCTAssertEqual(applied.segments.first { $0.id == rows[1].id }?.text, rows[1].text)
        // Reproduce the format written before exact replacement IDs existed,
        // using the real selection and application above, not a fabricated range.
        var history = try XCTUnwrap(applied.replacements)
        history[history.count - 1].segmentIDs = nil
        let legacy = try TranscriptDocument(sessionId: original.sessionId, segments: applied.segments, replacements: history)
        try JSONEncoder().encode(legacy).write(to: f.audio.url("transcript.json"))
        try await f.store.regenerate(f.audio.location)
        let preserved = try f.bytes(), speakerBytes = try Data(contentsOf: f.audio.url(named.filename))
        let secondaryBytes = try Data(contentsOf: f.audio.url("audio.microphone.m4a"))
        let manifestBytes = try Data(contentsOf: f.audio.url(SessionAudioTracks.path))
        let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), retranscriber: service, diarizer: diarizer)
        _ = await vm.select(try await f.catalog.orderedItems()[0])
        let endpoint = try XCTUnwrap(vm.displayedSegments.first { $0.id == rows[1].id })
        XCTAssertTrue(vm.canEdit)
        XCTAssertFalse(vm.speakerSourceMatches(endpoint))
        XCTAssertEqual(vm.speakerLabel(endpoint), "미확인")
        XCTAssertEqual(vm.speakerLabel(try XCTUnwrap(vm.displayedSegments.first)), "시스템 강사")
        for edit in [SpeakerAnalysisEdit.assign(segment: endpoint, speakerID: "A"), .automatic(segment: endpoint)] {
            do { _ = try await diarizer.edit(at: f.audio.location, expected: named, change: edit); XCTFail() }
            catch { XCTAssertEqual(error as? DiarizationFailure, .conflict) }
        }
        XCTAssertEqual(try f.bytes(), preserved)
        XCTAssertEqual(try Data(contentsOf: f.audio.url(named.filename)), speakerBytes)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("audio.microphone.m4a")), secondaryBytes)
        XCTAssertEqual(try Data(contentsOf: f.audio.url(SessionAudioTracks.path)), manifestBytes)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("transcript-before-\(run.id.uuidString.lowercased()).json")), originalBytes)
    }

    @MainActor func testT32MissingLegacyTracksStillAllowsMicrophoneSpeakerEdits() async throws {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.audio.url(SessionAudioTracks.path).path))
        let diarizer = FileSpeakerDiarizationService(roots: f.audio.roots, activity: f.activity,
            backend: SpeakerTestBackend(turns: [.init(speaker: "teacher", startMs: 0, endMs: 2000)]))
        let descriptor = try XCTUnwrap(BundledModelCatalogLoader().load().entries.first { FluidSpeakerProfile.supports($0) })
        let analysis = try await diarizer.analyze(at: f.audio.location, model: descriptor)
        let named = try await diarizer.edit(at: f.audio.location, expected: analysis, change: .rename(id: "A", name: "마이크 강사"))
        let preserved = try f.bytes()
        let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), diarizer: diarizer)
        _ = await vm.select(try await f.catalog.orderedItems()[0])
        let segment = try XCTUnwrap(vm.displayedSegments.first)
        XCTAssertEqual(vm.speakerRecordingSource, .microphone)
        XCTAssertTrue(vm.speakerSourceMatches(segment))
        XCTAssertEqual(vm.speakerLabel(segment), "마이크 강사")
        let manual = try await diarizer.edit(at: f.audio.location, expected: named, change: .assign(segment: segment, speakerID: "A"))
        await vm.refresh()
        XCTAssertEqual(vm.speakerAnalysis, manual)
        XCTAssertEqual(vm.speakerLabel(segment), "마이크 강사")
        XCTAssertEqual(try f.bytes(), preserved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.audio.url(SessionAudioTracks.path).path))
    }

    @MainActor func testT32ExactReplacementIDsKeepExplicitZeroEndPointSource() async throws {
        let f = try await DetailFixture.make(), other = try await FinalizationFixture.make(frequency: 1320)
        addTeardownBlock { try await f.database.close(); f.audio.clean(); other.clean() }
        let session = f.audio.location.sessionID, model = try qualityModel(QualityEngine())
        try Data(contentsOf: other.url(FinalizationFileAccess.source)).write(to: f.audio.url("recovery/audio.microphone.mov"))
        try JSONEncoder().encode(SessionAudioTracks(sessionID: session,
            configuration: .init(mode: .both, transcriptionSource: .systemAudio))).write(to: f.audio.url(SessionAudioTracks.path))
        try await FileSeparatedAudioFinalizer(roots: f.audio.roots).finalize(at: f.audio.location, control: .init())
        let diarizer = FileSpeakerDiarizationService(roots: f.audio.roots, activity: f.activity,
            backend: SpeakerTestBackend(turns: [.init(speaker: "teacher", startMs: 0, endMs: 2000)]))
        let descriptor = try XCTUnwrap(BundledModelCatalogLoader().load().entries.first { FluidSpeakerProfile.supports($0) })
        var analysis = try await diarizer.analyze(at: f.audio.location, model: descriptor)
        let row = try TranscriptSegment(id: .init(), sequence: .init(0), startMs: .init(1000), endMs: .init(1000),
            originalText: "끝", text: "수정한 끝", language: .init("ko"))
        let seed = try TranscriptDocument(sessionId: session, segments: [row])
        let selection = try RetranscriptionSelection.resolve(.init(0, 1000), in: seed, duration: 2000,
            explicitlySelectedSegmentIDs: [row.id])
        XCTAssertEqual(selection.segmentIDs, [row.id])
        for source in RecordingAudioSource.allCases {
            let full = TranscriptReplacement(runID: UUID(), range: nil, model: model.configuration,
                languageMode: .korean, appliedAt: Date(), audioSource: .microphone)
            let replacement = TranscriptReplacement(runID: UUID(), range: selection.effective, model: model.configuration,
                languageMode: .korean, appliedAt: Date(), audioSource: source, segmentIDs: [row.id])
            let document = try TranscriptDocument(sessionId: session, segments: [row], replacements: [full, replacement])
            XCTAssertEqual(document.usesRecordingSource(for: row, recordingSource: .systemAudio), source == .systemAudio)
            try JSONEncoder().encode(document).write(to: f.audio.url("transcript.json"))
            try await f.store.regenerate(f.audio.location)
            let preserved = try f.bytes()
            if source == .systemAudio {
                analysis = try await diarizer.edit(at: f.audio.location, expected: analysis,
                    change: .assign(segment: row, speakerID: "A"))
                let vm = SessionDetailViewModel(store: f.store, player: QualityPlayback(), diarizer: diarizer)
                _ = await vm.select(try await f.catalog.orderedItems()[0])
                XCTAssertTrue(vm.speakerSourceMatches(row))
                XCTAssertEqual(vm.speakerLabel(row), "화자 A")
                analysis = try await diarizer.edit(at: f.audio.location, expected: analysis, change: .automatic(segment: row))
                await vm.refresh()
                XCTAssertEqual(vm.speakerLabel(row), "미확인")
            } else {
                do { _ = try await diarizer.edit(at: f.audio.location, expected: analysis, change: .assign(segment: row, speakerID: "A")); XCTFail() }
                catch { XCTAssertEqual(error as? DiarizationFailure, .conflict) }
            }
            XCTAssertEqual(try f.bytes(), preserved)
        }
    }
}
