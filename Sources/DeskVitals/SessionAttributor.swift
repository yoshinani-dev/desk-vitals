import Darwin
import Foundation
import SQLite3

struct SessionUsage {
    enum Kind { case claude, codex }
    /// 作業中か待機中か。CLI とアプリが自分で書いている記録から読む（CPU からは推測しない）。読めなければ unknown
    enum Activity: String { case working, waiting, unknown }
    var kind: Kind
    var label: String
    var rootPID: pid_t
    var count = 0
    var memory: UInt64 = 0
    var cpu: Double = 0
    var activity = Activity.unknown
}

/// セッションの件数。一覧の行数の上限に関係なく、数えた全部から作る。
struct SessionCounts {
    var claude = 0, codex = 0
    var claudeWorking = 0, codexWorking = 0
    var waiting = 0, unknown = 0
    var total: Int { claude + codex }
    var working: Int { claudeWorking + codexWorking }

    init(_ sessions: [SessionUsage]) {
        for s in sessions {
            let isWorking = s.activity == .working
            if s.kind == .claude { claude += 1; if isWorking { claudeWorking += 1 } }
            else { codex += 1; if isWorking { codexWorking += 1 } }
            if s.activity == .waiting { waiting += 1 }
            if s.activity == .unknown { unknown += 1 }
        }
    }
}

/// Claude Code と Codex のセッションごとに、子プロセス（MCP サーバー・dev サーバー・テストなど）まで含めて集計する。
///
/// - Claude: `claude` のプロセス1つが1セッション。`~/.claude/sessions/<pid>.json` か `--resume=<ID>` の ID と作業ディレクトリから、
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
    private var claudeStatus = ClaudeStatus()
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
                // 新しい版は引数に --resume を出さないので、CLI が書いている記録の ID を先に使う
                let title = titles.title(cliSessionID: claudeStatus.sessionID(p.pid) ?? resume, cwd: cwd) ?? place(cwd)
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
        knownPIDs = Self.sessionPIDs(procs)
        refreshedAt = Date()
    }

    private var knownPIDs: Set<pid_t> = []
    private var refreshedAt = Date.distantPast
    private static func sessionPIDs(_ procs: [ProcSample]) -> Set<pid_t> {
        Set(procs.lazy.filter { $0.own && ($0.name == "claude" || $0.name == "codex") }.map(\.pid))
    }

    /// 前回の割り当てのあとに claude / codex のプロセスが増えたか。
    /// 5分ごとの割り当てを待つと、始めたばかりのセッションが件数に入らないので、見つけたら早めにやり直す（最短30秒おき）
    func hasNewSessions(_ procs: [ProcSample]) -> Bool {
        Date().timeIntervalSince(refreshedAt) >= 30 && !Self.sessionPIDs(procs).isSubset(of: knownPIDs)
    }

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
        // コマンドを実行していないスレッドは、メモリが app-server の中にあって分けられない。数値なしで名前だけ出す。
        // キーがスレッドの ID なので、プロセスのあるスレッドと二重には数えない
        for t in codexThreads.recent(within: Self.codexRecentWindow) where d["codex:thread:\(t.id)"] == nil {
            d["codex:thread:\(t.id)"] = SessionUsage(kind: .codex, label: t.title, rootPID: 0)
        }
        codexApp = app.count > 0 ? app : nil
        let threadPrefix = "codex:thread:"
        for (key, u) in d {
            if u.kind == .claude {
                d[key]?.activity = claudeStatus.activity(u.rootPID)
            } else if key.hasPrefix(threadPrefix) {
                d[key]?.activity = codexThreads.activity(String(key.dropFirst(threadPrefix.count)))
            }   // ターミナルの codex は、どのスレッドを動かしているか分からないので unknown のまま
        }
        let alive = Set(d.values.map(\.rootPID))
        claudeStatus.forget(except: alive)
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

/// Claude Code が自分で書く `~/.claude/sessions/<pid>.json` の status から、作業中かどうかを読む。
/// status は返事の途中（API の応答待ちやコマンドの実行中を含む）が busy、入力待ちが idle、許可などの返事待ちが waiting。
/// ファイルは状態が変わったときだけ書き換わるので、更新時刻が同じなら読み直さない。
struct ClaudeStatus {
    private struct File: Decodable { var pid: pid_t; var status: String?; var sessionId: String? }
    private var cache: [pid_t: (mtime: timespec, activity: SessionUsage.Activity, sessionID: String?)] = [:]
    private let dir = NSHomeDirectory() + "/.claude/sessions/"

    /// CLI のセッション ID。デスクトップアプリの記録の cliSessionId と同じ値
    mutating func sessionID(_ pid: pid_t) -> String? {
        _ = activity(pid)
        return cache[pid]?.sessionID
    }

    mutating func activity(_ pid: pid_t) -> SessionUsage.Activity {
        let path = dir + "\(pid).json"
        var st = stat()
        guard stat(path, &st) == 0 else { cache[pid] = nil; return .unknown }
        let m = st.st_mtimespec
        if let c = cache[pid], c.mtime.tv_sec == m.tv_sec, c.mtime.tv_nsec == m.tv_nsec { return c.activity }
        // 書き換えの途中で読めなかったときは覚えず、次の測定で読み直す
        guard let data = FileManager.default.contents(atPath: path),
              let f = try? JSONDecoder().decode(File.self, from: data), f.pid == pid else { return .unknown }
        let a: SessionUsage.Activity
        switch f.status {
        case "busy": a = .working
        case "idle", "waiting": a = .waiting
        default: a = .unknown
        }
        cache[pid] = (m, a, f.sessionId)
        return a
    }

    mutating func forget(except alive: Set<pid_t>) {
        for pid in cache.keys where !alive.contains(pid) { cache[pid] = nil }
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

    /// 8秒ごとに引くので、接続は開いたまま使い回す（開くたびに表の定義を読み直すほうが、引くより重い）。
    /// ファイルが置き換わったら開き直す
    private var db: OpaquePointer?
    private var dbInode: ino_t = 0

    private mutating func open() -> OpaquePointer? {
        var st = stat()
        let exists = stat(path, &st) == 0
        if let db, exists, st.st_ino == dbInode { return db }
        sqlite3_close(db)
        db = nil
        guard exists else { return nil }
        var new: OpaquePointer?
        guard sqlite3_open_v2(path, &new, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(new); return nil }
        sqlite3_busy_timeout(new, 200)
        sqlite3_exec(new, "pragma cache_size = -256", nil, nil, nil)
        db = new
        dbInode = st.st_ino
        return new
    }

    // MARK: 作業中かどうか

    /// スレッドの記録（rollout）をどこまで読んだかと、最後に見た開始・終了
    private struct Rollout { var path: String; var offset: UInt64 = 0; var activity = SessionUsage.Activity.unknown }
    private var rollouts: [String: Rollout] = [:]
    private static let tail: UInt64 = 256 * 1024
    private static let started = Data(#""type":"event_msg","payload":{"type":"task_started""#.utf8)
    private static let finished = ["task_complete", "turn_aborted"].map { Data("\"type\":\"event_msg\",\"payload\":{\"type\":\"\($0)\"".utf8) }

    /// 記録の最後のターンが、始まったまま（作業中）か、終わったか（待機中）。
    /// 最初は末尾の 256KB だけを読み、次からは増えた分だけを読む。
    mutating func activity(_ id: String) -> SessionUsage.Activity {
        guard var r = rollouts[id] ?? rolloutPath(id).map({ Rollout(path: $0) }) else { return .unknown }
        var st = stat()
        guard stat(r.path, &st) == 0 else { rollouts[id] = nil; return .unknown }
        let size = UInt64(st.st_size)
        if size < r.offset { r = Rollout(path: r.path) }   // 書き直された
        if size > r.offset, let h = FileHandle(forReadingAtPath: r.path) {
            defer { try? h.close() }
            let from = size - r.offset > Self.tail ? size - Self.tail : r.offset
            try? h.seek(toOffset: from)
            // 書きかけの行は次に読む
            if let data = try? h.read(upToCount: Int(size - from)), let nl = data.lastIndex(of: UInt8(ascii: "\n")) {
                let start = data.range(of: Self.started, options: .backwards)?.lowerBound
                let end = Self.finished.compactMap { data.range(of: $0, options: .backwards)?.lowerBound }.max()
                switch (start, end) {
                case let (s?, e?): r.activity = s > e ? .working : .waiting
                case (_?, nil): r.activity = .working
                case (nil, _?): r.activity = .waiting
                case (nil, nil):
                    // 終わったターンの記録は末尾にあるので、末尾 256KB に無ければターンの途中。
                    // 小さいファイルを全部読んでも無ければ、分からない
                    if from > r.offset { r.activity = .working }
                }
                r.offset = from + UInt64(nl - data.startIndex) + 1
            }
        }
        if rollouts.count > 500 { rollouts.removeAll() }
        rollouts[id] = r
        return r.activity
    }

    private mutating func rolloutPath(_ id: String) -> String? {
        guard let db = open() else { return nil }
        return string(db, "select rollout_path from threads where id = ?", id)
    }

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
        guard let db = open() else { return [] }
        // archived の前の + は、archived の索引（ほぼ全件に当たる）ではなく updated_at の索引を使わせるため
        let sql = """
            select id from threads
            where +archived = 0 and updated_at >= ?
              and coalesce(thread_source, 'user') not in ('subagent', 'guardian_review')
            order by updated_at desc limit 200
            """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int64(st, 1, Int64(Date().timeIntervalSince1970 - seconds))
        var ids: [String] = []
        while sqlite3_step(st) == SQLITE_ROW, let c = sqlite3_column_text(st, 0) { ids.append(String(cString: c)) }
        sqlite3_finalize(st)
        return ids.map { thread($0) }
    }

    private mutating func lookup(_ id: String) -> Thread {
        guard let db = open() else { return Thread(id: id, title: Self.untitled) }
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
