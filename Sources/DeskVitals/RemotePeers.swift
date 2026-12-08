import Foundation

/// Tailscale でつながったほかのマシン（Windows や Mac mini）の値を集める。
/// - どのマシンがいるかは、Tailscale の CLI（`tailscale status --json`）に1分に1回だけ聞く
/// - 値は、相手の Desk Vitals（Windows は desk-vitals-agent）が `http://<Tailscale のアドレス>:47800/vitals` で返す JSON を取る
final class RemotePeers {
    struct Peer {
        var name: String
        var os: String
        var ip: String
        var online: Bool
        var direct: Bool          // 直接つながっているか（false なら DERP の中継）
        var relay: String
        var lastSeen: Date?
        var snap: WidgetSnapshot?
        var fetchedAt: Date?
        var error: String?
    }

    private(set) var peers: [Peer] = []
    /// 表示を描き直してほしいとき（値が届いたとき）に呼ぶ
    var onChange: (() -> Void)?

    private var listedAt = Date.distantPast
    private var listing = false
    private var fetching: Set<String> = []
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 3
        c.timeoutIntervalForResource = 4
        c.httpMaximumConnectionsPerHost = 1
        c.connectionProxyDictionary = [:]   // Tailscale のアドレスにプロキシを通さない
        return URLSession(configuration: c)
    }()

    /// Tailscale の CLI。アプリ版は本体の実行ファイルが CLI を兼ねている
    static let cli: String? = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }

    var available: Bool { Self.cli != nil }

    /// 表示を更新するたびに呼ぶ。マシンの一覧は1分ごと、値は呼ばれるたびに取りに行く（届いたら onChange）。
    func update() {
        guard available else { return }
        if Date().timeIntervalSince(listedAt) >= 60, !listing {
            listing = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let list = Self.listPeers()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.listing = false
                    self.listedAt = Date()
                    if let list { self.merge(list) }
                    self.fetchAll()
                }
            }
        } else {
            fetchAll()
        }
    }

    private func merge(_ list: [Peer]) {
        let old = Dictionary(peers.map { ($0.ip, $0) }, uniquingKeysWith: { a, _ in a })
        peers = list.map { p in
            var p = p
            if let o = old[p.ip] {
                p.snap = o.snap; p.fetchedAt = o.fetchedAt; p.error = o.error
                if p.os.isEmpty { p.name = o.name; p.os = o.os }
            }
            return p
        }
        onChange?()
    }

    private func fetchAll() {
        for p in peers where p.online && !fetching.contains(p.ip) {
            guard let url = URL(string: "http://\(p.ip):\(RemoteServer.port)/vitals") else { continue }
            fetching.insert(p.ip)
            let ip = p.ip
            session.dataTask(with: url) { [weak self] data, resp, err in
                var snap: WidgetSnapshot?
                var msg: String?
                if let data, (resp as? HTTPURLResponse)?.statusCode == 200 {
                    let d = JSONDecoder()
                    d.dateDecodingStrategy = .secondsSince1970
                    do { snap = try d.decode(WidgetSnapshot.self, from: data) } catch { msg = "値を読めない" }
                } else {
                    switch (err as? URLError)?.code {
                    case .cannotConnectToHost?: msg = "Desk Vitals が動いていない"
                    case .timedOut?: msg = "応答なし（ファイアウォール？）"
                    case nil: msg = "応答なし"
                    default: msg = "つながらない"
                    }
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.fetching.remove(ip)
                    guard let i = self.peers.firstIndex(where: { $0.ip == ip }) else { return }
                    if let snap {
                        self.peers[i].snap = snap
                        if self.peers[i].os.isEmpty {   // 足したアドレスは、相手が名乗った名前で出す
                            self.peers[i].name = snap.host ?? ip
                            self.peers[i].os = snap.os ?? ""
                        }
                        self.peers[i].fetchedAt = Date()
                        self.peers[i].error = nil
                    } else {
                        self.peers[i].error = msg
                    }
                    self.onChange?()
                }
            }.resume()
        }
    }

    // MARK: - tailscale status --json

    private struct Status: Decodable {
        struct Node: Decodable {
            var HostName: String?
            var DNSName: String?
            var OS: String?
            var TailscaleIPs: [String]?
            var Online: Bool?
            var CurAddr: String?
            var Relay: String?
            var LastSeen: String?
        }
        var Peer: [String: Node]?
    }

    /// 呼ぶのは1分に1回。パソコン（Windows・macOS・Linux）だけを返す（スマートフォンは値を出さないので除く）
    static func listPeers() -> [Peer]? {
        guard let cli else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = ["status", "--json"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let st = try? JSONDecoder().decode(Status.self, from: data) else { return nil }
        // 一覧に出ないアドレスを足す（`defaults write jp.co.yoshinani.desk-vitals extraPeers -array <IP>`。動作確認用）
        let extras = (UserDefaults.standard.stringArray(forKey: "extraPeers") ?? []).map {
            Peer(name: $0, os: "", ip: $0, online: true, direct: true, relay: "", lastSeen: nil,
                 snap: nil, fetchedAt: nil, error: nil)
        }
        let iso = ISO8601DateFormatter()
        let computers: Set<String> = ["windows", "macos", "linux"]
        return (st.Peer ?? [:]).values.compactMap { n -> Peer? in
            guard let os = n.OS, computers.contains(os.lowercased()),
                  let ip = n.TailscaleIPs?.first(where: { $0.contains(".") }) else { return nil }
            let name = n.HostName ?? n.DNSName?.split(separator: ".").first.map(String.init) ?? ip
            let pretty = ["windows": "Windows", "macos": "macOS", "linux": "Linux"][os.lowercased()] ?? os
            return Peer(name: name, os: pretty, ip: ip, online: n.Online ?? false,
                        direct: !(n.CurAddr ?? "").isEmpty, relay: n.Relay ?? "",
                        lastSeen: n.LastSeen.flatMap { iso.date(from: $0) },
                        snap: nil, fetchedAt: nil, error: nil)
        }.sorted { ($0.online ? 0 : 1, $0.name) < ($1.online ? 0 : 1, $1.name) } + extras
    }
}
