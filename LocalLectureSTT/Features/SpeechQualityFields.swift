import SwiftUI

struct SpeechQualityFields: View {
    @Binding var vocabulary: String
    @Binding var strategy: SpeechDecodingStrategy
    var body: some View {
        Picker("인식 설정", selection: $strategy) {
            Text("기본").tag(SpeechDecodingStrategy.standard)
            Text("정확도 우선 (더 느릴 수 있음)").tag(SpeechDecodingStrategy.accuracy)
        }
        TextField("용어 힌트 — 예: 고유값, eigenvalue, 선형대수", text: $vocabulary)
        Text("핵심 용어 몇 개를 입력하세요. 힌트와 정확도 우선 설정의 효과는 강의마다 다를 수 있습니다.")
            .font(.caption).foregroundStyle(.secondary)
        if (try? SpeechQualityPreferences(strategy: strategy, vocabulary: vocabulary)) == nil {
            Text("용어 힌트가 너무 길거나 사용할 수 없는 문자가 있습니다. 핵심 용어만 짧게 입력하세요.")
                .font(.caption).foregroundStyle(.orange)
        }
    }
}
