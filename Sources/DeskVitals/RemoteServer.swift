import Darwin
import Foundation
import Network

/// Tailscale の中にいるほかのマシンへ、このマシンの値を JSON で見せる。
/// Tailscale のアドレス（100.64.0.0/10）にだけ待ち受けるので、LAN やインターネットからは届かない。
/// 右クリックのメニューでオンにしたときだけ動く。
final class RemoteServer {
    static let port: UInt16 = 47800

    /// 返す JSON を作る（メインスレッドで呼ぶ）
    var provide: (() -> Data?)?
    private var listener: NWListener?
    private(set) var address: String?

    var enabled = false {
        didSet { enabled ? start() : stop() }
    }

    /// Tailscale のアドレスが後から付いたり変わったりするので、ときどき呼んで待ち受けをやり直す
    func refresh() {
        guard enabled else { return }
        if Self.tailscaleIPv4() != address { stop(); start() }
    }

    private func start() {
        guard listener == nil, let ip = Self.tailscaleIPv4(),
              let port = NWEndpoint.Port(rawValue: Self.port) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(ip), port: port)
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] c in self?.handle(c) }
        l.stateUpdateHandler = { [weak self] st in
            if case .failed = st { self?.stop() }
        }
        l.start(queue: .main)
        listener = l
        address = ip
    }

    private func stop() {
        listener?.cancel()
        listener = nil
        address = nil
    }

    private func handle(_ c: NWConnection) {
        // Tailscale の外からの接続は受けない（待ち受けが Tailscale のアドレスだけなので、念のため）
        if case let .hostPort(host, _) = c.endpoint, case let .ipv4(a) = host, !Self.isTailscale(a.rawValue) {
            c.cancel(); return
        }
        c.start(queue: .main)
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = req.split(separator: "\r\n").first ?? ""
            let body: Data
            let status: String
            if firstLine.hasPrefix("GET /vitals"), let d = self?.provide?() {
                status = "200 OK"; body = d
            } else {
                status = "404 Not Found"; body = Data("not found\n".utf8)
            }
            var head = "HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\n"
            head += "Content-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
            c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
        }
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
