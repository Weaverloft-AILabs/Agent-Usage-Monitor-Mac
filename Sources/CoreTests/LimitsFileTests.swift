import Foundation
import ClaudeUsageLive

func testLimitsFile(_ h: Harness) {
    let sample = #"""
    {"limits":[
      {"kind":"session","percent":35.4,"resets_at":"2026-07-02T14:59:59.874256+00:00","severity":"ok"},
      {"kind":"weekly_all","percent":62.0,"resets_at":null},
      {"kind":"weekly_scoped","percent":10,"scope":{"model":{"display_name":"Opus"}}},
      {"kind":"session"}
    ]}
    """#
    h.run("LimitsFile.write") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("new/limits.json")
        guard let usage = try? UsageData.decode(Data(sample.utf8)) else { return h.expect(false, "decode") }
        LimitsFile.write(usage, at: Date(timeIntervalSince1970: 1000.9), to: url)
        guard let data = try? Data(contentsOf: url), let got = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let limits = got["limits"] as? [[String: Any]] else { return h.expect(false, "read back") }
        h.expectEqual(got["v"] as? Int ?? 0, 1, "version")
        h.expectEqual(got["at"] as? Int ?? 0, 1000, "at")
        h.expectEqual(limits.count, 3, "비율 없는 줄은 뺀다")
        h.expectEqual(limits[0]["percent"] as? Double ?? 0, 35.4, "percent")
        h.expectEqual(limits[0]["resets_at"] as? Int ?? 0, 1_783_004_400, "반올림한 초")
        h.expect(limits[1]["resets_at"] == nil, "모르는 시각은 칸이 없다")
        h.expectEqual(limits[2]["model"] as? String ?? "", "Opus", "model")
        h.expectEqual(Set(limits.flatMap { $0.keys }), ["kind", "percent", "resets_at", "model"], "그 밖의 칸 없음")
    }
}
