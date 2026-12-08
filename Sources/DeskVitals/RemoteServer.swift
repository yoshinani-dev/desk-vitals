import Darwin
import Foundation

/// Tailscale の中にいるほかのマシンへ、このマシンの値を JSON で見せる。
/// Tailscale のアドレス（100.64.0.0/10）にだけ待ち受けるので、LAN やインターネットからは届かない。
/// 右クリックのメニューでオンにしたときだけ動く。
final class RemoteServer {
    static let port: UInt16 = 47800

    /// 返す JSON を作る（メインスレッドで呼ぶ）
    var provide: (() -> Data?)?
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private(set) var address: String?
    private let io = DispatchQueue(label: "desk-vitals.server", qos: .utility)

    var enabled = false {
        didSet { enabled ? start() : stop() }
    }

    /// Tailscale のアドレスが後から付いたり変わったりするので、ときどき呼んで待ち受けをやり直す
    func refresh() {
        guard enabled else { return }
        if Self.tailscaleIPv4() != address { stop(); start() }
    }

    // Network.framework の NWListener では接続を受けられなかったので、BSD ソケットで待ち受ける
    private func start() {
        guard fd < 0, let ip = Self.tailscaleIPv4() else { return }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.port.bigEndian
        inet_pton(AF_INET, ip, &addr.sin_addr)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0 && listen(s, 16) == 0
        guard ok else { close(s); return }
        _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL) | O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: io)
        src.setEventHandler { [weak self] in self?.accept(on: s) }
        src.setCancelHandler { close(s) }
        src.resume()
        fd = s
        source = src
        address = ip
    }

    private func stop() {
        source?.cancel()
        source = nil
        fd = -1
        address = nil
    }

    private func accept(on s: Int32) {
        while true {
            var peer = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let c = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(s, $0, &len) }
            }
            if c < 0 { return }
            // Tailscale の外からの接続は受けない（待ち受けが Tailscale のアドレスだけなので、念のため）
            let raw = withUnsafeBytes(of: peer.sin_addr.s_addr) { Data($0) }
            guard Self.isTailscale(raw) else { close(c); continue }
            handle(c)
        }
    }

    private func handle(_ c: Int32) {
        var on: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) & ~O_NONBLOCK)
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(c, &buf, buf.count)
        let req = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
        var body = Data("not found\n".utf8)
        var status = "404 Not Found"
        if req.hasPrefix("GET /vitals"), let d = DispatchQueue.main.sync(execute: { provide?() }) {
            status = "200 OK"; body = d
        }
        var head = "HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        let out = Data(head.utf8) + body
        out.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                let w = write(c, p.baseAddress! + off, p.count - off)
                if w <= 0 { break }
                off += w
            }
        }
        close(c)
    }

    // MARK: - Tailscale のアドレス

    /// 100.64.0.0/10（Tailscale が使う CGNAT の範囲）か
    static func isTailscale(_ raw: Data) -> Bool {
        raw.count == 4 && raw[raw.startIndex] == 100 && (raw[raw.startIndex + 1] & 0xC0) == 64
    }

    /// このマシンの Tailscale の IPv4 アドレス。Tailscale が動いていなければ nil
    static func tailscaleIPv4() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = p {
            defer { p = ifa.pointee.ifa_next }
            guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let bytes = withUnsafeBytes(of: addr) { Data($0) }   // ネットワークバイトオーダーのまま
            guard isTailscale(bytes) else { continue }
            return bytes.map(String.init).joined(separator: ".")
        }
        return nil
    }
}
