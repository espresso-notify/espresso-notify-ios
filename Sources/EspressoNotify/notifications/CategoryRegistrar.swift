// Categories: GET /v1/notifications/categories → UNNotificationCategory/Action.
//
// Design:
//   - `registerCategories()` is SILENT best-effort — never throws; errors go to `onError`.
//     Same as the React Native SDK: "registerCategories (fetch categories) → SILENT".
//   - `CategoryDTO` and `ActionDTO` decode the raw JSON array returned by the backend:
//     `[{identifier, actions: [{identifier, buttonTitle, opensAppToForeground, isDestructive}]}]`
//     (fixture categories_response.json). The first SDK decoder asked for
//     `{id, title, options, input}`, a shape the backend never sent, so no category ever registered.
//   - `opensAppToForeground` → `.foreground`, `isDestructive` → `.destructive`; an absent flag is
//     false. Unknown keys are ignored (defensive parse).
//   - `ActionDTO.input == true` → `UNTextInputNotificationAction` (reply actions). The backend does
//     not send it today; the submit button of the text field is titled by the definition
//     (`inputButtonTitle`, else the action's own `buttonTitle`), never by a fixed English word.
//   - MERGE, never replace: `setNotificationCategories` replaces every category of the
//     host app, so the registrar reads the categories already on the center, drops only the ones
//     the SDK itself registered before and the ones it registers now, and sets the union. An app
//     category with the same identifier as a dashboard category loses to the dashboard category.
//   - Each `UNNotificationCategory` is built with `.customDismissAction` so that
//     `UNNotificationDismissActionIdentifier` fires in `didReceive` (trackDismissed).
//   - Transport: uses `EspressoTransportingWithBody.sendDecodable` (added for
//     register) to decode the array response body. The base `EspressoTransporting.send`
//     returns only a status code, which is insufficient for GET categories.
//   - Cache: decoded `[CategoryDTO]` is stored via `CategoryStoring.cacheCategories(_:)` so
//     the next launch can re-register categories while offline.
//   - `CategoryCenterSeam`: abstracts `UNUserNotificationCenter.setNotificationCategories(_:)`
//     so tests can verify registration without touching the process-wide live center.
//   - Crash-safety: the entire flow is wrapped in do/catch; errors are forwarded to
//     `onError` and the function always returns normally. Callers must not observe a throw.
//   - macOS seam: `LiveCategoryCenter` wraps the real `UNUserNotificationCenter`; tests supply
//     `SpyCategoryCenter`. Both paths compile on macOS (where UIKit is unavailable).
//
// The GET is signed when the project requires signing.

import Foundation
import UserNotifications

// MARK: - DTOs

/// Server-side category descriptor decoded from `GET /v1/notifications/categories`.
struct CategoryDTO: Codable, Sendable {
    let identifier: String
    let actions: [ActionDTO]
}

/// Server-side action descriptor within a `CategoryDTO` (backend `categoryActionInput`).
struct ActionDTO: Codable, Sendable {
    /// Action button identifier (matched to `UNNotificationAction.identifier`).
    let identifier: String
    /// Localised button title.
    let buttonTitle: String
    /// `true` → `.foreground` (the app opens when the button is tapped). Absent means false.
    let opensAppToForeground: Bool?
    /// `true` → `.destructive` (displayed in red). Absent means false.
    let isDestructive: Bool?
    /// When `true`, creates a `UNTextInputNotificationAction` (reply field).
    let input: Bool?
    /// Title of the submit button of the reply field; the action's `buttonTitle` when absent.
    let inputButtonTitle: String?
    /// Placeholder of the reply field; empty when absent.
    let inputPlaceholder: String?

    init(
        identifier: String,
        buttonTitle: String,
        opensAppToForeground: Bool? = nil,
        isDestructive: Bool? = nil,
        input: Bool? = nil,
        inputButtonTitle: String? = nil,
        inputPlaceholder: String? = nil
    ) {
        self.identifier = identifier
        self.buttonTitle = buttonTitle
        self.opensAppToForeground = opensAppToForeground
        self.isDestructive = isDestructive
        self.input = input
        self.inputButtonTitle = inputButtonTitle
        self.inputPlaceholder = inputPlaceholder
    }
}

// MARK: - CategoryCenterSeam

/// Abstraction over `UNUserNotificationCenter.setNotificationCategories(_:)` for testability.
protocol CategoryCenterSeam: Sendable {
    /// The categories registered on the center right now (the app's own and the SDK's).
    func notificationCategories() async -> Set<UNNotificationCategory>
    func setNotificationCategories(_ categories: Set<UNNotificationCategory>)
}

/// Production conformance — wraps the process-wide `UNUserNotificationCenter`.
final class LiveCategoryCenter: CategoryCenterSeam, @unchecked Sendable {
    static let shared = LiveCategoryCenter()
    private init() {}

    func notificationCategories() async -> Set<UNNotificationCategory> {
        await withCheckedContinuation { (continuation: CheckedContinuation<Set<UNNotificationCategory>, Never>) in
            UNUserNotificationCenter.current().getNotificationCategories { categories in
                // The set is handed over once and not touched by the callback again.
                nonisolated(unsafe) let handedOver = categories
                continuation.resume(returning: handedOver)
            }
        }
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        UNUserNotificationCenter.current().setNotificationCategories(categories)
    }
}

// MARK: - CategoryStoring

/// Abstraction over the store's category-cache read/write path.
/// `EspressoStore` conforms to this in its extension (below).
/// Tests inject `SpyCategoryStore`.
protocol CategoryStoring: Sendable {
    func cacheCategories(_ categories: [CategoryDTO]) async
    /// Load the previously cached category DTOs from disk.
    /// Returns `nil` when no cache exists or the file cannot be decoded.
    func loadCachedCategories() async -> [CategoryDTO]?
}

// MARK: - CategoryRegistrar

/// Fetches, maps, and registers notification categories from the Espresso backend.
///
/// Injected with:
///   - `transport: EspressoTransportingWithBody` — needs `sendDecodable` to decode the array body.
///   - `center: CategoryCenterSeam` — seam over `UNUserNotificationCenter.setNotificationCategories`.
///   - `store: CategoryStoring` — persists the decoded DTOs for offline re-registration.
///   - `onError: (@Sendable (Error) -> Void)?` — mirrors `EspressoConfig.onError`.
///
/// Usage:
/// ```swift
/// await CategoryRegistrar(transport: transport, center: LiveCategoryCenter.shared, store: store,
///                         onError: config.onError).registerCategories()
/// ```
struct CategoryRegistrar: Sendable {

    // MARK: Dependencies

    let transport: any EspressoTransportingWithBody
    let center: any CategoryCenterSeam
    let store: any CategoryStoring
    let onError: (@Sendable (Error) -> Void)?

    // MARK: Init

    init(
        transport: any EspressoTransportingWithBody,
        center: any CategoryCenterSeam,
        store: any CategoryStoring,
        onError: (@Sendable (Error) -> Void)? = nil
    ) {
        self.transport = transport
        self.center    = center
        self.store     = store
        self.onError   = onError
    }

    // MARK: - registerCategories (SILENT best-effort)

    /// Fetch categories from the backend and register them on the notification center.
    ///
    /// This method is **SILENT** — it never throws.  Errors are reported via `onError`.
    /// `registerCategories` → SILENT best-effort.
    ///
    /// Steps:
    /// 1. GET `/v1/notifications/categories` (Bearer auth set by transport).
    /// 2. Decode `[CategoryDTO]`.
    /// 3. Map each `ActionDTO` → `UNNotificationAction` (or `UNTextInputNotificationAction`).
    /// 4. Build `UNNotificationCategory` with `.customDismissAction`.
    /// 5. Call `center.setNotificationCategories(Set)`.
    /// 6. Cache DTOs via `store.cacheCategories(_:)` for offline re-registration.
    func registerCategories() async {
        do {
            let request = EspressoRequest(method: "GET", path: "/v1/notifications/categories")
            let dtos: [CategoryDTO] = try await transport.sendDecodable(request, op: "categories")

            // The ones the SDK registered on an earlier launch are the SDK's to replace; any
            // other category on the center is the app's and stays.
            let previous = await store.loadCachedCategories()?.map(\.identifier) ?? []
            await merge(dtos, replacing: previous)
            await store.cacheCategories(dtos)

        } catch {
            // NEVER propagate — registerCategories is best-effort; errors go to onError.
            EspressoLog.error("loading notification categories failed: \(EspressoLog.describe(error))")
            onError?(error)
        }
    }

    /// Set the union of the categories on the center and `dtos`: everything already there stays,
    /// except the categories named in `replacing` (registered by the SDK before) and the ones
    /// `dtos` redefines.
    private func merge(_ dtos: [CategoryDTO], replacing previous: [String]) async {
        let sdkCategories = dtos.map(Self.makeCategory(from:))
        let dropped = Set(previous).union(sdkCategories.map(\.identifier))
        let kept = await center.notificationCategories().filter { !dropped.contains($0.identifier) }
        center.setNotificationCategories(kept.union(sdkCategories))
    }

    // MARK: - Cold-start offline re-registration

    /// Re-register categories from the local cache on cold start without hitting the network.
    ///
    /// Called by `EspressoRuntime` at startup so that notification categories are always
    /// registered on the system, even when the app launches offline.  When the device is
    /// online the host app should also call `registerCategories()` to refresh from the server.
    ///
    /// This method is **SILENT** — it never throws. If the cache is absent or unreadable it
    /// returns without side effects (no categories registered, no error reported).
    func reRegisterCachedCategories() async {
        guard let dtos = await store.loadCachedCategories(), !dtos.isEmpty else { return }
        await merge(dtos, replacing: dtos.map(\.identifier))
    }

    // MARK: - Private helpers

    /// One category with the actions of its definition. `.customDismissAction` makes
    /// `UNNotificationDismissActionIdentifier` reach `didReceive`.
    private static func makeCategory(from dto: CategoryDTO) -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: dto.identifier,
            actions: dto.actions.map(makeAction(from:)),
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
    }

    /// Build a `UNNotificationAction` (or `UNTextInputNotificationAction`) from a server `ActionDTO`.
    ///
    /// `opensAppToForeground` → `.foreground`; `isDestructive` → `.destructive`.
    /// `input: true` → `UNTextInputNotificationAction` (reply text field) whose submit button is
    /// titled `inputButtonTitle`, else the action's own `buttonTitle`.
    private static func makeAction(from dto: ActionDTO) -> UNNotificationAction {
        var opts: UNNotificationActionOptions = []
        if dto.opensAppToForeground == true { opts.insert(.foreground) }
        if dto.isDestructive == true { opts.insert(.destructive) }

        if dto.input == true {
            return UNTextInputNotificationAction(
                identifier: dto.identifier,
                title: dto.buttonTitle,
                options: opts,
                textInputButtonTitle: dto.inputButtonTitle ?? dto.buttonTitle,
                textInputPlaceholder: dto.inputPlaceholder ?? ""
            )
        }
        return UNNotificationAction(identifier: dto.identifier, title: dto.buttonTitle, options: opts)
    }
}

// MARK: - EspressoStore + CategoryStoring

extension EspressoStore: CategoryStoring {
    /// Cache decoded category DTOs for offline re-registration on the next launch.
    ///
    /// Stored as a JSON file in the same container directory as the event queue
    /// (Application Support or App Group container when `appGroupId` is set).
    /// Re-registered at SDK init via `loadCachedCategories()` so categories survive
    /// offline launches.
    ///
    /// Marked `async` to match the `CategoryStoring` protocol requirement and to make
    /// actor isolation explicit — callers using `any CategoryStoring` always await,
    /// and the concrete implementation runs on the actor's executor.
    func cacheCategories(_ categories: [CategoryDTO]) async {
        let cacheURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("espresso_categories.json")
        if let data = try? JSONEncoder().encode(categories) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    /// Load previously cached category DTOs from disk.
    ///
    /// Returns `nil` when no cache file exists or the JSON cannot be decoded
    /// (e.g. corrupted file, schema mismatch after an SDK upgrade). Callers
    /// should silently skip re-registration in that case; the server fetch on
    /// the next online launch will overwrite the cache with fresh data.
    func loadCachedCategories() async -> [CategoryDTO]? {
        let cacheURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("espresso_categories.json")
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        return try? JSONDecoder().decode([CategoryDTO].self, from: data)
    }
}
