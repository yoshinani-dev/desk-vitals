import Darwin
import Foundation
import SQLite3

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
/// - Codex（アプリ）: 全スレッドを1つの `codex app-server` が動かす。app-server の子のうち、
///   スレッドが実行したコマンドには環境変数 `CODEX_THREAD_ID` が付くので、`~/.codex/state_5.sqlite` から
///   スレッド名を引いてスレッドごとにまとめる（サブエージェントは親スレッドに入れる）。
///   アプリが裏で動かすもの（app-server・内蔵ブラウザ・MCP サーバー・スレッドから切り離されたプレビューなど）は
///   セッションではないので一覧に出さない（プロセス名ごとの欄には ChatGPT・node などとして出る）。
/// - Codex（ターミナルの `codex`）: プロセス1つを1セッションとして作業ディレクトリで名前を付ける。
final class SessionAttributor {
    private struct Root {
        var key: String; var kind: SessionUsage.Kind; var label: String
        /// 実際のセッション（Claude・Codex のスレッド・ターミナルの codex）か。
        /// Codex アプリが裏で動かすもの（app-server・内蔵ブラウザ・MCP など）は false で、一覧には出さない。
        var isSession = true
    }
    private var roots: [pid_t: Root] = [:]
    private var titles = SessionTitles()
    private var codexThreads = CodexThreads()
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
                if let id = ProcArgs.env(p.pid, "CODEX_THREAD_ID", &buf), !id.isEmpty {
                    let t = codexThreads.thread(id)
                    next[p.pid] = Root(key: "codex:thread:\(t.id)", kind: .codex, label: t.title)
                    continue
                }
                let cwd = ProcArgs.cwd(p.pid) ?? ""
                let label: String
                if ProcArgs.read(p.pid, &buf).first.map({ ($0 as NSString).lastPathComponent == "node_repl" }) == true {
                    label = Self.codexBrowser
                } else if let wt = codexWorktree(cwd) {
                    label = "⎇ " + wt
                } else if cwd.isEmpty || cwd == "/" || cwd.hasPrefix(NSHomeDirectory() + "/.codex") {
                    label = Self.codexInternal
                } else {
                    label = "MCP " + place(cwd)
                }
                next[p.pid] = Root(key: "codex:\(label)", kind: .codex, label: label, isSession: false)
            } else if appServers.contains(p.pid), !isUnder(p.pid, appServers, parent) {
                next[p.pid] = Root(key: "codex:本体:\(p.pid)", kind: .codex, label: Self.codexApp, isSession: false)
            } else if p.name == "codex", !isUnder(p.pid, appServers, parent) {
                // ターミナルで起動した codex（sandbox などの補助プロセスは親の codex に入る）
                if let pp = parent[p.pid], next[pp]?.kind == .codex { continue }
                if ProcArgs.read(p.pid, &buf).contains("exec-server") {
                    // ChatGPT アプリがクラウドのタスク用に起動するもの
                    next[p.pid] = Root(key: "codex:remote", kind: .codex, label: Self.codexRemote, isSession: false)
                    continue
                }
                let label = place(ProcArgs.cwd(p.pid) ?? "")
                next[p.pid] = Root(key: "codex-cli:\(p.pid)", kind: .codex, label: "CLI " + label)
            }
        }
        roots = next
        recentCodex = codexThreads.recent(within: Self.codexRecentWindow)
    }

    /// 直近に動いた Codex のスレッド。コマンドを実行していないあいだはプロセスが無いので、これで一覧に残す
    private var recentCodex: [CodexThreads.Thread] = []
    /// 直前の usage で数えた、Codex アプリ全体（スレッドに分けられない分）の合計
    private(set) var codexApp: SessionUsage?
    static let codexRecentWindow: TimeInterval = 10 * 60

    static let codexApp = "Codex 本体"
    static let codexInternal = "Codex 内部"
    static let codexBrowser = "Codex ブラウザ"
    static let codexRemote = "Codex リモート実行"
    /// 伏せ字にしない固定の名前
    static let fixedLabels: Set<String> = [codexApp, codexInternal, codexBrowser, codexRemote]

    /// `~/.codex/worktrees/<名前>/…` なら名前
    private func codexWorktree(_ cwd: String) -> String? {
        let base = NSHomeDirectory() + "/.codex/worktrees/"
        guard cwd.hasPrefix(base) else { return nil }
        return cwd.dropFirst(base.count).split(separator: "/").first.map(String.init)
    }

    func usage(_ procs: [ProcSample]) -> [SessionUsage] {
        var parent: [pid_t: pid_t] = [:]
        parent.reserveCapacity(procs.count)
        for p in procs { parent[p.pid] = p.ppid }
        var d: [String: SessionUsage] = [:]
        var app = SessionUsage(kind: .codex, label: Self.codexApp, rootPID: 0)
        for p in procs where p.own {
            var pid = p.pid
            var root: (pid_t, Root)?
            for _ in 0..<32 {
                if let r = roots[pid] { root = (pid, r); break }
                guard let pp = parent[pid], pp > 1 else { break }
                pid = pp
            }
            guard let (rpid, r) = root else { continue }
            guard r.isSession else {
                // Codex アプリが裏で動かすもの（本体・内蔵ブラウザ・MCP など）は、スレッドに分けられないので合計だけ取る
                if r.kind == .codex { app.count += 1; app.memory += p.memory; app.cpu += p.cpu }
                continue
            }
            var u = d[r.key] ?? SessionUsage(kind: r.kind, label: r.label, rootPID: rpid)
            u.count += 1
            u.memory += p.memory
            u.cpu += p.cpu
            d[r.key] = u
        }
        // コマンドを実行していないスレッドは、メモリが app-server の中にあって分けられない。数値なしで名前だけ出す
        for t in recentCodex where d["codex:thread:\(t.id)"] == nil {
            d["codex:thread:\(t.id)"] = SessionUsage(kind: .codex, label: t.title, rootPID: 0)
        }
        codexApp = app.count > 0 ? app : nil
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
        if cwd.hasPrefix(NSHomeDirectory() + "/.codex") { return Self.codexInternal }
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

/// Codex アプリのスレッド ID → スレッド名。`~/.codex/state_5.sqlite` の threads 表を読み取り専用で引く。
/// サブエージェントのスレッドは thread_spawn_edges をたどって親スレッドにまとめる。結果は ID ごとに覚えておく。
struct CodexThreads {
    struct Thread { var id: String; var title: String }
    private var cache: [String: Thread] = [:]
    private let path = NSHomeDirectory() + "/.codex/state_5.sqlite"

    mutating func thread(_ id: String) -> Thread {
        if let t = cache[id] { return t }
        let t = lookup(id)
        if cache.count > 500 { cache.removeAll() }
        // 名前がまだ付いていないスレッドは、あとで付くことがあるので覚えない
        if t.title != Self.untitled { cache[id] = t }
        return t
    }

    static let untitled = "Codex スレッド"

    /// `seconds` 以内に更新された、ユーザーが使っているスレッド（サブエージェントや承認の確認は除く）
    mutating func recent(within seconds: TimeInterval) -> [Thread] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return [] }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        let sql = """
            select id from threads
            where archived = 0 and updated_at >= ?
              and coalesce(thread_source, 'user') not in ('subagent', 'guardian_review')
            order by updated_at desc limit 20
            """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int64(st, 1, Int64(Date().timeIntervalSince1970 - seconds))
        var ids: [String] = []
        while sqlite3_step(st) == SQLITE_ROW, let c = sqlite3_column_text(st, 0) { ids.append(String(cString: c)) }
        sqlite3_finalize(st)
        return ids.map { thread($0) }
    }

    private func lookup(_ id: String) -> Thread {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return Thread(id: id, title: Self.untitled)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        var current = id
        for _ in 0..<8 {
            guard let parent = string(db, "select parent_thread_id from thread_spawn_edges where child_thread_id = ?", current) else { break }
            current = parent
        }
        let sql = """
            select coalesce(nullif(trim(name), ''), nullif(trim(title), ''), nullif(trim(preview), ''), nullif(trim(first_user_message), ''))
            from threads where id = ?
            """
        guard let raw = string(db, sql, current) else { return Thread(id: current, title: Self.untitled) }
        var line = raw.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if line.hasPrefix("#") { line = Self.untitled }
        if line.count > 60 { line = String(line.prefix(60)) + "…" }
        return Thread(id: current, title: line.isEmpty ? Self.untitled : line)
    }

    private func string(_ db: OpaquePointer?, _ sql: String, _ arg: String) -> String? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(st, 1, arg, -1, transient)
        guard sqlite3_step(st) == SQLITE_ROW, let c = sqlite3_column_text(st, 0) else { return nil }
        return String(cString: c)
    }
}
