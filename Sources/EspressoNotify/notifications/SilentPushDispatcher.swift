// The silent-push listener and its short in-memory queue.
//
// A silent push (no `alert` in `aps`) that reaches `EspressoNotify.handleRemoteNotification(userInfo:)`
// is handed to every listener registered with `EspressoNotify.onSilentPush(_:)`.
//
//  - While no listener is registered (the push woke the app before the app's UI registered one) the
//    events wait in memory: at most `queueMax` of them (10), each for at most `queueTTL` (60 s). Past
//    the cap the oldest is dropped; an expired one is never delivered. The first listener that
//    registers gets them once, in arrival order; a listener registered later gets none.
//  - A notification id is delivered once over the same window.
//  - Nothing is written to disk. Delivery is best effort: a process killed before a listener
//    registers loses its queue.
//
// The numbers are `silent_push.queue_max` and `silent_push.queue_ttl_ms` of the shared constants.
// The dispatcher never reports `received` and never touches the host's `fetchCompletionHandler`.

import Foundation

/// What the app learns about a silent push.
public struct EspressoSilentPushEvent: Sendable, Equatable {
    /// The Espresso notification id of the push.
    public let notificationId: UInt
    /// The custom keys of the push, as text. The `aps` dictionary, `fcm_options`, `gcm.*` and
    /// `google.*` keys and nested values are left out.
    public let data: [String: String]

    /// Creates an event; the SDK builds it for you, tests may too.
    public init(notificationId: UInt, data: [String: String]) {
        self.notificationId = notificationId
        self.data = data
    }
}

final class SilentPushDispatcher: @unchecked Sendable {

    /// The most silent pushes kept while no listener is registered (`silent_push.queue_max`).
    static let queueMax = 10

    /// How long a silent push waits for the first listener, and how long its id is remembered
    /// (`silent_push.queue_ttl_ms`, 60 000 ms).
    static let queueTTL: TimeInterval = 60

    /// The most ids remembered at once, so a flood inside the window cannot grow the set without bound.
    private static let seenMax = 256

    /// The dispatcher of the process: listeners may register before `initialize(_:)` runs.
    static let shared = SilentPushDispatcher()

    private let now: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var listeners: [(id: UUID, call: @Sendable (EspressoSilentPushEvent) -> Void)] = []
    private var queue: [(event: EspressoSilentPushEvent, at: TimeInterval)] = []
    private var seen: [(id: UInt, at: TimeInterval)] = []

    init(now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.now = now
    }

    /// Adds a listener. The first one gets the events that waited for it, once, in arrival order.
    func add(_ listener: @escaping @Sendable (EspressoSilentPushEvent) -> Void) -> EspressoNotifySubscription {
        let id = UUID()
        let waiting: [EspressoSilentPushEvent] = lock.withLock {
            let first = listeners.isEmpty
            listeners.append((id, listener))
            dropExpired(now())
            defer { queue.removeAll() }
            return first ? queue.map(\.event) : []
        }
        for event in waiting { listener(event) }
        return EspressoNotifySubscription { [weak self] in
            self?.lock.withLock { self?.listeners.removeAll { $0.id == id } }
        }
    }

    /// Hands `event` to the listeners, or keeps it for the first one. An id already seen inside the
    /// window is dropped.
    func dispatch(_ event: EspressoSilentPushEvent) {
        let current: [@Sendable (EspressoSilentPushEvent) -> Void]? = lock.withLock {
            let time = now()
            dropExpired(time)
            if seen.contains(where: { $0.id == event.notificationId }) { return nil }
            seen.append((event.notificationId, time))
            if seen.count > Self.seenMax { seen.removeFirst(seen.count - Self.seenMax) }
            if listeners.isEmpty {
                queue.append((event, time))
                if queue.count > Self.queueMax { queue.removeFirst(queue.count - Self.queueMax) }
            }
            return listeners.map(\.call)
        }
        for call in current ?? [] { call(event) }
    }

    /// Forgets the listeners, the waiting events and the seen ids.
    func clear() {
        lock.withLock {
            listeners.removeAll()
            queue.removeAll()
            seen.removeAll()
        }
    }

    /// Drops the events and the ids older than the window; the caller holds the lock.
    private func dropExpired(_ time: TimeInterval) {
        queue.removeAll { time - $0.at > Self.queueTTL }
        seen.removeAll { time - $0.at > Self.queueTTL }
    }
}
