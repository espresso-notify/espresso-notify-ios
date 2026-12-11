// What is left of a user switch that failed: the push token to unlink.

import Foundation

// MARK: - UnlinkMark

/// The push tokens that may still be linked to a previous user on the server, and nothing else (no user id).
///
/// It is written ahead, synchronously, when a switch of user starts, so a process killed at any point of the switch
/// still finds it. A token leaves it when an unregister of it is answered 200 or 404 `token_not_found`, when a link
/// of that token to a user succeeds, or when the server confirms the erase of the device. An erase of the phone the
/// server did not confirm, a failed logout, consent withdrawal, `disableSDK()` and `destroy()` keep it.
///
/// `@unchecked Sendable` is justified: `memory` is only touched under the lock, and the Keychain calls are thread-safe.
final class UnlinkMark: @unchecked Sendable {

    /// One lock for every instance: they all read and rewrite the same item.
    private static let lock = NSLock()

    /// The app's own Keychain (`KeychainStore.appOnly()`); `nil` keeps the mark in memory (a unit test with none).
    private let keychain: KeychainStore?
    private var memory: [String] = []

    init(keychain: KeychainStore?) {
        self.keychain = keychain
    }

    /// The marked push tokens, in the order they were marked; empty while there is no mark.
    var tokens: [String] { Self.lock.withLock { read() } }

    /// Marks `added`; an empty text is no token, and a token already marked is not added twice.
    func add(_ added: [String]) {
        Self.lock.withLock {
            let current = read()
            var next = current
            for token in added where !token.isEmpty && !next.contains(token) { next.append(token) }
            if next != current { write(next) }
        }
    }

    /// Ends the mark of `token`; nothing happens for a token that is not marked.
    func remove(_ token: String) {
        Self.lock.withLock {
            let current = read()
            if current.contains(token) { write(current.filter { $0 != token }) }
        }
    }

    /// Ends the whole mark: the server confirmed the erase of the device.
    func clear() {
        Self.lock.withLock { write([]) }
    }

    private func read() -> [String] {
        guard let keychain else { return memory }
        guard let stored = keychain.string(forKey: KeychainStore.Keys.unlinkPending),
              let tokens = try? JSONDecoder().decode([String].self, from: Data(stored.utf8)) else { return [] }
        return tokens.filter { !$0.isEmpty }
    }

    private func write(_ tokens: [String]) {
        guard let keychain else {
            memory = tokens
            return
        }
        if tokens.isEmpty {
            keychain.delete(forKey: KeychainStore.Keys.unlinkPending)
        } else if let data = try? JSONEncoder().encode(tokens) {
            keychain.set(String(decoding: data, as: UTF8.self), forKey: KeychainStore.Keys.unlinkPending)
        }
    }
}

// MARK: - UnlinkStartUp

/// Whether the start check of the unlink mark is still to be made: once per process, or again after a switch that
/// could not send its unregister.
enum UnlinkStartUp {
    private static let due = LockedValue(true)

    static var isDue: Bool { due.withLock { $0 } }

    /// Makes the check due again (and, in a test, stands for a new process).
    static func arm() { due.withLock { $0 = true } }

    /// Takes the check: `true` for the first caller only.
    static func take() -> Bool {
        due.withLock { (value: inout Bool) -> Bool in
            defer { value = false }
            return value
        }
    }
}

// MARK: - IdentityLock

/// One identity change at a time: a switch of user, an identify, a register with a user, a logout and an unlink
/// attempt wait for each other, in the order they asked.
actor IdentityLock {
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty {
            held = false
        } else {
            waiting.removeFirst().resume()
        }
    }

    /// Returns once the changes asked before this call have ended.
    func settled() async {
        await acquire()
        release()
    }
}
