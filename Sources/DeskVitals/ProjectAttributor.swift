import Darwin
import Foundation

struct ProjectUsage {
    var name: String
    var count = 0
    var memory: UInt64 = 0
    var cpu: Double = 0
}

/// プロセスを ~/Development 以下の案件に割り当てる。
/// 作業ディレクトリ（lsof -d cwd 相当）→ コマンドライン → 親プロセス の順に見る。
/// 作業ディレクトリとコマンドラインを読むのは `refresh` のときだけで、毎回の集計は pid の対応表を引くだけ。
final class ProjectAttributor {
    private let devRoot = NSHomeDirectory() + "/Development/"
    private var assigned: [pid_t: String] = [:]
    private(set) var refreshedAt: Date?

    /// 自分のプロセスについて作業ディレクトリとコマンドラインを読み直す。
    func refresh(_ procs: [ProcSample]) {
        var next: [pid_t: String] = [:]
        var argBuf = [CChar](repeating: 0, count: 256 * 1024)
        for p in procs where p.own {
            if let proj = projectFromCwd(p.pid) ?? projectFromArgs(p.pid, &argBuf) {
                next[p.pid] = proj
            }
        }
        assigned = next
        refreshedAt = Date()
    }

    /// 現在の値で案件ごとに集計する。前回の refresh 後に生まれたプロセスは親から引き継ぐ。
    func usage(_ procs: [ProcSample]) -> [ProjectUsage] {
        var parent: [pid_t: pid_t] = [:]
        parent.reserveCapacity(procs.count)
        for p in procs { parent[p.pid] = p.ppid }
        var d: [String: ProjectUsage] = [:]
        for p in procs where p.own {
            var pid = p.pid
            var proj: String?
            for _ in 0..<32 {
                if let a = assigned[pid] { proj = a; break }
                // 割り当てが無ければ親をたどる（claude の子の MCP サーバーなどは作業ディレクトリが / のことが多い）
                guard let pp = parent[pid], pp > 1 else { break }
                pid = pp
            }
            guard let name = proj else { continue }
            var u = d[name] ?? ProjectUsage(name: name)
            u.count += 1
            u.memory += p.memory
            u.cpu += p.cpu
            d[name] = u
        }
        return Array(d.values)
    }

    private func projectFromCwd(_ pid: pid_t) -> String? {
        ProcArgs.cwd(pid).flatMap(project(inPath:))
    }

    private func projectFromArgs(_ pid: pid_t, _ buf: inout [CChar]) -> String? {
        for a in ProcArgs.read(pid, &buf) { if let p = project(inPath: a) { return p } }
        return nil
    }

    /// `~/Development/yoshinani/<p>` → `<p>`、`sandbox/<p>` → `sandbox/<p>`、
    /// `clients/<c>/<p>` → `<c>/<p>`。`.claude/worktrees/<w>` の中なら ` ⎇<w>` を付ける。
    func project(inPath path: String) -> String? {
        guard let r = path.range(of: devRoot) else { return nil }
        // 引数の中に埋め込まれたパス（Codex の `-c sandbox…={"/Users/…/yoshinani" = "write", …}` など）は、
        // 引用符や区切りの手前までをパスとみなす
        let tail = path[r.upperBound...]
        let end = tail.firstIndex { "\"',;{}[]".contains($0) } ?? tail.endIndex
        let rest = tail[..<end].split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard rest.count >= 2 else { return nil }
        var name: String
        var idx: Int
        switch rest[0] {
        case "yoshinani": name = rest[1]; idx = 2
        case "clients":
            guard rest.count >= 3 else { return nil }
            name = rest[1] + "/" + rest[2]; idx = 3
        default: name = rest[0] + "/" + rest[1]; idx = 2
        }
        if name.hasSuffix(".md") || name.hasSuffix(".code-workspace") || name.hasPrefix(".") { return nil }
        if rest.count > idx + 2, rest[idx] == ".claude", rest[idx + 1] == "worktrees" {
            name += " ⎇" + rest[idx + 2]
        }
        return name
    }
}

enum ProcArgs {
    /// 実行パスと引数（環境変数は含めない）。読めなければ空。
    static func read(_ pid: pid_t, _ buf: inout [CChar]) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buf.count
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        // 先頭4バイトは argc。その後ろは NUL 区切りの実行パス・引数・環境変数。
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var out: [String] = []
        var i = 4
        while i < size, out.count <= Int(argc) {
            while i < size, buf[i] == 0 { i += 1 }
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            guard i > start else { break }
            out.append(buf[start..<i].withUnsafeBufferPointer {
                String(decoding: UnsafeRawBufferPointer($0), as: UTF8.self)
            })
        }
        return out
    }

    /// 環境変数 `key` の値。読めなければ nil。
    static func env(_ pid: pid_t, _ key: String, _ buf: inout [CChar]) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buf.count
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        let prefix = Array((key + "=").utf8).map { CChar(bitPattern: $0) }
        var seen = 0
        var i = 4
        while i < size {
            while i < size, buf[i] == 0 { i += 1 }
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            guard i > start else { break }
            seen += 1
            // 1つ目は実行パス、続く argc 個が引数、その後ろが環境変数
            guard seen > argc + 1, i - start > prefix.count,
                  buf[start..<start + prefix.count].elementsEqual(prefix) else { continue }
            return buf[(start + prefix.count)..<i].withUnsafeBufferPointer {
                String(decoding: UnsafeRawBufferPointer($0), as: UTF8.self)
            }
        }
        return nil
    }

    static func cwd(_ pid: pid_t) -> String? {
        var vi = proc_vnodepathinfo()
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vi, Int32(MemoryLayout<proc_vnodepathinfo>.size)) > 0 else { return nil }
        return withUnsafePointer(to: &vi.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }
}
