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
    /// Verified desktop counterparts. Bundle ids are matched by exact equality —
    /// never by prefix, or helper processes left behind after quitting WeChat
    /// (e.g. IPCHelper) would keep suppressing phone notifications forever.
    static let desktopRules: [DesktopAppRule] = [
        DesktopAppRule(
            androidPackage: "com.tencent.mm",
            aliases: ["微信", "WeChat", "Weixin"],
            bundleIdentifiers: ["com.tencent.xinWeChat"]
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

    static func desktopBundleIdentifiers(forAppKey appKey: String?) -> [String] {
        guard let appKey, appKey.hasPrefix("package:") else { return [] }
        let pkg = String(appKey.dropFirst("package:".count))
        return desktopRules.first { $0.androidPackage == pkg }?.bundleIdentifiers ?? []
    }

    /// Localization key for built-in preset names in settings; nil for apps we
    /// don't preset (their observed phone-side name is shown verbatim).
    static func builtInDisplayNameKey(forAppKey appKey: String) -> String? {
        switch appKey {
        case "package:com.tencent.mm": return "WeChat"
        default: return nil
        }
    }

    /// Order: block list first (never queries AppKit for a blocked app), then
    /// suppress-while-desktop-app-running, else forward. Unknown or unmapped apps
    /// always pass the running check.
    static func shouldForward(appKey: String?, blockedApps: Set<String>,
                              suppressWhenRunning: Bool,
                              isRunning: (String) -> Bool) -> Bool {
        if let appKey, blockedApps.contains(appKey) { return false }
        if suppressWhenRunning {
            let bundles = desktopBundleIdentifiers(forAppKey: appKey)
            if bundles.contains(where: isRunning) { return false }
        }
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
    static func isRunning(bundleIdentifier: String) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .contains { !$0.isTerminated }
    }
}
