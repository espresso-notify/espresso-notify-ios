// The per-message foreground hook.
//
// `EspressoNotify.onForegroundNotification(_:)` lets the app decide, push by push, how a visible push shows while the app is
// open. The hook runs synchronously inside `willPresent`, before the system shows anything, with the id, title, body and custom
// keys of the push. The options it returns (banner, list, sound, badge) replace `EspressoConfig.foregroundPresentationOptions`
// for that push; `nil` shows nothing (`[]`). With no hook, or when the hook throws, the config default applies. One hook at a
// time: a new call replaces the old one and the subscription removes it. The hook never changes what is reported: `received`
// follows its own rule.

import Foundation
import UserNotifications

/// What the app is told about a visible push that arrives while it is open, to decide how it shows.
public struct EspressoForegroundNotification: Sendable, Equatable {
    /// The Espresso notification id of the push, or `nil` when the payload carries none.
    public let notificationId: UInt?
    /// The title of the push, or `nil`.
    public let title: String?
    /// The body of the push, or `nil`.
    public let body: String?
    /// The custom keys of the push, as text. The `aps` dictionary, `fcm_options`, `gcm.*` and `google.*` keys and nested
    /// values are left out.
    public let data: [String: String]

    /// Creates a notification; the SDK builds it for you, tests may too.
    public init(notificationId: UInt?, title: String?, body: String?, data: [String: String]) {
        self.notificationId = notificationId
        self.title = title
        self.body = body
        self.data = data
    }
}

/// How one push shows while the app is open: what ``EspressoNotify/onForegroundNotification(_:)`` returns.
public struct EspressoForegroundPresentation: Sendable, Equatable {
    /// Show the banner.
    public var banner: Bool
    /// Keep it in the notification list.
    public var list: Bool
    /// Play the sound.
    public var sound: Bool
    /// Update the app icon badge.
    public var badge: Bool

    /// Every flag is on unless you turn it off, as in the default presentation.
    public init(banner: Bool = true, list: Bool = true, sound: Bool = true, badge: Bool = true) {
        self.banner = banner
        self.list = list
        self.sound = sound
        self.badge = badge
    }

    /// The same choice as the system's presentation options.
    public var options: UNNotificationPresentationOptions {
        var result: UNNotificationPresentationOptions = []
        if banner { result.insert(.banner) }
        if list { result.insert(.list) }
        if sound { result.insert(.sound) }
        if badge { result.insert(.badge) }
        return result
    }
}

/// Holds the app's foreground hook (one at a time).
final class ForegroundHook: @unchecked Sendable {

    /// The log code of a hook that threw.
    static let errorCode = "foreground_hook_error"

    /// The hook of the process: it may be set before `initialize(_:)` runs.
    static let shared = ForegroundHook()

    typealias Hook = @Sendable (EspressoForegroundNotification) throws -> EspressoForegroundPresentation?

    private final class Entry: @unchecked Sendable {
        let hook: Hook
        var logged = false
        init(_ hook: @escaping Hook) { self.hook = hook }
    }

    private let lock = NSLock()
    private var current: Entry?

    init() {}

    /// Installs `hook` in place of any other; the subscription removes it, unless a newer hook replaced it.
    func set(_ hook: @escaping Hook) -> EspressoNotifySubscription {
        let entry = Entry(hook)
        lock.withLock { current = entry }
        return EspressoNotifySubscription { [weak self] in
            guard let self else { return }
            self.lock.withLock { if self.current === entry { self.current = nil } }
        }
    }

    /// Forgets the hook.
    func clear() {
        lock.withLock { current = nil }
    }

    /// The options for one push. `defaultOptions` applies when no hook is set or the hook throws; `nil` from the hook is `[]`.
    func decide(_ notification: EspressoForegroundNotification,
                default defaultOptions: UNNotificationPresentationOptions) -> UNNotificationPresentationOptions {
        guard let entry = lock.withLock({ current }) else { return defaultOptions }
        do {
            guard let presentation = try entry.hook(notification) else { return [] }
            return presentation.options
        } catch {
            let first = lock.withLock { () -> Bool in
                defer { entry.logged = true }
                return !entry.logged
            }
            if first { EspressoLog.warn("\(Self.errorCode) (\(EspressoLog.describe(error)))") }
            return defaultOptions
        }
    }
}
