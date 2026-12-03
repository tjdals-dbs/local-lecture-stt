import Combine
import Foundation

@MainActor
final class BookmarkViewModel: ObservableObject, LifecycleAuxiliaryWorking {
    @Published private(set) var location: SessionLocation?
    @Published private(set) var document: SessionBookmarkDocument?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var failed = false
    @Published private(set) var editing: SessionBookmark?
    @Published private(set) var pending: BookmarkMutation?
    @Published var note = ""
    @Published var kind = SessionBookmarkKind.important
    let access: BookmarkAccess
    private let store: any SessionBookmarkStoring
    private let authority: LifecycleWorkAuthority?
    private let diagnostics: any DiagnosticRecording
    private var operation: Task<Void, Never>?
    private var quiescing = false
    private var quiescence: Task<Void, Never>?
    private var lease: UUID?
    private var observers: [UUID: AsyncStream<LifecycleAuxiliarySnapshot>.Continuation] = [:]

    init(store: any SessionBookmarkStoring, access: BookmarkAccess, authority: LifecycleWorkAuthority? = nil,
         diagnostics: any DiagnosticRecording = NoopDiagnosticRecorder()) {
        self.store = store; self.access = access; self.authority = authority; self.diagnostics = diagnostics
    }
    var hasDraft: Bool { editing != nil || pending != nil }
    var blocksNavigation: Bool { busy || quiescing || hasDraft }
    var canChange: Bool { location != nil && document != nil && !blocksNavigation && !failed }
    var entries: [SessionBookmark] { document?.ordered ?? [] }

    func open(_ location: SessionLocation?) async {
        guard !blocksNavigation, self.location != location else { return }
        self.location = location; document = nil; message = nil; failed = false
        if location != nil { await reload() } else { publishWork() }
    }
    func reload() async {
        guard !hasDraft, let location else { return }
        await perform { self.document = try await self.store.load(at: location) }
    }
    func add(point: @escaping @MainActor () async throws -> RecordingBookmarkPoint) async {
        guard canChange, let location else { return }
        await perform {
            let target = try await point()
            guard target.location == location else { throw BookmarkFailure.conflict }
            let entry = SessionBookmark(positionMs: target.positionMs)
            try entry.validate()
            self.pending = .add(entry)
            try await self.persistPending(at: location)
        }
    }
    func edit(_ entry: SessionBookmark) {
        guard canChange, entries.contains(entry) else { return }
        editing = entry; note = entry.note; kind = entry.kind; message = nil; publishWork()
    }
    func save(duringQuiesce: Bool = false) async {
        guard let location, let editing, pending == nil else { return }
        await perform(duringQuiesce: duringQuiesce) {
            guard SessionBookmark.validNote(self.note) else { throw BookmarkFailure.invalidNote }
            self.pending = .edit(expected: editing, kind: self.kind, note: self.note)
            try await self.persistPending(at: location)
        }
    }
    func delete(_ entry: SessionBookmark) async {
        guard canChange, entries.contains(entry), let location else { return }
        await perform {
            self.pending = .delete(expected: entry)
            try await self.persistPending(at: location)
        }
    }
    func retry(duringQuiesce: Bool = false) async {
        guard pending != nil, let location else { return }
        await perform(duringQuiesce: duringQuiesce) { try await self.persistPending(at: location) }
    }
    func discardDraft() async {
        guard !busy, !quiescing else { return }
        editing = nil; pending = nil; note = ""; failed = false; message = nil
        publishWork()
        // A prior write may have reached disk before its durability check failed.
        // Read the authoritative file; cancelling a draft never undoes that write.
        await reload()
    }
    private func persistPending(at location: SessionLocation) async throws {
        guard let pending else { return }
        document = try await store.change(at: location, access: access, mutation: pending)
        self.pending = nil; editing = nil; note = ""; message = "북마크 저장 완료"
    }
    private func perform(duringQuiesce: Bool = false, _ body: @escaping @MainActor () async throws -> Void) async {
        guard !busy, !quiescing || duringQuiesce else { return }
        busy = true; failed = false; message = nil; publishWork()
        // Accepted writes are app-owned. Closing a popover or cancelling its
        // caller cannot abandon persistence or the security-scope lease.
        let task = Task { @MainActor in
            do { try await body() }
            catch {
                // Failure completes already-admitted work, even when the
                // lifecycle group has not reached this owner's quiesce yet.
                // Set failure state before its lease can be released; pending
                // data keeps that lease. Only newly admitted work advances
                // the generation, so it still invalidates stale quit replies.
                self.failed = true
                let code = (error as? BookmarkFailure)?.rawValue ?? SessionDetailDiagnostics.code(error)
                self.message = "북마크 작업을 완료하지 못했습니다. 저장 여부를 확인하고 재시도하세요. 기존 오디오와 전사는 유지됩니다. (\(code))"
                self.diagnostics.issue(.init(code: .bookmarkStorage), source: .sessionDetail, sessionID: self.location?.sessionID)
            }
            self.busy = false; self.operation = nil; self.publishWork()
        }
        operation = task
        await task.value
    }
    func quiesce() async {
        if let quiescence { await quiescence.value; return }
        // An idle owner has nothing to settle and must not acquire a new
        // user-work lease just because the app is quitting or sleeping.
        guard currentWork().active else { return }
        quiescing = true; publishWork()
        let task = Task { @MainActor in
            await self.operation?.value
            if self.pending != nil { await self.retry(duringQuiesce: true) }
            else if self.editing != nil { await self.save(duringQuiesce: true) }
            self.quiescing = false; self.quiescence = nil; self.publishWork()
        }
        quiescence = task
        await task.value
    }
    func currentWork() -> LifecycleAuxiliarySnapshot {
        .init(active: busy || quiescing || hasDraft, requiresAttention: failed || hasDraft)
    }
    func workSnapshots() -> AsyncStream<LifecycleAuxiliarySnapshot> {
        let id = UUID(), pair = AsyncStream<LifecycleAuxiliarySnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = pair.continuation; pair.continuation.yield(currentWork())
        pair.continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.observers[id] = nil } }
        return pair.stream
    }
    private func publishWork() {
        let value = currentWork()
        if value.active, lease == nil { lease = authority?.admit() }
        if !value.active, let lease { authority?.release(lease); self.lease = nil }
        observers.values.forEach { $0.yield(value) }
    }
}
