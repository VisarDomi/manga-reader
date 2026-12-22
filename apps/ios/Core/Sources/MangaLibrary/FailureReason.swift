import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KitNet

// A short, concrete reason for a failed site request, shown in the reader and Home instead of a
// generic "failed to load": the HTTP status and host (with a small body detail when it is text or
// JSON), the provider's parse error, or the transport error and its code.
public enum FailureReason {
    public static func describe(_ error: Error, limit: Int = 240) -> String {
        if let status = error as? HTTPStatusError {
            var text = "HTTP \(status.status)"
            if let host = status.url?.host, !host.isEmpty { text += " from \(host)" }
            if let detail = bodyDetail(status.body) { text += ": \(detail)" }
            if let retry = status.retryAfter, retry > 0 {
                text += " (retry after \(retry < 60 ? "\(Int(retry.rounded(.up))) s" : "\(Int((retry / 60).rounded(.up))) min"))"
            }
            return clip(text, limit)
        }
        if let url = error as? URLError {
            var text = url.localizedDescription
            if !text.contains(String(url.errorCode)) { text += " (URLError \(url.errorCode))" }
            return clip(oneLine(text), limit)
        }
        if let decoding = error as? DecodingError {
            switch decoding {
            case .keyNotFound(let key, let context):
                let path = (context.codingPath + [key]).map(\.stringValue).joined(separator: ".")
                return clip("JSON missing field \(path)", limit)
            case .typeMismatch(_, let context), .valueNotFound(_, let context):
                let path = context.codingPath.map(\.stringValue).joined(separator: ".")
                return clip("JSON field \(path.isEmpty ? "<root>" : path) has the wrong type or is null", limit)
            case .dataCorrupted(let context):
                let path = context.codingPath.map(\.stringValue).joined(separator: ".")
                return clip("Invalid JSON\(path.isEmpty ? "" : " at \(path)"): \(context.debugDescription)", limit)
            @unknown default:
                return clip(oneLine(String(describing: error)), limit)
            }
        }
        if let localized = error as? LocalizedError, let message = localized.errorDescription, !message.isEmpty {
            return clip(oneLine(message), limit)
        }
        let described = String(describing: error)
        if !described.isEmpty, described != error.localizedDescription { return clip(oneLine(described), limit) }
        return clip(oneLine(error.localizedDescription), limit)
    }

    private static func bodyDetail(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: Data(data.prefix(65_536))) as? [String: Any] {
            if let nested = object["error"] as? [String: Any], let message = nested["message"] as? String, !message.isEmpty {
                return clip(oneLine(message), 140)
            }
            if let message = object["message"] as? String, !message.isEmpty { return clip(oneLine(message), 140) }
            if let message = object["error"] as? String, !message.isEmpty { return clip(oneLine(message), 140) }
        }
        let text = String(decoding: data.prefix(4_096), as: UTF8.self)
        if text.range(of: "<html", options: .caseInsensitive) != nil || text.range(of: "<!doctype", options: .caseInsensitive) != nil {
            if let regex = try? NSRegularExpression(pattern: "<title[^>]*>([\\s\\S]*?)</title>", options: [.caseInsensitive]),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let range = Range(match.range(at: 1), in: text) {
                let title = oneLine(String(text[range]).replacingOccurrences(of: "&#x27;", with: "'"))
                if !title.isEmpty { return clip(title, 120) }
            }
            return nil
        }
        let cleaned = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        let line = clip(oneLine(cleaned), 140)
        return line.isEmpty ? nil : line
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        return String(text.prefix(limit - 1)) + "…"
    }
}
