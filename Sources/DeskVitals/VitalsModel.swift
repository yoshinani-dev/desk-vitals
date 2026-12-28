import Darwin
import Foundation

struct Alert {
    var text: String
    var critical: Bool
}

struct VitalsState {
    var system = SystemSnapshot()
    var topMemory: [ProcGroup] = []
    var topCPU: [ProcGroup] = []
    var projects: [ProjectUsage] = []
    var sessions: [SessionUsage] = []
    /// Codex アプリ全体（本体・内蔵ブラウザ・MCP など。スレッドに分けられない分）
    var codexApp: SessionUsage?
    var projectsAt: Date?
    var alerts: [Alert] = []
    var processCount = 0
    var updatedAt = Date()
    /// 通信速度の履歴（受信, 送信。バイト/秒）。古い順で最大 netHistoryMax 件
    var netHistory: [(Double, Double)] = []
    static let netHistoryMax = 75   // 4秒ごとで5分
}

/// 数値を集めて、表示用の状態と異常の目印を作る。
final class VitalsModel {
    let sampler = SystemSampler()
    let scanner = ProcessScanner()
    let projects = ProjectAttributor()
    lazy var sessions = SessionAttributor(projects: projects)
    /// 案件とセッションの割り当て（作業ディレクトリ・コマンドライン・セッション記録の読み直し）の間隔
    static let reassignEvery: TimeInterval = 300

    /// CPU を使い続けているプロセスの、使い始めた時刻
    private var busySince: [pid_t: Date] = [:]
    static let busyCPU = 80.0                 // 1コアの 80% 以上を
    static let busyMinutes = 5.0              // 5分以上続けたら知らせる
    static let bigProcess: UInt64 = 4 << 30   // 1プロセスで 4GB 以上

    private var lastProcs: [ProcSample] = []
    private var last = VitalsState()

    /// scanProcesses が false のときは全体の数値だけ測り直し、プロセスまわりは前回の値を使う。
    func tick(refreshProjects: Bool = false, scanProcesses: Bool = true) -> VitalsState {
        var st = last
        st.system = sampler.sample()
        st.updatedAt = Date()
        st.netHistory.append((st.system.netIn, st.system.netOut))
        if st.netHistory.count > VitalsState.netHistoryMax { st.netHistory.removeFirst(st.netHistory.count - VitalsState.netHistoryMax) }
        if scanProcesses || lastProcs.isEmpty {
            let procs = scanner.scan()
            lastProcs = procs
            st.processCount = procs.count

            let groups = ProcessScanner.group(procs)
            st.topMemory = Array(groups.sorted { $0.memory > $1.memory }.prefix(DisplaySettings.maxProcessRows))
            st.topCPU = Array(groups.filter { $0.cpu >= 1 }.sorted { $0.cpu > $1.cpu }.prefix(DisplaySettings.maxProcessRows))

            let stale = projects.refreshedAt.map { Date().timeIntervalSince($0) >= Self.reassignEvery } ?? true
            if refreshProjects || stale {
                projects.refresh(procs)
                sessions.refresh(procs)
            } else if sessions.hasNewSessions(procs) {
                sessions.refresh(procs)
            }
            st.projects = projects.usage(procs).sorted { $0.memory > $1.memory }
            st.sessions = sessions.usage(procs).sorted { $0.memory > $1.memory }
            st.codexApp = sessions.codexApp
            st.projectsAt = projects.refreshedAt
        }
        st.alerts = alerts(st.system, lastProcs)
        last = st
        return st
    }

    private func alerts(_ s: SystemSnapshot, _ procs: [ProcSample]) -> [Alert] {
        var a: [Alert] = []
        let now = Date()

        var next: [pid_t: Date] = [:]
        var busy: [(ProcSample, TimeInterval)] = []
        for p in procs where p.cpu >= Self.busyCPU {
            let since = busySince[p.pid] ?? now
            next[p.pid] = since
            let dur = now.timeIntervalSince(since)
            if dur >= Self.busyMinutes * 60 { busy.append((p, dur)) }
        }
        busySince = next
        for (p, dur) in busy.sorted(by: { $0.1 > $1.1 }).prefix(3) {
            a.append(Alert(text: "\(p.name) が CPU \(Int(p.cpu.rounded()))% を \(Fmt.duration(dur))使い続けている", critical: false))
        }

        // macOS のスワップは足りなくなると 1GB ずつ増えるので、確保された量に対する割合はいつも高く見える。
        // 割合ではなく、搭載メモリに対する量で知らせる（半分を超えたら注意、メモリと同じ量を超えたら危険）。
        if s.memTotal > 0 {
            let r = Double(s.swapUsed) / Double(s.memTotal)
            if r >= 0.5 {
                a.append(Alert(text: "スワップが多い（\(Fmt.gb(s.swapUsed))、メモリの \(Int(r * 100))%）", critical: r >= 1))
            }
        }
        if s.pressureLevel >= 4 {
            a.append(Alert(text: "メモリプレッシャーが危険", critical: true))
        } else if s.pressureLevel >= 2 {
            a.append(Alert(text: "メモリプレッシャーが警告", critical: false))
        }
        if s.load[0] >= Double(s.ncpu) * 3 {
            a.append(Alert(text: "ロードアベレージ \(Fmt.one(s.load[0]))（コア数 \(s.ncpu) の3倍以上）", critical: false))
        }
        if s.diskTotal > 0, s.diskFree < 30 << 30 || Double(s.diskFree) / Double(s.diskTotal) < 0.1 {
            a.append(Alert(text: "ストレージの空きが少ない（\(Fmt.gb(s.diskFree))）", critical: true))
        }
        for p in procs.filter({ $0.memory >= Self.bigProcess }).sorted(by: { $0.memory > $1.memory }).prefix(2) {
            a.append(Alert(text: "\(p.name) が1つで \(Fmt.gb(p.memory)) 使用中", critical: false))
        }
        return a
    }
}

enum Fmt {
    static func gb(_ b: UInt64) -> String {
        let g = Double(b) / 1_073_741_824
        return g >= 100 ? String(format: "%.0f GB", g) : String(format: "%.1f GB", g)
    }
    static func mem(_ b: UInt64) -> String {
        b >= 1 << 30 ? gb(b) : String(format: "%.0f MB", Double(b) / 1_048_576)
    }
    /// 通信速度（バイト/秒 → bps 表記。速度テストと同じ単位にそろえる）
    static func rate(_ bytesPerSec: Double) -> String {
        let b = bytesPerSec * 8
        if b >= 1e9 { return String(format: "%.1f Gbps", b / 1e9) }
        if b >= 1e7 { return String(format: "%.0f Mbps", b / 1e6) }
        if b >= 1e6 { return String(format: "%.1f Mbps", b / 1e6) }
        return String(format: "%.0f kbps", b / 1e3)
    }
    static func one(_ d: Double) -> String { String(format: "%.1f", d) }
    static func pct(_ d: Double) -> String { String(format: "%.0f%%", d) }
    static func duration(_ t: TimeInterval) -> String {
        let m = Int(t / 60)
        return m >= 60 ? "\(m / 60)時間\(m % 60)分" : "\(m)分"
    }
    static func time(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
    static func pressure(_ l: Int) -> String { l >= 4 ? "危険" : l >= 2 ? "警告" : "正常" }
}

extension VitalsState {
    /// `--once` で標準出力に出す内容（top / vm_stat / sysctl / df との突き合わせ用）
    var report: String {
        let s = system
        var lines = [
            "CPU      \(Fmt.one(s.cpuPercent))%  load \(s.load.map(Fmt.one).joined(separator: " "))  (\(s.ncpu) cores)",
            "Memory   used \(Fmt.gb(s.memUsed)) / \(Fmt.gb(s.memTotal))  app \(Fmt.gb(s.memApp))  wired \(Fmt.gb(s.memWired))  compressed \(Fmt.gb(s.memCompressed))  cached \(Fmt.gb(s.memCached))  pressure \(s.pressureLevel)",
            "Swap     \(Fmt.gb(s.swapUsed)) / \(Fmt.gb(s.swapTotal))  (\(s.swapUsed / 1_048_576)M / \(s.swapTotal / 1_048_576)M)",
            "Disk     free \(Fmt.gb(s.diskFree)) / \(Fmt.gb(s.diskTotal))",
            "Net      in \(Fmt.rate(s.netIn))  out \(Fmt.rate(s.netOut))",
            "Procs    \(processCount)",
            "-- top memory",
        ]
        lines += topMemory.map { "  \($0.name) ×\($0.count)  \(Fmt.mem($0.memory))  \(Fmt.pct($0.cpu))" }
        lines.append("-- top cpu")
        lines += topCPU.map { "  \($0.name) ×\($0.count)  \(Fmt.pct($0.cpu))  \(Fmt.mem($0.memory))" }
        lines.append("-- projects")
        lines += projects.map { "  \($0.name) ×\($0.count)  \(Fmt.mem($0.memory))  \(Fmt.pct($0.cpu))" }
        lines.append("-- sessions (pid / processes / memory / cpu)")
        if let a = codexApp { lines.append("  Codex アプリ全体（スレッドに分けられない分） ×\(a.count)  \(Fmt.mem(a.memory))  \(Fmt.pct(a.cpu))") }
        let c = SessionCounts(sessions)
        lines.append("  合計 \(c.total)（作業中 \(c.working)・待機中 \(c.waiting)・不明 \(c.unknown)）  Claude \(c.claude)（作業中 \(c.claudeWorking)）  Codex \(c.codex)（作業中 \(c.codexWorking)）")
        let mark: [SessionUsage.Activity: String] = [.working: "作業中", .waiting: "待機中", .unknown: "不明　"]
        lines += sessions.map { "  \(mark[$0.activity]!) " + ($0.count == 0 ? "[Codex] \($0.label)  （コマンド実行なし）" : "[\($0.kind == .claude ? "Claude" : "Codex")] \($0.label)  pid \($0.rootPID)  ×\($0.count)  \(Fmt.mem($0.memory))  \(Fmt.pct($0.cpu))") }
        lines.append("-- alerts")
        lines += alerts.map { "  \($0.critical ? "!!" : "!") \($0.text)" }
        return lines.joined(separator: "\n")
    }
}
