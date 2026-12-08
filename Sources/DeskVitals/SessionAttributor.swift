import Darwin
import Foundation

struct SessionUsage {
    enum Kind { case claude, codex }
    var kind: Kind
    var label: String
    var rootPID: pid_t
    var count = 0
    var memory: UInt64 = 0
    var cpu: Double = 0
}

/// Claude Code と Codex のセッションごとに、子プロセス（MCP サーバー・dev サーバー・テストなど）まで含めて集計する。
///
/// - Claude: `claude` のプロセス1つが1セッション。`--resume=<ID>` と作業ディレクトリから、
///   デスクトップアプリのセッション記録（claude-code-sessions/…/local_*.json）を引いてタイトルを出す。
/// - Codex（アプリ）: 全スレッドを1つの `codex app-server` が動かすため、スレッド単位には分けられない。
///   app-server の子（MCP サーバーなど）を作業ディレクトリでまとめ、app-server 自体は「Codex 本体」にする。
/// - Codex（ターミナルの `codex`）: プロセス1つを1セッションとして作業ディレクトリで名前を付ける。
final class SessionAttributor {
    private struct Root { var key: String; var kind: SessionUsage.Kind; var label: String }
    private var roots: [pid_t: Root] = [:]
    private var titles = SessionTitles()
    private let attributor: ProjectAttributor

    init(projects: ProjectAttributor) { attributor = projects }

    func refresh(_ procs: [ProcSample]) {
        titles.reload()
        var next: [pid_t: Root] = [:]
        var buf = [CChar](repeating: 0, count: 256 * 1024)
        var parent: [pid_t: pid_t] = [:]
        for p in procs { parent[p.pid] = p.ppid }

        var appServers: Set<pid_t> = []
        for p in procs where p.own && p.name == "codex" {
            let args = ProcArgs.read(p.pid, &buf)
            if args.contains("app-server") { appServers.insert(p.pid) }
        }
        for p in procs where p.own {
            if p.name == "claude" {
                let args = ProcArgs.read(p.pid, &buf)
                let resume = args.lazy.compactMap { a -> String? in
                    a.hasPrefix("--resume=") ? String(a.dropFirst(9)) : nil
                }.first
                let cwd = ProcArgs.cwd(p.pid) ?? ""
                let title = titles.title(cliSessionID: resume, cwd: cwd) ?? place(cwd)
                next[p.pid] = Root(key: "claude:\(p.pid)", kind: .claude, label: title)
            } else if appServers.contains(p.ppid) {
                let cwd = ProcArgs.cwd(p.pid) ?? ""
                let label = cwd.isEmpty || cwd == "/" ? "Codex 内部" : place(cwd)
                next[p.pid] = Root(key: "codex:\(label)", kind: .codex, label: label)
            } else if appServers.contains(p.pid) {
                next[p.pid] = Root(key: "codex:本体:\(p.pid)", kind: .codex, label: "Codex 本体")
            } else if p.name == "codex", !isUnder(p.pid, appServers, parent) {
                // ターミナルで起動した codex（sandbox などの補助プロセスは親の codex に入る）
                if let pp = parent[p.pid], next[pp]?.kind == .codex { continue }
                let label = place(ProcArgs.cwd(p.pid) ?? "")
                next[p.pid] = Root(key: "codex-cli:\(p.pid)", kind: .codex, label: "CLI " + label)
            }
        }
        roots = next
    }

    func usage(_ procs: [ProcSample]) -> [SessionUsage] {
        var parent: [pid_t: pid_t] = [:]
        parent.reserveCapacity(procs.count)
        for p in procs { parent[p.pid] = p.ppid }
        var d: [String: SessionUsage] = [:]
        for p in procs where p.own {
            var pid = p.pid
            var root: (pid_t, Root)?
            for _ in 0..<32 {
                if let r = roots[pid] { root = (pid, r); break }
                guard let pp = parent[pid], pp > 1 else { break }
                pid = pp
            }
            guard let (rpid, r) = root else { continue }
            var u = d[r.key] ?? SessionUsage(kind: r.kind, label: r.label, rootPID: rpid)
            u.count += 1
            u.memory += p.memory
            u.cpu += p.cpu
            d[r.key] = u
        }
        return Array(d.values)
    }

    private func isUnder(_ pid: pid_t, _ set: Set<pid_t>, _ parent: [pid_t: pid_t]) -> Bool {
        var p = pid
        for _ in 0..<32 {
            guard let pp = parent[p], pp > 1 else { return false }
            if set.contains(pp) { return true }
            p = pp
        }
        return false
    }

    /// 作業ディレクトリを短い名前にする（~/Development 以下なら案件名、それ以外はフォルダ名）
    private func place(_ cwd: String) -> String {
        if cwd.isEmpty || cwd == "/" { return "(場所不明)" }
        if let p = attributor.project(inPath: cwd) { return p }
        if cwd == NSHomeDirectory() { return "~" }
        if cwd.hasPrefix(NSHomeDirectory() + "/.codex") { return "Codex 内部" }
        return (cwd as NSString).lastPathComponent
    }
}

/// Claude デスクトップアプリのセッション記録から、CLI のセッション ID → タイトルを引く。
/// 記録は全部で数百 MB あるので、最近3日に更新されたファイルの先頭 64KB だけを読み、更新時刻でキャッシュする。
struct SessionTitles {
    private struct Entry { var ids: [String]; var title: String?; var cwd: String?; var archived: Bool }
    private var cache: [String: (mtime: Date, entry: Entry)] = [:]
    private let dir = NSHomeDirectory() + "/Library/Application Support/Claude/claude-code-sessions"

    mutating func reload() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-3 * 86_400)
        var seen: Set<String> = []
        guard let e = fm.enumerator(at: URL(fileURLWithPath: dir),
                                    includingPropertiesForKeys: [.contentModificationDateKey],
                                    options: [.skipsHiddenFiles]) else { return }
        for case let url as URL in e {
            guard url.lastPathComponent.hasPrefix("local_"), url.pathExtension == "json",
                  let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  m >= cutoff else { continue }
            let path = url.path
            seen.insert(path)
            if let c = cache[path], c.mtime == m { continue }
            guard let h = FileHandle(forReadingAtPath: path) else { continue }
            let data = (try? h.read(upToCount: 64 * 1024)) ?? Data()
            try? h.close()
            let s = String(decoding: data, as: UTF8.self)
            let ids = ["cliSessionId", "lastAssistantCliSessionId"].compactMap { Self.field($0, in: s) }
            cache[path] = (m, Entry(ids: ids, title: Self.field("title", in: s), cwd: Self.field("cwd", in: s),
                                    archived: s.contains("\"isArchived\":true")))
        }
        for k in cache.keys where !seen.contains(k) { cache[k] = nil }
    }

    func title(cliSessionID: String?, cwd: String) -> String? {
        if let id = cliSessionID,
           let e = cache.values.first(where: { $0.entry.ids.contains(id) })?.entry, let t = e.title {
            return t
        }
        // --resume が無い（新しく始めた）セッションは、作業ディレクトリが同じ記録が1つだけなら、それとみなす
        let same = cache.values.filter { !$0.entry.archived && $0.entry.cwd == cwd }
        if same.count == 1 { return same[0].entry.title }
        return nil
    }

    /// JSON の先頭部分から `"key":"value"` の最初の値を取り出す（エスケープは JSON として戻す）
    static func field(_ key: String, in s: String) -> String? {
        guard let r = s.range(of: "\"\(key)\":\"") else { return nil }
        var i = r.upperBound
        var escaped = false
        while i < s.endIndex {
            let c = s[i]
            if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { break }
            i = s.index(after: i)
        }
        guard i < s.endIndex else { return nil }
        let raw = "\"" + s[r.upperBound..<i] + "\""
        return (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)) as? String
    }
}
