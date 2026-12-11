// The tap callback and the allow-listed deep link.
//
// A tap on a notification, or on one of its action buttons, reaches the app's handlers as an
// `EspressoNotifyOpenedEvent`, after the SDK has tracked it (tracking never depends on a handler).
// When `EspressoConfig.handleDeepLinks` is on, a tap on the notification itself (not on an action
// button) also opens the payload `url`, after the handlers, and only when `DeepLinkPolicy` allows it.
//
// Where a tap comes from: on iOS the response arrives through the system's
// `UNUserNotificationCenterDelegate`, for a notification the system delivered to THIS app, so
// another app cannot forge it the way an Android `Intent` can be forged. The SDK still opens no
// link that is not on the allow-list, because the `url` is chosen by whoever sends the push.
//
// A tap that arrives while no handler is registered (the one that launched the app, before the
// app's UI registered its handler) is kept, up to five, and given once to the first handler.

import Foundation

// MARK: - Public types

/// What the app learns about a tap on a notification.
public struct EspressoNotifyOpenedEvent: Sendable, Equatable {
    /// The Espresso notification id of the push, or `nil` when the payload carries none.
    public let notificationId: UInt?
    /// The custom keys of the push. Text, number and boolean values, as text; the `aps`
    /// dictionary, `fcm_options`, `gcm.*` and `google.*` keys and nested values are left out.
    public let payload: [String: String]
    /// The `url` key of the payload, when it is a non-empty string. Opened by the SDK only when
    /// `EspressoConfig.handleDeepLinks` is on and the allow-list permits it; always available here.
    public let url: String?
    /// The identifier of the action button the user chose, or `nil` for a tap on the notification.
    public let actionId: String?
    /// The text the user typed into a text-input action, or `nil`.
    public let replyText: String?

    /// Creates a tap event; the SDK builds it for you, tests may too.
    public init(notificationId: UInt?, payload: [String: String], url: String?, actionId: String?, replyText: String?) {
        self.notificationId = notificationId
        self.payload = payload
        self.url = url
        self.actionId = actionId
        self.replyText = replyText
    }
}

/// Returned by `EspressoNotify.onNotificationOpened(_:)`; call `cancel()` to stop receiving taps.
public final class EspressoNotifySubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    init(onCancel: @escaping @Sendable () -> Void) { action = onCancel }

    /// Stop the handler. Safe to call more than once.
    public func cancel() {
        let run = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { action = nil }
            return action
        }
        run?()
    }
}

// MARK: - Seams

/// Receives the taps the delegate adapter has tracked.
protocol NotificationOpening: Sendable {
    func opened(_ event: EspressoNotifyOpenedEvent)
}

/// Opens a link for the user. The live conformance calls `UIApplication.open`.
protocol DeepLinkOpening: Sendable {
    func open(_ url: URL)
}

#if canImport(UIKit)
import UIKit
final class LiveDeepLinkOpener: DeepLinkOpening, @unchecked Sendable {
    static let shared = LiveDeepLinkOpener()
    private init() {}
    func open(_ url: URL) {
        Task { @MainActor in _ = await UIApplication.shared.open(url) }
    }
}
#else
/// macOS test host: there is no application to open a link with.
final class LiveDeepLinkOpener: DeepLinkOpening, @unchecked Sendable {
    static let shared = LiveDeepLinkOpener()
    private init() {}
    func open(_ url: URL) {}
}
#endif

// MARK: - Dispatcher

final class NotificationOpenDispatcher: NotificationOpening, @unchecked Sendable {

    /// Taps kept while no handler exists.
    static let pendingLimit = 5

    private let handleDeepLinks: Bool
    private let policy: DeepLinkPolicy
    private let opener: any DeepLinkOpening

    private let lock = NSLock()
    private var handlers: [(id: UUID, call: @Sendable (EspressoNotifyOpenedEvent) -> Void)] = []
    private var pending: [EspressoNotifyOpenedEvent] = []
    private var warned: Set<String> = []

    init(handleDeepLinks: Bool, allowList: [String], opener: any DeepLinkOpening = LiveDeepLinkOpener.shared) {
        self.handleDeepLinks = handleDeepLinks
        self.policy = DeepLinkPolicy(allowList: allowList)
        self.opener = opener
    }

    /// Register a handler. Taps kept while none existed go to this one, once.
    func add(_ handler: @escaping @Sendable (EspressoNotifyOpenedEvent) -> Void) -> EspressoNotifySubscription {
        let id = UUID()
        let kept: [EspressoNotifyOpenedEvent] = lock.withLock {
            handlers.append((id, handler))
            defer { pending = [] }
            return pending
        }
        for event in kept { handler(event) }
        return EspressoNotifySubscription { [weak self] in
            self?.lock.withLock { self?.handlers.removeAll { $0.id == id } }
        }
    }

    /// The `destroy()` path: drops every handler and the taps kept for a handler that never came.
    func clear() {
        lock.withLock {
            handlers = []
            pending = []
        }
    }

    func opened(_ event: EspressoNotifyOpenedEvent) {
        let current: [@Sendable (EspressoNotifyOpenedEvent) -> Void] = lock.withLock {
            if handlers.isEmpty {
                pending.append(event)
                if pending.count > Self.pendingLimit { pending.removeFirst() }
            }
            return handlers.map(\.call)
        }
        for call in current { call(event) }

        if handleDeepLinks, event.actionId == nil, let link = event.url { openLink(link) }
    }

    /// Opens the link of a tap if the allow-list lets it. The link is never logged: it can carry a token.
    private func openLink(_ link: String) {
        switch policy.verdict(for: link) {
        case .ok:
            guard let url = URL(string: link) else { return }
            opener.open(url)
        case .refused:
            warnOnce("refused", "a notification link was not opened: its scheme is never opened (javascript, data, file, vbscript, blob, about, intent, content), or it is too long, has spaces or carries credentials")
        case .notAllowed:
            warnOnce("notAllowed", "a notification link was not opened: its scheme or host is not in deepLinkAllowList; add its scheme (for example \"myapp://\") or its HTTPS origin to the list")
        }
    }

    private func warnOnce(_ key: String, _ message: String) {
        let first = lock.withLock { warned.insert(key).inserted }
        if first { EspressoLog.warn(message) }
    }

    // MARK: - Building the event

    /// The event for a response: `actionIdentifier` is the system's (`UNNotificationDefaultActionIdentifier`
    /// for a tap on the notification itself).
    static func event(
        actionIdentifier: String,
        defaultActionIdentifier: String,
        userInfo: [AnyHashable: Any],
        userText: String?
    ) -> EspressoNotifyOpenedEvent {
        let payload = customPayload(from: userInfo)
        let rawURL = userInfo["url"] as? String
        return EspressoNotifyOpenedEvent(
            notificationId: NotificationID.parse(from: userInfo),
            payload: payload,
            url: (rawURL?.isEmpty == false) ? rawURL : nil,
            actionId: actionIdentifier == defaultActionIdentifier ? nil : actionIdentifier,
            replyText: userText
        )
    }

    /// The custom keys of a push as text (text, number and boolean values; system keys and nested values left out).
    static func customPayload(from userInfo: [AnyHashable: Any]) -> [String: String] {
        var payload: [String: String] = [:]
        for (key, value) in userInfo {
            guard let name = key as? String, !isSystemKey(name) else { continue }
            switch value {
            case let text as String: payload[name] = text
            case let number as NSNumber: payload[name] = CFGetTypeID(number) == CFBooleanGetTypeID()
                ? (number.boolValue ? "true" : "false") : number.stringValue
            default: break   // nested values are not flattened
            }
        }
        return payload
    }

    private static func isSystemKey(_ name: String) -> Bool {
        name == "aps" || name == "fcm_options" || name.hasPrefix("gcm.") || name.hasPrefix("google.")
    }
}
