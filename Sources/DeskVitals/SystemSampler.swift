import Darwin
import Foundation

/// 全体の数値。すべてバイト（容量）か % で持つ。
struct SystemSnapshot {
    var cpuPercent: Double = 0          // 全コア合計を 0〜100 に正規化
    var load: [Double] = [0, 0, 0]
    var ncpu: Int = 1
    var memTotal: UInt64 = 0
    var memUsed: UInt64 = 0             // アクティビティモニタの「使用済みメモリ」= App + 確保 + 圧縮
    var memApp: UInt64 = 0
    var memWired: UInt64 = 0
    var memCompressed: UInt64 = 0
    var memCached: UInt64 = 0
    var pressureLevel: Int = 1          // kern.memorystatus_vm_pressure_level: 1 正常 / 2 警告 / 4 危険
    var swapTotal: UInt64 = 0
    var swapUsed: UInt64 = 0
    var diskTotal: UInt64 = 0
    var diskFree: UInt64 = 0            // df の Avail と同じ（f_bavail）
    var netIn: Double = 0               // 受信（バイト/秒）。有線・Wi-Fi（en*）の合計
    var netOut: Double = 0              // 送信（バイト/秒）
}

/// sysctl と Mach の API だけで読む。外部コマンドは起動しない。
final class SystemSampler {
    private let host = mach_host_self()
    private var prevTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?
    private let pageSize = UInt64(sysconf(_SC_PAGESIZE))
    private let memTotal: UInt64 = sysctlValue("hw.memsize") ?? 0
    private let ncpu: Int = Int(sysctlValue("hw.ncpu") as Int32? ?? 1)
    private var prevNet: (rx: UInt64, tx: UInt64, at: TimeInterval)?
    let diskPath: String

    init(diskPath: String = "/System/Volumes/Data") {
        self.diskPath = diskPath
        _ = cpuPercent()   // 初回の差分の起点を作る
        _ = netRate()
    }

    func sample() -> SystemSnapshot {
        var s = SystemSnapshot()
        s.ncpu = ncpu
        s.cpuPercent = cpuPercent()
        var la = [Double](repeating: 0, count: 3)
        if getloadavg(&la, 3) == 3 { s.load = la }

        s.memTotal = memTotal
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let app = UInt64(vm.internal_page_count) &- UInt64(vm.purgeable_count)
            s.memApp = app * pageSize
            s.memWired = UInt64(vm.wire_count) * pageSize
            s.memCompressed = UInt64(vm.compressor_page_count) * pageSize
            s.memCached = (UInt64(vm.external_page_count) + UInt64(vm.purgeable_count)) * pageSize
            s.memUsed = s.memApp + s.memWired + s.memCompressed
        }
        s.pressureLevel = Int(sysctlValue("kern.memorystatus_vm_pressure_level") as Int32? ?? 1)

        var xsw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &xsw, &size, nil, 0) == 0 {
            s.swapTotal = xsw.xsu_total
            s.swapUsed = xsw.xsu_used
        }

        var fs = statfs()
        if statfs(diskPath, &fs) == 0 {
            s.diskTotal = UInt64(fs.f_blocks) * UInt64(fs.f_bsize)
            s.diskFree = UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
        }
        (s.netIn, s.netOut) = netRate()
        return s
    }

    /// 前回からの差分で速度を出す。初回は 0。
    private func netRate() -> (Double, Double) {
        let now = ProcessInfo.processInfo.systemUptime
        let c = netCounters()
        defer { prevNet = (c.rx, c.tx, now) }
        guard let p = prevNet, now - p.at > 0.5, c.rx >= p.rx, c.tx >= p.tx else { return (0, 0) }
        let dt = now - p.at
        return (Double(c.rx - p.rx) / dt, Double(c.tx - p.tx) / dt)
    }

    /// 物理インターフェース（en0 など）の送受信バイトの累計。
    /// utun（Tailscale・VPN）は en* の中を通る分と重なるので数えない。
    /// getifaddrs の if_data は 32 ビットで 4GB ごとに戻るので、64 ビットの NET_RT_IFLIST2 を読む。
    private func netCounters() -> (rx: UInt64, tx: UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return (0, 0) }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return (0, 0) }
        var rx: UInt64 = 0, tx: UInt64 = 0
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
        buf.withUnsafeBytes { raw in
            var off = 0
            while off + MemoryLayout<if_msghdr>.size <= len {
                let h = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr.self)
                let n = Int(h.ifm_msglen)
                if n == 0 { break }
                if Int32(h.ifm_type) == RTM_IFINFO2, off + MemoryLayout<if_msghdr2>.size <= len {
                    let m = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr2.self)
                    if m.ifm_flags & IFF_UP != 0, if_indextoname(UInt32(m.ifm_index), &name) != nil,
                       String(cString: name).hasPrefix("en") {
                        rx += m.ifm_data.ifi_ibytes
                        tx += m.ifm_data.ifi_obytes
                    }
                }
                off += n
            }
        }
        return (rx, tx)
    }

    private func cpuPercent() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let t = (user: UInt64(info.cpu_ticks.0), system: UInt64(info.cpu_ticks.1),
                 idle: UInt64(info.cpu_ticks.2), nice: UInt64(info.cpu_ticks.3))
        defer { prevTicks = t }
        guard let p = prevTicks else { return 0 }
        let busy = Double((t.user &- p.user) + (t.system &- p.system) + (t.nice &- p.nice))
        let total = busy + Double(t.idle &- p.idle)
        return total > 0 ? busy / total * 100 : 0
    }
}

func sysctlValue<T>(_ name: String) -> T? {
    let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
    defer { value.deallocate() }
    var size = MemoryLayout<T>.size
    return sysctlbyname(name, value, &size, nil, 0) == 0 ? value.pointee : nil
}
