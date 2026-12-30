import Foundation
import AppKit

/// One notification forwarded from the phone. The Rust FFI hands the relay loop
/// `appName\ttitle\tcontent\tpackageName\tpendingIntentId`; package name is the
/// stable identity we filter on when present.
struct PhoneNotification: Equatable {
    let appName: String
    let title: String
    let body: String
    let packageName: String
    let pendingIntentID: Int64?

    /// Parse the FFI's tab-separated payload. Fields are not escaped upstream, so
    /// when a trailing integer `pendingIntentId` is present we read package and id
    /// from the tail and join the middle columns back into the body — a tab inside
    /// the body then survives intact. Falls back to the first three columns for
    /// shorter or malformed payloads.
    static func parse(_ raw: String) -> PhoneNotification? {
        guard !raw.isEmpty else { return nil }
        let f = raw.components(separatedBy: "\t")
        if f.count >= 5, let pid = Int64(f[f.count - 1]) {
            let pkg = f[f.count - 2].trimmingCharacters(in: .whitespacesAndNewlines)
            return PhoneNotification(
                appName: f[0],
                title: f[1],
                body: f[2...(f.count - 3)].joined(separator: "\t"),
                packageName: pkg,
                pendingIntentID: pid
            )
        }
        return PhoneNotification(
            appName: f[0],
            title: f.count > 1 ? f[1] : "",
            body: f.count > 2 ? f[2...].joined(separator: "\t") : "",
            packageName: "",
            pendingIntentID: nil
        )
    }
}

/// A phone app seen on the notification relay, kept so the block-list UI can
/// offer real apps to pick instead of asking the user to type names or package ids.
struct KnownNotificationApp: Codable, Identifiable, Equatable {
    let id: String
    var displayName: String
    var packageName: String
}

struct DesktopAppRule {
    let androidPackage: String
    let aliases: [String]
    let bundleIdentifiers: [String]
}

enum PhoneNotificationFilter {
    /// Known desktop counterparts; bundle ids match by exact equality so helper
    /// processes never count. Unlisted apps fall back to DesktopAppStatus matching.
    static let desktopRules: [DesktopAppRule] = [
        DesktopAppRule(
            androidPackage: "com.tencent.mm",
            aliases: ["微信", "WeChat", "Weixin"],
            bundleIdentifiers: ["com.tencent.xinWeChat"]
        ),
        DesktopAppRule(
            androidPackage: "com.tencent.mobileqq",
            aliases: ["QQ"],
            bundleIdentifiers: ["com.tencent.qq"]
        ),
        DesktopAppRule(
            androidPackage: "com.alibaba.android.rimet",
            aliases: ["钉钉", "DingTalk"],
            bundleIdentifiers: ["com.dingtalk.mac", "5ZSL2CJU2T.com.dingtalk.mac"]
        ),
        DesktopAppRule(
            androidPackage: "com.tencent.wework",
            aliases: ["企业微信", "WeCom", "WeChat Work"],
            bundleIdentifiers: ["com.tencent.WeWorkMac"]
        ),
        DesktopAppRule(
            androidPackage: "com.ss.android.lark",
            aliases: ["飞书", "Feishu", "Lark"],
            bundleIdentifiers: ["com.bytedance.lark.mac"]
        )
    ]

    private static func normalizedName(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    private static func rule(forAlias name: String) -> DesktopAppRule? {
        let n = normalizedName(name)
        guard !n.isEmpty else { return nil }
        return desktopRules.first { $0.aliases.contains { normalizedName($0) == n } }
    }

    /// Stable identity for block lists and rules: `package:<androidPackage>` when
    /// known (also resolved from built-in aliases when the package is missing),
    /// otherwise `name:<normalized display name>`. Nil when both are empty.
    static func appKey(appName: String, packageName: String) -> String? {
        let pkg = packageName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pkg.isEmpty { return "package:\(pkg)" }
        if name.isEmpty { return nil }
        if let r = rule(forAlias: name) { return "package:\(r.androidPackage)" }
        return "name:\(normalizedName(name))"
    }

    static func desktopRule(forAppKey appKey: String?) -> DesktopAppRule? {
        guard let appKey, appKey.hasPrefix("package:") else { return nil }
        let pkg = String(appKey.dropFirst("package:".count))
        return desktopRules.first { $0.androidPackage == pkg }
    }

    private static let presetEntries: [(packageName: String, nameKey: String)] = [
        ("com.tencent.mm", "WeChat"),
        ("com.tencent.mobileqq", "QQ"),
        ("com.alibaba.android.rimet", "DingTalk"),
        ("com.tencent.wework", "WeCom"),
        ("com.ss.android.lark", "Feishu"),
        ("com.eg.android.AlipayGphone", "Alipay"),
        ("com.taobao.taobao", "Taobao"),
        ("com.jingdong.app.mall", "JD.com"),
        ("com.xunmeng.pinduoduo", "Pinduoduo"),
        ("com.sankuai.meituan", "Meituan"),
        ("com.ss.android.ugc.aweme", "Douyin"),
        ("com.smile.gifmaker", "Kuaishou"),
        ("com.xingin.xhs", "Xiaohongshu"),
        ("com.sina.weibo", "Weibo"),
        ("tv.danmaku.bili", "bilibili")
    ]

    static let presetApps: [KnownNotificationApp] = presetEntries.map {
        KnownNotificationApp(id: "package:\($0.packageName)",
                             displayName: $0.nameKey, packageName: $0.packageName)
    }

    /// Localization key for built-in preset names in settings; nil for apps we
    /// don't preset (their observed phone-side name is shown verbatim).
    static func builtInDisplayNameKey(forAppKey appKey: String) -> String? {
        guard appKey.hasPrefix("package:") else { return nil }
        let pkg = String(appKey.dropFirst("package:".count))
        return presetEntries.first { $0.packageName == pkg }?.nameKey
    }

    /// Order: block list first (never queries AppKit for a blocked app), then
    /// suppress-while-desktop-app-running, else forward.
    static func shouldForward(appKey: String?, appName: String? = nil,
                              blockedApps: Set<String>,
                              suppressWhenRunning: Bool,
                              isDesktopRunning: (String?, String?) -> Bool) -> Bool {
        if let appKey, blockedApps.contains(appKey) { return false }
        if suppressWhenRunning, isDesktopRunning(appKey, appName) { return false }
        return true
    }

    /// Move/insert a seen app at the front. Returns nil when nothing changed so
    /// callers can skip publishing (publishing rebuilds the menu-bar dropdown).
    /// Non-protected entries beyond `maxCount` are trimmed from the tail.
    static func mergingKnownApp(into list: [KnownNotificationApp], appKey: String,
                                displayName: String, packageName: String,
                                protectedKeys: Set<String> = [], maxCount: Int = 100)
        -> [KnownNotificationApp]? {
        if list.first?.id == appKey, list.first?.displayName == displayName,
           list.first?.packageName == packageName { return nil }
        var next = list.filter { $0.id != appKey }
        next.insert(KnownNotificationApp(id: appKey, displayName: displayName, packageName: packageName),
                    at: 0)
        var excess = next.count - maxCount
        var i = next.count - 1
        while i >= 0 && excess > 0 {
            if !protectedKeys.contains(next[i].id) {
                next.remove(at: i)
                excess -= 1
            }
            i -= 1
        }
        return next
    }

    /// Clean up vivo custom-card (RemoteViews / 小V建议 / 12306) notifications whose
    /// standard extras carry template placeholders (`title`, `12306Content`)
    /// instead of the card's rendered text. Real titles/bodies pass through
    /// untouched; only exact placeholder shapes are replaced.
    static func displayContent(appName: String, packageName: String = "",
                               title: String, body: String) -> (title: String, body: String) {
        let cleanApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPkg = packageName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)

        let titleIsPlaceholder = cleanTitle.isEmpty || cleanTitle.lowercased() == "title"
        let shownTitle = titleIsPlaceholder
            ? (cleanApp.isEmpty ? cleanPkg : cleanApp)
            : cleanTitle

        var shownBody = body
        if let kind = cardPlaceholderKind(cleanBody) {
            let key = cardPlaceholderBodyKeys[kind.lowercased()]
            shownBody = NSLocalizedString(key ?? "Received a service card reminder", comment: "")
        }
        return (shownTitle, shownBody)
    }

    /// Known vivo 小V建议 / OriginOS card template prefixes (the `xxx` in
    /// `xxxContent`, matched case-insensitively) mapped to localized banner copy.
    /// Cards only carry the template token, never the rendered fields; extend this
    /// table as new `xxxContent` tokens show up in logs.
    private static let cardPlaceholderBodyKeys: [String: String] = [
        // 12306 / 火车 / 高铁
        "12306": "Received a 12306 trip card reminder",
        "train": "Received a train trip card reminder",
        "railway": "Received a train trip card reminder",
        // 航班 / 飞机
        "flight": "Received a flight card reminder",
        "airline": "Received a flight card reminder",
        "airticket": "Received a flight card reminder",
        // 快递 / 物流
        "express": "Received an express delivery card reminder",
        "kuaidi": "Received an express delivery card reminder",
        "delivery": "Received an express delivery card reminder",
        "logistics": "Received an express delivery card reminder",
        // 天气
        "weather": "Received a weather card reminder",
        // 日程 / 日历 / 待办
        "calendar": "Received a schedule card reminder",
        "schedule": "Received a schedule card reminder",
        "agenda": "Received a schedule card reminder",
        // 酒店 / 出行住宿
        "hotel": "Received a hotel card reminder",
        // 电影 / 演出票务
        "movie": "Received a movie or show ticket card reminder",
        "film": "Received a movie or show ticket card reminder",
        "ticket": "Received a movie or show ticket card reminder",
        // 打车 / 用车
        "taxi": "Received a ride-hailing card reminder",
        "ride": "Received a ride-hailing card reminder",
        "car": "Received a ride-hailing card reminder",
    ]

    /// If `s` is a bare `xxxContent` template token (ASCII alphanumerics/underscore
    /// before `Content`, no spaces or punctuation), return the `xxx` prefix.
    private static func cardPlaceholderKind(_ s: String) -> String? {
        let suffix = "Content"
        guard s.count > suffix.count, s.hasSuffix(suffix) else { return nil }
        let prefix = String(s.dropLast(suffix.count))
        guard prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else {
            return nil
        }
        return prefix
    }
}

/// The phone occasionally pushes the same posted notification twice over the
/// control WS (logged twice by Rust <10ms apart). Collapse only an identical
/// package/title/body/pendingIntentId seen again within `window`, so distinct
/// WeChat "1个联系人发来1条消息" pushes seconds apart still get through.
struct PhoneNotificationDeduplicator {
    private struct Key: Hashable {
        let appIdentity: String
        let title: String
        let body: String
        let pendingIntentID: Int64
    }
    private var lastSeen: [Key: Date] = [:]

    mutating func shouldSuppress(_ n: PhoneNotification, now: Date = Date(),
                                 window: TimeInterval = 2) -> Bool {
        let appIdentity = n.packageName.isEmpty ? n.appName : n.packageName
        let key = Key(appIdentity: appIdentity, title: n.title, body: n.body,
                      pendingIntentID: n.pendingIntentID ?? 0)
        lastSeen = lastSeen.filter { now.timeIntervalSince($0.value) < window }
        if let last = lastSeen[key], now.timeIntervalSince(last) >= 0 {
            return true
        }
        lastSeen[key] = now
        return false
    }
}

enum DesktopAppStatus {
    static func isRunning(appKey: String?, appName: String?) -> Bool {
        let rule = PhoneNotificationFilter.desktopRule(forAppKey: appKey)
        for bundleId in rule?.bundleIdentifiers ?? [] {
            if NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .contains(where: { !$0.isTerminated }) {
                return true
            }
        }

        var packageName = ""
        if let appKey, appKey.hasPrefix("package:") {
            packageName = String(appKey.dropFirst("package:".count))
        }
        var names: Set<String> = []
        for candidate in (rule?.aliases ?? []) + [appName].compactMap({ $0 }) {
            let n = normalize(candidate)
            if n.count >= 2 { names.insert(n) }
        }
        if let appKey, appKey.hasPrefix("name:") {
            let n = normalize(String(appKey.dropFirst("name:".count)))
            if n.count >= 2 { names.insert(n) }
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && !app.isTerminated {
            if let name = app.localizedName.map(normalize), names.contains(name) {
                return true
            }
            guard let bundleId = app.bundleIdentifier?.lowercased() else { continue }
            if !packageName.isEmpty && bundleId == packageName.lowercased() { return true }
            // Do NOT match by bare last package segment (e.g. `...photos` vs Apple
            // `com.apple.Photos`): cross-platform last tokens false-match unrelated
            // Mac apps. Known Android apps come via preset bundleIdentifiers/aliases.
        }
        return false
    }

    private static func normalize(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.lowercased()
            .filter { !$0.isWhitespace }
    }
}
