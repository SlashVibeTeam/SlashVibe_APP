import Foundation
import SlashVibeDomain

/// `todos` of the todowrite result metadata → `TodoListObservation`; an item with an unknown status is skipped whole.
enum OpenCodeTodoList {
    static func observation(from todos: HookJSON?) -> TodoListObservation? {
        guard let array = todos?.array else { return nil }
        let items = array.compactMap { todo -> TodoItemObservation? in
            guard let content = OpenCodeObservationAdapter.sanitized(todo.value(forKey: "content")?.string) else {
                return nil
            }
            let status: TodoItemStatus
            switch todo.value(forKey: "status")?.string {
            case "pending": status = .pending
            case "in_progress": status = .inProgress
            case "completed": status = .completed
            default: return nil
            }
            return TodoItemObservation(content: content, status: status)
        }
        return TodoListObservation(summary: nil, items: items)
    }
}
