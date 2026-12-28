import Foundation

/// 常駐アプリが書き、ウィジェット（WidgetKit）が読む値。
/// ウィジェットはサンドボックスの中で動くので、ほかのプロセスを調べられない。
/// そのため常駐アプリが測った値をファイルに書いて渡す。
struct WidgetSnapshot: Codable {
    struct Session: Codable {
        var claude: Bool
        var label: String
        var count: Int
        var memory: UInt64
        var cpu: Double
        /// working / waiting / unknown（0.4.2 以前と windows-agent からは来ない）
        var activity: String? = nil
    }
    /// セッションの件数。sessions は上位だけに切ってあるので、全部の数を別に渡す
    struct Counts: Codable {
        var total: Int
        var working: Int
        var waiting: Int
        var unknown: Int
    }
    var at: Date
    var cpu: Double
    var load: [Double]
    var memUsed: UInt64
    var memTotal: UInt64
    var memCompressed: UInt64
    var pressure: Int
    var swapUsed: UInt64
    var swapTotal: UInt64
    var diskFree: UInt64
    var diskTotal: UInt64
    var alerts: [String]
    var sessions: [Session]

    /// プロセス名ごと・案件ごとの合計（特大サイズで使う。古いファイルには無いので省略可）
    struct Item: Codable {
        var label: String
        var count: Int
        var memory: UInt64
        var cpu: Double
    }
    var groups: [Item]? = nil
    var projects: [Item]? = nil
    /// 0.4.2 以前と windows-agent の JSON には無い
    var sessionCounts: Counts? = nil

    /// Tailscale でほかのマシンに見せるときに付ける（ウィジェットには無い）
    var host: String? = nil
    var os: String? = nil
    var processes: Int? = nil
    /// スワップ欄の名前。Windows はページファイルではなくコミット済みメモリを入れるので「コミット」にする
    var swapLabel: String? = nil
    /// 通信速度（バイト/秒）。有線・Wi-Fi の合計
    var netIn: Double? = nil
    var netOut: Double? = nil

    /// ~/Library/Application Support/DeskVitals/widget.json
    /// ウィジェットは本当のホームディレクトリをこのパスで読む（entitlements の一時的な例外で許可する）。
    static var url: URL {
        let home = String(cString: getpwuid(getuid()).pointee.pw_dir)
        return URL(fileURLWithPath: home + "/Library/Application Support/DeskVitals/widget.json")
    }
}
