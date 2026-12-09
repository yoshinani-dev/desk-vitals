import Foundation

/// ウィンドウに何をどれだけ出すか。右クリックのメニューで変え、UserDefaults に残す。
struct DisplaySettings: Equatable {
    /// 出し入れできる項目
    enum Item: String, CaseIterable {
        case alerts, cpu, memory, swap, disk, net, netGraph, topMemory, topCPU, sessions, projects, peers, hints

        var title: String {
            switch self {
            case .alerts: return "異常の目印"
            case .cpu: return "CPU"
            case .memory: return "メモリ"
            case .swap: return "スワップ"
            case .disk: return "空き容量"
            case .net: return "ネット"
            case .netGraph: return "ネットのグラフ"
            case .topMemory: return "メモリ上位（プロセス名ごと）"
            case .topCPU: return "CPU上位（プロセス名ごと）"
            case .sessions: return "セッション"
            case .projects: return "案件ごと"
            case .peers: return "ほかのマシン（Tailscale）"
            case .hints: return "更新時刻と操作の説明"
            }
        }
    }

    /// 行数を選べるリスト
    enum List: String, CaseIterable {
        case topMemory, topCPU, sessions, projects

        var title: String { Item(rawValue: rawValue)!.title }
        var defaultRows: Int {
            switch self {
            case .topMemory: return 14
            case .topCPU: return 10
            case .sessions: return 34
            case .projects: return 20
            }
        }
        /// メニューに出す候補。0 は「すべて」
        static let choices = [3, 5, 8, 10, 14, 20, 34, 50, 0]
    }

    /// 測った値をモデルがいくつまで持つか（プロセス名ごとのリスト）
    static let maxProcessRows = 50

    var hidden: Set<Item> = []
    var rows: [List: Int] = [:]
    /// nil なら中身に合わせて伸び縮みする。値があれば、その高さに収まるようにリストの行数を減らす
    var height: Double?

    func shows(_ i: Item) -> Bool { !hidden.contains(i) }
    /// 上限の行数。「すべて」は Int.max
    func rowLimit(_ l: List) -> Int {
        let n = rows[l] ?? l.defaultRows
        return n == 0 ? Int.max : n
    }

    private static let key = "display"

    static func load() -> DisplaySettings {
        var s = DisplaySettings()
        guard let d = UserDefaults.standard.dictionary(forKey: key) else { return s }
        s.hidden = Set((d["hidden"] as? [String] ?? []).compactMap(Item.init(rawValue:)))
        for (k, v) in d["rows"] as? [String: Int] ?? [:] {
            if let l = List(rawValue: k) { s.rows[l] = v }
        }
        s.height = d["height"] as? Double
        return s
    }

    func save() {
        var d: [String: Any] = [
            "hidden": hidden.map(\.rawValue).sorted(),
            "rows": Dictionary(uniqueKeysWithValues: rows.map { ($0.key.rawValue, $0.value) }),
        ]
        if let height { d["height"] = height }
        UserDefaults.standard.set(d, forKey: Self.key)
    }
}
