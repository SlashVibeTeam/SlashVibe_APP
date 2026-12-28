import Foundation

/// What the system log may say about an error whose description can quote outside content: a decoding error's kind and
/// field path, any other error's domain and number.
public enum LogErrorLabel {
    public static func describe(_ error: any Error) -> String {
        guard let decoding = error as? DecodingError else {
            let error = error as NSError
            return "\(error.domain) \(error.code)"
        }
        let (kind, path): (String, [any CodingKey]) = switch decoding {
        case .keyNotFound(let key, let context): ("keyNotFound", context.codingPath + [key])
        case .typeMismatch(_, let context): ("typeMismatch", context.codingPath)
        case .valueNotFound(_, let context): ("valueNotFound", context.codingPath)
        case .dataCorrupted(let context): ("dataCorrupted", context.codingPath)
        @unknown default: ("decodingError", [])
        }
        let field = path.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        return field.isEmpty ? kind : "\(kind) at \(field)"
    }
}
