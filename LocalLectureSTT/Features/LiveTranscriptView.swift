import SwiftUI

/// Identity equality isolates this subtree from the parent's meter/time snapshots.
struct LiveTranscriptView: View, Equatable {
    let presentation: LiveTranscriptPresentation
    @State private var following = TranscriptScrollFollowing()
    private static let bottomID = "transcript-bottom"

    nonisolated private let identity: ObjectIdentifier
    init(presentation: LiveTranscriptPresentation) {
        self.presentation = presentation
        identity = ObjectIdentifier(presentation)
    }
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("실시간 전사").font(.headline)
                    Text("읽기 전용").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("최신 내용으로") {
                        following.showLatest()
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                    }.disabled(following.followsLatest && !following.userScrolling)
                        .accessibilityIdentifier("transcript-follow-latest")
                }
                SpeechStatusBar(presentation: presentation.notices).equatable()
                ScrollView {
                    // Pages retain independent observation, but their real heights
                    // must participate in scrolling. Lazy page estimates can leave
                    // the bottom viewport blank after partial/final replacements.
                    VStack(alignment: .leading, spacing: 12) {
                        TranscriptPagesView(presentation: presentation).equatable()
                        PartialTranscriptView(presentation: presentation.partial).equatable()
                        Color.clear.frame(height: 1).id(Self.bottomID)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
                }
                // Follow measured size changes, rather than repeatedly jumping to
                // an estimated lazy-page position before its new layout is ready.
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(following.shouldScroll ? .bottom : nil, for: .sizeChanges)
                .defaultScrollAnchor(.top, for: .alignment)
                .accessibilityIdentifier("transcript-scroll")
                .onScrollPhaseChange { _, phase, context in
                    switch phase {
                    case .tracking, .interacting, .decelerating, .animating:
                        // Our explicit Latest jump is unanimated. Animated keyboard /
                        // accessibility scrolling is user intent as well.
                        following.userBeganScrolling()
                    case .idle where following.userScrolling:
                        let geometry = context.geometry
                        following.userEndedScrolling(atBottom:
                            geometry.visibleRect.maxY >= geometry.contentSize.height - 24)
                    default: break
                    }
                }
            }
            .onReceive(presentation.contentChanges) { change in
                if case .reset = change { following.reset() }
            }
            .frame(minHeight: 120, maxHeight: .infinity)
            .accessibilityIdentifier("live-transcript")
        }
    }
}

private struct TranscriptPagesView: View, Equatable {
    @ObservedObject var presentation: LiveTranscriptPresentation
    nonisolated private let identity: ObjectIdentifier
    init(presentation: LiveTranscriptPresentation) {
        self.presentation = presentation
        identity = ObjectIdentifier(presentation)
    }
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
    var body: some View {
        ForEach(presentation.pages) { page in TranscriptPageView(page: page).equatable() }
    }
}

private struct TranscriptPageView: View, Equatable {
    @ObservedObject var page: TranscriptPage
    nonisolated private let identity: ObjectIdentifier
    init(page: TranscriptPage) {
        self.page = page
        identity = ObjectIdentifier(page)
    }
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
    var body: some View {
        // Only the bounded final page publishes appended content changes.
        VStack(alignment: .leading, spacing: 12) {
            ForEach(page.segments, id: \.id) { segment in TranscriptSegmentRow(segment: segment).equatable() }
        }
    }
}

private struct TranscriptSegmentRow: View, Equatable {
    nonisolated let segment: TranscriptSegment
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.segment == rhs.segment }
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading) {
                Text(RecordingSessionViewModel.formatElapsed(UInt64(segment.startMs.rawValue)))
                    .monospacedDigit()
                Text("확정").font(.caption2)
            }.font(.caption).foregroundStyle(.secondary)
            Text(segment.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("transcript-final-\(segment.id.rawValue)")
    }
}

private struct PartialTranscriptView: View, Equatable {
    @ObservedObject var presentation: PartialTranscriptPresentation
    nonisolated private let identity: ObjectIdentifier
    init(presentation: PartialTranscriptPresentation) {
        self.presentation = presentation
        identity = ObjectIdentifier(presentation)
    }
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
    var body: some View {
        if let text = presentation.text {
            VStack(alignment: .leading, spacing: 4) {
                Text("임시 · 인식 중인 내용은 바뀔 수 있습니다").font(.caption)
                Text(text).italic().textSelection(.enabled)
            }
            .foregroundStyle(.secondary).padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("transcript-partial")
        }
    }
}

/// A reserved status row keeps warning/recovery transitions out of transcript layout.
/// The full cause/action and all ranges remain available without resizing the viewport.
private struct SpeechStatusBar: View, Equatable {
    @ObservedObject var presentation: SpeechNoticePresentation
    @State private var showingDetails = false
    nonisolated private let identity: ObjectIdentifier
    init(presentation: SpeechNoticePresentation) {
        self.presentation = presentation
        identity = ObjectIdentifier(presentation)
    }
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
    var body: some View {
        let summary = SpeechStatusSummary(presentation.state)
        HStack(spacing: 8) {
            Image(systemName: summary.needsAttention ? "exclamationmark.triangle" : "waveform")
                .foregroundStyle(summary.needsAttention ? Color.orange : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.title).font(.caption.weight(.medium)).lineLimit(1)
                Text(summary.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button("상태 자세히") { showingDetails = true }
                .font(.caption).accessibilityIdentifier("transcript-status-details")
                .popover(isPresented: $showingDetails) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(summary.title).font(.headline)
                            Text(summary.detail)
                            SpeechNoticesView(presentation: presentation).equatable()
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    }.frame(width: 380, height: 320)
                }
        }
        .padding(.horizontal, 8)
        .frame(height: 48)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .help(summary.title + "\n" + summary.detail)
        .accessibilityIdentifier("transcript-status")
    }
}

private struct SpeechNoticesView: View, Equatable {
    @ObservedObject var presentation: SpeechNoticePresentation
    nonisolated private let identity: ObjectIdentifier
    init(presentation: SpeechNoticePresentation) {
        self.presentation = presentation
        identity = ObjectIdentifier(presentation)
    }
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
    var body: some View {
        let state = presentation.state
        VStack(alignment: .leading, spacing: 4) {
            if state.phase == .finishing { ProgressView("남은 발화를 전사하는 중…") }
            if state.phase == .recovering {
                ProgressView("전사 복구 중 · 녹음은 계속됩니다")
                    .accessibilityIdentifier("transcript-recovering")
            }
            if let recovery = state.recovery, recovery.pending > 0 {
                Text("미처리 전사 \(recovery.pending)구간 · 누락분은 녹음 종료 후 복구합니다")
                    .foregroundStyle(.orange).accessibilityIdentifier("transcript-recovery-pending")
            }
            if let recovery = state.recovery {
                SpeechRecoveryRangesView(recovery: recovery)
                if recovery.pending == 0, recovery.unresolved == 0, recovery.recovered > 0 {
                    Text("누락 구간 복구 완료 · 완성된 전사는 세션 상세에서 확인하세요")
                }
            }
            if let code = state.failure {
                IssueNoticeView(issue: UserIssues.speech(code)).accessibilityIdentifier("transcript-failure")
            }
            if state.storageWarning != nil {
                IssueNoticeView(issue: .init(code: .transcriptStorage))
            }
            if state.degraded {
                IssueNoticeView(issue: .init(code: .speechDelayed))
                Text("대기 \(state.pendingFinals)구간").foregroundStyle(.secondary)
            }
            if state.inputDiscontinuities > 0 {
                Text("일부 전사 입력이 누락되었습니다. 녹음 파일은 별도로 저장됩니다.").foregroundStyle(.orange)
            }
        }.font(.caption).fixedSize(horizontal: false, vertical: true)
    }
}

struct SpeechRecoveryRangesView: View {
    let recovery: SpeechRecoverySummary
    var body: some View {
        let pending = recovery.pendingRanges ?? []
        let unresolved = recovery.unresolvedRanges ?? []
        if !pending.isEmpty || !unresolved.isEmpty {
            DisclosureGroup("미처리 구간 시간 보기") {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(pending.enumerated()), id: \.offset) { _, range in
                            Text("복구 대기 · \(label(range))")
                        }
                        ForEach(Array(unresolved.enumerated()), id: \.offset) { _, range in
                            Text("미복구 · \(label(range))").foregroundStyle(.orange)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 160)
            }.accessibilityIdentifier("speech-recovery-ranges")
        }
    }
    private func label(_ range: SpeechRecoveryRange) -> String {
        func clock(_ value: Int64) -> String { String(format: "%02lld:%02lld:%02lld.%03lld", value / 3_600_000, value / 60_000 % 60, value / 1_000 % 60, value % 1_000) }
        return "\(clock(range.start))–\(clock(range.end))"
    }
}
