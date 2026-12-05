import SwiftUI

struct SpeakerAnalysisView: View {
    @ObservedObject var model: SessionDetailViewModel
    @State private var renaming: SessionSpeaker?
    @State private var name = ""
    var body: some View {
        DisclosureGroup("화자 분리") {
            VStack(alignment: .leading, spacing: 8) {
                Text("녹음 종료 후 수동 분석 · 음성을 분리된 파일로 추출하지 않습니다. 원문은 유지됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
                if let source = model.speakerRecordingSource, model.document?.audioTracks != nil {
                    Text("분석 입력: \(source.label). 다른 입력으로 재전사한 문장의 화자는 ‘미확인’으로 표시합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.speakerRecordingSource == nil {
                    Text("녹음 입력 정보를 확인할 수 없어 문장의 화자를 ‘미확인’으로 표시합니다. 기존 화자 분석은 보존됩니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.diarizing {
                    ProgressView("화자 분석 중… 취소 시 진행 중인 엔진 작업을 정리합니다.")
                    Button("화자 분석 취소") { model.cancelDiarization() }
                } else {
                    if let models = model.models, !models.speakerChoices.isEmpty {
                        Picker("화자 모델", selection: Binding(get: { model.speakerModel?.key }, set: { model.selectedSpeakerModelKey = $0 })) {
                            ForEach(models.speakerChoices, id: \.key) { value in
                                Text(value.variant).tag(Optional(value.key))
                            }
                        }.disabled(model.busy || model.hasDraft)
                    } else {
                        Text("모델 관리에서 community-1-offline 화자 모델을 다운로드하거나 가져오세요.").font(.caption)
                    }
                    Button("화자 분석 시작 / 새로 분석") { Task { await model.startDiarization() } }.disabled(!model.canDiarize)
                }
                let completed = model.speakerHistory.analyses.filter { $0.state == .complete }
                if !completed.isEmpty {
                    Picker("화자 분석 결과", selection: $model.selectedSpeakerAnalysisID) {
                        ForEach(completed) { value in
                            Text("\(value.createdAt.formatted(date: .numeric, time: .shortened)) · \(value.speakers.count)명")
                                .tag(Optional(value.id))
                        }
                    }.disabled(model.busy || model.hasDraft)
                    Text("화자 이름은 각 분석 안에서만 유지됩니다. 다시 분석하면 새 결과를 만들며 이전 결과도 선택할 수 있습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let analysis = model.speakerAnalysis {
                        ForEach(analysis.speakers) { speaker in
                            HStack {
                                Text("\(speaker.id) · \(speaker.name)")
                                Button("이름 변경") { renaming = speaker; name = speaker.name }.disabled(!model.canEdit)
                            }
                        }
                    }
                    if !model.showsSpeakers { Text("화자 표시는 현재 원문에서 확인할 수 있습니다.").font(.caption) }
                    Text("여러 화자가 걸친 문장은 ‘여러 화자’, 충분한 음성이 없는 문장은 ‘미확인’으로 표시합니다. 문장 옆 메뉴에서 수정하세요.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.speakerHistory.analyses.contains(where: { $0.state != .complete }) {
                    Text("미완료·실패·취소된 분석은 보존했습니다. 다시 실행하면 처음부터 새 결과를 만듭니다.").font(.caption)
                }
                if !model.speakerHistory.unreadable.isEmpty {
                    Text("손상되었거나 오디오가 일치하지 않는 화자 파일 \(model.speakerHistory.unreadable.count)개를 보존했습니다.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .alert("화자 이름 변경", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("화자 이름", text: $name)
            Button("저장") {
                if let speaker = renaming { Task { await model.changeSpeaker(.rename(id: speaker.id, name: name)) } }
                renaming = nil
            }.disabled(!SpeakerAnalysis.validName(name) || !model.canEdit)
            Button("취소", role: .cancel) { renaming = nil }
        } message: { Text("예: 교수님, 학생 · 이 분석의 해당 화자 표시에 함께 적용합니다.") }
    }
}

struct SegmentSpeakerMenu: View {
    @ObservedObject var model: SessionDetailViewModel
    let segment: TranscriptSegment
    var body: some View {
        Menu(model.speakerLabel(segment)) {
            Button("자동 배정 사용") { Task { await model.changeSpeaker(.automatic(segment: segment)) } }
            Button("미확인") { Task { await model.changeSpeaker(.assign(segment: segment, speakerID: nil)) } }
            ForEach(model.speakerAnalysis?.speakers ?? []) { speaker in
                Button(speaker.name) { Task { await model.changeSpeaker(.assign(segment: segment, speakerID: speaker.id)) } }
            }
        }.disabled(!model.canEdit || !model.speakerSourceMatches(segment)).frame(maxWidth: 150)
            .accessibilityLabel("\(TranscriptRenderer.timestamp(segment.startMs)) 화자: \(model.speakerLabel(segment))")
    }
}
