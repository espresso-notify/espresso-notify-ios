// The queue files are encrypted at rest and written atomically.
//
// The offline queue holds push tokens, user ids and event names. On disk it is a sealed file:
//
//     "ESQ1" | AES-256-GCM combined (12-byte nonce | ciphertext | 16-byte tag)
//
// The 256-bit key lives in the Keychain (`KeychainStore.Keys.queueKey`, after-first-unlock, in the
// App Group access group when there is one so the Notification Service Extension can seal its own
// queue file with it). Nothing in the file is readable without the key, and a changed byte fails
// the tag check.
//
// Reading is forgiving, writing is strict:
//   - a plain JSON file (an earlier build, or a process that had no key) is read as it is and
//     becomes a sealed file the next time the queue is written;
//   - a sealed file that cannot be opened (another device's key, damage) is treated as empty
//     instead of blocking the queue;
//   - a write goes to a temporary file that replaces the old one in one step (`.atomic`), with the
//     iOS data protection class "until first user authentication" so a background launch or the
//     extension can still read it. If sealing fails nothing is written and the old queue stays.

import Foundation
import CryptoKit

// MARK: - QueueCipher

/// Seals and opens the bytes of a queue file.
package protocol QueueCipher: Sendable {
    func seal(_ plaintext: Data) throws -> Data
    func open(_ sealed: Data) throws -> Data
}

package enum QueueCipherError: Error {
    case notSealed
}

// MARK: - AES-GCM

/// `ESQ1 | AES-256-GCM`, with a key kept in the Keychain.
package struct AESGCMQueueCipher: QueueCipher {
    package static let magic = Data("ESQ1".utf8)

    private let key: SymmetricKey

    init(key: SymmetricKey) { self.key = key }

    /// The cipher for a key another process stored, or `nil` when there is none (the extension
    /// never creates the key: it is the app's).
    package init?(storedKeyBase64: String?) {
        guard let storedKeyBase64, let data = Data(base64Encoded: storedKeyBase64), data.count == 32 else { return nil }
        self.key = SymmetricKey(data: data)
    }

    package func seal(_ plaintext: Data) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key)
        guard let combined = box.combined else { throw QueueCipherError.notSealed }
        return Self.magic + combined
    }

    package func open(_ sealed: Data) throws -> Data {
        guard sealed.starts(with: Self.magic) else { throw QueueCipherError.notSealed }
        let box = try AES.GCM.SealedBox(combined: sealed.dropFirst(Self.magic.count))
        return try AES.GCM.open(box, using: key)
    }
}

// MARK: - KeychainQueueCipher

/// The cipher of this install: its key lives in the Keychain and is created the first time the
/// queue is written, not at start, so a device that never queues an event (consent missing)
/// stores no key. Opening only ever reads the key.
final class KeychainQueueCipher: QueueCipher, @unchecked Sendable {
    private let keychain: KeychainStore
    private let lock = NSLock()
    private var cached: AESGCMQueueCipher?

    init(keychain: KeychainStore) { self.keychain = keychain }

    func seal(_ plaintext: Data) throws -> Data {
        try cipher(create: true).seal(plaintext)
    }

    func open(_ sealed: Data) throws -> Data {
        try cipher(create: false).open(sealed)
    }

    private func cipher(create: Bool) throws -> AESGCMQueueCipher {
        try lock.withLock {
            if let cached { return cached }
            if let existing = AESGCMQueueCipher(storedKeyBase64: keychain.string(forKey: KeychainStore.Keys.queueKey)) {
                cached = existing
                return existing
            }
            guard create else { throw QueueCipherError.notSealed }
            let key = SymmetricKey(size: .bits256)
            keychain.set(key.withUnsafeBytes { Data($0).base64EncodedString() }, forKey: KeychainStore.Keys.queueKey)
            let made = AESGCMQueueCipher(key: key)
            cached = made
            return made
        }
    }
}

// MARK: - SealedFile

/// Reads and writes a queue file through a cipher.
enum SealedFile {

    /// The plain bytes of the file at `url`: opened when sealed, as they are when plain JSON.
    /// `nil` when the file is absent, or sealed and not openable with `cipher`.
    static func read(_ url: URL, cipher: (any QueueCipher)?) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if data.starts(with: AESGCMQueueCipher.magic) {
            guard let cipher, let plain = try? cipher.open(data) else {
                EspressoLog.warn("a queue file could not be opened and was discarded")
                return nil
            }
            return plain
        }
        return data       // a plain file of an earlier build: read now, sealed on the next write
    }

    /// Write `plaintext` to `url`, sealed when there is a cipher. Atomic. Returns false, and leaves
    /// the old file as it was, when sealing or writing fails.
    @discardableResult
    static func write(_ plaintext: Data, to url: URL, cipher: (any QueueCipher)?) -> Bool {
        var bytes = plaintext
        if let cipher {
            guard let sealed = try? cipher.seal(plaintext) else { return false }
            bytes = sealed
        }
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        return (try? bytes.write(to: url, options: options)) != nil
    }
}
