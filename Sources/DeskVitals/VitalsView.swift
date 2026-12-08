import AppKit

/// SwiftUI を使わず、NSView に直接文字と棒を描く（常駐のメモリを小さくするため）。
final class VitalsView: NSView {
    var state = VitalsState() { didSet { needsDisplay = true } }
    var onClick: (() -> Void)?
    var onMenu: ((NSEvent) -> Void)?

    static let width: CGFloat = 300
    private let pad: CGFloat = 12
    private let lh: CGFloat = 16

    private let label = NSFont.systemFont(ofSize: 11, weight: .medium)
    private let value = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private let big = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    private let small = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    private let head = NSFont.systemFont(ofSize: 10, weight: .semibold)

    private let fg = NSColor(white: 1, alpha: 0.92)
    private let dim = NSColor(white: 1, alpha: 0.55)
    private let track = NSColor(white: 1, alpha: 0.12)
    private let ok = NSColor(srgbRed: 0.35, green: 0.80, blue: 0.55, alpha: 1)
    private let warn = NSColor(srgbRed: 1.00, green: 0.72, blue: 0.25, alpha: 1)
    private let claudeTag = NSColor(srgbRed: 0.85, green: 0.55, blue: 0.40, alpha: 1)
    private let codexTag = NSColor(srgbRed: 0.55, green: 0.70, blue: 1.00, alpha: 1)
    static let sessionRows = 10
    private let bad = NSColor(srgbRed: 1.00, green: 0.38, blue: 0.35, alpha: 1)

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
        case "codex": a = "作業フォルダ \(n)"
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
        if u.kind == .codex, u.label == "Codex 本体" || u.label == "Codex 内部" { return u.label }
        return alias(u.label, kind: u.kind == .claude ? "claude" : "codex")
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - 描画

    override func draw(_ dirtyRect: NSRect) {
        _ = layout(draw: true)
    }

    func contentHeight() -> CGFloat { layout(draw: false) }

    private func color(_ ratio: Double, warnAt: Double = 0.75, badAt: Double = 0.9) -> NSColor {
        ratio >= badAt ? bad : ratio >= warnAt ? warn : ok
    }

    /// draw が false のときは高さだけ計算する
    private func layout(draw: Bool) -> CGFloat {
        let s = state.system
        let w = Self.width - pad * 2
        var y: CGFloat = pad

        func text(_ str: String, _ font: NSFont, _ c: NSColor, x: CGFloat, right: Bool = false, width: CGFloat? = nil) {
            guard draw else { return }
            let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: c]
            let size = (str as NSString).size(withAttributes: attr)
            var px = x
            if right { px = x - size.width }
            let rect = NSRect(x: px, y: y + (lh - size.height) / 2, width: width ?? size.width + 1, height: size.height)
            (str as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attr)
        }
        func bar(_ ratio: Double, _ c: NSColor) {
            if draw {
                let r = NSRect(x: pad, y: y + 1, width: w, height: 4)
                track.setFill(); NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
                var f = r; f.size.width = max(0, min(1, ratio)) * w
                c.setFill(); NSBezierPath(roundedRect: f, xRadius: 2, yRadius: 2).fill()
            }
            y += 9
        }
        func metric(_ name: String, _ val: String, _ sub: String, _ ratio: Double, _ c: NSColor) {
            text(name, label, dim, x: pad)
            text(val, big, fg, x: pad + 52)
            text(sub, small, dim, x: pad + w, right: true)
            y += lh + 2
            bar(ratio, c)
        }
        func section(_ title: String, _ note: String = "") {
            y += 4
            text(title, head, dim, x: pad)
            if !note.isEmpty { text(note, small, dim, x: pad + w, right: true) }
            y += lh
        }
        func row(_ name: String, _ count: Int, _ a: String, _ b: String, _ hot: Bool = false, indent: CGFloat = 0) {
            text(name, value, hot ? warn : fg, x: pad + indent, width: w - 150 - indent)
            if count > 1 { text("×\(count)", small, dim, x: pad + w - 108, right: true) }
            text(a, value, fg, x: pad + w - 50, right: true)
            text(b, value, dim, x: pad + w, right: true)
            y += lh
        }

        // 異常の目印
        for al in state.alerts {
            text("⚠︎ " + al.text, value, al.critical ? bad : warn, x: pad, width: w)
            y += lh
        }
        if !state.alerts.isEmpty { y += 4 }

        let cpu = s.cpuPercent / 100
        metric("CPU", Fmt.pct(s.cpuPercent),
               "load " + s.load.map(Fmt.one).joined(separator: " · "), cpu, color(cpu))

        let memR = s.memTotal > 0 ? Double(s.memUsed) / Double(s.memTotal) : 0
        metric("メモリ", "\(Fmt.gb(s.memUsed)) / \(Fmt.gb(s.memTotal))",
               "圧縮 \(Fmt.gb(s.memCompressed))", memR,
               s.pressureLevel >= 4 ? bad : s.pressureLevel >= 2 ? warn : ok)
        y -= 4
        text("プレッシャー", small, dim, x: pad)
        text(Fmt.pressure(s.pressureLevel), small, s.pressureLevel >= 4 ? bad : s.pressureLevel >= 2 ? warn : ok, x: pad + 62)
        text("\(state.processCount) プロセス", small, dim, x: pad + w, right: true)
        y += lh

        let swR = s.swapTotal > 0 ? Double(s.swapUsed) / Double(s.swapTotal) : 0
        metric("スワップ", "\(Fmt.gb(s.swapUsed)) / \(Fmt.gb(s.swapTotal))", "", swR, color(swR))

        let diskUsed = s.diskTotal > 0 ? 1 - Double(s.diskFree) / Double(s.diskTotal) : 0
        metric("空き容量", Fmt.gb(s.diskFree), "全体 \(Fmt.gb(s.diskTotal))", diskUsed, color(diskUsed, warnAt: 0.8, badAt: 0.9))

        section("メモリ上位", "メモリ   CPU")
        for g in state.topMemory { row(g.name, g.count, Fmt.mem(g.memory), Fmt.pct(g.cpu)) }

        if !state.topCPU.isEmpty {
            section("CPU上位", "CPU   メモリ")
            for g in state.topCPU { row(g.name, g.count, Fmt.pct(g.cpu), Fmt.mem(g.memory), g.count <= 2 && g.cpu >= VitalsModel.busyCPU) }
        }

        section("セッション", "メモリ   CPU")
        if state.sessions.isEmpty {
            text("Claude / Codex のセッションなし", value, dim, x: pad); y += lh
        }
        for u in state.sessions.prefix(Self.sessionRows) {
            text(u.kind == .claude ? "Claude" : "Codex", small, u.kind == .claude ? claudeTag : codexTag, x: pad)
            let hot = u.cpu >= VitalsModel.busyCPU || u.memory >= VitalsModel.bigProcess
            row(sessionLabel(u), u.count, Fmt.mem(u.memory), Fmt.pct(u.cpu), hot, indent: 40)
        }
        if state.sessions.count > Self.sessionRows {
            let rest = state.sessions.dropFirst(Self.sessionRows)
            text("ほか \(rest.count) 件  \(Fmt.mem(rest.reduce(0) { $0 + $1.memory }))", small, dim, x: pad + 40)
            y += lh
        }

        section("案件ごと", state.projectsAt.map { "\(Fmt.time($0)) 割り当て・クリックで更新" } ?? "")
        if state.projects.isEmpty {
            text("該当するプロセスなし", value, dim, x: pad); y += lh
        }
        for p in state.projects { row(alias(p.name, kind: "project"), p.count, Fmt.mem(p.memory), Fmt.pct(p.cpu)) }

        y += 2
        text("\(Fmt.time(state.updatedAt)) 更新", small, NSColor(white: 1, alpha: 0.35), x: pad + w, right: true)
        y += lh
        return y + pad - 4
    }

    // MARK: - マウス（ドラッグで移動、クリックで案件を集計し直す、右クリックでメニュー）

    private var dragStart: NSPoint?
    private var originStart: NSPoint?
    private var dragged = false

    override func mouseDown(with event: NSEvent) {
        dragStart = NSEvent.mouseLocation
        originStart = window?.frame.origin
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let s = dragStart, let o = originStart, let win = window else { return }
        let p = NSEvent.mouseLocation
        if abs(p.x - s.x) + abs(p.y - s.y) > 3 { dragged = true }
        if dragged { win.setFrameOrigin(NSPoint(x: o.x + p.x - s.x, y: o.y + p.y - s.y)) }
    }

    override func mouseUp(with event: NSEvent) {
        if dragged {
            if let f = window?.frame { UserDefaults.standard.set([f.minX, f.maxY], forKey: "topLeft") }
        } else {
            onClick?()
        }
        dragStart = nil
    }

    override func rightMouseDown(with event: NSEvent) { onMenu?(event) }
}
