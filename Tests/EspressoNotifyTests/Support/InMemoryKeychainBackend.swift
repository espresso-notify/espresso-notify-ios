// An in-memory keychain for unit tests.
//
// Every test that builds a `KeychainStore` or a `DeviceInfoKeychain` passes one of these,
// so `swift test` never reads or writes the developer's login keychain (which raises an
// access prompt on macOS and blocks an unattended run).
//
// Items are keyed by (service, accessGroup, key), the same triple the system keychain
// queries by, so two objects built with the SAME backend instance, service and access
// group see each other's items, and a different service or group is isolated.

import Foundation
@testable import EspressoNotify

final class InMemoryKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]

    private func slot(_ service: String, _ accessGroup: String?, _ key: String) -> String {
        "\(service)\u{1F}\(accessGroup ?? "")\u{1F}\(accessGroup == nil ? "app" : "group")\u{1F}\(key)"
    }

    func read(service: String, accessGroup: String?, key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return items[slot(service, accessGroup, key)]
    }

    func write(_ value: String, service: String, accessGroup: String?, key: String) {
        lock.lock(); defer { lock.unlock() }
        items[slot(service, accessGroup, key)] = value
    }

    func remove(service: String, accessGroup: String?, key: String) {
        lock.lock(); defer { lock.unlock() }
        items[slot(service, accessGroup, key)] = nil
    }

    /// Number of stored items (lets a test assert nothing was written).
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return items.count
    }
}
