import SwiftUI

struct SessionDetailView: View {
    @ObservedObject var model: SessionDetailViewModel
    @State private var seekValue: Double = 0
    @State private var seeking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let item = model.item {
                HStack {
                    Text(model.document?.metadata?.title ?? item.title).font(.title2.bold()).lineLimit(2)
                    Spacer()
                    Button("제목 변경") { model.rename() }.disabled(!model.canEdit)
                    Button("휴지통으로 이동", role: .destructive) { model.requestDeletion() }
                        .disabled(model.busy || model.hasDraft).accessibilityIdentifier("session-trash")
                }
                HStack {
                    Text(item.createdAt.value, format: .dateTime.year().month().day().hour().minute())
                    Text(SessionListRow.status(model.document?.metadata?.status ?? item.displayStatus))
                    Spacer()
                    Button("다시 읽기") { Task { await model.refresh() } }.disabled(model.busy || model.hasDraft)
                }.font(.caption).foregroundStyle(.secondary)
                if model.document?.availableFiles.contains(.audio) == true { audioControls }
                if let bookmarks = model.bookmarks {
                    BookmarkControls(model: bookmarks, canAdd: model.canAddBookmark,
                        add: { await model.addBookmark() }, durationMs: model.document?.metadata?.activeDurationMs.rawValue,
                        play: { await model.playBookmark($0) }, allowsChanges: model.canManageBookmarks)
                }
                if let recovery = model.document?.speechRecovery {
                    if model.document?.transcript?.replacements != nil {
                        Text("아래는 녹음 당시 누락 기록입니다. 이후 재전사 적용 이력과 별도로 보존합니다.").font(.caption)
                    }
                    SpeechRecoveryRangesView(recovery: recovery)
                    if recovery.pending > 0 {
                        Text("오디오 저장 완료 · 전사 \(recovery.pending)구간 복구 대기/진행 중 · 편집 잠금")
                            .foregroundStyle(.orange).accessibilityIdentifier("session-speech-pending")
                    } else if recovery.unresolved > 0 {
                        Text("오디오 저장 완료 · 전사 \(recovery.unresolved)구간 미복구")
                            .foregroundStyle(.orange).accessibilityIdentifier("session-speech-incomplete")
                    } else if recovery.recovered > 0 {
                        Text("누락 전사 \(recovery.recovered)구간 복구 완료").foregroundStyle(.secondary)
                    }
                }
                HStack {
                    ForEach(SessionDetailFile.allCases, id: \.self) { file in
                        Button("\(file.rawValue) 위치") { Task { await model.reveal(file) } }
                            .disabled(model.busy || model.document?.availableFiles.contains(file) != true)
                    }
                    Button("문서 다시 생성") { Task { await model.regenerate() } }.disabled(!model.canEdit)
                }.font(.caption)
                retranscriptionControls
                SpeakerAnalysisView(model: model)
                if model.hasTextDraft { editor }
                if let document = model.document {
                    if !document.editable {
                        Text("마무리 완료와 파일 상태를 확인한 뒤 텍스트를 수정할 수 있습니다.").font(.caption).foregroundStyle(.secondary)
                    }
                    if !document.issues.isEmpty {
                        DisclosureGroup("누락되거나 확인이 필요한 파일 \(document.issues.count)개") {
                            ForEach(Array(document.issues.enumerated()), id: \.offset) { _, issue in
                                Text("\(issue.artifact): \(issue.code)").font(.caption)
                                IssueNoticeView(issue: UserIssues.artifact(issue))
                            }
                        }.foregroundStyle(.orange)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(model.displayedSegments, id: \.id) { segment in
                                HStack(alignment: .top, spacing: 12) {
                                    if model.selectedRunID == nil && model.selectedBackupID == nil {
                                        Toggle("재전사 구간 선택", isOn: Binding(get: { model.selectedSegments.contains(segment.id) },
                                            set: { _ in model.toggleSegment(segment) }))
                                            .labelsHidden().toggleStyle(.checkbox).disabled(!model.canEdit)
                                            .accessibilityLabel("\(TranscriptRenderer.timestamp(segment.startMs)) 구간 선택")
                                    }
                                    Button(TranscriptRenderer.timestamp(segment.startMs)) {
                                        Task { await model.seek(segment.startMs.rawValue) }
                                    }.monospacedDigit().buttonStyle(.link)
                                        .disabled(model.busy || !document.availableFiles.contains(.audio))
                                        .accessibilityLabel("\(TranscriptRenderer.timestamp(segment.startMs))로 이동")
                                    if model.showsSpeakers { SegmentSpeakerMenu(model: model, segment: segment) }
                                    Text(segment.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                    Button { model.edit(segment) } label: { Image(systemName: "pencil") }
                                        .disabled(!model.canEdit).accessibilityLabel("이 구간 텍스트 수정")
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.accessibilityIdentifier("session-transcript")
                }
            } else {
                Text("세션을 선택하세요.").font(.title2)
            }
            if model.busy { ProgressView("처리 중…") }
            if let message = model.message { Text(message).font(.callout).textSelection(.enabled) }
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert("세션을 휴지통으로 이동할까요?", isPresented: Binding(get: { model.deletion != nil }, set: { if !$0 { model.deletion = nil } }), presenting: model.deletion) { location in
            Button("취소", role: .cancel) { model.deletion = nil }
            Button("휴지통으로 이동", role: .destructive) { Task { await model.confirmDeletion(location) } }
        } message: { _ in Text("이 세션의 오디오와 전사 파일을 함께 이동합니다. Finder 휴지통에서 복구할 수 있습니다.") }
        .onDisappear { Task { await model.stopPlayback() } }
        .accessibilityIdentifier("session-detail")
    }
    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.editingTitle ? "제목 수정" : "텍스트 수정 · 타임스탬프와 원문은 유지됩니다").font(.headline)
            TextEditor(text: $model.draft).frame(height: 100).disabled(model.busy)
                .accessibilityIdentifier("session-text-editor")
            HStack {
                Button("저장") { Task { await model.save() } }.disabled(model.busy)
                Button("취소") { Task { await model.cancelEdit() } }.disabled(model.busy)
                Text("앱 종료·잠자기 전에도 저장을 시도합니다.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private enum Version: Hashable { case current, run(UUID), backup(UUID) }

    private var retranscriptionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.runs.isEmpty || !model.backups.isEmpty {
                Picker("전사 버전", selection: Binding(get: {
                    if let id = model.selectedBackupID { return Version.backup(id) }
                    if let id = model.selectedRunID { return Version.run(id) }
                    return Version.current
                }, set: { value in
                    model.selectedRunID = nil; model.selectedBackupID = nil
                    switch value {
                    case .current: break
                    case .run(let id): model.selectedRunID = id
                    case .backup(let id): model.selectedBackupID = id
                    }
                })) {
                    Text("현재 원문 (수동 수정 포함)").tag(Version.current)
                    ForEach(model.runs) { run in
                        Text("\(run.createdAt.formatted(date: .numeric, time: .shortened)) · \(run.session.model.model.id.rawValue) · \(run.state == .complete ? "완료" : "부분 결과")")
                            .tag(Version.run(run.id))
                    }
                    ForEach(model.backups) { backup in
                        Text("보관한 원문 · \(backup.document.replacements?.count ?? 0)회 적용 후")
                            .tag(Version.backup(backup.id))
                    }
                }.disabled(model.busy || model.hasDraft)
                if model.selectedBackup != nil { Text("적용 전 원문 보관본 · 읽기 전용").font(.caption) }
                if let run = model.selectedRun {
                    Text("\(run.selection == nil ? "전체" : "부분") 재전사 · 결과 보관본 · \(run.modelSettings.decodingStrategy) · 처리 \(run.processedMs / 1000)/\(run.totalMs / 1000)초")
                        .font(.caption).foregroundStyle(.secondary)
                    if let selection = run.selection {
                        Text("적용 범위: \(SessionDetailViewModel.rangeLabel(selection.effective)) · 문장 경계까지 확장됨").font(.caption)
                    }
                    HStack {
                        Button("이 결과를 원문에 적용") { Task { await model.applyRetranscription() } }.disabled(!model.canApply)
                        Button("적용하지 않고 원문 보기") { model.selectedRunID = nil; model.selectedBackupID = nil }.disabled(model.busy)
                    }
                    Text("적용하면 위 범위의 기존 문장을 교체하고 이전 원문을 보관합니다. 선택하지 않으면 현재 원문은 유지됩니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    if run.state != .complete {
                        Text(run.state == .cancelled ? "취소된 부분 결과입니다." : "완료되지 않은 결과입니다. 다시 실행하면 새 버전을 처음부터 만듭니다.")
                            .font(.caption).foregroundStyle(.secondary)
                        if let failure = run.failure, run.state == .failed {
                            Text("재전사 오류: \(failure)").font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Button("재전사 결과 위치") { Task { await model.revealRetranscription() } }.disabled(model.busy)
                }
            }
            if !model.unreadableRuns.isEmpty {
                Text("읽을 수 없는 재전사 파일 \(model.unreadableRuns.count)개를 보존했습니다.").foregroundStyle(.orange)
            }
            if model.retranscribing {
                ProgressView(value: Double(model.currentRun?.processedMs ?? 0), total: Double(max(1, model.currentRun?.totalMs ?? 1)))
                Text("재전사 중 · 성공 전 원문 유지").font(.caption)
                Button("재전사 취소") { model.cancelRetranscription() }
            } else if let models = model.models {
                DisclosureGroup("전체 / 부분 재전사") {
                    Picker("재전사 입력", selection: $model.retranscriptionSource) {
                        ForEach(model.audioSources) { Text($0.label).tag($0) }
                    }
                    ModelSelectionView(models: models)
                    Picker("재전사 언어", selection: $model.retranscriptionLanguage) {
                        Text("한국어").tag(LanguageMode.korean)
                        Text("영어").tag(LanguageMode.english)
                        Text("자동").tag(LanguageMode.automatic)
                    }
                    SpeechQualityFields(vocabulary: $model.vocabulary, strategy: $model.decodingStrategy)
                    Toggle("부분 재전사", isOn: $model.partialRetranscription)
                    if model.partialRetranscription {
                        HStack {
                            TextField("시작 (초 또는 시:분:초)", text: $model.rangeStart)
                            TextField("종료 (초 또는 시:분:초)", text: $model.rangeEnd)
                        }
                        if let selection = model.requestedSelection {
                            Text("실제 처리·적용 범위: \(SessionDetailViewModel.rangeLabel(selection.effective)) · 기존 \(selection.segmentIDs.count)구간")
                                .font(.caption).accessibilityIdentifier("retranscription-effective-range")
                        } else { Text("0 이상, 시작 < 종료 ≤ 녹음 길이로 입력하세요.").foregroundStyle(.orange) }
                        Text("목록의 구간을 여러 개 선택하거나 시간을 입력하세요. 선택 사이의 문장과 경계에 걸친 문장도 포함합니다.").font(.caption)
                    }
                    Text(model.partialRetranscription ? "부분 결과를 먼저 확인하고 원문에 반영할지 선택합니다." : "성공하면 원문 전체를 자동 교체합니다. 기존 원문과 수동 수정은 보관본으로 남깁니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button(model.partialRetranscription ? "부분 재전사 시작" : "전체 재전사 시작") { Task { await model.startRetranscription() } }.disabled(!model.canRetranscribe)
                }.disabled(model.busy || model.hasDraft)
            }
        }
    }

    private var audioControls: some View {
        VStack(spacing: 6) {
            if model.audioSources.count > 1 {
                Picker("재생 입력", selection: Binding(get: { model.playbackSource }, set: { source in Task { await model.selectPlaybackSource(source) } })) {
                    ForEach(model.audioSources) { Text($0.label).tag($0) }
                }.disabled(model.busy)
            }
            if let tracks = model.document?.audioTracks, !tracks.gaps.isEmpty {
                DisclosureGroup("입력 누락 \(tracks.gaps.count)구간 · 무음으로 시간 보존") {
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(Array(tracks.gaps.enumerated()), id: \.offset) { _, gap in
                                Text("\(gap.source.label): \(SessionListRow.duration(gap.startFrame / 48))–\(SessionListRow.duration(gap.endFrame / 48))")
                            }
                        }
                    }.frame(maxHeight: 120)
                }
            }
            HStack {
                Button(model.playback.phase == .playing ? "일시정지" : "재생") { Task { await model.togglePlayback() } }
                    .disabled(model.busy).accessibilityIdentifier("session-audio-play")
                Button("정지") { Task { await model.stopPlayback() } }.disabled(model.busy || model.playback.phase == .idle)
                Text("\(SessionListRow.duration(model.playback.positionMilliseconds)) / \(SessionListRow.duration(model.playback.durationMilliseconds))").monospacedDigit()
                Spacer()
            }
            Slider(value: $seekValue, in: 0...Double(max(1, model.playback.durationMilliseconds)), onEditingChanged: { active in
                seeking = active
                if !active { Task { await model.seek(Int64(seekValue)) } }
            }).disabled(model.busy || model.playback.durationMilliseconds == 0)
                .accessibilityLabel("오디오 재생 위치")
        }
        .onReceive(model.$playback) { value in if !seeking { seekValue = Double(value.positionMilliseconds) } }
    }
}
