import SlashVibeDomain
import SwiftUI

/// Shared by the expanded session card and the explicit handoff from a Screen question group.
struct IslandQuestionFields: View {
    let question: QuestionItem
    @Binding var draft: IslandQuestionDraft

    var body: some View {
        questionControls(question)
    }

    /// Single-select / multi-select options use the main window's menu rows (`SVMenuRow`: hover background, checkmark when selected),
    /// placed in a list block on the `nightControl` background.
    @ViewBuilder
    private func questionControls(_ question: QuestionItem) -> some View {
        switch question.answerMode {
        case .freeText:
            Self.islandTextField(AppCopy.islandAnswerPlaceholder, text: freeTextBinding(question.id))
        case .singleChoice(let options):
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                optionList(options.map { option in
                    SVMenuItem(
                        title: option.label,
                        isSelected: draft.single[question.id] == option.id
                    ) {
                        draft.single[question.id] = option.id
                    }
                })
                if let selected = draft.single[question.id],
                   let option = options.first(where: { $0.id == selected }),
                   option.allowsFreeform {
                    Self.islandTextField(AppCopy.islandTypeAnswer, text: freeTextBinding(question.id))
                }
            }
        case .multipleChoice(let options):
            optionList(options.map { option in
                SVMenuItem(
                    title: option.label,
                    isSelected: draft.multi[question.id, default: []].contains(option.id)
                ) {
                    if draft.multi[question.id, default: []].contains(option.id) {
                        draft.multi[question.id]?.remove(option.id)
                    } else {
                        draft.multi[question.id, default: []].insert(option.id)
                    }
                }
            })
            if options.contains(where: { $0.allowsFreeform && draft.multi[question.id]?.contains($0.id) == true }) {
                Self.islandTextField(AppCopy.islandTypeAnswer, text: freeTextBinding(question.id))
            }
        }
    }

    private func optionList(_ items: [SVMenuItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                SVMenuRow(item: item, action: item.action)
            }
        }
        .padding(Theme.Spacing.xxs)
        .background(Theme.Colors.nightControl, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    /// Input field (same as the main window's night input `.lg-in`: stroke, corner radius 8; the background uses `nightControl` so it is visible on the card background).
    static func islandTextField(
        _ placeholder: String,
        text: Binding<String>,
        onSubmit: @escaping () -> Void = {}
    ) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(Typography.control())
            .foregroundStyle(Theme.Colors.textPrimary)
            .onSubmit(onSubmit)
            .padding(.horizontal, Theme.Spacing.sm)
            .frame(height: nightScaled(30))
            .background(Theme.Colors.nightControl, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .strokeBorder(Theme.Colors.nightBorder, lineWidth: 1)
            )
    }

    private func freeTextBinding(_ questionID: QuestionID) -> Binding<String> {
        Binding(
            get: { draft.freeText[questionID] ?? "" },
            set: { draft.freeText[questionID] = $0 }
        )
    }
}
