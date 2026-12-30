import Foundation
import AppKit
import Combine
import CoreGraphics
import Darwin
import SwiftUI

/// Self-contained auto-lock module. Owned by `AppModel` but talks to it only via
/// `attach(connected:)` plus two one-line event calls, so upstream changes to
/// `AppModel`'s settings or state handling rarely touch this file.
final class AutoLockController: ObservableObject {
    enum Trigger: String, CaseIterable, Identifiable {
        case unexpected
        case sessionEnd
        case all

        var id: String { rawValue }

        var label: String {
            switch self {
            case .unexpected: return L("Link loss only")
            case .sessionEnd: return L("Phone or link session ended")
            case .all: return L("Any disconnect (including manual)")
            }
        }
    }

    @Published var enabled: Bool {
        didSet {
            writeDefaults(enabled, key: Key.enabled)
            if !enabled { cancelPending() }
        }
    }
    @Published var trigger: Trigger {
        didSet {
            guard trigger != oldValue else { return }
            writeDefaults(trigger.rawValue, key: Key.trigger)
            cancelPending()
        }
    }
    @Published var delaySeconds: Int {
        didSet {
            guard delaySeconds != oldValue else { return }
            writeDefaults(delaySeconds, key: Key.delaySeconds)
            cancelPending()
        }
    }
    /// Non-nil while a disconnect lock is counting down; drives the menu cancel item.
    @Published private(set) var deadline: Date?

    static let allowedDelays = [0, 15, 30, 60]

    private enum Key {
        static let enabled = "autoLockEnabled"
        static let trigger = "autoLockTrigger"
        static let delaySeconds = "autoLockDelaySeconds"
    }

    private enum Event {
        case linkLost
        case phoneEnded
        case macManual
    }

    private let defaults = UserDefaults.standard
    private var isConnected = false
    private var manualArmOnDisconnect = false
    private var bypassActivityCheckForArm = false
    private var armedAt: Date?
    private var pendingWorkItem: DispatchWorkItem?
    private var generation = 0
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []

    init() {
        enabled = Self.readEnabled(defaults)
        trigger = Self.readTrigger(defaults)
        delaySeconds = Self.readDelaySeconds(defaults)
    }

    deinit {
        pendingWorkItem?.cancel()
        for token in observers { NotificationCenter.default.removeObserver(token) }
    }

    /// Wire up once from `AppModel.init` on the main thread.
    func attach(connected: AnyPublisher<Bool, Never>) {
        connected
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                guard let self else { return }
                self.isConnected = connected
                // Only a restored session cancels an armed lock; intermediate
                // reconnecting/disconnected states must leave it running.
                if connected {
                    self.cancelPending()
                } else if self.manualArmOnDisconnect {
                    // Arm manual lock only AFTER session is actually disconnected,
                    // so the fire-time !isConnected check holds even for delay=0.
                    self.manualArmOnDisconnect = false
                    self.armIfAllowed(for: .macManual)
                }
            }
            .store(in: &cancellables)

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.cancelPending()
        })
        observers.append(center.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reloadFromDefaults()
        })
    }

    /// Hook for `controller.onConnectionLost` (established sessions only).
    func sessionEnded(phoneEnded: Bool) {
        armIfAllowed(for: phoneEnded ? .phoneEnded : .linkLost)
    }

    /// Hook for `AppModel.disconnect()` before teardown; `wasConnected` guards
    /// against arming when nothing was connected.
    func macManualDisconnect(wasConnected: Bool) {
        guard wasConnected, storedEnabled else { return }
        // Only trigger .all includes manual disconnect (armIfAllowed re-checks too).
        guard trigger == .all else { return }
        pendingManualArmSet()
    }

    private func pendingManualArmSet() {
        cancelPending()
        manualArmOnDisconnect = true
    }

    /// Cancel a pending countdown (menu cancel button or programmatic reset).
    func cancelPending() {
        manualArmOnDisconnect = false
        generation &+= 1
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        armedAt = nil
        if deadline != nil { deadline = nil }
    }

    // MARK: - Settings persistence (kept out of Store to avoid upstream conflicts)

    private var storedEnabled: Bool {
        defaults.object(forKey: Key.enabled) as? Bool ?? false
    }

    private static func readEnabled(_ d: UserDefaults) -> Bool {
        d.object(forKey: Key.enabled) as? Bool ?? false
    }

    private static func readTrigger(_ d: UserDefaults) -> Trigger {
        Trigger(rawValue: d.string(forKey: Key.trigger) ?? "") ?? .sessionEnd
    }

    private static func readDelaySeconds(_ d: UserDefaults) -> Int {
        let v = d.object(forKey: Key.delaySeconds) as? Int ?? 30
        return allowedDelays.contains(v) ? v : 30
    }

    private func writeDefaults(_ value: Any, key: String) {
        defaults.set(value, forKey: key)
    }

    private func reloadFromDefaults() {
        let e = Self.readEnabled(defaults)
        if e != enabled { enabled = e }
        let t = Self.readTrigger(defaults)
        if t != trigger { trigger = t }
        let d = Self.readDelaySeconds(defaults)
        if d != delaySeconds { delaySeconds = d }
        if !storedEnabled { cancelPending() }
    }

    // MARK: - State machine (main thread only)

    private func armIfAllowed(for event: Event) {
        guard storedEnabled else { return }
        switch trigger {
        case .unexpected:
            guard event == .linkLost else { return }
        case .sessionEnd:
            guard event != .macManual else { return }
        case .all:
            break
        }
        cancelPending()
        bypassActivityCheckForArm = (event == .macManual)
        armedAt = Date()
        let gen = generation
        let delay = TimeInterval(delaySeconds)
        deadline = Date().addingTimeInterval(delay)
        log("auto-lock armed: lock in \(Int(delay))s (trigger=\(trigger.rawValue))")

        let work = DispatchWorkItem { [weak self] in
            self?.fire(generation: gen)
        }
        pendingWorkItem = work
        if delay <= 0 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func fire(generation gen: Int) {
        guard gen == generation else { return }
        pendingWorkItem = nil
        deadline = nil
        // Re-check the persisted flag so a settings reset between timer and fire
        // can never lock. Session recovered is also checked once more here.
        guard storedEnabled else { return }
        guard !isConnected else {
            log("auto-lock skipped: session reconnected")
            return
        }
        // For a manual disconnect the user just clicked the action themselves;
        // skipping because they touched the keyboard would make 0/15/30s useless.
        // The activity window is the disconnect delay itself: only input after
        // arming counts, so pre-disconnect typing never suppresses the lock and
        // a late-firing timer never widens the window.
        let idleFor = MacUserActivity.secondsSinceDeliberateInput()
        let armedFor = armedAt.map { Date().timeIntervalSince($0) } ?? TimeInterval(delaySeconds)
        if !bypassActivityCheckForArm, idleFor < armedFor {
            log("auto-lock skipped: user active on Mac since disconnect (\(Int(idleFor))s ago)")
            return
        }
        MacScreenLocker.lock()
    }
}

// MARK: - macOS lock action & presence check

private enum MacScreenLocker {
    private typealias LockFn = @convention(c) () -> Int32

    private static let lockFn: LockFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_NOW),
              let sym = dlsym(handle, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(sym, to: LockFn.self)
    }()

    static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }

    static func lock() {
        guard !isScreenLocked() else {
            log("auto-lock: screen already locked")
            return
        }
        if let lockFn {
            let rc = lockFn()
            log("auto-lock: SACLockScreenImmediate rc=\(rc)")
            if rc == 0 { return }
        } else {
            log("auto-lock: SACLockScreenImmediate unavailable, using pmset fallback")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["displaysleepnow"]
        do {
            try p.run()
        } catch {
            log("auto-lock: pmset displaysleepnow failed: \(error.localizedDescription)")
        }
    }
}

private enum MacUserActivity {
    /// Deliberate inputs only (no mouseMoved): optical jitter or a bumped desk
    /// must not count as "user is present" and suppress a genuine away lock.
    static func secondsSinceDeliberateInput() -> TimeInterval {
        let types: [CGEventType] = [
            .keyDown, .flagsChanged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .scrollWheel,
        ]
        return types
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            .min() ?? .infinity
    }
}

// MARK: - Settings section (embedded in GeneralTab)

struct AutoLockSettingsSection: View {
    @ObservedObject var autoLock: AutoLockController

    var body: some View {
        Section {
            Toggle(L("Lock Mac screen on disconnect"), isOn: $autoLock.enabled)
            Picker(L("When to lock"), selection: $autoLock.trigger) {
                ForEach(AutoLockController.Trigger.allCases) { t in
                    Text(t.label).tag(t)
                }
            }
            .disabled(!autoLock.enabled)
            Picker(L("Lock delay"), selection: $autoLock.delaySeconds) {
                ForEach(AutoLockController.allowedDelays, id: \.self) { seconds in
                    Text(seconds == 0 ? L("Immediately") : String(format: L("%d seconds"), seconds))
                        .tag(seconds)
                }
            }
            .disabled(!autoLock.enabled)
        } header: {
            Text(L("Security"))
        }
    }
}
