import AppKit

// `DeskVitals --once` は1回だけ測って標準出力に出す（実際の値との突き合わせ用）。
if CommandLine.arguments.contains("--once") {
    let model = VitalsModel()
    _ = model.tick()
    Thread.sleep(forTimeInterval: 2)   // CPU は差分なので2秒あけて測る
    print(model.tick().report)
    exit(0)
}

// `DeskVitals --bench` は1回の測定にかかる時間を出す（負荷の確認用）。
if CommandLine.arguments.contains("--bench") {
    let model = VitalsModel()
    _ = model.tick(refreshProjects: true)
    func cpuTime() -> Double { var r = rusage(); getrusage(RUSAGE_SELF, &r)
        return Double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) + Double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6 }
    var t = cpuTime()
    for _ in 0..<20 { _ = model.tick() }
    print(String(format: "tick: %.1f ms CPU", (cpuTime() - t) / 20 * 1000))
    t = cpuTime()
    for _ in 0..<5 { _ = model.tick(refreshProjects: true) }
    print(String(format: "tick + 案件の割り当て: %.1f ms CPU", (cpuTime() - t) / 5 * 1000))
    let v = VitalsView(frame: NSRect(x: 0, y: 0, width: VitalsView.width, height: 600))
    v.state = model.tick()
    let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
    t = cpuTime()
    for _ in 0..<20 { _ = v.contentHeight(); v.cacheDisplay(in: v.bounds, to: rep) }
    print(String(format: "描画: %.1f ms CPU", (cpuTime() - t) / 20 * 1000))
    exit(0)
}

// `DeskVitals --snapshot <png>` は今の値で1枚描いて PNG に書く（README や記事のスクリーンショット用）。
// 常駐のウィンドウはほかのウィンドウに隠れていると描かないので、その状態でも撮れるようにする。
// 「名前を伏せる」の設定に従う。`--warmup <秒>` を付けると、その間4秒ごとに測ってから撮る（通信速度のグラフを埋める）。
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    let model = VitalsModel()
    _ = model.tick(refreshProjects: true)
    if let w = CommandLine.arguments.firstIndex(of: "--warmup"), w + 1 < CommandLine.arguments.count,
       let secs = Double(CommandLine.arguments[w + 1]), secs > 8 {
        for _ in 0..<Int((secs - 8) / 4) {
            Thread.sleep(forTimeInterval: 4)
            _ = model.tick()
        }
    }
    Thread.sleep(forTimeInterval: 8)   // プロセスごとの CPU は差分なので、常駐と同じ8秒あけて測る
    let v = VitalsView(frame: NSRect(x: 0, y: 0, width: VitalsView.width, height: 200))
    v.state = model.tick()
    // Tailscale のほかのマシンも取りに行って、届くまで少し待つ
    let peers = RemotePeers()
    peers.update()
    RunLoop.main.run(until: Date().addingTimeInterval(5))
    v.peers = peers.peers
    v.setFrameSize(NSSize(width: VitalsView.width, height: ceil(v.contentHeight())))
    let scale: CGFloat = 2
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * scale),
                               pixelsHigh: Int(v.bounds.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = v.bounds.size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: NSGraphicsContext(bitmapImageRep: rep)!.cgContext, flipped: true)
    NSColor(white: 0.1, alpha: 1).setFill()
    NSBezierPath(roundedRect: v.bounds, xRadius: 14, yRadius: 14).fill()
    // VitalsView は上から下へ描く（isFlipped）ので、ビットマップの座標を上下反転してから描く
    let flip = NSAffineTransform()
    flip.translateX(by: 0, yBy: v.bounds.height)
    flip.scaleX(by: 1, yBy: -1)
    flip.concat()
    v.draw(v.bounds)
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
    exit(0)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = VitalsModel()
    private var panel: NSPanel!
    private let view = VitalsView(frame: NSRect(x: 0, y: 0, width: VitalsView.width, height: 200))
    private var timer: Timer?
    private var ticks = 0
    /// 最後に測った値（隠れている間に測ったものも含む）。Tailscale で見せるときに使う
    private var latest = VitalsState()
    private let server = RemoteServer()
    private let peers = RemotePeers()

    /// 全体の数値は4秒ごと、プロセスの一覧は8秒ごと。
    /// ほかのウィンドウに完全に隠れている間は、32秒ごとに測るだけで描かない（異常の目印の時間を数え続けるため）。
    static let interval: TimeInterval = 4
    static let processEvery = 2
    static let hiddenEvery = 8

    func applicationDidFinishLaunching(_ note: Notification) {
        panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // デスクトップのアイコンの1つ上の層。普通のウィンドウより下なので、作業の邪魔をしない。
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false

        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.72).cgColor
        view.layer?.cornerRadius = 14
        view.layer?.borderWidth = 0.5
        view.layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        view.onClick = { [weak self] in self?.update(refreshProjects: true) }
        view.onMenu = { [weak self] e in self?.showMenu(e) }
        panel.contentView = view

        // Tailscale：ほかのマシンの値を集める。この Mac の値を見せるのは、メニューでオンにしたときだけ
        peers.onChange = { [weak self] in
            guard let self else { return }
            self.view.peers = self.peers.peers
            self.resizeKeepingTop()
        }
        server.provide = { [weak self] in self?.remoteSnapshot() }
        server.enabled = UserDefaults.standard.bool(forKey: "shareOverTailscale")

        update(refreshProjects: true)
        placeInitially()
        panel.orderFront(nil)
        // プロセスごとの CPU は前回との差分なので、起動直後は 0% になる。少しおいて測り直す。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.view.state = self.model.tick()
            self.resizeKeepingTop()
        }

        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in self?.update() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t

        // 隠れていたのが見えるようになったら、すぐ最新にする
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                               object: panel, queue: .main) { [weak self] _ in
            guard let self, self.panel.occlusionState.contains(.visible) else { return }
            self.view.state = self.model.tick()
            self.resizeKeepingTop()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.keepOnScreen() }
    }

    private func update(refreshProjects: Bool = false) {
        ticks += 1
        let visible = panel?.occlusionState.contains(.visible) ?? true
        if ticks % 15 == 0 { server.refresh() }   // Tailscale のアドレスが付いた・変わったときのため（1分ごと）
        if !visible && !refreshProjects {
            if ticks % Self.hiddenEvery == 0 {
                latest = model.tick()
                writeWidgetSnapshot(latest)
            }
            return
        }
        latest = model.tick(refreshProjects: refreshProjects,
                            scanProcesses: refreshProjects || ticks % Self.processEvery == 0)
        view.state = latest
        resizeKeepingTop()
        writeWidgetSnapshot(latest)
        if refreshProjects || ticks % Self.processEvery == 0 { peers.update() }
    }

    /// ほかのマシンへ返す値。隠れている間は32秒に1回しか測らないので、古ければその場で測り直す
    private func remoteSnapshot() -> Data? {
        if Date().timeIntervalSince(latest.updatedAt) > 8 { latest = model.tick() }
        var snap = makeSnapshot(latest, sessions: 60, projects: 40, raw: true)
        snap.host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        snap.os = "macOS"
        snap.processes = latest.processCount
        return try? widgetEncoder.encode(snap)
    }

    /// ウィジェット用のファイルを30秒に1回だけ書く（ウィジェットの更新は OS が数分〜十数分ごとに決める）
    private var lastWidgetWrite = Date.distantPast
    private lazy var widgetEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()

    private func writeWidgetSnapshot(_ st: VitalsState) {
        guard Date().timeIntervalSince(lastWidgetWrite) >= 30 else { return }
        lastWidgetWrite = Date()
        guard let data = try? widgetEncoder.encode(makeSnapshot(st, sessions: 12, projects: 10)) else { return }
        let url = WidgetSnapshot.url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// raw が true なら名前を伏せない（見る側のマシンが自分の設定で伏せる）
    private func makeSnapshot(_ st: VitalsState, sessions: Int, projects: Int, raw: Bool = false) -> WidgetSnapshot {
        let s = st.system
        return WidgetSnapshot(
            at: st.updatedAt, cpu: s.cpuPercent, load: s.load,
            memUsed: s.memUsed, memTotal: s.memTotal, memCompressed: s.memCompressed, pressure: s.pressureLevel,
            swapUsed: s.swapUsed, swapTotal: s.swapTotal, diskFree: s.diskFree, diskTotal: s.diskTotal,
            alerts: st.alerts.map(\.text),
            sessions: st.sessions.prefix(sessions).map {
                .init(claude: $0.kind == .claude, label: raw ? $0.label : view.sessionLabel($0), count: $0.count, memory: $0.memory, cpu: $0.cpu)
            },
            groups: st.topMemory.map { .init(label: $0.name, count: $0.count, memory: $0.memory, cpu: $0.cpu) },
            projects: st.projects.prefix(projects).map { .init(label: raw ? $0.name : view.projectLabel($0.name), count: $0.count, memory: $0.memory, cpu: $0.cpu) },
            netIn: s.netIn, netOut: s.netOut)
    }

    private func resizeKeepingTop() {
        let h = ceil(view.contentHeight())
        var f = panel.frame
        guard abs(f.height - h) > 0.5 else { return }
        let top = f.maxY
        f.size = NSSize(width: VitalsView.width, height: h)
        f.origin.y = top - h
        panel.setFrame(f, display: true)
        keepOnScreen()
    }

    private func placeInitially() {
        let h = ceil(view.contentHeight())
        if let a = UserDefaults.standard.array(forKey: "topLeft") as? [Double], a.count == 2 {
            panel.setFrame(NSRect(x: a[0], y: a[1] - h, width: VitalsView.width, height: h), display: true)
        } else {
            resetPosition()
        }
        keepOnScreen()
    }

    private func resetPosition() {
        let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let h = panel.frame.height
        panel.setFrame(NSRect(x: vf.maxX - VitalsView.width - 20, y: vf.maxY - h - 20,
                              width: VitalsView.width, height: h), display: true)
        UserDefaults.standard.removeObject(forKey: "topLeft")
    }

    /// ディスプレイを外したときなどに、画面の外へ消えないようにする
    /// 幅や高さが変わったときも、はみ出した分だけ内側へ寄せる
    private func keepOnScreen() {
        var f = panel.frame
        guard let vf = NSScreen.screens.first(where: { $0.visibleFrame.intersects(f.insetBy(dx: 40, dy: 40)) })?.visibleFrame else {
            resetPosition()
            return
        }
        if f.maxX > vf.maxX { f.origin.x = vf.maxX - f.width }
        if f.minX < vf.minX { f.origin.x = vf.minX }
        if f.maxY > vf.maxY { f.origin.y = vf.maxY - f.height }
        if f.minY < vf.minY { f.origin.y = min(vf.minY, vf.maxY - f.height) }
        if f != panel.frame { panel.setFrame(f, display: true) }
    }

    private func showMenu(_ event: NSEvent) {
        let m = NSMenu()
        m.addItem(withTitle: "案件を今すぐ割り当て直す", action: #selector(refreshNow), keyEquivalent: "").target = self
        m.addItem(withTitle: "位置を右上に戻す", action: #selector(resetPositionAction), keyEquivalent: "").target = self
        let anon = m.addItem(withTitle: "名前を伏せる（スクリーンショット用）", action: #selector(toggleAnonymize), keyEquivalent: "")
        anon.target = self
        anon.state = view.anonymize ? .on : .off
        let share = m.addItem(withTitle: "Tailscale でこのマシンの値を見せる", action: #selector(toggleShare), keyEquivalent: "")
        share.target = self
        share.state = server.enabled ? .on : .off
        if server.enabled {
            let info = m.addItem(withTitle: server.address.map { "  \($0):\(RemoteServer.port) で待ち受け中" }
                                 ?? "  Tailscale のアドレスがまだありません", action: nil, keyEquivalent: "")
            info.isEnabled = false
        }
        m.addItem(.separator())
        m.addItem(withTitle: "Desk Vitals を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        NSMenu.popUpContextMenu(m, with: event, for: view)
    }

    @objc private func refreshNow() { update(refreshProjects: true) }
    @objc private func toggleAnonymize() {
        view.anonymize.toggle()
        UserDefaults.standard.set(view.anonymize, forKey: "anonymize")
    }
    @objc private func resetPositionAction() { resetPosition() }
    @objc private func toggleShare() {
        server.enabled.toggle()
        UserDefaults.standard.set(server.enabled, forKey: "shareOverTailscale")
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
