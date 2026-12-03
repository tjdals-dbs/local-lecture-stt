import SwiftUI

/// A fixed toolbar with an explicitly opened popover, so saves and notes never
/// push the transcript or hide the recording's Stop control.
struct BookmarkControls: View {
    @ObservedObject var model: BookmarkViewModel
    let canAdd: Bool
    let add: @MainActor () async -> Void
    var durationMs: Int64? = nil
    var play: (@MainActor (SessionBookmark) async -> Void)? = nil
    var allowsChanges = true
    @State private var showing = false
    @State private var deleting: SessionBookmark?

    var body: some View {
        HStack(spacing: 8) {
            Button { Task { await add() } } label: { Label("북마크 추가", systemImage: "bookmark") }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(!canAdd || !model.canChange).accessibilityIdentifier("bookmark-add")
            Button("북마크 \(model.entries.count)개") { showing = true }
                .accessibilityIdentifier("bookmark-list")
                .popover(isPresented: $showing) { contents.frame(width: 430, height: 450) }
            Text(model.busy ? "저장·확인 중…" : model.failed ? "저장 확인 필요 · 북마크 목록에서 확인" : model.hasDraft ? "저장하지 않은 메모" : model.message ?? "⇧⌘B · 중요 표시")
                .font(.caption).foregroundStyle(model.failed ? Color.orange : Color.secondary)
                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: 32).accessibilityIdentifier("bookmark-toolbar")
    }
    private var contents: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("북마크와 메모").font(.headline)
            Text(play == nil ? "녹음 종료 후 세션 상세에서 북마크를 재생할 수 있습니다." : "선택하면 표시 시각보다 5초 앞부터 재생합니다.").font(.caption).foregroundStyle(.secondary)
            if let message = model.message { Text(message).font(.caption).foregroundStyle(model.failed ? Color.orange : Color.secondary) }
            if model.pending != nil {
                HStack {
                    Button("저장 재시도") { Task { await model.retry() } }
                    Button("대기 변경 취소") { Task { await model.discardDraft() } }
                }.disabled(model.busy || !allowsChanges)
            } else if model.failed && !model.hasDraft {
                Button("다시 읽기") { Task { await model.reload() } }.disabled(model.busy)
            }
            if model.editing != nil {
                Picker("종류", selection: $model.kind) {
                    ForEach(SessionBookmarkKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }.disabled(model.busy || model.pending != nil)
                TextEditor(text: $model.note).frame(height: 85).accessibilityLabel("북마크 메모")
                    .disabled(model.busy || model.pending != nil)
                Text("메모 \(model.note.count)/4000자").font(.caption)
                HStack {
                    Button("메모 저장") { Task { await model.save() } }.disabled(!SessionBookmark.validNote(model.note) || model.pending != nil)
                    Button("편집 취소") { Task { await model.discardDraft() } }
                }.disabled(model.busy || !allowsChanges)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if model.entries.isEmpty { Text("중요한 순간에 북마크를 추가하세요.").foregroundStyle(.secondary) }
                    ForEach(model.entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Button(RecordingSessionViewModel.formatElapsed(UInt64(entry.positionMs))) {
                                    if let play { Task { await play(entry) } }
                                }.monospacedDigit().buttonStyle(.link)
                                    .disabled(play == nil || model.blocksNavigation || durationMs.map { entry.positionMs > $0 } == true)
                                Text(entry.kind.title).font(.callout)
                                Spacer()
                                Button("편집") { model.edit(entry) }.disabled(!model.canChange || !allowsChanges)
                                Button("삭제", role: .destructive) { deleting = entry }.disabled(!model.canChange || !allowsChanges)
                            }
                            if !entry.note.isEmpty { Text(entry.note).font(.callout).textSelection(.enabled) }
                            if durationMs.map({ entry.positionMs > $0 }) == true {
                                Text("현재 복구된 오디오 범위 밖 · 북마크는 보존됩니다").font(.caption).foregroundStyle(.orange)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }.padding(16)
            .alert("북마크를 삭제할까요?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { entry in
                Button("취소", role: .cancel) { deleting = nil }
                Button("삭제", role: .destructive) { Task { await model.delete(entry) }; deleting = nil }
            } message: { _ in Text("이 북마크와 메모를 삭제합니다. 오디오와 전사는 유지됩니다.") }
    }
}
