import Darwin
import Foundation

struct ProcSample {
    var pid: pid_t
    var ppid: pid_t
    var group: String       // まとめる単位の名前（node / claude / Google Chrome など）
    var name: String        // 実行ファイル名
    var memory: UInt64      // 自分のプロセスは phys_footprint（アクティビティモニタの「メモリ」）、root などは ps の RSS
    var cpu: Double         // 1コア = 100%
    var own: Bool           // 自分のユーザーのプロセスか（案件の割り当て対象）
}

struct ProcGroup {
    var name: String
    var count = 0
    var memory: UInt64 = 0
    var cpu: Double = 0
}

/// 自分のプロセスは proc_pid_rusage で直接読む（外部コマンドなし）。
/// root など他ユーザーのプロセスは読めないので、setuid の /bin/ps を間隔を空けて呼んで補う。
final class ProcessScanner {
    private var lastCPU: [pid_t: (cpuNs: UInt64, at: UInt64)] = [:]
    private var nameCache: [pid_t: (group: String, name: String)] = [:]
    private var nameCacheAt: UInt64 = 0
    private var psStats: [pid_t: (cpu: Double, rss: UInt64)] = [:]
    private var psAt: UInt64 = 0
    private let psInterval: UInt64
    private let timebase: (numer: UInt64, denom: UInt64)
    private var pidBuffer = [pid_t](repeating: 0, count: 4096)

    init(psIntervalSeconds: Double = 15) {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        timebase = (UInt64(tb.numer), UInt64(tb.denom))
        psInterval = UInt64(psIntervalSeconds * 1e9)
    }

    func scan() -> [ProcSample] {
        let now = DispatchTime.now().uptimeNanoseconds
        if now &- psAt >= psInterval || psAt == 0 {
            psStats = Self.readPS()
            psAt = now
        }
        if now &- nameCacheAt > 120_000_000_000 {   // exec で名前が変わることがあるので2分ごとに捨てる
            nameCache.removeAll(keepingCapacity: true)
            nameCacheAt = now
        }

        var n = Int(proc_listallpids(nil, 0))
        if n + 64 > pidBuffer.count { pidBuffer = [pid_t](repeating: 0, count: n + 256) }
        n = Int(proc_listallpids(&pidBuffer, Int32(pidBuffer.count * MemoryLayout<pid_t>.size)))
        let myUID = getuid()

        var out: [ProcSample] = []
        out.reserveCapacity(n)
        var seen: [pid_t: (cpuNs: UInt64, at: UInt64)] = [:]
        seen.reserveCapacity(n)

        for i in 0..<max(0, n) {
            let pid = pidBuffer[i]
            guard pid > 0 else { continue }
            var si = proc_bsdshortinfo()
            guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 1, &si, Int32(MemoryLayout<proc_bsdshortinfo>.size)) > 0 else { continue }
            let names = nameFor(pid: pid, shortInfo: &si)

            var ri = rusage_info_v2()
            let ok = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
            } == 0
            var memory: UInt64 = 0
            var cpu: Double = 0
            if ok {
                memory = ri.ri_phys_footprint
                let cpuNs = (ri.ri_user_time + ri.ri_system_time) * timebase.numer / timebase.denom
                if let prev = lastCPU[pid], now > prev.at {
                    cpu = Double(cpuNs &- prev.cpuNs) / Double(now - prev.at) * 100
                    if cpu < 0 || cpu > 10_000 { cpu = 0 }
                }
                seen[pid] = (cpuNs, now)
            } else if let ps = psStats[pid] {
                memory = ps.rss
                cpu = ps.cpu
            }
            out.append(ProcSample(pid: pid, ppid: pid_t(bitPattern: si.pbsi_ppid), group: names.group, name: names.name,
                                  memory: memory, cpu: cpu, own: si.pbsi_uid == myUID))
        }
        lastCPU = seen
        for pid in nameCache.keys where seen[pid] == nil && psStats[pid] == nil { nameCache[pid] = nil }
        return out
    }

    private func nameFor(pid: pid_t, shortInfo si: inout proc_bsdshortinfo) -> (group: String, name: String) {
        if let c = nameCache[pid] { return c }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var path = ""
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 { path = String(cString: buf) }
        var name = (path as NSString).lastPathComponent
        if name.isEmpty {
            name = withUnsafePointer(to: &si.pbsi_comm) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { String(cString: $0) }
            }
        }
        let r = (Self.groupName(path: path, fallback: name), name)
        nameCache[pid] = r
        return r
    }

    /// .app の中にある実行ファイルは、いちばん外側の .app の名前でまとめる
    /// （Chrome のヘルパーやレンダラーは「Google Chrome」に、Codex のレンダラーは「ChatGPT」に入る）。
    static func groupName(path: String, fallback: String) -> String {
        if let r = path.range(of: ".app/") {
            let app = (String(path[..<r.lowerBound]) as NSString).lastPathComponent
            if !app.isEmpty { return app }
        }
        return fallback
    }

    static func readPS() -> [pid_t: (cpu: Double, rss: UInt64)] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-Axo", "pid=,%cpu=,rss="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var result: [pid_t: (cpu: Double, rss: UInt64)] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            let f = line.split(separator: UInt8(ascii: " "))
            guard f.count >= 3,
                  let pid = pid_t(String(decoding: f[0], as: UTF8.self)),
                  let cpu = Double(String(decoding: f[1], as: UTF8.self)),
                  let rss = UInt64(String(decoding: f[2], as: UTF8.self)) else { continue }
            result[pid] = (cpu, rss * 1024)
        }
        return result
    }

    static func group(_ procs: [ProcSample]) -> [ProcGroup] {
        var d: [String: ProcGroup] = [:]
        for p in procs {
            var g = d[p.group] ?? ProcGroup(name: p.group)
            g.count += 1
            g.memory += p.memory
            g.cpu += p.cpu
            d[p.group] = g
        }
        return Array(d.values)
    }
}
