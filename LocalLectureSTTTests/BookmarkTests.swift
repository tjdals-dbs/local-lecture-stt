import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LocalLectureSTT

final class BookmarkTests: XCTestCase {
    func testValueContractValidationOrderingAndPreroll() throws {
        let id = SessionID()
        let early = SessionBookmark(positionMs: 700), late = SessionBookmark(positionMs: 12_345, kind: .question, note: "질문\nAPI")
        var value = SessionBookmarkDocument(sessionID: id, entries: [late, early])
        try value.validate(sessionID: id)
        XCTAssertEqual(try JSONDecoder().decode(SessionBookmarkDocument.self, from: JSONEncoder().encode(value)), value)
        XCTAssertEqual(value.ordered, [early, late]); XCTAssertEqual(early.playbackStartMs, 0); XCTAssertEqual(late.playbackStartMs, 7_345)
        XCTAssertEqual(SessionBookmark(positionMs: Int64.min).playbackStartMs, 0)
        XCTAssertThrowsError(try SessionBookmark(positionMs: -1).validate())
        XCTAssertThrowsError(try SessionBookmark(positionMs: 0, note: String(repeating: "가", count: 4_001)).validate())
        XCTAssertThrowsError(try SessionBookmark(positionMs: 0, note: "a\0b").validate())
        value.entries = [early, early]; XCTAssertThrowsError(try value.validate(sessionID: id))
        value.entries = []; value.schemaVersion = 2
        XCTAssertThrowsError(try value.validate(sessionID: id)) { XCTAssertEqual($0 as? BookmarkFailure, .unsupportedSchema) }
    }
    func fixture() async throws -> DetailFixture {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); chmod(f.audio.root.path, 0o755); f.audio.clean() }
        return f
    }
    func balanced(_ f: DetailFixture) async {
        let counts = await f.audio.bookmarks.counts(); XCTAssertEqual(counts[0], counts[1])
        let claim = await f.activity.claimRecovery(at: f.audio.location); XCTAssertNotNil(claim)
        if let claim { await f.activity.release(claim) }
    }
    func testRealStoreCRUDReopenIdempotentRetryAndCoreBytesPreserved() async throws {
        let f = try await fixture(), original = try f.bytes()
        let store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity)
        let absent = try await store.load(at: f.audio.location); XCTAssertTrue(absent.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.audio.url("bookmarks.json").path))
        let entry = SessionBookmark(positionMs: 1_500)
        let added = try await store.change(at: f.audio.location, access: .savedSession, mutation: .add(entry))
        let retry = try await store.change(at: f.audio.location, access: .savedSession, mutation: .add(entry))
        XCTAssertEqual(added, retry); XCTAssertEqual(retry.revision, 1)
        let edited = try await store.change(at: f.audio.location, access: .savedSession,
            mutation: .edit(expected: entry, kind: .replay, note: "다시 확인"))
        XCTAssertEqual(edited.entries[0].positionMs, entry.positionMs); XCTAssertEqual(edited.entries[0].createdAt, entry.createdAt)
        let reopened = try await FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity).load(at: f.audio.location)
        XCTAssertEqual(reopened, edited)
        do { _ = try await store.change(at: f.audio.location, access: .savedSession, mutation: .delete(expected: entry)); XCTFail("stale delete") }
        catch { XCTAssertEqual(error as? BookmarkFailure, .conflict) }
        _ = try await store.change(at: f.audio.location, access: .savedSession, mutation: .delete(expected: edited.entries[0]))
        let empty = try await store.change(at: f.audio.location, access: .savedSession, mutation: .delete(expected: edited.entries[0]))
        XCTAssertTrue(empty.entries.isEmpty); XCTAssertEqual(empty.revision, 3)
        XCTAssertEqual(try f.bytes(), original); await balanced(f)
    }
    func testInvalidRangeReadOnlyAndCorruptFutureSidecarsPreserved() async throws {
        let f = try await fixture(), original = try f.bytes()
        let store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity)
        for position: Int64 in [-1, 99_000] {
            do { _ = try await store.change(at: f.audio.location, access: .savedSession, mutation: .add(.init(positionMs: position))); XCTFail() }
            catch { XCTAssertEqual(error as? BookmarkFailure, .invalidPosition) }
        }
        var future = SessionBookmarkDocument(sessionID: f.audio.location.sessionID); future.schemaVersion = 99
        for bytes in [Data("broken".utf8), try JSONEncoder().encode(future)] {
            try bytes.write(to: f.audio.url("bookmarks.json"))
            do { _ = try await store.load(at: f.audio.location); XCTFail() } catch {}
            do { _ = try await store.change(at: f.audio.location, access: .savedSession, mutation: .add(.init(positionMs: 0))); XCTFail() } catch {}
            XCTAssertEqual(try Data(contentsOf: f.audio.url("bookmarks.json")), bytes)
        }
        try FileManager.default.removeItem(at: f.audio.url("bookmarks.json"))
        let entry = SessionBookmark(positionMs: 1_000)
        _ = try await store.change(at: f.audio.location, access: .savedSession, mutation: .add(entry))
        let before = try Data(contentsOf: f.audio.url("bookmarks.json"))
        chmod(f.audio.root.path, 0o555)
        let read = try await store.load(at: f.audio.location); XCTAssertEqual(read.entries, [entry])
        do { _ = try await store.change(at: f.audio.location, access: .savedSession, mutation: .delete(expected: entry)); XCTFail() } catch {}
        chmod(f.audio.root.path, 0o755)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("bookmarks.json")), before)
        XCTAssertEqual(try f.bytes(), original); await balanced(f)
    }
    func testSymlinkAndDirectoryReplacementNeverRedirectWrite() async throws {
        let f = try await fixture(), original = try f.bytes()
        let target = f.audio.base.appendingPathComponent("outside.json"), outside = Data("preserve outside".utf8)
        try outside.write(to: target)
        try FileManager.default.createSymbolicLink(at: f.audio.url("bookmarks.json"), withDestinationURL: target)
        let store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity)
        do { _ = try await store.change(at: f.audio.location, access: .savedSession, mutation: .add(.init(positionMs: 0))); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: target), outside)
        try FileManager.default.removeItem(at: f.audio.url("bookmarks.json"))
        let gate = T14Gate(), guarded = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity, beforeWrite: { await gate.hold() })
        let write = Task { try await guarded.change(at: f.audio.location, access: .savedSession, mutation: .add(.init(positionMs: 0))) }
        try await gate.wait()
        let directory = f.audio.url(""); let moved = f.audio.base.appendingPathComponent("original-session")
        try FileManager.default.moveItem(at: directory, to: moved)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        await gate.release()
        do { _ = try await write.value; XCTFail("replaced directory") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("bookmarks.json").path))
        for (name, data) in original { XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(name)), data) }
        await balanced(f)
    }
    func testExternalEditAndCancellationBeforePublishKeepAllDataAndReleaseOwnership() async throws {
        let f = try await fixture(), original = try f.bytes()
        for cancelled in [false, true] {
            let gate = T14Gate(), store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity, beforeWrite: { await gate.hold() })
            let old = SessionBookmarkDocument(sessionID: f.audio.location.sessionID)
            try JSONEncoder().encode(old).write(to: f.audio.url("bookmarks.json"), options: .atomic)
            let write = Task { try await store.change(at: f.audio.location, access: .savedSession, mutation: .add(.init(positionMs: 300))) }
            try await gate.wait()
            let denied = await f.activity.claimRecovery(at: f.audio.location); XCTAssertNil(denied)
            var expected = old
            if cancelled { write.cancel() }
            else {
                expected.entries = [.init(positionMs: 100, note: "외부 변경")]
                try JSONEncoder().encode(expected).write(to: f.audio.url("bookmarks.json"), options: .atomic)
            }
            await gate.release()
            do { _ = try await write.value; XCTFail() } catch {
                if cancelled { XCTAssertTrue(error is CancellationError) } else { XCTAssertEqual(error as? BookmarkFailure, .conflict) }
            }
            let current = try await store.load(at: f.audio.location); XCTAssertEqual(current, expected)
            XCTAssertEqual(try f.bytes(), original); await balanced(f)
        }
    }
    func testAnnotationOwnershipAllowsLiveAndPlaybackButExcludesTrashRecoveryAndConcurrentWrites() async throws {
        let f = try await fixture()
        let creation = try await f.activity.reserveRecordingCreation(rootID: f.audio.location.rootID)
        let beforePromotion = await f.activity.claimAnnotation(at: f.audio.location, allowRecording: true); XCTAssertNil(beforePromotion)
        let promoted = await f.activity.promoteRecording(creation, at: f.audio.location); XCTAssertTrue(promoted)
        let saved = await f.activity.claimAnnotation(at: f.audio.location, allowRecording: false); XCTAssertNil(saved)
        let annotation = await f.activity.claimAnnotation(at: f.audio.location, allowRecording: true); XCTAssertNotNil(annotation)
        let second = await f.activity.claimAnnotation(at: f.audio.location, allowRecording: true); XCTAssertNil(second)
        await f.activity.releaseRecordingOrFinalization(at: f.audio.location)
        let trash = await f.activity.claimUserOperation(at: f.audio.location); XCTAssertNil(trash)
        if let annotation { await f.activity.release(annotation) }
        let playback = await f.activity.claimPlayback(at: f.audio.location); XCTAssertNotNil(playback)
        let store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity)
        _ = try await store.change(at: f.audio.location, access: .savedSession, mutation: .add(.init(positionMs: 900)))
        let recovery = await f.activity.claimRecovery(at: f.audio.location); XCTAssertNil(recovery)
        if let playback { await f.activity.release(playback) }
        await balanced(f)
    }
    func testTranscriptManualEditAndCanonicalReplacementPreserveBookmarks() async throws {
        let f = try await fixture()
        let store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity)
        let entry = SessionBookmark(positionMs: 800, note: "원문과 독립")
        _ = try await store.change(at: f.audio.location, access: .savedSession, mutation: .add(entry))
        let bytes = try Data(contentsOf: f.audio.url("bookmarks.json"))
        let detail = try await f.store.load(f.audio.location), segment = try XCTUnwrap(detail.transcript?.segments.first)
        try await f.store.updateText(f.audio.location, segment: segment.id, expected: segment.text, text: "수동 수정")
        try await f.store.regenerate(f.audio.location)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("bookmarks.json")), bytes)
        // A newly segmented canonical version may have entirely different IDs.
        var replacement = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(detail.transcript)) as? [String: Any])
        replacement["segments"] = []
        try JSONSerialization.data(withJSONObject: replacement).write(to: f.audio.url("transcript.json"), options: .atomic)
        let loaded = try await store.load(at: f.audio.location); XCTAssertEqual(loaded.entries, [entry])
        XCTAssertEqual(try Data(contentsOf: f.audio.url("bookmarks.json")), bytes)
        await balanced(f)
    }
}

@MainActor
final class BookmarkInteractionTests: XCTestCase {
    func fixture() async throws -> DetailFixture {
        let f = try await DetailFixture.make()
        addTeardownBlock { try await f.database.close(); f.audio.clean() }; return f
    }
    func testFailedSaveRetainsExactPointAndRetryDoesNotDuplicateOrClearAttentionEarly() async throws {
        let f = try await fixture(), original = try f.bytes(), fault = BookmarkFault()
        let store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity, beforeWrite: { try await fault.check() })
        let authority = LifecycleWorkAuthority(), model = BookmarkViewModel(store: store, access: .savedSession, authority: authority)
        await model.open(f.audio.location)
        await model.add { .init(location: f.audio.location, positionMs: 777) }
        XCTAssertTrue(model.failed); XCTAssertTrue(model.blocksNavigation); XCTAssertTrue(model.entries.isEmpty)
        XCTAssertTrue(model.currentWork().requiresAttention); XCTAssertTrue(authority.state().active)
        guard case .add(let accepted) = model.pending else { return XCTFail("retained pending mutation") }
        await fault.allow(); await model.retry()
        XCTAssertEqual(model.entries, [accepted]); XCTAssertFalse(model.failed); XCTAssertFalse(model.blocksNavigation)
        XCTAssertFalse(model.currentWork().requiresAttention); XCTAssertFalse(authority.state().active)
        await model.retry(); XCTAssertEqual(model.entries.count, 1)
        XCTAssertEqual(try f.bytes(), original)
    }
    func testConcurrentQuiesceWaitsForAcceptedWriteAndCallerCancellationCannotAbandonIt() async throws {
        let f = try await fixture(), gate = T14Gate(), authority = LifecycleWorkAuthority()
        let store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity, beforeWrite: { await gate.hold() })
        let model = BookmarkViewModel(store: store, access: .savedSession, authority: authority)
        await model.open(f.audio.location)
        let add = Task { await model.add { .init(location: f.audio.location, positionMs: 500) } }
        try await gate.wait(); add.cancel()
        let generation = authority.state().generation
        let q1 = Task { await model.quiesce() }; let q2 = Task { await model.quiesce() }
        await model.add { XCTFail("busy add must not request another point"); return .init(location: f.audio.location, positionMs: 1_000) }
        await model.open(nil); XCTAssertEqual(model.location, f.audio.location)
        XCTAssertTrue(model.currentWork().active)
        await gate.release(); await add.value; await q1.value; await q2.value
        XCTAssertEqual(model.entries.count, 1); XCTAssertFalse(model.currentWork().active); XCTAssertFalse(authority.state().active)
        XCTAssertEqual(authority.state().generation, generation, "Concurrent cleanup joins the existing write lease")
        let persisted = try await store.load(at: f.audio.location); XCTAssertEqual(persisted.entries, model.entries)
    }
    func testNoteDraftQuiescenceSavesAndFailureRetainsDraftForExplicitResolution() async throws {
        let f = try await fixture(), fault = BookmarkFault(); await fault.allow()
        let store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity, beforeWrite: { try await fault.check() })
        let authority = LifecycleWorkAuthority()
        let model = BookmarkViewModel(store: store, access: .savedSession, authority: authority)
        await model.open(f.audio.location); await model.add { .init(location: f.audio.location, positionMs: 800) }
        model.edit(try XCTUnwrap(model.entries.first)); model.kind = .question; model.note = "질문 메모"
        let savedGeneration = authority.state().generation
        await model.quiesce(); XCTAssertFalse(model.hasDraft); XCTAssertEqual(model.entries[0].note, "질문 메모")
        XCTAssertEqual(authority.state().generation, savedGeneration)
        model.edit(model.entries[0]); model.note = "실패 초안"; await fault.deny()
        let failedGeneration = authority.state().generation
        await model.quiesce()
        XCTAssertEqual(authority.state().generation, failedGeneration)
        XCTAssertTrue(model.hasDraft); XCTAssertTrue(model.failed); XCTAssertTrue(model.currentWork().requiresAttention)
        XCTAssertEqual(model.entries[0].note, "질문 메모")
        await model.discardDraft(); XCTAssertFalse(model.hasDraft); XCTAssertFalse(model.failed)
        XCTAssertEqual(model.entries[0].note, "질문 메모")
    }
    func testEssentialQuitSavesDraftButStillRejectsNewUserWorkDuringCleanup() async throws {
        for newUserWork in [false, true] {
            let f = try await fixture(), original = try f.bytes(), gate = T14Gate()
            let base = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity)
            let entry = SessionBookmark(positionMs: 500)
            _ = try await base.change(at: f.audio.location, access: .savedSession, mutation: .add(entry))
            let authority = LifecycleWorkAuthority()
            let model = BookmarkViewModel(store: FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity,
                beforeWrite: { await gate.hold() }), access: .savedSession, authority: authority)
            let other = BookmarkViewModel(store: base, access: .live, authority: authority)
            await model.open(f.audio.location); model.edit(entry); model.note = "종료 중 저장"
            let admitted = authority.state().generation
            let lifecycle = AppLifecycleCoordinator(recording: LifecycleRecordingStub(), finalization: LifecycleFinalizationStub(),
                recovery: LifecycleRecoveryStub(), activity: LifecycleActivitySpy(), termination: LifecycleTerminationSpy(),
                authority: authority, auxiliary: LifecycleAuxiliaryGroup([model, other]))
            let quit = Task { await lifecycle.resolveTermination(.essentialSaveAndQuit) }
            try await gate.wait()
            if newUserWork {
                // A separate production owner admits new user work and fully
                // settles it before the old quit finishes. Only its epoch
                // change, not an active lease, must reject the old request.
                await other.open(f.audio.location)
                XCTAssertFalse(other.currentWork().active)
            }
            await gate.release()
            let permitted = await quit.value
            XCTAssertEqual(permitted, !newUserWork)
            XCTAssertEqual(authority.state().generation, admitted + (newUserWork ? 1 : 0))
            XCTAssertFalse(authority.state().active)
            XCTAssertFalse(model.hasDraft); XCTAssertFalse(model.failed)
            let saved = try await base.load(at: f.audio.location)
            XCTAssertEqual(saved.entries[0].note, "종료 중 저장")
            XCTAssertEqual(try f.bytes(), original)
        }
    }
    func testReadFailureRejectsStaleAutomaticQuitWithoutCreatingAnotherAdmission() async throws {
        let f = try await fixture(), original = try f.bytes()
        let corrupt = Data("preserve unreadable bookmarks".utf8)
        try corrupt.write(to: f.audio.url("bookmarks.json"))
        let authority = LifecycleWorkAuthority(), termination = DeferredTerminationSpy()
        let model = BookmarkViewModel(store: FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity),
            access: .savedSession, authority: authority)
        let lifecycle = AppLifecycleCoordinator(recording: LifecycleRecordingStub(), finalization: LifecycleFinalizationStub(),
            recovery: LifecycleRecoveryStub(), activity: LifecycleActivitySpy(), termination: termination,
            authority: authority, auxiliary: LifecycleAuxiliaryGroup([model]))
        let oldAdmission = authority.state().generation
        let closing = Task { await lifecycle.userWindowCountChanged(0) }
        await termination.waitUntilEntered()
        // The automatic-exit gateway has an idle snapshot. A new load fails
        // and settles before the gateway validates it; it leaves no draft or
        // active lease, so rejection must still follow the new admission.
        await model.open(f.audio.location)
        XCTAssertTrue(model.failed); XCTAssertNil(model.pending); XCTAssertFalse(model.hasDraft)
        XCTAssertFalse(authority.state().active)
        XCTAssertEqual(authority.state().generation, oldAdmission + 1, "Only the new load admits work")
        await termination.release(); await closing.value
        let staleExits = await termination.count(); XCTAssertEqual(staleExits, 0)
        _ = await lifecycle.terminationDecision()
        let current = await lifecycle.currentSnapshot()
        XCTAssertTrue(current.requiresUserAttention)
        let refreshedExits = await termination.count(); XCTAssertEqual(refreshedExits, 0)
        XCTAssertEqual(try f.bytes(), original)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("bookmarks.json")), corrupt)
        // Read failure is attention, not unsaved user data: an explicit safe
        // quit is allowed, unlike the pending-mutation regressions below.
        let explicit = await lifecycle.resolveTermination(.essentialSaveAndQuit)
        XCTAssertTrue(explicit)
    }
    func testRealRepositoryDetailPlayerWiringAndBookmarkDraftBlocksNavigationOnly() async throws {
        let f = try await fixture()
        let bookmarks = BookmarkViewModel(store: FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity), access: .savedSession)
        let driver = BookmarkDriver()
        let player = SessionAudioPlayer(roots: f.audio.roots, activity: f.activity, makeDriver: { _ in driver })
        let detail = SessionDetailViewModel(store: f.store, player: player, bookmarks: bookmarks)
        let item = try await f.catalog.orderedItems()[0]
        let selected = await detail.select(item); XCTAssertTrue(selected); XCTAssertTrue(bookmarks.canChange)
        await detail.seek(1_200)
        for _ in 0..<100 where detail.playback.positionMilliseconds != 1_200 { await Task.yield() }
        await detail.addBookmark(); let entry = try XCTUnwrap(bookmarks.entries.first)
        XCTAssertEqual(entry.positionMs, 1_200)
        await detail.playBookmark(entry); XCTAssertEqual(driver.currentTime, 0); XCTAssertEqual(driver.plays, 1)
        bookmarks.edit(entry); bookmarks.note = "놓친 설명"
        XCTAssertTrue(detail.hasDraft); XCTAssertFalse(detail.hasTextDraft)
        let refused = await detail.select(item); XCTAssertFalse(refused)
        detail.requestDeletion(); XCTAssertNil(detail.deletion)
        let group = LifecycleAuxiliaryGroup([detail, bookmarks]); await group.quiesce()
        XCTAssertEqual(bookmarks.entries[0].note, "놓친 설명")
        XCTAssertFalse(bookmarks.currentWork().active); XCTAssertFalse(detail.currentWork().active)
        let counts = await f.audio.bookmarks.counts(); XCTAssertEqual(counts[0], counts[1])
    }
    func testDurabilityFailureAfterPublicationCanRetryOrReadBackWithoutDuplicateOrUndo() async throws {
        let f = try await fixture(), original = try f.bytes()
        let base = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity)
        let faulty = BookmarkPostCommitFault(base: base)
        let model = BookmarkViewModel(store: faulty, access: .savedSession)
        await model.open(f.audio.location)
        await model.add { .init(location: f.audio.location, positionMs: 500) }
        XCTAssertTrue(model.failed); XCTAssertTrue(model.entries.isEmpty)
        guard case .add(let entry) = model.pending else { return XCTFail() }
        let committed = try await base.load(at: f.audio.location); XCTAssertEqual(committed.entries, [entry])
        await model.retry(); XCTAssertEqual(model.entries, [entry]); XCTAssertEqual(model.document?.revision, 1)
        await faulty.arm()
        model.edit(entry); model.note = "이미 저장됨"; await model.save(); XCTAssertTrue(model.failed)
        await model.discardDraft()
        XCTAssertFalse(model.failed); XCTAssertEqual(model.entries[0].note, "이미 저장됨")
        XCTAssertEqual(model.document?.revision, 2); XCTAssertEqual(try f.bytes(), original)
    }
    func testToolbarHeightDoesNotChangeForCountsDraftsOrFailureMessages() async throws {
        let f = try await fixture(), fault = BookmarkFault(); await fault.allow()
        let model = BookmarkViewModel(store: FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity,
            beforeWrite: { try await fault.check() }), access: .savedSession)
        await model.open(f.audio.location)
        let host = NSHostingView(rootView: BookmarkControls(model: model, canAdd: true, add: {}).frame(width: 460))
        host.frame = NSRect(x: 0, y: 0, width: 460, height: 32); host.layoutSubtreeIfNeeded()
        let initial = host.fittingSize.height; XCTAssertEqual(initial, 32, accuracy: 0.5)
        await model.add { .init(location: f.audio.location, positionMs: 0) }
        model.edit(try XCTUnwrap(model.entries.first)); model.note = String(repeating: "메모 ", count: 1_000)
        host.layoutSubtreeIfNeeded(); XCTAssertEqual(host.fittingSize.height, initial, accuracy: 0.5)
        await fault.deny(); await model.save()
        host.layoutSubtreeIfNeeded(); XCTAssertTrue(model.failed); XCTAssertEqual(host.fittingSize.height, initial, accuracy: 0.5)
        await model.discardDraft()
    }
    func testFailedSelectionCannotLeavePreviousSessionBookmarksEditable() async throws {
        let f = try await fixture(), other = try await fixture()
        let model = BookmarkViewModel(store: FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity), access: .savedSession)
        let detail = SessionDetailViewModel(store: f.store,
            player: SessionAudioPlayer(roots: f.audio.roots, activity: f.activity, makeDriver: { _ in BookmarkDriver() }), bookmarks: model)
        _ = await detail.select(try await f.catalog.orderedItems()[0]); await detail.addBookmark()
        let bytes = try Data(contentsOf: f.audio.url("bookmarks.json"))
        // This item's root is not authorized in the first fixture's registry.
        _ = await detail.select(try await other.catalog.orderedItems()[0])
        XCTAssertEqual(model.location, other.audio.location); XCTAssertTrue(model.entries.isEmpty)
        XCTAssertFalse(model.canChange); XCTAssertFalse(detail.canManageBookmarks); XCTAssertNotNil(detail.message)
        XCTAssertEqual(try Data(contentsOf: f.audio.url("bookmarks.json")), bytes)
        _ = await detail.select(try await f.catalog.orderedItems()[0]); XCTAssertEqual(model.entries.count, 1)
        await detail.quiesce()
    }
    func testRecoveryShortenedAudioRetainsOutOfRangeNoteButDoesNotPlayIt() async throws {
        let f = try await fixture(), store = FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity)
        let entry = SessionBookmark(positionMs: 10_000, note: "복구 전 녹음 위치")
        _ = try await store.change(at: f.audio.location, access: .live, mutation: .add(entry))
        let model = BookmarkViewModel(store: store, access: .savedSession), driver = BookmarkDriver()
        let detail = SessionDetailViewModel(store: f.store,
            player: SessionAudioPlayer(roots: f.audio.roots, activity: f.activity, makeDriver: { _ in driver }), bookmarks: model)
        _ = await detail.select(try await f.catalog.orderedItems()[0])
        XCTAssertEqual(model.entries, [entry]); await detail.playBookmark(entry); XCTAssertEqual(driver.plays, 0)
        model.edit(entry); model.note = "보존된 메모 수정"; await model.save()
        XCTAssertEqual(model.entries[0].positionMs, 10_000); XCTAssertEqual(model.entries[0].note, "보존된 메모 수정")
        XCTAssertFalse(model.failed); await detail.quiesce()
    }
    func testTargetMismatchCannotSaveIntoAnotherSession() async throws {
        let f = try await fixture()
        let model = BookmarkViewModel(store: FileSessionBookmarkStore(roots: f.audio.roots, activity: f.activity), access: .savedSession)
        await model.open(f.audio.location)
        await model.add { .init(location: .init(rootID: f.audio.location.rootID, sessionID: .init(), folderName: f.audio.location.folderName), positionMs: 10) }
        XCTAssertTrue(model.failed); XCTAssertNil(model.pending); XCTAssertTrue(model.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.audio.url("bookmarks.json").path))
    }
}
private actor BookmarkFault {
    var failing = true
    func check() throws { if failing { throw BookmarkFailure.persistence } }
    func allow() { failing = false }
    func deny() { failing = true }
}
@MainActor private final class BookmarkDriver: SessionAudioDriver {
    var duration: Double = 2
    var currentTime: Double = 0
    var finished: ((Bool) -> Void)?
    var plays = 0
    func play() -> Bool { plays += 1; return true }
    func pause() {}
    func stop() {}
}

private actor BookmarkPostCommitFault: SessionBookmarkStoring {
    let base: FileSessionBookmarkStore
    var armed = true
    init(base: FileSessionBookmarkStore) { self.base = base }
    func arm() { armed = true }
    func load(at location: SessionLocation) async throws -> SessionBookmarkDocument { try await base.load(at: location) }
    func change(at location: SessionLocation, access: BookmarkAccess, mutation: BookmarkMutation) async throws -> SessionBookmarkDocument {
        let result = try await base.change(at: location, access: access, mutation: mutation)
        if armed { armed = false; throw BookmarkFailure.persistence }
        return result
    }
}
