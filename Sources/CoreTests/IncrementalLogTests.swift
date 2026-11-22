import Foundation
import ClaudeUsageCore

/// 대화 기록(jsonl)은 뒤에 줄이 붙기만 한다. 파일이 조금 늘 때마다 전체(수백 MB)를 다시 읽으면
/// 60초 갱신마다 CPU 한 코어를 거의 다 쓴다(2026-11-22 맥북 실측: 483MB 기록 → 상시 약 90%).
/// → 늘어난 부분만 이어 읽는다. 결과는 처음부터 다시 읽은 것과 같아야 한다.
func testIncrementalParse(_ h: Harness) {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    var dc = DateComponents(); dc.year = 2026; dc.month = 7; dc.day = 15; dc.hour = 12
    let now = Calendar(identifier: .gregorian).date(from: dc)!

    /// assistant 한 줄. path 를 주면 Read 도구 호출이 붙어 ② 파일 귀속(projectByFiles)이 생긴다.
    func ln(_ id: String, _ inTok: Int, path: String? = nil) -> String {
        let content = path.map { #","content":[{"type":"tool_use","name":"Read","input":{"file_path":"\#($0)"}}]"# } ?? ""
        return #"{"type":"assistant","timestamp":"2026-07-15T09:00:00Z","requestId":"\#(id)","message":{"id":"\#(id)","model":"claude-opus-4"\#(content),"usage":{"input_tokens":\#(inTok),"output_tokens":0}}}"#
    }
    func mkTmp(_ tag: String) -> (dir: URL, log: URL) {
        let dir = fm.temporaryDirectory.appendingPathComponent("tt-inc-\(tag)-" + ProcessInfo.processInfo.globallyUniqueString)
        try? fm.createDirectory(at: dir.appendingPathComponent("p"), withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("p/s.jsonl"))
    }
    func append(_ url: URL, _ s: String) {
        guard let fh = try? FileHandle(forWritingTo: url) else { return }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: Data(s.utf8))
        try? fh.close()
    }
    /// 같은 inode 그대로 파일 중간 바이트를 덮어쓴다(제자리 수정).
    func overwrite(_ url: URL, find: String, with rep: String) {
        guard let d = try? Data(contentsOf: url), let r = d.range(of: Data(find.utf8)),
              let fh = try? FileHandle(forUpdating: url) else { return }
        try? fh.seek(toOffset: UInt64(r.lowerBound))
        try? fh.write(contentsOf: Data(rep.utf8))
        try? fh.close()
    }
    /// 색인 없이 처음부터 읽은 결과(정답).
    func fresh(_ dir: URL) -> [UsageEntry] {
        LogAggregator(projectsDir: dir, indexPath: dir.appendingPathComponent("fresh-\(UUID().uuidString).json"))
            .computeDashboard(now: now).entries
    }

    h.run("LogAggregator.appendEqualsFull") {
        let (dir, log) = mkTmp("eq")
        defer { try? fm.removeItem(at: dir) }
        try? (ln("a1", 100, path: "\(home)/projects/alpha/x.swift") + "\n" + ln("a2", 200) + "\n")
            .write(to: log, atomically: true, encoding: .utf8)
        let agg = LogAggregator(projectsDir: dir, indexPath: dir.appendingPathComponent("i.json"))
        h.expectEqual(agg.computeDashboard(now: now).entries.count, 2, "처음 2줄")

        // 같은 메시지 a1 이 다시 붙고(중복), 귀속 없는 a3 · 새 귀속 a4 · 귀속 없는 a5
        append(log, ln("a1", 100) + "\n" + ln("a3", 300) + "\n"
               + ln("a4", 400, path: "\(home)/projects/beta/y.swift") + "\n" + ln("a5", 500) + "\n")
        let inc = agg.computeDashboard(now: now).entries
        h.expectEqual(inc, fresh(dir), "이어 읽기 = 처음부터 읽기")
        h.expectEqual(inc.count, 5, "중복 a1 은 한 번만")
        h.expectEqual(inc.map(\.projectByFiles), ["alpha", "alpha", "alpha", "beta", "beta"], "귀속 승계가 이어짐")
    }

    h.run("LogAggregator.appendDoesNotRereadPrefix") {
        // 늘어난 부분만 읽는지 확인: 앞쪽 줄을 같은 길이로 제자리 수정한 뒤 줄을 붙인다.
        // 이어 읽기라면 앞쪽 값(1000)은 색인 값 그대로, 처음부터 읽으면 9000 이 된다.
        let (dir, log) = mkTmp("prefix")
        defer { try? fm.removeItem(at: dir) }
        try? [ln("b1", 1000), ln("b2", 2000), ln("b3", 3000), ln("b4", 4000)].map { $0 + "\n" }.joined()
            .write(to: log, atomically: true, encoding: .utf8)
        let agg = LogAggregator(projectsDir: dir, indexPath: dir.appendingPathComponent("i.json"))
        _ = agg.computeDashboard(now: now)
        overwrite(log, find: #""input_tokens":1000"#, with: #""input_tokens":9000"#)
        append(log, ln("b5", 5000) + "\n")
        let inc = agg.computeDashboard(now: now).entries
        h.expectEqual(inc.count, 5, "b5 추가")
        h.expectEqual(inc.first?.input, 1000, "앞쪽은 다시 읽지 않음")
        h.expectEqual(fresh(dir).first?.input, 9000, "(대조) 처음부터 읽으면 수정값")
    }

    h.run("LogAggregator.rewrittenTailReparsed") {
        // 마지막 읽은 위치 바로 앞이 바뀌면(제자리 수정) 이어 읽지 않고 처음부터 다시 읽는다.
        let (dir, log) = mkTmp("tail")
        defer { try? fm.removeItem(at: dir) }
        try? (ln("c1", 100) + "\n" + ln("c2", 200) + "\n").write(to: log, atomically: true, encoding: .utf8)
        let agg = LogAggregator(projectsDir: dir, indexPath: dir.appendingPathComponent("i.json"))
        _ = agg.computeDashboard(now: now)
        overwrite(log, find: #""input_tokens":200"#, with: #""input_tokens":900"#)
        append(log, ln("c3", 300) + "\n")
        let inc = agg.computeDashboard(now: now).entries
        h.expectEqual(inc, fresh(dir), "끝부분이 바뀌면 처음부터")
        h.expectEqual(inc.map(\.input), [100, 900, 300], "수정값 반영")
    }

    h.run("LogAggregator.replacedOrTruncatedReparsed") {
        let (dir, log) = mkTmp("replace")
        defer { try? fm.removeItem(at: dir) }
        try? (ln("d1", 100) + "\n" + ln("d2", 200) + "\n").write(to: log, atomically: true, encoding: .utf8)
        let agg = LogAggregator(projectsDir: dir, indexPath: dir.appendingPathComponent("i.json"))
        _ = agg.computeDashboard(now: now)
        // 새 파일로 바뀜(다른 inode) · 더 길어짐
        try? (ln("d1", 700) + "\n" + ln("d2", 800) + "\n" + ln("d3", 900) + "\n")
            .write(to: log, atomically: true, encoding: .utf8)
        h.expectEqual(agg.computeDashboard(now: now).entries.map(\.input), [700, 800, 900], "바뀐 파일은 처음부터")
        // 같은 파일이 짧아짐
        if let fh = try? FileHandle(forUpdating: log) {
            try? fh.truncate(atOffset: UInt64((ln("d1", 700) + "\n").utf8.count)); try? fh.close()
        }
        h.expectEqual(agg.computeDashboard(now: now).entries.map(\.input), [700], "짧아지면 처음부터")
    }

    h.run("LogAggregator.partialTrailingLine") {
        // 쓰는 중이라 줄이 반만 있으면 건너뛰고, 다 쓰인 뒤 다시 읽는다.
        let (dir, log) = mkTmp("partial")
        defer { try? fm.removeItem(at: dir) }
        let e2 = ln("e2", 200)
        let cut = e2.index(e2.startIndex, offsetBy: e2.count / 2)
        try? (ln("e1", 100) + "\n" + String(e2[..<cut])).write(to: log, atomically: true, encoding: .utf8)
        let agg = LogAggregator(projectsDir: dir, indexPath: dir.appendingPathComponent("i.json"))
        h.expectEqual(agg.computeDashboard(now: now).entries.count, 1, "반쪽 줄은 아직 안 셈")
        append(log, String(e2[cut...]) + "\n")
        let inc = agg.computeDashboard(now: now).entries
        h.expectEqual(inc.map(\.input), [100, 200], "다 쓰인 뒤 셈")
        h.expectEqual(inc, fresh(dir), "이어 읽기 = 처음부터 읽기")
    }

    h.run("LogAggregator.lastLineWithoutNewline") {
        // 마지막 줄이 줄바꿈 없이 끝나도(완전한 줄) 세고, 뒤에 줄이 붙어도 두 번 세지 않는다.
        let (dir, log) = mkTmp("nonl")
        defer { try? fm.removeItem(at: dir) }
        try? (ln("f1", 100) + "\n" + ln("f2", 200)).write(to: log, atomically: true, encoding: .utf8)
        let agg = LogAggregator(projectsDir: dir, indexPath: dir.appendingPathComponent("i.json"))
        h.expectEqual(agg.computeDashboard(now: now).entries.count, 2, "줄바꿈 없는 끝 줄도 셈")
        append(log, "\n" + ln("f3", 300) + "\n")
        let inc = agg.computeDashboard(now: now).entries
        h.expectEqual(inc.map(\.input), [100, 200, 300], "f2 두 번 세지 않음")
        h.expectEqual(inc, fresh(dir), "이어 읽기 = 처음부터 읽기")
    }

    h.run("LogAggregator.oldIndexWithoutOffset") {
        // 이어 읽기 정보가 없는 옛 색인(v1.21 이하)이어도 바뀐 파일은 처음부터 읽어 맞게 센다.
        let (dir, log) = mkTmp("old")
        defer { try? fm.removeItem(at: dir) }
        try? (ln("g1", 100) + "\n").write(to: log, atomically: true, encoding: .utf8)
        let attrs = try? fm.attributesOfItem(atPath: log.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = attrs?[.size] as? Int ?? 0
        let old: [String: Any] = [log.path: ["mtime": mtime, "size": size, "version": 2, "entries": [[
            "dayKey": "2026-07-15", "category": "opus", "input": 100, "output": 0,
            "cacheWrite": 0, "cacheRead": 0, "cost": 0.0005, "dedupKey": "g1|g1", "hour": 18,
            "projectByFiles": ""]]]]
        let idx = dir.appendingPathComponent("i.json")
        try? JSONSerialization.data(withJSONObject: old).write(to: idx)
        append(log, ln("g2", 200) + "\n")
        let agg = LogAggregator(projectsDir: dir, indexPath: idx)
        h.expectEqual(agg.computeDashboard(now: now).entries.map(\.input), [100, 200], "옛 색인 → 처음부터")
        append(log, ln("g3", 300) + "\n")
        h.expectEqual(agg.computeDashboard(now: now).entries, fresh(dir), "그다음부터 이어 읽기")
    }
}
