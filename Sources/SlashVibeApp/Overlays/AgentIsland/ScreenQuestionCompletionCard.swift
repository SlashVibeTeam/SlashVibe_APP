import SlashVibeDomain
import SwiftUI

/// A group that still needs answers after advancing past its last Screen question.
struct ScreenQuestionCompletionCard: View {
    static let size = CGSize(width: 440, height: 480)
    let question: IslandAnswerBody
    let cancel: () -> Void
    let send: @MainActor ([QuestionAnswer]) async throws -> Void
    @State private var draft: IslandQuestionDraft
    @State private var submitting = false
    @State private var errorText: String?

    init(question: IslandAnswerBody, confirmed: [QuestionAnswer], cancel: @escaping () -> Void,
         send: @escaping @MainActor ([QuestionAnswer]) async throws -> Void) {
        self.question = question
        self.cancel = cancel
        self.send = send
        _draft = State(initialValue: IslandQuestionDraft(confirmed: confirmed))
    }

    var body: some View {
        let questions = question.request.prompt.questions
        let answers = draft.answers(for: question.request, excluding: Set(question.answeredQuestions.keys))
        let filled = questions.filter { question.answeredQuestions[$0.id] != nil || draft.answer(for: $0) != nil }.count
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack {
                IslandSectionLabel(title: AppCopy.islandQuestion)
                Text(AppCopy.islandAnswered(filled, questions.count))
                    .font(Typography.caption())
                    .foregroundStyle(Theme.Colors.textMuted)
                Spacer()
                Button(action: cancel) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(AppCopy.islandDone)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                        ForEach(questions, id: \.id) { item in
                            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                                Text(item.text)
                                    .font(Typography.control(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                                if let answer = question.answeredQuestions[item.id] {
                                    Text(answer).font(Typography.caption())
                                        .foregroundStyle(Theme.Colors.textMuted)
                                } else {
                                    IslandQuestionFields(question: item, draft: $draft)
                                }
                            }
                            .id(item.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onAppear {
                    if let missing = questions.first(where: {
                        question.answeredQuestions[$0.id] == nil && draft.answer(for: $0) == nil
                    }) {
                        proxy.scrollTo(missing.id, anchor: .top)
                    }
                }
            }
            HStack {
                if let errorText {
                    Text(errorText).font(Typography.caption()).foregroundStyle(Theme.Colors.error)
                }
                Spacer()
                if submitting { ProgressView().controlSize(.small) }
                SVButton(title: AppCopy.islandSend, size: .compact, variant: .primary) {
                    guard let answers, !submitting else { return }
                    submitting = true
                    errorText = nil
                    Task { @MainActor in
                        do {
                            try await send(answers)
                        } catch {
                            errorText = AgentIslandModel.writebackErrorDescription(error)
                            submitting = false
                        }
                    }
                }
                .disabled(answers == nil)
            }
        }
        .disabled(submitting)
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(Theme.Spacing.md)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Theme.Colors.cardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
    }
}
