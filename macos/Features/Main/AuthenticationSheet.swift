import SwiftUI

@MainActor
struct AuthenticationSheet: View {
    let prompt: AuthenticationPrompt
    let onSubmit: (_ answer: String, _ skip: Bool) -> Void
    let onCancel: () -> Void

    @State private var answer = ""
    @State private var skipFuturePrompts = false
    @FocusState private var answerFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(Color(nsColor: .systemBlue))
                Text("需要额外验证")
                    .font(.headline)
            }

            Text(prompt.title)
                .fixedSize(horizontal: false, vertical: true)

            SecureField("验证码或密码", text: $answer)
                .textFieldStyle(.roundedBorder)
                .focused($answerFocused)
                .onSubmit(submitAnswer)

            if prompt.allowsSkipping {
                Toggle("提交后跳过后续验证", isOn: $skipFuturePrompts)
                    .toggleStyle(.checkbox)
            }

            HStack(spacing: 10) {
                Spacer()
                Button("取消", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("提交", action: submitAnswer)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            answerFocused = true
        }
    }

    private func submitAnswer() {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSubmit(trimmed, prompt.allowsSkipping && skipFuturePrompts)
    }
}
