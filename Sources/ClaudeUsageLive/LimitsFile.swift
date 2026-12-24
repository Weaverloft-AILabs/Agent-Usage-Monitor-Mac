import Foundation
import ClaudeUsageCore

/// 같은 맥의 다른 프로그램이 읽어 갈 한도 파일. 창 이름·비율·풀리는 시각만 담고, 계정과 토큰은 담지 않는다.
/// {"v":1,"at":1798131600,"limits":[{"kind":"session","percent":35.4,"resets_at":1798140000}]}
public enum LimitsFile {
    private struct Body: Encodable {
        struct Limit: Encodable {
            let kind: String
            let percent: Double
            let model: String?
            let resets_at: Int?
        }
        let v: Int
        let at: Int
        let limits: [Limit]
    }

    public static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/claude-usage-bar/limits.json")

    public static func encode(_ usage: UsageData, at now: Date) throws -> Data {
        let limits = usage.limits.compactMap { l -> Body.Limit? in
            guard let kind = l.kind, let percent = l.percent else { return nil }
            let end = l.resetsAt.flatMap { ISODate.parse($0) }.map { Int($0.timeIntervalSince1970.rounded()) }
            return .init(kind: kind, percent: percent, model: l.scope?.model?.displayName, resets_at: end)
        }
        return try JSONEncoder().encode(Body(v: 1, at: Int(now.timeIntervalSince1970), limits: limits))
    }

    /// 못 써도 앱은 그대로 돈다.
    public static func write(_ usage: UsageData, at now: Date = Date(), to url: URL = path) {
        guard let data = try? encode(usage, at: now) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
