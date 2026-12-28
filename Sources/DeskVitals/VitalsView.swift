import AppKit

/// SwiftUI を使わず、NSView に直接文字と棒を描く（常駐のメモリを小さくするため）。
final class VitalsView: NSView {
    var state = VitalsState() { didSet { needsDisplay = true } }
    /// Tailscale でつながったほかのマシン
    var peers: [RemotePeers.Peer] = [] { didSet { needsDisplay = true } }
    var onClick: (() -> Void)?
    var onMenu: ((NSEvent) -> Void)?
    /// 高さや表示する項目が変わったとき（ウィンドウの大きさを合わせ直す）
    var onLayoutChange: (() -> Void)?

    /// 何をどれだけ出すか（右クリックのメニューと、下の端のドラッグで変える）
    var settings = DisplaySettings.load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            needsDisplay = true
            onLayoutChange?()
        }
    }

    static let width: CGFloat = 630
    private let pad: CGFloat = 12
    private let lh: CGFloat = 16

    private let label = NSFont.systemFont(ofSize: 11, weight: .medium)
    private let value = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private let big = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    private let huge = NSFont.monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
    private let small = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    private let head = NSFont.systemFont(ofSize: 10, weight: .semibold)

    private let fg = NSColor(white: 1, alpha: 0.92)
    private let dim = NSColor(white: 1, alpha: 0.55)
    private let track = NSColor(white: 1, alpha: 0.12)
    private let ok = NSColor(srgbRed: 0.35, green: 0.80, blue: 0.55, alpha: 1)
    private let warn = NSColor(srgbRed: 1.00, green: 0.72, blue: 0.25, alpha: 1)
    private let claudeTag = NSColor(srgbRed: 0.85, green: 0.55, blue: 0.40, alpha: 1)
    private let codexTag = NSColor(srgbRed: 0.55, green: 0.70, blue: 1.00, alpha: 1)
    private let bad = NSColor(srgbRed: 1.00, green: 0.38, blue: 0.35, alpha: 1)
    private let netIn = NSColor(srgbRed: 0.40, green: 0.70, blue: 1.00, alpha: 1)
    private let netOut = NSColor(srgbRed: 0.85, green: 0.60, blue: 1.00, alpha: 1)

    override var isFlipped: Bool { true }

    // MARK: - 名前を伏せる（スクリーンショットを人に見せる用）

    /// オンのとき、セッションのタイトルと案件名を「セッション 1」「案件 A」のような仮の名前にする。
    /// 同じものには起動中ずっと同じ仮名を使う。
    var anonymize = UserDefaults.standard.bool(forKey: "anonymize") { didSet { needsDisplay = true } }
    private var aliases: [String: String] = [:]
    private var aliasCount: [String: Int] = [:]

    private func alias(_ name: String, kind: String) -> String {
        guard anonymize else { return name }
        if let a = aliases[kind + "\u{0}" + name] { return a }
        let n = (aliasCount[kind] ?? 0) + 1
        aliasCount[kind] = n
        let a: String
        switch kind {
        case "claude": a = "セッション \(n)"
        case "codex": a = "Codex \(n)"
        default:
            // 案件名。worktree の印（⎇）は残して、名前だけ伏せる
            let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
            let base = n <= letters.count ? String(letters[n - 1]) : "\(n)"
            a = name.contains(" ⎇") ? "案件 \(base) ⎇worktree" : "案件 \(base)"
        }
        aliases[kind + "\u{0}" + name] = a
        return a
    }

    func projectLabel(_ name: String) -> String { alias(name, kind: "project") }

    func sessionLabel(_ u: SessionUsage) -> String {
        if u.kind == .codex, SessionAttributor.fixedLabels.contains(u.label) { return u.label }
        return alias(u.label, kind: u.kind == .claude ? "claude" : "codex")
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - 描画

    override func draw(_ dirtyRect: NSRect) {
        prepareCaps()
        _ = layout(draw: true)
        // 下の端のつまみ（ドラッグで高さを変える。ダブルクリックで中身に合わせる）
        NSColor(white: 1, alpha: settings.height == nil ? 0.14 : 0.3).setFill()
        NSBezierPath(roundedRect: NSRect(x: bounds.midX - 18, y: bounds.height - 6, width: 36, height: 3),
                     xRadius: 1.5, yRadius: 1.5).fill()
    }

    /// ウィンドウの高さ。高さを決めてあればその値、無ければ中身の高さ
    func contentHeight() -> CGFloat {
        if let h = settings.height { return CGFloat(h) }
        prepareCaps()
        return layout(draw: false)
    }

    // MARK: - リストの行数

    /// 実際に出す行数。設定の上限から始め、高さを決めてあるときはそこに収まるまで減らす
    private struct Caps { var topMemory = 0, topCPU = 0, sessions = 0, projects = 0 }
    private var caps = Caps()
    static let minHeight: CGFloat = 80

    private func prepareCaps() {
        func cap(_ l: DisplaySettings.List, _ n: Int) -> Int {
            settings.shows(DisplaySettings.Item(rawValue: l.rawValue)!) ? min(settings.rowLimit(l), n) : 0
        }
        caps = Caps(topMemory: cap(.topMemory, state.topMemory.count), topCPU: cap(.topCPU, state.topCPU.count),
                    sessions: cap(.sessions, state.sessions.count), projects: cap(.projects, state.projects.count))
        guard let h = settings.height else { return }
        let target = CGFloat(h)
        // 高さを測るだけなら文字を描かないので軽い。1行ずつ、多いほうのリストから減らす
        for _ in 0..<300 {
            var changed = false
            if leftColumn(draw: false, x0: pad, w: leftWidth - pad * 2) > target {
                if caps.topMemory > 0, caps.topMemory >= caps.topCPU { caps.topMemory -= 1; changed = true }
                else if caps.topCPU > 0 { caps.topCPU -= 1; changed = true }
            }
            if rightColumn(draw: false, x0: leftWidth + pad / 2, w: rightWidth - pad * 1.5) > target {
                if caps.sessions > 0, caps.sessions >= caps.projects { caps.sessions -= 1; changed = true }
                else if caps.projects > 0 { caps.projects -= 1; changed = true }
            }
            if !changed { break }
        }
    }

    private func color(_ ratio: Double, warnAt: Double = 0.75, badAt: Double = 0.9) -> NSColor {
        ratio >= badAt ? bad : ratio >= warnAt ? warn : ok
    }

    // MARK: - 並び順（セッションと案件それぞれ、メモリ順か CPU 順か）

    enum SortKey: String { case memory, cpu }
    var sessionSort = SortKey(rawValue: UserDefaults.standard.string(forKey: "sessionSort") ?? "") ?? .memory {
        didSet { UserDefaults.standard.set(sessionSort.rawValue, forKey: "sessionSort"); needsDisplay = true }
    }
    var projectSort = SortKey(rawValue: UserDefaults.standard.string(forKey: "projectSort") ?? "") ?? .memory {
        didSet { UserDefaults.standard.set(projectSort.rawValue, forKey: "projectSort"); needsDisplay = true }
    }
    /// 見出しの「メモリ」「CPU」の位置（クリックで並び順を変える）
    private var sortTargets: [(rect: NSRect, apply: () -> Void)] = []

    private let leftWidth: CGFloat = 300
    private let rightWidth: CGFloat = 330

    /// draw が false のときは高さだけ計算する。左に全体の数値とプロセス名ごと、右にセッションと案件ごと。
    private func layout(draw: Bool) -> CGFloat {
        if draw { sortTargets.removeAll() }
        let left = leftColumn(draw: draw, x0: pad, w: leftWidth - pad * 2)
        let right = rightColumn(draw: draw, x0: leftWidth + pad / 2, w: rightWidth - pad * 1.5)
        if draw {
            NSColor(white: 1, alpha: 0.08).setFill()
            NSRect(x: leftWidth - pad / 2, y: pad, width: 0.5, height: max(left, right) - pad * 2).fill()
        }
        return max(left, right)
    }

    private struct Painter {
        var draw: Bool
        var x0: CGFloat
        var w: CGFloat
        var y: CGFloat
        let lh: CGFloat

        func text(_ str: String, _ font: NSFont, _ c: NSColor, x: CGFloat, right: Bool = false, width: CGFloat? = nil) {
            guard draw else { return }
            let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: c]
            let size = (str as NSString).size(withAttributes: attr)
            let px = right ? x - size.width : x
            let rect = NSRect(x: px, y: y + (lh - size.height) / 2, width: width ?? size.width + 1, height: size.height)
            (str as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attr)
        }
        func textSize(_ str: String, _ font: NSFont) -> CGFloat {
            (str as NSString).size(withAttributes: [.font: font]).width
        }
    }

    private func row(_ p: inout Painter, _ name: String, _ count: Int, _ a: String, _ b: String,
                     hot: Bool = false, faint: Bool = false, indent: CGFloat = 0) {
        p.text(name, value, hot ? warn : faint ? dim : fg, x: p.x0 + indent, width: p.w - 150 - indent)
        if count > 1 { p.text("×\(count)", small, dim, x: p.x0 + p.w - 108, right: true) }
        p.text(a, value, fg, x: p.x0 + p.w - 50, right: true)
        p.text(b, value, dim, x: p.x0 + p.w, right: true)
        p.y += lh
    }

    private func section(_ p: inout Painter, _ title: String, _ note: String = "") {
        p.y += 4
        p.text(title, head, dim, x: p.x0)
        if !note.isEmpty { p.text(note, small, dim, x: p.x0 + p.w, right: true) }
        p.y += lh
    }

    /// 見出しの右に「メモリ」「CPU」を出し、押すとその順に並べ替える。選んでいるほうに ▼ を付ける。
    private func sortableSection(_ p: inout Painter, _ title: String, _ key: SortKey, note: String = "",
                                 set: @escaping (SortKey) -> Void) {
        p.y += 4
        p.text(title, head, dim, x: p.x0)
        let cpuLabel = key == .cpu ? "CPU▼" : "CPU"
        let memLabel = key == .memory ? "メモリ▼" : "メモリ"
        let cpuW = p.textSize(cpuLabel, small), memW = p.textSize(memLabel, small)
        let cpuX = p.x0 + p.w - cpuW, memX = p.x0 + p.w - 50 - memW
        p.text(cpuLabel, small, key == .cpu ? fg : dim, x: cpuX)
        p.text(memLabel, small, key == .memory ? fg : dim, x: memX)
        if !note.isEmpty {
            // 右のメモリの見出しに重ならないよう、手前で切る
            let noteX = p.x0 + p.textSize(title, head) + 8
            p.text(note, small, NSColor(white: 1, alpha: 0.35), x: noteX, width: memX - 10 - noteX)
        }
        if p.draw {
            let y = p.y
            sortTargets.append((NSRect(x: cpuX - 6, y: y - 2, width: cpuW + 12, height: lh + 4), { set(.cpu) }))
            sortTargets.append((NSRect(x: memX - 6, y: y - 2, width: memW + 12, height: lh + 4), { set(.memory) }))
        }
        p.y += lh
    }

    private func leftColumn(draw: Bool, x0: CGFloat, w: CGFloat) -> CGFloat {
        let s = state.system
        var p = Painter(draw: draw, x0: x0, w: w, y: pad, lh: lh)

        func bar(_ ratio: Double, _ c: NSColor) {
            if draw {
                let r = NSRect(x: x0, y: p.y + 1, width: w, height: 4)
                track.setFill(); NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
                var f = r; f.size.width = max(0, min(1, ratio)) * w
                c.setFill(); NSBezierPath(roundedRect: f, xRadius: 2, yRadius: 2).fill()
            }
            p.y += 9
        }
        func metric(_ name: String, _ val: String, _ sub: String, _ ratio: Double, _ c: NSColor) {
            p.text(name, label, dim, x: x0)
            p.text(val, big, fg, x: x0 + 52)
            p.text(sub, small, dim, x: x0 + w, right: true)
            p.y += lh + 2
            bar(ratio, c)
        }

        let show = settings.shows
        // 異常の目印
        if show(.alerts) {
            for al in state.alerts {
                p.text("⚠︎ " + al.text, value, al.critical ? bad : warn, x: x0, width: w)
                p.y += lh
            }
            if !state.alerts.isEmpty { p.y += 4 }
        }

        if show(.cpu) {
            let cpu = s.cpuPercent / 100
            metric("CPU", Fmt.pct(s.cpuPercent), "load " + s.load.map(Fmt.one).joined(separator: " · "), cpu, color(cpu))
        }

        if show(.memory) {
            let memR = s.memTotal > 0 ? Double(s.memUsed) / Double(s.memTotal) : 0
            metric("メモリ", "\(Fmt.gb(s.memUsed)) / \(Fmt.gb(s.memTotal))", "圧縮 \(Fmt.gb(s.memCompressed))", memR,
                   s.pressureLevel >= 4 ? bad : s.pressureLevel >= 2 ? warn : ok)
            p.y -= 4
            p.text("プレッシャー", small, dim, x: x0)
            p.text(Fmt.pressure(s.pressureLevel), small, s.pressureLevel >= 4 ? bad : s.pressureLevel >= 2 ? warn : ok, x: x0 + 62)
            p.text("\(state.processCount) プロセス", small, dim, x: x0 + w, right: true)
            p.y += lh
        }

        if show(.swap) {
            // バーは搭載メモリに対する量（確保された量に対する割合は、macOS ではいつも高いので使わない）
            let swR = s.memTotal > 0 ? Double(s.swapUsed) / Double(s.memTotal) : 0
            metric("スワップ", Fmt.gb(s.swapUsed), "メモリの \(Int(swR * 100))%・確保 \(Fmt.gb(s.swapTotal))", swR, color(swR, warnAt: 0.25, badAt: 0.5))
        }

        if show(.disk) {
            let diskUsed = s.diskTotal > 0 ? 1 - Double(s.diskFree) / Double(s.diskTotal) : 0
            metric("空き容量", Fmt.gb(s.diskFree), "全体 \(Fmt.gb(s.diskTotal))", diskUsed, color(diskUsed, warnAt: 0.8, badAt: 0.9))
        }

        if show(.net) {
            // ネットワーク：今の速度と、直近5分のグラフ（受信は面、送信は線）
            p.text("ネット", label, dim, x: x0)
            p.text("↓", value, netIn, x: x0 + 52)
            p.text(Fmt.rate(s.netIn), big, fg, x: x0 + 63)
            p.text("↑", value, netOut, x: x0 + 150)
            p.text(Fmt.rate(s.netOut), big, fg, x: x0 + 161)
            p.y += lh + 3
            if show(.netGraph) { netGraph(&p) }
        }

        if caps.topMemory > 0 {
            section(&p, "メモリ上位（プロセス名ごと）", "メモリ   CPU")
            for g in state.topMemory.prefix(caps.topMemory) { row(&p, g.name, g.count, Fmt.mem(g.memory), Fmt.pct(g.cpu)) }
        }

        if caps.topCPU > 0 {
            section(&p, "CPU上位（プロセス名ごと）", "CPU   メモリ")
            for g in state.topCPU.prefix(caps.topCPU) {
                row(&p, g.name, g.count, Fmt.pct(g.cpu), Fmt.mem(g.memory), hot: g.count <= 2 && g.cpu >= VitalsModel.busyCPU)
            }
        }
        if show(.hints) {
            p.y += 2
            p.text("\(Fmt.time(state.updatedAt)) 更新", small, NSColor(white: 1, alpha: 0.35), x: x0 + w, right: true)
            p.y += lh
        }

        if show(.peers), !peers.isEmpty { peerSection(&p) }
        return p.y + pad - 4
    }

    private func netGraph(_ p: inout Painter) {
        let x0 = p.x0, w = p.w, draw = p.draw
        let hist = state.netHistory
        let realPeak = hist.map { max($0.0, $0.1) }.max() ?? 0
        let peak = max(realPeak, 125_000)   // 最低でも 1 Mbps の目盛り
        if draw {
            let gh: CGFloat = 20, base = p.y + gh
            let r = NSRect(x: x0, y: p.y, width: w, height: gh)
            track.withAlphaComponent(0.06).setFill(); NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
            let step = w / CGFloat(VitalsState.netHistoryMax - 1)
            let start = x0 + w - step * CGFloat(max(hist.count - 1, 0))
            func yv(_ v: Double) -> CGFloat { base - CGFloat(v / peak) * (gh - 1) }
            if hist.count >= 2 {
                let area = NSBezierPath()
                area.move(to: NSPoint(x: start, y: base))
                for (i, h) in hist.enumerated() { area.line(to: NSPoint(x: start + step * CGFloat(i), y: yv(h.0))) }
                area.line(to: NSPoint(x: x0 + w, y: base)); area.close()
                netIn.withAlphaComponent(0.45).setFill(); area.fill()
                let line = NSBezierPath(); line.lineWidth = 1.2
                for (i, h) in hist.enumerated() {
                    let pt = NSPoint(x: start + step * CGFloat(i), y: yv(h.1))
                    i == 0 ? line.move(to: pt) : line.line(to: pt)
                }
                netOut.setStroke(); line.stroke()
            }
        }
        p.y += 20
        p.text("5分の最大 \(Fmt.rate(realPeak))", small, dim, x: x0 + w, right: true)
        p.y += lh
    }

    // MARK: - ほかのマシン（Tailscale）

    private func ago(_ d: Date?) -> String {
        guard let d else { return "" }
        let t = Date().timeIntervalSince(d)
        if t < 60 { return "\(max(0, Int(t)))秒前" }
        if t < 3600 { return "\(Int(t / 60))分前" }
        if t < 86400 { return "\(Int(t / 3600))時間前" }
        return "\(Int(t / 86400))日前"
    }

    /// 単位なしの GB（「27/32G」用。狭いので10以上は整数）
    private static func num(_ b: UInt64) -> String {
        let g = Double(b) / 1_073_741_824
        return g >= 10 ? String(format: "%.0f", g) : String(format: "%.1f", g)
    }

    private func peerSection(_ p: inout Painter) {
        let x0 = p.x0, w = p.w
        section(&p, "ほかのマシン（Tailscale）")
        for peer in peers {
            // 1行目：名前と OS、つながり方と値の新しさ
            p.text(peer.name, label, peer.online ? fg : dim, x: x0, width: w - 130)
            p.text(peer.os, small, dim, x: x0 + min(p.textSize(peer.name, label), w - 130) + 6)
            let status: String
            var statusColor = dim
            if !peer.online {
                status = "オフライン" + (peer.lastSeen.map { "・\(ago($0))" } ?? "")
            } else if let e = peer.error, peer.snap == nil || Date().timeIntervalSince(peer.fetchedAt ?? .distantPast) > 60 {
                status = e; statusColor = warn
            } else {
                status = (peer.direct ? "直結" : "中継 \(peer.relay)") + "・" + ago(peer.fetchedAt)
            }
            p.text(status, small, statusColor, x: x0 + w, right: true)
            p.y += lh
            guard peer.online, let s = peer.snap else { continue }

            // 2行目：CPU・メモリ・スワップ・空き容量（危ないものは色を変える）
            let memR = s.memTotal > 0 ? Double(s.memUsed) / Double(s.memTotal) : 0
            // Mac のスワップは搭載メモリに対する量、Windows のコミットは上限に対する割合で色を決める
            let swColor = s.swapLabel == nil
                ? color(s.memTotal > 0 ? Double(s.swapUsed) / Double(s.memTotal) : 0, warnAt: 0.25, badAt: 0.5)
                : color(s.swapTotal > 0 ? Double(s.swapUsed) / Double(s.swapTotal) : 0)
            let diskR = s.diskTotal > 0 ? 1 - Double(s.diskFree) / Double(s.diskTotal) : 0
            let parts: [(String, String, NSColor)] = [
                ("CPU", Fmt.pct(s.cpu), color(s.cpu / 100)),
                ("メモリ", "\(Self.num(s.memUsed))/\(Self.num(s.memTotal))G",
                 s.pressure >= 4 ? bad : s.pressure >= 2 ? warn : color(memR, warnAt: 0.85, badAt: 0.95)),
                (s.swapLabel ?? "スワップ", Self.num(s.swapUsed) + "G", swColor),
                ("空き", Self.num(s.diskFree) + "G", color(diskR, warnAt: 0.8, badAt: 0.9)),
            ]
            var x = x0 + 8   // 狭いので単位は G だけにする
            for (name, val, c) in parts {
                p.text(name, small, dim, x: x); x += p.textSize(name, small) + 3
                p.text(val, small, c, x: x); x += p.textSize(val, small) + 9
            }
            p.y += lh
            if let i = s.netIn, let o = s.netOut {
                p.text("ネット", small, dim, x: x0 + 8)
                let t = "↓ \(Fmt.rate(i))   ↑ \(Fmt.rate(o))"
                p.text(t, small, fg, x: x0 + 8 + p.textSize("ネット", small) + 3)
                p.y += lh
            }
            if let a = s.alerts.first {
                p.text("⚠︎ " + a, small, warn, x: x0 + 8, width: w - 8); p.y += lh
            }
            // セッションの件数。件数の無い古い版と Windows は、届いた一覧の数だけ出す
            let n = s.sessionCounts?.total ?? s.sessions.count
            if n > 0 {
                var t = "\(n) 件"
                if let c = s.sessionCounts {
                    t += "・作業中 \(c.working)・待機中 \(c.waiting)" + (c.unknown > 0 ? "・不明 \(c.unknown)" : "")
                }
                p.text("セッション", small, dim, x: x0 + 8)
                p.text(t, small, fg, x: x0 + 8 + p.textSize("セッション", small) + 3)
                p.y += lh
            }
            // 重いセッション3件（無ければプロセス名ごとの上位2件）
            let top = s.sessions.sorted { $0.memory > $1.memory }.prefix(3)
            if !top.isEmpty {
                for u in top {
                    p.text(u.claude ? "Claude" : "Codex", small, u.claude ? claudeTag : codexTag, x: x0 + 8)
                    let name = !u.claude && SessionAttributor.fixedLabels.contains(u.label) ? u.label : alias(u.label, kind: u.claude ? "claude" : "codex")
                    row(&p, name, u.count, Fmt.mem(u.memory), Fmt.pct(u.cpu), indent: 44)
                }
            } else {
                for g in (s.groups ?? []).prefix(2) {
                    row(&p, g.label, g.count, Fmt.mem(g.memory), Fmt.pct(g.cpu), indent: 8)
                }
            }
            p.y += 3
        }
    }

    /// 作業中は塗った緑の丸、待機中は輪、不明は「?」
    private func dot(_ p: Painter, _ a: SessionUsage.Activity, x: CGFloat) {
        guard p.draw else { return }
        let r = NSRect(x: x, y: p.y + (lh - 6) / 2, width: 6, height: 6)
        switch a {
        case .working: ok.setFill(); NSBezierPath(ovalIn: r).fill()
        case .waiting:
            let ring = NSBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5))
            dim.setStroke(); ring.lineWidth = 1; ring.stroke()
        case .unknown: p.text("?", small, dim, x: x)
        }
    }

    /// セッションの件数。1行目に総数と作業中・待機中、2行目に Claude と Codex の内訳。
    /// リストの行数や高さを減らしても、ここは減らさない
    private func sessionSummary(_ p: inout Painter, _ c: SessionCounts) {
        p.y += 4
        var x = p.x0
        func put(_ s: String, _ f: NSFont, _ color: NSColor, gap: CGFloat) {
            p.text(s, f, color, x: x)
            x += p.textSize(s, f) + gap
        }
        put("\(c.total)", huge, fg, gap: 4)
        put("セッション", label, dim, gap: 14)
        func chip(_ a: SessionUsage.Activity, _ name: String, _ n: Int) {
            dot(p, a, x: x); x += 9
            put(name, small, dim, gap: 4)
            put("\(n)", big, n > 0 && a == .working ? ok : fg, gap: 10)
        }
        chip(.working, "作業中", c.working)
        chip(.waiting, "待機中", c.waiting)
        if c.unknown > 0 { chip(.unknown, "不明", c.unknown) }
        p.y += lh + 6

        x = p.x0
        for (name, n, working, color) in [("Claude", c.claude, c.claudeWorking, claudeTag), ("Codex", c.codex, c.codexWorking, codexTag)] {
            put(name, small, color, gap: 4)
            put("\(n)", small, fg, gap: 2)
            put("（作業中 \(working)）", small, dim, gap: 8)
        }
        p.y += lh
    }

    private func rightColumn(draw: Bool, x0: CGFloat, w: CGFloat) -> CGFloat {
        var p = Painter(draw: draw, x0: x0, w: w, y: pad, lh: lh)

        // セッション
        let sessions = sessionSort == .cpu
            ? state.sessions.sorted { ($0.cpu, $0.memory) > ($1.cpu, $1.memory) }
            : state.sessions.sorted { $0.memory > $1.memory }
        if settings.shows(.sessions) {
        sessionSummary(&p, SessionCounts(state.sessions))
        sortableSection(&p, "一覧", sessionSort,
                        note: state.codexApp.map { "Codex アプリ \(Fmt.mem($0.memory))" } ?? "") { [weak self] in self?.sessionSort = $0 }
        if sessions.isEmpty {
            p.text("Claude / Codex のセッションなし", value, dim, x: x0); p.y += lh
        }
        for u in sessions.prefix(caps.sessions) {
            dot(p, u.activity, x: x0)
            p.text(u.kind == .claude ? "Claude" : "Codex", small, u.kind == .claude ? claudeTag : codexTag, x: x0 + 10)
            let hot = u.cpu >= VitalsModel.busyCPU || u.memory >= VitalsModel.bigProcess
            // count 0 は、コマンドを実行していない Codex のスレッド（メモリは Codex アプリの中で分けられない）
            row(&p, sessionLabel(u), u.count, u.count == 0 ? "—" : Fmt.mem(u.memory),
                u.count == 0 ? "—" : Fmt.pct(u.cpu), hot: hot, faint: u.activity == .waiting, indent: 48)
        }
        if sessions.count > caps.sessions {
            let rest = sessions.dropFirst(caps.sessions)
            p.text("ほか \(rest.count) 件  \(Fmt.mem(rest.reduce(0) { $0 + $1.memory }))", small, dim, x: x0 + 48)
            p.y += lh
        }
        }

        // 案件ごと
        let projects = projectSort == .cpu
            ? state.projects.sorted { ($0.cpu, $0.memory) > ($1.cpu, $1.memory) }
            : state.projects.sorted { $0.memory > $1.memory }
        if settings.shows(.projects) {
        sortableSection(&p, "案件ごと", projectSort,
                        note: state.projectsAt.map { "\(Fmt.time($0)) 割り当て" } ?? "") { [weak self] in self?.projectSort = $0 }
        if projects.isEmpty {
            p.text("該当するプロセスなし", value, dim, x: x0); p.y += lh
        }
        for u in projects.prefix(caps.projects) {
            row(&p, alias(u.name, kind: "project"), u.count, Fmt.mem(u.memory), Fmt.pct(u.cpu))
        }
        if projects.count > caps.projects {
            let rest = projects.dropFirst(caps.projects)
            p.text("ほか \(rest.count) 件  \(Fmt.mem(rest.reduce(0) { $0 + $1.memory }))", small, dim, x: x0)
            p.y += lh
        }
        }
        if settings.shows(.hints) {
            p.y += 2
            p.text("見出しで並び替え／クリックで割り当て直し／下の端で高さ", small, NSColor(white: 1, alpha: 0.35), x: x0 + w, right: true)
            p.y += lh
        }
        return p.y + pad - 4
    }

    // MARK: - マウス（ドラッグで移動、下の端のドラッグで高さ、クリックで案件を集計し直す、右クリックでメニュー）

    private var dragStart: NSPoint?
    private var frameStart: NSRect?
    private var dragged = false
    private var resizing = false
    /// 下の端からこの幅の帯をつかむと高さを変える
    private let grip: CGFloat = 8

    override func resetCursorRects() {
        addCursorRect(NSRect(x: 0, y: bounds.height - grip, width: bounds.width, height: grip), cursor: .resizeUpDown)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        resizing = local.y >= bounds.height - grip
        if resizing, event.clickCount == 2 {
            settings.height = nil   // ダブルクリックで中身に合わせる
            resizing = false
            dragStart = nil
            return
        }
        dragStart = NSEvent.mouseLocation
        frameStart = window?.frame
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let s = dragStart, let f = frameStart, let win = window else { return }
        let p = NSEvent.mouseLocation
        if abs(p.x - s.x) + abs(p.y - s.y) > 3 { dragged = true }
        guard dragged else { return }
        if resizing {
            // 上の端は動かさず、下の端だけ動かす
            let h = max(Self.minHeight, (f.height - (p.y - s.y)).rounded())
            win.setFrame(NSRect(x: f.minX, y: f.maxY - h, width: f.width, height: h), display: true)
            settings.height = Double(h)
        } else {
            win.setFrameOrigin(NSPoint(x: f.minX + p.x - s.x, y: f.minY + p.y - s.y))
        }
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if dragged {
            if let f = window?.frame { UserDefaults.standard.set([f.minX, f.maxY], forKey: "topLeft") }
            if resizing { window?.invalidateCursorRects(for: self); onLayoutChange?() }
        } else if dragStart == nil || resizing {
            // ダブルクリックの2回目、または下の端を押しただけ
        } else if let t = sortTargets.first(where: { $0.rect.contains(local) }) {
            t.apply()
        } else {
            onClick?()
        }
        dragStart = nil
        resizing = false
    }

    override func rightMouseDown(with event: NSEvent) { onMenu?(event) }
}
