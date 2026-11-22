import Foundation

/// 대시보드 1회 로드 결과: 요약(rollup) + 전체 원시 엔트리.
/// 일/월/연 시계열·프로젝트 드릴다운은 엔트리에서 그때그때 재집계.
public struct DashboardData: Sendable {
    public let cost: UsageCost
    public let entries: [UsageEntry]
    public init(cost: UsageCost, entries: [UsageEntry]) {
        self.cost = cost
        self.entries = entries
    }
}

public struct LogAggregator: Sendable {
    let projectsDir: URL
    let indexPath: URL

    public init(
        projectsDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects"),
        indexPath: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/claude-usage-bar/log-index.json")
    ) {
        self.projectsDir = projectsDir
        self.indexPath = indexPath
    }

    /// 캐시 스키마 버전. 분류·단가 규칙이 바뀌면 올린다 → 버전이 다른(없는) 인덱스는 재파싱.
    /// 2: Fable 분류 추가 (이전 인덱스엔 Fable이 "sonnet"·Sonnet 단가로 저장돼 있음)
    ///    + 모델별 단가(Fable 5.1·Opus 5.5·Sonnet 5)
    static let cacheVersion = 2
    struct FileEntry: Codable {
        var mtime: Double; var size: Int; var entries: [Cached]; var version: Int?
        // 이어 읽기 상태. 대화 기록은 뒤에 줄만 붙으므로 늘어난 부분만 읽는다
        // (수백 MB 기록을 60초마다 처음부터 읽으면 CPU 한 코어를 상시 차지 — 2026-11-22 실측).
        // 없으면(옛 색인) 바뀐 파일은 처음부터 다시 읽고 그때 채운다.
        var offset: Int? = nil        // 여기까지 읽음 = 마지막 줄바꿈 바로 다음 바이트
        var inode: UInt64? = nil      // 다른 파일로 바뀌었는지(새로 쓰기·교체)
        var tailHash: String? = nil   // offset 바로 앞 tailWindow 바이트 지문 — 제자리 수정 확인
        var stickyLast: String? = nil // ② 마지막 확정 파일 귀속(늘어난 부분의 승계 시작값)
    }
    static let tailWindow = 256
    struct ParseResult { var entries: [UsageEntry]; var offset: Int; var tailHash: String; var stickyLast: String }
    // ⚠ project는 파일 "위치"에서 매번 재도출한다(캐시 저장 X). 폴더를 바꾸면 같은 파일이
    //   다른 projectsDir 기준으로 다르게 태깅되어야 하므로 캐시된 project를 신뢰하면 안 됨.
    struct Cached: Codable {
        var dayKey: String; var category: String
        var input: Int; var output: Int; var cacheWrite: Int; var cacheRead: Int
        var cost: Double; var dedupKey: String; var hour: Int
        var projectByFiles: String = ""   // ② 값(내용기반이라 캐시 가능). ①은 위치서 재도출.
    }

    /// 월/주 요약만 (기존 개인용 앱 호환). cutoff = 월/주 시작 중 이른 것 - 1일.
    public func compute(now: Date = Date()) -> UsageCost {
        let cutoff = Self.rollupCutoffDate(now: now)
            .addingTimeInterval(-86400).timeIntervalSince1970
        return CostRollup.rollup(entries: loadEntries(cutoff: cutoff), now: now)
    }

    /// 요약(rollup) + 전체 원시 엔트리. 월/연 뷰·좌우 페이징 위해 전체 이력을 로드한다
    /// (mtime/size 인덱스 캐시로 변경분만 재파싱하므로 2회차부턴 저렴).
    public func computeDashboard(now: Date = Date()) -> DashboardData {
        let entries = loadEntries(cutoff: 0)
        return DashboardData(cost: CostRollup.rollup(entries: entries, now: now), entries: entries)
    }

    /// 월/주 rollup용 cutoff 기준일 (월시작·주시작 중 이른 것).
    private static func rollupCutoffDate(now: Date) -> Date {
        var cal = Calendar(identifier: .gregorian); cal.firstWeekday = 2
        let today = cal.startOfDay(for: now)
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: today))!
        let weekStart = cal.date(from: cal.dateComponents(
            [.yearForWeekOfYear, .weekOfYear], from: today))!
        return min(monthStart, weekStart)
    }

    /// cutoff(파일 mtime 하한) 이후 파일만 파싱. mtime/size 인덱스 캐시로 변경분만 재파싱.
    /// project는 캐시 히트/미스 무관하게 현재 위치에서 재도출.
    private func loadEntries(cutoff: Double) -> [UsageEntry] {
        let fm = FileManager.default
        var oldIndex: [String: FileEntry] = [:]
        if let d = try? Data(contentsOf: indexPath),
           let idx = try? JSONDecoder().decode([String: FileEntry].self, from: d) {
            oldIndex = idx
        }

        var newIndex: [String: FileEntry] = [:]
        var allEntries: [UsageEntry] = []

        // 사용자가 projects 루트가 아니라 특정 프로젝트 폴더를 골랐을 때(파일이 바로 아래)
        // 프로젝트명이 ""가 되어 "(unknown)"으로 뭉치는 것 방지 → 고른 폴더명으로 폴백.
        let baseName = projectsDir.lastPathComponent
        let files = (try? fm.subpathsOfDirectory(atPath: projectsDir.path)) ?? []
        for rel in files where rel.hasSuffix(".jsonl") {
            let path = projectsDir.appendingPathComponent(rel).path
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
                  let size = attrs[.size] as? Int, mtime >= cutoff else { continue }

            let named = ProjectPath.name(fromRelative: rel)
            // 로그 속 실제 cwd의 마지막 폴더명 우선(인코딩 폴더명 디코딩보다 정확: php-sub-admin·한글 등).
            let project = Self.cwdName(path: path) ?? (named.isEmpty ? baseName : named)
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
            let cached = oldIndex[path].flatMap { $0.version == Self.cacheVersion ? $0 : nil }
            if let cached, cached.mtime == mtime, cached.size == size {
                newIndex[path] = cached
                allEntries.append(contentsOf: cached.entries.map { toEntry($0, project: project) })
            } else if let cached,
                      let more = parseAppended(path, cached: cached, size: size, inode: inode, project: project) {
                var next = cached
                next.mtime = mtime; next.size = size
                next.entries += more.entries.map { toCached($0) }
                next.offset = more.offset; next.tailHash = more.tailHash; next.stickyLast = more.stickyLast
                newIndex[path] = next
                allEntries.append(contentsOf: cached.entries.map { toEntry($0, project: project) })
                allEntries.append(contentsOf: more.entries)
            } else {
                let r = parseFile(path, project: project, from: 0, seen: [], stickyLast: "")
                newIndex[path] = FileEntry(mtime: mtime, size: size,
                                           entries: r.entries.map { toCached($0) },
                                           version: Self.cacheVersion, offset: r.offset, inode: inode,
                                           tailHash: r.tailHash, stickyLast: r.stickyLast)
                allEntries.append(contentsOf: r.entries)
            }
        }

        try? fm.createDirectory(at: indexPath.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(newIndex) { try? d.write(to: indexPath) }

        return allEntries
    }

    /// ② 파일신호 없는 턴은 세션(파일) 내 직전 확정값 승계, 세션 앞부분은 cwd로 폴백.
    /// 입력은 파일 내 등장 순서. 순수 함수(테스트 대상).
    public static func applySticky(_ entries: [UsageEntry], fallback: String) -> [UsageEntry] {
        applySticky(entries, fallback: fallback, last: "").entries
    }

    /// 이어 읽기용: 앞부분의 마지막 확정값(last)에서 승계를 시작하고, 끝난 뒤의 확정값을 돌려준다.
    static func applySticky(_ entries: [UsageEntry], fallback: String,
                            last start: String) -> (entries: [UsageEntry], last: String) {
        var last = start
        let out = entries.map { entry in
            var e = entry
            if e.projectByFiles.isEmpty {
                e.projectByFiles = last.isEmpty ? fallback : last
            } else {
                last = e.projectByFiles
            }
            return e
        }
        return (out, last)
    }

    /// 세션 로그의 `cwd` → 마지막 폴더명(프로젝트명). cwd는 보통 3~4번째 줄(첫 줄은 summary)이라
    /// 첫 64KB에서 `"cwd":"..."` 첫 등장을 정규식으로 찾음. 가볍고 줄 위치 무관. 없으면 nil.
    static func cwdName(path: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 65536),
              let s = String(data: data, encoding: .utf8),
              let re = try? NSRegularExpression(pattern: "\"cwd\"\\s*:\\s*\"([^\"]+)\""),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let g = Range(m.range(at: 1), in: s) else { return nil }
        let name = URL(fileURLWithPath: String(s[g])).lastPathComponent
        return name.isEmpty ? nil : name
    }

    /// 뒤에 줄만 붙었으면 늘어난 부분만 읽는다. 이어 읽을 수 없으면(옛 색인 · 다른 파일 · 짧아짐 ·
    /// 읽은 위치 바로 앞이 바뀜) nil → 호출측이 처음부터 다시 읽는다.
    private func parseAppended(_ path: String, cached: FileEntry, size: Int, inode: UInt64?,
                               project: String) -> ParseResult? {
        guard let offset = cached.offset, let tail = cached.tailHash,
              let inode, cached.inode == inode,
              size >= cached.size, size >= offset,
              Self.tailHash(path: path, offset: offset) == tail else { return nil }
        return parseFile(path, project: project, from: offset,
                         seen: Set(cached.entries.map(\.dedupKey)), stickyLast: cached.stickyLast ?? "")
    }

    /// start 바이트부터 끝까지 읽는다. 마지막 줄바꿈까지를 offset 으로 남긴다.
    /// 줄바꿈 없는 끝 조각도 완전한 줄이면 센다 — 다음에 그 조각부터 다시 읽어도 seen(dedup)으로 한 번만 센다.
    /// 쓰는 중인 반쪽 줄은 JSON 이 깨져 세지 않고, 다 쓰인 뒤 다시 읽힌다.
    private func parseFile(_ path: String, project: String, from start: Int,
                           seen initialSeen: Set<String>, stickyLast: String) -> ParseResult {
        func nothingNew() -> ParseResult {
            ParseResult(entries: [], offset: start,
                        tailHash: Self.tailHash(path: path, offset: start) ?? "", stickyLast: stickyLast)
        }
        guard let fh = FileHandle(forReadingAtPath: path) else { return nothingNew() }
        defer { try? fh.close() }
        guard (try? fh.seek(toOffset: UInt64(start))) != nil,
              let data = try? fh.readToEnd(), !data.isEmpty else { return nothingNew() }

        let doneEnd = data.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0   // data 는 0부터 시작
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var out: [UsageEntry] = []
        var seen = initialSeen
        func eat(_ text: String) {
            text.enumerateLines { line, _ in
                if let e = LogParser.parseLine(line, project: project, home: home),
                   seen.insert(e.dedupKey).inserted {
                    out.append(e)
                }
            }
        }
        // v1.21 까지는 String(contentsOfFile:encoding:.utf8) 이라 잘못된 바이트가 하나만 있어도(쓰는 중 끊긴 한글 포함)
        // 그 파일 전체를 0건으로 셌다. 이제 줄바꿈까지 구간은 대체 문자로 읽고(그 줄만 JSON 실패), 끝 조각은 다음에 다시 읽는다.
        if doneEnd > 0 { eat(String(decoding: data[..<doneEnd], as: UTF8.self)) }
        if doneEnd < data.count, let rest = String(data: data[doneEnd...], encoding: .utf8) { eat(rest) }

        // 파일(=세션) 단위 순차 sticky. fallback = ① cwd 프로젝트.
        let sticky = Self.applySticky(out, fallback: project, last: stickyLast)
        let offset = start + doneEnd
        return ParseResult(entries: sticky.entries, offset: offset,
                           tailHash: Self.tailHash(path: path, offset: offset) ?? "", stickyLast: sticky.last)
    }

    /// offset 바로 앞 tailWindow 바이트의 지문. 파일이 offset 보다 짧으면 nil.
    static func tailHash(path: String, offset: Int) -> String? {
        let from = max(0, offset - tailWindow)
        guard offset > from else { return StableHash.fnv1a(bytes: Data()) }
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard (try? fh.seek(toOffset: UInt64(from))) != nil,
              let d = try? fh.read(upToCount: offset - from), d.count == offset - from else { return nil }
        return StableHash.fnv1a(bytes: d)
    }

    private func toCached(_ e: UsageEntry) -> Cached {
        Cached(dayKey: e.dayKey, category: e.category.rawValue, input: e.input,
               output: e.output, cacheWrite: e.cacheWrite, cacheRead: e.cacheRead,
               cost: e.cost, dedupKey: e.dedupKey, hour: e.hour, projectByFiles: e.projectByFiles)
    }
    /// 캐시된 사용량 + 현재 위치 기준 project로 엔트리 복원.
    private func toEntry(_ c: Cached, project: String) -> UsageEntry {
        UsageEntry(dayKey: c.dayKey, category: ModelCategory(rawValue: c.category) ?? .sonnet,
                   input: c.input, output: c.output, cacheWrite: c.cacheWrite,
                   cacheRead: c.cacheRead, cost: c.cost, dedupKey: c.dedupKey,
                   project: project, projectByFiles: c.projectByFiles, hour: c.hour)
    }
}
