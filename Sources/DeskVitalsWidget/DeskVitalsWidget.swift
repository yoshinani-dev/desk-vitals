import SwiftUI
import WidgetKit

// macOS のウィジェット版。値は常駐アプリ（Desk Vitals）が書いた widget.json を読むだけ。
// 更新の間隔は OS が決める（数分〜十数分）ので、いつの値かを必ず表示する。

struct Entry: TimelineEntry {
    var date: Date
    var snap: WidgetSnapshot?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date(), snap: .sample) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: Date(), snap: load() ?? (context.isPreview ? .sample : nil)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let entry = Entry(date: Date(), snap: load())
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(5 * 60))))
    }

    private func load() -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: WidgetSnapshot.url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return try? d.decode(WidgetSnapshot.self, from: data)
    }
}

// MARK: - 表示

private enum F {
    static func gb(_ b: UInt64) -> String {
        let g = Double(b) / 1_073_741_824
        return g >= 100 ? String(format: "%.0f GB", g) : String(format: "%.1f GB", g)
    }
    static func mem(_ b: UInt64) -> String { b >= 1 << 30 ? gb(b) : String(format: "%.0f MB", Double(b) / 1_048_576) }
    static func pct(_ d: Double) -> String { String(format: "%.0f%%", d) }
    static func ratio(_ a: UInt64, _ b: UInt64) -> Double { b > 0 ? Double(a) / Double(b) : 0 }
    static func color(_ r: Double, warn: Double = 0.75, bad: Double = 0.9) -> Color {
        r >= bad ? .red : r >= warn ? .orange : .green
    }
    static func pressureColor(_ l: Int) -> Color { l >= 4 ? .red : l >= 2 ? .orange : .green }
    static func pressure(_ l: Int) -> String { l >= 4 ? "危険" : l >= 2 ? "警告" : "正常" }
}

private struct Meter: View {
    var title: String
    var value: String
    var sub: String = ""
    var ratio: Double
    var color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(value).font(.system(.callout, design: .rounded).weight(.semibold)).monospacedDigit()
            }
            ProgressView(value: min(1, max(0, ratio))).tint(color)
            if !sub.isEmpty {
                Text(sub).font(.system(size: 9)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
        }
    }
}

struct VitalsWidgetView: View {
    @Environment(\.widgetFamily) var family
    var entry: Entry

    var body: some View {
        if let s = entry.snap {
            content(s)
        } else {
            VStack(spacing: 6) {
                Text("Desk Vitals").font(.headline)
                Text("常駐アプリが起動していないか、まだ値がありません").font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    @ViewBuilder
    private func content(_ s: WidgetSnapshot) -> some View {
        let stale = entry.date.timeIntervalSince(s.at) > 10 * 60
        if family == .systemExtraLarge {
            extraLarge(s, stale: stale)
        } else {
            regular(s, stale: stale)
        }
    }

    private func footer(_ s: WidgetSnapshot, stale: Bool) -> some View {
        HStack(spacing: 2) {
            Spacer()
            Text(s.at, style: .time).font(.system(size: 9)).foregroundStyle(stale ? .orange : .secondary)
            Text(stale ? "時点（古い）" : "時点").font(.system(size: 9)).foregroundStyle(stale ? .orange : .secondary)
        }
    }

    /// 特大：左に全体の数値・注意・プロセス名ごと、右にセッションと案件ごと
    @ViewBuilder
    private func extraLarge(_ s: WidgetSnapshot, stale: Bool) -> some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(s.alerts.prefix(3).enumerated()), id: \.offset) { _, a in
                    Label(a, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange).lineLimit(1)
                }
                meters(s)
                itemList("メモリ上位（プロセス名ごと）", s.groups ?? [], limit: 6)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 8) {
                sessions(s, limit: 9)
                itemList("案件ごと", s.projects ?? [], limit: 5)
                Spacer(minLength: 0)
                footer(s, stale: stale)
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func itemList(_ title: String, _ items: [WidgetSnapshot.Item], limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            ForEach(Array(items.prefix(limit).enumerated()), id: \.offset) { _, x in
                HStack(spacing: 6) {
                    Text(x.label).font(.caption).lineLimit(1)
                    Spacer(minLength: 4)
                    if x.count > 1 { Text("×\(x.count)").font(.system(size: 9)).foregroundStyle(.secondary).monospacedDigit() }
                    Text(F.mem(x.memory)).font(.caption).monospacedDigit().frame(width: 56, alignment: .trailing)
                    Text(F.pct(x.cpu)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }
        }
    }

    @ViewBuilder
    private func regular(_ s: WidgetSnapshot, stale: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let a = s.alerts.first, family != .systemSmall {
                Label(a, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2).foregroundStyle(.orange).lineLimit(1)
            }
            meters(s)
            if family == .systemLarge { sessions(s, limit: 7) }
            Spacer(minLength: 0)
            HStack {
                if family == .systemLarge, s.alerts.count > 1 {
                    Text("ほか \(s.alerts.count - 1) 件の注意").font(.system(size: 9)).foregroundStyle(.orange)
                }
                Spacer()
                Text(s.at, style: .time).font(.system(size: 9)).foregroundStyle(stale ? .orange : .secondary)
                Text(stale ? "時点（古い）" : "時点").font(.system(size: 9)).foregroundStyle(stale ? .orange : .secondary)
            }
        }
    }

    @ViewBuilder
    private func meters(_ s: WidgetSnapshot) -> some View {
        let cpu = Meter(title: "CPU", value: F.pct(s.cpu),
                        sub: family == .systemSmall ? "" : "load " + s.load.map { String(format: "%.1f", $0) }.joined(separator: " · "),
                        ratio: s.cpu / 100, color: F.color(s.cpu / 100))
        let mem = Meter(title: "メモリ", value: F.gb(s.memUsed),
                        sub: family == .systemSmall ? "" : "/ \(F.gb(s.memTotal))・圧縮 \(F.gb(s.memCompressed))・\(F.pressure(s.pressure))",
                        ratio: F.ratio(s.memUsed, s.memTotal), color: F.pressureColor(s.pressure))
        // スワップは搭載メモリに対する量（確保された量に対する割合は、macOS ではいつも高いので使わない）
        let swR = F.ratio(s.swapUsed, s.memTotal)
        let swap = Meter(title: "スワップ", value: F.gb(s.swapUsed),
                         sub: family == .systemSmall ? "" : "メモリの \(Int(swR * 100))%",
                         ratio: swR, color: F.color(swR, warn: 0.25, bad: 0.5))
        let diskR = 1 - F.ratio(s.diskFree, s.diskTotal)
        let disk = Meter(title: "空き容量", value: F.gb(s.diskFree),
                         sub: family == .systemSmall ? "" : "全体 \(F.gb(s.diskTotal))", ratio: diskR, color: F.color(diskR, warn: 0.8))
        if family == .systemSmall {
            VStack(spacing: 6) { cpu; mem; swap }
        } else {
            Grid(horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow { cpu; mem }
                GridRow { swap; disk }
            }
        }
    }

    private func sessionTitle(_ s: WidgetSnapshot) -> String {
        guard let c = s.sessionCounts else { return "セッション（メモリ順）" }
        return "セッション \(c.total) 件・作業中 \(c.working)・待機中 \(c.waiting)" + (c.unknown > 0 ? "・不明 \(c.unknown)" : "")
    }

    @ViewBuilder
    private func sessions(_ s: WidgetSnapshot, limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(sessionTitle(s)).font(.caption2).foregroundStyle(.secondary).padding(.top, 4)
            ForEach(Array(s.sessions.prefix(limit).enumerated()), id: \.offset) { _, x in
                HStack(spacing: 6) {
                    Text(x.claude ? "Claude" : "Codex").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(x.claude ? Color(red: 0.85, green: 0.55, blue: 0.40) : Color(red: 0.45, green: 0.62, blue: 1.0))
                        .frame(width: 34, alignment: .leading)
                    Text(x.label).font(.caption).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(F.mem(x.memory)).font(.caption).monospacedDigit()
                    Text(F.pct(x.cpu)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }
        }
    }
}

struct DeskVitalsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DeskVitals", provider: Provider()) { entry in
            VitalsWidgetView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Desk Vitals")
        .description("CPU・メモリ・スワップ・空き容量と、重いセッション・案件。数分〜十数分ごとに更新されます。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
    }
}

@main
struct DeskVitalsWidgets: WidgetBundle {
    var body: some Widget { DeskVitalsWidget() }
}

extension WidgetSnapshot {
    static let sample = WidgetSnapshot(
        at: Date(), cpu: 42, load: [8.1, 9.4, 10.2],
        memUsed: 27 << 30, memTotal: 32 << 30, memCompressed: 9 << 30, pressure: 2,
        swapUsed: 20 << 30, swapTotal: 24 << 30, diskFree: 310 << 30, diskTotal: 926 << 30,
        alerts: ["スワップが多い（20.0 GB、メモリの 62%）"],
        sessions: [.init(claude: true, label: "セッション 1", count: 21, memory: 4 << 30, cpu: 3),
                   .init(claude: false, label: "作業フォルダ 1", count: 3, memory: 1 << 30, cpu: 0)],
        sessionCounts: .init(total: 2, working: 1, waiting: 1, unknown: 0))
}
