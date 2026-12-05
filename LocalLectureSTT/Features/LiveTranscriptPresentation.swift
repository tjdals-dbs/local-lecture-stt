import Combine
import Foundation

/// LiveSTTCoordinator only appends durable finals within a session. The UI consumes
/// that suffix once; meter/partial updates never compare or republish the history.
@MainActor
final class LiveTranscriptPresentation: ObservableObject {
    static let pageSize = 64
    @Published private(set) var pages: [TranscriptPage] = []
    let partial = PartialTranscriptPresentation()
    let notices = SpeechNoticePresentation()
    let contentChanges = PassthroughSubject<ContentChange, Never>()
    enum ContentChange { case reset, appended }
    private(set) var sessionID: SessionID?
    private(set) var finalCount = 0

    func update(sessionID: SessionID?, speech: LiveSTTSnapshot) {
        let reset = self.sessionID != sessionID || speech.finals.count < finalCount
        if reset {
            self.sessionID = sessionID
            pages = []
            finalCount = 0
        }
        let appended = speech.finals.count > finalCount
        while finalCount < speech.finals.count {
            let page: TranscriptPage
            if let last = pages.last, last.segments.count < Self.pageSize { page = last }
            else {
                page = TranscriptPage()
                pages.append(page)
            }
            let end = min(speech.finals.count, finalCount + Self.pageSize - page.segments.count)
            page.append(contentsOf: speech.finals[finalCount..<end])
            finalCount = end
        }
        let changedPartial = partial.update(speech.partial)
        notices.update(speech)
        if reset { contentChanges.send(.reset) }
        else if appended || changedPartial { contentChanges.send(.appended) }
    }
}

@MainActor
final class TranscriptPage: ObservableObject, Identifiable {
    let id = UUID()
    @Published private(set) var segments: [TranscriptSegment] = []
    fileprivate func append(contentsOf segments: ArraySlice<TranscriptSegment>) {
        self.segments.append(contentsOf: segments)
    }
}

@MainActor
final class PartialTranscriptPresentation: ObservableObject {
    @Published private(set) var text: String?
    @discardableResult fileprivate func update(_ value: String?) -> Bool {
        let value = value?.isEmpty == true ? nil : value
        guard text != value else { return false }
        text = value
        return true
    }
}

struct SpeechNoticeState: Equatable {
    var phase: LiveSTTPhase = .idle
    var failure: STTErrorCode?
    var storageWarning: String?
    var degraded = false
    var pendingFinals = 0
    var inputDiscontinuities = 0
    var recovery: SpeechRecoverySummary?
    var automaticRestarts = 0
}

struct SpeechStatusSummary: Equatable {
    let title: String
    let detail: String
    let needsAttention: Bool
    init(_ state: SpeechNoticeState) {
        needsAttention = state.phase == .failed || state.failure != nil || state.storageWarning != nil || state.degraded ||
            state.inputDiscontinuities > 0 || (state.recovery?.unresolved ?? 0) > 0
        if state.storageWarning != nil { title = UserIssue(code: .transcriptStorage).title }
        else if let failure = state.failure { title = UserIssues.speech(failure).title }
        else if state.phase == .recovering { title = "실시간 전사 자동 재개 중" }
        else if (state.recovery?.unresolved ?? 0) > 0 { title = "복구되지 않은 전사 구간이 있습니다" }
        else if state.degraded { title = "실시간 전사가 지연되고 있습니다" }
        else if state.inputDiscontinuities > 0 { title = "일부 전사 입력이 누락되었습니다" }
        else {
            switch state.phase {
            case .finishing: title = "남은 발화를 전사하는 중"
            case .finished: title = "실시간 전사 처리 완료"
            case .cancelled: title = "실시간 전사 처리 중단"
            case .failed: title = "실시간 전사가 중단되었습니다"
            default: title = "음성을 인식하고 있습니다"
            }
        }
        if let recovery = state.recovery, recovery.pending + recovery.unresolved > 0 {
            detail = "복구 대기 \(recovery.pending)구간 · 미복구 \(recovery.unresolved)구간 · 상태 자세히에서 확인"
        } else if state.storageWarning != nil {
            detail = "전사 저장 상태를 확인하세요 · 원인과 조치는 상태 자세히"
        } else if state.failure != nil || state.inputDiscontinuities > 0 {
            detail = "오디오 저장과 별도로 처리됩니다 · 원인과 조치는 상태 자세히"
        } else if state.degraded {
            detail = "대기 \(state.pendingFinals)구간 · 오디오 저장은 계속됩니다"
        } else if state.phase == .recovering {
            detail = "녹음은 계속됩니다 · 누락 구간은 종료 후 복구합니다"
        } else if let recovery = state.recovery, recovery.recovered > 0 {
            detail = "누락 구간 복구 완료 · 완성된 전사는 세션 상세에서 확인하세요"
        } else {
            detail = "확정된 전사는 유지되며 임시 문장은 바뀔 수 있습니다"
        }
    }
}

@MainActor
final class SpeechNoticePresentation: ObservableObject {
    @Published private(set) var state = SpeechNoticeState()
    fileprivate func update(_ speech: LiveSTTSnapshot) {
        let next = SpeechNoticeState(phase: speech.phase, failure: speech.failure,
            storageWarning: speech.storageWarning, degraded: speech.degraded,
            pendingFinals: speech.pendingFinals, inputDiscontinuities: speech.inputDiscontinuities,
            recovery: speech.recovery, automaticRestarts: speech.automaticRestarts)
        if state != next { state = next }
    }
}

/// Layout growth is never interpreted as user intent. Only a user scroll ending
/// at the bottom, or the explicit Latest button, re-enables following.
struct TranscriptScrollFollowing: Equatable {
    private(set) var followsLatest = true
    private(set) var userScrolling = false
    var shouldScroll: Bool { followsLatest && !userScrolling }
    mutating func userBeganScrolling() { userScrolling = true; followsLatest = false }
    mutating func userEndedScrolling(atBottom: Bool) { userScrolling = false; followsLatest = atBottom }
    mutating func showLatest() { followsLatest = true; userScrolling = false }
    mutating func reset() { self = Self() }
}
