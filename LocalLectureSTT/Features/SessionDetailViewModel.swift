import Foundation
import SwiftUI
import Combine

@MainActor
final class SessionDetailViewModel: ObservableObject, LifecycleAuxiliaryWorking {
    @Published private(set) var item: SessionCatalogItem?
    @Published private(set) var document: SessionDetailDocument?
    @Published private(set) var playback = SessionPlaybackSnapshot()
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var editingSegment: TranscriptSegment?
    @Published private(set) var editingTitle = false
    @Published var vocabulary = ""
    @Published var decodingStrategy: SpeechDecodingStrategy = .accuracy
    @Published var retranscriptionLanguage: LanguageMode = .korean
    @Published private(set) var playbackSource: RecordingAudioSource = .microphone
    @Published var retranscriptionSource: RecordingAudioSource = .microphone
    var audioSources: [RecordingAudioSource] { document?.audioTracks?.configuration.mode.sources ?? [.microphone] }
    func selectPlaybackSource(_ source: RecordingAudioSource) async {
        guard !busy, audioSources.contains(source) else { return }
        await perform(preservingAttention: true) {
            await self.player.close(); self.playback = .init(); self.playbackSource = source
        }
    }
    @Published var selectedRunID: UUID? { didSet { if selectedRunID != nil { selectedBackupID = nil } } }
    @Published var selectedBackupID: UUID? { didSet { if selectedBackupID != nil { selectedRunID = nil } } }
    @Published private(set) var backups: [TranscriptBackup] = []
    @Published var partialRetranscription = false
    // Editing either time field switches from explicit row selection to time
    // selection. Checked endpoint rows must not silently constrain later input.
    @Published var rangeStart = "0" { didSet { selectedSegments = [] } }
    @Published var rangeEnd = "0" { didSet { selectedSegments = [] } }
    @Published private(set) var selectedSegments = Set<TranscriptSegmentID>()
    @Published private(set) var runs: [RetranscriptionRun] = []
    @Published private(set) var retranscribing = false
    @Published private(set) var currentRun: RetranscriptionRun?
    @Published private(set) var unreadableRuns: [String] = []
    @Published private(set) var speakerHistory = SpeakerAnalysisHistory()
    @Published private(set) var diarizing = false
    @Published var selectedSpeakerAnalysisID: UUID?
    @Published var selectedSpeakerModelKey: InstalledModelKey?
    private let diarizer: (any SpeakerDiarizing)?
    var speakerAnalysis: SpeakerAnalysis? { speakerHistory.analyses.first { $0.id == selectedSpeakerAnalysisID && $0.state == .complete } }
    var speakerModel: ModelPackageDescriptor? {
        models?.speakerChoices.first { $0.key == selectedSpeakerModelKey } ?? models?.speakerChoices.first
    }
    var canDiarize: Bool {
        canEdit && document?.availableFiles.contains(.audio) == true && diarizer != nil && speakerModel != nil &&
        models?.inventoryIsCurrent == true && models?.busy == false && models?.recordingLocked == false
    }
    var showsSpeakers: Bool { selectedRunID == nil && selectedBackupID == nil && speakerAnalysis != nil }
    var speakerRecordingSource: RecordingAudioSource? {
        guard let document, !document.issues.contains(where: { $0.artifact == SessionAudioTracks.path }) else { return nil }
        // Only an absent legacy sidecar has the microphone default. A damaged
        // sidecar leaves the original input unknown, even while text is readable.
        return document.audioTracks?.configuration.transcriptionSource ?? .microphone
    }
    func speakerSourceMatches(_ segment: TranscriptSegment) -> Bool {
        guard let source = speakerRecordingSource else { return false }
        return document?.transcript?.usesRecordingSource(for: segment, recordingSource: source) == true
    }
    func speakerLabel(_ segment: TranscriptSegment) -> String {
        guard speakerSourceMatches(segment), let analysis = speakerAnalysis else { return "미확인" }
        switch analysis.label(for: segment) {
        case .speaker(let id): return analysis.speakers.first { $0.id == id }?.name ?? "미확인"
        case .multiple: return "여러 화자"
        case .unknown: return "미확인"
        }
    }
    let models: ModelManagementViewModel?
    private let retranscriber: (any Retranscribing)?
    private let makeModel: (@Sendable (ModelPackageDescriptor) throws -> RecordingSpeechModel)?
    private var modelObservation: AnyCancellable?
    let bookmarks: BookmarkViewModel?
    private var bookmarkObservation: AnyCancellable?
    var selectedRun: RetranscriptionRun? { runs.first { $0.id == selectedRunID } }
    var selectedBackup: TranscriptBackup? { backups.first { $0.id == selectedBackupID } }
    var displayedSegments: [TranscriptSegment] { selectedBackup?.document.segments ?? selectedRun?.segments ?? document?.transcript?.segments ?? [] }
    var requestedSelection: RetranscriptionSelection? {
        guard let transcript = document?.transcript, let duration = document?.metadata?.activeDurationMs.rawValue,
              let start = Self.parseTime(rangeStart), let end = Self.parseTime(rangeEnd),
              let range = try? SpeechRecoveryRange(start, end) else { return nil }
        return try? .resolve(range, in: transcript, duration: duration,
                             explicitlySelectedSegmentIDs: transcript.segments.filter { selectedSegments.contains($0.id) }.map(\.id))
    }
    static func parseTime(_ text: String) -> Int64? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var seconds: Double = 0
        for (i, part) in parts.enumerated() {
            guard let value = Double(part), value.isFinite, value >= 0,
                  i == parts.count - 1 || value.rounded(.down) == value,
                  i == 0 || value < 60 else { return nil }
            seconds = seconds * 60 + value
        }
        guard seconds.isFinite, seconds < Double(Int64.max / 1000) else { return nil }
        return Int64((seconds * 1000).rounded())
    }
    static func rangeLabel(_ range: SpeechRecoveryRange) -> String {
        String(format: "%.3f–%.3f초", Double(range.start) / 1000, Double(range.end) / 1000)
    }
    func toggleSegment(_ segment: TranscriptSegment) {
        guard canEdit else { return }
        guard document?.transcript?.segments.contains(segment) == true else { return }
        var ids = selectedSegments
        if !ids.insert(segment.id).inserted { ids.remove(segment.id) }
        selectedSegments = ids
        let selected = document?.transcript?.segments.filter { ids.contains($0.id) } ?? []
        guard let start = selected.map(\.startMs.rawValue).min(), let end = selected.map(\.endMs.rawValue).max(),
              let duration = document?.metadata?.activeDurationMs.rawValue else { return }
        partialRetranscription = true
        rangeStart = String(Double(min(start, max(0, duration - 1))) / 1000)
        rangeEnd = String(Double(min(duration, max(start + 1, end))) / 1000)
        selectedSegments = ids
    }
    var canApply: Bool {
        !busy && !quiescing && !hasDraft && document?.editable == true && selectedRun?.state == .complete &&
        selectedRun?.baseTranscriptSHA256 != nil && selectedRun.map { value in
            document?.transcript?.replacements?.contains { $0.runID == value.id } != true
        } == true
    }
    var canRetranscribe: Bool {
        !busy && !quiescing && !hasDraft && document?.editable == true && document?.availableFiles.contains(.audio) == true &&
        models?.readyToRecord == true && retranscriber != nil && makeModel != nil &&
        (try? SpeechQualityPreferences(strategy: decodingStrategy, vocabulary: vocabulary)) != nil &&
        (!partialRetranscription || requestedSelection != nil)
    }
    @Published var draft = ""
    @Published var deletion: SessionLocation?
    private let store: any SessionDetailStoring
    private let player: any SessionPlaybackControlling
    private let authority: LifecycleWorkAuthority?
    private let changed: @MainActor () async -> Void
    private let diagnostics: any DiagnosticRecording
    private var operation: Task<Void, Never>?
    private var playbackObservation: Task<Void, Never>?
    private var lease: UUID?
    private var quiescing = false
    private var attention = false
    private var observers: [UUID: AsyncStream<LifecycleAuxiliarySnapshot>.Continuation] = [:]

    init(store: any SessionDetailStoring, player: any SessionPlaybackControlling,
         authority: LifecycleWorkAuthority? = nil, changed: @escaping @MainActor () async -> Void = {},
         diagnostics: any DiagnosticRecording = NoopDiagnosticRecorder(),
         models: ModelManagementViewModel? = nil, retranscriber: (any Retranscribing)? = nil,
         diarizer: (any SpeakerDiarizing)? = nil,
         bookmarks: BookmarkViewModel? = nil,
         makeModel: (@Sendable (ModelPackageDescriptor) throws -> RecordingSpeechModel)? = nil) {
        self.store = store; self.player = player; self.authority = authority; self.changed = changed
        self.diagnostics = diagnostics; self.diarizer = diarizer
        self.bookmarks = bookmarks
        self.models = models; self.retranscriber = retranscriber; self.makeModel = makeModel
        modelObservation = models?.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        bookmarkObservation = bookmarks?.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }
    static var preview: SessionDetailViewModel {
        .init(store: UnavailableSessionDetailStore(), player: UnavailableSessionPlayback())
    }
    var location: SessionLocation? {
        item.map { .init(rootID: $0.rootID, sessionID: $0.sessionID, folderName: $0.folderName) }
    }
    var hasTextDraft: Bool { editingSegment != nil || editingTitle }
    var hasDraft: Bool { hasTextDraft || bookmarks?.blocksNavigation == true }
    var canEdit: Bool { document?.editable == true && !busy && !quiescing && !hasDraft && selectedRunID == nil && selectedBackupID == nil }
    func startObserving() {
        guard playbackObservation == nil else { return }
        playbackObservation = Task { [weak self, player] in
            for await value in player.snapshots() {
                guard let self, !Task.isCancelled else { return }
                self.playback = value
                if let failure = value.failure {
                    let invalidation = self.authority?.admit()
                    self.attention = true
                    let issue = UserIssues.detail(failure)
                    self.message = issue.message + " (\(failure.rawValue))"
                    self.diagnostics.issue(issue, source: .sessionDetail, sessionID: self.item?.sessionID)
                    if let invalidation { self.authority?.release(invalidation) }
                }
                self.publishWork()
            }
        }
    }
    @discardableResult func select(_ item: SessionCatalogItem) async -> Bool {
        guard !busy, !quiescing, !hasDraft else { return false }
        startObserving()
        await perform {
            await self.player.close()
            self.speakerHistory = .init(); self.selectedSpeakerAnalysisID = nil
            self.playback = .init(); self.item = item; self.document = nil; self.deletion = nil
            guard let location = self.location else { return }
            // Retarget the independent sidecar even when transcript/history
            // loading fails; never display/edit the previous session's notes.
            if self.bookmarks?.location == location { await self.bookmarks?.reload() }
            else { await self.bookmarks?.open(location) }
            self.document = try await self.store.load(location)
            self.selectedRunID = nil; self.selectedBackupID = nil; self.currentRun = nil; self.runs = []; self.unreadableRuns = []; self.backups = []
            self.partialRetranscription = false; self.selectedSegments = []; self.rangeStart = "0"
            self.rangeEnd = String(Double(self.document?.metadata?.activeDurationMs.rawValue ?? 0) / 1000)
            self.vocabulary = self.document?.metadata?.modelSettings?.inference.quality.vocabulary ?? ""
            self.retranscriptionLanguage = self.document?.metadata?.languageMode ?? .korean
            self.playbackSource = self.document?.audioTracks?.configuration.transcriptionSource ?? .microphone
            self.retranscriptionSource = self.playbackSource
            try await self.readRuns(location)
            for value in self.document?.issues ?? [] {
                self.diagnostics.issue(UserIssues.artifact(value), source: .sessionDetail, sessionID: location.sessionID)
            }
        }
        return self.item?.sessionID == item.sessionID
    }
    func refresh() async {
        guard let item, !hasDraft else { return }
        await select(item)
    }
    func edit(_ segment: TranscriptSegment) {
        guard canEdit, document?.transcript?.segments.contains(segment) == true else { return }
        editingSegment = segment; draft = segment.text; message = nil; publishWork()
    }
    func rename() {
        guard canEdit, let title = document?.metadata?.title else { return }
        editingTitle = true; draft = title; message = nil; publishWork()
    }
    func cancelEdit() async {
        guard !busy else { return }
        let failedSave = attention
        editingSegment = nil; editingTitle = false; draft = ""; message = nil; attention = false; publishWork()
        // Cancelling the draft cannot undo a canonical/metadata write that
        // succeeded before an export failed. Show the durable state again.
        if failedSave, let location {
            await perform {
                self.document = try await self.store.load(location)
                self.attention = true
                self.message = "초안을 취소하고 저장된 내용을 다시 읽었습니다. 이미 저장된 변경은 유지됩니다. 파생 문서는 ‘문서 다시 생성’으로 복구할 수 있습니다."
            }
        }
    }
    func save(duringQuiesce: Bool = false) async {
        guard let location, hasTextDraft else { return }
        let segment = editingSegment; let text = draft
        let title = document?.metadata?.title
        await perform(duringQuiesce: duringQuiesce) {
            await self.player.close(); self.playback = .init()
            if let segment {
                if text != segment.text {
                    try await self.store.updateText(location, segment: segment.id, expected: segment.text, text: text)
                }
            } else if let title {
                let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { throw DomainValidationError.emptyValue(field: "title") }
                if value != title { try await self.store.updateTitle(location, expected: title, title: value) }
            }
            self.document = try await self.store.load(location)
            self.editingSegment = nil; self.editingTitle = false; self.draft = ""
            await self.changed()
        }
    }
    func regenerate() async {
        guard canEdit, let location else { return }
        await perform {
            await self.player.close(); self.playback = .init()
            try await self.store.regenerate(location)
            self.document = try await self.store.load(location)
            await self.changed()
        }
    }
    func togglePlayback() async {
        guard !busy, !quiescing, let location else { return }
        if playback.phase == .playing { player.pause(); return }
        await perform {
            if [.idle, .failed].contains(self.playback.phase) { try await self.player.open(location, source: self.playbackSource) }
            try await self.player.play()
        }
    }
    func seek(_ milliseconds: Int64) async {
        guard let location else { return }
        await perform {
            if [.idle, .failed].contains(self.playback.phase) { try await self.player.open(location, source: self.playbackSource) }
            try await self.player.seek(to: milliseconds)
        }
    }
    var canManageBookmarks: Bool {
        !busy && !quiescing && !hasTextDraft &&
        document?.metadata.map { [.completed, .interrupted].contains($0.status) } == true
    }
    var canAddBookmark: Bool { canManageBookmarks && document?.availableFiles.contains(.audio) == true }
    func addBookmark() async {
        guard canAddBookmark, let location else { return }
        let point = RecordingBookmarkPoint(location: location, positionMs: playback.positionMilliseconds)
        await bookmarks?.add { point }
    }
    func playBookmark(_ entry: SessionBookmark) async {
        guard !hasDraft, let location, bookmarks?.entries.contains(entry) == true,
              entry.positionMs <= document?.metadata?.activeDurationMs.rawValue ?? -1 else { return }
        await perform {
            if [.idle, .failed].contains(self.playback.phase) { try await self.player.open(location, source: self.playbackSource) }
            try await self.player.seek(to: entry.playbackStartMs)
            try await self.player.play()
        }
    }
    func stopPlayback() async {
        await operation?.value
        // onDisappear also uses this path. Closing playback is not an
        // acknowledgement or recovery of a failed transcription/publication.
        await perform(preservingAttention: true) { await self.player.close(); self.playback = .init() }
    }
    func reveal(_ file: SessionDetailFile) async {
        guard let location else { return }
        await perform { try await self.store.reveal(file, at: location) }
    }
    func requestDeletion() {
        guard !busy, !hasDraft, !quiescing else { return }
        deletion = location
    }
    func confirmDeletion(_ target: SessionLocation) async {
        guard target == location, !hasDraft else { return }
        deletion = nil
        await perform {
            await self.player.close(); self.playback = .init()
            let result = try await self.store.trash(target)
            self.item = nil; self.document = nil
            await self.bookmarks?.open(nil)
            self.message = result.catalogWarning ? "휴지통으로 이동했습니다. 목록 갱신에는 실패했습니다." : "세션을 휴지통으로 이동했습니다. Finder에서 복구할 수 있습니다."
            await self.changed()
        }
    }
    private func readRuns(_ location: SessionLocation) async throws {
        if let retranscriber {
            let history = try await retranscriber.history(at: location)
            runs = history.runs; unreadableRuns = history.unreadable; backups = history.backups
        }
        if let diarizer {
            speakerHistory = try await diarizer.history(at: location)
            if !speakerHistory.analyses.contains(where: { $0.id == selectedSpeakerAnalysisID && $0.state == .complete }) {
                selectedSpeakerAnalysisID = speakerHistory.analyses.first { $0.state == .complete }?.id
            }
        }
    }
    func startDiarization() async {
        guard canDiarize, let location, let model = speakerModel, let diarizer else { return }
        diarizing = true
        defer { diarizing = false }
        await perform {
            await self.player.close(); self.playback = .init()
            try Task.checkCancellation()
            let result = try await diarizer.analyze(at: location, model: model)
            try await self.readRuns(location)
            if result.state == .complete { self.selectedSpeakerAnalysisID = result.id }
            self.attention = result.state == .failed
            switch result.state {
            case .complete: self.message = result.speakers.isEmpty ? "분석을 마쳤습니다. 감지된 화자가 없습니다." : "화자 분석을 저장했습니다. 이름과 문장별 화자를 수정할 수 있습니다."
            case .cancelled: self.message = "화자 분석을 취소했습니다. 원문과 이전 분석은 유지됩니다."
            default: self.message = "화자 분석에 실패했습니다. 모델 상태를 확인하고 다시 실행하세요. 원문과 이전 분석은 유지됩니다. (\(result.failure?.rawValue ?? "inference"))"
            }
        }
    }
    func cancelDiarization() { if diarizing { operation?.cancel() } }
    func changeSpeaker(_ edit: SpeakerAnalysisEdit) async {
        guard canEdit, let location, let expected = speakerAnalysis, let diarizer else { return }
        switch edit {
        case .assign(let segment, _), .automatic(let segment): guard speakerSourceMatches(segment) else { return }
        case .rename: break
        }
        await perform {
            await self.player.close(); self.playback = .init()
            _ = try await diarizer.edit(at: location, expected: expected, change: edit)
            try await self.readRuns(location)
        }
    }
    func startRetranscription() async {
        guard canRetranscribe, let location, let descriptor = models?.selectedDescriptor,
              let retranscriber, let makeModel else { return }
        let vocabulary = vocabulary, strategy = decodingStrategy, language = retranscriptionLanguage
        let selection = partialRetranscription ? requestedSelection : nil
        currentRun = nil
        // Publish the optional-work kind before perform enqueues its task. A
        // quiesce arriving before that task starts must still cancel it.
        retranscribing = true
        defer { retranscribing = false }
        await perform {
            await self.player.close(); self.playback = .init()
            try Task.checkCancellation()
            let model = try makeModel(descriptor).withQuality(.init(strategy: strategy, vocabulary: vocabulary))
            let result = try await retranscriber.run(at: location, model: model, language: language, selection: selection,
                audioSource: self.document?.audioTracks == nil ? nil : self.retranscriptionSource) { [weak self] value in
                await self?.showProgress(value)
            }
            try await self.readRuns(location)
            self.document = try await self.store.load(location)
            self.selectedBackupID = nil
            self.selectedRunID = result.state == .complete && selection == nil ? nil : result.id
            self.selectedSegments = []
            self.attention = result.state == .failed
            self.message = result.state == .complete ? (selection == nil ? "전체 재전사를 현재 원문에 적용했습니다. 이전 원문과 수정 내용은 보관했습니다." : "부분 재전사를 저장했습니다. 결과를 확인한 뒤 원문 적용 여부를 선택하세요.") :
                "재전사를 \(result.state == .cancelled ? "취소했습니다" : "마치지 못했습니다"). 처리된 결과와 원문은 보존했습니다. (\(result.failure ?? "interrupted"))"
            await self.changed()
        }
    }
    func applyRetranscription() async {
        guard canApply, let run = selectedRun, let location, let retranscriber else { return }
        await perform {
            await self.player.close(); self.playback = .init()
            try await retranscriber.apply(run, at: location)
            self.document = try await self.store.load(location)
            try await self.readRuns(location)
            self.selectedRunID = nil; self.selectedBackupID = nil; self.selectedSegments = []
            self.message = "재전사를 원문에 적용했습니다. 이전 원문은 보관했으며, 연필 버튼으로 계속 수정할 수 있습니다."
            await self.changed()
        }
    }
    private func showProgress(_ value: RetranscriptionRun) { currentRun = value }
    func cancelRetranscription() { if retranscribing { operation?.cancel() } }
    func revealRetranscription() async {
        guard let run = selectedRun, let location, let retranscriber else { return }
        await perform { try await retranscriber.reveal(run, at: location) }
    }
    private func perform(duringQuiesce: Bool = false, preservingAttention: Bool = false,
                         _ body: @escaping @MainActor () async throws -> Void) async {
        guard !busy, !quiescing || duringQuiesce else { return }
        busy = true
        if !preservingAttention { message = nil; attention = false }
        publishWork()
        let task = Task { @MainActor in
            do { try await body() }
            catch where self.diarizing && error is CancellationError {
                self.message = "화자 분석을 취소했습니다. 원문과 이전 분석은 유지됩니다."
                self.attention = false
            }
            catch where self.retranscribing && (error is CancellationError || (error as? STTEngineError)?.code == .cancelled || (error as? AudioFinalizationCode) == .cancelled) {
                self.message = "재전사를 취소했습니다. 원문과 이미 저장된 결과는 유지됩니다."
                self.attention = false
            }
            catch {
                let invalidation = self.authority?.admit()
                self.attention = true
                let issue = UserIssues.error(error)
                self.message = issue.message + " (\(SessionDetailDiagnostics.code(error)))"
                if (error as? TranscriptFailure)?.code == .editConflict, self.retranscribing || self.selectedRunID != nil {
                    self.message = "재전사 이후 원문 또는 오디오가 변경되어 적용하지 않았습니다. 현재 내용을 확인하고 다시 재전사하세요. (editConflict)"
                }
                if self.retranscribing, let location = self.location {
                    self.document = try? await self.store.load(location)
                    try? await self.readRuns(location)
                    if let current = self.currentRun, current.state == .complete {
                        let applied = self.document?.transcript?.replacements?.contains { $0.runID == current.id } == true
                        self.selectedRunID = applied ? nil : current.id
                        if applied {
                            self.message = "원문 적용과 이전 원문 보관은 완료했지만 후속 문서 저장에 실패했습니다. ‘문서 다시 생성’으로 재시도하세요. (\(SessionDetailDiagnostics.code(error)))"
                        }
                    }
                }
                self.diagnostics.issue(issue, source: .sessionDetail, sessionID: self.item?.sessionID)
                if let invalidation { self.authority?.release(invalidation) }
            }
            self.busy = false; self.operation = nil; self.publishWork()
        }
        operation = task
        await task.value
    }
    func quiesce() async {
        guard currentWork().active else { return }
        quiescing = true; publishWork()
        cancelRetranscription(); cancelDiarization()
        await operation?.value
        if hasTextDraft { await save(duringQuiesce: true) }
        await player.close(); playback = .init()
        quiescing = false; publishWork()
    }
    func currentWork() -> LifecycleAuxiliarySnapshot {
        .init(active: busy || quiescing || hasTextDraft || [.loading, .paused, .playing].contains(playback.phase),
              requiresAttention: hasTextDraft || attention)
    }
    func workSnapshots() -> AsyncStream<LifecycleAuxiliarySnapshot> {
        let id = UUID(); let pair = AsyncStream<LifecycleAuxiliarySnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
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

private struct UnavailableSessionDetailStore: SessionDetailStoring {
    func load(_ location: SessionLocation) async throws -> SessionDetailDocument { throw SessionDetailFailure.unavailable }
    func updateText(_ location: SessionLocation, segment: TranscriptSegmentID, expected: String, text: String) async throws { throw SessionDetailFailure.unavailable }
    func updateTitle(_ location: SessionLocation, expected: String, title: String) async throws { throw SessionDetailFailure.unavailable }
    func regenerate(_ location: SessionLocation) async throws { throw SessionDetailFailure.unavailable }
    func reveal(_ file: SessionDetailFile, at location: SessionLocation) async throws { throw SessionDetailFailure.unavailable }
    func trash(_ location: SessionLocation) async throws -> SessionTrashResult { throw SessionDetailFailure.unavailable }
}
@MainActor private final class UnavailableSessionPlayback: SessionPlaybackControlling {
    func snapshots() -> AsyncStream<SessionPlaybackSnapshot> { AsyncStream { $0.yield(.init()); $0.finish() } }
    func open(_ location: SessionLocation) async throws { throw SessionDetailFailure.unavailable }
    func play() async throws { throw SessionDetailFailure.unavailable }
    func pause() {}
    func seek(to milliseconds: Int64) async throws { throw SessionDetailFailure.unavailable }
    func close() async {}
}
