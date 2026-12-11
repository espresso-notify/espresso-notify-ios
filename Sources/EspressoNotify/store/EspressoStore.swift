// Actor EspressoStore + durable offline queue.
// Consent-gating (GDPR / LGPD):
//   requireConsent=true: enqueue() buffers ops in consentPendingOps (max 100) until
//   setConsentGiven(true, keychainStore:) is called, which drains the buffer in order.
//   TokenRefreshObserver / APNsProvider still run (token rotation is not PII).
//   Consent is persisted to KeychainStore (key "consent_given", value "1"/"0").
//
// Design:
//   - Single actor guards all mutable state: lastToken, deviceId, externalId, consentGranted,
//     the event queue.
//   - Silent (best-effort) events: track*, recordSession, recordLifecycle → enqueue().
//     enqueue never throws; it just appends, persists atomic, and fires flush().
//   - Mutations (register, identify, unregister, updateMetadata) NEVER go through this queue.
//     They call transport.send directly and rethrow on failure (callers handle errors).
//   - Offline queue persisted to Application Support dir (or App Group container when appGroupId is set,
//     so the Notification Service Extension can enqueue events from the same container).
//   - flush() re-reads the snapshot after every await to handle actor reentrancy correctly.
//   - Deduplication: byte-exact (endpoint, body) pair. The caller (EventTracker) is
//     responsible for producing deterministic JSON so that two logically identical events
//     (same notification_id, push_token, event_type) produce the same byte sequence.
//     NOTE: this is a CLIENT-SIDE dedup that prevents double-enqueue during a single session.
//     The server enforces its own idempotency via the (notification_id, push_token, event_type)
//     unique constraint. The two layers are complementary, not equivalent.
//   - Backoff: exponential (2^attempt seconds, capped at attempt=6 → 64s) + ±1 s jitter.
//   - Queue cap: 500 events (same as Android). Overflow drops the oldest + calls onError once.
//   - NWPathMonitor (behind `NetworkPathMonitoring`): on .satisfied → wait 2 s (path flap) → flush.
//   - Launch: the runtime calls `launch()` at init, which starts the triggers and replays the
//     persisted queue once; `start()` alone was never called before.
//   - Foreground flush: UIApplication.willEnterForegroundNotification (iOS) /
//     NSApplication.willBecomeActiveNotification (macOS) → flush immediately.
//     NWPathMonitor does NOT re-fire .satisfied when the app re-enters foreground
//     while already connected, so the foreground notification fills that gap.
//   - Max-attempt cap: events that have been attempted ≥ maxAttempt times are dropped
//     from the queue and reported via onError. Prevents zombie events from living
//     forever in the durable queue.
//   - In-session retry: flush() retries indefinitely within a session (backoff capped at 64s+jitter).
//     The maxAttempt guard (25 total across sessions) is enforced at LOAD time (init), not per flush.
//     This is intentional: a persistent 5xx within one long-running session will keep retrying.
//     See flush() for the explicit divergence note.
//
// Acceptance criteria:
//   - Event offline persists and is POSTed after .satisfied.
//   - Events survive re-launch (file-based persistence).
//   - 4xx remove + onError (terminal); 5xx/429/network → backoff retry.
//   - Queue never exceeds cap (drop oldest + 1 onError).
//   - Events exceeding maxAttempt are dropped + onError called.
//   - register/identify never enter the queue.
//   - Snapshot re-read after each await (actor reentrancy).
//   - Foreground notification triggers flush (NWPathMonitor gap).
//

import Foundation
import Network
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - QueuedEvent

/// A durable, Codable envelope around a single best-effort event.
///
/// Stored as JSON array in Application Support.
/// `id` is a client-side UUID (not sent to server) used for efficient removal.
/// The server-side idempotency key is `(notification_id, push_token, event_type)`.
///
/// `method` stores the HTTP verb so that future best-effort operations using verbs
/// other than POST (e.g. a future DELETE or PUT) are queued and replayed correctly.
/// All current queueable operations (track, session, lifecycle) are POST, so the
/// default of "POST" is backward-compatible with events persisted before this field
/// was added (JSONDecoder will use the default when the key is absent).
struct QueuedEvent: Codable, Sendable {
    let id: UUID
    let endpoint: String
    let body: Data
    /// HTTP verb to use when replaying this event. Defaults to "POST".
    let method: String
    var attempt: Int
    let createdAt: Date
    /// Not before this time (the back-off after a failure). `nil` means due at once. A flush that
    /// is not a retry timer ignores it (see `EspressoStore.FlushMode`).
    var notBefore: Date?
    /// The random wait of a `received` or `dismissed` report: not before this time,
    /// except for a forced flush. Kept with the event so it survives a relaunch.
    var spreadUntil: Date?

    init(
        id: UUID = UUID(),
        endpoint: String,
        body: Data,
        method: String = "POST",
        attempt: Int = 0,
        createdAt: Date = Date(),
        notBefore: Date? = nil,
        spreadUntil: Date? = nil
    ) {
        self.id        = id
        self.endpoint  = endpoint
        self.body      = body
        self.method    = method
        self.attempt   = attempt
        self.createdAt = createdAt
        self.notBefore = notBefore
        self.spreadUntil = spreadUntil
    }

    // MARK: Codable with defaults for `method` and `notBefore` (backward-compatible with events
    // persisted before these fields existed — older JSON without them decodes as "POST" / due).

    private enum CodingKeys: String, CodingKey {
        case id, endpoint, body, method, attempt, createdAt, notBefore, spreadUntil
    }

    init(from decoder: Decoder) throws {
        let c        = try decoder.container(keyedBy: CodingKeys.self)
        id           = try c.decode(UUID.self,   forKey: .id)
        endpoint     = try c.decode(String.self, forKey: .endpoint)
        body         = try c.decode(Data.self,   forKey: .body)
        method       = try c.decodeIfPresent(String.self, forKey: .method) ?? "POST"
        attempt      = try c.decode(Int.self,    forKey: .attempt)
        createdAt    = try c.decode(Date.self,   forKey: .createdAt)
        notBefore    = try c.decodeIfPresent(Date.self, forKey: .notBefore)
        spreadUntil  = try c.decodeIfPresent(Date.self, forKey: .spreadUntil)
    }
}

// MARK: - QueueDropped

/// Sentinel error passed to `onError` when the queue overflows and the oldest event is dropped.
struct QueueDropped: Error, Sendable {
    let droppedCount: Int
    init(droppedCount: Int = 1) { self.droppedCount = droppedCount }
}

// MARK: - NetworkPathMonitoring

/// Abstraction over `NWPathMonitor` so a test can fire "the network is back" without a network.
protocol NetworkPathMonitoring: Sendable {
    /// Start watching; call `onSatisfied` every time the network path is, or becomes, usable.
    func start(onSatisfied: @escaping @Sendable () -> Void)
    /// Stop watching for good; no further callback fires. A later `start` may watch again.
    func cancel()
}

/// Production conformance over `NWPathMonitor`.
final class NWPathMonitorSource: NetworkPathMonitoring, @unchecked Sendable {
    // An `NWPathMonitor` cannot start again once cancelled, so each `start` makes a new one.
    private let lock = NSLock()
    private var monitor: NWPathMonitor?

    func start(onSatisfied: @escaping @Sendable () -> Void) {
        let fresh = NWPathMonitor()
        fresh.pathUpdateHandler = { path in
            if path.status == .satisfied { onSatisfied() }
        }
        let old = lock.withLock { () -> NWPathMonitor? in
            let previous = monitor
            monitor = fresh
            return previous
        }
        old?.cancel()
        fresh.start(queue: .global(qos: .utility))
    }

    func cancel() {
        let old = lock.withLock { () -> NWPathMonitor? in
            let previous = monitor
            monitor = nil
            return previous
        }
        old?.cancel()
    }
}

// MARK: - PendingWrites

/// The events handed to the store from synchronous code that are not queued yet.
///
/// A `track` call returns at once and writes its event in a task of its own. Each write starts after the one before
/// it, so events reach the queue in the order of the calls, and a caller that needs every earlier event there (a
/// switch of user) waits for the last one.
///
/// `@unchecked Sendable` is justified: the only stored state is the last task, and every access holds the lock.
final class PendingWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Task<Void, Never>?

    func run(_ write: @escaping @Sendable () async -> Void) {
        _ = append(write)
    }

    /// Like `run`, and returns once this write has run.
    func runAndWait(_ write: @escaping @Sendable () async -> Void) async {
        await append(write).value
    }

    private func append(_ write: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        lock.withLock {
            let previous = last
            let next = Task {
                await previous?.value
                await write()
            }
            last = next
            return next
        }
    }

    /// Returns once every write started before this call has ended.
    func wait() async {
        await lock.withLock { last }?.value
    }
}

// MARK: - EspressoStore

/// Actor that owns all mutable SDK state and the durable offline queue.
///
/// All public properties and methods are actor-isolated; callers `await` them.
/// The NWPathMonitor callback is dispatched to a utility DispatchQueue and
/// bridges back into the actor via `Task { await self.flush() }`.
actor EspressoStore {

    // MARK: Dependencies

    /// The events on their way into the queue (`beginUserSwitch` waits for them).
    nonisolated let pendingWrites = PendingWrites()

    let transport: any EspressoTransporting
    private let onError: (@Sendable (Error) -> Void)?

    // MARK: Persistence

    let fileURL: URL                     // internal for tests
    private(set) var queue: [QueuedEvent] = []

    // MARK: Identity / state

    private(set) var lastToken: String?

    /// The device fields of the last `register` this process sent and the server accepted: the token, the provider and the
    /// metadata the app passed (as JSON). Memory only. `setLanguage` registers again from it, with the user the SDK holds
    /// then; it never holds a user or an identity token. A logout (`unregister`) and the erase calls empty it.
    private(set) var registeredDevice: RegisteredDevice?

    // MARK: Consent-gating

    /// Whether the SDK requires explicit user consent before sending any PII events.
    /// When `true`, `enqueue()` buffers operations in `consentPendingOps` until
    /// `setConsentGiven(true, keychainStore:)` is called.
    /// When `false` (default), enqueue() forwards directly to the durable queue.
    private let requireConsent: Bool

    /// Pending operations buffered while consent has not yet been given.
    /// Each entry is an `(endpoint, body, method)` triple to replay once consent is granted.
    /// Bounded at `maxConsentPending` (100) — oldest entry dropped on overflow.
    private var consentPendingOps: [(id: UUID, endpoint: String, body: Data, method: String)] = []

    /// Maximum number of operations held in the consent pending buffer.
    private let maxConsentPending: Int = 100

    /// Number of operations currently held in the consent pending buffer (for tests).
    var consentPendingCount: Int { consentPendingOps.count }

    /// The push token the system delivered while consent was missing. Kept in
    /// memory only, never written: until consent is given the SDK stores nothing but the consent
    /// flag. `TokenRefreshObserver.registerHeldToken` registers it when consent is given.
    private var tokenHeldForConsent: (token: String, provider: EspressoProvider)?

    /// Hold `token` until consent is given (a newer token replaces an older one).
    func holdTokenForConsent(_ token: String, provider: EspressoProvider = .apns) {
        tokenHeldForConsent = (token, provider)
    }

    /// The held token, once: a second call returns `nil`.
    func takeTokenHeldForConsent() -> (token: String, provider: EspressoProvider)? {
        defer { tokenHeldForConsent = nil }
        return tokenHeldForConsent
    }

    /// Returns `true` when `requireConsent=true` AND consent has NOT yet been given.
    /// Used by EspressoNotifyDevices mutations (register/identify/unregister/updateMetadata) to guard PII operations.
    /// When `true`, callers must throw `EspressoNotifyError.consentRequired` without hitting the transport.
    var needsConsentGate: Bool { requireConsent && !consentGranted }

    // MARK: SDK-disabled flag

    /// Set to `true` by `EspressoNotify.disableSDK()` (opt-out).
    /// When `true`, `enqueue()` is a no-op — no events are buffered or transmitted.
    /// Does NOT affect token rotation (APNsProvider / TokenRefreshObserver bypass this flag).
    private(set) var sdkDisabled: Bool = false

    /// Keeps the opt-out across launches: `disableSDK()` writes it, `enableSDK()` clears it.
    private let optOutKeychain: KeychainStore?

    /// True while the SDK may not talk to the server: consent is required and missing, or the app
    /// opted out with `disableSDK()`. Token registration, device calls and the queue all stop.
    var communicationBlocked: Bool { needsConsentGate || sdkDisabled }

    // MARK: Lifecycle dedup

    /// Set of (kind, old, new) triples already recorded this process lifetime.
    ///
    /// Prevents double-enqueue when `didRegisterForRemoteNotificationsWithDeviceToken`
    /// fires more than once with the same token rotation (rare but possible on iOS).
    /// The set is never persisted — across-session dedup is handled by the server's
    /// ON CONFLICT DO NOTHING unique constraint on (notification_id, push_token, event_type).
    private var recordedLifecycleKeys: Set<String> = []
    /// Stable non-PII device identifier (iOS: IDFV-derived UUID persisted in Keychain;
    /// Android: app-scoped UUID in SharedPreferences — NEVER Settings.Secure.ANDROID_ID).
    /// Dev-provided values override auto-collected ones.
    /// Carried here so the token rotation, ForgetDevice and callers can
    /// read deviceId from the store rather than threading it through individually.
    private(set) var deviceId: String?
    private(set) var externalId: String?
    /// The signed identity token the server accepted for `externalId`; `nil` without one.
    /// Restored from the Keychain with the user, never written to the queue file.
    private(set) var identityToken: String?
    private(set) var consentGranted: Bool = false

    // MARK: Queue capacity / retry cap

    let maxQueue: Int
    /// Maximum number of delivery attempts before a zombie event is dropped.
    /// After `attempt >= maxAttempt`, the event is removed from the queue and
    /// `onError` is called.  Default 25.
    let maxAttempt: Int

    // MARK: Network monitor (bridges into actor via Task)

    private let pathMonitor: any NetworkPathMonitoring
    /// How long a "network is back" signal waits before the flush, to let a flapping path settle.
    private let networkSettleDelay: TimeInterval
    private var started = false
    /// The `willEnterForeground` observer token, kept so `stop()` can remove it.
    private var foregroundObserver: NSObjectProtocol?

    // MARK: Classifier state

    /// Wall clock; a test moves it to expire events or to wait out a `Retry-After`.
    private let clock: @Sendable () -> Date
    /// A number in `0..<1` for the back-off jitter; a test fixes it.
    private let random: @Sendable () -> Double
    /// Waits for the retry timer; a test returns at once.
    private let retrySleep: @Sendable (TimeInterval) async -> Void
    /// A `Retry-After` from the server: nothing is sent before this time, a forced flush excepted.
    private var retryAfterUntil: Date?
    /// The one flush in flight. A second `flush()` joins it instead of sending the same events again.
    private var flushTask: Task<Void, Never>?
    /// The most inclusive mode asked for while a flush was running; run once more when it ends.
    private var rerunMode: FlushMode?
    /// Wakes the queue at the soonest back-off (`scheduleRetry`).
    private var retryTimer: Task<Void, Never>?
    /// Seals the queue file. `nil` writes plain JSON: what a unit test gets; the
    /// running SDK passes the Keychain-backed AES-GCM cipher.
    let queueCipher: (any QueueCipher)?
    /// Delivery reports in batches with a random spread. Off by default so a unit
    /// test sees one request per event at once; the running SDK turns it on.
    let batchesTrackEvents: Bool
    let spreadWindow: TimeInterval
    /// Set when the server answers the batch route with a bare 404: one request per event from then on.
    private var batchRouteMissing = false
    /// Events that wait for a push token: built when there is one, so none is ever queued or sent
    /// with an empty token. In memory only, bounded.
    private var awaitingToken: [(id: UUID, endpoint: String, spread: Bool, make: @Sendable (String) -> Data?)] = []
    private let maxAwaitingToken = 100
    /// The user switch under way, or `nil`. Memory only: no queued event carries any of it.
    private var userSwitch: UserSwitch?
    /// Events given up on since the store was created: expired, refused for good, or over the cap.
    private(set) var droppedCount = 0

    // MARK: Foreground notification name (cross-platform, exposed for tests)

    /// NotificationCenter name posted when the app will enter the foreground.
    /// On iOS this mirrors `UIApplication.willEnterForegroundNotification`;
    /// on macOS it mirrors `NSApplication.willBecomeActiveNotification`.
    /// Tests can post this name directly on `NotificationCenter.default`
    /// to trigger a foreground flush without needing UIKit/AppKit.
    static let willEnterForegroundNotification: Notification.Name = {
        #if canImport(UIKit)
        return UIApplication.willEnterForegroundNotification
        #elseif canImport(AppKit)
        return NSApplication.willBecomeActiveNotification
        #else
        return Notification.Name("EspressoWillEnterForeground")
        #endif
    }()

    // MARK: Init

    /// - Parameters:
    ///   - transport:      The HTTP transport (real or stub).
    ///   - container:      Directory URL for queue persistence (Application Support or App Group container).
    ///   - onError:        Optional closure called for terminal errors (4xx drops, overflow, maxAttempt exceeded).
    ///   - deviceId:       Stable non-PII device identifier (IDFV-derived UUID on iOS). Set once at startup so
    ///                     all callers (ForgetDevice, etc.) can read it from the store without extra wiring.
    ///                     `nil` is valid for test environments where DeviceInfo is not configured.
    ///   - maxQueue:       Cap on queue size.  Default 500.
    ///   - maxAttempt:     Maximum delivery attempts before an event is dropped.  Default 25.
    ///   - requireConsent: When `true`, `enqueue()` buffers events until
    ///                     `setConsentGiven(true, keychainStore:)` is called. Default `false`.
    ///   - keychainStore: When non-nil and `requireConsent=true`, the store
    ///                     reads previously persisted consent from KeychainStore at init time
    ///                     (key `KeychainStore.Keys.consentGiven`, value `"1"`) so that a
    ///                     re-initialised SDK honours prior consent without re-prompting.
    init(
        transport: any EspressoTransporting,
        container: URL,
        onError: (@Sendable (Error) -> Void)? = nil,
        deviceId: String? = nil,
        maxQueue: Int = 500,
        maxAttempt: Int = 25,
        requireConsent: Bool = false,
        keychainStore: KeychainStore? = nil,
        pathMonitor: any NetworkPathMonitoring = NWPathMonitorSource(),
        networkSettleDelay: TimeInterval = 2,
        clock: @escaping @Sendable () -> Date = { Date() },
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        retrySleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        batchesTrackEvents: Bool = false,
        spreadWindow: TimeInterval = 0,
        queueCipher: (any QueueCipher)? = nil
    ) {
        self.queueCipher        = queueCipher
        self.optOutKeychain     = keychainStore
        self.batchesTrackEvents = batchesTrackEvents
        self.spreadWindow       = spreadWindow
        self.clock              = clock
        self.random             = random
        self.retrySleep         = retrySleep
        self.pathMonitor        = pathMonitor
        self.networkSettleDelay = networkSettleDelay
        self.transport      = transport
        self.onError        = onError
        self.deviceId       = deviceId
        self.maxQueue       = maxQueue
        self.maxAttempt     = maxAttempt
        self.requireConsent = requireConsent
        self.fileURL        = container.appendingPathComponent("espresso_queue.json")

        // Restore consent from Keychain when requireConsent=true.
        // Reading synchronously in init (before concurrency starts) is safe.
        if requireConsent, let kc = keychainStore {
            self.consentGranted = kc.string(forKey: KeychainStore.Keys.consentGiven) == "1"
        }

        // Restore the push token, the external id and the device id that
        // `register` and `identify` wrote to the Keychain, before any event can be built. Without
        // this, every `track`, `identify` and `updateMetadata` after a relaunch went out with an
        // empty token and was refused (400), and a token rotation across launches was never seen.
        // Same synchronous read as the consent flag above, so the state exists before `init` returns.
        if let kc = keychainStore {
            // The opt-out survives a relaunch: still disabled until `enableSDK()`.
            self.sdkDisabled = kc.string(forKey: KeychainStore.Keys.sdkDisabled) == "1"
            self.lastToken  = Self.stored(kc, KeychainStore.Keys.pushToken)
            self.externalId = Self.stored(kc, KeychainStore.Keys.identity)
            // An earlier SDK version kept an identity proof here; the signed token replaced it.
            kc.delete(forKey: KeychainStore.Keys.legacyIdentityProof)
            self.identityToken = self.externalId == nil ? nil : Self.stored(kc, KeychainStore.Keys.identityToken)
            if self.deviceId == nil {
                self.deviceId = Self.stored(kc, KeychainStore.Keys.deviceId)
            }
        }

        // Load the persisted queue and immediately GC zombie events.
        // Zombie events are events that have been attempted >= maxAttempt times across
        // previous sessions.  Dropping them at init (once per session) is the correct
        // semantic: "25 total attempts across all sessions" rather than "25 in one session".
        let loaded = Self.load(from: fileURL, cipher: queueCipher)
        let zombies = loaded.filter { $0.attempt >= maxAttempt }
        self.queue  = loaded.filter  { $0.attempt <  maxAttempt }
        // Report zombie drops via onError.
        // init runs before concurrency begins, so calling onError synchronously is safe.
        for zombie in zombies {
            onError?(EspressoNotifyError.transport(
                URLError(.unknown,
                         userInfo: [NSLocalizedDescriptionKey:
                                    "Event dropped at load: exceeded maxAttempt (\(maxAttempt)) for \(zombie.endpoint)"])
            ))
        }
    }

    /// A Keychain value, or `nil` when it is absent or empty.
    private static func stored(_ keychain: KeychainStore, _ key: String) -> String? {
        guard let value = keychain.string(forKey: key), !value.isEmpty else { return nil }
        return value
    }

    // MARK: - Lifecycle

    /// Start the network monitor and wire foreground flush. Idempotent: a second call does nothing.
    ///
    /// Two flush triggers are registered:
    /// 1. NWPathMonitor `.satisfied` — fires when the network path becomes available
    ///    (e.g., airplane mode off, Wi-Fi association).  Delayed by `networkSettleDelay`
    ///    (2 s by default) to let flaps settle.
    /// 2. `willEnterForegroundNotification` — fires when the app returns to foreground
    ///    while the network path is already `.satisfied`.  NWPathMonitor does NOT re-fire
    ///    `.satisfied` in that case, so without this subscription the queue stays stuck
    ///    until the next network-change event.
    func start() {
        guard !started else { return }
        started = true

        // Using [weak self] is not available inside actors — we capture `self` directly.
        // This is safe: the Task only fires flush() asynchronously; the store can be deallocated
        // before the Task runs, in which case the Task holds a strong ref for its duration,
        // which is the expected lifecycle for a managed SDK runtime.
        let settle = networkSettleDelay
        pathMonitor.start { [self] in
            Task {
                if settle > 0 { try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000)) }
                guard await self.isStarted else { return }
                await self.replay()
            }
        }

        // Foreground flush: subscribe to willEnterForeground so that returning to the app
        // while already connected triggers an immediate flush attempt.
        // The observer is posted on the main thread but the Task dispatches to the actor.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: Self.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [self] _ in    // actor `self` captured strongly — same lifecycle note as above
            Task {
                guard await self.isStarted else { return }
                await self.replay()
            }
        }
    }

    /// Stop the replay triggers (the `destroy()` path). Hands the queued events off with one last
    /// pass, then removes the foreground observer, cancels the path monitor and the retry timer
    /// and resets `started`, so a later `start()` begins again. Idempotent; a store that never
    /// started does nothing. Events that could not be sent stay in the persisted queue.
    func stop() async {
        guard started else { return }
        await replay()
        started = false
        if let token = foregroundObserver {
            NotificationCenter.default.removeObserver(token)
            foregroundObserver = nil
        }
        pathMonitor.cancel()
        retryTimer?.cancel()
        retryTimer = nil
    }

    /// Whether `start()` ran (for tests and diagnostics).
    var isStarted: Bool { started }

    /// The launch sequence: start the replay triggers and replay the queue
    /// persisted by an earlier run once, now. The runtime calls it at init.
    func launch() async {
        start()
        await replay()
    }

    /// One replay: take in what the Notification Service Extension left, then send the queue.
    /// Runs at launch, on every return to the foreground and when the network is back.
    func replay() async {
        mergeExtensionQueue()
        await flush()
    }

    // MARK: - Switch of user

    /// What the store holds of a switch of user while it is under way.
    private struct UserSwitch {
        /// The entries of the previous user, by their id in memory: queued, waiting for a token or for consent.
        var previous: Set<UUID> = []
        /// What the extension had written when the switch started, by the ids of its file.
        let fromExtension: Set<UUID>
    }

    /// Whether a switch of user is under way: no flush but its own sends anything meanwhile.
    var isSwitchingUser: Bool { userSwitch != nil }

    /// A switch of user starts. It waits for the events still on their way into the queue and for a flush already
    /// sending, takes in what the extension had left, and records every entry there is as the previous user's. From
    /// here on only `flushUserSwitch` sends; an event queued after this call is not the previous user's.
    func beginUserSwitch() async {
        let written = NSEQueue.entries(in: extensionQueueURL, cipher: queueCipher)
        userSwitch = UserSwitch(fromExtension: Set(written.map(\.id)))
        // In line behind every write asked before the switch, and ahead of every write asked after it.
        await pendingWrites.runAndWait { await self.recordPreviousUserEntries() }
        await flushTask?.value
        mergeExtensionQueue()
    }

    private func recordPreviousUserEntries() {
        userSwitch?.previous.formUnion(queue.map(\.id))
        userSwitch?.previous.formUnion(awaitingToken.map(\.id))
        userSwitch?.previous.formUnion(consentPendingOps.map(\.id))
    }

    /// The one attempt to send what the previous user left, while the server still links the token to them: every
    /// recorded entry of the queue, whatever its wait.
    func flushUserSwitch() async {
        guard let previous = userSwitch?.previous else { return }
        await runPass(.force, only: previous)
    }

    /// Delete every recorded entry that is still here: nothing of the previous user is kept for a later send, so
    /// none of it can reach the server as the next user's.
    func discardPreviousUserEntries() {
        guard let previous = userSwitch?.previous else { return }
        let queued = queue.count
        let held = awaitingToken.count + consentPendingOps.count
        queue.removeAll { previous.contains($0.id) }
        awaitingToken.removeAll { previous.contains($0.id) }
        consentPendingOps.removeAll { previous.contains($0.id) }
        let gone = queued + held - (queue.count + awaitingToken.count + consentPendingOps.count)
        guard gone > 0 else { return }
        droppedCount += gone
        EspressoLog.verbose("dropped \(gone) event(s) of the previous user")
        if queue.count != queued { persist() }
    }

    /// The switch is over: the queue is sent again, with what was queued while it was under way.
    func endUserSwitch() {
        userSwitch = nil
        guard !communicationBlocked, !queue.isEmpty else { return }
        Task { await self.flush() }
    }

    /// An entry of the previous user moved into another list (a token or consent arrived): it stays theirs.
    private func carryOver(_ from: UUID, to: UUID?) {
        guard let to, userSwitch?.previous.contains(from) == true else { return }
        userSwitch?.previous.insert(to)
    }

    // MARK: - Notification Service Extension queue

    /// The extension's queue file: next to the app's own queue, in the App Group container.
    var extensionQueueURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent(NSEQueue.fileName)
    }

    /// Move the events the extension could not send (`received`) into this queue, once each.
    ///
    /// An entry leaves the extension file only after it has been persisted here (`enqueue` writes
    /// the queue file before returning), so a crash in between merges it twice, never zero times;
    /// the second merge finds the same (endpoint, body) already queued and `enqueue` drops it, and
    /// the server counts an event once. The consent and opt-out gates of `enqueue` apply to a
    /// merged event like to any other.
    func mergeExtensionQueue() {
        let file = extensionQueueURL
        let entries = NSEQueue.entries(in: file, cipher: queueCipher)
        guard !entries.isEmpty else { return }
        var handled = mergedEventKeys()
        var merged = 0
        for entry in entries {
            let ofPreviousUser = userSwitch?.fromExtension.contains(entry.id) == true
            // The same (notification id, event) reaches the server once: an entry the app already
            // took in (and sent, or holds in its queue) is dropped, whatever its id or token.
            if let key = Self.eventKey(of: entry.body) {
                if handled.contains(key) { continue }
                handled.append(key)
            }
            // One flush follows (`replay`), not one per entry: concurrent flushes would each send
            // the same event.
            let queued = enqueue(endpoint: entry.endpoint, body: entry.body, triggerFlush: false)
            if ofPreviousUser, let queued { userSwitch?.previous.insert(queued) }
            merged += 1
        }
        keepMergedEventKeys(handled)
        NSEQueue.remove(ids: Set(entries.map(\.id)), from: file, cipher: queueCipher)
        EspressoLog.verbose("merged \(merged) event(s) from the extension queue")
    }

    /// How many (notification id, event) pairs the app remembers having taken in from the extension.
    static let mergedEventKeysLimit = 500

    /// The ledger of what `mergeExtensionQueue` took in, next to the queue file.
    private var mergedEventKeysURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("espresso_nse_merged.json")
    }

    private func mergedEventKeys() -> [String] {
        guard let data = try? Data(contentsOf: mergedEventKeysURL),
              let keys = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return keys
    }

    private func keepMergedEventKeys(_ keys: [String]) {
        let kept = Array(keys.suffix(Self.mergedEventKeysLimit))
        guard let data = try? JSONEncoder().encode(kept) else { return }
        try? data.write(to: mergedEventKeysURL, options: .atomic)
    }

    /// `"<notification_id>:<event>"` of a track body, or `nil` when the body has neither.
    private static func eventKey(of body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let id = (object["notification_id"] as? NSNumber)?.uint64Value,
              let event = object["event"] as? String else { return nil }
        return "\(id):\(event)"
    }

    // MARK: - Mutable state setters

    func setRegisteredDevice(_ device: RegisteredDevice?) {
        registeredDevice = device
    }

    func setLastToken(_ token: String?) {
        lastToken = token
        // The events that waited for a token go now.
        if let token, !token.isEmpty, !awaitingToken.isEmpty {
            let waiting = awaitingToken
            awaitingToken = []
            for entry in waiting {
                if let body = entry.make(token) {
                    carryOver(entry.id, to: enqueue(endpoint: entry.endpoint, body: body, spread: entry.spread))
                }
            }
        }
    }

    /// Queue an event built from the push token: now when the device has one, else as soon as it
    /// has (`setLastToken`). The event is never built with an empty token.
    func enqueueWhenTokenKnown(endpoint: String, spread: Bool = false, make: @escaping @Sendable (String) -> Data?) {
        if let token = lastToken, !token.isEmpty {
            if let body = make(token) { enqueue(endpoint: endpoint, body: body, spread: spread) }
            return
        }
        if awaitingToken.count >= maxAwaitingToken { awaitingToken.removeFirst() }
        awaitingToken.append((id: UUID(), endpoint: endpoint, spread: spread, make: make))
    }

    /// Events waiting for a push token (for tests).
    var awaitingTokenCount: Int { awaitingToken.count }

    /// Set the stable non-PII device identifier.
    /// Should be called once during SDK startup with the IDFV-derived UUID (iOS) or
    /// the persisted UUID from SharedPreferences (Android).  Dev-provided values override
    /// auto-collected ones.
    func setDeviceId(_ id: String?) {
        deviceId = id
    }

    func setExternalId(_ id: String?) {
        externalId = id
    }

    /// Keep (or, with `nil`, forget) the identity token of the identified user, in memory and in
    /// the Keychain. A logout passes `nil`: no token stays on the device.
    func setIdentityToken(_ token: String?, keychainStore: KeychainStore?) {
        identityToken = token
        if let token {
            keychainStore?.set(token, forKey: KeychainStore.Keys.identityToken)
        } else {
            keychainStore?.delete(forKey: KeychainStore.Keys.identityToken)
        }
    }

    /// Keep a token the provider just renewed, in memory and in the Keychain, but only while
    /// `externalId` is still the identified user: a renewal that ends after a logout or after
    /// another user identified writes nothing.
    func keepRenewedIdentityToken(_ token: String, for user: String, keychainStore: KeychainStore?) {
        guard externalId == user else { return }
        identityToken = token
        keychainStore?.set(token, forKey: KeychainStore.Keys.identityToken)
    }

    /// The token kept for `user`, or `nil` when `user` is not the identified user.
    func identityToken(for user: String) -> String? {
        externalId == user ? identityToken : nil
    }

    func setConsentGranted(_ granted: Bool) {
        consentGranted = granted
    }

    /// Mark the SDK as disabled (opt-out).
    ///
    /// When `true`, `enqueue()` becomes a no-op — no events are buffered or sent.
    /// Reset to `false` by calling `setSDKDisabled(false)` (e.g. if the user re-opts in).
    func setSDKDisabled(_ disabled: Bool) {
        sdkDisabled = disabled
        // Kept in the Keychain (survives a relaunch) and mirrored to the App Group defaults, where
        // the Notification Service Extension reads it.
        optOutKeychain?.set(disabled ? "1" : "0", forKey: KeychainStore.Keys.sdkDisabled)
        optOutKeychain?.setSharedFlag(disabled, forFlag: KeychainStore.Flags.sdkDisabled)
    }

    /// Set consent and, when `given=true`, drain the pending consent buffer.
    ///
    /// - When `given=true`:
    ///   1. Sets `consentGranted = true`.
    ///   2. Persists `"1"` to `keychainStore` under `KeychainStore.Keys.consentGiven` (when non-nil).
    ///   3. Drains all buffered ops by calling `enqueue()` on each in order.
    /// - When `given=false`:
    ///   1. Sets `consentGranted = false`.
    ///   2. Persists `"0"` to `keychainStore` (when non-nil).
    ///   3. Pending buffer is preserved (ops are still eligible for later drain if consent is re-given).
    ///
    /// This is the primary API for consent management. The `EspressoNotify.setConsentGiven(_:)`
    /// facade delegates to this method via the runtime's `store` and `keychainStore`.
    ///
    /// `TokenRefreshObserver` / `APNsProvider` (token rotation) bypass this gate entirely —
    /// token rotation is not PII and must never be blocked by consent.
    func setConsentGiven(_ given: Bool, keychainStore: KeychainStore? = nil) async {
        consentGranted = given

        // Persist to Keychain so re-init honours prior consent without re-prompting.
        keychainStore?.set(given ? "1" : "0", forKey: KeychainStore.Keys.consentGiven)
        // And leave the Notification Service Extension a copy it can read.
        keychainStore?.setBool(given, forFlag: KeychainStore.Flags.consentGiven)

        guard given else { return }

        // Drain: move all pending ops into the durable queue in order, then flush.
        let pending = consentPendingOps
        consentPendingOps = []
        for op in pending {
            carryOver(op.id, to: enqueue(endpoint: op.endpoint, body: op.body, method: op.method))
        }
    }

    /// Forget everything the running SDK holds about the user and the device, after the local data
    /// was erased from disk: the queue, the token, the user and the proof, what waits
    /// for consent. The queue file is not written again, so nothing comes back on the next enqueue.
    ///
    /// - Parameter keepingToken: `true` keeps the push token the SDK holds: `wipeLocalData()` keeps it with the
    ///   device id until the server confirms the erase of the device.
    func eraseAll(keepingToken: Bool = false) {
        queue = []
        if !keepingToken { lastToken = nil }
        registeredDevice = nil
        externalId = nil
        identityToken = nil
        consentPendingOps = []
        awaitingToken = []
        tokenHeldForConsent = nil
        recordedLifecycleKeys = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Lifecycle dedup

    /// Check whether a lifecycle event with the given (kind, old, new) triple should be recorded.
    ///
    /// Returns `true` (and marks the triple as seen) when this combination has NOT been
    /// recorded in the current process lifetime.  Returns `false` when it has already been
    /// seen, preventing duplicate lifecycle events.
    ///
    /// The dedup set is in-memory only — it resets on app launch.  Cross-session duplicates
    /// are handled by the server's idempotency layer.
    ///
    /// - Parameters:
    ///   - kind: Lifecycle event type ("subscription", "permission", or "identity").
    ///   - old:  Previous state value, or `nil` for first-time events.
    ///   - new:  New state value, or `nil` when clearing state.
    /// - Returns: `true` if the event should be recorded; `false` if it is a duplicate.
    func shouldRecord(_ kind: String, _ old: String?, _ new: String?) -> Bool {
        let key = "\(kind)|\(old ?? "<nil>")|\(new ?? "<nil>")"
        let isNew = !recordedLifecycleKeys.contains(key)
        if isNew { recordedLifecycleKeys.insert(key) }
        return isNew
    }

    // MARK: - Enqueue (SILENT — never throws)

    /// Enqueue a best-effort event for delivery.
    ///
    /// - This path is SILENT — it never throws.  Errors are reported to `onError`.
    /// - Duplicates with the same byte-exact `(endpoint, body)` pair are silently dropped.
    ///   The caller (EventTracker) must produce deterministic JSON so that two
    ///   logically identical events yield the same byte sequence and are deduped correctly.
    ///   (JSONSerialization([String:Any]) does NOT guarantee stable key ordering, so callers
    ///   must use JSONEncoder with sorted-keys or pre-serialised Data.)
    /// - While a switch of user is under way, an entry of the previous user (it is about to be deleted) does not
    ///   stand for a new one with the same bytes.
    /// - Overflow drops the oldest event and calls `onError(QueueDropped(droppedCount: 1))`.
    /// - `method` specifies the HTTP verb; defaults to "POST".  Pass an explicit value if a
    ///   future best-effort operation requires a different verb.
    ///
    /// - Returns: The id of the entry kept (queued, or waiting for consent), or `nil` when nothing was added.
    @discardableResult
    func enqueue(endpoint: String, body: Data, method: String = "POST", triggerFlush: Bool = true,
                 spread: Bool = false) -> UUID? {
        // SDK-disabled gate (opt-out).
        // When disableSDK() has been called, drop all events silently.
        // Does NOT affect token rotation (TokenRefreshObserver bypasses enqueue).
        if sdkDisabled { return nil }

        // Consent gate.
        // When requireConsent=true and consent has not yet been given, buffer the op
        // rather than adding it to the durable queue or calling transport.
        // Buffer overflow drops the OLDEST entry (FIFO, same policy as the main queue).
        if requireConsent && !consentGranted {
            if consentPendingOps.count >= maxConsentPending {
                consentPendingOps.removeFirst()   // drop oldest
            }
            let id = UUID()
            consentPendingOps.append((id: id, endpoint: endpoint, body: body, method: method))
            return id
        }

        // Dedup: skip if byte-exact (endpoint, body) pair already in queue.
        // This is a client-side guard only; the server enforces its own idempotency via the
        // (notification_id, push_token, event_type) unique constraint.
        let leaving = userSwitch?.previous ?? []
        if queue.contains(where: { $0.endpoint == endpoint && $0.body == body && !leaving.contains($0.id) }) {
            return nil
        }

        // Overflow: drop oldest.
        if queue.count >= maxQueue {
            queue.removeFirst()
            droppedCount += 1
            EspressoLog.warn("offline queue is full (\(maxQueue)): dropped the oldest event")
            onError?(QueueDropped(droppedCount: 1))
        }

        // `received` and `dismissed` wait a random 0 to 30 s: the reports of a crowd
        // of devices must not reach the server in the same second.
        let now = clock()
        let spreadUntil = spread && spreadWindow > 0 ? now.addingTimeInterval(random() * spreadWindow) : nil
        let id = UUID()
        queue.append(QueuedEvent(id: id, endpoint: endpoint, body: body, method: method, attempt: 0,
                                 createdAt: now, spreadUntil: spreadUntil))
        EspressoLog.verbose("queued an event for \(endpoint) (\(queue.count) in the queue)")
        persist()
        if triggerFlush { Task { await self.flush() } }
        return id
    }

    // MARK: - Flush

    /// How much of the queue a flush may send.
    enum FlushMode: Int, Comparable {
        /// Only the events whose back-off ended, and not through a `Retry-After`: the retry timer.
        case due = 0
        /// Every event, whatever its back-off, but not through a `Retry-After`: an enqueue, the
        /// start of the app, a return to the foreground, the network back.
        case all = 1
        /// Every event, through a `Retry-After` too: the app's own `flush()`.
        case force = 2

        static func < (lhs: FlushMode, rhs: FlushMode) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// Send what waits.
    ///
    /// **One flush at a time**: a call that arrives while a flush runs joins it, and if
    /// it asks for more than the running flush (a return to the foreground while the retry timer's
    /// pass is running) the flush runs once more when it ends. Two flushes never send the same
    /// event twice, and none of them is lost.
    ///
    /// A pass takes the events in order and judges each answer with `QueueClassifier`:
    /// - 2xx: removed;
    /// - a 4xx other than 408 and 429, or an error of the SDK: removed and reported to `onError`;
    /// - no network, 408, 429, 5xx: kept with a back-off (`notBefore`); no network or a
    ///   `Retry-After` ends the pass, three failures in a row end it too;
    /// - an event older than 3 days (an `app_opened` older than 30 minutes) is removed unsent.
    ///
    /// Zombie GC is handled at init time (events with attempt >= maxAttempt are filtered when
    /// loading from disk). The retry timer (`scheduleRetry`) sends what failed when its back-off ends.
    func flush(_ mode: FlushMode = .all) async {
        // A switch of user is under way: it sends the previous user's entries itself, and the rest waits for its end.
        if userSwitch != nil { return }
        if let running = flushTask {
            if mode > .due { rerunMode = max(rerunMode ?? mode, mode) }
            await running.value
            return
        }
        let task = Task { [mode] in
            var next: FlushMode? = mode
            while let current = next {
                // A caller that joined before this pass started asks for it: take its mode, never throw it away.
                let wanted = max(current, rerunMode ?? current)
                rerunMode = nil
                await runPass(wanted)
                next = rerunMode
            }
            flushTask = nil
        }
        flushTask = task
        await task.value
    }

    /// One pass over the queue (see `flush`). Single-pass; `flush` serializes the callers.
    ///
    /// - Parameter only: The entries a user switch sends; while one is under way no other pass sends anything.
    private func runPass(_ mode: FlushMode, only: Set<UUID>? = nil) async {
        if userSwitch != nil, only == nil { return }
        // Opted out: nothing is sent, not even what an earlier launch left in the queue. It stays
        // there for `enableSDK()` (and expires on its own if that never comes).
        if sdkDisabled { return }
        expire()
        if mode < .force, let until = retryAfterUntil, clock() < until {
            scheduleRetry()
            return
        }
        var failures = 0
        let ids = queue.map { $0.id }.filter { only?.contains($0) ?? true }
        var cursor = 0
        passLoop: while cursor < ids.count {
            let id = ids[cursor]
            cursor += 1
            // Re-read after each await — an erase may have emptied the queue meanwhile.
            guard let event = queue.first(where: { $0.id == id }), isEligible(event, mode) else { continue }

            // The delivery reports that are due travel together, up to 20 of one token.
            var unit = [event]
            if batchesTrackEvents, !batchRouteMissing, let lead = TrackBatch.member(endpoint: event.endpoint, body: event.body) {
                var peek = cursor
                while unit.count < TrackBatch.maxEvents, peek < ids.count,
                      let next = queue.first(where: { $0.id == ids[peek] }), isEligible(next, mode),
                      let member = TrackBatch.member(endpoint: next.endpoint, body: next.body),
                      member.pushToken == lead.pushToken {
                    unit.append(next)
                    peek += 1
                }
                if unit.count > 1 { cursor = peek }
            }

            let stop = unit.count > 1 ? await sendBatch(unit, failures: &failures) : await sendSingle(event, failures: &failures)
            if stop { break passLoop }
        }
        scheduleRetry()
    }

    /// Whether `event` may be sent in a pass of `mode`.
    private func isEligible(_ event: QueuedEvent, _ mode: FlushMode) -> Bool {
        let now = clock()
        if mode == .due, let notBefore = event.notBefore, notBefore > now { return false }
        if mode < .force, let spreadUntil = event.spreadUntil, spreadUntil > now { return false }
        return true
    }

    /// One event to its own route. Returns true when the pass must end.
    private func sendSingle(_ event: QueuedEvent, failures: inout Int) async -> Bool {
        do {
            let status = try await transport.send(
                EspressoRequest(method: event.method, path: event.endpoint, body: event.body),
                op: "track"
            )
            if (200..<300).contains(status) {
                remove(event.id)
                failures = 0
                retryAfterUntil = nil     // the server answered: whatever it asked us to wait for is over
            }
            return false
        } catch {
            return failed([event], error: error, endpoint: event.endpoint, failures: &failures)
        }
    }

    /// Up to 20 delivery reports of one token to the batch route. Returns true when the pass must end.
    private func sendBatch(_ events: [QueuedEvent], failures: inout Int) async -> Bool {
        let members = events.compactMap { TrackBatch.member(endpoint: $0.endpoint, body: $0.body) }
        guard members.count == events.count, let body = TrackBatch.body(for: members) else {
            for event in events { if await sendSingle(event, failures: &failures) { return true } }
            return false
        }
        let request = EspressoRequest(method: "POST", path: TrackBatch.path, body: body)
        let response: TrackBatch.Response?
        do {
            if let decoding = transport as? EspressoTransportingWithBody {
                response = try await decoding.sendDecodable(request, op: "track") as TrackBatch.Response
            } else {
                _ = try await transport.send(request, op: "track")
                response = nil
            }
        } catch {
            // A server without the batch route (404 and no code) is asked one event at a time.
            if case EspressoNotifyError.http(404, let code, _, _) = error, code == nil || code?.isEmpty == true {
                batchRouteMissing = true
                EspressoLog.verbose("the server has no batch route: one request per event from now on")
                for event in events { if await sendSingle(event, failures: &failures) { return true } }
                return false
            }
            return failed(events, error: error, endpoint: TrackBatch.path, failures: &failures)
        }
        failures = 0
        retryAfterUntil = nil
        var stop = false
        for (event, verdict) in zip(events, TrackBatch.verdicts(count: events.count, response: response)) {
            switch verdict {
            case .recorded:
                remove(event.id)
            case .refused(let code):
                remove(event.id)
                droppedCount += 1
                EspressoLog.warn("dropped a queued event: the server rejected it in a batch\(code.map { " (\($0))" } ?? "")")
            case .retry(let retryAfter):
                stop = keep(event, retryAfter: retryAfter, race: false) || stop
            }
        }
        return stop
    }

    /// The send of `events` failed with `error`: drop them or keep them with a back-off.
    /// Returns true when the pass must end.
    private func failed(_ events: [QueuedEvent], error: Error, endpoint: String, failures: inout Int) -> Bool {
        switch QueueClassifier.classify(error, endpoint: endpoint, attempt: (events.first?.attempt ?? 0) + 1) {
        case .drop(let status, let code):
            for event in events { remove(event.id) }
            droppedCount += events.count
            failures = 0
            if status > 0 {
                EspressoLog.warn("dropped \(events.count) queued event(s): HTTP \(status) from \(endpoint)\(code.map { " (\($0))" } ?? "")")
            }
            onError?(error)
            return false
        case .retry(let retryAfter, let network, let race):
            EspressoLog.verbose("flush failed, will retry with backoff: \(EspressoLog.describe(error))")
            var stop = false
            for event in events { stop = keep(event, retryAfter: retryAfter, race: race) || stop }
            // A race with the register of the token says nothing about the network: go on.
            if race { return false }
            failures += 1
            return stop || network || failures >= QueueClassifier.passFailureLimit
        }
    }

    /// Keep `event` for later: count the failed try, set its back-off, and hold the queue for a
    /// `Retry-After`. Returns true when a `Retry-After` ends the pass.
    @discardableResult
    private func keep(_ event: QueuedEvent, retryAfter: Int?, race: Bool) -> Bool {
        let attempt = bump(event.id)
        var wait = QueueClassifier.backoff(afterAttempts: attempt, random: random())
        var holds = false
        if let retryAfter, !race {
            let hold = QueueClassifier.retryAfterHold(seconds: retryAfter, random: random())
            let until = clock().addingTimeInterval(hold)
            retryAfterUntil = max(retryAfterUntil ?? until, until)
            wait = max(wait, hold)
            holds = true
        }
        setNotBefore(event.id, clock().addingTimeInterval(wait))
        return holds
    }

    /// Single pass that ignores every back-off and pause. Used by tests to bump an attempt count.
    func flushOnce() async {
        await flush(.force)
    }

    // MARK: - Expiry

    /// Remove the events past their age limit; true when any was removed.
    @discardableResult
    private func expire() -> Bool {
        let now = clock()
        let kept = queue.filter {
            !QueueClassifier.isExpired(endpoint: $0.endpoint, body: $0.body, createdAt: $0.createdAt, now: now)
        }
        let gone = queue.count - kept.count
        guard gone > 0 else { return false }
        queue = kept
        droppedCount += gone
        EspressoLog.verbose("dropped \(gone) queued event(s) past their age limit")
        persist()
        return true
    }

    // MARK: - Retry timer

    /// Wake the queue at the soonest moment something can be sent: the earliest back-off, and not
    /// before a `Retry-After` ends. One timer; a new call replaces it.
    private func scheduleRetry() {
        retryTimer?.cancel()
        retryTimer = nil
        // An event is sent again at the later of its back-off and its spread; one without either
        // needs no timer (the next trigger sends it), and neither does one whose time has passed
        // (a pass that did not send it ended on a failure that set the time of another event).
        let now = clock()
        var candidates = queue.compactMap { event -> Date? in
            guard event.notBefore != nil || event.spreadUntil != nil else { return nil }
            let due = max(event.notBefore ?? .distantPast, event.spreadUntil ?? .distantPast)
            return due > now ? due : nil
        }
        if let until = retryAfterUntil, until > now, !queue.isEmpty { candidates.append(until) }
        guard var soonest = candidates.min() else { return }
        if let until = retryAfterUntil, until > soonest { soonest = until }
        let delay = max(0, soonest.timeIntervalSince(now))
        let sleep = retrySleep
        retryTimer = Task { [weak self] in
            await sleep(delay)
            guard !Task.isCancelled else { return }
            await self?.flush(.due)
        }
    }

    // MARK: - Queue introspection (for tests)

    /// Current number of events in the queue.
    var queueCount: Int { queue.count }

    /// Attempt count of the first queued event (for backoff assertion in tests).
    var firstEventAttempt: Int { queue.first?.attempt ?? 0 }

    // MARK: - Private helpers

    private func remove(_ id: UUID) {
        queue.removeAll { $0.id == id }
        persist()
    }

    /// Count a failed send; returns the new attempt number (0 when the event is gone).
    @discardableResult
    private func bump(_ id: UUID) -> Int {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return 0 }
        queue[idx].attempt += 1
        persist()
        return queue[idx].attempt
    }

    private func setNotBefore(_ id: UUID, _ date: Date) {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[idx].notBefore = date
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(queue) else { return }
        SealedFile.write(data, to: fileURL, cipher: queueCipher)
    }

    private static func load(from url: URL, cipher: (any QueueCipher)?) -> [QueuedEvent] {
        guard let data = SealedFile.read(url, cipher: cipher) else { return [] }
        return (try? JSONDecoder().decode([QueuedEvent].self, from: data)) ?? []
    }
}
